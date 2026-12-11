#!/usr/bin/env bash
# Helper for an external review by a model the user configures (a local Ollama model, Gemini CLI, Claude CLI, or Codex CLI).
# Security rule: Only executes an external/local reviewer explicitly configured by the user via
# AG_CROSS_REVIEW_CMD, ~/.config/agent-guardrails/reviewer-cmd, or AG_OLLAMA_REVIEW_MODEL (repo-local
# reviewer-cmd requires AG_ALLOW_REPO_REVIEWER_CMD=1 so untrusted repos cannot run arbitrary commands).
# Exits 0 with review output if configured; exits 78 when unconfigured so verified-review falls back
# cleanly to an isolated cross-tier subagent.
set -euo pipefail

cd "${CLAUDE_PROJECT_DIR:-.}"

base_ref="${1:-HEAD}"
requirement="${2:-Review uncommitted and branch changes for correctness, edge cases, duplicates, and stale comments.}"

reviewer_cmd="${AG_CROSS_REVIEW_CMD:-}"
user_cmd_file="${HOME}/.config/agent-guardrails/reviewer-cmd"
if [ -z "$reviewer_cmd" ] && [ -f "$user_cmd_file" ]; then
  reviewer_cmd=$(head -n 1 "$user_cmd_file" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
fi

if [ -z "$reviewer_cmd" ] && [ "${AG_ALLOW_REPO_REVIEWER_CMD:-0}" = "1" ]; then
  for repo_cmd_file in ".claude/reviewer-cmd" ".cursor/reviewer-cmd" ".agents/reviewer-cmd"; do
    if [ -f "$repo_cmd_file" ]; then
      reviewer_cmd=$(head -n 1 "$repo_cmd_file" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
      break
    fi
  done
fi

build_diff() {
  # Rules are read as of the base ref, so a change cannot edit the rules that judge it.
  if git rev-parse --verify "${base_ref}" >/dev/null 2>&1 && git cat-file -e "${base_ref}:REVIEW.md" 2>/dev/null; then
    echo "=== Review rules (REVIEW.md at ${base_ref}; apply the rows this diff matches) ==="
    git show "${base_ref}:REVIEW.md"
    echo ""
  fi
  echo "=== Requirement ==="
  echo "$requirement"
  echo ""
  echo "=== Git Status ==="
  git status --short 2>/dev/null || true
  echo ""
  echo "=== Tracked Diff (against ${base_ref}) ==="
  if git rev-parse --verify "${base_ref}" >/dev/null 2>&1; then
    git diff "${base_ref}" 2>/dev/null || true
  elif [ "${base_ref}" = "HEAD" ]; then
    git diff --cached 2>/dev/null || true
    git diff 2>/dev/null || true
  else
    echo "Error: invalid git base_ref '${base_ref}'" >&2
    return 2
  fi
  while IFS= read -r untracked; do
    [ -z "$untracked" ] && continue
    case "$(basename "$untracked")" in
      .env|.env.*|*.pem|*.key|*.p12|*.pfx|*.keystore|secrets.*|credentials.*|vault.*|token.*|.npmrc|.netrc|id_rsa*|id_ed25519*) continue ;;
    esac
    if [ -f "$untracked" ] && grep -Iq . "$untracked" 2>/dev/null; then
      echo ""
      echo "=== Untracked File: $untracked ==="
      head -n 300 "$untracked"
    fi
  done < <(git ls-files --others --exclude-standard 2>/dev/null || true)
}

prompt_header="You are an independent adversarial code reviewer auditing a change you did not write.
Audit this diff strictly for:
1. Bugs, race conditions, and missed edge cases
2. Security or data-leakage issues
3. Weak tests that pass even when behaviour is broken
4. Duplicate logic that already exists in the codebase
5. Noisy/temporal comments that restate code or will go stale

Only report findings backed by concrete file:line evidence. Output:
- Reviewer model identifier
- Ranked findings (file:line, failure mode, concrete fix) or 'No findings'"

ollama_model="${AG_OLLAMA_REVIEW_MODEL:-}"

run_with_prompt_file() {
  local tmp_prompt
  tmp_prompt=$(mktemp)
  trap 'rm -f "$tmp_prompt"' RETURN
  {
    echo "$prompt_header"
    echo ""
    build_diff
  } > "$tmp_prompt"
  "$@" < "$tmp_prompt"
}

if [ -n "$reviewer_cmd" ]; then
  echo "Running configured external reviewer: $reviewer_cmd"
  run_with_prompt_file eval "$reviewer_cmd"
  exit 0
fi

if [ -n "$ollama_model" ] && command -v ollama >/dev/null 2>&1; then
  echo "Running local Ollama cross-model reviewer: ollama:${ollama_model}"
  run_with_prompt_file ollama run "${ollama_model}"
  exit 0
fi

echo "NO_EXTERNAL_REVIEWER_CONFIGURED"
exit 78
