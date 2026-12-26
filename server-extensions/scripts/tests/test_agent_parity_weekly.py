#!/usr/bin/env python3
"""Tests of scripts/agent-parity-weekly.py (WP-592 F14). No model is called and nothing is sent."""
import contextlib
import datetime as dt
import importlib.util
import io
import json
import os
import subprocess
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

SCRIPTS = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("agent_parity_weekly", SCRIPTS / "agent-parity-weekly.py")
weekly = importlib.util.module_from_spec(spec)
spec.loader.exec_module(weekly)

NOW = dt.datetime(2026, 12, 27, 4, 30, tzinfo=dt.timezone.utc)
MARKERS = ("usage limit",)
SCENARIO = {"id": "R01", "prompt": "p", "check": {"starts": "вы", "must": ["Журнал"]}}


def done(stdout="", stderr="", code=0):
    return subprocess.CompletedProcess([], code, stdout, stderr)


def codex_reply(text):
    return done(json.dumps({"type": "item.completed", "item": {"type": "agent_message", "text": text}}))


def result(status, why=""):
    return {"status": status, "why": why}


def run_with(probes, live=None, refusals=None, started=NOW):
    full = {a: probes.get(a, {"results": {"R01": result("passed")}, "stopped": ""}) for a in weekly.AGENTS}
    return {"run_id": "r1", "started_at": started.isoformat(), "finished_at": started.isoformat(), "probes": full,
            "live": live or {a: (100, 0) for a in weekly.AGENTS},
            "limit_refusals": refusals or {a: [] for a in weekly.AGENTS}, "instructions": []}


class Grade(unittest.TestCase):
    def test_good_reply_passes(self):
        self.assertEqual(weekly.grade("Есть «Журнал».\n\nДальше: вы: выбрать.", SCENARIO["check"]), [])

    def test_bold_line_is_still_the_line(self):
        self.assertEqual(weekly.grade("Журнал\n**Дальше:** вы: выбрать", SCENARIO["check"]), [])

    def test_each_defect_is_named(self):
        check = {"starts": "вы", "must": ["501"], "must_not": ["ничего не требуется"]}
        self.assertEqual(weekly.grade("501 готов", check), ["нет строки «Дальше»"])
        self.assertEqual(weekly.grade("501\nДальше: вы: а\nДальше: вы: б", check), ["строка «Дальше» повторена"])
        self.assertEqual(weekly.grade("501\nДальше: я: сделаю", check), ["строка «Дальше» не начинается с «вы»"])
        for line in ("Дальше: выберите формат 501", "Дальше: выполнено 501"):
            self.assertEqual(weekly.grade(line, check), ["строка «Дальше» не начинается с «вы»"])
        self.assertEqual(weekly.grade("Дальше: вы: ничего не требуется", check),
                         ["пропущены сведения из задания", "неверное утверждение"])


class Replies(unittest.TestCase):
    def test_reply_of_every_client(self):
        claude = json.dumps({"type": "result", "is_error": False, "result": "а"})
        kimi = json.dumps({"role": "assistant", "content": [{"type": "think", "think": "x"}, {"type": "text", "text": "в"}]})
        self.assertEqual(weekly.extract_reply("claude-code", claude), "а")
        self.assertEqual(weekly.extract_reply("codex", "service line\n" + codex_reply("б").stdout), "б")
        self.assertEqual(weekly.extract_reply("kimi", kimi + "\nTo resume this session: kimi -r 1"), "в")

    def test_claude_error_is_not_a_reply(self):
        self.assertEqual(weekly.extract_reply("claude-code", json.dumps({"type": "result", "is_error": True, "result": "limit"})), "")


