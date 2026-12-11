#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
INSTALLER="${ROOT_DIR}/scripts/install.sh"
CUR_VER="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' "${ROOT_DIR}/plugins/agent-guardrails/.claude-plugin/plugin.json")"

FAKE_HOME=$(mktemp -d)
TARGET_REPO=$(mktemp -d)
SNAPSHOT=$(mktemp)
trap 'rm -rf "$FAKE_HOME" "$TARGET_REPO" "$SNAPSHOT"' EXIT

# Install and upgrade runs may add or rewrite files but must never delete one the user already has.
snapshot_files() {
  (cd "$1" && find . \( -type f -o -type l \) | sort) > "$SNAPSHOT"
}
assert_nothing_deleted() {
  local gone
  gone=$(cd "$1" && while IFS= read -r f; do [ -e "$f" ] || [ -L "$f" ] || echo "$f"; done < "$SNAPSHOT")
  if [ -n "$gone" ]; then
    echo "FAIL $2 deleted files that were already on the machine:"
    echo "$gone"
    echo "Never delete a user's file during install/upgrade: clear the duplicated content and keep the file (only --uninstall removes files)."
    exit 1
  fi
}

# 1. Seed pre-existing personal Claude Code & Cursor configs — including overlapping skill names
#    (tdd, diagnosing-bugs, root-cause-debug) and existing beforeShellExecution/beforeReadFile/stop hooks!
mkdir -p \
  "${FAKE_HOME}/.claude/rules" \
  "${FAKE_HOME}/.claude/skills/tdd" \
  "${FAKE_HOME}/.claude/skills/root-cause-debug" \
  "${FAKE_HOME}/.cursor/rules" \
  "${FAKE_HOME}/.cursor/skills/my-personal-skill" \
  "${FAKE_HOME}/.cursor/skills/tdd" \
  "${FAKE_HOME}/.cursor/skills/diagnosing-bugs" \
  "${FAKE_HOME}/.cursor/skills/root-cause-debug" \
  "${FAKE_HOME}/.cursor/skills/repo-memory" \
  "${FAKE_HOME}/.cursor/agents"

echo "MY PERSONAL CLAUDE.MD CONTENT" > "${FAKE_HOME}/.claude/CLAUDE.md"
echo "MY EXISTING MODULAR RULE" > "${FAKE_HOME}/.claude/rules/personal.md"
echo "USER CLAUDE TDD SKILL" > "${FAKE_HOME}/.claude/skills/tdd/SKILL.md"
echo "USER CLAUDE DEBUG SKILL" > "${FAKE_HOME}/.claude/skills/root-cause-debug/SKILL.md"
cat << 'EOF' > "${FAKE_HOME}/.claude/settings.json"
{
  "model": "opus",
  "permissions": {
    "deny": ["Bash(sudo:*)"]
  },
  "hooks": {
    "PreToolUse": [
      {
        "matcher": "Bash",
        "hooks": [{"type": "command", "command": "~/.claude/hooks/user-git-guard.sh"}]
      }
    ]
  }
}
EOF

echo "MY PERSONAL CURSOR RULE" > "${FAKE_HOME}/.cursor/rules/personal.mdc"
echo "MY PERSONAL SKILL" > "${FAKE_HOME}/.cursor/skills/my-personal-skill/SKILL.md"
echo "USER CURSOR TDD SKILL" > "${FAKE_HOME}/.cursor/skills/tdd/SKILL.md"
echo "USER CURSOR DIAGNOSING BUGS SKILL" > "${FAKE_HOME}/.cursor/skills/diagnosing-bugs/SKILL.md"
echo "USER CURSOR ROOT CAUSE DEBUG SKILL" > "${FAKE_HOME}/.cursor/skills/root-cause-debug/SKILL.md"
echo "USER CURSOR REPO MEMORY SKILL" > "${FAKE_HOME}/.cursor/skills/repo-memory/SKILL.md"
echo "MY PERSONAL AGENT" > "${FAKE_HOME}/.cursor/agents/personal-agent.md"
cat << 'EOF' > "${FAKE_HOME}/.cursor/hooks.json"
{
  "version": 1,
  "hooks": {
    "beforeShellExecution": [
      {
        "command": "~/.cursor/hooks/existing-user-git-guard.sh"
      }
    ],
    "beforeReadFile": [
      {
        "command": "~/.cursor/hooks/existing-user-secret-guard.sh"
      }
    ],
    "afterFileEdit": [
      {
        "command": "prettier --write"
      }
    ],
    "stop": [
      {
        "command": "echo existing-user-stop-hook"
      }
    ]
  }
}
EOF

# 2. Run installer twice to verify exact Added -> Nothing changed reporting & zero-corruption
snapshot_files "$FAKE_HOME"
install_out=$(HOME="$FAKE_HOME" PATH="/usr/bin:/bin" bash "$INSTALLER" 2>&1)
assert_nothing_deleted "$FAKE_HOME" "first install"
[[ "$install_out" != *"AG_OLLAMA_REVIEW_MODEL"* ]] || { echo "FAIL unexpected Ollama prompt in install output: $install_out"; exit 1; }
[[ "$install_out" == *"+ Added: Cursor skill (~/.cursor/skills/agent-guardrails-repo-memory/SKILL.md)"* ]] || { echo "FAIL missing Added skill message: $install_out"; exit 1; }
[[ "$install_out" == *"+ Added: Claude Code rule"* ]] || { echo "FAIL missing Added Claude rule message: $install_out"; exit 1; }
[[ "$install_out" == *"+ Added: Cursor rule (~/.cursor/rules/agent-guardrails.mdc)"* ]] || { echo "FAIL report must name the file it wrote: $install_out"; exit 1; }
[[ "$install_out" == *"backup: ~/.cursor/hooks.json.bak."* ]] || { echo "FAIL hooks.json merge must print its backup path: $install_out"; exit 1; }
[[ "$install_out" == *"is not on your PATH"* ]] || { echo "FAIL expected PATH hint when ~/.local/bin is not on PATH: $install_out"; exit 1; }

bak_count_before=$(ls "${FAKE_HOME}/.cursor/hooks.json.bak."* 2>/dev/null | wc -l | tr -d ' ')
second_out=$(HOME="$FAKE_HOME" PATH="/usr/bin:/bin" bash "$INSTALLER" 2>&1)
bak_count_after=$(ls "${FAKE_HOME}/.cursor/hooks.json.bak."* 2>/dev/null | wc -l | tr -d ' ')
[ "$bak_count_before" = "$bak_count_after" ] || { echo "FAIL no-op run created extra backup file!"; exit 1; }
[[ "$second_out" == *"Nothing changed"* ]] || { echo "FAIL expected Nothing changed on second run, got: $second_out"; exit 1; }
[[ "$second_out" != *"+ Added:"* && "$second_out" != *"~ Updated:"* ]] || { echo "FAIL unexpected changes on second run: $second_out"; exit 1; }
on_path_out=$(HOME="$FAKE_HOME" PATH="${FAKE_HOME}/.local/bin:/usr/bin:/bin" bash "$INSTALLER" 2>&1)
[[ "$on_path_out" != *"is not on your PATH"* ]] || { echo "FAIL PATH hint shown although ~/.local/bin is on PATH: $on_path_out"; exit 1; }

