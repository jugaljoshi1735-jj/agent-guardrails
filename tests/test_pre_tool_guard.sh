#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
GUARD="${ROOT_DIR}/plugins/agent-guardrails/scripts/pre-tool-guard.sh"

python3 - "$GUARD" <<'PY'
from __future__ import annotations
import json
import os
import subprocess
import sys

guard = sys.argv[1]


def run_claude(tool_name: str, tool_input: dict, extra_env: dict | None = None) -> tuple[int, str, str]:
    env = os.environ.copy()
    if extra_env:
        env.update(extra_env)
    payload = json.dumps({"tool_name": tool_name, "tool_input": tool_input})
    p = subprocess.run(["bash", guard, "--mode", "claude"], input=payload, text=True, capture_output=True, env=env)
    return p.returncode, p.stdout, p.stderr


def run_cursor(event: str, extra: dict) -> dict:
    payload = json.dumps({"hook_event_name": event, **extra})
    p = subprocess.run(["bash", guard, "--mode", "cursor"], input=payload, text=True, capture_output=True)
    assert p.returncode == 0 and p.stderr == "", (p.returncode, p.stderr)
    return json.loads(p.stdout)


# --- 1. Hook 1: Destructive Git & --no-verify BLOCKED ---
blocked_cmds = [
    "git reset --hard HEAD~1",
    "git -C /tmp/repo reset --merge",
    "git checkout .",
    "git checkout -- .",
    "git switch --discard-changes main",
    "git restore .",
    "git clean -fd",
    "git clean --force",
    "git branch -D feature-x",
    "git branch -df feature-x",
    "git stash drop",
    "git stash clear",
    "git commit --no-verify -m 'wip'",
    "git commit -nm 'bypass hook'",
    "git commit -u -n -m 'bypass hook'",
    "git push --force origin feature-x",
    "git push -f origin main",
    "git push -uf origin main",
    "git push --force-with-lease origin feature-x",
    "git push origin +main",
    "bash -c 'git reset --hard'",
    "bash -lc 'git reset --hard'",
    "bash -c -- 'git reset --hard'",
    "(git reset --hard)",
    "{ git reset --hard; }",
    "env -u FOO command -p git reset --hard",
    "rm -rf /",
    "rm -rf ~",
    "rm -rf .git",
]

for cmd in blocked_cmds:
    code, out, err = run_claude("Bash", {"command": cmd})
    assert code == 2 and out == "" and "Blocked by agent-guardrails" in err, f"Claude failed to block: {cmd} -> {code} {out} {err}"
    cres = run_cursor("beforeShellExecution", {"command": cmd, "workspace_roots": ["/tmp"]})
    assert cres["permission"] == "deny", f"Cursor failed to block: {cmd} -> {cres}"

print(f"ok   Hook 1 blocked all {len(blocked_cmds)} destructive git, --no-verify, and rm patterns")

# --- 2. Hook 1: Safe Git & Shell Commands ALLOWED (Zero False Positives) ---
allowed_cmds = [
    "git status --short",
    "git diff HEAD~1",
    "git commit -m 'docs: explain why git reset --hard and --no-verify are dangerous'",
    "git commit -uno -m 'fix typo'",
    "git commit -m'initial commit'",
    "git commit -m 'docs: remind devs to copy .env'",
    "git commit -am 'docs: remind devs to copy .env'",
    "git commit -m 'docs: avoid `git reset --hard` and $(cat .env)'",
    "grep 'git reset --hard' README.md",
    "grep '`git reset --hard`' README.md",
    "grep '.env' README.md",
    "rg '.env' .",
    "git -C /tmp/repo check-ignore .env",
    "bash -c 'ls -la .env'",
    "git restore --staged src/app.py",
    "git clean -n",
    "git clean --dry-run",
    "git branch -d merged-feature",
    "git push origin feature/add-login",
    "rm -rf /tmp/safe-test-build-dir",
    "env CI=true pytest -q",
]

for cmd in allowed_cmds:
    code, out, err = run_claude("Bash", {"command": cmd})
    assert code == 0 and out == "" and err == "", f"Claude false-positive on: {cmd} -> {code} {out} {err}"
    cres = run_cursor("beforeShellExecution", {"command": cmd, "workspace_roots": ["/tmp"]})
    assert cres == {"permission": "allow"}, f"Cursor false-positive on: {cmd} -> {cres}"

