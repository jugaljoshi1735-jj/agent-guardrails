from __future__ import annotations

import datetime
import json
import os
import re
import shutil
import stat
import tempfile
from agent_audit.discovery import is_within, json_value_line
from agent_audit.models import AuditResult, FixAction
from agent_audit.report import hide_home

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


PRUNE_PERMISSIONS = "prune_dangerous_permissions"
MAX_ENTRY_DISPLAY = 120


def collect_unique_fixes(result: AuditResult) -> list[FixAction]:
    """One fix per (kind, file); permission removals from several findings merge into one edit of that file."""
    by_key: dict[tuple[str, str], FixAction] = {}
    for f in result.findings:
        if f.fix is None:
            continue
        key = (f.fix.kind, f.fix.target_path)
        if key not in by_key:
            by_key[key] = FixAction(
                fix_id=f.fix.fix_id,
                description=f.fix.description,
                kind=f.fix.kind,
                target_path=f.fix.target_path,
                payload={k: list(v) if isinstance(v, list) else v for k, v in f.fix.payload.items()},
            )
        elif f.fix.kind == PRUNE_PERMISSIONS:
            merged = by_key[key].payload.setdefault("entries", [])
            merged.extend(e for e in f.fix.payload.get("entries", []) if e not in merged)
    return list(by_key.values())


MAX_UNICODE_DETAIL_LINES = 10


def format_dry_run_plan(repo_root: str, fixes: list[FixAction]) -> str:
    if not fixes:
        return "No safe mechanical auto-fixes applicable."
    lines = [
        "Safe Auto-Fix Dry-Run Plan (no files modified; pass `--fix --apply` to execute):",
    ]
    root = os.path.abspath(repo_root)
    for idx, fx in enumerate(fixes, start=1):
        lines.append(f"  {idx}. [{fx.kind}] `{fx.target_path}` — {fx.description}")
        lines.extend(f"       {d}" for d in describe_fix(root, fx))
    return "\n".join(lines)


def _resolve_target(root: str, fx: FixAction) -> str:
    real_root = os.path.realpath(root)
    raw_path = os.path.abspath(os.path.join(root, fx.target_path))
    if os.path.islink(raw_path):
        raise ValueError(f"Refusing symlink autofix target: {fx.target_path}")
    real_parent = os.path.realpath(os.path.dirname(raw_path))
    full_path = os.path.realpath(raw_path) if os.path.exists(raw_path) else os.path.join(real_parent, os.path.basename(raw_path))
    if not (is_within(real_parent, real_root) and is_within(full_path, real_root)):
        raise ValueError(f"Refusing out-of-repo autofix target: {fx.target_path}")
    return full_path


def _read_text(full_path: str) -> str:
    with open(full_path, "r", encoding="utf-8", errors="replace") as f:
        return f.read()


def _missing_ignore_patterns(full_path: str) -> list[str]:
    existing = [ln.strip() for ln in _read_text(full_path).splitlines()] if os.path.isfile(full_path) else []
    return [p for p in DEFAULT_AI_IGNORE_PATTERNS if p not in existing]


def _strip_invisible(text: str) -> str:
    # A leading BOM is a legitimate encoding marker; only BOMs elsewhere are hidden content.
    leading_bom = "\ufeff" if text.startswith("\ufeff") else ""
    body = text[1:] if leading_bom else text
    return leading_bom + INVISIBLE_UNICODE_RE.sub("", body)


def _load_settings(full_path: str) -> tuple[str, dict] | None:
    if not os.path.isfile(full_path):
        return None
    text = _read_text(full_path)
    try:
        data = json.loads(text)
    except ValueError:
        return None
    return (text, data) if isinstance(data, dict) else None


def _present_entries(data: dict, fx: FixAction) -> list[str]:
    perms = data.get("permissions")
    allow = perms.get("allow") if isinstance(perms, dict) else None
    if not isinstance(allow, list):
        return []
    return [e for e in fx.payload.get("entries", []) if e in allow]


def _display_entry(entry: str) -> str:
    shown = hide_home(json.dumps(entry, ensure_ascii=False))
    return shown if len(shown) <= MAX_ENTRY_DISPLAY else shown[: MAX_ENTRY_DISPLAY - 1] + "…"


