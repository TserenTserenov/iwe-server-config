"""Opening message: handoff of the previous session (WP-561 F115, pilot 14.12)."""
import datetime
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

SCRIPT = Path(__file__).resolve().parents[1] / "session-open-message.py"
_spec = importlib.util.spec_from_file_location("session_open_message", SCRIPT)
som = importlib.util.module_from_spec(_spec)
sys.modules["session_open_message"] = som
_spec.loader.exec_module(som)

CARD = """---
wp: 262
title: "Тонкие клиенты"
phases:
  Ф4: in_progress
---

## Осталось

**Следующий шаг:**
- Ф13 — на маке: подтвердить выкладку и версию в журнале хода
  - продолжение строки фазы, не берётся
- РП-630 Ф5 — ответ с версией
- [ ] И-36: строка другого поля, не берётся

**Контекст для следующей сессии:** не берётся

## Журнал
"""

MONTH = datetime.date.today().strftime("%Y-%m")
TODAY = datetime.date.today().isoformat()


def journal(wp, sections):
    body = "".join(f"\n## {title}\n\n{text}\n" for title, text in sections.items())
    return f"---\ndate: {TODAY}\nwp: {wp}\nagent: claude-code\n---\n\n# Сессия\n{body}"


class CardNextStep(unittest.TestCase):
    def test_takes_phase_lines_only(self):
        self.assertEqual(
            som.card_next_step(CARD),
            (True, ["Ф13 — на маке: подтвердить выкладку и версию в журнале хода", "РП-630 Ф5 — ответ с версией"]),
        )

    def test_inline_text_after_label(self):
        card = "## Осталось\n\n**Следующий шаг:** Ф1 — одно действие\n\n**Другое:** x\n"
        self.assertEqual(som.card_next_step(card), (True, ["Ф1 — одно действие"]))

    def test_lines_without_dash_mail_lines_and_dated_label(self):
        card = ("## Осталось\n\n**Следующий шаг (уточнено 09.12):**\n"
                "Ф290 — Д-2: сверить выпуск\n- И-16 — ответить РП-73\n- Ф14 — проба\n\n**Дела:** x\n")
        self.assertEqual(som.card_next_step(card),
                         (True, ["Ф290 — Д-2: сверить выпуск", "И-16 — ответить РП-73", "Ф14 — проба"]))

    def test_label_with_unparsed_text_is_reported_as_present(self):
        card = "## Осталось\n\n**Следующий шаг:**\nсвободный текст без фазы\n"
        self.assertEqual(som.card_next_step(card), (True, []))

    def test_no_remaining_section(self):
        self.assertEqual(som.card_next_step("---\nwp: 1\n---\n\n## Журнал\n"), (False, []))


