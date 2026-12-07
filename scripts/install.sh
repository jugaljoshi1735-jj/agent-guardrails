#!/usr/bin/env bash
# Zero-override installer for agent-guardrails across Claude Code and Cursor.
#
# Usage:
#   One-line team install (Claude Code + Cursor, user scope):
#     curl -fsSL https://raw.githubusercontent.com/jugaljoshi1735-jj/agent-guardrails/main/scripts/install.sh | bash
#   Local checkout install:
#     bash scripts/install.sh [--cursor-only | --claude-only]
#   Add to a specific repository without overriding existing repo settings:
#     bash scripts/install.sh --project [/path/to/repo] [--with-memory]
#   Cleanly remove only agent-guardrails entries:
#     bash scripts/install.sh --uninstall
set -euo pipefail

REPO_URL="${AG_REPO_URL:-https://github.com/jugaljoshi1735-jj/agent-guardrails.git}"
MARKETPLACE_NAME="agent-guardrails"
PLUGIN_ID="agent-guardrails@${MARKETPLACE_NAME}"
CURSOR_STOP_CMD="bash ~/.cursor/hooks/agent-guardrails/cursor-stop-check.sh"
CURSOR_GUARD_CMD="bash ~/.cursor/hooks/agent-guardrails/pre-tool-guard.sh --mode cursor"

# Support `curl ... | bash` by cloning/updating ~/.agent-guardrails first (never deleting non-git user directories).
SCRIPT_PATH="${BASH_SOURCE[0]:-}"
if [ -z "$SCRIPT_PATH" ] || [ ! -f "$(cd "$(dirname "$SCRIPT_PATH")/.." 2>/dev/null && pwd)/plugins/agent-guardrails/.claude-plugin/plugin.json" ]; then
  CLONE_DIR="${AG_INSTALL_DIR:-${HOME}/.agent-guardrails}"
  if [ -d "${CLONE_DIR}/.git" ]; then
    echo "Updating ${CLONE_DIR}..."
    git -C "$CLONE_DIR" pull --ff-only -q
  elif [ -e "$CLONE_DIR" ] && [ -n "$(ls -A "$CLONE_DIR" 2>/dev/null || true)" ]; then
    echo "Error: ${CLONE_DIR} already exists and is not a git repository. Set AG_INSTALL_DIR to an empty path." >&2
    exit 1
  else
    echo "Cloning ${REPO_URL} into ${CLONE_DIR}..."
    git clone -q "$REPO_URL" "$CLONE_DIR"
  fi
  exec bash "${CLONE_DIR}/scripts/install.sh" "$@"
fi

ROOT_DIR="$(cd "$(dirname "$SCRIPT_PATH")/.." && pwd)"

find_claude_bin() {
  if command -v claude >/dev/null 2>&1; then
    command -v claude
  elif [ -x "${HOME}/.local/bin/claude" ]; then
    echo "${HOME}/.local/bin/claude"
  else
    echo ""
  fi
}

