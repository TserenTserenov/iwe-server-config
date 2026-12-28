"""Says when convergence-alarm.py has stopped completing its passes (WP-592 F15).

The alarm saves its state file at the end of every pass, so the file's time is its heartbeat. A silent
alarm looks exactly like "every copy is in order", so another job has to look: reader-copies-sync.py
calls `check` on each of its passes.

A Mac that has just woken up shows an old heartbeat too. The heartbeat therefore has to stay old over
STALE_CONFIRM_MIN of unbroken passes: a live alarm (every 15 minutes) refreshes it within that time.
The message goes where the source "convergence-alarm" goes: to the digest, not to the chat (pilot
25.12.2026: only missing checks are urgent; making this one urgent takes his word).
A missing file is a silent alarm too: this watcher runs only where the alarm is installed.
Not covered: both jobs dead at once.
"""

import datetime as dt
import json
import os
import subprocess
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parent
STALE_MIN = 120
STALE_CONFIRM_MIN = 30
PASS_GAP_MIN = 15  # a longer pause between two passes of the watcher means the Mac slept or was off
REPEAT_MIN = 360
QUIET_FROM, QUIET_TO = 23, 8  # local hours, as in convergence-alarm.py
# iwe-notify-sources: convergence-alarm
SOURCE_ID = "convergence-alarm"
ACCEPTED = ("iwe-notify: outcome=direct-sent", "iwe-notify: outcome=deferred")


def step(seen, heartbeat, now):
    """(new watcher state, message or None). `heartbeat` is the time of the alarm's last pass,
    None when it has left no state file."""
    if heartbeat and now - heartbeat < dt.timedelta(minutes=STALE_MIN):
        return {"last_pass": now.isoformat()}, None
    previous = seen.get("last_pass")
    seen = {**seen, "last_pass": now.isoformat()}
    unbroken = previous and now - dt.datetime.fromisoformat(previous) <= dt.timedelta(minutes=PASS_GAP_MIN)
    if not unbroken or "stale_since" not in seen:
        seen["stale_since"] = now.isoformat()
    if now - dt.datetime.fromisoformat(seen["stale_since"]) < dt.timedelta(minutes=STALE_CONFIRM_MIN):
        return seen, None
    if "last_sent" in seen and now - dt.datetime.fromisoformat(seen["last_sent"]) < dt.timedelta(minutes=REPEAT_MIN):
        return seen, None
    if now.hour >= QUIET_FROM or now.hour < QUIET_TO:
        return seen, None
    trace = f"последний проход {heartbeat:%d.%m %H:%M}" if heartbeat else "нет следов ни одного прохода"
    return seen, ("⚠️ Сторож отставания копий не работает, Мак\n\n"
                  f"{trace}; об отставших проверках агентов сейчас никто не скажет\n"
                  "что сделать: попросить агента проверить задачу com.iwe.convergence-alarm и её журнал ошибок")


def send(notify, secrets, text):
    """(accepted, what happened). The secrets file is sourced away from stdout, so only iwe-notify can
    print an outcome line; the arguments are copied first, so that file cannot change them."""
    script = ('secrets=$1 notify=$2 source_id=$3 text=$4; '
              'if [ -f "$secrets" ]; then set -a; . "$secrets" >&2 || exit 1; set +a; fi; '
              'exec "$notify" --direct --source "$source_id" -- "$text"')
    try:
        proc = subprocess.run(["bash", "-c", script, "alarm_watch", str(secrets), str(notify), SOURCE_ID, text],
                              capture_output=True, text=True, timeout=60, check=False)
    except subprocess.TimeoutExpired:
        return False, "iwe-notify не ответил за 60 с"
    outcomes = [line for line in proc.stdout.splitlines() if line.startswith("iwe-notify: outcome=")]
    if outcomes and outcomes[-1] in ACCEPTED:
        return True, outcomes[-1]
    errors = proc.stderr.strip().splitlines()
    return False, f"код {proc.returncode}, {(outcomes or errors or ['без вывода'])[-1]}"


def check(root, log, now=None, notify=SCRIPTS / "iwe-notify", secrets=None):
    """One pass of the watcher for the workspace `root`."""
    now = now or dt.datetime.now().astimezone()
    runtime = Path(root) / ".iwe-runtime"
    runtime.mkdir(parents=True, exist_ok=True)
    try:
        heartbeat = dt.datetime.fromtimestamp((runtime / "convergence-alarm.json").stat().st_mtime).astimezone()
    except FileNotFoundError:
        log("сторож отставания копий не оставил файла состояния")
        heartbeat = None
    state_path = runtime / "alarm-watch.json"
    try:
        seen, text = step(json.loads(state_path.read_text(encoding="utf-8")), heartbeat, now)
    except FileNotFoundError:
        seen, text = step({}, heartbeat, now)
    except (ValueError, TypeError, AttributeError) as error:  # a cut or foreign file restarts it, said aloud
        log(f"состояние проверки сторожа не читается ({error.__class__.__name__}), начинаю заново")
        seen, text = step({}, heartbeat, now)
    if text:
        secrets = secrets or os.environ.get("TG_SECRETS_FILE") or Path.home() / ".secrets" / "tg-bots"
        accepted, what = send(notify, secrets, text)
        if accepted:
            seen["last_sent"] = now.isoformat()
            log(f"сообщение о неработающем стороже принято: {what}")
        else:
            log(f"сообщение о неработающем стороже не отправлено ({what}), повтор на следующем проходе")
    tmp = state_path.with_suffix(".tmp")
    tmp.write_text(json.dumps(seen), encoding="utf-8")
    tmp.replace(state_path)
