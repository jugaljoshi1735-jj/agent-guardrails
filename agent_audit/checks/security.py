from __future__ import annotations

import json
import os
import re
from typing import NamedTuple

from agent_audit.autofix import INVISIBLE_UNICODE_RE
from agent_audit.discovery import RepoInventory, json_value_line
from agent_audit.models import Category, Finding, FindingGroup, FixAction, Severity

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

PERMISSION_RULE_RE = re.compile(r"^(Bash|Read|Edit|Write)\((.*)\)$", re.DOTALL)
RM_RECURSIVE_FORCE_RE = re.compile(r"\brm\s+(?:-[a-zA-Z]*(?:[rR][a-zA-Z]*f|f[a-zA-Z]*[rR])\b|-[rR]\s+-f\b|-f\s+-[rR]\b)")
INTERPRETER_ANY_CODE_RE = re.compile(r"^(?:\S*/)?(?:python[\d.]*|node|bash|sh|zsh|ruby|perl)(?:\s+-[ce]\b|\s*:?\*$)")
GIT_DISCARDING_SUBCOMMANDS = {"reset", "checkout", "clean", "rm", "restore", "push", "branch"}
PACKAGE_INSTALL_RE = re.compile(r"(?:^|/|\s)(pip3?|brew|npm)\s+install\b")
EXACT_INSTALL_EXAMPLE = {
    "pip": "Bash(pip install -r requirements.txt)",
    "pip3": "Bash(pip3 install -r requirements.txt)",
    "npm": "Bash(npm ci)",
    "brew": "Bash(brew install jq)",
}
HOME_ROOT_PATH_RE = re.compile(r"^(?://(?:Users|home)/[^/]+|~)(?:/\*\*)?/?$|^//\*\*$")
CREDENTIAL_PATH_RE = re.compile(r"(?:^|/)\.(?:ssh|aws|gnupg|kube)(?:/|\*|$)")
OUTSIDE_SENSITIVE_PATH_RE = re.compile(r"^//Volumes(?:/|$)|/Downloads(?:/|$)|/\.Trash(?:/|$)|/Library/LaunchAgents(?:/|$)")
SENSITIVE_EXTRA_DIR_RE = re.compile(
    r"(?:^|/)Library/Launch(?:Agents|Daemons)/?$|(?:^|/)\.(?:ssh|aws|gnupg|kube)/?$|^(?:/Users/[^/]+|/home/[^/]+|~)/?$"
)
MAX_ENTRY_IN_TITLE = 90


class PermissionRisk(NamedTuple):
    severity: Severity
    reason: str
    instead: str


NO_REPLACEMENT = "Nothing replaces it: Claude Code then asks before each one."


