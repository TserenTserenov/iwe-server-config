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
An old rule may leave an agent out (its status is unknown); a new one may not. New = its number
was not in the pack on 2026-12-13, or `created` is 2026-12-14 or later.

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
# The 169 rules of 2026-12-13. A gap here is a free number: a rule that takes it is new.
OLD_NUMBERS = frozenset(
    number for first, last in ((1, 14), (101, 115), (200, 209), (211, 222), (224, 293), (295, 340), (343, 344))
    for number in range(first, last + 1))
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
    file_id = FILE_ID_RE.match(path.name)
    if not file_id or int(file_id.group(1)) not in OLD_NUMBERS:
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