# Shared atomic JSON updater with timestamped backup on actual modification.
json_merge_tool() {
  python3 - "$@" <<'PY'
import copy
import datetime
import json
import os
import shutil
import sys
import tempfile

action = sys.argv[1]
target_file = sys.argv[2]

if os.path.exists(target_file):
    existed = True
    with open(target_file, "r", encoding="utf-8") as f:
        raw = f.read().strip()
    try:
        data = json.loads(raw) if raw else {}
    except json.JSONDecodeError as exc:
        raise SystemExit(f"Refusing to modify malformed JSON in {target_file}: {exc}")
else:
    existed = False
    data = {}

if not isinstance(data, dict):
    raise SystemExit(f"Refusing to modify non-object JSON in {target_file}")

before = copy.deepcopy(data)

if action in ("cursor-hooks-add", "cursor-hooks-remove"):
    guard_cmd = sys.argv[3]
    stop_cmd = sys.argv[4]
    marker = "hooks/agent-guardrails/"
    if not existed and action == "cursor-hooks-remove":
        sys.exit(0)
    hooks = data.get("hooks")
    if hooks is None:
        if action == "cursor-hooks-remove":
            sys.exit(0)
        hooks = {}
        data["hooks"] = hooks
    if action == "cursor-hooks-add":
        data.setdefault("version", 1)
    if not isinstance(hooks, dict):
        raise SystemExit(f"Refusing to modify non-object 'hooks' key in {target_file}")

    managed_events = {
        "beforeShellExecution": {"command": guard_cmd, "timeout": 10, "failClosed": False},
        "beforeReadFile": {"command": guard_cmd, "timeout": 10, "failClosed": False},
        "stop": {"command": stop_cmd},
    }

    for event_name, desired_entry in managed_events.items():
        cur_list = hooks.get(event_name)
        if cur_list is None:
            if action == "cursor-hooks-remove":
                continue
            cur_list = []
        if not isinstance(cur_list, list):
            raise SystemExit(f"Refusing to modify non-list 'hooks.{event_name}' in {target_file}")

        filtered = [
            item for item in cur_list
            if not (isinstance(item, dict) and marker in str(item.get("command", "")))
        ]
        if action == "cursor-hooks-add":
            hooks[event_name] = [*filtered, desired_entry]
        else:
            if filtered:
                hooks[event_name] = filtered
            else:
                hooks.pop(event_name, None)

elif action == "project-settings-merge":
    tmpl_path = sys.argv[3]
    with open(tmpl_path, "r", encoding="utf-8") as f:
        tmpl = json.load(f)
    for top_key in ("extraKnownMarketplaces", "enabledPlugins"):
        existing = data.get(top_key)
        if existing is None:
            existing = {}
            data[top_key] = existing
        if not isinstance(existing, dict):
            raise SystemExit(f"Refusing to modify non-object '{top_key}' in {target_file}")
        for k, v in tmpl.get(top_key, {}).items():
            existing.setdefault(k, v)

if data != before or (not existed and action != "cursor-hooks-remove"):
    parent = os.path.dirname(os.path.abspath(target_file))
    os.makedirs(parent, exist_ok=True)
    if existed:
        ts = datetime.datetime.now().strftime("%Y%m%d%H%M%S")
        shutil.copy2(target_file, f"{target_file}.bak.{ts}")
    fd, tmp_path = tempfile.mkstemp(dir=parent, prefix=".tmp.", suffix=".json")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as out:
            json.dump(data, out, indent=2)
            out.write("\n")
        os.replace(tmp_path, target_file)
    except Exception:
        if os.path.exists(tmp_path):
            os.unlink(tmp_path)
        raise
PY
}

install_cursor_derived_skill() {
  local skill_slug="$1"
  local dst_dir="${HOME}/.cursor/skills/agent-guardrails-${skill_slug}"
  mkdir -p "$dst_dir"
  sed "s/^name: ${skill_slug}$/name: agent-guardrails-${skill_slug}/" \
    "${ROOT_DIR}/plugins/agent-guardrails/skills/${skill_slug}/SKILL.md" \
    > "${dst_dir}/SKILL.md"
}

