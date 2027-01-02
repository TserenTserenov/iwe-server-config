#!/usr/bin/env python3
"""opening_gate.py: how the four questions are joined into one refusal (WP-561 F125).

The questions themselves have their own suites: test-ritual-hard-gate-narrow.sh
(session, Ritual), test-inbox-admission-gate.sh (mailbox) and
test-open-message-observer.sh (message). Here the mailbox answer is a stub.

Run: python3 .claude/hooks/tests/test_opening_gate.py
"""
import json
import os
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

HOOKS = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(HOOKS, "lib"))
import opening_gate  # noqa: E402

CONVERSATION, GUARD_SESSION, WP = "conv-1", "guard-1", "WP-9"
RITUAL = f"> **Роль Claude:** x\n> **РП:** {WP} y\n> **Целевой переход состояния:** z"
MESSAGE = f"Изменение пойдёт по РП-9. Сессия: {GUARD_SESSION}"
MAIL_DENY = {"decision": "deny", "basis": "untriaged", "message": "РАЗБЕРИ ПОЧТУ"}
CLOSE_RUN = "python3 scripts/process-runner.py start quick-close --slug x"
MAIL_CLEAR = {"decision": "allow", "basis": "clear"}


class OpeningGateTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = tmp.name
        self.runtime = os.path.join(self.root, ".iwe-runtime")
        self.transcript = os.path.join(self.root, "t.jsonl")
        os.makedirs(os.path.join(self.runtime, "open-message"))
        os.makedirs(os.path.join(self.runtime, "sessions"))
        env = {"HOME": self.root, "IWE_ROOT": self.root, "IWE_RUNTIME_DIR": self.runtime,
               "IWE_WORKSPACE": self.root, "CLAUDE_CODE_ENTRYPOINT": "cli", "IWE_INBOX_ADMISSION_GATE": ""}
        self.start(mock.patch.dict(os.environ, env))
        self.admit = self.start(mock.patch.object(opening_gate.ia, "cmd_admit", return_value=MAIL_DENY))
        self.say("")

    def start(self, patcher):
        self.addCleanup(patcher.stop)
        return patcher.start()

    def say(self, agent_text):
        rows = [
            {"type": "user", "timestamp": "2099-01-01T00:00:00Z", "message": {"content": "сделай РП-9"}},
            {"type": "assistant", "timestamp": "2099-01-01T00:00:01Z",
             "message": {"content": [{"type": "text", "text": agent_text}]}},
        ]
        with open(self.transcript, "w", encoding="utf-8") as f:
            f.writelines(json.dumps(row, ensure_ascii=False) + "\n" for row in rows)

    def open_session(self, verdict="full"):
        mark = os.path.join(self.runtime, "sessions", f"claude-code-{GUARD_SESSION}.open")
        with open(mark, "w", encoding="utf-8") as f:
            f.write(f"agent: claude-code\nsession_id: {GUARD_SESSION}\nwp: {WP}\nopened_at: 2027-01-01T10:00:00Z\n"
                    f"harness_session_id: {CONVERSATION}\nritual_verdict: {verdict}\n")
        with open(os.path.join(self.runtime, "open-message", CONVERSATION + ".json"), "w", encoding="utf-8") as f:
            json.dump({"guard_session_id": GUARD_SESSION, "wp": WP, "message": "БЛОК СООБЩЕНИЯ",
                       "written_at": "2027-01-01T10:00:00Z"}, f)

    def age_refusal(self):
        os.utime(os.path.join(self.runtime, "open-message", GUARD_SESSION + ".denied"), (0, 0))

    def call(self, command="git commit -m x", **extra):
        gate = opening_gate.Gate({
            "session_id": CONVERSATION, "transcript_path": self.transcript, "tool_name": "Bash",
            "tool_input": {"command": command}, "cwd": self.root, **extra})
        return gate.run() or {}

    def refusal(self, **extra):
        return self.call(**extra).get("permissionDecisionReason", "")

    def log(self):
        with open(os.path.join(self.runtime, "opening-gate.log"), encoding="utf-8") as f:
            return f.read()

    def assert_parts(self, text, ritual, mail, message):
        found = ("Ритуал по WP-9" in text, "РАЗБЕРИ ПОЧТУ" in text, "БЛОК СООБЩЕНИЯ" in text)
        self.assertEqual(found, (ritual, mail, message), text)

    def test_one_refusal_lists_everything_missing(self):
        self.open_session()
        text = self.refusal()
        self.assert_parts(text, True, True, True)
        self.assertIn("не хватает шагов: 3", text)
        self.assertLess(text.index("Ритуал по"), text.index("РАЗБЕРИ ПОЧТУ"))
        self.assertIn("basis=ritual_full,untriaged,message", self.log())

    def test_refusal_shrinks_as_steps_are_done(self):
        self.open_session()
        self.say(RITUAL)
        self.assert_parts(self.refusal(), False, True, True)
        self.admit.return_value = MAIL_CLEAR
        self.assert_parts(self.refusal(), False, False, True)
        self.say(RITUAL + "\n" + MESSAGE)
        self.assertEqual(self.call(), {})

    def test_message_stays_in_the_list_while_other_steps_are_missing(self):
        self.open_session()
        self.refusal()
        self.age_refusal()
        self.assert_parts(self.refusal(), True, True, True)

    def test_message_alone_stops_once(self):
        self.open_session("none")
        self.admit.return_value = MAIL_CLEAR
        self.assert_parts(self.refusal(), False, False, True)
        self.age_refusal()
        self.assertEqual(self.call(), {})
        self.assertIn("event=message_unconfirmed", self.log())

    def test_a_long_batch_is_counted_from_the_latest_refusal(self):
        self.open_session("none")
        self.admit.return_value = MAIL_CLEAR
        now = time.time()
        for step in (0, 2, 4, 6, 8):
            denied = os.path.join(self.runtime, "open-message", GUARD_SESSION + ".denied")
            if step:
                os.utime(denied, (now - 2, now - 2))
            self.assert_parts(self.refusal(), False, False, True)
            self.assertLess(time.time() - os.stat(denied).st_mtime, 1)

    def test_triage_command_is_not_asked_about_the_mailbox(self):
        self.open_session("none")
        self.say(MESSAGE)
        for command in ("ls {a,b}", 'git -C "$W" status'):
            self.assertEqual(self.call(command), {}, command)
        self.admit.assert_not_called()

    def test_edit_of_the_own_card_passes_before_the_message(self):
        self.open_session()
        for wp, stopped in ((WP, False), ("WP-10", True)):
            card = os.path.join(self.root, "DS-my-strategy", "inbox", wp, wp + ".md")
            self.assertEqual(bool(self.refusal(tool_name="Edit", tool_input={"file_path": card})), stopped, wp)

    def run_hook(self, session=CONVERSATION, **env):
        call = {"session_id": session, "transcript_path": self.transcript, "tool_name": "Bash",
                "tool_input": {"command": "git commit -m x"}, "cwd": self.root}
        return subprocess.run(["bash", os.path.join(HOOKS, "opening-gate.sh")], input=json.dumps(call),
                              capture_output=True, text=True, env={**os.environ, **env}, check=False)

    def test_program_that_does_not_start_lets_the_call_through(self):
        self.assertIn("deny", self.run_hook().stdout)
        result = self.run_hook(IWE_INBOX_ADMISSION_PYTHON="/nonexistent/python3")
        self.assertEqual((result.returncode, result.stdout), (0, ""))
        self.assertIn("event=internal_error allowed: program failed", self.log())

    def test_unsafe_conversation_id_is_not_used_as_a_file_name(self):
        result = self.run_hook(session="../x")
        self.assertEqual((result.returncode, result.stdout), (0, ""))
        self.assertIn("session_id вне допустимых символов", self.log())

    def test_without_a_session_only_the_opening_is_asked(self):
        text = self.refusal()
        self.assertIn("открой сессию одной командой", text)
        self.assert_parts(text, False, False, False)
        self.admit.assert_not_called()

    def test_without_a_session_a_shown_ritual_leaves_the_mailbox(self):
        self.say(RITUAL)
        self.assert_parts(self.refusal(), False, True, False)

    def test_reads_pass_without_any_question(self):
        self.open_session()
        self.assertEqual(self.call("git log -3"), {})
        self.admit.assert_not_called()

    def test_failure_of_one_part_keeps_the_others(self):
        self.open_session()
        self.admit.side_effect = RuntimeError("boom")
        self.assert_parts(self.refusal(), True, False, True)
        self.assertIn("event=internal_error", self.log())
        self.assertIn("mailbox: RuntimeError: boom", self.log())

    def test_unclassified_call_is_a_change_without_the_mailbox(self):
        self.open_session()
        with mock.patch.object(opening_gate.write_call, "classify", side_effect=ValueError):
            self.assert_parts(self.refusal(), True, False, True)
        self.admit.assert_not_called()

    def test_headless_run_is_not_asked_about_the_mailbox(self):
        self.open_session()
        with mock.patch.dict(os.environ, {"CLAUDE_CODE_ENTRYPOINT": "sdk-cli"}):
            self.assert_parts(self.refusal(), True, False, True)

    def test_subagent_is_not_asked_about_the_message(self):
        self.open_session()
        self.assert_parts(self.refusal(agent_id="a1"), True, True, False)

    def test_notice_is_given_once_per_text(self):
        self.open_session("none")
        self.say(MESSAGE)
        self.admit.return_value = {**MAIL_CLEAR, "notice": "пришло письмо"}
        self.assertEqual(self.call(), {"additionalContext": "пришло письмо"})
        self.assertEqual(self.call(), {})
        self.admit.return_value = {**MAIL_CLEAR, "notice": "пришло второе"}
        self.assertEqual(self.call(), {"additionalContext": "пришло второе"})

    def test_notice_waits_for_a_call_that_passes(self):
        self.open_session("none")
        self.admit.return_value = {**MAIL_CLEAR, "notice": "пришло письмо"}
        self.assert_parts(self.refusal(), False, False, True)
        self.say(MESSAGE)
        self.assertEqual(self.call(), {"additionalContext": "пришло письмо"})

    def test_close_runner_is_not_asked(self):
        self.open_session()
        with mock.patch.dict(os.environ, {"IWE_WORKSPACE": "/r"}):
            self.assertEqual(self.call(CLOSE_RUN, cwd="/r/DS-my-strategy"), {})
        self.admit.assert_not_called()

    def test_refused_form_names_the_one_that_passes(self):
        self.open_session()
        for run in (CLOSE_RUN, "python3 scripts/process-runner.py next quick-close-x-1"):
            self.assertIn("отдельной командой", self.refusal(command=f"(cd /r && timeout 9 {run})"))
        self.assertNotIn("отдельной командой", self.refusal())


if __name__ == "__main__":
    unittest.main()
