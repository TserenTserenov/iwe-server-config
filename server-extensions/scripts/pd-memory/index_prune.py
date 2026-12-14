#!/usr/bin/env python3
"""Prune pointer lines of the agent's memory index once their notes are confirmed in PD-memory (WP-589 F29).

The agent's own index (MEMORY.md of the Claude Code memory folder) lists every note it
wrote. After the shared memory took over (pilot decision 10.12.2026), a pointer to a note
already confirmed in PD-memory is redundant: agents find the note by search. Peer session
2026-12-14-04 (Claude, Kimi, Codex) agreed the boundary:

- only the `## Индекс` section is touched; everything else stays byte for byte;
- subsections whose heading names hot lessons («HOT») or active work products
  («Активные РП») are never pruned: their lines work as rules, and which rules reach
  every conversation is the pilot's decision;
- a line is removed only when every note link on it (any link to a .md file that is not a
  web address) is a bare file name confirmed by the caller (fresh hashes of draft and note,
  see sync_agent_memory.confirmed_notes); a link with a path or in another form keeps the line;
- one marker line under the heading says where the notes went and how many pointers remain;
  a heading of an unprotected subsection goes only when this run emptied it.

plan() is pure; apply() replaces the file only if it did not change since it was read.
"""
import hashlib
import os
import re
import shutil
import tempfile
from pathlib import Path

SECTION = re.compile(r"^## Индекс\s*$")
LEVEL2 = re.compile(r"^## ")
LEVEL3 = re.compile(r"^### ")
PROTECTED_WORDS = ("HOT", "Активные РП")
# A markdown link target: <...> or up to a space or the closing bracket; an optional title follows.
LINK = re.compile(r"\]\(\s*(<[^>]*>|[^)\s]+)")
WEB = re.compile(r"^[A-Za-z][A-Za-z0-9+.-]*:")
WIKI = re.compile(r"\[\[([^\]|#]+)")  # [[note]] points to note.md beside the index
MARKER_ID = "pd-memory-sync:index"


def marker_line(remaining: int) -> str:
    return (f"> <!-- {MARKER_ID} --> Заметки, уже лежащие в общей памяти, синхронизация убирает отсюда: "
            "ищи их по описаниям в PD-memory/MEMORY.md или поиском по PD-memory/notes. "
            f"Указатели ниже, добавленные автоматически, временны. Осталось указателей: {remaining}.")


def note_links(line: str) -> list[str]:
    """Every link of the line to a .md file that is not a web address, as written (anchor dropped);
    a wiki link [[note]] counts as note.md.

    A bare file name can be confirmed; a path (`archive/x.md`, `./x.md`) never is, so it keeps the line.
    """
    targets = [t.strip("<>").split("#", 1)[0] for t in LINK.findall(line)]
    targets += [f"{name.strip()}.md" for name in WIKI.findall(line)]
    return [t for t in targets if t.endswith(".md") and not WEB.match(t)]


def section_bounds(lines: list[str]) -> tuple[int, int] | None:
    start = next((i for i, line in enumerate(lines) if SECTION.match(line.rstrip("\n"))), None)
    if start is None:
        return None
    end = next((i for i in range(start + 1, len(lines)) if LEVEL2.match(lines[i])), len(lines))
    return start, end


def plan(text: str, confirmed: set[str]) -> tuple[str, list[str], int]:
    """(new text, removed note names, pointer lines that remain). Text without the section is returned as is."""
    lines = re.split(r"(?<=\n)", text)
    if lines and lines[-1] == "":
        lines.pop()
    bounds = section_bounds(lines)
    if bounds is None:
        return text, [], 0
    start, end = bounds
    keep: list[str] = []
    emptied: set[int] = set()  # positions in keep of headings this run emptied
    removed: list[str] = []
    remaining = 0
    heading, protected = None, False
    for line in lines[start + 1:end]:
        if MARKER_ID in line:
            continue
        if LEVEL3.match(line):
            protected = any(word in line for word in PROTECTED_WORDS)
            heading = len(keep)
            keep.append(line)
            continue
        links = note_links(line) if line.lstrip().startswith("- ") else []
        if links and not protected:
            if all(name in confirmed for name in links):
                removed.extend(links)
                if heading is not None:
                    emptied.add(heading)
                continue
            remaining += 1
        keep.append(line)
    body = drop_emptied_headings(keep, emptied)
    head = lines[start] if lines[start].endswith("\n") else lines[start] + "\n"
    section = [head, marker_line(remaining) + "\n", *body]
    return "".join(lines[:start] + section + lines[end:]), removed, remaining


def drop_emptied_headings(lines: list[str], emptied: set[int]) -> list[str]:
    """Drop a heading this run emptied when only blank lines follow it up to the next heading or the end."""
    out: list[str] = []
    for i, line in enumerate(lines):
        if i in emptied:
            rest = lines[i + 1:]
            nxt = next((j for j, other in enumerate(rest) if LEVEL3.match(other)), len(rest))
            if not any(other.strip() for other in rest[:nxt]):
                continue
        out.append(line)
    return out


def sha(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def apply(index: Path, confirmed: set[str], backup_dir: Path, dry_run: bool) -> tuple[str, list[str], int]:
    """Prune the index file. Returns (status, removed, remaining); status is one of
    unchanged | dry-run | written | changed-meanwhile | symlink."""
    if index.is_symlink():
        return "symlink", [], 0  # replacing would turn the link into a plain file
    before = index.read_bytes()
    new_text, removed, remaining = plan(before.decode("utf-8"), confirmed)
    new = new_text.encode("utf-8")
    if new == before:
        return "unchanged", removed, remaining
    if dry_run:
        return "dry-run", removed, remaining
    backup_dir.mkdir(parents=True, exist_ok=True)
    (backup_dir / f"MEMORY.md.{sha(before)[:12]}").write_bytes(before)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{index.name}.", suffix=".prune", dir=index.parent)
    tmp = Path(tmp_name)
    try:
        with os.fdopen(fd, "wb") as fh:
            fh.write(new)
        shutil.copymode(index, tmp)
        # The agent edits this file with its own tool and takes no lock: compare right before replacing.
        # A write landing between this comparison and the rename is lost; the backup keeps the version read.
        if index.read_bytes() != before:
            return "changed-meanwhile", [], remaining
        os.replace(tmp, index)
    finally:
        tmp.unlink(missing_ok=True)
    return "written", removed, remaining
