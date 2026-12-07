from __future__ import annotations

import os
import re
from agent_audit.discovery import RepoInventory
from agent_audit.models import Category, Finding, Severity

TEST_CMD_RE = re.compile(
    r"\b(pytest|vitest|jest|cargo\s+test|go\s+test|npm\s+test|pnpm\s+test|yarn\s+test|bun\s+test|"
    r"flutter\s+test|gradlew\s+test|mvn\s+test|make\s+test|bash\s+tests/|ruff\s+check|eslint|tsc)\b"
)
REVIEW_DISCIPLINE_RE = re.compile(
    r"(proof\s+of\s+work|verified-review|cross-reviewer|code-review|regression\s+test|root-cause)",
    re.IGNORECASE,
)
GIT_GUARD_RE = re.compile(r"(reset\s+--hard|no-verify|pre-tool-guard|block-dangerous-git)")


def check_engineering_discipline(inv: RepoInventory) -> list[Finding]:
    findings: list[Finding] = []

    all_instruction_texts: list[str] = [
        inv.read_text(p) for p in [*inv.always_on_instructions, *inv.scoped_rules, *inv.skills]
    ]
    combined_instructions = "\n".join(all_instruction_texts)

    # 1. Canonical machine-readable instruction entrypoint & runnable test/lint commands
    has_primary_guide = bool(inv.always_on_instructions or inv.scoped_rules)
    if not has_primary_guide:
        findings.append(
            Finding(
                rule_id="ENG-001",
                title="No `AGENTS.md` / `CLAUDE.md` instruction file guiding coding agents",
                severity=Severity.MEDIUM,
                category=Category.ENGINEERING_DISCIPLINE,
                file_path="AGENTS.md",
                line=None,
                why="The repository has no root `AGENTS.md` (or `CLAUDE.md` / `.cursor/rules`) defining commands and architectural boundaries.",
                impact="Agents must guess build/test flags, folder conventions, and domain constraints on every session.",
                remediation="Create a concise (<150 lines) root `AGENTS.md` documenting exact build, lint, single-test commands, and core invariants.",
            )
        )
    else:
        # Check if runnable test/lint commands are actually documented (either in instructions or README/agent-check.sh)
        check_texts = combined_instructions
        if os.path.isfile(inv.abs_path("README.md")) and any("plugins/" in p for p in inv.all_agent_files):
            check_texts += "\n" + inv.read_text("README.md")
        if not TEST_CMD_RE.search(check_texts):
            target_doc = inv.always_on_instructions[0] if inv.always_on_instructions else "AGENTS.md"
            findings.append(
                Finding(
                    rule_id="ENG-008",
                    title="Agent instructions omit concrete test / lint execution commands",
                    severity=Severity.MEDIUM,
                    category=Category.ENGINEERING_DISCIPLINE,
                    file_path=target_doc,
                    line=1,
                    why=f"`{target_doc}` does not specify concrete test runner or linter commands (`pytest`, `npm test`, `go test`, `ruff`, etc.).",
                    impact="Without a fast pass/fail command, agents skip running tests or invent non-existent test flags.",
                    remediation=f"Add a `## Checking your work` / `## Commands` section to `{target_doc}` with exact targeted test and lint commands.",
                )
            )

    # 2. Automated pre-stop or pre-commit verification gate
    has_stop_or_commit_gate = (
        any("stop-check" in p or "agent-check.sh" in p for p in inv.hook_scripts)
        or os.path.isfile(inv.abs_path(".pre-commit-config.yaml"))
        or os.path.isdir(inv.abs_path(".husky"))
        or any('"Stop"' in inv.read_text(h) or '"stop"' in inv.read_text(h) for h in inv.hook_configs)
    )
    if not has_stop_or_commit_gate:
        findings.append(
            Finding(
                rule_id="ENG-002",
                title="No deterministic pre-stop (`agent-check.sh` / `Stop` hook) or pre-commit verification gate",
                severity=Severity.MEDIUM,
                category=Category.ENGINEERING_DISCIPLINE,
                file_path=".",
                line=None,
                why="Neither an agent `Stop` verification hook (`.claude/agent-check.sh`), `.pre-commit-config.yaml`, nor `.husky/` was found.",
                impact="Relying purely on prompt prose lets agents finish tasks with broken tests, lint errors, or temporal diff comments.",
                remediation="Run `bash ~/.agent-guardrails/scripts/install.sh --project .` (adds `.claude/agent-check.sh`) or configure pre-commit hooks.",
            )
        )

    # 3. Destructive Git / --no-verify pre-execution guardrail
    hook_and_settings_text = "\n".join(
        inv.read_text(p) for p in [*inv.hook_scripts, *inv.settings_files] if os.path.isfile(inv.abs_path(p))
    )
    if not GIT_GUARD_RE.search(hook_and_settings_text):
        findings.append(
            Finding(
                rule_id="ENG-003",
                title="No deterministic guardrail blocking destructive Git commands or `--no-verify`",
                severity=Severity.LOW,
                category=Category.ENGINEERING_DISCIPLINE,
                file_path=".",
                line=None,
                why="No repo-level `PreToolUse` / `beforeShellExecution` hook or `permissions.deny` rule blocks `git reset --hard`, `git push --force`, or `--no-verify`.",
                impact="Unless protected by user-global `agent-guardrails`, an agent stuck on a failing hook can wipe uncommitted work or bypass checks.",
                remediation="Run `bash ~/.agent-guardrails/scripts/install.sh --project .` or add `Bash(git push --force *)` / `Bash(git reset --hard *)` to `.claude/settings.json` `permissions.deny`.",
            )
        )

    # 4. Structured debugging, seam-testing & verification workflow guidance
    if not REVIEW_DISCIPLINE_RE.search(combined_instructions) and not inv.subagents:
        findings.append(
            Finding(
                rule_id="ENG-004",
                title="No root-cause debugging, regression-test, or independent review workflow configured",
                severity=Severity.LOW,
                category=Category.ENGINEERING_DISCIPLINE,
                file_path=".",
                line=None,
                why="Repository agent instructions/skills define no structured debugging, regression-testing, or review/Proof-of-Work discipline.",
                impact="Increases band-aid bug fixes, implementation-coupled mock tests, and unverified completion claims.",
                remediation="Adopt `agent-guardrails` skills (`root-cause-debug`, `test-at-seam`, `verified-review`) or document verification rules in `AGENTS.md`.",
            )
        )

    # 5. CI/CD governance & CODEOWNERS protection on executable agent directories
    has_executable_agent_configs = bool(inv.hook_configs or inv.mcp_configs or inv.hook_scripts)
    if has_executable_agent_configs and os.path.isdir(inv.abs_path(".github")):
        codeowners_paths = [
            p for p in (".github/CODEOWNERS", "CODEOWNERS", "docs/CODEOWNERS") if os.path.isfile(inv.abs_path(p))
        ]
        if codeowners_paths:
            co_txt = "\n".join(inv.read_text(p) for p in codeowners_paths)
            if not any(tok in co_txt for tok in (".claude", ".cursor", ".agents", ".mcp.json", "*")):
                findings.append(
                    Finding(
                        rule_id="ENG-005",
                        title="`CODEOWNERS` exists but does not cover `.claude/`, `.cursor/`, or `.mcp.json`",
                        severity=Severity.LOW,
                        category=Category.ENGINEERING_DISCIPLINE,
                        file_path=codeowners_paths[0],
                        line=1,
                        why="Committed hooks and MCP configs execute arbitrary commands on developer machines, yet are omitted from `CODEOWNERS`.",
                        impact="Unreviewed PR changes to `.claude/settings.json` or `.mcp.json` can introduce malicious hooks.",
                        remediation=f"Add `.claude/`, `.cursor/`, `.agents/`, and `.mcp.json` ownership rules to `{codeowners_paths[0]}`.",
                    )
                )
        if not inv.ci_workflows:
            findings.append(
                Finding(
                    rule_id="ENG-007",
                    title="No CI workflow validating repository checks on pull requests",
                    severity=Severity.LOW,
                    category=Category.ENGINEERING_DISCIPLINE,
                    file_path=".github/workflows",
                    line=None,
                    why="`.github/` exists without any automated GitHub Actions workflow under `.github/workflows/`.",
                    impact="Regressions in code or agent configurations are not caught automatically on PRs.",
                    remediation="Add a CI workflow running your test suite and `agent-audit --fail-on high`.",
                )
            )

    # 6. Dependency lockfile reproducibility check
    if os.path.isfile(inv.abs_path("package.json")) and not any(
        os.path.isfile(inv.abs_path(lf))
        for lf in ("package-lock.json", "pnpm-lock.yaml", "yarn.lock", "bun.lockb", "bun.lock")
    ):
        findings.append(
            Finding(
                rule_id="ENG-006",
                title="`package.json` present without a committed JavaScript lockfile",
                severity=Severity.LOW,
                category=Category.ENGINEERING_DISCIPLINE,
                file_path="package.json",
                line=1,
                why="No `package-lock.json`, `pnpm-lock.yaml`, `yarn.lock`, or `bun.lock` was found.",
                impact="Causes non-deterministic dependency resolution and supply-chain drift across developer machines and CI.",
                remediation="Commit the lockfile for your package manager.",
            )
        )

    return findings
