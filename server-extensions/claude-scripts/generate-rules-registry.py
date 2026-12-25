#!/usr/bin/env python3
"""
generate-rules-registry.py — собрать rules-registry.yaml из PACK-agent-rules/rules/AR.NNN.md.

Парсит frontmatter каждого файла правила, валидирует обязательные поля,
строит dependency graph, выдаёт single yaml registry для rule-engine.sh.

Запуск: python3 generate-rules-registry.py [--validate] [--output PATH] [--write-through-symlink]
Output: ~/IWE/.claude/rules-registry.yaml (по умолчанию)

Запись из общей копии пака берёт правила из refs/remotes/origin/main, а не из рабочих файлов
(WP-592 Ф15); ещё не отправленную правку пака собирает --rules-ref WORKTREE.

Запись через ссылку отклоняется с кодом 3 (WP-7 Ф292): на Цехе реестр — ссылка
в клон iwe-local-config, и запись сквозь неё пачкает клон.
"""

import argparse
import io
import json
import os
import re
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

import yaml

import check_rule_agents as rule_agents

PACK = Path.home() / "IWE" / "PACK-agent-rules"
OUTPUT = Path.home() / "IWE" / ".claude" / "rules-registry.yaml"
# WP-592 F15: what a write from the shared pack reads; its working files may stand on any branch.
SHARED_PACK_REF = "refs/remotes/origin/main"
WORKTREE_REF = "WORKTREE"  # --rules-ref value for the working files

# WP-7 F294: `hook` is no longer required. Whether a rule has a lock (a binding to the
# rule engine) is derived by derive_lock(); a rule without one is still a valid rule.
REQUIRED_FIELDS = {"id", "name", "type", "priority", "status", "triggers", "tests"}
VALID_STATUSES = {"active", "draft", "deprecated", "superseded"}
# WP-295 Ф5: deterministic step pre/post-conditions. Optional, backward-compatible.
VALID_ON_FAIL = {"warn", "block"}
# WP-481 Ф5 (CGUS): execution_mode — семантика исполнения правила. Отсутствие поля = "linear"
# (текущее поведение: правило срабатывает по триггеру в порядке потока). "constraint-satisfaction"
# — правило = ограничение на трассу сессии: удовлетворяется в любом порядке, проверяется
# полнота набора при Close (rule-engine.sh check-trace-satisfaction), не линейность.
# Имя НЕ "enforcement": ключ уже занят в AR.251 (enforcement: E3 — уровень замка, другая ось).
VALID_EXECUTION_MODES = {"linear", "constraint-satisfaction"}
# WP-7 F294: lock contract v1. A "lock" is a binding of the rule to the rule engine:
#   executable  - hook is "<file>::<identifier>"; the engine may call the function
#   unsupported - no binding, and every enforcement entry says "unsupported" (no lock exists)
#   unknown     - no binding, and the enforcement block does not prove the absence of a lock
# The state is derived, never written in a rule file: a second source of truth next to
# `hook` and `enforcement` would drift. Registry schema 1.1 carries it as `lock`.
LOCK_EXECUTABLE, LOCK_UNSUPPORTED, LOCK_UNKNOWN = "executable", "unsupported", "unknown"
VALID_LOCKS = (LOCK_EXECUTABLE, LOCK_UNSUPPORTED, LOCK_UNKNOWN)
HOOK_BINDING_RE = re.compile(r"[\w.\-/]+::[A-Za-z_]\w*")
VALID_ENFORCEMENT_CLASSES = {"enforced", "unsupported", "unknown"}
# Reference to a rule of another pack (e.g. DP.M.020). Any other id that is not a rule of
# this pack is an error, so that a typo in an AR.* id is still caught.
EXTERNAL_REF_RE = re.compile(r"DP\.[A-Z]+\.[0-9]+")
# WP-592 F12: which agents a rule actually holds for. Pilot decision 13.12: a rule applies
# to every agent by default, exceptions are explicit. An agent left out is `unknown` (not
# checked), never assumed covered. The statuses and what a new rule must state live in
# check_rule_agents.py, the same file as in PACK-agent-rules, where a rule is born.
AGENT_UNKNOWN = "unknown"
REGISTRY_SCHEMA_VERSION = "1.2"
# WP-7 F292: policy refusal, distinct from 1 (failure) and 2 (validation/argparse).
SYMLINK_REFUSAL_EXIT = 3
# WP-592 F15: --check found that the written registry is not what the pack gives now.
DIFFERENT_EXIT = 4

