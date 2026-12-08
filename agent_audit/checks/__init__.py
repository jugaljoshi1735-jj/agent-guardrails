from __future__ import annotations

from agent_audit.checks.engineering_discipline import check_engineering_discipline
from agent_audit.checks.hooks_config import check_hooks_and_config, check_json_syntax
from agent_audit.checks.security import check_security
from agent_audit.checks.token_efficiency import check_token_efficiency
from agent_audit.discovery import discover_repository, discover_user_scope
from agent_audit.integrations import ExternalResults, run_optional_external_scanners, run_user_scope_tools
from agent_audit.models import AuditResult, TokenBreakdown
from agent_audit.scoring import compute_scores


def run_audit(repo_root: str, enable_external_tools: bool = False) -> AuditResult:
    inv = discover_repository(repo_root)
    tok_findings, token_breakdown = check_token_efficiency(inv)
    sec_findings = check_security(inv)
    cfg_findings = check_hooks_and_config(inv)
    eng_findings = check_engineering_discipline(inv)

    findings = [*sec_findings, *tok_findings, *cfg_findings, *eng_findings]
    ext = run_optional_external_scanners(inv) if enable_external_tools else ExternalResults([], [], [], [])
    findings.extend(ext.findings)

    cat_scores, overall, grade = compute_scores(findings)
    return AuditResult(
        repo_root=inv.repo_root,
        ecosystems_detected=sorted(inv.ecosystems),
        discovered_files_count=len(inv.all_agent_files),
        token_breakdown=token_breakdown,
        findings=findings,
        category_scores=cat_scores,
        overall_score=overall,
        grade=grade,
        external_tools_run=ext.executed,
        external_tools_failed=ext.failed,
        provider_notes=ext.notes,
    )


def run_user_audit(home: str, enable_external_tools: bool = False) -> AuditResult:
    """Security checks on the user-wide agent files under `home`; read-only, and it never offers fixes."""
    inv = discover_user_scope(home)
    findings = [*check_security(inv), *check_json_syntax(inv)[0]]
    ext = run_user_scope_tools(inv) if enable_external_tools else ExternalResults([], [], [], [])
    findings.extend(ext.findings)
    cat_scores, overall, grade = compute_scores(findings)
    return AuditResult(
        repo_root=inv.repo_root,
        ecosystems_detected=sorted(inv.ecosystems),
        discovered_files_count=len({*inv.all_agent_files, *inv.mcp_configs}),
        token_breakdown=TokenBreakdown(),
        findings=findings,
        category_scores=cat_scores,
        overall_score=overall,
        grade=grade,
        external_tools_run=ext.executed,
        external_tools_failed=ext.failed,
        provider_notes=ext.notes,
        scope="user",
    )
