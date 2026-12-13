#!/usr/bin/env python3
"""wp-clerk.py -- the WP Clerk (role DP.ROLE.133, promise DP.SC.241), observation slice.

The session agent hands over a handoff note at session close; this program checks
that every open item of the session's phases got a place, and prints what it would
write into the card.  It never writes the card in this slice: the pilot switches it to
writing by a separate word (WP-561 Ф115, plan step 5).

Note format: JSON (a JSON file is also valid YAML).  The gate runs stdlib-only, so a
hand-rolled YAML parser is ruled out (DP.M.580).  Form and known limits of this slice:
DS-my-strategy inbox/WP-561/F115-delo-proizvoditel-rp-2026-12-13.md, sections 8 and 13.

Item line grammar in «Осталось»: the first «Д-N» on a line is the item; its phase is the
first «ФN» on the line that is not part of a foreign WP reference («РП-484 Ф285»,
«WP-484/Ф285»), else the phase of the nearest «### ФN» heading above it.  Struck-out
lines (~~…~~) are closed items.

Usage:
  wp-clerk.py check --note NOTE.json --card WP-N.md [--baseline-card WP-N.md]
                    [--inbox INBOX.md] [--log FILE.jsonl]

Exit codes: 0 accepted · 1 refused (refusals printed) · 2 usage or unreadable input.
"""
from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "lib"))
import phase_status  # noqa: E402

NOTE_VERSION = 1
REQUIRED = ("version", "wp", "session", "baseline", "phases", "journal", "next_step",
            "carried", "items", "learned", "budget_add")
OUTCOMES = {"open", "wait", "pilot", "done", "dropped"}
DEADLINE_OPS = {"add", "move", "drop"}
ITEM_ID_RE = re.compile(r"^(Д-\d+|н\d+)$")
CARD_ITEM_RE = re.compile(r"\bД-(\d+)\b")
MAIL_ID_RE = re.compile(r"^И-\d+$")
DATE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")
BUDGET_RE = re.compile(r"^\d+(?:[.,]\d+)?h$")
INBOX_ENTRY_RE = re.compile(r"^##\s+(И-\d+)\b", re.MULTILINE)
WP_RE = re.compile(r"^WP-(\d+)$")
CARD_WP_RE = re.compile(r"^wp:\s*[\"']?(\d+)[\"']?\s*(?:#.*)?$")
OSTALOS_RE = re.compile(r"^##\s+Осталось\b.*$", re.MULTILINE)
LEVEL2_RE = re.compile(r"^##\s", re.MULTILINE)
FOREIGN_PHASE_RE = re.compile(r"(?:РП|WP)-\d+\s*[/ ·:]\s*" + phase_status.PHASE_ID)
PHASE_ON_LINE_RE = re.compile(r"(?<![\w/])(" + phase_status.PHASE_ID + r")\b")
PHASE_HEADING_RE = re.compile(r"^#{3,}\s+(" + phase_status.PHASE_ID + r")\b")
STRUCK_RE = re.compile(r"~~[^~]*~~")


class Verdict:
    """Collects refusals (block acceptance) and notes (do not)."""

    def __init__(self) -> None:
        self.refusals: list[str] = []
        self.notes: list[str] = []

    def refuse(self, text: str) -> None:
        self.refusals.append(text)

    def note(self, text: str) -> None:
        self.notes.append(text)


# --- card reading -------------------------------------------------------------------

def git_blob_oid(data: bytes) -> str:
    """The id git gives this content, so the note's baseline can be compared with baseline_card_oid."""
    return hashlib.sha1(b"blob %d\0" % len(data) + data).hexdigest()


def ostalos_sections(card_text: str) -> list[str]:
    """Bodies of every «## Осталось…» section (heading tail, trailing spaces and CRLF tolerated)."""
    text = card_text.replace("\r\n", "\n")
    bodies = []
    for heading in OSTALOS_RE.finditer(text):
        nxt = LEVEL2_RE.search(text, heading.end() + 1)
        bodies.append(text[heading.end(): nxt.start() if nxt else len(text)])
    return bodies