class PreviousJournal(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = self.tmp.name
        os.makedirs(os.path.join(self.root, MONTH))

    def tearDown(self):
        self.tmp.cleanup()

    def write(self, name, text, mtime):
        path = os.path.join(self.root, MONTH, name)
        with open(path, "w", encoding="utf-8") as f:
            f.write(text)
        os.utime(path, (mtime, mtime))
        return path

    def test_latest_journal_of_the_wp_with_content(self):
        self.write(f"{TODAY}-WP-262-old.md", journal("WP-262", {"Следующий шаг": "старый шаг"}), 1000)
        self.write(f"{TODAY}-WP-262-new.md", journal("WP-262", {"Ключевые решения": "ответ И-29 уточнить"}), 2000)
        self.write(f"{TODAY}-WP-999-other.md", journal("WP-999", {"Следующий шаг": "чужой"}), 3000)
        self.write(f"{TODAY}-WP-262-scaffold.md", journal("WP-262", {}), 4000)
        self.write(f"{TODAY}-WP-262-current.md", journal("WP-262", {"Следующий шаг": "текущая"}), 5000)
        relative, source, lines = som.previous_journal(self.root, "WP-262", f"{MONTH}/{TODAY}-WP-262-current.md")
        self.assertEqual(relative, f"{MONTH}/{TODAY}-WP-262-new.md")
        self.assertEqual(source, "записки нет, разделы журнала")
        self.assertEqual(lines, ["Ключевые решения: ответ И-29 уточнить"])

    def test_note_wins_and_lists_only_open_items(self):
        path = self.write(f"{TODAY}-WP-262-a.md", journal("WP-262", {"Следующий шаг": "из журнала"}), 1000)
        note = {
            "next_step": "Ф4 — проверка на маке",
            "carried": [{"id": "Д-1", "phase": "Ф4", "what": "сделанное", "outcome": "done"}],
            "items": [
                {"id": "н1", "mail": "И-29", "what": "уточнить ответ РП-589", "outcome": "pilot"},
                {"id": "н2", "phase": "Ф4", "what": "проверить отказ", "who": "agent",
                 "condition": "сессия на Маке", "outcome": "open"},
            ],
            "decisions": ["особое мнение Кодекса принято сразу"],
        }
        with open(path[: -len(".md")] + ".handoff.json", "w", encoding="utf-8") as f:
            json.dump(note, f, ensure_ascii=False)
        _, source, lines = som.previous_journal(self.root, "WP-262", "")
        self.assertEqual(source, "записка")
        self.assertEqual(lines, [
            "следующий шаг: Ф4 — проверка на маке",
            "И-29 · уточнить ответ РП-589 (ваше слово)",
            "Ф4 · проверить отказ (агент, сессия на Маке)",
            "решение: особое мнение Кодекса принято сразу",
        ])

    def test_broken_note_is_reported_not_raised(self):
        path = self.write(f"{TODAY}-WP-262-a.md", journal("WP-262", {}), 1000)
        with open(path[: -len(".md")] + ".handoff.json", "w", encoding="utf-8") as f:
            f.write("{not json")
        _, source, lines = som.previous_journal(self.root, "WP-262", "")
        self.assertEqual(source, "записка")
        self.assertEqual(lines, ["записка не прочитана (JSONDecodeError)"])

    def test_same_day_journals_ordered_by_commit_time_not_file_time(self):
        git = ["git", "-C", self.root]
        env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
               "GIT_COMMITTER_EMAIL": "t@t"}
        subprocess.run(["git", "init", "-q", self.root], check=True)
        for name, decision, stamp in (("a", "раньше", "1700000000"), ("b", "позже", "1700009999")):
            rel = f"{MONTH}/{TODAY}-WP-262-{name}.md"
            self.write(f"{TODAY}-WP-262-{name}.md", journal("WP-262", {"Ключевые решения": decision}), 1000)
            subprocess.run(git + ["add", rel], check=True)
            subprocess.run(git + ["commit", "-q", "-m", name], check=True,
                           env={**env, "GIT_COMMITTER_DATE": f"{stamp} +0000"})
        # After a checkout file times say nothing: make the older commit look newer on disk.
        os.utime(os.path.join(self.root, MONTH, f"{TODAY}-WP-262-a.md"), (9000, 9000))
        relative, _, lines = som.previous_journal(self.root, "WP-262", "")
        self.assertEqual(relative, f"{MONTH}/{TODAY}-WP-262-b.md")
        self.assertEqual(lines, ["Ключевые решения: позже"])

    def test_non_utf8_journal_of_another_wp_does_not_break_the_search(self):
        path = os.path.join(self.root, MONTH, f"{TODAY}-WP-999-bad.md")
        with open(path, "wb") as f:
            f.write(b"---\nwp: WP-999\n---\n\xff\xfe broken")
        os.utime(path, (5000, 5000))
        self.write(f"{TODAY}-WP-262-a.md", journal("WP-262", {"Следующий шаг": "шаг"}), 1000)
        relative, _, _ = som.previous_journal(self.root, "WP-262", "")
        self.assertEqual(relative, f"{MONTH}/{TODAY}-WP-262-a.md")

    def test_file_without_date_prefix_is_ignored(self):
        self.write("zzz-notes.md", journal("WP-262", {"Следующий шаг": "не журнал"}), 9000)
        self.write(f"{TODAY}-WP-262-a.md", journal("WP-262", {"Следующий шаг": "журнал"}), 1000)
        relative, _, _ = som.previous_journal(self.root, "WP-262", "")
        self.assertEqual(relative, f"{MONTH}/{TODAY}-WP-262-a.md")

    def test_empty_scaffold_newer_than_the_found_journal_is_reported(self):
        self.write(f"{TODAY}-WP-262-old.md", journal("WP-262", {"Следующий шаг": "шаг"}), 1000)
        self.write(f"{TODAY}-WP-262-new.md", journal("WP-262", {}), 2000)
        empty = []
        relative, _, _ = som.previous_journal(self.root, "WP-262", "", skipped=empty)
        self.assertEqual(relative, f"{MONTH}/{TODAY}-WP-262-old.md")
        self.assertEqual(empty, [f"{MONTH}/{TODAY}-WP-262-new.md"])

    def test_none_when_no_journal(self):
        self.assertIsNone(som.previous_journal(self.root, "WP-262", ""))


class NoteShapes(unittest.TestCase):
    """A note is written by an agent: odd field types are skipped, never raised."""

    def test_not_an_object(self):
        self.assertEqual(som.note_lines(["x"]), ["записка не разобрана: ожидался объект JSON"])

    def test_decisions_as_string_is_one_decision(self):
        self.assertEqual(som.note_lines({"decisions": "принято А"}), ["решение: принято А"])

    def test_odd_types_are_skipped(self):
        note = {"next_step": 5, "items": [{"phase": 115, "due": 20, "who": ["x"], "what": "дело", "outcome": "open"}],
                "carried": 3, "decisions": {"text": "ключ"}}
        self.assertEqual(som.note_lines(note), ["дело"])

    def test_nothing_open_says_so(self):
        self.assertEqual(som.note_lines({"items": [{"what": "x", "outcome": "done"}]}),
                         ["в записке нет открытых пунктов и следующего шага"])

    def test_defect_in_handoff_costs_one_line(self):
        opts = mock.Mock(gov="/nonexistent", wp="WP-262", sessions_dir="", journal="")
        with mock.patch.object(som, "handoff_lines", side_effect=RuntimeError("boom")):
            self.assertEqual(som.safe_handoff_lines(opts),
                             ["Передача прошлой сессии не собрана (RuntimeError): прочитай «Осталось» карточки"])