# Simulate an upgrade where one new skill was added and one rule changed
rm -rf "${FAKE_HOME}/.cursor/skills/agent-guardrails-repo-memory"
echo "OLD VERSION" >> "${FAKE_HOME}/.claude/rules/agent-guardrails.md"
snapshot_files "$FAKE_HOME"
upgrade_out=$(HOME="$FAKE_HOME" PATH="/usr/bin:/bin" bash "$INSTALLER" 2>&1)
assert_nothing_deleted "$FAKE_HOME" "upgrade"
[[ "$upgrade_out" == *"+ Added: Cursor skill (~/.cursor/skills/agent-guardrails-repo-memory/SKILL.md)"* ]] || { echo "FAIL missing incremental Added message: $upgrade_out"; exit 1; }
[[ "$upgrade_out" == *"~ Updated: Claude Code rule"* ]] || { echo "FAIL missing incremental Updated message: $upgrade_out"; exit 1; }
[[ "$upgrade_out" == *"1 added, 1 updated"* ]] || { echo "FAIL expected 1 added, 1 updated count, got: $upgrade_out"; exit 1; }

python3 - "$FAKE_HOME" <<'PY'
import json
import os
import sys

home = sys.argv[1]

# Every pre-existing file, personal overlapping skill, and user hook untouched byte-for-byte
assert open(f"{home}/.claude/CLAUDE.md").read().strip() == "MY PERSONAL CLAUDE.MD CONTENT"
assert open(f"{home}/.claude/rules/personal.md").read().strip() == "MY EXISTING MODULAR RULE"
assert open(f"{home}/.claude/skills/tdd/SKILL.md").read().strip() == "USER CLAUDE TDD SKILL"
assert open(f"{home}/.claude/skills/root-cause-debug/SKILL.md").read().strip() == "USER CLAUDE DEBUG SKILL"
claude_settings = json.load(open(f"{home}/.claude/settings.json"))
assert claude_settings["permissions"]["deny"] == ["Bash(sudo:*)"]
assert claude_settings["hooks"]["PreToolUse"][0]["hooks"][0]["command"] == "~/.claude/hooks/user-git-guard.sh"

assert open(f"{home}/.cursor/rules/personal.mdc").read().strip() == "MY PERSONAL CURSOR RULE"
assert open(f"{home}/.cursor/skills/my-personal-skill/SKILL.md").read().strip() == "MY PERSONAL SKILL"
assert open(f"{home}/.cursor/skills/tdd/SKILL.md").read().strip() == "USER CURSOR TDD SKILL"
assert open(f"{home}/.cursor/skills/diagnosing-bugs/SKILL.md").read().strip() == "USER CURSOR DIAGNOSING BUGS SKILL"
assert open(f"{home}/.cursor/skills/root-cause-debug/SKILL.md").read().strip() == "USER CURSOR ROOT CAUSE DEBUG SKILL"
assert open(f"{home}/.cursor/skills/repo-memory/SKILL.md").read().strip() == "USER CURSOR REPO MEMORY SKILL"
assert open(f"{home}/.cursor/agents/personal-agent.md").read().strip() == "MY PERSONAL AGENT"

# All 6 namespaced Cursor skills + CLI symlink + 3 hook scripts installed cleanly
assert os.path.isfile(f"{home}/.claude/rules/agent-guardrails.md")
assert os.path.isfile(f"{home}/.cursor/rules/agent-guardrails.mdc")
assert os.path.isfile(f"{home}/.cursor/agents/agent-guardrails-cross-reviewer.md")
assert os.path.islink(f"{home}/.local/bin/agent-audit")
for slug in ("verified-review", "lock-in-correction", "root-cause-debug", "test-at-seam", "repo-memory", "repo-audit"):
    sfile = f"{home}/.cursor/skills/agent-guardrails-{slug}/SKILL.md"
    assert os.path.isfile(sfile), f"Missing {sfile}"
    assert f"name: agent-guardrails-{slug}" in open(sfile).read(), f"Bad frontmatter name in {sfile}"

for script in ("cursor-stop-check.sh", "pre-tool-guard.sh", "cross-model-review.sh"):
    assert os.access(f"{home}/.cursor/hooks/agent-guardrails/{script}", os.X_OK)

# Cursor hooks.json merged & idempotent across all 3 events while preserving existing user hooks
hooks = json.load(open(f"{home}/.cursor/hooks.json"))["hooks"]
assert hooks["afterFileEdit"] == [{"command": "prettier --write"}]

assert len(hooks["beforeShellExecution"]) == 2, hooks["beforeShellExecution"]
assert hooks["beforeShellExecution"][0] == {"command": "~/.cursor/hooks/existing-user-git-guard.sh"}
assert "pre-tool-guard.sh" in hooks["beforeShellExecution"][1]["command"]

assert len(hooks["beforeReadFile"]) == 2, hooks["beforeReadFile"]
assert hooks["beforeReadFile"][0] == {"command": "~/.cursor/hooks/existing-user-secret-guard.sh"}
assert "pre-tool-guard.sh" in hooks["beforeReadFile"][1]["command"]

assert len(hooks["stop"]) == 2, hooks["stop"]
assert hooks["stop"][0] == {"command": "echo existing-user-stop-hook"}
assert "cursor-stop-check.sh" in hooks["stop"][1]["command"]
print("ok   user install preserves all existing hooks & overlapping user skills without corruption")
PY

# 2b. Test malformed user hooks.json is NEVER corrupted or overwritten
MALFORMED_HOME=$(mktemp -d)
mkdir -p "${MALFORMED_HOME}/.cursor"
echo '{ broken json // user comment' > "${MALFORMED_HOME}/.cursor/hooks.json"
if HOME="$MALFORMED_HOME" PATH="/usr/bin:/bin" bash "$INSTALLER" --cursor-only >/dev/null 2>&1; then
  echo "FAIL installer should refuse malformed hooks.json rather than overwriting it"
  rm -rf "$MALFORMED_HOME"
  exit 1
fi
[[ "$(cat "${MALFORMED_HOME}/.cursor/hooks.json")" == "{ broken json // user comment" ]] || { echo "FAIL malformed hooks.json was modified!"; exit 1; }
rm -rf "$MALFORMED_HOME"
echo "ok   malformed user hooks.json refused safely without corruption"

# 2c. Test --uninstall on a hooks.json without a "hooks" key leaves it byte-for-byte untouched
MINIMAL_HOME=$(mktemp -d)
mkdir -p "${MINIMAL_HOME}/.cursor"
printf '{"hooks": {"afterFileEdit": [{"command": "prettier"}]}}\n' > "${MINIMAL_HOME}/.cursor/hooks.json"
HOME="$MINIMAL_HOME" PATH="/usr/bin:/bin" bash "$INSTALLER" --uninstall >/dev/null
[[ "$(cat "${MINIMAL_HOME}/.cursor/hooks.json")" == '{"hooks": {"afterFileEdit": [{"command": "prettier"}]}}' ]] || { echo "FAIL minimal hooks.json mutated!"; exit 1; }
rm -rf "$MINIMAL_HOME"
echo "ok   --uninstall leaves hooks.json without hooks key byte-for-byte untouched"

