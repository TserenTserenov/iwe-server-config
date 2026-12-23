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
  wp-clerk.py close-check --sem SEM --orz ORZ.md --iwe-root DIR --gov-repo NAME [--log FILE.jsonl]
                          [--run-id ID] [--transcript FILE] [--witness FILE ...]
      the quick-close step clerk-check (WP-561 Ф115, project 23.12, П1/П4): prints one JSON
      object with transfer_status accepted|refused|not_applicable|check_error; only transfer
      refusals (cases, numbering, missing note) refuse, mail and phase refusals are
      observations.  Always exits 0: a defect is transfer_status check_error.
  wp-clerk.py skeleton --phases ФN [ФM ...] --sem SEM --iwe-root DIR --gov-repo NAME
      prints a note skeleton (П3): every own Д-N of the card at session open, the mail
      entries this session recorded a decision on.  Without --phases: usage error.
  wp-clerk.py fingerprint --note NOTE.json
      prints the line «Отпечаток итога: <12 hex>» of the note's summary_block (П4), which the
      agent puts under the block it shows the pilot before the close word; exit 2 when the
      block is missing or malformed.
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
import unicodedata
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
# Rule 6 of the pilot style pack: done work is «вы: решить, что дальше: …»; it asks no choice.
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


# Kind of a refusal (project 23.12, П1): only a transfer refusal holds the close step;
# a refusal about mail or phases is reported as an observation.
TRANSFER, MAIL, PHASE = "transfer", "mail", "phase"


class Verdict:
    """Collects refusals (block acceptance) and notes (do not)."""

    def __init__(self) -> None:
        self.refusals: list[str] = []
        self.kinds: list[str] = []
        self.notes: list[str] = []

    def refuse(self, text: str, kind: str = TRANSFER) -> None:
        self.refusals.append(text)
        self.kinds.append(kind)

    def of_kind(self, *kinds: str) -> list[str]:
        return [text for text, kind in zip(self.refusals, self.kinds) if kind in kinds]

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
            v.refuse(card_phases.absent(phase), PHASE)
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
        v.refuse(f"{label}: {card_phases.absent(item['phase'])}", PHASE)
    if "mail" in item and mail_ids is not None and (not isinstance(item["mail"], str) or item["mail"] not in mail_ids):
        v.refuse(f"{label}: письма {item['mail']} нет в ящике РП", MAIL)
    return item_id


def check_items(note, baseline, card_phases, phases, mail_ids, v,
                baseline_unavailable: bool = False) -> tuple[list[dict], list[dict]]:
    if "carried" in note and note["carried"] is None:
        # П3: null says "the case list at session open could not be read", which differs
        # from an empty list; it is legal only when the card at open is really unavailable.
        if baseline_unavailable:
            v.note("carried: null — карточка на открытии недоступна, полнота переноса не проверялась")
            note = {**note, "carried": []}
        else:
            v.refuse("carried: null допустим только когда карточка на открытии недоступна; "
                     "перечисли все свои дела Д-N (заготовка: wp-clerk.py skeleton)")
            note = {**note, "carried": []}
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
            v.refuse(f"phase_changes: фаза {phase!r} не из фаз сессии {phases}", PHASE)
        elif not isinstance(fields, dict):
            v.refuse(f"phase_changes {phase}: set должен быть объектом", PHASE)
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
            v.refuse(f"фаза {phase}: статус «{status}» неизвестен", PHASE)
        elif kind in ("open", "parked") and not (text_value(fields.get("next_action")) or text_value(fields.get("deferred_until"))):
            v.refuse(f"фаза {phase} остаётся {'открытой' if kind == 'open' else 'отложенной'} ({status}) "
                     "без следующего действия (next_action) или условия «отложено до» (deferred_until)", PHASE)


