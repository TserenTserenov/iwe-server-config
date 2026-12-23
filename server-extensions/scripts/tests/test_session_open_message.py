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


UMBRELLA = """---
wp: 262
umbrella: true
agent_scope: open-only
next_step: |
  Ф4 — ждать окно с записью от РП-589

  Ф2 — разметить следующий блок, не срочно
phases:
  - id: Ф4
    status: in_progress
---

## Заметки по текущим хвостам

**Следующий шаг:**
- Ф9 — старая строка в теле, не берётся
"""


class UmbrellaNextStep(unittest.TestCase):
    """An umbrella card keeps «Следующий шаг» in the `next_step:` key (WP-262, 15.12)."""

    def test_literal_block_gives_one_item_per_line(self):
        self.assertEqual(
            som.card_next_step(UMBRELLA),
            (True, ["Ф4 — ждать окно с записью от РП-589", "Ф2 — разметить следующий блок, не срочно"]),
        )

    def test_empty_key_is_present_but_unread(self):
        self.assertEqual(som.card_next_step("---\nagent_scope: open-only\nnext_step:\nwp: 7\n---\n"), (True, []))

    def test_umbrella_without_key_falls_back_to_the_remaining_section(self):
        # Live 15.12: WP-427, WP-418, WP-364 are umbrella cards that still keep the step there.
        card = ("---\nagent_scope: open-only\nwp: 427\n---\n\n## Осталось\n\n"
                "**Следующий шаг:**\n- Ф10 — проверить итог\n")
        self.assertEqual(som.card_next_step(card), (True, ["Ф10 — проверить итог"]))

    def test_key_wins_over_a_stale_remaining_section(self):
        card = UMBRELLA.replace("## Заметки по текущим хвостам", "## Осталось")
        self.assertEqual(som.card_next_step(card)[1][0], "Ф4 — ждать окно с записью от РП-589")

    def test_ordinary_card_still_reads_the_remaining_section(self):
        card = CARD.replace("wp: 262\n", "wp: 262\nnext_step: Ф1 — ключ шапки обычной карточки\n")
        self.assertEqual(som.card_next_step(card), som.card_next_step(CARD))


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


