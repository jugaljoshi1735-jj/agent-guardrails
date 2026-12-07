# `agent-guardrails` — Engineering Guardrails for Claude Code & Cursor

One-command, **zero-override** engineering guardrails for teams using **Claude Code** and **Cursor**.

Enforces 5 core coding-agent standards plus a deterministic pre-stop verification hook without clobbering any developer's existing `CLAUDE.md`, `settings.json`, `.cursor/rules`, skills, or hooks:

| Guardrail | How It Works |
| :--- | :--- |
| **1. Minimal, timeless comments** | Always-on modular rule + diff-narration lint in `agent-check.sh` — comment only non-obvious *why* invariants that stay universally true |
| **2. Deterministic guardrails on wrong turns** | `lock-in-correction` skill converts user course-corrections *and* agent wrong turns into compile/type constraints, lint checks, or red-to-green regression tests |
| **3. Mandatory cross-model code review** | `verified-review` skill audits every behaviour-affecting change or review with a different model (`cross-model-review.sh` external/local CLI or isolated read-only `cross-reviewer` subagent) |
| **4. Proof of work** | Requires a structured `## Proof of work` report with real commands, exit codes, before/after behaviour, and author vs. reviewer model IDs |
| **5. DRY & pattern hygiene** | Requires behaviour-based search before writing code and deletes/consolidates touched duplicate patterns so future agents don't copy tech debt |
| **Deterministic Pre-Stop Hook** | Automatically runs `.claude/agent-check.sh` or `.cursor/agent-check.sh` (with `CI=true` and 1-retry loop protection) before the agent finishes with uncommitted edits |

---

## 1. Quick Install (1 Command — Zero Overrides)

Installs user-wide across **both Claude Code and Cursor**:

```bash
curl -fsSL https://raw.githubusercontent.com/jugaljoshi1735-jj/agent-guardrails/main/scripts/install.sh | bash
```

*(Prefer inspecting first? Clone and run locally:)*
```bash
git clone https://github.com/jugaljoshi1735-jj/agent-guardrails.git ~/.agent-guardrails
bash ~/.agent-guardrails/scripts/install.sh
```

Start a new session in Cursor or Claude Code (or run `/reload-plugins` in Claude Code).

### Why Existing Developer Setups Are Never Overridden

- **Claude Code:**
  - Writes a modular rule file to `~/.claude/rules/agent-guardrails.md` — **never modifies `~/.claude/CLAUDE.md`**.
  - Installs the namespaced plugin `agent-guardrails@agent-guardrails` via `claude plugin`, preserving all existing `permissions`, `mcpServers`, `model`, and plugins in `~/.claude/settings.json`.
- **Cursor:**
  - Writes namespaced files (`~/.cursor/rules/agent-guardrails.mdc`, `~/.cursor/skills/agent-guardrails-*`, `~/.cursor/agents/agent-guardrails-cross-reviewer.md`, `~/.cursor/hooks/agent-guardrails/*`).
  - Surgically merges only its `stop` hook entry into `~/.cursor/hooks.json` (backing up your existing `hooks.json` first and preserving every existing hook).

---

## 2. Optional: True Cross-Family Model Review (Ollama / Gemini / Claude / Codex CLI)

Out of the box, `verified-review` delegates to the isolated read-only `cross-reviewer` subagent on a distinct model tier (`Opus` <-> `Sonnet` in Claude Code, or a distinct model in Cursor).

To run reviews across **different model families** locally:

```bash
# Option A: 100% offline local Ollama model on your Mac
export AG_OLLAMA_REVIEW_MODEL="gemma4:26b"   # or qwen3.5:9b

# Option B: Any approved CLI command (env var or ~/.config/agent-guardrails/reviewer-cmd)
export AG_CROSS_REVIEW_CMD="gemini -p 'Review this git diff'"
```

*(Repo-local `.claude/reviewer-cmd` or `.cursor/reviewer-cmd` files are ignored by default for security on untrusted branches unless `AG_ALLOW_REPO_REVIEWER_CMD=1` is exported.)*

---

## 3. Repository Rollout (Commit Guardrails Into a Team Service Repo)

To enable pre-stop verification and rules inside a specific Git repository for all teammates (without overwriting existing `.claude/settings.json` or existing `.cursor/rules/*.mdc`):

```bash
bash ~/.agent-guardrails/scripts/install.sh --project /path/to/your-repo
```

This non-destructively:
1. Deep-merges `agent-guardrails` into `.claude/settings.json`.
2. Adds `.cursor/rules/agent-guardrails.mdc`.
3. Creates `.claude/agent-check.sh` (used automatically by **both** Claude Code and Cursor pre-stop hooks) if no `agent-check.sh` exists yet.

---

## 4. Updating & Uninstalling

```bash
# Update to latest main
git -C ~/.agent-guardrails pull && bash ~/.agent-guardrails/scripts/install.sh

# Cleanly remove only agent-guardrails entries (leaves all personal configs untouched)
bash ~/.agent-guardrails/scripts/install.sh --uninstall
```

---

## 5. Development & Tests

```bash
bash tests/test_plugin_structure.sh
bash tests/test_stop_check.sh
bash tests/test_installer.sh
```
