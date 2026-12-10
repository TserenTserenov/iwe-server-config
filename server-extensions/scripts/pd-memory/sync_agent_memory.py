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
State (source -> id, hashes) lives outside the repository, per host. A run writes its
rows to a pending file before the push and into the state after it; rows of a run that
died after its push are kept when the note upstream matches them exactly.

Usage: sync_agent_memory.py --src DIR [--repo DIR] [--host NAME] [--state DIR]
                            [--canon-dir DIR] [--batch N] [--dry-run] [--once-a-day]
Exit: 0 when the run completed (even with skipped notes) or another run holds the
lock, 1 when it stopped.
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

INDEX_NAMES = {"MEMORY.md", "MEMORY-warm.md"}
STATE_FIELDS = ["source", "src_sha", "id", "note_path", "note_sha", "adopted"]
COMPARED_FIELDS = ("name", "description", "type")
PUSH_ATTEMPTS = 3
SOURCE_REF = re.compile(r'^source:.*\bref: "((?:[^"\\]|\\.)*)"', re.M)


def sha(text: str) -> str:
    return hashlib.sha256(text.encode()).hexdigest()


def git(repo: Path, *args: str, check: bool = True) -> subprocess.CompletedProcess:
    return subprocess.run(["git", "-C", str(repo), *args], capture_output=True, text=True, check=check)


def iwe_root() -> Path:
    return Path(os.environ.get("IWE_ROOT", Path.home() / "IWE"))


def load_state(path: Path) -> dict:
    if not path.exists():
        return {}
    with path.open(newline="") as fh:
        return {row["source"]: {f: row.get(f) or "" for f in STATE_FIELDS} for row in csv.DictReader(fh)}


def save_state(path: Path, state: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(".tmp")
    with tmp.open("w", newline="") as fh:
        w = csv.DictWriter(fh, fieldnames=STATE_FIELDS)
        w.writeheader()
        w.writerows(state.values())
    tmp.replace(path)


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


def unescape(value: str) -> str:
    return value.replace('\\"', '"').replace("\\\\", "\\")


def existing_notes(repo: Path) -> dict[str, list[dict]]:
    """Notes already in PD-memory by source file name: {file name: [{ref, note_path, id, text}]}."""
    found: dict[str, list[dict]] = {}
    for path in sorted((repo / "notes").glob("*.md")):
        text = path.read_text(encoding="utf-8", errors="replace")
        fm, _body = mig.split_frontmatter(text)
        m = SOURCE_REF.search(text[:text.find("\n---", 4)])
        if not m or ":" not in m.group(1):
            continue
        ref = unescape(m.group(1))
        found.setdefault(ref.split(":", 1)[1], []).append(
            {"ref": ref, "note_path": str(path.relative_to(repo)), "id": fm.get("id", ""), "text": text})
    return found


def same_content(fields: dict, description: str, body: str, note_text: str) -> bool:
    fm, note_body = mig.split_frontmatter(note_text)
    mine = {"name": fields["name"], "description": description, "type": fields["type"]}
    return (all(unescape(fm.get(k, "")) == mine[k] for k in COMPARED_FIELDS)
            and note_body.strip() == body.strip())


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
        if same_content(fields, description, body, match["text"]):
            return ("link", None, None, row)
        # Without state nobody can tell whether the shared note was edited by another agent: the human decides.
        self.report["conflict"].append(f"{path.name} -> {match['note_path']}: differs from the note of {match['ref']}")
        return None

    def updated(self, path: Path, key: str, text: str, fields: dict, description: str, body: str,
                row: dict) -> tuple | None:
        target = self.repo / row["note_path"]
        current = target.read_text(encoding="utf-8") if target.exists() else ""
        if sha(current) != row["note_sha"]:
            self.report["conflict"].append(f"{path.name} -> {row['note_path']}: changed in PD-memory since last sync")
            return None
        old, _ = mig.split_frontmatter(current)
        now = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        note = mig.render(fields, row["id"], description, self.args.host, key, False,
                          version=int(old.get("version", "1")) + 1, created_at=old.get("created_at"), updated_at=now)
        return self.checked(path, target, note + body.lstrip("\n"), key, text, row["id"], "")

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
        findings = findings_in(text, self.owner)
        if findings:
            self.report["quarantine"].append(f"{path.name}: {', '.join(findings)}")
            return None
        _fm, body = mig.split_frontmatter(text)
        if row and row["adopted"]:
            self.report["conflict"].append(f"{path.name} -> {row['note_path']}: note of another host, edit it there")
            return None
        if row:
            return self.updated(path, key, text, fields, description, body, row)
        if path.name in self.existing:
            return self.link_or_conflict(path, key, text, fields, description, body)
        note_id = f"mem_{mig.new_ulid()}"
        target = self.repo / "notes" / f"{mig.slugify(fields['name'])}--{note_id}.md"
        note = mig.render(fields, note_id, description, self.args.host, key, False) + body.lstrip("\n")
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
        msg = f"sync({self.args.host}): {len(batch)} notes from agent memory, batch {number} (WP-589 F29)"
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
        self.report = {"warning": self.warnings, "sent": [], "linked": [], "skipped": [], "quarantine": [],
                       "conflict": []}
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
                return stop
            # Another host pushed first: drop this run's commits, take the fresh branch, run again.
            stop = self.precheck()
            if stop:
                return stop
        return f"push rejected {PUSH_ATTEMPTS} times, commits discarded, next run retries"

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
    host = socket.gethostname().split(".")[0]
    ap = argparse.ArgumentParser()
    ap.add_argument("--src", type=Path, required=True, help="agent memory folder")
    ap.add_argument("--repo", type=Path, default=Path(os.environ.get("IWE_MEMORY_REPO", root / "PD-memory")))
    ap.add_argument("--host", default=host)
    ap.add_argument("--state", type=Path, default=None)
    ap.add_argument("--canon-dir", type=Path, default=root / ".claude" / "memory-canon")
    ap.add_argument("--owner-emails", type=Path,
                    default=Path(os.environ.get("IWE_MEMORY_OWNER_EMAILS", Path.home() / ".config/iwe/owner-emails")))
    ap.add_argument("--batch", type=int, default=100)
    ap.add_argument("--dry-run", action="store_true", help="report what would happen, write nothing")
    ap.add_argument("--once-a-day", action="store_true")
    ap.add_argument("--lock-wait", type=float, default=30.0, help="seconds to wait for the clone lock")
    args = ap.parse_args()
    args.state = args.state or root / ".iwe-runtime" / "pd-memory-sync" / args.host
    if not (args.repo / "MEMORY.md").is_file():
        print(f"pd-memory sync: no PD-memory clone at {args.repo}, nothing to do")
        return 0
    lock = take_lock(args.repo, args.lock_wait)
    if lock is None:
        print(f"pd-memory sync: the clone lock is still held after {args.lock_wait:.0f} s, nothing to do")
        return 0
    if args.once_a_day and ran_today(args.state):
        return 0
    args.state.mkdir(parents=True, exist_ok=True)
    run = Run(args)
    try:
        stop = run.execute()
    except subprocess.CalledProcessError as exc:
        # A failed call must still leave a report; the day mark is not set, so the next start retries.
        what = " ".join(Path(str(c)).name for c in exc.cmd[:5] if not str(c).startswith("-C"))
        stop = f"{what} failed (exit {exc.returncode}): " + (exc.stderr or "").strip()[-200:]
    run.write_report(stop)
    return 1 if stop else 0


if __name__ == "__main__":
    sys.exit(main())
