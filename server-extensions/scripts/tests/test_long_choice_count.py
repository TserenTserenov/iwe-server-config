#!/usr/bin/env python3
"""Long-choice count (AR.351, WP-592 И-42) on synthetic conversations of Claude, Codex and Kimi.

The log shapes follow the real files of 21.12.2026: Claude transcripts (entrypoint, queued_command
attachments, compact summaries, AskUserQuestion results), Codex rollouts (first session_meta decides,
forked subagents replay the parent's record), Kimi Code wire.jsonl (pilot text in turn.prompt, agent
text in context.append_loop_event content.part).
"""

import datetime as dt
import importlib.util
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("long_choice", ROOT / "scripts/long_choice_count.py")
lc = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = lc  # dataclasses look the module up here
spec.loader.exec_module(lc)

T0 = dt.datetime(2026, 12, 20, 10, 0)
SINCE = dt.datetime(2026, 12, 20, 0, 0)
RECOMMEND = "Сравнил три способа хранения. Рекомендую вариант А: он уже собран."


def turns(*pairs, start=T0):
    return [(start + dt.timedelta(minutes=i), role, text) for i, (role, text) in enumerate(pairs)]


def write_jsonl(path, entries, raw_lines=()):
    path.parent.mkdir(parents=True, exist_ok=True)
    body = "".join(json.dumps(e, ensure_ascii=False) + "\n" for e in entries) + "".join(raw_lines)
    path.write_text(body, encoding="utf-8")


def iso(minute):
    return (T0 + dt.timedelta(minutes=minute)).strftime("%Y-%m-%dT%H:%M:%SZ")


def epoch_ms(minute):
    return int((T0 + dt.timedelta(minutes=minute)).replace(tzinfo=dt.timezone.utc).timestamp() * 1000)


class Classify(unittest.TestCase):
    def test_word_boundaries(self):
        self.assertEqual(lc.classify("система может падать при нагрузке"), "other")
        self.assertEqual(lc.classify("это не только про хранение"), "other")
        self.assertEqual(lc.classify("а может сделать иначе?"), "reask")
        self.assertEqual(lc.classify("это не то, что нужно"), "objection")

    def test_dispute_wins_over_leading_yes(self):
        self.assertEqual(lc.classify("да, но почему не Б?"), "reask")
        self.assertEqual(lc.classify("да, делай"), "decision")

    def test_own_option(self):
        self.assertEqual(lc.classify("нет, делай вариант Б"), "decision")
        self.assertEqual(lc.classify("нет, а почему не делай вариант Б?"), "objection")

    def test_negated_proposal(self):
        self.assertIsNone(lc.RECOMMENDATION.search("Этот путь я не предлагаю и не рекомендую."))
        self.assertIsNotNone(lc.RECOMMENDATION.search("Предлагаю вариант А."))

    def test_original_case_phrasings(self):
        for text in ("может, FPF просто в Knowledge?", "нет", "зачем вторую учётку?", "ты уверен?", "не понял"):
            self.assertIn(lc.classify(text), ("objection", "reask"), text)

    def test_long_message_is_not_a_dispute(self):
        long_task = "а если " + "подробное описание задачи " * 40
        self.assertGreater(len(long_task), lc.MAX_DISPUTE_CHARS)
        self.assertEqual(lc.classify(long_task), "other")