def classify_allow_entry(entry: str) -> PermissionRisk | None:
    """Risk of one `permissions.allow` rule, or None when it is safe to keep.

    A rule ending in `*)` is a prefix wildcard. An exact rule only re-runs that same command, so it
    is flagged only when that command itself destroys data or switches permission checks off.
    """
    norm = entry.strip().lower().replace(" ", "")
    if norm in WILDCARD_ALLOW_PATTERNS or norm.startswith("bash(*"):
        return PermissionRisk(Severity.HIGH, "pre-approves any command or edit", "Allow only the commands you need, such as `Bash(pytest *)`.")
    m = PERMISSION_RULE_RE.match(entry.strip())
    if not m:
        return None
    tool, inner = m.group(1), m.group(2).strip()
    wildcard = entry.strip().endswith("*)")

    if tool == "Bash":
        if re.match(r"sudo(?:\s|:|$)", inner):
            return PermissionRisk(Severity.HIGH, "runs commands as root without asking", "Nothing replaces it: run `sudo` commands yourself.")
        if RM_RECURSIVE_FORCE_RE.search(inner) or (wildcard and re.match(r"rm\b", inner)):
            return PermissionRisk(Severity.HIGH, "deletes files and folders without asking", "Nothing replaces it: Claude Code then asks before each delete.")
        if "--dangerously-skip-permissions" in inner or "--yolo" in inner:
            return PermissionRisk(Severity.HIGH, "runs an agent with its permission checks switched off", "Nothing replaces it: the agent then runs with its permission checks on.")
        if not wildcard:
            return None
        if INTERPRETER_ANY_CODE_RE.match(inner):
            return PermissionRisk(Severity.MEDIUM, "runs any code the agent writes, with no prompt", "Allow the scripts you run instead, such as `Bash(python3 scripts/check.py *)`.")
        if re.match(r"git(?=\s|:|$)", inner):
            sub = _git_subcommand(inner)
            if sub == "*" or sub in GIT_DISCARDING_SUBCOMMANDS:
                return PermissionRisk(Severity.MEDIUM, "can discard uncommitted work or rewrite shared history (`--hard`, `--force`, `-D`)", NO_REPLACEMENT)
            if sub == "commit":
                return PermissionRisk(Severity.LOW, "also allows `git commit --no-verify`, which skips the repo's hooks", "Keep it only if a hook blocks `--no-verify` (the agent-guardrails plugin has one).")
        installer = PACKAGE_INSTALL_RE.search(inner)
        if installer:
            return PermissionRisk(
                Severity.MEDIUM,
                "installs any package, unpinned, with no prompt",
                f"Allow the exact install you run, such as `{EXACT_INSTALL_EXAMPLE[installer.group(1)]}`.",
            )
        return None

    if HOME_ROOT_PATH_RE.match(inner) or CREDENTIAL_PATH_RE.search(inner):
        return PermissionRisk(
            Severity.HIGH,
            f"lets the agent {tool.lower()} your whole home folder or credential files (`~/.ssh`, `~/.aws`)",
            "Allow only the folder you need, such as `Read(~/code/other-repo/**)`.",
        )
    if OUTSIDE_SENSITIVE_PATH_RE.search(inner):
        return PermissionRisk(
            Severity.MEDIUM,
            f"lets the agent {tool.lower()} personal folders outside the repository",
            "Allow only the subfolder you need.",
        )
    return None


def _git_subcommand(command: str) -> str:
    """The git subcommand a rule allows, past global options such as `-C <dir>` and `--no-pager`; `*` if any."""
    tokens = command[3:].replace(":*", " *").split()
    i = 0
    while i < len(tokens) and tokens[i].startswith("-"):
        i += 2 if tokens[i] in ("-C", "-c") else 1
    if i >= len(tokens):
        return "*"
    return tokens[i].rstrip(":*") or "*"


SECRET_DENY_TARGET_RE = re.compile(r"(?:^|/)(?:\.env(?:$|\.|\*)|secrets(?:$|\.|\*))")
TEMPLATE_SUFFIXES = (".example", ".sample", ".template")


def _deny_protects_secrets(rule: str) -> bool:
    """True for a `Read(...)` deny rule whose target is `.env*` or `secrets*` (not a template such as `.env.example`)."""
    m = PERMISSION_RULE_RE.match(rule.strip())
    if not m or m.group(1) != "Read":
        return False
    target = m.group(2).strip()
    return bool(SECRET_DENY_TARGET_RE.search(target)) and not target.endswith(TEMPLATE_SUFFIXES)


def _scope_note(inv: RepoInventory, rel: str, plural: bool = False) -> str:
    applies = "these apply" if plural else "this applies"
    if inv.scope == "user":
        return f"`{rel}` holds your user-wide settings, so {applies} in every repository you open."
    if inv.is_local_only(rel):
        return (
            f"`{rel}` stays on this machine (usually written by Claude Code's \"Always allow\"), "
            f"so {applies} only on this machine."
        )
    return f"`{rel}` is committed, so {applies} to everyone who clones the repository."


PERMISSION_IMPACT = (
    "An agent that misreads a task, or follows instructions hidden in a file or web page, "
    "can use this rule without anyone being asked."
)


def _permission_group(inv: RepoInventory, rel: str, severity: Severity) -> FindingGroup:
    if severity == Severity.HIGH and inv.scope == "user":
        remediation = f"Remove them from `{rel}`. The last column says what to allow instead, if anything."
    elif severity == Severity.HIGH:
        remediation = (
            f"`agent-audit --fix --apply` removes them from `{rel}` after a backup. "
            "The last column says what to allow instead, if anything."
        )
    else:
        remediation = f"Remove the ones you no longer need from `{rel}`, or use the safer option in the table."
    return FindingGroup(
        title="risky rules in `permissions.allow`",
        why=f"Each rule lets the agent act without asking; the table says how. {_scope_note(inv, rel, plural=True)}",
        impact=PERMISSION_IMPACT.replace("this rule", "these rules"),
        remediation=remediation,
        columns=("Rule", "Risk", "Safer option"),
    )