def line_phase(line: str) -> str | None:
    own = PHASE_ON_LINE_RE.search(FOREIGN_PHASE_RE.sub(" ", line))
    return own.group(1) if own else None


def card_items(card_text: str) -> dict[str, str | None]:
    """Open items of «Осталось»: item id -> its phase (None when neither line nor heading names one)."""
    items: dict[str, str | None] = {}
    for body in ostalos_sections(card_text):
        heading_phase = None
        for line in body.splitlines():
            heading = PHASE_HEADING_RE.match(line)
            if heading:
                heading_phase = heading.group(1)
                continue
            item = CARD_ITEM_RE.search(STRUCK_RE.sub(" ", line))
            if item:
                items.setdefault(f"Д-{item.group(1)}", line_phase(line) or heading_phase)
    return items


def card_wp(card_text: str) -> str | None:
    for line in phase_status.frontmatter_lines(card_text):
        match = CARD_WP_RE.match(line)
        if match:
            return f"WP-{match.group(1)}"
    return None


# --- note shape -------------------------------------------------------------------------

def is_iso_date(value: object) -> bool:
    if not isinstance(value, str) or not DATE_RE.match(value):
        return False
    try:
        dt.date.fromisoformat(value)
    except ValueError:
        return False
    return True


def text_value(value: object) -> bool:
    return isinstance(value, str) and bool(value.strip())


def object_list(note: dict, key: str, v: Verdict) -> list[dict]:
    """The list of objects under key; a wrong type is a refusal, never silently an empty list."""
    if key not in note:
        return []
    value = note[key]
    if not isinstance(value, list) or not all(isinstance(x, dict) for x in value):
        v.refuse(f"{key}: нужен список объектов, а пришло {type(value).__name__}")
        return []
    return value


def check_header(note: dict, wp_from_card: str | None, v: Verdict) -> None:
    missing = [key for key in REQUIRED if key not in note]
    if missing:
        v.refuse("нет обязательных полей: " + ", ".join(missing))
    version = note.get("version")
    if type(version) is not int or version != NOTE_VERSION:
        v.refuse(f"версия записки {version!r}, программа понимает {NOTE_VERSION}")
    wp = note.get("wp")
    if not isinstance(wp, str) or not WP_RE.match(wp):
        v.refuse(f"РП «{wp}» не вида WP-N")
    elif wp_from_card is None:
        v.note("в шапке карточки нет поля wp: сверка РП записки с карточкой не проводилась")
    elif wp != wp_from_card:
        v.refuse(f"записка про {wp}, а карточка про {wp_from_card}")
    for key in ("session", "journal", "next_step"):
        value = note.get(key)
        if key in note and (not text_value(value) or "\n" in value):
            v.refuse(f"{key}: нужна одна непустая строка")
    budget = note.get("budget_add")
    if "budget_add" in note and not (isinstance(budget, str) and BUDGET_RE.match(budget)):
        v.refuse(f"budget_add «{budget}» не вида «3h» или «1.5h»")
    learned = note.get("learned")
    if "learned" in note and not (learned == "нет" or (isinstance(learned, list) and learned and all(
            isinstance(x, dict) and text_value(x.get("text")) and text_value(x.get("route")) for x in learned))):
        v.refuse("learned: нужен список {text, route} или явное «нет»")


def session_phases(note: dict, card_phases: dict[str, str], v: Verdict) -> list[str]:
    value = note.get("phases")
    if "phases" in note and (not isinstance(value, list) or not value or not all(isinstance(x, str) for x in value)):
        v.refuse("phases: нужен непустой список фаз вида ФN")
        return []
    phases = value or []
    for phase in phases:
        if phase not in card_phases:
            v.refuse(f"фазы {phase} нет в шапке карточки")
    return phases


