# `agent-guardrails` — Engineering Guardrails for Claude Code & Cursor

One-command, **zero-override** engineering guardrails for teams using **Claude Code** and **Cursor**.

Enforces core coding-agent standards, on-demand engineering skills, pre-action safety hooks, and a deterministic pre-stop verification hook—without clobbering or corrupting any developer's existing `CLAUDE.md`, `settings.json`, `.cursor/rules`, personal skills (`tdd`, `diagnosing-bugs`, etc.), or existing hooks:

| Layer | Guardrail | How It Works |
| :--- | :--- | :--- |
| **Pre-Tool Hook** | **Destructive Git & `--no-verify` Guard** | Blocks worktree-wiping commands (`git reset --hard`, `git checkout .`, `git restore .`, `git clean -f`, `git branch -D`, `git stash drop/clear`), force-pushes, hook bypasses (`--no-verify` / `commit -n`), and catastrophic `rm -rf`—while allowing normal commits and feature-branch pushes |
| **Pre-Tool Hook** | **Secret & `.env` Read/Edit Guard** | Blocks reading or modifying `.env`, `.env.*`, `*.pem`, `*.key`, `id_rsa*`, `.npmrc`, `~/.aws/credentials`, `secrets.*`, and `credentials.*` (while allowing `.env.example` / `.sample` / `.template`) |
| **Stop Hook** | **Deterministic Pre-Stop Check** | Automatically runs `.claude/agent-check.sh` or `.cursor/agent-check.sh` (with `CI=true` and 1-retry loop protection) before the agent finishes with uncommitted edits |
| **Always-on Rules** | **Timeless Comments & DRY Hygiene** | Comment only non-obvious *why* invariants that stay universally true; search by behaviour before writing new code and clean up touched duplicate patterns |
| **Skill** | **`root-cause-debug`** | Enforces a fast `red` reproduction signal *before* editing code, 3 ranked falsifiable hypotheses, `[DEBUG-AG]` log cleanup, and a regression test |
| **Skill** | **`test-at-seam`** | Enforces vertical `red -> green` slices at public interfaces/seams, bans tautological or over-mocked internal tests, and prevents unrequested scope creep |
| **Skill** | **`lock-in-correction`** | Converts user course-corrections *and* agent wrong turns into compile/type constraints, lint checks, or red-to-green regression tests |
| **Optional Skill** | **`repo-memory`** *(opt-in per repo)* | Captures verified, non-obvious repo gotchas and human-gated rule proposals in `.agents/memory/lessons.md` (with gitignored `iterations.local.md`) only in opted-in repos, prioritizing tests over prose |
| **Skill + Subagent** | **`verified-review` + Proof of Work** | Audits every behaviour-affecting change or review with a **different model** (`cross-model-review.sh` or isolated read-only `cross-reviewer` subagent) and ends with a real `## Proof of work` report |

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

### Why Existing Hooks & Skills Are Never Corrupted

- **Claude Code:**
  - Writes a modular rule file to `~/.claude/rules/agent-guardrails.md` — **never modifies `~/.claude/CLAUDE.md`**.
  - Installs the namespaced plugin `agent-guardrails@agent-guardrails` (`agent-guardrails:root-cause-debug`, `agent-guardrails:test-at-seam`, `agent-guardrails:lock-in-correction`, `agent-guardrails:verified-review`, and opt-in `agent-guardrails:repo-memory`), leaving `~/.claude/skills/*` untouched.
  - Its `PreToolUse` hook exits `0` with empty `stdout` when allowed, so any stricter user `PreToolUse` hooks or `permissions.deny` rules in `~/.claude/settings.json` continue to execute and take effect cleanly.
- **Cursor:**
  - Writes `agent-guardrails-`-prefixed skill folders (`~/.cursor/skills/agent-guardrails-*`), so existing personal skills like `~/.cursor/skills/tdd` or `~/.cursor/skills/diagnosing-bugs` never collide.
  - Atomically merges its `beforeShellExecution`, `beforeReadFile`, and `stop` entries into `~/.cursor/hooks.json` (with a timestamped `.bak` backup, refusing malformed JSON rather than corrupting it, and preserving every existing user hook in those arrays).
- **Optional guard toggles:** If you already run a custom git or secret hook and want to disable either built-in pre-tool check, export `AG_DISABLE_GIT_GUARD=1` or `AG_DISABLE_SECRET_GUARD=1`.

---

## 2. Optional: True Cross-Family Model Review (Ollama / Gemini / Claude / Codex CLI)

Out of the box, `verified-review` delegates to the isolated read-only `cross-reviewer` subagent on a distinct model tier (`Opus` <-> `Sonnet` in Claude Code, or a distinct model in Cursor).

To run reviews across **different model families** locally:

```bash
# Option A: 100% offline local Ollama model on your Mac
export AG_OLLAMA_REVIEW_MODEL="gemma4:26b"

# Option B: Any approved CLI command (env var or ~/.config/agent-guardrails/reviewer-cmd)
export AG_CROSS_REVIEW_CMD="gemini -p 'Review this git diff'"
```

*(Repo-local `.claude/reviewer-cmd` or `.cursor/reviewer-cmd` files are ignored by default for security on untrusted branches unless `AG_ALLOW_REPO_REVIEWER_CMD=1` is exported.)*

---

## 3. Repository Rollout (Commit Guardrails Into a Team Service Repo)

To enable pre-stop verification and rules inside a specific Git repository for all teammates (without overwriting existing `.claude/settings.json` or existing `.cursor/rules/*.mdc`):

```bash
bash ~/.agent-guardrails/scripts/install.sh --project /path/to/your-repo

# Optional: also initialize opt-in repository memory (.agents/memory/lessons.md + .gitignore entry)
bash ~/.agent-guardrails/scripts/install.sh --project /path/to/your-repo --with-memory
```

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
bash tests/test_pre_tool_guard.sh
bash tests/test_stop_check.sh
bash tests/test_installer.sh
```