def _short(entry: str) -> str:
    return entry if len(entry) <= MAX_ENTRY_IN_TITLE else entry[: MAX_ENTRY_IN_TITLE - 1] + "…"


GUARD_PLUGIN_PREFIX = "agent-guardrails@"


def _user_secret_guard(inv: RepoInventory, claude_guards: list[str]) -> list[Finding]:
    """SEC-014: no user-wide guard keeps Claude Code or Cursor out of `.env` in repositories that add none of their own.

    A settings file that does not parse is reported by CFG-001; whether it holds a guard is unknown, so it is not blamed here.
    """
    claude_known = True
    for srel in inv.settings_files:
        try:
            json.loads(inv.read_text(srel))
        except ValueError:
            claude_known = False
    cursor_guarded = False
    for hrel in inv.hook_configs:
        try:
            hooks = json.loads(inv.read_text(hrel)).get("hooks", {})
        except (ValueError, AttributeError):
            continue
        if isinstance(hooks, dict) and isinstance(hooks.get("beforeReadFile"), list) and hooks["beforeReadFile"]:
            cursor_guarded = True
    unprotected = [
        tool
        for tool, guarded in (("Claude Code", bool(claude_guards) or not claude_known), ("Cursor", cursor_guarded))
        if tool in inv.ecosystems and not guarded
    ]
    if not unprotected:
        return []
    settings = os.path.join(inv.repo_root, ".claude", "settings.json")
    return [
        Finding(
            rule_id="SEC-014",
            title=f"No user-wide secret-read guard for {' and '.join(unprotected)}",
            severity=Severity.MEDIUM,
            category=Category.SECURITY,
            file_path=settings if "Claude Code" in unprotected else os.path.join(inv.repo_root, ".cursor", "hooks.json"),
            line=None,
            why=(
                f"Nothing in your user settings stops {' or '.join(unprotected)} from reading `.env` and key files, "
                "so only repositories with their own `Read` deny rules or hooks are protected."
            ),
            impact="Local developer API keys, DB URLs, and tokens can be ingested into external model context windows (OWASP LLM02).",
            remediation=(
                "Run `bash ~/.agent-guardrails/scripts/install.sh`: its plugin hook blocks these reads in Claude Code, "
                "and its `beforeReadFile` hook in Cursor."
                + (f" For Claude Code you can instead add `Read(**/.env)` to `permissions.deny` in `{settings}`." if "Claude Code" in unprotected else "")
            ),
        )
    ]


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
                        remediation=f"Strip hidden Unicode characters from `{rel}`"
                        + (" (or run `agent-audit --fix --apply`)." if inv.scope == "repo" else "."),
                        fix=FixAction(
                            fix_id=f"strip-unicode:{rel}",
                            description="Remove invisible zero-width and bidirectional Unicode control characters",
                            kind="strip_invisible_unicode",
                            target_path=rel,
                        )
                        if inv.scope == "repo"
                        else None,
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
        parts = (os.path.relpath(rel, inv.repo_root) if os.path.isabs(rel) else rel).split("/")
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
    secret_deny_files: list[str] = []
    plugin_guard_files: list[str] = []
    for srel in inv.settings_files:
        txt = inv.read_text(srel)
        try:
            data = json.loads(txt)
        except Exception:
            continue
        if not isinstance(data, dict):
            continue
        plugins = data.get("enabledPlugins")
        if isinstance(plugins, dict) and any(k.startswith(GUARD_PLUGIN_PREFIX) and v is True for k, v in plugins.items()):
            plugin_guard_files.append(srel)

        for dangerous_key in ("dangerouslySkipPermissions", "allowDangerouslySkipPermissions", "trustAllWorkspaces"):
            if data.get(dangerous_key) is True:
                findings.append(
                    Finding(
                        rule_id="SEC-003",
                        title=f"Permission checks switched off: `{dangerous_key}: true`",
                        severity=Severity.CRITICAL,
                        category=Category.SECURITY,
                        file_path=srel,
                        line=json_value_line(txt, dangerous_key),
                        why=f"This setting disables interactive permission gates. {_scope_note(inv, srel)}",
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
                    title="Permission checks switched off: `defaultMode: bypassPermissions`",
                    severity=Severity.CRITICAL,
                    category=Category.SECURITY,
                    file_path=srel,
                    line=json_value_line(txt, "bypassPermissions"),
                    why=f"This setting makes the agent bypass permission checks by default. {_scope_note(inv, srel)}",
                    impact="Exposes developer SSH keys, cloud sessions, and local databases to unreviewed tool execution.",
                    remediation=f"Remove `bypassPermissions` from `{srel}`.",
                )
            )

        if perms_dict:
            allow_list = perms_dict.get("allow", [])
            if isinstance(allow_list, list):
                for entry in allow_list:
                    if not isinstance(entry, str):
                        continue
                    risk = classify_allow_entry(entry)
                    if risk is None:
                        continue
                    sev, reason, instead = risk
                    findings.append(
                        Finding(
                            rule_id="SEC-011",
                            title=f"Risky permission in `permissions.allow`: `{_short(entry)}`",
                            severity=sev,
                            category=Category.SECURITY,
                            file_path=srel,
                            line=json_value_line(txt, entry, after_key="allow"),
                            why=f"This rule {reason}. {_scope_note(inv, srel)}",
                            impact=PERMISSION_IMPACT,
                            remediation=(
                                f"Remove it from `{srel}` (`agent-audit --fix --apply` does this after a backup). {instead}"
                                if sev == Severity.HIGH and inv.scope == "repo"
                                else f"Remove it from `{srel}` if you no longer need it. {instead}"
                            ),
                            fix=FixAction(
                                fix_id=f"prune-permissions:{srel}",
                                description="Remove HIGH-risk rules from `permissions.allow` (a backup is kept)",
                                kind="prune_dangerous_permissions",
                                target_path=srel,
                                payload={"entries": [entry]},
                            )
                            if sev == Severity.HIGH and inv.scope == "repo"
                            else None,
                            group=_permission_group(inv, srel, sev),
                            row=(f"`{_short(entry)}`", reason, instead),
                        )
                    )
            extra_dirs = perms_dict.get("additionalDirectories", [])
            if isinstance(extra_dirs, list):
                for extra in extra_dirs:
                    if isinstance(extra, str) and SENSITIVE_EXTRA_DIR_RE.search(extra.rstrip("/") or "/"):
                        findings.append(
                            Finding(
                                rule_id="SEC-012",
                                title=f"`additionalDirectories` gives the agent `{extra}`",
                                severity=Severity.MEDIUM,
                                category=Category.SECURITY,
                                file_path=srel,
                                line=json_value_line(txt, extra, after_key="additionalDirectories"),
                                why=f"The folder holds credentials or programs that start at login. {_scope_note(inv, srel)}",
                                impact="The agent can read it and, with edit permission, plant a launch agent or change credentials.",
                                remediation=f"Remove `{extra}` from `additionalDirectories` in `{srel}` and add the one subfolder you need, if any.",
                            )
                        )
            deny_list = perms_dict.get("deny", [])
            if isinstance(deny_list, list):
                # Only a Read rule stops an agent reading the file; Edit/Bash deny rules leave it readable.
                if any(isinstance(rule, str) and _deny_protects_secrets(rule) for rule in deny_list):
                    secret_deny_files.append(srel)

    # 4. MCP server supply-chain & transport security
    for mrel in [*inv.mcp_configs, *inv.settings_files]:
        mrel_text = inv.read_text(mrel)
        try:
            data = json.loads(mrel_text)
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
                        line=json_value_line(mrel_text, sname),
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
                                line=json_value_line(mrel_text, sname),
                                why=f"MCP server `{sname}` executes `{os.path.basename(cmd)} {pkg}` without an immutable version pin.",
                                impact="Exposes developers to supply-chain package takeovers and silent MCP tool-definition rug pulls (OWASP LLM03).",
                                remediation=f"Pin `{pkg}` to an explicit verified version (e.g., `{pkg}@1.0.0`) in `{mrel}`.",
                            )
                        )

    # 5. Hook script unsafe execution (`curl | sh`, unguarded `eval` on stdin/tool args)
    secret_hook_files: list[str] = []
    for hrel in inv.hook_scripts:
        txt = inv.read_text(hrel)
        if "is_secret_path" in txt or ("secret" in txt.lower() and ".env" in txt):
            secret_hook_files.append(hrel)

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

    if inv.scope == "user":
        findings.extend(_user_secret_guard(inv, [*secret_deny_files, *plugin_guard_files]))
        return findings

    # 6. Secret file exposure check. Claude Code ignores `.claudeignore` (it honours only `Read` deny
    # rules and hooks); Cursor honours `.cursorignore`; other agents get the benefit of any ignore file.
    ignore_files_with_env: dict[str, list[str]] = {}
    for irel in inv.ignore_files:
        base = os.path.basename(irel)
        if base == ".gitignore":
            continue
        if ".env" in inv.read_text(irel):
            ignore_files_with_env.setdefault(base, []).append(irel)

    guards_for: dict[str, list[str]] = {
        "Claude Code": [*secret_deny_files, *secret_hook_files],
        "Cursor": [*ignore_files_with_env.get(".cursorignore", []), *secret_hook_files],
    }
    any_guard = [*secret_deny_files, *secret_hook_files, *(f for files in ignore_files_with_env.values() for f in files)]
    env_files_present = any(
        os.path.exists(os.path.join(inv.repo_root, cand))
        for cand in (".env", ".env.local", ".env.example", ".release.env")
    )
    unprotected = [tool for tool, guards in guards_for.items() if tool in inv.ecosystems and not guards]
    if not unprotected and not any_guard and (env_files_present or inv.ecosystems):
        unprotected = ["your coding agents"]

    if unprotected:
        claudeignore_note = (
            " A `.claudeignore` exists, but Claude Code ignores that file; only `Read` deny rules and hooks stop it."
            if "Claude Code" in unprotected and ".claudeignore" in ignore_files_with_env
            else ""
        )
        cursor_fix = "Cursor" in unprotected
        findings.append(
            Finding(
                rule_id="SEC-007",
                title=f"No working AI secret-read boundary for {' and '.join(unprotected)}",
                severity=Severity.MEDIUM,
                category=Category.SECURITY,
                file_path=".claude/settings.json" if "Claude Code" in unprotected else ".cursorignore",
                line=None,
                why=(
                    f"Nothing in the repository stops {' or '.join(unprotected)} from reading `.env` and key files.{claudeignore_note}"
                    " (A user-wide guard such as the agent-guardrails plugin may still protect this machine; "
                    "`agent-audit --user` checks for one.)"
                ),
                impact="Local developer API keys, DB URLs, and tokens can be ingested into external model context windows (OWASP LLM02).",
                remediation=(
                    "Run `bash ~/.agent-guardrails/scripts/install.sh --project .` (adds `Read(**/.env)` deny rules to `.claude/settings.json`), "
                    "or add those rules yourself"
                    + ("; for Cursor, `agent-audit --fix --apply` writes `.cursorignore`." if cursor_fix else ".")
                ),
                fix=FixAction(
                    fix_id="ensure-ignore:.cursorignore",
                    description="Create/update `.cursorignore` with standard `.env*`, `*.pem`, `*.key`, and `secrets.*` exclusions",
                    kind="ensure_ai_ignore",
                    target_path=".cursorignore",
                )
                if cursor_fix
                else None,
            )
        )
    else:
        working = [g for tool, guards in guards_for.items() if tool in inv.ecosystems for g in guards] or any_guard
        if working and all(inv.is_local_only(g) for g in working):
            first = sorted(set(working))[0]
            findings.append(
                Finding(
                    rule_id="SEC-013",
                    title="Secret-read protection exists only in files that are not committed",
                    severity=Severity.LOW,
                    category=Category.SECURITY,
                    file_path=first,
                    line=None,
                    why=f"Every rule that keeps agents away from `.env` is in a gitignored or `*.local.json` file (`{first}`).",
                    impact="Teammates and CI runners that clone the repository get no protection.",
                    remediation=(
                        f"Move the deny rules to `.claude/settings.json` and commit that file; `{first}` is for one person's settings."
                        if first.endswith(".local.json")
                        # git cannot re-include a file whose parent folder is excluded, so `!path` in .gitignore does not work here.
                        else f"Share it with `git add -f {first}` and commit: `-f` adds it although `.gitignore` excludes it, "
                        "and git then tracks it. Keep personal permissions in `.claude/settings.local.json`."
                    ),
                )
            )

    return findings
