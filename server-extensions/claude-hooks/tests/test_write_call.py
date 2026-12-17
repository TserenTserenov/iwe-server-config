#!/usr/bin/env python3
"""Unit tests for lib/write_call.py (WP-561 F92, pilot decision 04.12.2026).

A conversation that changes nothing passes the Ritual and inbox gates; the
first write does not. Each case pins one command to read / bookkeeping / write.
Run: python3 .claude/hooks/tests/test_write_call.py
"""
import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "lib"))
from write_call import BOOKKEEPING, READ, WRITE, classify, classify_bash  # noqa: E402

WRITES = (
    "cat f > /tmp/copy.md",
    "echo x >> f",
    "git log --output=/tmp/log.txt",
    "git log --outp=/tmp/log.txt",
    "git show --textconv HEAD:n",
    "git diff --ext-diff",
    "git cat-file --filt HEAD:n",
    "git -c core.pager=sh log",
    "git fetch --upload-pack=/tmp/x origin",
    "X=--output=/tmp/x; git log $X",
    "git commit -m x",
    "git push",
    "git stash",
    "git checkout main",
    "sed -i '' 's/a/b/' f",
    "sed -n '1p;w /tmp/x' f",
    "sed 's/a/b/w out' f",
    "ls && rm -f /tmp/x",
    "grep x f | xargs rm",
    "find . -name x -delete",
    "awk '{print > \"f\"}' f",
    "echo $(touch /tmp/x)",
    "echo `touch /tmp/x`",
    "cat <<EOF\nx\nEOF",
    "git log\ntouch /tmp/x",
    "git log # comment\ntouch /tmp/x",
    "bash -c 'touch /tmp/x'",
    "python3 -c 'print(1)'",
    "PATH=/tmp/evil bash scripts/declare-intent.sh WP-77",
    "bash scripts/wp-inbox.sh add --to WP-77",
    "bash scripts/session-guard.sh close --wp WP-77",
    "bash scripts/commit-push.sh",
    "bash DS-my-strategy/scripts/ds-publish.sh /tmp/w normal",
    "gh pr create --title x",
    "gh pr merge 12",
    "gh api -X POST repos/o/r/issues",
    "curl -d a=b https://example.invalid",
    "ssh host 'rm -rf x'",
    # independent review 04.12: forms that a denylist let through
    "git branch -D foo -v",
    "git tag -l -d v1",
    "git stash drop list",
    "git worktree remove list",
    "git remote set-url origin x -v",
    "git config -l --unset user.name",
    "git fetch origin main:main",
    "git grep -O foo",
    "git --config-env=core.pager=X log",
    "timeout -s KILL 5 rm x",
    "nice -n 5 rm x",
    "env -u FOO rm x",
    "ls | xargs -I {} touch {}",
    "sudo rm x",
    "exec rm x",
    "nohup rm x",
    "eval rm x",
    "source ./x.sh",
    ". ./x.sh",
    "if true; then rm x; fi",
    "for f in a b; do rm $f; done",
    "X=rm; $X y",
    "${CMD} x",
    "bash -lc 'rm x'",
    "sh -xec 'rm x'",
    "python3 -Bc 'import os'",
    "python -",
    "python3 -m pip install x",
    "node --eval x",
    "perl -pe x f",
    "osascript -e x",
    "gh api repos/x/y -fbody=x",
    "gh api repos/x/y --input=file",
    "gh auth logout",
    "gh run download 5",
    "gh -R x/y pr merge 5",
    "curl -sd a=b https://example.invalid",
    "curl -so /tmp/x https://example.invalid",
    "curl --json {} https://example.invalid",
    "wget https://example.invalid",
    "sed -ni s/a/b/ f",
    "sed -Ei s/a/b/ f",
    "sed --in-place=.bak s/a/b/ f",
    "sed -e'w /tmp/x' f",
    "sed --expression='w /tmp/x' f",
    "sed -f script.sed f",
    "awk -i inplace '{print}' f",
    "awk -f prog.awk f",
    "sort -o f f",
    "uniq in.txt out.txt",
    "yq -i . f",
    "ruff format .",
    "prettier --write .",
    "psql -c 'delete from x'",
    "railway up",
    "docker run x",
    "/bin/rm x",
    "/usr/bin/tee f",
    "bash scripts/archive-done-wp.sh",
    "/tmp/evil/session-guard.sh open",
    "/tmp/evil/day-close-start.sh --agent kimi",
    "bash scripts/day-close-start.sh --abort token",
    "bash scripts/day-close-start.sh",
    "IWE_CLOSE_DATE=2020-01-01 bash scripts/day-close-start.sh --agent kimi",
    "IWE_SESSION_ID=a IWE_LEDGER_DIR=/tmp/e bash scripts/day-close-start.sh --agent kimi",
    "python3 /tmp/evil/declare-intent.sh",
    # second review 04.12
    "/bin/../bin/rm -rf x",
    "/usr//bin/git push",
    "/usr/sbin/chown x y",
    "/usr/libexec/PlistBuddy -c 'Set :a b' x.plist",
    "~/.local/bin/railway up",
    "./node_modules/.bin/prettier --write .",
    ".venv/bin/python -c 'import os'",
    "echo 'rm -rf x' | bash /dev/stdin",
    "printf x | python3 /dev/stdin",
    "./cat /etc/hosts",
    "rg --pre rm pattern dir",
    "rg --pre=./x.sh foo .",
    "sed -n 'w/tmp/x' f",
    "sed -n '1!w /tmp/x' f",
    "sed '$!e touch /tmp/x' f",
    "sed '/re/Iw /tmp/x' f",
    "sed '1~2w /tmp/x' f",
    "sed -ne'w /tmp/out' f",
    "sed --in-plac=.bak 's/a/b/' f",
    "sed --expr='w /tmp/x' f",
    "gh api -iXDELETE repos/o/r/git/refs/heads/x",
    "gh api repos/o/r/issues -if title=x",
    "sort -uo /tmp/out file",
    "O=-delete; find . $O",
    "RIPGREP_CONFIG_PATH=/tmp/c rg foo",
    "git fetch --set-upstream origin x",
    "bash scripts/publish_commit.sh x",
    "(cd /tmp && rm x)",
    "",
)
READS = (
    "git log",
    "git show HEAD",
    "git diff",
    "git status -sb",
    "git branch --show-current",
    "git -C /x --no-pager log --oneline",
    "git fetch -q origin",
    "python3 inbox/WP-561/f90-measure-stale-close-set.py ~/IWE --from 2026-11-28",
    "grep -n x f | cut -c1-200 | sort | uniq -c",
    "ls -la 2>&1 | head",
    "sed -n '1,40p' f",
    "sed 's/a/b/' f",
    "curl -s https://example.invalid",
    "gh pr view 12",
    "gh api repos/o/r/pulls",
    "find . -name '*.md'",
    "jq . f",
    "IWE_AGENT=claude-code bash scripts/agent-status-report.sh",
    "git branch -a -v",
    "git config --get user.name",
    "git stash list",
    "curl -sSL -H 'Accept: x' https://example.invalid",
    "gh -R o/r pr view 5",
    "gh auth status",
    "sort -u f",
    "uniq -c",
    "/usr/bin/grep x f",
    "python3 -I scripts/check.py --from 2026-11-28",
    "bash -eu scripts/check.sh",
    "git reflog",
    "git branch -r --contains abc123",
    "git branch --merged",
    "git symbolic-ref HEAD",
    "git --version",
    "awk '$3 > 5 {print $1}' f",
    "awk '/a|b/' f",
    "uniq -c -f 1 in.txt",
    "sed -n '$p' f",
    "sed -n '/x/,/y/p' f",
    "sed -E 's#a#b#g' f",
    "gh api repos/o/r/pulls --paginate --jq '.[].number'",
    "gh api -X GET repos/o/r",
    "cd /tmp",
    "ps aux",
    "(cd /tmp && git status)",
)
CODE_ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", ".."))
# The protocol's script paths (${IWE_SCRIPTS:-$HOME/IWE/scripts}) must resolve to this copy.
os.environ["IWE_SCRIPTS"] = os.path.join(CODE_ROOT, "scripts")
os.environ["IWE_WORKSPACE"] = CODE_ROOT
BOOKKEEPING_CALLS = (
    "bash scripts/session-guard.sh open --wp WP-77 --isolate",
    "bash scripts/session-guard.sh note-file x",
    "bash scripts/declare-intent.sh WP-77 --ritual agreed",
    "bash scripts/wp-inbox.sh mark --wp 77 --id 1",
    "bash scripts/wp-inbox.sh list --wp 77 --rev origin/main",
    "bash .claude/scripts/wp-sync-bundle.sh WP-77",
    '(cd DS-my-strategy && bash "${IWE_SCRIPTS:-$HOME/IWE/scripts}/session-guard.sh" open --wp WP-77 --isolate)',
    # WP-484 16.12: Day Close preparation and the mark it prints, before any session mark.
    "bash scripts/day-close-start.sh --agent kimi",
    "IWE_SESSION_ID=0f6c-11 bash scripts/day-close-start.sh --agent kimi",
    'bash "${IWE_SCRIPTS:-$HOME/IWE/scripts}/day-close-start.sh" --agent codex',
    (
        f"(cd /r/.iwe-runtime/isolated-worktrees/day-close && bash {CODE_ROOT}/scripts/session-guard.sh"
        " open --housekeeping day-close --agent codex)"
    ),
)