class PilotHandoff(unittest.TestCase):
    """The last «Дальше» line and the pilot's open words across notes (WP-561 F115 §19)."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = self.tmp.name

    def tearDown(self):
        self.tmp.cleanup()

    def note(self, days_ago, name, note, mtime=1000):
        day = datetime.date.today() - datetime.timedelta(days=days_ago)
        folder = os.path.join(self.root, day.strftime("%Y-%m"))
        os.makedirs(folder, exist_ok=True)
        path = os.path.join(folder, f"{day.isoformat()}-WP-561-{name}.md")
        with open(path, "w", encoding="utf-8") as f:
            f.write(journal("WP-561", {"Главный инсайт": "x"}))
        os.utime(path, (mtime, mtime))
        with open(path[: -len(".md")] + ".handoff.json", "w", encoding="utf-8") as f:
            json.dump(note, f, ensure_ascii=False)

    def lines(self, log_path="/nonexistent/pilot-line.jsonl"):
        found = som.previous_journal(self.root, "WP-561", "")
        return som.pilot_handoff_lines(self.root, "WP-561", "", found[0] if found else None, log_path=log_path)

    def test_latest_pilot_line_is_shown_verbatim(self):
        self.note(1, "a", {"pilot_line": "Дальше: вы: старое"})
        self.note(0, "b", {"pilot_line": "Дальше: вы: выбрать главный формат"})
        self.assertEqual(self.lines()[0], "- прошлая сессия закончилась строкой: Дальше: вы: выбрать главный формат")

    def test_old_note_without_pilot_line_says_it_was_not_saved(self):
        self.note(0, "a", {"next_step": "Ф115"})
        self.assertEqual(self.lines(), ["- строка «Дальше» прошлой сессии не сохранена (записка без поля pilot_line)"])

    def test_pilot_item_not_carried_by_the_next_note_still_waits(self):
        # Live 14.12: session 4385596c put the format choice to the pilot, f0993c02 dropped it.
        self.note(1, "a", {"items": [{"what": "главный формат «Осталось»", "outcome": "pilot"}]})
        self.note(0, "b", {"pilot_line": "Дальше: вы: решить, что дальше - готово",
                           "items": [{"what": "починка тестов", "outcome": "pilot"}]})
        lines = self.lines()
        self.assertIn("- ждут вашего слова из прошлых записок (старые первыми):", lines)
        day = (datetime.date.today() - datetime.timedelta(days=1)).isoformat()
        self.assertIn(f"  - {day} · главный формат «Осталось»", lines)
        self.assertFalse(any("починка тестов" in line for line in lines), "latest note items are listed under it")

    def test_resolved_item_leaves_and_relisted_item_returns(self):
        self.note(2, "a", {"items": [{"what": "Главный  формат", "outcome": "pilot"},
                                     {"what": "тесты", "outcome": "pilot"}]})
        self.note(1, "b", {"pilot_resolved": ["главный формат", "тесты"]})
        self.note(0, "c", {"pilot_line": "Дальше: я: жду", "pilot_resolved": [],
                           "carried": [{"what": "тесты", "outcome": "pilot"}]})
        self.assertEqual(self.lines(), ["- прошлая сессия закончилась строкой: Дальше: я: жду"])
        self.note(0, "c", {"pilot_line": "Дальше: я: жду"})
        self.note(0, "d", {"pilot_line": "Дальше: я: ждём"}, mtime=2000)
        self.assertFalse(any("формат" in line for line in self.lines()))

    def test_old_latest_note_keeps_its_line_but_old_pilot_items_drop(self):
        self.note(som.PILOT_WINDOW_DAYS + 1, "a", {"pilot_line": "Дальше: вы: давнее",
                                                   "items": [{"what": "древнее", "outcome": "pilot"}]})
        self.note(som.PILOT_WINDOW_DAYS + 2, "b", {"items": [{"what": "ещё древнее", "outcome": "pilot"}]})
        self.assertEqual(self.lines(), ["- прошлая сессия закончилась строкой: Дальше: вы: давнее"])

    def test_latest_journal_without_note_is_not_replaced_by_an_older_note(self):
        self.note(1, "a", {"pilot_line": "Дальше: вы: старое"})
        day = datetime.date.today()
        path = os.path.join(self.root, day.strftime("%Y-%m"), f"{day.isoformat()}-WP-561-b.md")
        with open(path, "w", encoding="utf-8") as f:
            f.write(journal("WP-561", {"Следующий шаг": "Ф115"}))
        self.assertEqual(self.lines()[0], "- строка «Дальше» прошлой сессии не сохранена (записки нет)")

    def test_gate_gave_up_shows_what_the_pilot_saw(self):
        self.note(0, "a", {"pilot_line": "Дальше: вы: А"})
        relative = som.previous_journal(self.root, "WP-561", "")[0]
        log = os.path.join(self.root, "pilot-line.jsonl")
        with open(log, "w", encoding="utf-8") as f:
            f.write(json.dumps({"orz_file": relative, "outcome": "not_saved", "shown": "Дальше: вы: Б"},
                               ensure_ascii=False) + "\n{broken\n")
        self.assertIn("- ⚠ проверка перед остановкой не добилась совпадения: пилот видел «Дальше: вы: Б»",
                      self.lines(log_path=log))

    def test_gate_failure_is_named_until_a_later_check_passes(self):
        # WP-561 F116, 21.12: the gate's own defect was silent for six days.
        self.note(0, "a", {"pilot_line": "Дальше: вы: А"})
        relative = som.previous_journal(self.root, "WP-561", "")[0]
        log = os.path.join(self.root, "pilot-line.jsonl")
        with open(log, "w", encoding="utf-8") as f:
            f.write(json.dumps({"orz_file": relative, "outcome": "gate_error", "error": "ValueError: x"}) + "\n")
        warning = ("- ⚠ проверка перед остановкой не выполнилась (сбой самой проверки): "
                   "строка «Дальше» с запиской не сверена")
        self.assertIn(warning, self.lines(log_path=log))
        with open(log, "a", encoding="utf-8") as f:
            f.write(json.dumps({"orz_file": relative, "outcome": "ok"}) + "\n")
        self.assertNotIn(warning, self.lines(log_path=log))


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

    def test_pilot_line_opens_the_handoff_before_the_card_next_step(self):
        # WP-561 F116, 21.12: the line the pilot last saw sat second, below the card's next step.
        prev = os.path.join(self.sessions, MONTH, f"{TODAY}-WP-262-prev.handoff.json")
        with open(prev, "w", encoding="utf-8") as f:
            json.dump({"pilot_line": "Дальше: вы: выбрать вариант"}, f, ensure_ascii=False)
        lines = self.render(self.sessions).splitlines()
        header = lines.index("Передача прошлой сессии — скажи пилоту, что из этого берёшь сейчас и что откладываешь:")
        self.assertEqual(lines[header + 1], "- прошлая сессия закончилась строкой: Дальше: вы: выбрать вариант")
        self.assertLess(header + 1, lines.index("- «Следующий шаг» карточки:"))

    def test_empty_latest_journal_is_named_before_an_older_pilot_line(self):
        # Independent review 21.12: the «Дальше» line of an older session came first and the
        # warning that the latest session left nothing sat below the card's next step.
        with open(os.path.join(self.sessions, MONTH, f"{TODAY}-WP-262-prev.handoff.json"), "w",
                  encoding="utf-8") as f:
            json.dump({"pilot_line": "Дальше: вы: старое"}, f, ensure_ascii=False)
        empty = os.path.join(self.sessions, MONTH, f"{TODAY}-WP-262-empty.md")
        with open(empty, "w", encoding="utf-8") as f:
            f.write(journal("WP-262", {}))
        later = os.path.getmtime(os.path.join(self.sessions, MONTH, f"{TODAY}-WP-262-prev.md")) + 60
        os.utime(empty, (later, later))
        lines = self.render(self.sessions).splitlines()
        header = lines.index("Передача прошлой сессии — скажи пилоту, что из этого берёшь сейчас и что откладываешь:")
        self.assertEqual(lines[header + 1:header + 3], [
            f"- последняя сессия {MONTH}/{TODAY}-WP-262-empty.md итога не записала (журнал пустой)",
            "- прошлая сессия закончилась строкой: Дальше: вы: старое"])

    def test_without_sessions_dir_says_so(self):
        self.assertIn("- журнал прошлой сессии не прочитан: папка журналов не передана", self.render(""))

    def test_empty_latest_journal_is_named_not_hidden(self):
        with open(os.path.join(self.sessions, MONTH, f"{TODAY}-WP-262-empty.md"), "w", encoding="utf-8") as f:
            f.write(journal("WP-262", {}))
        os.remove(os.path.join(self.sessions, MONTH, f"{TODAY}-WP-262-prev.md"))
        out = self.render(self.sessions)
        self.assertIn(f"- последняя сессия {MONTH}/{TODAY}-WP-262-empty.md итога не записала (журнал пустой)", out)
        self.assertIn("- журнала прошлой сессии этого РП с итогом за два месяца нет", out)


class CardChanges(unittest.TestCase):
    """Phase changes since the previous session, for both shapes of `phases:`."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.gov = self.tmp.name
        self.git("init", "-q")

    def git(self, *args, date=None):
        env = dict(os.environ)
        if date:
            env.update(GIT_AUTHOR_DATE=date, GIT_COMMITTER_DATE=date)
        subprocess.run(["git", "-C", self.gov, "-c", "user.name=t", "-c", "user.email=t@t",
                        "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", *args],
                       check=True, capture_output=True, env=env)

    def publish(self, phases, date):
        card = Path(self.gov) / "inbox" / "WP-262" / "WP-262.md"
        card.parent.mkdir(parents=True, exist_ok=True)
        card.write_text(f"---\nwp: 262\n{phases}inbox: INBOX.md\n---\n", encoding="utf-8")
        self.git("add", "-A")
        self.git("commit", "-q", "--allow-empty", "-m", "card", date=date)
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")

    def changes(self):
        return som.card_changes(self.gov, "WP-262", "2026-12-13")

    def test_new_phase_in_a_list_card_is_named(self):
        listed = 'phases:\n  - id: Ф3а\n    title: "a"\n    status: done\n'
        self.publish(listed, "2026-12-12T10:00:00")
        self.publish(listed + '  - id: Ф13\n    title: "b"\n    status: pending\n', "2026-12-14T08:00:00")
        self.assertEqual(self.changes(), ["Ф13: новая (pending)"])

    def test_status_change_in_a_map_card_is_named(self):
        self.publish("phases:\n  Ф4: in_progress\n", "2026-12-12T10:00:00")
        self.publish("phases:\n  Ф4: done\n", "2026-12-14T08:00:00")
        self.assertEqual(self.changes(), ["Ф4: in_progress → done"])

    def test_same_statuses_are_reported_as_unchanged(self):
        self.publish("phases:\n  - id: Ф4\n    status: pending\n", "2026-12-12T10:00:00")
        self.assertEqual(self.changes(), ["статусы фаз с 2026-12-13 не менялись; прочитай «Осталось» карточки"])

    def test_unreadable_phase_list_is_not_called_unchanged(self):
        self.publish("phases:\n  first: something\n", "2026-12-12T10:00:00")
        [line] = self.changes()
        self.assertIn("не прочитан", line)
        self.assertNotIn("не менялись", line)

    def test_removed_phase_is_named(self):
        self.publish("phases:\n  Ф4: done\n  Ф5: pending\n", "2026-12-12T10:00:00")
        self.publish("phases:\n  Ф4: done\n", "2026-12-14T08:00:00")
        self.assertEqual(self.changes(), ["Ф5: убрана из списка"])

    def test_partly_read_list_is_not_called_unchanged(self):
        read = "phases:\n  - id: Ф4\n    status: pending\n"
        for unread in ("  - id: Ф13\n    title: no status\n",
                       "  - title: id is second\n    id: Ф13\n    status: pending\n"):
            with self.subTest(unread=unread):
                self.publish(read, "2026-12-12T10:00:00")
                self.publish(read + unread, "2026-12-14T08:00:00")
                [line] = self.changes()
                self.assertIn("не полностью (1 из 2)", line)

    def test_edited_list_with_equal_statuses_is_not_called_unchanged(self):
        nested = ("phases:\n  - id: Ф3\n    status: pending\n    acceptance:\n      status: done\n"
                  "    sub:\n      - id: Ф3.1\n        status: pending\n")
        for edit in (nested + "  - id: Ф13\n    title: no status\n",
                     nested.replace("    status: pending\n    acceptance", "    status: done\n    acceptance")):
            with self.subTest(edit=edit):
                self.publish(nested, "2026-12-12T10:00:00")
                self.publish(edit, "2026-12-14T08:00:00")
                [line] = self.changes()
                self.assertIn("список фаз в шапке правили", line)
                self.assertNotIn("не менялись", line)

    def test_card_without_a_phase_list_is_not_called_unchanged(self):
        self.publish("", "2026-12-12T10:00:00")
        [line] = self.changes()
        self.assertIn("списка фаз", line)
        self.assertNotIn("не менялись", line)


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



