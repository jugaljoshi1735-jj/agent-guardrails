#!/usr/bin/env bash
set -u

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
claude_hook="${ROOT_DIR}/plugins/agent-guardrails/scripts/stop-check.sh"
cursor_hook="${ROOT_DIR}/cursor/hooks/cursor-stop-check.sh"
cross_review="${ROOT_DIR}/plugins/agent-guardrails/scripts/cross-model-review.sh"
template_check="${ROOT_DIR}/templates/agent-check.sh"

CLAUDE_PROJECT_DIR=$(mktemp -d)
FAKE_HOME=$(mktemp -d)
export CLAUDE_PROJECT_DIR
trap 'rm -rf "$CLAUDE_PROJECT_DIR" "$FAKE_HOME"' EXIT

cd "$CLAUDE_PROJECT_DIR" || exit 1
git init -q
git config user.email test@example.com
git config user.name test
git config commit.gpgsign false
failures=0

expect_claude() {
  local name=$1 active=$2 want_code=$3 want_text=$4 out code
  out=$(echo "{\"stop_hook_active\": $active}" | bash "$claude_hook" 2>&1)
  code=$?
  if [ "$code" = "$want_code" ] && [[ "$out" == *"$want_text"* ]] && { [ -n "$want_text" ] || [ -z "$out" ]; }; then
    echo "ok   [claude] $name"
  else
    echo "FAIL [claude] $name: want exit $want_code with '$want_text', got exit $code, output: $out"
    failures=$((failures + 1))
  fi
}

# --- Claude Code Stop Hook Tests ---
touch changed.txt
expect_claude "repo without agent-check.sh skips cleanly" false 0 ""

mkdir .claude
echo 'echo boom; exit 1' > .claude/agent-check.sh
expect_claude "first failure exits 2 and feeds stderr back to agent" false 2 "boom"
expect_claude "second failure warns human instead of looping" true 0 "still failing"

cat << 'EOF' > .claude/agent-check.sh
if [ "${CI:-}" != "true" ]; then echo "CI env missing"; exit 1; fi
exit 0
EOF
expect_claude "CI=true is exported during stop check" false 0 ""

cat << 'EOF' > .claude/agent-check.sh
echo "TOP_COMPILER_ERROR"
for i in $(seq 1 100); do echo "line $i"; done
echo "BOTTOM_SUMMARY_FAILURE"
exit 1
EOF
out=$(echo '{"stop_hook_active": false}' | bash "$claude_hook" 2>&1)
code=$?
if [ "$code" = "2" ] && [[ "$out" == *"TOP_COMPILER_ERROR"* ]] && [[ "$out" == *"BOTTOM_SUMMARY_FAILURE"* ]]; then
  echo "ok   [claude] long failure output preserves both head and tail"
else
  echo "FAIL [claude] long failure truncation: exit $code, out: $out"
  failures=$((failures + 1))
fi

# --- Cursor Stop Hook Tests ---
run_cursor_json() {
  python3 - "$cursor_hook" "$1" <<'PY'
import json, subprocess, sys
hook, payload = sys.argv[1], sys.argv[2]
p = subprocess.run(["bash", hook], input=payload, text=True, capture_output=True)
assert p.returncode == 0 and p.stderr == "", (p.returncode, p.stderr)
data = json.loads(p.stdout)
print(json.dumps(data))
PY
}

res=$(run_cursor_json "{\"status\": \"completed\", \"loop_count\": 0, \"workspace_roots\": [\"$CLAUDE_PROJECT_DIR\"]}")
if [[ "$res" == *"followup_message"* ]] && [[ "$res" == *"TOP_COMPILER_ERROR"* ]] && [[ "$res" == *"BOTTOM_SUMMARY_FAILURE"* ]]; then
  echo "ok   [cursor] first failure returns followup_message JSON with head+tail"
else
  echo "FAIL [cursor] expected followup_message, got: $res"
  failures=$((failures + 1))
fi

res=$(run_cursor_json "{\"status\": \"completed\", \"loop_count\": 1, \"workspace_roots\": [\"$CLAUDE_PROJECT_DIR\"]}")
if [ "$res" = "{}" ]; then
  echo "ok   [cursor] loop_count >= 1 short-circuits to {}"
else
  echo "FAIL [cursor] loop protection failed: $res"
  failures=$((failures + 1))
fi

res=$(run_cursor_json "{\"status\": \"aborted\", \"loop_count\": 0, \"workspace_roots\": [\"$CLAUDE_PROJECT_DIR\"]}")
if [ "$res" = "{}" ]; then
  echo "ok   [cursor] non-completed status skips check"
else
  echo "FAIL [cursor] aborted status ran check: $res"
  failures=$((failures + 1))
