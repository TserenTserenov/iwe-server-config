#!/usr/bin/env python3
"""Tests for lib/style_line.py and the one-line mode of style-hint-for-agent.sh (WP-592)."""
import fcntl
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
HOOKS = os.path.join(HERE, "..")
sys.path.insert(0, os.path.join(HOOKS, "lib"))

import style_line as sl  # noqa: E402

SOURCE = """## Style

**Для кого:** all agents.
**Голос:** a friend over coffee.

## Rules

1. **First rule.** Say the result first.
2. **Second rule.** Keep it short.
   - **Sub one** - kept with its rule.

   Indented note after a blank line, still the second rule.

**Telegram (bot):**
- Commands in plain text.
- No markdown headings.

**Documents:**
- Each section in `<details><summary><b>Title</b></summary>`.

```bash
1. **Not a rule.** inside a fence
```

~ A4. Pre-flight: will the pilot decide from this phrase?
- **A1 (path as subject):**
- ❌ «file.md now has five rules.»
- ✅ «Added five rules (file.md).»

<details><summary><b>Term table</b></summary>

For newcomers:

| Instead | Write |
|---|---|
| commit | save |
| push | send |

If they use the term themselves, use it.

</details>

## Маппинг R → A (enforcement, not a rule)
| R | A |
|---|---|
| R1 | A4 |
"""

LINE = re.compile(r"^Стиль, правило (\d+) из (\d+)(?: \(часть (\d+) из (\d+)\))?: ")


class SplitRules(unittest.TestCase):
    def setUp(self):
        self.rules = sl.split_rules(SOURCE)

    def test_rules_in_source_order(self):
        self.assertEqual(self.rules, [
            "Голос: a friend over coffee.",
            "First rule. Say the result first.",
            "Second rule. Keep it short.; Sub one - kept with its rule. "
            "Indented note after a blank line, still the second rule.",
            "Telegram (bot): Commands in plain text.; No markdown headings.",
            "Documents: Each section in `<details><summary><b>Title</b></summary>`.",
            "A4. Pre-flight: will the pilot decide from this phrase?",
            "A1 (path as subject): ❌ «file.md now has five rules.»; ✅ «Added five rules (file.md).»",
            "Term table For newcomers: Instead - Write; commit - save; push - send "
            "If they use the term themselves, use it.",
        ])

    def test_meta_fence_and_mapping_table_are_not_rules(self):
        joined = " ".join(self.rules)
        for absent in ("Для кого", "Not a rule", "R1 - A4"):
            self.assertNotIn(absent, joined)


class Parts(unittest.TestCase):
    def test_short_rule_is_one_part(self):
        self.assertEqual(sl.parts_of("Short. Text.", 50), ["Short. Text."])

    def test_long_rule_keeps_every_word_and_cuts_between_sentences(self):
        text = " ".join(f"Sentence number {i} is here." for i in range(30))
        parts = sl.parts_of(text, 80)
        self.assertGreater(len(parts), 1)
        self.assertTrue(all(len(p) <= 80 for p in parts))
        self.assertTrue(all(p.endswith(".") for p in parts))
        self.assertEqual(" ".join(parts).split(), text.split())

    def test_long_list_is_cut_between_items(self):
        text = "Terms: " + "; ".join(f"word{i} - meaning {i}" for i in range(20))
        parts = sl.parts_of(text, 90)
        self.assertTrue(all(p.endswith(";") for p in parts[:-1]), parts)
        self.assertEqual(" ".join(parts).split(), text.split())

    def test_lines_are_numbered_by_rule_and_part(self):
        source = "1. **Short.** One.\n2. **Long.** " + "Word sentence here. " * 40
        lines = sl.style_lines(source)
        first, second = LINE.match(lines[0]), LINE.match(lines[1])
        self.assertEqual(first.group(1, 2, 3), ("1", "2", None))
        self.assertEqual(second.group(1, 2, 3), ("2", "2", "1"))
        self.assertEqual(LINE.match(lines[-1]).group(3), second.group(4))