install_cursor_user() {
  mkdir -p \
    "${HOME}/.cursor/rules" \
    "${HOME}/.cursor/agents" \
    "${HOME}/.cursor/skills/agent-guardrails-verified-review" \
    "${HOME}/.cursor/hooks/agent-guardrails"

  cp "${ROOT_DIR}/cursor/rules/agent-guardrails.mdc" "${HOME}/.cursor/rules/agent-guardrails.mdc"
  cp "${ROOT_DIR}/cursor/agents/agent-guardrails-cross-reviewer.md" "${HOME}/.cursor/agents/agent-guardrails-cross-reviewer.md"
  cp "${ROOT_DIR}/cursor/skills/agent-guardrails-verified-review/SKILL.md" "${HOME}/.cursor/skills/agent-guardrails-verified-review/SKILL.md"

  for slug in "lock-in-correction" "root-cause-debug" "test-at-seam" "repo-memory"; do
    install_cursor_derived_skill "$slug"
  done

  cp "${ROOT_DIR}/cursor/hooks/cursor-stop-check.sh" "${HOME}/.cursor/hooks/agent-guardrails/cursor-stop-check.sh"
  cp "${ROOT_DIR}/plugins/agent-guardrails/scripts/pre-tool-guard.sh" "${HOME}/.cursor/hooks/agent-guardrails/pre-tool-guard.sh"
  cp "${ROOT_DIR}/plugins/agent-guardrails/scripts/cross-model-review.sh" "${HOME}/.cursor/hooks/agent-guardrails/cross-model-review.sh"
  chmod +x \
    "${HOME}/.cursor/hooks/agent-guardrails/cursor-stop-check.sh" \
    "${HOME}/.cursor/hooks/agent-guardrails/pre-tool-guard.sh" \
    "${HOME}/.cursor/hooks/agent-guardrails/cross-model-review.sh"

  json_merge_tool "cursor-hooks-add" "${HOME}/.cursor/hooks.json" "$CURSOR_GUARD_CMD" "$CURSOR_STOP_CMD"
  echo "✔ Cursor: installed additive rules, 5 skills, subagent, and pre-tool/stop hooks under ~/.cursor/ (existing configs preserved)."
}

install_claude_user() {
  mkdir -p "${HOME}/.claude/rules"
  cp "${ROOT_DIR}/plugins/agent-guardrails/rules.md" "${HOME}/.claude/rules/agent-guardrails.md"
  echo "✔ Claude Code: installed modular rule ~/.claude/rules/agent-guardrails.md (~/.claude/CLAUDE.md untouched)."

  local claude_bin
  claude_bin="$(find_claude_bin)"
  if [ -z "$claude_bin" ]; then
    echo "ℹ Claude CLI not found on PATH; skipped 'claude plugin install' (modular rule is already in place)."
    return 0
  fi

  local src="$REPO_URL"
  if [ "${AG_LOCAL_MARKETPLACE:-0}" = "1" ]; then
    src="$ROOT_DIR"
  fi

  if ! "$claude_bin" plugin marketplace add "$src" >/dev/null 2>&1; then
    "$claude_bin" plugin marketplace update "$MARKETPLACE_NAME" >/dev/null 2>&1 \
      || "$claude_bin" plugin marketplace add "$ROOT_DIR" >/dev/null 2>&1 \
      || true
  fi

  local err_out
  if err_out=$("$claude_bin" plugin install "$PLUGIN_ID" --scope user 2>&1) \
    || err_out=$("$claude_bin" plugin update "$PLUGIN_ID" 2>&1); then
    echo "✔ Claude Code: enabled plugin ${PLUGIN_ID} in user scope (existing settings.json preserved)."
  else
    echo "⚠ Claude Code plugin install warning: ${err_out}" >&2
  fi
}

