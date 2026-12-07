from __future__ import annotations

import json
import os
import re
from agent_audit.discovery import (
    RepoInventory,
    estimate_tokens,
    extract_referenced_repo_paths,
    is_within,
    parse_frontmatter,
)
from agent_audit.models import Category, Finding, Severity, TokenBreakdown

MCP_TOKENS_PER_SERVER_ESTIMATE = 1200
AT_IMPORT_RE = re.compile(r"(?:^|\s)@([A-Za-z0-9_./-]+\.(?:md|mdc|txt|json|ya?ml))")
DOMAIN_KEYWORDS_RE = re.compile(
    r"\b(react|nextjs|tailwind|css|playwright|cypress|prisma|drizzle|sqlalchemy|migration|graphql|ios|swift|android|flutter)\b",
    re.IGNORECASE,
)


def check_token_efficiency(inv: RepoInventory) -> tuple[list[Finding], TokenBreakdown]:
    findings: list[Finding] = []
    tb = TokenBreakdown()

    # 1. Measure always-on instruction files + transitive @path imports
    paragraphs_by_file: dict[str, set[str]] = {}
    pkg_managers_by_file: dict[str, set[str]] = {}
    real_root = os.path.realpath(inv.repo_root)
    always_on_realpaths = {os.path.realpath(inv.abs_path(p)) for p in inv.always_on_instructions}

    for rel in inv.always_on_instructions:
        txt = inv.read_text(rel)
        lcount = len(txt.splitlines())
        toks = estimate_tokens(txt)

        # Strip fenced code blocks before scanning @file imports
        unfenced_lines: list[str] = []
        in_fence = False
        for raw_ln in txt.splitlines():
            if raw_ln.strip().startswith("```"):
                in_fence = not in_fence
                unfenced_lines.append("")
            elif not in_fence:
                unfenced_lines.append(raw_ln)
            else:
                unfenced_lines.append("")
        unfenced_txt = "\n".join(unfenced_lines)

        for m in AT_IMPORT_RE.finditer(unfenced_txt):
            imp = m.group(1)
            imp_abs = os.path.realpath(os.path.join(os.path.dirname(inv.abs_path(rel)), imp))
            if not is_within(imp_abs, real_root):
                continue
            if os.path.isfile(imp_abs):
                with open(imp_abs, "r", encoding="utf-8", errors="replace") as f:
                    imp_txt = f.read()
                imp_toks = estimate_tokens(imp_txt)
                # Avoid double-counting files that are already tracked in always_on_instructions (e.g. @AGENTS.md)
                if imp_abs not in always_on_realpaths:
                    toks += imp_toks
                if os.path.basename(imp).lower() == "readme.md":
                    line_no = unfenced_txt[: m.start()].count("\n") + 1
                    findings.append(
                        Finding(
                            rule_id="TOK-006",
                            title="Always-on instruction file `@`-imports human `README.md`",
                            severity=Severity.MEDIUM,
                            category=Category.TOKEN_EFFICIENCY,
                            file_path=rel,
                            line=line_no,
                            why=f"`{rel}` imports `@{imp}`, injecting `{imp_toks:,}` tokens of human onboarding/marketing prose into every turn.",
                            impact="Accelerates Context Rot and increases latency/cost on every prompt.",
                            remediation=f"Remove `@{imp}` from `{rel}` and keep only concise machine-actionable commands in `AGENTS.md` / `CLAUDE.md`.",
                        )
                    )

        tb.always_on_files.append((rel, lcount, toks))

        if toks > 6000:
            findings.append(
                Finding(
                    rule_id="TOK-001",
                    title=f"Severely oversized always-on instruction file (~{toks:,} tokens)",
                    severity=Severity.HIGH,
                    category=Category.TOKEN_EFFICIENCY,
                    file_path=rel,
                    line=1,
                    why=f"`{rel}` ({lcount:,} lines, ~{toks:,} tokens) is injected on every turn, far above the ~2,500-token recommended ceiling.",
                    impact="Dilutes model attention across turns (Context Rot), degrading adherence to critical constraints and inflating API cost.",
                    remediation=f"Trim `{rel}` to <200 lines of core commands/invariants and move detailed workflows into `.agents/skills/*/SKILL.md` or path-scoped rules.",
                )
            )
        elif toks > 2500 or lcount > 220:
            findings.append(
                Finding(
                    rule_id="TOK-001",
                    title=f"Large always-on instruction file ({lcount:,} lines, ~{toks:,} tokens)",
                    severity=Severity.MEDIUM,
                    category=Category.TOKEN_EFFICIENCY,
                    file_path=rel,
                    line=1,
                    why=f"`{rel}` exceeds the ~200-line / 2,500-token target for always-on root context.",
                    impact="Consumes per-turn context budget even on unrelated tasks.",
                    remediation=f"Extract domain-specific sections from `{rel}` into on-demand skills (`SKILL.md`) or glob-scoped `.claude/rules/` / `.cursor/rules/` files.",
                )
            )

        # Un-scoped domain rules inside .claude/rules or .cursor/rules
        parts = rel.split("/")
        if len(parts) >= 3 and parts[0] in (".claude", ".cursor", ".agents", ".agent", ".windsurf", ".cline") and parts[1] == "rules":
            if lcount > 90 or (lcount > 45 and len(DOMAIN_KEYWORDS_RE.findall(txt)) >= 3):
                findings.append(
                    Finding(
                        rule_id="TOK-004",
                        title="Domain-specific rule loads globally on every turn without path globs",
                        severity=Severity.MEDIUM,
                        category=Category.TOKEN_EFFICIENCY,
                        file_path=rel,
                        line=1,
                        why=f"`{rel}` ({lcount} lines) has no `paths:` / `globs:` restriction (or sets `alwaysApply: true`).",
                        impact="Loads specialized framework rules even when editing unrelated directories.",
                        remediation=f"Add `paths:` frontmatter (Claude Code) or `globs:` with `alwaysApply: false` (Cursor) to `{rel}`.",
                    )
                )

        # Collect normalized bullet/paragraph fingerprints for duplicate & conflict checks
        if os.path.dirname(rel) in ("", ".claude", ".github"):
            paras = {
                re.sub(r"\s+", " ", ln.strip().lower())
                for ln in txt.splitlines()
                if len(ln.strip()) >= 45 and not ln.strip().startswith(("#", "```", "|---"))
            }
            if paras:
                paragraphs_by_file[rel] = paras

            pms: set[str] = set()
            for pm in ("pnpm ", "yarn ", "bun test", "bun run", "npm test", "npm run", "poetry run", "uv run"):
                if re.search(rf"`[^`]*\b{re.escape(pm)}", txt):
                    pms.add(pm.strip())
            if pms:
                pkg_managers_by_file[rel] = pms

    # 2. Cross-file duplication & conflicting command detection
    root_files = sorted(paragraphs_by_file.keys())
    for i in range(len(root_files)):
        for j in range(i + 1, len(root_files)):
            f1, f2 = root_files[i], root_files[j]
            shared = paragraphs_by_file[f1] & paragraphs_by_file[f2]
            smaller = min(len(paragraphs_by_file[f1]), len(paragraphs_by_file[f2]))
            if len(shared) >= 4 or (smaller >= 3 and len(shared) / max(1, smaller) >= 0.5):
                findings.append(
                    Finding(
                        rule_id="TOK-003",
                        title=f"Duplicated instructions across `{f1}` and `{f2}`",
                        severity=Severity.MEDIUM,
                        category=Category.TOKEN_EFFICIENCY,
                        file_path=f2,
                        line=1,
                        why=f"`{f1}` and `{f2}` duplicate {len(shared)} identical instruction lines.",
                        impact="Doubles token consumption in multi-standard agents and creates split-brain drift when one file is updated without the other.",
                        remediation=f"Keep `AGENTS.md` as the single source of truth and make `{f2}` a thin 2-line `@AGENTS.md` pointer or symlink.",
                    )
                )

    pm_files = sorted(pkg_managers_by_file.keys())
    js_pms = {"npm test", "npm run", "pnpm", "yarn", "bun test", "bun run"}
    for i in range(len(pm_files)):
        for j in range(i + 1, len(pm_files)):
            f1, f2 = pm_files[i], pm_files[j]
            s1 = {x.split()[0] for x in pkg_managers_by_file[f1] if x in js_pms or x.split()[0] in ("pnpm", "yarn")}
            s2 = {x.split()[0] for x in pkg_managers_by_file[f2] if x in js_pms or x.split()[0] in ("pnpm", "yarn")}
            if len(s1) == 1 and len(s2) == 1 and s1 != s2:
                findings.append(
                    Finding(
                        rule_id="TOK-003",
                        title=f"Conflicting package manager commands (`{next(iter(s1))}` vs `{next(iter(s2))}`)",
                        severity=Severity.MEDIUM,
                        category=Category.TOKEN_EFFICIENCY,
                        file_path=f2,
                        line=1,
                        why=f"`{f1}` instructs using `{next(iter(s1))}` while `{f2}` instructs using `{next(iter(s2))}`.",
                        impact="Causes command failures, lockfile corruption, and inconsistent builds across Cursor vs. Claude Code.",
                        remediation=f"Align `{f1}` and `{f2}` on a single canonical package manager command.",
                    )
                )

    # 3. Skills: frontmatter catalog cost vs oversized SKILL.md bodies
    for srel in inv.skills:
        txt = inv.read_text(srel)
        fm, body, _ = parse_frontmatter(txt)
        cat_str = f"{fm.get('name', '')}: {fm.get('description', '')}"
        tb.skill_catalog_tokens += estimate_tokens(cat_str)
        lcount = len(txt.splitlines())
        body_toks = estimate_tokens(body)
        tb.scoped_or_ondemand_files.append((srel, lcount, body_toks))

        skill_dir = os.path.dirname(inv.abs_path(srel))
        has_refs = os.path.isdir(os.path.join(skill_dir, "references")) or os.path.isdir(
            os.path.join(skill_dir, "resources")
        )
        if lcount > 400 and not has_refs:
            findings.append(
                Finding(
                    rule_id="TOK-005",
                    title=f"Oversized `SKILL.md` ({lcount} lines) without `references/` split",
                    severity=Severity.LOW,
                    category=Category.TOKEN_EFFICIENCY,
                    file_path=srel,
                    line=1,
                    why=f"`{srel}` packs {lcount} lines (~{body_toks:,} tokens) into one monolithic skill file with no `references/` directory.",
                    impact="Injects bulky reference material all at once whenever the skill triggers.",
                    remediation=f"Keep `{srel}` under ~200 lines of core steps and move detailed examples/schemas into `{os.path.dirname(srel)}/references/`.",
                )
            )

    # 4. Scoped rule files with overly broad `**/*` globs
    for rrel in inv.scoped_rules:
        txt = inv.read_text(rrel)
        fm, _, _ = parse_frontmatter(txt)
        globs_val = str(fm.get("globs") or fm.get("paths") or "")
        if globs_val.strip("[]\"' ") in ("*", "**", "**/*"):
            findings.append(
                Finding(
                    rule_id="TOK-004",
                    title="Path-scoped rule uses catch-all `**/*` glob",
                    severity=Severity.LOW,
                    category=Category.TOKEN_EFFICIENCY,
                    file_path=rrel,
                    line=1,
                    why=f"`{rrel}` sets glob `{globs_val}`, matching every file in the repository.",
                    impact="Defeats path-based progressive disclosure and behaves as an always-on rule.",
                    remediation=f"Narrow `globs` / `paths` in `{rrel}` to the specific directory or extension it governs.",
                )
            )

    # 5. MCP server schema overhead
    mcp_names: set[str] = set()
    for mrel in [*inv.mcp_configs, *inv.settings_files]:
        try:
            data = json.loads(inv.read_text(mrel))
            if isinstance(data, dict) and isinstance(data.get("mcpServers"), dict):
                for sname, scfg in data["mcpServers"].items():
                    if not (isinstance(scfg, dict) and scfg.get("disabled") is True):
                        mcp_names.add(sname)
        except Exception:
            pass

    tb.mcp_server_count = len(mcp_names)
    tb.mcp_estimated_tokens = tb.mcp_server_count * MCP_TOKENS_PER_SERVER_ESTIMATE
    tb.total_always_on_tokens = (
        sum(t for _, _, t in tb.always_on_files) + tb.skill_catalog_tokens + tb.mcp_estimated_tokens
    )

    if tb.total_always_on_tokens > 12000:
        findings.append(
            Finding(
                rule_id="TOK-002",
                title=f"Excessive aggregate per-turn context tax (~{tb.total_always_on_tokens:,} tokens/turn)",
                severity=Severity.HIGH,
                category=Category.TOKEN_EFFICIENCY,
                file_path=".",
                line=None,
                why=f"Combined always-on instructions, skill descriptions, and {tb.mcp_server_count} MCP servers consume ~{tb.total_always_on_tokens:,} tokens before any user prompt.",
                impact="Severely degrades multi-step reasoning reliability and inflates per-turn token spend.",
                remediation="Prune always-on `.md` files, disable unused workspace MCP servers, and convert domain docs into path-scoped rules or skills.",
            )
        )
    elif tb.total_always_on_tokens > 6500:
        findings.append(
            Finding(
                rule_id="TOK-002",
                title=f"Elevated per-turn always-on context tax (~{tb.total_always_on_tokens:,} tokens/turn)",
                severity=Severity.MEDIUM,
                category=Category.TOKEN_EFFICIENCY,
                file_path=".",
                line=None,
                why=f"Always-on context consumes ~{tb.total_always_on_tokens:,} tokens on every turn (target: <5,000 tokens).",
                impact="Leaves less attention budget for long debugging trajectories and multi-file diffs.",
                remediation="Move specialized instructions out of always-on root files into `.agents/skills/` or glob-scoped rules.",
            )
        )

    # 6. Memory bloat check
    non_local_mem = [m for m in inv.memory_files if not m.endswith(".local.md") and not m.endswith("README.md")]
    if len(non_local_mem) > 3:
        findings.append(
            Finding(
                rule_id="TOK-008",
                title=f"Fragmented repository memory architecture ({len(non_local_mem)} committed memory files)",
                severity=Severity.MEDIUM,
                category=Category.TOKEN_EFFICIENCY,
                file_path=non_local_mem[0],
                line=1,
                why=f"Found {len(non_local_mem)} committed agent memory files ({', '.join(non_local_mem[:4])}).",
                impact="Causes frequent Git merge conflicts across branches and bloats retrieval context with stale session logs.",
                remediation="Consolidate verified non-testable gotchas into a single `.agents/memory/lessons.md` and gitignore `*.local.md` iteration logs.",
            )
        )

    # 7. Stale / dead path references in always-on root instructions
    for rel in inv.always_on_instructions:
        # Only check repo-level instructions (not plugin templates meant for other repos)
        if rel.startswith(("plugins/", "cursor/", "templates/")):
            continue
        txt = inv.read_text(rel)
        base_dir = os.path.dirname(inv.abs_path(rel))
        reported_paths: set[str] = set()
        for cand, line_no in extract_referenced_repo_paths(txt):
            if cand in reported_paths:
                continue
            full_from_root = os.path.normpath(inv.abs_path(cand))
            full_from_dir = os.path.normpath(os.path.join(base_dir, cand))
            if not any(is_within(p, inv.repo_root) for p in (full_from_root, full_from_dir)):
                continue
            if not (os.path.exists(full_from_root) or os.path.exists(full_from_dir)):
                reported_paths.add(cand)
                findings.append(
                    Finding(
                        rule_id="TOK-007",
                        title=f"Dead file path `{cand}` referenced in agent instructions",
                        severity=Severity.MEDIUM,
                        category=Category.TOKEN_EFFICIENCY,
                        file_path=rel,
                        line=line_no,
                        why=f"`{rel}:{line_no}` references `{cand}`, which does not exist in the repository.",
                        impact="Forces coding agents into wasted file-search tool loops and encourages hallucinated paths.",
                        remediation=f"Update or remove the stale path reference `{cand}` at `{rel}:{line_no}`.",
                    )
                )

    return findings, tb
