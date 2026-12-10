#!/usr/bin/env python3
"""Send new and changed personal notes from an agent's memory folder to PD-memory (WP-589 F29).

The agent's built-in memory folder (Claude Code) is the draft; PD-memory is the
source. Pilot decision 10.12.2026: send automatically, but only after clean checks.

What it does, in order (any failure stops the run and is reported, nothing is forced):
1. PD-memory clone must be clean and fast-forwardable (git pull --ff-only).
2. Candidates: top-level notes of the memory folder. Deny by default: index files,
   platform descriptions delivered by the template (names in the memory canon
   folder, `delivery: managed`), notes without frontmatter, description or a
   known type are skipped and listed in the report.
3. Each new or changed candidate is checked before anything is written: shared
   IWE secret corpus and personal-data scan. Any finding -> quarantine list
   (paths and classes only, no values), the note is not sent.
4. A note changed in PD-memory since the last sync (by another agent) is a
   conflict: not overwritten, listed for the human.
5. Notes are written in schema v2 (stable id per source, version grows on each
   change), MEMORY.md is rebuilt, commits go in batches through the PD-memory
   pre-commit hook, then push. A failed commit is rolled back and stops the run.
State (source -> id, hashes) lives outside the repository, per host.

Usage: sync_agent_memory.py --src DIR [--repo DIR] [--host NAME] [--state DIR]
                            [--canon-dir DIR] [--batch N] [--no-push] [--once-a-day]
Exit: 0 when the run completed (even with skipped notes), 1 when it stopped.
"""
import argparse
import csv
import datetime as dt
import hashlib
import json
import os
import socket
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import migrate_v1_to_v2 as mig  # noqa: E402
import personal_scan  # noqa: E402

INDEX_NAMES = {"MEMORY.md", "MEMORY-warm.md"}
STATE_FIELDS = ["source", "src_sha", "id", "note_path", "note_sha"]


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
        return {row["source"]: row for row in csv.DictReader(fh)}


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


def platform_names(canon_dir: Path) -> set[str]:
    return {p.name for p in canon_dir.rglob("*.md")} if canon_dir.is_dir() else set()


def classify(path: Path, canon: set[str]) -> tuple[dict | None, str, str]:
    """Return (fields, description, skip_reason) for one memory file."""
    if path.name in INDEX_NAMES or path.name in canon:
        return None, "", "platform or index file"
    text = path.read_text(encoding="utf-8", errors="replace")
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


