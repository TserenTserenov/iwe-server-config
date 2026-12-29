#!/usr/bin/env python3
"""Every item of the Day Close checklist carries a unique evidence code (WP-484 F365)."""
import re
import unittest
from pathlib import Path

SKILL = Path(__file__).resolve().parents[2] / ".claude/skills/day-close/SKILL.md"
CODE = re.compile(r"^- \[ \] <!-- dc:([a-z0-9-]+) (?:before|after) (?:file|log|delivery|verdict)\b[^>]*-->")


class ItemCodes(unittest.TestCase):
    def test_each_item_has_its_own_code(self):
        section = SKILL.read_text(encoding="utf-8").split("\n## Чеклист Day Close\n")[1].split("\n## ")[0]
        items = [line for line in section.splitlines() if re.match(r"\s*[-*+] \[", line)]
        codes = [match.group(1) if (match := CODE.match(line)) else line for line in items]
        self.assertGreater(len(items), 30)
        self.assertEqual([code for code in codes if code.startswith("-")], [])
        self.assertEqual(len(codes), len(set(codes)))


if __name__ == "__main__":
    unittest.main()