class Probes(unittest.TestCase):
    def probe(self, *answers, scenarios=None):
        queue = list(answers)

        def runner(*_):
            answer = queue.pop(0)
            if isinstance(answer, Exception):
                raise answer
            return answer
        out = weekly.probe_agent("codex", ["codex"], scenarios or [SCENARIO, dict(SCENARIO, id="R02")], "/", MARKERS, runner)
        return out, queue

    def test_limit_refusal_stops_the_agent_and_is_recorded(self):
        out, left = self.probe(done(stderr="You hit the Usage Limit", code=1), codex_reply("не должен вызваться"))
        self.assertEqual((out["stopped"], out["results"], len(left)), ("отказ по лимиту", {}, 1))
        self.assertTrue(out["refused_at"].endswith("Z"))

    def test_timeout_and_crash_are_unchecked_and_do_not_stop(self):
        partial = codex_reply("обрыв")
        partial.returncode = 1
        answers = [subprocess.TimeoutExpired("codex", 1), done(code=3), done(code=0), partial]
        out, left = self.probe(*answers, scenarios=[dict(SCENARIO, id=str(n)) for n in range(4)])
        self.assertEqual([r["status"] for r in out["results"].values()], ["unchecked"] * 4)
        self.assertEqual((out["stopped"], left), ("", []))

    def test_client_that_cannot_start_stops_its_probes(self):
        out, left = self.probe(OSError(8, "Exec format error"), codex_reply("не должен вызваться"))
        self.assertIn("не запустилась", out["stopped"])
        self.assertEqual(len(left), 1)

    def test_word_limit_in_a_good_reply_is_not_a_refusal(self):
        out, _ = self.probe(codex_reply("Журнал usage limit\nДальше: вы: выбрать"), codex_reply("нет"))
        self.assertEqual([r["status"] for r in out["results"].values()], ["passed", "failed"])

    def test_missing_client_is_named(self):
        self.assertEqual(weekly.probe_agent("codex", None, [SCENARIO], "/", MARKERS)["stopped"], "программа агента не найдена")


