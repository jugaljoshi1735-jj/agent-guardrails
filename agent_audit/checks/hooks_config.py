from __future__ import annotations

import json
import os
import re
import shlex
from typing import Any
from agent_audit.discovery import RepoInventory, is_within, parse_frontmatter
from agent_audit.models import Category, Finding, FixAction, Severity

LOOP_GUARD_RE = re.compile(r"(stop_hook_active|loop_count|continuationActive)")
EXIT_1_RE = re.compile(r"\bexit\s+1\b")
EXIT_2_OR_DECISION_RE = re.compile(r"(\bexit\s+2\b|sys\.exit\(2\)|permissionDecision|\"decision\"\s*:|\"permission\"\s*:)")


def check_json_syntax(inv: RepoInventory) -> tuple[list[Finding], dict[str, dict[str, Any]]]:
    """CFG-001 / CFG-011 for every hook, settings, and MCP config file; returns the files that parsed to objects."""
    findings: list[Finding] = []
    parsed_json: dict[str, dict[str, Any]] = {}
    for jrel in dict.fromkeys([*inv.hook_configs, *inv.settings_files, *inv.mcp_configs]):
        txt = inv.read_text(jrel)
        try:
            data = json.loads(txt)
            if not isinstance(data, dict):
                findings.append(
                    Finding(
                        rule_id="CFG-011",
                        title="Agent JSON config root must be an object",
                        severity=Severity.HIGH,
                        category=Category.HOOKS_CONFIG,
                        file_path=jrel,
                        line=1,
                        why=f"`{jrel}` parses to `{type(data).__name__}` instead of a JSON object.",
                        impact="Agent harness silently drops or fails to load the configuration file.",
                        remediation=f"Wrap `{jrel}` in a valid top-level JSON `{...}` object.",
                    )
                )
            else:
                parsed_json[jrel] = data
        except json.JSONDecodeError as exc:
            findings.append(
                Finding(
                    rule_id="CFG-001",
                    title=f"Malformed JSON in `{jrel}`",
                    severity=Severity.HIGH,
                    category=Category.HOOKS_CONFIG,
                    file_path=jrel,
                    line=exc.lineno,
                    why=f"JSON parse error at `{jrel}:{exc.lineno}`: {exc.msg}.",
                    impact="Hooks, permissions, or MCP servers in this file fail to load completely.",
                    remediation=f"Fix the JSON syntax error at `{jrel}:{exc.lineno}`.",
                )
            )
    return findings, parsed_json


