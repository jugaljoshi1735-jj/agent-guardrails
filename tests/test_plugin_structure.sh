#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

python3 - <<'PY'
import json
import os
import re

required_files = [
    ".claude-plugin/marketplace.json",
    "plugins/agent-guardrails/.claude-plugin/plugin.json",
    "plugins/agent-guardrails/hooks/hooks.json",
    "plugins/agent-guardrails/rules.md",
    "plugins/agent-guardrails/agents/cross-reviewer.md",
    "plugins/agent-guardrails/skills/lock-in-correction/SKILL.md",
    "plugins/agent-guardrails/skills/verified-review/SKILL.md",
    "plugins/agent-guardrails/skills/root-cause-debug/SKILL.md",
    "plugins/agent-guardrails/skills/test-at-seam/SKILL.md",
    "plugins/agent-guardrails/skills/repo-memory/SKILL.md",
    "plugins/agent-guardrails/skills/repo-audit/SKILL.md",
    "plugins/agent-guardrails/scripts/pre-tool-guard.sh",
    "plugins/agent-guardrails/scripts/stop-check.sh",
    "plugins/agent-guardrails/scripts/cross-model-review.sh",
    "cursor/rules/agent-guardrails.mdc",
    "cursor/agents/agent-guardrails-cross-reviewer.md",
    "cursor/skills/agent-guardrails-verified-review/SKILL.md",
    "cursor/hooks/cursor-stop-check.sh",
    "templates/agent-check.sh",
    "templates/project-settings.json",
    "scripts/install.sh",
    "bin/agent-audit",
    "agent_audit/cli.py",
    "docs/best-practices-top-20.md",
    "README.md",
]

for path in required_files:
    assert os.path.isfile(path), f"Missing required file: {path}"

for jpath in [
    ".claude-plugin/marketplace.json",
    "plugins/agent-guardrails/.claude-plugin/plugin.json",
    "plugins/agent-guardrails/hooks/hooks.json",
    "templates/project-settings.json",
]:
    with open(jpath, encoding="utf-8") as f:
        data = json.load(f)
    assert isinstance(data, dict), f"Invalid JSON object in {jpath}"

cp_contents = os.listdir("plugins/agent-guardrails/.claude-plugin")
assert cp_contents == ["plugin.json"], f".claude-plugin must only contain plugin.json, got {cp_contents}"

for mdpath in [
    "plugins/agent-guardrails/agents/cross-reviewer.md",
    "plugins/agent-guardrails/skills/lock-in-correction/SKILL.md",
    "plugins/agent-guardrails/skills/verified-review/SKILL.md",
    "plugins/agent-guardrails/skills/root-cause-debug/SKILL.md",
    "plugins/agent-guardrails/skills/test-at-seam/SKILL.md",
    "plugins/agent-guardrails/skills/repo-memory/SKILL.md",
    "plugins/agent-guardrails/skills/repo-audit/SKILL.md",
    "cursor/agents/agent-guardrails-cross-reviewer.md",
    "cursor/skills/agent-guardrails-verified-review/SKILL.md",
]:
    with open(mdpath, encoding="utf-8") as f:
        text = f.read()
    assert text.startswith("---\n"), f"Missing YAML frontmatter in {mdpath}"
    parts = text.split("---\n", 2)
    assert len(parts) >= 3, f"Unclosed YAML frontmatter in {mdpath}"
    fm = parts[1]
    assert "name:" in fm and "description:" in fm, f"Missing name/description in {mdpath}"

with open("cursor/rules/agent-guardrails.mdc", encoding="utf-8") as f:
    mdc = f.read()
assert mdc.startswith("---\n") and "alwaysApply: true" in mdc.split("---\n", 2)[1]

for shpath in [
    "plugins/agent-guardrails/scripts/pre-tool-guard.sh",
    "plugins/agent-guardrails/scripts/stop-check.sh",
    "plugins/agent-guardrails/scripts/cross-model-review.sh",
    "cursor/hooks/cursor-stop-check.sh",
    "templates/agent-check.sh",
    "scripts/install.sh",
    "bin/agent-audit",
    "tests/test_pre_tool_guard.sh",
    "tests/test_stop_check.sh",
    "tests/test_plugin_structure.sh",
    "tests/test_installer.sh",
]:
    assert os.access(shpath, os.X_OK), f"Script is not executable (+x): {shpath}"

forbidden = re.compile(r"(bigbasket|\bbb-|\bBB_|UptimeSquad|BBInstant|Supernova)", re.IGNORECASE)
for root, dirs, files in os.walk("."):
    dirs[:] = [d for d in dirs if d not in (".git", "__pycache__", ".pytest_cache")]
    for fname in files:
        fpath = os.path.join(root, fname)
        if os.path.abspath(fpath) == os.path.abspath("tests/test_plugin_structure.sh"):
            continue
        with open(fpath, encoding="utf-8", errors="ignore") as f:
            content = f.read()
        match = forbidden.search(content)
        assert not match, f"Forbidden internal/legacy token '{match.group(0)}' found in {fpath}"
        if fname.endswith(".py") and "| None" in content and "from __future__ import annotations" not in content:
            raise AssertionError(
                f"{fpath} uses Python 3.10+ '| None' type union without 'from __future__ import annotations' (breaks macOS system Python 3.9)"
            )

README_MAX_WORDS = 350
README_MAX_SECTIONS = 6
with open("README.md", encoding="utf-8") as f:
    readme = f.read()
visible = re.sub(r"<details>.*?</details>", "", readme, flags=re.S)
prose = re.sub(r"```.*?```", "", visible, flags=re.S)
words = len(re.findall(r"[A-Za-z0-9`'/.-]+", prose))
sections = re.split(r"^## ", visible, flags=re.M)[1:]
skim_help = "Keep the README skimmable in 20 seconds: move detail into a collapsed <details> block."
assert words <= README_MAX_WORDS, f"README shows {words} words outside <details> (limit {README_MAX_WORDS}). {skim_help}"
assert len(sections) <= README_MAX_SECTIONS, f"README shows {len(sections)} '##' sections (limit {README_MAX_SECTIONS}). {skim_help}"
for sec in sections:
    title = sec.splitlines()[0]
    assert "```" in sec or re.search(r"^\|", sec, flags=re.M), (
        f"README section '## {title}' has no command block or table; lead each section with the command. {skim_help}"
    )

print("ok   all manifests, frontmatter, executable bits, Python 3.9 compatibility, vendor-neutral checks and skimmable README valid")
PY