def parse_frontmatter(filepath):
    """Извлечь YAML frontmatter из markdown файла."""
    content = filepath.read_text(encoding="utf-8")
    match = re.match(r'^---\n(.*?)\n---\n', content, re.DOTALL)
    if not match:
        return None
    try:
        return yaml.safe_load(match.group(1))
    except (yaml.YAMLError, ValueError) as e:  # ValueError: a date like 2026-13-45
        print(f"ERROR: invalid YAML in {filepath.name}: {e}", file=sys.stderr)
        return None

def has_hook(rule):
    """A hook key with a null value means "no hook", the same as an absent key."""
    return rule.get("hook") is not None


def hook_binding(rule):
    """The "<file>::<identifier>" binding, or None when the rule has no usable one."""
    hook = rule.get("hook")
    if isinstance(hook, str) and HOOK_BINDING_RE.fullmatch(hook.strip()):
        return hook.strip()
    return None


def validate_lock_inputs(rule, filename):
    """Errors in the fields lock derivation reads: hook and enforcement. A wrong shape is an
    error, never silently turned into `unknown`: only a missing field means "not known"."""
    errors = []
    if "lock" in rule:
        errors.append(f"{filename}: 'lock' is derived by the generator, remove it from the rule file")
    if has_hook(rule):
        hook = rule["hook"]
        if not isinstance(hook, str):
            errors.append(f"{filename}: hook must be a string, got {type(hook).__name__}")
        elif not hook.strip():
            errors.append(f"{filename}: hook is an empty string, omit it or give '<file>::<function>'")
    enforcement = rule.get("enforcement")
    if enforcement is None:
        return errors
    if not isinstance(enforcement, list):
        errors.append(f"{filename}: enforcement must be a list, got {type(enforcement).__name__}")
        return errors
    for i, entry in enumerate(enforcement):
        if not isinstance(entry, dict):
            errors.append(f"{filename}: enforcement[{i}] must be a mapping with 'class'")
        elif not isinstance(entry.get("class"), str) or entry["class"] not in VALID_ENFORCEMENT_CLASSES:
            errors.append(f"{filename}: enforcement[{i}] class must be one of "
                          f"{sorted(VALID_ENFORCEMENT_CLASSES)}, got {entry.get('class')!r}")
    return errors


def derive_lock(rule):
    """Lock state of a rule that passed validate_lock_inputs. Absence of information is not
    proof of absence of a lock, so an empty or missing enforcement block gives `unknown`."""
    if hook_binding(rule):
        return LOCK_EXECUTABLE
    enforcement = rule.get("enforcement") or []
    if enforcement and all(e["class"] == "unsupported" for e in enforcement):
        return LOCK_UNSUPPORTED
    return LOCK_UNKNOWN


def derive_agents(rule):
    """Status of every known agent for a rule whose agents block has no errors."""
    stated = rule.get("agents") or {}
    result = {}
    for name in rule_agents.AGENT_NAMES:
        entry = stated.get(name)
        if entry is None:
            result[name] = {"status": AGENT_UNKNOWN}
            continue
        result[name] = {"status": entry["status"]}
        result[name].update({k: entry[k].strip() for k in rule_agents.TEXT_FIELDS if k in entry})
    return result


def validate_rule(rule, filename):
    """Проверить обязательные поля и валидность значений."""
    errors = []
    missing = REQUIRED_FIELDS - set(rule.keys())
    if missing:
        errors.append(f"{filename}: missing fields {missing}")

    if rule.get("status") not in VALID_STATUSES:
        errors.append(f"{filename}: invalid status '{rule.get('status')}'")

    errors.extend(f"{filename}: {e}" for e in rule_agents.kind_errors(rule))

    tests = rule.get("tests", {})
    if not isinstance(tests, dict):
        # Старый формат `tests: [...]` (список) не несёт семантики positive/negative —
        # помечаем невалидным, НЕ коэрсим. Без этого .get() падает с AttributeError
        # и роняет весь генератор (WP-419, peer-session 2026-06-14-03).
        errors.append(f"{filename}: tests must be a dict with positive+negative keys, got {type(tests).__name__}")
    elif not tests.get("positive") or not tests.get("negative"):
        errors.append(f"{filename}: must have both positive and negative tests")

    # WP-295 Ф5: optional pre/post-conditions. When present, each must be a mapping
    # with a non-empty 'check' (named deterministic check resolved by rule-engine.sh)
    # and 'on_fail' in {warn, block}. Absent field = no conditions (backward-compatible).
    errors.extend(validate_conditions(rule, filename))
    errors.extend(validate_lock_inputs(rule, filename))

    return errors


