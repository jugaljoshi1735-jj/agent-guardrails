---
name: test-at-seam
description: "Use when implementing features, refactors, or writing tests. Enforces behavioral red-to-green vertical slices at public interfaces/seams, bans tautological or over-mocked internal tests, and prevents unrequested scope creep."
---

# Behavioral testing at public seams & scope discipline

Tests exist to verify user- and caller-visible behavior while allowing internals to be refactored freely. Apply these rules whenever building features, refactoring modules, or adding test coverage:

## 1. Test at public seams, never private internals

- A **seam** is the public boundary callers actually use: an exported function/class API, HTTP route, CLI entrypoint, queue handler, or repository boundary backed by an in-memory/test database.
- Mock **only** true external boundaries (third-party network APIs, payment/notification gateways, system clock, randomness).
- Never mock the module's own private helpers or assert internal call counts—if an internal refactor breaks a test while external behavior is unchanged, the test is coupled to implementation details.

## 2. Work in vertical red -> green slices

- Do **not** bulk-write an entire test file against imagined structures before writing implementation code ("horizontal slicing").
- Build one vertical slice at a time:
  1. Write **one** failing test at a public seam for one concrete behavior (`red`).
  2. Confirm it fails for the expected behavioral reason (not a syntax/import error).
  3. Write the minimal production code needed to make it pass (`green`).
  4. Repeat for the next requirement and edge cases (empty/null, boundary limits, error paths, concurrency/idempotency).

## 3. Ban false-green & tautological tests

- **Independent expected values:** Assert concrete domain outputs derived from the requirement/spec—never copy-paste the production formula into the test assertion (`expect(calc(x)).toBe(x * 1.18)`).
- **Real assertions:** Never write tests that merely assert `"does not throw"`, `"is defined"`, or `"mock was called"` without verifying the resulting state, return value, or side effect.

## 4. Contract & migration safety

- Never edit or delete already-committed database migration files in place; add a new forward-compatible migration.
- When changing serialized schemas, events, or public API payloads, verify backward compatibility with existing callers/consumers.

## 5. Scope guard (Spec vs. Scope Creep)

- Implement strictly what the user prompt or spec asked for.
- Do not introduce speculative abstractions, unused config flags, wrapper classes with a single caller, or unrelated drive-by refactors in untouched modules.
