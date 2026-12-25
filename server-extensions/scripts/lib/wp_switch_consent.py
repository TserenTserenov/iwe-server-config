#!/usr/bin/env python3
"""Pilot consent for switching to another WP inside one conversation (WP-561 F104).

`record` runs in the UserPromptSubmit hook: it turns a pilot message into
{"grant": [...], "revoke": [...] | "all"} stored next to the message in the
pilot-witness journal. `check` runs in `session-guard.sh open`: it compares the
WP being opened with the last working WP of the conversation and looks for an
unused consent.

This is a guard against an accidental switch, not a lock: the agent runs as the
same user as the hook. Parsing is deliberately narrow; a missed consent costs one
extra "yes", a false consent silently defeats the check.

Known limit: if the agent's last reply has not reached the transcript yet and the
pilot answers "yes" twice in a row, the second one is read against the older reply.
"""
import argparse
import json
import re
import sys
from datetime import datetime, timezone
from pathlib import Path

WINDOW_SECONDS = 2 * 60 * 60
TRANSCRIPT_TAIL_BYTES = 1024 * 1024

# "РП-561", "Рп561", "РП №561", "wp 561", "РП-608/581"
WP_MENTION = re.compile(
    r"(?<![\w-])(?:рп|wp)[\s\-‑–№]{0,2}([1-9][0-9]{0,3}(?:/[1-9][0-9]{0,3})*)(?![\w])",
    re.IGNORECASE,
)
QUOTES = (r"«[^«»]*»", r"“[^“”]*”", r"„[^„“]*“", r'"[^"\n]*"')
ORDER_VERBS = frozenset(
    "сделай сделайте делай делайте реализуй реализуйте займись займитесь переходи переходите "
    "перейди перейдите переходим перейдем продолжай продолжайте продолжи продолжите "
    "вернись вернитесь вернемся".split()
)
INFINITIVES = frozenset("сделать реализовать перейти".split())  # orders only after "нужно" / "надо"
WEAK_VERBS = frozenset("давай давайте теперь".split())  # orders only when the number ends the phrase
FILLERS = frozenset("на по над к ка теперь сейчас пожалуйста же ж все".split())
NOT_NOW = frozenset(
    "не нет ни отмена отменить стоп подожди подождите погоди погодите оставь оставьте "
    "позже потом рано ли если когда".split()
)
QUESTION_WORDS = frozenset("что как где почему зачем сколько какой какая какие".split())
REFUSAL_AFTER = (
    "не трогай", "не трогайте", "не делай", "не делайте", "пока не", "ни при",
    "отложим", "позже", "потом", "завтра", "после", "закрыт", "ждет",
)
ADDRESS_TAIL = ORDER_VERBS | frozenset("псз сз продолжаем начинаем начинай начинайте".split())
STOP_WORDS = frozenset("стоп отмена отменяю отбой подожди подождите погоди погодите передумал передумала".split())
STOP_PHRASE = re.compile(r"(?<![а-я])не (?:переходи(?:те)?|переходим|переходить|надо|нужно|делай(?:те)?|трогай(?:те)?)(?![а-я])")
YES_ANSWERS = frozenset(
    ("да", "ок", "окей", "давай", "переходи", "переходите", "переходим", "да переходи",
     "да переходите", "да переходим", "да давай", "ок переходи", "да ок")
)
REPORTED_SPEECH = (
    r"(?<![а-яё])(?:напис|напиш|ответ|пиш|говор|сказ|прос|предлож|переда|отправ|сообщ)[а-яё]*"
    r"[^:\n.!?]*?(?::|,\s*что(?![а-яё]))|отч[её]т[^:\n]{0,40}:[ \t]*\n"
)
BARE_STOP_TOKENS = 3  # a stop word without a WP number revokes only in a message this short


