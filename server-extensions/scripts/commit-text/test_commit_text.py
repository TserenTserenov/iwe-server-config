#!/usr/bin/env python3
"""Tests of the hint about commit messages. Usage: python3 -I scripts/commit-text/test_commit_text.py"""

import importlib.util
import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("commit_text", HERE / "commit_text.py")
commit_text = importlib.util.module_from_spec(spec)
spec.loader.exec_module(commit_text)
SETTINGS = json.loads(commit_text.SETTINGS.read_text(encoding="utf-8"))

GOOD = "Напоминание больше не повторяется после ответа человека\n\nЗачем: одно и то же приходило по кругу.\nПроверено: тесты.\nWP-592\n"


def names(message, lines=100):
    return [name for name, _ in commit_text.find_hints(message, lines, SETTINGS)]


class Hints(unittest.TestCase):
    def test_clear_message(self):
        self.assertEqual(names(GOOD), [])
        self.assertEqual(names("fix(bot): help no longer promises 30 free days\n\nThe offer ended in November."), [])

    def test_title_too_short(self):
        for title in ("РП-608 Ф20", "docs(WP-608): И-246, И-247", "fix(WP-592 F6): fixes", "WP-7 [no-registry-touch]", "РП 608: 29.12", "T-385: поправка", "WP-1: x"):
            self.assertEqual(names(title + "\n\nПояснение, зачем это сделано."), ["short-title"], title)

    def test_title_about_the_review(self):
        for title in ("fix(WP-592 F11): barrier review findings (Opus)", "Правки по независимой проверке первого круга", "Правки по замечаниям первого круга", "fix: address review comments"):
            self.assertEqual(names(title + "\n\nПояснение, зачем это сделано."), ["vague"], title)

    def test_review_as_the_subject_of_the_change(self):
        self.assertEqual(names("fix: review comments are shown in the mentor card\n\nThey were lost."), [])

    def test_small_change_needs_only_a_short_title(self):
        for title in ("Fix typo", "chore(deps): bump lodash", "#123 fix typo"):
            self.assertEqual(names(title, lines=2), [], title)

    def test_title_that_looks_like_a_trailer(self):
        title = "session-guard: close waits for the lock"
        self.assertEqual(commit_text.split(title + "\n\nWhy: it failed.\n\nWP-1\n")[0], title)

    def test_explanation(self):
        title = "Бот отвечает на вопрос о цене"
        self.assertEqual(names(title), ["no-explanation"])
        self.assertEqual(names(title + "\n\nWP-592\n\nCo-Authored-By: X <x@example.org>\nIwe-Intent: 29258408-d57f\n"), ["no-explanation"])
        self.assertEqual(names(title, lines=10), [])

    def test_last_line_that_only_looks_like_a_trailer(self):
        self.assertEqual(names("Бот отвечает на вопрос о цене\n\nFollow-up: the price list is shown too."), [])

    def test_comments_and_diff_of_the_editor_are_not_an_explanation(self):
        editor = "\n\n# Please enter the commit message\n# ------------------------ >8 ------------------------\ndiff --git a/x b/x\n"
        self.assertEqual(names("Бот отвечает на вопрос о цене" + editor), ["no-explanation"])

    def test_messages_of_programs(self):
        for title in ("ledger: публикация 1 файл(ов) очереди", "Merge branch 'x'", 'Revert "x"', "fixup! x", "docs(WP-608): письмо из РП-560", "chore(manifest): refresh"):
            self.assertEqual(names(title), [], title)

    def test_changed_lines(self):
        self.assertEqual(commit_text.count_lines("3\t4\ta.md\n-\t-\timage.png\n1\t0\tb c.md\n"), 8)


