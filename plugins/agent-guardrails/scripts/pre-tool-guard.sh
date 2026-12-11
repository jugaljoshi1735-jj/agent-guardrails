#!/usr/bin/env bash
# Unified pre-action safety guard for Claude Code and Codex (PreToolUse) and Cursor
# (beforeShellExecution / beforeReadFile).
#
# Enforces two deterministic (<20ms) guards without colliding with existing user hooks:
#   1. Destructive Git & --no-verify guard (worktree-wiping git ops, force-push, hook bypasses, catastrophic rm)
#   2. Secret & .env read/edit guard (blocks reading/writing .env, private keys, and credentials while allowing
#      .env.example / .sample / .template / .schema templates)
exec python3 -c '
from __future__ import annotations
import fnmatch
import json
import os
import re
import shlex
import sys

SAFE_TEMPLATE_SUFFIXES = (
    ".example",
    ".sample",
    ".template",
    ".dist",
    ".schema",
    ".schema.json",
    ".md",
)
PRIVATE_KEY_EXTS = (".pem", ".key", ".p12", ".pfx", ".keystore", ".jks", ".kdbx")
SECRET_FILE_RE = re.compile(
    r"^\.?(secrets?|credentials?|vault|tokens?)\.(json|ya?ml|toml|ini|cfg|conf|env|properties|txt)$"
)
SSH_PRIV_RE = re.compile(r"^id_(rsa|ed25519|ecdsa|dsa)(\..+)?$")
REDIR_OPS = ("<", ">", ">>", "1>", "2>", "&>", "<>")
# Codex sends file edits as one apply_patch; these header lines name every file the patch writes.
PATCH_PATH_RE = re.compile(r"^\*\*\* (?:(?:Add|Update|Delete) File|Move to): (.+)$")

mode = None
args_cli = sys.argv[1:]
for idx, arg in enumerate(args_cli):
    if arg == "--mode" and idx + 1 < len(args_cli):
        mode = args_cli[idx + 1]

raw = sys.stdin.read().strip()
try:
    payload = json.loads(raw) if raw else {}
    if not isinstance(payload, dict):
        payload = {}
except Exception:
    payload = {}

if not mode:
    ev = str(payload.get("hook_event_name", ""))
    if ev in ("beforeShellExecution", "beforeReadFile") or (
        "tool_name" not in payload and ("workspace_roots" in payload or "file_path" in payload)
    ):
        mode = "cursor"
    else:
        mode = "claude"


def allow() -> None:
    if mode == "cursor":
        print(json.dumps({"permission": "allow"}))
    sys.exit(0)


def deny(reason: str) -> None:
    if mode == "cursor":
        msg = f"Blocked by agent-guardrails: {reason}"
        print(json.dumps({"permission": "deny", "userMessage": msg, "agentMessage": msg}))
        sys.exit(0)
    sys.stderr.write(f"Blocked by agent-guardrails: {reason}\n")
    sys.exit(2)


def is_secret_path(path_str: str) -> bool:
    if not path_str:
        return False
    cleaned = path_str.strip().strip("\"\x27")
    if not cleaned or cleaned.startswith("-"):
        return False
    norm = cleaned.replace("\\", "/")
    expanded = os.path.expanduser(norm)
    base = os.path.basename(expanded.rstrip("/"))
    b = base.lower()
    if not b:
        return False
    if b.endswith(SAFE_TEMPLATE_SUFFIXES):
        return False

    parts = [p.lower() for p in expanded.split("/") if p]
    if ".ssh" in parts and not b.endswith(".pub") and b not in ("known_hosts", "config"):
        return True
    if ".gnupg" in parts:
        return True
    if len(parts) >= 2:
        tail2 = "/".join(parts[-2:])
        if tail2 in (".aws/credentials", ".aws/config", ".kube/config", ".docker/config.json", "gh/hosts.yml"):
            return True

    if b == ".env" or b.startswith(".env.") or (b.endswith(".env") and " " not in b):
        return True
    if b.endswith(PRIVATE_KEY_EXTS):
        return True
    if SSH_PRIV_RE.match(b) and not b.endswith(".pub"):
        return True
    if b in (".npmrc", ".pypirc", ".netrc", ".pgpass"):
        return True
    if SECRET_FILE_RE.match(b):
        return True
    return False