def validate_conditions(rule, filename):
    """Validate optional pre_conditions / post_conditions structure (WP-295 Ф5)."""
    errors = []
    for field in ("pre_conditions", "post_conditions"):
        conds = rule.get(field)
        if conds is None:
            continue
        if not isinstance(conds, list):
            errors.append(f"{filename}: {field} must be a list, got {type(conds).__name__}")
            continue
        for i, cond in enumerate(conds):
            if not isinstance(cond, dict):
                errors.append(f"{filename}: {field}[{i}] must be a mapping with 'check' and 'on_fail'")
                continue
            if not cond.get("check"):
                errors.append(f"{filename}: {field}[{i}] missing non-empty 'check'")
            if cond.get("on_fail") not in VALID_ON_FAIL:
                errors.append(f"{filename}: {field}[{i}] on_fail must be one of {sorted(VALID_ON_FAIL)}, got {cond.get('on_fail')!r}")
    exm = rule.get("execution_mode")
    if exm is not None and exm not in VALID_EXECUTION_MODES:
        errors.append(f"{filename}: execution_mode must be one of {sorted(VALID_EXECUTION_MODES)}, got {exm!r}")
    return errors

def validate_cross_refs(rules, external_refs=None):
    """WP-272 Ф2.5 (R23 audit F5): проверить что все conflicts_with / depends_on /
    superseded_by ссылаются на существующие правила. WP-7 F294: ссылка на правило другого
    пака (формат EXTERNAL_REF_RE) не ошибка; такие ссылки собираются в external_refs."""
    errors = []
    rule_ids = {r["id"] for r in rules}

    def check(owner, field, ref_id):
        if not ref_id or ref_id in rule_ids:
            return
        if isinstance(ref_id, str) and EXTERNAL_REF_RE.fullmatch(ref_id):
            if external_refs is not None:
                external_refs.append((owner, field, ref_id))
            return
        errors.append(f"{owner}: {field} references non-existent rule '{ref_id}'")

    for r in rules:
        for ref_field in ("conflicts_with", "depends_on"):
            for ref_id in r.get(ref_field, []) or []:
                check(r["id"], ref_field, ref_id)
        check(r["id"], "superseded_by", r.get("superseded_by"))
    return errors


def validate_no_cycles(rules):
    """WP-272 Ф4 closure (audit VR.R.002, 27 апр): проверить, что граф depends_on
    ацикличен (DFS с покраской). Цикл = ошибка проектирования: A → B → A
    означает, что один из direction'ов неверен (одно из правил — частный случай другого
    или зависимость не в ту сторону)."""
    errors = []
    graph = {r["id"]: list(r.get("depends_on") or []) for r in rules}
    WHITE, GRAY, BLACK = 0, 1, 2
    color = {rid: WHITE for rid in graph}

    def dfs(node, path):
        if color[node] == GRAY:
            cycle = path[path.index(node):] + [node]
            errors.append(f"cycle detected in depends_on: {' → '.join(cycle)}")
            return
        if color[node] == BLACK:
            return
        color[node] = GRAY
        for nbr in graph.get(node, []):
            if nbr in graph:
                dfs(nbr, path + [node])
        color[node] = BLACK

    for rid in graph:
        if color[rid] == WHITE:
            dfs(rid, [])
    return errors


