#!/usr/bin/env bash
# Zero-override installer for agent-guardrails across Claude Code and Cursor.
#
# Usage:
#   One-line team install (Claude Code + Cursor, user scope):
#     curl -fsSL https://raw.githubusercontent.com/jugaljoshi1735-jj/agent-guardrails/main/scripts/install.sh | bash
#   Local checkout install:
#     bash scripts/install.sh [--cursor-only | --claude-only]
#   Add to a specific repository without overriding existing repo settings:
#     bash scripts/install.sh --project [/path/to/repo]
#   Cleanly remove only agent-guardrails entries:
#     bash scripts/install.sh --uninstall
set -euo pipefail

REPO_URL="${AG_REPO_URL:-https://github.com/jugaljoshi1735-jj/agent-guardrails.git}"
MARKETPLACE_NAME="agent-guardrails"
PLUGIN_ID="agent-guardrails@${MARKETPLACE_NAME}"
CURSOR_HOOK_CMD="bash ~/.cursor/hooks/agent-guardrails/cursor-stop-check.sh"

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
    data = json.loads(raw) if raw else {}
else:
    existed = False
    data = {}

if not isinstance(data, dict):
    raise SystemExit(f"Refusing to modify non-object JSON in {target_file}")

before = copy.deepcopy(data)

if action in ("cursor-hook-add", "cursor-hook-remove"):
    hook_cmd = sys.argv[3]
    marker = "hooks/agent-guardrails/cursor-stop-check.sh"
    if not existed and action == "cursor-hook-remove":
        sys.exit(0)
    data.setdefault("version", 1)
    hooks = data.get("hooks")
    if hooks is None:
        hooks = {}
        data["hooks"] = hooks
    if not isinstance(hooks, dict):
        raise SystemExit(f"Refusing to modify non-object 'hooks' key in {target_file}")
    stop_list = hooks.get("stop")
    if stop_list is None:
        stop_list = []
    if not isinstance(stop_list, list):
        raise SystemExit(f"Refusing to modify non-list 'hooks.stop' in {target_file}")

    filtered = [
        item for item in stop_list
        if not (isinstance(item, dict) and marker in str(item.get("command", "")))
    ]
    if action == "cursor-hook-add":
        hooks["stop"] = [*filtered, {"command": hook_cmd}]
    else:
        if filtered:
            hooks["stop"] = filtered
        else:
            hooks.pop("stop", None)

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

if data != before or (not existed and action != "cursor-hook-remove"):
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

install_cursor_user() {
  mkdir -p \
    "${HOME}/.cursor/rules" \
    "${HOME}/.cursor/agents" \
    "${HOME}/.cursor/skills/agent-guardrails-verified-review" \
    "${HOME}/.cursor/skills/agent-guardrails-lock-in-correction" \
    "${HOME}/.cursor/hooks/agent-guardrails"

  cp "${ROOT_DIR}/cursor/rules/agent-guardrails.mdc" "${HOME}/.cursor/rules/agent-guardrails.mdc"
  cp "${ROOT_DIR}/cursor/agents/agent-guardrails-cross-reviewer.md" "${HOME}/.cursor/agents/agent-guardrails-cross-reviewer.md"
  cp "${ROOT_DIR}/cursor/skills/agent-guardrails-verified-review/SKILL.md" "${HOME}/.cursor/skills/agent-guardrails-verified-review/SKILL.md"

  sed 's/^name: lock-in-correction$/name: agent-guardrails-lock-in-correction/' \
    "${ROOT_DIR}/plugins/agent-guardrails/skills/lock-in-correction/SKILL.md" \
    > "${HOME}/.cursor/skills/agent-guardrails-lock-in-correction/SKILL.md"

  cp "${ROOT_DIR}/cursor/hooks/cursor-stop-check.sh" "${HOME}/.cursor/hooks/agent-guardrails/cursor-stop-check.sh"
  cp "${ROOT_DIR}/plugins/agent-guardrails/scripts/cross-model-review.sh" "${HOME}/.cursor/hooks/agent-guardrails/cross-model-review.sh"
  chmod +x \
    "${HOME}/.cursor/hooks/agent-guardrails/cursor-stop-check.sh" \
    "${HOME}/.cursor/hooks/agent-guardrails/cross-model-review.sh"

  json_merge_tool "cursor-hook-add" "${HOME}/.cursor/hooks.json" "$CURSOR_HOOK_CMD"
  echo "✔ Cursor: installed additive rules, skills, subagent, and stop hook under ~/.cursor/ (existing configs preserved)."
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
    "${HOME}/.cursor/hooks/agent-guardrails"
  json_merge_tool "cursor-hook-remove" "${HOME}/.cursor/hooks.json" "$CURSOR_HOOK_CMD"

  echo "✔ Uninstalled agent-guardrails from Claude Code and Cursor (all other user configs left intact)."
}

MODE="both"
PROJECT_DIR=""
while [ $# -gt 0 ]; do
  case "$1" in
    --cursor-only) MODE="cursor"; shift ;;
    --claude-only) MODE="claude"; shift ;;
    --uninstall) MODE="uninstall"; shift ;;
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

case "$MODE" in
  uninstall) uninstall_all ;;
  project) install_project "$PROJECT_DIR" ;;
  cursor) install_cursor_user ;;
  claude) install_claude_user ;;
  both)
    install_claude_user
    install_cursor_user
    echo ""
    echo "Done! Start a new Claude Code / Cursor chat (or run /reload-plugins in Claude Code)."
    echo "Optional cross-family local reviewer (~/.zshrc):"
    echo "  export AG_OLLAMA_REVIEW_MODEL=\"gemma4:26b\""
    ;;
esac
