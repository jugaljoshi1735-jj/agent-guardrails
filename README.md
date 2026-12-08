# agent-guardrails

Engineering guardrails for **Claude Code** and **Cursor**: rules, skills and hooks that each cover one phase of a coding task. It installs alongside your own setup and never overwrites it.

## Install

```bash
curl -fsSL https://raw.githubusercontent.com/jugaljoshi1735-jj/agent-guardrails/main/scripts/install.sh | bash
```

Then reload your sessions and check the install: see [After installing or updating](#after-installing-or-updating-reload-then-check) below. To install for one tool only, add `-s -- --claude-only` or `-s -- --cursor-only` after `bash`.

Prefer to read the script first? Clone and run it (if `~/.agent-guardrails` already exists, skip the clone: the installer updates it):

```bash
git clone https://github.com/jugaljoshi1735-jj/agent-guardrails.git ~/.agent-guardrails
bash ~/.agent-guardrails/scripts/install.sh     # --claude-only or --cursor-only to limit it
```

Claude Code only, without the installer: `/plugin install agent-guardrails --marketplace jugaljoshi1735-jj/agent-guardrails`. This skips Cursor and the cleanup of rules left by older installs.

**To update, run the same install command again.** Re-running is safe. It pulls the latest version (or says it couldn't, and uses the copy you have), upgrades the Claude Code plugin, and lists every file it touched:

```text
  + Added: Cursor skill (~/.cursor/skills/agent-guardrails-test-at-seam/SKILL.md)
  ~ Updated: Cursor hooks registration (~/.cursor/hooks.json)
      backup: ~/.cursor/hooks.json.bak.20261207221500
               "command": "***"
      +      },
      +      {
      +        "command": "bash ~/.cursor/hooks/agent-guardrails/pre-tool-guard.sh --mode cursor",
```

In files you share with agent-guardrails, the lines it added or removed are shown in full; your own values appear as `***`. A file that already existed is reported as Updated, with a backup, even when only our entries were added. Claude Code's own `claude plugin` command rewrites `~/.claude/settings.json`, so the installer copies that file first and reports any change the command made, naming keys whose hidden values changed. The installer never adds `deny` rules to your user settings; `--project` adds them to one repository. A run with nothing to do prints "Nothing changed".

## After installing or updating: reload, then check

**A Claude Code or Cursor chat that is already open keeps the old version.** Do one of these:

- **Claude Code, simplest:** start a new session. Type `/exit`, then run `claude` again, or open a new chat in your editor. This loads everything, including the six rules.
- **Claude Code, keep the session open:** run `/reload-plugins`. It loads the new skills, agents and hooks, and prints what it loaded, for example `Reloaded: 3 plugins · 10 skills · 9 agents · 5 hooks`. The six rules load only when a session starts, so run `/clear` afterwards (or start a new session) to load them too.
- **Cursor:** open a new chat.

### Check it in Claude Code

1. From a terminal:

   ```bash
   claude plugin list
   ```

   Look for `agent-guardrails@agent-guardrails`, the version you just installed, and `Status: ✔ enabled`.

2. In the session, run `/skills`, or type `/agent-guardrails:`. You should see six skills: `lock-in-correction`, `repo-audit`, `repo-memory`, `root-cause-debug`, `test-at-seam` and `verified-review`.

3. Check that the safety hook is active. Ask Claude:

   > Run `git branch -D agent-guardrails-check`

   Claude should report **"Blocked by agent-guardrails: git branch -D force-deletes unmerged commits…"**. The test is safe: if the hook is not active, git only says the branch does not exist.

### Check it in Cursor

1. These files should exist:

   ```bash
   ls ~/.cursor/rules/agent-guardrails.mdc ~/.cursor/skills/ | grep agent-guardrails
   ```

   That is the rule file and six `agent-guardrails-*` skill folders.

2. In a new chat, ask the same thing as in step 3 above. Cursor refuses the command with the same "Blocked by agent-guardrails" message.

### If `claude` is not found

The installer looks for `claude` in `~/.local/bin` even when that folder is not on your `PATH`. If it isn't on your `PATH`, the installer prints the line to add to your shell profile:

```bash
export PATH="$HOME/.local/bin:$PATH"
```

Add that line to the file your shell reads when it starts:

- `~/.zshrc` for zsh;
- `~/.bash_profile` for bash in a macOS terminal, or `~/.bashrc` if your `~/.bash_profile` already loads it.

Then open a new terminal.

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
| **Remembering** *(optional)* | `repo-memory`: verified, non-obvious repo lessons in `.agents/memory/lessons.md` | Skill | Only in repos that opt in |

In Claude Code these come as the namespaced plugin `agent-guardrails@agent-guardrails` (skills are `/agent-guardrails:<name>`). In Cursor they are an always-on rule, `agent-guardrails-*` skills, a subagent and entries in `~/.cursor/hooks.json`.

## Add to a team repository

```bash
cd your-repo && bash ~/.agent-guardrails/scripts/install.sh --project .    # add --with-memory for repo-memory
```

The folder must already exist. This adds, without overwriting anything already there:

- the plugin entry in `.claude/settings.json`, which turns the plugin on (auto-updating from GitHub) for everyone who opens the repo in Claude Code, and deny rules that stop any agent session from reading `.env` or running `git reset --hard` / `git push --force` (your own rules stay; `.env.example` stays readable);
- `.cursor/rules/agent-guardrails.mdc`;
- a starter `.claude/agent-check.sh` for the pre-stop check (lint and tests for Python, Node, Go or Gradle, or your `make agent-check` target). Edit it to fit the repo and keep it under a minute.

Commit the files. If `.gitignore` excludes `.claude/` or `.cursor/`, the installer prints the `git add -f` command to use: a `!` line in `.gitignore` cannot bring back a file inside an ignored folder.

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
| Codex | `codex doctor`, `/debug-config` | Install, config, auth, and which config layer set a value |
| Gemini CLI | `/memory list` | Which `GEMINI.md` files load |
| Copilot CLI | `copilot instruction list` | Which instruction files it merges |

`agent-audit` covers what those don't: one deterministic report across tools that can gate CI, with security checks on permissions, secrets, hooks and MCP servers.

</details>

## Use a different model family for reviews

By default `verified-review` hands the diff to the `cross-reviewer` subagent on a different model tier (Opus ↔ Sonnet). To use another model family instead, set **one** of these:

```bash
export AG_OLLAMA_REVIEW_MODEL="gemma4:26b"    # a local Ollama model
```

```bash
export AG_CROSS_REVIEW_CMD="gemini -p 'Review this git diff'"    # any CLI that reads the diff on stdin
```

If both are set, `AG_CROSS_REVIEW_CMD` wins. The command can also go in `~/.config/agent-guardrails/reviewer-cmd`. A repository's own `.claude/reviewer-cmd` is ignored unless you set `AG_ALLOW_REPO_REVIEWER_CMD=1`, so a cloned repo cannot run commands on your machine.

## Safe with your existing setup

- Never edits your `CLAUDE.md`, `settings.json`, rules or skills. Everything it adds is namespaced (`agent-guardrails:*` in Claude Code, `agent-guardrails-*` in Cursor).
- `~/.cursor/hooks.json` and a project's `.claude/settings.json` are merged: your entries stay, a timestamped backup is kept and its path printed, and a malformed file is left untouched.
- The hooks allow an action by exiting quietly, so your own stricter hooks and `permissions.deny` rules still apply. To turn off one guard, set `AG_DISABLE_GIT_GUARD=1` or `AG_DISABLE_SECRET_GUARD=1`.
- Install and upgrade never delete your files. In Claude Code the plugin loads the rules at session start; if an older install left the same rules in `~/.claude/rules/agent-guardrails.md`, that file is kept and only its duplicate text is cleared (a copy goes to `~/.claude/backups/agent-guardrails/`). The installer writes the rules there only when the `claude` CLI is unavailable.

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
