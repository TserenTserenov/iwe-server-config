#!/usr/bin/env python3
"""The message an agent shows the pilot after opening a session (WP-561 F110).

Pilot decisions 05.12 (F103) and 09.12 (F110, mail I-47): after
`session-guard.sh open` the agent shows the pilot one message before it
changes anything. The message is the receipt of the binding: which WP the
change goes to and why, then the session line, new mail (only if any), what
changed in the card since the previous session. On 08.12 an agent skipped it
entirely and nothing noticed. The guard now prints the message ready-made,
and open-message-observer.sh stops the first write until the agent's reply
carries the session id and the WP number (the agent clears it itself by
showing the block).

Commands:
  render  print the message block and write the state file the gate reads
          (<state-dir>/<conversation>.json). Reads the card and the mailbox
          from origin/main of the governance repo, the same source as the
          guard's opening summary.
  check   is the message shown in the conversation since it was rendered?
          Prints {"applies", "shown", "missing", "guard_session_id", "wp", "message"}.

When no reply is needed (no new mail, no Ritual due) the block says so and the
agent goes on in the same turn (pilot decision 09.12: "ответ не требуется").

The block also carries the handoff of the previous session of the WP (WP-561
F115, pilot decision 14.12): the card's «Следующий шаг» and what the previous
session's journal left — its handoff note (`<journal>.handoff.json`) when there
is one, otherwise the journal's «Ключевые решения», «Открытые вопросы» and
«Следующий шаг». A step marked «на маке» opened elsewhere gets a warning. Live
case 14.12 (WP-262 on the server): the opening contradicted a pilot decision
the previous session had reported and planned a Mac-only step on the server.

Both commands never fail the caller: errors go to stderr, exit code 0 unless
the arguments are wrong.
"""
import argparse
import datetime
import hashlib
import json
import os
import re
import subprocess
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "lib"))
import phase_status  # noqa: E402 — lib path set above

CLAIMS_SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "session-phase-claims.py")
CLAIMS_LIMIT_SEC = 12  # below the 20 s the guard gives this whole script

ENTRY_RE = re.compile(r"^## (И-\d+) · .* · новое$")
SUMMARY_PREFIXES = ("Просьба: ", "Выжимка: ")
SUMMARY_LIMIT = 140
PHASE_LIMIT = 12
HANDOFF_LINE_LIMIT = 6
PILOT_WINDOW_DAYS = 14
PILOT_LINE_LOG = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                              ".iwe-runtime", "wp-clerk", "pilot-line.jsonl")
HANDOFF_TEXT_LIMIT = 220
NEXT_STEP_LABEL_RE = re.compile(r"^\*\*Следующий шаг(?: \([^)]*\))?:\*\*")
REMAINING_RE = re.compile(r"^## Осталось[^\n]*$", re.MULTILINE)
NEXT_STEP_ITEM_RE = re.compile(r"^(?:- )?((?:РП-\d+ )?(?:Ф\d+|И-\d+|Д-\d+))")
JOURNAL_NAME_RE = re.compile(r"^\d{4}-\d{2}-\d{2}-")
JOURNAL_SECTIONS = ("Ключевые решения", "Открытые вопросы", "Следующий шаг")
NOTE_OPEN_OUTCOMES = ("open", "wait", "pilot")
WHO_RU = {"agent": "агент", "pilot": "пилот"}
MAC_ONLY_RE = re.compile(r"\b(?:на|с)\s+(?:мак[еуа]?|mac)\b", re.IGNORECASE)
RITUAL_TEXT = {
    "none": "не нужен (пауза до 3 дней)",
    "reminder": "напоминание записанного в карточке, с подтверждением пилота",
    "full": "полный, с согласием пилота",
}


def git_show(gov, rev_path):
    """File text at rev:path, or None when git cannot show it."""
    result = subprocess.run(
        ["git", "-C", gov, "show", rev_path],
        capture_output=True,
        text=True,
        check=False,
    )
    return result.stdout if result.returncode == 0 else None


