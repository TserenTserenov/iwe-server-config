#!/usr/bin/env python3
"""memory-drift-scan.py: «неприменимо» отличается от «чисто» (WP-589 Ф29 шаг 5).

Once the WP status table is gone from MEMORY.md, the scan used to print
"0 расхождений" and exit 0 — a clean result for a file that had nothing to
compare. It now exits 3 with «неприменимо». Runs the real script on temporary
files; every case checks the exit code and the printed line.
"""
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[2] / ".claude" / "scripts" / "memory-drift-scan.py"

TABLE = """# Память

## Текущая работа

| # | РП | Статус |
|---|----|--------|
| 7 | Пример | {status} |
"""


class MemoryDriftScanTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.memory = self.root / "MEMORY.md"
        card = self.root / "gov" / "inbox" / "WP-7" / "WP-7.md"
        card.parent.mkdir(parents=True)
        card.write_text("---\nwp: 7\nstatus: in_progress\n---\n# WP-7\n", encoding="utf-8")

    def tearDown(self):
        self.tmp.cleanup()

    def run_scan(self):
        return subprocess.run(
            [sys.executable, str(SCRIPT), "--memory", str(self.memory), "--governance-repo", str(self.root / "gov")],
            capture_output=True, text=True, timeout=60,
        )

    def test_no_status_table_is_not_applicable_not_clean(self):
        self.memory.write_text("# Память\n\n## Правила\n- РП-7 ждёт решения пилота\n", encoding="utf-8")
        result = self.run_scan()
        self.assertEqual(result.returncode, 3, result.stdout + result.stderr)
        self.assertIn("неприменимо", result.stdout)
        self.assertNotIn("0 расхождений", result.stdout)

    def test_a_foreign_table_with_a_status_column_is_not_applicable(self):
        self.memory.write_text("# Память\n\n| Решение | Статус |\n|---|---|\n| Перейти на Kimi Code | принято |\n",
                               encoding="utf-8")
        result = self.run_scan()
        self.assertEqual(result.returncode, 3, result.stdout + result.stderr)
        self.assertIn("неприменимо", result.stdout)

    def test_an_empty_wp_table_is_not_applicable(self):
        self.memory.write_text("# Память\n\n## Текущая работа\n\n| # | РП | Статус |\n|---|----|--------|\n",
                               encoding="utf-8")
        result = self.run_scan()
        self.assertEqual(result.returncode, 3, result.stdout + result.stderr)

    def test_table_that_matches_the_card_is_clean(self):
        self.memory.write_text(TABLE.format(status="in_progress"), encoding="utf-8")
        result = self.run_scan()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("0 расхождений", result.stdout)

    def test_table_that_differs_from_the_card_is_drift(self):
        self.memory.write_text(TABLE.format(status="done"), encoding="utf-8")
        result = self.run_scan()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("РП-7: MEMORY.md=`done` vs WP-context=`in_progress`", result.stdout)

    def test_missing_memory_file_is_a_run_error(self):
        result = self.run_scan()
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertIn("MEMORY.md не найден", result.stderr)


if __name__ == "__main__":
    unittest.main()
