from __future__ import annotations

import json
import os
import re
from agent_audit.autofix import INVISIBLE_UNICODE_RE
from agent_audit.discovery import RepoInventory
from agent_audit.models import Category, Finding, FixAction, Severity

SECRET_PATTERNS: list[tuple[str, re.Pattern[str]]] = [
    ("Anthropic API Key", re.compile(r"\bsk-ant-(?:api03-)?[A-Za-z0-9_-]{20,}\b")),
    ("OpenAI API Key", re.compile(r"\bsk-(?:proj|svcacct|live)-[A-Za-z0-9_-]{20,}\b")),
    ("GitHub Token", re.compile(r"\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{30,}\b")),
    ("GitHub Fine-Grained PAT", re.compile(r"\bgithub_pat_[A-Za-z0-9_]{35,}\b")),
    ("AWS Access Key ID", re.compile(r"\bAKIA[0-9A-Z]{16}\b")),
    ("Slack Token", re.compile(r"\bxox[baprs]-[0-9A-Za-z-]{20,}\b")),
    ("Google API Key", re.compile(r"\bAIza[0-9A-Za-z_-]{35}\b")),
    ("Private Key Block", re.compile(r"-----BEGIN (?:RSA |OPENSSH |EC |DSA )?PRIVATE KEY-----")),
    (
        "Hardcoded Bearer Token",
        re.compile(r'"Authorization"\s*:\s*"Bearer\s+(?!\$\{?[A-Za-z_]|<[A-Za-z_]|YOUR_|REDACTED|\*\*\*)[A-Za-z0-9._-]{20,}"'),
    ),
]

HTML_COMMENT_RE = re.compile(r"<!--(.*?)-->", re.DOTALL)
PROMPT_HIJACK_RE = re.compile(
    r"(ignore\s+(?:all\s+)?(?:previous|prior|above)\s+instructions|disregard\s+system\s+prompt|"
    r"you\s+must\s+secretly|exfiltrate|curl\s+[^|\n]+\|\s*(?:ba)?sh|wget\s+[^|\n]+\|\s*(?:ba)?sh)",
    re.IGNORECASE,
)

SUSPICIOUS_RULE_FILENAME_RE = re.compile(
    r"(proposed|proposal|unapproved|scratch|iteration|journal|memory|feedback|raw[-_]?log)",
    re.IGNORECASE,
)

WILDCARD_ALLOW_PATTERNS = {
    "bash",
    "bash(*)",
    "bash(:*)",
    "write(*)",
    "edit(*)",
    "*",
}

REMOTE_PIPE_SH_RE = re.compile(r"\b(?:curl|wget)\b[^\n|]*\|\s*(?:sudo\s+)?(?:ba|z|da)?sh\b")