def build_registry(rules_dir, skip_invalid=False, external_refs=None, rejected=None):
    """skip_invalid=False (--validate): любая ошибка → exit 2, реестр не пишется (строгий gate).
    skip_invalid=True (generate): невалидные правила пропускаются с предупреждением, реестр
    собирается из валидных. Без этого один дрейфующий файл (старый формат tests) блокировал
    регенерацию всего реестра — генератор был мёртв с 8 мая (WP-419, peer-session 2026-06-14-03).
    rejected: список, куда складываются причины пропуска (для --check)."""
    rules = []
    invalid_errors = []   # per-file: невалидный файл пропускается
    agent_warnings = []   # broken agents block: rule kept, agents reset to unknown
    new_rule_errors = []  # new rule without agent marks, wrong or taken number: fatal in both modes

    if not rules_dir.exists():
        print(f"ERROR: PACK-agent-rules/rules/ not found at {rules_dir}", file=sys.stderr)
        sys.exit(1)

    rule_files = [(path, parse_frontmatter(path)) for path in sorted(rules_dir.glob("AR.*.md"))]
    for path, errors in rule_agents.identity_errors(rule_files).items():
        new_rule_errors.extend(f"{path.name}: {e}" for e in errors)
    for rule_file, fm in rule_files:
        # Before any skip below: a new rule must not dodge this check through another error.
        unmarked = rule_agents.new_rule_errors(rule_file, fm)
        new_rule_errors.extend(f"{rule_file.name}: {e}" for e in unmarked)
        if not fm:
            invalid_errors.append(f"{rule_file.name}: no frontmatter")
            continue

        errors = validate_rule(fm, rule_file.name)
        if errors:
            invalid_errors.extend(errors)
            continue
        # The agents block is descriptive: in generate mode a broken one must not drop the
        # rule (that would switch off its lock), only reset every agent to `unknown`.
        agent_errors = [] if unmarked else [
            f"{rule_file.name}: {e}" for e in rule_agents.block_errors(fm.get("agents"))]
        if agent_errors and not skip_invalid:
            invalid_errors.extend(agent_errors)
            continue
        if agent_errors:
            agent_warnings.extend(agent_errors)
            fm = {k: v for k, v in fm.items() if k != "agents"}

        # `related` иногда оформлено списком вместо словаря — нормализуем, иначе .get() падает.
        related = fm.get("related", {})
        if not isinstance(related, dict):
            related = {}

        rule_entry = {
            "id": fm["id"],
            "name": fm["name"],
            "type": fm["type"],
            "priority": fm["priority"],
            "status": fm["status"],
            "triggers": fm["triggers"],
            "applies_when": fm.get("applies_when", "true"),
            "exceptions": fm.get("exceptions", []),
            "hook": hook_binding(fm),
            "lock": derive_lock(fm),
            "agents": {} if unmarked else derive_agents(fm),  # unmarked: the build stops below
            "pre_conditions": fm.get("pre_conditions", []),
            "post_conditions": fm.get("post_conditions", []),
            "conflicts_with": related.get("conflicts_with", []),
            "depends_on": related.get("depends_on", []),
            "superseded_by": related.get("superseded_by"),
            "source_file": f"PACK-agent-rules/rules/{rule_file.name}",
        }
        # Free text written in the hook field of older rules ("... не вшит, E3") is not a
        # binding; it is kept for the reader, never executed.
        if has_hook(fm) and rule_entry["hook"] is None:
            rule_entry["hook_note"] = str(fm["hook"]).strip()
        # WP-481 Ф5: опциональное поле execution_mode (constraint-satisfaction для протокольных гейтов)
        if fm.get("execution_mode"):
            rule_entry["execution_mode"] = fm["execution_mode"]
        rules.append(rule_entry)

    # Printed before the strict exit below, which must not hide it behind another error.
    if new_rule_errors:
        print(f"ОТКАЗ: ошибок в отметках агентов у новых правил и в номерах: {len(new_rule_errors)}; "
              f"реестр не записан, действует прежний", file=sys.stderr)
        for e in new_rule_errors:
            print(f"  (refused) {e}", file=sys.stderr)

    if rejected is not None:
        rejected.extend(invalid_errors)

    # Cross-ref + cycle: считаются только по собранным валидным правилам.
    # depends_on на пропущенное (невалидное) правило → предупреждение, не блок (в skip-режиме).
    ref_errors = validate_cross_refs(rules, external_refs) + validate_no_cycles(rules)

    if not skip_invalid:
        all_errors = invalid_errors + ref_errors
        if all_errors:
            print("Validation errors:", file=sys.stderr)
            for e in all_errors:
                print(f"  {e}", file=sys.stderr)
        if all_errors or new_rule_errors:
            sys.exit(2)
    else:
        if invalid_errors:
            print(f"⚠️  пропущено невалидных правил: {len(invalid_errors)} (см. ниже; чинятся отдельно — ресинк реестра правил)", file=sys.stderr)
            for e in invalid_errors:
                print(f"  (skipped) {e}", file=sys.stderr)
        if agent_warnings:
            print(f"⚠️  блок agents сброшен в unknown у правил: {len(agent_warnings)} ошибок (правило в реестре осталось)", file=sys.stderr)
            for e in agent_warnings:
                print(f"  (agents reset) {e}", file=sys.stderr)
        if ref_errors:
            print(f"⚠️  cross-ref/cycle предупреждений: {len(ref_errors)} (ссылка на пропущенное правило — не блок)", file=sys.stderr)
            for e in ref_errors:
                print(f"  (warn) {e}", file=sys.stderr)
        if new_rule_errors:
            sys.exit(2)

    rules.sort(key=lambda r: r["priority"])

    return {
        "schema_version": REGISTRY_SCHEMA_VERSION,
        "generated_at": "auto",
        "source": "PACK-agent-rules/rules/",
        "rule_count": len(rules),
        "rules": rules,
    }

