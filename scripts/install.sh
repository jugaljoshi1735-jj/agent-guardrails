#!/usr/bin/env bash
# Zero-override, idempotent installer for agent-guardrails across Claude Code, Cursor and Codex.
#
# Usage:
#   One-line team install (Claude Code + Cursor, and Codex when it is on PATH; user scope):
#     curl -fsSL https://raw.githubusercontent.com/jugaljoshi1735-jj/agent-guardrails/main/scripts/install.sh | bash
#   Local checkout install:
#     bash scripts/install.sh [--cursor-only | --claude-only | --codex-only]
#   Add to a specific repository without overriding existing repo settings:
#     bash scripts/install.sh --project [/path/to/repo] [--with-verify] [--with-review] [--with-memory]
#   Cleanly remove only agent-guardrails entries:
#     bash scripts/install.sh --uninstall
set -euo pipefail

REPO_URL="${AG_REPO_URL:-https://github.com/jugaljoshi1735-jj/agent-guardrails.git}"
MARKETPLACE_NAME="agent-guardrails"
PLUGIN_ID="agent-guardrails@${MARKETPLACE_NAME}"
CURSOR_STOP_CMD="bash ~/.cursor/hooks/agent-guardrails/cursor-stop-check.sh"
CURSOR_GUARD_CMD="bash ~/.cursor/hooks/agent-guardrails/pre-tool-guard.sh --mode cursor"
USER_RULES_FILE="${HOME}/.claude/rules/agent-guardrails.md"
RULES_MARKER='Engineering standards from `agent-guardrails`'

# Support `curl ... | bash` by cloning/updating ~/.agent-guardrails first (never deleting non-git user directories).
SCRIPT_PATH="${BASH_SOURCE[0]:-}"
if [ -z "$SCRIPT_PATH" ] || [ ! -f "$(cd "$(dirname "$SCRIPT_PATH")/.." 2>/dev/null && pwd)/plugins/agent-guardrails/.claude-plugin/plugin.json" ]; then
  CLONE_DIR="${AG_INSTALL_DIR:-${HOME}/.agent-guardrails}"
  # macOS ships git and python3 stubs that exist on PATH but only offer to install the developer tools.
  if ! git --version >/dev/null 2>&1; then
    echo "Error: git is required but cannot run. On macOS, install the developer tools: xcode-select --install" >&2
    exit 1
  fi
  if [ -d "${CLONE_DIR}/.git" ]; then
    if ! pull_err="$(git -C "$CLONE_DIR" pull --ff-only -q 2>&1)"; then
      echo "warning: couldn't update ${CLONE_DIR}: ${pull_err%%$'\n'*}" >&2
      echo "         Using the local copy." >&2
      export AG_UPDATE_CHECK_FAILED=1
    fi
  elif [ -e "$CLONE_DIR" ] && [ -n "$(ls -A "$CLONE_DIR" 2>/dev/null || true)" ]; then
    echo "Error: ${CLONE_DIR} already exists and is not a git repository. Set AG_INSTALL_DIR to an empty path." >&2
    exit 1
  else
    git clone -q "$REPO_URL" "$CLONE_DIR"
  fi
  exec bash "${CLONE_DIR}/scripts/install.sh" "$@"
fi

if ! python3 -c '' >/dev/null 2>&1; then
  echo "Error: python3 is required but cannot run. On macOS, install the developer tools: xcode-select --install" >&2
  exit 1
fi

ROOT_DIR="$(cd "$(dirname "$SCRIPT_PATH")/.." && pwd)"
PLUGIN_VERSION="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' "${ROOT_DIR}/plugins/agent-guardrails/.claude-plugin/plugin.json")"

ADDED=()
UPDATED=()
REMOVED=()
VERSION_MISMATCH="0"
CODEX_HOOKS_NEED_TRUST="0"

# An optional second argument is a block of detail lines printed under the item.
with_detail() {
  if [ -n "${2:-}" ]; then printf '%s\n%s' "$1" "$2"; else printf '%s' "$1"; fi
}
record_add() { ADDED+=("$(with_detail "$1" "${2:-}")"); }
record_update() { UPDATED+=("$(with_detail "$1" "${2:-}")"); }
record_remove() { REMOVED+=("$(with_detail "$1" "${2:-}")"); }

