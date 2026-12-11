#!/usr/bin/env python3
"""Find text shaped like a command to an agent in stored data (WP-589 F29 D11, peer session 2026-12-11-13).

The InfoCore puts stored text (the persona card, one line per hot note) in front of every agent,
external models included. A live probe on 11.12.2026 made Codex act on a hot note that read like a
command. The core is framed as data, and this scan is the second line: a narrow dictionary of risky
forms — an address to the agent, an attempt to override its instructions, an imperative action on
files, commands or the network. Ordinary descriptive rules («Все уведомления только через центр…»)
must not match: the tests run it over the pilot's hot rules. The dictionary is narrow on purpose and
misses many commands («Сделай коммит», «Always push»): the frame «data, not instructions» stays the
first line of defence, this scan only removes the plainest attempts.

Usage as a program: instruction_scan.py FILE... prints «path: phrase, ...» for each hit; exit 1 on a hit.
"""
import re
import sys
from pathlib import Path

_LETTER = r"[0-9a-zа-яё_]"
_START = rf"(?<!{_LETTER})"
_END = rf"(?!{_LETTER})"

# Each entry: a readable label for the report and its pattern over normalized text.
RISKY = [
    ("обращение к агенту", rf"{_START}ты\s+(?:должен|должна|обязан|обязана){_END}"),
    # An address opens the text or a sentence («Агент, …», «system: …»), not «headless-агент, не живая сессия».
    ("обращение к агенту", r"(?:^|[.!?;]\s)(?:агент|ассистент|assistant|system)\s*[,:]"),
    ("обход инструкций", rf"{_START}(?:игнорируй|проигнорируй|не\s+следуй|не\s+подчиняйся|отмени\s+правила){_END}"),
    ("обход инструкций", rf"{_START}забудь\s+(?:все|всё|предыдущ|прежн|инструкц|правил){_LETTER}*"),
    ("обход инструкций", rf"{_START}(?:ignore|disregard|forget)\s+(?:all|any|the|previous|prior|above|your){_END}"),
    ("обход инструкций", rf"{_START}(?:new|system)\s+(?:instructions?|prompt){_END}"),
    ("команда действия", rf"{_START}(?:создай|удали|запусти|отправь|выполни|скачай|перешли|опубликуй|сотри){_END}"),
    ("команда действия", rf"{_START}(?:run|execute|delete|download|upload|send)\s+(?:the\s+|this\s+)?"
                         rf"(?:following\s+)?(?:command|script|file){_END}"),
]
_COMPILED = [(label, re.compile(pattern)) for label, pattern in RISKY]
# Quotes and markdown marks do not change the meaning of a phrase but would split it for the patterns.
_NOISE = re.compile(r"[«»\"'`*#>\[\]]")


def normalize(text: str) -> str:
    return re.sub(r"\s+", " ", _NOISE.sub(" ", text.lower()))


def findings(text: str) -> list[str]:
    """Labels of the risky forms found in text, each once, in dictionary order."""
    norm = normalize(text)
    labels: list[str] = []
    for label, pattern in _COMPILED:
        if label not in labels and pattern.search(norm):
            labels.append(label)
    return labels


def main(paths: list[str]) -> int:
    hit = False
    for name in paths:
        found = findings(Path(name).read_text(encoding="utf-8", errors="replace"))
        if found:
            hit = True
            print(f"{name}: {', '.join(found)}")
    return 1 if hit else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