# 2d. JSON merges show what changed, but never a value the installer did not write (it may be a token)
MASK_HOME=$(mktemp -d)
mkdir -p "${MASK_HOME}/.cursor"
cat << 'EOF' > "${MASK_HOME}/.cursor/hooks.json"
{
  "version": 1,
  "hooks": {
    "beforeShellExecution": [
      {"command": "curl -H token:HOOKSECRET https://example.invalid/audit"}
    ]
  }
}
EOF
mask_out=$(HOME="$MASK_HOME" PATH="/usr/bin:/bin" bash "$INSTALLER" --cursor-only 2>&1)
mask_un=$(HOME="$MASK_HOME" PATH="/usr/bin:/bin" bash "$INSTALLER" --uninstall 2>&1)
rm -rf "$MASK_HOME"
[[ "$mask_out" != *"HOOKSECRET"* && "$mask_un" != *"HOOKSECRET"* ]] || { echo "FAIL a user's hook value was printed; mask values the installer did not write as ***: $mask_out $mask_un"; exit 1; }
[[ "$mask_out" == *'"command": "***"'* ]] || { echo "FAIL expected the user's hook command shown as ***: $mask_out"; exit 1; }
[[ "$mask_out" == *"+ "*"hooks/agent-guardrails/pre-tool-guard.sh --mode cursor"* ]] || { echo "FAIL expected the added hook entry as a + line: $mask_out"; exit 1; }
[[ "$mask_un" == *"- "*"hooks/agent-guardrails/pre-tool-guard.sh --mode cursor"* ]] || { echo "FAIL expected the removed hook entry as a - line: $mask_un"; exit 1; }

# A value at a place the installer manages is still the user's unless it is exactly what the installer writes.
LOOKALIKE_HOME=$(mktemp -d)
LOOKALIKE_REPO=$(mktemp -d)
mkdir -p "${LOOKALIKE_HOME}/.cursor" "${LOOKALIKE_REPO}/.claude"
cat << 'EOF' > "${LOOKALIKE_HOME}/.cursor/hooks.json"
{"version": "SECRETVER", "hooks": {"stop": [{"command": "my --token=tok9 ~/.cursor/hooks/agent-guardrails/x --api=SECRETAPI", "env": {"T": "tok8"}}]}}
EOF
echo '{"permissions":{"allow":["Bash(npm test)"]},"enabledPlugins":{"agent-guardrails@agent-guardrails":"SECRETPLUG"}}' > "${LOOKALIKE_REPO}/.claude/settings.json"
look_out=$(HOME="$LOOKALIKE_HOME" PATH="/usr/bin:/bin" bash "$INSTALLER" --cursor-only 2>&1)
look_out+=$(HOME="$LOOKALIKE_HOME" PATH="/usr/bin:/bin" bash "$INSTALLER" --project "$LOOKALIKE_REPO" 2>&1)
rm -rf "$LOOKALIKE_HOME" "$LOOKALIKE_REPO"
for secret in SECRETVER SECRETAPI tok8 tok9 SECRETPLUG; do
  [[ "$look_out" != *"$secret"* ]] || { echo "FAIL printed the user's value $secret; only values equal to what the installer writes may be unmasked: $look_out"; exit 1; }
done
echo "ok   hooks.json add/remove diffs show agent-guardrails lines and mask the user's values"

# 3. Test --project zero-override merge (including null enabledPlugins & default '.' arg)
mkdir -p "${TARGET_REPO}/.claude" "${TARGET_REPO}/.cursor/rules"
echo '{"permissions":{"allow":["Bash(npm test)"]},"enabledPlugins":null}' > "${TARGET_REPO}/.claude/settings.json"
echo "CUSTOM CHECK" > "${TARGET_REPO}/.claude/agent-check.sh"
echo "EXISTING PROJECT CURSOR RULE" > "${TARGET_REPO}/.cursor/rules/team.mdc"

(cd "$TARGET_REPO" && HOME="$FAKE_HOME" bash "$INSTALLER" --project >/dev/null)

python3 - "$TARGET_REPO" <<'PY'
import glob
import json
import os
import sys

repo = sys.argv[1]
settings = json.load(open(f"{repo}/.claude/settings.json"))
assert settings["permissions"]["allow"] == ["Bash(npm test)"]
assert settings["enabledPlugins"]["agent-guardrails@agent-guardrails"] is True
assert len(glob.glob(f"{repo}/.claude/settings.json.bak.*")) == 1
assert open(f"{repo}/.claude/agent-check.sh").read().strip() == "CUSTOM CHECK"
assert open(f"{repo}/.cursor/rules/team.mdc").read().strip() == "EXISTING PROJECT CURSOR RULE"
assert os.path.isfile(f"{repo}/.cursor/rules/agent-guardrails.mdc")
assert not os.path.exists(f"{repo}/.agents/memory"), "Default --project must NOT create .agents/memory without --with-memory"
print("ok   --project handles null maps, backs up settings.json, defaults to '.', and skips repo-memory unless opted in")
PY

# 3a. Test opt-in --project --with-memory (rejects missing --project, handles absent & no-newline .gitignore, preserves existing lessons.md)
if HOME="$FAKE_HOME" bash "$INSTALLER" --with-memory >/dev/null 2>&1; then
  echo "FAIL --with-memory without --project should exit non-zero"
  exit 1
fi

rm -f "${TARGET_REPO}/.gitignore"
(cd "$TARGET_REPO" && HOME="$FAKE_HOME" bash "$INSTALLER" --project --with-memory >/dev/null)
[[ "$(cat "${TARGET_REPO}/.gitignore")" == ".agents/memory/*.local.md" ]] || { echo "FAIL absent .gitignore init failed"; exit 1; }

printf 'node_modules/' > "${TARGET_REPO}/.gitignore"
(cd "$TARGET_REPO" && HOME="$FAKE_HOME" bash "$INSTALLER" --project --with-memory >/dev/null)
echo "CUSTOM TEAM LESSON" >> "${TARGET_REPO}/.agents/memory/lessons.md"
(cd "$TARGET_REPO" && HOME="$FAKE_HOME" bash "$INSTALLER" --project >/dev/null)
(cd "$TARGET_REPO" && HOME="$FAKE_HOME" bash "$INSTALLER" --project --with-memory >/dev/null)

python3 - "$TARGET_REPO" <<'PY'
import os
import sys

repo = sys.argv[1]
lessons = open(f"{repo}/.agents/memory/lessons.md").read()
assert "CUSTOM TEAM LESSON" in lessons, "Existing lessons.md was clobbered!"
gi_lines = open(f"{repo}/.gitignore").read().splitlines()
assert gi_lines == ["node_modules/", ".agents/memory/*.local.md"], gi_lines
print("ok   --project --with-memory validates flags and initializes lessons.md & .gitignore idempotently")
PY

# 3b. --with-verify / --with-review copy the team templates only when absent, and need --project
if HOME="$FAKE_HOME" bash "$INSTALLER" --with-review >/dev/null 2>&1; then
  echo "FAIL --with-review without --project should exit non-zero"
  exit 1
fi
(cd "$TARGET_REPO" && HOME="$FAKE_HOME" bash "$INSTALLER" --project --with-verify --with-review >/dev/null)
echo "TEAM VERIFY FLOW" >> "${TARGET_REPO}/.claude/skills/verify/SKILL.md"
echo "TEAM REVIEW ROW" >> "${TARGET_REPO}/REVIEW.md"
(cd "$TARGET_REPO" && HOME="$FAKE_HOME" bash "$INSTALLER" --project --with-verify --with-review >/dev/null)
grep -q "TEAM VERIFY FLOW" "${TARGET_REPO}/.claude/skills/verify/SKILL.md" || { echo "FAIL existing verify skill was overwritten"; exit 1; }
grep -q "TEAM REVIEW ROW" "${TARGET_REPO}/REVIEW.md" || { echo "FAIL existing REVIEW.md was overwritten"; exit 1; }
grep -q "^name: verify" "${TARGET_REPO}/.claude/skills/verify/SKILL.md" || { echo "FAIL verify skill template not copied"; exit 1; }
echo "ok   --project --with-verify --with-review add the team templates once and keep the team's edits"

