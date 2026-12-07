---
name: verified-review
description: "Use before declaring any code change complete or when asked for a code review. Strips stale comments, removes duplicate patterns, runs checks, executes a cross-model code review, and outputs Proof of Work."
---

# Verified review

Execute this workflow before calling any code change done. You may skip Step 3 (cross-model review) *only* for non-behavioural doc typos, and you must state that it was skipped in Proof of Work.

If the user asked purely for a **read-only review** (no edits requested), do not modify files: report comment, duplication, and correctness issues as findings and omit mutating steps.

## 1. Clean the diff (Comments & Duplication)

**Timeless commenting policy**
- Keep a comment **only** if it explains a non-obvious *why* (invariant, protocol quirk, business rule, performance trade-off) that code cannot express and that remains universally true in the future.
- Delete comments that restate *what* the code does, narrate the diff (`"added X"`, `"changed from Y"`, `"fix for bug"`), reference chat prompts, or leave commented-out code blocks.
- Preserve required license headers, linter/type directives, and public API docstrings mandated by the repo.

**Deduplication & pattern hygiene**
- Coding agents imitate nearby code; leaving duplicate patterns teaches future agents to multiply tech debt.
- Search the repository by **behaviour** (not just function name) for existing helpers, validators, clients, or test fixtures that already solve the problem, and reuse them.
- Consolidate duplicate logic introduced or touched by your change when both copies represent the same domain rule. Leave unrelated look-alike code untouched.
- If a file or module contains an older deprecated pattern alongside the updated pattern you just touched, clean up the touched duplicate or flag wider repo occurrences under `Duplication` so the diff stays focused.

## 2. Run deterministic checks

Execute the repository's formatter, linter, type-checker, and test suite (plus `.claude/agent-check.sh` or `.cursor/agent-check.sh` if present). Capture exact commands, exit codes, and summary lines. Fix root causes—never silence failures.

## 3. Cross-model code review (Mandatory different model)

The review must run with fresh context on a **different model** from the author model:

1. **Try configured cross-family model first (local Ollama / Gemini / Codex CLI):**
   Run:
   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/scripts/cross-model-review.sh" "<base-ref>" "<concise requirement summary>"
   ```
   - If exit code is `0`, parse its findings as your independent cross-family review.
   - Never pipe proprietary repository code to an external service that the user/org has not configured.

2. **Fallback to isolated cross-tier subagent (`exit 78` / not configured):**
   - Launch the `agent-guardrails:cross-reviewer` subagent with fresh context.
   - **Enforce model difference:** `cross-reviewer` defaults to `opus`. If *you* (the author model) are already running on `opus`, explicitly override the subagent `model` parameter to `sonnet` when invoking it. If you are running on `sonnet` or `haiku`, run `cross-reviewer` on `opus`.
   - Pass only: (a) the user requirement, (b) the git base ref to diff against, and (c) how to run tests. Do **not** pass your implementation rationale or bias the reviewer into assuming the code is right.
   - If no distinct second model can be invoked, explicitly record `Independent review: NOT DONE (no second model available)`—never disguise self-review as cross-model review.

## 4. Resolve findings deterministically

Trace or reproduce every reviewer finding before changing code:
- **Confirmed:** Fix the defect and add a deterministic regression test (or invoke `agent-guardrails:lock-in-correction` if it reflects a repeatable pattern mistake).
- **Rejected (false positive):** Document concrete `file:line` or test output proving current behaviour is sound.
- **Deferred:** Explain why it is out of scope and surface it clearly for the user's call.

If Step 4 modifies code, re-run Step 2 checks completely (and re-run the cross-model reviewer once if the fix altered core logic).

## 5. Output Proof of Work

Conclude your response (and PR description, if opening a PR) with this exact block populated exclusively from real commands run on the **final** working tree:

```markdown
## Proof of work

Requirement -> evidence
- <requirement>: <test name or command -> observed output>

Checks (final code)
- `<command>`: exit `<code>` — <real summary line>

Behaviour
- Before: <failing test / prior behaviour / N/A for net-new>
- After: <passing test / verified new output>

Independent cross-model review
- Author model: `<exact author model>` | Reviewer model: `<exact reviewer model>`
- <finding or "No findings">: <fixed + test added / rejected + proof / deferred + reason>

Duplication & comment hygiene
- <helpers reused, duplicates merged, stale comments stripped, or untouched repo duplicates noted>

Not verified
- <anything that could not be executed locally, or "None">
```

Never write `"tests should pass"` or fabricate command outputs. Redact any credentials, tokens, or PII before printing logs.