class ClassifyBash(unittest.TestCase):
    def test_writes(self):
        for cmd in WRITES:
            with self.subTest(cmd=cmd):
                self.assertEqual(classify_bash(cmd, CODE_ROOT)[0], WRITE)

    def test_reads(self):
        for cmd in READS:
            with self.subTest(cmd=cmd):
                self.assertEqual(classify_bash(cmd, CODE_ROOT)[0], READ)

    def test_bookkeeping(self):
        for cmd in BOOKKEEPING_CALLS:
            with self.subTest(cmd=cmd):
                self.assertEqual(classify_bash(cmd, CODE_ROOT)[0], BOOKKEEPING)

    def test_write_wins_over_bookkeeping_in_a_chain(self):
        kind, why = classify_bash("bash scripts/declare-intent.sh WP-77 && git commit -m x", CODE_ROOT)
        self.assertEqual(kind, WRITE)
        self.assertEqual(why, "git commit")


class ClassifyTools(unittest.TestCase):
    def test_read_tools(self):
        self.assertEqual(classify("Read", {"file_path": "/x"})[0], READ)
        self.assertEqual(classify("Grep", {"pattern": "x"})[0], READ)

    def test_edit_of_any_file_is_a_write(self):
        self.assertEqual(classify("Edit", {"file_path": "/r/scripts/x.sh"})[0], WRITE)
        self.assertEqual(classify("NotebookEdit", {"notebook_path": "/n.ipynb"})[0], WRITE)

    def test_edit_of_the_named_wp_card_and_inbox_is_triage(self):
        card = {"file_path": "/r/DS-my-strategy/inbox/WP-77/WP-77.md"}
        inbox = {"file_path": "/r/DS-my-strategy/inbox/WP-77/INBOX.md"}
        self.assertEqual(classify("Edit", card, named_wp="WP-77")[0], BOOKKEEPING)
        self.assertEqual(classify("Write", inbox, named_wp="WP-77")[0], BOOKKEEPING)

    def test_edit_of_another_wp_card_is_a_write(self):
        card = {"file_path": "/r/DS-my-strategy/inbox/WP-78/WP-78.md"}
        self.assertEqual(classify("Edit", card, named_wp="WP-77")[0], WRITE)
        self.assertEqual(classify("Edit", card)[0], WRITE)

    def test_journal_edits_and_publication_need_no_ritual(self):
        os.environ["IWE_SESSIONS_ROOT"] = "/r/MC-sessions"
        try:
            journal = {"file_path": "/r/MC-sessions/2026-12/2026-12-04-read-check.md"}
            self.assertEqual(classify("Write", journal)[0], BOOKKEEPING)
            self.assertEqual(classify("Edit", {"file_path": "/r/MC-sessions/00-index.md"})[0], WRITE)
            self.assertEqual(classify("Edit", {"file_path": "/r/MC-sessions/.git/config"})[0], WRITE)
            self.assertEqual(classify("Edit", {"file_path": "/r/MC-sessionsX/a.md"})[0], WRITE)
            for bad in ("/r/MC-sessions/.githooks/pre-commit", "/r/MC-sessions/.gitignore",
                        "/r/MC-sessions/00-INDEX.md", "/r/MC-sessions/.GIT/config",
                        "/r/MC-sessions/2026-12/tool.sh", "/r/MC-sessions/2026-12/../x.md"):
                self.assertEqual(classify("Edit", {"file_path": bad})[0], WRITE, bad)
        finally:
            del os.environ["IWE_SESSIONS_ROOT"]
        self.assertEqual(
            classify_bash("bash scripts/journal-publish.sh /r/MC-sessions/2026-12/a.md", CODE_ROOT)[0], BOOKKEEPING
        )
        self.assertEqual(classify_bash("bash /tmp/evil/journal-publish.sh x", CODE_ROOT)[0], WRITE)
        self.assertEqual(
            classify_bash("IWE_SESSIONS_ROOT=/r/repo bash scripts/journal-publish.sh /r/repo/docs", CODE_ROOT)[0], WRITE
        )
        self.assertEqual(classify_bash("IWE_DS_PUBLISH=/tmp/x.sh bash scripts/journal-publish.sh x", CODE_ROOT)[0], WRITE)

    def test_unknown_tool_is_a_write(self):
        self.assertEqual(classify("SomethingNew", {})[0], WRITE)


if __name__ == "__main__":
    unittest.main()
