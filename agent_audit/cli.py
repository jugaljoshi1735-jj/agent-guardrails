from __future__ import annotations

import argparse
import os
import sys
from agent_audit import __version__
from agent_audit.autofix import apply_fixes, collect_unique_fixes, format_dry_run_plan
from agent_audit.checks import run_audit
from agent_audit.models import Severity
from agent_audit.report import external_scanner_summary, render_json, render_markdown, render_sarif


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="agent-audit",
        description="Audit a repository's LLM coding-agent instructions, hooks, MCP servers, security, and token efficiency.",
    )
    parser.add_argument(
        "repo",
        nargs="?",
        default=".",
        help="Path to target repository root (default: current directory)",
    )
    parser.add_argument(
        "--format",
        choices=("markdown", "json", "sarif"),
        default="markdown",
        help="Report output format (default: markdown)",
    )
    parser.add_argument(
        "--output",
        "-o",
        default="",
        help="Write formatted report to FILE instead of stdout",
    )
    parser.add_argument(
        "--fail-on",
        choices=("critical", "high", "medium", "low", "none"),
        default="none",
        help="Exit with code 1 if any finding is at or above this severity (for CI/CD gates)",
    )
    parser.add_argument(
        "--min-score",
        type=int,
        default=0,
        help="Exit with code 1 if overall weighted score is below MIN_SCORE (0-100)",
    )
    parser.add_argument(
        "--external-tools",
        action="store_true",
        help="Also run installed external OSS scanners (shellcheck, gitleaks) when available on PATH",
    )
    parser.add_argument(
        "--fix",
        action="store_true",
        help="Preview safe mechanical auto-fixes (read-only dry-run unless combined with --apply)",
    )
    parser.add_argument(
        "--apply",
        action="store_true",
        help="Execute safe mechanical auto-fixes previewed by --fix (never rewrites human prose)",
    )
    parser.add_argument(
        "--version",
        action="version",
        version=f"agent-audit {__version__}",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)

    if args.apply and not args.fix:
        sys.stderr.write("Error: --apply requires --fix (e.g., `agent-audit --fix` to preview, then `agent-audit --fix --apply`).\n")
        return 2

    repo_root = os.path.abspath(args.repo)
    if not os.path.isdir(repo_root):
        sys.stderr.write(f"Error: repository directory not found: {args.repo}\n")
        return 2

    result = run_audit(repo_root, enable_external_tools=args.external_tools)

    if args.fix:
        fixes = collect_unique_fixes(result)
        if not args.apply:
            sys.stderr.write(format_dry_run_plan(repo_root, fixes) + "\n\n")
        else:
            applied = apply_fixes(repo_root, fixes)
            if applied:
                sys.stderr.write("Applied safe mechanical fixes:\n")
                for summary, details in applied:
                    sys.stderr.write(f"  + {summary}\n")
                    for detail in details:
                        sys.stderr.write(f"      {detail}\n")
                sys.stderr.write("\n")
                result = run_audit(repo_root, enable_external_tools=args.external_tools)
            else:
                sys.stderr.write("No safe mechanical auto-fixes needed.\n\n")

    if args.format == "json":
        rendered = render_json(result)
    elif args.format == "sarif":
        rendered = render_sarif(result)
    else:
        rendered = render_markdown(result)

    if args.output:
        out_abs = os.path.abspath(args.output)
        os.makedirs(os.path.dirname(out_abs) or ".", exist_ok=True)
        with open(out_abs, "w", encoding="utf-8") as f:
            f.write(rendered)
        sys.stderr.write(
            f"agent-audit: wrote {args.format} report to {args.output} "
            f"(Score: {result.overall_score}/100 [{result.grade}], Findings: {len(result.findings)})\n"
        )
    else:
        sys.stdout.write(rendered)

    if result.external_tools_failed:
        sys.stderr.write(f"agent-audit: warning: external scanners: {external_scanner_summary(result)}\n")

    if args.min_score > 0 and result.overall_score < args.min_score:
        return 1

    # A gate that could not run every requested scanner must not report a clean pass.
    if (args.fail_on != "none" or args.min_score > 0) and result.external_tools_failed:
        return 1

    if args.fail_on != "none":
        threshold = Severity(args.fail_on).rank
        if any(f.severity.rank >= threshold for f in result.findings):
            return 1

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
