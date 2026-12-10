#!/usr/bin/env python3
"""Print the shared memory (PD-memory) into the agent context at session start (WP-589 F29).

Read-only. Refreshes the local clone with `git pull --ff-only` (short timeout);
if that fails, works from the clone it has and says the memory may be stale.
Prints the MEMORY.md index (capped) and the bodies of hot active notes (capped).
Without a clone it prints nothing: shared memory is not set up on this machine.

Usage: load_context.py [--repo DIR] [--no-pull]
Default repo: $IWE_MEMORY_REPO, else $IWE_ROOT/PD-memory, else ~/IWE/PD-memory.
Exit code is always 0: a session must start even when memory cannot be read.
"""
import argparse
import os
import re
import subprocess
import sys
from pathlib import Path

INDEX_LINE_CAP = 150
HOT_BODY_CHAR_CAP = 6000
PULL_TIMEOUT_S = 10


def default_repo() -> Path:
    if os.environ.get("IWE_MEMORY_REPO"):
        return Path(os.environ["IWE_MEMORY_REPO"])
    return Path(os.environ.get("IWE_ROOT", Path.home() / "IWE")) / "PD-memory"


def refresh(repo: Path) -> str | None:
    """Fast-forward the clone; return a warning text when that did not happen."""
    try:
        res = subprocess.run(["git", "-C", str(repo), "pull", "--ff-only", "-q"], capture_output=True, text=True,
                             timeout=PULL_TIMEOUT_S)
    except subprocess.TimeoutExpired:
        return "не удалось обновить копию за 10 с"
    if res.returncode != 0:
        return "не удалось обновить копию: " + (res.stderr.strip().splitlines() or ["ошибка git"])[-1]
    return None


def split_note(text: str) -> tuple[dict, str]:
    m = re.match(r"^---\n(.*?)\n---\n?", text, re.S)
    if not m:
        return {}, text
    fields = {k: v.strip().strip('"') for k, v in re.findall(r"^([a-z_]+):[ \t]*(.*)$", m.group(1), re.M)}
    return fields, text[m.end():]


def hot_bodies(repo: Path) -> list[str]:
    out, used = [], 0
    for note in sorted((repo / "notes").glob("*.md")):
        fields, body = split_note(note.read_text(encoding="utf-8"))
        if fields.get("horizon") != "hot" or fields.get("status") != "active":
            continue
        block = f"### {fields.get('name', note.stem)}\n{body.strip()}\n"
        if used + len(block) > HOT_BODY_CHAR_CAP:
            out.append(f"(горячих заметок больше, остальные — по оглавлению: notes/{note.name} и далее)")
            break
        out.append(block)
        used += len(block)
    return out


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--repo", type=Path, default=None)
    ap.add_argument("--no-pull", action="store_true")
    args = ap.parse_args()
    repo = args.repo or default_repo()
    index = repo / "MEMORY.md"
    if not index.is_file():
        return 0
    warning = None if args.no_pull else refresh(repo)
    lines = index.read_text(encoding="utf-8").splitlines()
    print(f"## Общая память (PD-memory, {repo})")
    print("Источник памяти о человеке для всех агентов; заметки — notes/ этой копии. "
          "Встроенная память агента — черновик, не источник.")
    if warning:
        print(f"⚠️ Память могла устареть: {warning}. Выводы по ней сверять.")
    print("\n".join(lines[:INDEX_LINE_CAP]))
    if len(lines) > INDEX_LINE_CAP:
        print(f"(оглавление обрезано: показано {INDEX_LINE_CAP} строк из {len(lines)})")
    bodies = hot_bodies(repo)
    if bodies:
        print("\n## Горячие заметки\n")
        print("\n".join(bodies))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:  # a session must start even when memory cannot be read
        print(f"⚠️ Общая память не загружена: {type(exc).__name__}: {exc}", file=sys.stderr)
        sys.exit(0)
