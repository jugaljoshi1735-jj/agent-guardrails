from __future__ import annotations

from dataclasses import dataclass, field
import json
import os
import re
import subprocess
from typing import Any

SKIP_DIRS = {
    ".git",
    "node_modules",
    ".venv",
    "venv",
    "env",
    "__pycache__",
    ".pytest_cache",
    ".ruff_cache",
    ".mypy_cache",
    "dist",
    "build",
    "target",
    "vendor",
    ".next",
    ".nuxt",
    ".dart_tool",
    "coverage",
}

ALWAYS_ON_BASENAMES = {
    "AGENTS.md": "OpenAI Codex / Universal AGENTS.md",
    "CLAUDE.md": "Claude Code",
    "GEMINI.md": "Gemini CLI / Antigravity",
    ".cursorrules": "Cursor",
    ".windsurfrules": "Windsurf",
    ".clinerules": "Cline",
}


AGENT_SKILL_ROOTS = (".claude", ".cursor", "cursor", ".agents", ".agent", ".gemini", ".github", ".windsurf", ".cline")


def is_within(path: str, root: str) -> bool:
    return path == root or path.startswith(root.rstrip(os.sep) + os.sep)


def estimate_tokens(text: str) -> int:
    if not text:
        return 0
    # Empirical average across mixed English prose + code identifiers/paths (~3.8 chars/token)
    return max(1, int(round(len(text) / 3.8)))


def json_value_line(text: str, value: str, after_key: str | None = None) -> int:
    """1-based line of the JSON string literal `value`, searching from the line of `after_key` when given.

    Falls back to the whole file, then to 1 when the value isn't on one line.
    """
    lines = text.split("\n")
    literals = {json.dumps(value), json.dumps(value, ensure_ascii=False)}
    start = 0
    if after_key is not None:
        key_re = re.compile(re.escape(json.dumps(after_key)) + r"\s*:")
        start = next((i for i, ln in enumerate(lines) if key_re.search(ln)), 0)
    for begin in (start, 0):
        for idx in range(begin, len(lines)):
            if any(lit in lines[idx] for lit in literals):
                return idx + 1
    return 1


def is_agent_skill(rel: str, text: str) -> bool:
    """A SKILL.md is a coding-agent skill if it sits in an agent's skills folder or declares Agent Skills frontmatter.

    Applications also keep their own prompts in files named SKILL.md; those must not be audited as agent skills.
    """
    parts = rel.split("/")
    if parts[0] in AGENT_SKILL_ROOTS and "skills" in parts[1:-1]:
        return True
    if "plugins/" in rel and "/skills/" in rel:
        return True
    fm, _, has_fm = parse_frontmatter(text)
    return has_fm and bool(fm.get("name") or fm.get("description"))


def parse_frontmatter(text: str) -> tuple[dict[str, Any], str, bool]:
    """Lightweight YAML frontmatter parser returning (fields, body, has_valid_delimiters)."""
    if not text.startswith("---\n") and not text.startswith("---\r\n"):
        return {}, text, False

    lines = text.splitlines(keepends=True)
    end_idx = None
    for idx in range(1, len(lines)):
        if lines[idx].strip() == "---":
            end_idx = idx
            break
    if end_idx is None:
        return {}, text, False

    fm_lines = lines[1:end_idx]
    body = "".join(lines[end_idx + 1 :])
    data: dict[str, Any] = {}
    current_key: str | None = None
    list_acc: list[str] = []

    for raw_line in fm_lines:
        stripped = raw_line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        if stripped.startswith("- ") and current_key is not None:
            list_acc.append(stripped[2:].strip().strip("\"'"))
            data[current_key] = list(list_acc)
            continue
        if ":" in raw_line and not raw_line.startswith((" ", "\t")):
            key, val = raw_line.split(":", 1)
            current_key = key.strip()
            list_acc = []
            clean_val = val.strip()
            if clean_val in ("", ">", "|", ">-", "|-"):
                data[current_key] = ""
            elif clean_val.lower() == "true":
                data[current_key] = True
            elif clean_val.lower() == "false":
                data[current_key] = False
            elif clean_val.startswith("[") and clean_val.endswith("]"):
                items = [x.strip().strip("\"'") for x in clean_val[1:-1].split(",") if x.strip()]
                data[current_key] = items
            else:
                data[current_key] = clean_val.strip("\"'")
        elif current_key is not None and raw_line.startswith((" ", "\t")):
            prev = str(data.get(current_key, ""))
            data[current_key] = f"{prev} {stripped}".strip()

    return data, body, True