def check_hooks_and_config(inv: RepoInventory) -> list[Finding]:
    findings, parsed_json = check_json_syntax(inv)

    # 2. Inspect hook registrations (existence, timeouts, duplicates, event contracts)
    referenced_stop_scripts: set[str] = set()
    referenced_pretool_claude_scripts: set[str] = set()

    for hrel in inv.hook_configs:
        data = parsed_json.get(hrel)
        if not data:
            continue
        hooks_obj = data.get("hooks")
        if hooks_obj is None and hrel.endswith("hooks.json") and "hooks" not in data:
            # Antigravity native hooks.json maps hook-name -> {Event: [...]}
            hooks_obj = {}
            for val in data.values():
                if isinstance(val, dict):
                    for ev_k, ev_v in val.items():
                        if isinstance(ev_v, list):
                            hooks_obj.setdefault(ev_k, []).extend(ev_v)

        if not isinstance(hooks_obj, dict):
            continue

        # Cursor stop-only registration caveat note is informational/low only if no other events
        for event_name, entries in hooks_obj.items():
            if not isinstance(entries, list):
                continue
            seen_cmds: set[str] = set()
            handlers: list[dict[str, Any]] = []
            for entry in entries:
                if isinstance(entry, dict) and isinstance(entry.get("hooks"), list):
                    for inner in entry["hooks"]:
                        if isinstance(inner, dict):
                            handlers.append(inner)
                elif isinstance(entry, dict):
                    handlers.append(entry)

            for h in handlers:
                cmd = str(h.get("command") or "").strip()
                if not cmd:
                    continue
                if cmd in seen_cmds:
                    findings.append(
                        Finding(
                            rule_id="CFG-007",
                            title=f"Duplicate hook command registered on `{event_name}`",
                            severity=Severity.LOW,
                            category=Category.HOOKS_CONFIG,
                            file_path=hrel,
                            line=1,
                            why=f"`{hrel}` registers `{cmd}` multiple times under `{event_name}`.",
                            impact="Executes the same hook twice per event, doubling latency.",
                            remediation=f"Deduplicate `{cmd}` under `{event_name}` in `{hrel}`.",
                        )
                    )
                seen_cmds.add(cmd)

                # Missing timeout check on Claude/Antigravity hooks (Cursor stop hooks allow optional timeout)
                if "timeout" not in h and not hrel.startswith(".cursor/"):
                    findings.append(
                        Finding(
                            rule_id="CFG-008",
                            title=f"Hook on `{event_name}` has no explicit `timeout` bound",
                            severity=Severity.LOW,
                            category=Category.HOOKS_CONFIG,
                            file_path=hrel,
                            line=1,
                            why=f"Hook command `{cmd}` in `{hrel}` omits `timeout`.",
                            impact="A hung test runner or network call inside the hook can stall the agent loop.",
                            remediation=f"Add an explicit `\"timeout\": 10` (or `300` for test-suite `Stop` hooks) in `{hrel}`.",
                        )
                    )

                resolved = _resolve_repo_script_from_cmd(inv, hrel, cmd)
                if resolved is not None:
                    rel_script, exists = resolved
                    if not exists:
                        findings.append(
                            Finding(
                                rule_id="CFG-002",
                                title=f"Hook command points to missing script `{rel_script}`",
                                severity=Severity.HIGH,
                                category=Category.HOOKS_CONFIG,
                                file_path=hrel,
                                line=1,
                                why=f"`{hrel}` (`{event_name}`) references `{rel_script}`, which does not exist in the repository.",
                                impact="Hook fails on every trigger, either breaking safety enforcement or spamming errors.",
                                remediation=f"Create `{rel_script}` or update the command path in `{hrel}`.",
                            )
                        )
                    else:
                        if event_name in ("Stop", "stop"):
                            referenced_stop_scripts.add(rel_script)
                        if event_name == "PreToolUse" and (".claude" in hrel or "plugins/" in hrel):
                            referenced_pretool_claude_scripts.add(rel_script)

    # 3. Check executable (+x) bits, Claude exit-1 vs exit-2 bug, and Stop loop-circuit-breakers
    for srel in inv.hook_scripts:
        full = inv.abs_path(srel)
        if not os.path.isfile(full):
            continue
        if srel.endswith(".sh") and not os.access(full, os.X_OK):
            findings.append(
                Finding(
                    rule_id="CFG-003",
                    title=f"Hook / check script `{srel}` is not executable (`+x` missing)",
                    severity=Severity.MEDIUM,
                    category=Category.HOOKS_CONFIG,
                    file_path=srel,
                    line=1,
                    why=f"`{srel}` lacks the executable permission bit.",
                    impact="Direct execution (`./script.sh`) fails with `Permission denied` when triggered by the agent harness.",
                    remediation=f"Run `chmod +x {srel}` (or `agent-audit --fix --apply`) and commit the mode change.",
                    fix=FixAction(
                        fix_id=f"chmod:{srel}",
                        description="Set executable (+x) permission bit on hook/check script",
                        kind="chmod_exec",
                        target_path=srel,
                    ),
                )
            )

        txt = inv.read_text(srel)
        if srel in referenced_pretool_claude_scripts:
            if EXIT_1_RE.search(txt) and not EXIT_2_OR_DECISION_RE.search(txt):
                findings.append(
                    Finding(
                        rule_id="CFG-004",
                        title=f"Claude `PreToolUse` hook `{srel}` uses `exit 1` (non-blocking) instead of `exit 2`",
                        severity=Severity.HIGH,
                        category=Category.HOOKS_CONFIG,
                        file_path=srel,
                        line=1,
                        why="In Claude Code `PreToolUse` hooks, `exit 1` is treated as a non-blocking hook error and allows the tool call to proceed.",
                        impact="Dangerous commands or secret reads intended to be blocked will still execute!",
                        remediation=f"Write the rejection reason to `stderr` and exit with code `2` (`exit 2`) in `{srel}`.",
                    )
                )

        if srel in referenced_stop_scripts or "stop-check" in os.path.basename(srel):
            if not LOOP_GUARD_RE.search(txt):
                findings.append(
                    Finding(
                        rule_id="CFG-005",
                        title=f"`Stop` hook `{srel}` lacks retry-loop circuit breaker",
                        severity=Severity.MEDIUM,
                        category=Category.HOOKS_CONFIG,
                        file_path=srel,
                        line=1,
                        why=f"`{srel}` does not inspect `stop_hook_active`, `loop_count`, or `continuationActive`.",
                        impact="A persistent lint/test failure can trap the agent in an infinite retry loop, burning unbounded tokens (OWASP LLM10).",
                        remediation=f"Check `stop_hook_active` (Claude), `loop_count >= 1` (Cursor), or `continuationActive` (Antigravity) in `{srel}`.",
                    )
                )

    # 4. Validate SKILL.md, subagent, and Cursor .mdc frontmatter schemas
    for srel in inv.skills:
        txt = inv.read_text(srel)
        fm, _, has_fm = parse_frontmatter(txt)
        parent_folder = os.path.basename(os.path.dirname(srel))

        # Note: some repos keep non-Agent-Skills runtime prompts named SKILL.md without frontmatter;
        # still flag under standard `.claude/skills`, `.cursor/skills`, `.agents/skills`, `plugins/*/skills`
        is_standard_skill_root = any(
            seg in srel for seg in (".claude/skills/", ".cursor/skills/", "cursor/skills/", ".agents/skills/", ".agent/skills/", "plugins/")
        )
        if not has_fm:
            if is_standard_skill_root:
                findings.append(
                    Finding(
                        rule_id="CFG-006",
                        title="Missing YAML frontmatter in `SKILL.md`",
                        severity=Severity.MEDIUM,
                        category=Category.HOOKS_CONFIG,
                        file_path=srel,
                        line=1,
                        why=f"`{srel}` has no `---` YAML frontmatter declaring `name` and `description`.",
                        impact="Agent harnesses silently drop or fail to auto-discover skills lacking `name` and `description`.",
                        remediation=f"Add `---\\nname: {parent_folder}\\ndescription: ...\\n---` at the top of `{srel}`.",
                    )
                )
            continue

        sname = str(fm.get("name") or "").strip()
        sdesc = str(fm.get("description") or "").strip()
        if not sname or not sdesc:
            findings.append(
                Finding(
                    rule_id="CFG-012",
                    title="Incomplete `SKILL.md` frontmatter (`name` and `description` required)",
                    severity=Severity.MEDIUM,
                    category=Category.HOOKS_CONFIG,
                    file_path=srel,
                    line=1,
                    why=f"`{srel}` omits `{'name' if not sname else 'description'}` in YAML frontmatter.",
                    impact="Harnesses rely on `description` for progressive-disclosure activation and drop malformed skills.",
                    remediation=f"Populate both `name: {parent_folder}` and a clear third-person `description` in `{srel}`.",
                )
            )
        elif is_standard_skill_root and sname != parent_folder:
            findings.append(
                Finding(
                    rule_id="CFG-010",
                    title=f"Skill `name: {sname}` does not match folder `{parent_folder}`",
                    severity=Severity.LOW,
                    category=Category.HOOKS_CONFIG,
                    file_path=srel,
                    line=2,
                    why=f"`{srel}` declares `name: {sname}` inside directory `{parent_folder}/`.",
                    impact="Strict Agent Skills validators reject or mis-namespace skills whose `name` differs from the folder name.",
                    remediation=f"Set `name: {parent_folder}` in `{srel}` (or rename the folder to `{sname}`).",
                )
            )

    for rrel in [*inv.always_on_instructions, *inv.scoped_rules]:
        if rrel.endswith(".mdc"):
            txt = inv.read_text(rrel)
            fm, _, has_fm = parse_frontmatter(txt)
            if not has_fm or (
                fm.get("alwaysApply") is not True
                and not fm.get("globs")
                and not fm.get("description")
            ):
                findings.append(
                    Finding(
                        rule_id="CFG-009",
                        title="Cursor `.mdc` rule has no activation trigger (`alwaysApply`, `globs`, or `description`)",
                        severity=Severity.MEDIUM,
                        category=Category.HOOKS_CONFIG,
                        file_path=rrel,
                        line=1,
                        why=f"`{rrel}` neither sets `alwaysApply: true` nor defines `globs` or `description`.",
                        impact="Rule becomes unreachable dead configuration unless manually `@`-mentioned.",
                        remediation=f"Set `alwaysApply: true`, add file `globs`, or provide an agent-selectable `description` in `{rrel}`.",
                    )
                )

    return findings


