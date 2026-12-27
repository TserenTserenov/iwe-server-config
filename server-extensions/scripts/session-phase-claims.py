#!/usr/bin/env python3
"""Phase claims of a WP at session open and close (WP-561 F119, pilot decisions 24.12).

The claims live in the shared git storage and belong to wp-phase-claim.py of the
governance repo (WP-482 F9). This script only shows them and reminds:

  open   who holds which phase of the WP, for the opening message to the pilot
  close  what this session left behind: an unfinished claim, a submission without its
         published number (written here), files changed without any claim (logged)
  count  outcomes of the logged closes; a repeated close of one session counts once

open and close always exit 0: neither an opening nor a close waits for the claims storage longer
than the limits below, and an unread table is said aloud, not shown as "nobody works".
"""
import argparse
import collections
import datetime
import importlib.util
import json
import os
import re
import shlex
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

COMMAND = "scripts/wp-phase-claim.py"
SHOW_LIMIT_SEC = 10
STOP_GRACE_SEC = 1  # inside a limit: git removes its lock files on SIGTERM, not on SIGKILL
SUBMIT_LIMIT_SEC = 45  # for all submissions of one close together
STALE_HOURS = 24
TEMP_ROOTS = ("/tmp/", "/private/tmp/", "/var/folders/", "/private/var/folders/")
IN_WORK, SUBMITTED = "в работе", "сдана"
WP_RE = re.compile(r"^WP-(\d+)$")
JOURNAL_REPOS = ("MC-sessions",)
# Files of the governance repo that sessions and night jobs touch in passing: a change
# there says nothing about work on a phase without a claim.
SERVICE_FILES = re.compile(r"^(?:current/|archive/wp-contexts/|decisions/decision-log-|inbox/(?:agent|captures)/"
                           r"|inbox/WP-\d+/WP-\d+-archive\.md$)")


class Unread(Exception):
    """The claims table could not be read; says why."""


class NotInstalled(Exception):
    """This governance repo has no claim command; there is nothing to show or remind of."""


class ClaimCommand:
    """wp-phase-claim.py as published: the governance checkout may lag behind origin."""

    def __init__(self, gov: Path, wp: str, folder: str):
        found = WP_RE.match(wp)
        if not found:
            raise Unread(f"РП «{wp}» не вида WP-N")
        self.gov, self.wp = gov, found.group(1)
        inside = subprocess.run(["git", "-C", str(gov), "rev-parse", "--git-dir"], capture_output=True, check=False,
                                timeout=SHOW_LIMIT_SEC)
        if inside.returncode != 0:
            raise Unread(f"репозиторий стратегии не открывается: {gov}")
        shown = subprocess.run(["git", "-C", str(gov), "show", f"origin/main:{COMMAND}"],
                               capture_output=True, check=False, timeout=SHOW_LIMIT_SEC)
        if shown.returncode != 0:
            raise NotInstalled(COMMAND)
        self.path = Path(folder) / "wp-phase-claim.py"
        self.path.write_bytes(shown.stdout)

    def run(self, name: str, *args: str, limit: int) -> dict:
        command = [sys.executable, str(self.path), name, "--wp", self.wp, "--repo", str(self.gov), "--json", *args]
        # Its own process group: on timeout the git and ssh children must go too.
        with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                              start_new_session=True) as running:
            try:
                out, err = running.communicate(timeout=limit - STOP_GRACE_SEC)
            except subprocess.TimeoutExpired as error:
                stop_group(running)
                raise Unread(f"нет ответа за {limit:.0f} с") from error
        if running.returncode != 0:
            raise Unread(" ".join(err.split())[:300] or f"код {running.returncode}")
        return json.loads(out)

    def by_hand(self, name: str, session: str, claim: dict) -> str:
        """The published command for the pilot's shell: the governance checkout may hold an older one."""
        gov = shlex.quote(str(self.gov))
        return (f"git -C {gov} show origin/main:{COMMAND} | python3 - {name} --wp {self.wp} --repo {gov} "
                f"--session {session} --claim {claim['id']}")

    def module(self):
        spec = importlib.util.spec_from_file_location("wp_phase_claim", self.path)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module


def stop_group(running: subprocess.Popen) -> None:
    os.killpg(running.pid, signal.SIGTERM)
    try:
        running.communicate(timeout=STOP_GRACE_SEC)
    except subprocess.TimeoutExpired:
        os.killpg(running.pid, signal.SIGKILL)


