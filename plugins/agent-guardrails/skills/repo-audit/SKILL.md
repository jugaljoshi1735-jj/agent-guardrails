---
name: repo-audit
description: "Use when asked to audit, diagnose, score, or harden a repository's AI coding-agent setup (AGENTS.md, CLAUDE.md, .cursor/rules, SKILL.md, hooks, permissions, MCP servers, security, and per-turn token efficiency)."
---

# Repository Agentic Environment Audit

Run a systematic, 4-pillar diagnostic audit (**Security**, **Token Efficiency**, **Hooks & Configuration**, and **Engineering Discipline**) on the repository before proposing changes.

## 1. Run the Deterministic `agent-audit` Scanner (Read-Only First)

Locate and run `agent-audit` without modifying any files:

```bash
if command -v agent-audit >/dev/null 2>&1; then
  agent-audit . --external-tools --fix
elif [ -x "${HOME}/.local/bin/agent-audit" ]; then
  "${HOME}/.local/bin/agent-audit" . --external-tools --fix
elif [ -x "${HOME}/.agent-guardrails/bin/agent-audit" ]; then
  "${HOME}/.agent-guardrails/bin/agent-audit" . --external-tools --fix
elif [ -n "${CLAUDE_PLUGIN_ROOT:-}" ] && [ -x "${CLAUDE_PLUGIN_ROOT}/../../bin/agent-audit" ]; then
  "${CLAUDE_PLUGIN_ROOT}/../../bin/agent-audit" . --external-tools --fix
else
  echo "agent-audit not found: run the agent-guardrails installer (scripts/install.sh), then retry." >&2
  exit 1
fi
```

If the scanner is not found, stop and tell the user; never report the repository as clean without a scanner run. If the report lists an external scanner as "did not finish", say so next to the score.

*(Note: `--fix` alone runs in **strict read-only dry-run mode**, previewing safe mechanical fixes without modifying any files.)*

## 2. Review & Contextualize Findings

Do not blindly dump raw JSON. Inspect flagged files to confirm repository intent:
1. **Critical & High Security risks first:** Hardcoded credentials, hidden Unicode/HTML prompt injections, wildcard `Bash(*)` / `bypassPermissions`, unpinned or plaintext-HTTP MCP servers, mutable files inside `rules/`, and non-blocking `exit 1` Claude `PreToolUse` hooks.
2. **Token Turn-Tax & Context Rot:** Distinguish *always-on* files (`AGENTS.md`, `CLAUDE.md`, `alwaysApply: true` `.mdc`, un-scoped `rules/*.md`, MCP tool counts) from *on-demand* `SKILL.md` files and human `README.md` docs. Flag duplicate/conflicting instructions and dead file paths.
3. **Hook Mechanics & Discipline:** Missing `+x` bits, missing `Stop` loop-circuit-breakers, missing test commands in `AGENTS.md`, or missing `CODEOWNERS` coverage on `.claude/` / `.cursor/` / `.mcp.json`.

## 3. Approval Before Any Modifications

- Present the 4-pillar score summary, prioritized findings (`file:line`), and the dry-run auto-fix preview.
- **Never run `--fix --apply` or edit repository instruction files without explicit user approval.**
- Once approved:
  - Run `agent-audit . --fix --apply` for safe mechanical repairs (`chmod +x`, stripping hidden zero-width Unicode, adding `.cursorignore` secret exclusions, removing HIGH-risk `permissions.allow` rules after a backup).
  - Perform surgical, human-approved edits for prose/token consolidation, then re-run `agent-audit .` to verify the improved score.