def _resolve_repo_script_from_cmd(inv: RepoInventory, config_rel: str, cmd: str) -> tuple[str, bool] | None:
    try:
        tokens = shlex.split(cmd)
    except ValueError:
        tokens = cmd.split()

    if not tokens:
        return None

    config_dir = os.path.dirname(inv.abs_path(config_rel))
    plugin_dir = os.path.dirname(config_dir) if os.path.basename(config_dir) == "hooks" else config_dir
    interpreters = {"bash", "sh", "zsh", "dash", "python3", "python", "node", "bun"}
    non_script_clis = {
        "pytest", "ruff", "npm", "pnpm", "yarn", "npx", "uvx", "uv", "cargo", "go", "git", "make", "prettier", "eslint", "tsc"
    }
    script_exts = (".sh", ".py", ".js", ".ts", ".mjs", ".cjs", ".rb", ".pl")

    first_exe = os.path.basename(tokens[0])
    if first_exe in non_script_clis:
        return None

    for tok in tokens:
        base_tok = os.path.basename(tok)
        if base_tok in interpreters:
            continue
        if tok in ("-c", "-lc", "-ec", "-m"):
            # Inline interpreter command or module (`bash -c "..."`, `python3 -m ...`), not a script file path
            return None
        if tok.startswith("-"):
            continue
        if tok.startswith(("~/", "$HOME/", "${HOME}/")):
            return None

        looks_like_script = tok.endswith(script_exts) or tok.startswith(
            ("./", "${CLAUDE_PLUGIN_ROOT}/", "$CLAUDE_PLUGIN_ROOT/", "${CLAUDE_PROJECT_DIR}/", "$CLAUDE_PROJECT_DIR/", ".claude/", ".cursor/", ".agents/")
        )
        if not looks_like_script:
            return None

        if "${CLAUDE_PLUGIN_ROOT}" in tok:
            candidates = [tok.replace("${CLAUDE_PLUGIN_ROOT}", plugin_dir)]
        elif "$CLAUDE_PLUGIN_ROOT" in tok:
            candidates = [tok.replace("$CLAUDE_PLUGIN_ROOT", plugin_dir)]
        elif "${CLAUDE_PROJECT_DIR}" in tok:
            candidates = [tok.replace("${CLAUDE_PROJECT_DIR}", inv.repo_root)]
        elif "$CLAUDE_PROJECT_DIR" in tok:
            candidates = [tok.replace("$CLAUDE_PROJECT_DIR", inv.repo_root)]
        elif not os.path.isabs(tok):
            # Harnesses run project hooks from the project root; some configs still write paths relative to themselves.
            candidates = [os.path.join(inv.repo_root, tok), os.path.join(config_dir, tok)]
        else:
            return None

        in_repo = [
            os.path.abspath(c) for c in candidates
            if is_within(os.path.abspath(c), inv.repo_root) and not os.path.isdir(os.path.abspath(c))
        ]
        if not in_repo:
            return None
        found = next((c for c in in_repo if os.path.isfile(c)), None)
        rel = os.path.relpath(found or in_repo[0], inv.repo_root).replace("\\", "/")
        return rel, found is not None
    return None