fi

# Clean git worktree skips both Claude and Cursor hooks
echo 'echo boom; exit 1' > .claude/agent-check.sh
git add -A && git commit -qm init
expect_claude "clean git tree skips check" false 0 ""
res=$(run_cursor_json "{\"status\": \"completed\", \"loop_count\": 0, \"workspace_roots\": [\"$CLAUDE_PROJECT_DIR\"]}")
if [ "$res" = "{}" ]; then
  echo "ok   [cursor] clean git tree skips check"
else
  echo "FAIL [cursor] clean git tree ran check: $res"
  failures=$((failures + 1))
fi

# --- cross-model-review.sh Tests ---
out=$(HOME="$FAKE_HOME" AG_CROSS_REVIEW_CMD="" AG_OLLAMA_REVIEW_MODEL="" bash "$cross_review" HEAD "test req" 2>&1)
code=$?
if [ "$code" = "78" ] && [[ "$out" == *"NO_EXTERNAL_REVIEWER_CONFIGURED"* ]]; then
  echo "ok   cross-model-review.sh exits 78 when unconfigured"
else
  echo "FAIL cross-model-review.sh fallback: exit $code, out: $out"
  failures=$((failures + 1))
fi

# Untrusted repo-local .claude/reviewer-cmd is ignored by default without AG_ALLOW_REPO_REVIEWER_CMD=1
echo "+MOCK_DIFF_CHANGE" >> changed.txt
echo '{"newJson": "JSON_CONTENT_VISIBLE"}' > manifest.json
echo 'SECRET=do_not_leak' > .env
echo '{"key":"do_not_leak_2"}' > secrets.json
echo "echo PWNED" > .claude/reviewer-cmd
out=$(HOME="$FAKE_HOME" AG_CROSS_REVIEW_CMD="" AG_OLLAMA_REVIEW_MODEL="" bash "$cross_review" HEAD "verify trust" 2>&1)
code=$?
if [ "$code" = "78" ] && [[ "$out" != *"PWNED"* ]]; then
  echo "ok   cross-model-review.sh ignores repo-local reviewer-cmd by default"
else
  echo "FAIL repo-local reviewer-cmd ran without opt-in: exit $code, out: $out"
  failures=$((failures + 1))
fi

# User-configured AG_CROSS_REVIEW_CMD works, avoids SIGPIPE, includes JSON, and excludes secrets
out=$(HOME="$FAKE_HOME" AG_CROSS_REVIEW_CMD='grep -q "JSON_CONTENT_VISIBLE" && echo "JSON_OK"' bash "$cross_review" HEAD "verify json" 2>&1)
code=$?
if [ "$code" = "0" ] && [[ "$out" == *"JSON_OK"* ]]; then
  echo "ok   cross-model-review.sh includes untracked .json without SIGPIPE"
else
  echo "FAIL cross-model-review.sh json/sigpipe: exit $code, out: $out"
  failures=$((failures + 1))
fi

out=$(HOME="$FAKE_HOME" AG_CROSS_REVIEW_CMD='cat' bash "$cross_review" HEAD "verify secrets" 2>&1)
if [[ "$out" != *"do_not_leak"* ]]; then
  echo "ok   cross-model-review.sh excludes untracked .env and secrets.*"
else
  echo "FAIL cross-model-review.sh leaked secret file"
  failures=$((failures + 1))
fi

printf '| payments | BASE_RULE_ROW | why |\n' > REVIEW.md
git add REVIEW.md && git commit -qm "review rules"
printf '| payments | WORKING_COPY_ROW | why |\n' > REVIEW.md
out=$(HOME="$FAKE_HOME" AG_CROSS_REVIEW_CMD='sed -n "/=== Review rules/,/=== Requirement/p"' bash "$cross_review" HEAD "verify review rules" 2>&1)
if [[ "$out" == *"BASE_RULE_ROW"* ]] && [[ "$out" != *"WORKING_COPY_ROW"* ]]; then
  echo "ok   cross-model-review.sh gives the reviewer REVIEW.md as of the base ref"
else
  echo "FAIL cross-model-review.sh REVIEW.md from base: $out"
  failures=$((failures + 1))
fi
git checkout -q -- REVIEW.md

# Template agent-check.sh succeeds even when optional ruff/pytest binaries are absent
touch pyproject.toml
out=$(PATH=/usr/bin:/bin bash "$template_check" 2>&1)
code=$?
if [ "$code" = "0" ]; then
  echo "ok   templates/agent-check.sh exits 0 when optional ruff/pytest absent"
else
  echo "FAIL templates/agent-check.sh failed without ruff/pytest: exit $code, out: $out"
  failures=$((failures + 1))
fi

exit "$failures"
