#!/usr/bin/env python3
"""Usage section of agent-parity-report.py on synthetic Codex and Kimi logs (WP-592 F6)."""

import datetime as dt
import importlib.util
import json
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("parity", ROOT / "scripts/agent-parity-report.py")
parity = importlib.util.module_from_spec(spec)
spec.loader.exec_module(parity)

RESET_A = 1797667488  # 19.12.2026 08:04 UTC
RESET_B = RESET_A - 2 * 86400
SINCE = dt.datetime(2026, 12, 1)


def token_event(ts, total_in, cached, out, pct, resets, reached=None):
    return {"timestamp": ts, "type": "event_msg", "payload": {
        "type": "token_count",
        "info": {"total_token_usage": {"input_tokens": total_in, "cached_input_tokens": cached, "output_tokens": out}},
        "rate_limits": {"primary": {"used_percent": pct, "window_minutes": 10080, "resets_at": resets},
                        "rate_limit_reached_type": reached}}}


def write_jsonl(path, events):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("".join(json.dumps(e) + "\n" for e in events), encoding="utf-8")


def meta_event(ts, thread_id, source, thread_source="user", forked_from=None):
    payload = {"id": thread_id, "source": source, "thread_source": thread_source}
    if forked_from:
        payload["forked_from_id"] = forked_from
    return {"timestamp": ts, "type": "session_meta", "payload": payload}


def usage_record(ts, thread_id, response_id, inp, cached, out):
    return {"timestamp": ts, "type": "event_msg", "payload": {
        "type": "token_usage_record", "thread_id": thread_id, "response_id": response_id,
        "usage": {"input_tokens": inp, "cached_input_tokens": cached, "output_tokens": out}}}


def codex_rollout(home, name, source, events, thread_source="user"):
    meta = meta_event("2026-12-12T08:00:00.000Z", name, source, thread_source)
    write_jsonl(home / ".codex/sessions/2026/12/12" / f"rollout-{name}.jsonl", [meta] + events)


class UsageSectionTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = Path(self.tmp.name)
        codex_rollout(self.home, "conv", "vscode", [
            token_event("2026-12-12T08:01:00.000Z", 100, 60, 10, 5.0, RESET_B),
            token_event("2026-12-12T08:02:00.000Z", 300, 200, 30, 0.0, RESET_A),
            token_event("2026-12-12T08:03:00.000Z", 700, 500, 70, 2.0, RESET_A + 1),
        ])
        codex_rollout(self.home, "guard", {"subagent": {"other": "guardian"}},
                      [token_event("2026-12-12T08:04:00.000Z", 50, 0, 5, 3.0, RESET_A, reached="primary")],
                      thread_source="guardian_review")
        codex_rollout(self.home, "peer", "exec", [token_event("2026-12-12T08:05:00.000Z", 20, 0, 2, 3.0, RESET_A)])
        kimi = self.home / ".kimi-code/sessions"
        ms = int(dt.datetime(2026, 12, 12, 9, tzinfo=dt.timezone.utc).timestamp() * 1000)
        turn = {"usage": {"inputOther": 40, "output": 8, "inputCacheRead": 10, "inputCacheCreation": 0},
                "usageScope": "turn", "time": ms}
        write_jsonl(kimi / "wd_kimi-text-only-workdir_ab12/session_1/agents/main/wire.jsonl", [turn, turn])
        write_jsonl(kimi / "wd_iwe_cd34/session_2/agents/main/wire.jsonl", [turn])
        log = kimi / "wd_kimi-text-only-workdir_ab12/session_1/logs/kimi-code.log"
        log.parent.mkdir(parents=True, exist_ok=True)
        log.write_text(
            '2026-12-12T09:05:00.000Z WARN  llm request failed  errorMessage="429 You\'ve reached your weekly (7-day) usage limit."\n'
            "2026-12-12T09:06:00.000Z WARN  llm request failed  errorMessage=\"500 internal error\"\n", encoding="utf-8")

    def tearDown(self):
        self.tmp.cleanup()

    def test_codex_keeps_last_cumulative_total_per_kind(self):
        kinds, _, refusals = parity.codex_usage([self.home], SINCE)
        self.assertEqual(kinds["conversation"], {"convs": 1, "calls": 3, "input": 700, "cached": 500, "output": 70})
        self.assertEqual(kinds["guardian"]["input"], 50)
        self.assertEqual(kinds["exec"]["convs"], 1)
        self.assertNotIn("subagent", kinds)
        self.assertEqual(len(refusals), 1)

    def test_codex_limit_windows_split_on_reset_and_ignore_second_jitter(self):
        _, snapshots, _ = parity.codex_usage([self.home], SINCE)
        lines = parity.limit_lines(snapshots)
        self.assertEqual(len(lines), 2)
        self.assertIn("5 % на 12.12 08:01 → 5 %", lines[0])
        self.assertIn("0 % на 12.12 08:02 → 3 % на 12.12 08:05", lines[1])

    def test_kimi_peer_runs_and_limit_refusals(self):
        kinds, refusals = parity.kimi_usage([self.home], SINCE)
        self.assertEqual(kinds["exec"], {"convs": 1, "calls": 2, "input": 100, "cached": 20, "output": 16})
        self.assertEqual(kinds["conversation"]["calls"], 1)
        self.assertEqual(refusals, [dt.datetime(2026, 12, 12, 9, 5)])

    def test_since_filters_old_kimi_turns(self):
        kinds, refusals = parity.kimi_usage([self.home], dt.datetime(2026, 12, 13))
        self.assertEqual(dict(kinds), {})
        self.assertEqual(refusals, [])

    def test_section_text_has_one_refusal_line_per_agent(self):
        lines = parity.usage_section([self.home], SINCE)
        kimi_at = next(i for i, line in enumerate(lines) if "Kimi" in line)
        codex_refusals = [line for line in lines[:kimi_at] if "отказов по лимиту" in line]
        kimi_refusals = [line for line in lines[kimi_at:] if "отказов по лимиту" in line]
        self.assertEqual(codex_refusals, ["   отказов по лимиту 1 (повторы подряд — один): первый 12.12 08:04, последний 12.12 08:04 UTC"])
        self.assertEqual(kimi_refusals, ["   отказов по лимиту 1 (повторы подряд — один): первый 12.12 09:05, последний 12.12 09:05 UTC"])
        self.assertIn("процент лимита Kimi в журнал не пишет", "\n".join(lines))


class CodexEdgeCasesTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = Path(self.tmp.name)
        self.day = self.home / ".codex/sessions/2026/12/12"

    def tearDown(self):
        self.tmp.cleanup()

    def test_forked_subagent_counts_only_its_own_records(self):
        child = "child-thread"
        events = [
            meta_event("2026-12-12T09:00:00.000Z", child, {"subagent": {"thread_spawn": {}}}, "subagent", forked_from="parent"),
            meta_event("2026-12-12T09:00:00.100Z", "parent", "vscode"),
            # replayed parent history: same fork-time stamp, parent's cumulative totals and records
            usage_record("2026-12-12T09:00:00.200Z", "parent", "r-parent", 900, 800, 90),
            token_event("2026-12-12T09:00:00.300Z", 900, 800, 90, 40.0, RESET_A),
            usage_record("2026-12-12T09:05:00.000Z", child, "r1", 30, 20, 3),
            usage_record("2026-12-12T09:05:00.000Z", child, "r1", 30, 20, 3),  # duplicate response
            token_event("2026-12-12T09:05:01.000Z", 930, 820, 93, 41.0, RESET_A),
        ]
        write_jsonl(self.day / "rollout-fork.jsonl", events)
        kinds, snapshots, _ = parity.codex_usage([self.home], SINCE)
        self.assertEqual(dict(kinds), {"subagent": {"convs": 1, "calls": 1, "input": 30, "cached": 20, "output": 3}})
        self.assertEqual([pct for _, pct, _ in snapshots], [41.0])

    def test_old_file_without_records_counts_growth_since_start_of_period(self):
        events = [
            token_event("2026-11-01T10:00:00.000Z", 1_000_000, 0, 1000, 10.0, RESET_B),
            token_event("2026-12-12T10:00:00.000Z", 1_000_010, 0, 1001, 11.0, RESET_A),
        ]
        codex_rollout(self.home, "old", "vscode", events)
        kinds, _, _ = parity.codex_usage([self.home], SINCE)
        self.assertEqual(kinds["conversation"], {"convs": 1, "calls": 1, "input": 10, "cached": 0, "output": 1})

    def test_window_jitter_across_hour_boundary_stays_one_window(self):
        base = 499353 * 3600
        snaps = [(dt.datetime(2026, 12, 12, 8), 1.0, base + 1799), (dt.datetime(2026, 12, 12, 9), 2.0, base + 1800),
                 (dt.datetime(2026, 12, 12, 10), 3.0, None), (dt.datetime(2026, 12, 12, 10), 3.0, base + 1800)]
        windows = parity.limit_windows(snaps)
        self.assertEqual([(resets, len(points)) for resets, points in windows], [(None, 1), (base + 1800, 3)])

    def test_garbled_lines_null_percent_and_int_timestamp_do_not_crash(self):
        path = self.day / "rollout-bad.jsonl"
        path.parent.mkdir(parents=True, exist_ok=True)
        good = token_event("2026-12-12T11:00:00.000Z", 50, 10, 5, 7.0, RESET_A)
        null_pct = token_event("2026-12-12T11:01:00.000Z", 60, 10, 6, None, RESET_A)
        path.write_text("\n".join([
            json.dumps(meta_event("2026-12-12T11:00:00.000Z", "bad", "exec")),
            json.dumps({"timestamp": 1797667488, "type": "event_msg", "payload": {}}),
            json.dumps({"timestamp": "2026-12-12T11:00:30.000Z", "type": "event_msg", "payload": "text"}),
            json.dumps(good), json.dumps(null_pct), '{"timestamp": "2026-12-12T11:02',
        ]), encoding="utf-8")
        kinds, snapshots, _ = parity.codex_usage([self.home], SINCE)
        self.assertEqual(kinds["exec"]["input"], 60)
        self.assertEqual([pct for _, pct, _ in snapshots], [7.0])

    def test_missing_agent_folders_give_no_data(self):
        self.assertEqual(parity.usage_lines(parity.codex_usage([self.home / "nowhere"], SINCE)[0]), ["   данных нет"])


