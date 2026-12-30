#!/usr/bin/env python3
"""A12 unsolicited-close detector (WP-561, peer-session 2026-09-29-19-wp561-close-proposal-bias).

Prints the offending final line and exits 0 when BOTH hold:
  A. the last non-empty line of the assistant's final text proposes or awaits
     closing the session;
  B. the last HUMAN pilot message has no positive intent to close.
Prints nothing otherwise. Never raises on malformed input (a Stop hook must not
break the turn): unreadable transcript means no signal.

Usage: a12-unsolicited-close.py <transcript.jsonl>
       a12-unsolicited-close.py --prompt-intends-close   (prompt on stdin, prints yes|no)
       a12-unsolicited-close.py --valid-prefix <regex>   (prompt on stdin, prints offset of the first command match)
       a12-unsolicited-close.py --answers-question-about-object <transcript.jsonl>
                                                         (prompt on stdin, prints the question it answers or "")
       a12-unsolicited-close.py --mask-quotes            (prompt on stdin, prints it with quoted spans blanked)
       a12-unsolicited-close.py --shorthand              (prompt on stdin, prints "psz|sz whole|trailing" or "")
       a12-unsolicited-close.py --shorthand-verdict      (as --shorthand, "miss" or "none"; writes the recognition log)
"""
import datetime
import json
import os
import re
import sys

# Lexicon of close proposals in the assistant's line. Words only, no logic:
# the pilot-intent check below is what keeps this from firing on real commands.
CLOSE_PROPOSAL_RE = re.compile(
    r"закрывай|закрываем\s+(?:эту\s+|данную\s+)?(?:сессию|разговор)"
    r"|закрыть\s+(?:эту\s+|данную\s+)?(?:сессию|разговор)"
    r"|закрыти[ея]\s+сессии|триггер\w*\s+закрыти|можно\s+закрывать"
    # Asking for the publish word or the pilot's shorthands (WP-605, 25.11.2026: 81 of 514
    # turns asked for «закрывай/заливай/ПСЗ/СЗ»; pack rule 6.5 forbids both). Quoted and
    # after an ask verb only: "поручение «ПСЗ» выполнено" or a rule naming «заливай» is a
    # report, not an ask (Fable review 25.11).
    r"|(?:сказать|скажите|скажи|написать|напишите|напиши|ответить|ответьте|ответь)"
    r"\s+«\s*(?:заливай|запуши|псз|сз)\s*[»,.!]",
    re.IGNORECASE,
)

# Pilot lexicon: a positive intent must be an imperative, not a mention.
# Includes push phrases (CLAUDE.md §2 rule 2 treats them as close triggers) and
# the slash commands whose command block is otherwise a synthetic record.
# "закрой шаг / фазу / пункт ..." names a non-session object, so it is not a
# close command (РП-605, 30.10.2026: a pasted "закрой шаг «...»" armed the
# close obligation and blocked a commit): closes_another_object() below. Its object
# list is explicit (P13): "закрой задачу / РП / сессию" stay close triggers, extend
# only from misses.
PUSH_WORD_RE = re.compile(r"заливай|запуши|запушь", re.IGNORECASE)
CLOSE_INTENT_RE = re.compile(
    r"(?:закрывай|закрываю|закрой(?:те)?|закрываем|закроем)\b"
    r"|можно\s+закрывать|пора\s+закрыва"
    r"|" + PUSH_WORD_RE.pattern +
    r"|/(?:day|week|month|quick)-close\b|/run-protocol\s+(?:day-|week-|month-)?close\b",
    re.IGNORECASE,
)
STANDALONE_ALL_RE = re.compile(r"^\s*вс[её]\W*$", re.IGNORECASE)

