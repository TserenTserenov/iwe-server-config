#!/usr/bin/env python3
"""Count «long choice» episodes (rule AR.351) in the pilot's conversations with Claude, Codex and Kimi.

WP-592, letter И-42 (pilot 21.12.2026: a week of recording only, then the pilot decides whether
agents get a live hint). An episode: inside one conversation the agent made a recommendation and
the pilot disputed it in two consecutive messages (an objection, or a re-ask doubting its fitness)
without deciding in between. The agent may defend or change the recommendation between the two
messages. A decision of the pilot (a choice, a go-ahead, the pilot's own option such as «нет, делай Б»,
an answer to a question form) closes the choice; any other pilot message breaks the run, and the next
dispute starts the count again while the choice stays open (rule AR.351). One run of disputes is one
episode, however long it lasts. Pilot messages are taken by the client's own origin marks where the
log has them (Claude queued messages, Kimi turns), not guessed from the text.

This is an observation for manual marking, not an enforcement mechanism: the phrase lists below are
heuristics, so every episode is listed with its conversation and time, and the pilot or a reviewer
marks it confirmed, false or undecidable. Episodes where both messages are objections (not re-asks)
are counted separately: whether to narrow the rule to objections is the pilot's call. Long pilot
messages (task statements, pasted text) are never read as disputes. Quotes of the pilot's messages
are printed only with --quotes: the section inside agent-parity-report.py never prints them, because
that report is pasted into journals and peer prompts.

Run: python3 scripts/long_choice_count.py --days 7 [--agent-home DIR] [--examples N] [--quotes]
"""
from __future__ import annotations

import argparse
import datetime as dt
import glob
import json
import os
import re
import sys
from collections import Counter
from dataclasses import dataclass, field

MAX_DISPUTE_CHARS = 600
# Messages this long before the window are read for context only, so an episode that starts before
# the window and ends inside it is still seen; only episodes ending inside the window are counted.
CONTEXT_BEFORE_WINDOW = dt.timedelta(days=1)
DECISION = re.compile(
    r"^\s*(да|ок|окей|ok|давай|делай|сделай|делайте|сделайте|согласен|согласна|принято|подтверждаю|"
    r"выбираю|берём|берем|годится|пусть будет|вариант\s*[0-9абвгabcd])\b", re.I)
DECISION_INLINE = re.compile(
    r"\b(делай|сделай|делайте|сделайте|выбираю|берём|берем|оставляем|пусть будет)\b", re.I)
OBJECTION = re.compile(
    r"(\bне согласен\b|\bне согласна\b|\bне убедил|\bнеубедительно\b|\bэто не решит\b|\bэто не то\b|"
    r"\bне подходит\b|\bне годится\b|\bошибаешься\b|\bты не прав|\bневерно\b|^\s*нет\b)", re.I)
REASK = re.compile(
    r"(\bне понял[аи]?\b|\bчем\s+(\w+\s+)?лучше\b|\bпочему\s+(бы\s+)?не\b|\bа\s+если\b|\bа\s+может\b|"
    r"\bа\s+разве\b|\bа\s+зачем\b|\bзачем\b[^.?!]*\?|\bты уверен|\bв\s+ч[её]м\s+(смысл|разница)\b|"
    r"\bа\s+не\b[^.?!]*\?|^\s*может,?\s)", re.I)
RECOMMENDATION = re.compile(
    r"((?<!не )\bрекомендую\b|(?<!не )\bпредлагаю\b|(?<!не )\bсоветую\b|\bя бы\s+(выбрал|взял|сделал|оставил)\b|"
    r"\bлучше\s+(выбрать|взять|сделать|оставить)\b|\bмой\s+(выбор|вариант)\b|\bсклоняюсь\s+к\b)", re.I)
