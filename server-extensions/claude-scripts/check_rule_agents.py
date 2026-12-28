#!/usr/bin/env python3
"""Refuse a new rule that does not say how it holds for every agent (WP-592 F13).

One file, kept byte for byte the same in two repositories:
  PACK-agent-rules  .github/scripts/check_rule_agents.py  - runs on every pull request
  iwe-local-config  .claude/scripts/check_rule_agents.py  - imported by generate-rules-registry.py

A rule file states a status per agent in its `agents` block:
  enforced      a check wired for this agent runs on the rule's situation; `via` names it
  partial       a wired check covers only a part of the rule; `via` names it
  not_enforced  nothing wired for this agent checks it; `reason` says why
  not_needed    deliberate exception; `reason` says why
An old rule may leave an agent out (its status is unknown); a new one may not. New = its file name
was not in the pack on 2026-12-13, or `created` is 2026-12-14 or later. So another rule under an old
number is new, and so is a renamed old one. Not seen: other text put into a file that keeps its name.

The type and the priority of every rule are checked too: the generator drops a rule where they
disagree, so it would never reach an agent.

Usage: check_rule_agents.py [RULES_DIR]   exit 0 - fine, 1 - errors
"""
import collections
import datetime
import re
import sys
from pathlib import Path

import yaml