def expand_braces(pattern: str) -> list[str]:
    m = re.search(r"\{([^{}]*)\}", pattern)
    if not m:
        return [pattern]
    out: list[str] = []
    for alt in m.group(1).split(","):
        out.extend(expand_braces(pattern[: m.start()] + alt + pattern[m.end():]))
    return out


SECRET_NAME_SAMPLES = (".env", ".env.local", ".env.production", ".pem", ".key", "id_rsa", "id_ed25519", ".npmrc", ".netrc")
CREDENTIAL_DIRS = (".ssh", ".aws", ".gnupg", ".kube")


def glob_names_secret(pattern: str) -> bool:
    # A glob selects secrets if a file name it can match is one: try it with each * removed and filled in,
    # and match ?/[...] patterns against typical secret names.
    for alt in expand_braces(pattern.strip()):
        segments = [seg for seg in alt.strip("/").split("/") if seg]
        # A credential folder anywhere in the glob selects its files (`**/.ssh/**`, `.aws/credentials`).
        if any(seg.lower() in CREDENTIAL_DIRS for seg in segments) or is_secret_path(alt.replace("*", "x")):
            return True
        name = segments[-1] if segments else ""
        if not name or name in ("*", "**"):
            continue
        if any(is_secret_path(c) for c in {name, name.replace("*", ""), name.replace("*", "x")} if c):
            return True
        if ("?" in name or "[" in name) and any(
            fnmatch.fnmatchcase(s, pat) for s in SECRET_NAME_SAMPLES for pat in (name, name.replace("*", ""))
        ):
            return True
    return False


def is_credential_dir(path_str: str) -> bool:
    cleaned = os.path.expanduser(path_str.strip().strip("\"\x27")).replace("\\", "/").rstrip("/")
    return os.path.basename(cleaned).lower() in CREDENTIAL_DIRS


def extract_subshells(cmd: str) -> list[str]:
    found: list[str] = []
    in_single = False
    in_double = False
    i = 0
    n = len(cmd)
    while i < n:
        ch = cmd[i]
        if in_single:
            if ch == "\x27":
                in_single = False
            i += 1
            continue
        if ch == "\\":
            i += 2
            continue
        if ch == "\x27" and not in_double:
            in_single = True
            i += 1
            continue
        if ch == "\"":
            in_double = not in_double
            i += 1
            continue
        if ch == "`":
            j = i + 1
            while j < n:
                if cmd[j] == "\\":
                    j += 2
                    continue
                if cmd[j] == "`":
                    found.append(cmd[i + 1 : j])
                    i = j
                    break
                j += 1
            i += 1
            continue
        if ch == "$" and i + 1 < n and cmd[i + 1] == "(":
            depth = 1
            j = i + 2
            sub_single = False
            while j < n and depth > 0:
                c2 = cmd[j]
                if sub_single:
                    if c2 == "\x27":
                        sub_single = False
                elif c2 == "\\":
                    j += 1
                elif c2 == "\x27":
                    sub_single = True
                elif c2 == "(":
                    depth += 1
                elif c2 == ")":
                    depth -= 1
                j += 1
            if depth == 0:
                found.append(cmd[i + 2 : j - 1])
                i = j
                continue
        i += 1
    return found


