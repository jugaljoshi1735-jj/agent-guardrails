#!/usr/bin/env bash
# Runs repo-level .claude/agent-check.sh (or .cursor/agent-check.sh / .agents/agent-check.sh)
# when stopping with uncommitted work. Exit 2 returns stderr to Claude Code for automatic
# self-correction (capped at 1 retry).
set -u

input=$(cat)
cd "${CLAUDE_PROJECT_DIR:-.}" || exit 0

check=""
for candidate in ".claude/agent-check.sh" ".cursor/agent-check.sh" ".agents/agent-check.sh"; do
  if [ -f "$candidate" ]; then
    check="$candidate"
    break
  fi
done
[ -n "$check" ] || exit 0

# In a Git worktree, skip checks when there are no uncommitted or untracked changes.
if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  [ -n "$(git status --porcelain 2>/dev/null)" ] || exit 0
fi

# Export CI=true and disable interactive prompts so test runners never hang in watch mode.
output=$(CI=true GIT_TERMINAL_PROMPT=0 bash "$check" 2>&1 </dev/null) && exit 0

clean_output=$(printf '%s\n' "$output" | sed $'s/\x1b\\[[0-9;]*[a-zA-Z]//g')

if grep -Eq '"stop_hook_active"[[:space:]]*:[[:space:]]*true' <<<"$input"; then
  echo "{\"systemMessage\": \"agent-guardrails: ${check} is still failing after retry. Review failures before committing.\"}"
  exit 0
fi

{
  echo "$check failed. Fix the root cause; never weaken, comment out, or bypass the check."
  line_count=$(printf '%s\n' "$clean_output" | wc -l | tr -d ' ')
  if [ "${line_count:-0}" -gt 80 ]; then
    echo "--- First 25 lines ---"
    printf '%s\n' "$clean_output" | head -n 25
    echo "--- Last 50 lines ---"
    printf '%s\n' "$clean_output" | tail -n 50
  else
    printf '%s\n' "$clean_output"
  fi
} >&2
exit 2