def new_entries(mailbox):
    """[(id, one-line summary)] of «новое» entries, in mailbox order."""
    entries = []
    current = None
    for line in mailbox.splitlines():
        line = line.rstrip("\r")
        match = ENTRY_RE.match(line)
        if match:
            current = [match.group(1), ""]
            entries.append(current)
            continue
        if line.startswith("## "):
            current = None
            continue
        if current is not None and not current[1]:
            for prefix in SUMMARY_PREFIXES:
                if line.startswith(prefix):
                    text = line[len(prefix):].strip()
                    if len(text) > SUMMARY_LIMIT:
                        text = text[: SUMMARY_LIMIT - 1].rstrip() + "…"
                    current[1] = text
    return [(entry_id, summary) for entry_id, summary in entries]


def phase_statuses(card):
    """{"ФN": status} of the card's `phases:` block; empty when nothing could be read.

    The shared parser reads both shapes (map and `- id:` list). A parser of its
    own here read only the map one, so for a list card the opening claimed that
    nothing had changed (WP-262, 14.12).
    """
    return phase_status.parse_phases(phase_status.frontmatter_lines(card)) or {}


def phases_block(card):
    """Lines of the card's `phases:` block as written; [] when there is none."""
    lines = phase_status.frontmatter_lines(card)
    start = next((i for i, line in enumerate(lines) if re.match(r"phases:\s*(?:#.*)?$", line)), None)
    if start is None:
        return []
    block = []
    for line in lines[start + 1:]:
        if line.strip() and not (line[0].isspace() or line.startswith(("-", "#"))):
            break
        block.append(line)
    return block


def phase_entry_count(card):
    """Entries written in the `phases:` block, read or not: its lines at the first indent."""
    entries = [line for line in phases_block(card) if line.strip() and not line.lstrip().startswith("#")]
    indents = [len(line) - len(line.lstrip()) for line in entries]
    return indents.count(indents[0]) if indents else 0


def unread_phases(card):
    """Why the card's phase statuses cannot be compared, or None when all were read."""
    read, written = len(phase_statuses(card)), phase_entry_count(card)
    if not read:
        return "списка фаз в шапке карточки нет или он не прочитан"
    if read < written:
        return f"список фаз в шапке карточки прочитан не полностью ({read} из {written})"
    return None


def card_changes(gov, wp, last_session):
    """Lines describing phase changes since the previous session, or a reason why none."""
    if not re.fullmatch(r"\d{4}-\d{2}-\d{2}", last_session or ""):
        return ["дата прошлой сессии не записана — сравнение фаз не сделано"]
    path = f"inbox/{wp}/{wp}.md"
    current = git_show(gov, f"origin/main:{path}")
    if current is None:
        return ["карточка на сервере не прочитана — сравнение фаз не сделано"]
    base_rev = subprocess.run(
        ["git", "-C", gov, "rev-list", "-1", f"--before={last_session}T00:00:00",
         "origin/main", "--", path],
        capture_output=True,
        text=True,
        check=False,
    ).stdout.strip()
    base = git_show(gov, f"{base_rev}:{path}") if base_rev else None
    if base is None:
        return [f"карточки до {last_session} нет — сравнение фаз не сделано"]
    problem = unread_phases(current) or unread_phases(base)
    if problem:
        return [f"{problem} — сравнение с {last_session} не сделано; прочитай «Осталось» карточки"]
    before, after = phase_statuses(base), phase_statuses(current)
    changes = []
    for phase, status in after.items():
        old = before.get(phase)
        if old is None:
            changes.append(f"{phase}: новая ({status})")
        elif old != status:
            changes.append(f"{phase}: {old} → {status}")
    changes += [f"{phase}: убрана из списка" for phase in before if phase not in after]
    if not changes:
        # "Unchanged" is claimed only for an untouched block: no parser reads every shape.
        if phases_block(base) == phases_block(current):
            return [f"статусы фаз с {last_session} не менялись; прочитай «Осталось» карточки"]
        return [f"смен статуса прочитанных фаз с {last_session} не видно, но список фаз в шапке правили — "
                "прочитай «Осталось» карточки"]
    if len(changes) > PHASE_LIMIT:
        rest = len(changes) - PHASE_LIMIT
        changes = changes[:PHASE_LIMIT] + [f"и ещё {rest}"]
    return changes


