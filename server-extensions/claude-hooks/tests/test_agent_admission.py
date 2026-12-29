#!/usr/bin/env python3
"""Unit tests for lib/agent_admission.py (WP-592 F6, pilot decision 08.12.2026).

Each case builds a throwaway workspace (session semaphores, intent records) and
checks the outcome of one Codex or Kimi call and what lands in the log. The inbox
read itself (inbox_admission.evaluate) is replaced: it has its own tests.
Run: python3 .claude/hooks/tests/test_agent_admission.py
"""
import datetime as dt
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import types
import unittest
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "lib"))
import agent_admission as aa  # noqa: E402
import write_call as wc  # noqa: E402

ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", ".."))

CODEX_ID = "01a23d8b-da59-71e1-80f9-6e4848844d7a"
KIMI_ID = "e73b3c04-d686-4b0c-ac5a-dfbad5e28fe7"
ALLOW_INBOX = {"decision": "allow", "basis": "no_new_entries"}
LIB = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "lib")


def write_call(session_id, path="/tmp/iwe-test-not-temp/x.py"):
    return {"session_id": session_id, "cwd": "/", "tool_name": "Write",
            "tool_input": {"file_path": path, "content": "x"}}


class AgentAdmissionTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = self.tmp.name
        self.runtime = os.path.join(self.root, ".iwe-runtime")
        os.makedirs(os.path.join(self.runtime, "sessions"))
        os.makedirs(os.path.join(self.runtime, "intent-declarations"))
        self.inbox = mock.patch.object(aa, "inbox_verdict", return_value=dict(ALLOW_INBOX))
        self.inbox_mock = self.inbox.start()

    def tearDown(self):
        self.inbox.stop()
        self.tmp.cleanup()

    def semaphore(self, name, **fields):
        with open(os.path.join(self.runtime, "sessions", name + ".open"), "w", encoding="utf-8") as f:
            f.write("".join(f"{key}: {value}\n" for key, value in fields.items()))

    def ritual(self, conversation, wp, agreed_at, session_id=None):
        record = {"session_id": session_id or conversation, "agent": "codex", "intent": wp,
                  "ritual": {"text": "пилот согласовал", "agreed_at": agreed_at}}
        path = os.path.join(self.runtime, "intent-declarations", conversation + ".json")
        with open(path, "w", encoding="utf-8") as f:
            json.dump(record, f)

    def check(self, agent, call):
        return aa.cmd_check(agent, self.root, json.dumps(call))

    def log(self):
        path = os.path.join(self.runtime, "agent-admission.log")
        if not os.path.exists(path):
            return []
        with open(path, encoding="utf-8") as f:
            return [json.loads(line) for line in f]

    def codex_wp(self, verdict):
        self.semaphore("codex-a", agent="codex", wp="WP-592", opened_at="2026-12-08T05:00:00Z",
                       harness_session_id=CODEX_ID, ritual_verdict=f"{verdict} 2026-12-01",
                       isolated_worktree="/tmp/copy")

    def test_kimi_uses_the_prompt_witness_journal(self):
        self.inbox.stop()
        with mock.patch.object(aa.ia, "evaluate", return_value=dict(ALLOW_INBOX)) as evaluate:
            aa.inbox_verdict(self.root, self.runtime, os.path.join(self.runtime, "sessions"),
                             KIMI_ID, "WP-592", [], "изменение", agent="kimi")
        self.assertTrue(evaluate.call_args.args[0].prompt_witness)

    def test_read_passes_without_session_and_is_not_logged(self):
        call = {"session_id": CODEX_ID, "cwd": "/", "tool_name": "Read", "tool_input": {"file_path": "/etc/hosts"}}
        self.assertEqual(self.check("codex", call)["outcome"], "allow")
        self.assertEqual(self.log(), [])

    def test_write_without_session_would_deny_and_names_open_command(self):
        result = self.check("codex", write_call(CODEX_ID))
        self.assertEqual((result["outcome"], result["basis"]), ("would_deny", "no_session"))
        self.assertIn("session-guard.sh\" open", result["message"])
        self.assertEqual(self.log()[0]["outcome"], "would_deny")

    def test_refusal_logs_why_the_call_is_a_change(self):
        call = {"session_id": CODEX_ID, "cwd": "/", "tool_name": "Bash",
                "tool_input": {"command": "textutil -convert txt -stdout a.docx"}}
        result = self.check("codex", call)
        self.assertEqual((result["outcome"], result["basis"]), ("would_deny", "no_session"))
        self.assertEqual(self.log()[0]["why_write"], "команда textutil не из списка чтения")

    def test_logged_reason_keeps_the_option_name_and_drops_its_value(self):
        call = {"session_id": CODEX_ID, "cwd": "/", "tool_name": "Bash",
                "tool_input": {"command": "curl '-HAuthorization: Bearer secret-token' https://example.org"}}
        self.check("codex", call)
        entry = self.log()[0]
        self.assertEqual(entry["why_write"], "curl -H")
        self.assertNotIn("secret-token", json.dumps(entry, ensure_ascii=False))

    def test_logged_reason_keeps_only_words_that_cannot_be_values(self):
        scripts = os.path.join(ROOT, "scripts")
        mark = aa.ARGUMENT_MARK
        cases = {
            "gh browse SeCrEt123": "gh browse " + mark,
            "gh pr merge 12": "gh pr merge",
            "gh 'Иванов Пётр' x": "gh " + mark,
            "git range-diff a b": "git range-diff",
            "git 'push https://user:pw@host/x'": "git push " + mark,
            f"bash {scripts}/wp-inbox.sh TOKENVALUE99": "wp-inbox.sh " + mark,
            f"bash {scripts}/wp-inbox.sh 'Иванову про долг'": "wp-inbox.sh " + mark,
            f"bash {scripts}/session-guard.sh status": "session-guard.sh status",
            "bash /etc/ivanov-passport-4510.sh": f"файл {mark} — не программа проверки (.py/.sh в рабочей папке)",
            "IWE_ROOT=/x python3 scripts/process-runner.py": "переменная IWE_ROOT меняет запускаемую программу",
            f"A=1 B=2 {scripts}/day-close-start.sh --agent claude": "переменная A, B меняет подготовку закрытия дня",
            "curl --user=bob:pw https://example.org": "curl --user",
            "git log $BRANCH": "git с подстановкой в аргументах",
            "git var GIT_AUTHOR_IDENT": "git var",
            "git hash-object f": "git hash-object",
            'bash "/x/a — secret-name.sh"': f"файл {mark} — не программа проверки (.py/.sh в рабочей папке)",
            "gh pr update-branch": "gh pr update-branch",
            f"bash {scripts}/session-guard.sh": "session-guard.sh без команды",
            f"bash {scripts}/day-close-start.sh 'Иванову про долг'": "day-close-start.sh " + mark,
            'bash "/x/Иванов Пётр Сергеевич.sh"': f"файл {mark} — не программа проверки (.py/.sh в рабочей папке)",
            "cat x > out": "команда не разобрана (вывод в файл (разрешён только /dev/null)); разделите её",
        }
        for command, logged in cases.items():
            with self.subTest(command=command):
                kind, reason = wc.classify("Bash", {"command": command}, ROOT, "")
                self.assertEqual(kind, wc.WRITE)
                self.assertEqual(aa.loggable_reason(reason, "Bash"), logged)
        self.assertEqual(len(aa.loggable_reason("слово " * 50, "Bash")), aa.WHY_WRITE_MAX)

    def test_logged_reason_of_other_tools_is_the_tool_name(self):
        for tool in ("Edit", "mcp__iwe-knowledge__personal_write", "apply_patch"):
            with self.subTest(tool=tool):
                kind, reason = wc.classify(tool, {"file_path": "/x"}, "/", "")
                self.assertEqual(kind, wc.WRITE)
                self.assertEqual(aa.loggable_reason(reason, tool), tool)
        self.assertEqual(aa.loggable_reason("bad name with spaces", "Edit"), aa.ARGUMENT_MARK)
        self.assertEqual(aa.loggable_reason(wc.classify("", {}, "/", "")[1], ""), wc.UNKNOWN_TOOL)

    def test_admitted_change_logs_no_reason(self):
        self.codex_wp("none")
        self.check("codex", write_call(CODEX_ID))
        self.assertEqual(self.log()[0]["outcome"], "allow")
        self.assertNotIn("why_write", self.log()[0])

    def test_enforce_file_turns_refusal_into_deny_for_that_agent_only(self):
        open(os.path.join(self.runtime, "agent-admission-enforce-kimi"), "w").close()
        self.assertEqual(self.check("codex", write_call(CODEX_ID))["outcome"], "would_deny")
        result = self.check("kimi", write_call(KIMI_ID))
        self.assertEqual(result["outcome"], "deny")
        self.assertIn("--kimi-call", result["message"])

    def test_housekeeping_semaphore_of_this_conversation_passes(self):
        self.semaphore("codex-housekeeping-day-close", agent="codex", housekeeping="day-close",
                       harness_session_id=CODEX_ID)
        self.assertEqual(self.check("codex", write_call(CODEX_ID))["basis"], "protocol")

    def test_verdict_none_skips_ritual_but_still_checks_inbox(self):
        self.codex_wp("none")
        self.inbox_mock.return_value = {"decision": "deny", "basis": "new_entries", "message": "разбери почту"}
        result = self.check("codex", write_call(CODEX_ID))
        self.assertEqual((result["outcome"], result["basis"]), ("would_deny", "inbox_new_entries"))
        self.assertEqual(result["message"], "разбери почту")
        lines = self.inbox_mock.call_args.args[5]
        self.assertIn("harness_session_id: " + CODEX_ID, lines)

    def test_codex_uses_witness_without_transcript_and_rechecks_deferral(self):
        self.codex_wp("none")
        self.inbox.stop()
        with mock.patch.object(aa.ia, "evaluate", side_effect=[
            {"decision": "allow", "basis": "deferred_by_pilot"},
            {"decision": "deny", "basis": "urgent_arrival"},
        ]) as evaluate:
            self.assertEqual(self.check("codex", write_call(CODEX_ID))["outcome"], "allow")
            self.assertEqual(self.check("codex", write_call(CODEX_ID))["basis"], "inbox_urgent_arrival")
        options = evaluate.call_args.args[0]
        self.assertTrue(options.prompt_witness)
        self.assertIsNone(options.transcript)
        self.assertEqual(options.session, CODEX_ID)

    def test_refusal_offers_deferral_where_prompt_witness_exists(self):
        self.inbox.stop()
        entry = {"id": "7", "urgent": False, "summary": "письмо"}
        for agent, offered in (("kimi", True), ("codex", True)):
            with self.subTest(agent=agent), \
                    mock.patch.object(aa.ia, "server_head", return_value="sha"), \
                    mock.patch.object(aa.ia, "server_entries", return_value=("fp", [entry])), \
                    mock.patch.object(aa.ia, "session_baseline", return_value=(7, "semaphore")), \
                    mock.patch.object(aa.ia, "decision_parser"), \
                    mock.patch.object(aa.ia, "deferral_status", return_value=(False, "")):
                verdict = aa.inbox_verdict(self.root, self.runtime, self.root, KIMI_ID, "WP-592",
                                           ["wp: WP-592"], "правка", agent=agent)
                self.assertEqual(verdict["decision"], "deny")
                self.assertIn("Что делать:", verdict["message"])
                self.assertEqual("--inbox-deferred" in verdict["message"], offered)

    def test_unread_mailbox_text_offers_the_deferral_only_where_it_is_accepted(self):
        for name, transcript, prompt_witness, offered in (
            ("claude", "/tmp/t.jsonl", False, True), ("codex", None, True, True), ("kimi", None, True, True),
        ):
            with self.subTest(name):
                opts = types.SimpleNamespace(blocked="правка", gov_repo="/gov", root=self.root, session="s",
                                             transcript=transcript, prompt_witness=prompt_witness)
                for text in (aa.ia.read_error_message(opts, "592", "нет связи", []),
                             aa.ia.entries_message(opts, "592", [], [], "", [])):
                    self.assertEqual("--inbox-deferred" in text, offered)

    def test_reminder_without_record_would_deny(self):
        self.codex_wp("reminder")
        result = self.check("codex", write_call(CODEX_ID))
        self.assertEqual((result["basis"], result["wp"]), ("ritual_reminder", "WP-592"))
        self.inbox_mock.assert_not_called()

    def test_reminder_with_fresh_record_of_this_conversation_is_admitted(self):
        self.codex_wp("reminder")
        now = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        self.ritual(CODEX_ID, "WP-592", now)
        result = self.check("codex", write_call(CODEX_ID))
        self.assertEqual((result["outcome"], result["basis"]), ("allow", "admitted_reminder"))

    def test_record_of_another_conversation_or_wp_or_too_old_does_not_count(self):
        self.codex_wp("full")
        fresh = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        old = (dt.datetime.now(dt.timezone.utc) - dt.timedelta(hours=73)).strftime("%Y-%m-%dT%H:%M:%SZ")
        for session_id, wp, at in ((KIMI_ID, "WP-592", fresh), (CODEX_ID, "WP-561", fresh), (CODEX_ID, "WP-592", old)):
            with self.subTest(session_id=session_id, wp=wp, at=at):
                self.ritual(CODEX_ID, wp, at, session_id=session_id)
                self.assertEqual(self.check("codex", write_call(CODEX_ID))["basis"], "ritual_full")

    def test_kimi_ritual_hint_names_the_conversation_receipt(self):
        self.semaphore("kimi-d", agent="kimi", wp="WP-592", kimi_conversation_id=KIMI_ID, ritual_verdict="reminder")
        result = self.check("kimi", write_call(KIMI_ID))
        self.assertEqual(result["basis"], "ritual_reminder")
        self.assertIn("--kimi-call", result["message"])

    def test_kimi_binds_only_by_its_conversation_field(self):
        self.semaphore("codex-b", agent="codex", wp="WP-592", harness_session_id=KIMI_ID, ritual_verdict="none")
        self.assertEqual(self.check("kimi", write_call(KIMI_ID))["basis"], "no_session")
        self.semaphore("kimi-c", agent="kimi", wp="WP-592", kimi_conversation_id=KIMI_ID, ritual_verdict="none")
        self.assertEqual(self.check("kimi", write_call(KIMI_ID))["basis"], "admitted_none")

    def now(self, hours_ago=0):
        moment = dt.datetime.now(dt.timezone.utc) - dt.timedelta(hours=hours_ago)
        return moment.strftime("%Y-%m-%dT%H:%M:%SZ")

    def shell(self, command, session_id=CODEX_ID):
        return {"session_id": session_id, "cwd": "/", "tool_name": "Bash", "tool_input": {"command": command}}

    def test_kimi_day_close_mark_is_found_by_harness_field(self):
        # As session-guard.sh writes a Kimi service mark opened with --kimi-call.
        self.semaphore("kimi-housekeeping-day-close", agent="kimi", housekeeping="day-close",
                       created_at=self.now(), harness_session_id=KIMI_ID)
        self.assertEqual(self.check("kimi", write_call(KIMI_ID))["basis"], "protocol")

    def test_day_close_starts_before_its_mark_and_writes_pass_after_it(self):
        # WP-484 16.12: Kimi (11, 12 and 16.12) and Codex could not start a Day Close: the mark
        # is opened in the copy that the preparation creates, and the inline
        # preparation block was refused as a write of a conversation without a mark.
        start = f"bash {aa.ia.CODE_ROOT}/scripts/day-close-start.sh --agent kimi"
        result = self.check("kimi", self.shell(start, KIMI_ID))
        self.assertEqual((result["outcome"], result["basis"]), ("allow", "bookkeeping"))
        inline = 'DCI=$(mktemp) || exit 1\nbash "$DCI" --prepare'
        refused = self.check("kimi", self.shell(inline, KIMI_ID))
        self.assertEqual(refused["basis"], "no_session")
        self.assertIn("day-close-start.sh\" --agent kimi", refused["message"])
        mark = (f"(cd {self.root}/.iwe-runtime/isolated-worktrees/x && bash {aa.ia.CODE_ROOT}/scripts/"
                "session-guard.sh open --housekeeping day-close --agent codex)")
        self.assertEqual(self.check("codex", self.shell(mark))["basis"], "bookkeeping")
        self.semaphore("kimi-housekeeping-day-close", agent="kimi", housekeeping="day-close",
                       created_at=self.now(), harness_session_id=KIMI_ID)
        self.assertEqual(self.check("kimi", self.shell(inline, KIMI_ID))["basis"], "protocol")

    def test_day_close_start_keeps_the_callers_identity(self):
        script = f"{aa.ia.CODE_ROOT}/scripts/day-close-start.sh"
        foreign = self.check("kimi", self.shell(f'"{script}" --agent claude-code', KIMI_ID))
        self.assertEqual(foreign["basis"], "agent_mismatch")
        for spelled in ('"--agent" claude-code', "--ag''ent claude-code", "\\\n --agent claude-code",
                        "--agent 'claude-code'"):
            quoted = self.check("kimi", self.shell(f"bash {script} {spelled}", KIMI_ID))
            self.assertEqual(quoted["basis"], "agent_mismatch", spelled)
        self.assertEqual(self.check("kimi", self.shell(f'bash {script} --agent "kimi"', KIMI_ID))["outcome"], "allow")
        borrowed = self.check("codex", self.shell(f"CODEX_THREAD_ID=zzz bash {script} --agent codex"))
        self.assertEqual(borrowed["basis"], "identity_override")
        own = self.check("codex", self.shell(f"bash {script} --agent codex"))
        self.assertEqual((own["outcome"], own["basis"]), ("allow", "bookkeeping"))

    def test_day_close_tail_passes(self):
        # 11.12 and 12.12 the finishing step was refused: its block loaded the context
        # with $(...) when the conversation no longer had a mark.
        skill = os.path.join(aa.ia.CODE_ROOT, ".claude", "skills", "day-close", "SKILL.md")
        with open(skill, encoding="utf-8") as f:
            text = f.read()
        tail = text[text.index("**15г. Завершение**"):text.index("### Recovery: `night_cycle_complete`")]
        blocks = re.findall(r"```bash\n(.*?)\n```", tail, re.DOTALL)
        prose = re.sub(r"```.*?```", "", tail, flags=re.DOTALL)
        inline = re.findall(r"`((?:bash|git -C ~|grep -|grep \"|python3|TZ=UTC |DC_SHA=)[^`]* [^`]*)`", prose)
        self.assertTrue(any("--finish" in block for block in blocks))
        # The verification moved before the send (WP-484 F352): only the finish itself is left here.
        self.assertGreaterEqual(len(blocks), 3)
        for command in blocks + inline:
            literal = re.sub(r"<[^<>]*>", "2026", command)
            result = self.check("kimi", self.shell(literal, KIMI_ID))
            self.assertEqual(result["outcome"], "allow", literal)

    def test_recent_protocol_mark_without_any_id_passes_old_one_does_not(self):
        self.semaphore("kimi-housekeeping-week-close", agent="kimi", housekeeping="week-close",
                       created_at=self.now(hours_ago=13))
        self.assertEqual(self.check("kimi", write_call(KIMI_ID))["basis"], "no_session")
        self.semaphore("kimi-housekeeping-week-close", agent="kimi", housekeeping="week-close",
                       created_at=self.now(hours_ago=1))
        self.assertEqual(self.check("kimi", write_call(KIMI_ID))["basis"], "unbound_protocol")

    def test_unknown_service_reason_switches_nothing_off(self):
        self.semaphore("codex-housekeeping-anything", agent="codex", housekeeping="anything",
                       created_at=self.now(), harness_session_id=CODEX_ID)
        self.assertEqual(self.check("codex", write_call(CODEX_ID))["basis"], "no_session")

    def test_overriding_the_conversation_id_is_refused_even_when_opening(self):
        command = f'CODEX_THREAD_ID=other bash {self.root}/scripts/session-guard.sh open --wp WP-1'
        self.assertEqual(self.check("codex", self.shell(command))["basis"], "identity_override")

    def test_mentioning_the_id_name_in_a_reading_command_is_not_an_override(self):
        command = f"grep -n CODEX_THREAD_ID= {self.root}/scripts/session-guard.sh"
        self.assertEqual(self.check("codex", self.shell(command))["outcome"], "allow")
        chained = f"true && export CODEX_THREAD_ID=x; bash {self.root}/scripts/declare-intent.sh WP-1"
        self.assertEqual(self.check("codex", self.shell(chained))["basis"], "identity_override")

    def test_inbox_answer_dated_in_the_future_is_ignored(self):
        self.codex_wp("none")
        path = os.path.join(self.runtime, f"agent-admission-inbox-{CODEX_ID}-WP-592.json")
        with open(path, "w", encoding="utf-8") as f:
            json.dump({"at": 9999999999, "failed": ""}, f)
        self.check("codex", write_call(CODEX_ID))
        self.assertEqual(self.inbox_mock.call_count, 1)

    def test_log_skips_leading_assignments_and_keeps_wp_of_a_failed_check(self):
        self.check("codex", self.shell("TOKEN=private-value /usr/bin/touch /srv/x"))
        self.assertEqual(self.log()[0]["program"], "touch")
        self.assertNotIn("private-value", json.dumps(self.log()))
        self.codex_wp("none")
        self.inbox_mock.side_effect = OSError("network down")
        self.check("codex", write_call(CODEX_ID))
        self.assertEqual((self.log()[-1]["outcome"], self.log()[-1]["wp"]), ("check_failed", "WP-592"))

    def test_request_id_command_from_the_hint_passes_without_session(self):
        result = self.check("kimi", self.shell(aa.REQUEST_ID_COMMAND, KIMI_ID))
        self.assertEqual((result["outcome"], result["basis"]), ("allow", "read"))

    def test_inbox_answer_is_reused_but_a_refusal_is_asked_again(self):
        self.codex_wp("none")
        for _ in range(3):
            self.assertEqual(self.check("codex", write_call(CODEX_ID))["outcome"], "allow")
        self.assertEqual(self.inbox_mock.call_count, 1)
        os.remove(os.path.join(self.runtime, f"agent-admission-inbox-{CODEX_ID}-WP-592.json"))
        self.inbox_mock.return_value = {"decision": "deny", "basis": "new_entries",
                                        "message": "bash x open --agent claude-code"}
        for _ in range(2):
            result = self.check("codex", write_call(CODEX_ID))
        self.assertEqual(self.inbox_mock.call_count, 3)
        self.assertEqual(result["message"], "bash x open --agent codex")

    def test_failed_inbox_read_is_not_repeated_within_a_minute(self):
        self.codex_wp("none")
        self.inbox_mock.side_effect = OSError("network down")
        first, second = [self.check("codex", write_call(CODEX_ID)) for _ in range(2)]
        self.assertEqual((first["basis"], second["basis"]), ("OSError", "RecentFailure"))
        self.assertEqual(self.inbox_mock.call_count, 1)

    def test_log_keeps_the_program_name_not_the_arguments(self):
        self.check("codex", self.shell("/usr/bin/touch /srv/private-name"))
        self.assertEqual(self.log()[0]["program"], "touch")
        self.assertNotIn("private-name", json.dumps(self.log()))

    def test_shell_gate_denies_only_while_enforced_and_only_for_other_agents(self):
        hooks = os.path.join(self.root, ".claude", "hooks")
        shutil.copytree(LIB, os.path.join(hooks, "lib"))
        shutil.copy(os.path.join(LIB, "..", "agent-admission-gate.sh"), hooks)

        def gate(agent):
            env = {"PATH": os.environ["PATH"], "HOME": self.root, "IWE_AGENT": agent}
            return subprocess.run(["bash", os.path.join(hooks, "agent-admission-gate.sh")], env=env,
                                  input=json.dumps(write_call(CODEX_ID)), capture_output=True, text=True, check=True)

        self.assertEqual(gate("codex").stdout, "")
        open(os.path.join(self.runtime, "agent-admission-enforce-codex"), "w").close()
        denial = json.loads(gate("codex").stdout)["hookSpecificOutput"]
        self.assertEqual(denial["permissionDecision"], "deny")
        self.assertEqual(gate("claude-code").stdout, "")

    def test_card_edit_of_bound_wp_is_triage(self):
        self.codex_wp("full")
        result = self.check("codex", write_call(CODEX_ID, "/tmp/copy/inbox/WP-592/WP-592.md"))
        self.assertEqual((result["outcome"], result["basis"]), ("allow", "bookkeeping"))

    def test_bad_conversation_id_is_a_check_failure_not_a_denial(self):
        open(os.path.join(self.runtime, "agent-admission-enforce-codex"), "w").close()
        result = self.check("codex", write_call("../../etc"))
        self.assertEqual((result["outcome"], result["basis"]), ("check_failed", "no_conversation_id"))

    def test_inbox_error_is_a_check_failure_even_when_enforced(self):
        open(os.path.join(self.runtime, "agent-admission-enforce-codex"), "w").close()
        self.codex_wp("none")
        self.inbox_mock.side_effect = OSError("network down")
        result = self.check("codex", write_call(CODEX_ID))
        self.assertEqual((result["outcome"], result["basis"]), ("check_failed", "OSError"))
        self.assertEqual(self.log()[0]["outcome"], "check_failed")

    def test_slow_inbox_read_stops_at_budget(self):
        self.codex_wp("none")
        self.inbox_mock.side_effect = lambda *args, **kwargs: time.sleep(5)
        with mock.patch.dict(aa.BUDGET_SEC, {"observe": 1}):
            started = time.monotonic()
            result = self.check("codex", write_call(CODEX_ID))
        self.assertLess(time.monotonic() - started, 3)
        self.assertEqual((result["outcome"], result["basis"]), ("check_failed", "BudgetExceeded"))


