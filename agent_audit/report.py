from __future__ import annotations

from dataclasses import asdict
import json
import os
import shlex
from agent_audit import __version__
from agent_audit.models import AuditResult, Category, Severity


def render_markdown(result: AuditResult) -> str:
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
    else:
        ordered = sorted(result.findings, key=lambda f: (-f.severity.rank, f.category.value, f.file_path, f.line or 0))
        for idx, f in enumerate(ordered, start=1):
            fix_badge = " `[Safe Auto-Fix Available]`" if f.fix else ""
            lines.extend(
                [
                    f"### {idx}. [{f.severity.label}] `{f.rule_id}` — {f.title}{fix_badge}",
                    f"- **Location:** `{f.location()}` · **Category:** {f.category.title}",
                    f"- **Why this is a problem:** {f.why}",
                    f"- **Impact:** {f.impact}",
                    f"- **How to fix:** {f.remediation}",
                    "",
                ]
            )
        lines.extend(render_next_steps(result))

    return "\n".join(lines).rstrip() + "\n"


# Findings that `install.sh --project` resolves: it adds the pre-stop check, the plugin with its review
# skills, and deny rules for `.env` and destructive git commands.
INSTALLER_RESOLVES = ("ENG-002", "ENG-003", "ENG-004", "SEC-007")


def _repo_arg(repo_root: str) -> str:
    root = os.path.abspath(repo_root)
    cwd = os.getcwd()
    if root == cwd:
        return "."
    home = os.path.expanduser("~")
    if home and home != "/" and root.startswith(home + os.sep):
        short = "~" + root[len(home):]
        # `~` expands only unquoted, so the short form is used only when it needs no quoting.
        if shlex.quote(short[1:]) == short[1:]:
            return short
    return shlex.quote(root)


def _cursorignore_protects_env(repo_root: str) -> bool:
    path = os.path.join(repo_root, ".cursorignore")
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return ".env" in f.read()
    except OSError:
        return False


def render_next_steps(result: AuditResult) -> list[str]:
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
            f"agent-guardrails plugin and deny rules for `.env` and destructive git ({', '.join(installer)}). Commit the files it adds."
        )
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
    if not steps:
        return []
    return ["## 4. Next steps", "", *[f"{i}. {step}" for i, step in enumerate(steps, start=1)], ""]


def external_scanner_summary(result: AuditResult) -> str:
    parts = [f"{name} (ran)" for name in result.external_tools_run]
    parts += [f"{name} (did not finish: {reason})" for name, reason in result.external_tools_failed]
    return ", ".join(parts) if parts else "none (built-in checks only)"


def render_json(result: AuditResult) -> str:
    payload = {
        "version": __version__,
        "repo_root": result.repo_root,
        "overall_score": result.overall_score,
        "grade": result.grade,
        "ecosystems_detected": result.ecosystems_detected,
        "discovered_files_count": result.discovered_files_count,
        "external_tools_run": result.external_tools_run,
        "external_tools_failed": [{"tool": name, "reason": reason} for name, reason in result.external_tools_failed],
        "category_scores": {k.value: v for k, v in result.category_scores.items()},
        "token_breakdown": asdict(result.token_breakdown),
        "findings": [
            {
                "rule_id": f.rule_id,
                "title": f.title,
                "severity": f.severity.value,
                "category": f.category.value,
                "file_path": f.file_path,
                "line": f.line,
                "why": f.why,
                "impact": f.impact,
                "remediation": f.remediation,
                "auto_fixable": f.fix is not None,
            }
            for f in sorted(result.findings, key=lambda x: (-x.severity.rank, x.rule_id))
        ],
    }
    return json.dumps(payload, indent=2) + "\n"


def render_sarif(result: AuditResult) -> str:
    rules_map: dict[str, dict[str, object]] = {}
    sarif_results: list[dict[str, object]] = []

    for f in result.findings:
        if f.rule_id not in rules_map:
            rules_map[f.rule_id] = {
                "id": f.rule_id,
                "shortDescription": {"text": f.title},
                "fullDescription": {"text": f.why},
                "help": {"text": f"{f.remediation}\nImpact: {f.impact}"},
                "defaultConfiguration": {"level": f.severity.sarif_level},
                "properties": {"category": f.category.value, "severity": f.severity.value},
            }

        uri = f.file_path if f.file_path != "." else "AGENTS.md"
        region = {"startLine": max(1, f.line or 1)}
        sarif_results.append(
            {
                "ruleId": f.rule_id,
                "level": f.severity.sarif_level,
                "message": {"text": f"{f.title}: {f.why} Fix: {f.remediation}"},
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