class Episodes(unittest.TestCase):
    def episodes(self, *pairs, since=SINCE, start=T0):
        return lc.find_episodes("claude-code", "c1", turns(*pairs, start=start), since)

    def test_reask_then_objection_after_defence_is_one_episode(self):
        episodes, disputes = self.episodes(("agent", RECOMMEND), ("pilot", "не понял, чем А лучше Б"),
                                           ("agent", "А лучше, потому что уже собран."), ("pilot", "не согласен, Б проще"))
        self.assertEqual([(e.first, e.both_objections) for e in episodes], [("не понял, чем А лучше Б", False)])
        self.assertEqual(len(disputes), 2)

    def test_two_objections_are_flagged(self):
        episodes, _ = self.episodes(("agent", RECOMMEND), ("pilot", "не согласен"), ("pilot", "это не решит задачу"))
        self.assertEqual([e.both_objections for e in episodes], [True])

    def test_four_objections_are_one_episode(self):
        episodes, disputes = self.episodes(("agent", RECOMMEND), ("pilot", "не согласен"), ("pilot", "нет"),
                                           ("pilot", "не подходит"), ("pilot", "а почему не Б?"))
        self.assertEqual((len(episodes), len(disputes)), (1, 4))

    def test_decision_closes_the_choice(self):
        episodes, disputes = self.episodes(("agent", RECOMMEND), ("pilot", "а почему не Б?"),
                                           ("pilot", "да, берём А"), ("pilot", "а если В?"))
        self.assertEqual((episodes, len(disputes)), ([], 1))

    def test_neutral_keeps_choice(self):
        episodes, disputes = self.episodes(("agent", RECOMMEND), ("pilot", "а почему не Б?"),
                                           ("pilot", "покажи файл настроек"), ("pilot", "а если В?"),
                                           ("agent", "Защищаю А: он уже собран."), ("pilot", "не согласен"))
        self.assertEqual((len(episodes), len(disputes)), (1, 3))
        self.assertEqual(episodes[0].first, "а если В?")

    def test_disputes_without_recommendation_do_not_count(self):
        episodes, disputes = self.episodes(("agent", "Прочитал файл."), ("pilot", "а почему не Б?"), ("pilot", "не согласен"))
        self.assertEqual((episodes, disputes), ([], []))

    def test_episode_started_before_the_window_is_counted_once_inside(self):
        start = SINCE - dt.timedelta(minutes=2)
        episodes, disputes = self.episodes(("agent", RECOMMEND), ("pilot", "не согласен"), ("pilot", "а почему не Б?"),
                                           start=start)
        self.assertEqual(len(episodes), 1)
        self.assertEqual(len(disputes), 1)  # the dispute before the window is context only


class PilotText(unittest.TestCase):
    def test_service_turns_are_not_pilot_words(self):
        for text in ("# AGENTS.md instructions for /x\n<INSTRUCTIONS>", "<environment_context><cwd>/x</cwd>",
                     "<hook_prompt hook_run_id=\"stop:1\">Строка", "[SYSTEM NOTIFICATION - NOT USER INPUT]",
                     "<notification id=\"task:x\">Title: Background", "Строка «Дальше:» начинается с «я». Проверь"):
            self.assertIsNone(lc.pilot_text(text), text)

    def test_hook_block_is_removed_and_words_kept(self):
        text = "<hook_result hook_event=\"UserPromptSubmit\">\nСтиль, правило 3\n</hook_result>\nа почему не Б?"
        self.assertEqual(lc.pilot_text(text), "а почему не Б?")

    def test_codex_question_form_answer_is_a_decision(self):
        self.assertEqual(lc.classify(lc.pilot_text("<send_user_message_question_reply> [{\"a\":1}]")), "decision")