def tokenize_segments(cmd: str) -> list[list[str]]:
    try:
        lex = shlex.shlex(cmd, posix=True, punctuation_chars=";&|<>()")
        lex.whitespace_split = True
        tokens = list(lex)
    except ValueError:
        tokens = [t for part in re.split(r"([;&|<>()])", cmd) for t in part.split() if t]

    segments: list[list[str]] = []
    cur: list[str] = []
    for tok in tokens:
        if tok in (";", "&&", "||", "|", "&", "(", ")"):
            if cur:
                segments.append(cur)
                cur = []
        else:
            cur.append(tok)
    if cur:
        segments.append(cur)
    return segments


def strip_redirections(seg: list[str]) -> tuple[list[str], list[str]]:
    clean: list[str] = []
    redir_targets: list[str] = []
    skip = False
    for idx, tok in enumerate(seg):
        if skip:
            skip = False
            continue
        if tok in REDIR_OPS:
            if idx + 1 < len(seg):
                redir_targets.append(seg[idx + 1])
                skip = True
            continue
        clean.append(tok)
    return clean, redir_targets


def unwrap_command(tokens: list[str]) -> tuple[str, list[str]]:
    i = 0
    n = len(tokens)
    shell_kw = {"if", "then", "elif", "else", "while", "until", "do", "{", "}", "!", "time"}
    while i < n:
        tok = tokens[i]
        if tok in shell_kw or re.match(r"^[A-Za-z_][A-Za-z0-9_]*=.*", tok):
            i += 1
            continue
        base = os.path.basename(tok)
        if base in ("builtin", "nohup"):
            i += 1
            continue
        if base == "command":
            i += 1
            while i < n and tokens[i].startswith("-"):
                if tokens[i] == "--":
                    i += 1
                    break
                i += 1
            continue
        if base == "env":
            env_idx = i
            i += 1
            while i < n:
                t = tokens[i]
                if t == "--":
                    i += 1
                    break
                if t in ("-u", "-C", "-S", "--unset", "--chdir", "--split-string"):
                    i += 2
                    continue
                if t.startswith("-") or re.match(r"^[A-Za-z_][A-Za-z0-9_]*=.*", t):
                    i += 1
                    continue
                break
            if i >= n:
                return "env", tokens[env_idx + 1 :]
            continue
        return base, tokens[i + 1 :]
    return "", []


def split_git_subcmd(args: list[str]) -> tuple[str, list[str]]:
    i = 0
    n = len(args)
    while i < n:
        t = args[i]
        if t in ("-C", "-c", "--git-dir", "--work-tree", "--namespace"):
            i += 2
            continue
        if t.startswith(("--git-dir=", "--work-tree=", "--namespace=", "-C", "-c")) and len(t) > 2:
            i += 1
            continue
        if t in ("--no-pager", "-p", "--paginate", "--bare"):
            i += 1
            continue
        if t.startswith("-"):
            i += 1
            continue
        break
    if i >= n:
        return "", []
    return args[i], args[i + 1 :]


def commit_has_short_no_verify(opts: list[str]) -> bool:
    # Value-taking short options in `git commit`: `-u` takes an optional *attached* value only.
    next_value_taking = {"m", "F", "c", "C", "t"}
    skip_next = False
    for o in opts:
        if skip_next:
            skip_next = False
            continue
        if o in ("--message", "--file", "--reuse-message", "--reedit-message", "--author", "--date", "--template", "--cleanup"):
            skip_next = True
            continue
        if not o.startswith("-") or o.startswith("--") or o == "-":
            continue
        chars = o[1:]
        for pos, ch in enumerate(chars):
            if ch == "n":
                return True
            if ch == "u":
                break
            if ch in next_value_taking:
                if pos == len(chars) - 1:
                    skip_next = True
                break
    return False