class Cursor(unittest.TestCase):
    def test_advances_wraps_and_survives_bad_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            cursor = os.path.join(tmp, "cursor.json")
            self.assertEqual([sl.take_next(cursor, 3) for _ in range(4)], [0, 1, 2, 0])
            for bad in ("not json", '{"next": Infinity}', "[]"):
                with open(cursor, "w", encoding="utf-8") as fh:
                    fh.write(bad)
                self.assertEqual(sl.take_next(cursor, 3), 0, bad)
            with open(cursor, encoding="utf-8") as fh:
                self.assertEqual(json.load(fh)["next"], 1)

    def test_shrunk_line_count_stays_in_range(self):
        with tempfile.TemporaryDirectory() as tmp:
            cursor = os.path.join(tmp, "cursor.json")
            with open(cursor, "w", encoding="utf-8") as fh:
                json.dump({"next": 9}, fh)
            self.assertEqual(sl.take_next(cursor, 4), 1)

    def test_held_lock_times_out_instead_of_hanging(self):
        with tempfile.TemporaryDirectory() as tmp:
            cursor = os.path.join(tmp, "cursor.json")
            with open(cursor + ".lock", "w") as held:
                fcntl.flock(held, fcntl.LOCK_EX)
                old_wait, sl.LOCK_WAIT_SECONDS = sl.LOCK_WAIT_SECONDS, 0.2
                try:
                    with self.assertRaises(TimeoutError):
                        sl.take_next(cursor, 3)
                finally:
                    sl.LOCK_WAIT_SECONDS = old_wait


class WrapperLineMode(unittest.TestCase):
    """style-hint-for-agent.sh --format line on the bundled style snapshot."""

    def run_hook(self, project, session, fmt="line"):
        env = {**os.environ, "CLAUDE_PROJECT_DIR": project, "HOME": project}
        result = subprocess.run(
            ["bash", os.path.join(HOOKS, "style-hint-for-agent.sh"), "--format", fmt],
            input=json.dumps({"session_id": session, "prompt": "x"}),
            capture_output=True, text=True, env=env, timeout=60, check=True)
        return result.stdout

    def test_one_line_per_prompt_in_order_across_sessions(self):
        with tempfile.TemporaryDirectory() as project:
            first = self.run_hook(project, "s1")
            second = self.run_hook(project, "s2")
            for out in (first, second):
                self.assertEqual(len(out.strip().splitlines()), 1, out)
                self.assertRegex(out, LINE)
                self.assertNotIn("не видит", out)
            self.assertEqual(LINE.match(first).group(1), "1")
            self.assertNotEqual(first, second)

    def test_deferred_remark_still_delivered_once(self):
        with tempfile.TemporaryDirectory() as project:
            state = os.path.join(project, ".claude", "state")
            os.makedirs(state)
            subprocess.run(
                ["bash", "-c", '. "$1" && next_turn_remark_add "$2" s3 "Check the last line."',
                 "_", os.path.join(HOOKS, "lib", "next-turn-remark.sh"), state],
                check=True)
            out = self.run_hook(project, "s3")
            self.assertEqual(out.count("Check the last line."), 1)
            self.assertRegex(out.strip().splitlines()[-1], LINE)
            self.assertNotIn("не видит", out)
            self.assertNotIn("Check the last line.", self.run_hook(project, "s3"))

    def test_plain_mode_keeps_main_rule_and_part(self):
        with tempfile.TemporaryDirectory() as project:
            out = self.run_hook(project, "s4", fmt="plain")
            self.assertTrue(out.startswith("Главное правило стиля (A0, пилот её не видит)"), out[:80])
            self.assertNotIn("Стиль, правило", out)


if __name__ == "__main__":
    unittest.main(verbosity=2)
