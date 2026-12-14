#!/usr/bin/env python3
"""Send new and changed personal notes from an agent's memory folder to PD-memory (WP-589 F29).

The agent's built-in memory folder (Claude Code) is the draft; PD-memory is the
source. Pilot decision 10.12.2026: send automatically, but only after clean checks.

What it does, in order (any failure stops the run and is reported, nothing is forced):
1. One run per clone at a time (lock); the day mark is set only after a completed run.
2. PD-memory clone must be clean. Unpushed commits of this host's own earlier sync run
   are discarded (they are derived from the memory folder and rebuilt); any other
   unpushed commit stops the run. The clone is then fast-forwarded.
3. Candidates: top-level notes of the memory folder. Deny by default: index files,
   platform descriptions delivered by the template (names in the memory canon
   folder, `delivery: managed`), notes without frontmatter, description or a
   known type are skipped and listed in the report.
4. Each new or changed candidate is checked before anything is written: shared
   IWE secret corpus and personal-data scan. Any finding -> quarantine list
   (paths and classes only, no values), the note is not sent.
5. A note with no sync state on this host is looked up in PD-memory by its source
   file name (any host). The same body and header fields -> linked without a write;
   a note of another host stays read-only for this host. Differences or several
   candidates -> conflict for the human.
6. A note changed in PD-memory since the last sync (by another agent) is a
   conflict: not overwritten, listed for the human.
7. Notes are written in schema v2 (stable id per source, version grows on each
   change), MEMORY.md is rebuilt, commits go in batches through the PD-memory
   pre-commit hook, then push. A push rejected because another host pushed first
   discards this run's commits and repeats the run on the fresh branch (3 attempts).
   A description worded as a command to an agent (instruction_scan.py) is listed under
   «commanding» in the report; the note is still sent.
   An update keeps the owner fields of the note in PD-memory (horizon, status,
   superseded_by): the draft neither raises nor lowers them.
State (source -> id, hashes) lives outside the repository, per host. A run writes its
rows to a pending file before the push and into the state after it; rows of a run that
died after its push are kept when the note upstream matches them exactly. A completed
run also writes conflicts.csv: notes changed in PD-memory since the last sync, with the
hashes the human saw in the report.

Accepting the PD-memory version (--accept-upstream NAME... or --accept-upstream-all):
only conflicts of this host from the last completed run, of two kinds: a note changed in
PD-memory since the last sync, and a draft without sync state here that differs from the note
of the same file name (a note moved from another machine; accepting links the draft to it,
as an identical draft would be; several notes of one name stay for the human). Under the same lock, after the
same precheck, the draft and the note are read again; if either differs from what the
conflict recorded, the note stays in conflict. Otherwise the draft takes the body, the
description and the owner fields of the note, so draft and PD-memory agree, and the
state records both. Nothing is committed: PD-memory already holds this version. The
replaced draft is kept in the state folder (accepted-backup/), since the memory folder
has no history. A note removed or renamed in PD-memory is a conflict of its own kind:
it is not accepted, the human restores the note or deletes the draft.

Index pruning (--prune-index, or on a machine where ~/.config/iwe/pd-memory-prune-index exists;
IWE_MEMORY_PRUNE_FILE names another switch file): after a completed run, pointers to notes confirmed
in PD-memory by fresh hashes leave the `## Индекс` section of the agent's MEMORY.md (index_prune.py);
the version read is kept in <state>/index-backup/ before the file is replaced.

The machine label is kept in ~/.config/iwe/pd-memory-host (created from the network
name on the first run), so a renamed machine keeps its own notes.

Usage: sync_agent_memory.py --src DIR [--repo DIR] [--host NAME] [--state DIR]
                            [--canon-dir DIR] [--batch N] [--dry-run] [--once-a-day]
                            [--agent NAME] [--wp REF] [--prune-index]
                            [--accept-upstream NAME]... [--accept-upstream-all]
Exit: 0 when the run completed (even with skipped notes) or another run holds the
lock, 1 when it stopped or a conflict was not accepted.
"""
import argparse
import csv
import datetime as dt
import fcntl
import hashlib
import json
import os
import re
import socket
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import migrate_v1_to_v2 as mig  # noqa: E402
import personal_scan  # noqa: E402
import instruction_scan  # noqa: E402
import provenance  # noqa: E402
import index_prune  # noqa: E402

INDEX_NAMES = {"MEMORY.md", "MEMORY-warm.md"}
STATE_FIELDS = ["source", "src_sha", "id", "note_path", "note_sha", "adopted"]
CONFLICT_FIELDS = ["source", "src_sha", "note_path", "note_sha", "kind", "id", "adopted"]
CHANGED_UPSTREAM = "changed_upstream"
MISSING_UPSTREAM = "missing_upstream"
# A draft without sync state on this host differs from the PD-memory note of the same file name.
UNLINKED_DIFFERS = "unlinked_differs"
ACCEPTABLE = {CHANGED_UPSTREAM, UNLINKED_DIFFERS}
HOST_LABEL = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")
COMPARED_FIELDS = ("name", "description", "type")
# Set by the memory owner in PD-memory; an update from the draft keeps them.
OWNER_FIELDS = ("horizon", "status", "superseded_by")
# What the draft takes from PD-memory when the owner's version is accepted.
ACCEPTED_FIELDS = ("name", "description", "type") + OWNER_FIELDS
QUOTED_FIELDS = {"name", "description"}
PUSH_ATTEMPTS = 3