print(f"ok   Hook 1 allowed all {len(allowed_cmds)} safe commands with empty Claude stdout (coexistence-safe)")

# --- 3. Hook 2: Secret & .env Read/Edit BLOCKED ---
blocked_files = [
    ".env",
    "/app/.env.local",
    "/app/.env.production",
    "/app/.release.env",
    "/app/certs/server.pem",
    "/app/certs/private.key",
    "~/.ssh/id_ed25519",
    "~/.ssh/id_rsa",
    "~/.aws/credentials",
    "~/.kube/config",
    "/app/secrets.json",
    "/app/credentials.yaml",
    "/app/.npmrc",
]

for fp in blocked_files:
    for tool in ("Read", "Edit", "MultiEdit", "Write"):
        code, out, err = run_claude(tool, {"file_path": fp})
        assert code == 2 and out == "" and "prohibited" in err, f"Claude {tool} failed to block {fp}"
    code_nb, out_nb, err_nb = run_claude("NotebookEdit", {"notebook_path": fp})
    assert code_nb == 2 and out_nb == "" and "prohibited" in err_nb, f"Claude NotebookEdit failed to block {fp}"
    cres = run_cursor("beforeReadFile", {"file_path": fp})
    assert cres["permission"] == "deny", f"Cursor beforeReadFile failed to block {fp}"

blocked_secret_shells = [
    "cat .env",
    "cat < .env",
    "head -n 20 secrets.json",
    "echo API_KEY=123 >> .env.local",
    "echo $(cat .env)",
    "echo .env | xargs cat",
    "grep -f.env README.md",
    "docker run --env-file=.env alpine",
    "grep password .env",
    "git add .env",
    "cp ~/.aws/credentials /tmp/out",
    "printenv",
    "env",
    "FOO=bar env",
    "env > /tmp/out",
    "export -p",
]

for cmd in blocked_secret_shells:
    code, out, err = run_claude("Bash", {"command": cmd})
    assert code == 2 and "Blocked by agent-guardrails" in err, f"Claude Bash failed to block secret cmd: {cmd}"
    cres = run_cursor("beforeShellExecution", {"command": cmd})
    assert cres["permission"] == "deny", f"Cursor shell failed to block secret cmd: {cmd}"

print("ok   Hook 2 blocked all secret/credential file reads, edits, shell dumps, and redirections")

# --- 4. Hook 2: Safe Templates & Metadata Checks ALLOWED ---
allowed_files = [
    ".env.example",
    "/app/.env.sample",
    "/app/.env.template",
    "/app/secrets.schema.json",
    "/app/docs/secrets.md",
    "~/.ssh/id_ed25519.pub",
    "~/.ssh/known_hosts",
    "/app/src/token_parser.py",
]

for fp in allowed_files:
    code, out, err = run_claude("Read", {"file_path": fp})
    assert code == 0 and out == "", f"Claude Read false-positive on {fp}: {err}"
    cres = run_cursor("beforeReadFile", {"file_path": fp})
    assert cres == {"permission": "allow"}, f"Cursor beforeReadFile false-positive on {fp}"

allowed_secret_shells = [
    "cat .env.example",
    "git check-ignore .env",
    "test -f .env",
    "ls -la .env",
    "echo 'Copy .env.example to .env before running'",
]

for cmd in allowed_secret_shells:
    code, out, err = run_claude("Bash", {"command": cmd})
    assert code == 0 and out == "", f"Claude Bash false-positive on {cmd}: {err}"

print("ok   Hook 2 allowed .env.example templates, public keys, and metadata-only checks")