def clip(text):
    text = " ".join(str(text).split())
    if len(text) > HANDOFF_TEXT_LIMIT:
        text = text[: HANDOFF_TEXT_LIMIT - 1].rstrip() + "…"
    return text


def capped(lines, where):
    """At most HANDOFF_LINE_LIMIT lines, the rest named by count."""
    if len(lines) <= HANDOFF_LINE_LIMIT:
        return lines
    rest = len(lines) - HANDOFF_LINE_LIMIT
    return lines[:HANDOFF_LINE_LIMIT] + [f"и ещё {rest} — {where}"]


def card_next_step(card):
    """(field found, lines) of the card's «Следующий шаг».

    An umbrella card (`agent_scope: open-only`) keeps it in the `next_step:` frontmatter key,
    read by the shared parser (phase_status.next_step_items) the close check compares against.
    An umbrella card without the key, and any other card, keep it in the «Осталось» section.
    Field format there (protocol-close.md): the label (a dated label "**Следующий шаг
    (уточнено 09.12):**" is accepted too), then one line per phase "ФN — first action", with
    or without a leading "- ", also "РП-N ФM — …" and mail or task lines "И-N — …", "Д-N — …";
    text right after the label counts too. Indented continuation lines are skipped; the first
    other line ends the field.
    """
    frontmatter = phase_status.frontmatter_lines(card)
    if phase_status.is_umbrella(frontmatter):
        items = phase_status.next_step_items(frontmatter)
        if items is not None:
            return True, [clip(item) for item in items]
    match = REMAINING_RE.search(card)
    if not match:
        return False, []
    section = card[match.end():].split("\n## ", 1)[0]
    lines = []
    inside = False
    for line in section.splitlines():
        if not inside:
            label = NEXT_STEP_LABEL_RE.match(line)
            if label:
                inside = True
                inline = line[label.end():].strip()
                if inline:
                    lines.append(clip(inline))
            continue
        item = NEXT_STEP_ITEM_RE.match(line)
        if item:
            lines.append(clip(line[item.start(1):]))
        elif line.startswith("  ") or (not line.strip() and not lines):
            continue
        else:
            break
    return inside, lines


def read_journal(path, limit=None):
    """Journal text, undecodable bytes replaced; "" when the file cannot be read."""
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return f.read(limit) if limit else f.read()
    except OSError:
        return ""


def journal_wp(path):
    """The `wp:` of a session journal's frontmatter, as "WP-N", or ""."""
    head = read_journal(path, 2000)
    if not head.startswith("---"):
        return ""
    match = re.search(r"^wp:\s*\"?(?:WP-)?(\d+)\"?\s*(?:#.*)?$", head.split("\n---", 1)[0], re.MULTILINE)
    return f"WP-{match.group(1)}" if match else ""


def journal_sections(text):
    """{title: [non-empty lines]} for the sections in JOURNAL_SECTIONS."""
    found = {}
    for chunk in text.split("\n## ")[1:]:
        title, _, body = chunk.partition("\n")
        title = title.strip()
        if title in JOURNAL_SECTIONS:
            body_lines = [clip(line) for line in body.splitlines() if line.strip()]
            if body_lines:
                found[title] = body_lines
    return found


def as_list(value):
    """A note field that should be a list; a lone string counts as one entry, anything else as none."""
    if isinstance(value, list):
        return value
    return [value] if isinstance(value, str) and value.strip() else []


def text_of(value):
    return value if isinstance(value, str) else ""