def sha(text: str) -> str:
    return hashlib.sha256(text.encode()).hexdigest()


def git(repo: Path, *args: str, check: bool = True) -> subprocess.CompletedProcess:
    # English messages whatever the locale: a rejected push is recognised by its text.
    return subprocess.run(["git", "-C", str(repo), *args], capture_output=True, text=True, check=check,
                          env={**os.environ, "LC_ALL": "C"})


def iwe_root() -> Path:
    return Path(os.environ.get("IWE_ROOT", Path.home() / "IWE"))


def load_state(path: Path, fields: list[str] = STATE_FIELDS) -> dict:
    if not path.exists():
        return {}
    with path.open(newline="") as fh:
        return {row["source"]: {f: row.get(f) or "" for f in fields} for row in csv.DictReader(fh)}


def save_state(path: Path, state: dict, fields: list[str] = STATE_FIELDS) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(".tmp")
    with tmp.open("w", newline="") as fh:
        w = csv.DictWriter(fh, fieldnames=fields)
        w.writeheader()
        w.writerows(state.values())
    tmp.replace(path)


def host_label(path: Path) -> str:
    """The machine label kept in a file, created from the network name on the first run.

    The label goes into state paths, source keys (host:file) and commit messages, so only
    letters, digits, dot, dash and underscore are accepted; otherwise the network name is used.
    """
    network_name = socket.gethostname().split(".")[0]
    try:
        lines = path.read_text(encoding="utf-8").splitlines() if path.is_file() else []
        if lines and HOST_LABEL.fullmatch(lines[0].strip()):
            return lines[0].strip()
        if not lines or not lines[0].strip():
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(network_name + "\n", encoding="utf-8")
        else:
            print(f"pd-memory sync: machine label in {path} is not usable, the network name is used",
                  file=sys.stderr)
    except (OSError, UnicodeDecodeError) as exc:
        print(f"pd-memory sync: machine label file unavailable ({type(exc).__name__}), the network name is used",
              file=sys.stderr)
    return network_name


def secret_ids(text: str) -> list[str]:
    """Pattern ids of the shared IWE secret corpus found in text (never values)."""
    lib = iwe_root() / ".claude" / "hooks" / "secret_patterns.py"
    out = subprocess.run([sys.executable, str(lib), "detect-text"], input=text, capture_output=True,
                         text=True, check=True).stdout
    return json.loads(out)["pattern_ids"]


def findings_in(text: str, owner: set) -> list[str]:
    return sorted(set(secret_ids(text)) | {cls for _l, cls, _f in personal_scan.scan_text(text, owner)})


def platform_names(canon_dir: Path) -> set[str]:
    return {p.name for p in canon_dir.rglob("*.md")} if canon_dir.is_dir() else set()


def existing_notes(repo: Path) -> dict[str, list[dict]]:
    """Notes already in PD-memory by source file name: {file name: [{ref, note_path, id, text}]}."""
    found: dict[str, list[dict]] = {}
    for path in sorted((repo / "notes").glob("*.md")):
        text = path.read_text(encoding="utf-8", errors="replace")
        fm, _body = mig.split_frontmatter(text)
        try:
            ref = provenance.parse_source(fm.get("source", "")).get("ref", "")
        except provenance.SourceError:
            continue
        if not isinstance(ref, str) or ":" not in ref:
            continue
        found.setdefault(ref.split(":", 1)[1], []).append(
            {"ref": ref, "note_path": str(path.relative_to(repo)), "id": fm.get("id", ""), "text": text})
    return found


def with_owner_fields(fields: dict, note_fm: dict) -> dict:
    return dict(fields, **{k: note_fm[k] for k in OWNER_FIELDS if note_fm.get(k)})


def draft_from_note(draft_text: str, note_text: str) -> str:
    """The draft with the body, description and owner fields of the PD-memory note; its own header lines stay."""
    m = re.match(r"^---\n(.*?)\n---\n?", draft_text, re.S)
    if not m:
        raise ValueError("draft has no frontmatter")
    header = m.group(1)
    note_fm, note_body = mig.split_frontmatter(note_text)
    for key in ACCEPTED_FIELDS:
        if not note_fm.get(key):
            continue
        value = note_fm[key]
        line = f"{key}: {mig.yaml_str(value) if key in QUOTED_FIELDS else value}"
        pattern = re.compile(rf"^{key}:.*$", re.M)
        found = pattern.search(header)
        if found and re.match(r"\n[ \t]", header[found.end():]):
            # A value spread over several lines (description: >) cannot be replaced by one line safely.
            raise ValueError(f"draft field {key} spans several lines; edit the draft by hand")
        if found:
            header = pattern.sub(lambda _m: line, header, count=1)
        else:
            # A field the draft keeps inside `metadata:` is replaced there: a second, top-level copy
            # would make the header disagree with itself (review by Fable, 2026-12-14).
            nested = nested_field_line(header, key)
            header = (header[:nested[0]] + nested[2] + line + header[nested[1]:]) if nested else f"{header}\n{line}"
    return f"---\n{header}\n---\n{note_body}"