def check_item(item: dict, where: str, card_phases: dict, mail_ids: set[str] | None, v: Verdict) -> str | None:
    """Validate one item of carried/items; return its id when it is well-formed."""
    item_id = item.get("id")
    if not isinstance(item_id, str) or not ITEM_ID_RE.match(item_id):
        v.refuse(f"{where}: номер пункта «{item_id}» не вида Д-N или нN")
        item_id = None
    label = f"{where} {item_id or '?'}"
    outcome = item.get("outcome")
    if not isinstance(outcome, str) or outcome not in OUTCOMES:
        v.refuse(f"{label}: исход «{outcome}» не из списка {sorted(OUTCOMES)}")
        return item_id
    requirements = {
        "open": [("who", text_value(item.get("who")), "нет исполнителя (who)"),
                 ("due", is_iso_date(item.get("due")) or text_value(item.get("condition")),
                  "нет срока (due, ГГГГ-ММ-ДД) или условия (condition)")],
        "wait": [("review", is_iso_date(item.get("review")), "нет даты пересмотра (review, ГГГГ-ММ-ДД)")],
        "done": [("evidence", text_value(item.get("evidence")), "нет свидетельства (evidence)")],
        "dropped": [("reason", text_value(item.get("reason")), "нет причины (reason)")],
        "pilot": [],
    }
    for _, ok, message in requirements[outcome]:
        if not ok:
            v.refuse(f"{label}: {message}")
    if where == "items" and not text_value(item.get("what")):
        v.refuse(f"{label}: у нового пункта нет описания (what)")
    if "due" in item and not is_iso_date(item["due"]):
        v.refuse(f"{label}: срок due «{item['due']}» не дата ГГГГ-ММ-ДД")
    if "phase" in item and (not isinstance(item["phase"], str) or item["phase"] not in card_phases):
        v.refuse(f"{label}: фазы {item['phase']} нет в шапке карточки")
    if "mail" in item and mail_ids is not None and (not isinstance(item["mail"], str) or item["mail"] not in mail_ids):
        v.refuse(f"{label}: письма {item['mail']} нет в ящике РП")
    return item_id


def check_items(note, baseline, card_phases, phases, mail_ids, v) -> tuple[list[dict], list[dict]]:
    carried = object_list(note, "carried", v)
    items = object_list(note, "items", v)
    carried_ids = [i for i in (check_item(x, "carried", card_phases, mail_ids, v) for x in carried) if i]
    new_ids = [i for i in (check_item(x, "items", card_phases, mail_ids, v) for x in items) if i]
    for item_id in sorted({i for i in carried_ids + new_ids if (carried_ids + new_ids).count(i) > 1}):
        v.refuse(f"пункт {item_id} назван в записке больше одного раза")
    for item_id in new_ids:
        if not item_id.startswith("н"):
            v.refuse(f"items {item_id}: новый пункт помечается нN, постоянный номер выдаёт программа")
    for item_id in carried_ids:
        if not item_id.startswith("Д-"):
            v.refuse(f"carried {item_id}: перенос — только для дел карточки (Д-N); новое — в items")
        elif baseline is not None and item_id not in baseline:
            v.refuse(f"carried {item_id}: такого открытого дела нет в «Осталось» на открытии")
        elif baseline is not None and baseline[item_id] not in (None, *phases):
            v.note(f"carried {item_id}: дело фазы {baseline[item_id]}, не этой сессии — сессии той фазы это увидят")
    if baseline is not None:
        own = {i for i, phase in baseline.items() if phase is None or phase in phases}
        for item_id in sorted(own - set(carried_ids), key=lambda s: int(s[2:])):
            v.refuse(f"дело {item_id} из «Осталось» на открытии осталось без исхода (нет в carried)")
    return carried, items