class RealCommits(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.home = Path(folder.name)
        self.repository = self.home / "repo"
        self.log = self.home / ".local/state/commit-text/log.tsv"
        self.environment = {**os.environ, "HOME": folder.name, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": str(self.home / "global")}
        self.environment.pop("COMMIT_TEXT_CHECK", None)
        self.environment.pop("XDG_STATE_HOME", None)
        for name, value in (("user.name", "t"), ("user.email", "t@example.org"), ("init.defaultBranch", "main")):
            self.git("config", "--global", name, value, folder=self.home)
        self.git("init", "-q", str(self.repository), folder=self.home)
        self.git("config", "remote.origin.url", "https://example.org/repo.git")
        # The classic hook works in any version of git; the global setting is tested separately.
        hook = self.repository / ".git/hooks/commit-msg"
        hook.parent.mkdir(exist_ok=True)
        hook.write_text(f"#!/bin/sh\nexec python3 -I '{HERE}/commit_text.py' hint \"$1\"\n")
        hook.chmod(0o755)

    def git(self, *arguments, folder=None, **environment):
        return subprocess.run(["git", *arguments], cwd=folder or self.repository, check=True, capture_output=True, encoding="utf-8",
                              env={**self.environment, **environment})  # fmt: skip

    def change(self, name="a.md", lines=20):
        (self.repository / name).write_text("line\n" * lines)
        self.git("add", name)

    def test_hint_does_not_stop_the_commit_and_is_logged(self):
        self.change()
        result = self.git("commit", "-m", "WP-1")
        self.assertIn("ничего не останавливает", result.stderr)
        self.assertEqual(self.git("log", "--format=%s").stdout, "WP-1\n")
        self.assertEqual(self.log.read_text().rstrip("\n").split("\t")[1:], ["repo", "short-title,no-explanation", "-"])

    def test_repository_without_a_remote_is_skipped(self):
        self.git("config", "--unset", "remote.origin.url")
        self.change()
        self.assertEqual(self.git("commit", "-m", "WP-1").stderr, "")
        self.assertFalse(self.log.exists())

    def test_only_a_network_remote_counts(self):
        cases = {"/tmp/origin.git": False, "../origin.git": False, "file:///tmp/origin.git": False,
                 "https://example.org/r.git": True, "git@example.org:o/r.git": True, "server:r.git": True}  # fmt: skip
        for number, (address, is_logged) in enumerate(cases.items()):
            self.git("config", "remote.origin.url", address)
            self.change(f"{number}.md")
            self.git("commit", "-m", GOOD)
            self.assertEqual(self.log.exists(), is_logged, address)
            self.log.unlink(missing_ok=True)

    def test_clear_commit_is_silent_and_logged_as_ok(self):
        self.change()
        self.assertEqual(self.git("commit", "-m", GOOD).stderr, "")
        self.assertTrue(self.log.read_text().endswith("\tok\t-\n"))

    def test_amend_of_the_text_counts_the_whole_commit(self):
        self.change()
        self.git("commit", "-m", GOOD)
        self.assertIn("нет пояснения", self.git("commit", "--amend", "-m", "Бот отвечает на вопрос о цене").stderr)
        self.assertEqual(self.git("commit", "--amend", "-m", GOOD).stderr, "")

    def test_agent_is_logged_and_other_names_are_not(self):
        for number, (trailer, agent) in enumerate((("Claude Opus 5.6 <a@b.c>", "claude"), ("Codex <a@b.c>", "codex"), ("Ivan <a@b.c>", "-"))):
            self.change(f"{number}.md")
            self.git("commit", "-m", GOOD, "--trailer", f"Co-Authored-By: {trailer}")
            self.assertTrue(self.log.read_text().endswith(f"\tok\t{agent}\n"), trailer)

    def test_report_counts_only_the_last_text(self):
        self.change()
        self.git("commit", "-m", "WP-1")
        self.git("commit", "--amend", "-m", GOOD, "--trailer", "Co-Authored-By: Kimi <a@b.c>")
        self.change("b.md")
        self.git("commit", "-m", "WP-2")
        self.change("c.md")
        self.git("commit", "-m", "ledger: запись программы")
        self.git("update-ref", "refs/remotes/origin/HEAD", "HEAD")
        run = subprocess.run(["python3", "-I", str(HERE / "commit_text.py"), "report", str(self.home), "2000-01-01"], check=True,
                             capture_output=True, encoding="utf-8", env=self.environment)  # fmt: skip
        self.assertEqual(run.stdout.splitlines()[1:], ["agent -\t1\t1", "agent kimi\t1\t0", "all\t2\t1", "repository repo\t2\t1"])
        self.assertEqual(self.log.read_text().count("no-explanation"), 2)

    def test_report_takes_the_first_day_from_midnight(self):
        self.change()
        moment = "2000-01-02T00:00:01"
        self.git("commit", "-m", GOOD, GIT_AUTHOR_DATE=moment, GIT_COMMITTER_DATE=moment)
        self.git("update-ref", "refs/remotes/origin/HEAD", "HEAD")
        run = subprocess.run(["python3", "-I", str(HERE / "commit_text.py"), "report", str(self.home), "2000-01-02"], check=True,
                             capture_output=True, encoding="utf-8", env=self.environment)  # fmt: skip
        self.assertIn("all\t1\t0", run.stdout.splitlines())

    def test_broken_settings_do_not_stop_the_commit(self):
        copy = self.home / "copy"
        copy.mkdir()
        (copy / "commit_text.py").write_text((HERE / "commit_text.py").read_text(encoding="utf-8"), encoding="utf-8")
        hook = self.repository / ".git/hooks/commit-msg"
        hook.write_text(f"#!/bin/sh\nexec python3 -I '{copy}/commit_text.py' hint \"$1\"\n")
        broken = ("{}", "[]", "{", json.dumps({**SETTINGS, "automatic_titles": ["("]}))
        for number, settings in enumerate(broken, 1):
            (copy / "settings.json").write_text(settings)
            self.change(f"{number}.md")
            self.assertIn("hint did not run", self.git("commit", "-m", GOOD).stderr, settings)
            self.assertEqual(self.git("rev-list", "--count", "HEAD").stdout, f"{number}\n")

    def test_switch_for_programs(self):
        self.change()
        self.assertEqual(self.git("commit", "-m", "WP-1", COMMIT_TEXT_CHECK="off").stderr, "")
        self.assertFalse(self.log.exists())

    def test_cherry_pick_is_silent(self):
        self.change()
        self.git("commit", "-m", GOOD)
        self.git("checkout", "-q", "-b", "side")
        self.change("b.md")
        self.git("commit", "-m", "WP-2")
        self.git("checkout", "-q", "main")
        self.assertNotIn("Подсказка", self.git("cherry-pick", "side").stderr)

    def test_log_that_cannot_be_written_does_not_stop_the_commit(self):
        (self.home / ".local").write_text("a file, not a folder")
        self.change()
        self.assertIn("hint did not run", self.git("commit", "-m", GOOD).stderr)
        self.assertEqual(self.git("rev-list", "--count", "HEAD").stdout, "1\n")

    def test_global_setting_runs_next_to_the_hook_of_the_repository(self):
        (self.repository / ".git/hooks/commit-msg").write_text("#!/bin/sh\necho own hook >&2\n")
        program = self.home / "main folder/commit-text"
        shutil.copytree(HERE, program)
        subprocess.run(["bash", str(program / "install.sh")], check=True, capture_output=True, env=self.environment)
        listed = subprocess.run(["git", "hook", "list", "commit-msg"], cwd=self.repository, check=False, capture_output=True, encoding="utf-8", env=self.environment)
        if "commit-text" not in listed.stdout:
            self.skipTest("this git is older than 2.54")
        self.change()
        errors = self.git("commit", "-m", "WP-1").stderr
        self.assertIn("own hook", errors)
        self.assertIn("ничего не останавливает", errors)
        shutil.rmtree(program)
        self.change("b.md")
        self.assertNotIn("Подсказка", self.git("commit", "-m", "WP-2").stderr)


if __name__ == "__main__":
    unittest.main()
