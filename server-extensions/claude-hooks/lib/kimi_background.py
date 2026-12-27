"""Read Kimi's live shell task record for the conversation handled by Stop."""

import json
import math
import os
import re
import subprocess
import time
from pathlib import Path

KIMI_TASK_ID = re.compile(r"\bbash-[a-z0-9]{8}\b", re.ASCII)
HEARTBEAT_MAX_AGE = 15
# "ps" reports whole seconds, and the journal's stamp is taken separately from the process start.
START_TIME_TOLERANCE = 5


def session_key(value):
    return value.removeprefix("session_")


def read_record(path):
    if not path.is_file():
        raise OSError(f"Kimi task record is unavailable: {path.name}")
    with path.open(encoding="utf-8") as source:
        value = json.loads(source.read(32_768))
    return value if isinstance(value, dict) else {}


def process_started_at(pid):
    """Start time of a live process in epoch seconds, or None if it is gone or a zombie."""
    shown = subprocess.run(["ps", "-o", "stat=,lstart=", "-p", str(pid)], capture_output=True, text=True,
                           timeout=5, check=False, env={**os.environ, "LC_ALL": "C"})
    if shown.returncode != 0 or not shown.stdout.strip():
        return None
    state, started = shown.stdout.strip().split(None, 1)
    if state.startswith("Z"):
        return None
    return time.mktime(time.strptime(started, "%a %b %d %H:%M:%S %Y"))


def field(row, *names):
    """Nested value of a journal row, or None where a level is missing."""
    for name in names:
        row = row.get(name) if isinstance(row, dict) else None
    return row


def journal_task(journal, task_id):
    """Start record of a task that the Kimi Code journal does not show as finished, or None.

    A long task may have started megabytes before the end, so the whole file is read.
    A task that Kimi lost gets no "task.terminated", only the notice sent to the model
    about an ended task. An unreadable last row may be the end of this very task: it confirms
    nothing."""
    started = None
    line = ""
    with journal.open(encoding="utf-8") as rows:
        for line in rows:
            if task_id not in line:
                continue
            row = json.loads(line)
            if field(row, "message", "origin", "taskId") == task_id:
                started = None
            elif field(row, "info", "taskId") == task_id:
                started = row["info"] if row.get("type") == "task.started" else None
    json.loads(line)
    return started


def pending_code_task(journal, task_id):
    """Kimi Code keeps no task files: the journal and the live process are the evidence.
    The start time tells the task's process from a later one that got the same number."""
    task = journal_task(journal, task_id)
    if task is None or task.get("kind") != "process" or task.get("status") != "running":
        return False
    pid, started_ms = task.get("pid"), task.get("startedAt")
    if type(pid) is not int or pid <= 1 or type(started_ms) not in (int, float):
        return False
    alive_since = process_started_at(pid)
    return alive_since is not None and abs(alive_since - started_ms / 1000) <= START_TIME_TOLERANCE


def pending_kimi_task(journal, session_id, task_id):
    """The task ID in the reply is only a lookup key into the current session."""
    if not journal or not session_id or not KIMI_TASK_ID.fullmatch(task_id):
        return False
    path = Path(journal)
    if path.name == "context.jsonl":
        session_dir = path.parent
    elif path.name == "wire.jsonl" and path.parent.name == "main" and path.parent.parent.name == "agents":
        session_dir = path.parents[2]
    else:
        return False
    if session_key(session_dir.name) != session_key(session_id):
        return False
    if path.name == "wire.jsonl":
        try:
            return pending_code_task(path, task_id)
        except (OSError, ValueError, OverflowError, subprocess.TimeoutExpired):
            return False

    task = path.parent / "tasks" / task_id
    try:
        spec = read_record(task / "spec.json")
        if (spec.get("version") != 1 or spec.get("id") != task_id or spec.get("kind") != "bash"
                or not isinstance(spec.get("session_id"), str)
                or session_key(spec["session_id"]) != session_key(session_id)):
            return False
        runtime = read_record(task / "runtime.json")
        heartbeat = runtime.get("heartbeat_at")
        pid = runtime.get("worker_pid")
        if (runtime.get("status") != "running" or runtime.get("finished_at") is not None
                or type(pid) is not int or pid <= 1 or type(heartbeat) not in (int, float)
                or not math.isfinite(heartbeat) or not 0 <= time.time() - heartbeat <= HEARTBEAT_MAX_AGE):
            return False
        if read_record(task / "control.json").get("kill_requested_at") is not None:
            return False
        os.kill(pid, 0)
    except (OSError, ValueError, OverflowError):
        return False
    return True
