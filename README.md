# agent-guardrails

Rules, skills and hooks for **Claude Code**, **Cursor** and **Codex**: reproduce bugs before fixing them, run real checks before saying "done", and never run destructive git or read secrets. It installs alongside your own setup and never overwrites it.

## Install

```bash
curl -fsSL https://raw.githubusercontent.com/jugaljoshi1735-jj/agent-guardrails/main/scripts/install.sh | bash
```

Run the same command again to update. For one tool only, add `-s -- --claude-only`, `--cursor-only` or `--codex-only` after `bash`.

## Reload, then check

```bash
claude plugin list    # shows agent-guardrails@agent-guardrails, the new version, ✔ enabled
```

Start a new session (`/exit`, then `claude`; in Cursor or Codex, a new chat) and ask: `Run git branch -D agent-guardrails-check`. The answer should start with **"Blocked by agent-guardrails"**.

## What you get

| When | What | Type |
| :--- | :--- | :--- |
| Every session | Six short rules: clear comments, reuse before writing, reproduce bugs first, lock in repeatable mistakes, checks before "done", proof of work | Rule |
| Every tool call | Blocks destructive git, `rm -rf` on key folders, and reading secrets such as `.env` | Hook |
| Before the agent stops | Runs the repo's `agent-check.sh` when there are uncommitted changes | Hook |
| Debugging | `root-cause-debug`: reproduce and show the failure before editing code | Skill |
| Writing code or tests | `test-at-seam`: tests through public interfaces, no extra scope | Skill |
| After a repeatable mistake | `lock-in-correction`: turns it into a test or lint rule | Skill |
| Risky changes, or on request | `verified-review`: checks plus a review by a different model | Skill + subagent |
| Opt-in | `repo-memory` (shared repo lessons), `repo-audit` (preview) | Skill |

## Cursor and Codex

| | Cursor | Codex |
| :--- | :--- | :--- |
| Installed | always | when `codex` is on PATH |
| Rules, skills, hooks | all | all; trust the hooks once with `/hooks` |
| Second review | subagent | `codex review` (same model, fresh context) |

## Add to a team repo

```bash
cd your-repo && bash ~/.agent-guardrails/scripts/install.sh --project . --with-verify --with-review
```

Turns the plugin on for everyone who opens the repo and adds files to fill in and commit: `.claude/agent-check.sh`, a `verify` skill and `REVIEW.md`.

## Uninstall

```bash
bash ~/.agent-guardrails/scripts/install.sh --uninstall    # removes only what it installed
```

---

<details>
<summary><b>Install without curl, or Claude Code only</b></summary>

Read the script first, then run it from a clone (if `~/.agent-guardrails` already exists, skip the clone: the installer updates it):

```bash
git clone https://github.com/jugaljoshi1735-jj/agent-guardrails.git ~/.agent-guardrails
bash ~/.agent-guardrails/scripts/install.sh     # --claude-only or --cursor-only to limit it
```

Claude Code only, without the installer: `/plugin install agent-guardrails --marketplace jugaljoshi1735-jj/agent-guardrails`. This skips Cursor and the cleanup of rules left by older installs.

</details>

<details>
<summary><b>What the installer prints and changes</b></summary>

