# agent-guardrails

Engineering guardrails for **Claude Code** and **Cursor**: rules, skills, hooks and an audit CLI that each cover one phase of a coding task. It installs alongside your own setup and never overwrites it.

## Install

```bash
curl -fsSL https://raw.githubusercontent.com/jugaljoshi1735-jj/agent-guardrails/main/scripts/install.sh | bash
```

Then start a new chat (or run `/reload-plugins` in Claude Code).

Prefer to read the script first? Clone and run it:

```bash
git clone https://github.com/jugaljoshi1735-jj/agent-guardrails.git ~/.agent-guardrails
bash ~/.agent-guardrails/scripts/install.sh     # --claude-only or --cursor-only to limit it
```

**To update, run the same install command again.** Re-running is safe: it pulls the latest version, upgrades the Claude Code plugin, and prints exactly what it added, updated or removed (or "Nothing changed").

## What runs, and when

| Phase | What happens | Kind | Triggered |
| :--- | :--- | :--- | :--- |
| **Session start** | Six engineering rules load: timeless comments, reuse before writing, reproduce bugs first, lock in corrections, cross-model review, proof of work | Rule | Automatically |
| **Writing code** | `test-at-seam`: red→green slices through public interfaces, no over-mocking, no unrequested scope | Skill | When the agent builds a feature or test |
| **Debugging** | `root-cause-debug`: reproduce first, ranked hypotheses, tagged debug logs removed, regression test | Skill | When the agent investigates a bug or failure |
| **Every tool call** | Blocks destructive git (`reset --hard`, `clean -f`, force-push, `--no-verify`…), catastrophic `rm -rf`, and reading or editing secrets (`.env`, keys, credentials) | Hook | Automatically |
| **After a correction** | `lock-in-correction`: turns the mistake into a type check, lint rule or test so it can't recur | Skill | When you correct the agent, or it backtracks |
| **Before the agent stops** | If there are uncommitted changes, runs the repo's `agent-check.sh`; a failure goes back to the agent for one retry | Hook | Automatically, in repos that have the script |
| **Review and hand-off** | `verified-review`: cleanup, checks, a review by a *different* model, then a `## Proof of work` block | Skill + subagent | Before the agent says "done" |
| **Repo health** | `agent-audit` CLI and `repo-audit` skill: score a repo's agent setup and gate it in CI | CLI + skill | When you ask, or in CI |
| **Remembering** *(optional)* | `repo-memory`: verified, non-obvious repo lessons in `.agents/memory/lessons.md` | Skill | Only in repos that opt in |

In Claude Code these come as the namespaced plugin `agent-guardrails@agent-guardrails` (skills are `/agent-guardrails:<name>`). In Cursor they are an always-on rule, `agent-guardrails-*` skills, a subagent and entries in `~/.cursor/hooks.json`.

## Add to a team repository

```bash
bash ~/.agent-guardrails/scripts/install.sh --project /path/to/repo    # add --with-memory for repo-memory
```

This adds, without overwriting anything already there:

- the plugin entry in `.claude/settings.json`, so teammates are offered it;
- `.cursor/rules/agent-guardrails.mdc`;
- a starter `.claude/agent-check.sh` for the pre-stop check (lint and tests for Python, Node, Go or Gradle, or your `make agent-check` target). Edit it to fit the repo and keep it under a minute.

Commit the files.

## Audit a repository

```bash
agent-audit /path/to/repo                    # report and 0–100 score: security, token cost, hooks, discipline
agent-audit . --fix                          # preview safe fixes (changes nothing)
agent-audit . --fix --apply                  # chmod +x hooks, strip hidden Unicode, add secret patterns to .claudeignore
agent-audit . --format sarif -o audit.sarif --fail-on high    # CI gate (Markdown, JSON or SARIF)
```

- `--external-tools` also runs `shellcheck` and `gitleaks` if they are installed. If either cannot finish, the report says so and `--fail-on` fails rather than passing silently.
- The installer links the CLI into `~/.local/bin`. If that folder is not on your `PATH`, run `~/.agent-guardrails/bin/agent-audit`.
- [docs/best-practices-top-20.md](./docs/best-practices-top-20.md) explains the practices behind each check.

## Use a different model family for reviews

By default `verified-review` hands the diff to the `cross-reviewer` subagent on a different model tier (Opus ↔ Sonnet). To use another model family instead:

```bash
export AG_OLLAMA_REVIEW_MODEL="gemma4:26b"                     # a local Ollama model
export AG_CROSS_REVIEW_CMD="gemini -p 'Review this git diff'"   # or any CLI that reads the diff on stdin
```

The command can also go in `~/.config/agent-guardrails/reviewer-cmd`. A repository's own `.claude/reviewer-cmd` is ignored unless you set `AG_ALLOW_REPO_REVIEWER_CMD=1`, so a cloned repo cannot run commands on your machine.

## Safe with your existing setup

- Never edits your `CLAUDE.md`, `settings.json`, rules or skills. Everything it adds is namespaced (`agent-guardrails:*` in Claude Code, `agent-guardrails-*` in Cursor).
- `~/.cursor/hooks.json` is merged: your hooks stay, a timestamped backup is kept, and a malformed file is left untouched.
- The hooks allow an action by exiting quietly, so your own stricter hooks and `permissions.deny` rules still apply. To turn off one guard, set `AG_DISABLE_GIT_GUARD=1` or `AG_DISABLE_SECRET_GUARD=1`.
- Install and upgrade never delete your files. In Claude Code the plugin loads the rules at session start; if an older install left the same rules in `~/.claude/rules/agent-guardrails.md`, that file is kept and only its duplicate text is cleared. The installer writes the rules there only when the `claude` CLI is unavailable.

## Uninstall

```bash
bash ~/.agent-guardrails/scripts/install.sh --uninstall    # removes only what it installed
```

## Repository layout

| Path | Contents |
| :--- | :--- |
| `plugins/agent-guardrails/` | Claude Code plugin: `rules.md`, `skills/`, `agents/`, `hooks/`, `scripts/` |
| `cursor/` | Cursor rule, review skill, subagent and stop hook |
| `agent_audit/`, `bin/agent-audit` | The audit CLI |
| `scripts/install.sh`, `templates/` | The installer and the files it copies into repositories |

## Development

```bash
bash tests/test_plugin_structure.sh && bash tests/test_pre_tool_guard.sh \
  && bash tests/test_stop_check.sh && bash tests/test_installer.sh
python3 -m unittest discover -s tests -p "test_*.py"
./bin/agent-audit . --fail-on high
```
