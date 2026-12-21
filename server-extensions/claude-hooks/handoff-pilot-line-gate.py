#!/usr/bin/env python3
"""Stop gate: the last «Дальше» line the pilot saw is the one the next session gets.

WP-561 F115 §19 (pilot 15.12, "да на три правки передачи"). Live cases 14.12: WP-561
ended with a choice for the pilot and WP-589 with a priority that existed only in the
chat; the next sessions read the handoff note and never saw either. Since note version 2
the agent writes the line into the note first (pilot_line) and copies it into the chat.

Applies to the not yet checked sessions of THIS conversation closed after the rollout: a
closed semaphore (*.open.closed) whose harness_session_id is the Stop event's session_id.
For each it reads <orz_file>.handoff.json and blocks the stop when
  - the note or its pilot_line is missing,
  - the note breaks pilot_line rules (wp-clerk.py pilot_line_problems: a pilot move
    needs a pilot item marked in_pilot_line),
  - the last non-empty line of the reply equals the pilot_line of none of them
    (whitespace and bold aside).
A semaphore carries no close time, so the gate does not guess which close is the newest:
when one turn closed two sessions, the reply shows one line and the other is logged
"not_shown". The chat is fixed to match the note, not the other way round: the note is
already published, the reply can always be rewritten.

At most MAX_BLOCKS blocks per session (the check is repeated on every stop, not skipped
on stop_hook_active); after that the outcome "not_saved" is logged and the stop passes,
so a broken case costs two retries, never a stuck agent. Any defect of the gate itself
fails open: it is logged as outcome "gate_error" (stderr only when the log is unwritable).
Service semaphores of the conversation (no WP, no journal) are not checked.

Usage (Claude Code Stop hook): JSON event on stdin. IWE_HANDOFF_GATE_SINCE overrides the
rollout time (tests).
"""
from __future__ import annotations

import datetime as dt
import importlib.util
import json
import os
import re
import sys
from pathlib import Path

HOOKS = Path(__file__).resolve().parent
sys.path.insert(0, str(HOOKS / "lib"))
import ritual_signature as rs  # noqa: E402  (shared transcript reader of the hooks)

# Second rollout (WP-561 F116, 21.12; first was 2026-12-15T12:00:00Z): the gate failed open
# from 15.12 in conversations with service semaphores; those closes are not checked afterwards,
# a resumed old conversation would get a false block for a line shown days ago.
ROLLOUT = "2026-12-21T12:00:00Z"
MAX_BLOCKS = 2
NEXT_RE = re.compile(r"^[\s>*_]*Дальше:")
DECOR_RE = re.compile(r"[*_]+")


def iwe_root() -> Path:
    return Path(os.environ.get("CLAUDE_PROJECT_DIR") or HOOKS.parents[1])


def load_clerk(root: Path):
    spec = importlib.util.spec_from_file_location("wp_clerk", root / "scripts" / "wp-clerk.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def read_fields(path: Path) -> dict[str, str]:
    fields = {}
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        key, sep, value = line.partition(":")
        if sep and key and " " not in key and key not in fields:
            fields[key] = value.strip()
    return fields


def is_service(fields: dict) -> bool:
    """A service semaphore (extractor-housekeeping-commit-* and the like): no WP and no journal.

    Told apart by fields, not by name: a work session's slug may contain «housekeeping»
    (WP-484, 24.10). Such semaphores carry the conversation id, and until 21.12 their
    missing journal broke the gate for 20 of 23 conversations on the Mac (WP-561 F116).
    """
    return not fields.get("orz_file") and fields.get("wp", "") in ("", "unknown")


def closed_sessions(root: Path, conversation: str, since: str) -> list[tuple[Path, dict]]:
    """Closed work-session semaphores of this conversation opened after the rollout, in name order."""
    found = []
    for sem in sorted((root / ".iwe-runtime" / "sessions").glob("*.open.closed")):
        fields = read_fields(sem)
        if (fields.get("harness_session_id") == conversation and fields.get("created_at", "") >= since
                and not is_service(fields)):
            found.append((sem, fields))
    return found


def shown_line(transcript: str) -> str | None:
    """The last non-empty line of the agent's last message when it is a «Дальше:» line, else None.

    The line must end the reply: a correct line followed by another question would leave
    that question in the chat only.
    """
    last = ""
    for record in rs.read_transcript(transcript):
        if rs.role_of(record) == "assistant":
            text = rs.message_text(record)
            if text and text.strip():
                last = text
    lines = [line for line in last.splitlines() if line.strip()]
    return lines[-1] if lines and NEXT_RE.match(lines[-1]) else None


def normal(line: str) -> str:
    return " ".join(DECOR_RE.sub("", line).split()).lstrip("> ")


def note_of(clerk, fields: dict) -> tuple[dict | None, list[str]]:
    """The session's handoff note and what keeps its pilot_line from travelling (no chat check)."""
    directory, journal = fields.get("orz_sessions_dir", ""), fields.get("orz_file", "")
    if not directory or not journal:
        return None, [(f"у сессии {fields.get('session_id') or '?'} в отметке нет журнала "
                       "(orz_sessions_dir, orz_file): записку не найти; закрой сессию с журналом и запиской")]
    note_path = Path(directory) / journal
    note_path = note_path.with_name(note_path.name.removesuffix(".md") + ".handoff.json")
    if not note_path.is_file():
        return None, [f"передаточной записки нет ({note_path}): напиши её с полем pilot_line и опубликуй"]
    try:
        note = json.loads(note_path.read_text(encoding="utf-8-sig"))
    except ValueError as error:
        return None, [f"записка {note_path} не читается как JSON: {error}"]
    if not isinstance(note, dict) or "pilot_line" not in note:
        return None, [f"в записке {note_path.name} нет pilot_line: впиши строку «Дальше» этого ответа и опубликуй записку"]
    return note, clerk.pilot_line_problems(note)


def state_path(root: Path, sem: Path) -> Path:
    return root / ".iwe-runtime" / "handoff-stop" / (sem.name + ".json")


def read_state(path: Path) -> dict:
    """A half-written state file counts as empty: a lost counter costs one extra block, never the check."""
    try:
        state = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}
    return state if isinstance(state, dict) else {}