AGENT_NAMES = ("claude", "codex", "kimi")
REQUIRED_TEXT = {"enforced": "via", "partial": "via", "not_enforced": "reason", "not_needed": "reason"}
TEXT_FIELDS = ("via", "note", "reason")
PRIORITY_OF_TYPE = {"structural": (1, 5), "behavioural": (6, 10), "procedural": (11, 15)}
REQUIRED_FROM = datetime.date(2026, 12, 14)
# The 169 rules of 2026-12-13, by file name. The list is closed: never add a name to it.
OLD_RULES = frozenset("""
AR.001-wp-gate
AR.002-autonomy
AR.003-arch-gate
AR.004-push
AR.005-close
AR.006-pull-on-touch
AR.007-checklist-verification
AR.008-sc-gate
AR.009-routing-gate
AR.010-repo-touch-gate
AR.011-security-gate
AR.012-priority-gate
AR.013-integration-gate
AR.014-legacy-port-gate
AR.101-snapshot-before-action
AR.102-incident-all-backends
AR.103-memory-drift
AR.104-systemic-fix-review
AR.105-entry-point-config
AR.106-rebrand-end-to-end
AR.107-auto-verify-code
AR.108-script-errors-surface
AR.109-domain-question-pack
AR.110-instruction-deviation-warn
AR.111-secret-in-chat
AR.112-bypassrls-explicit-where
AR.113-pii-consent-two-tier
AR.114-pack-name-qualifier-broad-domain
AR.115-substitution-ritual-superset
AR.200-formal-vs-content
AR.201-owner-integrity
AR.202-log-incident-state
AR.203-release-verification-trigger
AR.204-pseudocode-marker-convention
AR.205-rotation-verify-pass
AR.206-pack-sot-hierarchy
AR.207-three-cases-systemic-detector
AR.208-wp-duplicate-precheck
AR.209-audit-induced-reopen
AR.211-numbered-id-pre-write-check
AR.212-fmt-defaults-flat-name
AR.213-ml-signal-cannot-affect-stage
AR.214-honcho-attestator-exclusion
AR.215-canonical-remote-org-repo
AR.216-pre-commit-staged-only
AR.217-case-vs-concept-pack-ontology
AR.218-llm-proxy-mandatory-ingress
AR.219-fmt-promotion-no-author-literal
AR.220-pre-check-entry-point-coverage
AR.221-pack-first-method-default
AR.222-same-session-extracted-captures-defer
AR.224-convention-discovery-grep-before-implementation
AR.225-archgate-triggers-db-contract-invariant-change
AR.226-role-id-collision-prevention-grep-before-assign
AR.227-l3-extension-superseded-by-marker
AR.228-backlog-sla-extraction-reports
AR.229-integration-gate-promise-expansion
AR.230-ui-path-first-on-pilot-howto
AR.231-peer-session-close-style-self-check
AR.232-ke-queue-pending-review-priority
AR.233-id-rename-full-references-update
AR.234-schema-registration-gate
AR.235-commit-index-sanitize-shared-repo
AR.236-method-doc-without-code-3x-estimate
AR.237-mixed-acceptance-criteria-wp
AR.238-umbrella-cannot-hold-child-acceptance
AR.239-multilingual-section-validator
AR.240-partial-fix-cold-review-explicit-list
AR.241-blocking-rule-must-be-visible-at-action-time
AR.242-id-collision-tiebreak-pending-reports
AR.243-table-row-uniformity-rule
AR.244-lazy-file-move-safety-check
AR.245-wp-scope-extension-new-wp
AR.246-ci-guard-grandfather-logic
AR.247-trust-root-outside-changed-pr
AR.248-role-passport-after-code
AR.249-traceability-field-single-nature
AR.250-multi-runtime-env-agnostic-design
AR.251-peer-semantic-check-rule-compression
AR.252-authored-file-deferred-exit-in-template-sync
AR.253-format-rule-with-migration-script
AR.254-speculative-analysis-without-binding-question
AR.255-formatting-rule-explicit-scope
AR.256-pilot-facing-full-style-contract
AR.257-dead-code-verdict-requires-source-semantics
AR.258-review-checks-why-not-only-what
AR.259-ke-batch-oldest-batch-first
AR.260-manifest-default-include-policy
AR.261-static-dependency-analysis-blind-spots
AR.262-acceptance-criteria-split-by-value-type
AR.263-diagnostic-inaction-pattern
AR.264-stale-blocked-by-cleanup
AR.265-agent-dispatcher-unstaged-capture
AR.266-format-check-all-attempts-equally
AR.267-blocked-by-removal-state-marker
AR.268-staged-artifact-resolution-in-hooks
AR.269-promise-scripts-without-executor-gap
AR.270-consent-gate-exception-fallback-denied
AR.271-alert-channel-segregation
AR.272-wp-registry-beats-frontmatter-for-status
AR.273-env-var-conflict-fix-settings-not-skill
AR.274-destructive-guard-hook-order-first
AR.275-interrupted-session-prefix-without-report
AR.276-hooks-dont-cover-other-agents-commits
AR.277-protocol-file-size-check-before-diff
AR.278-integrationgate-step3-reuse-role
AR.279-weekly-pool-session-prep-hypothesis-not-commitment
AR.280-hotfix-now-audit-separate-wp
AR.281-role-attribute-mismatch-new-role-trigger
AR.282-llm-compression-drops-attribution-lines
AR.283-sync-core-text-not-compressible
AR.284-reviewer-not-compressor-role
AR.285-verifier-hands-off-does-not-fix
AR.286-three-states-fail-vs-disabled
AR.287-joined-lines-counter-counts-blocks-not-lines
AR.288-pack-method-rewritten-to-match-working-code
AR.289-cancelled-antipattern-without-enforcement-returns
AR.290-pasted-agent-report-is-not-a-fact-source
AR.291-canonical-registry-name-wins-over-synonym
AR.292-verify-repo-topology-assumption-directly
AR.293-headless-single-cli-lockin
AR.295-new-severity-label-only-where-generic-is-overloaded
AR.296-proof-of-delivery-declared-commits-not-branch-state
AR.297-reference-by-name-not-line-number-in-shared-file
AR.298-homonymy-after-public-utterance-not-forced-rename
AR.299-parallel-uncommitted-work-sibling-file-or-revert
AR.300-hard-criterion-not-softened-three-layer-record
AR.301-planned-work-no-self-applied-incident-bypass-label
AR.302-destructive-guard-runtime-path-not-text
AR.303-classify-result-type-before-naming-wp
AR.304-default-repo-scope-single-task-repo-explicit-extension
AR.305-agent-readable-challenge-not-pilot-identity-proof
AR.306-no-stash-without-pathspec-in-shared-checkout
AR.307-destructive-guard-global-option-segmentation-incomplete
AR.308-triage-finding-class-determines-owner-not-topic-match
AR.309-delayed-exercise-revalidation
AR.310-fpf-citation-requires-primary-source-not-derivative-reference
AR.311-freeze-gate-repo-level-not-perceived-severity
AR.312-repo-transfer-six-step-sequence-no-shortcuts
AR.313-one-repo-one-home-mixed-content-split-before-move
AR.314-self-written-allow-rule-addressed-to-classifier-is-red-flag
AR.315-out-of-fix-scope-does-not-exempt-risk-escalation-to-owner
AR.316-paraphrase-of-canon-tightens-rule
AR.317-closed-whitelist-not-any-reason-for-gate-bypass
AR.318-scope-cut-must-keep-incident-root-cause-not-false-dichotomy
AR.319-sed-script-edit-same-scope-declaration-as-manual
AR.320-blocking-gate-degrades-to-warning-under-uncertainty
AR.321-alert-text-states-action-and-distinguishes-outcomes
AR.322-standing-decision-narrows-escalation-to-risky-subset
AR.323-manual-pilot-step-check-agent-has-equal-access
AR.324-recipe-live-run-before-fixed-as-final
AR.325-policy-refusal-exit-code-distinct-from-failure
AR.326-quality-check-fail-open-journal-in-stop-hook
AR.327-host-observer-not-second-writer
AR.328-agent-write-path-realpath-verified-before-each-edit
AR.329-template-file-with-author-source-edited-in-source-not-in-template
AR.330-consent-covers-asked-scope-not-new-action-class
AR.331-verify-peer-agent-claims
AR.332-merged-branch-push-not-delivered
AR.333-verify-file-modified-notes-no-hiding
AR.334-remote-host-command-ssh-wrapper
AR.335-secret-dump-tools-no-values-quoted
AR.336-prod-db-queries-scoped-by-user-id
AR.337-trigger-word-in-itemised-reply-addresses-item-object
AR.338-address-executor-only-own-decision-and-unanswered
AR.339-request-re-review-only-after-known-edits
AR.340-name-reviewer-divergence-from-owner-decisions-in-next-iteration
AR.343-preapproved-program-is-execution-surface-allowlist-of-reading-commands-not-denylist
AR.344-checkable-result-worded-by-human-agent-transfers-words
""".split())
FRONTMATTER_RE = re.compile(r"^---\n(.*?)\n---\n", re.DOTALL)
FILE_ID_RE = re.compile(r"AR\.(\d+)(?=[-.])")


