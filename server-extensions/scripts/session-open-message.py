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
Both commands never fail the caller: errors go to stderr, exit code 0 unless
the arguments are wrong.
"""
import argparse
import datetime
import json
import os
import re
import subprocess
import sys

ENTRY_RE = re.compile(r"^## (И-\d+) · .* · новое$")
SUMMARY_PREFIXES = ("Просьба: ", "Выжимка: ")
PHASE_RE = re.compile(r"^  (Ф\d+): *([^\s#]+)")
SUMMARY_LIMIT = 140
PHASE_LIMIT = 12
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
    """{"ФN": status} from the card's top-level `phases:` mapping (last key wins)."""
    statuses = {}
    inside = False
    for line in card.splitlines():
        if line.startswith("phases:"):
            inside = True
            continue
        if inside:
            if line and not line.startswith(" "):
                break
            match = PHASE_RE.match(line)
            if match:
                statuses[match.group(1)] = match.group(2)
    return statuses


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
    before, after = phase_statuses(base), phase_statuses(current)
    changes = []
    for phase, status in after.items():
        old = before.get(phase)
        if old is None:
            changes.append(f"{phase}: новая ({status})")
        elif old != status:
            changes.append(f"{phase}: {old} → {status}")
    if not changes:
        return [f"статусы фаз с {last_session} не менялись; прочитай «Осталось» карточки"]
    if len(changes) > PHASE_LIMIT:
        rest = len(changes) - PHASE_LIMIT
        changes = changes[:PHASE_LIMIT] + [f"и ещё {rest}"]
    return changes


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
