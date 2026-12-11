# Top 20 Proven Best Practices & Auditing Architecture for Agentic Coding Environments

This reference synthesizes empirical LLM research, official guidance from coding-agent vendors, open-source agent security tooling, and production software engineering standards behind `agent-audit`.

---

## Part 1: Existing Open-Source Landscape (Reuse vs. Build)

Before building custom checks, mature engineering teams leverage proven open-source scanners where they excel and fill only the cross-vendor repository-governance gaps:

| Domain | Proven Open-Source Tool | What It Solves Well | What `agent-audit` Adds / Integrates |
| :--- | :--- | :--- | :--- |
| **Git & Secret Scanning** | **Gitleaks** ([github.com/gitleaks/gitleaks](https://github.com/gitleaks/gitleaks)) | Deep entropy + 150+ vendor regexes across Git history and working trees | Delegates to `gitleaks` when installed (`--external-tools`), plus built-in zero-dep scanning of `.mcp.json`, `settings.json`, `.mdc`, and `SKILL.md` |
| **Shell Hook AST Analysis** | **ShellCheck** ([github.com/koalaman/shellcheck](https://github.com/koalaman/shellcheck)) | AST-level unquoted expansion, word-splitting, and POSIX pitfalls in `.sh` scripts | Delegates to `shellcheck` on discovered hook scripts when installed, plus agent-specific exit-code (`exit 1` vs `exit 2`) and stdin JSON checks |
| **Agent CLI health & instruction review** | **Each tool's own checks**: Claude Code `claude doctor`, `/doctor prompt-audit`, `claude plugin validate`; Codex `codex doctor` ([Claude Code docs](https://code.claude.com/docs/en/memory#audit-your-instruction-files)); for projects that call the Claude API, `/claude-api prompt-audit` and `/claude-api harness-audit` ([Unhobbling agent harnesses](https://claude.dev/blog/unhobbling-agent-harnesses/))) | Install and settings health, and a model's review of instruction files for stale or contradicting guidance | Runs `claude plugin validate` on `.claude-plugin/` manifests and `claude doctor` when installed (`--external-tools`); Next steps names each detected tool's own commands instead of repeating their checks |
| **MCP & Skill Poisoning** | **Snyk `agent-scan` / Invariant `mcp-scan`** ([github.com/snyk/agent-scan](https://github.com/snyk/agent-scan)) & **Cisco `mcp-scanner`** ([github.com/cisco-ai-defense/mcp-scanner](https://github.com/cisco-ai-defense/mcp-scanner)) | Live inspection of MCP server tool descriptions for tool poisoning and rug-pulls | Offline static checks for unpinned `npx -y`/`uvx`, plaintext HTTP MCPs, and inline credentials; for live tool-description scanning, run `snyk-agent-scan` or `mcp-scanner` yourself (the audit does not call them) |
| **Prompt & Agent Red-Teaming** | **Promptfoo** ([github.com/promptfoo/promptfoo](https://github.com/promptfoo/promptfoo)) & **NVIDIA Garak** ([github.com/NVIDIA/garak](https://github.com/NVIDIA/garak)) | Dynamic adversarial evaluation of model prompts and custom agents | Static pre-commit detection of hidden Unicode bidi/zero-width chars, HTML-comment prompt injections, and untrusted writable files inside `rules/` |
| **Open Instruction Standards** | **`AGENTS.md`** ([agents.md](https://agents.md) / [github.com/agentsmd/agents.md](https://github.com/agentsmd/agents.md)) & **Agent Skills** ([agentskills.io](https://agentskills.io) / [github.com/agentskills/agentskills](https://github.com/agentskills/agentskills)) | Vendor-neutral project instruction format and progressive-disclosure skill spec | Cross-vendor drift detection (`CLAUDE.md` vs `AGENTS.md` vs `.cursor/rules`), dead-path verification, and always-on token turn-tax accounting |

---

## Part 2: Critical Staff/Principal Engineering Insights (Challenging Common Assumptions)

1. **Not all `.md` files cost per-turn tokens (`README.md` != `AGENTS.md`):**
   Agents do **not** inject `README.md` or `docs/*.md` on every turn (unless `@README.md` is imported inside `CLAUDE.md`). Penalizing a thorough `README.md` creates false alarms. What actually burns tokens and causes *Context Rot* on every turn is **Always-On Context**: root/ancestor `AGENTS.md`, `CLAUDE.md`, un-scoped `.claude/rules/*.md`, `alwaysApply: true` `.cursor/rules/*.mdc`, `.github/copilot-instructions.md`, skill frontmatter catalogs, and bloated MCP tool schemas.
2. **Prompts are advisory; only permissions, hooks, and sandboxes are security boundaries:**
   Writing `"NEVER READ .ENV OR RUN RM -RF"` in `CLAUDE.md` is an L1 advisory hint that fails under context dilution or indirect prompt injection. Security invariants must live in L2 static deny lists (`permissions.deny` for Claude Code, which ignores `.claudeignore`; `.cursorignore` for Cursor) and L3 deterministic hooks (`PreToolUse` / `beforeShellExecution` / `beforeReadFile`).
3. **Auto-loaded `rules/` directories are a second-order prompt injection vector:**
   Agent harnesses auto-load *every* `.md`/`.mdc` file inside `.claude/rules/`, `.cursor/rules/`, and `.agents/rules/`. Placing agent-writable memory, scratchpads, or unapproved rule proposals inside `rules/` lets untrusted repository data promote itself into system-level instructions on the next turn.
4. **Stale path references in `AGENTS.md` actively induce hallucinations:**
   When a refactor renames `scripts/run_tests.sh` but leaves the old path in `AGENTS.md`, every future session wastes tool calls probing dead paths or hallucinates workarounds. Every file path cited in agent instruction files should be verified against the live working tree in CI.
5. **Auto-fix must never rewrite human engineering prose unattended:**
   Mechanical defects (`chmod +x` on hook scripts, stripping invisible zero-width characters, generating missing `.cursorignore` entries, removing HIGH-risk `permissions.allow` rules after a backup) are safe for `--fix --apply`. A permission that is merely convenient (`pip install *`, `git commit *`) is reported, never removed. Rewriting `AGENTS.md` instructions requires human review (`--fix` defaults to a read-only dry-run plan).

---

## Part 3: Top 20 Proven Best Practices for Agentic Coding Environments

### A. Context Economics & Token Efficiency

1. **Keep always-on root instructions (`AGENTS.md` / `CLAUDE.md`) under ~150–200 lines (<2,500 tokens).**
   *Why:* Chroma's *Context Rot* benchmarks and Stanford's *Lost in the Middle* study demonstrate sharp instruction-following degradation as always-on input tokens grow and dilute attention weights.
   *References:* [Chroma Research — Context Rot](https://research.trychroma.com/context-rot); [Liu et al., *Lost in the Middle* (arXiv:2307.03172)](https://arxiv.org/abs/2307.03172); [Claude Code Settings & Memory Docs](https://code.claude.com/docs/en/memory).
2. **Use progressive disclosure (`SKILL.md` + `references/`) for workflows instead of monolithic rule files.**
   *Why:* On-demand skills expose only ~30–60 tokens of YAML frontmatter (`name` + `description`) per turn, loading full runbooks only when triggered.
   *References:* [Agent Skills Open Specification](https://agentskills.io); [Anthropic — Claude Code Best Practices](https://www.anthropic.com/engineering/claude-code-best-practices).
3. **Scope domain rules by path globs (`paths:` in `.claude/rules/`, `globs:` in `.cursor/rules/*.mdc`, or nested subdir `AGENTS.md`).**
   *Why:* Frontend React rules should not load when editing Go database migrations.
   *References:* [AGENTS.md Specification](https://agents.md); [Cursor Rules Documentation](https://docs.cursor.com/context/rules).
4. **Maintain a single canonical instruction source instead of duplicating prose across `CLAUDE.md`, `AGENTS.md`, and `.cursorrules`.**
   *Why:* Duplicate files inevitably drift (e.g., `npm test` in one file vs. `pnpm test` in another) and double token cost when tools read both `AGENTS.md` and tool-specific rules.
   *References:* [AGENTS.md Multi-Tool Portability](https://github.com/agentsmd/agents.md).
5. **Audit MCP server count and tool-schema bloat per workspace.**
   *Why:* Every enabled MCP server injects all of its tool JSON schemas into context on every turn (often 2,000–15,000+ tokens per server), silently consuming context budgets and increasing tool-selection errors.
   *References:* [Model Context Protocol Architecture](https://modelcontextprotocol.io/docs/concepts/tools); [Chroma — Context Rot](https://research.trychroma.com/context-rot).
6. **Verify every file path and CLI command cited in `AGENTS.md` / `CLAUDE.md` against the live repository.**
   *Why:* Dead file links and obsolete scripts force agents into wasted search loops and fabricated commands.
   *References:* [AGENTS.md Authoring Guidelines](https://agents.md).

### B. Security, Least Privilege & Supply Chain

7. **Enforce secret and credential boundaries via hard harness rules (`permissions.deny`, `.cursorignore`, `PreToolUse`), never via Markdown requests, and commit them.**
   Claude Code ignores `.claudeignore`; use `Read(**/.env)` deny rules. Rules in a gitignored or `*.local.json` file protect only your machine, not teammates or CI (`SEC-013`). Run `agent-audit --user` to check that a user-wide guard (the plugin's hook, a `Read` deny rule in `~/.claude/settings.json`, or a Cursor `beforeReadFile` hook) covers every repository (`SEC-014`).
   *Why:* Directly mitigates **OWASP LLM02 (Sensitive Information Disclosure)** by blocking `.env`, `*.pem`, `*.key`, `~/.ssh/*`, and `~/.aws/*` outside the LLM.
   *References:* [OWASP Top 10 for LLM Applications 2025](https://genai.owasp.org/llm-top-10/); [Claude Code Settings & Permissions](https://code.claude.com/docs/en/settings); [Claude Code permissions](https://code.claude.com/docs/en/permissions).
8. **Never enable wildcard shell execution (`Bash(*)`, `dangerouslySkipPermissions`) in committed repository configs.**
   *Why:* Directly causes **OWASP LLM06 (Excessive Agency)** and **ASI02 (Tool Misuse)**—a single indirect prompt injection in an issue, dependency README, or test fixture becomes arbitrary local code execution.
   The same applies to rules saved by "Always allow" in `.claude/settings.local.json`: `rm -rf …`, `Read(//Users/<you>/**)`, `python3 -c *`, and `additionalDirectories` such as `~/Library/LaunchAgents` (`SEC-011`, `SEC-012`). An exact rule only re-runs that one command; a rule ending in `*` approves every command that starts the same way.
   *References:* [OWASP Top 10 for Agentic Applications (ASI)](https://genai.owasp.org); [Claude Code Security Docs](https://code.claude.com/docs/en/security).
9. **Pin third-party MCP server packages and container digests (ban unpinned `npx -y pkg` / `uvx pkg@latest` and plaintext remote `http://` MCP endpoints).**
   *Why:* Prevents **OWASP LLM03 (Supply Chain Vulnerabilities)**, npm/PyPI package hijacks, and MCP "rug-pull" tool mutations.
   *References:* [Model Context Protocol Security Best Practices](https://modelcontextprotocol.io/specification/draft/basic/security_best_practices); [Snyk `agent-scan`](https://github.com/snyk/agent-scan).
10. **Never store hardcoded tokens, API keys, or `Authorization` headers in committed `.mcp.json`, `settings.json`, or `SKILL.md` files.**
    *Why:* Checked-in agent configs are plain source files shared across clones and CI logs; inject secrets via environment variables or OS keychains.
    *References:* [Gitleaks](https://github.com/gitleaks/gitleaks); [NIST SP 800-218 (SSDF)](https://csrc.nist.gov/pubs/sp/800/218/final).
11. **Scan agent Markdown, skills, and rules for hidden Unicode bidi/zero-width characters and HTML-comment prompt injections.**
    *Why:* Mitigates **Trojan Source (CVE-2021-42574)** and **OWASP LLM01 / ASI01 (Indirect Prompt Injection & Goal Hijack)** hidden from human code reviewers in GitHub diffs.
    *References:* [Boucher & Anderson, *Trojan Source* (CVE-2021-42574)](https://trojansource.codes); [OWASP LLM01:2025 Prompt Injection](https://genai.owasp.org/llmrisk/llm01-prompt-injection/).
12. **Isolate agent-writable memory outside auto-loaded `rules/` directories and require human approval for rule promotion.**
    *Why:* Prevents stored/second-order prompt injection where poisoned logs or unverified observations rewrite the agent's own governing rules.
    *References:* [OWASP Agentic Security Initiative](https://genai.owasp.org).

### C. Deterministic Hooks & Harness Reliability

13. **Intercept destructive Git and filesystem operations (`git reset --hard`, `git clean -f`, `git checkout .`, `git push --force`, `--no-verify`) in pre-execution hooks.**
    *Why:* Prevents irreversible loss of uncommitted developer work and stops frustrated agents from bypassing pre-commit hooks with `--no-verify`.
    *References:* [Claude Code Hooks Guide](https://code.claude.com/docs/en/hooks); [Pre-commit Framework](https://pre-commit.com).
14. **Validate hook mechanics in CI: executable bits (`+x`), valid interpreter paths, explicit `timeout` bounds, and correct blocking exit codes (`exit 2` + `stderr` in Claude Code).**
    *Why:* In Claude Code, `exit 1` is treated as a *non-blocking hook error* and allows the dangerous tool call to proceed anyway; missing `+x` or unbounded timeouts silently break or hang sessions.
    *References:* [Claude Code Hooks Exit Code Contract](https://code.claude.com/docs/en/hooks).
15. **Eliminate shell command injection (`eval`, unquoted jq/stdin interpolation) inside hook scripts.**
    *Why:* Hook scripts receive untrusted model-generated tool arguments (`file_path`, `command`); interpolating them directly into `sh -c` or `eval` allows trivial shell injection. Read structured JSON from `stdin` via `python3` or `jq`.
    *References:* [ShellCheck](https://github.com/koalaman/shellcheck); [OWASP LLM05:2025 Improper Output Handling](https://genai.owasp.org/llmrisk/llm052025-improper-output-handling/).
16. **Add bounded loop protection (`stop_hook_active` / `loop_count` / `continuationActive`) and `CI=true` to all `Stop` verification hooks.**
    *Why:* Prevents **OWASP LLM10 (Unbounded Consumption)** infinite retry loops and stops interactive test runners (`vitest`/`jest` watch mode) from hanging headless hooks.
    *References:* [Claude Code Stop Hook Loop Prevention](https://code.claude.com/docs/en/hooks); [Cursor Hooks Reference](https://docs.cursor.com/context/hooks).

### D. Engineering Discipline, Verification & Multi-Agent Isolation

17. **Document exact, fast, non-interactive build/lint/typecheck/single-test commands in `AGENTS.md`.**
    *Why:* Agents with a 2-second targeted test command self-correct reliably; agents forced to guess or run a 15-minute full suite skip testing or hallucinate results.
    *References:* [Anthropic — Claude Code Best Practices](https://www.anthropic.com/engineering/claude-code-best-practices); [AGENTS.md](https://agents.md).
18. **Use isolated, read-only subagents (ideally across a distinct model tier/family) for adversarial code review (`cross-reviewer`).**
    *Why:* An authoring session suffers from confirmation bias and polluted context; a stateless read-only reviewer inspecting only the git diff and requirement catches subtle regressions and weak tests.
    *References:* [Anthropic — Subagents & Context Isolation](https://code.claude.com/docs/en/sub-agents).
19. **Require empirical Proof of Work (executed commands, exit codes, red-to-green reproduction) before completion.**
    *Why:* Directly counters **OWASP LLM09 (Misinformation / Hallucinated Verification)** where agents claim `"all tests pass"` without running them.
    *References:* [Anthropic — Verification-Driven Agent Workflows](https://www.anthropic.com/engineering/claude-code-best-practices).
20. **Gate agent configuration quality in CI/CD (linting `.md` budgets, hook schemas, secret leaks, and SARIF reporting on every PR).**
    *Why:* Treats agent instructions, skills, hooks, and MCP manifests with the exact same engineering rigor, code review (`CODEOWNERS`), and CI regression gates as production application code.
    *References:* [SARIF v2.1.0 OASIS Standard](https://docs.oasis-open.org/sarif/sarif/v2.1.0/sarif-v2.1.0.html); [GitHub Code Scanning SARIF Integration](https://docs.github.com/en/code-security/code-scanning/integrating-with-code-scanning/sarif-support-for-code-scanning).
