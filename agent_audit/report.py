from __future__ import annotations

from dataclasses import asdict
import json
import os
import re
import shlex
from agent_audit import __version__
from agent_audit.discovery import git_ignores
from agent_audit.models import AuditResult, Category, Finding, Severity


def render_markdown(result: AuditResult) -> str:
    if result.scope == "user":
        return _render_user_markdown(result)
    repo_name = os.path.basename(os.path.abspath(result.repo_root)) or result.repo_root
    crit = sum(1 for f in result.findings if f.severity == Severity.CRITICAL)
    high = sum(1 for f in result.findings if f.severity == Severity.HIGH)
    med = sum(1 for f in result.findings if f.severity == Severity.MEDIUM)
    low = sum(1 for f in result.findings if f.severity == Severity.LOW)
    fixable = sum(1 for f in result.findings if f.fix is not None)

    ecosystems = ", ".join(result.ecosystems_detected) if result.ecosystems_detected else "None detected"

    lines: list[str] = [
        f"# Agentic Environment Audit Report — `{repo_name}`",
        "",
        f"- **Overall Score:** **{result.overall_score}/100** (Grade: **{result.grade}**)",
        f"- **Agent Ecosystems Detected:** {ecosystems}",
        f"- **Agent Files Inspected:** `{result.discovered_files_count}`",
        f"- **External Scanners:** {external_scanner_summary(result)}",
        f"- **Findings:** `{crit}` Critical · `{high}` High · `{med}` Medium · `{low}` Low (`{fixable}` safe auto-fixable)",
        "",
        "## 1. Pillar Scores",
        "",
        "| Pillar | Weight | Score | Status |",
        "| :--- | :---: | :---: | :--- |",
    ]

    weights = {
        Category.SECURITY: "35%",
        Category.TOKEN_EFFICIENCY: "25%",
        Category.HOOKS_CONFIG: "20%",
        Category.ENGINEERING_DISCIPLINE: "20%",
    }
    for cat in (
        Category.SECURITY,
        Category.TOKEN_EFFICIENCY,
        Category.HOOKS_CONFIG,
        Category.ENGINEERING_DISCIPLINE,
    ):
        sc = result.category_scores[cat]
        status = "Healthy" if sc >= 85 else ("Needs Attention" if sc >= 65 else "At Risk")
        lines.append(f"| **{cat.title}** | {weights[cat]} | **{sc}/100** | {status} |")

    tb = result.token_breakdown
    lines.extend(
        [
            "",
            "## 2. Per-Turn Token & Context Economics",
            "",
            f"- **Estimated Always-On Turn Tax:** **`~{tb.total_always_on_tokens:,}` tokens / turn**",
            f"  - Always-on instruction & un-scoped rule files: `~{sum(t for _, _, t in tb.always_on_files):,}` tokens",
            f"  - Skill frontmatter catalog (`name` + `description`): `~{tb.skill_catalog_tokens:,}` tokens",
            f"  - Configured MCP servers (`{tb.mcp_server_count}`): `~{tb.mcp_estimated_tokens:,}` schema tokens",
        ]
    )

    if tb.always_on_files:
        lines.extend(
            [
                "",
                "| Always-On File | Lines | Est. Tokens / Turn |",
                "| :--- | ---: | ---: |",
            ]
        )
        for path, lcount, toks in sorted(tb.always_on_files, key=lambda x: -x[2]):
            lines.append(f"| `{path}` | {lcount:,} | ~{toks:,} |")

    lines.extend(["", "## 3. Diagnostic Findings", ""])
    if not result.findings:
        lines.append("No issues detected across security, token efficiency, hooks, or engineering discipline.")
        lines.extend(_render_doctor_notes(result))
    else:
        lines.extend(_render_findings(result))
        lines.extend(_render_doctor_notes(result))
        lines.extend(render_next_steps(result, section=4))

    return "\n".join(lines).rstrip() + "\n"


def _render_user_markdown(result: AuditResult) -> str:
    counts = " · ".join(
        f"`{sum(1 for f in result.findings if f.severity == sev)}` {sev.label.title()}"
        for sev in (Severity.CRITICAL, Severity.HIGH, Severity.MEDIUM, Severity.LOW)
    )
    tools = ", ".join(result.ecosystems_detected) if result.ecosystems_detected else "None detected"
    lines = [
        "# Agent settings audit — your user settings (`~`)",
        "",
        "- **Scope:** user-wide files under `~/.claude` and `~/.cursor` (plus `~/.claude.json` for MCP servers); "
        "repositories are not read. Nothing is changed.",
        f"- **Agent tools found:** {tools}",
        f"- **Files read:** `{result.discovered_files_count}`",
        f"- **Findings:** {counts}",
        *([f"- **External tools:** {external_scanner_summary(result)}"] if result.external_tools_run or result.external_tools_failed else []),
        "",
        "## 1. Diagnostic Findings",
        "",
    ]
    if not result.findings:
        lines.append("No issues detected in your user-wide agent settings.")
        lines.extend(_render_doctor_notes(result))
    else:
        lines.extend(_render_findings(result))
        lines.extend(_render_doctor_notes(result))
        lines.extend(render_next_steps(result, section=2))
    return "\n".join(lines).rstrip() + "\n"


