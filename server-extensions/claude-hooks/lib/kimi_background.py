"""Read Kimi's live shell task record for the conversation handled by Stop."""

import json
import math
import os
import re
import time
from pathlib import Path

KIMI_TASK_ID = re.compile(r"\bbash-[a-z0-9]{8}\b", re.ASCII)
HEARTBEAT_MAX_AGE = 15


def session_key(value):
    return value.removeprefix("session_")


def read_record(path):
    if not path.is_file():
        raise OSError(f"Kimi task record is unavailable: {path.name}")
    with path.open(encoding="utf-8") as source:
        value = json.loads(source.read(32_768))
    return value if isinstance(value, dict) else {}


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
