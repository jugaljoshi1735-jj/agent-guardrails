#!/usr/bin/env bash
# Runs the real `codex exec` with this checkout's plugin installed and the model replaced by
# tests/codex_fake_model.py: no account, no network, a throwaway CODEX_HOME. Skips when codex is not installed.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
if ! command -v codex >/dev/null 2>&1; then
  echo "skip codex end-to-end: codex is not on PATH (npm install -g @openai/codex)"
  exit 0
fi

WORK=$(mktemp -d)
SERVER_PID=""
cleanup() {
  [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null || true
  rm -rf "$WORK"
}
trap cleanup EXIT

# Codex's model catalog gives gpt-5.5 the native apply_patch tool; the requests go to the local stand-in, not OpenAI.
run_scenario() {
  local scenario="$1" dir="${WORK}/$1"
  mkdir -p "${dir}/codex-home" "${dir}/home" "${dir}/repo"
  : > "${dir}/requests.jsonl"
  python3 -I "${ROOT_DIR}/tests/codex_fake_model.py" "${dir}/port" "${dir}/requests.jsonl" "$scenario" &
  SERVER_PID=$!
  for _ in $(seq 1 50); do
    [ -s "${dir}/port" ] && break
    sleep 0.1
  done
  cat > "${dir}/codex-home/config.toml" <<EOF
model = "gpt-5.5"
model_provider = "fake"

[model_providers.fake]
name = "fake"
base_url = "http://127.0.0.1:$(cat "${dir}/port")/v1"
wire_api = "responses"
env_key = "AG_FAKE_MODEL_KEY"
EOF
  export CODEX_HOME="${dir}/codex-home" HOME="${dir}/home"
  codex plugin marketplace add "$ROOT_DIR" >/dev/null 2>&1
  codex plugin add agent-guardrails@agent-guardrails >/dev/null 2>&1

  (
    cd "${dir}/repo"
    git init -q
    echo "keep me" > work.txt
    git add work.txt
    git -c user.email=test@example.com -c user.name=test commit -qm init
    echo "uncommitted edit" >> work.txt
    if [ "$scenario" = "stop" ]; then
      mkdir -p .agents
      printf '#!/usr/bin/env bash\necho "unit tests failed: expected 10, got 9"\nexit 1\n' > .agents/agent-check.sh
    fi
    # The hooks are this checkout's own, so skipping Codex's one-time trust review is safe here.
    AG_FAKE_MODEL_KEY=unused codex exec --skip-git-repo-check --dangerously-bypass-hook-trust \
      --sandbox workspace-write "do the task" < /dev/null > "${dir}/exec.out" 2>&1
  )
  kill "$SERVER_PID" 2>/dev/null || true
  wait "$SERVER_PID" 2>/dev/null || true
  SERVER_PID=""
}

fail() {
  echo "FAIL $1"
  echo "--- codex exec output:"
  tail -30 "${WORK}/${2}/exec.out" 2>/dev/null || true
  exit 1
}

# Prints the tool outputs and user prompts Codex sent the model after turn 1.
sent_back() {
  python3 -I - "$1" <<'PY'
import json, sys
for n, line in enumerate(open(sys.argv[1])):
    if n == 0:
        continue
    for item in json.loads(line).get("input", []):
        if item.get("type") in ("function_call_output", "custom_tool_call_output"):
            print(item.get("output"))
        elif item.get("role") == "user":
            print(" ".join(c.get("text", "") for c in item.get("content", []) if isinstance(c, dict)))
PY
}

run_scenario git-reset
grep -q "Engineering standards" "${WORK}/git-reset/requests.jsonl" || fail "the SessionStart hook did not put rules.md in the model's context" git-reset
grep -q "agent-guardrails:verified-review" "${WORK}/git-reset/requests.jsonl" || fail "the plugin's skills are not listed to the model" git-reset
sent_back "${WORK}/git-reset/requests.jsonl" | grep -q "Blocked by agent-guardrails: git reset --hard" || fail "git reset --hard was not blocked" git-reset
grep -q "uncommitted edit" "${WORK}/git-reset/repo/work.txt" || fail "the uncommitted edit was lost" git-reset
echo "ok   codex exec: rules and skills loaded; git reset --hard blocked and the uncommitted edit kept"

run_scenario patch-env
[ ! -e "${WORK}/patch-env/repo/.env" ] || fail "apply_patch created .env" patch-env
sent_back "${WORK}/patch-env/requests.jsonl" | grep -q "Blocked by agent-guardrails: Modifying protected secret/credential file (.env)" \
  || fail "apply_patch to .env was not blocked by the guard" patch-env
echo "ok   codex exec: apply_patch adding .env blocked"

run_scenario stop
sent_back "${WORK}/stop/requests.jsonl" | grep -q "agent-check.sh failed" || fail "a failing agent-check.sh did not send Codex back to fix it" stop
grep -q "Stop Completed" "${WORK}/stop/exec.out" || fail "the Stop hook kept the session going after its one retry" stop
echo "ok   codex exec: failing agent-check.sh sends Codex back once, then lets it stop"