class Readers(unittest.TestCase):
    def read(self, fn, path):
        reader = lc.Reader()
        return [(role, text) for _, role, text in fn(path, SINCE, reader)], reader.unreadable

    def test_claude_headless_run_is_skipped(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "t.jsonl"
            write_jsonl(path, [{"type": "user", "entrypoint": "sdk-cli", "timestamp": iso(0),
                                "message": {"content": "а почему не Б?"}}])
            self.assertEqual(self.read(lc.claude_messages, path)[0], [])

    def test_claude_pilot_words_service_text_and_form_answers(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "t.jsonl"
            write_jsonl(path, [
                {"type": "assistant", "entrypoint": "claude-vscode", "timestamp": iso(0),
                 "message": {"content": [{"type": "text", "text": RECOMMEND}]}},
                {"type": "user", "timestamp": iso(1), "message": {"content": [{"type": "tool_result", "content": "а почему не Б?"}]}},
                {"type": "user", "timestamp": iso(2), "isSidechain": True, "message": {"content": "а почему не Б?"}},
                {"type": "user", "timestamp": iso(3), "isCompactSummary": True, "message": {"content": "This session is being continued"}},
                {"type": "attachment", "timestamp": iso(4), "attachment": {
                    "type": "queued_command", "origin": {"kind": "human"}, "humanTurn": True,
                    "prompt": [{"type": "text", "text": "не согласен"}]}},
                {"type": "attachment", "timestamp": iso(5), "attachment": {
                    "type": "queued_command", "origin": {"kind": "task-notification"}, "prompt": "<task-notification>x"}},
                {"type": "attachment", "timestamp": iso(5), "attachment": {
                    "type": "queued_command", "origin": {"kind": "peer", "from": "a1"},
                    "prompt": "<agent-message from=\"a1\">не согласен"}},
                {"type": "user", "timestamp": iso(6), "message": {"content": "<ide_opened_file>x</ide_opened_file>а если В?"}},
                {"type": "user", "timestamp": iso(6), "message": {"content": [{"type": "text", "text": "[Request interrupted by user]"}]}},
                {"type": "assistant", "timestamp": iso(7), "message": {"content": [
                    {"type": "tool_use", "id": "toolu_q1", "name": "AskUserQuestion", "input": {}}]}},
                {"type": "user", "timestamp": iso(8), "message": {"content": [
                    {"type": "tool_result", "tool_use_id": "toolu_q1", "content": "Your questions have been answered: \"Вариант\"=\"А\"."}]}},
                {"type": "user", "timestamp": iso(9), "message": {"content": [
                    {"type": "tool_result", "tool_use_id": "toolu_x", "content": "The user answered: Б"}]}},
            ])
            messages, _ = self.read(lc.claude_messages, path)
            self.assertEqual(messages, [("agent", RECOMMEND), ("pilot", "не согласен"), ("pilot", "а если В?"),
                                        ("agent", ""), ("pilot", "да"), ("pilot", "да")])

    def test_codex_exec_run_and_forked_subagent_are_skipped(self):
        def meta(source):
            return {"timestamp": iso(0), "type": "session_meta", "payload": {"source": source}}

        def msg(minute, role, text):
            return {"timestamp": iso(minute), "type": "response_item",
                    "payload": {"type": "message", "role": role, "content": [{"type": "input_text", "text": text}]}}
        with tempfile.TemporaryDirectory() as tmp:
            conversation, probe, fork = Path(tmp) / "c.jsonl", Path(tmp) / "p.jsonl", Path(tmp) / "f.jsonl"
            write_jsonl(conversation, [meta("vscode"), msg(1, "user", "# AGENTS.md instructions for /x\n<INSTRUCTIONS>"),
                                       msg(2, "assistant", RECOMMEND), msg(3, "user", "а почему не Б?")])
            write_jsonl(probe, [meta("exec"), msg(2, "user", "а почему не Б?")])
            write_jsonl(fork, [meta({"subagent": {"thread_spawn": {}}}), meta("vscode"), msg(2, "user", "а почему не Б?")])
            self.assertEqual(self.read(lc.codex_messages, conversation)[0], [("agent", RECOMMEND), ("pilot", "а почему не Б?")])
            self.assertEqual(self.read(lc.codex_messages, probe)[0], [])
            self.assertEqual(self.read(lc.codex_messages, fork)[0], [])

    def test_kimi_agent_text_is_read_from_content_parts(self):
        with tempfile.TemporaryDirectory() as tmp:
            wire = Path(tmp) / "wire.jsonl"
            write_jsonl(wire, [
                {"type": "turn.prompt", "time": epoch_ms(0), "input": [{"type": "text", "text": "сравни способы"}]},
                {"type": "context.append_loop_event", "time": epoch_ms(1),
                 "event": {"type": "content.part", "part": {"type": "think", "think": "рекомендую подумать"}}},
                {"type": "context.append_loop_event", "time": epoch_ms(2),
                 "event": {"type": "content.part", "part": {"type": "text", "text": RECOMMEND}}},
                {"type": "context.append_message", "time": epoch_ms(3),
                 "message": {"role": "user", "content": [{"type": "text", "text": "<system-reminder>x</system-reminder>"}]}},
                {"type": "turn.prompt", "time": epoch_ms(4), "origin": {"kind": "user"}, "input": [
                    {"type": "text", "text": "<hook_result hook_event=\"UserPromptSubmit\">Стиль</hook_result>\nне согласен"}]},
                {"type": "turn.prompt", "time": epoch_ms(5), "origin": {"kind": "task", "taskId": "bash-1"},
                 "input": [{"type": "text", "text": "<notification id=\"t\">done"}]},
                {"type": "turn.prompt", "time": epoch_ms(6), "origin": {"kind": "system_trigger", "name": "stop_hook"},
                 "input": [{"type": "text", "text": "Проверь строку, а почему не так?"}]},
                {"type": "turn.prompt", "time": epoch_ms(7), "origin": {"kind": "task", "taskId": "askuserquestion-1"},
                 "input": [{"type": "text", "text": "<notification>answered</notification>"}]},
            ])
            self.assertEqual(self.read(lc.kimi_messages, wire)[0],
                             [("pilot", "сравни способы"), ("agent", RECOMMEND), ("pilot", "не согласен"), ("pilot", "да")])

    def test_odd_lines_are_counted_not_fatal(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "t.jsonl"
            write_jsonl(path, [{"type": "user", "timestamp": iso(0), "message": "строка вместо объекта"},
                               {"type": "user", "timestamp": "99999999999999999999", "message": {"content": "а если В?"}}],
                        raw_lines=["null\n", "[]\n", "42\n", "{не json\n"])
            messages, unreadable = self.read(lc.claude_messages, path)
            self.assertEqual(messages, [])
            self.assertEqual(unreadable, 6)


class ReportGuard(unittest.TestCase):
    def test_guard(self):
        """A failing section 4 is printed as one line; sections 1-3 of the parity report stay."""
        spec_report = importlib.util.spec_from_file_location("parity_report", ROOT / "scripts/agent-parity-report.py")
        report = importlib.util.module_from_spec(spec_report)
        spec_report.loader.exec_module(report)

        def broken(*_args, **_kwargs):
            raise RuntimeError("журнал не читается")
        report.long_choice_count.section_lines = broken
        with tempfile.TemporaryDirectory() as tmp:
            text = report.report([tmp], 1, [tmp])
        self.assertIn("1. Строка «Дальше:»", text)
        self.assertIn("2. Изменения, допущенные", text)
        self.assertIn("4. Затяжной выбор: раздел не собран (RuntimeError: журнал не читается)", text)


class Section(unittest.TestCase):
    def test_section_counts_all_three_agents_without_quotes(self):
        with tempfile.TemporaryDirectory() as home:
            claude = Path(home) / ".claude/projects/-Users-x-IWE/c1.jsonl"
            write_jsonl(claude, [
                {"type": "assistant", "entrypoint": "claude-vscode", "timestamp": iso(0),
                 "message": {"content": [{"type": "text", "text": RECOMMEND}]}},
                {"type": "user", "timestamp": iso(1), "message": {"content": "секретная цитата: не согласен"}},
                {"type": "user", "timestamp": iso(2), "message": {"content": "а почему не Б?"}},
            ])
            stand = Path(home) / ".claude/projects/-private-tmp-stand/s1.jsonl"
            write_jsonl(stand, [{"type": "user", "timestamp": iso(1), "message": {"content": "не согласен"}}])
            kimi = Path(home) / ".kimi-code/sessions/wd_x/session_k1/agents/main/wire.jsonl"
            write_jsonl(kimi, [{"type": "turn.prompt", "time": epoch_ms(0), "input": [{"type": "text", "text": "привет"}]}])
            for path in (claude, stand, kimi):
                os.utime(path, None)
            lines = lc.section_lines([home], SINCE)
            claude_line = next(line for line in lines if line.strip().startswith("claude-code"))
            self.assertIn("бесед    1", claude_line)
            self.assertIn("эпизодов   1", claude_line)
            self.assertTrue(any(line.strip().startswith("kimi") and "бесед    1" in line for line in lines))
            self.assertFalse(any("секретная цитата" in line for line in lines))
            self.assertTrue(any("секретная цитата" in line for line in lc.section_lines([home], SINCE, quotes=True)))


if __name__ == "__main__":
    unittest.main()