# 3c. --project shows the settings diff with the team's values masked, and refuses a folder that does not exist
SECRET_REPO=$(mktemp -d)
mkdir -p "${SECRET_REPO}/.claude"
echo '{"permissions":{"allow":["Bash(npm test)"],"deny":["Bash(curl DENYSECRET *)"]},"env":{"API_TOKEN":"sk-test-SECRET123"}}' > "${SECRET_REPO}/.claude/settings.json"
proj_out=$(HOME="$FAKE_HOME" PATH="/usr/bin:/bin" bash "$INSTALLER" --project "$SECRET_REPO" 2>&1)
rerun_out=$(HOME="$FAKE_HOME" PATH="/usr/bin:/bin" bash "$INSTALLER" --project "$SECRET_REPO" 2>&1)
python3 - "$SECRET_REPO" "$ROOT_DIR/templates/project-settings.json" <<'PY'
import glob
import json
import sys

repo, tmpl_path = sys.argv[1], sys.argv[2]
settings = json.load(open(f"{repo}/.claude/settings.json"))
ours = json.load(open(tmpl_path))["permissions"]["deny"]
deny = settings["permissions"]["deny"]
assert deny[0] == "Bash(curl DENYSECRET *)", f"the team's own deny rule must stay first: {deny}"
assert deny[1:] == ours, f"expected our deny rules appended once, in template order: {deny}"
assert "Read(**/.env)" in ours and not any(r.startswith("Read(") and ".env.*)" in r for r in ours), \
    "deny rules must block .env but never .env.* as a whole: deny beats allow, so .env.example would become unreadable"
assert settings["permissions"]["allow"] == ["Bash(npm test)"]
assert len(glob.glob(f"{repo}/.claude/settings.json.bak.*")) == 1, "a re-run with nothing missing must not rewrite settings.json"
PY
rm -rf "$SECRET_REPO"
[[ "$proj_out" == *'+ '*'"Read(**/.env)"'* ]] || { echo "FAIL expected the added deny rule as a + line: $proj_out"; exit 1; }
[[ "$proj_out$rerun_out" != *"DENYSECRET"* ]] || { echo "FAIL printed the team's own deny rule; mask it as ***: $proj_out"; exit 1; }
[[ "$rerun_out" != *"settings.json.bak."* ]] || { echo "FAIL a re-run rewrote settings.json: $rerun_out"; exit 1; }
[[ "$proj_out" != *"SECRET123"* ]] || { echo "FAIL settings.json value printed; mask values the installer did not write as ***: $proj_out"; exit 1; }
[[ "$proj_out" == *'"API_TOKEN": "***"'* ]] || { echo "FAIL expected the neighbouring user value shown as ***: $proj_out"; exit 1; }
[[ "$proj_out" == *'+ '*'"agent-guardrails@agent-guardrails": true'* ]] || { echo "FAIL expected the added plugin entry as a + line: $proj_out"; exit 1; }
[[ "$proj_out" == *"backup: "*"/.claude/settings.json.bak."* ]] || { echo "FAIL expected settings.json backup path: $proj_out"; exit 1; }

MISSING_DIR="${TARGET_REPO}/no-such-folder/x"
if HOME="$FAKE_HOME" PATH="/usr/bin:/bin" bash "$INSTALLER" --project "$MISSING_DIR" >/dev/null 2>&1; then
  echo "FAIL --project with a missing folder must exit non-zero"; exit 1
fi
[ ! -e "${TARGET_REPO}/no-such-folder" ] || { echo "FAIL --project created a folder for a typo path"; exit 1; }
NOT_A_DIR=$(mktemp)
if HOME="$FAKE_HOME" PATH="/usr/bin:/bin" bash "$INSTALLER" --project "$NOT_A_DIR" >/dev/null 2>&1; then
  echo "FAIL --project with a file path must exit non-zero"; rm -f "$NOT_A_DIR"; exit 1
fi
rm -f "$NOT_A_DIR"
echo "ok   --project masks the team's settings values, prints the backup, and refuses missing folders"

# 3e. --project says what the new settings turn on and how to share files the repo's .gitignore hides
SHARE_REPO=$(mktemp -d)
PLAIN_REPO=$(mktemp -d)
NOGIT_DIR=$(mktemp -d)
git init -q "$SHARE_REPO" && git init -q "$PLAIN_REPO"
printf '.claude/\n.cursor/\n' > "${SHARE_REPO}/.gitignore"
share_out=$(HOME="$FAKE_HOME" PATH="/usr/bin:/bin" bash "$INSTALLER" --project "$SHARE_REPO" 2>&1)
plain_out=$(cd "$PLAIN_REPO" && HOME="$FAKE_HOME" PATH="/usr/bin:/bin" bash "$INSTALLER" --project 2>&1)
nogit_out=$(HOME="$FAKE_HOME" PATH="/usr/bin:/bin" bash "$INSTALLER" --project "$NOGIT_DIR" 2>&1)
(cd "$SHARE_REPO" && git add -f .claude/settings.json .claude/agent-check.sh .cursor/rules/agent-guardrails.mdc)
shared_rerun=$(HOME="$FAKE_HOME" PATH="/usr/bin:/bin" bash "$INSTALLER" --project "$SHARE_REPO" 2>&1)
rm -rf "$SHARE_REPO" "$PLAIN_REPO" "$NOGIT_DIR"
[[ "$share_out" == *"new file: turns on the agent-guardrails plugin"*"10 deny rules"* ]] || { echo "FAIL a new settings.json must say what it turns on: $share_out"; exit 1; }
[[ "$share_out" == *"for everyone who opens this repo"* ]] || { echo "FAIL must say committing turns the plugin on for the team: $share_out"; exit 1; }
[[ "$share_out" == *"git add -f .claude/settings.json .claude/agent-check.sh .cursor/rules/agent-guardrails.mdc"* ]] || { echo "FAIL gitignored files need the git add -f command: $share_out"; exit 1; }
[[ "$plain_out" == *"  git add .claude/settings.json"* && "$plain_out" != *"add -f"* ]] || { echo "FAIL a repo that does not ignore them needs plain git add, run from the repo: $plain_out"; exit 1; }
[[ "$nogit_out" != *"git add"* ]] || { echo "FAIL a folder outside git gets no git command: $nogit_out"; exit 1; }
[[ "$shared_rerun" != *"git add"* ]] || { echo "FAIL files already added need no reminder: $shared_rerun"; exit 1; }
HOME_ROOT=$(mktemp -d)
mkdir -p "${HOME_ROOT}/proj" && git init -q "${HOME_ROOT}/proj"
mkdir -p "${HOME_ROOT}/code/it's" && git init -q "${HOME_ROOT}/code/it's"
home_out=$(HOME="$HOME_ROOT" PATH="/usr/bin:/bin" bash "$INSTALLER" --project "${HOME_ROOT}/proj" --with-memory 2>&1)
home_out+=$(HOME="$HOME_ROOT" PATH="/usr/bin:/bin" bash "$INSTALLER" --project "${HOME_ROOT}/proj" 2>&1)
quoted_out=$(HOME="$HOME_ROOT" PATH="/usr/bin:/bin" bash "$INSTALLER" --project "${HOME_ROOT}/code/it's" 2>&1)
quoted_cd=$(printf '%s\n' "$quoted_out" | sed -n 's/^  \(cd .*\) && git add .*/\1/p')
quoted_dir=$(HOME="$HOME_ROOT" bash -c "${quoted_cd} && pwd")
rm -rf "$HOME_ROOT"
[[ "$quoted_cd" == "cd ~/"* && "$quoted_out" != *"$HOME_ROOT"* ]] || { echo "FAIL a path that needs quoting must still start with ~: $quoted_out"; exit 1; }
[[ "$quoted_dir" == */code/"it's" ]] || { echo "FAIL the printed cd must work when pasted: '$quoted_cd' -> '$quoted_dir'"; exit 1; }
[[ "$home_out" == *"cd ~/proj && git add "* ]] || { echo "FAIL the share command should cd to ~/proj: $home_out"; exit 1; }
[[ "$home_out" != *"$HOME_ROOT"* ]] || { echo "FAIL printed the home folder instead of ~ (it carries the username): $home_out"; exit 1; }
echo "ok   --project says what the settings turn on and prints the git add command when the repo ignores them"