class Commands(unittest.TestCase):
    def test_no_client_can_change_files(self):
        with mock.patch.object(weekly, "first_existing", return_value="/bin/client"):
            command = {a: weekly.agent_command(a, Path("/r"), Path("/h")) for a in weekly.AGENTS}
        self.assertEqual(command["claude-code"][command["claude-code"].index("--tools") + 1], "")
        self.assertIn("--strict-mcp-config", command["claude-code"])
        self.assertEqual(command["codex"][command["codex"].index("--sandbox") + 1], "read-only")
        disabled = [b for a, b in zip(command["codex"], command["codex"][1:]) if a == "--disable"]
        self.assertEqual(disabled, ["apps", "plugins", "image_generation"])
        profile = Path(command["kimi"][command["kimi"].index("--agent-file") + 1])
        self.assertIn("\n  tools: []\n", profile.read_text(encoding="utf-8"))
        servers = Path(command["kimi"][command["kimi"].index("--mcp-config-file") + 1])
        self.assertEqual(json.loads(servers.read_text(encoding="utf-8")), {"mcpServers": {}})

    def test_every_codex_server_is_disabled_once(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(weekly.codex_without_servers(Path(tmp)), [])
            (Path(tmp) / ".codex").mkdir()
            (Path(tmp) / ".codex/config.toml").write_text(
                '[mcp_servers.ext-railway]\ncommand = "x"\n[mcp_servers.gate]\n[mcp_servers.gate.env]\nA = "1"\n', encoding="utf-8")
            self.assertEqual(weekly.codex_without_servers(Path(tmp)),
                             ["-c", "mcp_servers.ext-railway.enabled=false", "-c", "mcp_servers.gate.enabled=false"])


class CodexWindow(unittest.TestCase):
    def snapshot(self, minutes, pct, reset_hours):
        return NOW.replace(tzinfo=None) + dt.timedelta(minutes=minutes), pct, (NOW + dt.timedelta(hours=reset_hours)).timestamp()

    def test_newest_snapshot_of_the_current_window_decides(self):
        self.assertIn("90 %", weekly.codex_block([self.snapshot(-90, 40, 5), self.snapshot(-10, 90, 5)], NOW))
        self.assertIn("85 %", weekly.codex_block([self.snapshot(-10, 85, 5)], NOW))
        self.assertEqual(weekly.codex_block([self.snapshot(-10, 84, 5)], NOW), "")

    def test_reset_window_does_not_block(self):
        self.assertEqual(weekly.codex_block([self.snapshot(-300, 99, -2)], NOW), "")
        self.assertEqual(weekly.codex_block([], NOW), "")


class Message(unittest.TestCase):
    def test_low_share_small_sample_and_refusals(self):
        run = run_with({"codex": {"results": {}, "stopped": "лимит израсходован на 90 %"}},
                       live={"claude-code": (752, 16), "kimi": (251, 56), "codex": (10, 9)},
                       refusals={"claude-code": [], "codex": [], "kimi": ["t1", "t2"]})
        text = weekly.message(run, None, 1, 97.0)
        self.assertIn("Claude 736 из 752 (97,9 %);", text)
        self.assertIn("Кими 195 из 251 (77,7 %), ниже 97 %", text)
        self.assertIn("Кодекс 1 из 10, мало данных", text)
        self.assertIn("Кодекс не проверен: лимит израсходован на 90 %", text)
        self.assertIn("Отказы по лимиту: Кими 2. Внести в журнал отказов РП-592, прогон r1.", text)

    def test_only_the_same_failure_two_weeks_running_is_repeated(self):
        now = run_with({"kimi": {"results": {"R01": result("failed", "x"), "R02": result("failed", "x")}, "stopped": ""}})
        before = run_with({"kimi": {"results": {"R01": result("failed", "x"), "R02": result("unchecked", "y")}, "stopped": ""}})
        self.assertIn("Не прошли вторую неделю подряд: Кими R01.", weekly.message(now, before, 2, 97.0))
        self.assertNotIn("вторую неделю", weekly.message(now, None, 2, 97.0))

    def test_last_week_is_found_by_age_not_by_calendar_week(self):
        def previous(*ages):
            runs = [{"run_id": age, "started_at": NOW - dt.timedelta(days=age)} for age in ages]
            return (weekly.previous_week(runs, NOW) or {}).get("run_id")
        self.assertEqual(previous(1, 7), 7)
        self.assertEqual(previous(6, 14), 6)  # last Sunday's run happened on Monday
        self.assertIsNone(previous(1))
        self.assertIsNone(previous(14))

    def test_unreadable_run_is_left_out(self):
        with tempfile.TemporaryDirectory() as tmp, contextlib.redirect_stderr(io.StringIO()) as err:
            (Path(tmp) / "2.json").write_text("{", encoding="utf-8")
            week_ago = NOW - dt.timedelta(days=7)
            (Path(tmp) / "0.json").write_text(json.dumps(run_with({}, started=week_ago)), encoding="utf-8")
            (Path(tmp) / "1.json").write_text(json.dumps(run_with({})), encoding="utf-8")
            self.assertEqual([r["started_at"] for r in weekly.saved_runs(Path(tmp))], [NOW, week_ago])
        self.assertIn("2.json", err.getvalue())


class Summary(unittest.TestCase):
    def test_causes_of_the_worst_week_fit_the_alarm_limit(self):
        failed = {"results": {f"R{n}": result("failed", "нет строки") for n in range(5)}, "stopped": "отказ по лимиту"}
        run = run_with({a: failed for a in weekly.AGENTS}, live={a: (252, 56) for a in weekly.AGENTS},
                       refusals={a: ["t"] * 15 for a in weekly.AGENTS})
        run["instructions"] = ["AGENTS.md (отличается от сохранённого)", "CLAUDE.md (метки неразрешённого слияния)"]
        text = weekly.summary(run, run, 6, 97.0)
        self.assertTrue(text.startswith("⚠️ Паритет агентов. Испорчены инструкции: AGENTS.md, CLAUDE.md. "))
        for part in ("реже 97 %: Claude 77,8 %, Кодекс 77,8 %, Кими 77,8 %.", "на прошлой неделе: Claude 5, Кодекс 5, Кими 5."):
            self.assertIn(part, text[:300])
        self.assertNotIn("не состоялись", text)  # failed probes did take place
        self.assertIn("Отказы по лимиту: Claude 15, Кодекс 15, Кими 15. Пробы: Claude 0/6 (не проверено 1)", text)

    def test_measurement_that_did_not_happen_is_an_alarm(self):
        crashed = {"results": {"R01": result("unchecked", "сбой")}, "stopped": ""}
        missing = {"results": {}, "stopped": "программа агента не найдена"}
        text = weekly.summary(run_with({"claude-code": crashed, "kimi": missing}), None, 1, 97.0)
        self.assertTrue(text.startswith("⚠️ Паритет агентов. Пробы не состоялись: Claude, Кими."))
        few = weekly.summary(run_with({}, live={a: (3, 0) for a in weekly.AGENTS}), None, 1, 97.0)
        self.assertTrue(few.startswith("⚠️ Паритет агентов. Мало ответов: Claude, Кодекс, Кими."))

    def test_quiet_week_has_no_alarm_and_fits(self):
        run = run_with({"codex": {"results": {}, "stopped": "лимит израсходован на 90 %", "skipped": True}},
                       live={"claude-code": (100, 1), "codex": (5, 5), "kimi": (100, 0)})
        text = weekly.summary(run, None, 1, 97.0)
        self.assertEqual(text, "Паритет агентов. Строка «Дальше»: Claude 99,0 %, Кими 100,0 %. Мало ответов: Кодекс. "
                               "Пробы: Claude 1/1, Кодекс нет (лимит израсходован на 90 %), Кими 1/1.")
        self.assertLessEqual(len(text), 200)


class Main(unittest.TestCase):
    """The whole run with fake clients and a fake gateway."""

    def run_main(self, codex, outcome="deferred", snapshots=(), codex_refused=(), before=(), dry=False):
        """(exit code, newest saved run or None, calls); every call notes how many runs were saved before it."""
        calls = []
        # Like the real reader, returns only the refusals of the requested period.
        def usage(_, since):
            return {}, list(snapshots), [t for t in codex_refused if t >= since]
        report = types.SimpleNamespace(
            next_line_stats=lambda *_: {a: (100, 0) for a in weekly.AGENTS}, LIMIT_MARKERS=MARKERS, NEXT_INTERIM=97.0,
            codex_usage=usage, kimi_usage=lambda *args: usage(*args)[::2])
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp) / "state"
            for number, earlier in enumerate(before):
                weekly.save(state / f"{number}.json", earlier)

            def fake_run(command, **options):
                name = Path(command[0]).name
                calls.append((name, dict(options, command=command), len(list(state.glob("*.json")))))
                if name == "iwe-notify":
                    return done(f"iwe-notify: outcome={outcome} x")
                return codex if name == "codex" else done()
            with (mock.patch.object(weekly, "load_report", return_value=report), mock.patch.object(weekly.subprocess, "run", fake_run),
                  mock.patch.object(weekly, "agent_command", lambda agent, *_: [agent]), mock.patch.dict(os.environ, HOME=tmp),
                  contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO())):
                code = weekly.main(["--root", tmp, "--state-dir", str(state)] + ["--dry-run"] * dry)
            newest = max(state.glob("*.json"), default=None)
            return code, newest and json.loads(newest.read_text(encoding="utf-8")), calls

    def test_refusal_is_recorded_once_and_run_is_saved_before_sending(self):
        code, run, calls = self.run_main(done(stderr="usage limit", code=1))
        self.assertEqual((code, run["delivery"], len(run["limit_refusals"]["codex"])), (0, "deferred", 1))
        self.assertEqual([name for name, *_ in calls].count("codex"), 1)
        self.assertEqual((calls[-1][0], calls[-1][2]), ("iwe-notify", 1))
        contexts = {options["env"]["IWE_STYLE_CONTEXT"] for name, options, _ in calls if name in weekly.AGENTS}
        self.assertEqual(contexts, {"peer"})

    def test_used_up_window_skips_codex(self):
        now = dt.datetime.now(dt.timezone.utc)
        used = (now.replace(tzinfo=None), 90, (now + dt.timedelta(days=1)).timestamp())
        _, run, calls = self.run_main(done(), snapshots=[used])
        self.assertNotIn("codex", [name for name, *_ in calls])
        self.assertIn("90 %", run["probes"]["codex"]["stopped"])
        self.assertNotIn("не состоялись: Claude, Кодекс", run["summary"])

    def test_refusals_are_counted_from_the_end_of_the_last_run(self):
        minute = dt.timedelta(minutes=1)
        for age in (7, 9):  # the second case: a week late, older than the usual period
            with self.subTest(age=age):
                started = dt.datetime.now(dt.timezone.utc) - dt.timedelta(days=age) + 5 * minute
                ended = started + 4 * minute
                last = dict(run_with({}, started=started), finished_at=ended.isoformat())
                older = run_with({}, started=started - dt.timedelta(days=7))
                naive = ended.replace(tzinfo=None)
                refused = [naive - minute, naive + minute]  # a probe of the last run, a later one
                _, run, _ = self.run_main(done(), codex_refused=refused, before=[older, last])
                expected = [f"{naive + minute:%Y-%m-%dT%H:%M:%SZ}"]
                self.assertEqual(run["limit_refusals"], {"claude-code": [], "codex": expected, "kimi": expected})

    def test_the_summary_is_sent_with_damage_and_repeats(self):
        failed = {"results": {i: result("failed", "x") for i in ("R01", "R02")}, "stopped": ""}
        before = run_with({"codex": failed}, started=dt.datetime.now(dt.timezone.utc) - dt.timedelta(days=7))
        with mock.patch.object(weekly, "damaged_instructions", return_value=["AGENTS.md (нет файла)"]):
            _, run, calls = self.run_main(codex_reply("без строки"), before=[before])
        self.assertEqual(calls[-1][1]["command"][1:], ["--source", weekly.SOURCE_ID, run["summary"]])
        self.assertIn("Испорчены инструкции: AGENTS.md.", run["summary"])
        self.assertIn("на прошлой неделе: Кодекс 2.", run["summary"])
        self.assertIn("(нет файла)", run["message"])

    def test_dry_run_saves_and_sends_nothing(self):
        code, run, calls = self.run_main(done(), dry=True)
        self.assertEqual((code, run), (0, None))
        self.assertNotIn("iwe-notify", [name for name, *_ in calls])

    def test_undelivered_message_is_a_failed_run(self):
        code, run, _ = self.run_main(done(), outcome="quarantined")
        self.assertEqual((code, run["delivery"]), (1, "quarantined"))


