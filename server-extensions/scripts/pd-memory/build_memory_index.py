#!/usr/bin/env python3
"""Build MEMORY.md of PD-memory from the headers of committed notes.

Usage: build_memory_index.py REPO_DIR [--check [--staged]]
Only notes tracked by git (git ls-files notes/) are indexed, so a note that
was not committed (for example, still in quarantine) never reaches the index.
--check exits 1 when MEMORY.md differs from the generated text; with --staged
both the notes and MEMORY.md are read from the git index (pre-commit hook).
"""
import re
import subprocess
import sys
from pathlib import Path

TYPE_ORDER = ["user", "feedback", "project", "lesson", "reference", "protocol"]
TYPE_TITLES = {"user": "Человек", "feedback": "Указания пилота", "project": "Дела и проекты",
               "lesson": "Уроки", "reference": "Справочное", "protocol": "Протоколы"}
HORIZON_ORDER = {"hot": 0, "warm": 1, "cold": 2, "archive": 3}
HEADER = ("# MEMORY — индекс общей памяти\n\n"
          "<!-- index-health: skip -->\n"
          "<!-- Причина: сгенерированное оглавление заметок; длинные строки содержат по одному указателю с описанием. -->\n\n"
          "> Генерируется из шапок заметок `notes/`; руками не править (README.md §3, §5).\n")


def header_fields(text: str) -> dict:
    m = re.match(r"^---\n(.*?)\n---\n", text, re.S)
    if not m:
        raise ValueError("no frontmatter")
    return {k: v.strip().strip('"') for k, v in re.findall(r"^([a-z_]+):[ \t]*(.*)$", m.group(1), re.M)}


def read_text(repo: Path, rel: str, staged: bool) -> str:
    if not staged:
        return (repo / rel).read_text(encoding="utf-8")
    blob = subprocess.run(["git", "-C", str(repo), "show", f":{rel}"], capture_output=True, check=True)
    return blob.stdout.decode("utf-8")


def build(repo: Path, staged: bool = False) -> str:
    listed = subprocess.run(["git", "-C", str(repo), "ls-files", "notes/"], capture_output=True,
                            text=True, check=True).stdout.split()
    active, bundles = {}, []
    for rel in sorted(p for p in listed if p.endswith(".md")):
        f = header_fields(read_text(repo, rel, staged))
        if f.get("status") in ("superseded", "archived"):
            continue
        line = (HORIZON_ORDER.get(f.get("horizon"), 9), f.get("name", ""),
                f"- [{f.get('name')}]({rel}) — {f.get('description', '')}")
        if "legacy-bundle" in f.get("domains", ""):
            bundles.append(line)
        else:
            active.setdefault(f.get("type"), []).append(line)
    parts = [HEADER]
    if not active and not bundles:
        parts.append("\nЗаметок пока нет.\n")
    for t in TYPE_ORDER + sorted(set(active) - set(TYPE_ORDER)):
        if t in active:
            parts.append(f"\n## {TYPE_TITLES.get(t, t)}\n\n" + "\n".join(x[2] for x in sorted(active[t])) + "\n")
    if bundles:
        parts.append("\n## Старые пакеты — ждут разбиения\n\n"
                     "> Перенесены из старой памяти целиком; загрузчики их не грузят (status: dormant).\n\n"
                     + "\n".join(x[2] for x in sorted(bundles)) + "\n")
    return "".join(parts)


def main(argv: list[str]) -> int:
    if not argv:
        print("usage: build_memory_index.py REPO_DIR [--check [--staged]]", file=sys.stderr)
        return 2
    repo = Path(argv[0])
    staged = "--staged" in argv
    text = build(repo, staged)
    target = repo / "MEMORY.md"
    if "--check" in argv:
        try:
            current = read_text(repo, "MEMORY.md", staged)
        except (OSError, subprocess.CalledProcessError):
            current = None
        same = current == text
        if not same:
            print("MEMORY.md is out of date: run build_memory_index.py", file=sys.stderr)
        return 0 if same else 1
    target.write_text(text, encoding="utf-8")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