def strip_quoted(text):
    """Drop everything the pilot quotes or pastes: it is not their order."""
    text = re.sub(r"```.*?(```|\Z)", " ", text, flags=re.DOTALL)
    text = re.sub(r"<([a-zA-Z][\w-]*)\b[^>]*>.*?(</\1[^>]*>|\Z)", " ", text, flags=re.DOTALL)
    text = re.sub(r"`[^`\n]*`", " ", text)
    previous = None
    while previous != text:
        previous = text
        for pattern in QUOTES:
            text = re.sub(pattern, " ", text)
    text = re.sub(r'"[^\n]*', " ", text)  # an unpaired quote quotes the rest of its line
    # Someone else's words, or words dictated for someone else: after a speech or forwarding
    # verb and a colon ("Кими просит: …", "отправь в почту: …"), or ", что …"
    # ("напиши Андрею, что …"), and after a line ending with "отчёт ...:".
    text = re.split(REPORTED_SPEECH, text, maxsplit=1, flags=re.IGNORECASE)[0]
    kept = [line for line in text.splitlines()
            if not re.match(r"\s*>|\W*Дальше\b[^:\n]{0,12}:", line)]
    return re.sub(r"https?://\S+|\]\([^)]*\)", " ", "\n".join(kept))


def sentences(text):
    """Split on sentence punctuation and blank lines; a single newline joins lines."""
    parts = re.split(r"(?<=[.!?…;])\s+|\n\s*\n", strip_quoted(text))
    return [" ".join(part.split()) for part in parts if part.strip()]


def tokens(sentence):
    """Lowercase words; every WP mention becomes one token "wp:561" / "wp:608/581"."""
    marked = WP_MENTION.sub(lambda m: f" wpmention{m[1].replace('/', 'x')} ", sentence)
    marked = marked.lower().replace("ё", "е")
    marked = re.sub(r"в пир[\s-]?сес+ии( с [а-я]+( и [а-я]+)?)?", " ", marked)
    words = re.findall(r"[a-zа-я0-9]+(?:-[a-zа-я0-9]+)*", marked)
    return ["wp:" + w[len("wpmention"):].replace("x", "/") if w.startswith("wpmention") else w for w in words]


def numbers(token):
    return [int(n) for n in token[3:].split("/")]


def mentions(words):
    return [w for w in words if w.startswith("wp:")]


def _ends_phrase(words, index):
    """Nothing but phase numbers after the WP token."""
    return all(re.fullmatch(r"ф[0-9]+", word) for word in words[index + 1:])


def _is_order_verb(words, verb_at, wp_at):
    verb = words[verb_at]
    if verb in ORDER_VERBS:
        return True
    if verb in INFINITIVES:
        return verb_at > 0 and words[verb_at - 1] in ("нужно", "надо")
    return verb in WEAK_VERBS and _ends_phrase(words, wp_at)


def _verb_orders(sentence, words):
    """WP tokens that are the direct object of an order verb. A question orders nothing."""
    if sentence.endswith("?"):
        return []
    verbs = ORDER_VERBS | INFINITIVES | WEAK_VERBS
    found = []
    for index, word in enumerate(words):
        if not word.startswith("wp:"):
            continue
        verb_at = index - 1
        while verb_at >= 0 and words[verb_at] in FILLERS and words[verb_at] not in verbs:
            verb_at -= 1
        if verb_at < 0 or not _is_order_verb(words, verb_at, index):
            continue
        refused = NOT_NOW.intersection(words[max(0, verb_at - 3):verb_at])
        if not refused and not " ".join(words[index + 1:index + 4]).startswith(REFUSAL_AFTER):
            found.append(word)
    return found


def _starts_with_wp(sentence, words):
    """A short address: "РП-N", "РП-N Ф3", "РП-N ПСЗ", "РП-N, начинаем ..."."""
    if not words or not words[0].startswith("wp:") or len(mentions(words)) != 1:
        return []
    if sentence.endswith("?") or (NOT_NOW | QUESTION_WORDS).intersection(words):
        return []
    rest = [word for word in words[1:] if not re.fullmatch(r"ф[0-9]+", word)]
    return [words[0]] if not rest or rest[0] in ADDRESS_TAIL else []