class CodexInboxDeferralTest(unittest.TestCase):
    quote = "Разбор ящика РП-522 отложить"
    declared_at = "2026-12-21T10:19:00Z"

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.runtime = directory.name
        os.mkdir(os.path.join(self.runtime, "intent-declarations"))
        os.mkdir(os.path.join(self.runtime, "pilot-witness"))

    def declare(self, fingerprint):
        path = os.path.join(self.runtime, "intent-declarations", CODEX_ID + ".json")
        record = {
            "session_id": CODEX_ID,
            "inbox_deferral": {
                "session_id": CODEX_ID, "wp": "WP-522", "fingerprint": fingerprint,
                "quote": self.quote, "recorded_at": self.declared_at,
            },
        }
        with open(path, "w", encoding="utf-8") as f:
            json.dump(record, f)

    def prompt(self, text, timestamp, session=CODEX_ID):
        path = os.path.join(self.runtime, "pilot-witness", CODEX_ID + ".jsonl")
        with open(path, "a", encoding="utf-8") as f:
            f.write(json.dumps({"session_id": session, "ts": timestamp, "text": text}) + "\n")

    def admits(self, fingerprint):
        return aa.ia.deferral_status(
            self.runtime, CODEX_ID, "WP-522", lambda: {fingerprint}, None, prompt_witness=True,
        )[0]

    def test_recorded_deferral_survives_later_prompt_for_same_snapshot(self):
        self.prompt(self.quote, "2026-12-21T10:18:00Z")
        self.declare("original")
        self.prompt("Продолжайте", "2026-12-21T10:21:00Z")
        self.assertTrue(self.admits("original"))
        self.assertTrue(self.admits("original"))
        self.assertFalse(self.admits("new"))
        self.declare("new")
        self.assertFalse(self.admits("new"))

    def test_declaration_alone_future_prompt_or_different_conversation_never_admits(self):
        self.declare("original")
        self.assertFalse(self.admits("original"))
        self.prompt(self.quote, "2026-12-21T10:18:00Z", session=KIMI_ID)
        self.prompt(self.quote, "2026-12-21T10:20:00Z")
        self.assertFalse(self.admits("original"))

    def test_prompt_preceding_another_instruction_at_declaration_does_not_admit(self):
        self.prompt(self.quote, "2026-12-21T10:17:00Z")
        self.prompt("Разберите письма", "2026-12-21T10:18:00Z")
        self.declare("original")
        self.assertFalse(self.admits("original"))


if __name__ == "__main__":
    unittest.main()
