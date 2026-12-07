#!/usr/bin/env bash
# Cursor Stop hook handler for agent-guardrails.
# Reads Cursor's stop JSON payload (status, loop_count, workspace_roots) on stdin, runs repo-level
# .cursor/agent-check.sh or .claude/agent-check.sh on dirty Git worktrees, and returns
# {"followup_message": "..."} for 1 automatic self-correction attempt (capped at loop_count < 1).
exec python3 -c '
import json
import os
import re
import subprocess
import sys


def done() -> None:
    print("{}")
    sys.exit(0)


raw = sys.stdin.read().strip()
try:
    payload = json.loads(raw) if raw else {}
    if not isinstance(payload, dict):
        payload = {}
except Exception:
    payload = {}

status = payload.get("status", "")
if status and status != "completed":
    done()

loop_count = payload.get("loop_count", 0)
if isinstance(loop_count, (int, float)) and loop_count >= 1:
    done()

roots = payload.get("workspace_roots")
candidates = []
if isinstance(roots, list):
    for r in roots:
        if isinstance(r, str) and r:
            candidates.append(r)
cwd = payload.get("cwd")
if isinstance(cwd, str) and cwd:
    candidates.append(cwd)

project_dir = next((c for c in candidates if os.path.isdir(c)), None)
if candidates and not project_dir:
    done()
if project_dir:
    try:
        os.chdir(project_dir)
    except OSError:
        done()

check = next(
    (p for p in (".cursor/agent-check.sh", ".claude/agent-check.sh", ".agents/agent-check.sh") if os.path.isfile(p)),
    None,
)
if not check:
    done()

in_git = (
    subprocess.run(
        ["git", "rev-parse", "--is-inside-work-tree"],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    ).returncode
    == 0
)
if in_git:
    git_status = subprocess.run(
        ["git", "status", "--porcelain"],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
    )
    if not git_status.stdout.strip():
        done()

env = os.environ.copy()
env["CI"] = "true"
env["GIT_TERMINAL_PROMPT"] = "0"
proc = subprocess.run(
    ["bash", check],
    stdin=subprocess.DEVNULL,
    stdout=subprocess.PIPE,
    stderr=subprocess.STDOUT,
    text=True,
    errors="replace",
    env=env,
)
if proc.returncode == 0:
    done()

clean = re.sub(r"\x1b\[[0-9;]*[a-zA-Z]", "", proc.stdout or "").rstrip("\n")
lines = clean.splitlines() if clean else []
if len(lines) > 80:
    body = "\n".join(
        ["--- First 25 lines ---", *lines[:25], "--- Last 50 lines ---", *lines[-50:]]
    )
else:
    body = "\n".join(lines)

msg = f"agent-guardrails: {check} failed. Fix the root cause; never weaken, comment out, or bypass the check."
if body:
    msg = f"{msg}\n{body}"

print(json.dumps({"followup_message": msg}))
'
