#!/usr/bin/env python3
"""wp-clerk.py -- the WP Clerk (role DP.ROLE.133, promise DP.SC.241), observation slice.

The session agent hands over a handoff note at session close; this program checks
that every open item of the session's phases got a place, and prints what it would
write into the card.  It never writes the card in this slice: the pilot switches it to
writing by a separate word (WP-561 Ф115, plan step 5).

Note format: JSON (a JSON file is also valid YAML).  The gate runs stdlib-only, so a
hand-rolled YAML parser is ruled out (DP.M.580).  Form and known limits of this slice:
DS-my-strategy inbox/WP-561/F115-delo-proizvoditel-rp-2026-12-13.md, sections 8 and 13.

Item line grammar in «Осталось»: a list line (starting with «-» or «*») holds an item;
the first «Д-N» on it is the item (a prose line may mention another WP's cases, live
WP-561 card 15.12); its phase is the
first «ФN» on the line that is not part of a foreign WP reference («РП-484 Ф285»,
«WP-484/Ф285»), else the phase of the nearest «### ФN» heading above it.  Struck-out
lines (~~…~~) are closed items.

Usage:
  wp-clerk.py check --note NOTE.json --card WP-N.md [--baseline-card WP-N.md]
                    [--inbox INBOX.md] [--log FILE.jsonl]
      exit codes: 0 accepted · 1 refused (refusals printed) · 2 usage or unreadable input.
  wp-clerk.py observe-close --sem SEM --orz ORZ.md --iwe-root DIR --gov-repo NAME --log FILE.jsonl
      called by session-guard.sh close; the note is <ORZ>.handoff.json; always exits 0.
"""
from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import os
import re
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "lib"))
import phase_status  # noqa: E402

NOTE_VERSION = 2
# Version 1 notes (13-15.12) stay readable: they lack pilot_line, the last «Дальше» line.
NOTE_VERSIONS = (1, 2)
REQUIRED = ("version", "wp", "session", "baseline", "phases", "journal", "next_step",
            "carried", "items", "learned", "budget_add")
REQUIRED_SINCE_V2 = ("pilot_line",)
PILOT_LINE_PREFIX = "Дальше:"
# Rule 6 of the pilot style pack: done work is «вы: решить, что дальше - …»; it asks no choice.
DONE_WORK_RE = re.compile(r"^вы\s*:\s*решить,\s*что\s+дальше\b", re.IGNORECASE)
PILOT_MOVE_RE = re.compile(r"^вы\b", re.IGNORECASE)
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
CARD_PHASE_HEADING_RE = re.compile(r"^#{2,}\s+(" + phase_status.PHASE_ID + r")\b", re.MULTILINE)
STRUCK_RE = re.compile(r"~~[^~]*~~")
LIST_LINE_RE = re.compile(r"^\s*[-*]\s")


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
            item = LIST_LINE_RE.match(line) and CARD_ITEM_RE.search(STRUCK_RE.sub(" ", line))
            if item:
                items.setdefault(f"Д-{item.group(1)}", line_phase(line) or heading_phase)
    return items


class CardPhases:
    """The card's phases: its header map, or — when the header has none — its phase headings.

    86 of 147 live cards (14.12) have no `phases:` map in the header; the pilot
    decided 14.12 that such a card is checked against its phase headings with a
    note, not refused, so cards can be cleaned one at a time without settling
    every phase first. A phase found nowhere is still refused.
    """

    def __init__(self, card_text: str):
        header = phase_status.parse_phases(phase_status.frontmatter_lines(card_text))
        # {} = a `phases:` key with no readable ФN id (WP-384 `f1:`, WP-389 `- id: F2`):
        # phase_status asks callers to treat it as unreadable and fall back to headings.
        self.from_headings = not header
        self.statuses = header if header else dict.fromkeys(CARD_PHASE_HEADING_RE.findall(card_text))

    def __contains__(self, phase: object) -> bool:
        return phase in self.statuses

    def status(self, phase: str) -> str | None:
        return self.statuses.get(phase)

    def absent(self, phase: object) -> str:
        """Refusal text for a phase the card does not have."""
        where = "ни в шапке, ни в заголовках карточки" if self.from_headings else "в шапке карточки"
        return f"фазы {phase} нет {where}"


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