def strip_non_path_args(exe: str, args: list[str]) -> list[str]:
    if exe == "git":
        subcmd, subargs = split_git_subcmd(args)
        if subcmd in ("commit", "tag", "merge", "notes"):
            out: list[str] = []
            skip = False
            for a in subargs:
                if skip:
                    skip = False
                    continue
                if a in ("--message", "--author", "--date"):
                    skip = True
                    continue
                if a.startswith("--message="):
                    continue
                if a.startswith("-") and not a.startswith("--") and "m" in a[1:]:
                    m_pos = a[1:].find("m")
                    if m_pos == len(a[1:]) - 1:
                        skip = True
                    continue
                out.append(a)
            return out
        return subargs

    if exe in ("grep", "egrep", "fgrep", "rg", "ag"):
        has_explicit_pattern = False
        file_candidates: list[str] = []
        positionals: list[str] = []
        skip_mode = ""
        after_dd = False
        for a in args:
            if after_dd:
                positionals.append(a)
                continue
            if skip_mode:
                if skip_mode == "file":
                    file_candidates.append(a)
                skip_mode = ""
                continue
            if a == "--":
                after_dd = True
                continue
            if a in ("-e", "--regexp"):
                has_explicit_pattern = True
                skip_mode = "pattern"
                continue
            if a.startswith("--regexp="):
                has_explicit_pattern = True
                continue
            if a in ("-f", "--file"):
                has_explicit_pattern = True
                skip_mode = "file"
                continue
            if a.startswith("--file="):
                has_explicit_pattern = True
                file_candidates.append(a.split("=", 1)[1])
                continue
            if a in ("-m", "--max-count", "-A", "-B", "-C", "--context", "-g", "--glob", "-t", "--type"):
                skip_mode = "other"
                continue
            if a.startswith("-") and not a.startswith("--"):
                chars = a[1:]
                for pos, ch in enumerate(chars):
                    if ch == "e":
                        has_explicit_pattern = True
                        if pos == len(chars) - 1:
                            skip_mode = "pattern"
                        break
                    if ch == "f":
                        has_explicit_pattern = True
                        if pos == len(chars) - 1:
                            skip_mode = "file"
                        else:
                            file_candidates.append(chars[pos + 1 :])
                        break
                continue
            if a.startswith("--"):
                continue
            positionals.append(a)

        path_positionals = positionals if has_explicit_pattern else positionals[1:]
        return [*file_candidates, *path_positionals]

    return args


def check_git(args: list[str]) -> str | None:
    subcmd, subargs = split_git_subcmd(args)
    if not subcmd:
        return None

    if "--" in subargs:
        dd = subargs.index("--")
        opts = subargs[:dd]
        post_dd = subargs[dd + 1 :]
    else:
        opts = subargs
        post_dd = []

    if "--no-verify" in opts:
        return f"git {subcmd} --no-verify bypasses repository safety hooks; fix the failing hook check instead."

    if subcmd == "commit":
        if commit_has_short_no_verify(opts):
            return "git commit -n (--no-verify) bypasses pre-commit hooks; fix the underlying check instead."

    elif subcmd == "reset":
        if "--hard" in opts or "--merge" in opts:
            return "git reset --hard / --merge destroys uncommitted working-tree changes."

    elif subcmd == "clean":
        if "-n" not in opts and "--dry-run" not in opts:
            if "--force" in opts or any(
                o.startswith("-") and not o.startswith("--") and "f" in o[1:] for o in opts
            ):
                return "git clean -f permanently deletes untracked files."

    elif subcmd == "checkout":
        if "." in subargs or ":/" in subargs:
            return "git checkout . discards all uncommitted edits in the working tree."

    elif subcmd == "switch":
        if "--discard-changes" in opts or "--force" in opts or any(
            o.startswith("-") and not o.startswith("--") and "f" in o[1:] for o in opts
        ):
            return "git switch --discard-changes / --force discards uncommitted local changes."

    elif subcmd == "restore":
        staged_only = ("--staged" in opts or "-S" in opts) and not ("--worktree" in opts or "-W" in opts)
        if not staged_only and any(t in (".", ":/", "*") for t in subargs):
            return "git restore . discards all uncommitted working-tree edits."

    elif subcmd == "branch":
        has_del = "--delete" in opts or any(
            o.startswith("-") and not o.startswith("--") and "d" in o[1:] for o in opts
        )
        has_force = "--force" in opts or any(
            o.startswith("-") and not o.startswith("--") and "f" in o[1:] for o in opts
        )
        has_big_d = any(o.startswith("-") and not o.startswith("--") and "D" in o[1:] for o in opts)
        if has_big_d or (has_del and has_force):
            return "git branch -D force-deletes unmerged commits; use git branch -d or confirm with the user."

    elif subcmd == "stash":
        if subargs and subargs[0] in ("drop", "clear"):
            return f"git stash {subargs[0]} permanently destroys stashed changes."

    elif subcmd == "push":
        skip_next = False
        for o in opts:
            if skip_next:
                skip_next = False
                continue
            if o in ("-o", "--push-option", "--repo", "--receive-pack"):
                skip_next = True
                continue
            if o in ("--force", "--force-with-lease", "--force-if-includes") or o.startswith(
                "--force-with-lease="
            ):
                return "Force-pushing (git push --force) rewrites remote history and is blocked."
            if o.startswith("-") and not o.startswith("--") and "f" in o[1:]:
                return "Force-pushing (git push -f) rewrites remote history and is blocked."
            if not o.startswith("-") and o.startswith("+"):
                return f"Force-push refspec ({o}) rewrites remote history and is blocked."
        for p in post_dd:
            if p.startswith("+"):
                return f"Force-push refspec ({p}) rewrites remote history and is blocked."

    return None