def age_hours(stamp: str) -> float:
    then = datetime.datetime.strptime(stamp, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=datetime.timezone.utc)
    return (datetime.datetime.now(datetime.timezone.utc) - then).total_seconds() / 3600


def claim_line(claim: dict) -> str:
    hours = age_hours(claim["claimed_at"])
    age = f"{hours / 24:.0f} дн." if hours >= 48 else f"{hours:.0f} ч" if hours >= 1 else "меньше часа"
    line = f"{claim['phase']} {claim['state']}: сессия {claim['session']} на {claim['host']}, взята {age} назад"
    if claim["state"] == SUBMITTED:
        published = claim.get("published")
        line += ", опубликовано " + ", ".join(f"{repo} {sha[:10]}" for repo, sha in published.items()) if published \
            else ", опубликованного номера нет: проверь, вышла ли работа"
    if hours > STALE_HOURS:
        line += f" — старше суток, предложи пилоту снять (заявка {claim['id']})"
    return line


def open_lines(gov: str, wp: str) -> list:
    """Lines of the opening message; [] when no phase of the WP is claimed."""
    try:
        with tempfile.TemporaryDirectory() as folder:
            claims = ClaimCommand(Path(gov), wp, folder).run("show", limit=SHOW_LIMIT_SEC)["claims"]
        lines = [f"- {claim_line(claim)}" for claim in claims]
    except NotInstalled:
        return []
    except Exception as error:  # the opening message must survive any defect here, but must say so
        return [f"Занятые фазы не прочитаны ({error or type(error).__name__}): до первой правки проверь их командой show"]
    return ["Занятые фазы РП:", *lines] if lines else []


def semaphore_fields(text: str) -> dict:
    fields = {}
    for line in text.splitlines():
        key, sep, value = line.partition(": ")
        if sep:
            fields.setdefault(key, value.strip())
    return fields


def changed_files(text: str) -> list:
    """«репозиторий:файл» the guard recorded as changed by the session."""
    files = set()
    for line in text.splitlines():
        if not line.startswith("file_v2: "):
            continue
        entry = json.loads(line.partition(": ")[2])
        if not entry["repo"].startswith(TEMP_ROOTS):
            repo = Path(entry["repo"])
            files.add(f"{(repo.parent if repo.name == '.git' else repo).name}:{entry['path']}")
    return sorted(files)


def submitted_commits(claim: dict, home: str) -> str:
    return " ".join(sha if repo == home else f"<папка {repo}>@{sha}" for repo, sha in claim["submission"].items())


def unseen(claim: dict, submit: str, home: str) -> str:
    """Published is not received. Records of older versions have no such field and stay silent."""
    evident = claim.get("seen") and claim.get("seen_for") == claim["submission"]
    if "seen" not in claim or evident or not claim["submission"]:
        return ""
    return (f"{claim['phase']} сдана и опубликована, но не сказано, где и кем результат увиден у получателя. "
            f"Проверь и повтори: {submit} --commit {submitted_commits(claim, home)} --seen \"где и кем увидено\"")


def finish_claim(command: ClaimCommand, claim: dict, session: str, home: str, deadline: float) -> str:
    """Reminder about one claim of this session; '' when nothing is left to do."""
    submit = command.by_hand("submit", session, claim)
    if claim["state"] == IN_WORK:
        return (f"{claim['phase']} осталась за этой сессией. Готова — сдай: {submit} --commit <коммит>; "
                f"не закончена — сними: {command.by_hand('release', session, claim)}")
    submission = claim["submission"]
    if claim.get("published"):
        return unseen(claim, submit, home)
    if list(submission) == [home]:
        try:
            left = deadline - time.monotonic()
            if left <= STOP_GRACE_SEC:
                raise Unread("не хватило времени")
            again = command.run("submit", "--session", session, "--claim", claim["id"], "--commit", submission[home],
                                limit=left)
        except Unread as error:
            return (f"{claim['phase']} сдана, опубликованный номер не записан ({error}); "
                    f"повтори: {submit} --commit {submission[home]}")
        if again.get("claim", {}).get("published"):
            return unseen({**claim, **again["claim"]}, submit, home)
    return (f"{claim['phase']} сдана, но опубликованного номера нет. "
            f"После публикации повтори: {submit} --commit {submitted_commits(claim, home)}")