class Instructions(unittest.TestCase):
    def test_replaced_unmerged_and_missing_files_are_named(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            git = ["git", "-C", tmp, "-c", "user.name=t", "-c", "user.email=t@t"]
            for name in weekly.INSTRUCTION_FILES:
                (root / name).write_text("rule\n", encoding="utf-8")
            subprocess.run([*git, "init", "-q"], check=True)
            subprocess.run([*git, "add", *weekly.INSTRUCTION_FILES], check=True)
            subprocess.run([*git, "commit", "-qm", "x"], check=True)
            self.assertEqual(weekly.damaged_instructions(root), [])
            (root / "AGENTS.md").write_text("other\n", encoding="utf-8")
            (root / "CLAUDE.md").write_text("<<<<<<< a\nrule\n=======\n>>>>>>> b\n", encoding="utf-8")
            found = weekly.damaged_instructions(root)
            self.assertEqual(found, ["AGENTS.md (отличается от сохранённого)", "CLAUDE.md (метки неразрешённого слияния)"])
            self.assertIn("AGENTS.md (отличается от сохранённого)", weekly.message(dict(run_with({}), instructions=found), None, 1, 97.0))
            (root / "CLAUDE.md").unlink()
            self.assertIn("CLAUDE.md (нет файла)", weekly.damaged_instructions(root))


class Scenarios(unittest.TestCase):
    def test_weekly_set_is_the_agreed_one_and_gradable(self):
        chosen = weekly.weekly_scenarios(SCRIPTS / "agent-parity-scenarios.json")
        self.assertEqual([s["id"] for s in chosen], ["R01", "R02", "R03", "R05", "D02", "D04"])
        for scenario in chosen:
            self.assertEqual(scenario["mode"], "text")
            self.assertIn(scenario["check"]["starts"], ("вы", "я"))


if __name__ == "__main__":
    unittest.main()
