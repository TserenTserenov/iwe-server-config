#!/usr/bin/env bash
# WP-484 F337 (26.11.2026): live cases 22.11 and 25.11, the close asked about reflection
# although the pilot had said «ПСЗ» earlier.
#   A) the shorthand filter misses common forms (first word with a clarification,
#      connective «то», clarification after the last-word shorthand);
#   B) a later message without reflection text («чини и закрывай») erased the recorded skip.
# Usage: bash test-close-gate-reminder-psz-forms.sh [a12-filter] [close_obligation.py]
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FILTER="${1:-$HERE/a12-unsolicited-close.py}"
CLOSE_CLI="${2:-$HOME/IWE/DS-my-strategy/scripts/close_obligation.py}"
PYTHONDONTWRITEBYTECODE=1 python3 - "$FILTER" "$CLOSE_CLI" <<'PY'
import importlib.util
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
import uuid
from pathlib import Path

FILTER, CLOSE_CLI = (str(Path(v).resolve(strict=True)) for v in sys.argv[1:])
spec = importlib.util.spec_from_file_location("a12", FILTER)
a12 = importlib.util.module_from_spec(spec)
spec.loader.exec_module(a12)


class ShorthandForms(unittest.TestCase):
    def test_recognised(self):
        for text in (
            "ПСЗ",
            "ПСЗ субагентом Fable",
            "ПСЗ, остальное в новой сессии",
            "если все ок, то ПСЗ",
            "если тут все. то ПСЗ субагентом fable",
            "вноси и потом ПСЗ",
            "доделай хвосты и пото ПСЗ",  # WP-561 F110, И-54: typo of «потом»
            "доделай зате ПСЗ",
            # WP-561 F110 (09.12): live forms from 270 pilot messages
            "ПСЗ без рефлексии",
            "ПСЗ ьез рефлексии",
            "сливай все и потом ПСз безь рефлексси",
            "ПСЗ\n1 час",
            "ПСЗ 2 часа",
            "сз и рефлексии нет",
            "принимаю и тут ПСЗ",
            "оставь, продолжим на Маке. тут ПСЗ",
            "слил и давай тут ПСЗ без рефлексии",
            "слил и давай СЗ без рефлексии",
            "проверь тут все и если даже нет, то ПСЗ",
            "если тут все, то СЗ без рефлексии",
            "давай тут ПСЗ продолжим на маке",
            "проверь, все ли сделано? И если да, то СЗ",
            "здесь все? если да, то ПСЗ",
            # И-65 (live cases 18.12 and 13.12, Tsekh)
            "Андрею отправил, давай тут ПСЗ",
            "давай тут ПСЗ\nпродолжим на маке",
            # «давай/сейчас/тогда» where a clause starts (review 21.12)
            "ок, тогда ПСЗ",
            "слил и давай ПСЗ",
            "давай ПСЗ",
            "ПСЗ 30 мин",
        ):
            with self.subTest(text=text):
                expected = "psz" if "псз" in text.lower() else "sz"
                self.assertEqual(a12.pilot_shorthand(text)[0], expected)

    def test_refused(self):
        for text in (
            "ты не понял ПСЗ субагентом",
            "без ПСЗ",
            "ПСЗ не надо",
            "ПСЗ отменяется",
            "ПСЗ отбой",
            "ПСЗ выполнен",
            "ПСЗ это что такое",
            "ПСЗ нельзя",
            "ПСЗ, но сперва покажи дифф",
            "СЗ расшифруй",
            "то ПСЗ",
            "ПСЗ, остальное ты понял неправильно",
            "ПСЗ, остальное не трогай и вообще стоп",
            "лог хука:\nmatched shorthand: ПСЗ субагентом",
            "stdout:\nkind=psz form=trailing\nПСЗ субагентом kimi",
            "объясни разницу между СЗ и ПСЗ",
            "А тут все? если да, то сделай ПСЗ",
            "наводнение потоп ПСЗ",
            "учти затраты ПСЗ",
            "сделаем потому ПСЗ",
            "сделаем зато ПСЗ",
            "сделай без пото ПСЗ",
            # F110: new tails and connectives must not widen into mentions or questions
            "объясни тут ПСЗ",
            "объясни здесь СЗ",
            "ПСЗ без рефлексии?",
            "ПСЗ 1 час отменяется",
            "можно СЗ?",
            "ты не понял, если тут все, то ПСЗ",
            "не надо давай ПСЗ",
            "ПСЗ напиши что в итоге тут сделано?",
            "что тут далее или можно СЗ?",
            "не давай тут ПСЗ",
            "почему давай тут ПСЗ",
            "передавай тут ПСЗ",  # «давай» inside another word is not the order (В still warns)
            # Cold review 21.12: false skips the first rebase added or kept
            "что значит давай тут ПСЗ",
            "Отправил давай тут ПСЗ",  # «давай» after any word: dropped with the line above
            "Кодекс предлагает тогда ПСЗ",
            "ты уже сделал тогда ПСЗ",
            "мы сейчас ПСЗ",
            "я не писал: давай тут ПСЗ",
            "цитата:\n> Андрею отправил, давай тут ПСЗ",
            "оценка: ПСЗ 2 часа",
            "2026-12-21T10:00:00Z | recognised psz trailing | Андрею отправил, давай тут ПСЗ",
            "проверь, распознаётся ли давай тут ПСЗ",
            "вот ответ Кими:\nВсё чисто, давай тут ПСЗ",
            "он написал “давай тут ПСЗ”",
            "он написал „давай тут ПСЗ“",
            "ПСЗ 3 минуса",
            "ПСЗ 2 части",
            # ... and the same kind already wrong on main
            "он написал: доделай и ПСЗ",
            "цитата:\n> доделай и ПСЗ",
            "Кодекс предлагает и ПСЗ",
            # Re-review 21.12 (M3): foreign speech for the rest of the message
            "вот текст:\nВсё чисто, давай тут ПСЗ",
            "Кими: всё чисто, давай тут ПСЗ",
            "Кими советует, давай тут ПСЗ",
            "  2026-12-21T10:00:00Z | recognised psz trailing | Андрею отправил, давай тут ПСЗ",
            ".iwe-runtime/shorthand-recognition.log:12:2026-12-21T10:00:00Z | recognised psz trailing | давай тут ПСЗ",
        ):
            with self.subTest(text=text):
                self.assertEqual(a12.pilot_shorthand(text), ("", ""))


