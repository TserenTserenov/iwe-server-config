#!/usr/bin/env python3
"""Refuse a day close until every mandatory checklist item has evidence (WP-484).

On 28.12.2026 a day was declared closed with an open verifier remark and an
incomplete checklist: "all items are ticked" existed only as prose. This program
is that condition. It calls no model and never edits the evidence file.

The contract lives in the checklist itself (section «Чеклист Day Close» of
.claude/skills/day-close/SKILL.md), one marker per item:

    - [ ] <!-- dc:slot-check before log need=slot_day_check --> Сверка дня ...

    dc:<code>       stable item code
    before|after    provable before the result is sent, or only after it
    file            text inside the verified commit
    log             text in the day ledger, <root>/day/YYYY/MM/day-<close date>.yaml
    delivery        the commit reached origin/main (measured by the caller)
    verdict         the verifier's judgement: what was read and what was seen
    need=<text>     the quoted fragment must contain this text
    in=<a>,<b>      the path must start with one of these prefixes (required for file)
    dated           the name of a daily file or the fragment must name the close date (only for file)
    na | skip       the item may be answered "not applicable" / "skipped"
    info            reported, never blocks

Usage:
    day-close-evidence.py init  --skill F --repo DIR --date D --out F
    day-close-evidence.py check --skill F --repo DIR --date D --evidence F
                                --phase before|all [--delivery-confirmed]

`init` writes an empty evidence file bound to the date, checklist and HEAD. A file
already bound to the same three is kept: a retry must not erase the verification.
The word "stage" is avoided in options: the command guard reads it as an index change.
Exit: 0 satisfied; 1 not satisfied (reasons on stdout); 2 unusable input.
"""
import argparse
import datetime
import hashlib
import json
import os
import re
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path

SCHEMA = 1
SECTION = "## Чеклист Day Close"
PROOFS = {"file", "log", "delivery", "verdict"}
FLAGS = {"na", "skip", "info", "dated"}
MARKER = re.compile(r"^- \[[ x]\] <!-- dc:([a-z0-9-]+) (before|after) ([^>]*?)\s*-->")
CHECKBOX = re.compile(r"\s*[-*+] \[")
MONTHS = ("января", "февраля", "марта", "апреля", "мая", "июня", "июля",
          "августа", "сентября", "октября", "ноября", "декабря")
MIN_OBSERVATION = 20
MIN_FRAGMENT = 8


class UnusableInput(Exception):
    """The contract or the evidence file cannot be read as such."""


@dataclass(frozen=True)
class Item:
    code: str
    stage: str
    proof: str
    need: str
    prefixes: tuple
    flags: frozenset


def parse_marker(line):
    match = MARKER.match(line)
    if not match:
        raise UnusableInput(f"пункт чек-листа без кода: {line[:90]}")
    code, stage, rest = match.groups()
    words = rest.split()
    options = [w.split("=", 1) for w in words if "=" in w]
    values = dict(options)
    plain = [w for w in words if "=" not in w]
    proofs = [w for w in plain if w in PROOFS]
    unknown = set(plain) - PROOFS - FLAGS
    prefixes = tuple(p for p in values.get("in", "").split(",") if p)
    bad_options = set(values) - {"need", "in"} or len(values) != len(options)
    misplaced = "dated" in plain and "file" not in proofs
    if unknown or bad_options or misplaced or len(proofs) != 1 or (proofs[0] == "file") != bool(prefixes):
        raise UnusableInput(f"разметка пункта {code} не читается: {rest}")
    return Item(code, stage, proofs[0], values.get("need", ""), prefixes, frozenset(plain) & FLAGS)


def load_checklist(skill):
    """Return the items and the hash of the checklist section."""
    lines = skill.read_text(encoding="utf-8").splitlines()
    if lines.count(SECTION) != 1:
        raise UnusableInput(f"в {skill} нет единственного раздела «{SECTION}»")
    start = lines.index(SECTION) + 1
    end = next((i for i in range(start, len(lines)) if lines[i].startswith("## ")), len(lines))
    section = lines[start:end]
    items = [parse_marker(line) for line in section if CHECKBOX.match(line)]
    codes = [item.code for item in items]
    repeated = sorted({code for code in codes if codes.count(code) > 1})
    if not items or repeated:
        raise UnusableInput(f"чек-лист пуст или коды повторяются: {', '.join(repeated)}")
    return items, hashlib.sha256("\n".join(section).encode()).hexdigest()


def unique_keys(pairs):
    keys = [key for key, _ in pairs]
    repeated = {key for key in keys if keys.count(key) > 1}
    if repeated:
        raise UnusableInput(f"в файле свидетельств повторяются поля: {', '.join(sorted(repeated))}")
    return dict(pairs)


def load_evidence(path):
    data = json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=unique_keys)
    if not isinstance(data, dict) or data.get("schema") != SCHEMA:
        raise UnusableInput(f"файл свидетельств не версии {SCHEMA}")
    if not isinstance(data.get("items"), dict) or not isinstance(data.get("remarks"), list):
        raise UnusableInput("в файле свидетельств нет списков items и remarks")
    if not all(isinstance(entry, dict) for entry in [*data["items"].values(), *data["remarks"]]):
        raise UnusableInput("запись в items или remarks не является объектом")
    return data