def created_date(value):
    """2026-12-20, "2026-12-20", 20261220 and a timestamp are dates; TBD is not."""
    if isinstance(value, datetime.datetime):
        return value.date()
    if isinstance(value, datetime.date):
        return value
    digits = re.match(r"(\d{4})-?(\d{2})-?(\d{2})(?!\d)", str(value).strip())
    try:
        return datetime.date(*map(int, digits.groups())) if digits else None
    except ValueError:
        return None


def is_new(path, rule):
    if path.stem not in OLD_RULES:
        return True
    created = created_date(rule.get("created"))
    return created is not None and created >= REQUIRED_FROM


def kind_errors(rule):
    """Errors in the type and the priority, which must fall into the range of the type."""
    kind, priority = rule.get("type"), rule.get("priority")
    if not isinstance(kind, str) or kind not in PRIORITY_OF_TYPE:
        return [f"invalid type {kind!r}, expected one of {', '.join(PRIORITY_OF_TYPE)}"]
    first, last = PRIORITY_OF_TYPE[kind]
    if type(priority) is not int or not first <= priority <= last:
        return [f"{kind} rule must have priority {first}-{last}, got {priority!r}"]
    return []


def block_errors(agents):
    """Errors in the shape of an `agents` block; an agent left out is not one of them."""
    if agents is None:
        return []
    if not isinstance(agents, dict):
        return [f"agents must be a mapping of {', '.join(AGENT_NAMES)}, got {type(agents).__name__}"]
    errors = []
    for name, entry in agents.items():
        if name not in AGENT_NAMES:
            errors.append(f"agents: unknown agent {name!r}, expected one of {', '.join(AGENT_NAMES)}")
            continue
        if not isinstance(entry, dict):
            errors.append(f"agents.{name} must be a mapping with 'status'")
            continue
        status = entry.get("status")
        if not isinstance(status, str) or status not in REQUIRED_TEXT:
            errors.append(f"agents.{name}.status must be one of {', '.join(REQUIRED_TEXT)}, got {status!r}")
        for key, text in entry.items():
            if key == "status":
                continue
            if key not in TEXT_FIELDS:
                errors.append(f"agents.{name}: unknown key {key!r}")
            elif not (isinstance(text, str) and text.strip()):
                errors.append(f"agents.{name}.{key} must be a non-empty string")
        if status == "not_needed" and not entry.get("reason"):
            errors.append(f"agents.{name}: not_needed requires 'reason'")
    return errors