def check_mail_and_deadlines(note, card_phases, mail_ids, v) -> None:
    for entry in object_list(note, "mail", v):
        mail_id = entry.get("id")
        if not isinstance(mail_id, str) or not MAIL_ID_RE.match(mail_id):
            v.refuse(f"mail: номер письма «{mail_id}» не вида И-N", MAIL)
        elif mail_ids is not None and mail_id not in mail_ids:
            v.refuse(f"mail {mail_id}: такого письма нет в ящике РП", MAIL)
        elif not text_value(entry.get("place")):
            v.refuse(f"mail {mail_id}: не сказано, куда положен итог письма (place)", MAIL)
    for op in object_list(note, "deadlines", v):
        if not isinstance(op.get("op"), str) or op.get("op") not in DEADLINE_OPS:
            v.refuse(f"deadlines: действие «{op.get('op')}» не из {sorted(DEADLINE_OPS)}", PHASE)
        if ("date" in op or op.get("op") in ("add", "move")) and not is_iso_date(op.get("date")):
            v.refuse(f"deadlines: дата «{op.get('date')}» не ГГГГ-ММ-ДД", PHASE)
        if "phase" in op and (not isinstance(op["phase"], str) or op["phase"] not in card_phases):
            v.refuse(f"deadlines: {card_phases.absent(op['phase'])}", PHASE)


def check_note(note: dict, card_text: str, baseline_bytes: bytes | None,
               inbox_text: str | None, baseline_unavailable: bool = False) -> tuple[Verdict, list[str]]:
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

    carried, items = check_items(note, baseline, card_phases, phases, mail_ids, v, baseline_unavailable)
    check_summary_block(note, v)
    check_phase_actions(note, card_phases, phases, v)
    check_mail_and_deadlines(note, card_phases, mail_ids, v)
    return v, would_write(note, carried, items) if not v.refusals else []


def would_write(note: dict, carried: list[dict], items: list[dict]) -> list[str]:
    """Plain-language list of the card changes the clerk would make (observation output)."""
    plan = []
    to_archive = [x.get("id") for x in carried if x.get("outcome") in {"done", "dropped"}]
    if to_archive:
        plan.append("в архив: " + ", ".join(to_archive))
    staying = [x.get("id") for x in carried + items if x.get("outcome") in {"open", "wait", "pilot"}]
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

# --- «Итог и перенос» and the pilot's confirmation (project 23.12, П4) -------------------

SUMMARY_KEYS = ("done", "carried", "dropped")
FINGERPRINT_LABEL = "Отпечаток итога:"
FINGERPRINT_SHOWN = 12
# A reply confirms only when every word of it is one of these (after case folding, ё→е and
# dropping a final «.» or «!»): «да, закрывай» confirms, «да, но поправь» and «не закрывай»
# do not; a question mark never confirms.  Pilot close words ПСЗ/СЗ are on the list.
AFFIRMATIVE_WORDS = frozenset({
    "псз", "сз", "да", "ок", "окей", "ok", "okay", "согласен", "согласна", "согласую",
    "подтверждаю", "принято", "верно", "хорошо", "давай", "закрывай", "заливай", "все", "сессию",
})
MAX_AFFIRMATIVE_WORDS = 5
WORD_PUNCTUATION = ".!,;:—–-«»\"'()*_`"
# Machine messages delivered as prompts are never the pilot's reply; the same list is
# skipped by the witness recorder and session-reflection-append.sh.
MACHINE_PREFIXES = ("[SYSTEM NOTIFICATION", "<task-notification", "<agent-message from=")


def summary_problems(block: object) -> list[str]:
    """Why the «Итог и перенос» block is malformed, [] when it is well-formed."""
    if not isinstance(block, dict):
        return ["summary_block: нужен объект {done, carried, dropped}"]
    problems = [f"summary_block: нет поля {key}" for key in SUMMARY_KEYS if key not in block]
    for key in ("done", "carried"):
        value = block.get(key, [])
        if not isinstance(value, list) or not all(text_value(x) for x in value):
            problems.append(f"summary_block.{key}: нужен список непустых строк")
    dropped = block.get("dropped", [])
    if not isinstance(dropped, list) or not all(
            isinstance(x, dict) and text_value(x.get("text")) and text_value(x.get("reason")) for x in dropped):
        problems.append("summary_block.dropped: нужен список {text, reason}")
    return problems