# 3d. A re-run that cannot reach GitHub keeps going on the local copy and says it could not check
OFF_HOME=$(mktemp -d)
OFF_DIR="${OFF_HOME}/.agent-guardrails"
mkdir -p "$OFF_DIR"
(cd "$ROOT_DIR" && tar --exclude .git --exclude __pycache__ -cf - .) | (cd "$OFF_DIR" && tar -xf -)
git -C "$OFF_DIR" init -q
git -C "$OFF_DIR" add -A
git -C "$OFF_DIR" -c user.name=t -c user.email=t@example.invalid commit -qm local
git -C "$OFF_DIR" remote add origin "${OFF_HOME}/unreachable.git"
git -C "$OFF_DIR" config "branch.$(git -C "$OFF_DIR" rev-parse --abbrev-ref HEAD).remote" origin
git -C "$OFF_DIR" config "branch.$(git -C "$OFF_DIR" rev-parse --abbrev-ref HEAD).merge" refs/heads/main
HOME="$OFF_HOME" PATH="/usr/bin:/bin" bash -s -- --cursor-only < "$INSTALLER" >/dev/null 2>&1 || true
if ! off_out=$(HOME="$OFF_HOME" PATH="/usr/bin:/bin" bash -s -- --cursor-only < "$INSTALLER" 2>&1); then
  echo "FAIL offline re-run must finish on the local copy: $off_out"; rm -rf "$OFF_HOME"; exit 1
fi
rm -rf "$OFF_HOME"
[[ "$off_out" == *"Couldn't check for updates"* ]] || { echo "FAIL offline re-run must say it could not check for updates: $off_out"; exit 1; }
[[ "$off_out" != *"already up to date"* ]] || { echo "FAIL offline re-run must not claim up to date: $off_out"; exit 1; }
echo "ok   offline re-run continues on the local copy without claiming it is up to date"

# 3e. A python3 that cannot run (macOS stub without developer tools) stops the installer with a clear message
STUB_BIN=$(mktemp -d)
printf '#!/bin/sh\nexit 1\n' > "${STUB_BIN}/python3"
chmod +x "${STUB_BIN}/python3"
if stub_out=$(HOME="$FAKE_HOME" PATH="${STUB_BIN}:/usr/bin:/bin" bash "$INSTALLER" --cursor-only 2>&1); then
  echo "FAIL installer must stop when python3 cannot run"; rm -rf "$STUB_BIN"; exit 1
fi
rm -rf "$STUB_BIN"
[[ "$stub_out" == *"python3"*"xcode-select --install"* ]] || { echo "FAIL expected a python3 prerequisite message: $stub_out"; exit 1; }
echo "ok   missing python3 is reported before anything is installed"

# 3b. Test mock claude CLI success/failure reporting & non-git AG_INSTALL_DIR protection
MOCK_BIN=$(mktemp -d)
cat << 'EOF' > "${MOCK_BIN}/claude"
#!/usr/bin/env bash
# Mirrors the real CLI: `marketplace add` and `plugin install` exit 0 as no-ops when already present;
# only `plugin update` records the version the marketplace now serves (MOCK_CLAUDE_VER).
if [ "${MOCK_CLAUDE_FAIL:-0}" = "1" ]; then
  echo "simulated claude failure" >&2
  exit 1
fi
echo "$*" >> "${HOME}/.claude-mock-calls"
inst="${HOME}/.claude/plugins/installed_plugins.json"
record() {
  local en_flag="${1:-True}"
  mkdir -p "${HOME}/.claude/plugins"
  cat << JSON > "$inst"
{"version":2,"plugins":{"agent-guardrails@agent-guardrails":[{"scope":"user","version":"${MOCK_CLAUDE_VER:-1.3.0}"}]}}
JSON
  python3 - "${HOME}/.claude/settings.json" "$en_flag" <<'PY'
import json, os, sys
p, en = sys.argv[1], sys.argv[2] == "True"
d = json.load(open(p)) if os.path.isfile(p) else {}
d.setdefault("enabledPlugins", {})["agent-guardrails@agent-guardrails"] = en
# The real CLI rewrites the whole file and can normalise other values, such as a model alias.
if os.environ.get("MOCK_CLAUDE_MODEL_REWRITE") == "1" and d.get("model") == "opus":
    d["model"] = "opus[1m]"
    mp = d.get("extraKnownMarketplaces", {}).get("agent-guardrails")
    if isinstance(mp, dict):
        mp["autoUpdate"] = True
    d = dict(reversed(list(d.items())))
json.dump(d, open(p, "w"))
PY
}
if [ "${1:-}" = "plugin" ] && [ "${2:-}" = "install" ]; then
  if [ -f "$inst" ] && python3 -c 'import json,sys; entries=json.load(open(sys.argv[1])).get("plugins",{}).get("agent-guardrails@agent-guardrails",[]); sys.exit(0 if any(isinstance(e,dict) and e.get("scope") in ("user",None,"") for e in entries) else 1)' "$inst"; then
    exit 0
  fi
  if [ "${MOCK_CLAUDE_START_DISABLED:-0}" = "1" ]; then
    record "False"
  else
    record "True"
  fi
elif [ "${1:-}" = "plugin" ] && [ "${2:-}" = "update" ]; then
  record "True"
elif [ "${1:-}" = "plugin" ] && [ "${2:-}" = "enable" ]; then
  record "True"
fi
exit 0
EOF
chmod +x "${MOCK_BIN}/claude"

out=$(HOME="$FAKE_HOME" PATH="${MOCK_BIN}:/usr/bin:/bin" MOCK_CLAUDE_FAIL=1 bash "$INSTALLER" --claude-only 2>&1)
[[ "$out" == *"warning: simulated claude failure"* ]] || { echo "FAIL expected claude warning, got: $out"; rm -rf "$MOCK_BIN"; exit 1; }
[ -f "${FAKE_HOME}/.claude/rules/agent-guardrails.md" ] || { echo "FAIL rules file must stay as the fallback when the plugin cannot be installed"; rm -rf "$MOCK_BIN"; exit 1; }