def is_service(file: str, home: str) -> bool:
    repo, _, name = file.partition(":")
    return repo in JOURNAL_REPOS or (repo == home and bool(SERVICE_FILES.match(name)))


def check_claims(gov: str, wp: str, session: str, files: list) -> dict:
    home = Path(gov).name
    with tempfile.TemporaryDirectory() as folder:
        command = ClaimCommand(Path(gov), wp, folder)
        table = command.run("show", limit=SHOW_LIMIT_SEC)
        mine = [claim for claim in table["claims"] if claim["session"] == session]
        deadline = time.monotonic() + SUBMIT_LIMIT_SEC
        reminders = [text for text in (finish_claim(command, claim, session, home, deadline) for claim in mine) if text]
        unclaimed = []
        if not mine and session not in table.get("sessions", []):  # an accepted or released claim is no longer in the table
            is_shared = command.module().is_shared
            unclaimed = [f for f in files if not is_service(f, home) and not is_shared(f, home, int(command.wp))]
    outcome = "reminded" if reminders else "no_claim" if unclaimed else "ok"
    return {"claims": [claim["id"] for claim in mine], "reminders": reminders, "unclaimed": unclaimed, "outcome": outcome}


def close(args) -> None:
    record = {"sem": args.sem, "reminders": []}
    try:
        text = Path(args.sem).read_text(encoding="utf-8", errors="replace")
        fields = semaphore_fields(text)
        wp, session = fields.get("wp", ""), fields.get("session_id", "")
        if not WP_RE.match(wp) or not session:
            return
        record.update(wp=wp, session=session, agent=fields.get("agent"))
        record.update(check_claims(args.gov, wp, session, changed_files(text)))
    except NotInstalled:
        return
    except Exception as error:  # a close never stops here: the defect is printed and logged
        record.update(outcome="error", error=f"{type(error).__name__}: {error}")
        print(f"  Заявка на фазу: не проверена ({error})", file=sys.stderr)
    for text in record["reminders"]:
        print(f"  Заявка на фазу: {text}", file=sys.stderr)
    record["at"] = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    log = Path(args.log).absolute()
    try:
        log.parent.mkdir(parents=True, exist_ok=True)
        with log.open("a", encoding="utf-8") as out:
            out.write(json.dumps(record) + "\n")  # ASCII: a file name may be not valid UTF-8
    except OSError as error:
        print(f"  Заявка на фазу: журнал не записан ({log}): {error}", file=sys.stderr)


def count_lines(log: str, since: str) -> list:
    """Sessions per outcome, the last close of a session wins; then the sessions without a claim."""
    if not Path(log).is_file():
        return [f"Журнала закрытий нет: {log}"]
    last, unread = {}, 0
    for line in Path(log).read_text(encoding="utf-8", errors="replace").splitlines():
        try:
            record = json.loads(line)
            if record["at"] >= since and record["outcome"]:
                last[record["session"]] = record
        except (ValueError, KeyError, TypeError):  # a torn line, or a close whose session mark was unreadable
            unread += 1
    outcomes = collections.Counter(record["outcome"] for record in last.values())
    lines = [f"Закрытых сессий с РП: {len(last)}", *(f"- {name}: {number}" for name, number in outcomes.most_common())]
    if unread:
        lines.append(f"Строк журнала без сессии, в счёт не вошли: {unread}")
    return lines + [f"{record['at'][:10]} {record['wp']} {record['agent']} {session}: {', '.join(record['unclaimed'][:3])}"
                    for session, record in last.items() if record["outcome"] == "no_claim"]


def main(argv: list) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    sub = parser.add_subparsers(dest="command", required=True)
    opening = sub.add_parser("open")
    opening.add_argument("--gov", required=True)
    opening.add_argument("--wp", required=True)
    closing = sub.add_parser("close")
    for name in ("--gov", "--sem", "--log"):
        closing.add_argument(name, required=True)
    counting = sub.add_parser("count")
    counting.add_argument("--log", required=True)
    counting.add_argument("--since", default="", help="YYYY-MM-DD, UTC")
    args = parser.parse_args(argv)
    if sys.stdout:  # None when the caller closed it
        sys.stdout.reconfigure(encoding="utf-8", errors="backslashreplace")  # any locale, any file name
    if args.command in ("open", "count"):
        for line in open_lines(args.gov, args.wp) if args.command == "open" else count_lines(args.log, args.since):
            print(line)
    else:
        close(args)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