def summary_fingerprint(block: dict) -> str:
    """sha256 of the block in canonical JSON: key order does not matter, any text change does."""
    canonical = json.dumps(block, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
    return hashlib.sha256(canonical.encode("utf-8")).hexdigest()


def check_summary_block(note: dict, v: Verdict) -> None:
    """The block is optional in this slice and never refuses: without it nothing can be confirmed."""
    if "summary_block" not in note:
        v.note("в записке нет блока «Итог и перенос» (summary_block): подтвердить итог нечем")
        return
    for problem in summary_problems(note["summary_block"]):
        v.note(problem)


def is_affirmative(text: object) -> bool:
    if not isinstance(text, str):
        return False
    folded = unicodedata.normalize("NFC", text).strip().lower().replace("ё", "е")
    if not folded or "?" in folded:
        return False
    words = [w.strip(WORD_PUNCTUATION) for w in folded.split()]
    words = [w for w in words if w]
    return 0 < len(words) <= MAX_AFFIRMATIVE_WORDS and all(w in AFFIRMATIVE_WORDS for w in words)


def parse_time(value: object) -> dt.datetime | None:
    """An ISO time as aware UTC; a time without a zone is UTC (both recorders write UTC)."""
    if not isinstance(value, str) or not value.strip():
        return None
    try:
        stamp = dt.datetime.fromisoformat(value.strip().replace("Z", "+00:00"))
    except ValueError:
        return None
    return stamp if stamp.tzinfo else stamp.replace(tzinfo=dt.timezone.utc)


def read_witness(paths: list[str]) -> list[tuple[dt.datetime, str]] | None:
    """Pilot replies (time, text) from the witness files; None when no file could be read."""
    replies, readable = [], False
    for path in paths:
        try:
            lines = Path(path).read_text(encoding="utf-8", errors="replace").splitlines()
        except OSError:
            continue
        readable = True
        for line in lines:
            try:
                record = json.loads(line)
            except ValueError:
                continue
            if not isinstance(record, dict):
                continue
            stamp, text = parse_time(record.get("ts")), record.get("text")
            if stamp is None or not isinstance(text, str):
                continue
            if text.lstrip().startswith(MACHINE_PREFIXES):
                continue
            replies.append((stamp, text))
    return sorted(replies, key=lambda r: r[0]) if readable else None


def read_agent_messages(transcript: str | None) -> list[tuple[dt.datetime, str]] | None:
    """The agent's messages (time, text) from a Claude Code transcript; None when unreadable."""
    if not transcript or not Path(transcript).is_file():
        return None
    hooks_lib = Path(__file__).resolve().parent.parent / ".claude" / "hooks" / "lib"
    sys.path.insert(0, str(hooks_lib))
    try:
        import ritual_signature as rs  # shared transcript reader of the hooks
        messages = []
        for record in rs.read_transcript(transcript):
            if rs.role_of(record) != "assistant":
                continue
            stamp, text = parse_time(record.get("timestamp")), rs.message_text(record)
            if stamp is not None and text:
                messages.append((stamp, text))
        return messages
    except Exception:  # an unreadable transcript only means "no witness of the showing"
        return None


# Agents bold labels and quote hashes: «**Отпечаток итога:** `abc…`» counts as the plain line.
SHOWN_RE = re.compile(re.escape(FINGERPRINT_LABEL) + r"[*_\s]*`?([0-9a-f]{" + str(FINGERPRINT_SHOWN) + r"})`?")


def pilot_confirmation(block: object, agent_messages, replies) -> dict:
    """Did the pilot confirm this exact block after it was shown?  Computed, never taken from the note.

    The showing is proven only by the transcript: an agent message carrying
    «Отпечаток итога: <first 12 of the fingerprint>»; the latest such line counts.  The
    confirmation is the pilot's first reply strictly after that message, and it must be
    affirmative.  A later showing of a different fingerprint means the block changed.
    """
    result = {"pilot_confirmed": False, "shown_at": None, "reply_at": None, "fingerprint": None}
    if not isinstance(block, dict) or summary_problems(block):
        return {**result, "reason": "no_block"}
    fingerprint = summary_fingerprint(block)
    result["fingerprint"] = fingerprint
    if agent_messages is None:
        return {**result, "reason": "no_witness"}
    shown = [(stamp, m.group(1)) for stamp, text in agent_messages for m in SHOWN_RE.finditer(text)]
    if not shown:
        return {**result, "reason": "not_shown"}
    shown.sort(key=lambda s: s[0])
    shown_at, shown_print = shown[-1]
    if shown_print != fingerprint[:FINGERPRINT_SHOWN]:
        return {**result, "reason": "block_changed", "shown_at": shown_at.isoformat()}
    # The same block shown again (e.g. in the close report) keeps its first showing of the
    # trailing run: a reply between the two showings already answered this block.
    for stamp, printed in reversed(shown):
        if printed != shown_print:
            break
        shown_at = stamp
    result["shown_at"] = shown_at.isoformat()
    if replies is None:
        return {**result, "reason": "no_witness"}
    # Every showing of the trailing run gets its own first reply: «question → the same block
    # shown again → yes» confirms, and so does «yes → the block repeated in the close report».
    run = [stamp for stamp, printed in shown if stamp >= shown_at]
    answered = None
    for stamp in run:
        first = next(((at, text) for at, text in replies if at > stamp), None)
        if first is None:
            continue
        if is_affirmative(first[1]):
            return {**result, "pilot_confirmed": True, "reason": "confirmed",
                    "shown_at": stamp.isoformat(), "reply_at": first[0].isoformat()}
        answered = first
    if answered is None:
        return {**result, "reason": "no_reply_after_show"}
    return {**result, "reason": "not_affirmative", "reply_at": answered[0].isoformat()}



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
                inbox_path: str | None, baseline_unavailable: bool = False) -> tuple[dict, Verdict, list[str]]:
    """Read the note and the card, run the checks; any unreadable input raises UsageError."""
    try:
        note = json.loads(read_text(note_path, "записку"))
    except json.JSONDecodeError as error:
        raise UsageError(f"записка не читается как JSON: {error}") from error
    if not isinstance(note, dict):
        raise UsageError("записка должна быть объектом JSON")
    card_text = read_text(card_path, "карточку")
    inbox_text = read_text(inbox_path, "ящик") if inbox_path else None
    verdict, plan = check_note(note, card_text, baseline_bytes, inbox_text, baseline_unavailable)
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