def _render_findings(result: AuditResult) -> list[str]:
    ordered = sorted(result.findings, key=lambda f: (-f.severity.rank, f.category.value, f.file_path, f.line or 0))
    lines: list[str] = []
    for idx, block in enumerate(_blocks(ordered), start=1):
        lines.extend(hide_home(ln) for ln in _render_block(idx, block))
    return lines


def _blocks(ordered: list[Finding]) -> list[list[Finding]]:
    """One block per finding, except that findings sharing a group, rule, severity and file share one block."""
    blocks: list[list[Finding]] = []
    by_key: dict[tuple[object, ...], list[Finding]] = {}
    for f in ordered:
        if f.group is None:
            blocks.append([f])
            continue
        key = (f.rule_id, f.severity, f.file_path, f.group)
        if key not in by_key:
            by_key[key] = []
            blocks.append(by_key[key])
        by_key[key].append(f)
    return blocks


def _cell(text: str) -> str:
    return text.replace("|", "\\|")


def _render_block(idx: int, block: list[Finding]) -> list[str]:
    f = block[0]
    fix_badge = " `[Safe Auto-Fix Available]`" if any(x.fix for x in block) else ""
    if len(block) == 1 or f.group is None:
        return [
            f"### {idx}. [{f.severity.label}] `{f.rule_id}` — {f.title}{fix_badge}",
            f"- **Location:** `{f.location()}` · **Category:** {f.category.title}",
            f"- **Why this is a problem:** {f.why}",
            f"- **Impact:** {f.impact}",
            f"- **How to fix:** {f.remediation}",
            "",
        ]
    g = f.group
    lines = [
        f"### {idx}. [{f.severity.label}] `{f.rule_id}` — {len(block)} {g.title}{fix_badge}",
        f"- **Location:** `{f.file_path}` · **Category:** {f.category.title}",
        f"- **Why this is a problem:** {g.why}",
        f"- **Impact:** {g.impact}",
        f"- **How to fix:** {g.remediation}",
        "",
        "| Line | " + " | ".join(g.columns) + " |",
        "| ---: | " + " | ".join(":---" for _ in g.columns) + " |",
    ]
    lines.extend(f"| {x.line or ''} | " + " | ".join(_cell(c) for c in x.row) + " |" for x in block)
    lines.append("")
    return lines


def _render_doctor_notes(result: AuditResult) -> list[str]:
    if "claude doctor" not in result.external_tools_run:
        return []
    lines = ["", "### Reported by `claude doctor` (this machine's Claude Code install; not scored)", ""]
    if result.provider_notes:
        lines.extend(f"- {hide_home(note)}" for note in result.provider_notes)
    else:
        lines.append("No issues found.")
    lines.append("")
    return lines


def hide_home(text: str) -> str:
    """Show the user's home folder as `~`, so a report pasted into a ticket or chat does not carry their username."""
    home = os.path.expanduser("~").rstrip("/")
    if not home:
        return text
    # A leading extra `/` is Claude Code's absolute-path form (`Read(//Users/name/**)`), which becomes `Read(~/**)`.
    return re.sub(r"(?<![\w.-])/?" + re.escape(home) + r"(?![\w.-])", "~", text)


# Findings that `install.sh --project` resolves: it adds the pre-stop check, the plugin with its review
# skills, and deny rules for `.env` and destructive git commands.
INSTALLER_RESOLVES = ("ENG-002", "ENG-003", "ENG-004", "SEC-007")
USER_INSTALLER_RESOLVES = ("SEC-014",)
INSTALLER_SHARED_FILES = (".claude/settings.json", ".cursor/rules/agent-guardrails.mdc")


def _repo_arg(repo_root: str) -> str:
    root = os.path.abspath(repo_root)
    cwd = os.getcwd()
    if root == cwd:
        return "."
    home = os.path.expanduser("~")
    if home and home != "/" and root == home:
        return "~"
    if home and home != "/" and root.startswith(home + os.sep):
        # `~` expands only unquoted, so only the rest of the path is quoted: `~/'my repo'`.
        return "~/" + shlex.quote(root[len(home) + 1:])
    return shlex.quote(root)