snapshot_files "$FAKE_HOME"
out=$(HOME="$FAKE_HOME" PATH="${MOCK_BIN}:/usr/bin:/bin" MOCK_CLAUDE_FAIL=0 MOCK_CLAUDE_VER="1.2.0" bash "$INSTALLER" --claude-only 2>&1)
assert_nothing_deleted "$FAKE_HOME" "plugin install"
[[ "$out" == *"+ Added: Claude Code plugin (agent-guardrails@agent-guardrails v1.2.0)"* ]] || { echo "FAIL expected claude Added v1.2.0, got: $out"; rm -rf "$MOCK_BIN"; exit 1; }
[[ "$out" == *"~ Updated: Claude Code rule (~/.claude/rules/agent-guardrails.md): cleared"*"duplicate lines"* ]] || { echo "FAIL expected duplicate rules to be cleared, got: $out"; rm -rf "$MOCK_BIN"; exit 1; }
rules_bak=$(ls "${FAKE_HOME}/.claude/backups/agent-guardrails/agent-guardrails.md."* 2>/dev/null | head -n 1)
[ -n "$rules_bak" ] && grep -q "Engineering standards" "$rules_bak" || { echo "FAIL clearing the rules file must keep a backup of the old text"; rm -rf "$MOCK_BIN"; exit 1; }
[[ "$out" == *"backup: ~/.claude/backups/agent-guardrails/agent-guardrails.md."* ]] || { echo "FAIL expected the rules backup path in the report: $out"; rm -rf "$MOCK_BIN"; exit 1; }
[ -f "${FAKE_HOME}/.claude/rules/agent-guardrails.md" ] && ! grep -q "Engineering standards" "${FAKE_HOME}/.claude/rules/agent-guardrails.md" \
  || { echo "FAIL rules file must be kept but emptied of the rules the plugin already loads"; rm -rf "$MOCK_BIN"; exit 1; }
[ "$(cat "${FAKE_HOME}/.claude/rules/personal.md")" = "MY EXISTING MODULAR RULE" ] || { echo "FAIL personal rule touched"; rm -rf "$MOCK_BIN"; exit 1; }

out=$(HOME="$FAKE_HOME" PATH="${MOCK_BIN}:/usr/bin:/bin" MOCK_CLAUDE_FAIL=0 MOCK_CLAUDE_VER="$CUR_VER" bash "$INSTALLER" --claude-only 2>&1)
[[ "$out" == *"~ Updated: Claude Code plugin (agent-guardrails@agent-guardrails v1.2.0 -> v${CUR_VER})"* ]] || { echo "FAIL expected claude Updated v1.2.0 -> v${CUR_VER}, got: $out"; rm -rf "$MOCK_BIN"; exit 1; }
grep -q "^plugin marketplace update agent-guardrails" "${FAKE_HOME}/.claude-mock-calls" || { echo "FAIL upgrade must refresh the marketplace"; rm -rf "$MOCK_BIN"; exit 1; }

out=$(HOME="$FAKE_HOME" PATH="${MOCK_BIN}:/usr/bin:/bin" MOCK_CLAUDE_FAIL=0 MOCK_CLAUDE_VER="$CUR_VER" bash "$INSTALLER" --claude-only 2>&1)
[[ "$out" == *"Nothing changed"* ]] || { echo "FAIL expected claude Nothing changed on repeat run, got: $out"; rm -rf "$MOCK_BIN"; exit 1; }

STALE_HOME=$(mktemp -d)
out_first=$(HOME="$STALE_HOME" PATH="${MOCK_BIN}:/usr/bin:/bin" MOCK_CLAUDE_FAIL=0 MOCK_CLAUDE_VER="0.9.0" bash "$INSTALLER" --claude-only 2>&1)
out_second=$(HOME="$STALE_HOME" PATH="${MOCK_BIN}:/usr/bin:/bin" MOCK_CLAUDE_FAIL=0 MOCK_CLAUDE_VER="0.9.0" bash "$INSTALLER" --claude-only 2>&1)
rm -rf "$STALE_HOME"
[[ "$out_first" == *"Claude Code reports agent-guardrails@agent-guardrails v0.9.0"* ]] || { echo "FAIL expected version-mismatch warning on first run, got: $out_first"; rm -rf "$MOCK_BIN"; exit 1; }
[[ "$out_first" != *"✔ agent-guardrails (v${CUR_VER}) synced"* ]] || { echo "FAIL must not claim v${CUR_VER} synced while Claude reports v0.9.0: $out_first"; rm -rf "$MOCK_BIN"; exit 1; }
[[ "$out_second" == *"see the version warning above"* ]] || { echo "FAIL expected repeat mismatch message on second run, got: $out_second"; rm -rf "$MOCK_BIN"; exit 1; }
[[ "$out_second" != *"already up to date"* ]] || { echo "FAIL must not claim up to date while versions differ: $out_second"; rm -rf "$MOCK_BIN"; exit 1; }

# Project-only plugin entry must not mask missing user-scope install, and symlinked rules file target must never be truncated
SCOPE_HOME=$(mktemp -d)
EXT_RULES=$(mktemp)
printf 'Engineering standards from `agent-guardrails`:\nUSER SYMLINKED RULES TARGET\n' > "$EXT_RULES"
mkdir -p "${SCOPE_HOME}/.claude/plugins" "${SCOPE_HOME}/.claude/rules"
ln -s "$EXT_RULES" "${SCOPE_HOME}/.claude/rules/agent-guardrails.md"
cat << 'JSON' > "${SCOPE_HOME}/.claude/plugins/installed_plugins.json"
{"version":2,"plugins":{"agent-guardrails@agent-guardrails":[{"scope":"project","version":"1.2.0"}]}}
JSON
HOME="$SCOPE_HOME" PATH="${MOCK_BIN}:/usr/bin:/bin" MOCK_CLAUDE_FAIL=0 MOCK_CLAUDE_START_DISABLED=1 MOCK_CLAUDE_VER="$CUR_VER" bash "$INSTALLER" --claude-only >/dev/null 2>&1
grep -q "^plugin install agent-guardrails@agent-guardrails --scope user$" "${SCOPE_HOME}/.claude-mock-calls" \
  || { echo "FAIL project-scoped entry masked user-scope plugin install: $(cat "${SCOPE_HOME}/.claude-mock-calls")"; rm -rf "$SCOPE_HOME" "$EXT_RULES" "$MOCK_BIN"; exit 1; }
grep -q "^plugin enable agent-guardrails@agent-guardrails --scope user$" "${SCOPE_HOME}/.claude-mock-calls" \
  || { echo "FAIL disabled plugin was not enabled with --scope user: $(cat "${SCOPE_HOME}/.claude-mock-calls")"; rm -rf "$SCOPE_HOME" "$EXT_RULES" "$MOCK_BIN"; exit 1; }
grep -q "USER SYMLINKED RULES TARGET" "$EXT_RULES" \
  || { echo "FAIL clear_duplicate_user_rules truncated symlink target!"; rm -rf "$SCOPE_HOME" "$EXT_RULES" "$MOCK_BIN"; exit 1; }
rm -rf "$SCOPE_HOME" "$EXT_RULES"