class RenderHandoff(unittest.TestCase):
    """End to end: the block the guard prints, card from origin/main of a git repo."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.gov = os.path.join(self.tmp.name, "gov")
        self.sessions = os.path.join(self.tmp.name, "sessions")
        os.makedirs(os.path.join(self.gov, "inbox", "WP-262"))
        os.makedirs(os.path.join(self.sessions, MONTH))
        with open(os.path.join(self.gov, "inbox", "WP-262", "WP-262.md"), "w", encoding="utf-8") as f:
            f.write(CARD)
        git = ["git", "-C", self.gov]
        env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
               "GIT_COMMITTER_EMAIL": "t@t"}
        subprocess.run(["git", "init", "-q", self.gov], check=True)
        subprocess.run(git + ["add", "."], check=True)
        subprocess.run(git + ["commit", "-q", "-m", "card"], check=True, env=env)
        subprocess.run(git + ["update-ref", "refs/remotes/origin/main", "HEAD"], check=True)
        with open(os.path.join(self.sessions, MONTH, f"{TODAY}-WP-262-prev.md"), "w", encoding="utf-8") as f:
            f.write(journal("WP-262", {"Ключевые решения": "вариант А"}))

    def tearDown(self):
        self.tmp.cleanup()

    def render(self, sessions_dir):
        result = subprocess.run(
            [sys.executable, str(SCRIPT), "render", "--gov", self.gov, "--wp", "WP-262", "--session-id", "s1",
             "--journal", f"{MONTH}/{TODAY}-WP-262-now.md", "--verdict", "none", "--inbox-new", "0",
             "--sessions-dir", sessions_dir],
            capture_output=True, text=True, check=True,
        )
        return result.stdout

    def test_block_carries_card_next_step_and_previous_journal(self):
        out = self.render(self.sessions)
        self.assertIn("Передача прошлой сессии — скажи пилоту, что из этого берёшь сейчас и что откладываешь:", out)
        self.assertIn("  - Ф13 — на маке: подтвердить выкладку и версию в журнале хода", out)
        self.assertIn(f"- журнал прошлой сессии {MONTH}/{TODAY}-WP-262-prev.md (записки нет, разделы журнала):", out)
        self.assertIn("  - Ключевые решения: вариант А", out)
        self.assertLess(out.index("Передача прошлой сессии"), out.index("Ритуал:"))

    def test_without_sessions_dir_says_so(self):
        self.assertIn("- журнал прошлой сессии не прочитан: папка журналов не передана", self.render(""))

    def test_empty_latest_journal_is_named_not_hidden(self):
        with open(os.path.join(self.sessions, MONTH, f"{TODAY}-WP-262-empty.md"), "w", encoding="utf-8") as f:
            f.write(journal("WP-262", {}))
        os.remove(os.path.join(self.sessions, MONTH, f"{TODAY}-WP-262-prev.md"))
        out = self.render(self.sessions)
        self.assertIn(f"- последняя сессия {MONTH}/{TODAY}-WP-262-empty.md итога не записала (журнал пустой)", out)
        self.assertIn("- журнала прошлой сессии этого РП с итогом за два месяца нет", out)


class MacOnlyWarning(unittest.TestCase):
    def lines(self, platform):
        opts = mock.Mock(gov="/nonexistent", wp="WP-262", sessions_dir="", journal="")
        with mock.patch.object(som, "git_show", return_value=CARD), mock.patch.object(som.sys, "platform", platform):
            return som.handoff_lines(opts)

    def test_warns_off_the_mac(self):
        self.assertIn("- ⚠ шаг помечен «на маке», а сессия открыта не на Маке: проверь, можно ли делать его здесь",
                      self.lines("linux"))

    def test_past_tense_journal_line_does_not_warn(self):
        with tempfile.TemporaryDirectory() as root:
            os.makedirs(os.path.join(root, MONTH))
            with open(os.path.join(root, MONTH, f"{TODAY}-WP-262-a.md"), "w", encoding="utf-8") as f:
                f.write(journal("WP-262", {"Ключевые решения": "живая проверка на Маке прошла"}))
            opts = mock.Mock(gov="/nonexistent", wp="WP-262", sessions_dir=root, journal="")
            with mock.patch.object(som, "git_show", return_value=""), \
                    mock.patch.object(som.sys, "platform", "linux"):
                lines = som.handoff_lines(opts)
        self.assertFalse([line for line in lines if line.startswith("- ⚠")])

    def test_silent_on_the_mac(self):
        self.assertFalse([line for line in self.lines("darwin") if line.startswith("- ⚠")])


if __name__ == "__main__":
    unittest.main()
