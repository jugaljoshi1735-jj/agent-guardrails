from __future__ import annotations

import os
import re
import stat
import tempfile
from agent_audit.models import AuditResult, FixAction

INVISIBLE_UNICODE_RE = re.compile(
    r"[\u200b-\u200f\u202a-\u202e\u2060\u2066-\u2069\ufeff]"
)

DEFAULT_AI_IGNORE_PATTERNS = [
    ".env",
    ".env.*",
    "!.env.example",
    "!.env.sample",
    "!.env.template",
    "*.pem",
    "*.key",
    "*.p12",
    "*.pfx",
    "*.keystore",
    "secrets.*",
    "credentials.*",
]


def collect_unique_fixes(result: AuditResult) -> list[FixAction]:
    seen: set[tuple[str, str]] = set()
    fixes: list[FixAction] = []
    for f in result.findings:
        if f.fix is None:
            continue
        key = (f.fix.kind, f.fix.target_path)
        if key not in seen:
            seen.add(key)
            fixes.append(f.fix)
    return fixes


def format_dry_run_plan(fixes: list[FixAction]) -> str:
    if not fixes:
        return "No safe mechanical auto-fixes applicable."
    lines = [
        "Safe Auto-Fix Dry-Run Plan (no files modified; pass `--fix --apply` to execute):",
    ]
    for idx, fx in enumerate(fixes, start=1):
        lines.append(f"  {idx}. [{fx.kind}] `{fx.target_path}` — {fx.description}")
    return "\n".join(lines)


def apply_fixes(repo_root: str, fixes: list[FixAction]) -> list[str]:
    """Execute only deterministic, non-destructive mechanical fixes after explicit --apply approval."""
    root = os.path.abspath(repo_root)
    real_root = os.path.realpath(root)
    applied: list[str] = []

    for fx in fixes:
        raw_path = os.path.abspath(os.path.join(root, fx.target_path))
        if os.path.islink(raw_path):
            raise ValueError(f"Refusing symlink autofix target: {fx.target_path}")
        real_parent = os.path.realpath(os.path.dirname(raw_path))
        full_path = os.path.realpath(raw_path) if os.path.exists(raw_path) else os.path.join(real_parent, os.path.basename(raw_path))
        if not (
            (real_parent == real_root or real_parent.startswith(real_root + os.sep))
            and (full_path == real_root or full_path.startswith(real_root + os.sep))
        ):
            raise ValueError(f"Refusing out-of-repo autofix target: {fx.target_path}")

        if fx.kind == "chmod_exec":
            if os.path.isfile(full_path):
                mode = os.stat(full_path).st_mode
                os.chmod(full_path, mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
                applied.append(f"Marked `{fx.target_path}` executable (+x)")

        elif fx.kind == "strip_invisible_unicode":
            if os.path.isfile(full_path):
                with open(full_path, "r", encoding="utf-8", errors="replace") as f:
                    original = f.read()
                leading_bom = "\ufeff" if original.startswith("\ufeff") else ""
                body = original[1:] if leading_bom else original
                cleaned = leading_bom + INVISIBLE_UNICODE_RE.sub("", body)
                if cleaned != original:
                    _atomic_write(full_path, cleaned)
                    applied.append(f"Stripped hidden zero-width/bidi Unicode characters from `{fx.target_path}`")

        elif fx.kind == "ensure_ai_ignore":
            existing_lines: list[str] = []
            raw = ""
            if os.path.isfile(full_path):
                with open(full_path, "r", encoding="utf-8", errors="replace") as f:
                    raw = f.read()
                existing_lines = [ln.strip() for ln in raw.splitlines()]

            missing = [p for p in DEFAULT_AI_IGNORE_PATTERNS if p not in existing_lines]
            if missing:
                prefix = raw
                if prefix and not prefix.endswith("\n"):
                    prefix += "\n"
                header = "# Added by agent-audit (--fix --apply): protect local secrets from AI context\n"
                new_content = prefix + ("" if not prefix else "\n") + header + "\n".join(missing) + "\n"
                _atomic_write(full_path, new_content)
                applied.append(f"Added {len(missing)} secret-protection ignore patterns to `{fx.target_path}`")

    return applied


def _atomic_write(full_path: str, content: str) -> None:
    parent = os.path.dirname(full_path)
    os.makedirs(parent, exist_ok=True)
    prior_mode = os.stat(full_path).st_mode if os.path.exists(full_path) else None
    fd, tmp_path = tempfile.mkstemp(dir=parent, prefix=".autofix.", suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as out:
            out.write(content)
        if prior_mode is not None:
            os.chmod(tmp_path, prior_mode)
        os.replace(tmp_path, full_path)
    except Exception:
        if os.path.exists(tmp_path):
            os.unlink(tmp_path)
        raise