# --- close step clerk-check and the note skeleton (project 23.12, П1 and П3) -------------

NO_WP_VALUES = ("", "none", "null", "-")


def session_repo(sem: dict, args: argparse.Namespace) -> Path:
    candidates = [sem.get("isolated_worktree"), sem.get("governance_worktree")]
    return next((Path(c) for c in candidates if c and Path(c).is_dir()), Path(args.iwe_root) / args.gov_repo)


def baseline_for(sem_path: str, sem: dict, repo: Path) -> bytes | None:
    """The card at session open, only by baseline_card_oid (П3), never the current card or origin.

    A copy beside the semaphore (`<semaphore>.baseline-card`) is used only when its git id
    equals the recorded one; a substituted copy is ignored, then the git object is tried.
    """
    oid = sem.get("baseline_card_oid")
    if not oid:
        return None
    copy = Path(sem_path + ".baseline-card")
    try:
        data = copy.read_bytes() if copy.is_file() else None
    except OSError:
        data = None
    if data is not None and git_blob_oid(data) == oid:
        return data
    return baseline_from_git(repo, oid)


def close_check(args: argparse.Namespace) -> dict:
    sem = read_semaphore(args.sem)
    wp = sem.get("wp", "").strip()
    base = {"mode": "close-check", "run_id": args.run_id, "wp": wp, "session": sem.get("session_id", ""),
            "agent": sem.get("agent"), "refusals": [], "observations": [], "error": None}
    if wp.lower() in NO_WP_VALUES:
        return {**base, "transfer_status": "not_applicable", "outcome": "no_wp"}
    if not WP_RE.match(wp):
        return {**base, "transfer_status": "check_error", "outcome": "error",
                "error": f"РП в отметке сессии «{wp}» не вида WP-N"}
    orz = Path(args.orz)
    if orz.suffix != ".md" or not orz.is_file():
        return {**base, "transfer_status": "check_error", "outcome": "error",
                "error": f"файла итогов сессии нет или он не .md: {orz}"}
    note_path = orz.with_suffix(".handoff.json")
    repo = session_repo(sem, args)
    card = repo / "inbox" / wp / f"{wp}.md"
    base = {**base, "note": str(note_path)}
    if not card.is_file():
        return {**base, "transfer_status": "check_error", "outcome": "error", "error": f"карточки РП нет: {card}"}
    if not note_path.is_file():
        return {**base, "transfer_status": "refused", "outcome": "note_missing",
                "refusals": [f"передаточной записки нет: положи её по пути {note_path}"]}
    baseline = baseline_for(args.sem, sem, repo)
    inbox = card.parent / "INBOX.md"
    try:
        parsed = json.loads(note_path.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as error:
        parsed = error
    if not isinstance(parsed, dict):
        why = f"{type(parsed).__name__}: {parsed}" if isinstance(parsed, Exception) else "не объект JSON"
        return {**base, "transfer_status": "refused", "outcome": "refused",
                "refusals": [f"передаточная записка не читается ({why}): исправь файл {note_path}"]}
    note, verdict, plan = load_inputs(str(note_path), str(card), baseline,
                                      str(inbox) if inbox.is_file() else None,
                                      baseline_unavailable=baseline is None)
    observations = verdict.of_kind(MAIL, PHASE) + verdict.notes
    if baseline is None:
        observations.insert(0, "baseline_unavailable: карточка на открытии не найдена по отпечатку из отметки сессии")
    transfer = verdict.of_kind(TRANSFER)
    confirmation = pilot_confirmation(note.get("summary_block"), read_agent_messages(args.transcript),
                                      read_witness(args.witness or []))
    status = "refused" if transfer else "accepted"
    return {**base, "transfer_status": status, "outcome": status, "refusals": transfer,
            "observations": observations, "would_write": plan if not transfer else [],
            "note_session": note.get("session"),
            "note_sha256": hashlib.sha256(note_path.read_bytes()).hexdigest(),
            "summary_block": note.get("summary_block"), **confirmation}


def run_close_check(args: argparse.Namespace) -> int:
    """One JSON object on stdout; any defect becomes transfer_status check_error, exit code 0."""
    try:
        record = close_check(args)
    except Exception as error:  # the close step must get an answer, never a traceback
        record = {"mode": "close-check", "run_id": args.run_id, "transfer_status": "check_error",
                  "outcome": "error", "refusals": [], "observations": [],
                  "error": f"{type(error).__name__}: {error}"}
    if args.log and not already_logged(args.log, record):
        try:
            append_log(args.log, record)
        except OSError as error:
            record["observations"] = [*record.get("observations", []), f"журнал наблюдения не записан: {error}"]
    print(json.dumps(record, ensure_ascii=False))
    return 0


def session_mail(inbox_text: str, session: str) -> list[str]:
    """Inbox entries this session recorded a decision on (`session=<id>`, wp-inbox-decision.py record)."""
    ids = []
    marker = re.compile(r"\bsession=" + re.escape(session) + r"\b")
    entries = list(INBOX_ENTRY_RE.finditer(inbox_text))
    for index, entry in enumerate(entries):
        end = entries[index + 1].start() if index + 1 < len(entries) else len(inbox_text)
        if session and marker.search(inbox_text[entry.start():end]):
            ids.append(entry.group(1))
    return ids


def skeleton(args: argparse.Namespace) -> dict:
    sem = read_semaphore(args.sem)
    wp, session = sem.get("wp", "").strip(), sem.get("session_id", "")
    if not WP_RE.match(wp):
        raise UsageError(f"в отметке сессии нет РП вида WP-N (wp: «{wp}»)")
    repo = session_repo(sem, args)
    baseline = baseline_for(args.sem, sem, repo)
    note = {"version": NOTE_VERSION, "wp": wp, "session": session, "baseline": sem.get("baseline_card_oid", ""),
            "phases": args.phases, "journal": "?", "next_step": "?", "pilot_line": "Дальше: ?"}
    if baseline is None:
        # Not an empty list: «could not read the cases» must not look like «nothing to carry».
        note["carried"] = None
        note["baseline_error"] = "unavailable"
    else:
        own = {i: ph for i, ph in card_items(baseline.decode("utf-8", "replace")).items()
               if ph is None or ph in args.phases}
        note["carried"] = [{"id": i, "outcome": "?", **({"phase": ph} if ph else {})}
                           for i, ph in sorted(own.items(), key=lambda kv: int(kv[0][2:]))]
    inbox = repo / "inbox" / wp / "INBOX.md"
    inbox_text = inbox.read_text(encoding="utf-8", errors="replace") if inbox.is_file() else ""
    note["mail"] = [{"id": i, "place": "?"} for i in session_mail(inbox_text, session)]
    note.update({"items": [], "learned": "нет", "budget_add": "?",
                 "summary_block": {"done": [], "carried": [], "dropped": []}})
    return note


def run_fingerprint(args: argparse.Namespace) -> int:
    try:
        note = json.loads(read_text(args.note, "записку"))
    except (UsageError, json.JSONDecodeError) as error:
        print(f"wp-clerk: {error}", file=sys.stderr)
        return 2
    block = note.get("summary_block") if isinstance(note, dict) else None
    problems = summary_problems(block)
    if problems:
        print("wp-clerk: " + "; ".join(problems), file=sys.stderr)
        return 2
    print(f"{FINGERPRINT_LABEL} {summary_fingerprint(block)[:FINGERPRINT_SHOWN]}")
    return 0


def run_skeleton(args: argparse.Namespace) -> int:
    try:
        note = skeleton(args)
    except (UsageError, OSError) as error:
        print(f"wp-clerk: {error}", file=sys.stderr)
        return 2
    print(json.dumps(note, ensure_ascii=False, indent=2))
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
    gate = sub.add_parser("close-check", help="шаг закрытия clerk-check: JSON с transfer_status, всегда код 0")
    for name in ("--sem", "--orz", "--iwe-root", "--gov-repo"):
        gate.add_argument(name, required=True)
    gate.add_argument("--log")
    gate.add_argument("--run-id")
    gate.add_argument("--transcript", help="стенограмма Claude Code: свидетель показа блока «Итог и перенос»")
    gate.add_argument("--witness", action="append", help="запись реплик пилота (можно несколько файлов)")
    skel = sub.add_parser("skeleton", help="заготовка записки: свои дела Д-N на открытии и письма сессии")
    skel.add_argument("--phases", nargs="+", required=True)
    for name in ("--sem", "--iwe-root", "--gov-repo"):
        skel.add_argument(name, required=True)
    printer = sub.add_parser("fingerprint", help="строка «Отпечаток итога» блока summary_block записки")
    printer.add_argument("--note", required=True)
    args = parser.parse_args(argv)
    runners = {"check": run_check, "observe-close": run_observe_close,
               "close-check": run_close_check, "skeleton": run_skeleton, "fingerprint": run_fingerprint}
    return runners[args.command](args)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
