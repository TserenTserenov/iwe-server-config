"""WP Clerk, observation slice (WP-561 Ф115, DP.ROLE.133): handoff note checks."""
import copy
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "wp-clerk.py"

CARD = """---
wp: 561
title: "Test card"
phases:
  Ф114: in_progress
  Ф115: in_progress
  Ф116: done
---

# WP-561

## Осталось

**Следующий шаг:** Ф115 — форма записки

**Ближайшие дела:**
- Д-41 · Ф115 · описать форму · агент · 2026-12-14
- Д-42 · Ф115 · письмо в РП-484 · агент · 2026-12-14
- Д-43 · Ф114 · живая проверка · агент · условие: сессия на Маке

## Журнал

- 2026-12-12: Д-99 упомянуто в журнале, не в «Осталось»
"""

INBOX = """# Ящик РП-561

## И-57 · 2026-12-12 · из WP-562 · учтено
Выжимка: ПСЗ на Маке.
"""


def blob_oid(text: str) -> str:
    data = text.encode()
    return hashlib.sha1(b"blob %d\0" % len(data) + data).hexdigest()


GOOD_NOTE = {
    "version": 2,
    "wp": "WP-561",
    "session": "ba0a4fa31a94cf2d",
    "baseline": blob_oid(CARD),
    "phases": ["Ф115"],
    "journal": "Ф115: форма записки описана",
    "next_step": "Ф115 — программа в режиме наблюдения",
    "carried": [
        {"id": "Д-41", "outcome": "done", "evidence": "коммит de23a379b0"},
        {"id": "Д-42", "outcome": "dropped", "reason": "письмо ушло в И-96"},
    ],
    "items": [
        {"id": "н1", "phase": "Ф115", "what": "обещание в пак", "who": "agent", "due": "2026-12-15", "outcome": "open"},
        {"id": "н2", "what": "решить по Ф72", "who": "pilot", "outcome": "pilot", "in_pilot_line": True},
    ],
    "pilot_line": "Дальше: вы: решить по Ф72, блокировать или нет - после этого я включу блок",
    "phase_changes": [{"phase": "Ф115", "set": {"next_action": "программа в режиме наблюдения"}}],
    "mail": [{"id": "И-57", "place": "Ф110"}],
    "learned": [{"text": "проверка читает сервер до публикации", "route": "F115 раздел 9"}],
    "budget_add": "3h",
}