class ShorthandVerdict(unittest.TestCase):
    """WP-561 F110 option В (И-65): a named shorthand in no command form is a "miss"."""

    def test_command_forms_keep_kind_and_form(self):
        self.assertEqual(a12.shorthand_verdict("Андрею отправил, давай тут ПСЗ"), "psz trailing")
        self.assertEqual(a12.shorthand_verdict("СЗ"), "sz whole")

    def test_unquoted_mentions_and_questions_are_a_miss(self):
        for text in ("объясни тут ПСЗ", "что такое ПСЗ?", "ПСЗ отменяется", "ты не понял ПСЗ"):
            with self.subTest(text=text):
                self.assertEqual(a12.shorthand_verdict(text), a12.SHORTHAND_MISS)

    def test_quoted_pasted_or_absent_names_are_silent(self):
        for text in ("в примере написано «ПСЗ», а дальше", "ж" * 601 + " объясни ПСЗ",
                     "просто сообщение", "СЗЗ и ПСЗК не слова", "он написал “давай тут ПСЗ”",
                     "цитата:\n> доделай и ПСЗ", "2026-12-21T10:00:00Z | rejected | давай тут ПСЗ"):
            with self.subTest(text=text[-30:]):
                self.assertEqual(a12.shorthand_verdict(text), "")


class SaidByPilot(unittest.TestCase):
    """Re-review 21.12 (H2): Codex counts «без рефлексии» only in the pilot's own words."""

    REFUSAL = re.compile(r"без[ \t]+рефлексии", re.IGNORECASE)

    def test_own_words_count(self):
        self.assertTrue(a12.said_by_pilot("ПСЗ и скажи, что дальше, без рефлексии", self.REFUSAL))

    def test_pasted_quoted_foreign_or_negated_words_do_not(self):
        for text in ("вот отчёт Клода:\nсессия закрыта по ПСЗ без рефлексии.", "> закрыто без рефлексии",
                     "я не говорил без рефлексии", "закрой, но не без рефлексии", "он написал «без рефлексии»",
                     "ж" * 601 + " без рефлексии"):
            with self.subTest(text=text[-30:]):
                self.assertFalse(a12.said_by_pilot(text, self.REFUSAL))


