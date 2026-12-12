"""Local dispatcher confirmation for a single Codex job and conversation.

Only a live endpoint under the account's private directory can answer. A task
number in a reply selects which endpoint to query. It does not confirm a job.
The dispatcher and the hook share the same OS account and trust boundary.
"""

import json
import os
import re
import socket
import stat
import threading
import time
from pathlib import Path

TASK_ID = re.compile(r"\bWAKE-[A-F0-9]{16}\b", re.IGNORECASE | re.ASCII)
PROBE_TIMEOUT = 0.3
MAX_REPLY = 256


def state_directory(*, create=False):
    directory = Path.home() / ".iwe-wake"
    if create:
        directory.mkdir(mode=0o700, exist_ok=True)
    info = directory.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
        raise PermissionError(f"private dispatcher directory required: {directory}")
    return directory


def pending(task_id, client, session_id):
    if not session_id or not TASK_ID.fullmatch(task_id):
        return False
    task_id = task_id.upper()
    try:
        path = state_directory() / f"{task_id}.sock"
        info = path.lstat()
        if not stat.S_ISSOCK(info.st_mode) or info.st_uid != os.getuid():
            return False
        with socket.socket(socket.AF_UNIX) as connection:
            connection.settimeout(PROBE_TIMEOUT)
            connection.connect(str(path))
            # The dispatcher writes one fixed-size record in one send, then closes.
            # A bounded, single read keeps a nonresponsive socket out of the Stop path.
            data = connection.recv(MAX_REPLY, socket.MSG_WAITALL)
        claim = json.loads(data)
    except (OSError, ValueError):
        return False
    return claim == {"task": task_id, "client": client, "session": session_id}


class Registration:
    """Answer only while this dispatcher owns a live, unexpired return path."""

    def __init__(self, task_id, client, session_id, *, expires_at):
        self.path = state_directory() / f"{task_id}.sock"
        self.expires_at = expires_at
        self.reply = json.dumps({"task": task_id, "client": client, "session": session_id}).encode()
        self.closed = threading.Event()
        self.listener = socket.socket(socket.AF_UNIX)
        self.thread = threading.Thread(target=self._serve, daemon=True)

    def __enter__(self):
        bound = False
        try:
            self.listener.bind(str(self.path))
            bound = True
            self.path.chmod(0o600)
            self.listener.listen(4)
            self.listener.settimeout(PROBE_TIMEOUT)
            self.thread.start()
        except BaseException:
            self.listener.close()
            if bound:
                self.path.unlink(missing_ok=True)
            raise
        return self

    def _serve(self):
        while not self.closed.is_set() and time.monotonic() < self.expires_at:
            try:
                connection, _ = self.listener.accept()
            except TimeoutError:
                continue
            except OSError:
                return
            with connection:
                if self.closed.is_set() or time.monotonic() >= self.expires_at:
                    return
                try:
                    connection.settimeout(PROBE_TIMEOUT)
                    connection.sendall(self.reply)
                except OSError:
                    continue  # The requester may have closed its short-lived probe.

    def __exit__(self, *_):
        self.closed.set()
        try:
            self.path.unlink(missing_ok=True)
        finally:
            self.listener.close()
            self.thread.join()
