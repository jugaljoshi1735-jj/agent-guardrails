---
name: root-cause-debug
description: "Use whenever diagnosing a bug, test failure, crash, flaky behavior, or performance regression. Enforces a red reproduction signal first, ranked falsifiable hypotheses, tagged debug instrumentation cleanup, and a regression test."
---

# Root-cause debugging

Never guess a fix from reading code alone, and never add a defensive band-aid (`if x != null`, broad `try/catch`, arbitrary `sleep`) without proving the root cause. Follow these phases in order:

## 1. Build a fast red reproduction first (Mandatory gate)

Construct and run **one deterministic command** (a failing unit/integration test, CLI invocation, `curl` request, minimal repro script, or benchmark) that reproduces the user's exact reported symptom (`red`) in seconds.

- Confirm the failure matches the **exact symptom** reported—not an unrelated setup error.
- For flaky/race bugs, loop or stress the trigger until the failure reproduces reliably.
- If the bug genuinely cannot be reproduced locally (missing prod data, external service, or hardware), **stop and ask the user** for the missing log/payload/environment rather than guessing edits.

## 2. Minimize the trigger

Strip non-essential inputs, config, and steps one at a time while keeping the command `red`. When removing any remaining piece makes the bug disappear, you have isolated the load-bearing trigger (and your future regression test).

## 3. Rank 3 falsifiable hypotheses before patching

Avoid anchoring on your first plausible theory. Write 3 short, ranked hypotheses with testable predictions:

> `"If <cause X>, then <probe or input Y> will produce <observable outcome Z>."`

## 4. Probe one variable at a time (Tag all temporary logs)

- Prefer existing test assertions, debugger inspection, or query plans over scattershot print statements.
- Tag **every** temporary debug print/log with `[DEBUG-AG]` so cleanup is deterministic via `git grep DEBUG-AG`.
- For performance issues, record a baseline measurement before changing any code.

## 5. Fix at the root cause & lock in a regression test

1. Turn the minimized repro into an automated test at the real call seam and watch it **fail** for the expected reason.
2. Apply the root-cause fix (never silence or swallow the error).
3. Watch the new regression test **pass**, then re-run the original un-minimized scenario.

## 6. Clean up before finishing

- Run `git grep DEBUG-AG` (or search touched files) to confirm zero temporary debug instrumentation remains.
- Delete any throwaway reproduction scripts outside the test suite.
- Proceed to `verified-review` before declaring the fix complete.