def git(repo, *args):
    return subprocess.run(["git", "-C", str(repo), *args], capture_output=True, text=True, check=False)


def head_of(repo):
    result = git(repo, "rev-parse", "HEAD")
    if result.returncode:
        raise UnusableInput(f"не читается HEAD копии дня: {result.stderr.strip()}")
    return result.stdout.strip()


def text_of(entry, field):
    value = entry.get(field)
    return value.strip() if isinstance(value, str) else ""


def binding_problems(data, repo, date, checklist_hash):
    problems = []
    if data.get("close_date") != date:
        problems.append(f"свидетельства собраны за {data.get('close_date')}, закрывается {date}")
    if data.get("checklist_sha256") != checklist_hash:
        problems.append("чек-лист изменился после сверки")
    if data.get("commit") != head_of(repo):
        problems.append("после сверки в копии дня появился другой коммит, нужна новая сверка")
    status = git(repo, "status", "--porcelain", "--untracked-files=all")
    if status.returncode or status.stdout.strip():
        problems.append("в копии дня есть незакоммиченные изменения")
    verifier = data.get("verifier")
    if not isinstance(verifier, dict) or not text_of(verifier, "agent") or not text_of(verifier, "run"):
        problems.append("не указан проверяющий (agent и run)")
    return problems


def waiver_problem(entry, date):
    """A waiver is the pilot's decision: words, reason and a deadline."""
    missing = [f for f in ("pilot_words", "reason", "until") if not text_of(entry, f)]
    if missing:
        return f"исключение без полей: {', '.join(missing)}"
    try:
        until = datetime.date.fromisoformat(text_of(entry, "until"))
    except ValueError:
        return "срок исключения не дата ГГГГ-ММ-ДД"
    if until <= datetime.date.fromisoformat(date):
        return "срок исключения должен быть позже закрываемого дня"
    return ""


def fragment_problem(item, entry, read_source):
    path, fragment = text_of(entry, "path"), text_of(entry, "contains")
    if not path or len(fragment) < MIN_FRAGMENT:
        return f"нет пути или дословного фрагмента (от {MIN_FRAGMENT} знаков)"
    if item.need not in fragment:
        return f"фрагмент не содержит обязательного «{item.need}»"
    content = read_source(path)
    if content is None:
        return f"не читается {path}"
    return "" if fragment in content else f"фрагмента нет в {path}"


def names_date(text, date):
    """The spellings used in day results: 2026-12-28, 28.12, 28.12.2026 and «28 декабря»."""
    year, month, day = date.split("-")
    numeric = rf"0?{int(day)}\.{month}(?:\.{year}|(?!\.?\d))"
    spellings = rf"{date}|{numeric}|0?{int(day)} {MONTHS[int(month) - 1]}"
    return re.search(rf"(?<![\d.])(?:{spellings})(?!\d)", text) is not None


def file_problem(item, entry, args, commit):
    path = text_of(entry, "path")
    if not path.startswith(item.prefixes):
        return f"путь должен начинаться с {' или '.join(item.prefixes)}"
    # A weekly file is named after its Monday, so only the fragment can name the day.
    name = "" if Path(path).name.startswith("Week") else Path(path).name
    if "dated" in item.flags and not (names_date(name, args.date) or names_date(text_of(entry, "contains"), args.date)):
        return f"ни имя файла дня, ни фрагмент не называют дату {args.date}"

    def read_source(path):
        shown = git(args.repo, "show", f"{commit}:{path}")
        return None if shown.returncode else shown.stdout

    return fragment_problem(item, entry, read_source)


def log_problem(item, entry, date):
    year, month, _ = date.split("-")
    expected = ("day", year, month, f"day-{date}.yaml")
    if Path(text_of(entry, "path")).parts[-4:] != expected:
        return f"нужен журнал дня {'/'.join(expected)}"

    def read_source(path):
        source = Path(path).expanduser()
        if not source.is_absolute() or not source.is_file():
            return None
        try:
            return source.read_text(encoding="utf-8")
        except (OSError, UnicodeDecodeError):
            return None  # reported by the caller as an unreadable source

    return fragment_problem(item, entry, read_source)


def judgement_problem(entry):
    if not text_of(entry, "source"):
        return "не сказано, что проверяющий смотрел (source)"
    if len(text_of(entry, "observation")) < MIN_OBSERVATION:
        return f"не сказано, что он увидел (observation, от {MIN_OBSERVATION} знаков)"
    return ""


def pass_problem(item, entry, args, commit):
    if item.proof == "file":
        return file_problem(item, entry, args, commit)
    if item.proof == "log":
        return log_problem(item, entry, args.date)
    if item.proof == "delivery":
        return "" if args.delivery_confirmed else "доставка коммита не подтверждена"
    return judgement_problem(entry)