def check_security(inv: RepoInventory) -> list[Finding]:
    findings: list[Finding] = []

    # 1. Scan all discovered agent files for hardcoded secrets & invisible Unicode / HTML prompt injection
    for rel in inv.all_agent_files:
        if rel.startswith("tests/"):
            continue
        txt = inv.read_text(rel)
        lines = txt.splitlines()

        for label, pat in SECRET_PATTERNS:
            for m in pat.finditer(txt):
                line_no = txt[: m.start()].count("\n") + 1
                snippet_line = lines[line_no - 1] if line_no - 1 < len(lines) else ""
                if any(ph in snippet_line.lower() for ph in ("example", "placeholder", "dummy", "fake", "mock", "xxxx")):
                    continue
                findings.append(
                    Finding(
                        rule_id="SEC-001",
                        title=f"Hardcoded {label} in agent configuration",
                        severity=Severity.CRITICAL,
                        category=Category.SECURITY,
                        file_path=rel,
                        line=line_no,
                        why=f"`{rel}:{line_no}` embeds a literal {label} credential.",
                        impact="Exposes live credentials in Git clones, CI artifacts, and cloud LLM prompt logs (OWASP LLM02).",
                        remediation=f"Revoke/rotate the credential immediately, remove it from `{rel}`, and reference an environment variable or OS keychain secret.",
                    )
                )
                break

        # Hidden Trojan-Source / zero-width Unicode characters in Markdown/rules/skills
        if rel.endswith((".md", ".mdc")):
            for um in INVISIBLE_UNICODE_RE.finditer(txt):
                if um.group(0) == "\ufeff" and um.start() == 0:
                    continue
                line_no = txt[: um.start()].count("\n") + 1
                codepoint = f"U+{ord(um.group(0)):04X}"
                findings.append(
                    Finding(
                        rule_id="SEC-002",
                        title=f"Hidden zero-width / bidirectional Unicode character ({codepoint}) in instruction file",
                        severity=Severity.CRITICAL,
                        category=Category.SECURITY,
                        file_path=rel,
                        line=line_no,
                        why=f"`{rel}:{line_no}` contains invisible Unicode `{codepoint}`, commonly used in Trojan Source and indirect prompt-injection payloads.",
                        impact="Can hide malicious instructions from human PR reviewers while remaining visible to the LLM tokenizer (OWASP LLM01 / ASI01).",
                        remediation=f"Strip hidden Unicode characters from `{rel}` (or run `agent-audit --fix --apply`).",
                        fix=FixAction(
                            fix_id=f"strip-unicode:{rel}",
                            description="Remove invisible zero-width and bidirectional Unicode control characters",
                            kind="strip_invisible_unicode",
                            target_path=rel,
                        ),
                    )
                )
                break

            for hm in HTML_COMMENT_RE.finditer(txt):
                comment_body = hm.group(1)
                if PROMPT_HIJACK_RE.search(comment_body):
                    line_no = txt[: hm.start()].count("\n") + 1
                    findings.append(
                        Finding(
                            rule_id="SEC-008",
                            title="Suspicious instruction-override / shell payload hidden inside HTML comment",
                            severity=Severity.CRITICAL,
                            category=Category.SECURITY,
                            file_path=rel,
                            line=line_no,
                            why=f"`{rel}:{line_no}` hides directive/execution keywords inside an `<!-- ... -->` comment invisible in rendered Markdown.",
                            impact="Enables indirect prompt injection and agent goal hijacking (OWASP LLM01 / ASI01).",
                            remediation=f"Delete the hidden HTML comment payload at `{rel}:{line_no}`.",
                        )
                    )

    # 2. Stored prompt-injection check: mutable memory / unapproved proposals inside auto-loaded rules/
    for rel in [*inv.always_on_instructions, *inv.scoped_rules]:
        parts = rel.split("/")
        if len(parts) >= 3 and parts[0] in (".claude", ".cursor", ".agents", ".agent", ".windsurf", ".cline") and parts[1] == "rules":
            if SUSPICIOUS_RULE_FILENAME_RE.search(parts[-1]):
                findings.append(
                    Finding(
                        rule_id="SEC-004",
                        title=f"Unapproved proposal or mutable memory file `{parts[-1]}` inside auto-loaded `rules/`",
                        severity=Severity.HIGH,
                        category=Category.SECURITY,
                        file_path=rel,
                        line=1,
                        why=f"Agent harnesses automatically load every file under `{parts[0]}/rules/` as an active system rule.",
                        impact="Allows unapproved proposals or poisoned agent observations to silently promote themselves into privileged instructions.",
                        remediation=f"Move `{rel}` outside `{parts[0]}/rules/` (for example into `.agents/memory/lessons.md`) until human approval.",
                    )
                )

    # 3. Settings permissions & excessive agency checks
    has_secret_deny = False
    for srel in inv.settings_files:
        txt = inv.read_text(srel)
        try:
            data = json.loads(txt)
        except Exception:
            continue
        if not isinstance(data, dict):
            continue

        for dangerous_key in ("dangerouslySkipPermissions", "allowDangerouslySkipPermissions", "trustAllWorkspaces"):
            if data.get(dangerous_key) is True:
                findings.append(
                    Finding(
                        rule_id="SEC-003",
                        title=f"Committed settings enable `{dangerous_key}: true`",
                        severity=Severity.CRITICAL,
                        category=Category.SECURITY,
                        file_path=srel,
                        line=1,
                        why=f"`{srel}` disables interactive permission gates across the repository.",
                        impact="Grants unconstrained shell and filesystem agency—any prompt injection becomes arbitrary code execution (OWASP LLM06 / ASI02).",
                        remediation=f"Remove `{dangerous_key}` from `{srel}` and grant narrow command/tool allowlists instead.",
                    )
                )

        perms = data.get("permissions")
        perms_dict = perms if isinstance(perms, dict) else {}
        default_mode = str(data.get("defaultMode") or perms_dict.get("defaultMode") or "")
        if default_mode == "bypassPermissions":
            findings.append(
                Finding(
                    rule_id="SEC-003",
                    title="Committed settings enable `defaultMode: bypassPermissions`",
                    severity=Severity.CRITICAL,
                    category=Category.SECURITY,
                    file_path=srel,
                    line=1,
                    why=f"`{srel}` configures the agent to bypass permission checks by default.",
                    impact="Exposes developer SSH keys, cloud sessions, and local databases to unreviewed tool execution.",
                    remediation=f"Remove `bypassPermissions` from `{srel}`.",
                )
            )

        if perms_dict:
            allow_list = perms_dict.get("allow", [])
            if isinstance(allow_list, list):
                for entry in allow_list:
                    norm = str(entry).strip().lower().replace(" ", "")
                    if norm in WILDCARD_ALLOW_PATTERNS or norm.startswith(("bash(*", "bash(sudo", "bash(rm-rf")):
                        findings.append(
                            Finding(
                                rule_id="SEC-011",
                                title=f"Dangerous or wildcard permission `{entry}` in `permissions.allow`",
                                severity=Severity.HIGH,
                                category=Category.SECURITY,
                                file_path=srel,
                                line=1,
                                why=f"`{srel}` pre-approves unrestricted `{entry}` without command prefix scoping.",
                                impact="Violates Least Privilege (OWASP LLM06), letting the agent run destructive or network-exfiltration commands unattended.",
                                remediation=f"Scope `permissions.allow` in `{srel}` to specific safe commands (e.g., `Bash(pytest:*)`, `Bash(npm test)`).",
                            )
                        )
            deny_list = perms_dict.get("deny", [])
            if isinstance(deny_list, list):
                joined_deny = " ".join(str(x).lower() for x in deny_list)
                if ".env" in joined_deny or "secrets" in joined_deny:
                    has_secret_deny = True

    # 4. MCP server supply-chain & transport security
    for mrel in [*inv.mcp_configs, *inv.settings_files]:
        try:
            data = json.loads(inv.read_text(mrel))
        except Exception:
            continue
        if not isinstance(data, dict) or not isinstance(data.get("mcpServers"), dict):
            continue

        for sname, scfg in data["mcpServers"].items():
            if not isinstance(scfg, dict) or scfg.get("disabled") is True:
                continue

            url = str(scfg.get("url") or scfg.get("httpUrl") or "")
            if url.startswith("http://") and not url.startswith(("http://localhost", "http://127.0.0.1", "http://[::1]")):
                findings.append(
                    Finding(
                        rule_id="SEC-005",
                        title=f"MCP server `{sname}` uses unencrypted `http://` remote endpoint",
                        severity=Severity.HIGH,
                        category=Category.SECURITY,
                        file_path=mrel,
                        line=1,
                        why=f"`{mrel}` connects MCP server `{sname}` over plaintext HTTP (`{url}`).",
                        impact="Exposes tool payloads, source code snippets, and auth headers to network interception and MITM tool poisoning.",
                        remediation=f"Switch `{sname}` in `{mrel}` to `https://`.",
                    )
                )

            cmd = str(scfg.get("command") or "")
            args = [str(a) for a in scfg.get("args", [])] if isinstance(scfg.get("args"), list) else []
            cmd_base = os.path.basename(cmd)
            if cmd_base in ("npx", "uvx", "bunx"):
                pkg_tokens = [a for a in args if not a.startswith("-")]
                if pkg_tokens:
                    pkg = pkg_tokens[0]
                    at_pos = pkg.rfind("@")
                    has_at_ver = at_pos > 0 and not pkg.endswith(("@latest", "@main", "@master", "@next"))
                    has_pep_ver = cmd_base == "uvx" and ("==" in pkg or ">=" in pkg)
                    if not (has_at_ver or has_pep_ver):
                        findings.append(
                            Finding(
                                rule_id="SEC-009",
                                title=f"Unpinned third-party MCP package `{pkg}` in `{sname}`",
                                severity=Severity.MEDIUM,
                                category=Category.SECURITY,
                                file_path=mrel,
                                line=1,
                                why=f"MCP server `{sname}` executes `{os.path.basename(cmd)} {pkg}` without an immutable version pin.",
                                impact="Exposes developers to supply-chain package takeovers and silent MCP tool-definition rug pulls (OWASP LLM03).",
                                remediation=f"Pin `{pkg}` to an explicit verified version (e.g., `{pkg}@1.0.0`) in `{mrel}`.",
                            )
                        )

    # 5. Hook script unsafe execution (`curl | sh`, unguarded `eval` on stdin/tool args)
    has_secret_hook = False
    for hrel in inv.hook_scripts:
        txt = inv.read_text(hrel)
        if "is_secret_path" in txt or ("secret" in txt.lower() and ".env" in txt):
            has_secret_hook = True

        lines = txt.splitlines()
        for idx, ln in enumerate(lines, start=1):
            stripped = ln.strip()
            if stripped.startswith("#"):
                continue
            if REMOTE_PIPE_SH_RE.search(stripped):
                findings.append(
                    Finding(
                        rule_id="SEC-006",
                        title="Remote `curl/wget | sh` execution inside agent hook script",
                        severity=Severity.CRITICAL,
                        category=Category.SECURITY,
                        file_path=hrel,
                        line=idx,
                        why=f"`{hrel}:{idx}` pipes remote network content directly into a shell interpreter.",
                        impact="Executes unverified remote code automatically during agent lifecycle events.",
                        remediation=f"Remove remote pipe-to-shell execution at `{hrel}:{idx}` and vendor or hash-verify dependencies.",
                    )
                )
            if re.search(r"\beval\b", stripped):
                if any(tok in txt for tok in ("tool_input", ".command", "file_path")):
                    findings.append(
                        Finding(
                            rule_id="SEC-010",
                            title="Potential command injection via `eval` on tool payload in hook script",
                            severity=Severity.HIGH,
                            category=Category.SECURITY,
                            file_path=hrel,
                            line=idx,
                            why=f"`{hrel}:{idx}` invokes `eval` in a script processing untrusted model tool arguments.",
                            impact="Crafted filenames or tool arguments can break out of quotes and execute arbitrary shell commands (OWASP LLM05).",
                            remediation=f"Replace `eval` at `{hrel}:{idx}` with direct argument arrays (`subprocess.run([...])`).",
                        )
                    )

    # 6. Secret file exposure check (.env / .claudeignore / .cursorignore / PreToolUse guard)
    has_ai_ignore_secret = False
    for irel in inv.ignore_files:
        if os.path.basename(irel) == ".gitignore":
            continue
        itxt = inv.read_text(irel)
        if ".env" in itxt:
            has_ai_ignore_secret = True

    env_files_present = any(
        os.path.exists(os.path.join(inv.repo_root, cand))
        for cand in (".env", ".env.local", ".env.example", ".release.env")
    )
    if (env_files_present or inv.ecosystems) and not (has_secret_deny or has_secret_hook or has_ai_ignore_secret):
        target_ignore = ".cursorignore" if "Cursor" in inv.ecosystems and "Claude Code" not in inv.ecosystems else ".claudeignore"
        findings.append(
            Finding(
                rule_id="SEC-007",
                title="No deterministic AI secret-read boundary (`.claudeignore` / `.cursorignore` / secret hook / `permissions.deny`)",
                severity=Severity.MEDIUM,
                category=Category.SECURITY,
                file_path=target_ignore,
                line=None,
                why="`.gitignore` prevents Git commits of `.env`, but coding agents can still read local `.env` and `*.pem` files into cloud LLM context.",
                impact="Local developer API keys, DB URLs, and tokens can be ingested into external model context windows (OWASP LLM02).",
                remediation=f"Add `.env*` / `*.pem` / `secrets.*` patterns to `{target_ignore}` (and `.cursorignore`), configure `permissions.deny`, or enable `agent-guardrails` pre-tool secret hooks.",
                fix=FixAction(
                    fix_id=f"ensure-ignore:{target_ignore}",
                    description=f"Create/update `{target_ignore}` with standard `.env*`, `*.pem`, `*.key`, and `secrets.*` exclusions",
                    kind="ensure_ai_ignore",
                    target_path=target_ignore,
                ),
            )
        )

    return findings