def check_rm(args: list[str]) -> str | None:
    recursive = False
    targets: list[str] = []
    after_dd = False
    for a in args:
        if after_dd:
            targets.append(a)
            continue
        if a == "--":
            after_dd = True
            continue
        if a == "--recursive":
            recursive = True
        elif a.startswith("-") and not a.startswith("--"):
            if "r" in a[1:] or "R" in a[1:]:
                recursive = True
        elif not a.startswith("-"):
            targets.append(a)

    if not recursive:
        return None

    home_dir = os.path.expanduser("~").rstrip("/")
    dangerous_targets = {"/", "/*", "~", "$HOME", "${HOME}", home_dir, ".", "..", "*", ".git"}
    for t in targets:
        cleaned = t.strip()
        norm = cleaned.rstrip("/") if cleaned != "/" else "/"
        if cleaned in dangerous_targets or norm in dangerous_targets:
            return f"Catastrophic recursive rm target ({t}) is blocked."
    return None


def find_shell_c_arg(args: list[str]) -> str | None:
    for idx, a in enumerate(args):
        if a == "--":
            break
        if a.startswith("-") and not a.startswith("--") and "c" in a[1:]:
            target_idx = idx + 1
            if target_idx < len(args) and args[target_idx] == "--":
                target_idx += 1
            if target_idx < len(args):
                return args[target_idx]
    return None