def skip_problem(entry):
    if not text_of(entry, "owner"):
        return "пропуск без владельца (owner)"
    if not text_of(entry, "source"):
        return "пропуск без источника сбоя (source)"
    return ""


def item_problem(item, entry, args, commit):
    if entry is None:
        return "нет вердикта"
    verdict = entry.get("verdict")
    if verdict == "pass":
        return pass_problem(item, entry, args, commit)
    if verdict == "waived":
        if item.proof == "delivery":
            return "доставку нельзя заменить исключением"
        return waiver_problem(entry, args.date)
    if verdict in ("na", "skip"):
        if verdict not in item.flags:
            return f"для этого пункта ответ «{verdict}» не разрешён"
        if not text_of(entry, "reason"):
            return f"ответ «{verdict}» без причины"
        if verdict == "skip":
            return skip_problem(entry)
        return ""
    if verdict == "fail":
        return f"не выполнено: {text_of(entry, 'reason') or 'причина не указана'}"
    return "нет вердикта"


def remark_problem(remark, date):
    status = remark.get("status")
    if status == "fixed":
        return "" if text_of(remark, "evidence") else "исправление без свидетельства"
    if status == "waived":
        return waiver_problem(remark, date)
    return "замечание проверяющего открыто"


def check(args):
    items, checklist_hash = load_checklist(args.skill)
    data = load_evidence(args.evidence)
    answers = data["items"]
    problems = binding_problems(data, args.repo, args.date, checklist_hash)
    unknown = sorted(set(answers) - {item.code for item in items})
    problems += [f"{code}: такого пункта в чек-листе нет" for code in unknown]
    due = [item for item in items if args.phase == "all" or item.stage == "before"]
    exceptions = []
    for item in due:
        entry = answers.get(item.code)
        problem = item_problem(item, entry, args, data.get("commit"))
        if problem and "info" in item.flags:
            print(f"справочно, не блокирует: {item.code}: {problem}")
        elif problem:
            problems.append(f"{item.code}: {problem}")
        elif entry["verdict"] in ("waived", "skip"):
            exceptions.append(f"{item.code}: {text_of(entry, 'reason')}")
    for number, remark in enumerate(data["remarks"], 1):
        label = f"замечание {number} ({text_of(remark, 'text')[:80] or 'без текста'})"
        problem = remark_problem(remark, args.date)
        if problem:
            problems.append(f"{label}: {problem}")
        elif remark["status"] == "waived":
            exceptions.append(f"{label}: {text_of(remark, 'reason')}")

    for line in exceptions:
        print(f"исключение: {line}")
    if problems:
        print(f"НЕ ЗАКРЫТО, пробелов: {len(problems)}")
        for line in problems:
            print(f"  - {line}")
        return 1
    later = len(items) - len(due)
    print(f"свидетельства полны: пунктов {len(due)}" + (f", после отправки ещё {later}" if later else ""))
    return 0


def init(args):
    items, checklist_hash = load_checklist(args.skill)
    binding = {"close_date": args.date, "checklist_sha256": checklist_hash, "commit": head_of(args.repo)}
    if args.out.exists():
        try:
            present = load_evidence(args.out)
        except (UnusableInput, ValueError, RecursionError) as error:
            raise UnusableInput(f"{args.out} повреждён ({error}): исправить его или удалить и начать сверку заново") from error
        if all(present.get(key) == value for key, value in binding.items()):
            print(f"сверка этого коммита уже начата, файл сохранён: {args.out}")
            return 0
    template = {
        "schema": SCHEMA,
        **binding,
        "verifier": {"agent": "", "run": ""},
        "items": {item.code: {"verdict": None} for item in items},
        "remarks": [],
    }
    args.out.parent.mkdir(parents=True, exist_ok=True)
    draft = args.out.with_name(args.out.name + ".tmp")
    draft.write_text(json.dumps(template, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    os.replace(draft, args.out)
    print(f"создан файл свидетельств: {args.out}")
    return 0


def iso_date(value):
    return datetime.date.fromisoformat(value).isoformat()


def parse_args(argv):
    parser = argparse.ArgumentParser(description="Проверка свидетельств закрытия дня")
    commands = parser.add_subparsers(dest="command", required=True)
    for name, handler in (("init", init), ("check", check)):
        command = commands.add_parser(name)
        command.set_defaults(handler=handler)
        command.add_argument("--skill", type=Path, required=True)
        command.add_argument("--repo", type=Path, required=True)
        command.add_argument("--date", type=iso_date, required=True)
        if name == "init":
            command.add_argument("--out", type=Path, required=True)
        if name == "check":
            command.add_argument("--evidence", type=Path, required=True)
            command.add_argument("--phase", choices=("before", "all"), required=True)
            command.add_argument("--delivery-confirmed", action="store_true")
    return parser.parse_args(argv)


def main(argv=None):
    args = parse_args(argv)
    try:
        return args.handler(args)
    except (UnusableInput, OSError, ValueError, RecursionError) as error:
        print(f"day-close-evidence: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