def pilot_line_problems(note: dict) -> list[str]:
    """Why the note's pilot_line cannot travel to the next session (WP-561 Ф115 §19), [] when it can.

    pilot_line is the «Дальше» line the agent shows the pilot last, written into the note
    first.  When the line hands the pilot a move other than "decide what's next" after done
    work, the choice must also be an item with outcome pilot marked in_pilot_line: a line
    alone was lost twice on 14.12 (WP-561, WP-589).  Shared by the close and the Stop gate.
    """
    problems = []
    line = note.get("pilot_line")
    if not text_value(line) or "\n" in line:
        return ["pilot_line: нужна одна непустая строка «Дальше: …» — та, что будет последней в ответе пилоту"]
    if not line.startswith(PILOT_LINE_PREFIX):
        problems.append(f"pilot_line: строка должна начинаться с «{PILOT_LINE_PREFIX}»")
    items = [x for key in ("carried", "items") for x in (note.get(key) or []) if isinstance(x, dict)]
    marked = [x for x in items if x.get("in_pilot_line") is True]
    problems += [f"{x.get('id', '?')}: in_pilot_line только у дела с исходом pilot"
                 for x in marked if x.get("outcome") != "pilot"]
    body = line[len(PILOT_LINE_PREFIX):].strip() if line.startswith(PILOT_LINE_PREFIX) else line.strip()
    if PILOT_MOVE_RE.match(body) and not DONE_WORK_RE.match(body) and not any(
            x.get("outcome") == "pilot" for x in marked):
        problems.append("в строке «Дальше» ход пилота, а в записке нет его дела: "
                        "добавь дело с outcome pilot и in_pilot_line: true")
    resolved = note.get("pilot_resolved")
    if "pilot_resolved" in note and not (isinstance(resolved, list) and all(text_value(x) for x in resolved)):
        problems.append("pilot_resolved: нужен список непустых строк — дел пилота, решённых в этой сессии")
    return problems


def check_header(note: dict, wp_from_card: str | None, v: Verdict) -> None:
    version = note.get("version")
    required = REQUIRED + (REQUIRED_SINCE_V2 if version == 2 else ())
    missing = [key for key in required if key not in note]
    if missing:
        v.refuse("нет обязательных полей: " + ", ".join(missing))
    if type(version) is not int or version not in NOTE_VERSIONS:
        v.refuse(f"версия записки {version!r}, программа понимает {', '.join(map(str, NOTE_VERSIONS))}")
    elif version == 1:
        v.note("записка версии 1: строки «Дальше» (pilot_line) нет, следующая сессия её не увидит")
    else:
        for problem in pilot_line_problems(note):
            v.refuse(problem)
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


def session_phases(note: dict, card_phases: CardPhases, v: Verdict) -> list[str]:
    value = note.get("phases")
    if "phases" in note and (not isinstance(value, list) or not value or not all(isinstance(x, str) for x in value)):
        v.refuse("phases: нужен непустой список фаз вида ФN")
        return []
    phases = value or []
    for phase in phases:
        if phase not in card_phases:
            v.refuse(card_phases.absent(phase))
    return phases


def check_item(item: dict, where: str, card_phases: CardPhases, mail_ids: set[str] | None, v: Verdict) -> str | None:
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
        v.refuse(f"{label}: {card_phases.absent(item['phase'])}")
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
        status = fields.get("status", card_phases.status(phase))
        if status is None and card_phases.from_headings:
            if not (text_value(fields.get("next_action")) or text_value(fields.get("deferred_until"))):
                v.note(f"фаза {phase}: статус в шапке не записан; если она открыта, нужен next_action или deferred_until")
            continue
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
        if not isinstance(op.get("op"), str) or op.get("op") not in DEADLINE_OPS:
            v.refuse(f"deadlines: действие «{op.get('op')}» не из {sorted(DEADLINE_OPS)}")
        if ("date" in op or op.get("op") in ("add", "move")) and not is_iso_date(op.get("date")):
            v.refuse(f"deadlines: дата «{op.get('date')}» не ГГГГ-ММ-ДД")
        if "phase" in op and (not isinstance(op["phase"], str) or op["phase"] not in card_phases):
            v.refuse(f"deadlines: {card_phases.absent(op['phase'])}")