def nested_field_line(header: str, key: str) -> tuple[int, int, str] | None:
    """(start, end, indent) of the line of key inside the `metadata:` block, as metadata_fields reads it."""
    if key not in mig.NESTED_FIELDS:
        return None
    block = re.search(r"^metadata:[ \t]*\n((?:(?:[ \t]+.*|[ \t]*)(?:\n|$))*)", header, re.M)
    if not block:
        return None
    found = re.search(rf"^([ \t]+){key}:.*$", block.group(1), re.M)
    if not found:
        return None
    return block.start(1) + found.start(), block.start(1) + found.end(), found.group(1)


def same_value(note_value: str, draft_value: str) -> bool:
    # Notes written before 11.12.2026 may hold one extra escaping layer (the old reader kept the
    # draft's escapes and render added its own); such a note still equals its draft.
    return note_value == draft_value or re.sub(r'\\(["\\])', r"\1", note_value) == draft_value


def same_content(fields: dict, description: str, body: str, note_text: str, legacy_type: str | None = None) -> bool:
    """legacy_type: the type a note got before nested headers were read (guessed from the file name);
    a note sent then still equals its draft (review by Fable, peer session 2026-12-14-04)."""
    fm, note_body = mig.split_frontmatter(note_text)
    mine = {"name": fields["name"], "description": description, "type": fields["type"]}
    same_type = fm.get("type", "") in {fields["type"], legacy_type}
    return (same_type and all(same_value(fm.get(k, ""), mine[k]) for k in COMPARED_FIELDS if k != "type")
            and note_body.strip() == body.strip())


def sync_source(key: str, draft_fm: dict) -> dict:
    """Provenance of a new note from an agent draft: the session id Claude Code writes into the draft
    (originSessionId) and a WP number only when the draft header names one; nothing is guessed from the body."""
    return provenance.build_source(
        "import", key, session=draft_fm.get("originSessionId", ""), wp=draft_fm.get("wp", ""),
        gaps={"session": {"status": "unknown", "why": "черновик не указывает сессию"},
              "wp": {"status": "unknown", "why": "черновик не указывает РП"}})


def classify(path: Path, text: str, canon: set[str]) -> tuple[dict | None, str, str]:
    """Return (fields, description, skip_reason) for one memory file."""
    if path.name in INDEX_NAMES or path.name in canon:
        return None, "", "platform or index file"
    fm, _body = mig.split_frontmatter(text)
    # A template copied from the platform keeps placeholders in its header; a note may mention them in the body.
    if path.stem.endswith("-template") or any("{{" in v for v in fm.values()):
        return None, "", "template with unfilled placeholders"
    if not fm:
        return None, "", "no frontmatter"
    if fm.get("delivery") == "managed":
        return None, "", "delivered by the template"
    if not fm.get("description"):
        return None, "", "no description"
    try:
        fields, _notes = mig.derive(path, fm)
    except ValueError as exc:
        return None, "", str(exc)
    return fields, fm["description"], ""