def check_phase_actions(note, card_phases, phases, v) -> None:
    """Every session phase that stays open needs a next action or a deferral condition."""
    changes = {}
    for change in object_list(note, "phase_changes", v):
        phase, fields = change.get("phase"), change.get("set")
        if not isinstance(phase, str) or phase not in phases:
            v.refuse(f"phase_changes: фаза {phase!r} не из фаз сессии {phases}")
        elif not isinstance(fields, dict):
            v.refuse(f"phase_changes {phase}: set должен быть объектом")
        else:
            changes[phase] = fields
    for phase in phases:
        fields = changes.get(phase, {})
        status = fields.get("status", card_phases.get(phase))
        kind = phase_status.classify(status)
        if kind == "unknown":
            v.refuse(f"фаза {phase}: статус «{status}» неизвестен")
        elif kind in ("open", "parked") and not (text_value(fields.get("next_action")) or text_value(fields.get("deferred_until"))):
            v.refuse(f"фаза {phase} остаётся {'открытой' if kind == 'open' else 'отложенной'} ({status}) "
                     "без следующего действия (next_action) или условия «отложено до» (deferred_until)")


def check_mail_and_deadlines(note, card_phases, mail_ids, v) -> None:
    for entry in object_list(note, "mail", v):
        mail_id = entry.get("id")
        if not isinstance(mail_id, str) or not MAIL_ID_RE.match(mail_id):
            v.refuse(f"mail: номер письма «{mail_id}» не вида И-N")
        elif mail_ids is not None and mail_id not in mail_ids:
            v.refuse(f"mail {mail_id}: такого письма нет в ящике РП")
        elif not text_value(entry.get("place")):
            v.refuse(f"mail {mail_id}: не сказано, куда положен итог письма (place)")
    for op in object_list(note, "deadlines", v):
        if op.get("op") not in DEADLINE_OPS:
            v.refuse(f"deadlines: действие «{op.get('op')}» не из {sorted(DEADLINE_OPS)}")
        if ("date" in op or op.get("op") in ("add", "move")) and not is_iso_date(op.get("date")):
            v.refuse(f"deadlines: дата «{op.get('date')}» не ГГГГ-ММ-ДД")
        if "phase" in op and (not isinstance(op["phase"], str) or op["phase"] not in card_phases):
            v.refuse(f"deadlines: фазы {op['phase']} нет в шапке карточки")


def check_note(note: dict, card_text: str, baseline_bytes: bytes | None,
               inbox_text: str | None) -> tuple[Verdict, list[str]]:
    v = Verdict()
    card_phases = phase_status.parse_phases(phase_status.frontmatter_lines(card_text)) or {}
    mail_ids = set(INBOX_ENTRY_RE.findall(inbox_text)) if inbox_text is not None else None
    check_header(note, card_wp(card_text), v)
    phases = session_phases(note, card_phases, v)

    baseline = None
    if baseline_bytes is None:
        v.note("карточка на открытии не передана (--baseline-card): полнота переноса не проверялась")
    else:
        if note.get("baseline") != git_blob_oid(baseline_bytes):
            v.refuse("отпечаток baseline не совпадает с карточкой на открытии сессии: записка от другой версии карточки")
        baseline_text = baseline_bytes.decode("utf-8", "replace")
        sections = ostalos_sections(baseline_text)
        if not sections:
            v.note("в карточке на открытии нет раздела «Осталось»: полнота переноса не проверялась")
        else:
            if len(sections) > 1:
                v.note(f"в карточке на открытии разделов «Осталось»: {len(sections)}; дела собраны из всех")
            baseline = card_items(baseline_text)
            if not baseline:
                v.note("в «Осталось» нет дел вида Д-N (старый формат): полнота переноса не проверялась")

    carried, items = check_items(note, baseline, card_phases, phases, mail_ids, v)
    check_phase_actions(note, card_phases, phases, v)
    check_mail_and_deadlines(note, card_phases, mail_ids, v)
    return v, would_write(note, carried, items) if not v.refusals else []