def check_note(note: dict, card_text: str, baseline_bytes: bytes | None,
               inbox_text: str | None) -> tuple[Verdict, list[str]]:
    v = Verdict()
    card_phases = CardPhases(card_text)
    mail_ids = set(INBOX_ENTRY_RE.findall(inbox_text)) if inbox_text is not None else None
    check_header(note, card_wp(card_text), v)
    if card_phases.from_headings:
        v.note("в шапке карточки нет списка фаз: фазы сверены с заголовками карточки, статусы не проверялись")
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


def load_inputs(note_path: str, card_path: str, baseline_bytes: bytes | None,
                inbox_path: str | None) -> tuple[dict, Verdict, list[str]]:
    """Read the note and the card, run the checks; any unreadable input raises UsageError."""
    try:
        note = json.loads(read_text(note_path, "записку"))
    except json.JSONDecodeError as error:
        raise UsageError(f"записка не читается как JSON: {error}") from error
    if not isinstance(note, dict):
        raise UsageError("записка должна быть объектом JSON")
    card_text = read_text(card_path, "карточку")
    inbox_text = read_text(inbox_path, "ящик") if inbox_path else None
    verdict, plan = check_note(note, card_text, baseline_bytes, inbox_text)
    return note, verdict, plan


LOG_LOOKBACK = 500