def take_lock(repo: Path, wait_s: float):
    """Hold an exclusive lock on the clone for this process; None if another holder keeps it past wait_s.

    The loader holds the same lock for its pull (up to 10 s) at the same session start, so the
    sync waits for it instead of giving up at once.
    """
    git_dir = Path(git(repo, "rev-parse", "--absolute-git-dir").stdout.strip())
    fh = (git_dir / "pd-memory-sync.lock").open("w")
    deadline = time.monotonic() + wait_s
    while True:
        try:
            fcntl.flock(fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return fh
        except BlockingIOError:
            if time.monotonic() >= deadline:
                fh.close()
                return None
            time.sleep(0.5)


def ran_today(state_dir: Path) -> bool:
    stamp = state_dir / "last-success"
    return stamp.exists() and dt.date.fromtimestamp(stamp.stat().st_mtime) == dt.date.today()


class Run:
    def __init__(self, args):
        self.args = args
        self.repo = args.repo
        self.owner = personal_scan.read_words(args.owner_emails if args.owner_emails.exists() else None)
        self.state_file = args.state / "state.csv"
        # Rows of a run, written just before its push; promoted to the state once the push is confirmed.
        self.pending_file = args.state / "state.pending.csv"
        # Exact hashes of commits this program made and has not pushed yet: only these may be discarded.
        self.commits_file = args.state / "unpushed-commits"
        # Notes changed in PD-memory since the last sync, as the last completed run saw them.
        self.conflicts_file = args.state / "conflicts.csv"
        self.conflicts: dict[str, dict] = {}
        self.last_commit = ""
        self.expected_head = ""
        self.state = load_state(self.state_file)
        self.report: dict[str, list[str]] = {}
        self.warnings: list[str] = []
        self.existing: dict[str, list[dict]] = {}

    def reset_own_commits(self) -> str | None:
        unpushed = git(self.repo, "rev-list", "@{upstream}..HEAD").stdout.split()
        made = set(self.commits_file.read_text().split()) if self.commits_file.exists() else set()
        if set(unpushed) - made:
            # The sync would push them along with its notes without having checked them: a human decides.
            return "unpushed commits not made by this host's sync are in the clone; push or remove them by hand"
        if unpushed:
            git(self.repo, "reset", "-q", "--hard", "@{upstream}")
        self.commits_file.unlink(missing_ok=True)
        return None

    def precheck(self) -> str | None:
        if git(self.repo, "status", "--porcelain").stdout.strip():
            return "PD-memory clone has uncommitted changes"
        res = git(self.repo, "fetch", "-q", check=False)
        if res.returncode != 0:
            return "PD-memory fetch failed: " + res.stderr.strip()[-200:]
        if git(self.repo, "rev-parse", "-q", "--verify", "@{upstream}", check=False).returncode != 0:
            return "PD-memory clone has no upstream branch"
        if self.args.dry_run:
            behind = git(self.repo, "rev-list", "--count", "HEAD..@{upstream}").stdout.strip()
            self.warnings = [f"dry run compares with the local copy, {behind} commits behind upstream"]
            return None
        stop = self.reset_own_commits()
        if stop:
            return stop
        res = git(self.repo, "merge", "--ff-only", "-q", "@{upstream}", check=False)
        if res.returncode != 0:
            return "PD-memory clone cannot fast-forward: " + res.stderr.strip()[-200:]
        return None

    def link_or_conflict(self, path: Path, key: str, text: str, fields: dict, description: str,
                         body: str) -> tuple | None:
        """A note with no state on this host: link to the same note in PD-memory or report a conflict."""
        candidates = self.existing.get(path.name, [])
        own = [c for c in candidates if c["ref"] == key]
        if len(candidates) > 1 and len(own) != 1:
            refs = ", ".join(c["ref"] for c in candidates)
            self.report["conflict"].append(f"{path.name}: several notes in PD-memory ({refs})")
            return None
        match = own[0] if own else candidates[0]
        row = {"source": key, "src_sha": sha(text), "id": match["id"], "note_path": match["note_path"],
               "note_sha": sha(match["text"]), "adopted": "" if own else "1"}
        if same_content(fields, description, body, match["text"], mig.prefix_type(path.name)):
            return ("link", None, None, row)
        # Without state nobody can tell whether the shared note was edited by another agent: the human decides.
        self.report["conflict"].append(f"{path.name} -> {match['note_path']}: differs from the note of {match['ref']}")
        self.conflicts[key] = {"source": key, "src_sha": sha(text), "note_path": match["note_path"],
                               "note_sha": sha(match["text"]), "kind": UNLINKED_DIFFERS,
                               "id": match["id"], "adopted": row["adopted"]}
        return None

    def updated(self, path: Path, key: str, text: str, fields: dict, description: str, body: str,
                row: dict) -> tuple | None:
        target = self.repo / row["note_path"]
        current = target.read_text(encoding="utf-8") if target.exists() else ""
        if sha(current) != row["note_sha"]:
            kind = CHANGED_UPSTREAM if target.exists() else MISSING_UPSTREAM
            what = "changed in PD-memory since last sync" if target.exists() else \
                "removed or renamed in PD-memory; restore it there or delete the draft"
            self.report["conflict"].append(f"{path.name} -> {row['note_path']}: {what}")
            self.conflicts[key] = {"source": key, "src_sha": sha(text), "note_path": row["note_path"],
                                   "note_sha": sha(current), "kind": kind}
            return None
        old, _ = mig.split_frontmatter(current)
        try:
            source = provenance.parse_source(old.get("source", ""))
        except provenance.SourceError as exc:
            # The provenance of the previous version is kept, never rebuilt: the owner repairs the line.
            self.report["conflict"].append(f"{path.name} -> {row['note_path']}: source line unreadable ({exc})")
            return None
        self.note_provenance(path, source)
        now = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        note = mig.render(with_owner_fields(fields, old), row["id"], description, self.args.host, source, False,
                          version=int(old.get("version", "1")) + 1, created_at=old.get("created_at"), updated_at=now,
                          agent=self.args.agent)
        return self.checked(path, target, note + body.lstrip("\n"), key, text, row["id"], "")

    def note_provenance(self, path: Path, source: dict, extra: list[str] | None = None) -> None:
        """Warning mode (format v2, «Приёмка реализации»): codes go to the report, the note is written as is."""
        codes = list(extra or [])
        try:
            codes += provenance.review(source)
        except Exception as exc:  # warning mode: a broken check must not stop the run
            codes.append(f"PROV_CHECK_FAILED ({type(exc).__name__})")
        if codes:
            self.report["provenance"].append(f"{path.name}: {', '.join(codes)}")

    def checked(self, path: Path, target: Path, note: str, key: str, text: str, note_id: str,
                adopted: str) -> tuple | None:
        # Checked as it will be committed: the header adds the source name, which the hook scans too.
        findings = findings_in(note, self.owner)
        if findings:
            self.report["quarantine"].append(f"{path.name}: {', '.join(findings)}")
            return None
        return ("write", target, note, {"source": key, "src_sha": sha(text), "id": note_id,
                                        "note_path": str(target.relative_to(self.repo)), "note_sha": sha(note),
                                        "adopted": adopted})

    def prepare(self, path: Path, canon: set[str]) -> tuple | None:
        key = f"{self.args.host}:{path.name}"
        text = path.read_text(encoding="utf-8", errors="replace")  # the single snapshot of this note
        row = self.state.get(key)
        if row and row["src_sha"] == sha(text):
            return None
        fields, description, reason = classify(path, text, canon)
        if fields and fields["horizon"] == "hot":
            # Only the memory owner puts a note into the core of every agent (PD-memory README §3).
            fields = dict(fields, horizon="warm")
        if reason:
            self.report["skipped"].append(f"{path.name}: {reason}")
            return None
        mismatch = mig.metadata_mismatch(text)
        if "type" in mismatch:
            # The type routes the note: a header that disagrees with itself waits for the human.
            self.report["skipped"].append(f"{path.name}: type differs at the top level and in metadata:")
            return None
        if mismatch:
            self.report["warning"].append(f"{path.name}: top-level and metadata: differ in {', '.join(mismatch)}; "
                                          "the top-level value is used")
        # Reported, not blocked: a note gets into every agent's core only when its owner makes it hot,
        # and the loader drops a hot line worded as a command anyway (WP-589 F29 D11).
        commanding = instruction_scan.findings(f"{fields['name']} {description}")
        if commanding:
            self.report["commanding"].append(f"{path.name}: {', '.join(commanding)}; rewrite the description "
                                             "as a statement, not a command to an agent")
        findings = findings_in(text, self.owner)
        if findings:
            self.report["quarantine"].append(f"{path.name}: {', '.join(findings)}")
            return None
        draft_fm, body = mig.split_frontmatter(text)
        if row and row["adopted"]:
            self.report["conflict"].append(f"{path.name} -> {row['note_path']}: note of another host, edit it there")
            return None
        if row:
            return self.updated(path, key, text, fields, description, body, row)
        if path.name in self.existing:
            return self.link_or_conflict(path, key, text, fields, description, body)
        note_id = f"mem_{mig.new_ulid()}"
        target = self.repo / "notes" / f"{mig.slugify(fields['name'])}--{note_id}.md"
        source = sync_source(key, draft_fm)
        self.note_provenance(path, source, provenance.input_codes(draft_fm.get("originSessionId", ""),
                                                                  draft_fm.get("wp", "")))
        note = mig.render(fields, note_id, description, self.args.host, source, False,
                          agent=self.args.agent) + body.lstrip("\n")
        return self.checked(path, target, note, key, text, note_id, "")

    def unchanged_since_read(self) -> bool:
        """Nobody committed to or edited the clone since this pass read it."""
        head = git(self.repo, "rev-parse", "HEAD").stdout.strip()
        return head == self.expected_head and not git(self.repo, "status", "--porcelain").stdout.strip()

    def commit(self, batch: list[tuple], number: int) -> str | None:
        if not self.unchanged_since_read():
            return "the clone changed after it was read (another writer); nothing written, next run retries"
        for _kind, target, note, _row in batch:
            target.parent.mkdir(parents=True, exist_ok=True)  # a reset to the upstream may remove an empty notes/
            target.write_text(note, encoding="utf-8")
        notes = [str(t.relative_to(self.repo)) for _k, t, _n, _r in batch]
        # The index is built from tracked notes, so the notes are staged first.
        git(self.repo, "add", "--", *notes)
        subprocess.run([sys.executable, str(Path(__file__).parent / "build_memory_index.py"), str(self.repo)],
                       check=True, capture_output=True, text=True)
        paths = notes + ["MEMORY.md"]
        git(self.repo, "add", "--", "MEMORY.md")
        msg = f"sync({self.args.host}): {len(batch)} notes from agent memory, batch {number}"
        if self.args.wp:
            msg += f" ({self.args.wp})"
        before = git(self.repo, "rev-parse", "HEAD").stdout.strip()
        res = git(self.repo, "commit", "-q", "-m", msg, "--", *paths, check=False)
        if res.returncode != 0:
            git(self.repo, "reset", "-q", "--", *paths, check=False)
            git(self.repo, "checkout", "-q", "--", "MEMORY.md", check=False)
            for _k, target, _n, row in batch:
                if git(self.repo, "ls-files", "--error-unmatch", row["note_path"], check=False).returncode:
                    target.unlink(missing_ok=True)
                else:
                    git(self.repo, "checkout", "-q", "--", row["note_path"], check=False)
            return "commit refused by checks: " + (res.stderr.strip() or res.stdout.strip())[-400:]
        head = git(self.repo, "log", "-1", "--format=%H%n%P%n%s").stdout.splitlines()
        if head[1:] != [before, msg]:
            return "the clone changed during the run (another commit on top); resolve by hand"
        with self.commits_file.open("a") as fh:
            fh.write(head[0] + "\n")
        self.last_commit = self.expected_head = head[0]
        return None

    def attempt(self, canon: set[str]) -> tuple[str | None, bool]:
        """One pass over the memory folder. Returns (stop reason, push was rejected)."""
        self.report = {"warning": list(self.warnings), "sent": [], "linked": [], "skipped": [], "quarantine": [],
                       "conflict": [], "commanding": [], "provenance": []}
        self.conflicts = {}
        self.expected_head = git(self.repo, "rev-parse", "HEAD").stdout.strip()
        self.existing = existing_notes(self.repo)
        items = [p for p in (self.prepare(f, canon) for f in sorted(self.args.src.glob("*.md"))) if p]
        writes = [i for i in items if i[0] == "write"]
        self.report["linked"] = [f"{i[3]['source'].split(':', 1)[1]} -> {i[3]['note_path']}"
                                 for i in items if i[0] == "link"]
        sent = [i[3]["note_path"] for i in writes]
        if self.args.dry_run:
            self.report["sent"] = sent  # what would be sent
            return None, False
        for n in range(0, len(writes), self.args.batch):
            stop = self.commit(writes[n:n + self.args.batch], n // self.args.batch + 1)
            if stop:
                return stop, False
        rows = {row["source"]: row for _k, _t, _n, row in items}
        if writes:
            save_state(self.pending_file, rows)
            # Push exactly to the branch the run was checked against.
            branch = git(self.repo, "symbolic-ref", "-q", "HEAD").stdout.strip()
            remote, ref = git(self.repo, "for-each-ref", "--format=%(upstream:remotename) %(upstream:remoteref)",
                              branch).stdout.split()
            # The checked commit itself, not HEAD: anything added on top later is not pushed unchecked.
            res = git(self.repo, "push", "-q", remote, f"{self.last_commit}:{ref}", check=False)
            if res.returncode != 0:
                # Only a branch moved by another host is worth a new pass; anything else stops the run.
                return "push failed: " + res.stderr.strip()[-200:], "rejected]" in res.stderr
        self.report["sent"] = sent
        self.state.update(rows)
        save_state(self.state_file, self.state)
        self.pending_file.unlink(missing_ok=True)
        self.commits_file.unlink(missing_ok=True)
        return None, False

    def recover_pending(self) -> None:
        """Keep the rows of an earlier run whose notes reached the upstream exactly as prepared."""
        pending = load_state(self.pending_file)
        for source, row in pending.items():
            target = self.repo / row["note_path"]
            if target.exists() and sha(target.read_text(encoding="utf-8")) == row["note_sha"]:
                self.state[source] = row
        if pending:
            save_state(self.state_file, self.state)
            self.pending_file.unlink()

    def execute(self) -> str | None:
        stop = self.precheck()
        if stop:
            return stop
        if not self.args.dry_run:
            self.recover_pending()
        canon = platform_names(self.args.canon_dir)
        for _ in range(PUSH_ATTEMPTS):
            stop, rejected = self.attempt(canon)
            if not rejected:
                if not stop and not self.args.dry_run:
                    save_state(self.conflicts_file, self.conflicts, CONFLICT_FIELDS)
                return stop
            # Another host pushed first: drop this run's commits, take the fresh branch, run again.
            stop = self.precheck()
            if stop:
                return stop
        return f"push rejected {PUSH_ATTEMPTS} times, commits discarded, next run retries"

    def accept_upstream(self, names: list[str] | None) -> str | None:
        """Let the draft take the PD-memory version of notes in conflict; names None means all of them."""
        stop = self.precheck()
        if stop:
            return stop
        self.expected_head = git(self.repo, "rev-parse", "HEAD").stdout.strip()
        conflicts = load_state(self.conflicts_file, CONFLICT_FIELDS)
        prefix = f"{self.args.host}:"
        wanted = sorted(s for s in conflicts if s.startswith(prefix)) if names is None else [prefix + n for n in names]
        self.report = {"accepted": [], "refused": []}
        for source in wanted:
            reason = self.accept_one(source, conflicts.get(source))
            name = source.split(":", 1)[1]
            if reason:
                self.report["refused"].append(f"{name}: {reason}")
                continue
            self.report["accepted"].append(name)
            del conflicts[source]
            save_state(self.conflicts_file, conflicts, CONFLICT_FIELDS)
        refused = len(self.report["refused"])
        return f"{refused} notes not accepted" if refused else None

    def accept_one(self, source: str, conflict: dict | None) -> str | None:
        if not conflict or conflict["kind"] not in ACCEPTABLE:
            return "no conflict of this kind in the last completed run"
        row = self.state.get(source)
        if conflict["kind"] == UNLINKED_DIFFERS:
            # Accepting links the draft to the note it was compared with, as an identical draft would be.
            if row or not conflict["id"]:
                return "sync state does not match the conflict"
            row = {"source": source, "src_sha": "", "id": conflict["id"], "note_path": conflict["note_path"],
                   "note_sha": "", "adopted": conflict["adopted"]}
        elif not row or row["note_path"] != conflict["note_path"]:
            return "sync state does not match the conflict"
        draft = self.args.src / source.split(":", 1)[1]
        tmp = draft.with_name(f".{draft.name}.accept")
        try:
            return self.replace_draft(source, conflict, row, draft, tmp)
        except (OSError, UnicodeDecodeError) as exc:
            return f"cannot read or write ({type(exc).__name__}); nothing accepted"
        finally:
            try:
                tmp.unlink(missing_ok=True)
            except OSError as exc:
                print(f"pd-memory accept: temporary file {tmp.name} left behind ({type(exc).__name__})",
                      file=sys.stderr)

    def replace_draft(self, source: str, conflict: dict, row: dict, draft: Path, tmp: Path) -> str | None:
        target = self.repo / conflict["note_path"]
        if not draft.is_file() or not target.is_file():
            return "draft or note is missing"
        text = draft.read_text(encoding="utf-8", errors="replace")
        note = target.read_text(encoding="utf-8")
        if sha(text) != conflict["src_sha"]:
            return "draft changed after the conflict was reported; run the sync again"
        if sha(note) != conflict["note_sha"]:
            return "note changed in PD-memory after the conflict was reported; run the sync again"
        if not self.unchanged_since_read():
            return "the clone changed after it was read (another writer)"
        try:
            new_text = draft_from_note(text, note)
        except ValueError as exc:
            return str(exc)
        # The memory folder keeps no history: the replaced draft is kept beside the sync state.
        backup = self.args.state / "accepted-backup" / f"{draft.name}.{conflict['src_sha'][:12]}"
        backup.parent.mkdir(parents=True, exist_ok=True)
        backup.write_bytes(draft.read_bytes())
        tmp.write_text(new_text, encoding="utf-8")
        if sha(draft.read_text(encoding="utf-8", errors="replace")) != conflict["src_sha"]:
            return "draft changed while accepting; nothing written"
        tmp.replace(draft)
        # Another writer may have replaced the draft right after us: the state then must not claim our text.
        if sha(draft.read_text(encoding="utf-8", errors="replace")) != sha(new_text):
            return "draft changed right after accepting; state left unchanged, run the sync again"
        self.state[source] = dict(row, src_sha=sha(new_text), note_sha=conflict["note_sha"])
        save_state(self.state_file, self.state)
        return None

    def confirmed_notes(self) -> set[str]:
        """Draft file names whose note is confirmed in PD-memory right now, by fresh hashes.

        Not taken from the state alone (peer session 2026-12-14-04): the draft still hashes to the
        version this host sent or linked, and the note exists and hashes to what was sent or linked.
        A changed draft or a note changed by its owner keeps its pointer until the next sync settles it.
        """
        prefix = f"{self.args.host}:"
        names = set()
        for source, row in self.state.items():
            if not source.startswith(prefix) or not row.get("note_path") or not row.get("note_sha"):
                continue
            name = source[len(prefix):]
            draft, note = self.args.src / name, self.repo / row["note_path"]
            if not (draft.is_file() and note.is_file()):
                continue
            if (sha(draft.read_text(encoding="utf-8", errors="replace")) == row["src_sha"]
                    and sha(note.read_text(encoding="utf-8")) == row["note_sha"]):
                names.add(name)
        return names

    def prune_index(self) -> None:
        """Remove pointers to confirmed notes from the agent's own index (index_prune.py)."""
        index = self.args.src / "MEMORY.md"
        if not index.is_file():
            return
        try:
            status, removed, remaining = index_prune.apply(index, self.confirmed_notes(),
                                                         self.args.state / "index-backup", self.args.dry_run)
        except (OSError, UnicodeDecodeError) as exc:
            self.report["index"] = [f"not pruned ({type(exc).__name__}); notes are unaffected"]
            return
        self.report["index"] = [f"{status}; remaining {remaining}"] + [f"removed pointer: {n}" for n in removed]

    def write_report(self, stop: str | None) -> None:
        mode = " (dry run, nothing written)" if self.args.dry_run else ""
        lines = [f"# PD-memory sync {self.args.host} {dt.datetime.now().isoformat(timespec='seconds')}{mode}",
                 f"result: {'stopped: ' + stop if stop else 'completed'}"]
        for key, items in self.report.items():
            lines.append(f"\n## {key} ({len(items)})")
            lines.extend(f"- {i}" for i in items)
        name = "dry-run.md" if self.args.dry_run else "last-run.md"
        (self.args.state / name).write_text("\n".join(lines) + "\n", encoding="utf-8")
        if not stop and not self.args.dry_run:
            (self.args.state / "last-success").touch()
        print(f"pd-memory sync{mode}: {lines[1]}; " + ", ".join(f"{k} {len(v)}" for k, v in self.report.items()))


def main() -> int:
    root = iwe_root()
    ap = argparse.ArgumentParser()
    ap.add_argument("--src", type=Path, required=True, help="agent memory folder")
    ap.add_argument("--repo", type=Path, default=Path(os.environ.get("IWE_MEMORY_REPO", root / "PD-memory")))
    ap.add_argument("--host", default=None, help="machine label; default: the label file, see the module doc")
    ap.add_argument("--agent", default="claude-code", help="agent whose memory folder this is (author of notes)")
    ap.add_argument("--wp", default="", help="work product reference for commit messages, e.g. 'WP-589 F29'")
    ap.add_argument("--accept-upstream", action="append", default=[], metavar="NAME",
                    help="draft file name in conflict: take the PD-memory version")
    ap.add_argument("--accept-upstream-all", action="store_true",
                    help="take the PD-memory version for every conflict of this host from the last run")
    ap.add_argument("--state", type=Path, default=None)
    ap.add_argument("--canon-dir", type=Path, default=root / ".claude" / "memory-canon")
    ap.add_argument("--owner-emails", type=Path,
                    default=Path(os.environ.get("IWE_MEMORY_OWNER_EMAILS", Path.home() / ".config/iwe/owner-emails")))
    ap.add_argument("--batch", type=int, default=100)
    ap.add_argument("--dry-run", action="store_true", help="report what would happen, write nothing")
    ap.add_argument("--prune-index", action="store_true",
                    help="remove pointers to confirmed notes from the agent's MEMORY.md (also switched on "
                         "per machine by ~/.config/iwe/pd-memory-prune-index)")
    ap.add_argument("--once-a-day", action="store_true")
    ap.add_argument("--lock-wait", type=float, default=30.0, help="seconds to wait for the clone lock")
    args = ap.parse_args()
    accepting = bool(args.accept_upstream) or args.accept_upstream_all
    if accepting and args.dry_run:
        ap.error("--accept-upstream writes the draft and the state; it has no dry run")
    if args.host is not None and not HOST_LABEL.fullmatch(args.host):
        ap.error("--host: letters, digits, dot, dash and underscore, starting with a letter or digit")
    if not (args.repo / "MEMORY.md").is_file():
        print(f"pd-memory sync: no PD-memory clone at {args.repo}, nothing to do")
        return 0
    args.host = args.host or host_label(Path(os.environ.get(
        "IWE_MEMORY_HOST_FILE", Path.home() / ".config" / "iwe" / "pd-memory-host")))
    args.state = args.state or root / ".iwe-runtime" / "pd-memory-sync" / args.host
    lock = take_lock(args.repo, args.lock_wait)
    if lock is None:
        print(f"pd-memory sync: the clone lock is still held after {args.lock_wait:.0f} s, nothing to do")
        return 0
    with lock:
        if args.once_a_day and not accepting and ran_today(args.state):
            return 0
        args.state.mkdir(parents=True, exist_ok=True)
        run = Run(args)
        if accepting:
            return accept_main(run, None if args.accept_upstream_all else args.accept_upstream)
        return sync_main(run)


def prune_enabled(args) -> bool:
    """Pruning runs only where the machine owner switched it on (a file), or when asked explicitly."""
    switch = Path(os.environ.get("IWE_MEMORY_PRUNE_FILE", Path.home() / ".config" / "iwe" / "pd-memory-prune-index"))
    return args.prune_index or switch.is_file()


def sync_main(run: Run) -> int:
    try:
        stop = run.execute()
        if not stop and prune_enabled(run.args):
            run.prune_index()
    except subprocess.CalledProcessError as exc:
        # A failed call must still leave a report; the day mark is not set, so the next start retries.
        what = " ".join(Path(str(c)).name for c in exc.cmd[:5] if not str(c).startswith("-C"))
        stop = f"{what} failed (exit {exc.returncode}): " + (exc.stderr or "").strip()[-200:]
    run.write_report(stop)
    return 1 if stop else 0


def accept_main(run: Run, names: list[str] | None) -> int:
    try:
        stop = run.accept_upstream(names)
    except subprocess.CalledProcessError as exc:
        stop = f"git failed (exit {exc.returncode}): " + (exc.stderr or "").strip()[-200:]
    for key in ("accepted", "refused"):
        for item in run.report.get(key, []):
            print(f"{key}: {item}")
    print(f"pd-memory accept: {'stopped: ' + stop if stop else 'completed'}")
    return 1 if stop else 0


if __name__ == "__main__":
    sys.exit(main())
