#!/usr/bin/env python3
"""Exercise real note-file dispatch for the scratch files written by /verify."""

import json
import os
from pathlib import Path
import shlex
import subprocess
import tempfile
import unittest


SOURCE = Path(__file__).resolve().parents[2]
GUARD = SOURCE / "scripts/session-guard.sh"
HOOK = SOURCE / ".claude/hooks/post-tool-use-scope-track.sh"


class VerifyScratchTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.workspace = Path(temporary.name).resolve()
        self.git("init", "--quiet", "--template=")
        (self.workspace / ".gitignore").write_text(".iwe-runtime/\n", encoding="utf-8")
        self.scratch = self.workspace / ".iwe-runtime/verify"
        self.scratch.mkdir(parents=True)
        self.semaphore = self.workspace / ".iwe-runtime/sessions/claude-code-f358.open"
        self.semaphore.parent.mkdir()
        self.semaphore.write_text(
            "---\nagent: claude-code\nharness_session_id: native-f358\nsession_id: f358\n---\n",
            encoding="utf-8",
        )
        guard = self.workspace / "scripts/session-guard.sh"
        guard.parent.mkdir()
        guard.write_text(f'exec bash {shlex.quote(str(GUARD))} "$@"\n', encoding="utf-8")
        self.env = {
            **os.environ,
            "IWE_ROOT": str(self.workspace),
            "IWE_WORKSPACE": str(self.workspace),
            "IWE_GOVERNANCE_REPO": "DS-strategy",
            "IWE_AGENT": "claude-code",
            "IWE_INTENT_GATE_NOTE_FILE": "off",
            "IWE_SESSIONS_ROOT": str(self.workspace / "MC-sessions"),
        }

    def git(self, *args, cwd=None):
        subprocess.run(["git", "-C", str(cwd or self.workspace), *args],
                       check=True, capture_output=True, timeout=10)

    def verify_file(self, name):
        path = self.scratch / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("test output\n", encoding="utf-8")
        return path

    def track(self, path, hook=None):
        if hook is None:
            args = ["bash", str(GUARD), "note-file", str(path),
                    "--agent", "claude-code", "--session-id", "f358"]
            payload = None
        else:
            args = ["bash", str(hook)]
            payload = json.dumps({"hook_event_name": "PostToolUse", "session_id": "native-f358",
                                  "tool_name": "Write", "tool_input": {"file_path": str(path)}})
        result = subprocess.run(args, cwd=self.workspace, env=self.env, input=payload,
                                text=True, capture_output=True, timeout=15)
        self.assertEqual(result.returncode, 0, result.stderr)

    def claims(self):
        return [json.loads(line.removeprefix("file_v2: "))["path"]
                for line in self.semaphore.read_text(encoding="utf-8").splitlines()
                if line.startswith("file_v2: ")]

    def test_both_hook_copies_use_the_same_rule(self):
        for project in (self.workspace, self.workspace / "old-project"):
            hook = project / ".claude/hooks/post-tool-use-scope-track.sh"
            hook.parent.mkdir(parents=True)
            hook.write_bytes(HOOK.read_bytes())
            for suffix in ("condition.txt", "answer.md", "evidence.txt"):
                scratch = self.verify_file(f"session-close.{suffix}")
                self.track(scratch, hook)
                self.assertTrue(scratch.is_file())
            work = self.workspace / f"{project.name}.md"
            work.write_text("working output\n", encoding="utf-8")
            self.track(work, hook)
            self.assertIn(work.name, self.claims())
        self.assertEqual(len(self.claims()), 2)

    def test_other_outputs_and_nested_files_are_still_claimed(self):
        for name in ("work.md", "subfolder/session-close.answer.md"):
            path = self.verify_file(name)
            self.track(path)
            self.assertIn(str(path.relative_to(self.workspace)), self.claims())

    def test_indexed_and_unignored_outputs_are_still_claimed(self):
        tracked = self.verify_file("tracked.answer.md")
        self.git("add", "-f", "--", str(tracked))
        self.track(tracked)

        (self.workspace / ".gitignore").write_text("", encoding="utf-8")
        visible = self.verify_file("visible.condition.txt")
        self.track(visible)
        self.assertEqual(self.claims(), [str(path.relative_to(self.workspace))
                                        for path in (tracked, visible)])

    def test_staged_deletion_is_still_claimed(self):
        path = self.verify_file("tracked.evidence.txt")
        self.git("add", "-f", "--", str(path))
        self.git("-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                 "-c", "commit.gpgSign=false", "-c", "core.hooksPath=/dev/null",
                 "commit", "-m", "Fixture")
        self.git("rm", "--cached", "--", str(path))
        self.track(path)
        self.assertEqual(self.claims(), [str(path.relative_to(self.workspace))])

    def test_nested_repository_owns_its_outputs(self):
        self.git("init", "--quiet", "--template=", cwd=self.scratch)
        self.track(self.verify_file("own.answer.md"))
        self.assertEqual(self.claims(), ["own.answer.md"])

    def test_symlinks_in_both_directions_keep_regular_tracking(self):
        work = self.workspace / "work.answer.md"
        work.write_text("working output\n", encoding="utf-8")
        scratch_alias = self.scratch / "scratch.answer.md"
        scratch_alias.symlink_to(work)

        scratch = self.verify_file("scratch.condition.txt")
        work_alias = self.workspace / "existing.condition.txt"
        work_alias.symlink_to(scratch)
        self.git("add", "--", work_alias.name)
        for link in (scratch_alias, work_alias):
            self.track(link)
        self.assertEqual(self.claims(), [work.name, str(scratch.relative_to(self.workspace))])

    def test_old_scratch_claim_is_preserved(self):
        scratch = self.verify_file("old.evidence.txt")
        relative = str(scratch.relative_to(self.workspace))
        claim = json.dumps({"repo": str(self.workspace / ".git"), "path": relative})
        original = self.semaphore.read_text(encoding="utf-8") + f"file: {relative}\nfile_v2: {claim}\n"
        self.semaphore.write_text(original, encoding="utf-8")
        self.track(scratch)
        self.assertEqual(self.semaphore.read_text(encoding="utf-8"), original)


if __name__ == "__main__":
    unittest.main()
