"""Tests for scripts/alarm_watch.py (WP-592 F15): a dead lag alarm is reported, a woken Mac is not."""

import datetime as dt
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import alarm_watch  # noqa: E402

NOON = dt.datetime(2026, 12, 25, 12, 0).astimezone()


def minutes(n):
    return NOON + dt.timedelta(minutes=n)


def passes(times, heartbeat):
    """Messages of watcher passes at the given minutes, with a heartbeat that never moves."""
    seen, sent = {}, []
    for minute in times:
        seen, text = alarm_watch.step(seen, heartbeat, minutes(minute))
        if text:
            sent.append(minute)
            seen["last_sent"] = minutes(minute).isoformat()
    return sent


class StepTest(unittest.TestCase):

    def test_fresh_heartbeat_is_silent(self):
        self.assertEqual(passes(range(0, 60, 5), minutes(0)), [])

    def test_dead_alarm_is_reported_after_unbroken_observation(self):
        self.assertEqual(passes(range(0, 60, 5), minutes(-180)), [30])

    def test_sleep_restarts_the_observation(self):
        self.assertEqual(passes([0, 5, 300, 305], minutes(-180)), [])

    def test_repeat_after_six_hours(self):
        self.assertEqual(passes(range(0, 400, 5), minutes(-180)), [30, 390])

    def test_quiet_hours_postpone(self):
        night = 11 * 60  # 23:00
        self.assertEqual(passes(range(night, night + 120, 5), minutes(night - 180)), [])


class CheckTest(unittest.TestCase):

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        base = Path(tmp.name)
        (base / ".iwe-runtime").mkdir()
        self.root, self.sent, self.notify = base, base / "sent.txt", base / "iwe-notify"
        self.heartbeat = base / ".iwe-runtime" / "convergence-alarm.json"
        self.heartbeat.write_text("{}")
        old = minutes(-180).timestamp()
        os.utime(self.heartbeat, (old, old))
        self.log = []

    def check(self, minute, outcome="direct-sent"):
        self.notify.write_text(f'#!/bin/bash\necho "$3|$5" >> "{self.sent}"; echo "iwe-notify: outcome={outcome}"\n')
        self.notify.chmod(0o755)
        alarm_watch.check(self.root, self.log.append, minutes(minute), self.notify, self.root / "no-secrets")

    def watcher_state(self):
        return json.loads((self.root / ".iwe-runtime" / "alarm-watch.json").read_text())

    def test_message_goes_out_once(self):
        for minute in range(0, 60, 5):
            self.check(minute)
        self.assertEqual(self.sent.read_text().count("Сторож отставания копий не работает"), 1)
        self.assertIn("convergence-alarm|", self.sent.read_text())

    def test_failed_send_is_retried(self):
        for minute in range(0, 35, 5):
            self.check(minute, outcome="direct-failed")
        self.assertNotIn("last_sent", self.watcher_state())
        self.assertIn("direct-failed", self.log[-1])
        self.check(35)
        self.assertIn("last_sent", self.watcher_state())

    def test_foreign_state_restarts_the_observation(self):
        (self.root / ".iwe-runtime" / "alarm-watch.json").write_text("[1]")
        self.check(0)
        self.assertIn("не читается", self.log[0])
        self.assertIn("stale_since", self.watcher_state())

    def test_alarm_without_a_state_file_is_reported_after_the_observation(self):
        self.heartbeat.unlink()
        self.heartbeat.parent.rmdir()
        for minute in range(0, 30, 5):
            self.check(minute)
        self.assertFalse(self.sent.exists())
        self.assertIn("не оставил файла состояния", self.log[0])
        self.check(30)
        self.assertIn("нет следов ни одного прохода", self.sent.read_text())


if __name__ == "__main__":
    unittest.main()