# The object of a close word, when it is not the session (WP-616 F28, 29.12: ten bug files
# since 30.09, each one a commit blocked by «закрывай Ф80», «закрой #1715», «закрой четыре
# факта», «№1769 закрывай»).
OBJECT_CODE = r"(?:ф[ -]?\d+|[идц]-?\d+|[#№][ \t]?\d+|pr)"
NUMBER_WORD = r"(?:\d+(?!:\d)|два|две|три|четыре|пять|шесть|семь|восемь|девять|десять)"
# «закрывай 5 минут осталось», «закрывай две сессии»: the number does not count objects.
NOT_COUNTED = r"(?![ \t]+(?:\w+[ \t]+)?(?:мин|час|сек|день|дня|дней|недел|раз\b|процент|сесси|разговор|бесед|чат))"
OBJECT_NOUN = (
    r"(?:(?:шаг|этап|фаз|пункт|строк|вопрос|issue|тикет|баг|ошибк|файл|окн|вкладк|ветк|запрос|обращени"
    r"|дыр|пробел|хвост|долг|факт|письм|заявк|отметк|репозитори|доступ)\w*|задачи|задач|дел[оа])"
)
# Words that may stand between the close word and its noun: «все просроченные отметки».
OBJECT_MODIFIER = (
    r"(?:\w*(?:ый|ий|ой|ую|юю|ые|ие|их|ых|ое|ее|ого|его)|эт\w+|вс[её]|весь|всю|сво\w|мо\w|наш\w*|обе|оба"
    r"|тот|ту|те|ещ[её]|также|сначала|тогда|уже|теперь|пожалуйста)"
)
# «закрывай все пункты выполнены»: a statement about the points, the close is the session's.
# Whole word forms only: «закрой фазу проверки» names the phase.
NOT_A_STATEMENT = (
    r"(?![ \t]+(?:(?:уже|вс[её]|больше|был[аио]?)[ \t]+){0,2}"
    r"(?:(?:(?:выполн|законч|заверш|провер|реш|исправл|подчищ|устран|почин|см[её]рж|отправл|одобр|получ"
    r"|обновл|удал)(?:ен|ён)|готов|сделан|доделан|разобран|закрыт|слит|влит|залит|принят|снят|выдан)[аоы]?"
    r"|(?:провер|сл|вл|зал|законч|исправ|отправ)ил|сделал|закрыл|осталось|нет(?=[ \t]*(?:[.,;!\n]|$))"
    r"|есть(?![ \t]+ли\b))(?!\w))"
)
CLOSE_WORD_RE = re.compile(r"закр(?:ыва(?:й|ю|ем)|ой(?:те)?|оем)\b", re.IGNORECASE)
OBJECT_AFTER_RE = re.compile(
    r"\w+[ \t]+(?:" + OBJECT_MODIFIER + r"[ \t]+){0,3}"
    r"(?:" + OBJECT_CODE + r"|" + NUMBER_WORD + r"(?!\w)" + NOT_COUNTED + r"|" + OBJECT_NOUN + r")(?!\w)"
    + NOT_A_STATEMENT +
    # «закрывай как дубль» marks an item, «закрывай как закончишь» closes the session. The
    # quotes are already masked with spaces: a wide gap is a quoted mark («как «не нужно»»).
    r"|\w+[ \t]+как(?:[ \t]{4,}|[ \t]+(?:дубл|не[ \t]?нужн|неактуальн|выполненн|сделанн|отклон|отмен))",
    re.IGNORECASE,
)
# «Ф69 закрывай», «№1769 закрывай», «фазы закрывай»: the object opens its clause. In «слил
# №1998 закрывай» and «после Ф80 закрывай» it belongs to the words before it.
OBJECT_BEFORE_RE = re.compile(
    r"(?:^|[.,;:!?\n—–])[ \t]*(?:(?:да|ок|и|а|то|потом|затем)[ \t]+)?(?:" + OBJECT_MODIFIER + r"[ \t]+){0,2}"
    r"(?:" + OBJECT_CODE + r"|(?:фаз|запрос|обращени|пункт)\w*(?:[ \t]+[#№]?\d+)?)[ \t]+(?:тоже[ \t]+)?$",
    re.IGNORECASE,
)
# The session joined to the object is closed as well: «закрывай Ф80, потом сессию». The word
# elsewhere («хук требует твою сессию», «и открой новую сессию») is not about closing it.
BEFORE_SESSION = (
    r"(?:(?:(?!нов|друг|соседн|следующ)" + OBJECT_MODIFIER +
    r"|заодно|сразу|сам(?:[уо]\w*)?|после[ \t]+этого|заканчива\w+|заверша\w+)[ \t]+){0,3}"
)
SESSION_TOO_RE = re.compile(
    r"(?:[.,;\n]|(?<!\w)(?:и|потом|затем|плюс|вместе[ \t]+с))[ \t]*(?<!\w)(?:(?:и|потом|затем)[ \t]+)?"
    + BEFORE_SESSION +
    r"(?:сесси(?:ю|ей)|разговор(?:ом)?|бесед(?:у|ой)|чат(?:ом)?|рп(?![ \t-]*\d)|задачу)(?!\w)"
    r"(?![ \t]+(?:не|пока|остав|продолж)\w*)"
    # «и РП-605» at the end of a sentence; in «и РП-5 обнови» the number has its own verb.
    r"|(?<!\w)(?:и|потом|затем|плюс|вместе[ \t]+с)[ \t]+" + BEFORE_SESSION +
    r"рп[ \t-]*\d+(?:[ \t]+(?:тоже|целиком))?(?=[ \t]*(?:[.,;!\n]|$))", re.IGNORECASE
)
# Only a session close has a reflection question, so its refusal settles what is closed.
# «реф» alone allows for the pilot's typos («рефоексии»), but not «рефакторинга».
REFLECTION_REFUSED_RE = re.compile(
    r"(?<!\w)без\s+реф(?!ак|ер)|(?<!\w)рефл\w*\s+(?:нет|не\s)|(?<!\w)нет\s+рефл", re.IGNORECASE
)

