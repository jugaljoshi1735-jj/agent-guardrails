#!/usr/bin/env bash
# Copy into your repository as `.claude/agent-check.sh` (or `.cursor/agent-check.sh`) and commit it.
# Runs automatically whenever Claude Code or Cursor finishes with uncommitted edits.
# Keep runtime under ~60s so turns stay fast.
set -euo pipefail

# 1. Flag noisy temporal comments in newly added lines
if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  noisy=$(git diff -U0 HEAD 2>/dev/null | grep -E '^\+[^+]' | grep -Ei '(//|#)[[:space:]]*(changed from|added for chat|fixed bug as requested|now uses )' || true)
  if [ -n "$noisy" ]; then
    echo "Temporal diff-narration comment detected. Replace with self-explanatory code or a timeless 'why' comment:"
    echo "$noisy"
    exit 1
  fi
fi

# 2. Run stack-specific fast lint + unit tests (customise for your service)
if [ -f "Makefile" ] && grep -qE '^agent-check:' Makefile; then
  make agent-check
elif [ -f "pyproject.toml" ] || [ -f "pytest.ini" ] || [ -f "requirements.txt" ]; then
  if command -v ruff >/dev/null 2>&1; then ruff check .; fi
  if command -v pytest >/dev/null 2>&1; then pytest -q; fi
elif [ -f "package.json" ]; then
  npm run lint --if-present
  CI=true npm test --if-present
elif [ -f "go.mod" ]; then
  go vet ./...
  go test ./...
elif [ -f "gradlew" ]; then
  ./gradlew test --console=plain
fi