def check_shell_command(cmd: str, depth: int = 0) -> str | None:
    if not cmd or depth > 4:
        return None

    for sub in extract_subshells(cmd):
        err = check_shell_command(sub, depth + 1)
        if err:
            return err

    git_guard_on = os.environ.get("AG_DISABLE_GIT_GUARD") != "1"
    secret_guard_on = os.environ.get("AG_DISABLE_SECRET_GUARD") != "1"

    segments = tokenize_segments(cmd)
    has_xargs = any(os.path.basename(t) == "xargs" for s in segments for t in s)

    for seg in segments:
        clean_seg, redir_targets = strip_redirections(seg)
        if secret_guard_on:
            for rt in redir_targets:
                if is_secret_path(rt):
                    return f"Shell redirection targeting protected secret/credential file ({rt}) is blocked."

        exe, clean_args = unwrap_command(clean_seg)
        if not exe:
            continue

        # Recurse into `bash -c "..."`, `bash -lc "..."`, `bash -c -- "..."`
        if exe in ("bash", "sh", "zsh", "dash"):
            c_cmd = find_shell_c_arg(clean_args)
            if c_cmd is not None:
                nested = check_shell_command(c_cmd, depth + 1)
                if nested:
                    return nested
                continue

        if git_guard_on:
            if exe == "git":
                err = check_git(clean_args)
                if err:
                    return err
            elif exe == "rm":
                err = check_rm(clean_args)
                if err:
                    return err

        if secret_guard_on:
            if exe == "env":
                return "Dumping all environment variables via bare env is blocked to prevent secret leakage."
            if exe == "printenv" and not clean_args:
                return "Dumping all environment variables via printenv is blocked to prevent secret leakage."
            if exe in ("export", "declare") and "-p" in clean_args:
                return "Dumping all exported variables is blocked to prevent secret leakage."

            if exe in ("ls", "stat", "file", "test", "[", "[["):
                continue
            if exe in ("echo", "printf") and not has_xargs:
                continue
            if exe == "git":
                subcmd, _ = split_git_subcmd(clean_args)
                if subcmd in ("status", "check-ignore"):
                    continue

            for a in strip_non_path_args(exe, clean_args):
                if "=" in a and (a.startswith("--") or a.startswith(("if=", "of="))):
                    candidate = a.split("=", 1)[1]
                else:
                    candidate = a
                if is_secret_path(candidate):
                    return f"Accessing or modifying protected secret/credential file ({candidate}) is blocked. Use .env.example or ask the user."

    return None


secret_guard_on = os.environ.get("AG_DISABLE_SECRET_GUARD") != "1"

if mode == "cursor":
    ev = str(payload.get("hook_event_name", ""))
    if ev == "beforeReadFile" or ("file_path" in payload and "command" not in payload):
        if secret_guard_on:
            fp = str(payload.get("file_path") or payload.get("path") or "")
            if is_secret_path(fp):
                deny(f"Reading protected secret/credential file ({fp}) is prohibited. Read .env.example instead.")
        allow()

    cmd = str(payload.get("command") or "")
    err = check_shell_command(cmd)
    if err:
        deny(err)
    allow()

else:
    tool_name = str(payload.get("tool_name") or "")
    tool_input = payload.get("tool_input")
    if not isinstance(tool_input, dict):
        tool_input = {}

    if tool_name in ("Read", "Edit", "MultiEdit", "Write", "NotebookEdit"):
        if secret_guard_on:
            fp = str(
                tool_input.get("file_path")
                or tool_input.get("path")
                or tool_input.get("notebook_path")
                or ""
            )
            if is_secret_path(fp):
                action_word = "Reading" if tool_name == "Read" else "Modifying"
                deny(f"{action_word} protected secret/credential file ({fp}) is prohibited. Use .env.example instead.")
        allow()

    if tool_name == "Grep":
        # Grep prints matching lines, so aiming it at a secret file reads that file.
        if secret_guard_on:
            gpath = str(tool_input.get("path") or "")
            gglob = str(tool_input.get("glob") or "")
            if is_secret_path(gpath) or is_credential_dir(gpath) or (gglob and glob_names_secret(gglob)):
                deny(f"Searching protected secret/credential files ({gpath or gglob}) is prohibited. Use .env.example instead.")
        allow()

    if tool_name == "apply_patch":
        if secret_guard_on:
            patch = tool_input.get("command") or tool_input.get("input") or ""
            if isinstance(patch, list):
                patch = "\n".join(str(p) for p in patch)
            for line in str(patch).splitlines():
                m = PATCH_PATH_RE.match(line.strip())
                if m and is_secret_path(m.group(1).strip()):
                    deny(f"Modifying protected secret/credential file ({m.group(1).strip()}) is prohibited. Use .env.example instead.")
        allow()

    if tool_name == "Bash":
        cmd = tool_input.get("command") or ""
        cmd = shlex.join(str(c) for c in cmd) if isinstance(cmd, list) else str(cmd)
        err = check_shell_command(cmd)
        if err:
            deny(err)
        allow()

    allow()
' "$@"