def _cursorignore_protects_env(repo_root: str) -> bool:
    path = os.path.join(repo_root, ".cursorignore")
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return ".env" in f.read()
    except OSError:
        return False


def render_next_steps(result: AuditResult, section: int) -> list[str]:
    if result.scope == "user":
        return _render_user_next_steps(result, section)
    repo = _repo_arg(result.repo_root)
    fixable = [f for f in result.findings if f.fix is not None]
    by_installer = [f for f in result.findings if f.rule_id in INSTALLER_RESOLVES and f.fix is None]
    installer = sorted({f.rule_id for f in by_installer})
    manual: dict[str, int] = {}
    for f in result.findings:
        if f.fix is None and f not in by_installer:
            manual[f.rule_id] = manual.get(f.rule_id, 0) + 1

    steps: list[str] = []
    if installer:
        cd = "" if repo == "." else f"cd {repo} && "
        step = (
            f"`{cd}bash ~/.agent-guardrails/scripts/install.sh --project .`: adds the pre-stop check, the "
            f"agent-guardrails plugin and deny rules for `.env` and destructive git ({', '.join(installer)}). "
        )
        ignored = [rel for rel in INSTALLER_SHARED_FILES if git_ignores(result.repo_root, rel)]
        if ignored:
            step += (
                f"`.gitignore` excludes {' and '.join(f'`{rel}`' for rel in ignored)}, so these files apply only on this machine "
                "until you add them with `git add -f` (the installer prints the command)."
            )
        else:
            step += "Commit the files it adds to share them."
        step += " Once committed, `.claude/settings.json` turns the agent-guardrails plugin on for everyone who opens the repo in Claude Code."
        if not _cursorignore_protects_env(result.repo_root):
            step += (
                " It also adds a Cursor rule, and Cursor does not read Claude Code's deny rules: "
                f"run `agent-audit {repo} --fix --apply` afterwards to write `.cursorignore`."
            )
        steps.append(step)
    if fixable:
        steps.append(
            f"`agent-audit {repo} --fix` to preview, then `agent-audit {repo} --fix --apply`: "
            f"fixes {len(fixable)} finding{'s' if len(fixable) != 1 else ''} (files it edits are backed up or only appended to)."
        )
    if manual:
        listed = ", ".join(f"{rid} ×{n}" if n > 1 else rid for rid, n in sorted(manual.items()))
        steps.append(f"Review by hand: {listed}.")
    steps.extend(_provider_step(result))
    return _numbered_steps(steps, section)


# Each tool's own check commands, worded from its docs. agent-audit points to them instead of repeating
# their checks, several of which (such as `/doctor prompt-audit`) need the model to judge the text.
PROVIDER_CHECKS = (
    (
        "Claude Code",
        "Claude Code: `/doctor` in a session checks your setup; `/doctor prompt-audit` (2.1.283 or later) has Claude "
        "review your instruction files for outdated guidance, references to files or commands that don't exist, "
        "and files that contradict each other; if the project calls the Claude API itself, `/claude-api prompt-audit` "
        "and `/claude-api harness-audit` (2.1.335 or later) review its prompts and agent loop",
        "https://code.claude.com/docs/en/memory#audit-your-instruction-files",
    ),
    (
        "OpenAI Codex / Universal AGENTS.md",
        "Codex: `codex doctor` checks its install, config and auth; `/debug-config` in a session shows which config "
        "layer set each value",
        "https://developers.openai.com/codex/cli/slash-commands",
    ),
    (
        "Gemini CLI / Antigravity",
        "Gemini CLI: `/memory list` in a session lists the `GEMINI.md` files it loads",
        "https://geminicli.com/docs/reference/commands",
    ),
    (
        "GitHub Copilot",
        "GitHub Copilot CLI: `copilot instruction list` lists the instruction files it finds for this folder",
        "https://docs.github.com/en/copilot/reference/cli-command-reference",
    ),
)


def _provider_step(result: AuditResult) -> list[str]:
    found = [(text, url) for eco, text, url in PROVIDER_CHECKS if eco in result.ecosystems_detected]
    if not found:
        return []
    bullets = "".join(f"\n   - {text} ([docs]({url}))." for text, url in found)
    return [f"Check with each tool's own commands, which this audit does not repeat:{bullets}"]


def _numbered_steps(steps: list[str], section: int) -> list[str]:
    if not steps:
        return []
    return [f"## {section}. Next steps", "", *[f"{i}. {step}" for i, step in enumerate(steps, start=1)], ""]


