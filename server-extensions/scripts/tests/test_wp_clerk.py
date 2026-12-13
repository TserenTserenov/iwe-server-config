"""WP Clerk, observation slice (WP-561 Ф115, DP.ROLE.133): handoff note checks."""
import copy
import hashlib
import json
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
    "version": 1,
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
        {"id": "н2", "what": "решить по Ф72", "who": "pilot", "outcome": "pilot"},
    ],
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
        note = self.note_with(version=2)
        del note["journal"]
        result = self.refused_with(note, "нет обязательных полей: journal")
        self.assertIn("версия записки 2", result.stdout)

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
        result = self.run_clerk(GOOD_NOTE, "--log", str(self.tmp / "no-such-dir" / "log.jsonl"))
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


if __name__ == "__main__":
    unittest.main()