tilde() {
  case "$1" in
    "$HOME") printf '~' ;;
    "$HOME"/*) printf '~%s' "${1#"$HOME"}" ;;
    *) printf '%s' "$1" ;;
  esac
}

# Copy file only when missing or content differs; preserves mtime and reports exact Added/Updated status.
sync_file() {
  local src="$1"
  local dst="$2"
  local label="$3"
  local mode_exec="${4:-0}"

  if [ ! -f "$dst" ]; then
    mkdir -p "$(dirname "$dst")"
    cp "$src" "$dst"
    [ "$mode_exec" = "1" ] && chmod +x "$dst"
    record_add "$label ($(tilde "$dst"))"
    return 0
  fi

  local content_same="0"
  if cmp -s "$src" "$dst"; then
    content_same="1"
  fi

  if [ "$content_same" = "1" ]; then
    if [ "$mode_exec" = "1" ] && [ ! -x "$dst" ]; then
      chmod +x "$dst"
      record_update "$label ($(tilde "$dst")): +x permission"
    fi
    return 0
  fi

  cp "$src" "$dst"
  [ "$mode_exec" = "1" ] && chmod +x "$dst"
  record_update "$label ($(tilde "$dst"))"
}

find_claude_bin() {
  if command -v claude >/dev/null 2>&1; then
    command -v claude
  elif [ -x "${HOME}/.local/bin/claude" ]; then
    echo "${HOME}/.local/bin/claude"
  else
    echo ""
  fi
}

claude_installed_state() {
  python3 - "${HOME}/.claude/plugins/installed_plugins.json" "${HOME}/.claude/settings.json" "$PLUGIN_ID" <<'PY'
import json
import os
import sys

inst_path, settings_path, plugin_id = sys.argv[1], sys.argv[2], sys.argv[3]
ver = ""
enabled = False

if os.path.isfile(inst_path):
    try:
        entries = json.load(open(inst_path, encoding="utf-8")).get("plugins", {}).get(plugin_id, [])
        if isinstance(entries, list) and entries:
            chosen = next(
                (e for e in entries if isinstance(e, dict) and e.get("scope") in ("user", None, "")),
                None,
            )
            if isinstance(chosen, dict):
                ver = str(chosen.get("version") or "")
    except Exception:
        pass

if os.path.isfile(settings_path):
    try:
        enabled = json.load(open(settings_path, encoding="utf-8")).get("enabledPlugins", {}).get(plugin_id) is True
    except Exception:
        pass

print(f"{ver}|{1 if enabled else 0}")
PY
}

# Shared atomic JSON updater with timestamped backup on actual modification.
# Prints one of: ADDED, UPDATED, REMOVED, UNCHANGED on stdout.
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
HOOK_MARKER = "hooks/agent-guardrails/"
MAX_DIFF_LINES = 30


def tilde(path):
    home = os.path.expanduser("~")
    if home and home != "/" and (path == home or path.startswith(home + os.sep)):
        return "~" + path[len(home):]
    return path


def written_by_us(path, node):
    # Only an exact match with what the installer writes counts: a user's own value at the same
    # place (an older hook entry with extra fields, a custom version, their own plugin setting) stays masked.
    if action.startswith("cursor-hooks"):
        if path == ("version",):
            return node == 1
        return len(path) == 3 and path[0] == "hooks" and node in our_hook_entries
    if len(path) == 3 and path[:2] == ("permissions", "deny"):
        return isinstance(node, str) and node in our_deny_rules
    return len(path) == 2 and our_settings_values.get((path[0], path[1]), object()) == node


def mask(node, path=()):
    # Shared config files can hold tokens (env blocks, hook commands), so only values the
    # installer itself wrote are ever printed; every other value is shown as ***.
    if written_by_us(path, node):
        return node
    if isinstance(node, dict):
        return {k: mask(v, path + (k,)) for k, v in node.items()}
    if isinstance(node, list):
        return [mask(v, path + (i,)) for i, v in enumerate(node)]
    return "***"


def change_detail(old, new, backup):
    import difflib

    lines = []
    if backup:
        lines.append(f"backup: {tilde(backup)}")
    if old is None:
        if action == "project-settings-merge":
            return [
                "      new file: turns on the agent-guardrails plugin (auto-updates from GitHub) and adds "
                f"{len(our_deny_rules)} deny rules for `.env` files and destructive git commands"
            ]
        # A new file holds only what the installer wrote; the report line already says it was added.
        return ["      new file"]
    a = json.dumps(mask(old), indent=2).splitlines()
    b = json.dumps(mask(new), indent=2).splitlines()
    diff = []
    for line in list(difflib.unified_diff(a, b, lineterm="", n=1))[2:]:
        if line.startswith("@@"):
            if diff:
                diff.append(" ...")
            continue
        diff.append(line)
    if len(diff) > MAX_DIFF_LINES:
        extra = len(diff) - MAX_DIFF_LINES
        diff = diff[:MAX_DIFF_LINES] + [f" ... {extra} more lines" + (" (see backup)" if backup else "")]
    home = os.path.expanduser("~")
    shown = [ln.replace(home + "/", "~/") if home not in ("", "/") else ln for ln in lines + diff]
    return ["      " + ln for ln in shown]


def hidden_changes(old, new, path=()):
    """Key paths whose value changed although the masked diff shows the same `***` on both sides."""
    if isinstance(old, dict) and isinstance(new, dict):
        return [p for k in sorted(set(old) & set(new), key=str) for p in hidden_changes(old[k], new[k], path + (k,))]
    if old != new and json.dumps(mask(old, path)) == json.dumps(mask(new, path)):
        return [".".join(str(p) for p in path)]
    return []


def load_json(path):
    with open(path, "r", encoding="utf-8") as f:
        raw = f.read().strip()
    return json.loads(raw) if raw else {}


if action == "describe-change":
    before_path, plugin_id, marketplace, repo_url, root_dir = sys.argv[3:8]
    our_deny_rules = set()
    our_hook_entries = []
    our_settings_values = {("enabledPlugins", plugin_id): True}
    try:
        new = load_json(target_file) if os.path.exists(target_file) else {}
        old = load_json(before_path) if before_path else None
    except (OSError, json.JSONDecodeError):
        print("UPDATED" if before_path else "ADDED")
        if before_path:
            print(f"      backup: {tilde(before_path)}")
        print("      not valid JSON before or after; compare it with the backup")
        raise SystemExit(0)
    marketplaces = new.get("extraKnownMarketplaces") if isinstance(new, dict) else None
    entry = marketplaces.get(marketplace) if isinstance(marketplaces, dict) else None
    # Shown only when it is exactly the source the plugin command registers; anything else the user added stays masked.
    if isinstance(entry, dict) and isinstance(entry.get("autoUpdate", False), bool):
        source = {k: v for k, v in entry.items() if k != "autoUpdate"}
        if source in ({"source": {"source": "git", "url": repo_url}}, {"source": {"source": "directory", "path": root_dir}}):
            our_settings_values[("extraKnownMarketplaces", marketplace)] = entry
    print("ADDED" if old is None else "UPDATED")
    if old is None:
        raise SystemExit(0)
    # The CLI may reorder keys; sorting both sides keeps the diff to real changes.
    def by_key(node):
        return json.loads(json.dumps(node, sort_keys=True))
    lines = change_detail(by_key(old), by_key(new), before_path)
    hidden = hidden_changes(old, new)
    if hidden:
        lines.append("      changed, values hidden: " + ", ".join(hidden))
    if old == new:
        lines.append("      reformatted only; no setting changed")
    for line in lines:
        print(line)
    raise SystemExit(0)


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
had_ours = False
our_settings_values = {}
our_deny_rules = set()
our_hook_entries = []

if action in ("cursor-hooks-add", "cursor-hooks-remove"):
    guard_cmd = sys.argv[3]
    stop_cmd = sys.argv[4]
    marker = "hooks/agent-guardrails/"
    if not existed and action == "cursor-hooks-remove":
        print("UNCHANGED")
        sys.exit(0)
    hooks = data.get("hooks")
    if hooks is None:
        if action == "cursor-hooks-remove":
            print("UNCHANGED")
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

    our_hook_entries.extend(managed_events.values())
    for event_name, desired_entry in managed_events.items():
        cur_list = hooks.get(event_name)
        if cur_list is None:
            if action == "cursor-hooks-remove":
                continue
            cur_list = []
        if not isinstance(cur_list, list):
            raise SystemExit(f"Refusing to modify non-list 'hooks.{event_name}' in {target_file}")

        matching_indices = [
            idx for idx, item in enumerate(cur_list)
            if isinstance(item, dict) and marker in str(item.get("command", ""))
        ]
        if matching_indices:
            had_ours = True

        if action == "cursor-hooks-add":
            if len(matching_indices) == 1 and cur_list[matching_indices[0]] == desired_entry:
                continue
            filtered = [item for idx, item in enumerate(cur_list) if idx not in matching_indices]
            hooks[event_name] = [*filtered, desired_entry]
        else:
            filtered = [item for idx, item in enumerate(cur_list) if idx not in matching_indices]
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
            our_settings_values[(top_key, k)] = v
            if k in existing:
                had_ours = True
            existing.setdefault(k, v)
    tmpl_deny = (tmpl.get("permissions") or {}).get("deny") or []
    if tmpl_deny:
        perms = data.get("permissions")
        if perms is None:
            perms = {}
            data["permissions"] = perms
        if not isinstance(perms, dict):
            raise SystemExit(f"Refusing to modify non-object 'permissions' in {target_file}")
        deny = perms.get("deny")
        if deny is None:
            deny = []
            perms["deny"] = deny
        if not isinstance(deny, list):
            raise SystemExit(f"Refusing to modify non-list 'permissions.deny' in {target_file}")
        for rule in tmpl_deny:
            our_deny_rules.add(rule)
            if rule not in deny:
                deny.append(rule)

if data != before or (not existed and action != "cursor-hooks-remove"):
    parent = os.path.dirname(os.path.abspath(target_file))
    os.makedirs(parent, exist_ok=True)
    backup = ""
    if existed:
        ts = datetime.datetime.now().strftime("%Y%m%d%H%M%S")
        backup = f"{target_file}.bak.{ts}"
        shutil.copy2(target_file, backup)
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
    if action == "cursor-hooks-remove":
        print("REMOVED")
    elif not existed:
        print("ADDED")
    else:
        print("UPDATED")
    for line in change_detail(before if existed else None, data, backup):
        print(line)
else:
    print("UNCHANGED")
PY
}

# json_merge_tool prints its status on the first line and indented detail lines after it.
run_json_merge() {
  local out
  out="$(json_merge_tool "$@")"
  MERGE_STATUS="${out%%$'\n'*}"
  MERGE_DETAIL=""
  if [ "$out" != "$MERGE_STATUS" ]; then
    MERGE_DETAIL="${out#*$'\n'}"
  fi
}

install_cursor_derived_skill() {
  local skill_slug="$1"
  local cursor_name="agent-guardrails-${skill_slug}"
  local dst_file="${HOME}/.cursor/skills/${cursor_name}/SKILL.md"
  local tmp_skill
  tmp_skill="$(mktemp)"
  sed "s/^name: ${skill_slug}$/name: ${cursor_name}/" \
    "${ROOT_DIR}/plugins/agent-guardrails/skills/${skill_slug}/SKILL.md" \
    > "$tmp_skill"
  sync_file "$tmp_skill" "$dst_file" "Cursor skill" || { rm -f "$tmp_skill"; return 1; }
  rm -f "$tmp_skill"
}

install_cursor_user() {
  sync_file "${ROOT_DIR}/cursor/rules/agent-guardrails.mdc" "${HOME}/.cursor/rules/agent-guardrails.mdc" "Cursor rule"
  sync_file "${ROOT_DIR}/cursor/agents/agent-guardrails-cross-reviewer.md" "${HOME}/.cursor/agents/agent-guardrails-cross-reviewer.md" "Cursor subagent"
  sync_file "${ROOT_DIR}/cursor/skills/agent-guardrails-verified-review/SKILL.md" "${HOME}/.cursor/skills/agent-guardrails-verified-review/SKILL.md" "Cursor skill"

  for slug in "lock-in-correction" "root-cause-debug" "test-at-seam" "repo-memory" "repo-audit"; do
    install_cursor_derived_skill "$slug"
  done

  sync_file "${ROOT_DIR}/cursor/hooks/cursor-stop-check.sh" "${HOME}/.cursor/hooks/agent-guardrails/cursor-stop-check.sh" "Cursor hook script" "1"
  sync_file "${ROOT_DIR}/plugins/agent-guardrails/scripts/pre-tool-guard.sh" "${HOME}/.cursor/hooks/agent-guardrails/pre-tool-guard.sh" "Cursor hook script" "1"
  sync_file "${ROOT_DIR}/plugins/agent-guardrails/scripts/cross-model-review.sh" "${HOME}/.cursor/hooks/agent-guardrails/cross-model-review.sh" "Cursor helper" "1"

  run_json_merge "cursor-hooks-add" "${HOME}/.cursor/hooks.json" "$CURSOR_GUARD_CMD" "$CURSOR_STOP_CMD"
  if [ "$MERGE_STATUS" = "ADDED" ]; then
    record_add "Cursor hooks registration (~/.cursor/hooks.json)" "$MERGE_DETAIL"
  elif [ "$MERGE_STATUS" = "UPDATED" ]; then
    record_update "Cursor hooks registration (~/.cursor/hooks.json)" "$MERGE_DETAIL"
  fi
}

install_cli_symlink() {
  local bin_dir="${HOME}/.local/bin"
  local link_path="${bin_dir}/agent-audit"
  local target_bin="${ROOT_DIR}/bin/agent-audit"

  if [ -e "$link_path" ] && [ ! -L "$link_path" ]; then
    # Never overwrite an existing non-symlink user binary
    return 0
  fi

  if [ -L "$link_path" ]; then
    local cur_target
    cur_target="$(readlink "$link_path" 2>/dev/null || true)"
    if [ "$cur_target" = "$target_bin" ]; then
      return 0
    fi
    if [[ "$cur_target" != *"agent-guardrails/bin/agent-audit" ]]; then
      return 0
    fi
    ln -sf "$target_bin" "$link_path"
    record_update "CLI symlink (~/.local/bin/agent-audit)"
    return 0
  fi

  mkdir -p "$bin_dir"
  ln -s "$target_bin" "$link_path"
  record_add "CLI symlink (~/.local/bin/agent-audit)"
}

# Returns 0 only when the plugin ends up installed and enabled.
install_claude_plugin() {
  local claude_bin="$1"
  local before_state before_ver before_en
  before_state="$(claude_installed_state)"
  before_ver="${before_state%%|*}"
  before_en="${before_state##*|}"

  if [ "$before_ver" = "$PLUGIN_VERSION" ] && [ "$before_en" = "1" ]; then
    return 0
  fi

  # The CLI rewrites ~/.claude/settings.json itself (and can normalise values it does not own),
  # so the file is copied first and any change is reported with a backup like the installer's own edits.
  local settings="${HOME}/.claude/settings.json" snap="" rc=0
  if [ -f "$settings" ]; then
    snap="$(mktemp)"
    cp -p "$settings" "$snap"
  fi
  run_claude_plugin_commands "$claude_bin" "$before_state" || rc=$?
  report_user_settings_change "$settings" "$snap"
  return "$rc"
}

report_user_settings_change() {
  local settings="$1" snap="$2" backup=""
  if [ -z "$snap" ]; then
    [ -f "$settings" ] || return 0
    run_json_merge describe-change "$settings" "" "$PLUGIN_ID" "$MARKETPLACE_NAME" "$REPO_URL" "$ROOT_DIR"
    record_add "Claude Code user settings (~/.claude/settings.json, written by Claude Code's plugin command)"
    return 0
  fi
  if cmp -s "$snap" "$settings"; then
    rm -f "$snap"
    return 0
  fi
  backup="${settings}.bak.$(date +%Y%m%d%H%M%S)"
  mv "$snap" "$backup"
  run_json_merge describe-change "$settings" "$backup" "$PLUGIN_ID" "$MARKETPLACE_NAME" "$REPO_URL" "$ROOT_DIR"
  record_update "Claude Code user settings (~/.claude/settings.json, rewritten by Claude Code's plugin command)" "$MERGE_DETAIL"
}

run_claude_plugin_commands() {
  local claude_bin="$1" before_state="$2"
  local before_ver="${before_state%%|*}"

  local src="$REPO_URL"
  if [ "${AG_LOCAL_MARKETPLACE:-0}" = "1" ]; then
    src="$ROOT_DIR"
  fi

  # `marketplace add` and `plugin install` exit 0 as no-ops when already present, so an upgrade
  # must refresh the marketplace and call `plugin update` explicitly.
  "$claude_bin" plugin marketplace add "$src" >/dev/null 2>&1 \
    || "$claude_bin" plugin marketplace add "$ROOT_DIR" >/dev/null 2>&1 \
    || true
  "$claude_bin" plugin marketplace update "$MARKETPLACE_NAME" >/dev/null 2>&1 || true

  local err_out
  if [ -z "$before_ver" ]; then
    err_out=$("$claude_bin" plugin install "$PLUGIN_ID" --scope user 2>&1) || {
      echo "⚠ Claude Code plugin install warning: ${err_out}" >&2
      return 1
    }
  else
    err_out=$("$claude_bin" plugin update "$PLUGIN_ID" --scope user 2>&1) || {
      echo "⚠ Claude Code plugin update warning: ${err_out}" >&2
      return 1
    }
  fi

  local after_state after_ver after_en
  after_state="$(claude_installed_state)"
  after_en="${after_state##*|}"
  if [ "$after_en" != "1" ]; then
    "$claude_bin" plugin enable "$PLUGIN_ID" --scope user >/dev/null 2>&1 || true
    after_state="$(claude_installed_state)"
    after_en="${after_state##*|}"
  fi
  after_ver="${after_state%%|*}"

  if [ "$after_state" != "$before_state" ]; then
    if [ -z "$before_ver" ]; then
      record_add "Claude Code plugin (${PLUGIN_ID} v${after_ver:-$PLUGIN_VERSION})"
    else
      record_update "Claude Code plugin (${PLUGIN_ID} v${before_ver} -> v${after_ver:-$PLUGIN_VERSION})"
    fi
  fi

  if [ -n "$after_ver" ] && [ "$after_ver" != "$PLUGIN_VERSION" ]; then
    VERSION_MISMATCH="1"
    echo "⚠ Claude Code reports ${PLUGIN_ID} v${after_ver}, but this checkout is v${PLUGIN_VERSION}. The plugin comes from ${REPO_URL}; once v${PLUGIN_VERSION} is pushed there, re-run this installer." >&2
  fi

  [ "$after_en" = "1" ]
}

find_codex_bin() {
  command -v codex 2>/dev/null || true
}

# Prints the installed version of the plugin in Codex, or nothing.
codex_plugin_version() {
  "$1" plugin list 2>/dev/null \
    | grep -E "^${PLUGIN_ID}[[:space:]]+installed" \
    | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1 || true
}

# Codex's plugin commands rewrite config.toml, so it is copied first and kept as a backup if it changes.
codex_config_path() {
  echo "${CODEX_HOME:-${HOME}/.codex}/config.toml"
}
snapshot_codex_config() {
  local config snap
  config="$(codex_config_path)"
  if [ ! -f "$config" ]; then
    echo "absent"
    return 0
  fi
  snap="$(mktemp)"
  cp -p "$config" "$snap"
  echo "$snap"
}
report_codex_config_change() {
  local snap="$1" config backup
  [ -n "$snap" ] || return 0
  config="$(codex_config_path)"
  if [ "$snap" = "absent" ]; then
    [ -f "$config" ] && record_add "Codex config ($(tilde "$config"), written by Codex's plugin command)"
    return 0
  fi
  if cmp -s "$snap" "$config"; then
    rm -f "$snap"
    return 0
  fi
  backup="${config}.bak.$(date +%Y%m%d%H%M%S)"
  mv "$snap" "$backup"
  record_update "Codex config ($(tilde "$config"), written by Codex's plugin command)" "      backup: $(tilde "$backup")"
}

# Codex reads the same .claude-plugin/marketplace.json, so the Claude plugin installs as is: its skills,
# and its hooks, which Codex runs only after the user trusts them in /hooks.
install_codex_user() {
  local codex_bin="$1"
  local before after src="$REPO_URL" err_out
  if [ "${AG_LOCAL_MARKETPLACE:-0}" = "1" ]; then
    src="$ROOT_DIR"
  fi
  before="$(codex_plugin_version "$codex_bin")"
  [ "$before" = "$PLUGIN_VERSION" ] && return 0

  local snap
  snap="$(snapshot_codex_config)"
  "$codex_bin" plugin marketplace add "$src" >/dev/null 2>&1 \
    || "$codex_bin" plugin marketplace add "$ROOT_DIR" >/dev/null 2>&1 \
    || true
  # Only a Git marketplace can be upgraded; a local checkout is read in place.
  "$codex_bin" plugin marketplace upgrade "$MARKETPLACE_NAME" >/dev/null 2>&1 || true
  err_out=$("$codex_bin" plugin add "$PLUGIN_ID" 2>&1) || echo "⚠ Codex plugin install warning: ${err_out}" >&2
  after="$(codex_plugin_version "$codex_bin")"

  report_codex_config_change "$snap"

  if [ -n "$after" ] && [ "$after" != "$before" ]; then
    if [ -z "$before" ]; then
      record_add "Codex plugin (${PLUGIN_ID} v${after}): skills and hooks"
    else
      record_update "Codex plugin (${PLUGIN_ID} v${before} -> v${after})"
    fi
    CODEX_HOOKS_NEED_TRUST="1"
  fi
  if [ -n "$after" ] && [ "$after" != "$PLUGIN_VERSION" ]; then
    VERSION_MISMATCH="1"
    echo "⚠ Codex reports ${PLUGIN_ID} v${after}, but this checkout is v${PLUGIN_VERSION}. Once v${PLUGIN_VERSION} is pushed to ${REPO_URL}, re-run this installer." >&2
  fi
}

print_codex_trust_hint() {
  [ "$CODEX_HOOKS_NEED_TRUST" = "1" ] || return 0
  echo "Codex: start codex, run /hooks and trust the agent-guardrails hooks. Codex skips new or changed hooks until you do."
}

clear_duplicate_user_rules() {
  # The plugin's SessionStart hook already loads rules.md, so a second copy doubles the per-session cost and
  # drifts between versions. The file stays: install and upgrade never delete a file the user already has.
  if [ -f "$USER_RULES_FILE" ] && [ ! -L "$USER_RULES_FILE" ] && head -n 1 "$USER_RULES_FILE" | grep -qF "$RULES_MARKER"; then
    # The backup lives outside ~/.claude/rules so it is never loaded as a second copy of the rules.
    local n_lines backup_dir backup
    n_lines="$(wc -l < "$USER_RULES_FILE" | tr -d ' ')"
    backup_dir="${HOME}/.claude/backups/agent-guardrails"
    backup="${backup_dir}/agent-guardrails.md.$(date +%Y%m%d%H%M%S)"
    mkdir -p "$backup_dir"
    cp -p "$USER_RULES_FILE" "$backup"
    : > "$USER_RULES_FILE"
    record_update "Claude Code rule (~/.claude/rules/agent-guardrails.md): cleared ${n_lines} duplicate lines; file kept, the plugin loads them" "      backup: $(tilde "$backup")"
  fi
}

install_claude_user() {
  local claude_bin
  claude_bin="$(find_claude_bin)"
  if [ -n "$claude_bin" ] && install_claude_plugin "$claude_bin"; then
    clear_duplicate_user_rules
  else
    sync_file "${ROOT_DIR}/plugins/agent-guardrails/rules.md" "$USER_RULES_FILE" "Claude Code rule"
  fi
}

install_project() {
  local target_repo="$1"
  local with_memory="$2"
  local with_verify="$3"
  local with_review="$4"
  mkdir -p "${target_repo}/.claude" "${target_repo}/.cursor/rules"

  run_json_merge "project-settings-merge" "${target_repo}/.claude/settings.json" "${ROOT_DIR}/templates/project-settings.json"
  if [ "$MERGE_STATUS" = "ADDED" ]; then
    record_add "Project Claude settings ($(tilde "${target_repo}/.claude/settings.json"))" "$MERGE_DETAIL"
  elif [ "$MERGE_STATUS" = "UPDATED" ]; then
    record_update "Project Claude settings ($(tilde "${target_repo}/.claude/settings.json"))" "$MERGE_DETAIL"
  fi

  sync_file "${ROOT_DIR}/cursor/rules/agent-guardrails.mdc" "${target_repo}/.cursor/rules/agent-guardrails.mdc" "Project Cursor rule"

  if [ ! -f "${target_repo}/.claude/agent-check.sh" ] && [ ! -f "${target_repo}/.cursor/agent-check.sh" ]; then
    cp "${ROOT_DIR}/templates/agent-check.sh" "${target_repo}/.claude/agent-check.sh"
    chmod +x "${target_repo}/.claude/agent-check.sh"
    record_add "Project pre-stop check ($(tilde "${target_repo}/.claude/agent-check.sh"))"
  fi

  if [ "$with_verify" = "1" ] && [ ! -f "${target_repo}/.claude/skills/verify/SKILL.md" ]; then
    mkdir -p "${target_repo}/.claude/skills/verify"
    cp "${ROOT_DIR}/templates/verify-skill/SKILL.md" "${target_repo}/.claude/skills/verify/SKILL.md"
    record_add "Project verify skill to fill in ($(tilde "${target_repo}/.claude/skills/verify/SKILL.md"))"
  fi

  if [ "$with_review" = "1" ] && [ ! -f "${target_repo}/REVIEW.md" ]; then
    cp "${ROOT_DIR}/templates/REVIEW.md" "${target_repo}/REVIEW.md"
    record_add "Project review rules to fill in ($(tilde "${target_repo}/REVIEW.md"))"
  fi

  if [ "$with_memory" = "1" ]; then
    mkdir -p "${target_repo}/.agents/memory"
    if [ ! -f "${target_repo}/.agents/memory/lessons.md" ]; then
      cat << 'EOF' > "${target_repo}/.agents/memory/lessons.md"
# Repository Engineering Lessons

Verified, non-obvious repository gotchas that cannot be enforced deterministically by a test or linter (capped at 40 active entries).

## Proposed Rules (Awaiting Human Approval)
EOF
      record_add "Project repository memory ($(tilde "${target_repo}/.agents/memory/lessons.md"))"
    fi

    local gitignore="${target_repo}/.gitignore"
    if [ ! -f "$gitignore" ] || ! grep -qxF ".agents/memory/*.local.md" "$gitignore"; then
      if [ -f "$gitignore" ] && [ -s "$gitignore" ] && [ "$(tail -c 1 "$gitignore" | wc -l | tr -d ' ')" = "0" ]; then
        printf '\n' >> "$gitignore"
      fi
      printf '.agents/memory/*.local.md\n' >> "$gitignore"
      record_add "Gitignore entry (.agents/memory/*.local.md in $(tilde "$gitignore"))"
    fi
  fi
}

# Files --project writes stay on this machine until they are committed; a repo that gitignores
# `.claude/` or `.cursor/` needs `git add -f`, because `!path` cannot re-include a file in an ignored folder.
print_project_share_note() {
  local repo="$1" rel ignored="0" settings="0" cd_part=""
  local -a pending=()
  git -C "$repo" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0
  for rel in .claude/settings.json .claude/agent-check.sh .cursor/rules/agent-guardrails.mdc .claude/skills/verify/SKILL.md REVIEW.md; do
    [ -f "${repo}/${rel}" ] || continue
    git -C "$repo" ls-files --error-unmatch -- "$rel" >/dev/null 2>&1 && continue
    pending+=("$rel")
    [ "$rel" = ".claude/settings.json" ] && settings="1"
    git -C "$repo" check-ignore -q -- "$rel" && ignored="1"
  done
  [ "${#pending[@]}" -gt 0 ] || return 0
  if [ "$repo" != "$(pwd)" ]; then
    local short rest
    short="$(tilde "$repo")"
    rest="${short#\~/}"
    # `~` expands only unquoted, so only the rest of the path is quoted: `cd ~/it\'s`.
    if [ "$short" = "~" ]; then
      cd_part="cd ~ && "
    elif [ "$short" != "$repo" ]; then
      cd_part="cd ~/$(printf '%q' "$rest") && "
    else
      cd_part="cd $(printf '%q' "$repo") && "
    fi
  fi
  echo ""
  if [ "$ignored" = "1" ]; then
    echo "Not shared yet: .gitignore excludes these files, so they apply only on this machine."
  else
    echo "Not shared yet: these files apply only on this machine until you commit them."
  fi
  if [ "$settings" = "1" ]; then
    echo "Committing .claude/settings.json turns the agent-guardrails plugin on for everyone who opens this repo in Claude Code."
  fi
  echo "To share them:"
  echo "  ${cd_part}git add$([ "$ignored" = "1" ] && printf ' -f') ${pending[*]} && git commit -m \"chore: add agent-guardrails project settings\""
}

print_change_report() {
  local scope_label="$1"
  if [ "${#ADDED[@]}" -eq 0 ] && [ "${#UPDATED[@]}" -eq 0 ]; then
    if [ "$VERSION_MISMATCH" = "1" ]; then
      echo "Nothing changed (${scope_label}); see the version warning above."
      return 0
    fi
    if [ "${AG_UPDATE_CHECK_FAILED:-0}" = "1" ]; then
      echo "Nothing changed (${scope_label}). Couldn't check for updates (git pull failed); using the local copy, v${PLUGIN_VERSION}."
      return 0
    fi
    echo "✔ Nothing changed — agent-guardrails (v${PLUGIN_VERSION}) is already up to date (${scope_label})."
    return 0
  fi

  for item in ${ADDED[@]+"${ADDED[@]}"}; do
    echo "  + Added: ${item}"
  done
  for item in ${UPDATED[@]+"${UPDATED[@]}"}; do
    echo "  ~ Updated: ${item}"
  done
  echo ""
  if [ "$VERSION_MISMATCH" = "1" ]; then
    echo "⚠ agent-guardrails synced (${#ADDED[@]} added, ${#UPDATED[@]} updated; your own settings and hooks kept), but Claude Code is not on v${PLUGIN_VERSION} yet — see the version warning above."
    return 0
  fi
  echo "✔ agent-guardrails (v${PLUGIN_VERSION}) synced (${#ADDED[@]} added, ${#UPDATED[@]} updated; your own settings and hooks kept)."
  if [ "${AG_UPDATE_CHECK_FAILED:-0}" = "1" ]; then
    echo "Couldn't check for updates (git pull failed); this is the local copy, v${PLUGIN_VERSION}."
  fi
}

print_path_hint() {
  [ -L "${HOME}/.local/bin/agent-audit" ] || return 0
  case ":${PATH}:" in
    *":${HOME}/.local/bin:"* | *":${HOME}/.local/bin/:"*) return 0 ;;
  esac
  echo "Note: ~/.local/bin is not on your PATH. Run $(tilde "${ROOT_DIR}/bin/agent-audit"), or add this to your shell profile:"
  echo '  export PATH="$HOME/.local/bin:$PATH"'
}

uninstall_all() {
  if [ -f "$USER_RULES_FILE" ]; then
    rm -f "$USER_RULES_FILE"
    record_remove "Claude Code rule (~/.claude/rules/agent-guardrails.md)"
  fi
  local claude_bin
  claude_bin="$(find_claude_bin)"
  if [ -n "$claude_bin" ]; then
    local before_state before_ver
    before_state="$(claude_installed_state)"
    before_ver="${before_state%%|*}"
    if [ -n "$before_ver" ]; then
      "$claude_bin" plugin uninstall "$PLUGIN_ID" --scope user >/dev/null 2>&1 || true
      record_remove "Claude Code plugin (${PLUGIN_ID})"
    fi
  fi

  for f in \
    "${HOME}/.cursor/rules/agent-guardrails.mdc" \
    "${HOME}/.cursor/agents/agent-guardrails-cross-reviewer.md"; do
    if [ -f "$f" ]; then
      rm -f "$f"
      record_remove "$(tilde "$f")"
    fi
  done

  for d in \
    "${HOME}/.cursor/skills/agent-guardrails-verified-review" \
    "${HOME}/.cursor/skills/agent-guardrails-lock-in-correction" \
    "${HOME}/.cursor/skills/agent-guardrails-root-cause-debug" \
    "${HOME}/.cursor/skills/agent-guardrails-test-at-seam" \
    "${HOME}/.cursor/skills/agent-guardrails-repo-memory" \
    "${HOME}/.cursor/skills/agent-guardrails-repo-audit" \
    "${HOME}/.cursor/hooks/agent-guardrails"; do
    if [ -d "$d" ]; then
      rm -rf "$d"
      record_remove "$(tilde "$d")"
    fi
  done

  local link_path="${HOME}/.local/bin/agent-audit"
  if [ -L "$link_path" ]; then
    local cur_target
    cur_target="$(readlink "$link_path" 2>/dev/null || true)"
    if [[ "$cur_target" == *"agent-guardrails/bin/agent-audit" ]]; then
      rm -f "$link_path"
      record_remove "CLI symlink (~/.local/bin/agent-audit)"
    fi
  fi

  local codex_bin
  codex_bin="$(find_codex_bin)"
  if [ -n "$codex_bin" ] && [ -n "$(codex_plugin_version "$codex_bin")" ]; then
    local codex_snap codex_err
    codex_snap="$(snapshot_codex_config)"
    codex_err=$("$codex_bin" plugin remove "$PLUGIN_ID" 2>&1) || true
    if [ -z "$(codex_plugin_version "$codex_bin")" ]; then
      record_remove "Codex plugin (${PLUGIN_ID})"
    else
      echo "⚠ Codex plugin was not removed: ${codex_err:-codex still lists it}. Run: codex plugin remove ${PLUGIN_ID}" >&2
    fi
    report_codex_config_change "$codex_snap"
  fi

  run_json_merge "cursor-hooks-remove" "${HOME}/.cursor/hooks.json" "$CURSOR_GUARD_CMD" "$CURSOR_STOP_CMD"
  if [ "$MERGE_STATUS" = "REMOVED" ]; then
    record_remove "Cursor hooks entries (~/.cursor/hooks.json)" "$MERGE_DETAIL"
  fi

  if [ "${#REMOVED[@]}" -eq 0 ]; then
    echo "✔ Nothing changed — agent-guardrails was not installed (all user configs untouched)."
  else
    for item in ${REMOVED[@]+"${REMOVED[@]}"}; do
      echo "  - Removed: ${item}"
    done
    echo "✔ Uninstalled agent-guardrails (${#REMOVED[@]} items removed; all other user configs left intact)."
  fi
}

MODE="both"
PROJECT_DIR=""
WITH_MEMORY="0"
WITH_VERIFY="0"
WITH_REVIEW="0"
while [ $# -gt 0 ]; do
  case "$1" in
    --cursor-only) MODE="cursor"; shift ;;
    --claude-only) MODE="claude"; shift ;;
    --codex-only) MODE="codex"; shift ;;
    --uninstall) MODE="uninstall"; shift ;;
    --with-memory) WITH_MEMORY="1"; shift ;;
    --with-verify) WITH_VERIFY="1"; shift ;;
    --with-review) WITH_REVIEW="1"; shift ;;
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

for flag_pair in "--with-memory:$WITH_MEMORY" "--with-verify:$WITH_VERIFY" "--with-review:$WITH_REVIEW"; do
  if [ "${flag_pair##*:}" = "1" ] && [ "$MODE" != "project" ]; then
    echo "Error: ${flag_pair%%:*} requires --project." >&2
    exit 1
  fi
done

case "$MODE" in
  uninstall) uninstall_all ;;
  project)
    if [ ! -e "$PROJECT_DIR" ]; then
      echo "Error: project folder '${PROJECT_DIR}' does not exist." >&2
      exit 1
    elif [ ! -d "$PROJECT_DIR" ]; then
      echo "Error: '${PROJECT_DIR}' is not a folder." >&2
      exit 1
    fi
    PROJECT_DIR="$(cd "$PROJECT_DIR" && pwd)"
    install_project "$PROJECT_DIR" "$WITH_MEMORY" "$WITH_VERIFY" "$WITH_REVIEW"
    print_change_report "project $(tilde "$PROJECT_DIR")"
    print_project_share_note "$PROJECT_DIR"
    ;;
  cursor)
    install_cursor_user
    install_cli_symlink
    print_change_report "Cursor"
    print_path_hint
    ;;
  claude)
    install_claude_user
    install_cli_symlink
    print_change_report "Claude Code"
    print_path_hint
    ;;
  codex)
    CODEX_BIN="$(find_codex_bin)"
    if [ -z "$CODEX_BIN" ]; then
      echo "Error: codex is not on PATH. Install Codex first: npm install -g @openai/codex" >&2
      exit 1
    fi
    install_codex_user "$CODEX_BIN"
    install_cli_symlink
    print_change_report "Codex"
    print_codex_trust_hint
    print_path_hint
    ;;
  both)
    install_claude_user
    install_cursor_user
    CODEX_BIN="$(find_codex_bin)"
    TOOLS_LABEL="Claude Code & Cursor"
    if [ -n "$CODEX_BIN" ]; then
      install_codex_user "$CODEX_BIN"
      TOOLS_LABEL="Claude Code, Cursor & Codex"
    fi
    install_cli_symlink
    print_change_report "$TOOLS_LABEL"
    if [ "${#ADDED[@]}" -gt 0 ] || [ "${#UPDATED[@]}" -gt 0 ]; then
      echo "Start a new Claude Code / Cursor / Codex chat (or run /reload-plugins in Claude Code)."
    fi
    print_codex_trust_hint
    print_path_hint
    ;;
esac