def append_log(path: str, record: dict) -> None:
    record = {"at": dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds"), **record}
    Path(path).parent.mkdir(parents=True, exist_ok=True)
    with open(path, "a", encoding="utf-8") as log:
        log.write(json.dumps(record, ensure_ascii=False) + "\n")


def already_logged(path: str, record: dict) -> bool:
    """Is this the same outcome as the latest logged record of the same session?

    A retried close of a session with an unchanged outcome adds nothing to the
    measure (live 13.12 on the server: one session closed three times in nine
    minutes, three identical «без РП» lines). Only the session's latest record
    counts, so refused → accepted → refused logs the last refusal. A log that
    cannot be read or parsed means "not logged": the record is written.
    """
    session = record.get("session")
    if not session:
        return False
    try:
        with open(path, encoding="utf-8", errors="replace") as log:
            lines = log.readlines()[-LOG_LOOKBACK:]
    except OSError:
        return False
    for line in reversed(lines):
        try:
            prior = json.loads(line)
        except ValueError:
            continue
        if isinstance(prior, dict) and prior.get("session") == session:
            return (prior.get("outcome"), prior.get("refusals")) == (record.get("outcome"), record.get("refusals"))
    return False


def verdict_record(note: dict, verdict: Verdict, plan: list[str]) -> dict:
    return {"outcome": "accepted" if not verdict.refusals else "refused", "accepted": not verdict.refusals,
            "mode": "observe", "wp": note.get("wp"), "session": note.get("session"),
            "refusals": verdict.refusals, "notes": verdict.notes, "would_write": plan}


def run_check(args: argparse.Namespace) -> int:
    try:
        baseline = Path(args.baseline_card).read_bytes() if args.baseline_card else None
        note, verdict, plan = load_inputs(args.note, args.card, baseline, args.inbox)
    except (UsageError, OSError) as error:
        print(f"wp-clerk: {error}", file=sys.stderr)
        return 2
    accepted = not verdict.refusals
    print(("Записка принята." if accepted else f"Записка не принята, отказов: {len(verdict.refusals)}.")
          + " Режим наблюдения: карточка не меняется.")
    for prefix, lines in (("отказ", verdict.refusals), ("заметка", verdict.notes), ("записал бы", plan)):
        for line in lines:
            print(f"  {prefix}: {line}")
    if args.log:
        try:
            append_log(args.log, verdict_record(note, verdict, plan))
        except OSError as error:
            print(f"wp-clerk: журнал наблюдения не записан ({args.log}): {error}", file=sys.stderr)
            return 2
    return 0 if accepted else 1


def read_semaphore(path: str) -> dict[str, str]:
    fields = {}
    for line in read_text(path, "отметку сессии").splitlines():
        key, sep, value = line.partition(": ")
        if sep and key and key not in fields:
            fields[key] = value.strip()
    return fields


def baseline_from_git(repo: Path, oid: str | None) -> bytes | None:
    """The card at session open by its blob id; None when git is missing, slow or does not know the id."""
    if not oid:
        return None
    env = {**os.environ, "GIT_NO_LAZY_FETCH": "1"}
    try:
        result = subprocess.run(["git", "-C", str(repo), "cat-file", "blob", oid],
                                capture_output=True, check=False, timeout=10, env=env)
    except (OSError, subprocess.TimeoutExpired):
        return None
    return result.stdout if result.returncode == 0 else None


def observe_close(args: argparse.Namespace) -> dict:
    """Observation run from session close: locate note, card and baseline from the semaphore."""
    sem = read_semaphore(args.sem)
    wp, session = sem.get("wp", ""), sem.get("session_id", "")
    base = {"mode": "observe-close", "wp": wp, "session": session, "agent": sem.get("agent")}
    match = WP_RE.match(wp)
    if not match:
        return {**base, "outcome": "no_wp"}
    candidates = [sem.get("isolated_worktree"), sem.get("governance_worktree")]
    repo = next((Path(c) for c in candidates if c and Path(c).is_dir()), Path(args.iwe_root) / args.gov_repo)
    card = repo / "inbox" / wp / f"{wp}.md"
    note = Path(args.orz).with_suffix(".handoff.json")
    if not card.is_file():
        return {**base, "outcome": "no_card", "card": str(card)}
    if not note.is_file():
        return {**base, "outcome": "note_missing", "note": str(note)}
    baseline = baseline_from_git(repo, sem.get("baseline_card_oid"))
    inbox = card.parent / "INBOX.md"
    note_data, verdict, plan = load_inputs(str(note), str(card), baseline, str(inbox) if inbox.is_file() else None)
    if baseline is None:
        verdict.note("карточка на открытии не найдена по отпечатку из отметки сессии")
    record = verdict_record(note_data, verdict, plan)
    # The semaphore names the session that closed; the note's own claim is kept beside it.
    return {**record, **base, "note_session": record["session"], "note": str(note)}


def run_observe_close(args: argparse.Namespace) -> int:
    """Never stops a close: every outcome, including a broken input, is logged and exits 0."""
    try:
        record = observe_close(args)
    except (UsageError, OSError) as error:
        record = {"mode": "observe-close", "outcome": "error", "error": str(error), "sem": args.sem}
    except Exception as error:  # observation must never stop a close: any defect becomes a logged record
        record = {"mode": "observe-close", "outcome": "error", "error": f"{type(error).__name__}: {error}", "sem": args.sem}
    summary = {
        "accepted": "передаточная записка принята",
        "refused": f"передаточная записка не принята, отказов: {len(record.get('refusals', []))}",
        "note_missing": "передаточной записки нет",
    }.get(record["outcome"], f"проверка записки не выполнена ({record['outcome']})")
    print(f"  Делопроизводитель (наблюдение, закрытие не держит): {summary}", file=sys.stderr)
    for line in record.get("refusals", [])[:5]:
        print(f"    отказ: {line}", file=sys.stderr)
    if already_logged(args.log, record):
        print("  Делопроизводитель: повтор закрытия с тем же итогом, в журнал не пишу", file=sys.stderr)
        return 0
    try:
        append_log(args.log, record)
    except OSError as error:
        print(f"  Делопроизводитель: журнал наблюдения не записан ({args.log}): {error}", file=sys.stderr)
    return 0


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(prog="wp-clerk.py", description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="command", required=True)
    check = sub.add_parser("check", help="проверить передаточную записку (наблюдение, карточку не меняет)")
    check.add_argument("--note", required=True)
    check.add_argument("--card", required=True)
    check.add_argument("--baseline-card")
    check.add_argument("--inbox")
    check.add_argument("--log")
    observe = sub.add_parser("observe-close", help="наблюдение из закрытия сессии: всегда код 0, итог в журнал")
    observe.add_argument("--sem", required=True)
    observe.add_argument("--orz", required=True)
    observe.add_argument("--iwe-root", required=True)
    observe.add_argument("--gov-repo", required=True)
    observe.add_argument("--log", required=True)
    args = parser.parse_args(argv)
    return run_check(args) if args.command == "check" else run_observe_close(args)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
