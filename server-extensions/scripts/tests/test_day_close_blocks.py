#!/usr/bin/env python3
"""Every command block of the Day Close skill must pass the guards an agent meets.

WP-484, 17.12.2026: Kimi follows the skill literally, and a block the command guard or
the admission check refuses stops the close halfway. Blocks are taken from the skill and
its extensions, placeholders are replaced the way an agent does (comments stay verbatim),
and each block goes through the real destructive-guard.sh. Blocks that run after the
Day Close mark is removed also go through the admission check of Kimi and Codex.
Run: python3 scripts/tests/test_day_close_blocks.py
"""
import datetime as dt
import json
import re
import subprocess
import sys
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO / ".claude" / "hooks" / "lib"))
import agent_admission  # noqa: E402

SKILL = REPO / ".claude" / "skills" / "day-close" / "SKILL.md"
EXTENSIONS = sorted((REPO / "extensions").glob("day-close*.md"))
BLOCK_RE = re.compile(r"^[ ]*```bash\n(.*?)^[ ]*```", re.DOTALL | re.MULTILINE)
PLACEHOLDER_RE = re.compile(r"<[^<>\n]*[^<>\s\d&-][^<>\n]*>")
CONVERSATIONS = {"kimi": "session_00000000-aaaa-4bbb-8ccc-000000000000",
                 "codex": "00000000-aaaa-7bbb-8ccc-000000000000"}


def as_sent(block):
    lines = (line if line.lstrip().startswith("#") else PLACEHOLDER_RE.sub("1", line)
             for line in block.splitlines())
    return "\n".join(lines)


def blocks(path):
    return [as_sent(found) for found in BLOCK_RE.findall(path.read_text(encoding="utf-8"))]


def guard_refusal(command):
    """The guard's refusal text, or "" when it lets the command through."""
    payload = {"hook_event_name": "PreToolUse", "session_id": CONVERSATIONS["kimi"], "cwd": str(REPO),
               "tool_name": "Bash", "tool_input": {"command": command}}
    run = subprocess.run(["bash", str(REPO / ".claude" / "hooks" / "destructive-guard.sh")], check=False,
                         input=json.dumps(payload), capture_output=True, text=True, timeout=60)
    if run.returncode != 0:
        return run.stderr.strip() or f"exit {run.returncode}"
    return run.stdout.strip() if re.search(r'"(deny|ask|block)"', run.stdout) else ""


class DayCloseBlocks(unittest.TestCase):
    def test_guard_accepts_every_block(self):
        found = [(path.name, command) for path in (SKILL, *EXTENSIONS) for command in blocks(path)]
        self.assertGreater(len(found), 30)
        with ThreadPoolExecutor(max_workers=4) as pool:
            refusals = list(pool.map(lambda item: guard_refusal(item[1]), found))
        refused = [f"{name}: {command[:160]!r}: {text[:200]}"
                   for (name, command), text in zip(found, refusals, strict=True) if text]
        self.assertEqual(refused, [])

    def test_guard_refusal_is_detected(self):
        self.assertNotEqual(guard_refusal("cd /tmp\nls"), "")

    def test_after_finish_section_passes_admission(self):
        sections = [section for path in EXTENSIONS
                    for section in re.split(r"^### ", path.read_text(encoding="utf-8"), flags=re.MULTILINE)
                    if "Когда: **после завершения**" in section]
        self.assertTrue(sections)
        commands = [as_sent(found) for section in sections for found in BLOCK_RE.findall(section)]
        self.assertTrue(commands)
        for agent, conversation in CONVERSATIONS.items():
            for command in commands:
                call = {"session_id": conversation, "cwd": str(REPO), "tool_name": "Bash",
                        "tool_input": {"command": command}}
                verdict = agent_admission.decide(call, agent, str(REPO), dt.datetime.now(dt.timezone.utc))
                self.assertEqual(verdict["outcome"], "allow", (agent, command))


if __name__ == "__main__":
    unittest.main()