def save(path: Path, state: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(state, ensure_ascii=False), encoding="utf-8")


def log(root: Path, record: dict) -> None:
    path = root / ".iwe-runtime" / "wp-clerk" / "pilot-line.jsonl"
    path.parent.mkdir(parents=True, exist_ok=True)
    record = {"at": dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds"), **record}
    with path.open("a", encoding="utf-8") as f:
        f.write(json.dumps(record, ensure_ascii=False) + "\n")


def decide(event: dict, root: Path) -> dict | None:
    """The Stop hook output ({"decision": "block", ...}) or None to let the stop pass."""
    conversation = event.get("session_id") or ""
    since = os.environ.get("IWE_HANDOFF_GATE_SINCE") or ROLLOUT
    pending = [(sem, fields, read_state(state_path(root, sem)))
               for sem, fields in closed_sessions(root, conversation, since)]
    pending = [entry for entry in pending if not entry[2].get("done")]
    if not pending:
        return None
    clerk = load_clerk(root)
    shown = shown_line(event.get("transcript_path", ""))
    checked = [(sem, fields, state, *note_of(clerk, fields)) for sem, fields, state in pending]
    lines = [note["pilot_line"] for *_, note, problems in checked if note is not None and not problems]
    matched = shown is not None and any(normal(shown) == normal(line) for line in lines)
    problems = [p for *_, problems in checked for p in problems]
    if lines and not matched:
        problems.append("последняя строка ответа не совпадает с записанной в записке; "
                        "закончи ответ ровно этой строкой: " + " или ".join(lines))
    if not problems:
        for sem, fields, state, note, _ in checked:
            outcome = "ok" if normal(note["pilot_line"]) == normal(shown) else "not_shown"
            save(state_path(root, sem), {**state, "done": True, "outcome": outcome})
            log(root, record(sem, fields, outcome, shown))
        return None
    blocks = max(state.get("blocks", 0) for _, _, state, _, _ in checked)
    if blocks >= MAX_BLOCKS:
        for sem, fields, state, _, _ in checked:
            save(state_path(root, sem), {**state, "done": True, "outcome": "not_saved"})
            log(root, {**record(sem, fields, "not_saved", shown), "problems": problems})
        print("handoff-pilot-line-gate: строка «Дальше» не сохранена в записке после "
              f"{MAX_BLOCKS} попыток; следующее открытие на этой машине скажет об этом", file=sys.stderr)
        return None
    for sem, fields, state, _, _ in checked:
        save(state_path(root, sem), {**state, "blocks": blocks + 1})
        log(root, {**record(sem, fields, "blocked", shown), "problems": problems})
    reason = ("Передача следующей сессии (РП-561 Ф115): " + "; ".join(problems)
              + ". Исправь и закончи ответ строкой «Дальше» из записки.")
    return {"decision": "block", "reason": reason}


def record(sem: Path, fields: dict, outcome: str, shown: str | None) -> dict:
    """A log line; orz_file lets the next opening tie a "not_saved" to the journal it shows."""
    return {"sem": sem.name, "wp": fields.get("wp"), "session": fields.get("session_id"),
            "orz_file": fields.get("orz_file"), "outcome": outcome, "shown": shown}


def defect_records(root: Path, conversation: str | None, reason: str) -> list[dict]:
    """One gate_error line per unchecked session of the conversation, so the next opening of
    that WP can name it by journal; one line for the conversation when the scan itself fails."""
    try:
        since = os.environ.get("IWE_HANDOFF_GATE_SINCE") or ROLLOUT
        sessions = [(sem, fields) for sem, fields in closed_sessions(root, conversation or "", since)
                    if not read_state(state_path(root, sem)).get("done")]
    except Exception as scan_error:  # the defect may sit in the scan: keep both reasons
        return [{"outcome": "gate_error", "conversation": conversation, "error": reason,
                 "scan_error": f"{type(scan_error).__name__}: {scan_error}"}]
    if not sessions:
        return [{"outcome": "gate_error", "conversation": conversation, "error": reason}]
    return [{**record(sem, fields, "gate_error", None), "conversation": conversation, "error": reason}
            for sem, fields in sessions]


def report_defect(event: object, error: Exception) -> None:
    """The gate's own defect goes to its journal as gate_error: a silent fail-open hid the
    broken check for six days (WP-561 F116, 21.12). No state is saved: the next stop retries."""
    conversation = event.get("session_id") if isinstance(event, dict) else None
    reason = f"{type(error).__name__}: {error}"
    root = iwe_root()
    try:
        for entry in defect_records(root, conversation, reason):
            log(root, entry)
    except Exception as log_error:  # the journal is unwritable too: stderr is the last channel
        print(f"handoff-pilot-line-gate: проверка не выполнена ({reason}); запись в журнал не удалась "
              f"({type(log_error).__name__}: {log_error}); беседа {conversation}", file=sys.stderr)
        return
    print(f"handoff-pilot-line-gate: проверка не выполнена: {reason}", file=sys.stderr)


def main() -> int:
    event = None
    try:
        event = json.load(sys.stdin)
        result = decide(event, iwe_root())
    except Exception as error:  # the gate must never stop the agent by its own defect
        report_defect(event, error)
        return 0
    if result:
        print(json.dumps(result, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
