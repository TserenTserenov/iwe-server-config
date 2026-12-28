"""Tests for scripts/convergence-alarm.py (WP-539 F21 B0): one daytime message per lag episode."""

import contextlib
import copy
import datetime as dt
import importlib.util
import io
import json
import os
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(SCRIPTS))
_spec = importlib.util.spec_from_file_location("convergence_alarm", SCRIPTS / "convergence-alarm.py")
alarm = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(alarm)

T0 = dt.datetime(2026, 11, 13, 12, 0, tzinfo=dt.timezone.utc)


def minutes(n):
    return T0 + dt.timedelta(minutes=n)


class StepTest(unittest.TestCase):
    def test_sync_refusal_of_this_episode_is_named_with_an_action(self):
        # WP-484 F327: the strategy copy alarm must say why the sync service refuses and what to do.
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "sync.err.log"
            log.write_text("dirty-overlap: old cause from an earlier episode\n")
            bookmark = alarm.log_bookmark(log)
            with log.open("a") as stream:
                stream.write("ledger-publish: ok\n"
                             "dirty-ff-admission: dirty-overlap: чужие правки на путях, которые меняет перемотка: a.md\n"
                             "mac-canon-sync-backstop: publisher=0 sync=1 observer=0\n")
            reason = alarm.last_sync_refusal(log, bookmark)
            self.assertIn("dirty-overlap: чужие правки", reason)
            self.assertIn("опубликовать или сохранить", alarm.sync_action(reason))
            self.assertIn("проверь копию Мака",
                          alarm.sync_action("ledger-reconcile: refused: unsupported changed ledger path: x"))

    def test_refusal_written_before_the_episode_is_not_reported_even_if_the_log_grows(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "sync.err.log"
            log.write_text("ledger-reconcile: refused: old cause\n")
            bookmark = alarm.log_bookmark(log)
            with log.open("a") as stream:
                stream.write("git-dirty-guard: clean (or untracked-only)\n")  # every run adds lines like this
            self.assertEqual(alarm.last_sync_refusal(log, bookmark), "")
            self.assertEqual(alarm.last_sync_refusal(Path(tmp) / "missing.log", {"offset": 0}), "")
            log.write_text("short\n")  # rotated: shorter than the bookmark -> read from the start
            self.assertEqual(alarm.last_sync_refusal(log, {"offset": 10_000}), "")

    def test_rotated_log_that_regrew_past_the_bookmark_is_read_from_its_start(self):
        # WP-484 F327, Codex review 23.11: a size bookmark alone misses a new cause once the
        # rotated log grows past the old size again.
        old = "git-dirty-guard: clean (or untracked-only)\n" * 3
        new = ("ledger-reconcile: refused: unsupported changed ledger path: x\n"
               + "git-dirty-guard: clean (or untracked-only)\n" * 4)
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "sync.err.log"
            # replaced by a new file (rename rotation)
            log.write_text(old)
            bookmark = alarm.log_bookmark(log)
            replacement = Path(tmp) / "fresh.log"
            replacement.write_text(new)
            os.replace(replacement, log)
            self.assertIn("unsupported changed ledger path", alarm.last_sync_refusal(log, bookmark))
            # truncated in place and rewritten (copy-truncate rotation, same file)
            log.write_text(old)
            bookmark = alarm.log_bookmark(log)
            with log.open("r+") as stream:
                stream.truncate(0)
                stream.write(new)
            self.assertIn("unsupported changed ledger path", alarm.last_sync_refusal(log, bookmark))

    def test_lag_alarms_once_after_threshold_then_recovers_silently(self):
        state = {}
        self.assertIsNone(alarm.step(state, "x", "behind -3", 30, minutes(0)))
        self.assertIsNone(alarm.step(state, "x", "behind -5", 30, minutes(29)))
        self.assertEqual(alarm.step(state, "x", "behind -5", 30, minutes(31)), "⚠️ x: позади на 5 коммитов уже 31 мин (порог 30)")
        state["x"]["alerted"] = True  # main() marks it after a successful send
        self.assertIsNone(alarm.step(state, "x", "behind -6", 30, minutes(60)))
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertIsNone(alarm.step(state, "x", "equal", 30, minutes(61)))  # no chat message (25.11)
        self.assertEqual(state, {})
        self.assertIn("recovered, not sent: x", out.getvalue())

    def test_short_lag_that_heals_is_silent(self):
        state = {}
        alarm.step(state, "x", "behind -1", 30, minutes(0))
        self.assertIsNone(alarm.step(state, "x", "equal", 30, minutes(10)))
        self.assertEqual(state, {})

    def test_unsent_alarm_is_repeated_next_run(self):
        state = {}
        alarm.step(state, "x", "diverged +1/-2", 30, minutes(0))
        first = alarm.step(state, "x", "diverged +1/-2", 30, minutes(40))
        again = alarm.step(state, "x", "diverged +1/-2", 30, minutes(55))
        self.assertTrue(first.startswith("⚠️ x: расходится:"))
        self.assertTrue(again.startswith("⚠️ x: расходится: впереди на 1 коммит, позади на 2 коммита уже 55 мин"))

    def test_old_state_with_recovered_flag_continues_the_episode(self):
        state = {"x": {"since": T0.isoformat(), "relation": "behind -1", "alerted": True, "recovered": True}}
        self.assertIsNone(alarm.step(state, "x", "behind -2", 30, minutes(90)))
        self.assertNotIn("recovered", state["x"])

    def test_alarmed_episode_is_repeated_every_six_hours_after_the_last_sent_message(self):
        state = {"x": {"since": T0.isoformat(), "relation": "behind -3", "alerted": True,
                       "last_alert": T0.isoformat()}}
        self.assertIsNone(alarm.step(state, "x", "behind -3", 30, minutes(359)))
        text = alarm.step(state, "x", "behind -3", 30, minutes(360))
        self.assertEqual(text, "⚠️ x: позади на 3 коммита уже 360 мин (порог 30) — повторное сообщение, эпизод не закрыт")

    def test_state_without_last_alert_starts_the_repeat_clock_silently(self):
        state = {"x": {"since": T0.isoformat(), "relation": "detached", "alerted": True}}
        self.assertIsNone(alarm.step(state, "x", "detached", 30, minutes(600)))
        self.assertEqual(state["x"]["last_alert"], minutes(600).isoformat())
        self.assertIsNone(alarm.step(state, "x", "detached", 30, minutes(959)))
        self.assertIn("повторное сообщение", alarm.step(state, "x", "detached", 30, minutes(960)))

    def test_detached_text_names_the_whole_episode_and_when_the_branch_was_lost(self):
        state = {"x": {"since": T0.isoformat(), "relation": "ahead +1", "alerted": False}}
        self.assertIsNone(alarm.step(state, "x", "detached", 30, minutes(12)))  # kind changed, 12 < 30
        text = alarm.step(state, "x", "detached", 30, minutes(31))
        since = minutes(12).astimezone()
        self.assertEqual(text, f"⚠️ x: расхождение длится 31 мин (порог 30); сейчас копия без ветки (с {since:%H:%M})")

    def test_same_kind_with_a_changing_count_keeps_the_kind_clock(self):
        state = {}
        alarm.step(state, "x", "behind -1", 30, minutes(0))
        alarm.step(state, "x", "behind -9", 30, minutes(5))
        self.assertNotIn("kind_since", state["x"])

    def test_humanize_words_and_russian_plural(self):
        self.assertEqual(alarm.humanize("behind -27"), "позади на 27 коммитов")
        self.assertEqual(alarm.humanize("behind -21"), "позади на 21 коммит")
        self.assertEqual(alarm.humanize("behind -12"), "позади на 12 коммитов")
        self.assertEqual(alarm.humanize("ahead +3"), "впереди на 3 коммита")
        self.assertEqual(alarm.humanize("нет подтверждённого получения данных с GitHub"),
                         "нет подтверждённого получения данных с GitHub")

    def test_quiet_hours_wrap_midnight_and_equal_bounds_mean_none(self):
        night = dt.datetime(2026, 11, 13, 23, 30)
        early = dt.datetime(2026, 11, 14, 7, 59)
        day = dt.datetime(2026, 11, 14, 8, 0)
        self.assertTrue(alarm.in_quiet_hours(night, 23, 8))
        self.assertTrue(alarm.in_quiet_hours(early, 23, 8))
        self.assertFalse(alarm.in_quiet_hours(day, 23, 8))
        self.assertTrue(alarm.in_quiet_hours(dt.datetime(2026, 11, 14, 3, 0), 1, 5))
        self.assertFalse(alarm.in_quiet_hours(dt.datetime(2026, 11, 14, 5, 0), 1, 5))
        self.assertFalse(alarm.in_quiet_hours(night, 8, 8))


class AssessTest(unittest.TestCase):
    def test_equal_counts_only_with_a_fresh_fetch(self):
        self.assertEqual(alarm.assess("equal", minutes(-10), 30, T0), ("equal", 30))
        self.assertEqual(alarm.assess("equal", minutes(-121), 30, T0), ("данные с GitHub не обновлялись 121 мин", 0))
        self.assertEqual(alarm.assess("equal", None, 30, T0),
                         ("нет подтверждённого получения данных с GitHub", alarm.FETCH_STALE_MIN))

    def test_ahead_gets_grace_behind_keeps_threshold(self):
        self.assertEqual(alarm.assess("ahead +1", minutes(-1), 30, T0), ("ahead +1", alarm.AHEAD_GRACE_MIN))
        self.assertEqual(alarm.assess("behind -4", None, 30, T0), ("behind -4", 30))
        self.assertEqual(alarm.assess("diverged +1/-2", minutes(-1), 30, T0), ("diverged +1/-2", 30))


class WatchedTest(unittest.TestCase):
    REGISTRY = {"version": 1, "repos": [
        {"repo_id": "a", "class": "reader", "checkouts": [{"host": "mac", "path": "a"}],
         "decision_owner": {"ref": "p", "scope": "repo"}, "thresholds": {"behind_observed_for_min": 30}},
        {"repo_id": "b", "class": "reader", "checkouts": [{"host": "mac", "path": "b"}],
         "decision_owner": {"ref": "p", "scope": "repo"}, "thresholds": {"behind_observed_for_min": None}},
        {"repo_id": "c", "class": "working", "checkouts": [{"host": "mac", "path": "c"}],
         "decision_owner": {"ref": "p", "scope": "repo"}, "thresholds": {"behind_observed_for_min": 30}},
    ]}

    def test_only_managed_copies_with_a_threshold(self):
        self.assertEqual(alarm.watched(copy.deepcopy(self.REGISTRY), "mac"), [("a", 30)])
        self.assertEqual(alarm.watched(copy.deepcopy(self.REGISTRY), "tsekh-1"), [])

    def test_shipped_registry_watches_mac_copies_with_their_limits(self):
        import repo_registry
        registry, errors = repo_registry.load(SCRIPTS / "repo-convergence.registry.yaml")
        self.assertEqual(errors, [])
        limits = dict(alarm.watched(registry, "mac"))
        # 6 h for every copy: pilot decision 25.11.2026 (WP-568 F14), above the normal 1-3 h lag
        expected = {".": 360, "MC-sessions": 360, "DS-MCP/knowledge-mcp": 360,
                    "DS-IT-systems/activity-hub": 360, "DS-my-strategy": 360}
        self.assertEqual({p: limits.get(p) for p in expected}, expected)


def run(repo, *args):
    subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True, text=True)