@dataclass
class RepoInventory:
    repo_root: str
    ecosystems: set[str] = field(default_factory=set)
    always_on_instructions: list[str] = field(default_factory=list)
    scoped_rules: list[str] = field(default_factory=list)
    skills: list[str] = field(default_factory=list)
    subagents: list[str] = field(default_factory=list)
    commands: list[str] = field(default_factory=list)
    hook_configs: list[str] = field(default_factory=list)
    mcp_configs: list[str] = field(default_factory=list)
    settings_files: list[str] = field(default_factory=list)
    memory_files: list[str] = field(default_factory=list)
    ignore_files: list[str] = field(default_factory=list)
    hook_scripts: list[str] = field(default_factory=list)
    ci_workflows: list[str] = field(default_factory=list)
    all_agent_files: list[str] = field(default_factory=list)
    scope: str = "repo"  # "user": absolute paths of the user-wide files under the home folder
    _ignored_cache: dict[str, bool] = field(default_factory=dict, repr=False)

    def read_text(self, rel_path: str) -> str:
        full = os.path.join(self.repo_root, rel_path)
        with open(full, "r", encoding="utf-8", errors="replace") as f:
            return f.read()

    def abs_path(self, rel_path: str) -> str:
        return os.path.join(self.repo_root, rel_path)

    def is_local_only(self, rel_path: str) -> bool:
        """True when the file stays on this machine: a *.local.json settings file, or one git ignores."""
        if rel_path.endswith(".local.json"):
            return True
        if rel_path not in self._ignored_cache:
            self._ignored_cache[rel_path] = git_ignores(self.repo_root, rel_path)
        return self._ignored_cache[rel_path]


USER_HOOK_DIRS = (".claude/hooks", ".cursor/hooks")


def discover_user_scope(home: str) -> RepoInventory:
    """The user-wide agent files under the home folder. Repositories under it are not part of this scope."""
    home = os.path.abspath(home)
    inv = RepoInventory(repo_root=home, scope="user")

    def existing(rel: str) -> list[str]:
        path = os.path.join(home, rel)
        return [path] if os.path.isfile(path) else []

    def walk(rel_dir: str, suffixes: tuple[str, ...]) -> list[str]:
        found: list[str] = []
        for dirpath, dirnames, files in os.walk(os.path.join(home, rel_dir)):
            dirnames.sort()
            found.extend(os.path.join(dirpath, name) for name in sorted(files) if name.endswith(suffixes))
        return found

    if os.path.isdir(os.path.join(home, ".claude")):
        inv.ecosystems.add("Claude Code")
    if os.path.isdir(os.path.join(home, ".cursor")):
        inv.ecosystems.add("Cursor")
    inv.settings_files = existing(".claude/settings.json")
    inv.always_on_instructions = existing(".claude/CLAUDE.md")
    inv.scoped_rules = [*walk(".claude/rules", (".md",)), *walk(".cursor/rules", (".md", ".mdc"))]
    inv.hook_configs = existing(".cursor/hooks.json")
    # Claude Code keeps user-scope MCP servers in ~/.claude.json; Cursor in ~/.cursor/mcp.json.
    inv.mcp_configs = [*existing(".cursor/mcp.json"), *existing(".claude.json")]
    inv.hook_scripts = [p for d in USER_HOOK_DIRS for p in walk(d, (".sh", ".py", ".js"))]
    inv.all_agent_files = [
        *inv.settings_files,
        *inv.always_on_instructions,
        *inv.scoped_rules,
        *inv.hook_configs,
        *existing(".cursor/mcp.json"),
        *inv.hook_scripts,
    ]
    return inv


def git_ignores(repo_root: str, rel_path: str) -> bool:
    """True when git would leave `rel_path` out of a commit: ignored and not already tracked."""
    try:
        proc = subprocess.run(
            ["git", "-C", repo_root, "check-ignore", "-q", "--", rel_path],
            capture_output=True,
            timeout=10,
        )
    except (OSError, subprocess.TimeoutExpired):
        return False
    return proc.returncode == 0