def export_rules(pack, ref, target):
    """Write the rule files of a git ref of `pack` into `target`; return the commit.

    The shared copy of the pack may stand on somebody's branch for weeks (WP-592 F15: 20 days,
    34 commits behind), so its working files are not proof of what the pack says."""
    def git(*args):
        proc = subprocess.run(["git", "-C", str(pack), *args], capture_output=True, check=False)
        if proc.returncode:
            print(f"Правила из рабочих файлов пака: --rules-ref {WORKTREE_REF}", file=sys.stderr)
            print(f"ERROR: git {args[0]} {ref}: {proc.stderr.decode(errors='replace').strip()}", file=sys.stderr)
            sys.exit(1)
        return proc.stdout
    commit = git("rev-parse", "--verify", f"{ref}^{{commit}}").decode().strip()
    with tarfile.open(fileobj=io.BytesIO(git("archive", commit, "rules"))) as archive:
        for member in archive:
            if member.isfile() and Path(member.name).parent == Path("rules"):
                (target / Path(member.name).name).write_bytes(archive.extractfile(member).read())
    return commit


def load_rules(path):
    """{id: rule} of a written registry; {} when there is none yet. A file that cannot be read stops
    the run: with nothing to compare with, a lost check would pass unseen."""
    if not path.exists():
        return {}
    try:
        registry = yaml.safe_load(path.read_text(encoding="utf-8"))
        rules = registry["rules"]
        by_id = {rule["id"]: rule for rule in rules}
    except (yaml.YAMLError, UnicodeDecodeError, KeyError, TypeError) as error:
        refuse_unreadable(path, type(error).__name__)
    if len(by_id) != len(rules):
        refuse_unreadable(path, "номер правила повторяется")
    if registry.get("rule_count", len(rules)) != len(rules):
        refuse_unreadable(path, "правил не столько, сколько указано в rule_count: запись оборвана")
    return by_id


def refuse_unreadable(path, why):
    print(f"ОТКАЗ: прежний список правил не читается ({why}): {path}; без него не видно, "
          "не отключится ли проверка", file=sys.stderr)
    print("  Восстановить файл из git и повторить сборку.", file=sys.stderr)
    sys.exit(1)


def running_checks(rule):
    """{(event, binding)} the engine runs for this rule: it takes active rules by event, so a draft
    status or a renamed event stops the check as surely as a lost hook. Schema 1.0 has no `lock`:
    a binding meant it."""
    binding = hook_binding(rule) if rule else None
    if not binding or rule.get("status") != "active" or rule.get("lock", LOCK_EXECUTABLE) != LOCK_EXECUTABLE:
        return set()
    return {(event, binding) for event in rule["triggers"]}


def lost_locks(before, after):
    return sorted(rule_id for rule_id, rule in before.items()
                  if running_checks(rule) - running_checks(after.get(rule_id)))


def refuse_lost_locks(before, after, allowed):
    """A rebuild must not switch a running check off in passing (WP-592 F15). For AR.011 it would
    even stop every write of a code file: its gate denies when the rule does not run."""
    lost = [rule_id for rule_id in lost_locks(before, after) if rule_id not in allowed]
    if lost:
        print(f"ОТКАЗ: после сборки перестанут исполняться проверки правил: {', '.join(lost)}; "
              "реестр не записан, действует прежний", file=sys.stderr)
        print("  Вернуть в файл правила hook, status: active и события triggers; если проверку снимают по решению пилота: "
              "--allow-lock-loss <номер правила>.", file=sys.stderr)
        sys.exit(2)


