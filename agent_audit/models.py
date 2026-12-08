from __future__ import annotations

from dataclasses import dataclass, field
from enum import Enum
from typing import Any


class Severity(str, Enum):
    CRITICAL = "critical"
    HIGH = "high"
    MEDIUM = "medium"
    LOW = "low"

    @property
    def rank(self) -> int:
        return {
            Severity.CRITICAL: 4,
            Severity.HIGH: 3,
            Severity.MEDIUM: 2,
            Severity.LOW: 1,
        }[self]

    @property
    def label(self) -> str:
        return self.value.upper()

    @property
    def sarif_level(self) -> str:
        if self in (Severity.CRITICAL, Severity.HIGH):
            return "error"
        if self == Severity.MEDIUM:
            return "warning"
        return "note"


class Category(str, Enum):
    SECURITY = "security"
    TOKEN_EFFICIENCY = "token_efficiency"
    HOOKS_CONFIG = "hooks_config"
    ENGINEERING_DISCIPLINE = "engineering_discipline"

    @property
    def title(self) -> str:
        return {
            Category.SECURITY: "Security & Least Privilege",
            Category.TOKEN_EFFICIENCY: "Token Efficiency & Context Management",
            Category.HOOKS_CONFIG: "Hooks & Agent Configuration",
            Category.ENGINEERING_DISCIPLINE: "Engineering Best Practices & Discipline",
        }[self]


@dataclass
class FixAction:
    fix_id: str
    description: str
    kind: str  # "chmod_exec" | "strip_invisible_unicode" | "ensure_ai_ignore" | "prune_dangerous_permissions"
    target_path: str
    payload: dict[str, Any] = field(default_factory=dict)


@dataclass(frozen=True)
class FindingGroup:
    """Findings that share a group, a rule, a severity and a file render as one block with a table row each."""

    title: str
    why: str
    impact: str
    remediation: str
    columns: tuple[str, ...]


@dataclass
class Finding:
    rule_id: str
    title: str
    severity: Severity
    category: Category
    file_path: str
    line: int | None
    why: str
    impact: str
    remediation: str
    fix: FixAction | None = None
    group: FindingGroup | None = None
    row: tuple[str, ...] = ()

    def location(self) -> str:
        if self.line is not None and self.line > 0:
            return f"{self.file_path}:{self.line}"
        return self.file_path


@dataclass
class TokenBreakdown:
    always_on_files: list[tuple[str, int, int]] = field(default_factory=list)
    scoped_or_ondemand_files: list[tuple[str, int, int]] = field(default_factory=list)
    skill_catalog_tokens: int = 0
    mcp_server_count: int = 0
    mcp_estimated_tokens: int = 0
    total_always_on_tokens: int = 0


@dataclass
class AuditResult:
    repo_root: str
    ecosystems_detected: list[str]
    discovered_files_count: int
    token_breakdown: TokenBreakdown
    findings: list[Finding]
    category_scores: dict[Category, int]
    overall_score: int
    grade: str
    external_tools_run: list[str] = field(default_factory=list)
    external_tools_failed: list[tuple[str, str]] = field(default_factory=list)
    provider_notes: list[str] = field(default_factory=list)
    scope: str = "repo"  # "repo" | "user"
