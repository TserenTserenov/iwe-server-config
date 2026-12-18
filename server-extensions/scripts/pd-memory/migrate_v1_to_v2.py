#!/usr/bin/env python3
"""Convert memory notes from schema v1 to v2 (WP-589 F29, Переносчик).

Usage:
  migrate_v1_to_v2.py --src DIR --out NOTES_DIR --id-map CSV --host HOST
                      [--bundle FILE]... [--description FILE=TEXT]... FILE...

Rules agreed in peer session 2026-12-10-07 (Claude, Kimi, Codex):
- only unambiguous fields are derived; a note without a description is refused;
- the body is copied unchanged;
- a note listed with --bundle gets status dormant and the legacy-bundle domain;
- ids are stable: an existing id-map row for the same source path is reused.
- an unchanged input skips a previously imported note, including owner edits;
  a changed input with the same mapping is refused for manual reconciliation.
Prints one line per file: "<source>\t<result>\t<target or reason>". Exit 1 if
any file was refused.
"""
import argparse
import csv
import datetime as dt
import fcntl
import hashlib
import os
import re
import subprocess
import sys
import tempfile
import time
import unicodedata
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import provenance  # noqa: E402

CROCKFORD = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
TYPES = {"user", "feedback", "project", "reference", "lesson", "protocol"}
HORIZONS = {"hot", "warm", "cold", "archive"}
STATUSES = {"active", "dormant", "superseded", "archived"}
TRANSLIT = dict(zip("абвгдеёжзийклмнопрстуфхцчшщъыьэюя",
                    ["a", "b", "v", "g", "d", "e", "e", "zh", "z", "i", "y", "k", "l", "m", "n", "o", "p",
                     "r", "s", "t", "u", "f", "kh", "ts", "ch", "sh", "shch", "", "y", "", "e", "yu", "ya"]))


def new_ulid() -> str:
    value = (int(time.time() * 1000) << 80) | int.from_bytes(os.urandom(10), "big")
    return "".join(CROCKFORD[(value >> shift) & 31] for shift in range(125, -1, -5))


def slugify(name: str) -> str:
    text = unicodedata.normalize("NFKC", name).lower()
    text = "".join(TRANSLIT.get(c, c) for c in text)
    text = re.sub(r"[^a-z0-9]+", "-", text).strip("-")
    return text[:64].strip("-") or "note"


def scalar(raw: str) -> str:
    """A one-line YAML scalar as text: one pair of quotes removed and its escapes undone, else as is."""
    value = raw.strip()
    if len(value) >= 2 and value[0] == value[-1] == '"':
        return re.sub(r'\\(["\\])', r"\1", value[1:-1])
    if len(value) >= 2 and value[0] == value[-1] == "'":
        return value[1:-1].replace("''", "'")
    return value


FIELD_LINE = re.compile(r"^([A-Za-z_]+):[ \t]*(.*)$")
# Fields read from a nested `metadata:` block (peer session 2026-12-14-04, review by Fable).
NESTED_FIELDS = {"type", "horizon", "status", "valid_from", "domains", "originSessionId", "wp"}


def metadata_fields(header: str) -> dict:
    """Listed scalar children of a top-level `metadata:` block, the header form Claude Code writes.

    Read narrowly, without a YAML library: only NESTED_FIELDS, only lines with the indent of
    the first child, up to the next top-level key; comments, list items and deeper structures
    are skipped. Name, description and delivery are never taken from the block.
    """
    fields: dict = {}
    indent = None
    inside = False
    for line in header.split("\n"):
        if not inside:
            inside = line.rstrip() == "metadata:"
            continue
        stripped = line.lstrip(" ")
        if not stripped.strip() or stripped.startswith("#"):
            continue
        depth = len(line) - len(stripped)
        if depth == 0:
            break
        if indent is None:
            indent = depth
        if depth != indent or stripped.startswith("- "):
            continue
        m = FIELD_LINE.match(stripped.rstrip())
        if m and m.group(1) in NESTED_FIELDS and m.group(2):
            fields.setdefault(m.group(1), scalar(m.group(2)))
    return fields


def header_fields(header: str) -> tuple[dict, dict]:
    """(top-level fields, nested metadata fields) of a frontmatter block."""
    top = {key: scalar(value) for key, value in re.findall(r"^([A-Za-z_]+):[ \t]*(.*)$", header, re.M)}
    if top.get("metadata") == "":
        del top["metadata"]  # the block opener, not a value
    return top, metadata_fields(header)