class UnconfirmedSummary(PilotHandoff):
    """Project 23.12, П4: a summary closed without the pilot's confirmation is shown first."""

    BLOCK = {"done": ["форма записки"], "carried": ["Д-43 живая проверка"],
             "dropped": [{"text": "письмо", "reason": "ушло в И-96"}]}

    def verdict(self, **fields):
        found = som.previous_journal(self.root, "WP-561", "")
        base = os.path.join(self.root, found[0])[: -len(".md")]
        with open(base + ".clerk.json", "w", encoding="utf-8") as f:
            json.dump({"fingerprint": som.summary_fingerprint(self.BLOCK), "summary_block": self.BLOCK, **fields},
                      f, ensure_ascii=False)
        return found[0]

    def note_with_block(self, **extra):
        self.note(0, "a", {"pilot_line": "Дальше: вы: решить", "summary_block": self.BLOCK, **extra})

    def test_unconfirmed_summary_lines_name_the_reason_and_the_block(self):
        self.note(0, "a", {"pilot_line": "Дальше: вы: решить"})
        latest = self.verdict(pilot_confirmed=False, reason="no_reply_after_show")
        lines = som.confirmation_lines(self.root, latest)
        self.assertEqual(lines[0], "- ⚠ прошлая сессия закрыта без подтверждения итога "
                                   "(после показа пилот не ответил); покажи итог пилоту:")
        self.assertIn("  - переносится: Д-43 живая проверка", lines)
        self.assertIn("  - снято: письмо — ушло в И-96", lines)

    def test_confirmed_matching_note_says_nothing(self):
        self.note_with_block()
        latest = self.verdict(pilot_confirmed=True, reason="confirmed")
        self.assertEqual(som.confirmation_lines(self.root, latest), [])

    def test_other_note_edits_keep_the_confirmation(self):
        self.note_with_block()
        latest = self.verdict(pilot_confirmed=True, reason="confirmed")
        self.note_with_block(pilot_line="Дальше: вы: исправленная строка")
        self.assertEqual(som.confirmation_lines(self.root, latest), [])

    def test_check_error_is_named(self):
        self.note_with_block()
        latest = self.verdict(pilot_confirmed=False, reason="check_error")
        self.assertIn("проверка записки в закрытии не выполнена", som.confirmation_lines(self.root, latest)[0])

    def test_block_changed_after_the_check_counts_as_unconfirmed(self):
        self.note_with_block()
        latest = self.verdict(pilot_confirmed=True, reason="confirmed")
        self.note(0, "a", {"pilot_line": "Дальше: вы: решить", "summary_block": {**self.BLOCK, "done": ["другое"]}})
        self.assertIn("блок итога изменён после проверки", som.confirmation_lines(self.root, latest)[0])

    def test_close_before_the_step_existed_says_nothing(self):
        self.note(0, "a", {"pilot_line": "Дальше: вы: решить"})
        found = som.previous_journal(self.root, "WP-561", "")
        self.assertEqual(som.confirmation_lines(self.root, found[0]), [])

    def test_unconfirmed_line_opens_the_handoff_block(self):
        self.note(0, "a", {"pilot_line": "Дальше: вы: решить"})
        self.verdict(pilot_confirmed=False, reason="not_shown")
        opts = mock.Mock(sessions_dir=self.root, wp="WP-561", journal="", gov=self.root)
        with mock.patch.object(som, "git_show", return_value=""):
            lines = som.handoff_lines(opts)
        self.assertIn("без подтверждения итога (блок не показан пилоту)", lines[1])
        pilot_line = lines.index("- прошлая сессия закончилась строкой: Дальше: вы: решить")
        self.assertEqual(lines[2:pilot_line], ["  - сделано: форма записки", "  - переносится: Д-43 живая проверка",
                                               "  - снято: письмо — ушло в И-96"])


if __name__ == "__main__":
    unittest.main()