class ShorthandJournal(unittest.TestCase):
    """WP-561 F110: every message naming ПСЗ/СЗ leaves one line in the hook mode."""

    def run_filter(self, runtime, text, mode="--shorthand-verdict"):
        env = {**os.environ, "IWE_RUNTIME_DIR": str(runtime)}
        return subprocess.run([sys.executable, FILTER, mode], input=text, env=env,
                              capture_output=True, text=True, check=True).stdout.strip()

    def test_verdicts_are_logged(self):
        with tempfile.TemporaryDirectory(prefix="f110-") as tmp:
            self.assertEqual(self.run_filter(tmp, "слил и давай тут ПСЗ без рефлексии"), "psz trailing")
            self.assertEqual(self.run_filter(tmp, "объясни тут ПСЗ"), "miss")
            # Never empty: an empty answer means a filter without this mode (hook falls back).
            self.assertEqual(self.run_filter(tmp, "в примере «ПСЗ» и всё"), "none")
            self.assertEqual(self.run_filter(tmp, "просто сообщение без слова"), "none")
            lines = (Path(tmp) / "shorthand-recognition.log").read_text(encoding="utf-8").splitlines()
        self.assertEqual(len(lines), 3)
        self.assertIn("| recognised psz trailing | слил и давай тут ПСЗ без рефлексии", lines[0])
        self.assertIn("| rejected: no command form | объясни тут ПСЗ", lines[1])
        self.assertIn("| rejected: quoted or pasted | в примере «ПСЗ» и всё", lines[2])

    def test_plain_shorthand_mode_writes_no_log(self):
        # Tests and tools call --shorthand without a runtime directory of their own.
        with tempfile.TemporaryDirectory(prefix="f110-") as tmp:
            self.assertEqual(self.run_filter(tmp, "объясни тут ПСЗ", mode="--shorthand"), "")
            self.assertEqual(self.run_filter(tmp, "давай тут ПСЗ", mode="--shorthand"), "psz trailing")
            self.assertEqual(list(Path(tmp).iterdir()), [])

    def test_missing_runtime_dir_is_silent(self):
        with tempfile.TemporaryDirectory(prefix="f110-") as tmp:
            missing = Path(tmp) / "nope"
            self.assertEqual(self.run_filter(missing, "ПСЗ"), "psz whole")
            self.assertFalse(missing.exists())


class SkipSurvivesLaterMessage(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="f337-")
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(("IWE_", "CLAUDE_", "GIT_"))}
        self.env.update(IWE_ROOT=str(root), IWE_RUNTIME_DIR=str(root / ".iwe-runtime"),
                        IWE_LEDGER_DIR=str(root / "ledger"), IWE_PROCESS_CARDS_DIR=str(root / "cards"),
                        PYTHONDONTWRITEBYTECODE="1")
        self.cli = root / "DS-my-strategy/scripts/close_obligation.py"
        self.cli.parent.mkdir(parents=True)
        shutil.copy(CLOSE_CLI, self.cli)
        source_dir = Path(CLOSE_CLI).parent
        for module in ("session_local_release.py", "close_expect.py",
                       "lib/ledger_path.py", "lib/ledger-event-diff.py"):
            target = self.cli.parent / module
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(source_dir / module, target)
        self.sid = "f337-" + uuid.uuid4().hex

    def record(self, raw_text, skip, keep="false"):
        subprocess.run([sys.executable, str(self.cli), "record-intent", "--session-id", self.sid,
                        "--raw-text", raw_text, "--skip-reflection", skip, "--keep-skip", keep],
                       env=self.env, check=True, capture_output=True, text=True)

    def read_skip(self):
        out = subprocess.run([sys.executable, str(self.cli), "read-intent", "--session-id", self.sid],
                             env=self.env, check=True, capture_output=True, text=True).stdout
        return json.loads(out)["skip_reflection"]

    def test_keep_flag_preserves_skip(self):
        self.record("", "true")
        self.record("", "false", keep="true")
        self.assertTrue(self.read_skip())

    def test_without_keep_flag_skip_is_replaced(self):
        # A message that mentions reflection itself arrives without the flag.
        self.record("", "true")
        self.record("", "false")
        self.assertFalse(self.read_skip())

    def test_explicit_reflection_text_replaces_skip(self):
        self.record("", "true")
        self.record("итог: всё получилось", "false")
        self.assertFalse(self.read_skip())

    def test_no_previous_skip_stays_false(self):
        self.record("", "false", keep="true")
        self.assertFalse(self.read_skip())

    def test_cancel_close_drops_skip_even_without_an_armed_obligation(self):
        # «ПСЗ» arms nothing; the cancel that follows finds no obligation but must reset the skip.
        self.record("", "true")
        subprocess.run([sys.executable, str(self.cli), "cancel", "--session-id", self.sid,
                        "--action", "cancel-close", "--reason", "test"],
                       env=self.env, check=True, capture_output=True, text=True)
        self.record("", "false", keep="true")
        self.assertFalse(self.read_skip())

    def test_damaged_previous_file_does_not_crash_the_record(self):
        self.record("", "true")
        intent_dir = Path(self.env["IWE_RUNTIME_DIR"]) / "close-intent-records"
        for damaged in intent_dir.glob("*.json"):
            damaged.write_text("{not json")
        self.record("", "false", keep="true")
        self.assertFalse(self.read_skip())


unittest.main(argv=["psz-forms"], verbosity=1)
PY