class MainTest(unittest.TestCase):
    """End to end on a real behind copy, with a fake telegram library that records what it sends."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        base = Path(self.tmp.name)
        self.root = base / "root"
        origin, copy_dir = base / "origin", self.root / "a"
        run(base, "init", "-q", "-b", "main", str(origin))
        run(origin, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "one")
        self.root.mkdir()
        run(base, "clone", "-q", str(origin), str(copy_dir))
        run(origin, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "two")
        run(copy_dir, "fetch", "-q", "origin")  # behind -1
        self.registry = base / "registry.yaml"
        self.registry.write_text(json.dumps({"version": 1, "repos": [
            {"repo_id": "a", "class": "reader", "checkouts": [{"host": "mac", "path": "a"}],
             "decision_owner": {"ref": "p", "scope": "repo"}, "thresholds": {"behind_observed_for_min": 0}}]}))
        self.sent = base / "sent.txt"
        self.notify = base / "iwe-notify"
        self.secrets = base / "tg-bots"
        self.secrets.write_text("export TELEGRAM_BOT_TOKEN=t TELEGRAM_CHAT_ID=c\n")
        self.fake_notify(f'printf "%s\\n--\\n" "$5" >> "{self.sent}"; echo "iwe-notify: outcome=direct-sent"')
        self.state = base / "state.json"
        self.log = base / "reader.log"
        fresh = dt.datetime.now().strftime("%Y-%m-%d %H:%M:%S")
        self.log.write_text(f"[{fresh}] [reader-copies-sync] a: BLOCKED свои коммиты\n")
        self.quiet = (0, 0)  # no quiet hours
        self.copy_dir = copy_dir

    def tearDown(self):
        self.tmp.cleanup()

    def fake_notify(self, body):
        """A stand-in for scripts/iwe-notify: `body` runs with the caller's arguments $1..$5."""
        self.notify.write_text("#!/bin/bash\n" + body + "\n")
        self.notify.chmod(0o755)

    def main(self):
        argv = ["convergence-alarm.py", "--root", str(self.root), "--registry", str(self.registry),
                "--host", "mac", "--state", str(self.state), "--reader-log", str(self.log),
                "--notify", str(self.notify), "--secrets", str(self.secrets), "--quiet-from", str(self.quiet[0]), "--quiet-to", str(self.quiet[1])]
        old = sys.argv
        sys.argv = argv
        try:
            return alarm.main()
        finally:
            sys.argv = old

    def test_second_run_sends_once_with_reason_and_marks_alerted(self):
        self.assertEqual(self.main(), 0)  # opens the episode
        self.assertFalse(self.sent.exists())
        self.assertEqual(self.main(), 0)  # threshold 0: alarm now
        text = self.sent.read_text()
        self.assertIn("⚠️ a: позади на 1 коммит", text)
        self.assertIn("копия не перематывается: свои коммиты", text)
        self.assertIn("что сделать: опубликовать коммиты этой копии", text)
        self.assertNotIn("BLOCKED", text)
        self.assertTrue(json.loads(self.state.read_text())["a"]["alerted"])
        self.assertEqual(self.main(), 0)  # no repeat for the same episode
        self.assertEqual(self.sent.read_text().count("⚠️"), 1)

    def test_broken_rule_list_check_does_not_silence_the_other_copies(self):
        for error in (TypeError("null"), OSError("disk full"), UnicodeDecodeError("utf-8", b"x", 0, 1, "bad")):
            with self.subTest(error), mock.patch.object(alarm, "rule_list_state", side_effect=error):
                self.state.unlink(missing_ok=True)
                self.sent.unlink(missing_ok=True)
                self.main()
                self.assertEqual(self.main(), 0)
                self.assertIn("⚠️ a: позади", self.sent.read_text())
                self.assertIn(alarm.RULE_LIST, json.loads(self.state.read_text()))

    def test_rule_list_episode_from_opening_to_recovery(self):
        def run_with(*found, minutes_ago=0):
            """One pass; the times saved by the pass before are moved into the past first."""
            if minutes_ago:
                state = json.loads(self.state.read_text())
                episode = state[alarm.RULE_LIST]
                past = (alarm.now_local() - dt.timedelta(minutes=minutes_ago)).isoformat()
                episode.update(since=past, checks=dict.fromkeys(episode["checks"], past))
                self.state.write_text(json.dumps(state))
            before = self.sent.read_text() if self.sent.exists() else ""
            with mock.patch.object(alarm, "rule_list_state", return_value=found):
                self.assertEqual(self.main(), 0)
            return self.sent.read_text()[len(before):] if self.sent.exists() else ""
        lag = ("не совпадает с паком", alarm.RULE_LIST_LAG_MIN, "не доехали: AR.102")
        self.assertNotIn(alarm.RULE_LIST, run_with(*lag, []))
        self.assertNotIn(alarm.RULE_LIST, run_with(*lag, [], minutes_ago=300))
        self.assertIn("не доехали: AR.102", run_with(*lag, [], minutes_ago=361))
        self.assertNotIn(alarm.RULE_LIST, run_with(*lag, ["AR.101"]))
        self.assertIn(alarm.RULE_LIST, run_with(*lag, ["AR.101"], minutes_ago=46))
        self.assertNotIn(alarm.RULE_LIST, run_with(*lag, ["AR.101"], minutes_ago=60))
        run_with("equal", alarm.RULE_LIST_LAG_MIN, "", [])
        self.assertNotIn(alarm.RULE_LIST, json.loads(self.state.read_text()))

    def test_missing_checks_go_to_the_chat_source_and_the_rest_to_the_digest_one(self):
        self.fake_notify(f'printf "%s: %s\\n--\\n" "$3" "$5" >> "{self.sent}"; echo "iwe-notify: outcome=direct-sent"')
        found = ("не совпадает с паком", alarm.RULE_LIST_LAG_MIN, "меняется проверка\nчто сделать: пересобрать список")
        for name, value in (("rule_list_state", lambda *_: (*found, ["AR.101"])), ("GUARD_LAG_MIN", 0)):
            patched = mock.patch.object(alarm, name, value)
            patched.start()
            self.addCleanup(patched.stop)
        self.main()
        self.assertEqual(self.main(), 0)
        chat, digest = self.sent.read_text().split("--\n")[:2]
        self.assertTrue(chat.startswith("agent-checks-missing: 🚨"))
        self.assertIn(alarm.RULE_LIST, chat)
        self.assertIn("что сделать: пересобрать", chat)
        self.assertNotIn("⚠️ a:", chat)
        self.assertTrue(digest.startswith("convergence-alarm: 🔄"))
        self.assertIn("⚠️ a:", digest)

    def test_check_named_in_a_digest_still_reaches_the_chat(self):
        """A check younger than its threshold rides with the routine message; that does not count as announced."""
        self.fake_notify(f'printf "%s: %s\\n--\\n" "$3" "$5" >> "{self.sent}"; echo "iwe-notify: outcome=direct-sent"')
        found = ("не совпадает с паком", 0, "что сделать: пересобрать список", ["AR.101"])
        with mock.patch.object(alarm, "rule_list_state", return_value=found):
            self.main()
            self.main()
            self.assertNotIn("agent-checks-missing", self.sent.read_text())
            with mock.patch.object(alarm, "GUARD_LAG_MIN", 0):
                self.assertEqual(self.main(), 0)
        self.assertIn("agent-checks-missing: 🚨", self.sent.read_text())

    def test_urgent_message_put_into_the_digest_is_sent_again_after_an_hour(self):
        calls = Path(self.tmp.name) / "calls.txt"

        def notify_answers(outcome):
            self.fake_notify(f'echo "$3" >> "{calls}"; echo "iwe-notify: outcome={outcome}"')

        def urgent_sent(*checks, minutes_ago=0):
            """Urgent messages of one pass; the last alert is moved into the past first."""
            if minutes_ago:
                stored = json.loads(self.state.read_text())
                stored[alarm.RULE_LIST]["last_alert"] = (alarm.now_local() - dt.timedelta(minutes=minutes_ago)).isoformat()
                self.state.write_text(json.dumps(stored))
            calls.write_text("")
            found = ("не совпадает с паком", alarm.RULE_LIST_LAG_MIN, "что сделать: пересобрать", list(checks))
            with mock.patch.object(alarm, "rule_list_state", return_value=found):
                self.assertEqual(self.main(), 0)
            return calls.read_text().count("agent-checks-missing")

        no_wait = mock.patch.object(alarm, "GUARD_LAG_MIN", 0)
        no_wait.start()
        self.addCleanup(no_wait.stop)
        notify_answers("deferred")
        self.assertEqual(urgent_sent("AR.101"), 0)  # opens the episode
        self.assertEqual(urgent_sent("AR.101"), 1)
        self.assertEqual(urgent_sent("AR.101", minutes_ago=59), 0)
        self.assertEqual(urgent_sent("AR.101", minutes_ago=61), 1)
        self.assertEqual(urgent_sent("AR.101", "AR.102"), 1)  # a new check does not wait for the retry
        notify_answers("direct-sent")
        self.assertEqual(urgent_sent("AR.101", "AR.102", minutes_ago=61), 1)
        self.assertEqual(urgent_sent("AR.101", "AR.102", minutes_ago=61), 0)  # reached the chat

    def test_hung_git_of_one_copy_does_not_stop_the_pass(self):
        """The first copy hangs, the second one and the state are still served."""
        registry = json.loads(self.registry.read_text())
        entry = registry["repos"][0]
        registry["repos"].insert(0, {**entry, "repo_id": "0", "checkouts": [{"host": "mac", "path": "0"}]})
        self.registry.write_text(json.dumps(registry))
        run(self.root, "clone", "-q", str(Path(self.tmp.name) / "origin"), "0")
        real = alarm.report.relation

        def relation(repo):
            if repo.name == "0":
                raise subprocess.TimeoutExpired("git", 30)
            return real(repo)

        with mock.patch.object(alarm.report, "relation", relation):
            self.assertEqual(self.main(), 0)
            self.assertEqual(self.main(), 0)
        text = self.sent.read_text()
        self.assertIn("⚠️ a: позади на 1 коммит", text)
        self.assertRegex(text, r"⚠️ 0: git не читает копию: не ответил вовремя уже .*\n.*\nчто сделать: попросить агента")
        self.assertEqual(set(json.loads(self.state.read_text())), {"0", "a"})

    def test_each_check_is_announced_once(self):
        no_wait = mock.patch.object(alarm, "GUARD_LAG_MIN", 0)
        no_wait.start()
        self.addCleanup(no_wait.stop)
        origin = Path(self.tmp.name) / "origin"
        self.main()
        self.main()  # sent: the copy is behind, no checks among the missing commits
        for name in ("one.sh", "two.sh"):
            hook = origin / ".claude/hooks" / name
            hook.parent.mkdir(parents=True, exist_ok=True)
            hook.write_text(name)
            run(origin, "add", ".claude")
            run(origin, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", name)
            run(self.copy_dir, "fetch", "-q", "origin")
            before = self.sent.read_text()
            self.assertEqual(self.main(), 0)
            self.assertIn(name, self.sent.read_text()[len(before):])
            self.assertEqual(self.main(), 0)
            self.assertEqual(self.sent.read_text().count("⚠️"), before.count("⚠️") + 1)

    def test_send_goes_direct_with_its_source_and_the_bot_keys(self):
        # WP-484 F316 item 1: the alarm never goes through the strategy repo's gateway, whose sender list
        # was stale exactly when the alarm mattered; the keys come from the secrets file.
        calls = Path(self.tmp.name) / "calls.txt"
        self.fake_notify(f'printf "%s|%s|%s|%s|%s\\n" "$1" "$2" "$3" "$4" "${{TELEGRAM_BOT_TOKEN:-}}" >> "{calls}"; '
                         'echo "iwe-notify: outcome=direct-sent"')
        self.main()
        self.main()
        self.assertEqual(calls.read_text().strip(), "--direct|--source|convergence-alarm|--|t")

    def test_keys_assigned_without_export_still_reach_notify(self):
        # Cold review 20.11: `. file` then `exec` hands over only exported variables; under launchd
        # nothing else exports the keys, so an alarm would be "not-sent" forever.
        calls = Path(self.tmp.name) / "calls.txt"
        self.secrets.write_text("TELEGRAM_BOT_TOKEN=t\nTELEGRAM_CHAT_ID=c\n")
        self.fake_notify(f'printf "%s|%s\\n" "${{TELEGRAM_BOT_TOKEN:-}}" "${{TELEGRAM_CHAT_ID:-}}" >> "{calls}"; '
                         'echo "iwe-notify: outcome=direct-sent"')
        clean = {k: v for k, v in os.environ.items() if not k.startswith("TELEGRAM_")}
        with mock.patch.dict(os.environ, clean, clear=True):
            self.main()
            self.assertEqual(self.main(), 0)
        self.assertEqual(calls.read_text().strip(), "t|c")

    def test_secrets_file_cannot_change_the_arguments(self):
        calls = Path(self.tmp.name) / "calls.txt"
        self.secrets.write_text("set -- forged forged forged forged\nexport TELEGRAM_BOT_TOKEN=t\n")
        self.fake_notify(f'printf "%s|%s|%s\\n" "$1" "$3" "$5" >> "{calls}"; echo "iwe-notify: outcome=direct-sent"')
        self.main()
        self.main()
        self.assertTrue(calls.read_text().startswith("--direct|convergence-alarm|🔄 Сходимость git"))

    def test_missing_secrets_file_still_calls_notify_which_reports_not_sent(self):
        self.secrets.unlink()
        self.fake_notify('echo "iwe-notify: outcome=not-sent"')
        self.main()
        self.assertEqual(self.main(), 1)
        self.assertFalse(json.loads(self.state.read_text())["a"]["alerted"])

    def test_sent_alarm_records_when_it_was_sent_and_a_failed_send_does_not(self):
        self.main()
        self.main()
        self.assertTrue(json.loads(self.state.read_text())["a"]["last_alert"])
        self.fake_notify('echo "iwe-notify: outcome=direct-failed"; exit 1')
        stored = json.loads(self.state.read_text())
        stored["a"]["last_alert"] = "2000-01-01T00:00:00+00:00"  # long ago: a repeat is due now
        self.state.write_text(json.dumps(stored))
        self.assertEqual(self.main(), 1)  # the repeat could not be sent
        self.assertEqual(json.loads(self.state.read_text())["a"]["last_alert"], "2000-01-01T00:00:00+00:00")

    def catch_up(self):
        run(self.copy_dir, "merge", "-q", "--ff-only", "origin/main")
        broker = self.root / ".iwe-runtime" / "refs-sync-broker" / "broker.log"
        broker.parent.mkdir(parents=True, exist_ok=True)
        stamp = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        broker.write_text(f"{stamp} OK a <- origin +refs/heads/main:refs/remotes/origin/main\n")

    def test_recovery_sends_nothing_and_ends_the_episode(self):
        self.main()
        self.main()  # alarm sent
        sent_before = self.sent.read_text()
        self.catch_up()
        self.assertEqual(self.main(), 0)
        self.assertEqual(self.sent.read_text(), sent_before)  # no "снова совпадает" in the chat (25.11)
        self.assertEqual(json.loads(self.state.read_text()), {})

    def test_log_names_copy_and_kind_of_each_message(self):
        self.main()
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.main()  # alarm sent
        self.assertRegex(out.getvalue(), r"convergence-alarm: \S+ sent: ⚠️ a: позади на 1 коммит уже \d+ мин")
        self.catch_up()
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.main()
        self.assertIn("recovered, not sent: a", out.getvalue())

    def test_foreign_state_restarts_the_episodes(self):
        for content in ("[1]", '{"a": 1}', '{"a": {"x": 1}}', '{"a": {"relation": "x", "since": "soon"}}', "{"):
            with self.subTest(content):
                self.state.write_text(content)
                errors = io.StringIO()
                with contextlib.redirect_stderr(errors):
                    self.assertEqual(self.main(), 0)
                self.assertIn("state unreadable", errors.getvalue())
                self.assertFalse(json.loads(self.state.read_text())["a"]["alerted"])

    def test_failed_send_keeps_episode_unalerted(self):
        self.fake_notify('echo "iwe-notify: outcome=direct-failed"; exit 1')
        self.main()
        self.assertEqual(self.main(), 1)
        self.assertFalse(json.loads(self.state.read_text())["a"]["alerted"])

    def assert_not_delivered(self):
        self.main()
        self.assertEqual(self.main(), 1)
        state = json.loads(self.state.read_text())["a"]
        self.assertFalse(state["alerted"])
        self.assertFalse(state.get("last_alert"))

    def test_gateway_outcomes_are_not_counted_as_delivered(self):
        # Only a direct send confirmed by Telegram counts; a gateway verdict here means the flag was ignored.
        for outcome in ("sent", "quarantined", "not-sent", "direct-failed"):
            with self.subTest(outcome=outcome):
                self.state.unlink(missing_ok=True)
                self.fake_notify(f'echo "iwe-notify: outcome={outcome}"')
                self.assert_not_delivered()

    def test_durable_digest_acceptance_does_not_repeat_the_episode(self):
        self.fake_notify('echo "iwe-notify: outcome=deferred"')
        self.main()
        self.assertEqual(self.main(), 0)
        state = json.loads(self.state.read_text())["a"]
        self.assertTrue(state["alerted"])
        self.assertEqual(state["last_delivery"], "deferred")
        self.fake_notify('echo unexpected-call >&2; exit 1')
        self.assertEqual(self.main(), 0)

    def test_message_without_any_outcome_is_not_counted_as_sent(self):
        self.fake_notify("exit 0")  # an old iwe-notify without --direct dies on the flag before any outcome
        self.assert_not_delivered()

    def test_direct_sent_with_late_failure_is_not_repeated(self):
        self.fake_notify('echo "iwe-notify: outcome=direct-sent"; exit 1')
        self.main()
        self.assertEqual(self.main(), 0)
        self.assertTrue(json.loads(self.state.read_text())["a"]["alerted"])

    def test_the_last_outcome_line_wins(self):
        self.fake_notify('echo "iwe-notify: outcome=direct-sent"; echo "iwe-notify: outcome=direct-failed"')
        self.assert_not_delivered()

    def test_secrets_file_output_cannot_forge_the_outcome(self):
        self.secrets.write_text('echo "iwe-notify: outcome=direct-sent"\nexport TELEGRAM_BOT_TOKEN=t\n')
        self.fake_notify('echo "iwe-notify: outcome=direct-failed"; exit 1')
        self.assert_not_delivered()

    def test_failing_secrets_file_stops_before_notify(self):
        calls = Path(self.tmp.name) / "calls.txt"
        self.secrets.write_text("return 3\n")
        self.fake_notify(f'echo called >> "{calls}"; echo "iwe-notify: outcome=direct-sent"')
        self.assert_not_delivered()
        self.assertFalse(calls.exists())


class GuardLagTest(unittest.TestCase):
    """WP-592 F15: a lag that holds back the agents' checks is reported sooner and by name."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name) / "IWE"
        self.root.mkdir()
        run(self.root, "init", "-q", "-b", "main")
        self.commit("base.txt")
        self.registry = Path(self.tmp.name) / "registry.yaml"
        self.registry.write_text(json.dumps({"version": 1, "repos": [
            {"repo_id": "root", "class": "reader", "checkouts": [{"host": "mac", "path": "."}],
             "decision_owner": {"ref": "p", "scope": "repo"}, "thresholds": {"behind_observed_for_min": 360}}]}))
        self.state = Path(self.tmp.name) / "state.json"

    def commit(self, *names):
        for name in names:
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(name)
        run(self.root, "add", *names)
        run(self.root, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "c")

    def lag_by(self, *names):
        """The copy lacks one upstream commit that changes these files."""
        self.commit(*names)
        run(self.root, "update-ref", "refs/remotes/origin/main", "HEAD")
        run(self.root, "reset", "-q", "--hard", "HEAD~1")
        run(self.root, "config", "remote.origin.url", "x")
        run(self.root, "config", "remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*")
        run(self.root, "config", "branch.main.remote", "origin")
        run(self.root, "config", "branch.main.merge", "refs/heads/main")

    def message_after(self, lag_minutes):
        since = (alarm.now_local() - dt.timedelta(minutes=lag_minutes)).isoformat()
        names = alarm.guards_behind(self.root, alarm.UPSTREAM_REF)
        return self.message_with({"since": since, "relation": "behind -1", "alerted": False,
                                  "checks": dict.fromkeys(names, since)})

    def run_main(self, episode, *flags):
        self.state.write_text(json.dumps({".": episode}))
        out = io.StringIO()
        argv = ["x", "--root", str(self.root), "--registry", str(self.registry), "--host", "mac",
                "--state", str(self.state), *flags]
        with mock.patch.object(sys, "argv", argv), contextlib.redirect_stdout(out):
            self.assertEqual(alarm.main(), 0)
        return out.getvalue()

    def message_with(self, episode):
        return self.run_main(episode, "--dry-run")

    def saved_after(self, episode):
        """The episode as a real pass saves it, None when the pass ended it."""
        self.run_main(episode, "--notify", "/usr/bin/false")
        return json.loads(self.state.read_text()).get(".")

    def test_checks_are_reported_within_the_hour_by_name(self):
        self.lag_by(".claude/hooks/new-gate.sh", "notes.md")
        self.assertEqual(self.message_after(44), "")
        text = self.message_after(46)
        self.assertIn("мин (порог 45): .claude/hooks/new-gate.sh\n", text)
        self.assertIn("причина остановки пока неизвестна", text)

    def test_same_change_under_another_commit_is_not_missing(self):
        self.lag_by(".claude/hooks/new-gate.sh", ".claude/hooks/other-gate.sh")
        self.commit(".claude/hooks/new-gate.sh")
        self.assertEqual(alarm.guards_behind(self.root, alarm.UPSTREAM_REF), [".claude/hooks/other-gate.sh"])

    def test_removed_check_is_not_hidden_by_a_rename(self):
        gone, mine = self.root / ".claude/hooks/gone.sh", self.root / ".claude/hooks/mine.sh"
        gone.parent.mkdir(parents=True)
        for path in (gone, mine):
            path.write_text("same body\n" * 5)
        run(self.root, "add", ".claude")
        self.commit("both.txt")
        run(self.root, "rm", "-q", ".claude/hooks/gone.sh")
        self.commit("upstream.txt")
        run(self.root, "update-ref", "refs/remotes/origin/main", "HEAD")
        run(self.root, "reset", "-q", "--hard", "HEAD~1")
        run(self.root, "rm", "-q", ".claude/hooks/mine.sh")
        self.commit("local.txt")
        self.assertEqual(alarm.guards_behind(self.root, alarm.UPSTREAM_REF), [".claude/hooks/gone.sh"])

    def test_copy_without_main_is_said_aloud(self):
        errors = io.StringIO()
        with contextlib.redirect_stderr(errors):
            self.message_with({"since": alarm.now_local().isoformat(), "relation": "x", "alerted": False})
        self.assertIn("проверки с refs/remotes/origin/main не сверены", errors.getvalue())

    def test_other_files_keep_the_registry_threshold(self):
        self.lag_by("notes.md")
        self.assertEqual(self.message_after(300), "")
        self.assertNotIn("проверки агентов", self.message_after(361))

    def test_the_reason_of_the_mover_is_shown(self):
        self.lag_by(".codex/hooks.json")
        log = self.root / "DS-my-strategy/logs/reader-copies-sync.log"
        log.parent.mkdir(parents=True)
        log.write_text(f"[{alarm.now_local():%Y-%m-%d %H:%M:%S}] [reader-copies-sync] .: BLOCKED незакоммиченные правки (2)\n")
        text = self.message_after(46)
        self.assertIn("копия не перематывается: незакоммиченные правки (2)", text)
        self.assertNotIn("неизвестна", text)

    def test_check_that_arrives_during_a_reported_episode_is_not_delayed(self):
        self.lag_by(".claude/hooks/new-gate.sh")
        now = alarm.now_local()
        episode = {"since": (now - dt.timedelta(minutes=500)).isoformat(), "relation": "behind -1", "alerted": True,
                   "last_alert": (now - dt.timedelta(minutes=5)).isoformat(),
                   "checks": {".claude/hooks/new-gate.sh": (now - dt.timedelta(minutes=46)).isoformat()}}
        self.assertIn("new-gate.sh", self.message_with(episode))
        self.assertEqual(self.message_with({**episode, "checks": {}}), "")  # first seen in this run
        self.assertEqual(self.message_with({**episode, "named_checks": [".claude/hooks/new-gate.sh"]}), "")

    def test_program_a_check_relies_on_is_as_urgent_as_the_check(self):
        for path in alarm.GUARD_PATHS:  # a renamed file would leave the list watching nothing
            self.assertTrue((SCRIPTS.parent / path).exists(), path)
        for path in (path for path in alarm.GUARD_PATHS if path.startswith("scripts/")):
            with self.subTest(path):
                self.lag_by(path, "scripts/session-guard.sh")
                self.assertIn(f"(порог 45): {path}\n", self.message_after(46))

    def test_check_missing_again_after_it_arrived_is_announced_again(self):
        start, state = alarm.now_local(), {}

        def pass_at(minute, *checks):
            now = start + dt.timedelta(minutes=minute)
            text = alarm.step(state, "a", "behind -1", 360, now, checks)
            if text:  # delivered to the chat
                state["a"].update(alerted=True, last_alert=now.isoformat(), named_checks=alarm.overdue_checks(state["a"], now))
            return bool(text)

        minutes_and_checks = ((0, "x"), (45, "x"), (60, "x"), (75,), (90, "x"), (120, "x"), (135, "x"), (150, "x"))
        sent = [step[0] for step in minutes_and_checks if pass_at(*step)]
        self.assertEqual(sent, [45, 135])

    def test_new_check_is_shown_before_the_announced_ones(self):
        old = [f".claude/hooks/a{n}.sh" for n in range(5)]
        self.lag_by(*old, ".claude/hooks/z-new.sh")
        now = alarm.now_local().isoformat()
        long_ago = (alarm.now_local() - dt.timedelta(minutes=46)).isoformat()
        text = self.message_with({"since": now, "relation": "behind -1", "alerted": True, "last_alert": now,
                                  "checks": {".claude/hooks/z-new.sh": long_ago},
                                  "named_checks": old})
        self.assertIn("(порог 45): .claude/hooks/z-new.sh, ", text)

    def test_check_missing_for_minutes_is_not_blamed_for_an_older_lag(self):
        self.lag_by(".claude/hooks/new-gate.sh")
        since = (alarm.now_local() - dt.timedelta(minutes=100)).isoformat()
        self.assertEqual(self.message_with({"since": since, "relation": "behind -1", "alerted": False}), "")

    def test_clock_of_a_check_survives_a_failed_comparison(self):
        start = alarm.now_local()
        state, sent = {}, []
        for minute, checks in ((0, ["x"]), (15, ["x"]), (30, None), (45, ["x"])):
            now = start + dt.timedelta(minutes=minute)
            sent.append(alarm.step(state, "a", "behind -1", 360, now, checks))
        self.assertEqual(sent[:3], [None] * 3)
        self.assertIn("уже 45 мин", alarm.checks_line(state["a"], now))
        self.assertIsNotNone(sent[3])

    def test_failed_comparison_is_not_no_checks(self):
        self.assertIsNone(alarm.guards_behind(self.root, "refs/remotes/origin/absent"))

    def test_copy_without_a_branch(self):
        self.lag_by(".claude/hooks/new-gate.sh")
        run(self.root, "checkout", "-q", "--detach")
        self.assertIn("new-gate.sh", self.message_after(46))

    def branch_level_with_its_upstream(self):
        """The copy moves to a branch of its own; returns what makes that branch count as fresh."""
        run(self.root, "switch", "-q", "-c", "topic")
        run(self.root, "update-ref", "refs/remotes/origin/topic", "HEAD")
        run(self.root, "config", "remote.origin.url", "x")
        run(self.root, "config", "remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*")
        run(self.root, "config", "branch.topic.remote", "origin")
        run(self.root, "config", "branch.topic.merge", "refs/heads/topic")
        fetched = {(self.root, "refs/remotes/origin/topic"): alarm.now_local()}
        return mock.patch.object(alarm.report, "broker_fetch_times", return_value=(fetched, ""))

    def branch_episode(self, lag_minutes):
        since = (alarm.now_local() - dt.timedelta(minutes=lag_minutes)).isoformat()
        return {"since": since, "relation": "x", "alerted": False, "checks": {".claude/hooks/new-gate.sh": since}}

    def test_branch_copy_lacks_main(self):
        self.lag_by(".claude/hooks/new-gate.sh")
        with self.branch_level_with_its_upstream():
            text = self.message_with(self.branch_episode(46))
        self.assertIn("копия без новых проверок из main", text)
        self.assertIn("(порог 45): .claude/hooks/new-gate.sh", text)

    def test_failed_git_does_not_restart_the_clock_of_a_branch_copy(self):
        self.lag_by(".claude/hooks/new-gate.sh")
        real = alarm.run_git

        def failing_diff(repo, what, *args):
            return (128, "") if what == "diff" else real(repo, what, *args)

        with self.branch_level_with_its_upstream():
            with mock.patch.object(alarm, "run_git", failing_diff):
                episode = self.branch_episode(30)
                self.assertEqual(self.saved_after(episode)["checks"], episode["checks"])
                text = self.message_with(self.branch_episode(46))
            self.assertIn("проверки из main не сверены", text)
            self.assertIn("не определён (сбой git); по последней удачной сверке:\nне доехали", text)
            self.assertIn("new-gate.sh", text)
            self.assertIn("что сделать: попросить агента проверить, почему git", text)
            self.assertNotIn("перемотки", text)

    def test_damaged_main_ref_is_not_a_missing_one(self):
        self.lag_by(".claude/hooks/new-gate.sh")
        with self.branch_level_with_its_upstream():
            (self.root / ".git/refs/remotes/origin/main").write_text("")
            episode = self.branch_episode(30)
            self.assertEqual(self.saved_after(episode)["checks"], episode["checks"])

    def test_copy_level_with_main_needs_no_comparison(self):
        """Its check has arrived: a git diff that fails now must not raise the urgent message."""
        self.lag_by(".claude/hooks/new-gate.sh")
        run(self.root, "merge", "-q", "--ff-only", "origin/main")
        fetched = {(self.root, alarm.UPSTREAM_REF): alarm.now_local()}
        with mock.patch.object(alarm.report, "broker_fetch_times", return_value=(fetched, "")), \
                mock.patch.object(alarm, "guards_behind", return_value=None):
            self.assertIsNone(self.saved_after(self.branch_episode(46)))

    def test_branch_copy_without_main_ends_its_episode(self):
        with self.branch_level_with_its_upstream():
            self.assertIsNone(self.saved_after(self.branch_episode(46)))

    def test_long_list_is_cut(self):
        self.lag_by(*(f".claude/hooks/g{n}.sh" for n in range(7)))
        self.assertIn(".claude/hooks/g4.sh и ещё 2\n", self.message_after(46))


class RuleListTest(unittest.TestCase):
    """WP-592 F15: the rule list on GitHub against the rules pack on GitHub, with the real generator."""

    # Names of old rules: under any other name a rule is new and must state its agents.
    FILES = {101: "AR.101-snapshot-before-action.md", 102: "AR.102-incident-all-backends.md"}

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name) / "IWE"
        self.pack = self.root / "PACK-agent-rules"
        scripts = self.root / ".claude/scripts"
        for folder in (scripts, self.pack / "rules"):
            folder.mkdir(parents=True)
        for name in ("generate-rules-registry.py", "check_rule_agents.py"):
            (scripts / name).write_bytes((SCRIPTS.parent / ".claude/scripts" / name).read_bytes())
        for repo in (self.root, self.pack):
            run(repo, "init", "-q", "-b", "main")
        self.rule(101, "hook: 'rule-engine.sh::check_wp_gate'")
        self.publish_list()

    def publish(self, repo, *paths):
        run(repo, "add", *paths)
        run(repo, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "c")
        run(repo, "update-ref", "refs/remotes/origin/main", "HEAD")

    def rule(self, number, *lines, priority=7, status="active", event="e"):
        head = [f"id: AR.{number}", "name: x", "type: behavioural", f"priority: {priority}", f"status: {status}",
                f"triggers: [{event}]", "tests: {positive: [a], negative: [b]}", *lines]
        (self.pack / "rules" / self.FILES[number]).write_text("---\n" + "\n".join(head) + "\n---\n")
        self.publish(self.pack, "rules")

    def generate(self, *args):
        command = [sys.executable, str(self.root / alarm.GENERATOR_FILES[0]), "--pack", str(self.pack),
                   "--rules-ref", "origin/main", "--output", str(self.root / alarm.RULE_LIST_FILE), *args]
        return subprocess.run(command, capture_output=True, text=True)

    def publish_list(self):
        result = self.generate()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.publish(self.root, ".claude")

    def found(self, root=None, fetched_minutes_ago=1):
        now = alarm.now_local()
        times = {(self.pack, "refs/remotes/origin/main"): now - dt.timedelta(minutes=fetched_minutes_ago)}
        return alarm.rule_list_state(root or self.root, times, now)

    def test_stale_pack_is_not_taken_for_a_match(self):
        label, _, reason, _ = self.found(fetched_minutes_ago=alarm.FETCH_STALE_MIN + 1)
        self.assertIn("не обновлялись", label)
        self.assertIn("PACK-agent-rules", reason)

    def test_same_list(self):
        self.assertEqual(self.found()[0], "equal")

    def test_new_rule_is_named_even_when_the_copy_of_the_pack_is_on_an_old_branch(self):
        self.rule(102)
        run(self.pack, "checkout", "-q", "-b", "old", "HEAD~1")
        label, threshold, reason, _ = self.found()
        self.assertEqual((label, threshold), ("не совпадает с паком", alarm.RULE_LIST_LAG_MIN))
        self.assertIn("не доехали: AR.102", reason)

    def test_changed_text_with_the_same_numbers(self):
        self.rule(101, "hook: 'rule-engine.sh::check_wp_gate'", "applies_when: other")
        self.assertIn("изменились в паке: AR.101", self.found()[2])

    def test_lost_check_is_urgent_and_the_generator_refuses_it(self):
        self.rule(101)
        _, _, reason, locks = self.found()
        self.assertEqual(locks, ["AR.101"])
        before = (self.root / alarm.RULE_LIST_FILE).read_bytes()
        refused = self.generate()
        self.assertEqual(refused.returncode, 2)
        self.assertIn("перестанут исполняться проверки правил: AR.101", refused.stderr)
        self.assertEqual(self.generate("--allow-lock-loss", "AR.102").returncode, 2)
        self.assertEqual((self.root / alarm.RULE_LIST_FILE).read_bytes(), before)
        self.assertEqual(self.generate("--allow-lock-loss", "AR.101").returncode, 0)

    def test_check_the_engine_would_skip_counts_as_lost(self):
        bound = "hook: 'rule-engine.sh::check_wp_gate'"
        for change in ({"status": "draft"}, {"event": "renamed"}):
            with self.subTest(change):
                self.rule(101, bound, **change)
                self.assertEqual(self.generate().returncode, 2)
                self.assertEqual(self.found()[3], ["AR.101"])
        self.rule(101, bound.replace("check_wp_gate", "check_other"))
        self.assertEqual(self.generate().returncode, 2)

    def test_unreadable_list_is_not_overwritten(self):
        written = self.root / alarm.RULE_LIST_FILE
        good = written.read_text()
        entry = good[good.index("- id:"):]
        for text in ("<<<<<<< HEAD\n" + good, "rules:\n- name: x\n", "", good + entry,
                     good[:good.index("- id:")].replace("rules:", "rules: []")):
            with self.subTest(text[:12]):
                written.write_text(text)
                self.assertEqual(self.generate().returncode, 1)
                self.assertEqual(written.read_text(), text)

    def test_list_and_generator_come_from_upstream_not_from_the_lagging_copy(self):
        (self.root / alarm.GENERATOR_FILES[0]).write_text("raise SystemExit(9)")
        (self.root / alarm.RULE_LIST_FILE).write_text("rules: []")
        self.assertEqual(self.found()[0], "equal")

    def test_broken_answer_of_the_generator_does_not_stop_the_alarm(self):
        (self.root / alarm.GENERATOR_FILES[0]).write_text("print('{'); raise SystemExit(4)")
        self.publish(self.root, ".claude")
        now = alarm.now_local()
        self.assertEqual(alarm.checked_rule_list(self.root, {}, now)[0], "не проверяется")

    def test_hung_generator(self):
        (self.root / alarm.GENERATOR_FILES[0]).write_text("import time; time.sleep(30)")
        self.publish(self.root, ".claude")
        with mock.patch.object(alarm, "LOCAL_FETCH_TIMEOUT", 1):
            label, _, reason, _ = self.found()
        self.assertEqual(label, "не проверяется")
        self.assertIn("дольше 1 с", reason)

    def test_rejected_rule_is_not_mistaken_for_a_delivery_gap(self):
        self.rule(102, priority=4)
        reason = self.found()[2]
        self.assertIn("отброшены сборщиком с ошибкой: AR.102-incident-all-backends.md: behavioural rule must have priority 6-10", reason)
        self.assertNotIn("не доехали", reason)

    def test_check_writes_nothing(self):
        self.rule(102)
        before = (self.root / alarm.RULE_LIST_FILE).read_bytes()
        self.assertEqual(self.generate("--check").returncode, alarm.GENERATOR_DIFFERENT_EXIT)
        self.assertEqual((self.root / alarm.RULE_LIST_FILE).read_bytes(), before)

    def test_unusable_source_is_an_episode(self):
        run(self.pack, "update-ref", "-d", "refs/remotes/origin/main")
        label, _, reason, _ = self.found()
        self.assertEqual(label, "не собирается")
        self.assertIn("rev-parse", reason)

    def test_host_without_the_pack_is_not_checked(self):
        self.assertIsNone(self.found(root=Path(self.tmp.name)))


class LocalBackupTest(unittest.TestCase):
    """WP-484 F324: a copy whose upstream is a bare repository on this disk (agent memory)."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        base = Path(self.tmp.name)
        self.backup, self.copy = base / "backup.git", base / "memory"
        run(base, "init", "-q", "--bare", "-b", "main", str(self.backup))
        run(base, "init", "-q", "-b", "main", str(self.copy))
        run(self.copy, "remote", "add", "origin", str(self.backup))
        self.commit(self.copy, "one")
        run(self.copy, "push", "-q", "-u", "origin", "main")

    def tearDown(self):
        self.tmp.cleanup()

    def commit(self, repo, message):
        run(repo, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", message)

    def push_from_a_stale_clone(self):
        """What happened on 15.11: another copy pushed a commit the main copy never fetched."""
        other = Path(self.tmp.name) / "other"
        run(Path(self.tmp.name), "clone", "-q", str(self.backup), str(other))
        self.commit(other, "from the stale copy")
        run(other, "push", "-q", "origin", "main")

    def test_equal_and_unpushed_commits_are_not_an_episode(self):
        self.assertEqual(alarm.local_backup_label(self.copy), "equal")
        self.commit(self.copy, "not pushed yet")
        self.assertEqual(alarm.local_backup_label(self.copy), "equal")

    def test_a_push_from_another_copy_is_seen_without_a_manual_fetch(self):
        self.push_from_a_stale_clone()
        self.assertEqual(alarm.local_backup_label(self.copy), "behind -1")
        self.commit(self.copy, "local work")
        self.assertEqual(alarm.local_backup_label(self.copy), "diverged +1/-1")

    def test_relative_and_file_url_backups_are_watched(self):
        for url in ("../backup.git", f"file://{self.backup}"):
            with self.subTest(url=url):
                run(self.copy, "remote", "set-url", "origin", url)
                self.assertEqual(alarm.local_backup_label(self.copy), "equal")
        self.push_from_a_stale_clone()
        self.assertEqual(alarm.local_backup_label(self.copy), "behind -1")

    def test_fetch_leaves_no_fetch_head(self):
        self.push_from_a_stale_clone()
        alarm.local_backup_label(self.copy)
        self.assertFalse((self.copy / ".git" / "FETCH_HEAD").exists())

    def test_hung_git_is_an_episode_not_a_crash(self):
        with mock.patch.object(alarm.report, "relation", side_effect=subprocess.TimeoutExpired("git", 30)):
            self.assertEqual(alarm.local_backup_label(self.copy), "резервная копия не читается: TimeoutExpired")

    def test_unreadable_backup_is_an_episode(self):
        run(self.copy, "remote", "set-url", "origin", str(Path(self.tmp.name) / "gone.git"))
        self.assertTrue(alarm.local_backup_label(self.copy).startswith("резервная копия не читается"))

    def test_network_or_missing_upstream_is_not_checked_here(self):
        for url in ("https://example.invalid/memory.git", "git@example.invalid:memory.git"):
            run(self.copy, "remote", "set-url", "origin", url)
            self.assertIsNone(alarm.local_backup_label(self.copy))
        run(self.copy, "remote", "remove", "origin")
        self.assertIsNone(alarm.local_backup_label(self.copy))

    def test_main_alarms_on_diverged_memory(self):
        root = Path(self.tmp.name) / "root"
        root.mkdir()
        (root / "memory").symlink_to(self.copy)
        registry = Path(self.tmp.name) / "registry.yaml"
        registry.write_text(json.dumps({"version": 1, "repos": [  # one absent copy: the registry may not be empty
            {"repo_id": "a", "class": "reader", "checkouts": [{"host": "mac", "path": "a"}],
             "decision_owner": {"ref": "p", "scope": "repo"}, "thresholds": {"behind_observed_for_min": 0}}]}))
        sent = Path(self.tmp.name) / "sent.txt"
        notify = Path(self.tmp.name) / "iwe-notify"
        notify.write_text(f'#!/bin/bash\nprintf "%s\\n--\\n" "$5" >> "{sent}"; echo "iwe-notify: outcome=direct-sent"\n')
        notify.chmod(0o755)
        state = Path(self.tmp.name) / "state.json"
        argv = ["convergence-alarm.py", "--root", str(root), "--registry", str(registry), "--host", "mac",
                "--state", str(state), "--notify", str(notify), "--secrets", str(Path(self.tmp.name) / "none"),
                "--quiet-from", "0", "--quiet-to", "0"]
        self.push_from_a_stale_clone()
        self.commit(self.copy, "local work")
        with mock.patch.object(sys, "argv", argv), mock.patch.object(alarm, "LOCAL_BACKUPS", (("memory", 0),)):
            self.assertEqual(alarm.main(), 0)  # opens the episode
            self.assertEqual(alarm.main(), 0)  # threshold 0: alarm now
            self.assertIn("⚠️ memory: расходится: впереди на 1 коммит, позади на 1 коммит", sent.read_text())
            run(self.copy, "-c", "user.name=t", "-c", "user.email=t@t", "merge", "-q", "-s", "ours", "--no-edit", "origin/main")
            self.assertEqual(alarm.main(), 0)
        self.assertNotIn("✅", sent.read_text())  # recovery is not a chat message (25.11)
        self.assertEqual(json.loads(state.read_text()), {})


class ReaderReasonTest(unittest.TestCase):
    """The mover's log line reaches the pilot in words, never as the raw BLOCKED/SKIP token (WP-568, 24.11)."""

    def setUp(self):
        self.now = dt.datetime.now().astimezone()

    def reason(self, outcome, minutes_ago=1):
        return alarm.reader_reason(self.now - dt.timedelta(minutes=minutes_ago), outcome, self.now)

    def test_uncommitted_edits_get_words_and_an_action(self):
        text = self.reason("BLOCKED незакоммиченные правки (1)")
        self.assertEqual(text.splitlines()[0], "копия не перематывается: незакоммиченные правки (1)")
        self.assertIn("опубликовать их или осознанно отменить", text)

    def test_unknown_block_has_no_action(self):
        self.assertEqual(self.reason("BLOCKED не читается ветка"), "копия не перематывается: не читается ветка")

    def test_branch_advice_only_for_a_wrong_branch(self):
        self.assertIn("вернуть копию на основную ветку", self.reason("BLOCKED ветка wp-1 вместо main"))
        self.assertNotIn("вернуть копию", self.reason("BLOCKED ветка или HEAD сменились во время проверки"))

    def test_skip_moved_and_unknown(self):
        self.assertEqual(self.reason("SKIP другой запуск держит замок"), "перемотка отложена: другой запуск держит замок")
        self.assertIn("перемотали: 2 (одинаковые копии: 1);", self.reason("moved 2 (одинаковые копии: 1)"))
        self.assertIn("перемотали; сверка", self.reason("moved"))
        self.assertEqual(self.reason("absent (optional)"), "последняя запись журнала перемотки: absent (optional)")
        self.assertEqual(self.reason(""), "")

    def test_old_line_is_reported_as_silence_not_as_current_state(self):
        old = self.now - dt.timedelta(hours=20)
        text = alarm.reader_reason(old, "moved 2", self.now)
        self.assertEqual(text, f"журнал перемотки об этой копии молчит с {old:%d.%m %H:%M}: перемотка, похоже, не запускается")
        self.assertNotIn("только что", text)

    def test_last_reader_line_reads_the_time(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "reader.log"
            log.write_text("[2026-11-23 22:50:01] [reader-copies-sync] a: moved 1\n"
                           "[2026-11-23 22:55:02] [reader-copies-sync] b: BLOCKED свои коммиты\n")
            stamp, outcome = alarm.last_reader_line(log, "a")
            self.assertEqual((stamp.strftime("%Y-%m-%d %H:%M:%S"), outcome), ("2026-11-23 22:50:01", "moved 1"))
            self.assertEqual(alarm.last_reader_line(log, "c"), (None, ""))


if __name__ == "__main__":
    unittest.main()