class KimiRefusalTest(unittest.TestCase):
    def test_retries_of_one_refusal_collapse_and_rate_limit_is_ignored(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp, "kimi-code.log")
            log.write_text("".join(
                f'{ts} WARN  llm request failed  turnStep=0.{n} errorMessage="{msg}"\n'
                for n, (ts, msg) in enumerate([
                    ("2026-12-13T05:44:47.008Z", "429 You've reached your weekly (7-day) usage limit."),
                    ("2026-12-13T05:46:20.038Z", "429 You've reached your weekly (7-day) usage limit."),
                    ("2026-12-13T05:47:52.885Z", "429 You've reached your weekly (7-day) usage limit."),
                    ("2026-12-13T06:30:00.000Z", "429 rate limit exceeded, retry in 20s"),
                    ("2026-12-13T07:00:00.000Z", "403 You've reached your usage limit for this billing cycle."),
                ], start=1)), encoding="utf-8")
            self.assertEqual(parity.refusal_episodes(parity.kimi_refusals(log, SINCE)),
                             [dt.datetime(2026, 12, 13, 5, 44, 47, 8000), dt.datetime(2026, 12, 13, 7, 0)])



class AdmissionReasonTest(unittest.TestCase):
    """Refusals grouped by why_write, the reason the check took the call for a change (WP-592 F11)."""

    def test_parallel_conversations_hit_one_limit_once(self):
        with tempfile.TemporaryDirectory() as tmp:
            for number, second in enumerate((10, 40)):
                log = Path(tmp, ".kimi-code/sessions/wd_x", f"session_{number}", "logs/kimi-code.log")
                log.parent.mkdir(parents=True)
                log.write_text(f"2026-12-13T05:44:{second}.000Z ERROR llm request failed: quota\n", encoding="utf-8")
                codex_rollout(Path(tmp), f"c{number}", "vscode", [
                    token_event(f"2026-12-12T08:01:{second}.000Z", 100, 60, 10, 100.0, RESET_B, "primary")])
            _, refusals = parity.kimi_usage([tmp], SINCE)
            _, _, codex_refusals = parity.codex_usage([tmp], SINCE)
        self.assertEqual(refusals, [dt.datetime(2026, 12, 13, 5, 44, 10)])
        self.assertEqual(codex_refusals, [dt.datetime(2026, 12, 12, 8, 1, 10)])

    def test_share_counts_the_period_and_leaves_out_probes_and_broken_checks(self):
        with tempfile.TemporaryDirectory() as tmp:
            day = "2026-12-05 10:00:00"
            Path(tmp, parity.STYLE_CHECKS).write_text(
                f"{day} | kimi | x\n" * 4 + f"{day} | kimi-peer | x\n2026-11-30 10:00:00 | kimi | x\n", encoding="utf-8")
            self.assertFalse(parity.violations_logged([tmp], SINCE))  # no file
            log = Path(tmp, parity.STYLE_VIOLATIONS)
            log.write_text("2026-11-30 10:00:00 | kimi | A12_NEXT_MISSING | x\n", encoding="utf-8")
            self.assertFalse(parity.violations_logged([tmp], SINCE))  # nothing in the period
            with log.open("a", encoding="utf-8") as fh:
                fh.write(f"{day} | kimi | A12_NEXT_MISSING | x\n{day} | kimi | A12_NEXT_DETECTOR_FAILED | x\n{day} | kimi | A8 | x\n")
            self.assertTrue(parity.violations_logged([tmp], SINCE))
            self.assertEqual(parity.next_line_stats([tmp], SINCE), {"kimi": (3, 1)})

    def test_refusals_are_grouped_by_why_write_and_old_rows_are_named(self):
        now = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        rows = [{"ts": now, "agent": "codex", "conversation": "c1", "outcome": "deny", "basis": "no_session",
                 "why_write": "rg с раскрытием скобок {} в аргументах"}] * 3
        rows += [{"ts": now, "agent": "codex", "conversation": "c1", "outcome": "deny", "basis": "no_session"}]
        rows += [{"ts": now, "agent": "codex", "conversation": "c2", "outcome": "allow", "basis": "admitted_none"}]
        with tempfile.TemporaryDirectory() as tmp:
            write_jsonl(Path(tmp) / parity.ADMISSION, rows)
            text = parity.report([tmp], 7, [tmp])
        self.assertIn("   3  rg с раскрытием скобок {} в аргументах", text)
        self.assertIn(f"   1  {parity.NO_WHY_WRITE}", text)
        self.assertNotIn("прочие причины", text)

    def test_reasons_beyond_the_top_are_summed_as_other(self):
        now = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        rows = [{"ts": now, "agent": "kimi", "conversation": "c1", "outcome": "would_deny",
                 "basis": "no_session", "why_write": f"команда prog{i} не из списка чтения"}
                for i in range(parity.WHY_WRITE_TOP + 2)]
        with tempfile.TemporaryDirectory() as tmp:
            write_jsonl(Path(tmp) / parity.ADMISSION, rows)
            text = parity.report([tmp], 7, [tmp])
        self.assertRegex(text, r"\s2  прочие причины")