install_project() {
  local target_repo="$1"
  local with_memory="$2"
  mkdir -p "${target_repo}/.claude" "${target_repo}/.cursor/rules"

  json_merge_tool "project-settings-merge" "${target_repo}/.claude/settings.json" "${ROOT_DIR}/templates/project-settings.json"
  echo "✔ Merged ${PLUGIN_ID} into ${target_repo}/.claude/settings.json (existing settings preserved)."

  cp "${ROOT_DIR}/cursor/rules/agent-guardrails.mdc" "${target_repo}/.cursor/rules/agent-guardrails.mdc"
  echo "✔ Added ${target_repo}/.cursor/rules/agent-guardrails.mdc."

  if [ ! -f "${target_repo}/.claude/agent-check.sh" ] && [ ! -f "${target_repo}/.cursor/agent-check.sh" ]; then
    cp "${ROOT_DIR}/templates/agent-check.sh" "${target_repo}/.claude/agent-check.sh"
    chmod +x "${target_repo}/.claude/agent-check.sh"
    echo "✔ Created starter ${target_repo}/.claude/agent-check.sh (used by both Claude Code and Cursor)."
  else
    echo "ℹ Kept existing agent-check.sh untouched."
  fi

  if [ "$with_memory" = "1" ]; then
    mkdir -p "${target_repo}/.agents/memory"
    if [ ! -f "${target_repo}/.agents/memory/lessons.md" ]; then
      cat << 'EOF' > "${target_repo}/.agents/memory/lessons.md"
# Repository Engineering Lessons

Verified, non-obvious repository gotchas that cannot be enforced deterministically by a test or linter (capped at 40 active entries).

## Proposed Rules (Awaiting Human Approval)
EOF
      echo "✔ Initialized optional ${target_repo}/.agents/memory/lessons.md."
    else
      echo "ℹ Kept existing ${target_repo}/.agents/memory/lessons.md untouched."
    fi

    local gitignore="${target_repo}/.gitignore"
    if [ ! -f "$gitignore" ] || ! grep -qxF ".agents/memory/*.local.md" "$gitignore"; then
      if [ -f "$gitignore" ] && [ -s "$gitignore" ] && [ "$(tail -c 1 "$gitignore" | wc -l | tr -d ' ')" = "0" ]; then
        printf '\n' >> "$gitignore"
      fi
      printf '.agents/memory/*.local.md\n' >> "$gitignore"
      echo "✔ Added .agents/memory/*.local.md to ${gitignore}."
    fi
  fi
}

uninstall_all() {
  rm -f "${HOME}/.claude/rules/agent-guardrails.md"
  local claude_bin
  claude_bin="$(find_claude_bin)"
  if [ -n "$claude_bin" ]; then
    "$claude_bin" plugin uninstall "$PLUGIN_ID" --scope user >/dev/null 2>&1 || true
  fi

  rm -f \
    "${HOME}/.cursor/rules/agent-guardrails.mdc" \
    "${HOME}/.cursor/agents/agent-guardrails-cross-reviewer.md"
  rm -rf \
    "${HOME}/.cursor/skills/agent-guardrails-verified-review" \
    "${HOME}/.cursor/skills/agent-guardrails-lock-in-correction" \
    "${HOME}/.cursor/skills/agent-guardrails-root-cause-debug" \
    "${HOME}/.cursor/skills/agent-guardrails-test-at-seam" \
    "${HOME}/.cursor/skills/agent-guardrails-repo-memory" \
    "${HOME}/.cursor/hooks/agent-guardrails"
  json_merge_tool "cursor-hooks-remove" "${HOME}/.cursor/hooks.json" "$CURSOR_GUARD_CMD" "$CURSOR_STOP_CMD"

  echo "✔ Uninstalled agent-guardrails from Claude Code and Cursor (all other user configs left intact)."
}

MODE="both"
PROJECT_DIR=""
WITH_MEMORY="0"
while [ $# -gt 0 ]; do
  case "$1" in
    --cursor-only) MODE="cursor"; shift ;;
    --claude-only) MODE="claude"; shift ;;
    --uninstall) MODE="uninstall"; shift ;;
    --with-memory) WITH_MEMORY="1"; shift ;;
    --project)
      MODE="project"
      if [ $# -ge 2 ] && [[ "${2:-}" != --* ]]; then
        PROJECT_DIR="$2"
        shift 2
      else
        PROJECT_DIR="."
        shift 1
      fi
      ;;
    -h|--help)
      sed -n '2,12p' "$SCRIPT_PATH" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

if [ "$WITH_MEMORY" = "1" ] && [ "$MODE" != "project" ]; then
  echo "Error: --with-memory requires --project." >&2
  exit 1
fi

case "$MODE" in
  uninstall) uninstall_all ;;
  project) install_project "$PROJECT_DIR" "$WITH_MEMORY" ;;
  cursor) install_cursor_user ;;
  claude) install_claude_user ;;
  both)
    install_claude_user
    install_cursor_user
    echo ""
    echo "Done! Start a new Claude Code / Cursor chat (or run /reload-plugins in Claude Code)."
    ;;
esac