# The client's own mark of a turn the pilot stopped; not the pilot's words.
INTERRUPT_MARK = "[Request interrupted by user"
# Text the client or a hook puts into the user turn; it is not the pilot's message.
SERVICE_PREFIXES = (
    "# AGENTS.md instructions", "<environment_context", "<hook_prompt", "<INSTRUCTIONS>", "<user_instructions",
    "<turn_aborted", "<command-", "<local-command", "[SYSTEM NOTIFICATION", "<task-notification", "Caveat:",
    "<bash-", "<system-reminder", "<notification", "Строка «Дальше:»", "⚠️ Стиль", "<agent-message",
    "This session is being continued from a previous conversation", INTERRUPT_MARK,
)
SERVICE_BLOCKS = re.compile(r"<(hook_result|system-reminder|ide_[a-z_]+)\b[^>]*>.*?</\1>", re.S)
FORM_ANSWER_PREFIX = "<send_user_message_question_reply"  # Codex question form
# Claude AskUserQuestion results, as written by the client (21.12.2026); the tool id link is checked first.
FORM_ANSWER_MARKS = ("Your questions have been answered", "The user answered", "has answered your question")
CLAUDE_FORM_TOOL = "AskUserQuestion"
KIMI_FORM_TASK_PREFIX = "askuserquestion"
# Claude runs without a person (`claude -p`: classifiers, probes, roles) carry this entrypoint.
CLAUDE_HEADLESS_ENTRYPOINT = "sdk-cli"
# Folders of probe stands and headless peer runs: not conversations with the pilot.
CLAUDE_SKIPPED_PROJECT_PREFIXES = ("-private-", "-tmp-", "-var-folders-")
KIMI_PEER_WORKDIR = "kimi-text-only-workdir"
AGENTS = ("claude-code", "codex", "kimi")


@dataclass
class Episode:
    agent: str
    conversation: str
    at: dt.datetime
    first: str
    second: str
    both_objections: bool


@dataclass
class Dispute:
    agent: str
    conversation: str
    at: dt.datetime


@dataclass
class AgentCount:
    conversations: int = 0
    pilot_messages: int = 0
    unreadable_lines: int = 0
    disputes: list[Dispute] = field(default_factory=list)  # every dispute after a recommendation
    episodes: list[Episode] = field(default_factory=list)


def pilot_text(text: str) -> str | None:
    """The pilot's own words of a user turn, or None for a service turn."""
    stripped = text.lstrip()
    if stripped.startswith(FORM_ANSWER_PREFIX):
        return "да"  # a form answer is a decision; its JSON is not the pilot's prose
    if stripped.startswith(SERVICE_PREFIXES):
        return None
    words = SERVICE_BLOCKS.sub("", text).strip()
    if not words or words.startswith(SERVICE_PREFIXES):
        return None
    return words


def classify(text: str) -> str:
    """decision | objection | reask | other, for one pilot message; a dispute wins over «да, но …»."""
    if len(text) > MAX_DISPUTE_CHARS:
        return "decision" if DECISION.search(text) else "other"
    if DECISION_INLINE.search(text) and "?" not in text:
        return "decision"  # «нет, делай Б»: the pilot's own option closes the choice
    if OBJECTION.search(text):
        return "objection"
    if REASK.search(text):
        return "reask"
    return "decision" if DECISION.search(text) else "other"


def find_episodes(agent: str, conversation: str, messages, since: dt.datetime):
    """Episodes and disputes of one conversation that end at or after `since`.

    `messages` is a time-ordered list of (time, role, text), role pilot|agent; messages before `since`
    give context only.
    """
    episodes, disputes = [], []
    open_choice, run, in_episode = False, [], False
    for at, role, text in messages:
        if role == "agent":
            if RECOMMENDATION.search(text):
                open_choice = True
            continue
        kind = classify(text)
        if kind in ("objection", "reask") and open_choice:
            if at >= since:
                disputes.append(Dispute(agent, conversation, at))
            run.append((at, text, kind))
            if len(run) == 2 and not in_episode and at >= since:
                (_, first, kind1), (_, second, kind2) = run
                episodes.append(Episode(agent, conversation, at, first, second, kind1 == kind2 == "objection"))
                in_episode = True
            continue
        run, in_episode = [], False
        if kind == "decision":
            open_choice = False
    return episodes, disputes


def parse_time(stamp) -> dt.datetime | None:
    try:
        if isinstance(stamp, (int, float)) or str(stamp).isdigit():
            return dt.datetime.fromtimestamp(int(stamp) / 1000, tz=dt.timezone.utc).replace(tzinfo=None)
        return dt.datetime.fromisoformat(str(stamp).replace("Z", "+00:00")).astimezone(dt.timezone.utc).replace(tzinfo=None)
    except (ValueError, TypeError, OverflowError, OSError):
        return None


class Reader:
    """Reads one log file; counts lines it cannot use instead of failing on them."""

    def __init__(self):
        self.unreadable = 0

    def entries(self, path):
        with open(path, encoding="utf-8", errors="replace") as fh:
            for line in fh:
                try:
                    entry = json.loads(line)
                except ValueError:
                    entry = None
                if isinstance(entry, dict):
                    yield entry
                elif line.strip():
                    self.unreadable += 1

    def time_of(self, stamp, since):
        at = parse_time(stamp)
        if at is None:
            self.unreadable += 1
            return None
        return at if at >= since - CONTEXT_BEFORE_WINDOW else None


