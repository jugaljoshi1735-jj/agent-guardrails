---
name: lock-in-correction
description: "Use whenever the user corrects the agent's coding approach OR the agent discovers it took a wrong turn and backtracks, turning the lesson into a deterministic code check and test case."
---

# Lock in a correction

Chat corrections disappear when the session ends. Whenever the user steers you away from a bad approach—or you catch yourself taking a wrong turn in architecture, API usage, or edge-case handling—convert the lesson into an automated check or test that deterministically blocks anyone (human or agent) from repeating it.

## Steps

1. **Formulate the invariant.** Write one crisp sentence: `"In <scope>, always/never <X>, because <reason>."` If scope is ambiguous, ask one quick question. If the correction is a one-off preference about this change rather than a mistake someone could repeat, skip the remaining steps and say so in one line.

2. **Fix the implementation** so the code cleanly obeys the invariant (and strip any leftover dead code from the wrong turn).

3. **Implement the strongest deterministic enforcement that fits** (prefer higher in this list):
   1. **Compile/type/schema impossibility:** stricter types, exhaustive union/enum handling, schema validation, DB constraint, or narrower module visibility.
   2. **Static analysis / architecture test:** a rule in the repo's existing linter (Ruff, ESLint, Checkstyle, golangci-lint, semgrep) or an import/AST architecture unit test.
   3. **Behavioural regression test:** a unit or integration test targeting the exact failure input and edge cases.
   4. **Fast repo check script:** a lightweight check wired into the repo's test target / `.claude/agent-check.sh` (or `.cursor/agent-check.sh`) and CI.
   5. **`CLAUDE.md` / `AGENTS.md` / `.cursor/rules/` rule (last resort only):** add one concise line *only* when the rule requires subjective judgment that cannot be expressed in code or tests.

   Reuse the repository's existing test and lint frameworks before introducing new dependencies.

4. **Make failure messages self-instructing.** Include *what* failed and *which pattern/helper to use instead* so future agents fix it on the first try without needing this chat history.

5. **Prove red-to-green determinism.**
   - Verify the new check/test **fails** against the mistaken pattern for the exact expected reason (test against a temporary copy, stash, or isolated fixture so uncommitted user work is never lost).
   - Verify the check/test **passes** against the corrected code. A test that has never been seen to fail is unverified.

6. **Scan for existing violations across the repo.** Run the check repo-wide. Fix small, safe occurrences; if dozens exist, report the count and ask before making sweeping edits. Never add blanket `noqa`/`eslint-disable` suppressions to hide real issues.

7. **Wire into continuous execution.** Confirm the check runs inside the repo's standard test/lint command, CI pipeline, and `.claude/agent-check.sh` or `.cursor/agent-check.sh` (if present and fast enough to run per turn).

## Output Summary

- **Rule:** `<one-sentence invariant>`
- **Enforcement:** `<check/test type and file:line>`
- **Red -> Green proof:** `<command, failing output on bad pattern, passing output on fixed code>`
- **Repo-wide scan:** `<existing violation count and resolution>`

## Avoid

- Brittle string-matching tests against source code when runtime behaviour can be tested directly
- Overly broad regex checks that trigger false positives on valid code
- Weakening or deleting existing assertions just to make a suite pass