# «да, закрывай»: a bare close word that opens the message and ends its clause. Which thing it
# closes is known only from the question it answers (WP-484, 26.12: the agent asked whether to
# close a repository to outsiders, the answer armed the close of the session).
BARE_CLOSE_ANSWER_RE = re.compile(
    r"\W*(?:(?:да|ага|ок|окей|хорошо|конечно|давай|согласен|согласна|верно)\W+){0,2}"
    r"закр(?:ывай(?:те)?|ываем|ой(?:те)?|оем)[ \t]*(?:[.,;!\n]|$)", re.IGNORECASE)
SESSION_WORD_RE = re.compile(r"(?<!\w)(?:сесси|разговор|бесед|чат(?!\w*бот)|рефл)\w*", re.IGNORECASE)
CLOSE_STEM_RE = re.compile(r"(?<!\w)закры\w*", re.IGNORECASE)
# Only a direct question about the object: «закрыть ли X» or «Закрыть X?» opening the sentence.
# «Все задачи закрыты, что ещё?» and «Удалось закрыть X, что дальше?» report finished work,
# and «закрывай» after them is about the session.
CLOSE_OBJECT_RE = re.compile(
    r"(?:(?<!\w)закр(?:ыть|ывать|ываем|оем)\s+ли"
    r"|^\W*(?:Дальше:\W*вы:\W*)?(?:решить\W+)?закр(?:ыть|ывать|ываем|оем))"
    r"(?:\s+(?:этот|эту|это|сам|сейчас))?\s+(?:"
    + OBJECT_CODE + r"|" + OBJECT_NOUN + r")(?!\w)", re.IGNORECASE)
NEXT_STEP_LINE_RE = re.compile(r"^\W*Дальше:\W*вы:", re.IGNORECASE)

# A negation, question or condition shortly BEFORE the trigger cancels that
# occurrence ("не закрывай", "почему ты пишешь закрывай", "если я скажу закрывай").
NEGATION_BEFORE_RE = re.compile(
    r"(?:\bне\b|\bпока\b|почему|зачем|отчего|\bесли\b|\bкогда\b|скажу|предлагай)[^.!?,;:\n—]{0,25}$",
    re.IGNORECASE,
)

# Text blocks that a user-typed record can carry but a human did not write.
SYNTHETIC_PREFIXES = (
    "<task-notification", "[system notification", "another claude session sent",
    "<agent-message", "<system-reminder", "<local-command-stdout",
    "<local-command-caveat", "<user-prompt-submit-hook",
    "base directory for this skill:", "caveat:",
)
# A slash command typed by the pilot arrives as a command block: keep its
# name and args as the pilot's text ("/day-close"), drop the wrapper tags.
COMMAND_BLOCK_RE = re.compile(r"<command-(?:name|args)>(.*?)</command-(?:name|args)>", re.DOTALL)
# Wrappers that appear INSIDE a human message and must be dropped from it.
INLINE_WRAPPER_RE = re.compile(
    r"<(system-reminder|ide_selection|ide_opened_file)>.*?</\1>", re.DOTALL
)
# WP-561 F110 review (21.12): typographic quotes “…” and „…“ too («он написал “давай тут
# ПСЗ”» is a quote, not the pilot's order), and markdown quote lines ("> ...").
QUOTED_SPAN_RE = re.compile(r"«[^»]*»|\"[^\"]*\"|“[^”]*”|„[^“”]*[“”]|`[^`]*`|```.*?```", re.DOTALL)
BLOCKQUOTE_LINE_RE = re.compile(r"^[ \t]*>.*$", re.MULTILINE)
# A pasted inbox/open-sessions.log line: "YYYY-MM-DD HH:MM | <wp> | <agent> | <note>".
# WP-484 Ф206 (live incident 16.10): a close word inside such a line, copied
# verbatim across hosts during cross-session discussion and never wrapped in
# any quote mark, armed the obligation even though the pilot was quoting
# another session's log entry, not commanding this one to close. Anchored to
# the start of the line so a real command sharing a line with log-like text
# after it is never masked -- only a line that itself opens with the log's own
# timestamp format is pasted content, not something the pilot typed as prose.
# The ISO form "YYYY-MM-DDTHH:MM:SSZ | ..." is the recognition log's own line (F110), also
# indented or behind a grep prefix ("shorthand-recognition.log:12:2026-…", review 21.12).
LOG_LINE_RE = re.compile(
    r"^[ \t]*(?:[^\s|]*?:)?(?:\d+:)?\d{4}-\d{2}-\d{2}(?:\s+|T)\d{2}:\d{2}(?::\d{2})?Z?\s*\|.*$", re.MULTILINE
)
PASTE_PREFIX_LIMIT = 600  # same threshold as close-gate-reminder.sh