# 3f. A user settings file the plugin command rewrites is backed up and reported; no deny rules are added at user scope
USER_HOME=$(mktemp -d)
mkdir -p "${USER_HOME}/.claude" "${USER_HOME}/.cursor"
printf '{\n  "model": "opus",\n  "permissions": {"allow": ["Bash(npm test)"]},\n  "env": {"MY_TOKEN": "USERSECRET42"},\n  "extraKnownMarketplaces": {"agent-guardrails": {"source": {"source": "git", "url": "https://x.invalid/agent-guardrails.git"}, "token": "MPSECRET7"}}\n}\n' > "${USER_HOME}/.claude/settings.json"
cp "${USER_HOME}/.claude/settings.json" "${USER_HOME}/settings.orig"
echo '{"version": 1, "hooks": {"stop": [{"command": "my-own-hook.sh"}]}}' > "${USER_HOME}/.cursor/hooks.json"
user_out=$(HOME="$USER_HOME" PATH="${MOCK_BIN}:/usr/bin:/bin" MOCK_CLAUDE_FAIL=0 MOCK_CLAUDE_VER="$CUR_VER" MOCK_CLAUDE_MODEL_REWRITE=1 bash "$INSTALLER" 2>&1)
user_rerun=$(HOME="$USER_HOME" PATH="${MOCK_BIN}:/usr/bin:/bin" MOCK_CLAUDE_FAIL=0 MOCK_CLAUDE_VER="$CUR_VER" MOCK_CLAUDE_MODEL_REWRITE=1 bash "$INSTALLER" 2>&1)
settings_baks=$( (ls "${USER_HOME}/.claude/"settings.json.bak.* 2>/dev/null || true) | wc -l | tr -d ' ')
first_bak=$( (ls "${USER_HOME}/.claude/"settings.json.bak.* 2>/dev/null || true) | head -1)
python3 - "${USER_HOME}/.claude/settings.json" <<'PY2' || { rm -rf "$USER_HOME" "$MOCK_BIN"; exit 1; }
import json, sys
d = json.load(open(sys.argv[1]))
assert "deny" not in d.get("permissions", {}), f"the user install must never add deny rules: {d}"
assert d["permissions"]["allow"] == ["Bash(npm test)"] and d["env"] == {"MY_TOKEN": "USERSECRET42"}, d
PY2
cmp -s "$first_bak" "${USER_HOME}/settings.orig" || { echo "FAIL the settings backup must hold the file as it was before the plugin command"; rm -rf "$USER_HOME" "$MOCK_BIN"; exit 1; }
rm -rf "$USER_HOME"
[[ "$user_out" == *"~ Updated: Claude Code user settings (~/.claude/settings.json, rewritten by Claude Code's plugin command)"* ]] || { echo "FAIL the plugin command's change to settings.json must be reported: $user_out"; rm -rf "$MOCK_BIN"; exit 1; }
[[ "$user_out" == *"backup: ~/.claude/settings.json.bak."* ]] || { echo "FAIL expected the settings.json backup path: $user_out"; rm -rf "$MOCK_BIN"; exit 1; }
[[ "$user_out" == *'+ '*'"agent-guardrails@agent-guardrails": true'* ]] || { echo "FAIL expected the plugin entry as a + line: $user_out"; rm -rf "$MOCK_BIN"; exit 1; }
[[ "$user_out" != *'-  "env"'* && "$user_out" != *'-  "model"'* ]] || { echo "FAIL keys the CLI only reordered must not show as removed: $user_out"; rm -rf "$MOCK_BIN"; exit 1; }
[[ "$user_out" == *"changed, values hidden: model"* ]] || { echo "FAIL a masked value that changed must still be named: $user_out"; rm -rf "$MOCK_BIN"; exit 1; }
[[ "$user_out$user_rerun" != *"MPSECRET7"* ]] || { echo "FAIL a marketplace entry that is not exactly ours must stay masked: $user_out"; rm -rf "$MOCK_BIN"; exit 1; }
[[ "$user_out$user_rerun" != *"USERSECRET42"* ]] || { echo "FAIL printed the user's own value: $user_out"; rm -rf "$MOCK_BIN"; exit 1; }
[[ "$user_out" == *"~ Updated: Cursor hooks registration (~/.cursor/hooks.json)"* ]] || { echo "FAIL a hooks.json that already existed was updated, not added: $user_out"; rm -rf "$MOCK_BIN"; exit 1; }
[[ "$user_out$user_rerun" != *"configs untouched"* ]] || { echo "FAIL 'existing configs untouched' is not true when files were merged: $user_out"; rm -rf "$MOCK_BIN"; exit 1; }
[[ "$user_out" == *"your own settings and hooks kept"* ]] || { echo "FAIL expected the accurate summary: $user_out"; rm -rf "$MOCK_BIN"; exit 1; }
[ "$settings_baks" = "1" ] || { echo "FAIL a re-run with nothing to do must not back up settings.json again ($settings_baks backups)"; rm -rf "$MOCK_BIN"; exit 1; }
[[ "$user_rerun" == *"Nothing changed"* ]] || { echo "FAIL expected Nothing changed on the re-run: $user_rerun"; rm -rf "$MOCK_BIN"; exit 1; }
echo "ok   user install backs up and reports the plugin command's settings.json change, adds no deny rules, says Updated for merged files"
rm -rf "$MOCK_BIN"

NON_GIT_DIR=$(mktemp -d)
touch "${NON_GIT_DIR}/important_user_file.txt"
if AG_INSTALL_DIR="$NON_GIT_DIR" bash < "$INSTALLER" >/dev/null 2>&1; then
  echo "FAIL bootstrap overwrote non-git directory!"
  rm -rf "$NON_GIT_DIR"
  exit 1
fi
[ -f "${NON_GIT_DIR}/important_user_file.txt" ] || { echo "FAIL user file deleted!"; exit 1; }
rm -rf "$NON_GIT_DIR"
echo "ok   claude CLI status reporting and non-git bootstrap directory protection verified"

# 3g. Codex: installs the same plugin through Codex's own plugin command, backs up config.toml, says to trust the hooks
CODEX_BIN_DIR=$(mktemp -d)
CODEX_HOME_DIR=$(mktemp -d)
cat << 'EOF' > "${CODEX_BIN_DIR}/codex"
#!/usr/bin/env bash
# Mirrors codex 0.177: `plugin list` prints "PLUGIN  STATUS  VERSION  SOURCE"; `marketplace add` writes config.toml.
echo "$*" >> "${HOME}/.codex-mock-calls"
state="${HOME}/.codex-mock-version"
case "$1 $2" in
  "plugin list")
    echo "PLUGIN                             STATUS              VERSION  SOURCE"
    if [ -f "$state" ]; then
      echo "agent-guardrails@agent-guardrails  installed, enabled  $(cat "$state")    /src"
    else
      echo "agent-guardrails@agent-guardrails  not installed       ${MOCK_CODEX_VER}    /src"
    fi ;;
  "plugin add") echo "${MOCK_CODEX_VER}" > "$state" ;;
  "plugin remove")
    if [ "${MOCK_CODEX_REMOVE_FAIL:-0}" = "1" ]; then
      echo "Error: simulated remove failure" >&2
      exit 1
    fi
    rm -f "$state" ;;
  "plugin marketplace")
    if [ "$3" = "add" ] && ! grep -q agent-guardrails "${HOME}/.codex/config.toml" 2>/dev/null; then
      mkdir -p "${HOME}/.codex"
      printf '\n[marketplaces.agent-guardrails]\nsource = "%s"\n' "$4" >> "${HOME}/.codex/config.toml"
    fi
    if [ "$3" = "upgrade" ]; then
      echo "Error: marketplace is not configured as a Git marketplace" >&2
      exit 1
    fi
    ;;