def print_difference(before, after, rejected, commit):
    """--check: one JSON line about what the written registry lacks; exit 4 when it differs."""
    def plain(rules):  # through JSON, so that a date in a rule equals the same date in the file
        return json.loads(json.dumps(rules, default=str))
    old, new = plain(before), plain(after)
    changed = {rule_id: sorted(k for k in {*old[rule_id], *new[rule_id]} if old[rule_id].get(k) != new[rule_id].get(k))
               for rule_id in sorted(old.keys() & new.keys()) if old[rule_id] != new[rule_id]}
    difference = {"missing": sorted(new.keys() - old.keys()), "extra": sorted(old.keys() - new.keys()),
                  "changed": changed, "rejected": rejected}
    locks = sorted(i for i in old.keys() | new.keys()
                   if running_checks(old.get(i)) != running_checks(new.get(i)))
    print(json.dumps({"commit": commit, **difference, "locks": locks}, ensure_ascii=False))
    if any(difference.values()):
        sys.exit(DIFFERENT_EXIT)


def find_symlink_on_path(output):
    """Return the first symlink the OS would traverse when opening `output`, or None.
    The output itself is always checked; a directory prefix only if it lies strictly
    below the home directory, so system links such as macOS /tmp -> /private/tmp are
    no reason to refuse (WP-7 F292). Prefixes are built from the raw components and
    never normalised: "linked/../x" goes through "linked" at open time, and a lexical
    normpath would hide that link. "Below home" is decided by where the prefix's parent
    really is (realpath), not by its spelling: aliases of home and case differences on
    macOS must not hide a link. Non-strict realpath does not raise on link cycles."""
    real_home = os.path.realpath(Path.home())
    parts = Path(os.path.join(os.getcwd(), output)).parts
    prefixes = []
    for part in parts:
        prefixes.append(os.path.join(prefixes[-1], part) if prefixes else part)
    full_path = prefixes[-1]
    for prefix in prefixes:
        parent = os.path.realpath(os.path.dirname(prefix))
        below_home = parent == real_home or parent.startswith(real_home + os.sep)
        if (prefix == full_path or below_home) and os.path.islink(prefix):
            return Path(prefix)
    return None


def describe_symlink(link):
    """"link -> target" without following the chain: dangling links and cycles must
    still produce a message, not a traceback."""
    try:
        raw = os.readlink(link)
    except OSError:
        return f"{link} -> (цель не прочитана)"
    lexical = os.path.normpath(os.path.join(os.path.dirname(link), raw))
    if lexical == raw:
        return f"{link} -> {raw}"
    return f"{link} -> {raw} (то есть {lexical})"


def refuse_symlink_write(link):
    print(f"ОТКАЗ: путь записи реестра проходит через ссылку: {describe_symlink(link)}", file=sys.stderr)
    print("  Запись сквозь ссылку изменила бы файл в другом месте (на Цехе — в клоне iwe-local-config).", file=sys.stderr)
    print("  Штатный путь на Цехе: закоммитить реестр в iwe-local-config и перемотать клон из origin.", file=sys.stderr)
    print("  Аварийно записать в цель ссылки: --write-through-symlink.", file=sys.stderr)
    sys.exit(SYMLINK_REFUSAL_EXIT)


def print_lock_counts(registry):
    counts = {state: 0 for state in VALID_LOCKS}
    for r in registry["rules"]:
        counts[r["lock"]] += 1
    print("     lock: " + ", ".join(f"{state} {n}" for state, n in counts.items()))


def print_agent_counts(registry):
    for name in rule_agents.AGENT_NAMES:
        counts = {status: 0 for status in tuple(rule_agents.REQUIRED_TEXT) + (AGENT_UNKNOWN,)}
        for r in registry["rules"]:
            counts[r["agents"][name]["status"]] += 1
        print(f"     {name}: " + ", ".join(f"{status} {n}" for status, n in counts.items()))