# Grep prints file contents, so a Grep aimed at a secret file is a read of it.
for grep_input in (
    {"pattern": ".", "path": ".env"},
    {"pattern": "KEY", "path": "/app/.env.local"},
    {"pattern": ".", "glob": ".env*"},
    {"pattern": ".", "path": "config", "glob": "**/.env"},
    {"pattern": ".", "glob": "*.{pem,key}"},
    {"pattern": ".", "glob": ".en?"},
    {"pattern": ".", "glob": ".e[n]v"},
    {"pattern": ".", "path": "/Users/x/.aws"},
    {"pattern": ".", "path": "~/.ssh/"},
    {"pattern": "PRIVATE", "path": "~", "glob": ".ssh/**"},
    {"pattern": "PRIVATE", "path": "~", "glob": "**/.ssh/**"},
    {"pattern": ".", "glob": "**/.aws/credentials"},
    {"pattern": ".", "glob": ".kube/config"},
    {"pattern": ".", "glob": "*.[pk]*"},
    {"pattern": ".", "glob": "[.]e*"},
):
    code, out, err = run_claude("Grep", grep_input)
    assert code == 2 and out == "" and "prohibited" in err, f"Claude Grep failed to block {grep_input}"

for grep_input in (
    {"pattern": "TODO", "path": "src"},
    {"pattern": "TODO"},
    {"pattern": "KEY", "path": ".env.example"},
    {"pattern": "def ", "glob": "*.py"},
    {"pattern": ".", "glob": "*.json"},
    {"pattern": ".", "glob": "*.ts?"},
    {"pattern": ".", "glob": "src/**/*.p*"},
):
    code, out, err = run_claude("Grep", grep_input)
    assert code == 0 and out == "", f"Claude Grep false-positive on {grep_input}: {err}"

with open(os.path.join(os.path.dirname(guard), "..", "hooks", "hooks.json"), encoding="utf-8") as hf:
    matchers = [m.get("matcher", "") for m in json.load(hf)["hooks"]["PreToolUse"]]
assert any("Grep" in m.split("|") for m in matchers), f"PreToolUse matcher must include Grep: {matchers}"
print("ok   Hook 2 blocked Grep on secret files and globs, and allowed ordinary searches")

# --- 4b. Codex: shell commands arrive as Bash (string or argv list); file edits as one apply_patch ---
for cmd_value in ("git reset --hard", ["bash", "-lc", "git reset --hard"]):
    code, _, err = run_claude("Bash", {"command": cmd_value})
    assert code == 2 and "Blocked by agent-guardrails" in err, f"Codex Bash {cmd_value!r} not blocked: {err}"
code, out, _ = run_claude("Bash", {"command": ["git", "status"]})
assert code == 0 and out == "", "Codex Bash argv list for a safe command must pass"

def patch(*lines: str) -> dict:
    return {"command": "\n".join(("*** Begin Patch",) + lines + ("*** End Patch",))}

for bad in (
    patch("*** Add File: config/.env", "+KEY=1"),
    patch("*** Update File: src/app.py", "@@", "-a", "+b", "*** Move to: secrets.json"),
    patch("*** Delete File: certs/server.pem"),
):
    code, _, err = run_claude("apply_patch", bad)
    assert code == 2 and "secret/credential" in err, f"apply_patch to a secret file not blocked: {bad} -> {err}"
code, out, _ = run_claude("apply_patch", patch("*** Add File: .env.example", "+KEY=", "*** Update File: src/app.py", "@@", "+x"))
assert code == 0 and out == "", "apply_patch to ordinary files and .env.example must pass"
assert any("apply_patch" in m.split("|") for m in matchers), f"PreToolUse matcher must include apply_patch: {matchers}"
print("ok   Codex Bash argv lists and apply_patch edits to secret files blocked; ordinary patches allowed")

# --- 5. Coexistence & Escape-Hatch Toggle Test ---
# Simulate a developer who ALREADY has a stricter personal git hook (blocking ALL `git push`):
# When `git push origin feature/x` runs, our hook exits 0 with EMPTY stdout, so the user's hook still blocks it!
code1, out1, _ = run_claude("Bash", {"command": "git push origin feature/x"})
assert code1 == 0 and out1 == "", "Must emit empty stdout so chained user hooks are never overridden"

# Verify AG_DISABLE_GIT_GUARD=1 and AG_DISABLE_SECRET_GUARD=1 opt-out toggles work cleanly
code_g, _, _ = run_claude("Bash", {"command": "git reset --hard"}, {"AG_DISABLE_GIT_GUARD": "1"})
assert code_g == 0
code_s, _, _ = run_claude("Read", {"file_path": ".env"}, {"AG_DISABLE_SECRET_GUARD": "1"})
assert code_s == 0
print("ok   coexistence with stricter user hooks and AG_DISABLE_* toggles verified")
PY