def split_frontmatter(text: str) -> tuple[dict, str]:
    """Header fields and body. A top-level field wins over the same field inside `metadata:`."""
    m = re.match(r"^---\n(.*?)\n---\n?", text, re.S)
    if not m:
        return {}, text
    top, nested = header_fields(m.group(1))
    # An empty top-level line does not hide a nested value.
    return {**nested, **{k: v for k, v in top.items() if v or k not in nested}}, text[m.end():]


def metadata_mismatch(text: str) -> list[str]:
    """Fields given both at the top level and inside `metadata:` with different values."""
    m = re.match(r"^---\n(.*?)\n---\n?", text, re.S)
    if not m:
        return []
    top, nested = header_fields(m.group(1))
    return sorted(k for k in nested if top.get(k) and top[k] != nested[k])


def first_commit_date(path: Path) -> str | None:
    out = subprocess.run(["git", "-C", str(path.parent), "log", "--diff-filter=A", "--follow",
                          "--format=%as", "--", path.name], capture_output=True, text=True)
    dates = out.stdout.split()
    return dates[-1] if dates else None


def prefix_type(file_name: str) -> str | None:
    """The type a note had before its header was read: guessed from the file name prefix."""
    return {"lessons": "lesson", "lesson": "lesson", "feedback": "feedback"}.get(file_name.split("_", 1)[0])


def derive(path: Path, fm: dict) -> tuple[dict, list[str]]:
    """Return v2 content fields and the list of derivations made."""
    notes = []
    name = fm.get("name") or path.stem
    if not fm.get("name"):
        notes.append("name<-filename")
    ntype = fm.get("type")
    if ntype not in TYPES:
        guessed = prefix_type(path.name)
        if guessed is None:
            raise ValueError(f"type unknown ({ntype or 'missing'})")
        notes.append(f"type<-prefix:{guessed}" + (f" (was {ntype})" if ntype else ""))
        ntype = guessed
    horizon = fm.get("horizon")
    status = fm.get("status")
    if status in HORIZONS and status not in STATUSES:
        if not horizon:
            horizon = status
        notes.append(f"status:{status}->active, horizon:{horizon}")
        status = "active"
    if horizon not in HORIZONS:
        notes.append(f"horizon:{horizon or 'missing'}->warm")
        horizon = "warm"
    if status not in STATUSES:
        notes.append(f"status:{status or 'missing'}->active")
        status = "active"
    valid_from = fm.get("valid_from") or first_commit_date(path)
    if not fm.get("valid_from"):
        if valid_from:
            notes.append("valid_from<-first commit")
        else:
            # Agent memory folders are often not git repositories: fall back to the file date.
            valid_from = dt.date.fromtimestamp(path.stat().st_mtime).isoformat()
            notes.append("valid_from<-file date")
    return {"name": name, "type": ntype, "horizon": horizon, "status": status,
            "valid_from": valid_from[:10], "domains": fm.get("domains", "[]"),
            "origin": fm.get("originSessionId", "")}, notes


def import_source(fields: dict, key: str) -> dict:
    """Provenance of a note carried over from an old store: the session only when the source names it."""
    return provenance.build_source(
        "import", fields["origin"] or key, session=fields["origin"],
        gaps={"session": {"status": "unknown", "why": "в исходнике нет идентификатора сессии"},
              "wp": {"status": "unknown", "why": "перенос: номер РП в исходнике не записан"}})


def create_note(target: Path, text: str) -> None:
    """Make the complete note visible at once, without replacing an existing file."""
    with tempfile.TemporaryDirectory(dir=target.parent, prefix=".import-") as directory:
        staged = Path(directory) / "note"
        with staged.open("w", encoding="utf-8") as fh:
            fh.write(text)
            fh.flush()
            os.fsync(fh.fileno())
        os.link(staged, target)


def yaml_str(value: str) -> str:
    return '"' + value.replace("\\", "\\\\").replace('"', '\\"') + '"'


