from __future__ import annotations

import json
import os
import shutil
import subprocess
import tempfile
from agent_audit.discovery import RepoInventory
from agent_audit.models import Category, Finding, Severity

SHELLCHECK_TIMEOUT_S = 30
# Repo-wide `gitleaks dir` on large monorepos routinely needs more than a few seconds.
GITLEAKS_TIMEOUT_S = 120


class ScannerError(Exception):
    pass


def run_optional_external_scanners(
    inv: RepoInventory,
) -> tuple[list[Finding], list[str], list[tuple[str, str]]]:
    """Delegate to OSS scanners on PATH; a scanner counts as run only if it finished."""
    findings: list[Finding] = []
    executed: list[str] = []
    failed: list[tuple[str, str]] = []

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

    return findings, executed, failed


def _run(cmd: list[str], timeout: int, ok_codes: tuple[int, ...]) -> subprocess.CompletedProcess[str]:
    try:
        proc = subprocess.run(cmd, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=timeout)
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
    try:
        issues = json.loads(proc.stdout) if proc.stdout.strip() else []
    except ValueError as exc:
        raise ScannerError(f"unreadable output for `{rel}`") from exc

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
        if not os.path.getsize(rep_path):
            if proc.returncode == 1:
                detail = proc.stderr.strip().splitlines()[-1][:200] if proc.stderr.strip() else "no report written"
                raise ScannerError(f"exit code 1 without a report: {detail}")
            return []
        try:
            with open(rep_path, encoding="utf-8") as rf:
                leaks = json.load(rf)
        except ValueError as exc:
            raise ScannerError("unreadable JSON report") from exc
    finally:
        if os.path.exists(rep_path):
            os.unlink(rep_path)

    findings: list[Finding] = []
    for lk in leaks[:10] if isinstance(leaks, list) else []:
        fpath = str(lk.get("File", ".")).replace("\\", "/")
        if fpath.startswith(inv.repo_root):
            fpath = os.path.relpath(fpath, inv.repo_root).replace("\\", "/")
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