def new_rule_errors(path, rule):
    """Why a new rule may not enter the registry; [] for an old rule.

    `rule` is the parsed frontmatter, None when there is none or it cannot be read."""
    if not isinstance(rule, dict):
        return ["new rule, its frontmatter cannot be read"] if is_new(path, {}) else []
    if not is_new(path, rule):
        return []
    agents = rule.get("agents")
    errors = block_errors(agents)
    if errors:
        return errors
    stated = agents or {}
    missing = [name for name in AGENT_NAMES if name not in stated]
    if missing:
        errors.append(f"new rule, agents not stated: {', '.join(missing)}")
    for name, entry in stated.items():
        required = REQUIRED_TEXT[entry["status"]]
        if not entry.get(required):
            errors.append(f"new rule, agents.{name}: {entry['status']} requires '{required}'")
    return errors


def identity_errors(paths_and_rules):
    """{path: errors}: the number is told by the file name, so the name and `id` must agree
    and no two files may share a number."""
    errors = collections.defaultdict(list)
    owners = collections.defaultdict(list)
    for path, rule in paths_and_rules:
        file_id = FILE_ID_RE.match(path.name)
        if not file_id or file_id.group(0) != f"AR.{int(file_id.group(1)):03d}":
            errors[path].append("file name must start with AR.<number>-, three digits, no extra zeros")
            continue
        owners[file_id.group(0)].append(path)
        if isinstance(rule, dict) and rule.get("id") != file_id.group(0):
            errors[path].append(f"id {rule.get('id')!r} differs from the file name")
    for file_id, paths in owners.items():
        for path in paths[1:]:
            errors[path].append(f"{file_id} is already taken by {paths[0].name}")
    return errors


def read_frontmatter(path):
    match = FRONTMATTER_RE.match(path.read_text(encoding="utf-8"))
    try:
        return yaml.safe_load(match.group(1)) if match else None
    except (yaml.YAMLError, ValueError) as error:  # ValueError: a date like 2026-13-45
        print(f"{path.name}: invalid YAML: {str(error).splitlines()[0]}", file=sys.stderr)
        return None


def main():
    rules_dir = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parents[2] / "rules"
    rules = [(path, read_frontmatter(path)) for path in sorted(rules_dir.glob("AR.*.md"))]
    if not rules:
        print(f"ERROR: no rule files in {rules_dir}", file=sys.stderr)
        return 1
    identity = identity_errors(rules)
    failed = False
    for path, rule in rules:
        found = new_rule_errors(path, rule) or (block_errors(rule.get("agents")) if isinstance(rule, dict) else [])
        kind = kind_errors(rule) if isinstance(rule, dict) else []
        for error in identity[path] + kind + found:
            print(f"::error file=rules/{path.name}::{path.name}: {error}")
            failed = True
    if failed:
        print("See README.md, adding a rule: type and priority, and every agent stated (step 7).")
        return 1
    print(f"OK: {len(rules)} rules, every new one states {', '.join(AGENT_NAMES)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