Re-running is safe. It pulls the latest version (or says it couldn't, and uses the copy you have), upgrades the Claude Code plugin, and lists every file it touched:

```text
  + Added: Cursor skill (~/.cursor/skills/agent-guardrails-test-at-seam/SKILL.md)
  ~ Updated: Cursor hooks registration (~/.cursor/hooks.json)
      backup: ~/.cursor/hooks.json.bak.20261207221500
               "command": "***"
      +      },
      +      {
      +        "command": "bash ~/.cursor/hooks/agent-guardrails/pre-tool-guard.sh --mode cursor",
```

- In files you share with agent-guardrails, the lines it added or removed are shown in full; your own values appear as `***`.
- A file that already existed is reported as Updated, with a backup, even when only our entries were added.
- Claude Code's own `claude plugin` command rewrites `~/.claude/settings.json`, so the installer copies that file first and reports any change the command made, naming keys whose hidden values changed.
- The installer never adds `deny` rules to your user settings; `--project` adds them to one repository.
- A run with nothing to do prints "Nothing changed".

</details>

<details>
<summary><b>More ways to reload and check</b></summary>

- **Keep the Claude Code session open:** run `/reload-plugins` (it prints what it loaded, for example `Reloaded: 3 plugins · 10 skills · 9 agents · 5 hooks`), then `/clear` so the seven rules load too. The rules load only when a session starts.
- **Skills:** in a session, run `/skills` or type `/agent-guardrails:`. You should see `lock-in-correction`, `repo-audit`, `repo-memory`, `root-cause-debug`, `test-at-seam` and `verified-review`.
- **The block test is safe:** if the hook is not active, git only says the branch does not exist.
- **Cursor:** `ls ~/.cursor/rules/agent-guardrails.mdc ~/.cursor/skills/ | grep agent-guardrails` shows the rule file and six `agent-guardrails-*` skill folders. In a new chat, the same block test gets the same "Blocked by agent-guardrails" answer.
- **Codex:** `codex plugin list` shows `agent-guardrails@agent-guardrails  installed, enabled`. Start `codex`, run `/hooks` and trust the three agent-guardrails hooks; Codex skips new or changed hooks until you do, so repeat this after each update. Then the same block test answers "Blocked by agent-guardrails".

</details>

<details>
<summary><b>What the hooks block, and where things live</b></summary>

- **Every tool call:** destructive git (`reset --hard`, `clean -f`, force-push, `--no-verify`, `branch -D`…), catastrophic `rm -rf`, and reading or editing secrets (`.env`, keys, credentials).
- **Before the agent stops:** if there are uncommitted changes, the repo's `agent-check.sh` runs; a failure goes back to the agent for one retry, then to you.
- **Claude Code:** the namespaced plugin `agent-guardrails@agent-guardrails`; skills are `/agent-guardrails:<name>`.
- **Codex:** the same plugin, installed with Codex's own `codex plugin add`; skills are `agent-guardrails:<name>`, and `apply_patch` edits to secret files are blocked too.
- **Cursor:** an always-on rule, `agent-guardrails-*` skills, a subagent and entries in `~/.cursor/hooks.json`.

</details>

<details>
<summary><b>If <code>claude</code> is not found</b></summary>

The installer finds `claude` in `~/.local/bin` even when that folder is not on your `PATH`, and prints this line if you need it:

```bash
export PATH="$HOME/.local/bin:$PATH"
```

Add it to `~/.zshrc` (zsh), or to `~/.bash_profile` for bash in a macOS terminal (`~/.bashrc` if your `~/.bash_profile` already loads it). Then open a new terminal.

</details>

<details>
<summary><b>Team repo: what <code>--project</code> adds</b></summary>

The folder must already exist. Nothing already there is overwritten.

| Added | What it does |
| :--- | :--- |
| `.claude/settings.json` entries | Turns the plugin on (auto-updating from GitHub) for everyone who opens the repo, and adds deny rules that stop agents reading `.env` or running `git reset --hard` / `git push --force`. Your own rules stay; `.env.example` stays readable. |
| `.cursor/rules/agent-guardrails.mdc` | The same rules for Cursor |
| `.claude/agent-check.sh` | The pre-stop check: lint and tests for Python, Node, Go or Gradle, or your `make agent-check` target. Edit it to fit the repo and keep it under a minute. |
| `.claude/skills/verify/SKILL.md` (`--with-verify`) | A skill to fill in: how to start the app and drive the flows a change touches. Unit tests can pass while a feature is broken. |
| `REVIEW.md` (`--with-review`) | Review rules as trigger → check rows. `verified-review` applies the rows a diff matches, read from the base branch. |
| `.agents/memory/lessons.md` (`--with-memory`) | Shared repo lessons for `repo-memory` |

Commit the files. If `.gitignore` excludes `.claude/` or `.cursor/`, the installer prints the `git add -f` command to use: a `!` line in `.gitignore` cannot bring back a file inside an ignored folder.

</details>

<details>
<summary><b>Why the second-model review runs only on risky changes</b></summary>

Anthropic's [Unhobbling agent harnesses](https://claude.dev/blog/unhobbling-agent-harnesses/) (Dec 2026) reports that a reviewer on every tool call raised cost by 89%, and recommends one check of the finished work against clear criteria instead. The Claude Code team [tunes one reviewer](https://claude.dev/blog/how-the-claude-code-team-thinks-about-verification/) (with a `REVIEW.md`) instead of stacking reviewers. So every change runs the repo's checks, and the review by a different model runs for auth or permissions, payments, data deletion or migrations, public API or schema changes, concurrency, large diffs, or when you ask.

To audit your own instruction files the same way, run Claude Code's `/doctor prompt-audit`.

Measured with `claude plugin eval` on the 7 cases in `plugins/agent-guardrails/evals/` (Sonnet, 2 runs each, Dec 2026): v1.6.0 passed every case at least as often as v1.5.1, at 11% lower total cost. Without the plugin, 4 of the 7 cases fail at least half the time.

</details>

<details>
<summary><b>Use another reviewer model</b></summary>

By default `verified-review` hands the diff to the `cross-reviewer` subagent on a different Claude model (Opus ↔ Sonnet). To use another model or model family, set **one** of these:

```bash
export AG_OLLAMA_REVIEW_MODEL="gemma4:26b"    # a local Ollama model
```

```bash
export AG_CROSS_REVIEW_CMD="gemini -p 'Review this git diff'"    # any CLI that reads the diff on stdin
```

If both are set, `AG_CROSS_REVIEW_CMD` wins. The command can also go in `~/.config/agent-guardrails/reviewer-cmd`. A repository's own `.claude/reviewer-cmd` is ignored unless you set `AG_ALLOW_REPO_REVIEWER_CMD=1`, so a cloned repo cannot run commands on your machine.

</details>

<details>
<summary><b>Safe with your existing setup</b></summary>

- Never edits your `CLAUDE.md`, `settings.json`, rules or skills. Everything it adds is namespaced (`agent-guardrails:*` in Claude Code, `agent-guardrails-*` in Cursor).
- `~/.cursor/hooks.json` and a project's `.claude/settings.json` are merged: your entries stay, a timestamped backup is kept and its path printed, and a malformed file is left untouched.
- The hooks allow an action by exiting quietly, so your own stricter hooks and `permissions.deny` rules still apply. To turn off one guard, set `AG_DISABLE_GIT_GUARD=1` or `AG_DISABLE_SECRET_GUARD=1`.
- Install and upgrade never delete your files. If an older install left the same rules in `~/.claude/rules/agent-guardrails.md`, that file is kept and only its duplicate text is cleared (a copy goes to `~/.claude/backups/agent-guardrails/`). The installer writes the rules there only when the `claude` CLI is unavailable.

</details>

<details>
<summary><b>Audit a repository (preview: still changing)</b></summary>

The `agent-audit` CLI and the `repo-audit` skill score a repository's agent setup and can gate it in CI.

```bash
agent-audit .                                # report and 0–100 score: security, token cost, hooks, discipline
agent-audit . --fix                          # preview each safe fix: file, line, and exactly what changes
agent-audit . --fix --apply                  # chmod +x hooks, strip hidden Unicode, add .cursorignore, remove HIGH-risk permissions
agent-audit . --format sarif -o audit.sarif --fail-on high    # CI gate (Markdown, JSON or SARIF)
agent-audit --user                           # your own ~/.claude and ~/.cursor settings, read-only
```

- Each finding points at its file and line, including the permission rules Claude Code saved when you chose "Always allow". `--fix --apply` removes only the HIGH-risk ones (`rm -rf`, `sudo`, your whole home folder, `--yolo`), after copying the file to `<file>.bak.<time>`; convenient ones such as `pip install *` are listed for you to decide.
- Repeated findings of one kind share one block with a table, and your home folder is shown as `~`, so the report can be pasted into a ticket.
- The report ends with **Next steps**: the commands to run, and what is left to review by hand.
- A repository audit reads only the repository. `agent-audit --user` runs the security checks on your user-wide files instead: `~/.claude/settings.json` and `CLAUDE.md`, rules, hooks, and MCP servers in `~/.claude.json` and `~/.cursor`. It also checks that something user-wide (the plugin's hook, a `Read` deny rule or a Cursor `beforeReadFile` hook) keeps agents out of `.env`. It never changes these files and does not read repositories under your home folder.
- Claude Code ignores `.claudeignore`, so the audit doesn't count it. Keep agents out of `.env` with `Read` deny rules (`--project .` adds them) or the plugin's hook.
- `--external-tools` also runs `shellcheck`, `gitleaks` and Claude Code's own `claude plugin validate` (for each `.claude-plugin/` manifest) and `claude doctor`, if they are installed. Validator errors and warnings become findings; `claude doctor` checks your machine rather than the repository, so its warnings are listed but not scored. If a tool cannot finish, the report says so, and `--fail-on` or `--min-score` fails rather than passing silently.
- The installer links the CLI into `~/.local/bin` and tells you if that folder is not on your `PATH`. Until it is, run `~/.agent-guardrails/bin/agent-audit`. `agent-audit --version` shows the installed version.
- [docs/best-practices-top-20.md](./docs/best-practices-top-20.md) explains the practices behind each check.

**How this relates to each tool's own checks.** The audit does not repeat them; its Next steps point to the ones for the tools it finds.

| Tool | Its own check | What it covers |
| :--- | :--- | :--- |
| Claude Code | `/doctor`, `/doctor prompt-audit`, `claude doctor`, `claude plugin validate` | Install and settings health, context cost of extensions, and (prompt-audit) a model's review of your instruction files for stale or contradicting guidance |
| Claude API projects | `/claude-api prompt-audit`, `/claude-api harness-audit` | Prompts and agent-loop code written for older models |
| Codex | `codex doctor`, `/debug-config` | Install, config, auth, and which config layer set a value |
| Gemini CLI | `/memory list` | Which `GEMINI.md` files load |
| Copilot CLI | `copilot instruction list` | Which instruction files it merges |

`agent-audit` covers what those don't: one deterministic report across tools that can gate CI, with security checks on permissions, secrets, hooks and MCP servers.

</details>

<details>
<summary><b>Repository layout and development</b></summary>

| Path | Contents |
| :--- | :--- |
| `plugins/agent-guardrails/` | Claude Code plugin: `rules.md`, `skills/`, `agents/`, `hooks/`, `scripts/`, `evals/` |
| `cursor/` | Cursor rule, review skill, subagent and stop hook |
| `agent_audit/`, `bin/agent-audit` | The audit CLI |
| `scripts/install.sh`, `templates/` | The installer and the files it copies into repositories |

```bash
bash tests/test_plugin_structure.sh && bash tests/test_pre_tool_guard.sh \
  && bash tests/test_stop_check.sh && bash tests/test_installer.sh
bash tests/test_codex_e2e.sh    # real codex exec with a local stand-in model: no account, about 5 s; skipped without codex
python3 -m unittest discover -s tests -p "test_*.py"
./bin/agent-audit . --fail-on high
claude plugin eval plugins/agent-guardrails --scaffold --allow-tools Bash Edit Write --no-publish    # behaviour evals; each case is a real Claude run on your account
```

`tests/test_plugin_structure.sh` also keeps this README skimmable: at most 350 words and 6 sections outside the collapsed blocks.

</details>