class ClerkRun(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        (self.tmp / "card.md").write_text(CARD)
        (self.tmp / "baseline.md").write_text(CARD)
        (self.tmp / "INBOX.md").write_text(INBOX)

    def run_clerk(self, note, *extra, baseline=True, inbox=True):
        note_path = self.tmp / "note.json"
        note_path.write_text(note if isinstance(note, str) else json.dumps(note, ensure_ascii=False))
        args = [sys.executable, str(SCRIPT), "check", "--note", str(note_path), "--card", str(self.tmp / "card.md")]
        if baseline:
            args += ["--baseline-card", str(self.tmp / "baseline.md")]
        if inbox:
            args += ["--inbox", str(self.tmp / "INBOX.md")]
        return subprocess.run(args + list(extra), capture_output=True, text=True)

    def refused_with(self, note, fragment, **kwargs):
        result = self.run_clerk(note, **kwargs)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn(fragment, result.stdout)
        return result

    def note_with(self, **changes):
        note = copy.deepcopy(GOOD_NOTE)
        note.update(changes)
        return note

    def test_complete_note_is_accepted_and_plan_printed(self):
        result = self.run_clerk(GOOD_NOTE)
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("Записка принята", result.stdout)
        self.assertIn("записал бы: в архив: Д-41, Д-42", result.stdout)
        self.assertIn("записал бы: в «Осталось»: н1, н2", result.stdout)
        self.assertNotIn("отказ:", result.stdout)

    def test_observation_never_changes_the_card(self):
        self.run_clerk(GOOD_NOTE)
        self.assertEqual((self.tmp / "card.md").read_text(), CARD)

    def test_journal_mentions_outside_ostalos_are_not_items(self):
        result = self.refused_with(self.note_with(carried=[]), "дело Д-41")
        self.assertNotIn("Д-99", result.stdout)

    def test_item_of_session_phase_left_without_outcome_is_refused(self):
        note = self.note_with(carried=GOOD_NOTE["carried"][:1])
        self.refused_with(note, "дело Д-42 из «Осталось» на открытии осталось без исхода")

    def test_items_of_other_phases_belong_to_parallel_sessions(self):
        result = self.refused_with(self.note_with(carried=[]), "дело Д-42")
        self.assertIn("дело Д-41", result.stdout)
        self.assertNotIn("Д-43", result.stdout)

    def card_without_phase_map(self):
        """The same card with no `phases:` in the header but with phase headings in the text."""
        card = CARD.replace("phases:\n  Ф114: in_progress\n  Ф115: in_progress\n  Ф116: done\n", "")
        card = card.replace("# WP-561\n", "# WP-561\n\n### Ф114 — проверка\n\n## Ф115 — Делопроизводитель\n")
        (self.tmp / "card.md").write_text(card)
        (self.tmp / "baseline.md").write_text(card)
        return card

    def test_card_without_phase_map_is_checked_against_headings_with_a_note(self):
        card = self.card_without_phase_map()
        result = self.run_clerk(self.note_with(baseline=blob_oid(card)))
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("заметка: в шапке карточки нет списка фаз: фазы сверены с заголовками карточки", result.stdout)
        self.assertNotIn("отказ:", result.stdout)

    def test_card_without_phase_map_still_refuses_a_phase_found_nowhere(self):
        card = self.card_without_phase_map()
        self.refused_with(self.note_with(baseline=blob_oid(card), phases=["Ф115", "Ф999"]),
                          "фазы Ф999 нет ни в шапке, ни в заголовках карточки")

    def test_card_without_phase_map_notes_a_phase_without_next_action(self):
        card = self.card_without_phase_map()
        result = self.run_clerk(self.note_with(baseline=blob_oid(card), phase_changes=[]))
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("фаза Ф115: статус в шапке не записан; если она открыта, нужен next_action", result.stdout)

    def test_unreadable_phase_map_falls_back_to_headings(self):
        card = self.card_without_phase_map().replace("title: \"Test card\"\n", "title: \"Test card\"\nphases:\n  f1: done\n")
        (self.tmp / "card.md").write_text(card)
        (self.tmp / "baseline.md").write_text(card)
        result = self.run_clerk(self.note_with(baseline=blob_oid(card)))
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("в шапке карточки нет списка фаз", result.stdout)

    def test_card_with_phase_map_keeps_strict_phase_check(self):
        self.refused_with(self.note_with(phases=["Ф115", "Ф999"]), "отказ: фазы Ф999 нет в шапке карточки")

    def test_item_without_phase_must_be_accounted_by_any_session(self):
        card = CARD.replace("- Д-43 · Ф114 · живая проверка", "- Д-43 · живая проверка")
        (self.tmp / "baseline.md").write_text(card)
        self.refused_with(self.note_with(baseline=blob_oid(card)), "дело Д-43 из «Осталось» на открытии осталось без исхода")

    def test_carried_unknown_item_is_refused(self):
        note = self.note_with(carried=GOOD_NOTE["carried"] + [{"id": "Д-7", "outcome": "pilot"}])
        self.refused_with(note, "carried Д-7: такого открытого дела нет")

    def test_open_item_needs_who_and_due_or_condition(self):
        items = [{"id": "н1", "what": "x", "outcome": "open"}]
        result = self.refused_with(self.note_with(items=items), "нет исполнителя (who)")
        self.assertIn("нет срока (due, ГГГГ-ММ-ДД) или условия", result.stdout)

    def test_outcome_companions_are_required(self):
        carried = [
            {"id": "Д-41", "outcome": "done"},
            {"id": "Д-42", "outcome": "dropped"},
            {"id": "Д-43", "outcome": "wait", "review": "завтра"},
        ]
        result = self.refused_with(self.note_with(carried=carried), "carried Д-41: нет свидетельства (evidence)")
        self.assertIn("carried Д-42: нет причины (reason)", result.stdout)
        self.assertIn("carried Д-43: нет даты пересмотра", result.stdout)

    def test_new_items_must_use_temporary_ids(self):
        items = [{"id": "Д-500", "what": "x", "who": "agent", "condition": "c", "outcome": "open"}]
        self.refused_with(self.note_with(items=items), "items Д-500: новый пункт помечается нN")

    def test_baseline_of_another_card_version_is_refused(self):
        self.refused_with(self.note_with(baseline="0" * 40), "записка от другой версии карточки")

    def test_open_session_phase_without_next_action_is_refused(self):
        self.refused_with(self.note_with(phase_changes=[]), "фаза Ф115 остаётся открытой (in_progress) без следующего действия")

    def test_phase_closed_by_the_note_needs_no_next_action(self):
        note = self.note_with(phase_changes=[{"phase": "Ф115", "set": {"status": "done"}}])
        self.assertEqual(self.run_clerk(note).returncode, 0)

    def test_deferred_phase_with_condition_is_accepted(self):
        note = self.note_with(phase_changes=[{"phase": "Ф115", "set": {"deferred_until": "слово пилота"}}])
        self.assertEqual(self.run_clerk(note).returncode, 0)

    def test_unknown_session_phase_is_refused(self):
        self.refused_with(self.note_with(phases=["Ф115", "Ф999"]), "фазы Ф999 нет в шапке карточки")

    def test_mail_must_exist_and_have_a_place(self):
        self.refused_with(self.note_with(mail=[{"id": "И-58", "place": "Ф110"}]), "mail И-58: такого письма нет")
        self.refused_with(self.note_with(mail=[{"id": "И-57"}]), "mail И-57: не сказано, куда положен итог")

    def test_learned_needs_route_or_explicit_no(self):
        self.refused_with(self.note_with(learned=[{"text": "x"}]), "learned: нужен список")
        self.assertEqual(self.run_clerk(self.note_with(learned="нет")).returncode, 0)

    def test_note_about_another_wp_is_refused(self):
        self.refused_with(self.note_with(wp="WP-484"), "записка про WP-484, а карточка про WP-561")

    def test_missing_fields_and_wrong_version_are_refused(self):
        note = self.note_with(version=3)
        del note["journal"]
        result = self.refused_with(note, "нет обязательных полей: journal")
        self.assertIn("версия записки 3", result.stdout)

    def test_prose_line_mentioning_cases_is_not_an_item(self):
        # Live WP-561 card 15.12: a journal line in «Осталось» mentioned «дела Д-1…Д-26» of WP-484.
        card = CARD.replace("## Осталось\n", "## Осталось\n\n**14.12, уборка РП-484** — дела Д-77…Д-90 перенесены.\n", 1)
        self.assertNotEqual(card, CARD)
        (self.tmp / "card.md").write_text(card)
        (self.tmp / "baseline.md").write_text(card)
        note = self.note_with(baseline=blob_oid(card))
        result = self.run_clerk(note)
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertNotIn("Д-77", result.stdout)

    # WP-561 F115 §19: the last «Дальше» line travels in the note (version 2).
    def test_v1_note_without_pilot_line_is_accepted_with_a_note(self):
        note = self.note_with(version=1)
        del note["pilot_line"]
        result = self.run_clerk(note)
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("записка версии 1: строки «Дальше» (pilot_line) нет", result.stdout)

    def test_v2_note_needs_pilot_line(self):
        note = self.note_with()
        del note["pilot_line"]
        self.refused_with(note, "нет обязательных полей: pilot_line")

    def test_pilot_line_is_one_dalshe_line(self):
        self.refused_with(self.note_with(pilot_line="вы: решить"), "должна начинаться с «Дальше:»")
        self.refused_with(self.note_with(pilot_line="Дальше: вы:\nрешить"), "нужна одна непустая строка «Дальше: …»")

    def test_pilot_move_needs_marked_item(self):
        note = self.note_with()
        del note["items"][1]["in_pilot_line"]
        self.refused_with(note, "в строке «Дальше» ход пилота, а в записке нет его дела")

    def test_done_work_and_agent_lines_need_no_item(self):
        for line in ("Дальше: вы: решить, что дальше - Ф115 выполнена; я предлагаю замер 20.12",
                     "Дальше: я: жду фоновую проверку, вернусь в 08:30"):
            note = self.note_with(pilot_line=line)
            del note["items"][1]["in_pilot_line"]
            result = self.run_clerk(note)
            self.assertEqual(result.returncode, 0, line + "\n" + result.stdout)

    def test_mark_only_on_pilot_items(self):
        note = self.note_with()
        note["items"][0]["in_pilot_line"] = True
        self.refused_with(note, "н1: in_pilot_line только у дела с исходом pilot")

    def test_pilot_resolved_is_list_of_texts(self):
        self.refused_with(self.note_with(pilot_resolved="Ф72"), "pilot_resolved: нужен список непустых строк")
        result = self.run_clerk(self.note_with(pilot_resolved=["решить по Ф70"]))
        self.assertEqual(result.returncode, 0, result.stdout)

    def test_multiline_next_step_is_refused(self):
        self.refused_with(self.note_with(next_step="раз\nдва"), "next_step: нужна одна непустая строка")

    def test_without_baseline_completeness_is_reported_not_checked(self):
        result = self.run_clerk(self.note_with(carried=[]), baseline=False)
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("полнота переноса не проверялась", result.stdout)

    def test_old_format_card_is_noted(self):
        old = CARD.replace("Д-41", "пункт").replace("Д-42", "пункт").replace("Д-43", "пункт")
        (self.tmp / "baseline.md").write_text(old)
        result = self.run_clerk(self.note_with(baseline=blob_oid(old), carried=[]))
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("старый формат", result.stdout)

    def test_log_line_records_the_verdict(self):
        log = self.tmp / "observe.jsonl"
        self.run_clerk(self.note_with(carried=[]), "--log", str(log))
        record = json.loads(log.read_text().splitlines()[-1])
        self.assertFalse(record["accepted"])
        self.assertEqual(record["mode"], "observe")
        self.assertTrue(any("Д-41" in line for line in record["refusals"]))

    def test_wrong_types_are_refused_not_coerced(self):
        for key, value in (("phases", "Ф115"), ("phases", []), ("carried", None), ("items", "н1"),
                           ("mail", "И-57"), ("phase_changes", None), ("deadlines", 5)):
            with self.subTest(key=key, value=value):
                result = self.run_clerk(self.note_with(**{key: value}))
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertIn(f"  отказ: {key}:", result.stdout)
                self.assertEqual(result.stderr, "")

    def test_unhashable_values_do_not_crash(self):
        items = [{"id": "н1", "what": "x", "who": "a", "condition": "c", "outcome": ["open"], "phase": ["Ф115"]}]
        note = self.note_with(items=items, phase_changes=[{"phase": ["Ф115"], "set": {}}])
        result = self.run_clerk(note)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertEqual(result.stderr, "")

    def test_heading_variants_and_crlf_are_found(self):
        for heading in ("## Осталось (актуализация 13.12)", "## Осталось  "):
            with self.subTest(heading=heading):
                card = CARD.replace("## Осталось", heading).replace("\n", "\r\n")
                (self.tmp / "baseline.md").write_text(card, newline="")
                self.refused_with(self.note_with(baseline=blob_oid(card), carried=[]), "дело Д-41")

    def test_missing_section_is_reported_separately(self):
        card = CARD.replace("## Осталось", "## Что осталось сделать")
        (self.tmp / "baseline.md").write_text(card)
        result = self.run_clerk(self.note_with(baseline=blob_oid(card), carried=[]))
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("нет раздела «Осталось»", result.stdout)

    def test_items_of_a_second_section_are_collected(self):
        card = CARD + "\n## Осталось\n\n- Д-44 · Ф115 · из второй секции\n"
        (self.tmp / "baseline.md").write_text(card)
        result = self.refused_with(self.note_with(baseline=blob_oid(card)), "дело Д-44")
        self.assertIn("разделов «Осталось»: 2", result.stdout)

    def test_phase_of_foreign_wp_reference_is_not_the_items_phase(self):
        card = CARD.replace("- Д-43 · Ф114 · живая проверка", "- Д-43 · РП-484 Ф285 · живая проверка")
        (self.tmp / "baseline.md").write_text(card)
        self.refused_with(self.note_with(baseline=blob_oid(card)), "дело Д-43")

    def test_phase_heading_assigns_items_below_it(self):
        card = CARD.replace("- Д-43 · Ф114 · живая проверка · агент · условие: сессия на Маке",
                            "### Ф114\n- Д-43 · живая проверка")
        (self.tmp / "baseline.md").write_text(card)
        self.assertEqual(self.run_clerk(self.note_with(baseline=blob_oid(card))).returncode, 0)

    def test_only_first_item_of_a_line_counts_and_struck_lines_are_closed(self):
        card = CARD.replace("- Д-42 · Ф115 · письмо в РП-484", "- ~~Д-42 · Ф115 · письмо в РП-484~~").replace(
            "- Д-41 · Ф115 · описать форму", "- Д-41 (см. Д-77) · Ф115 · описать форму")
        (self.tmp / "baseline.md").write_text(card)
        result = self.refused_with(self.note_with(baseline=blob_oid(card)), "carried Д-42: такого открытого дела нет")
        self.assertNotIn("Д-77", result.stdout)

    def test_duplicate_items_are_refused(self):
        carried = GOOD_NOTE["carried"] + [{"id": "Д-41", "outcome": "pilot"}]
        self.refused_with(self.note_with(carried=carried), "пункт Д-41 назван в записке больше одного раза")

    def test_unknown_or_parked_status_needs_attention(self):
        self.refused_with(self.note_with(phase_changes=[{"phase": "Ф115", "set": {"status": "finished"}}]),
                          "статус «finished» неизвестен")
        self.refused_with(self.note_with(phase_changes=[{"phase": "Ф115", "set": {"status": "deferred"}}]),
                          "остаётся отложенной (deferred) без следующего действия")

    def test_phase_change_outside_session_phases_is_refused(self):
        changes = GOOD_NOTE["phase_changes"] + [{"phase": "Ф114", "set": {"next_action": "x"}}]
        self.refused_with(self.note_with(phase_changes=changes), "phase_changes: фаза 'Ф114' не из фаз сессии")

    def test_deadlines_are_checked(self):
        result = self.refused_with(self.note_with(deadlines=[{"op": "explode", "date": "вчера", "phase": "Ф999"}]),
                                   "действие «explode»")
        self.assertIn("дата «вчера» не ГГГГ-ММ-ДД", result.stdout)
        self.assertIn("deadlines: фазы Ф999 нет", result.stdout)

    def test_item_links_and_budget_are_checked(self):
        items = [{"id": "н1", "what": "x", "who": "a", "condition": "c", "outcome": "open", "phase": "Ф999", "mail": "И-999"}]
        result = self.refused_with(self.note_with(items=items, budget_add="много"), "фазы Ф999 нет в шапке")
        self.assertIn("письма И-999 нет в ящике", result.stdout)
        self.assertIn("budget_add «много»", result.stdout)

    def test_compact_dates_and_blank_evidence_are_refused(self):
        items = [{"id": "н1", "what": "x", "who": "a", "due": "20261215", "outcome": "open"}]
        carried = [{"id": "Д-41", "outcome": "done", "evidence": " "}, GOOD_NOTE["carried"][1]]
        result = self.refused_with(self.note_with(items=items, carried=carried), "срок due «20261215»")
        self.assertIn("carried Д-41: нет свидетельства", result.stdout)

    def test_refused_note_prints_no_plan(self):
        result = self.refused_with(self.note_with(carried=[]), "дело Д-41")
        self.assertNotIn("записал бы", result.stdout)

    def test_unwritable_log_is_a_usage_error(self):
        result = self.run_clerk(GOOD_NOTE, "--log", str(self.tmp / "card.md" / "log.jsonl"))
        self.assertEqual(result.returncode, 2)
        self.assertIn("журнал наблюдения не записан", result.stderr)

    def test_inbox_not_in_utf8_is_a_usage_error(self):
        (self.tmp / "INBOX.md").write_bytes(b"\xff\xfe")
        result = self.run_clerk(GOOD_NOTE)
        self.assertEqual(result.returncode, 2)
        self.assertIn("не прочитать ящик", result.stderr)

    def test_unreadable_note_is_a_usage_error(self):
        result = self.run_clerk("{не json")
        self.assertEqual(result.returncode, 2)
        self.assertIn("не читается как JSON", result.stderr)

    def test_missing_card_is_a_usage_error(self):
        (self.tmp / "card.md").unlink()
        result = self.run_clerk(GOOD_NOTE)
        self.assertEqual(result.returncode, 2)
        self.assertIn("не прочитать карточку", result.stderr)


class ObserveClose(unittest.TestCase):
    """The close-time observation run: finds note, card and baseline from the semaphore, never fails."""

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.repo = self.tmp / "gov"
        card_dir = self.repo / "inbox" / "WP-561"
        card_dir.mkdir(parents=True)
        (card_dir / "WP-561.md").write_text(CARD)
        (card_dir / "INBOX.md").write_text(INBOX)
        subprocess.run(["git", "init", "-q", str(self.repo)], check=True)
        self.oid = subprocess.run(["git", "-C", str(self.repo), "hash-object", "-w", str(card_dir / "WP-561.md")],
                                  capture_output=True, text=True, check=True).stdout.strip()
        self.orz = self.tmp / "sessions" / "2026-12-13-WP-561-abc.md"
        self.orz.parent.mkdir()
        self.orz.write_text("orz")
        self.log = self.tmp / "logs" / "observe.jsonl"

    def semaphore(self, **fields):
        values = {"agent": "claude-code", "wp": "WP-561", "session_id": "s1",
                  "isolated_worktree": str(self.repo), "baseline_card_oid": self.oid, **fields}
        path = self.tmp / "sem.open"
        path.write_text("".join(f"{k}: {v}\n" for k, v in values.items()))
        return path

    def run_observe(self, sem):
        result = subprocess.run([sys.executable, str(SCRIPT), "observe-close", "--sem", str(sem), "--orz", str(self.orz),
                                 "--iwe-root", str(self.tmp), "--gov-repo", "missing", "--log", str(self.log)],
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result, json.loads(self.log.read_text().splitlines()[-1])

    def write_note(self, note):
        self.orz.with_suffix(".handoff.json").write_text(json.dumps(note, ensure_ascii=False))

    def test_missing_note_is_logged_and_close_continues(self):
        result, record = self.run_observe(self.semaphore())
        self.assertEqual(record["outcome"], "note_missing")
        self.assertTrue(record["note"].endswith("2026-12-13-WP-561-abc.handoff.json"))
        self.assertIn("передаточной записки нет", result.stderr)

    def test_complete_note_is_accepted_with_baseline_from_git(self):
        self.write_note({**GOOD_NOTE, "baseline": self.oid})
        _, record = self.run_observe(self.semaphore())
        self.assertEqual(record["outcome"], "accepted", record)
        self.assertEqual(record["wp"], "WP-561")
        self.assertNotIn("карточка на открытии не найдена", " ".join(record["notes"]))

    def test_refused_note_is_logged_with_refusals(self):
        self.write_note({**GOOD_NOTE, "baseline": self.oid, "carried": []})
        result, record = self.run_observe(self.semaphore())
        self.assertEqual(record["outcome"], "refused")
        self.assertTrue(any("Д-41" in line for line in record["refusals"]))
        self.assertIn("отказ: дело Д-41", result.stderr)

    def test_unknown_baseline_oid_is_noted(self):
        self.write_note({**GOOD_NOTE, "baseline": "0" * 40})
        _, record = self.run_observe(self.semaphore(baseline_card_oid="0" * 40))
        self.assertIn("карточка на открытии не найдена по отпечатку из отметки сессии", record["notes"])

    def test_broken_note_is_an_error_record_not_a_failure(self):
        self.orz.with_suffix(".handoff.json").write_text("{не json")
        _, record = self.run_observe(self.semaphore())
        self.assertEqual(record["outcome"], "error")
        self.assertIn("не читается как JSON", record["error"])

    def test_retried_close_with_same_outcome_is_logged_once(self):
        sem = self.semaphore(wp="")
        self.run_observe(sem)
        result, _ = self.run_observe(sem)
        self.assertEqual(len(self.log.read_text().splitlines()), 1)
        self.assertIn("повтор закрытия с тем же итогом", result.stderr)

    def test_retried_close_with_new_outcome_is_logged_again(self):
        sem = self.semaphore()
        self.run_observe(sem)
        self.write_note({**GOOD_NOTE, "baseline": self.oid})
        _, record = self.run_observe(sem)
        outcomes = [json.loads(line)["outcome"] for line in self.log.read_text().splitlines()]
        self.assertEqual(outcomes, ["note_missing", "accepted"])

    def test_outcome_returning_after_a_change_is_logged(self):
        sem = self.semaphore()
        self.run_observe(sem)
        self.write_note({**GOOD_NOTE, "baseline": self.oid})
        self.run_observe(sem)
        self.orz.with_suffix(".handoff.json").unlink()
        self.run_observe(sem)
        outcomes = [json.loads(line)["outcome"] for line in self.log.read_text().splitlines()]
        self.assertEqual(outcomes, ["note_missing", "accepted", "note_missing"])

    def test_damaged_log_lines_do_not_stop_logging(self):
        self.log.parent.mkdir(parents=True, exist_ok=True)
        self.log.write_bytes(b'[1, 2]\nnull\n"text"\n{"session": "s1", "outcome": "no_wp"\n\xff\xfe\n')
        result = subprocess.run([sys.executable, str(SCRIPT), "observe-close", "--sem", str(self.semaphore()),
                                 "--orz", str(self.orz), "--iwe-root", str(self.tmp), "--gov-repo", "missing",
                                 "--log", str(self.log)], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        last = self.log.read_bytes().decode("utf-8", errors="replace").splitlines()[-1]
        self.assertEqual(json.loads(last)["outcome"], "note_missing")

    def test_session_without_wp_is_logged(self):
        _, record = self.run_observe(self.semaphore(wp=""))
        self.assertEqual(record["outcome"], "no_wp")

    def test_missing_card_falls_back_to_governance_repo_and_is_logged(self):
        _, record = self.run_observe(self.semaphore(isolated_worktree=str(self.tmp / "gone")))
        self.assertEqual(record["outcome"], "no_card")
        self.assertIn(str(self.tmp / "missing"), record["card"])

    def test_unexpected_defect_is_logged_not_raised(self):
        self.write_note({**GOOD_NOTE, "baseline": self.oid, "deadlines": [{"op": []}]})
        result, record = self.run_observe(self.semaphore())
        self.assertEqual(record["outcome"], "refused", record)
        self.assertNotIn("Traceback", result.stderr)

    def test_governance_worktree_is_used_when_isolated_copy_is_gone(self):
        _, record = self.run_observe(self.semaphore(isolated_worktree=str(self.tmp / "gone"),
                                                     governance_worktree=str(self.repo)))
        self.assertEqual(record["outcome"], "note_missing")

    def test_missing_git_keeps_the_check_and_notes_the_baseline(self):
        self.write_note({**GOOD_NOTE, "baseline": self.oid})
        env = {**os.environ, "PATH": str(self.tmp / "empty-bin")}
        (self.tmp / "empty-bin").mkdir()
        result = subprocess.run([sys.executable, str(SCRIPT), "observe-close", "--sem", str(self.semaphore()),
                                 "--orz", str(self.orz), "--iwe-root", str(self.tmp), "--gov-repo", "missing",
                                 "--log", str(self.log)], capture_output=True, text=True, env=env)
        self.assertEqual(result.returncode, 0, result.stderr)
        record = json.loads(self.log.read_text().splitlines()[-1])
        self.assertEqual(record["outcome"], "accepted", record)
        self.assertIn("карточка на открытии не найдена по отпечатку из отметки сессии", record["notes"])



def load_clerk():
    import importlib.util
    spec = importlib.util.spec_from_file_location("wp_clerk", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


BLOCK = {"done": ["форма записки описана"], "carried": ["Д-43 живая проверка"],
         "dropped": [{"text": "письмо в РП-484", "reason": "ушло в И-96"}]}


class CloseCheck(ObserveClose):
    """Project 23.12, П1/П3/П4: the quick-close step clerk-check."""

    def run_gate(self, sem, *extra):
        result = subprocess.run([sys.executable, str(SCRIPT), "close-check", "--sem", str(sem), "--orz", str(self.orz),
                                 "--iwe-root", str(self.tmp), "--gov-repo", "missing", "--log", str(self.log),
                                 "--run-id", "RUN-1", *extra], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout)

    def test_complete_note_is_accepted_with_note_fingerprint(self):
        self.write_note({**GOOD_NOTE, "baseline": self.oid})
        record = self.run_gate(self.semaphore())
        self.assertEqual(record["transfer_status"], "accepted", record)
        note_bytes = self.orz.with_suffix(".handoff.json").read_bytes()
        self.assertEqual(record["note_sha256"], hashlib.sha256(note_bytes).hexdigest())
        self.assertIsNone(record["error"])
        self.assertEqual(json.loads(self.log.read_text().splitlines()[-1])["mode"], "close-check")

    def test_missing_note_refuses_and_names_the_expected_path(self):
        record = self.run_gate(self.semaphore())
        self.assertEqual(record["transfer_status"], "refused")
        self.assertIn(str(self.orz.with_suffix(".handoff.json")), record["refusals"][0])

    def test_session_without_wp_is_not_applicable(self):
        for value in ("", "none"):
            with self.subTest(wp=value):
                self.assertEqual(self.run_gate(self.semaphore(wp=value))["transfer_status"], "not_applicable")

    def test_malformed_wp_or_missing_session_file_is_check_error(self):
        self.assertEqual(self.run_gate(self.semaphore(wp="РП561"))["transfer_status"], "check_error")
        self.orz.unlink()
        record = self.run_gate(self.semaphore())
        self.assertEqual(record["transfer_status"], "check_error")
        self.assertIn("файла итогов", record["error"])

    def test_unparsable_note_is_a_refusal_to_correct(self):
        for text in ("{не json", "[1, 2]"):
            with self.subTest(text=text):
                self.orz.with_suffix(".handoff.json").write_text(text)
                record = self.run_gate(self.semaphore())
                self.assertEqual(record["transfer_status"], "refused")
                self.assertIn("не читается", record["refusals"][0])

    def test_unreadable_semaphore_is_check_error_not_a_crash(self):
        record = self.run_gate(self.tmp / "absent.open")
        self.assertEqual(record["transfer_status"], "check_error")
        self.assertTrue(record["error"])

    def test_mail_and_phase_refusals_are_observations_only(self):
        self.write_note({**GOOD_NOTE, "baseline": self.oid, "mail": [{"id": "И-99", "place": "Ф110"}],
                         "phases": ["Ф115", "Ф999"]})
        record = self.run_gate(self.semaphore())
        self.assertEqual(record["transfer_status"], "accepted", record)
        text = " ".join(record["observations"])
        self.assertIn("И-99", text)
        self.assertIn("Ф999", text)

    def test_transfer_refusal_wins_and_mail_stays_an_observation(self):
        self.write_note({**GOOD_NOTE, "baseline": self.oid, "carried": [], "mail": [{"id": "И-99", "place": "Ф110"}]})
        record = self.run_gate(self.semaphore())
        self.assertEqual(record["transfer_status"], "refused")
        self.assertTrue(any("Д-41" in line for line in record["refusals"]))
        self.assertFalse(any("И-99" in line for line in record["refusals"]))
        self.assertTrue(any("И-99" in line for line in record["observations"]))

    def test_unknown_baseline_is_an_observation_and_allows_null_carried(self):
        self.write_note({**GOOD_NOTE, "baseline": self.oid, "carried": None})
        record = self.run_gate(self.semaphore(baseline_card_oid="0" * 40))
        self.assertEqual(record["transfer_status"], "accepted", record)
        self.assertTrue(record["observations"][0].startswith("baseline_unavailable"))

    def test_null_carried_with_available_baseline_refuses(self):
        self.write_note({**GOOD_NOTE, "baseline": self.oid, "carried": None})
        record = self.run_gate(self.semaphore())
        self.assertEqual(record["transfer_status"], "refused")
        self.assertTrue(any("carried: null" in line for line in record["refusals"]))

    def test_baseline_comes_from_oid_not_from_the_moved_current_card(self):
        # Д-44 appeared after the session opened: it is not demanded, and cannot be "carried".
        card = self.repo / "inbox" / "WP-561" / "WP-561.md"
        card.write_text(CARD.replace("## Журнал", "- Д-44 · Ф115 · новое после открытия · агент · 2026-12-20\n\n## Журнал"))
        self.write_note({**GOOD_NOTE, "baseline": self.oid})
        self.assertEqual(self.run_gate(self.semaphore())["transfer_status"], "accepted")
        carried = GOOD_NOTE["carried"] + [{"id": "Д-44", "outcome": "done", "evidence": "x"}]
        self.write_note({**GOOD_NOTE, "baseline": self.oid, "carried": carried})
        record = self.run_gate(self.semaphore())
        self.assertEqual(record["transfer_status"], "refused")
        self.assertTrue(any("Д-44" in line for line in record["refusals"]))

    def test_substituted_copy_beside_semaphore_is_ignored(self):
        sem = self.semaphore()
        Path(str(sem) + ".baseline-card").write_text(CARD.replace("Д-42", "Д-77"))
        self.write_note({**GOOD_NOTE, "baseline": self.oid})
        self.assertEqual(self.run_gate(sem)["transfer_status"], "accepted")

    def test_matching_copy_beside_semaphore_is_used_without_git_object(self):
        sem = self.semaphore(isolated_worktree=str(self.tmp / "nogit"))
        (self.tmp / "nogit" / "inbox" / "WP-561").mkdir(parents=True)
        (self.tmp / "nogit" / "inbox" / "WP-561" / "WP-561.md").write_text(CARD)
        Path(str(sem) + ".baseline-card").write_text(CARD)
        self.write_note({**GOOD_NOTE, "baseline": self.oid, "carried": []})
        record = self.run_gate(sem)
        self.assertEqual(record["transfer_status"], "refused")  # completeness checked against the copy
        self.assertFalse(any(o.startswith("baseline_unavailable") for o in record["observations"]))

    def write_transcript(self, *messages):
        path = self.tmp / "transcript.jsonl"
        path.write_text("".join(json.dumps({"type": "assistant", "timestamp": ts,
                                            "message": {"content": [{"type": "text", "text": text}]}}) + "\n"
                                for ts, text in messages))
        return path

    def write_witness(self, *replies, name="witness.jsonl"):
        path = self.tmp / name
        path.write_text("".join(json.dumps({"ts": ts, "text": text}, ensure_ascii=False) + "\n" for ts, text in replies))
        return path

    def test_confirmation_is_computed_from_transcript_and_witness(self):
        clerk = load_clerk()
        short = clerk.summary_fingerprint(BLOCK)[:12]
        self.write_note({**GOOD_NOTE, "baseline": self.oid, "summary_block": BLOCK, "pilot_confirmed": False})
        transcript = self.write_transcript(("2026-12-23T10:00:00.000Z", f"Итог и перенос …\nОтпечаток итога: {short}"))
        before = self.write_witness(("2026-12-23T09:59:00Z", "ПСЗ"), name="active.jsonl")
        after = self.write_witness(("2026-12-23T10:01:00Z", "да, закрывай"), name="consumed.jsonl")
        record = self.run_gate(self.semaphore(), "--transcript", str(transcript), "--witness", str(before),
                               "--witness", str(after))
        self.assertTrue(record["pilot_confirmed"], record)
        self.assertEqual(record["reason"], "confirmed")

    def test_note_claim_of_confirmation_is_ignored_without_witness(self):
        self.write_note({**GOOD_NOTE, "baseline": self.oid, "summary_block": BLOCK, "pilot_confirmed": True})
        record = self.run_gate(self.semaphore())
        self.assertFalse(record["pilot_confirmed"])
        self.assertEqual(record["reason"], "no_witness")


class Confirmation(unittest.TestCase):
    """П4: the pilot confirms the shown block, computed from machine records only."""

    @classmethod
    def setUpClass(cls):
        cls.clerk = load_clerk()

    def at(self, text):
        return self.clerk.parse_time(text)

    def shown(self, block, when="2026-12-23T10:00:00Z"):
        return [(self.at(when), "Отпечаток итога: " + self.clerk.summary_fingerprint(block)[:12])]

    def test_fingerprint_ignores_key_order_and_sees_any_text_change(self):
        reordered = {"dropped": BLOCK["dropped"], "carried": BLOCK["carried"], "done": BLOCK["done"]}
        self.assertEqual(self.clerk.summary_fingerprint(BLOCK), self.clerk.summary_fingerprint(reordered))
        for key in ("done", "carried"):
            changed = {**BLOCK, key: BLOCK[key] + ["ещё"]}
            self.assertNotEqual(self.clerk.summary_fingerprint(BLOCK), self.clerk.summary_fingerprint(changed))
        reason = {**BLOCK, "dropped": [{"text": "письмо в РП-484", "reason": "другая"}]}
        self.assertNotEqual(self.clerk.summary_fingerprint(BLOCK), self.clerk.summary_fingerprint(reason))

    def test_fingerprint_command_prints_the_line_the_check_looks_for(self):
        path = Path(tempfile.mkdtemp()) / "note.json"
        path.write_text(json.dumps({"summary_block": BLOCK}, ensure_ascii=False))
        result = subprocess.run([sys.executable, str(SCRIPT), "fingerprint", "--note", str(path)],
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        line = result.stdout.strip()
        self.assertEqual(line, "Отпечаток итога: " + self.clerk.summary_fingerprint(BLOCK)[:12])
        replies = [(self.at("2026-12-23T10:01:00Z"), "да")]
        self.assertTrue(self.clerk.pilot_confirmation(BLOCK, [(self.at("2026-12-23T10:00:00Z"), line)],
                                                      replies)["pilot_confirmed"])
        path.write_text(json.dumps({"summary_block": {"done": []}}))
        broken = subprocess.run([sys.executable, str(SCRIPT), "fingerprint", "--note", str(path)],
                                capture_output=True, text=True)
        self.assertEqual(broken.returncode, 2)

    def test_affirmative_replies(self):
        for text in ("ПСЗ", "сз.", "Да, закрывай!", "ок", "всё", "Согласен", "Да. Закрывай.", "да — закрывай",
                     "закрывай сессию", "да, все верно, давай, закрывай"):
            with self.subTest(text=text):
                self.assertTrue(self.clerk.is_affirmative(text))
        for text in ("не закрывай", "да, но поправь Д-43", "закрывай?", "нет", "", "сделай ещё РП-484",
                     "да нет", "всё не так", "верно?", "да\nно поправь"):
            with self.subTest(text=text):
                self.assertFalse(self.clerk.is_affirmative(text))

    def confirm(self, replies, messages=None, block=BLOCK):
        replies = [(self.at(ts), text) for ts, text in replies] if replies is not None else None
        return self.clerk.pilot_confirmation(block, self.shown(BLOCK) if messages is None else messages, replies)

    def test_reply_only_before_the_showing_does_not_confirm(self):
        result = self.confirm([("2026-12-23T09:00:00Z", "ПСЗ")])
        self.assertEqual((result["pilot_confirmed"], result["reason"]), (False, "no_reply_after_show"))

    def test_first_reply_after_the_showing_decides(self):
        self.assertTrue(self.confirm([("2026-12-23T10:05:00Z", "СЗ")])["pilot_confirmed"])
        result = self.confirm([("2026-12-23T10:05:00Z", "нет, поправь"), ("2026-12-23T10:06:00Z", "да")])
        self.assertEqual((result["pilot_confirmed"], result["reason"]), (False, "not_affirmative"))

    def test_reply_at_the_same_second_as_the_showing_does_not_count(self):
        result = self.confirm([("2026-12-23T10:00:00Z", "да")])
        self.assertEqual(result["reason"], "no_reply_after_show")

    def test_machine_messages_are_not_replies(self):
        path = Path(tempfile.mkdtemp()) / "w.jsonl"
        path.write_text(json.dumps({"ts": "2026-12-23T10:01:00Z", "text": "<task-notification>done"}) + "\n"
                        + json.dumps({"ts": "2026-12-23T10:02:00Z", "text": "да"}, ensure_ascii=False) + "\n")
        replies = self.clerk.read_witness([str(path)])
        self.assertEqual([t for _, t in replies], ["да"])

    def test_block_changed_after_the_showing(self):
        changed = {**BLOCK, "done": ["другое"]}
        result = self.confirm([("2026-12-23T10:05:00Z", "да")], block=changed)
        self.assertEqual((result["pilot_confirmed"], result["reason"]), (False, "block_changed"))

    def test_markdown_around_the_fingerprint_line_still_counts(self):
        short = self.clerk.summary_fingerprint(BLOCK)[:12]
        for text in (f"**Отпечаток итога:** {short}", f"Отпечаток итога: `{short}`", f"_Отпечаток итога:_ `{short}`"):
            with self.subTest(text=text):
                messages = [(self.at("2026-12-23T10:00:00Z"), text)]
                self.assertTrue(self.confirm([("2026-12-23T10:05:00Z", "да")], messages=messages)["pilot_confirmed"])

    def test_showing_the_same_block_again_keeps_the_confirmation(self):
        messages = self.shown(BLOCK, "2026-12-23T10:00:00Z") + self.shown(BLOCK, "2026-12-23T10:10:00Z")
        result = self.confirm([("2026-12-23T10:05:00Z", "закрывай")], messages=messages)
        self.assertEqual((result["pilot_confirmed"], result["shown_at"]), (True, "2026-12-23T10:00:00+00:00"))

    def test_question_then_the_same_block_again_then_yes_confirms(self):
        messages = self.shown(BLOCK, "2026-12-23T10:00:00Z") + self.shown(BLOCK, "2026-12-23T10:10:00Z")
        replies = [("2026-12-23T10:05:00Z", "а что с письмами?"), ("2026-12-23T10:12:00Z", "да")]
        result = self.confirm(replies, messages=messages)
        self.assertEqual((result["pilot_confirmed"], result["shown_at"]), (True, "2026-12-23T10:10:00+00:00"))

    def test_latest_showing_counts(self):
        changed = {**BLOCK, "done": ["другое"]}
        messages = self.shown(BLOCK, "2026-12-23T10:00:00Z") + self.shown(changed, "2026-12-23T10:10:00Z")
        result = self.confirm([("2026-12-23T10:05:00Z", "да")], messages=messages)
        self.assertEqual(result["reason"], "block_changed")

    def test_no_transcript_or_no_witness_means_no_witness(self):
        self.assertEqual(self.clerk.pilot_confirmation(BLOCK, None, [])["reason"], "no_witness")
        self.assertEqual(self.confirm(None)["reason"], "no_witness")

    def test_not_shown_and_malformed_block(self):
        self.assertEqual(self.confirm([("2026-12-23T10:05:00Z", "да")], messages=[])["reason"], "not_shown")
        self.assertEqual(self.clerk.pilot_confirmation({"done": []}, [], [])["reason"], "no_block")


class Skeleton(ObserveClose):
    """П3: the note skeleton from the card at session open."""

    def run_skeleton(self, sem, *phases):
        args = [sys.executable, str(SCRIPT), "skeleton", "--sem", str(sem), "--iwe-root", str(self.tmp),
                "--gov-repo", "missing"]
        if phases:
            args += ["--phases", *phases]
        return subprocess.run(args, capture_output=True, text=True)

    def test_without_phases_is_a_usage_error(self):
        result = self.run_skeleton(self.semaphore())
        self.assertEqual(result.returncode, 2)
        self.assertIn("--phases", result.stderr)

    def test_carried_lists_own_cases_of_the_card_at_open(self):
        card = self.repo / "inbox" / "WP-561" / "WP-561.md"
        card.write_text(CARD.replace("## Журнал", "- Д-44 · Ф115 · новое после открытия · агент · 2026-12-20\n\n## Журнал"))
        result = self.run_skeleton(self.semaphore(), "Ф115")
        self.assertEqual(result.returncode, 0, result.stderr)
        note = json.loads(result.stdout)
        self.assertEqual([x["id"] for x in note["carried"]], ["Д-41", "Д-42"])
        self.assertTrue(all(x["outcome"] == "?" for x in note["carried"]))
        self.assertEqual(note["items"], [])
        self.assertEqual(note["baseline"], self.oid)

    def test_unavailable_baseline_gives_null_carried(self):
        note = json.loads(self.run_skeleton(self.semaphore(baseline_card_oid="0" * 40), "Ф115").stdout)
        self.assertIsNone(note["carried"])
        self.assertEqual(note["baseline_error"], "unavailable")

    def test_mail_is_only_what_this_session_recorded(self):
        inbox = self.repo / "inbox" / "WP-561" / "INBOX.md"
        inbox.write_text(INBOX + "\n## И-58 · 2026-12-23 · из WP-484 · учтено\nУчтено: session=s1; Ф110\n"
                         "\n## И-59 · 2026-12-23 · из WP-484 · учтено\nУчтено: session=s10; Ф110\n")
        note = json.loads(self.run_skeleton(self.semaphore(), "Ф115").stdout)
        self.assertEqual(note["mail"], [{"id": "И-58", "place": "?"}])


if __name__ == "__main__":
    unittest.main()