def discover_repository(repo_root: str) -> RepoInventory:
    root = os.path.abspath(repo_root)
    inv = RepoInventory(repo_root=root)
    seen: set[str] = set()

    def add_unique(lst: list[str], rel: str, track_agent: bool = True) -> None:
        if rel not in lst:
            lst.append(rel)
        if track_agent and rel not in seen:
            seen.add(rel)
            inv.all_agent_files.append(rel)

    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = sorted(d for d in dirnames if d not in SKIP_DIRS)
        rel_dir = os.path.relpath(dirpath, root)
        if rel_dir == ".":
            rel_dir = ""

        for fname in sorted(filenames):
            rel = os.path.join(rel_dir, fname).replace("\\", "/") if rel_dir else fname
            parts = rel.split("/")
            low_rel = rel.lower()

            # Ignore files
            if fname in (".gitignore", ".aiignore", ".claudeignore", ".cursorignore", ".geminiignore", ".antigravityignore"):
                add_unique(inv.ignore_files, rel, track_agent=(fname != ".gitignore"))
                if fname == ".claudeignore":
                    inv.ecosystems.add("Claude Code")
                elif fname == ".cursorignore":
                    inv.ecosystems.add("Cursor")
                elif fname in (".geminiignore", ".antigravityignore"):
                    inv.ecosystems.add("Gemini CLI / Antigravity")

            # CI workflows
            if len(parts) >= 3 and parts[0] == ".github" and parts[1] == "workflows" and fname.endswith((".yml", ".yaml")):
                add_unique(inv.ci_workflows, rel, track_agent=False)
                continue

            # Always-on root/nested instruction files
            if fname in ALWAYS_ON_BASENAMES:
                inv.ecosystems.add(ALWAYS_ON_BASENAMES[fname])
                add_unique(inv.always_on_instructions, rel)
                continue

            if rel == ".github/copilot-instructions.md":
                inv.ecosystems.add("GitHub Copilot")
                add_unique(inv.always_on_instructions, rel)
                continue

            if len(parts) >= 3 and parts[0] == ".github" and parts[1] == "instructions" and fname.endswith(".instructions.md"):
                inv.ecosystems.add("GitHub Copilot")
                add_unique(inv.scoped_rules, rel)
                continue

            # Rules directories (.claude/rules, .cursor/rules, .agents/rules, .agent/rules, cursor/rules)
            if (
                (len(parts) >= 3 and parts[0] in (".claude", ".cursor", ".agents", ".agent", ".windsurf", ".cline") and parts[1] == "rules")
                or (len(parts) >= 3 and parts[0] == "cursor" and parts[1] == "rules")
                or (rel.endswith("/rules.md") and "plugins/" in rel)
            ) and fname.endswith((".md", ".mdc")):
                if parts[0] in (".claude",) or "claude" in low_rel:
                    inv.ecosystems.add("Claude Code")
                elif parts[0] in (".cursor", "cursor"):
                    inv.ecosystems.add("Cursor")
                elif parts[0] in (".agents", ".agent"):
                    inv.ecosystems.add("OpenAI Codex / Universal AGENTS.md")
                elif parts[0] == ".windsurf":
                    inv.ecosystems.add("Windsurf")
                elif parts[0] == ".cline":
                    inv.ecosystems.add("Cline")

                txt = inv.read_text(rel)
                fm, _, has_fm = parse_frontmatter(txt)
                is_always = True
                if fname.endswith(".mdc"):
                    is_always = bool(fm.get("alwaysApply") is True)
                elif has_fm:
                    if fm.get("paths") or fm.get("globs"):
                        is_always = False
                    elif str(fm.get("trigger", "")).lower() in ("model_decision", "manual", "glob"):
                        is_always = False

                # Plugin template/source files under cursor/rules or plugins/ aren't active workspace rules unless at root
                if parts[0] in ("cursor", "plugins"):
                    add_unique(inv.scoped_rules, rel)
                elif is_always:
                    add_unique(inv.always_on_instructions, rel)
                else:
                    add_unique(inv.scoped_rules, rel)
                continue

            # Skills
            if fname == "SKILL.md":
                if not is_agent_skill(rel, inv.read_text(rel)):
                    continue
                if parts[0] == ".claude" or "plugins/" in rel:
                    inv.ecosystems.add("Claude Code")
                elif parts[0] in (".cursor", "cursor"):
                    inv.ecosystems.add("Cursor")
                else:
                    inv.ecosystems.add("Agent Skills (SKILL.md)")
                add_unique(inv.skills, rel)
                continue

            # Subagents
            if fname.endswith(".md") and (
                (len(parts) >= 3 and parts[0] in (".claude", ".cursor", ".agents", "cursor") and parts[1] == "agents")
                or ("plugins/" in rel and "/agents/" in rel)
            ):
                if parts[0] == ".claude" or "plugins/" in rel:
                    inv.ecosystems.add("Claude Code")
                elif parts[0] in (".cursor", "cursor"):
                    inv.ecosystems.add("Cursor")
                add_unique(inv.subagents, rel)
                continue

            # Custom slash commands / prompts
            if (
                (len(parts) >= 3 and parts[0] in (".claude", ".cursor") and parts[1] == "commands")
                or (len(parts) >= 3 and parts[0] == ".github" and parts[1] == "prompts" and fname.endswith(".prompt.md"))
            ):
                add_unique(inv.commands, rel)
                continue

            # Memory directories
            if (
                (len(parts) >= 3 and parts[0] in (".agents", ".agent", ".claude", ".cursor") and parts[1] == "memory")
                or fname == "MEMORY.md"
            ):
                add_unique(inv.memory_files, rel)
                continue

            # Hook configs
            if fname == "hooks.json" and (
                rel == "hooks.json"
                or parts[0] in (".cursor", ".agents", ".agent")
                or ("plugins/" in rel and fname == "hooks.json")
            ):
                if parts[0] == ".cursor":
                    inv.ecosystems.add("Cursor")
                elif "plugins/" in rel:
                    inv.ecosystems.add("Claude Code")
                add_unique(inv.hook_configs, rel)
                continue

            # Settings files
            if rel in (
                ".claude/settings.json",
                ".claude/settings.local.json",
                ".gemini/settings.json",
                "templates/project-settings.json",
            ) or (fname in ("plugin.json", "marketplace.json") and (".claude-plugin" in parts or rel == "plugin.json")):
                if ".claude" in rel:
                    inv.ecosystems.add("Claude Code")
                elif ".gemini" in rel:
                    inv.ecosystems.add("Gemini CLI / Antigravity")
                add_unique(inv.settings_files, rel)
                if rel in (".claude/settings.json", ".claude/settings.local.json"):
                    add_unique(inv.hook_configs, rel)
                continue

            # MCP configs
            if rel in (".mcp.json", ".cursor/mcp.json", "mcp_config.json") or (
                fname == "mcp_config.json" and "plugins/" in rel
            ):
                inv.ecosystems.add("Model Context Protocol (MCP)")
                add_unique(inv.mcp_configs, rel)
                continue

            # Hook / check shell scripts inside agent folders
            if fname.endswith((".sh", ".py", ".js", ".ts")) and (
                parts[0] in (".claude", ".cursor", ".agents", ".agent", "cursor")
                or ("plugins/" in rel and "/scripts/" in rel)
                or fname == "agent-check.sh"
            ):
                add_unique(inv.hook_scripts, rel)
                continue

    return inv


