from __future__ import annotations

from collections import Counter
from agent_audit.models import Category, Finding, Severity

SEVERITY_PENALTY = {
    Severity.CRITICAL: 35,
    Severity.HIGH: 18,
    Severity.MEDIUM: 8,
    Severity.LOW: 3,
}

CATEGORY_WEIGHTS = {
    Category.SECURITY: 0.35,
    Category.TOKEN_EFFICIENCY: 0.25,
    Category.HOOKS_CONFIG: 0.20,
    Category.ENGINEERING_DISCIPLINE: 0.20,
}


def compute_scores(findings: list[Finding]) -> tuple[dict[Category, int], int, str]:
    cat_penalties: dict[Category, float] = {cat: 0.0 for cat in Category}
    rule_counts: Counter[str] = Counter()

    # Sort highest severity first so primary findings apply full penalty and repeated identical rule_ids decay
    ordered = sorted(findings, key=lambda f: (-f.severity.rank, f.rule_id))
    for f in ordered:
        rule_counts[f.rule_id] += 1
        occurrence = rule_counts[f.rule_id]
        base = SEVERITY_PENALTY[f.severity]
        # Diminishing penalty for duplicate occurrences of the exact same rule_id (1x, 0.5x, 0.25x, cap at 3)
        if occurrence == 1:
            factor = 1.0
        elif occurrence == 2:
            factor = 0.5
        elif occurrence == 3:
            factor = 0.25
        else:
            factor = 0.0
        cat_penalties[f.category] += base * factor

    cat_scores: dict[Category, int] = {}
    for cat in Category:
        cat_scores[cat] = max(0, min(100, int(round(100.0 - cat_penalties[cat]))))

    weighted = sum(cat_scores[cat] * CATEGORY_WEIGHTS[cat] for cat in Category)
    overall = max(0, min(100, int(round(weighted))))

    crit_count = sum(1 for f in findings if f.severity == Severity.CRITICAL)
    high_count = sum(1 for f in findings if f.severity == Severity.HIGH)

    if crit_count >= 2 or overall < 50:
        grade = "F"
    elif crit_count == 1 or overall < 65:
        grade = "D" if overall >= 50 else "F"
    elif overall >= 90 and high_count == 0:
        grade = "A"
    elif overall >= 80:
        grade = "B"
    else:
        grade = "C"

    return cat_scores, overall, grade