def would_write(note: dict, carried: list[dict], items: list[dict]) -> list[str]:
    """Plain-language list of the card changes the clerk would make (observation output)."""
    plan = []
    to_archive = [x["id"] for x in carried if x.get("outcome") in {"done", "dropped"}]
    if to_archive:
        plan.append("в архив: " + ", ".join(to_archive))
    staying = [x["id"] for x in carried + items if x.get("outcome") in {"open", "wait", "pilot"}]
    if staying:
        plan.append("в «Осталось»: " + ", ".join(staying) + " (новым нN — постоянные номера Д-N)")
    plan.append(f"«Следующий шаг»: {note['next_step']}")
    for change in note.get("phase_changes", []):
        plan.append(f"фаза {change['phase']}: {json.dumps(change['set'], ensure_ascii=False)}")
    for entry in note.get("mail", []):
        plan.append(f"письмо {entry['id']} → {entry['place']}")
    for op in note.get("deadlines", []):
        plan.append(f"срок {op['op']}: {op.get('date', '')} {op.get('phase', '')} {op.get('action', '')}".rstrip())
    plan.append(f"журнал: {note['journal']}; часы +{note['budget_add']}")
    return plan


# --- command line ----------------------------------------------------------------------

class UsageError(Exception):
    """An input the program cannot read: exit code 2, never a refusal."""


def read_text(path: str, what: str, *, strict: bool = True) -> str:
    """File text; an unreadable file stops the run with exit code 2, never looks like a refusal."""
    try:
        data = Path(path).read_bytes()
        return data.decode("utf-8") if strict else data.decode("utf-8", "replace")
    except (OSError, UnicodeDecodeError) as error:
        raise UsageError(f"не прочитать {what} {path}: {error}") from error


def run_check(args: argparse.Namespace) -> int:
    try:
        note = json.loads(read_text(args.note, "записку"))
        card_text = read_text(args.card, "карточку")
        inbox_text = read_text(args.inbox, "ящик") if args.inbox else None
        baseline = Path(args.baseline_card).read_bytes() if args.baseline_card else None
    except json.JSONDecodeError as error:
        print(f"wp-clerk: записка не читается как JSON: {error}", file=sys.stderr)
        return 2
    except (UsageError, OSError) as error:
        print(f"wp-clerk: {error}", file=sys.stderr)
        return 2
    if not isinstance(note, dict):
        print("wp-clerk: записка должна быть объектом JSON", file=sys.stderr)
        return 2

    verdict, plan = check_note(note, card_text, baseline, inbox_text)
    accepted = not verdict.refusals
    print(("Записка принята." if accepted else f"Записка не принята, отказов: {len(verdict.refusals)}.")
          + " Режим наблюдения: карточка не меняется.")
    for prefix, lines in (("отказ", verdict.refusals), ("заметка", verdict.notes), ("записал бы", plan)):
        for line in lines:
            print(f"  {prefix}: {line}")
    if args.log:
        record = {"at": dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds"), "accepted": accepted,
                  "mode": "observe", "wp": note.get("wp"), "session": note.get("session"),
                  "refusals": verdict.refusals, "notes": verdict.notes, "would_write": plan}
        try:
            with open(args.log, "a", encoding="utf-8") as log:
                log.write(json.dumps(record, ensure_ascii=False) + "\n")
        except OSError as error:
            print(f"wp-clerk: журнал наблюдения не записан ({args.log}): {error}", file=sys.stderr)
            return 2
    return 0 if accepted else 1


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(prog="wp-clerk.py", description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="command", required=True)
    check = sub.add_parser("check", help="проверить передаточную записку (наблюдение, карточку не меняет)")
    check.add_argument("--note", required=True)
    check.add_argument("--card", required=True)
    check.add_argument("--baseline-card")
    check.add_argument("--inbox")
    check.add_argument("--log")
    return run_check(parser.parse_args(argv))


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