# The pilot's shorthands (CLAUDE.md section 9): «ПСЗ» = check with a subagent, push,
# close without reflection; «СЗ» = push and close without reflection.
# WP-561 F81 (21.11, live case on Tsekh: "вноси и долелай и потом ПСЗ" was missed
# because only the whole message counted, pilot decision 17.11). Two forms:
#   whole    -- the message is the shorthand alone;
#   trailing -- the shorthand is the last word after an instruction and follows a
#               boundary: start, punctuation or a connective ("и потом ПСЗ",
#               "доделай. СЗ"). A verb right before it ("ты не понял ПСЗ") is a
#               mention, not a command.
# What may follow the shorthand (WP-484 F337, Fable review 26.11: a free tail let
# "ПСЗ отменяется", "ПСЗ выполнен", "ПСЗ это что такое" count as the command; a false
# hit skips the reflection question without the pilot's word, so the tail is a WHITE
# list): nothing, a polite word, «субагентом ...» / «с субагентом ...» with an optional
# name, «, остальное ...».
# WP-561 F110 (09.12, 270 live messages): the white list also takes the pilot's own
# frequent endings -- «без рефлексии» (with the typos he makes: «ьез», «безь»,
# «рефлексси»), «рефлексии нет» and «продолжим на маке / в новой сессии» (also on the
# next line). Several tails may follow one another.
SHORTHAND_PLAIN_TAIL = (
    r"(?:\W*(?:пожалуйста|спасибо)"
    r"|[ \t,.]*[бь]е[зщ]ь?[ \t]+рефл\w*"
    r"|[ \t,.]*(?:и[ \t]+)?рефлекси\w*[ \t]+нет"
    r"|[ \t,.\n]*(?:и[ \t]+)?продолжим[ \t]+(?:на[ \t]+\w+|в[ \t]+нов\w+[ \t]+\w+))"
)
# A time figure only after a LEADING shorthand («ПСЗ 1 час», «ПСЗ\n2 часа»): after a label
# («оценка: ПСЗ 2 часа») the figure is the label's. Whole unit words only: «минуса» and
# «части» are not units (review 21.12).
SHORTHAND_HOURS_TAIL = r"|[ \t\n]+\d+(?:[.,]\d+)?[ \t]*(?:час(?:а|ов)?|мин(?:ут[аы]?)?|ч)(?!\w)\.?"
SHORTHAND_AGENT_TAILS = (
    r"|[ \t,]+(?:с[ \t]+)?субагент\w*(?:[ \t]+(?:fable|фабл\w*|kimi|кими|codex|кодекс\w*))?"
    r"|[ \t]*,[ \t]*остальное[ \t]+(?:в|на)[ \t]+(?:нов\w+|следующ\w+)[ \t]+(?:сесси\w+|беседе|чате)"
)
SHORTHAND_TAIL = r"(?:" + SHORTHAND_PLAIN_TAIL + SHORTHAND_AGENT_TAILS + r")*"
SHORTHAND_WHOLE_RE = re.compile(r"^\W*(п?сз)\W*$", re.IGNORECASE)
# After punctuation or a line break (a pasted log line) only a bare shorthand or a polite
# word counts; the «субагентом ...» tail needs a connective word before the shorthand.
# «тут ПСЗ» / «здесь СЗ» ("принимаю и тут ПСЗ", "давай тут ПСЗ", "оставь, продолжим на маке.
# тут ПСЗ"): «тут/здесь» counts after a boundary or a connective, so "объясни тут ПСЗ"
# stays a mention. «давай/сейчас/тогда» (F110) count only where a clause starts: after a
# boundary or «и/а» («ок, тогда ПСЗ», «слил и давай ПСЗ»), not after any word ("Кодекс
# предлагает тогда ПСЗ", "что значит давай тут ПСЗ", review 21.12).
SHORTHAND_TRAILING_RE = re.compile(
    r"(?:(?:^|[.,;:!—–\n-])\s*(п?сз)(?!\w)" + SHORTHAND_PLAIN_TAIL + r"*"
    # WP-561 F110, И-54: typos of «потом»/«затем» ("и пото ПСЗ", 10.12) are connectives too.
    r"|(?<!\w)(?:и|а|то|потом|пото|птом|потм|затем|зате|затм|далее|после\s+этого|в\s+конце)"
    r"\s*(п?сз)(?!\w)" + SHORTHAND_TAIL +
    r"|(?:^|[.,;:!—–\n-]|(?<!\w)(?:и|а|то|потом|пото|птом|потм|затем|зате|затм|далее)\s)"
    r"\s*(?:давай\s+)?(?:тут|здесь)\s+(п?сз)(?!\w)" + SHORTHAND_TAIL +
    r"|(?:(?:^|[.,;:!—–\n-])\s*|(?<!\w)(?:и|а)\s+)(?:давай|сейчас|тогда)\s*(п?сз)(?!\w)" + SHORTHAND_TAIL +
    r")\W*$",
    re.IGNORECASE,
)
# «ПСЗ» as the FIRST word with an allowed tail ("ПСЗ субагентом Fable", "ПСЗ, остальное
# в новой сессии", "ПСЗ 1 час"); live cases 22.11, 25.11 and 09.12.
SHORTHAND_LEADING_RE = re.compile(
    r"^\W*(п?сз)(?!\w)(?:" + SHORTHAND_PLAIN_TAIL + SHORTHAND_HOURS_TAIL + SHORTHAND_AGENT_TAILS + r")*\W*$",
    re.IGNORECASE,
)
IF_WORD_RE = re.compile(r"(?<!\w)если(?!\w)", re.IGNORECASE)
# A negation or a question word in the clause right before the shorthand makes it
# a complaint or a refusal, also across a comma: "ты опять не понял, ПСЗ",
# "сделай без ПСЗ", "не — ПСЗ", "вместо ПСЗ". Checked on the text before the
# shorthand with the boundary punctuation stripped. A missed command only brings
# back the reflection question; a false hit would skip it without the pilot's word.
SHORTHAND_CLAUSE_NEGATION_RE = re.compile(
    r"(?<!\w)(?:не|нет|без|вместо|почему|зачем)(?!\w)[^.!?;:\n]{0,30}$", re.IGNORECASE
)
# Another shorthand earlier in the same sentence means both are being named, not
# ordered: "объясни разницу между СЗ и ПСЗ", "ПСЗ, СЗ" (cold review 21.11).
SHORTHAND_NAMED_IN_CLAUSE_RE = re.compile(r"(?<!\w)п?сз(?!\w)[^.!?;\n]*$", re.IGNORECASE)
# "если даже нет, то ПСЗ": a negation INSIDE the «если ..., то» condition is part of
# the condition, not a refusal; only the text before «если» is checked for negation.
SHORTHAND_IF_THEN_RE = re.compile(r"(?<!\w)если(?!\w)[^.!?;\n]*(?<!\w)то$", re.IGNORECASE)
# Foreign speech (reviews 21.12): from a speaker label at a line start ("Кими: всё чисто,
# давай тут ПСЗ"), an introducer with a colon ("вот текст:", "ответ Кими:", "цитата:") or a
# speech verb ("Кими советует", "он написал", "я не писал") on, the rest of the message is
# someone else's words, not the pilot's order. A real order after them is only warned about.
FOREIGN_SPEECH_RE = re.compile(
    r"(?m:^[ \t]*(?-i:[A-ZА-ЯЁ])[\w.-]{0,30}(?:[ \t]+(?-i:[A-ZА-ЯЁ])[\w.-]{0,30})?[ \t]*:)"
    r"|(?<!\w)(?:вот[ \t]+\w+|ответ|цитат[аеуы]|лог|вывод|сообщени[ея]|реплик[аи]|текст|отч[её]т)(?!\w)"
    r"[^.!?\n]{0,40}:"
    r"|(?<!\w)(?:(?:на)?писал[аио]?|пиш(?:ет|ут|ешь)|сказал[аио]?|говор(?:ит|ят|ил[аио]?)|предлага(?:ет|ют)"
    r"|предложил[аио]?|ответил[аио]?|отвечает|совету(?:ет|ют)|советовал[аио]?|цитирую)(?!\w)",
    re.IGNORECASE,
)
# Known trade-off (cold review 21.11): a complaint without a negation word
# ("ты опять ошибся, ПСЗ", "я же просил: ПСЗ") counts as the command; the pilot
# writes the shorthand after a complaint to mean "fix it and ПСЗ" as well.


