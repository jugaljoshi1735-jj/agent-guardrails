---
name: root-cause-debug
description: "Use whenever diagnosing a bug, test failure, crash, flaky behavior, or performance regression. Enforces a red reproduction signal first, ranked falsifiable hypotheses, tagged debug instrumentation cleanup, and a regression test."
---

# Root-cause debugging

Do not edit product code until you have run a reproduction, seen it fail with the reported symptom, and posted the command and output (Step 1). Reading code to decide where to look is fine; changing it is not. Writing a repro script or test is allowed, but it adds to running the reported trigger; it never replaces it. Never guess a fix from reading code alone, and never add a defensive band-aid (`if x != null`, broad `try/catch`, arbitrary `sleep`) without proving the root cause. Follow these phases in order:

## 1. Build a fast red reproduction first (Mandatory gate)

Construct and run **one deterministic command** that reproduces the user's exact reported symptom (`red`) in seconds. Reproduce it the way it was reported: the same CLI invocation, `curl` request, input or failing test the user hit. Use a minimal repro script or benchmark only when no direct trigger exists.

- Confirm the failure matches the **exact symptom** reported—not an unrelated setup error.
- Reproduce in a test, sandbox, temporary copy, or throwaway `HOME`, never against live data or production. If the symptom depends on live data, ask the user for a copy or a sanitized sample.
- For flaky/race bugs, loop or stress the trigger until the failure reproduces reliably.
- **Show the gate:** post the exact command and its red output (trimmed, secrets redacted) before moving to Step 2. This output is the "Before" in `verified-review`'s Proof of work.
- **Stop and ask the user, with no product edits, when** the command runs but the reported symptom does not appear, it fails with a different error, or the bug cannot be reproduced locally (missing prod data, external service, or hardware). Report what you ran and what you saw, and ask for the missing input, steps, log, or environment. Do not patch from a theory.

## 2. Minimize the trigger

Strip non-essential inputs, config, and steps one at a time while keeping the command `red`. When removing any remaining piece makes the bug disappear, you have isolated the load-bearing trigger (and your future regression test). Keep the original Step 1 command unchanged as well: the minimized form goes into the regression test, and the Step 1 command is what you re-run after the fix.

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
3. Watch the new regression test **pass**, then re-run **the same Step 1 command** and show its output passing next to the red output. That pair is the Before/After in `verified-review`'s Proof of work.

## 6. Clean up before finishing

- Run `git grep DEBUG-AG` (or search touched files) to confirm zero temporary debug instrumentation remains.
- Delete any throwaway reproduction scripts outside the test suite.
- Proceed to `verified-review` before declaring the fix complete.
