#!/usr/bin/env python3
"""Tests of .claude/hooks/handoff-pilot-line-gate.py (WP-561 F115 §19).

The gate runs against a throwaway IWE root: a closed semaphore of the conversation,
its handoff note and a transcript whose last message ends with a «Дальше» line.
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
HOOK = REPO / ".claude" / "hooks" / "handoff-pilot-line-gate.py"
CONVERSATION = "conv-1"
LINE = "Дальше: вы: выбрать главный формат «Осталось» - после этого я сведу проверки"


def note(**changes):
    data = {
        "version": 2, "wp": "WP-561", "pilot_line": LINE,
        "carried": [],
        "items": [{"id": "н1", "what": "выбрать главный формат", "who": "pilot",
                   "outcome": "pilot", "in_pilot_line": True}],
    }
    data.update(changes)
    return data


class Gate(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp())
        (self.root / "scripts").mkdir()
        shutil.copy(REPO / "scripts" / "wp-clerk.py", self.root / "scripts" / "wp-clerk.py")
        shutil.copytree(REPO / "scripts" / "lib", self.root / "scripts" / "lib")
        (self.root / ".iwe-runtime" / "sessions").mkdir(parents=True)
        (self.root / "MC" / "2026-12").mkdir(parents=True)
        self.transcript = self.root / "t.jsonl"

    def tearDown(self):
        shutil.rmtree(self.root)

    def close_session(self, name="claude-code-aaa", conversation=CONVERSATION, created="2026-12-15T13:00:00Z"):
        sem = self.root / ".iwe-runtime" / "sessions" / f"{name}.open.closed"
        sem.write_text("\n".join([
            "---", f"session_id: {name}", "wp: WP-561", f"harness_session_id: {conversation}",
            f"created_at: {created}", f"orz_sessions_dir: {self.root / 'MC'}",
            f"orz_file: 2026-12/2026-12-15-WP-561-{name}.md", ""]))
        return self.root / "MC" / "2026-12" / f"2026-12-15-WP-561-{name}.handoff.json"

    def service_session(self, name="extractor-housekeeping-commit-1", conversation=CONVERSATION,
                        created="2026-12-15T13:05:00Z"):
        """A closed service semaphore of the same conversation: no WP, no journal (WP-561 F116)."""
        sem = self.root / ".iwe-runtime" / "sessions" / f"{name}.open.closed"
        sem.write_text("\n".join([
            "---", f"session_id: {name}", f"harness_session_id: {conversation}",
            f"created_at: {created}", ""]))
        return sem

    def reply(self, text):
        records = [{"type": "user", "message": {"content": "закрывай"}},
                   {"type": "assistant", "message": {"content": [{"type": "text", "text": text}]}}]
        self.transcript.write_text("\n".join(json.dumps(r, ensure_ascii=False) for r in records))

    def run_gate(self, since="2026-12-15T12:00:00Z"):
        event = {"session_id": CONVERSATION, "transcript_path": str(self.transcript), "stop_hook_active": False}
        env = {key: value for key, value in os.environ.items() if key != "IWE_HANDOFF_GATE_SINCE"}
        env["CLAUDE_PROJECT_DIR"] = str(self.root)
        if since:
            env["IWE_HANDOFF_GATE_SINCE"] = since
        result = subprocess.run([sys.executable, str(HOOK)], input=json.dumps(event), capture_output=True,
                                text=True, env=env)
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout) if result.stdout.strip() else None

    def log(self):
        path = self.root / ".iwe-runtime" / "wp-clerk" / "pilot-line.jsonl"
        return [json.loads(line) for line in path.read_text().splitlines()]

    def test_matching_line_passes_and_is_checked_once(self):
        self.close_session().write_text(json.dumps(note(), ensure_ascii=False))
        self.reply("Итог.\n\n" + LINE)
        self.assertIsNone(self.run_gate())
        self.assertEqual(self.log()[-1]["outcome"], "ok")
        self.reply("Другой ответ.\n\nДальше: вы: что-то иное")
        self.assertIsNone(self.run_gate(), "a session already checked is not checked again")

    def test_bold_and_spacing_differences_are_not_a_mismatch(self):
        self.close_session().write_text(json.dumps(note(), ensure_ascii=False))
        self.reply("**Дальше:**  вы: выбрать главный формат «Осталось» - после этого я сведу проверки")
        self.assertIsNone(self.run_gate())

    def test_different_line_blocks_with_the_recorded_one(self):
        self.close_session().write_text(json.dumps(note(), ensure_ascii=False))
        self.reply("Дальше: вы: решить, что дальше - всё сделано")
        result = self.run_gate()
        self.assertEqual(result["decision"], "block")
        self.assertIn(LINE, result["reason"])

    def test_missing_note_and_missing_pilot_line_block(self):
        self.close_session()
        self.reply(LINE)
        self.assertIn("передаточной записки нет", self.run_gate()["reason"])
        other = self.close_session(name="claude-code-bbb")
        old = note()
        del old["pilot_line"]
        other.write_text(json.dumps(old, ensure_ascii=False))
        os.utime(other.parent.parent.parent / ".iwe-runtime" / "sessions" / "claude-code-bbb.open.closed")
        self.assertIn("нет pilot_line", self.run_gate()["reason"])

    def test_pilot_move_without_pilot_item_blocks(self):
        self.close_session().write_text(json.dumps(note(items=[]), ensure_ascii=False))
        self.reply(LINE)
        self.assertIn("нет его дела", self.run_gate()["reason"])

    def test_two_blocks_then_not_saved_and_pass(self):
        self.close_session().write_text(json.dumps(note(), ensure_ascii=False))
        self.reply("Дальше: вы: другое")
        self.assertEqual(self.run_gate()["decision"], "block")
        self.assertEqual(self.run_gate()["decision"], "block")
        self.assertIsNone(self.run_gate())
        self.assertEqual(self.log()[-1]["outcome"], "not_saved")

    def test_other_conversation_and_sessions_before_rollout_are_ignored(self):
        self.close_session(conversation="conv-2")
        self.close_session(name="claude-code-old", created="2026-12-14T10:00:00Z")
        self.reply("Дальше: вы: другое")
        self.assertIsNone(self.run_gate())

    def test_line_must_end_the_reply(self):
        self.close_session().write_text(json.dumps(note(), ensure_ascii=False))
        self.reply(LINE + "\nЛибо сначала решите вопрос Б.")
        self.assertEqual(self.run_gate()["decision"], "block")

    def test_two_sessions_closed_in_one_turn_pass_on_either_line(self):
        self.close_session().write_text(json.dumps(note(), ensure_ascii=False))
        other_line = "Дальше: я: жду фоновую проверку"
        self.close_session(name="claude-code-bbb").write_text(
            json.dumps(note(pilot_line=other_line, items=[]), ensure_ascii=False))
        self.reply(other_line)
        self.assertIsNone(self.run_gate())
        self.assertEqual(sorted(r["outcome"] for r in self.log()), ["not_shown", "ok"])

    def test_broken_state_file_does_not_switch_the_check_off(self):
        self.close_session().write_text(json.dumps(note(), ensure_ascii=False))
        state = self.root / ".iwe-runtime" / "handoff-stop" / "claude-code-aaa.open.closed.json"
        state.parent.mkdir(parents=True)
        state.write_text("{half")
        self.reply("Дальше: вы: другое")
        self.assertEqual(self.run_gate()["decision"], "block")

    def test_log_keeps_the_shown_line_and_journal(self):
        self.close_session().write_text(json.dumps(note(), ensure_ascii=False))
        self.reply("Дальше: вы: другое")
        for _ in range(3):
            self.run_gate()
        last = self.log()[-1]
        self.assertEqual((last["outcome"], last["shown"]), ("not_saved", "Дальше: вы: другое"))
        self.assertEqual(last["orz_file"], "2026-12/2026-12-15-WP-561-claude-code-aaa.md")

    def test_defect_of_the_gate_lets_the_stop_pass_and_is_logged(self):
        self.close_session().write_text(json.dumps(note(), ensure_ascii=False))
        (self.root / "scripts" / "wp-clerk.py").write_text("raise RuntimeError('broken')\n")
        self.reply("Дальше: вы: другое")
        self.assertIsNone(self.run_gate())
        last = self.log()[-1]
        self.assertEqual((last["outcome"], last["conversation"]), ("gate_error", CONVERSATION))
        self.assertIn("broken", last["error"])
        self.assertEqual(last["orz_file"], "2026-12/2026-12-15-WP-561-claude-code-aaa.md",
                         "the next opening of the WP finds the failure by its journal")
        state = self.root / ".iwe-runtime" / "handoff-stop" / "claude-code-aaa.open.closed.json"
        self.assertFalse(state.exists(), "a failed check must not mark the session as checked")

    def test_defect_with_an_unwritable_journal_goes_to_stderr(self):
        self.close_session().write_text(json.dumps(note(), ensure_ascii=False))
        (self.root / "scripts" / "wp-clerk.py").write_text("raise RuntimeError('broken')\n")
        (self.root / ".iwe-runtime" / "wp-clerk" / "pilot-line.jsonl").mkdir(parents=True)  # not a file
        self.reply("Дальше: вы: другое")
        event = {"session_id": CONVERSATION, "transcript_path": str(self.transcript), "stop_hook_active": False}
        env = {**os.environ, "CLAUDE_PROJECT_DIR": str(self.root), "IWE_HANDOFF_GATE_SINCE": "2026-12-15T12:00:00Z"}
        result = subprocess.run([sys.executable, str(HOOK)], input=json.dumps(event), capture_output=True,
                                text=True, env=env, check=False)
        self.assertEqual((result.returncode, result.stdout.strip()), (0, ""))
        self.assertIn("broken", result.stderr)
        self.assertIn("запись в журнал не удалась", result.stderr)
        self.assertIn(CONVERSATION, result.stderr)

    def test_closes_before_the_second_rollout_are_not_checked_afterwards(self):
        # 15-21.12 the gate failed open; a resumed old conversation must not get a block now
        # for a line its pilot saw days ago (independent review 21.12).
        self.close_session(created="2026-12-18T09:00:00Z").write_text(json.dumps(note(), ensure_ascii=False))
        self.reply("Дальше: вы: другое")
        self.assertIsNone(self.run_gate(since=None))
        self.assertFalse((self.root / ".iwe-runtime" / "wp-clerk" / "pilot-line.jsonl").exists())
        self.close_session(name="claude-code-new", created="2026-12-21T12:30:00Z").write_text(
            json.dumps(note(), ensure_ascii=False))
        self.assertEqual(self.run_gate(since=None)["decision"], "block", "sessions after it are checked")

    def test_service_semaphore_of_the_conversation_does_not_switch_the_check_off(self):
        # Live 15-18.12 on the Mac: an extractor-housekeeping-commit-* semaphore of the same
        # conversation made note_of() raise, the gate failed open, nothing was checked or logged.
        self.close_session().write_text(json.dumps(note(), ensure_ascii=False))
        self.service_session()
        self.reply("Итог.\n\n" + LINE)
        self.assertIsNone(self.run_gate())
        self.assertEqual([(r["sem"], r["outcome"]) for r in self.log()], [("claude-code-aaa.open.closed", "ok")])

    def test_service_semaphore_does_not_hide_a_different_line(self):
        self.close_session().write_text(json.dumps(note(), ensure_ascii=False))
        self.service_session()
        self.reply("Дальше: вы: другое")
        self.assertEqual(self.run_gate()["decision"], "block")

    def test_work_session_with_housekeeping_in_its_slug_is_still_checked(self):
        # A real WP-484 session of 24.10 is named «…-wp484-land-housekeeping-alias-fix»: a name
        # filter would have skipped it; the fields (wp, journal) decide.
        self.close_session(name="claude-code-2026-10-24-09-wp484-land-housekeeping-alias-fix").write_text(
            json.dumps(note(), ensure_ascii=False))
        self.reply("Дальше: вы: другое")
        self.assertEqual(self.run_gate()["decision"], "block")

    def test_work_session_without_journal_fields_blocks_with_a_reason(self):
        sem = self.root / ".iwe-runtime" / "sessions" / "claude-code-nojournal.open.closed"
        sem.write_text("\n".join([
            "---", "session_id: nojournal", "wp: WP-561", f"harness_session_id: {CONVERSATION}",
            "created_at: 2026-12-15T13:00:00Z", ""]))
        self.reply(LINE)
        result = self.run_gate()
        self.assertEqual(result["decision"], "block")
        self.assertIn("нет журнала", result["reason"])


if __name__ == "__main__":
    unittest.main()