def _asked_switch(previous_reply):
    """WP numbers of the single question "Перейти на РП-N?" in the agent's reply."""
    if not previous_reply:
        return []
    questions = [s for s in sentences(re.sub(r"[*_]", "", previous_reply)) if s.endswith("?")]
    if len(questions) != 1:
        return []
    words = tokens(questions[0])
    if len(words) == 3 and words[:2] == ["перейти", "на"] and words[2].startswith("wp:"):
        return numbers(words[2])
    return []


def _revocation(words, message_length, ordered):
    """What this sentence takes back: a set of WP numbers, "all", or nothing."""
    text = " ".join(words)
    phrase = STOP_PHRASE.search(text)
    # "не надо длинных отчётов" is about reports: the phrase has to point at a WP or a switch.
    aimed = phrase and re.match(r"(?: (?:на |пока |делать )?wp:| переходить| переходи|$)", text[phrase.end():])
    # "передумал, сделайте РП-700": a stop word before the order does not cancel it.
    from_here = next(i for i, w in enumerate(words) if w.startswith("wp:")) if ordered else 0
    stopped = STOP_WORDS.intersection(words[from_here:]) or text == "нет"
    if not (aimed or stopped):
        return None
    named = {n for token in mentions(words) for n in numbers(token)}
    if named:
        return named
    return "all" if message_length <= BARE_STOP_TOKENS or (aimed and not stopped) else None


def parse_message(prompt, previous_reply=None):
    """Return {"grant": [...], "revoke": [...] | "all"}; empty dict when neither.

    Sentences are read in order: a later order overrides an earlier "stop" and
    a later "stop" cancels an earlier order of the same message.
    """
    parsed = [(s, tokens(s)) for s in sentences(prompt)]
    length = sum(len(words) for _, words in parsed)
    orders, revoke = set(), set()
    for position, (sentence, words) in enumerate(parsed):
        found = _verb_orders(sentence, words)
        if position == 0:
            found += _starts_with_wp(sentence, words)
        orders.update(found)
        taken_back = _revocation(words, length, bool(found))
        if taken_back == "all":
            orders, revoke = set(found), "all"
        elif taken_back:
            orders = {t for t in orders if not taken_back.intersection(numbers(t))}
            if revoke != "all":
                revoke |= taken_back

    grant = numbers(orders.pop()) if len(orders) == 1 else []
    if " ".join(w for _, words in parsed for w in words) in YES_ANSWERS:
        grant = _asked_switch(previous_reply)

    result = {}
    if grant:
        result["grant"] = grant
    if revoke:
        result["revoke"] = "all" if revoke == "all" else sorted(revoke)
    return result


def previous_reply_from_transcript(path, prompt):
    """Text of the agent reply the pilot is answering, or None when unsure."""
    try:
        with open(path, "rb") as handle:
            handle.seek(0, 2)
            handle.seek(max(0, handle.tell() - TRANSCRIPT_TAIL_BYTES))
            lines = handle.read().decode("utf-8", "replace").splitlines()
    except OSError:
        return None
    reply, message_id = [], None
    for line in reversed(lines):
        try:
            entry = json.loads(line)
        except ValueError:
            continue
        if entry.get("isSidechain") or entry.get("type") not in ("user", "assistant"):
            continue
        message = entry.get("message") or {}
        content = message.get("content")
        blocks = [{"type": "text", "text": content}] if isinstance(content, str) else content or []
        text = "\n".join(b.get("text", "") for b in blocks if isinstance(b, dict) and b.get("type") == "text")
        if entry["type"] == "assistant":
            if reply and message.get("id") != message_id:
                break
            if text:
                reply.append(text)
                message_id = message.get("id")
        elif text and not entry.get("isMeta"):
            if reply:
                break
            # An earlier pilot message sits between us and the reply: not the reply being answered.
            if text.strip() != prompt.strip():
                return None
    return "\n".join(reversed(reply)) or None


def _mark_fields(path):
    fields = {}
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        key, separator, value = line.partition(": ")
        if separator:
            fields.setdefault(key, value.strip())
    return fields