def note_lines(note):
    """What a handoff note (WP-561 F115 §8) hands over: next step, open items, decisions.

    The note is written by an agent: any field may have an unexpected type, and
    such a field is skipped rather than allowed to break the opening message.
    """
    if not isinstance(note, dict):
        return ["записка не разобрана: ожидался объект JSON"]
    lines = []
    if text_of(note.get("next_step")):
        lines.append(f"следующий шаг: {clip(note['next_step'])}")
    for item in as_list(note.get("carried")) + as_list(note.get("items")):
        if not isinstance(item, dict) or item.get("outcome") not in NOTE_OPEN_OUTCOMES:
            continue
        place = text_of(item.get("phase")) or text_of(item.get("mail"))
        when = text_of(item.get("due")) or text_of(item.get("condition")) or text_of(item.get("review"))
        who = text_of(item.get("who"))
        who = "ваше слово" if item["outcome"] == "pilot" else WHO_RU.get(who, who)
        tail = ", ".join(part for part in (who, when) if part)
        text = text_of(item.get("what")) or text_of(item.get("id"))
        lines.append(clip(f"{place + ' · ' if place else ''}{text}{f' ({tail})' if tail else ''}"))
    for decision in as_list(note.get("decisions")):
        text = text_of(decision.get("text")) if isinstance(decision, dict) else text_of(decision)
        if text:
            lines.append(clip(f"решение: {text}"))
    return lines or ["в записке нет открытых пунктов и следующего шага"]


def commit_time(sessions_dir, relative):
    """Unix time of the last commit of a journal, 0 when git does not know it."""
    try:
        result = subprocess.run(
            ["git", "-C", sessions_dir, "log", "-1", "--format=%ct", "--", relative],
            capture_output=True, text=True, check=False, timeout=5,
        )
    except (OSError, subprocess.TimeoutExpired):
        return 0
    return int(result.stdout.strip() or 0) if result.stdout.strip().isdigit() else 0


def journal_order_key(sessions_dir, relative, path):
    """Newest first within a day: commit time (the same on every machine), else file time.

    A journal received by git carries the checkout time as its file time, so on
    the other machine file time alone orders same-day journals at random.
    """
    try:
        mtime = os.path.getmtime(path)
    except OSError:
        mtime = 0
    return (commit_time(sessions_dir, relative) or mtime, mtime)


def wp_journals(sessions_dir, wp, current_journal):
    """(relative, path) of the WP's journals of this month and the previous one, newest first.

    A generator: same-day journals are ordered by commit time (one git call each)
    only for the days the caller actually reaches.
    """
    today = datetime.date.today()
    previous_month = (today.replace(day=1) - datetime.timedelta(days=1)).strftime("%Y-%m")
    dated = []
    for month in (today.strftime("%Y-%m"), previous_month):
        folder = os.path.join(sessions_dir, month)
        try:
            names = os.listdir(folder)
        except OSError:
            continue
        for name in names:
            relative = f"{month}/{name}"
            path = os.path.join(folder, name)
            if (not name.endswith(".md") or not JOURNAL_NAME_RE.match(name) or relative == current_journal
                    or not os.path.isfile(path) or journal_wp(path) != wp):
                continue
            dated.append((name[:10], relative, path))
    by_day = {}
    for day, relative, path in dated:
        by_day.setdefault(day, []).append((relative, path))
    for day in sorted(by_day, reverse=True):
        same_day = by_day[day]
        if len(same_day) > 1:
            same_day.sort(key=lambda entry: journal_order_key(sessions_dir, *entry), reverse=True)
        yield from same_day


def previous_journal(sessions_dir, wp, current_journal, skipped=None):
    """(relative path, source, handoff lines) of the WP's latest journal with content, or None.

    A journal that is still an empty scaffold (an open session or one that never
    wrote its close) is skipped; its relative path goes to `skipped` when given.
    """
    for relative, path in wp_journals(sessions_dir, wp, current_journal):
        note_path = path[: -len(".md")] + ".handoff.json"
        if os.path.isfile(note_path):
            try:
                with open(note_path, encoding="utf-8-sig") as f:
                    lines = note_lines(json.load(f))
            except (OSError, ValueError) as error:
                lines = [f"записка не прочитана ({type(error).__name__})"]
            return relative, "записка", lines
        sections = journal_sections(read_journal(path))
        if sections:
            lines = [f"{title}: {line}" for title in JOURNAL_SECTIONS for line in sections.get(title, [])]
            return relative, "записки нет, разделы журнала", lines
        if skipped is not None:
            skipped.append(relative)
    return None


def read_note(journal_path):
    """The handoff note beside a journal as a dict, None when there is none or it is unreadable."""
    note_path = journal_path[: -len(".md")] + ".handoff.json"
    try:
        with open(note_path, encoding="utf-8-sig") as f:
            note = json.load(f)
    except (OSError, ValueError):
        return None
    return note if isinstance(note, dict) else None