def text_parts(content) -> str:
    if isinstance(content, str):
        return content
    if not isinstance(content, list):
        return ""
    return "\n".join(str(p.get("text", "")) for p in content
                     if isinstance(p, dict) and p.get("type") in ("text", "input_text", "output_text"))


def is_form_answer(content, form_tool_ids) -> bool:
    return isinstance(content, list) and any(
        isinstance(p, dict) and p.get("type") == "tool_result"
        and (p.get("tool_use_id") in form_tool_ids or any(mark in str(p.get("content")) for mark in FORM_ANSWER_MARKS))
        for p in content)


def origin_kind(entry_or_attachment) -> str | None:
    origin = entry_or_attachment.get("origin")
    return origin.get("kind") if isinstance(origin, dict) else None


def claude_messages(path, since, reader: Reader):
    messages, form_tool_ids = [], set()
    for entry in reader.entries(path):
        if entry.get("entrypoint") == CLAUDE_HEADLESS_ENTRYPOINT:
            return []  # a run without a person
        if entry.get("isSidechain") or entry.get("isMeta") or entry.get("isCompactSummary"):
            continue
        kind = entry.get("type")
        if kind == "attachment":
            attachment = entry.get("attachment") if isinstance(entry.get("attachment"), dict) else {}
            # Typed while the agent was working; agents' messages and task notifications queue the same way.
            if attachment.get("type") == "queued_command" and origin_kind(attachment) == "human":
                at = reader.time_of(entry.get("timestamp"), since)
                words = pilot_text(text_parts(attachment.get("prompt")))
                if at and words:
                    messages.append((at, "pilot", words))
            continue
        if kind not in ("user", "assistant"):
            continue
        message = entry.get("message")
        if not isinstance(message, dict):
            reader.unreadable += 1
            continue
        at = reader.time_of(entry.get("timestamp"), since)
        if at is None:
            continue
        content = message.get("content")
        if kind == "assistant":
            if isinstance(content, list):
                form_tool_ids.update(p.get("id") for p in content if isinstance(p, dict)
                                     and p.get("type") == "tool_use" and p.get("name") == CLAUDE_FORM_TOOL)
            messages.append((at, "agent", text_parts(content)))
        elif is_form_answer(content, form_tool_ids):
            messages.append((at, "pilot", "да"))
        elif not (isinstance(content, list) and any(isinstance(p, dict) and p.get("type") == "tool_result" for p in content)):
            words = pilot_text(text_parts(content))
            if words:
                messages.append((at, "pilot", words))
    return messages


def codex_messages(path, since, reader: Reader):
    messages, with_pilot = [], None
    for entry in reader.entries(path):
        payload = entry.get("payload") if isinstance(entry.get("payload"), dict) else {}
        if entry.get("type") == "session_meta":
            if with_pilot is None:
                # Only the first record says what this file is: a forked subagent replays its
                # parent's record after its own. Peer calls and probes run as `exec`, subagents
                # carry a dict source; neither talks to the pilot.
                source = payload.get("source")
                with_pilot = not (source == "exec" or isinstance(source, dict))
            continue
        if entry.get("type") != "response_item" or payload.get("type") != "message":
            continue
        at = reader.time_of(entry.get("timestamp"), since)
        if at is None:
            continue
        text = text_parts(payload.get("content"))
        if payload.get("role") == "assistant":
            messages.append((at, "agent", text))
        elif payload.get("role") == "user":
            words = pilot_text(text)
            if words:
                messages.append((at, "pilot", words))
    return messages if with_pilot else []


def kimi_messages(path, since, reader: Reader):
    messages = []
    for entry in reader.entries(path):
        kind = entry.get("type")
        if kind not in ("turn.prompt", "context.append_loop_event"):
            continue
        at = reader.time_of(entry.get("time"), since)
        if at is None:
            continue
        if kind == "turn.prompt":
            origin = entry.get("origin") if isinstance(entry.get("origin"), dict) else {}
            if origin.get("kind") == "task" and str(origin.get("taskId", "")).startswith(KIMI_FORM_TASK_PREFIX):
                messages.append((at, "pilot", "да"))  # answer to a question form
            elif origin.get("kind", "user") == "user":
                words = pilot_text(text_parts(entry.get("input")))
                if words:
                    messages.append((at, "pilot", words))
            continue
        event = entry.get("event") if isinstance(entry.get("event"), dict) else {}
        part = event.get("part") if isinstance(event.get("part"), dict) else {}
        if event.get("type") == "content.part" and part.get("type") == "text":  # agent text; "think" parts skipped
            messages.append((at, "agent", str(part.get("text", ""))))
    return messages