def parse_args(argv):
    # Arguments are parsed before anything is built or written: --help and unknown flags
    # must leave the live registry untouched (WP-7 F290, 04.11: "--help" overwrote it).
    parser = argparse.ArgumentParser(
        description="Build rules-registry.yaml from PACK-agent-rules/rules/AR.*.md.",
        epilog="exit codes: 0 ok; 1 failure; 2 validation or argument error; "
               "3 refused: the output path goes through a symlink (see --write-through-symlink); "
               "4 --check: the registry differs from the pack")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--validate", action="store_true",
                      help="strict check of every rule file; nothing is written")
    mode.add_argument("--check", action="store_true",
                      help="compare the registry at --output with what the pack gives; nothing is written")
    parser.add_argument("--pack", type=Path, default=PACK, help=f"copy of the rules pack (default: {PACK})")
    parser.add_argument("--rules-ref", metavar="REF",
                        help=f"read the rules from this git ref of the pack; {WORKTREE_REF}: from its working files. "
                             f"Default: a write from the shared pack reads {SHARED_PACK_REF}, "
                             "--validate, --check and another --pack read the working files")
    parser.add_argument("--allow-lock-loss", action="append", default=[], metavar="AR.NNN",
                        help="the check of this rule is switched off on purpose (pilot decision); repeatable")
    parser.add_argument("--output", type=Path, default=OUTPUT,
                        help=f"registry file to write (default: {OUTPUT})")
    parser.add_argument("--write-through-symlink", action="store_true",
                        help="emergency only: write into the target of a symlink on the output path, "
                             "keeping the link. On tsekh-1 the registry is updated by committing it "
                             "to iwe-local-config and fast-forwarding the clone instead")
    return parser.parse_args(argv)


def is_shared_pack(pack):
    """The shared copy however it is spelled: relative, through "..", a link, another letter case."""
    return pack.exists() and PACK.exists() and os.path.samefile(pack, PACK)


def rules_source(args):
    """The git ref of the pack to read the rules from; None: its working files."""
    if args.rules_ref:
        return None if args.rules_ref == WORKTREE_REF else args.rules_ref
    writing = not (args.validate or args.check)
    return SHARED_PACK_REF if writing and is_shared_pack(args.pack) else None


def main(argv=None):
    args = parse_args(sys.argv[1:] if argv is None else argv)
    # Checked before building and before mkdir/open: a refusal leaves the target tree untouched.
    symlink = find_symlink_on_path(args.output)
    if symlink and args.validate:  # --check only reads
        # Same predicate as the refusal, printed before the strict check: the real pack
        # usually fails it (exit 2), and the warning must not depend on rule hygiene.
        print(f"ВНИМАНИЕ: запись в {args.output} была бы отклонена с кодом {SYMLINK_REFUSAL_EXIT}: "
              f"{describe_symlink(symlink)}", file=sys.stderr)
    elif symlink and not args.check and not args.write_through_symlink:
        refuse_symlink_write(symlink)

    # generate: skip-invalid (best-effort реестр из валидных); --validate: строгий gate
    external_refs, rejected, commit = [], [], None
    ref = rules_source(args)
    with tempfile.TemporaryDirectory() as exported:
        rules_dir = args.pack / "rules"
        if ref:
            rules_dir = Path(exported)
            commit = export_rules(args.pack, ref, rules_dir)
        registry = build_registry(rules_dir, skip_invalid=not args.validate, external_refs=external_refs,
                                  rejected=rejected)
    built = {rule["id"]: rule for rule in registry["rules"]}
    if args.check:
        print_difference(load_rules(args.output), built, rejected, commit)
        return
    if external_refs:
        print(f"external references to other packs (not checked here): {len(external_refs)}", file=sys.stderr)
        for owner, field, ref_id in external_refs:
            print(f"  {owner}: {field} -> {ref_id}", file=sys.stderr)

    if args.validate:
        print(f"OK: {registry['rule_count']} rules validated")
        print_lock_counts(registry)
        print_agent_counts(registry)
        return

    output = args.output
    if not output.exists():
        print(f"ВНИМАНИЕ: прежнего списка нет ({output}): сравнить не с чем, потеря проверки не видна", file=sys.stderr)
    refuse_lost_locks(load_rules(output), built, args.allow_lock_loss)
    output.parent.mkdir(parents=True, exist_ok=True)
    with output.open("w", encoding="utf-8") as f:
        yaml.safe_dump(registry, f, allow_unicode=True, sort_keys=False, default_flow_style=False)

    print(f"OK: registry generated → {output}")
    print(f"     {registry['rule_count']} rules" + (f" from {ref} {commit[:10]}" if commit else " from the working files"))
    if ref == SHARED_PACK_REF and not args.rules_ref:
        print(f"     неотправленные правки пака не вошли; собрать с ними: --rules-ref {WORKTREE_REF}")
    print_lock_counts(registry)
    print_agent_counts(registry)
    types = {}
    for r in registry["rules"]:
        types[r["type"]] = types.get(r["type"], 0) + 1
    for t, n in types.items():
        print(f"     {t}: {n}")

if __name__ == "__main__":
    main()