def _render_user_next_steps(result: AuditResult, section: int) -> list[str]:
    steps: list[str] = []
    if any(f.rule_id in USER_INSTALLER_RESOLVES for f in result.findings):
        steps.append(
            "`bash ~/.agent-guardrails/scripts/install.sh`: installs the agent-guardrails plugin, whose hook keeps Claude Code "
            "out of `.env` and key files, and the same guard as a Cursor `beforeReadFile` hook (SEC-014)."
        )
    manual: dict[str, int] = {}
    for f in result.findings:
        if f.rule_id not in USER_INSTALLER_RESOLVES:
            manual[f.rule_id] = manual.get(f.rule_id, 0) + 1
    if manual:
        listed = ", ".join(f"{rid} ×{n}" if n > 1 else rid for rid, n in sorted(manual.items()))
        steps.append(f"Edit by hand (`--user` never changes your files): {listed}.")
    steps.extend(_provider_step(result))
    return _numbered_steps(steps, section)


def external_scanner_summary(result: AuditResult) -> str:
    parts = [f"{name} (ran)" for name in result.external_tools_run]
    parts += [f"{name} (did not finish: {reason})" for name, reason in result.external_tools_failed]
    return ", ".join(parts) if parts else "none (built-in checks only)"


def render_json(result: AuditResult) -> str:
    shown = hide_home if result.scope == "user" else (lambda text: text)
    payload = {
        "version": __version__,
        "scope": result.scope,
        "repo_root": shown(result.repo_root),
        "overall_score": result.overall_score,
        "grade": result.grade,
        "ecosystems_detected": result.ecosystems_detected,
        "discovered_files_count": result.discovered_files_count,
        "external_tools_run": result.external_tools_run,
        "external_tools_failed": [{"tool": name, "reason": reason} for name, reason in result.external_tools_failed],
        "provider_notes": [{"tool": "claude doctor", "message": hide_home(note)} for note in result.provider_notes],
        "category_scores": {k.value: v for k, v in result.category_scores.items()},
        "token_breakdown": asdict(result.token_breakdown),
        "findings": [
            {
                "rule_id": f.rule_id,
                "title": shown(f.title),
                "severity": f.severity.value,
                "category": f.category.value,
                "file_path": shown(f.file_path),
                "line": f.line,
                "why": shown(f.why),
                "impact": f.impact,
                "remediation": shown(f.remediation),
                "auto_fixable": f.fix is not None,
            }
            for f in sorted(result.findings, key=lambda x: (-x.severity.rank, x.rule_id))
        ],
    }
    return json.dumps(payload, indent=2) + "\n"


def render_sarif(result: AuditResult) -> str:
    shown = hide_home if result.scope == "user" else (lambda text: text)
    rules_map: dict[str, dict[str, object]] = {}
    sarif_results: list[dict[str, object]] = []

    for f in result.findings:
        if f.rule_id not in rules_map:
            rules_map[f.rule_id] = {
                "id": f.rule_id,
                "shortDescription": {"text": shown(f.title)},
                "fullDescription": {"text": shown(f.why)},
                "help": {"text": shown(f"{f.remediation}\nImpact: {f.impact}")},
                "defaultConfiguration": {"level": f.severity.sarif_level},
                "properties": {"category": f.category.value, "severity": f.severity.value},
            }

        uri = shown(f.file_path) if f.file_path != "." else "AGENTS.md"
        region = {"startLine": max(1, f.line or 1)}
        sarif_results.append(
            {
                "ruleId": f.rule_id,
                "level": f.severity.sarif_level,
                "message": {"text": shown(f"{f.title}: {f.why} Fix: {f.remediation}")},
                "locations": [
                    {
                        "physicalLocation": {
                            "artifactLocation": {"uri": uri},
                            "region": region,
                        }
                    }
                ],
            }
        )

    run_entry: dict[str, object] = {
        "tool": {
            "driver": {
                "name": "agent-audit",
                "version": __version__,
                "informationUri": "https://github.com/jugaljoshi1735-jj/agent-guardrails",
                "rules": list(rules_map.values()),
            }
        },
        "results": sarif_results,
    }
    if result.external_tools_failed:
        run_entry["invocations"] = [
            {
                "executionSuccessful": False,
                "toolExecutionNotifications": [
                    {
                        "level": "error",
                        "message": {"text": f"External scanner `{name}` did not finish: {reason}"},
                    }
                    for name, reason in result.external_tools_failed
                ],
            }
        ]

    sarif = {
        "$schema": "https://json.schemastore.org/sarif-2.1.0.json",
        "version": "2.1.0",
        "runs": [run_entry],
    }
    return json.dumps(sarif, indent=2) + "\n"