def describe_fix(root: str, fx: FixAction) -> list[str]:
    """What the fix changes, read-only. Hidden characters are named by code point, never printed."""
    try:
        full_path = _resolve_target(root, fx)
    except ValueError as exc:
        return [f"skipped: {exc}"]
    if fx.kind == "chmod_exec":
        if not os.path.isfile(full_path):
            return []
        mode = stat.S_IMODE(os.stat(full_path).st_mode)
        return [f"mode {mode:04o} -> {mode | 0o111:04o}"]

    if fx.kind == "strip_invisible_unicode":
        if not os.path.isfile(full_path):
            return []
        details = []
        for lineno, line in enumerate(_read_text(full_path).split("\n"), start=1):
            body = line[1:] if lineno == 1 and line.startswith("\ufeff") else line
            codes = sorted({f"U+{ord(ch):04X}" for ch in INVISIBLE_UNICODE_RE.findall(body)})
            if codes:
                details.append(f"line {lineno}: {', '.join(codes)}")
        if len(details) > MAX_UNICODE_DETAIL_LINES:
            extra = len(details) - MAX_UNICODE_DETAIL_LINES
            details = details[:MAX_UNICODE_DETAIL_LINES] + [f"… {extra} more lines"]
        return details

    if fx.kind == "ensure_ai_ignore":
        missing = _missing_ignore_patterns(full_path)
        if not missing:
            return []
        state = "new file" if not os.path.isfile(full_path) else "append"
        return [f"{state}, {len(missing)} lines:"] + [f"+ {p}" for p in missing]

    if fx.kind == PRUNE_PERMISSIONS:
        loaded = _load_settings(full_path)
        if loaded is None:
            return ["skipped: not valid JSON"] if os.path.isfile(full_path) else []
        text, data = loaded
        return [f"line {json_value_line(text, e, after_key='allow')}: - {_display_entry(e)}" for e in _present_entries(data, fx)]

    return []


def apply_fixes(repo_root: str, fixes: list[FixAction]) -> list[tuple[str, list[str]]]:
    """Execute only deterministic, non-destructive mechanical fixes after explicit --apply approval.

    Returns one (summary, detail lines) pair per change made.
    """
    root = os.path.abspath(repo_root)
    applied: list[tuple[str, list[str]]] = []

    for fx in fixes:
        full_path = _resolve_target(root, fx)
        details = describe_fix(root, fx)

        if fx.kind == "chmod_exec":
            if os.path.isfile(full_path):
                mode = os.stat(full_path).st_mode
                os.chmod(full_path, mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
                applied.append((f"Marked `{fx.target_path}` executable (+x)", details))

        elif fx.kind == "strip_invisible_unicode":
            if os.path.isfile(full_path):
                original = _read_text(full_path)
                cleaned = _strip_invisible(original)
                if cleaned != original:
                    _atomic_write(full_path, cleaned)
                    applied.append((f"Stripped hidden zero-width/bidi Unicode characters from `{fx.target_path}`", details))

        elif fx.kind == "ensure_ai_ignore":
            missing = _missing_ignore_patterns(full_path)
            if missing:
                prefix = _read_text(full_path) if os.path.isfile(full_path) else ""
                if prefix and not prefix.endswith("\n"):
                    prefix += "\n"
                header = "# Added by agent-audit (--fix --apply): keep local secrets out of the agent's context\n"
                new_content = prefix + ("" if not prefix else "\n") + header + "\n".join(missing) + "\n"
                _atomic_write(full_path, new_content)
                applied.append((f"Added {len(missing)} secret-protection ignore patterns to `{fx.target_path}`", details))

        elif fx.kind == PRUNE_PERMISSIONS:
            loaded = _load_settings(full_path)
            if loaded is None:
                continue
            _, data = loaded
            present = _present_entries(data, fx)
            if not present:
                continue
            backup = _backup_path(full_path)
            shutil.copy2(full_path, backup)
            data["permissions"]["allow"] = [e for e in data["permissions"]["allow"] if e not in present]
            _atomic_write(full_path, json.dumps(data, indent=2, ensure_ascii=False) + "\n")
            backup_rel = fx.target_path + backup[len(full_path):]
            applied.append(
                (
                    f"Removed {len(present)} HIGH-risk permission rule{'s' if len(present) != 1 else ''} from `{fx.target_path}`",
                    [f"backup: {backup_rel}", *details],
                )
            )

    return applied


def _backup_path(full_path: str) -> str:
    stamp = datetime.datetime.now().strftime("%Y%m%d%H%M%S")
    candidate = f"{full_path}.bak.{stamp}"
    n = 1
    while os.path.exists(candidate):
        candidate = f"{full_path}.bak.{stamp}-{n}"
        n += 1
    return candidate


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