# Why clerk-check found no confirmation of the «Итог и перенос» block (project 23.12, П4).
UNCONFIRMED_REASONS = {
    "no_block": "блока итога в записке нет",
    "no_witness": "показ или ответ пилота не записан",
    "not_shown": "блок не показан пилоту",
    "block_changed": "блок изменён после показа",
    "no_reply_after_show": "после показа пилот не ответил",
    "not_affirmative": "ответ пилота после показа не согласие",
    "check_error": "проверка записки в закрытии не выполнена",
}


def summary_fingerprint(block):
    """Same canonical form as wp-clerk.py summary_fingerprint."""
    canonical = json.dumps(block, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
    return hashlib.sha256(canonical.encode("utf-8")).hexdigest()


def confirmation_lines(sessions_dir, latest):
    """«Closed without confirmation» lines for the previous session, shown first (WP-561 F115, П4).

    The verdict comes from `<journal>.clerk.json`, written by the close step clerk-check from
    the transcript and the pilot's replies.  A confirmed block that no longer matches the
    committed note's summary_block (the block changed after the check) counts as unconfirmed;
    other edits of the note (a corrected «Дальше» line) keep the confirmation.  No verdict
    file: a close before this step existed, nothing is said.
    """
    if latest is None:
        return []
    journal = os.path.join(sessions_dir, latest)
    try:
        with open(journal[: -len(".md")] + ".clerk.json", encoding="utf-8") as f:
            verdict = json.load(f)
    except (OSError, ValueError):
        return []
    if not isinstance(verdict, dict):
        return []
    note = read_note(journal)
    block = note.get("summary_block") if note else None
    current = summary_fingerprint(block) if isinstance(block, dict) else None
    if verdict.get("pilot_confirmed") is True and current is not None and current == verdict.get("fingerprint"):
        return []
    reason = ("блок итога изменён после проверки" if verdict.get("pilot_confirmed") is True
              else UNCONFIRMED_REASONS.get(verdict.get("reason"), "подтверждения нет"))
    lines = [f"- ⚠ прошлая сессия закрыта без подтверждения итога ({reason}); покажи итог пилоту:"]
    block = verdict.get("summary_block") if isinstance(verdict.get("summary_block"), dict) else {}
    for label, key in (("сделано", "done"), ("переносится", "carried")):
        for item in as_list(block.get(key))[:HANDOFF_LINE_LIMIT]:
            lines.append(f"  - {label}: {clip(text_of(item))}")
    for item in as_list(block.get("dropped"))[:HANDOFF_LINE_LIMIT]:
        if isinstance(item, dict):
            lines.append(f"  - снято: {clip(text_of(item.get('text')))} — {clip(text_of(item.get('reason')))}")
    return lines


def pilot_key(text):
    return " ".join(text.lower().split())


def gate_entries(log_path, journal):
    """The Stop gate's log lines about this journal's session, oldest first; none when unreadable.

    The gate's log lives on the machine that closed the session: an opening elsewhere
    does not see it (limit of WP-561 F115 §19, the note is the cross-machine carrier).
    """
    entries = []
    try:
        with open(log_path, encoding="utf-8") as f:
            for line in f:
                try:
                    entry = json.loads(line)
                except ValueError:
                    continue
                if isinstance(entry, dict) and entry.get("orz_file") == journal:
                    entries.append(entry)
    except OSError:
        return []
    return entries


def gate_warnings(log_path, journal):
    """Lines about the gate's last word on this journal: it gave up (what the pilot saw) or it
    failed itself (gate_error, WP-561 F116 21.12: a silent defect hid the check for six days)."""
    entries = gate_entries(log_path, journal)
    lines = []
    shown = [text_of(e.get("shown")) or "ответ без строки «Дальше» в конце"
             for e in entries if e.get("outcome") == "not_saved"]
    if shown:
        lines.append(f"- ⚠ проверка перед остановкой не добилась совпадения: пилот видел «{clip(shown[-1])}»")
    if entries and entries[-1].get("outcome") == "gate_error":
        lines.append("- ⚠ проверка перед остановкой не выполнилась (сбой самой проверки): "
                     "строка «Дальше» с запиской не сверена")
    return lines


def pilot_handoff_lines(sessions_dir, wp, current_journal, latest, log_path=PILOT_LINE_LOG):
    """The previous session's «Дальше» line and the pilot's open words from earlier notes (WP-561 F115 §19).

    Live 14.12: a choice put to the pilot only in the chat, and one put in a note the
    next session did not carry over, both vanished; while the Clerk only observes, the
    card does not keep them. `latest` is the journal previous_journal() chose (any age):
    its note's pilot_line is shown verbatim, or why there is none. Pilot items of the
    WP's notes of the last PILOT_WINDOW_DAYS days are gathered; an item leaves only
    through pilot_resolved of a later note; the latest note's own items are listed
    under it and not repeated here.
    """
    if latest is None:
        return []
    lines = []
    note = read_note(os.path.join(sessions_dir, latest))
    line = text_of(note.get("pilot_line")) if note else ""
    if line:
        lines.append(f"- прошлая сессия закончилась строкой: {line}")
    else:
        why = "записка без поля pilot_line" if note else "записки нет"
        lines.append(f"- строка «Дальше» прошлой сессии не сохранена ({why})")
    lines += gate_warnings(log_path, latest)
    cutoff = (datetime.date.today() - datetime.timedelta(days=PILOT_WINDOW_DAYS)).isoformat()
    notes = []
    for relative, path in wp_journals(sessions_dir, wp, current_journal):
        if relative.split("/")[-1][:10] < cutoff:
            break
        found = read_note(path)
        if found is not None:
            notes.append((relative.split("/")[-1][:10], relative == latest, found))
    waiting = {}
    for day, is_latest, found in reversed(notes):
        for resolved in as_list(found.get("pilot_resolved")):
            waiting.pop(pilot_key(text_of(resolved)), None)
        for item in as_list(found.get("carried")) + as_list(found.get("items")):
            what = text_of(item.get("what")) if isinstance(item, dict) else ""
            if what and item.get("outcome") == "pilot":
                waiting[pilot_key(what)] = (day, what, is_latest)
    earlier = sorted((day, what) for day, what, is_latest in waiting.values() if not is_latest)
    if earlier:
        lines.append("- ждут вашего слова из прошлых записок (старые первыми):")
        lines += [f"  - {day} · {clip(what)}" for day, what in earlier[:HANDOFF_LINE_LIMIT]]
        if len(earlier) > HANDOFF_LINE_LIMIT:
            lines.append(f"  - и ещё {len(earlier) - HANDOFF_LINE_LIMIT} — в записках РП за {PILOT_WINDOW_DAYS} дней")
    return lines


def handoff_lines(opts):
    """The «передача прошлой сессии» part of the message (WP-561 F115, pilot 14.12)."""
    lines = ["Передача прошлой сессии — скажи пилоту, что из этого берёшь сейчас и что откладываешь:"]
    empty, found = [], None
    if opts.sessions_dir:
        found = previous_journal(opts.sessions_dir, opts.wp, opts.journal, skipped=empty)
        if empty:
            # Live 14.12 (WP-510): the latest session left an empty journal, and
            # «журнала нет» read as if there had been no session at all. Said before the
            # «Дальше» line below: that line then belongs to an older session.
            lines.append(f"- последняя сессия {empty[0]} итога не записала (журнал пустой)")
        # The «Дальше» line the pilot last saw opens the handoff (WP-561 F116, 21.12):
        # below the card's next step it sat second, after up to seven lines.
        latest = found[0] if found else None
        # An unconfirmed summary goes first (project 23.12, П4): the pilot has not agreed to it yet.
        lines[1:1] = confirmation_lines(opts.sessions_dir, latest)
        lines += pilot_handoff_lines(opts.sessions_dir, opts.wp, opts.journal, latest)
    card = git_show(opts.gov, f"origin/main:inbox/{opts.wp}/{opts.wp}.md") or ""
    has_label, next_step = card_next_step(card)
    if next_step:
        lines.append("- «Следующий шаг» карточки:")
        lines += [f"  - {line}" for line in capped(next_step, "в карточке")]
    elif has_label:
        lines.append("- поле «Следующий шаг» в карточке есть, но не разобрано: прочитай его в карточке")
    else:
        lines.append("- поля «Следующий шаг» в карточке нет")
    # Only forward-looking text decides the Mac warning: a journal's past-tense
    # line ("проверка на Маке прошла") is not a step to do.
    steps = list(next_step)
    if not opts.sessions_dir:
        lines.append("- журнал прошлой сессии не прочитан: папка журналов не передана")
    else:
        if found is None:
            lines.append("- журнала прошлой сессии этого РП с итогом за два месяца нет")
        else:
            relative, source, journal = found
            lines.append(f"- журнал прошлой сессии {relative} ({source}):")
            lines += [f"  - {line}" for line in capped(journal, f"в {relative}")]
            if source == "записка":
                steps += journal
    if sys.platform != "darwin" and any(MAC_ONLY_RE.search(line) for line in steps):
        lines.append("- ⚠ шаг помечен «на маке», а сессия открыта не на Маке: проверь, можно ли делать его здесь")
    return lines


def safe_handoff_lines(opts):
    """handoff_lines, but a defect in it costs one line, never the whole opening message."""
    try:
        return handoff_lines(opts)
    except Exception as error:  # the opening message must survive any defect of this addition
        print(f"session-open-message: handoff not built: {type(error).__name__}: {error}", file=sys.stderr)
        return [f"Передача прошлой сессии не собрана ({type(error).__name__}): прочитай «Осталось» карточки"]


def claims_lines(opts):
    """Phases other sessions hold (WP-561 F119); a separate process, so its limit is hard."""
    if not os.path.isfile(CLAIMS_SCRIPT):
        return []
    try:
        done = subprocess.run([sys.executable, CLAIMS_SCRIPT, "open", "--gov", opts.gov, "--wp", opts.wp],
                              capture_output=True, encoding="utf-8", errors="replace", check=True, timeout=CLAIMS_LIMIT_SEC)
    except (OSError, subprocess.SubprocessError) as error:
        print(f"session-open-message: claims not read: {type(error).__name__}: {error}", file=sys.stderr)
        return ["Занятые фазы не прочитаны: до первой правки проверь их командой show"]
    return done.stdout.splitlines()


def render(opts):
    entries = []
    if opts.inbox_new not in ("0", "unknown", ""):
        mailbox = git_show(opts.gov, f"origin/main:inbox/{opts.wp}/INBOX.md")
        entries = new_entries(mailbox) if mailbox is not None else []
    answer_required = opts.inbox_new != "0" or opts.verdict != "none"
    wp_label = wp_ru(opts.wp)
    title = card_title(opts.gov, opts.wp)
    lines = [
        "--- Сообщение пилоту (показать до первого изменения) ---",
        f"**Изменение пойдёт по {wp_label}**{f' «{title}»' if title else ''}: {opts.task or 'задача не указана'}",
        f"> **Сессия:** {opts.session_id} · журнал {opts.journal} · беседа {opts.conversation or 'нет'}",
    ]
    # The inbox gate already enforces the mail; the block names it only when
    # there is something new (pilot 09.12: "явно пиши РП, без почты").
    if entries:
        lines.append(f"Новые письма {wp_label}:")
        lines += [f"- {entry_id}: {summary or 'без выжимки'}" for entry_id, summary in entries]
    lines.append(f"Карточка и фазы с прошлой сессии ({opts.last_session or 'не записана'}):")
    lines += [f"- {change}" for change in card_changes(opts.gov, opts.wp, opts.last_session)]
    lines += claims_lines(opts)
    lines += safe_handoff_lines(opts)
    lines.append(f"Ритуал: {RITUAL_TEXT.get(opts.verdict, RITUAL_TEXT['full'])}")
    if answer_required:
        reasons = []
        if opts.inbox_new != "0":
            reasons.append("разбор почты")
        if opts.verdict != "none":
            reasons.append("Ритуал")
        lines.append(f"Ответ пилота: нужен ({', '.join(reasons)}) — дождись его до первого изменения.")
    else:
        lines.append("Ответ пилота: не требуется — покажи это сообщение и продолжай работу в том же ходе.")
    lines.append("--- конец сообщения ---")
    print("\n".join(lines))
    if opts.conversation and opts.conversation != "нет" and opts.state_dir:
        write_state(opts, "\n".join(lines))


def wp_ru(wp):
    """"WP-561" -> "РП-561"."""
    return "РП-" + wp[3:] if wp.startswith("WP-") else wp


def card_title(gov, wp):
    """The card's `title:` as origin holds it, or ""."""
    card = git_show(gov, f"origin/main:inbox/{wp}/{wp}.md") or ""
    match = re.search(r'^title:\s*"?(.*?)"?\s*$', card, re.MULTILINE)
    return match.group(1) if match else ""


def write_state(opts, message):
    if not re.fullmatch(r"[A-Za-z0-9._-]+", opts.conversation):
        print("session-open-message: conversation id unsafe, state not written", file=sys.stderr)
        return
    state = {
        "schema": 1,
        "guard_session_id": opts.session_id,
        "wp": opts.wp,
        "written_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "message": message,
    }
    os.makedirs(opts.state_dir, exist_ok=True)
    path = os.path.join(opts.state_dir, opts.conversation + ".json")
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(state, f, ensure_ascii=False)
    os.replace(tmp, path)


def assistant_text_since(transcript, since):
    """Text of the agent's messages recorded at or after `since` (UTC, second precision)."""
    sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".claude", "hooks", "lib"))
    import ritual_signature as rs  # noqa: E402  (shared transcript reader of the hooks)

    texts = []
    for record in rs.read_transcript(transcript):
        if rs.role_of(record) != "assistant":
            continue
        # A record without a time cannot be placed after the opening.
        stamp = str(record.get("timestamp", ""))[:19]
        if not stamp or stamp < since[:19]:
            continue
        text = rs.message_text(record)
        if text:
            texts.append(text)
    return "\n".join(texts)


