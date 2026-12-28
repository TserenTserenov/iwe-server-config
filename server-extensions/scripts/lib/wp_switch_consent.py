#!/usr/bin/env python3
"""Pilot consent for switching to another WP inside one conversation (WP-561 F104).

`record` runs in the UserPromptSubmit hook (Codex imports `parse_message` instead):
it turns a pilot message into {"grant": [...], "revoke": [...] | "all"} stored next
to the message in the pilot-witness journal. `check` runs in `session-guard.sh open`: it compares the
WP being opened with the last working WP of the conversation and looks for an
unused consent.

This is a guard against an accidental switch, not a lock: the agent runs as the
same user as the hook. Parsing is deliberately narrow; a missed consent costs one
extra "yes", a false consent silently defeats the check.

Known limit: if the agent's last reply has not reached the transcript yet and the
pilot answers "yes" twice in a row, the second one is read against the older reply.
"""
import argparse
import itertools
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
# The exact switch question; the WP title in «» may follow the number.
SWITCH_QUESTION = r"перейти\s+на\s+" + WP_MENTION.pattern + r"(?:\s*«[^«»\n]*»)?\s*\?"
FORM_QUESTION = re.compile(r"\s*" + SWITCH_QUESTION + r"\s*(.*)", re.IGNORECASE | re.DOTALL)
FINAL_QUESTION = re.compile(r"(?:\A|[.!?…;]\s|\n)[\s-]*" + SWITCH_QUESTION + r"\s*\Z", re.IGNORECASE)
NEXT_STEP_LINE = re.compile(r"^\W*Дальше\b[^:\n]{0,12}:.*$", re.MULTILINE)
# Context the editor adds around the pilot's words; everything else in the prompt is theirs.
EDITOR_CONTEXT = re.compile(r"<(ide_\w+|system-reminder)\b[^>]*>.*?</\1>", re.DOTALL)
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
    "позже потом затем рано ли если когда".split()
)
QUESTION_WORDS = frozenset("что как где почему зачем сколько какой какая какие".split())
REFUSAL_AFTER = (
    "не трогай", "не трогайте", "не делай", "не делайте", "пока не", "ни при",
    "закрыт", "ждет",
)
# An order to switch later is not a consent to switch now. These are matched on normalized
# words and only where they belong to the switch: "сделай РП-700, завтра посмотрю" is an order.
LINK = r"(?:но|только|лишь|а|и|просто|однако|хотя|правда|лучше|давай|можно|да|ок|уже|тогда)"
# The next step of the ordered work. A closed list: endings do not tell "заливай" from "если".
DO_NEXT = r"(?:заливай|залей|закрывай|закрой|запушь|опубликуй|напиши|проверь|пришли|покажи|доложи)(?:те)?\b"
LATER = (
    rf"(?:не (?:прямо |совсем )?(?:сейчас|сегодня|сразу)|потом(?! {DO_NEXT})|отложим|(?:как|когда) скажу|"
    r"(?:чуть |немного )?(?:позже|попозже)|(?:после)?завтра(?: (?:утром|днем|вечером))?|вечером|утром|"
    r"в(?:о)? (?:понедельник|вторник|среду|четверг|пятницу|субботу|воскресенье)|"
    r"(?:на|в) следующ[а-я]+ (?:недел[а-я]|сесси[а-я]|бесед[а-я]|раз)|"
    r"через (?:[а-я0-9]+ )?(?:полчаса|час|минут|день|дня|дней|недел|месяц)[а-я]*)"
)
FIRST = r"(?:сначала|сперва|вначале|перед этим|до этого)"
# "после этого заливай" continues the work; "после этого" and "после этого созвона" postpone it.
AFTER = rf"(?:после(?! (?:этого|чего) {DO_NEXT}))"
CONDITION = rf"(?:если|когда|как только|пока не|как [а-я]+(?:ишь|ешь|ите|ете)\b|{AFTER}|дождись|дождитесь|дождавшись)"
FINISH = r"(?:закр|заверш|законч|додела)[а-я]*(?: (?:с|по|в|над|работу|фазу|сессию)(?= ))*?"
CURRENT = r"текущ[а-я]*|wp:[0-9/]+"
NOT_RIGHT_NOW = re.compile(r"\b(?:не (?:прямо |совсем )?(?:сейчас|сегодня|сразу)|отложим)\b")
# "завтра посмотрю", "через час вернусь": the pilot's own plans, not the time of the switch.
# "позже, я скажу" and "потом посмотрим" are not among them: they put the switch off.
OWN_PLANS = r"(?:(?:я|мы) )?(?:посмотрю|проверю|вернусь|гляну)\b"
LATER_HERE = rf"{LATER}\b(?! {OWN_PLANS})"
TAIL_DEFERS = re.compile(
    rf"(?!и |а )(?:{LINK} )*(?:{LATER_HERE}|{CONDITION}\b|(?:перед этим|до этого)\b)|"
    rf".*\b(?:но|только|лишь|однако|хотя|просто) (?:{LATER_HERE}|{CONDITION}\b|{FIRST}\b)"
)
HEAD_DEFERS = re.compile(rf"(?:.*\b)?(?:{CONDITION}\b.*|{LATER}(?: {LINK})*)")
REFUSING_ANSWER = re.compile(rf"(?:пока )?нет\b|(?:{LINK} )*{LATER_HERE}")
ONLY_DEFERS = re.compile(rf"(?:{LINK} )*{LATER}(?: (?:{LINK}|{LATER}))*")
FINISH_FIRST = re.compile(
    rf"\b(?:{FIRST} (?:[^ ]+ ){{0,6}}?|(?:но|только) ){FINISH} (?P<other>{CURRENT}|эт[а-я]+|сесси[а-я]+|фаз[а-я]+)|"
    # "Когда закончишь фазу, напиши" is about the ordered work itself.
    rf"\b(?:после|когда|как только|как) {FINISH} (?P<named>{CURRENT})"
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
# Codex delivers an answer given in its question form as a prompt that is this block and
# nothing else; the same block quoted inside a message is not an answer.
FORM_REPLY = re.compile(
    r"\s*<send_user_message_question_reply>\s*(\[.*\])\s*</send_user_message_question_reply>\s*",
    re.DOTALL,
)
FORM_YES = frozenset("да ок окей перейти переходи переходите переходим".split())
# Between "yes" and the number only these may stand: "Да, исправить в РП-560" agrees,
# "Да, я понял про РП-560" does not.
FORM_AGREE_WORDS = FORM_YES | ORDER_VERBS | INFINITIVES | frozenset(
    "на в по к исправить исправляй исправляйте продолжить работать открыть открывай оформить оформляй".split()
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


def _whole_answer(text):
    """Every word of an answer, quoted ones too: a dropped tail could be "но не сейчас"."""
    text = EDITOR_CONTEXT.sub(" ", text)
    return [] if "?" in text else tokens(text)


def _ends_phrase(words, index):
    """Nothing but phase numbers after the WP token."""
    return not _tail(words, index)


def _tail(words, index):
    """Words after the WP token and its phase numbers."""
    return " ".join(itertools.dropwhile(re.compile(r"ф[0-9]+").fullmatch, words[index + 1:]))


def _is_order_verb(words, verb_at):
    if words[verb_at] in INFINITIVES:
        return verb_at > 0 and words[verb_at - 1] in ("нужно", "надо")
    return words[verb_at] in ORDER_VERBS | WEAK_VERBS


def _finishes_first(text, ordered):
    """The words ask to finish the current work, not the ordered WP, before the switch."""
    return any((match["other"] or match["named"]) not in ordered for match in FINISH_FIRST.finditer(text))


def _defers_previous(words):
    """A sentence that only says when: "Но не сейчас.", "После обеда.", "Но если пройдут тесты."

    "Завтра дедлайн." is urgency, not a delay.
    """
    text = " ".join(words)
    short = (words[0] in ("но", "только") and len(words) <= 4) or (words[0] == "после" and len(words) == 2)
    return bool(ONLY_DEFERS.fullmatch(text) or (short and TAIL_DEFERS.match(text)))


def _is_deferred(words, start, index):
    """The order whose phrase begins at `start` and names the WP at `index` is for later."""
    tail = _tail(words, index)
    return bool(
        HEAD_DEFERS.fullmatch(" ".join(words[:start])) or TAIL_DEFERS.match(tail)
        or NOT_RIGHT_NOW.search(tail) or _finishes_first(" ".join(words), [words[index]])
    )


def _verb_orders(sentence, words):
    """WP tokens that are the direct object of an order verb: (to do now, to do later).

    A question orders nothing.
    """
    now, later = [], []
    if sentence.endswith("?"):
        return now, later
    verbs = ORDER_VERBS | INFINITIVES | WEAK_VERBS
    for index, word in enumerate(words):
        if not word.startswith("wp:"):
            continue
        verb_at = index - 1
        while verb_at >= 0 and words[verb_at] in FILLERS and words[verb_at] not in verbs:
            verb_at -= 1
        if verb_at < 0 or not _is_order_verb(words, verb_at):
            continue
        start = verb_at - (words[verb_at] in INFINITIVES)  # "нужно сделать" is one phrase
        if _is_deferred(words, start, index):
            later.append(word)
        elif (not NOT_NOW.intersection(words[max(0, verb_at - 3):verb_at])
              and not _tail(words, index).startswith(REFUSAL_AFTER)
              and (words[verb_at] not in WEAK_VERBS or _ends_phrase(words, index))):
            now.append(word)
    return now, later


def _starts_with_wp(sentence, words):
    """A short address: "РП-N", "РП-N Ф3", "РП-N ПСЗ", "РП-N, начинаем ...": (now, later)."""
    if not words or not words[0].startswith("wp:") or len(mentions(words)) != 1 or sentence.endswith("?"):
        return [], []
    rest = _tail(words, 0).split()
    addressed = bool(rest) and rest[0] in ADDRESS_TAIL
    if (addressed and TAIL_DEFERS.match(" ".join(rest[1:]))) or ONLY_DEFERS.fullmatch(" ".join(rest)):
        return [], [words[0]]
    if (NOT_NOW | QUESTION_WORDS).intersection(words):
        return [], []
    return ([words[0]] if not rest or addressed else []), []


def asked_switch(previous_reply):
    """WP numbers of the question "Перейти на РП-N?" that closes the agent's reply.

    It has to be the only question and the last thing said. The "Дальше:" line may follow
    when it is about the same switch: otherwise "да" could answer that line instead.
    """
    if not previous_reply:
        return []
    reply = re.sub(r"[*_]", "", previous_reply)
    question = FINAL_QUESTION.search(NEXT_STEP_LINE.sub("", reply))
    if not question:
        return []
    target = "wp:" + question[1]
    # The last line may be the tail of "Остаться или\nперейти на РП-N?" or somebody's quoted words.
    if [tokens(s) for s in sentences(reply) if s.endswith("?")] != [["перейти", "на", target]]:
        return []
    for line in NEXT_STEP_LINE.findall(reply):
        if not {target, "перейти", "переход"}.intersection(tokens(line)):
            return []
    return numbers(target)


def _form_answer_agrees(words, target, explained):
    """A bare "yes", or a short option that starts with one and ends with the asked WP.

    Text after the question ("Или остаться в РП-561") may change what a bare "yes" means.
    """
    if " ".join(words) in YES_ANSWERS or words == ["перейти"]:
        return not explained
    return (len(words) > 1 and words[0] in FORM_YES and words[-1] == target
            and FORM_AGREE_WORDS.issuperset(words[:-1]))


def _parse_form_reply(payload):
    """Consent given in the Codex question form.

    Only a form with the switch question alone grants: an answer to a second question
    ("Когда переходить?") may limit the first one. A refusal counts in any form.
    """
    try:
        pairs = json.loads(payload)
    except ValueError:
        return {}
    answered = []
    for pair in pairs:
        question, answer = (pair.get("question"), pair.get("answer")) if isinstance(pair, dict) else (None, None)
        asked = FORM_QUESTION.fullmatch(question) if isinstance(question, str) else None
        if asked and isinstance(answer, str):
            answered.append(("wp:" + asked[1], bool(asked[2]), answer))
    if len(answered) != 1:
        return {}
    target, explained, answer = answered[0]
    words = _whole_answer(answer)
    if words[:1] == ["нет"]:
        return {"revoke": numbers(target)}
    if len(pairs) == 1 and _form_answer_agrees(words, target, explained):
        return {"grant": numbers(target)}
    return {}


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
    form = FORM_REPLY.fullmatch(prompt)
    if form:
        return _parse_form_reply(form[1])
    parsed = [(s, tokens(s)) for s in sentences(prompt)]
    length = sum(len(words) for _, words in parsed)
    orders, revoke = set(), set()
    finish_first = False
    for position, (sentence, words) in enumerate(parsed):
        text = " ".join(words)
        found, later = _verb_orders(sentence, words)
        if position == 0:
            address = _starts_with_wp(sentence, words)
            found, later = found + address[0], later + address[1]
        if finish_first:  # "Сначала закрой РП-561. Переходи на РП-700."
            found, later = [], later + found
        elif not found and not later:
            finish_first = _finishes_first(text, orders)
            if finish_first or _defers_previous(words):  # "Сделай РП-700. Но не сейчас."
                later = list(orders)
        orders.update(found)
        taken_back = _revocation(words, length, bool(found))
        if not taken_back:
            taken_back = {n for token in later for n in numbers(token)}
        if taken_back == "all":
            orders, revoke = set(found), "all"
        elif taken_back:
            orders = {t for t in orders if not taken_back.intersection(numbers(t))}
            if revoke != "all":
                revoke |= taken_back

    grant = numbers(orders.pop()) if len(orders) == 1 else []
    answer = " ".join(_whole_answer(prompt))
    if answer in YES_ANSWERS:
        grant = asked_switch(previous_reply)
    elif revoke != "all" and (REFUSING_ANSWER.match(answer) or _finishes_first(answer, orders)):
        revoke.update(asked_switch(previous_reply))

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