class Run:
    def __init__(self, args):
        self.args = args
        self.repo = args.repo
        self.report = {"sent": [], "skipped": [], "quarantine": [], "conflict": []}
        self.owner = personal_scan.read_words(args.owner_emails if args.owner_emails.exists() else None)
        self.state_file = args.state / "state.csv"
        self.state = load_state(self.state_file)

    def precheck(self) -> str | None:
        if git(self.repo, "status", "--porcelain").stdout.strip():
            return "PD-memory clone has uncommitted changes"
        res = git(self.repo, "pull", "--ff-only", "-q", check=False)
        if res.returncode != 0:
            return "PD-memory clone cannot fast-forward: " + res.stderr.strip()[-200:]
        return None

    def prepare(self, path: Path, canon: set[str]) -> tuple[Path, str, dict] | None:
        key = f"{self.args.host}:{path.name}"
        text = path.read_text(encoding="utf-8", errors="replace")
        row = self.state.get(key)
        if row and row["src_sha"] == sha(text):
            return None
        fields, description, reason = classify(path, canon)
        if reason:
            self.report["skipped"].append(f"{path.name}: {reason}")
            return None
        findings = sorted(set(secret_ids(text)) | {cls for _l, cls, _f in personal_scan.scan_text(text, self.owner)})
        if findings:
            self.report["quarantine"].append(f"{path.name}: {', '.join(findings)}")
            return None
        _fm, body = mig.split_frontmatter(text)
        now = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        if row:
            target = self.repo / row["note_path"]
            current = target.read_text(encoding="utf-8") if target.exists() else ""
            if sha(current) != row["note_sha"]:
                self.report["conflict"].append(f"{path.name} -> {row['note_path']}: changed in PD-memory since last sync")
                return None
            old, _ = mig.split_frontmatter(current)
            note = mig.render(fields, row["id"], description, self.args.host, key, False,
                              version=int(old.get("version", "1")) + 1, created_at=old.get("created_at"), updated_at=now)
            note_id = row["id"]
        else:
            note_id = f"mem_{mig.new_ulid()}"
            target = self.repo / "notes" / f"{mig.slugify(fields['name'])}--{note_id}.md"
            note = mig.render(fields, note_id, description, self.args.host, key, False)
        note += body.lstrip("\n")
        # Checked as it will be committed: the header adds the source name, which the hook scans too.
        findings = sorted(set(secret_ids(note)) | {cls for _l, cls, _f in personal_scan.scan_text(note, self.owner)})
        if findings:
            self.report["quarantine"].append(f"{path.name}: {', '.join(findings)}")
            return None
        return target, note, {"source": key, "src_sha": sha(text), "id": note_id,
                              "note_path": str(target.relative_to(self.repo)), "note_sha": sha(note)}

    def commit(self, batch: list[tuple[Path, str, dict]], number: int) -> str | None:
        for target, note, _row in batch:
            target.write_text(note, encoding="utf-8")
        notes = [str(t.relative_to(self.repo)) for t, _n, _r in batch]
        # The index is built from tracked notes, so the notes are staged first.
        git(self.repo, "add", "--", *notes)
        subprocess.run([sys.executable, str(Path(__file__).parent / "build_memory_index.py"), str(self.repo)], check=True)
        paths = notes + ["MEMORY.md"]
        git(self.repo, "add", "--", "MEMORY.md")
        msg = f"sync({self.args.host}): {len(batch)} notes from agent memory, batch {number} (WP-589 F29)"
        res = git(self.repo, "commit", "-q", "-m", msg, "--", *paths, check=False)
        if res.returncode != 0:
            git(self.repo, "reset", "-q", "--", *paths, check=False)
            git(self.repo, "checkout", "-q", "--", "MEMORY.md", check=False)
            for target, _n, row in batch:
                if row["source"] not in self.state:
                    target.unlink(missing_ok=True)
                else:
                    git(self.repo, "checkout", "-q", "--", row["note_path"], check=False)
            return "commit refused by checks: " + (res.stderr.strip() or res.stdout.strip())[-400:]
        for _t, _n, row in batch:
            self.state[row["source"]] = row
        save_state(self.state_file, self.state)
        self.report["sent"].extend(row["note_path"] for _t, _n, row in batch)
        return None

    def execute(self) -> str | None:
        stop = self.precheck()
        if stop:
            return stop
        canon = platform_names(self.args.canon_dir)
        pending = [p for p in (self.prepare(f, canon) for f in sorted(self.args.src.glob("*.md"))) if p]
        for i in range(0, len(pending), self.args.batch):
            stop = self.commit(pending[i:i + self.args.batch], i // self.args.batch + 1)
            if stop:
                return stop
        if pending and not self.args.no_push:
            res = git(self.repo, "push", "-q", "origin", "HEAD", check=False)
            if res.returncode != 0:
                return "push failed (commits stay local, next run retries): " + res.stderr.strip()[-200:]
        return None

    def write_report(self, stop: str | None) -> None:
        lines = [f"# PD-memory sync {self.args.host} {dt.datetime.now().isoformat(timespec='seconds')}",
                 f"result: {'stopped: ' + stop if stop else 'completed'}"]
        for key, items in self.report.items():
            lines.append(f"\n## {key} ({len(items)})")
            lines.extend(f"- {i}" for i in items)
        (self.args.state / "last-run.md").write_text("\n".join(lines) + "\n", encoding="utf-8")
        print(f"pd-memory sync: {lines[1]}; " + ", ".join(f"{k} {len(v)}" for k, v in self.report.items()))


def ran_today(state_dir: Path) -> bool:
    stamp = state_dir / "last-run.md"
    return stamp.exists() and dt.date.fromtimestamp(stamp.stat().st_mtime) == dt.date.today()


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
    ap.add_argument("--no-push", action="store_true")
    ap.add_argument("--once-a-day", action="store_true")
    args = ap.parse_args()
    args.state = args.state or root / ".iwe-runtime" / "pd-memory-sync" / args.host
    if not (args.repo / "MEMORY.md").is_file():
        print(f"pd-memory sync: no PD-memory clone at {args.repo}, nothing to do")
        return 0
    if args.once_a_day and ran_today(args.state):
        return 0
    args.state.mkdir(parents=True, exist_ok=True)
    run = Run(args)
    stop = run.execute()
    run.write_report(stop)
    return 1 if stop else 0


if __name__ == "__main__":
    sys.exit(main())