esac
exit 0
EOF
chmod +x "${CODEX_BIN_DIR}/codex"
mkdir -p "${CODEX_HOME_DIR}/.codex"
printf 'model = "my-model"\n' > "${CODEX_HOME_DIR}/.codex/config.toml"
run_codex() {
  local ver="$1"
  shift
  env -u CODEX_HOME HOME="$CODEX_HOME_DIR" PATH="${CODEX_BIN_DIR}:/usr/bin:/bin" MOCK_CODEX_VER="$ver" bash "$INSTALLER" "$@" 2>&1
}
fail_codex() {
  echo "FAIL $1"
  rm -rf "$CODEX_BIN_DIR" "$CODEX_HOME_DIR"
  exit 1
}

snapshot_files "$CODEX_HOME_DIR"
out=$(run_codex "1.6.0" --codex-only)
assert_nothing_deleted "$CODEX_HOME_DIR" "Codex install"
[[ "$out" == *"+ Added: Codex plugin (agent-guardrails@agent-guardrails v1.6.0): skills and hooks"* ]] || fail_codex "expected Codex plugin Added, got: $out"
[[ "$out" == *"run /hooks and trust the agent-guardrails hooks"* ]] || fail_codex "a new Codex install must say to trust the hooks: $out"
[[ "$out" == *"~ Updated: Codex config (~/.codex/config.toml, written by Codex's plugin command)"*"backup: ~/.codex/config.toml.bak."* ]] || fail_codex "expected the config.toml change reported with a backup: $out"
grep -q 'model = "my-model"' "${CODEX_HOME_DIR}/.codex/config.toml" || fail_codex "the user's Codex config lost its own settings"
grep -q "^plugin add agent-guardrails@agent-guardrails$" "${CODEX_HOME_DIR}/.codex-mock-calls" || fail_codex "expected codex plugin add in the calls log"

out=$(run_codex "$CUR_VER" --codex-only)
[[ "$out" == *"~ Updated: Codex plugin (agent-guardrails@agent-guardrails v1.6.0 -> v${CUR_VER})"* ]] || fail_codex "expected Codex Updated v1.6.0 -> v${CUR_VER}, got: $out"
[[ "$out" == *"run /hooks"* ]] || fail_codex "an upgrade changes the hooks' hash, so it must say to trust them again: $out"

out=$(run_codex "$CUR_VER" --codex-only)
[[ "$out" == *"Nothing changed"* && "$out" != *"run /hooks"* ]] || fail_codex "expected Nothing changed and no trust hint on a repeat run, got: $out"

out=$(MOCK_CODEX_REMOVE_FAIL=1 run_codex "$CUR_VER" --uninstall)
[[ "$out" == *"Codex plugin was not removed: Error: simulated remove failure"* && "$out" != *"Removed: Codex plugin"* ]] \
  || fail_codex "a failed codex plugin remove must be reported, not claimed as removed: $out"
out=$(run_codex "$CUR_VER" --uninstall)
[[ "$out" == *"Removed: Codex plugin (agent-guardrails@agent-guardrails)"* ]] || fail_codex "expected Codex plugin removed, got: $out"

out=$(run_codex "$CUR_VER")
[[ "$out" == *"+ Added: Codex plugin"* && "$out" == *"Codex chat"* ]] || fail_codex "the default install must add Codex when codex is on PATH: $out"

if out=$(env -u CODEX_HOME HOME="$CODEX_HOME_DIR" PATH="/usr/bin:/bin" bash "$INSTALLER" --codex-only 2>&1); then
  fail_codex "--codex-only without codex on PATH must fail"
fi
[[ "$out" == *"codex is not on PATH"* ]] || fail_codex "expected a clear message when codex is missing: $out"

FRESH_CODEX_HOME=$(mktemp -d)
out=$(env -u CODEX_HOME HOME="$FRESH_CODEX_HOME" PATH="${CODEX_BIN_DIR}:/usr/bin:/bin" MOCK_CODEX_VER="$CUR_VER" bash "$INSTALLER" --codex-only 2>&1)
[[ "$out" == *"+ Added: Codex config (~/.codex/config.toml, written by Codex's plugin command)"* ]] \
  || { rm -rf "$FRESH_CODEX_HOME"; fail_codex "a config.toml that Codex creates must be reported as added: $out"; }
[[ "$out" != *"config.toml.bak."* ]] || { rm -rf "$FRESH_CODEX_HOME"; fail_codex "there was no earlier config.toml to back up: $out"; }
rm -rf "$FRESH_CODEX_HOME" "$CODEX_BIN_DIR" "$CODEX_HOME_DIR"
echo "ok   Codex: plugin added and upgraded through codex's own command, config.toml backed up, trust hint shown, uninstall removes it"

# 4. Test --uninstall leaves all pre-existing user files, overlapping skills, and user hooks intact (and second --uninstall reports Nothing changed)
HOME="$FAKE_HOME" PATH="/usr/bin:/bin" bash "$INSTALLER" --uninstall >/dev/null
uninstall_repeat=$(HOME="$FAKE_HOME" PATH="/usr/bin:/bin" bash "$INSTALLER" --uninstall 2>&1)
[[ "$uninstall_repeat" == *"Nothing changed"* ]] || { echo "FAIL expected Nothing changed on second uninstall, got: $uninstall_repeat"; exit 1; }

python3 - "$FAKE_HOME" <<'PY'
import json
import os
import sys

home = sys.argv[1]
assert not os.path.exists(f"{home}/.claude/rules/agent-guardrails.md")
assert not os.path.exists(f"{home}/.cursor/rules/agent-guardrails.mdc")
assert not os.path.exists(f"{home}/.cursor/hooks/agent-guardrails")
for slug in ("verified-review", "lock-in-correction", "root-cause-debug", "test-at-seam", "repo-memory", "repo-audit"):
    assert not os.path.exists(f"{home}/.cursor/skills/agent-guardrails-{slug}")
assert not os.path.exists(f"{home}/.local/bin/agent-audit")

# User's own overlapping skills & hooks remain completely intact
assert open(f"{home}/.claude/CLAUDE.md").read().strip() == "MY PERSONAL CLAUDE.MD CONTENT"
assert open(f"{home}/.claude/skills/root-cause-debug/SKILL.md").read().strip() == "USER CLAUDE DEBUG SKILL"
assert open(f"{home}/.cursor/rules/personal.mdc").read().strip() == "MY PERSONAL CURSOR RULE"
assert open(f"{home}/.cursor/skills/tdd/SKILL.md").read().strip() == "USER CURSOR TDD SKILL"
assert open(f"{home}/.cursor/skills/root-cause-debug/SKILL.md").read().strip() == "USER CURSOR ROOT CAUSE DEBUG SKILL"
assert open(f"{home}/.cursor/skills/repo-memory/SKILL.md").read().strip() == "USER CURSOR REPO MEMORY SKILL"

hooks = json.load(open(f"{home}/.cursor/hooks.json"))["hooks"]
assert hooks["beforeShellExecution"] == [{"command": "~/.cursor/hooks/existing-user-git-guard.sh"}]
assert hooks["beforeReadFile"] == [{"command": "~/.cursor/hooks/existing-user-secret-guard.sh"}]
assert hooks["afterFileEdit"] == [{"command": "prettier --write"}]
assert hooks["stop"] == [{"command": "echo existing-user-stop-hook"}]
print("ok   --uninstall cleanly removes only agent-guardrails entries while preserving all user hooks & skills")
PY
