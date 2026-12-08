from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import tempfile
from typing import NamedTuple
from agent_audit.discovery import RepoInventory, is_within
from agent_audit.models import Category, Finding, Severity

SHELLCHECK_TIMEOUT_S = 30
# Repo-wide `gitleaks dir` on large monorepos routinely needs more than a few seconds.
GITLEAKS_TIMEOUT_S = 120
CLAUDE_TIMEOUT_S = 60


class ScannerError(Exception):
    pass


class ExternalResults(NamedTuple):
    findings: list[Finding]
    executed: list[str]
    failed: list[tuple[str, str]]
    # Machine-level warnings from a provider's own check (`claude doctor`); shown, never scored.
    notes: list[str]


def run_optional_external_scanners(inv: RepoInventory) -> ExternalResults:
    """Delegate to scanners and agent CLIs on PATH; a tool counts as run only if it finished."""
    findings: list[Finding] = []
    executed: list[str] = []
    failed: list[tuple[str, str]] = []
    notes: list[str] = []

    shellcheck_bin = shutil.which("shellcheck")
    sh_scripts = [p for p in inv.hook_scripts if p.endswith(".sh") and os.path.isfile(inv.abs_path(p))]
    if shellcheck_bin and sh_scripts:
        try:
            for rel in sh_scripts:
                findings.extend(_shellcheck(shellcheck_bin, inv, rel))
            executed.append("shellcheck")
        except ScannerError as exc:
            failed.append(("shellcheck", str(exc)))

    gitleaks_bin = shutil.which("gitleaks")
    if gitleaks_bin and inv.all_agent_files:
        try:
            findings.extend(_gitleaks(gitleaks_bin, inv))
            executed.append("gitleaks")
        except ScannerError as exc:
            failed.append(("gitleaks", str(exc)))

    _run_claude_checks(inv, findings, executed, failed, notes)
    return ExternalResults(findings, executed, failed, notes)


def run_user_scope_tools(inv: RepoInventory) -> ExternalResults:
    """Only `claude doctor` applies to the home folder; the file scanners are for repositories."""
    findings: list[Finding] = []
    executed: list[str] = []
    failed: list[tuple[str, str]] = []
    notes: list[str] = []
    _run_claude_checks(inv, findings, executed, failed, notes)
    return ExternalResults(findings, executed, failed, notes)


def _run_claude_checks(
    inv: RepoInventory,
    findings: list[Finding],
    executed: list[str],
    failed: list[tuple[str, str]],
    notes: list[str],
) -> None:
    claude_bin = shutil.which("claude")
    if not claude_bin:
        return

    manifests = [rel for rel in inv.settings_files if rel.split("/")[-2:-1] == [".claude-plugin"]]
    if inv.scope == "repo" and manifests:
        try:
            for rel in manifests:
                findings.extend(_claude_plugin_validate(claude_bin, inv, rel))
            executed.append("claude plugin validate")
        except ScannerError as exc:
            failed.append(("claude plugin validate", str(exc)))

    if "Claude Code" in inv.ecosystems:
        try:
            notes.extend(_claude_doctor(claude_bin, inv.repo_root))
            executed.append("claude doctor")
        except ScannerError as exc:
            failed.append(("claude doctor", str(exc)))


def _run(
    cmd: list[str], timeout: int, ok_codes: tuple[int, ...], cwd: str | None = None
) -> subprocess.CompletedProcess[str]:
    try:
        proc = subprocess.run(cmd, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=timeout, cwd=cwd)
    except subprocess.TimeoutExpired as exc:
        raise ScannerError(f"timed out after {timeout}s") from exc
    except OSError as exc:
        raise ScannerError(str(exc)) from exc
    if proc.returncode not in ok_codes:
        detail = proc.stderr.strip().splitlines()[-1][:200] if proc.stderr.strip() else ""
        raise ScannerError(f"exit code {proc.returncode}" + (f": {detail}" if detail else ""))
    return proc


def _shellcheck(shellcheck_bin: str, inv: RepoInventory, rel: str) -> list[Finding]:
    # shellcheck exits 1 when it reports issues; anything else is a failure to scan.
    proc = _run([shellcheck_bin, "-f", "json", "-S", "warning", inv.abs_path(rel)], SHELLCHECK_TIMEOUT_S, (0, 1))
    if not proc.stdout.strip():
        if proc.returncode == 1:
            detail = proc.stderr.strip().splitlines()[-1][:200] if proc.stderr.strip() else "no JSON output"
            raise ScannerError(f"exit code 1 without JSON output: {detail}")
        return []
    try:
        issues = json.loads(proc.stdout)
    except ValueError as exc:
        raise ScannerError(f"unreadable output for `{rel}`") from exc
    if not isinstance(issues, list) or any(not isinstance(item, dict) for item in issues):
        raise ScannerError(f"unexpected JSON output for `{rel}`")

    findings: list[Finding] = []
    for item in issues[:5]:
        sev = Severity.HIGH if str(item.get("level", "warning")) == "error" else Severity.MEDIUM
        code = item.get("code", "SC")
        line = int(item.get("line") or 1)
        findings.append(
            Finding(
                rule_id=f"EXT-SC{code}",
                title=f"ShellCheck SC{code} in hook script",
                severity=sev,
                category=Category.HOOKS_CONFIG,
                file_path=rel,
                line=line,
                why=item.get("message", "ShellCheck warning"),
                impact="Shell quoting or syntax defects in agent hooks can cause silent hook failures or command injection.",
                remediation=f"Fix ShellCheck SC{code} at `{rel}:{line}`.",
            )
        )
    return findings