class CommitBarrierTest(unittest.TestCase):
    """Section 2b: commit-time session barrier, observation week (WP-592 F11)."""

    def test_commits_are_counted_per_repo_and_named_by_caller(self):
        now = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        base = {"ts": now, "repo": "/Users/x/IWE", "repo_home": "/Users/x/IWE",
                "rc": 0, "staged": 1, "reason": ""}
        rows = [dict(base, outcome="allow", agent="claude", callers="git<bash<claude")] * 2
        rows += [dict(base, outcome="would_deny", rc=6, agent="none", callers="git<mac-canon-sync.sh<launchd")]
        rows += [dict(base, outcome="check_failed", rc=127, agent="none", callers="git<zsh")]
        # A worktree of the same repository is the same repository, not a second one.
        rows += [dict(base, repo="/Users/x/IWE/.iwe-runtime/isolated-worktrees/wp-1", outcome="allow",
                      agent="claude", callers="git<bash<claude")]
        with tempfile.TemporaryDirectory() as tmp:
            write_jsonl(Path(tmp) / parity.BARRIER, rows)
            text = parity.report([tmp], 7, [tmp])
        self.assertIn("хранилищ с проверкой (по журналу): 1", text)
        self.assertIn("IWE                      сохранений    5  пропустила бы    3  остановила бы    1  сбоев проверки   1", text)
        self.assertIn("   3  claude — allow", text)
        self.assertIn("   1  mac-canon-sync.sh — would_deny", text)
        self.assertIn("   1  не определён — check_failed", text)

    def test_rows_outside_the_window_and_broken_rows_are_skipped(self):
        old = (dt.datetime.now(dt.timezone.utc) - dt.timedelta(days=30)).strftime("%Y-%m-%dT%H:%M:%SZ")
        now = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / parity.BARRIER
            write_jsonl(log, [{"ts": old, "repo": "/r/IWE", "outcome": "would_deny", "agent": "none"},
                              {"ts": now, "repo": "/r/IWE", "outcome": "allow", "agent": "kimi"}])
            with open(log, "a", encoding="utf-8") as fh:
                fh.write("garbage\n[1, 2]\n{\"ts\": 5}\n")
            text = parity.report([tmp], 7, [tmp])
        self.assertIn("сохранений    1  пропустила бы    1  остановила бы    0", text)
        self.assertIn("   1  kimi — allow", text)

    def test_no_barrier_log_says_no_data(self):
        with tempfile.TemporaryDirectory() as tmp:
            text = parity.report([tmp], 7, [tmp])
        self.assertIn("2б. Проверка открытой сессии при сохранении", text)


if __name__ == "__main__":
    unittest.main()
