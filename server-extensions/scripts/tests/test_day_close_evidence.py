#!/usr/bin/env python3
"""Tests for day-close-evidence.py: a day close is refused on any gap in evidence."""
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

PROGRAM = Path(__file__).resolve().parents[1] / "day-close-evidence.py"
SKILL = Path(__file__).resolve().parents[2] / ".claude/skills/day-close/SKILL.md"
DATE = "2026-12-28"
PLAN = f"archive/day-plans/DayPlan {DATE}.md"
CHECKLIST = """# Day Close

## Чеклист Day Close

- [ ] <!-- dc:slot-check before log need=slot_day_check --> Сверка дня записана
- [ ] <!-- dc:index-health before verdict skip --> Index Health Check
- [ ] <!-- dc:day-plan before file dated in=archive/day-plans/ need=Итоги --> Итоги дня записаны
- [ ] <!-- dc:video before verdict na --> Видео
- [ ] <!-- dc:delivered after delivery --> Коммит доставлен
- [ ] <!-- dc:timing before verdict info --> Тайминг шагов

Все пункты закрыты.
"""


class DayCloseEvidence(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.repo = self.root / "copy"
        self.repo.mkdir()
        self.git("init", "-q", "-b", "main")
        self.git("config", "user.email", "test@test.local")
        self.git("config", "user.name", "test")
        self.commit("## Итоги дня\nсделано три дела\n")
        self.skill = self.root / "SKILL.md"
        self.skill.write_text(CHECKLIST, encoding="utf-8")
        self.ledger = self.root / f"day/2026/12/day-{DATE}.yaml"
        self.ledger.parent.mkdir(parents=True)
        self.ledger.write_text("subtype: slot_day_check\n", encoding="utf-8")
        self.evidence = self.root / "evidence.json"
        self.data = self.init()
        self.data["verifier"] = {"agent": "haiku-r23", "run": "run-1"}
        self.data["items"] = {
            "slot-check": {"verdict": "pass", "path": str(self.ledger), "contains": "subtype: slot_day_check"},
            "index-health": {"verdict": "pass", "source": "check-index-health.py",
                             "observation": "ошибок 0, предупреждений 0 по всем каталогам"},
            "day-plan": {"verdict": "pass", "path": PLAN, "contains": "## Итоги дня"},
            "video": {"verdict": "na", "reason": "видео выключено в настройках"},
            "delivered": {"verdict": "pass"},
            "timing": {"verdict": "fail", "reason": "число начал и концов не совпало"},
        }

    def git(self, *args):
        subprocess.run(["git", "-C", str(self.repo), *args], check=True, capture_output=True)

    def commit(self, text):
        plan = self.repo / PLAN
        plan.parent.mkdir(parents=True, exist_ok=True)
        plan.write_text(text, encoding="utf-8")
        (self.repo / "README.md").write_text("Итоги другого файла", encoding="utf-8")
        self.git("add", PLAN, "README.md")
        self.git("commit", "-q", "-m", "day-close")

    def run_program(self, command, *extra):
        return subprocess.run(
            [sys.executable, str(PROGRAM), command, "--skill", str(self.skill),
             "--repo", str(self.repo), "--date", DATE, *extra],
            capture_output=True, text=True, check=False)

    def init(self):
        result = self.run_program("init", "--out", str(self.evidence))
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(self.evidence.read_text(encoding="utf-8"))

    def check(self, stage="all", delivered=True):
        self.evidence.write_text(json.dumps(self.data, ensure_ascii=False), encoding="utf-8")
        extra = ["--evidence", str(self.evidence), "--phase", stage]
        return self.run_program("check", *extra, *(["--delivery-confirmed"] if delivered else []))

    def assert_refused(self, expected, **kwargs):
        result = self.check(**kwargs)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn(expected, result.stdout)

    def assert_accepted(self, **kwargs):
        result = self.check(**kwargs)
        self.assertEqual((result.returncode, result.stderr), (0, ""), result.stdout)
        return result.stdout

    def test_complete_evidence_passes_and_info_item_only_reports(self):
        self.assertIn("справочно, не блокирует: timing", self.assert_accepted())

    def test_failure_of_28_december_is_refused(self):
        self.data["items"]["index-health"] = {"verdict": "fail", "reason": "2 ошибки остались открыты"}
        self.data["items"].pop("slot-check")
        self.data["remarks"] = [{"text": "проверка индексов не разобрана", "status": "open"}]
        result = self.check()
        self.assertEqual(result.returncode, 1)
        self.assertIn("пробелов: 3", result.stdout)
        for expected in ("index-health: не выполнено", "slot-check: нет вердикта", "замечание проверяющего открыто"):
            self.assertIn(expected, result.stdout)

    def test_untouched_template_is_refused_for_every_blocking_item(self):
        self.data = self.init()
        result = self.check()
        self.assertEqual(result.returncode, 1)
        blocking = [line for line in result.stdout.splitlines() if line.startswith("  - ") and "нет вердикта" in line]
        self.assertEqual(len(blocking), 5)
        self.assertIn("не указан проверяющий", result.stdout)

    def test_before_stage_leaves_delivery_for_later(self):
        self.data["items"].pop("delivered")
        self.assertIn("после отправки ещё 1", self.assert_accepted(stage="before", delivered=False))
        self.assert_refused("delivered: нет вердикта")

    def test_delivery_is_measured_not_declared(self):
        self.assert_refused("доставка коммита не подтверждена", delivered=False)
        self.data["items"]["delivered"] = {
            "verdict": "waived", "reason": "x", "until": "2026-12-30", "pilot_words": "закрывай"}
        self.assert_refused("доставку нельзя заменить исключением", delivered=False)

    def test_commit_after_verification_requires_a_new_one(self):
        self.commit("## Итоги дня\nдописано после сверки\n")
        self.assert_refused("появился другой коммит")

    def test_uncommitted_change_is_refused(self):
        (self.repo / "stray.txt").write_text("x", encoding="utf-8")
        self.assert_refused("незакоммиченные изменения")

    def test_changed_checklist_is_refused(self):
        self.skill.write_text(CHECKLIST.replace("Видео", "Видео дня"), encoding="utf-8")
        self.assert_refused("чек-лист изменился")

    def test_evidence_of_another_day_is_refused(self):
        self.data["close_date"] = "2026-12-27"
        self.assert_refused("собраны за 2026-12-27")

    def test_file_fragment_is_read_from_the_commit(self):
        self.data["items"]["day-plan"]["contains"] = "Итоги: пять дел"
        self.assert_refused(f"фрагмента нет в {PLAN}")
        self.data["items"]["day-plan"].update(path="README.md", contains="Итоги другого файла")
        self.assert_refused("путь должен начинаться с archive/day-plans/")

    def test_dated_file_of_another_day_is_refused(self):
        self.data["items"]["day-plan"]["path"] = "archive/day-plans/DayPlan 2026-12-27.md"
        self.assert_refused(f"не называют дату {DATE}")

    def test_fragment_may_name_the_day_instead_of_the_file(self):
        weekly = f"archive/day-plans/WeekPlan W53 {DATE}.md"
        for title, accepted in (("Итоги Пн 28.12.2026", True), ("Итоги Пн 28 декабря", True), ("Итоги Пн 28.12", True),
                                ("Итоги Вс 27.12.2026", False), ("Итоги Пн 28.12.2025", False), ("Итоги за 128.12", False)):
            (self.repo / weekly).write_text(title, encoding="utf-8")
            self.git("add", weekly)
            self.git("commit", "-q", "-m", title)
            self.data["commit"] = subprocess.run(["git", "-C", str(self.repo), "rev-parse", "HEAD"],
                                                 capture_output=True, text=True, check=True).stdout.strip()
            self.data["items"]["day-plan"].update(path=weekly, contains=title)
            if accepted:
                self.assert_accepted()
            else:
                self.assert_refused("не называют дату")

    def test_init_explains_a_damaged_file(self):
        self.evidence.write_text("{broken", encoding="utf-8")
        result = self.run_program("init", "--out", str(self.evidence))
        self.assertEqual(result.returncode, 2)
        self.assertIn("исправить его или удалить", result.stderr)

    def test_init_keeps_the_verification_of_the_same_commit_only(self):
        self.assert_accepted()
        self.assertEqual(self.init(), self.data)
        self.commit("## Итоги дня\nисправлено по замечанию\n")
        renewed = self.init()
        self.assertNotEqual(renewed["commit"], self.data["commit"])
        self.assertEqual({entry["verdict"] for entry in renewed["items"].values()}, {None})

    def test_real_checklist_is_readable(self):
        self.skill = SKILL
        self.assertGreater(len(self.init()["items"]), 30)

    def test_log_must_be_of_the_day_and_hold_the_required_event(self):
        other = self.ledger.with_name("day-2026-12-27.yaml")
        other.write_text("subtype: slot_day_check\n", encoding="utf-8")
        self.data["items"]["slot-check"]["path"] = str(other)
        self.assert_refused(f"нужен журнал дня day/2026/12/day-{DATE}.yaml")
        stray = self.root / f"day-{DATE}.yaml"
        stray.write_text("subtype: slot_day_check\n", encoding="utf-8")
        self.data["items"]["slot-check"]["path"] = str(stray)
        self.assert_refused(f"нужен журнал дня day/2026/12/day-{DATE}.yaml")
        self.data["items"]["slot-check"].update(path=str(self.ledger), contains="subtype: other")
        self.assert_refused("не содержит обязательного «slot_day_check»")

    def test_missing_log_is_refused(self):
        self.ledger.unlink()
        self.assert_refused("slot-check: не читается")

    def test_empty_judgement_is_refused(self):
        self.data["items"]["index-health"]["observation"] = "проверено"
        self.assert_refused("не сказано, что он увидел")

    def test_na_and_skip_only_where_the_checklist_allows(self):
        self.data["items"]["day-plan"] = {"verdict": "na", "reason": "не нужно"}
        self.assert_refused("ответ «na» не разрешён")
        self.data["items"]["day-plan"] = {"verdict": "skip", "reason": "x", "owner": "x", "source": "x"}
        self.assert_refused("ответ «skip» не разрешён")

    def test_skip_needs_an_owner_and_is_reported(self):
        skipped = {"verdict": "skip", "reason": "ошибки в чужих каталогах"}
        self.data["items"]["index-health"] = skipped
        self.assert_refused("пропуск без владельца")
        skipped["owner"] = "РП владельца каталога"
        self.assert_refused("пропуск без источника сбоя")
        skipped["source"] = "отчёт check-index-health.py за 28.12"
        self.assertIn("исключение: index-health", self.assert_accepted())

    def test_waiver_needs_pilot_words_reason_and_live_deadline(self):
        waiver = {"verdict": "waived", "reason": "сервис недоступен", "until": "2026-12-30"}
        self.data["items"]["slot-check"] = waiver
        self.assert_refused("исключение без полей: pilot_words")
        waiver.update(pilot_words="закрывай без сверки", until=DATE)
        self.assert_refused("срок исключения должен быть позже")
        waiver["until"] = "2026-12-30"
        self.assertIn("исключение: slot-check", self.assert_accepted())

    def test_fixed_remark_needs_evidence(self):
        self.data["remarks"] = [{"text": "нет мультипликатора", "status": "fixed"}]
        self.assert_refused("исправление без свидетельства")
        self.data["remarks"][0]["evidence"] = "строка multiplier_final в журнале дня"
        self.assert_accepted()

    def test_unknown_item_is_refused(self):
        self.data["items"]["invented"] = {"verdict": "pass"}
        self.assert_refused("invented: такого пункта в чек-листе нет")

    def test_checklist_line_without_a_code_makes_the_contract_unusable(self):
        self.skill.write_text(CHECKLIST.replace("<!-- dc:video before verdict na --> ", ""), encoding="utf-8")
        without_code = self.skill.read_text(encoding="utf-8")
        nested = CHECKLIST.replace("\nВсе пункты", "  - [ ] вложенный пункт\n\nВсе пункты")
        for text in (without_code, nested):
            self.skill.write_text(text, encoding="utf-8")
            result = self.check()
            self.assertEqual(result.returncode, 2)
            self.assertIn("пункт чек-листа без кода", result.stderr)

    def test_missing_malformed_or_duplicated_evidence_never_passes(self):
        extra = ["--evidence", str(self.evidence), "--phase", "all", "--delivery-confirmed"]
        self.evidence.unlink()
        self.assertEqual(self.run_program("check", *extra).returncode, 2)
        for text in ("{", "[]", '{"schema": 1, "schema": 1}', '{"schema": 1, "items": {"a": 1}, "remarks": []}',
                     "[" * 200000):
            self.evidence.write_text(text, encoding="utf-8")
            self.assertEqual(self.run_program("check", *extra).returncode, 2, text)


if __name__ == "__main__":
    unittest.main()