def _gitleaks(gitleaks_bin: str, inv: RepoInventory) -> list[Finding]:
    with tempfile.NamedTemporaryFile(suffix=".json", delete=False) as tf:
        rep_path = tf.name
    try:
        # gitleaks exits 1 both for found leaks and for usage errors (e.g. versions without `dir`);
        # only a written report tells them apart.
        proc = _run(
            [gitleaks_bin, "dir", inv.repo_root, "--report-format", "json", "--report-path", rep_path, "--no-banner", "--redact"],
            GITLEAKS_TIMEOUT_S,
            (0, 1),
        )
        if not os.path.isfile(rep_path) or not os.path.getsize(rep_path):
            if proc.returncode == 1:
                detail = proc.stderr.strip().splitlines()[-1][:200] if proc.stderr.strip() else "no report written"
                raise ScannerError(f"exit code 1 without a report: {detail}")
            return []
        try:
            with open(rep_path, encoding="utf-8") as rf:
                leaks = json.load(rf)
        except ValueError as exc:
            raise ScannerError("unreadable JSON report") from exc
        if not isinstance(leaks, list) or any(not isinstance(lk, dict) for lk in leaks):
            raise ScannerError("unexpected JSON report")
    finally:
        if os.path.exists(rep_path):
            os.unlink(rep_path)

    findings: list[Finding] = []
    for lk in leaks[:10]:
        raw_file = str(lk.get("File", "."))
        abs_file = os.path.abspath(raw_file) if os.path.isabs(raw_file) else os.path.abspath(os.path.join(inv.repo_root, raw_file))
        fpath = (
            os.path.relpath(abs_file, inv.repo_root).replace("\\", "/")
            if is_within(abs_file, inv.repo_root)
            else raw_file.replace("\\", "/")
        )
        findings.append(
            Finding(
                rule_id="EXT-GITLEAKS",
                title=f"Gitleaks detected secret ({lk.get('RuleID', 'secret')})",
                severity=Severity.CRITICAL,
                category=Category.SECURITY,
                file_path=fpath,
                line=int(lk.get("StartLine") or 1),
                why="Gitleaks matched a high-confidence credential/secret signature.",
                impact="Committed secrets are exposed to collaborators, CI logs, and cloud LLM context windows.",
                remediation="Rotate the secret immediately, remove it from Git history, and reference an environment variable.",
            )
        )
    return findings


def _claude_plugin_validate(claude_bin: str, inv: RepoInventory, rel: str) -> list[Finding]:
    # Exit 1 means the manifest or its contents have errors; 2 means the validator itself failed.
    proc = _run([claude_bin, "plugin", "validate", inv.abs_path(rel), "--json"], CLAUDE_TIMEOUT_S, (0, 1))
    try:
        report = json.loads(proc.stdout)
    except ValueError as exc:
        raise ScannerError(f"unreadable JSON for `{rel}`") from exc
    if not isinstance(report, dict):
        raise ScannerError(f"unexpected JSON for `{rel}`")

    sections = [report.get("manifest")] + list(report.get("contents") or [])
    findings: list[Finding] = []
    for section in sections:
        if not isinstance(section, dict):
            continue
        raw_file = os.path.normpath(os.path.join(inv.repo_root, str(section.get("file") or rel)))
        fpath = (
            os.path.relpath(raw_file, inv.repo_root).replace("\\", "/") if is_within(raw_file, inv.repo_root) else rel
        )
        for key, severity in (("errors", Severity.MEDIUM), ("warnings", Severity.LOW)):
            for issue in section.get(key) or []:
                if not isinstance(issue, dict):
                    continue
                field_path = str(issue.get("path") or "")
                message = str(issue.get("message") or "no message")
                findings.append(
                    Finding(
                        rule_id="EXT-CLAUDE-PLUGIN",
                        title=f"`claude plugin validate` reports {'an error' if key == 'errors' else 'a warning'}"
                        + (f" at `{field_path}`" if field_path else ""),
                        severity=severity,
                        category=Category.HOOKS_CONFIG,
                        file_path=fpath,
                        line=None,
                        why=message,
                        impact=(
                            "Claude Code refuses to load a plugin or marketplace whose manifest has errors."
                            if key == "errors"
                            else "Claude Code loads it, but ignores or guesses at what the warning names."
                        ),
                        remediation=f"Fix it, then check again with `claude plugin validate {fpath}`.",
                    )
                )
    if proc.returncode == 1 and not findings:
        raise ScannerError(f"reported a failure for `{rel}` without errors agent-audit could read")
    return findings


_DOCTOR_WARNINGS = re.compile(r"^\d+ warnings? found\s*$")
_DOCTOR_CLEAN = re.compile(r"^no .*issues found\.?\s*$", re.IGNORECASE)
DOCTOR_UNREAD = "agent-audit could not read its output; run `claude doctor` to see it."


def _claude_doctor(claude_bin: str, cwd: str) -> list[str]:
    """Warnings from `claude doctor`, which checks this machine's install and the settings it can read from `cwd`.

    Its text output has no documented format, so output this does not recognise is passed on as "run it
    yourself" rather than read as a clean result.
    """
    proc = _run([claude_bin, "doctor"], CLAUDE_TIMEOUT_S, (0,), cwd=cwd)
    lines = proc.stdout.splitlines()
    start = next((i for i, ln in enumerate(lines) if _DOCTOR_WARNINGS.match(ln.strip())), None)
    if start is None:
        return [] if any(_DOCTOR_CLEAN.match(ln.strip()) for ln in lines) else [DOCTOR_UNREAD]
    notes: list[str] = []
    for ln in lines[start + 1:]:
        stripped = ln.strip()
        if not stripped:
            continue
        if stripped.startswith("- "):
            notes.append(stripped[2:])
        elif stripped.startswith("Fix:") and notes:
            notes[-1] += f" ({stripped})"
        else:
            break
    return notes or [DOCTOR_UNREAD]
