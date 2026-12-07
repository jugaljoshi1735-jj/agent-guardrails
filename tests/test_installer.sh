#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
INSTALLER="${ROOT_DIR}/scripts/install.sh"

FAKE_HOME=$(mktemp -d)
TARGET_REPO=$(mktemp -d)
trap 'rm -rf "$FAKE_HOME" "$TARGET_REPO"' EXIT

# 1. Seed pre-existing personal Claude Code & Cursor configs that MUST NOT be overridden
mkdir -p \
  "${FAKE_HOME}/.claude/rules" \
  "${FAKE_HOME}/.cursor/rules" \
  "${FAKE_HOME}/.cursor/skills/my-personal-skill" \
  "${FAKE_HOME}/.cursor/agents"

echo "MY PERSONAL CLAUDE.MD CONTENT" > "${FAKE_HOME}/.claude/CLAUDE.md"
echo "MY EXISTING MODULAR RULE" > "${FAKE_HOME}/.claude/rules/personal.md"
cat << 'EOF' > "${FAKE_HOME}/.claude/settings.json"
{
  "model": "opus",
  "permissions": {
    "deny": ["Bash(sudo:*)"]
  }
}
EOF

echo "MY PERSONAL CURSOR RULE" > "${FAKE_HOME}/.cursor/rules/personal.mdc"
echo "MY PERSONAL SKILL" > "${FAKE_HOME}/.cursor/skills/my-personal-skill/SKILL.md"
echo "MY PERSONAL AGENT" > "${FAKE_HOME}/.cursor/agents/personal-agent.md"
cat << 'EOF' > "${FAKE_HOME}/.cursor/hooks.json"
{
  "version": 1,
  "hooks": {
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

# 2. Run installer (with empty PATH for claude so we test pure file/JSON behavior deterministically)
install_out=$(HOME="$FAKE_HOME" PATH="/usr/bin:/bin" bash "$INSTALLER" 2>&1)
[[ "$install_out" != *"AG_OLLAMA_REVIEW_MODEL"* ]] || { echo "FAIL unexpected Ollama prompt in install output: $install_out"; exit 1; }
# Run a second time to verify idempotency (no duplicate stop hooks)
HOME="$FAKE_HOME" PATH="/usr/bin:/bin" bash "$INSTALLER" >/dev/null

python3 - "$FAKE_HOME" <<'PY'
import json
import os
import sys

home = sys.argv[1]

# Pre-existing files untouched byte-for-byte
assert open(f"{home}/.claude/CLAUDE.md").read().strip() == "MY PERSONAL CLAUDE.MD CONTENT"
assert open(f"{home}/.claude/rules/personal.md").read().strip() == "MY EXISTING MODULAR RULE"
assert json.load(open(f"{home}/.claude/settings.json"))["permissions"]["deny"] == ["Bash(sudo:*)"]
assert open(f"{home}/.cursor/rules/personal.mdc").read().strip() == "MY PERSONAL CURSOR RULE"
assert open(f"{home}/.cursor/skills/my-personal-skill/SKILL.md").read().strip() == "MY PERSONAL SKILL"
assert open(f"{home}/.cursor/agents/personal-agent.md").read().strip() == "MY PERSONAL AGENT"

# New additive files installed
assert os.path.isfile(f"{home}/.claude/rules/agent-guardrails.md")
assert os.path.isfile(f"{home}/.cursor/rules/agent-guardrails.mdc")
assert os.path.isfile(f"{home}/.cursor/agents/agent-guardrails-cross-reviewer.md")
assert os.path.isfile(f"{home}/.cursor/skills/agent-guardrails-verified-review/SKILL.md")
lock_skill = open(f"{home}/.cursor/skills/agent-guardrails-lock-in-correction/SKILL.md").read()
assert "name: agent-guardrails-lock-in-correction" in lock_skill
assert os.access(f"{home}/.cursor/hooks/agent-guardrails/cursor-stop-check.sh", os.X_OK)
assert os.access(f"{home}/.cursor/hooks/agent-guardrails/cross-model-review.sh", os.X_OK)

# Cursor hooks.json merged & idempotent (1 existing stop hook + 1 agent-guardrails stop hook)
hooks = json.load(open(f"{home}/.cursor/hooks.json"))
assert hooks["hooks"]["afterFileEdit"] == [{"command": "prettier --write"}]
assert len(hooks["hooks"]["stop"]) == 2, hooks["hooks"]["stop"]
assert hooks["hooks"]["stop"][0] == {"command": "echo existing-user-stop-hook"}
assert "cursor-stop-check.sh" in hooks["hooks"]["stop"][1]["command"]
print("ok   user install preserves all existing Claude & Cursor configs and is idempotent")
PY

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
print("ok   --project handles null maps, backs up settings.json, and defaults to '.'")
PY

# 3b. Test mock claude CLI success/failure reporting & non-git AG_INSTALL_DIR protection
MOCK_BIN=$(mktemp -d)
cat << 'EOF' > "${MOCK_BIN}/claude"
#!/usr/bin/env bash
if [ "${MOCK_CLAUDE_FAIL:-0}" = "1" ]; then
  echo "simulated claude failure" >&2
  exit 1
fi
exit 0
EOF
chmod +x "${MOCK_BIN}/claude"

out=$(HOME="$FAKE_HOME" PATH="${MOCK_BIN}:/usr/bin:/bin" MOCK_CLAUDE_FAIL=1 bash "$INSTALLER" --claude-only 2>&1)
[[ "$out" == *"warning: simulated claude failure"* ]] || { echo "FAIL expected claude warning, got: $out"; rm -rf "$MOCK_BIN"; exit 1; }
out=$(HOME="$FAKE_HOME" PATH="${MOCK_BIN}:/usr/bin:/bin" MOCK_CLAUDE_FAIL=0 bash "$INSTALLER" --claude-only 2>&1)
[[ "$out" == *"enabled plugin agent-guardrails@agent-guardrails"* ]] || { echo "FAIL expected claude success, got: $out"; rm -rf "$MOCK_BIN"; exit 1; }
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

# 4. Test --uninstall leaves all pre-existing user files and hooks intact
HOME="$FAKE_HOME" PATH="/usr/bin:/bin" bash "$INSTALLER" --uninstall >/dev/null

python3 - "$FAKE_HOME" <<'PY'
import json
import os
import sys

home = sys.argv[1]
assert not os.path.exists(f"{home}/.claude/rules/agent-guardrails.md")
assert not os.path.exists(f"{home}/.cursor/rules/agent-guardrails.mdc")
assert not os.path.exists(f"{home}/.cursor/hooks/agent-guardrails")
assert open(f"{home}/.claude/CLAUDE.md").read().strip() == "MY PERSONAL CLAUDE.MD CONTENT"
assert open(f"{home}/.cursor/rules/personal.mdc").read().strip() == "MY PERSONAL CURSOR RULE"
hooks = json.load(open(f"{home}/.cursor/hooks.json"))
assert hooks["hooks"]["afterFileEdit"] == [{"command": "prettier --write"}]
assert hooks["hooks"]["stop"] == [{"command": "echo existing-user-stop-hook"}]
print("ok   --uninstall cleanly removes only agent-guardrails entries")
PY