def render(fields: dict, note_id: str, description: str, host: str, source: dict, bundle: bool,
           version: int = 1, created_at: str | None = None, updated_at: str | None = None,
           agent: str = "claude-code") -> str:
    domains = fields["domains"].strip("[]")
    tags = [t.strip().strip('"') for t in domains.split(",") if t.strip()]
    status = fields["status"]
    created_at = created_at or f"{fields['valid_from']}T00:00:00Z"
    updated_at = updated_at or created_at
    if bundle:
        tags.append("legacy-bundle")
        status = "dormant"
    lines = [
        "---", "schema_version: 2", f"id: {note_id}", f"name: {yaml_str(fields['name'])}",
        f"description: {yaml_str(description)}", f"type: {fields['type']}", f"horizon: {fields['horizon']}",
        "domains: [" + ", ".join(tags) + "]", f"status: {status}",
        *([f"superseded_by: {fields['superseded_by']}"] if fields.get("superseded_by") else []),
        f"valid_from: {fields['valid_from']}",
        f"version: {version}", f"created_at: {created_at}", f"updated_at: {updated_at}",
        f"author: {{ agent: {yaml_str(agent)}, host: {yaml_str(host)} }}",
        f"source: {provenance.format_source(source)}",
        "sensitivity: internal", "refs: []", "owner: user", "---", "",
    ]
    return "\n".join(lines)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--src", required=True, type=Path)
    ap.add_argument("--out", required=True, type=Path)
    ap.add_argument("--id-map", required=True, type=Path)
    ap.add_argument("--host", required=True)
    ap.add_argument("--source-label", required=True)
    ap.add_argument("--bundle", action="append", default=[])
    ap.add_argument("--description", action="append", default=[], help="FILE=TEXT override")
    ap.add_argument("files", nargs="+")
    args = ap.parse_args()
    # Concurrent retries must agree on one ID before either publishes a note.
    try:
        mapping = args.id_map.open("a+", newline="", encoding="utf-8")
    except PermissionError:
        mapping = args.id_map.open("r", newline="", encoding="utf-8")
    with mapping:
        fcntl.flock(mapping, fcntl.LOCK_EX)
        return migrate_files(args, mapping)


def migrate_files(args, mapping) -> int:
    overrides = dict(item.split("=", 1) for item in args.description)
    mapping.seek(0)
    id_map = {row["source"]: row for row in csv.DictReader(mapping)}
    writer = csv.DictWriter(mapping, fieldnames=["source", "sha256", "id"])
    refused = False
    for fname in args.files:
        path = args.src / fname
        key = f"{args.source_label}:{fname}"
        text = path.read_text(encoding="utf-8")
        fm, body = split_frontmatter(text)
        description = overrides.get(fname) or fm.get("description")
        try:
            if not description:
                raise ValueError("no description")
            fields, notes = derive(path, fm)
        except ValueError as exc:
            refused = True
            print(f"{key}\trefused\t{exc}")
            continue
        row = id_map.get(key)
        digest = hashlib.sha256(text.encode()).hexdigest()
        if row and row["sha256"] != digest:
            print(f"{key}\trefused\tsource changed since initial import")
            refused = True
            continue
        note_id = row["id"] if row else f"mem_{new_ulid()}"
        target = args.out / f"{slugify(fields['name'])}--{note_id}.md"
        existing = list(args.out.glob(f"*--{note_id}.md"))
        if existing:
            if row and len(existing) == 1 and existing[0].is_file() and not existing[0].is_symlink():
                print(f"{key}\tskipped\t{existing[0].name}")
                continue
            print(f"{key}\trefused\tidentifier collision {note_id}")
            refused = True
            continue
        if not row:
            # A retry after interruption can finish creating the file with the same ID.
            if not mapping.writable():
                print(f"{key}\trefused\tread-only id map")
                refused = True
                continue
            end = mapping.tell()
            if end == 0:
                writer.writeheader()
            elif os.pread(mapping.fileno(), 1, end - 1) not in (b"\n", b"\r"):
                mapping.write("\n")
            id_map[key] = {"source": key, "sha256": digest, "id": note_id}
            writer.writerow(id_map[key])
            mapping.flush()
            os.fsync(mapping.fileno())
        try:
            create_note(target, render(fields, note_id, description, args.host, import_source(fields, key),
                                       fname in args.bundle) + body.lstrip("\n"))
        except FileExistsError:
            print(f"{key}\trefused\tname collision {target.name}")
            refused = True
            continue
        except OSError as exc:
            print(f"{key}\trefused\tcannot create note: {exc.strerror}")
            refused = True
            continue
        notes += provenance.input_codes(fields["origin"], "")
        print(f"{key}\tconverted\t{target.name}\t{'; '.join(notes) or '-'}")
    return 1 if refused else 0


if __name__ == "__main__":
    sys.exit(main())