def extract_referenced_repo_paths(markdown_text: str) -> list[tuple[str, int]]:
    """Extract candidate repo-relative file paths cited in backticks or markdown links."""
    results: list[tuple[str, int]] = []
    in_fence = False
    path_re = re.compile(
        r"`([A-Za-z0-9_./-]+(?:/[A-Za-z0-9_.-]+)+\.(?:md|mdc|py|sh|js|ts|tsx|go|rs|java|kt|json|ya?ml|toml|sql))`"
    )
    link_re = re.compile(r"\]\((?!https?://|mailto:|#|file://|customization://|conversation://)([A-Za-z0-9_./-]+)\)")

    for line_no, line in enumerate(markdown_text.splitlines(), start=1):
        if line.strip().startswith("```"):
            in_fence = not in_fence
            continue
        if in_fence:
            continue
        for m in path_re.finditer(line):
            cand = _strip_leading_dot_slash(m.group(1))
            if _looks_like_concrete_repo_path(cand):
                results.append((cand, line_no))
        for m in link_re.finditer(line):
            cand = _strip_leading_dot_slash(m.group(1).split("#", 1)[0])
            if _looks_like_concrete_repo_path(cand):
                results.append((cand, line_no))
    return results


def _strip_leading_dot_slash(path: str) -> str:
    while path.startswith("./"):
        path = path[2:]
    return path


def _looks_like_concrete_repo_path(cand: str) -> bool:
    if not cand or cand.startswith(("~", "/", "$", "<", "{", "*")):
        return False
    if any(tok in cand for tok in ("*", "<", ">", "{", "}", "...", "path/to", "your-", "example", "my-")):
        return False
    # Ignore runtime/generated/ephemeral data locations and standard dot-config examples
    if cand.startswith(("memory/", "logs/", "tmp/", ".claude/", ".cursor/", ".agents/", ".agent/", ".gemini/")):
        return False
    return "/" in cand