def _rows(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            for line in fh:
                try:
                    row = json.loads(line)
                except ValueError:
                    continue
                if isinstance(row, dict):
                    yield row
    except OSError:
        return


def _role(row):
    return row.get("type") or row.get("role") or ""


def _content(row):
    return row.get("message", {}).get("content", row.get("content", []))


def _text_blocks(row):
    content = _content(row)
    if isinstance(content, str):
        return [content]
    if not isinstance(content, list):
        return []
    return [b.get("text", "") for b in content if isinstance(b, dict) and b.get("type") == "text"]


def _human_text(row):
    """Human-authored text of a user record, or None if not human.

    tool_result records need no special case: their text is nested inside the
    tool_result block, and only top-level text blocks are read here.
    """
    if _role(row) != "user" or row.get("isMeta"):
        return None
    parts = []
    for text in _text_blocks(row):
        if text.lstrip().startswith("<command-name>"):
            parts.append(" ".join(COMMAND_BLOCK_RE.findall(text)))
            continue
        if text.lstrip().lower().startswith(SYNTHETIC_PREFIXES):
            continue
        parts.append(INLINE_WRAPPER_RE.sub("", text))
    joined = "\n".join(p for p in parts if p.strip()).strip()
    return joined or None


def final_assistant_line(rows):
    """Last non-empty line of the assistant text after the last user record."""
    last_user = max((i for i, r in enumerate(rows) if _role(r) == "user"), default=-1)
    texts = []
    for row in rows[last_user + 1:]:
        if _role(row) == "assistant":
            texts.extend(_text_blocks(row))
    lines = [ln.strip() for ln in "\n".join(texts).splitlines() if ln.strip()]
    return lines[-1] if lines else ""


def last_human_message(rows):
    for row in reversed(rows):
        text = _human_text(row)
        if text:
            return text
    return ""


def mask_quoted_spans(text):
    """Replace quoted spans, markdown quote lines AND pasted session-log lines with
    spaces of the same length (offsets stay valid)."""
    masked = QUOTED_SPAN_RE.sub(lambda m: " " * len(m.group()), text)
    masked = BLOCKQUOTE_LINE_RE.sub(lambda m: " " * len(m.group()), masked)
    return LOG_LINE_RE.sub(lambda m: " " * len(m.group()), masked)


def valid_trigger_starts(text, pattern=CLOSE_INTENT_RE, paste_limit=PASTE_PREFIX_LIMIT):
    """Yield start offsets (in the ORIGINAL text) of occurrences that are commands.

    Quotes are masked with spaces of the SAME length, so an offset here equals
    the offset in the prompt the shell sees: the 600-char paste limit and the
    threshold in close-gate-reminder.sh measure the same prefix.
    """
    stripped = mask_quoted_spans(text)
    session_until = session_named_until(stripped)
    for match in pattern.finditer(stripped):
        if paste_limit is not None and match.start() > paste_limit:
            continue  # buried in pasted text, not a direct command
        if NEGATION_BEFORE_RE.search(stripped[max(0, match.start() - 40):match.start()]):
            continue
        if closes_another_object(stripped, match.start(), session_until):
            continue
        yield match.start()


def session_named_until(text):
    """A close word before this offset closes the session whatever object it names."""
    if REFLECTION_REFUSED_RE.search(text):
        return len(text)
    return max((match.start() for match in SESSION_TOO_RE.finditer(text)), default=0)


def closes_another_object(text, start, session_until):
    """True when the close word at `start` names a phase, a request, a question and the like."""
    if start < session_until or not CLOSE_WORD_RE.match(text, start):
        return False
    if OBJECT_AFTER_RE.match(text, start):
        return True
    line = text[max(0, start - 60):start]
    if start > 60:
        line = "x" + line  # a cut-off beginning is not the beginning of a clause
    return bool(OBJECT_BEFORE_RE.search(line))


def only_closes_another_object(text):
    stripped = mask_quoted_spans(text)
    # Any other command ("/day-close", «можно закрывать») is about the session.
    if any(not PUSH_WORD_RE.match(stripped, start) for start in valid_trigger_starts(text, paste_limit=None)):
        return False
    session_until = session_named_until(stripped)
    return any(closes_another_object(stripped, match.start(), session_until)
               for match in CLOSE_WORD_RE.finditer(stripped, 0, PASTE_PREFIX_LIMIT))


def pilot_intends_to_close(text, paste_limit=PASTE_PREFIX_LIMIT):
    if STANDALONE_ALL_RE.match(text):
        return True
    return next(valid_trigger_starts(text, paste_limit=paste_limit), None) is not None


def pilot_shorthand(text, paste_limit=PASTE_PREFIX_LIMIT):
    """Return (kind, form): kind "psz"|"sz", form "whole"|"trailing"; ("", "") if none.

    Quoted spans are masked first; a question mark at or after the shorthand makes the
    message a question (a question in an earlier sentence does not, WP-561 F110).
    A trailing shorthand after more than `paste_limit` characters is treated like a
    close word buried in pasted text: not a command (same 600 as the close words).
    """
    # The whole-message form is checked before masking: «ПСЗ» typed in quotes as
    # the only content counted before F81 and still does.
    whole = None if "?" in text else SHORTHAND_WHOLE_RE.match(text)
    if whole:
        return ("psz" if whole.group(1).lower() == "псз" else "sz"), "whole"
    stripped = mask_quoted_spans(text)
    leading = None if "?" in stripped else SHORTHAND_LEADING_RE.match(stripped)
    if leading:
        return ("psz" if leading.group(1).lower() == "псз" else "sz"), "trailing"
    trailing = SHORTHAND_TRAILING_RE.search(stripped)
    if not trailing:
        return "", ""
    # group 1: after punctuation, 2: after a connective, 3: after «тут/здесь»,
    # 4: after a clause-initial «давай/сейчас/тогда»
    grp = next(i for i in (1, 2, 3, 4) if trailing.group(i))
    if paste_limit is not None and trailing.start(grp) > paste_limit:
        return "", ""
    # A question mark cancels the command only when it stands at or after the shorthand
    # ("ПСЗ напиши итог?", "можно СЗ?"); a question in an EARLIER sentence is the pilot
    # asking and then ordering ("все ли сделано? И если да, то СЗ").
    if stripped.rfind("?") > trailing.start(grp):
        return "", ""
    # The connective «то» counts only inside an "если ..., то ПСЗ" sentence.
    before = stripped[: trailing.start(grp)]
    if re.search(r"(?<!\w)то\W*$", before, re.IGNORECASE) and not IF_WORD_RE.search(before):
        return "", ""
    clause = stripped[:trailing.start(grp)].rstrip(" \t\n.,;:!—–-")
    if_then = SHORTHAND_IF_THEN_RE.search(clause)
    negation_scope = clause[: if_then.start()].rstrip(" \t\n.,;:!—–-") if if_then else clause
    if SHORTHAND_CLAUSE_NEGATION_RE.search(negation_scope) or SHORTHAND_NAMED_IN_CLAUSE_RE.search(clause):
        return "", ""
    if FOREIGN_SPEECH_RE.search(before):
        return "", ""
    return ("psz" if trailing.group(grp).lower() == "псз" else "sz"), "trailing"


def pilot_own_words(text, paste_limit=PASTE_PREFIX_LIMIT):
    """The part of a message that is the pilot's own words, offsets kept: quotes, «>» lines
    and pasted log lines blanked, nothing past the paste limit or the start of foreign speech."""
    own = mask_quoted_spans(text)
    if paste_limit is not None:
        own = own[:paste_limit]
    foreign = FOREIGN_SPEECH_RE.search(own)
    return own[: foreign.start()] if foreign else own


def said_by_pilot(text, phrase_re, paste_limit=PASTE_PREFIX_LIMIT):
    """True when phrase_re matches the pilot's own words with no negation right before it
    ("не без рефлексии"). For phrases other than the shorthands, e.g. Codex's «без рефлексии»."""
    own = pilot_own_words(text, paste_limit)
    for match in phrase_re.finditer(own):
        if not SHORTHAND_CLAUSE_NEGATION_RE.search(own[: match.start()].rstrip(" \t\n.,;:!—–-")):
            return True
    return False


def last_assistant_text(rows):
    for row in reversed(rows):
        if _role(row) == "assistant":
            text = "\n".join(_text_blocks(row)).strip()
            if text:
                return text
    return ""


def question_about_object(prompt, rows):
    """The agent's question that a bare «да, закрывай» answers, when it names another object.

    Empty (the close word is about the session, as before) when the pilot names the session or
    refuses the reflection, or when the agent's message itself speaks of closing the session.
    """
    if not BARE_CLOSE_ANSWER_RE.match(prompt) or SESSION_WORD_RE.search(prompt) or pilot_shorthand(prompt)[0]:
        return ""
    asked = ""
    for sentence in re.findall(r"[^.!?\n]+[.!?]*", last_assistant_text(rows)):
        if not CLOSE_STEM_RE.search(sentence):
            continue
        if SESSION_WORD_RE.search(sentence) or CLOSE_PROPOSAL_RE.search(sentence):
            return ""
        if (CLOSE_OBJECT_RE.search(sentence)
                and (sentence.rstrip().endswith("?") or NEXT_STEP_LINE_RE.match(sentence))):
            asked = " ".join(sentence.split())
    return asked


def detect(path):
    rows = list(_rows(path))
    line = final_assistant_line(rows)
    if not line or not CLOSE_PROPOSAL_RE.search(line):
        return ""
    human = last_human_message(rows)
    # The pilot's own «ПСЗ»/«СЗ» is a close word too (CLAUDE.md section 9): an agent line
    # that answers it is not unsolicited (WP-605, 25.11.2026). Only here, not in
    # --prompt-intends-close, whose caller arms the close obligation with its own rules.
    if pilot_intends_to_close(human) or pilot_shorthand(human)[0]:
        return ""
    return line


SHORTHAND_WORD_RE = re.compile(r"(?<!\w)п?сз(?!\w)", re.IGNORECASE)
SHORTHAND_MISS = "miss"


def shorthand_verdict(text, paste_limit=PASTE_PREFIX_LIMIT):
    """Return "<kind> <form>" for a command, SHORTHAND_MISS or "".

    SHORTHAND_MISS (WP-561 F110, option В): the message names ПСЗ/СЗ outside quotes and
    within the paste limit, but in no command form. It only makes the hooks warn the
    agent that the reflection skip was NOT recorded; a mention or a question never
    becomes a skip.
    """
    kind, form = pilot_shorthand(text, paste_limit)
    if kind:
        return f"{kind} {form}"
    masked = mask_quoted_spans(text)
    for match in SHORTHAND_WORD_RE.finditer(masked):
        if paste_limit is None or match.start() <= paste_limit:
            return SHORTHAND_MISS
    return ""


def log_shorthand_decision(text, verdict):
    """Append one line per message that names ПСЗ/СЗ (WP-561 F110).

    Before F110 a missed shorthand left no trace: the reason had to be rebuilt from
    transcripts. Best effort: no runtime directory (tests, a fresh clone) or a write
    error never changes the decision, the error goes to stderr.
    """
    if not SHORTHAND_WORD_RE.search(text):
        return
    root = os.environ.get("IWE_RUNTIME_DIR") or os.path.join(
        os.environ.get("IWE_ROOT") or os.path.expanduser("~/IWE"), ".iwe-runtime")
    if not os.path.isdir(root):
        return
    if verdict == SHORTHAND_MISS:
        decision = "rejected: no command form"
    elif verdict:
        decision = f"recognised {verdict}"
    else:
        decision = "rejected: quoted or pasted"
    # datetime.UTC needs Python 3.11; the hooks also run where python3 is older.
    stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")  # noqa: UP017
    line = f"{stamp} | {decision} | {' '.join(text.split())[:160]}\n"
    try:
        with open(os.path.join(root, "shorthand-recognition.log"), "a", encoding="utf-8") as fh:
            fh.write(line)
    except (OSError, ValueError) as exc:  # ValueError: lone surrogate in the prompt
        sys.stderr.write(f"shorthand log not written: {exc}\n")


if __name__ == "__main__":
    if len(sys.argv) == 2 and sys.argv[1] == "--prompt-intends-close":
        # Mode for close-gate-reminder.sh: raw prompt on stdin -> "yes" | "no".
        # Any failure exits non-zero, which the caller treats as "unknown" and
        # keeps the old arming behaviour (fail-open).
        prompt = sys.stdin.buffer.read().decode("utf-8", errors="replace")
        # No paste limit here: close-gate-reminder.sh owns its own 600-char
        # threshold, including the "rejected quote ends the pending reflection
        # window" handling. This mode only answers "mention or command?".
        print("yes" if pilot_intends_to_close(prompt, paste_limit=None) else "no")
        sys.exit(0)
    if len(sys.argv) == 2 and sys.argv[1] == "--mask-quotes":
        # Prompt on stdin -> the same prompt with quoted spans blanked out. The reminder hook
        # runs its cancel phrases on this text: a cancel phrase inside a quote is a mention.
        sys.stdout.write(mask_quoted_spans(sys.stdin.buffer.read().decode("utf-8", errors="replace")))
        sys.exit(0)
    if len(sys.argv) == 2 and sys.argv[1] == "--shorthand":
        # Prompt on stdin -> "<kind> <form>" ("psz trailing") or an empty line.
        # Pure: no recognition log (tests call this mode without a runtime directory).
        kind, form = pilot_shorthand(sys.stdin.buffer.read().decode("utf-8", errors="replace"))
        print(f"{kind} {form}" if kind else "")
        sys.exit(0)
    if len(sys.argv) == 2 and sys.argv[1] == "--shorthand-verdict":
        # Mode for close-gate-reminder.sh: "<kind> <form>" | "miss" | "none" and one line in
        # the recognition log. Never empty: an empty answer means a filter that predates
        # this mode (it reads the flag as a transcript path), and the hook falls back to
        # its own whole-message check, as on any failure (non-zero exit).
        prompt = sys.stdin.buffer.read().decode("utf-8", errors="replace")
        verdict = shorthand_verdict(prompt)
        log_shorthand_decision(prompt, verdict)
        print(verdict or "none")
        sys.exit(0)
    if len(sys.argv) == 3 and sys.argv[1] == "--valid-prefix":
        # Offset of the first VALID occurrence of the given regex (a command, not a
        # quoted or negated mention), measured in the original prompt; empty when
        # there is none. The shell threshold is measured up to THIS trigger.
        prompt = sys.stdin.buffer.read().decode("utf-8", errors="replace")
        pattern = re.compile(sys.argv[2], re.IGNORECASE)
        start = next(valid_trigger_starts(prompt, pattern, paste_limit=None), None)
        print("" if start is None else start)
        sys.exit(0)
    if len(sys.argv) == 2 and sys.argv[1] == "--close-names-another-object":
        # «заливай и закрой фазу Ф6»: "yes" when the close words in the prompt are only
        # about another object, so what remains is the push command.
        print("yes" if only_closes_another_object(sys.stdin.buffer.read().decode("utf-8", errors="replace")) else "no")
        sys.exit(0)
    if len(sys.argv) == 3 and sys.argv[1] == "--answers-question-about-object":
        # Prompt on stdin, transcript as the argument -> the question it answers or an empty line.
        prompt = sys.stdin.buffer.read().decode("utf-8", errors="replace")
        print(question_about_object(prompt, list(_rows(sys.argv[2]))))
        sys.exit(0)
    if len(sys.argv) != 2:
        sys.exit("usage: a12-unsolicited-close.py <transcript.jsonl> | --prompt-intends-close"
                 " | --close-names-another-object | --valid-prefix <regex>")
    hit = detect(sys.argv[1])
    if hit:
        print(hit)