def conversation_files(home):
    """(agent, conversation id, path, reader function) for every conversation log under one home folder."""
    for path in glob.glob(os.path.join(home, ".claude", "projects", "*", "*.jsonl")):
        if not os.path.basename(os.path.dirname(path)).startswith(CLAUDE_SKIPPED_PROJECT_PREFIXES):
            yield "claude-code", os.path.basename(path)[:-6], path, claude_messages
    for pattern in (".codex/sessions/**/rollout-*.jsonl", ".codex/archived_sessions/rollout-*.jsonl"):
        for path in glob.glob(os.path.join(home, pattern), recursive=True):
            yield "codex", os.path.basename(path)[-42:-6], path, codex_messages
    for path in glob.glob(os.path.join(home, ".kimi-code", "sessions", "*", "*", "agents", "main", "wire.jsonl")):
        if KIMI_PEER_WORKDIR not in path:
            yield "kimi", path.split(os.sep)[-4], path, kimi_messages


def count(homes, since) -> dict[str, AgentCount]:
    counts = {agent: AgentCount() for agent in AGENTS}
    oldest = (since - CONTEXT_BEFORE_WINDOW).replace(tzinfo=dt.timezone.utc).timestamp()
    for home in homes:
        for agent, conversation, path, read in conversation_files(home):
            if os.path.getmtime(path) < oldest:
                continue
            reader = Reader()
            messages = sorted(read(path, since, reader), key=lambda m: m[0])
            counts[agent].unreadable_lines += reader.unreadable
            pilot = [m for m in messages if m[1] == "pilot" and m[0] >= since]
            if not pilot:
                continue
            episodes, disputes = find_episodes(agent, conversation, messages, since)
            counts[agent].conversations += 1
            counts[agent].pilot_messages += len(pilot)
            counts[agent].disputes += disputes
            counts[agent].episodes += episodes
    return counts


def short(text: str, limit: int = 110) -> str:
    line = " ".join(text.split())
    return line if len(line) <= limit else line[:limit - 1] + "…"


def section_lines(homes, since, examples: int = 5, quotes: bool = False) -> list[str]:
    out = ["4. Затяжной выбор (AR.351; наблюдение для ручной разметки: два несогласия пилота подряд с рекомендацией агента)"]
    for agent, c in count(homes, since).items():
        both = sum(1 for e in c.episodes if e.both_objections)
        out.append(f"   {agent:12} бесед {c.conversations:4}  сообщений пилота {c.pilot_messages:5}"
                   f"  несогласий после рекомендации {len(c.disputes):3}  эпизодов {len(c.episodes):3}"
                   f"  из них два возражения {both:3}  нечитаемых строк {c.unreadable_lines}")
        for e in sorted(c.episodes, key=lambda e: e.at, reverse=True)[:examples]:
            said = f": «{short(e.first)}» → «{short(e.second)}»" if quotes else ""
            out.append(f"   {'':12} эпизод {e.at:%d.%m %H:%M} UTC, беседа {e.conversation[:12]}{said}")
        singles = sorted({(d.conversation, d.at) for d in c.disputes}, key=lambda d: d[1], reverse=True)[:examples]
        if singles:
            where = ", ".join(f"{conv[:12]} {at:%d.%m %H:%M}" for conv, at in singles)
            out.append(f"   {'':12} несогласия для проверки пропусков: {where}")
    out.append("   разметка вручную: подтверждён, ложный или не установить; доля ложных считается со знаменателем")
    return out


def main(argv) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    parser.add_argument("--days", type=int, default=7)
    parser.add_argument("--agent-home", action="append",
                        help="folder holding .claude/projects, .codex/sessions and .kimi-code/sessions (repeatable)")
    parser.add_argument("--examples", type=int, default=5, help="episodes and disputes listed per agent, newest first")
    parser.add_argument("--quotes", action="store_true", help="print short quotes of the two pilot messages")
    opts = parser.parse_args(argv)
    since = dt.datetime.now(dt.timezone.utc).replace(tzinfo=None) - dt.timedelta(days=opts.days)
    lines = section_lines(opts.agent_home or [os.path.expanduser("~")], since, opts.examples, opts.quotes)
    print("\n".join(lines))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