def conversation_marks(sessions_dir, agent, harness):
    """Open and closed marks of this conversation written by the same agent family."""
    family = ("claude", "claude-code") if agent in ("claude", "claude-code") else (agent,)
    root = Path(sessions_dir)
    if not root.is_dir():
        return []
    marks = []
    for path in root.iterdir():
        if not (path.name.startswith(tuple(f"{name}-" for name in family))
                and path.name.endswith((".open", ".open.closed"))):
            continue
        fields = _mark_fields(path)
        if fields.get("harness_session_id") == harness:
            marks.append(fields)
    return marks


def _wp_number(value):
    match = re.fullmatch(r"(?:[Ww][Pp]-)?([1-9][0-9]*)", value or "")
    return int(match[1]) if match else None


def _opened(mark):
    return mark.get("created_at") or mark.get("opened_at") or ""


def _last_working_wp(marks):
    """WP number of the latest mark that names a WP, or None.

    Marks are stamped to the second. Among marks of the same second the later one
    names the WP it switched from, so a WP that was switched from is not the last.
    Returning to an already left WP within one second stays ambiguous.
    """
    working = [m for m in marks if _wp_number(m.get("wp"))]
    newest = max(map(_opened, working), default=None)
    tied = [m for m in working if _opened(m) == newest]
    left = {_wp_number(m.get("switch_from")) for m in tied}
    current = [m for m in tied if _wp_number(m["wp"]) not in left] or tied
    return _wp_number(current[0]["wp"]) if current else None


def _pending_grant(journal):
    """The latest grant of the conversation, after later revocations: (ts, {numbers})."""
    pending_ts, pending = None, set()
    try:
        lines = Path(journal).read_text(encoding="utf-8", errors="replace").splitlines()
    except FileNotFoundError:
        return None, set()
    for line in lines:
        try:
            record = json.loads(line)
        except ValueError:
            continue
        switch = record.get("switch") if isinstance(record, dict) else None
        if not isinstance(switch, dict) or record.get("suspected_wakeup"):
            continue
        revoke = switch.get("revoke")
        if revoke == "all":
            pending = set()
        elif revoke:
            pending -= set(revoke)
        if switch.get("grant"):
            pending_ts, pending = record.get("ts"), set(switch["grant"])
    return pending_ts, pending


def _age_seconds(ts, now):
    """Seconds since `ts`; an unreadable stamp counts as too old, not as a broken check."""
    try:
        moment = datetime.strptime(ts, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
    except (TypeError, ValueError):
        return float("inf")
    return (now - moment).total_seconds()


def check(sessions_dir, journal, agent, harness, wp, now=None):
    """Verdict for opening `wp`: first | same | consented | missing."""
    now = now or datetime.now(timezone.utc)
    target = _wp_number(wp)
    marks = conversation_marks(sessions_dir, agent, harness)
    previous = _last_working_wp(marks)

    ts, granted = _pending_grant(journal)
    used = {m.get("switch_consent_ts") for m in marks}
    usable = ts if ts and target in granted and ts not in used and _age_seconds(ts, now) <= WINDOW_SECONDS else None

    if previous is None:
        verdict = "first"
    elif previous == target:
        verdict = "same"
    else:
        verdict = "consented" if usable else "missing"
    return {"verdict": verdict, "from": f"WP-{previous}" if previous else None, "consent_ts": usable}


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("record", help="hook input JSON on stdin")
    checker = commands.add_parser("check")
    for name in ("--sessions-dir", "--journal", "--agent", "--harness", "--wp"):
        checker.add_argument(name, required=True)
    args = parser.parse_args(argv)

    if args.command == "record":
        data = json.load(sys.stdin)
        prompt = data.get("prompt") or ""
        reply = None
        if data.get("transcript_path"):
            reply = previous_reply_from_transcript(data["transcript_path"], prompt)
        result = parse_message(prompt, reply)
        if result:
            print(json.dumps(result))
    else:
        print(json.dumps(check(args.sessions_dir, args.journal, args.agent, args.harness, args.wp)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
