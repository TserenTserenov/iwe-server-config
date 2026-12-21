#!/usr/bin/env python3
"""One style line per prompt, in order, for agents that show hook output (WP-592).

Kimi prints the UserPromptSubmit hook output above the pilot's message, so the full
style part that Claude gets hidden is a page of text on screen there. This splits the
same style text into rules, a long rule into parts of at most MAX_CHARS, and gives
one line per call, walking all of them in order with a cursor shared across
sessions: over a full cycle the whole text comes up, nothing is cut off.

Usage: style_line.py --source <style.md> (--cursor <cursor.json> | --list)
Prints "Стиль, правило K из N[ (часть P из M)]: <text>". Exit 1 when the source
has no rules or the cursor cannot be locked in time (the hook then falls back).
"""
import argparse
import fcntl
import json
import os
import re
import sys
import tempfile
import time

MAX_CHARS = 350
LOCK_WAIT_SECONDS = 2.0
# Bold-led lines and table sections that describe the style document itself or
# its enforcement, not a rule.
META_TITLES = ("Для кого", "Наследует", "Формат", "Полный текст", "Источник истины", "Маппинг")

RULE_START = re.compile(
    r"^(?:\d+\.\s+\*\*"          # 1. **Numbered rule.**
    r"|[~+]\s+A\d+(?:\.\d+)?\."  # ~ A4. author rule
    r"|\*\*[^*]+\*\*"            # **Bold-led paragraph or block title**
    r"|-\s+\*\*)"                # - **Bold bullet**
)
BOLD_TITLE = re.compile(r"^(?:\d+\.\s+|-\s+)?\*\*([^*]+)\*\*")
# The source's own list markers: its numbers restart per section, so they would
# clash with "правило K из N".
LIST_MARKER = re.compile(r"^\s*(?:\d+\.|[~+*-])\s+")
TABLE_SEPARATOR = re.compile(r"^\|[\s:|-]+\|$")
# A collapsible section title, only at the start of a line: inside a rule the same
# markup appears quoted in `code` as an example.
SUMMARY = re.compile(r"^\s*(?:<details[^>]*>)?\s*<summary>(.*?)</summary>")
SENTENCE_END = re.compile(r"[.!?…][»)\"]*(?=\s)")
HTML_COMMENT = re.compile(r"<!--.*?-->")


def clean(text: str) -> str:
    """Drop markdown bold and HTML comments, but not text inside `code`."""
    pieces = text.split("`")
    for i in range(0, len(pieces), 2):
        pieces[i] = HTML_COMMENT.sub(" ", pieces[i]).replace("**", "")
    return re.sub(r"\s+", " ", "`".join(pieces)).strip()


def table_row(line: str) -> str:
    cells = [cell.strip() for cell in line.strip().strip("|").split("|")]
    # A colon, not a spaced hyphen: base style rule 5 forbids a hyphen standing for a dash.
    return ": ".join(cell for cell in cells if cell)


def join_lines(lines: list) -> str:
    """First line without its list marker; list items and table rows after it
    joined by "; ", other lines by a space."""
    text = LIST_MARKER.sub("", lines[0], count=1)
    for line in lines[1:]:
        stripped = line.strip()
        if stripped.startswith("|"):
            item = table_row(stripped)
        elif LIST_MARKER.match(line):
            item = LIST_MARKER.sub("", line, count=1).strip()
        else:
            text += " " + stripped
            continue
        after_colon = text.rstrip().rstrip("*").endswith(":")
        text = text.rstrip() + (" " if after_colon else "; ") + item
    return text


def is_meta(line: str) -> bool:
    match = BOLD_TITLE.match(line)
    return bool(match) and match.group(1).strip().startswith(META_TITLES)