def check(opts):
    path = os.path.join(opts.state_dir, opts.conversation + ".json")
    try:
        with open(path, encoding="utf-8") as f:
            state = json.load(f)
    except FileNotFoundError:
        return {"applies": False}
    text = assistant_text_since(opts.transcript, state["written_at"])
    # Required (pilot 09.12): the session id and the WP the change goes to.
    missing = [] if state["guard_session_id"] in text else [state["guard_session_id"]]
    number = state["wp"][3:] if state["wp"].startswith("WP-") else state["wp"]
    if not re.search(rf"(?:WP|РП)[-‑–—]? ?{re.escape(number)}(?!\d)", text):
        missing.append(wp_ru(state["wp"]))
    return {
        "applies": True,
        "shown": not missing,
        "missing": missing,
        "guard_session_id": state["guard_session_id"],
        "wp": state["wp"],
        "message": state.get("message", ""),
    }


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    sub = parser.add_subparsers(dest="command", required=True)
    rend = sub.add_parser("render")
    for name in ("--gov", "--wp", "--session-id", "--journal", "--verdict"):
        rend.add_argument(name, required=True)
    rend.add_argument("--task", default="")
    rend.add_argument("--conversation", default="")
    rend.add_argument("--inbox-new", default="unknown")
    rend.add_argument("--last-session", default="")
    rend.add_argument("--state-dir", default="")
    rend.add_argument("--sessions-dir", default="")
    chk = sub.add_parser("check")
    for name in ("--state-dir", "--conversation", "--transcript"):
        chk.add_argument(name, required=True)
    opts = parser.parse_args(argv)
    if opts.command == "render":
        render(opts)
        return 0
    if not re.fullmatch(r"[A-Za-z0-9._-]+", opts.conversation):
        print(json.dumps({"applies": False}))
        return 0
    try:
        result = check(opts)
    except Exception as error:  # a broken check must not stop the tool call: the gate fails open
        print(f"session-open-message: check failed: {type(error).__name__}: {error}", file=sys.stderr)
        result = {"applies": False, "error": str(error)}
    print(json.dumps(result, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
