from __future__ import annotations

import json
import os
import shutil
import subprocess
import tempfile
from agent_audit.discovery import RepoInventory
from agent_audit.models import Category, Finding, Severity


def run_optional_external_scanners(inv: RepoInventory) -> tuple[list[Finding], list[str]]:
    """Delegate to battle-tested OSS scanners (shellcheck, gitleaks) when installed on PATH."""
    findings: list[Finding] = []
    executed: list[str] = []

    # 1. ShellCheck on discovered hook shell scripts
    shellcheck_bin = shutil.which("shellcheck")
    sh_scripts = [p for p in inv.hook_scripts if p.endswith(".sh") and os.path.isfile(inv.abs_path(p))]
    if shellcheck_bin and sh_scripts:
        executed.append("shellcheck")
        for rel in sh_scripts:
            try:
                proc = subprocess.run(
                    [shellcheck_bin, "-f", "json", "-S", "warning", inv.abs_path(rel)],
                    stdin=subprocess.DEVNULL,
                    capture_output=True,
                    text=True,
                    timeout=10,
                )
                issues = json.loads(proc.stdout) if proc.stdout.strip() else []
                for item in issues[:5]:
                    lvl = str(item.get("level", "warning"))
                    sev = Severity.HIGH if lvl == "error" else Severity.MEDIUM
                    code = item.get("code", "SC")
                    msg = item.get("message", "ShellCheck warning")
                    line = int(item.get("line") or 1)
                    findings.append(
                        Finding(
                            rule_id=f"EXT-SC{code}",
                            title=f"ShellCheck SC{code} in hook script",
                            severity=sev,
                            category=Category.HOOKS_CONFIG,
                            file_path=rel,
                            line=line,
                            why=msg,
                            impact="Shell quoting or syntax defects in agent hooks can cause silent hook failures or command injection.",
                            remediation=f"Fix ShellCheck SC{code} at `{rel}:{line}`.",
                        )
                    )
            except Exception:
                pass

    # 2. Gitleaks on discovered agent config files (working tree, non-git-history dir scan)
    gitleaks_bin = shutil.which("gitleaks")
    if gitleaks_bin and inv.all_agent_files:
        executed.append("gitleaks")
        with tempfile.NamedTemporaryFile(suffix=".json", delete=False) as tf:
            rep_path = tf.name
        try:
            subprocess.run(
                [
                    gitleaks_bin,
                    "dir",
                    inv.repo_root,
                    "--report-format",
                    "json",
                    "--report-path",
                    rep_path,
                    "--no-banner",
                    "--redact",
                ],
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                timeout=15,
            )
            if os.path.isfile(rep_path) and os.path.getsize(rep_path) > 0:
                with open(rep_path, encoding="utf-8") as rf:
                    leaks = json.load(rf)
                if isinstance(leaks, list):
                    for lk in leaks[:10]:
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
        except Exception:
            pass
        finally:
            if os.path.exists(rep_path):
                os.unlink(rep_path)

    return findings, executed