def split_rules(source: str) -> list:
    """Rules in source order. A rule starts at an unindented rule-like line and
    keeps its indented lines, sub-items and tables, also across blank lines; it
    ends at a heading, the next rule or unindented text after a blank line. A
    table outside a rule (a term dictionary) becomes a rule of its own, led by
    its section title and the text just above it. Fenced code is skipped."""
    rules, current, in_fence, after_blank = [], None, False, False
    title, intro, from_table = "", [], False

    def close():
        if current:
            text = clean(join_lines(current))
            if text:
                rules.append(text)

    for raw in source.splitlines():
        line = raw.rstrip()
        if line.lstrip().startswith("```"):
            in_fence = not in_fence
            continue
        if in_fence:
            continue
        if not line.strip():
            after_blank = True
            continue
        indented = line[0] in " \t"
        summary = SUMMARY.search(line)
        if line.startswith("#") or summary:
            close()
            current, from_table = None, False
            raw_title = summary.group(1) if summary else line.lstrip("#")
            title, intro = clean(re.sub(r"<[^>]+>", "", raw_title)), []
        elif not indented and RULE_START.match(line):
            close()
            current = None if is_meta(line) else [line]
            intro, from_table = [], False
        elif TABLE_SEPARATOR.match(line.strip()):
            pass
        elif current is not None and (indented or not after_blank or line.startswith("|")
                                      or (from_table and not line.startswith("<"))):
            current.append(line)
        elif line.startswith("|") and not title.startswith(META_TITLES):
            lead = " ".join([title] + intro).rstrip(" :.")
            current = [lead + ":", line] if lead else [line]
            from_table = True
        else:
            close()
            current, from_table = None, False
            if not indented and not line.startswith("<"):
                intro.append(line.strip())
        after_blank = False
    close()
    return rules


def sentences(text: str) -> list:
    out, start = [], 0
    for match in SENTENCE_END.finditer(text):
        out.append(text[start:match.end()].strip())
        start = match.end()
    tail = text[start:].strip()
    return out + ([tail] if tail else [])


def hard_wrap(text: str, limit: int):
    """Cut an over-long sentence between list items ("; ") where possible, else
    between words."""
    while len(text) > limit:
        cut = text.rfind("; ", 0, limit) + 1
        if cut <= limit // 3:
            cut = text.rfind(" ", 0, limit)
        cut = cut if cut > 0 else limit
        yield text[:cut]
        text = text[cut:].lstrip()
    if text:
        yield text


def parts_of(text: str, limit: int = MAX_CHARS) -> list:
    """The rule in consecutive parts of at most `limit` chars, cut between
    sentences where possible; together they hold the whole text."""
    parts, current = [], ""
    for sentence in sentences(text):
        for piece in hard_wrap(sentence, limit):
            if current and len(current) + 1 + len(piece) > limit:
                parts.append(current)
                current = piece
            else:
                current = f"{current} {piece}".strip()
    if current:
        parts.append(current)
    return parts


def style_lines(source: str) -> list:
    rules = split_rules(source)
    lines = []
    for number, rule in enumerate(rules, 1):
        parts = parts_of(rule)
        for index, part in enumerate(parts, 1):
            where = f" (часть {index} из {len(parts)})" if len(parts) > 1 else ""
            lines.append(f"Стиль, правило {number} из {len(rules)}{where}: {part}")
    return lines


def take_next(cursor_path: str, count: int) -> int:
    """Index to show now; advances the shared cursor under a lock. Raises
    TimeoutError when another call holds the lock longer than LOCK_WAIT_SECONDS."""
    os.makedirs(os.path.dirname(cursor_path) or ".", exist_ok=True)
    with open(cursor_path + ".lock", "w") as lock:
        deadline = time.monotonic() + LOCK_WAIT_SECONDS
        while True:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.monotonic() > deadline:
                    raise TimeoutError("style line cursor is locked") from None
                time.sleep(0.05)
        try:
            with open(cursor_path, encoding="utf-8") as fh:
                index = int(json.load(fh).get("next", 0))
        except (OSError, ValueError, TypeError, AttributeError, OverflowError):
            index = 0
        index %= count
        fd, tmp = tempfile.mkstemp(dir=os.path.dirname(cursor_path) or ".")
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump({"next": (index + 1) % count}, fh)
        os.replace(tmp, cursor_path)
    return index


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--source", required=True)
    parser.add_argument("--cursor", help="cursor file, required unless --list")
    parser.add_argument("--list", action="store_true", help="print all lines, no cursor change")
    args = parser.parse_args()
    if not args.list and not args.cursor:
        parser.error("--cursor is required unless --list")
    with open(args.source, encoding="utf-8") as fh:
        lines = style_lines(fh.read())
    if not lines:
        print("style_line: no rules in " + args.source, file=sys.stderr)
        return 1
    if args.list:
        print("\n".join(lines))
        return 0
    print(lines[take_next(args.cursor, len(lines))])
    return 0


if __name__ == "__main__":
    sys.exit(main())
