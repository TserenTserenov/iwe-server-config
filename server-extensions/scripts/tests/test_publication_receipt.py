"""Real Git regressions for publication receipts (WP-561 F23)."""
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

SPEC = importlib.util.spec_from_file_location(
    "publication_receipt", Path(__file__).parents[1] / "lib/publication_receipt.py")
receipt = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(receipt)


class PublicationReceiptTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.repo = self.root / "repo"
        self.repo.mkdir()
        self.git("init", "-qb", "main")
        self.git("config", "user.name", "Test")
        self.git("config", "user.email", "test@example.invalid")
        self.git("remote", "add", "origin", str(self.root / "remote.git"))
        self.base = self.commit("a.txt", "base\n")
        self.sem = self.root / "codex-one.open"
        self.sem.write_text("agent: codex\nsession_id: one\nwp: WP-561\n")

    def git(self, *args):
        return subprocess.run(["git", "-C", str(self.repo), *args], check=True,
                              capture_output=True, text=True).stdout.strip()

    def commit(self, path, content):
        target = self.repo / path
        target.parent.mkdir(parents=True, exist_ok=True)
        if content is None:
            target.unlink()
        else:
            target.write_text(content)
        self.git("add", "--", path)
        self.git("-c", "commit.gpgsign=false", "commit", "-qm", "change " + path)
        return self.git("rev-parse", "HEAD")

    def claim(self, source):
        with self.sem.open("a") as out:
            out.write("commit: repo " + source + "\n")

    def published(self, commit):
        self.git("update-ref", "refs/remotes/origin/main", commit)

    def record(self, anchor):
        return receipt.record(self.repo, self.sem, "repo", anchor)

    def verify(self, source, remote):
        return receipt.verify(self.repo, self.sem, "repo", source, remote)

    def test_draft_pr_proof_requires_matching_live_pr_and_remote_head(self):
        remote = self.root / "remote.git"
        subprocess.run(["git", "init", "--bare", "-q", str(remote)], check=True)
        branch = "session-isolate/codex-wp561-f23"
        self.git("push", "-q", "origin", "HEAD:refs/heads/" + branch)
        self.claim(self.base)
        governance = self.root / "governance"
        sessions = self.root / "sessions"
        governance.mkdir()
        sessions.mkdir()
        with self.sem.open("a") as out:
            out.write("governance_worktree: " + str(governance) + "\n")
            out.write("orz_sessions_dir: " + str(sessions) + "\n")
        pr = {"state": "open", "draft": True, "merged_at": None,
              "head": {"sha": self.base, "ref": branch,
                       "repo": {"full_name": "TserenTserenov/repo"}},
              "base": {"ref": "main", "repo": {"full_name": "TserenTserenov/repo"}}}
        real_run = subprocess.run

        def verify_with(payload):
            def run(args, **kwargs):
                if args[:2] == ["gh", "api"]:
                    return subprocess.CompletedProcess(args, 0, json.dumps([payload]).encode())
                return real_run(args, **kwargs)

            def identity(path):
                if path == self.repo:
                    return self.repo / ".git", "github.com/TserenTserenov/repo"
                return path / ".git", "github.com/TserenTserenov/" + path.name

            with (patch.object(receipt, "repository_identity", side_effect=identity),
                  patch.object(receipt.subprocess, "run", side_effect=run)):
                return receipt.verify_review_pr(self.repo, self.sem, "repo", self.base, self.root)

        self.assertTrue(verify_with([pr]))
        with patch.dict(os.environ, {"GIT_CONFIG_COUNT": "1",
                                     "GIT_CONFIG_KEY_0": "remote.origin.url",
                                     "GIT_CONFIG_VALUE_0": str(self.root / "wrong.git")}):
            self.assertTrue(verify_with([pr]))
        original = self.sem.read_text()
        self.sem.write_text(original.replace(str(governance), str(self.repo)))
        self.assertFalse(verify_with([pr]))
        self.sem.write_text(original.replace("commit: repo " + self.base + "\n", ""))
        self.assertFalse(verify_with([pr]))
        self.sem.write_text(original)
        for changed in ({**pr, "draft": False}, {**pr, "state": "closed"},
                        {**pr, "head": {**pr["head"], "sha": "0" * 40}},
                        {**pr, "head": {**pr["head"], "ref": "foreign-branch"}},
                        {**pr, "base": {**pr["base"], "ref": "pilot"}}):
            self.assertFalse(verify_with([changed]))
        self.assertFalse(verify_with([pr, pr]))
        self.assertFalse(verify_with([]))
        self.git("push", "-q", "origin", "--delete", branch)
        self.assertFalse(verify_with([pr]))

    def test_handed_off_pr_proof_requires_open_pr_and_inbox_handoff(self):
        remote = self.root / "remote.git"
        subprocess.run(["git", "init", "--bare", "-q", str(remote)], check=True)
        branch = "wp561-feature"
        self.claim(self.base)
        review_fix = self.commit("b.txt", "review fix\n")
        self.git("push", "-q", "origin", "HEAD:refs/heads/" + branch)
        governance = self.root / "governance"
        sessions = self.root / "sessions"
        sessions.mkdir()
        subprocess.run(["git", "init", "-qb", "main", str(governance)], check=True)

        def inbox(wp, text, card=True):
            path = governance / "inbox" / wp / "INBOX.md"
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)
            if card:
                (path.parent / (wp + ".md")).write_text("---\nwp: " + wp + "\n---\n")
            subprocess.run(["git", "-C", str(governance), "add", "--", "inbox"], check=True)
            subprocess.run(["git", "-C", str(governance), "-c", "user.name=T",
                            "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false",
                            "commit", "-qm", "inbox"], check=True)

        def entry(sender, pointer):
            return ("# Ящик\n\n## И-1 · 2026-12-10 · из " + sender + " · новое\n"
                    "Указатель: " + pointer + "\nВыжимка: передано.\n")

        with self.sem.open("a") as out:
            out.write("governance_worktree: " + str(governance) + "\n")
            out.write("orz_sessions_dir: " + str(sessions) + "\n")
        pr = {"number": 1834, "state": "open", "draft": False, "merged_at": None,
              "head": {"sha": review_fix, "ref": branch,
                       "repo": {"full_name": "TserenTserenov/repo"}},
              "base": {"ref": "main", "repo": {"full_name": "TserenTserenov/repo"}}}
        real_run = subprocess.run

        def verify_with(payload, compare_status="ahead"):
            def run(args, **kwargs):
                if args[:2] == ["gh", "api"]:
                    if "/compare/" in args[-1]:
                        body = {"status": compare_status}
                    else:
                        body = [payload]
                    return subprocess.CompletedProcess(args, 0, json.dumps(body).encode())
                return real_run(args, **kwargs)

            def identity(path):
                if path == self.repo:
                    return self.repo / ".git", "github.com/TserenTserenov/repo"
                return path / ".git", "github.com/TserenTserenov/" + path.name

            with (patch.object(receipt, "repository_identity", side_effect=identity),
                  patch.object(receipt.subprocess, "run", side_effect=run)):
                return receipt.verify_handed_off_pr(self.repo, self.sem, "repo", self.base, self.root)

        inbox("WP-561", entry("WP-561", "repo #1834"))
        self.assertFalse(verify_with([pr]), "own WP inbox is not a handoff")
        inbox("WP-9999", entry("WP-561", "repo #1834"), card=False)
        self.assertFalse(verify_with([pr]), "an inbox without a WP card is no receiver")
        inbox("WP-529", entry("WP-592", "repo #1834"))
        self.assertFalse(verify_with([pr]), "entry from another WP is not this session's handoff")
        inbox("WP-529", entry("WP-561", "repo #18345"))
        self.assertFalse(verify_with([pr]), "a different PR number does not match")
        inbox("WP-529", entry("WP-561", "https://github.com/TserenTserenov/repo/pull/1834"))
        self.assertTrue(verify_with([pr]))
        inbox("WP-529", entry("РП-561", "repo #1834"))
        self.assertTrue(verify_with([pr]))
        self.assertFalse(verify_with([pr], compare_status="diverged"))
        for changed in ({**pr, "state": "closed"},
                        {**pr, "merged_at": "2026-12-10T20:06:31Z"},
                        {**pr, "head": {**pr["head"], "sha": "0" * 40}},
                        {**pr, "base": {**pr["base"], "ref": "pilot"}}):
            self.assertFalse(verify_with([changed]))
        self.assertFalse(verify_with([]))
        original = self.sem.read_text()
        self.sem.write_text(original.replace("commit: repo " + self.base + "\n", ""))
        self.assertFalse(verify_with([pr]), "unclaimed commit is never proven")
        self.sem.write_text(original)
        self.git("push", "-q", "origin", "--delete", branch)
        self.assertFalse(verify_with([pr]), "deleted PR branch is not alive")

    def test_merged_pr_proof_needs_the_claim_in_a_pr_merged_into_the_default_branch(self):
        # WP-484 Ф367: a squash merge into master left three claims of a session unproven.
        self.base = self.commit("doomed.txt", "present before the PR\n")
        deletion = self.commit("a.txt", None)
        self.git("reset", "-q", "--hard", self.base)
        replaced = self.commit("a.txt", "first version\n")
        self.git("reset", "-q", "--hard", self.base)
        in_pr = self.commit("a.txt", "second version\n")
        self.git("reset", "-q", "--hard", self.base)
        dropped = self.commit("dropped.txt", "left out of the PR before the merge\n")
        self.git("reset", "-q", "--hard", self.base)
        removed = self.commit("doomed.txt", "changed by the claim\n")
        self.git("reset", "-q", "--hard", self.base)
        self.git("rm", "-q", "--", "doomed.txt")
        merge = self.commit("a.txt", "squash after review\n")
        unrelated = self.commit("b.txt", "never sent\n")
        self.git("update-ref", "refs/remotes/origin/master", merge)
        self.git("symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/master")
        for source in (replaced, in_pr, unrelated, dropped, removed, deletion):
            self.claim(source)
        for key in ("governance_worktree", "orz_sessions_dir"):
            (self.root / key).mkdir()
            with self.sem.open("a") as out:
                out.write(key + ": " + str(self.root / key) + "\n")
        node = {"number": 54, "baseRefName": "master", "mergeCommit": {"oid": merge},
                "commits": {"nodes": [{"commit": {"oid": in_pr}}]},
                "timelineItems": {"nodes": [{"beforeCommit": {"oid": replaced}},
                                            {"beforeCommit": {"oid": dropped}},
                                            {"beforeCommit": {"oid": removed}},
                                            {"beforeCommit": {"oid": deletion}}, {"beforeCommit": None}]}}
        real_run = subprocess.run

        def verify(source, pr=node, remote=merge, origin="github.com/aisystant/repo", code=0):
            def run(args, **kwargs):
                if args[:3] == ["gh", "api", "graphql"]:
                    body = {"data": {"repository": {"pullRequests": {"nodes": [pr]}}}}
                    return subprocess.CompletedProcess(args, code, json.dumps(body).encode(), b"offline")
                return real_run(args, **kwargs)

            def identity(path):
                return path / ".git", origin if path == self.repo else "github.com/aisystant/" + path.name

            with (patch.object(receipt, "repository_identity", side_effect=identity),
                  patch.object(receipt.subprocess, "run", side_effect=run)):
                return receipt.verify_merged_pr(self.repo, self.sem, "repo", source, remote)

        self.assertTrue(verify(in_pr))
        self.assertTrue(verify(replaced), "a head replaced by force-push belongs to the PR")
        self.assertFalse(verify(dropped), "its file never reached the default branch")
        self.assertFalse(verify(removed), "the merge deleted the file the claim changed")
        self.assertFalse(verify(deletion), "the merge kept the file the claim deleted")
        self.assertFalse(verify(unrelated), "a commit outside the PR is not delivered by it")
        self.assertFalse(verify(in_pr, pr={**node, "baseRefName": "feature"}))
        self.assertFalse(verify(in_pr, pr={**node, "mergeCommit": None}))
        self.assertFalse(verify(in_pr, remote=self.base), "the merge must be in the fetched branch")
        self.assertFalse(verify(in_pr, origin="github.com/stranger/repo"))
        self.assertFalse(verify(in_pr, origin="github.com/aisystant/governance_worktree"),
                         "the governance repository is proven only by its own branch")
        with self.assertRaises(receipt.ProofError):
            verify(in_pr, code=1)
        with self.assertRaises(receipt.ProofError):
            verify(self.base)

    def test_line_superset_proves_only_exact_unique_replacements(self):
        def commit_files(message, inputs):
            for name, content in inputs.items():
                (self.repo / name).write_text(content)
                self.git("add", "--", name)
            self.git("-c", "commit.gpgsign=false", "commit", "-qm", message)
            return self.git("rev-parse", "HEAD")

        baseline = commit_files("baseline requirements", {
            "requirements.in": "head\naiohttp==3.14.1\ntail\n",
            "requirements.txt": "head\nmiddle\nanyio==4.13.0\ntail\n"})
        source = commit_files("two replacements", {
            "requirements.in": "head\naiohttp==3.14.3\ntail\n",
            "requirements.txt": "head\nmiddle\nanyio==4.14.2\ntail\n"})
        self.claim(source)
        self.git("checkout", "-q", "--detach", baseline)
        anchor = commit_files("two replacements plus independent changes", {
            "requirements.in": "head\naiohttp==3.14.3\ntail\nextra\n",
            "requirements.txt": "new head\nmiddle\nanyio==4.14.2\ntail\n"})
        with (patch.object(receipt, "BOT_REPO", "repo"),
              patch.object(receipt, "BOT_SOURCE", source),
              patch.object(receipt, "BOT_ANCHOR", anchor),
              patch.object(receipt, "repository_identity",
                           return_value=(self.repo / ".git", "github.com/aisystant/aist_bot"))):
            saved = receipt.bot_line_superset_receipt(
                self.repo, self.sem.read_bytes(), "repo", source, anchor, receipt.BOT_REF)
            self.assertEqual(saved["proof"], "exact-line-superset")
            self.assertEqual(receipt.reconstruct_receipt(
                self.repo, self.sem.read_bytes(), "repo", source, saved, receipt.BOT_REF), saved)
            original = self.sem.read_text()
            self.git("update-ref", "refs/remotes/origin/new-architecture", anchor)
            self.sem.write_text(original + receipt.PREFIX + json.dumps(saved) + "\n")
            self.assertTrue(receipt.verify(self.repo, self.sem, "repo", source,
                                           anchor, receipt.BOT_REF))
            forged = {**saved, "proof": "exact-commit"}
            self.sem.write_text(original + receipt.PREFIX + json.dumps(forged) + "\n")
            self.assertFalse(receipt.verify(self.repo, self.sem, "repo", source,
                                            anchor, receipt.BOT_REF))
            self.git("checkout", "-q", "--detach", baseline)
            damaged = commit_files("different replacement", {
                "requirements.in": "head\naiohttp==3.14.4\ntail\nextra\n",
                "requirements.txt": "new head\nmiddle\nanyio==4.14.3\ntail\n"})
            with patch.object(receipt, "BOT_ANCHOR", damaged):
                with self.assertRaises(receipt.ProofError):
                    receipt.bot_line_superset_receipt(
                        self.repo, self.sem.read_bytes(), "repo", source, damaged, receipt.BOT_REF)

    def test_new_architecture_receipt_requires_fresh_default_head(self):
        remote = self.root / "remote.git"
        subprocess.run(["git", "init", "--bare", "-q", str(remote)], check=True)
        self.git("push", "-q", "origin", "HEAD:refs/heads/new-architecture")
        subprocess.run(["git", "-C", str(remote), "symbolic-ref", "HEAD",
                        "refs/heads/main"], check=True)
        with patch.object(receipt, "repository_identity",
                          return_value=(self.repo / ".git", "github.com/aisystant/aist_bot")):
            with self.assertRaises(receipt.ProofError):
                receipt.fetch_target(self.repo, receipt.BOT_REF)
            subprocess.run(["git", "-C", str(remote), "symbolic-ref", "HEAD",
                            receipt.BOT_REF], check=True)
            self.assertEqual(receipt.fetch_target(self.repo, receipt.BOT_REF), self.base)

    def test_later_replacement_preserves_historical_delivery(self):
        source = self.commit("a.txt", "mine\n")
        self.claim(source)
        self.published(source)
        self.assertEqual(self.record(source), 1)
        later = self.commit("a.txt", "later writer\n")
        self.published(later)
        self.assertTrue(self.verify(source, later))
        self.assertEqual(self.record(later), 0)

    def squash_series(self):
        first = self.commit("a.txt", "initial implementation\n")
        second = self.commit("a.txt", "review correction\n")
        tip = self.commit("b.txt", "regression test\n")
        for source in (first, second, tip):
            self.claim(source)
        self.git("checkout", "-q", "--detach", self.base)
        self.commit("concurrent.txt", "another writer\n")
        self.git("merge", "--squash", tip)
        self.git("-c", "commit.gpgsign=false", "commit", "-qm", "squashed PR")
        anchor = self.git("rev-parse", "HEAD")
        self.published(anchor)
        return (first, second, tip), anchor

    def replay_onto_main(self, source, index):
        """Deliver one commit the way the publisher does: on top of foreign work."""
        self.git("checkout", "-q", "main")
        self.commit("foreign-%d.txt" % index, "foreign\n")
        self.git("cherry-pick", source)
        anchor = self.git("rev-parse", "HEAD")
        self.published(anchor)
        return anchor

    def side_branch_series(self, count):
        self.git("checkout", "-qb", "session")
        return [self.commit("note-%d.txt" % index, "note\n") for index in range(count)]

    def saved_receipts(self):
        return [json.loads(line[len(receipt.PREFIX):]) for line in self.sem.read_text().splitlines()
                if line.startswith(receipt.PREFIX)]

    def test_one_by_one_publication_keeps_one_replay_receipt_per_source(self):
        sources = self.side_branch_series(6)
        for index, source in enumerate(sources):
            anchor = self.replay_onto_main(source, index)
            self.claim(source)
            self.assertEqual(self.record(anchor), 1)
            self.assertEqual(len(self.saved_receipts()), index + 1)
        self.assertEqual({item["proof"] for item in self.saved_receipts()}, {"exact-replay"})
        self.assertTrue(all(self.verify(source, anchor) for source in sources))
        self.assertEqual(self.record(anchor), 0)

    def test_squash_of_two_changes_keeps_series_proof_for_both(self):
        first, second = self.side_branch_series(2)
        self.claim(first)
        self.claim(second)
        self.git("checkout", "-q", "main")
        self.git("merge", "--squash", second)
        self.git("-c", "commit.gpgsign=false", "commit", "-qm", "squash")
        anchor = self.git("rev-parse", "HEAD")
        self.published(anchor)
        self.assertEqual(self.record(anchor), 2)
        self.assertEqual({item["proof"] for item in self.saved_receipts()}, {"exact-squash-series"})

    def test_publishing_only_the_first_change_does_not_prove_the_second(self):
        first, second = self.side_branch_series(2)
        self.claim(first)
        self.claim(second)
        anchor = self.replay_onto_main(first, 0)
        self.assertEqual(self.record(anchor), 1)
        self.assertTrue(self.verify(first, anchor))
        self.assertFalse(self.verify(second, anchor))

    def test_squash_proves_final_owned_series_including_review_corrections(self):
        sources, anchor = self.squash_series()
        before = self.sem.read_bytes()
        self.assertEqual(self.record(anchor), 3)
        self.assertTrue(self.sem.read_bytes().startswith(before))
        self.assertTrue(all(self.verify(source, anchor) for source in sources))
        saved = [json.loads(line[len(receipt.PREFIX):]) for line in self.sem.read_text().splitlines()
                 if line.startswith(receipt.PREFIX)]
        self.assertEqual({item["proof"] for item in saved}, {"exact-squash-series"})
        self.assertTrue(all(item["series_commits"] == list(sources) for item in saved))
        later = self.commit("a.txt", "later legitimate edit\n")
        self.published(later)
        self.assertTrue(all(self.verify(source, later) for source in sources))

    def test_squash_missing_or_foreign_intermediate_claim_is_rejected(self):
        sources, anchor = self.squash_series()
        self.sem.write_text(self.sem.read_text().replace("commit: repo " + sources[1] + "\n", ""))
        before = self.sem.read_bytes()
        with self.assertRaises(receipt.ProofError):
            self.record(anchor)
        self.assertEqual(self.sem.read_bytes(), before)
        self.assertFalse(self.verify(sources[0], anchor))

    def test_squash_receipt_tampering_and_lost_final_hunk_are_rejected(self):
        sources, anchor = self.squash_series()
        self.record(anchor)
        original = self.sem.read_text()
        self.sem.write_text(original.replace('"series_commits":["' + sources[0],
                                            '"series_commits":["' + self.base))
        self.assertFalse(self.verify(sources[0], anchor))
        self.sem.write_text(original)
        self.git("checkout", "-q", "--detach", anchor + "^")
        partial = self.commit("a.txt", "review correction\n")
        self.published(partial)
        self.assertFalse(self.verify(sources[0], partial))
        with self.assertRaises(receipt.ProofError):
            self.record(partial)

    def test_squash_independent_claim_stays_unproven_and_empty_series_is_rejected(self):
        sources, anchor = self.squash_series()
        self.git("checkout", "-q", "--detach", self.base)
        foreign = self.commit("other.txt", "separate branch\n")
        self.claim(foreign)
        self.assertEqual(self.record(anchor), len(sources))
        self.assertTrue(all(self.verify(source, anchor) for source in sources))
        self.assertFalse(self.verify(foreign, anchor))
        self.sem.write_text("agent: codex\nsession_id: one\n")
        self.git("checkout", "-q", "--detach", sources[0])
        reverted = self.commit("a.txt", "base\n")
        self.claim(sources[0])
        self.claim(reverted)
        with self.assertRaises(receipt.ProofError):
            receipt.owned_chain(self.repo, self.sem.read_bytes(), "repo", sources[0])

    def test_squash_unpublished_anchor_is_not_delivery(self):
        sources, anchor = self.squash_series()
        self.published(self.base)
        before = self.sem.read_bytes()
        with self.assertRaises(receipt.ProofError):
            self.record(anchor)
        self.assertEqual(self.sem.read_bytes(), before)
        self.assertFalse(self.verify(sources[0], self.base))

    def test_published_squash_prefix_does_not_publish_later_work(self):
        first = self.commit("a.txt", "first\n")
        second = self.commit("b.txt", "second\n")
        self.git("checkout", "-q", "--detach", self.base)
        self.git("merge", "--squash", second)
        self.git("-c", "commit.gpgsign=false", "commit", "-qm", "published prefix")
        anchor = self.git("rev-parse", "HEAD")
        self.published(anchor)
        self.git("checkout", "-q", "--detach", second)
        later = self.commit("a.txt", "unpublished continuation\n")
        for source in (first, second, later):
            self.claim(source)
        self.assertEqual(self.record(anchor), 2)
        self.assertTrue(self.verify(first, anchor))
        self.assertTrue(self.verify(second, anchor))
        self.assertFalse(self.verify(later, anchor))
        saved = [json.loads(line[len(receipt.PREFIX):]) for line in self.sem.read_text().splitlines()
                 if line.startswith(receipt.PREFIX)]
        self.assertTrue(all(item["series_commits"] == [first, second] for item in saved))

    def rebased_squash_series(self):
        first = self.commit("a.txt", "first\n")
        second = self.commit("b.txt", "second\n")
        # A rewritten base has a different OID but the identical complete tree.
        base_tree = self.git("rev-parse", self.base + "^{tree}")
        rewritten = self.git("commit-tree", base_tree, "-p", self.base, "-m", "rewritten base")
        self.git("checkout", "-q", "--detach", rewritten)
        alias_first = self.commit("a.txt", "first\n")
        alias_second = self.commit("b.txt", "second\n")
        correction = self.commit("a.txt", "review correction\n")
        for source in (first, second, alias_first, alias_second, correction):
            self.claim(source)
        self.git("checkout", "-q", "--detach", rewritten)
        self.git("merge", "--squash", correction)
        self.git("-c", "commit.gpgsign=false", "commit", "-qm", "published rebased series")
        anchor = self.git("rev-parse", "HEAD")
        self.published(anchor)
        return (first, second), (alias_first, alias_second, correction), anchor

    def test_squash_prefix_rejects_ambiguous_matching_trees(self):
        first = self.commit("a.txt", "first\n")
        second = self.commit("b.txt", "second\n")
        third = self.commit("a.txt", "temporary\n")
        fourth = self.commit("a.txt", "first\n")
        fifth = self.commit("c.txt", "unpublished tail\n")
        for source in (first, second, third, fourth, fifth):
            self.claim(source)
        self.git("checkout", "-q", "--detach", self.base)
        self.git("merge", "--squash", second)
        self.git("-c", "commit.gpgsign=false", "commit", "-qm", "ambiguous prefix")
        anchor = self.git("rev-parse", "HEAD")
        self.published(anchor)
        with self.assertRaisesRegex(receipt.ProofError, "does not reproduce"):
            receipt.squash_receipt(self.repo, self.sem.read_bytes(), "repo", first,
                                   anchor, receipt.MAIN_REF)

    def test_exact_rebased_claims_are_proven_by_owned_squash_series(self):
        originals, aliases, anchor = self.rebased_squash_series()
        self.assertEqual(self.record(anchor), 5)
        self.assertTrue(all(self.verify(source, anchor) for source in originals + aliases))
        saved = [json.loads(line[len(receipt.PREFIX):]) for line in self.sem.read_text().splitlines()
                 if line.startswith(receipt.PREFIX)]
        rebased = [item for item in saved if item["proof"] == "exact-rebased-squash-series"]
        self.assertEqual({item["source_commit"] for item in rebased}, set(originals))
        self.assertTrue(all(item["series_commits"] == list(aliases) for item in rebased))
        later = self.commit("a.txt", "another writer\n")
        self.published(later)
        self.assertTrue(all(self.verify(source, later) for source in originals))

    def test_rebased_squash_rejects_unclaimed_alias_or_source_and_tampering(self):
        originals, aliases, anchor = self.rebased_squash_series()
        self.record(anchor)
        valid = self.sem.read_text()
        for missing in (originals[0], aliases[0], aliases[1]):
            with self.subTest(missing=missing):
                self.sem.write_text(valid.replace("commit: repo " + missing + "\n", ""))
                self.assertFalse(self.verify(originals[0], anchor))
        self.sem.write_text(valid.replace('"series_source":"' + aliases[0],
                                         '"series_source":"' + aliases[1]))
        self.assertFalse(self.verify(originals[0], anchor))
        self.sem.write_text(valid)
        self.published(self.base)
        self.assertFalse(self.verify(originals[0], self.base))
        with self.assertRaises(receipt.ProofError):
            self.record(anchor)

    def test_rebased_squash_rejects_equal_after_tree_with_different_before_tree(self):
        originals, aliases, anchor = self.rebased_squash_series()
        self.git("checkout", "-q", "--detach", self.base)
        self.commit("foreign.txt", "foreign base\n")
        self.git("read-tree", "--reset", "-u", originals[0])
        self.git("-c", "commit.gpgsign=false", "commit", "-qm", "same result, different change")
        different = self.git("rev-parse", "HEAD")
        self.claim(different)
        self.assertEqual(self.git("rev-parse", different + "^{tree}"),
                         self.git("rev-parse", originals[0] + "^{tree}"))
        with self.assertRaisesRegex(receipt.ProofError, "both complete trees"):
            receipt.rebased_squash_receipt(self.repo, self.sem.read_bytes(), "repo",
                                           different, aliases[0], anchor, receipt.MAIN_REF)

    def test_unavailable_alias_does_not_hide_exact_historical_replay(self):
        source = self.commit("a.txt", "own change\n")
        self.claim(source)
        self.claim("f" * 40)
        self.git("checkout", "-q", "--detach", self.base)
        self.commit("other.txt", "concurrent change\n")
        self.git("cherry-pick", source)
        anchor = self.git("rev-parse", "HEAD")
        self.published(anchor)
        evidence = receipt.find_receipt(self.repo, self.sem.read_bytes(), "repo", source, anchor)
        self.assertEqual(evidence["proof"], "exact-replay")
        self.assertEqual(evidence["source_commit"], source)
        self.assertFalse(self.verify("f" * 40, anchor))

    def test_fetch_uses_global_transport_config_but_proof_stays_isolated(self):
        remote = self.root / "remote.git"
        subprocess.run(["git", "clone", "--bare", "-q", str(self.repo), str(remote)], check=True)
        config_home = self.root / "auth-home"
        config_home.mkdir()
        # URL routing stands in for credential-helper configuration without
        # introducing any credentials or contacting an external server.
        (config_home / ".gitconfig").write_text(
            '[url "' + remote.as_uri() + '"]\n\tinsteadOf = fixture:private\n')
        self.git("remote", "set-url", "origin", "fixture:private")
        with patch.dict(os.environ, {"HOME": str(config_home)}):
            self.assertEqual(receipt.fetch_target(self.repo, receipt.MAIN_REF), self.base)
            self.assertEqual(receipt.git_env()["GIT_CONFIG_GLOBAL"], os.devnull)

    def test_guard_records_only_the_selected_session_and_close_reader_accepts(self):
        remote = self.root / 'remote.git'
        subprocess.run(['git', 'init', '--bare', '-q', str(remote)], check=True)
        source = self.commit('a.txt', 'mine')
        self.git('push', '-q', 'origin', 'HEAD:main')
        session_dir = self.root / '.iwe-runtime/sessions'
        session_dir.mkdir(parents=True)
        self.sem = session_dir / 'codex-one.open'
        self.sem.write_text('agent: codex\nsession_id: one\nwp: WP-561\n')
        self.claim(source)
        other = session_dir / 'codex-other.open'
        other.write_text('agent: codex\nsession_id: other\nwp: WP-561\n')
        before = other.read_bytes()
        guard = Path(__file__).parents[1] / 'session-guard.sh'
        env = {**os.environ, 'IWE_ROOT': str(self.root), 'IWE_GOVERNANCE_REPO': 'repo'}
        result = subprocess.run(['bash', str(guard), 'note-publication', source, '--repo', 'repo',
                                 '--agent', 'codex', '--session-id', 'one'],
                                env=env, cwd=self.repo, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(other.read_bytes(), before)
        self.assertTrue(self.verify(source, source))
        # Call the actual close proof reader without invoking unrelated close
        # ritual transitions; its legacy resolvers are the production functions.
        script = guard.read_text()
        names = ['_resolve_repo_checkout', '_publication_receipt_tool',
                 '_record_publication_receipts', '_claimed_commits_have_publish_proof']
        functions = []
        for name in names:
            body = script.split(name + '() {', 1)[1].split('\n}', 1)[0]
            functions.append(name + '() {' + body + '\n}')
        # Library location is otherwise relative to the extracted shell file.
        functions[1] = '_publication_receipt_tool() { python3 "$RECEIPT_TOOL" "$@"; }'
        env.update(RECEIPT_TOOL=str(guard.parent / 'lib/publication_receipt.py'),
                   GOV_REPO='repo')
        result = subprocess.run(['bash', '-c', '\n'.join(functions) +
                                 '\n_claimed_commits_have_publish_proof "$1"', 'close-proof', str(self.sem)],
                                env=env, cwd=self.repo, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_remote_change_during_proof_refuses(self):
        source = self.commit('a.txt', 'mine')
        self.claim(source)
        self.published(source)
        self.record(source)
        original = receipt.receipt

        def move_remote(*args):
            result = original(*args)
            self.published(self.base)
            return result

        with patch.object(receipt, 'receipt', side_effect=move_remote):
            self.assertFalse(self.verify(source, source))

    def test_prepared_inventory_is_bound_to_its_session_and_repository(self):
        source = self.commit('a.txt', 'prepared source')
        with self.sem.open('a') as out:
            out.write('close_delivery_version: isolate-push/v2\n'
                      'close_delivery_session_id: one\n'
                      'close_delivery_target_ref: refs/heads/main\n'
                      'close_delivery_common_dir: ' + str(self.repo / '.git') + '\n'
                      'close_delivery_source_commits: ' + json.dumps([source]) + '\n')
        self.published(source)
        self.assertEqual(self.record(source), 1)
        self.assertTrue(self.verify(source, source))
        self.sem.write_text(self.sem.read_text().replace('close_delivery_session_id: one',
                                                       'close_delivery_session_id: other'))
        self.assertFalse(self.verify(source, source))

    def prepared_replay_history(self, pending_paths=()):
        remote = self.root / 'remote.git'
        subprocess.run(['git', 'init', '--bare', '-q', str(remote)], check=True)
        base = self.commit('b.txt', 'base\n')
        for path in ('a.txt', 'b.txt'):
            (self.repo / path).write_text('mine\n')
        self.git('add', '--', 'a.txt', 'b.txt')
        self.git('-c', 'commit.gpgsign=false', 'commit', '-qm', 'two source changes')
        source = self.git('rev-parse', 'HEAD')
        sources = [source]
        for path in pending_paths:
            sources.append(self.commit(path, 'still to publish\n'))
        self.sem.write_text(
            'agent: codex\nsession_id: one\nwp: WP-561\n'
            'close_delivery_version: isolate-push/v2\n'
            'close_delivery_session_id: one\n'
            'close_delivery_target_ref: refs/heads/main\n'
            'close_delivery_common_dir: ' + str(self.repo / '.git') + '\n'
            'close_delivery_source_base: ' + base + '\n'
            'close_delivery_source_head: ' + sources[-1] + '\n'
            'close_delivery_source_commits: ' + json.dumps(sources) + '\n')
        self.git('checkout', '-q', '--detach', base)
        self.commit('a.txt', 'mine\n')
        # The real cherry-pick contains only b.txt because a.txt is already
        # delivered. Its patch-id differs, but exact replay proves both paths.
        self.git('-c', 'commit.gpgsign=false', 'cherry-pick', source)
        anchor = self.git('rev-parse', 'HEAD')
        self.git('push', '-q', 'origin', 'HEAD:refs/heads/main')
        self.assertEqual(self.git('cherry', anchor, source, source + '^'), '+ ' + source)
        self.assertEqual(self.record(anchor), 1)
        self.assertTrue(self.verify(source, anchor))
        self.commit('a.txt', 'later writer\n')
        superseded = self.commit('b.txt', 'later writer\n')
        self.git('push', '-q', 'origin', 'HEAD:main')
        self.git('checkout', '-q', '--detach', sources[-1])
        return sources, superseded

    def publish_prepared(self):
        guard = Path(__file__).parents[1] / 'session-guard.sh'
        script = guard.read_text()
        names = ['normalize_remote_url', '_unique_record_field', '_resolve_repo_checkout',
                 '_record_publication_receipts', '_receipt_checkout_has_publish_proof',
                 '_prepared_source_set_has_publish_proof', '_publish_prepared_source']
        functions = []
        for name in names:
            body = script.split(name + '() {', 1)[1].split('\n}', 1)[0]
            functions.append(name + '() {' + body + '\n}')
        functions.append('_publication_receipt_tool() { python3 "$RECEIPT_TOOL" "$@"; }')
        publisher = self.root / 'publisher.sh'
        publisher.write_text('''#!/usr/bin/env bash
set -euo pipefail
printf '%s\\n' "$4" >> "$PUBLISH_LOG"
target=$(mktemp -d "$PUBLISH_TMP/publish.XXXXXX")
git -C "$1" worktree add --quiet --detach "$target" refs/remotes/origin/main
trap 'git -C "$1" worktree remove --force "$target" >/dev/null 2>&1' EXIT
git -C "$target" -c commit.gpgsign=false cherry-pick "$4"
git -C "$target" push --quiet origin HEAD:main
''')
        publisher.chmod(0o700)
        env = {**os.environ, 'IWE_ROOT': str(self.root), 'GOV_REPO': 'repo',
               'RECEIPT_TOOL': str(guard.parent / 'lib/publication_receipt.py'),
               'PUBLISH_LOG': str(self.root / 'published.log'), 'PUBLISH_TMP': str(self.root)}
        # Assert that the fixture actually needs the new proof, then exercise
        # the production helper with real fetch, proof, cherry-pick and push.
        commands = '''
if _prepared_source_set_has_publish_proof "$1" "$2"; then
    echo 'fixture unexpectedly passes legacy proof' >&2
    exit 97
fi
_publish_prepared_source "$1" "$2" "$3"
'''
        return subprocess.run(['bash', '-c', '\n'.join(functions) + commands,
                               'prepared-publish', str(self.sem), str(self.repo), str(publisher)],
                              env=env, cwd=self.repo, capture_output=True, text=True, timeout=90)

    def test_prepared_publish_recovers_historical_receipt_before_replay(self):
        sources, superseded = self.prepared_replay_history()
        # Recovery also works if the previous attempt delivered the source
        # but crashed before writing its optional receipt.
        self.sem.write_text(''.join(line for line in self.sem.read_text().splitlines(keepends=True)
                                    if not line.startswith(receipt.PREFIX)))
        result = self.publish_prepared()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertFalse((self.root / 'published.log').exists())
        self.assertTrue(self.verify(sources[0], superseded))
        self.assertEqual(self.git('rev-parse', 'refs/remotes/origin/main'), superseded)
        self.assertEqual(self.git('rev-parse', 'HEAD'), sources[-1])
        self.assertEqual(self.git('status', '--porcelain'), '')

    def test_prepared_publish_skips_proven_prefix_and_delivers_remaining_source(self):
        sources, superseded = self.prepared_replay_history(('remaining.txt',))
        self.assertFalse(self.verify(sources[-1], superseded))
        self.assertFalse(receipt.verify_checkout(self.repo, self.sem, 'repo', superseded))
        result = self.publish_prepared()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((self.root / 'published.log').read_text().splitlines(), sources[1:])
        self.git('fetch', '-q', 'origin', '+refs/heads/main:refs/remotes/origin/main')
        self.assertEqual(self.git('show', 'origin/main:remaining.txt'), 'still to publish')
        for path in ('a.txt', 'b.txt'):
            self.assertEqual(self.git('show', 'origin/main:' + path), 'later writer')
        self.assertEqual(self.git('rev-parse', 'HEAD'), sources[-1])
        self.assertEqual(self.git('status', '--porcelain'), '')

    def test_checkout_becomes_dirty_during_verification_refuses(self):
        source = self.commit('a.txt', 'mine')
        self.claim(source)
        self.git('checkout', '-q', '--detach', self.base)
        self.commit('unrelated.txt', 'parallel')
        self.git('-c', 'commit.gpgsign=false', 'cherry-pick', source)
        anchor = self.git('rev-parse', 'HEAD')
        self.published(anchor)
        self.record(anchor)
        self.git('checkout', '-q', '--detach', source)
        original = receipt.verify

        def dirty_after_proof(*args):
            result = original(*args)
            (self.repo / 'a.txt').write_text('not committed')
            return result

        with patch.object(receipt, 'verify', side_effect=dirty_after_proof):
            self.assertFalse(receipt.verify_checkout(self.repo, self.sem, 'repo', anchor))

    def test_receipt_does_not_store_origin_credentials(self):
        self.git('remote', 'set-url', 'origin', 'https://user:secret@example.invalid/repo')
        source = self.commit('a.txt', 'mine')
        self.claim(source)
        self.published(source)
        self.record(source)
        self.assertNotIn('secret', self.sem.read_text())
        with self.sem.open('a') as out:
            out.write(receipt.PREFIX + '[]\n')
        self.assertTrue(self.verify(source, source))

    def test_unpublished_claim_cannot_borrow_same_path(self):
        source = self.commit("a.txt", "mine\n")
        self.claim(source)
        self.git("checkout", "-q", "--detach", self.base)
        other = self.commit("a.txt", "other\n")
        self.published(other)
        before = self.sem.read_bytes()
        with self.assertRaisesRegex(receipt.ProofError, "no claimed change"):
            self.record(other)
        self.assertEqual(before, self.sem.read_bytes())
        self.assertFalse(self.verify(source, other))

    def test_replay_with_concurrent_change_and_late_replacement(self):
        source = self.commit("a.txt", "mine\n")
        self.claim(source)
        self.git("checkout", "-q", "--detach", self.base)
        self.commit("unrelated.txt", "parallel\n")
        self.git("-c", "commit.gpgsign=false", "cherry-pick", source)
        anchor = self.git("rev-parse", "HEAD")
        self.assertNotEqual(anchor, source)
        self.published(anchor)
        self.assertEqual(self.record(anchor), 1)
        later = self.commit("a.txt", "superseded\n")
        self.published(later)
        self.assertTrue(self.verify(source, later))
        self.git("checkout", "-q", "--detach", source)
        self.assertTrue(receipt.verify_checkout(self.repo, self.sem, "repo", later))

    def test_delete_and_rename_have_exact_path_evidence(self):
        deleted = self.commit("a.txt", None)
        self.claim(deleted)
        self.published(deleted)
        self.record(deleted)
        self.assertTrue(self.verify(deleted, deleted))
        data = json.loads(self.sem.read_text().split(receipt.PREFIX)[1].splitlines()[0])
        self.assertEqual(data["published_paths"], [{"path": "a.txt", "entry": None}])
        self.commit("old.txt", "name\n")
        self.git("mv", "old.txt", "new.txt")
        self.git("-c", "commit.gpgsign=false", "commit", "-qm", "rename")
        renamed = self.git("rev-parse", "HEAD")
        self.claim(renamed)
        self.published(renamed)
        self.record(renamed)
        self.assertTrue(self.verify(renamed, renamed))
        self.assertEqual(set(receipt.changed_paths(self.repo, renamed)), {"old.txt", "new.txt"})

    def test_partial_publication_leaves_other_claim_unproven(self):
        first = self.commit("a.txt", "one\n")
        self.claim(first)
        second = self.commit("b.txt", "two\n")
        self.claim(second)
        self.published(first)
        self.assertEqual(self.record(first), 1)
        self.assertTrue(self.verify(first, first))
        self.assertFalse(self.verify(second, first))
        self.assertFalse(receipt.verify_checkout(self.repo, self.sem, "repo", first))

    def test_wrong_session_repo_tampered_blob_and_rewritten_history(self):
        source = self.commit("a.txt", "mine\n")
        self.claim(source)
        self.published(source)
        self.record(source)
        original = self.sem.read_text()
        self.sem.write_text(original.replace("session_id: one", "session_id: two"))
        self.assertFalse(self.verify(source, source))
        self.sem.write_text(original)
        self.git("remote", "set-url", "origin", str(self.root / "foreign.git"))
        self.assertFalse(self.verify(source, source))
        self.git("remote", "set-url", "origin", str(self.root / "remote.git"))
        head, encoded = original.split(receipt.PREFIX)
        data = json.loads(encoded)
        data["published_paths"][0]["entry"]["oid"] = "0" * 40
        self.sem.write_text(head + receipt.PREFIX + json.dumps(data) + "\n")
        self.assertFalse(self.verify(source, source))
        self.sem.write_text(original)
        self.assertFalse(self.verify(source, self.base))

    def test_foreign_local_commit_is_not_checkout_proof(self):
        source = self.commit("a.txt", "mine\n")
        self.claim(source)
        self.published(source)
        self.record(source)
        self.commit("foreign.txt", "not claimed\n")
        self.assertFalse(receipt.verify_checkout(self.repo, self.sem, "repo", source))

    def test_unclaimed_and_symlink_session_are_rejected(self):
        source = self.commit("a.txt", "mine\n")
        self.published(source)
        with self.assertRaisesRegex(receipt.ProofError, "no commit claims"):
            self.record(source)
        real = self.sem.with_suffix(".real")
        self.sem.rename(real)
        self.sem.symlink_to(real)
        with self.assertRaises(OSError):
            self.record(source)


class ProductPublicationReceiptTest(unittest.TestCase):
    """A declared product target proves delivery without rewriting old claims."""

    git = PublicationReceiptTest.git
    commit = PublicationReceiptTest.commit
    claim = PublicationReceiptTest.claim

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name).resolve() / "IWE"
        self.repo = self.root / "DS-IT-systems" / "repo"
        self.governance = self.root / "governance"
        self.orz = self.root / "sessions"
        for path in (self.root, self.governance, self.orz, self.repo):
            path.mkdir(parents=True, exist_ok=True)
            subprocess.run(["git", "init", "-qb", "main", str(path)], check=True)
            for key, value in (("user.name", "Test"), ("user.email", "test@example.invalid")):
                subprocess.run(["git", "-C", str(path), "config", key, value], check=True)
            subprocess.run(["git", "-C", str(path), "remote", "add", "origin",
                            str(self.root.parent / (path.name + "-origin.git"))], check=True)
        self.remote = self.root.parent / "repo-origin.git"
        subprocess.run(["git", "init", "--bare", "-q", str(self.remote)], check=True)
        self.base = self.commit("a.txt", "heading\nbase\nfooter\n")
        self.source = self.commit("a.txt", "heading\nowned one\nowned two\nfooter\n")
        self.git("checkout", "-q", "--detach", self.base)
        self.commit("concurrent.txt", "another writer\n")
        self.git("-c", "commit.gpgsign=false", "cherry-pick", self.source)
        self.anchor = self.git("rev-parse", "HEAD")
        self.assertNotEqual(self.anchor, self.source)
        self.git("push", "-q", "origin", "HEAD:refs/heads/pilot")
        self.sem = self.root / ".iwe-runtime/sessions/codex-one.open"
        self.sem.parent.mkdir(parents=True)
        self.sem.write_text("agent: codex\nsession_id: one\nwp: WP-484\nslug: product-close\n"
                            "close_path: peer-session\n"
                            f"governance_worktree: {self.governance}\n"
                            f"orz_sessions_dir: {self.orz}\n")
        self.claim(self.source)
        self.claim(self.anchor)
        self.guard = Path(__file__).parents[1] / "session-guard.sh"
        self.env = {**os.environ, "IWE_ROOT": str(self.root), "IWE_GOVERNANCE_REPO": "governance",
                    "GIT_ALLOW_PROTOCOL": "file"}

    def record_cli(self, target="refs/heads/pilot"):
        return subprocess.run(
            [sys.executable, str(self.guard.parent / "lib/publication_receipt.py"),
             "record", str(self.sem), str(self.repo), "repo", self.anchor,
             "--target-ref", target, "--workspace", str(self.root)],
            env=self.env, capture_output=True, text=True)

    def note_publication(self, target="refs/heads/pilot"):
        return subprocess.run(
            ["bash", str(self.guard), "note-publication", self.anchor, "--repo", "repo",
             "--target-ref", target, "--agent", "codex", "--session-id", "one"],
            env=self.env, cwd=self.repo, capture_output=True, text=True)

    def verify(self, source=None):
        return receipt.verify_product(self.repo, self.sem, "repo", source or self.source, self.root)

    def verify_cli(self):
        return subprocess.run(
            [sys.executable, str(self.guard.parent / "lib/publication_receipt.py"),
             "verify-product", str(self.sem), str(self.repo), "repo", self.source,
             "--workspace", str(self.root)], env=self.env, capture_output=True, text=True)

    def assert_recorded(self):
        before = self.sem.read_bytes()
        result = self.record_cli()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(self.sem.read_bytes().startswith(before), "existing claims must remain unchanged")
        self.assertTrue(self.verify())
        self.assertTrue(self.verify(self.anchor))

    def functions(self, *names):
        source = self.guard.read_text()
        functions = []
        for name in names:
            lines = source[source.index(name + "() {"):].splitlines(keepends=True)
            body, in_python = [], False
            for line in lines:
                body.append(line)
                if "<<'PY'" in line:
                    in_python = True
                elif in_python and line.rstrip() == "PY":
                    in_python = False
                elif not in_python and line.rstrip() == "}":
                    break
            functions.append("".join(body))
        return "\n".join(functions)

    def close_proof(self, tool=None):
        functions = self.functions("normalize_remote_url", "_resolve_repo_checkout",
                                   "_claimed_commits_have_publish_proof")
        functions += '\n_publication_receipt_tool() { python3 "$RECEIPT_TOOL" "$@"; }\n'
        return subprocess.run(
            ["bash", "-c", functions + '\n_claimed_commits_have_publish_proof "$1"',
             "close-proof", str(self.sem)], cwd=self.repo,
            env={**self.env, "GOV_REPO": "governance",
                 "RECEIPT_TOOL": str(tool or self.guard.parent / "lib/publication_receipt.py")},
            capture_output=True, text=True)

    def test_rebased_claim_and_close_proof_accept_explicit_pilot_without_main(self):
        self.assert_recorded()
        self.assertEqual(self.git("ls-remote", "origin", "refs/heads/main"), "")
        result = self.close_proof()
        self.assertEqual(result.returncode, 0, result.stderr)
        saved = [json.loads(line[len(receipt.PREFIX):]) for line in self.sem.read_text().splitlines()
                 if line.startswith(receipt.PREFIX)]
        self.assertEqual({item["source_commit"] for item in saved}, {self.source, self.anchor})
        self.assertEqual({item["target_ref"] for item in saved}, {"refs/heads/pilot"})
        self.assertEqual(next(item["proof"] for item in saved if item["source_commit"] == self.source),
                         "exact-replay")

    def as_bot_origin(self):
        """Treat the fixture's local origin as the bot repository (its URL cannot be faked)."""
        origin = receipt.repository_identity(self.repo)[1]
        patcher = patch.object(receipt, "BOT_ORIGIN", origin)
        patcher.start()
        self.addCleanup(patcher.stop)
        wrapper = self.root / "receipt-as-bot.py"
        lib = self.guard.parent / "lib"
        wrapper.write_text(f"import sys\nsys.path.insert(0, {str(lib)!r})\n"
                           "import publication_receipt as tool\n"
                           f"tool.BOT_ORIGIN = {origin!r}\nraise SystemExit(tool.main())\n")
        return wrapper

    def delivered(self, source=None):
        return receipt.verify_delivery_branch(self.repo, self.sem, "repo", source or self.anchor)

    def test_bot_claim_in_a_delivery_branch_is_proven_without_a_receipt(self):
        self.sem.write_text(self.sem.read_text().replace(f"commit: repo {self.source}\n", ""))
        before = self.sem.read_bytes()
        self.assertNotEqual(self.close_proof().returncode, 0, "not the bot: main is still required")
        result = self.close_proof(self.as_bot_origin())
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("OK via delivery-branch", result.stderr)
        self.assertEqual(self.sem.read_bytes(), before, "the proof must not write to the session")

    def test_either_bot_delivery_branch_is_enough(self):
        self.as_bot_origin()
        self.assertTrue(self.delivered())
        self.git("push", "-q", "origin", "HEAD:refs/heads/new-architecture", ":refs/heads/pilot")
        self.assertTrue(self.delivered())

    def test_delivery_branch_refuses_unshipped_unclaimed_and_other_repositories(self):
        self.assertFalse(self.delivered(), "pilot of an ordinary repository is not a delivery branch")
        registered = frozenset({"refs/heads/pilot"})
        with patch.object(receipt, "registered_product_refs", return_value=registered):
            self.assertFalse(self.delivered(), "a registered product branch still needs its receipt")
        self.as_bot_origin()
        self.assertFalse(self.delivered(self.source), "a rebased original is not an ancestor")
        unshipped = self.commit("a.txt", "not pushed\n")
        self.claim(unshipped)
        self.assertFalse(self.delivered(unshipped))
        with self.assertRaises(receipt.ProofError):
            self.delivered(self.base)

    def test_delivery_branch_ignores_a_stale_tracking_ref(self):
        self.as_bot_origin()
        self.assertTrue(self.delivered())
        self.git("push", "-q", "-f", "origin", f"{self.base}:refs/heads/pilot")
        self.assertFalse(self.delivered(), "the branch was rolled back on the server")
        self.git("push", "-q", "origin", ":refs/heads/pilot")
        self.git("update-ref", "refs/remotes/origin/pilot", self.anchor)
        self.assertFalse(self.delivered(), "the branch was deleted on the server")

    def test_later_remote_edit_keeps_historical_delivery_proven(self):
        self.assert_recorded()
        self.commit("a.txt", "later legitimate replacement\n")
        self.git("push", "-q", "origin", "HEAD:refs/heads/pilot")
        self.assertTrue(self.verify())

    def test_guard_records_product_delivery_before_prepare(self):
        before = self.sem.read_bytes()
        result = self.note_publication()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(self.sem.read_bytes().startswith(before))
        self.assertTrue(self.verify())

    def test_new_architecture_is_an_explicit_supported_target(self):
        self.git("push", "-q", "origin", "HEAD:refs/heads/new-architecture")
        result = self.record_cli("refs/heads/new-architecture")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(self.verify())

    def test_non_peer_session_cannot_use_product_delivery_policy(self):
        self.sem.write_text(self.sem.read_text().replace("close_path: peer-session\n", ""))
        before = self.sem.read_bytes()
        result = self.record_cli()
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.sem.read_bytes(), before)

    def test_deleted_target_ref_rejects_stale_cached_receipt(self):
        self.assert_recorded()
        self.git("push", "-q", "origin", ":refs/heads/pilot")
        self.git("update-ref", "refs/remotes/origin/pilot", self.anchor)
        self.assertEqual(self.git("rev-parse", "refs/remotes/origin/pilot"), self.anchor)
        before = self.sem.read_bytes()
        self.assertNotEqual(self.verify_cli().returncode, 0)
        self.assertEqual(self.sem.read_bytes(), before)

    def test_registered_product_branch_is_an_explicit_supported_target(self):
        extra_ref = "refs/heads/wp999/integration-spike"
        origin = receipt.repository_identity(self.repo)[1]
        registry = self.root / "registry.json"
        registry.write_text(json.dumps({
            "schema": "product-branch-registry/v1",
            "products": {origin: [extra_ref]},
        }))
        self.git("push", "-q", "origin", "HEAD:" + extra_ref)
        with patch.object(receipt, "PRODUCT_BRANCH_REGISTRY_PATH", registry):
            receipt.record(self.repo, self.sem, "repo", self.anchor, extra_ref)
            self.assertTrue(self.verify())

    def test_unregistered_branch_name_is_rejected(self):
        unregistered_ref = "refs/heads/wp999/not-registered"
        registry = self.root / "empty-registry.json"
        registry.write_text(json.dumps({"schema": "product-branch-registry/v1", "products": {}}))
        self.git("push", "-q", "origin", "HEAD:" + unregistered_ref)
        with patch.object(receipt, "PRODUCT_BRANCH_REGISTRY_PATH", registry):
            with self.assertRaises(receipt.ProofError):
                receipt.record(self.repo, self.sem, "repo", self.anchor, unregistered_ref)

    def test_registry_rejects_duplicate_repository_keys(self):
        extra_ref = "refs/heads/wp999/integration-spike"
        origin = receipt.repository_identity(self.repo)[1]
        registry = self.root / "registry-dup.json"
        registry.write_text(
            '{"schema":"product-branch-registry/v1","products":{"%s":["%s"],"%s":[]}}'
            % (origin, extra_ref, origin))
        with patch.object(receipt, "PRODUCT_BRANCH_REGISTRY_PATH", registry):
            with self.assertRaises(receipt.ProofError):
                receipt.registered_product_refs(origin)

    def test_registry_rejects_symlink(self):
        real = self.root / "real-registry.json"
        real.write_text(json.dumps({"schema": "product-branch-registry/v1", "products": {}}))
        link = self.root / "link-registry.json"
        link.symlink_to(real)
        with patch.object(receipt, "PRODUCT_BRANCH_REGISTRY_PATH", link):
            with self.assertRaises(receipt.ProofError):
                receipt.registered_product_refs("whatever")

    def test_registry_rejects_wildcard_ref_entry(self):
        origin = receipt.repository_identity(self.repo)[1]
        registry = self.root / "registry-wildcard.json"
        registry.write_text(json.dumps({
            "schema": "product-branch-registry/v1",
            "products": {origin: ["refs/heads/wp*"]},
        }))
        with patch.object(receipt, "PRODUCT_BRANCH_REGISTRY_PATH", registry):
            with self.assertRaises(receipt.ProofError):
                receipt.registered_product_refs(origin)

    def test_registry_rejects_corrupt_json(self):
        registry = self.root / "registry-corrupt.json"
        registry.write_text("{not valid json")
        with patch.object(receipt, "PRODUCT_BRANCH_REGISTRY_PATH", registry):
            with self.assertRaises(json.JSONDecodeError):
                receipt.registered_product_refs("whatever")

    def test_registry_rejects_oversized_file(self):
        registry = self.root / "registry-oversized.json"
        padding = "x" * (receipt.MAX_BYTES + 1)
        registry.write_text(
            '{"schema":"product-branch-registry/v1","products":{},"_pad":"%s"}' % padding)
        with patch.object(receipt, "PRODUCT_BRANCH_REGISTRY_PATH", registry):
            with self.assertRaises(receipt.ProofError):
                receipt.registered_product_refs("whatever")

    def test_foreign_session_origin_and_tampered_target_are_rejected(self):
        self.assert_recorded()
        original = self.sem.read_text()
        self.sem.write_text(original.replace("session_id: one", "session_id: other"))
        self.assertFalse(self.verify())
        self.sem.write_text(original)
        foreign = self.root.parent / "foreign.git"
        subprocess.run(["git", "clone", "--bare", "-q", str(self.remote), str(foreign)], check=True)
        self.git("remote", "set-url", "origin", str(foreign))
        self.assertFalse(self.verify())
        self.git("remote", "set-url", "origin", str(self.remote))
        self.sem.write_text(original.replace('"target_ref":"refs/heads/pilot"',
                                            '"target_ref":"refs/heads/new-architecture"'))
        self.assertNotEqual(self.verify_cli().returncode, 0)
        # Even the same commit on another allowed ref cannot repair a forged
        # receipt: target identity is part of the reconstructed claim ID.
        self.git("push", "-q", "origin", "HEAD:refs/heads/new-architecture")
        self.assertFalse(self.verify())

    def test_receipt_never_restores_an_unclaimed_source(self):
        self.assert_recorded()
        self.sem.write_text(self.sem.read_text().replace("commit: repo " + self.source + "\n", ""))
        self.assertFalse(self.verify())
        self.assertTrue(self.verify(self.anchor))

    def test_dropped_hunk_cannot_prove_original_claim(self):
        self.git("checkout", "-q", "--detach", self.anchor + "^")
        self.anchor = self.commit("a.txt", "heading\nowned one\nfooter\n")
        self.git("push", "-q", "--force", "origin", "HEAD:refs/heads/pilot")
        self.claim(self.anchor)
        result = self.record_cli()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.verify())
        self.assertTrue(self.verify(self.anchor))

    def test_protected_repository_identity_cannot_use_product_target(self):
        before = self.sem.read_bytes()
        for protected in (self.root, self.governance, self.orz):
            with self.subTest(protected=protected.name):
                old_origin = subprocess.run(["git", "-C", str(protected), "remote", "get-url", "origin"],
                                            check=True, capture_output=True, text=True).stdout.strip()
                subprocess.run(["git", "-C", str(protected), "remote", "set-url", "origin",
                                str(self.remote)], check=True)
                try:
                    self.assertNotEqual(self.record_cli().returncode, 0)
                    self.assertEqual(self.sem.read_bytes(), before)
                finally:
                    subprocess.run(["git", "-C", str(protected), "remote", "set-url", "origin",
                                    old_origin], check=True)

    def test_existing_receipt_rechecks_protected_identity(self):
        self.assert_recorded()
        before = self.sem.read_bytes()
        subprocess.run(["git", "-C", str(self.governance), "remote", "set-url", "origin",
                        str(self.remote)], check=True)
        self.assertNotEqual(self.verify_cli().returncode, 0)
        self.assertEqual(self.sem.read_bytes(), before)

    def test_unpublished_target_does_not_write_a_receipt(self):
        self.git("push", "-q", "origin", "HEAD:refs/heads/scratch")
        before = self.sem.read_bytes()
        for target in ("refs/heads/scratch", "refs/heads/new-architecture", "refs/tags/pilot",
                       "pilot", "refs/heads/../pilot"):
            with self.subTest(target=target):
                self.assertNotEqual(self.record_cli(target).returncode, 0)
                self.assertEqual(self.sem.read_bytes(), before)

    def prepare(self):
        terminal = self.root / "terminal.txt"
        terminal.write_text("completed peer work\n")
        functions = self.functions("_unique_record_field", "_terminal_proof_snapshot_sha",
                                   "_owned_semaphore_snapshot_sha", "_append_close_fields_atomic",
                                   "_record_close_prepared", "_close_delivery_state")
        self.prepared_functions = functions
        claim_rows = sorted(line[8:] for line in self.sem.read_text().splitlines()
                            if line.startswith("commit: "))
        command = functions + '''
terminal_sha=$(_terminal_proof_snapshot_sha file "$4")
_record_close_prepared "$1" one "$2" "$2/.git" "$3" "$3" "$3" \
    '[]' "$5" file "$4" "$terminal_sha" "$6" refs/heads/main
_close_delivery_state "$1" one
'''
        result = subprocess.run(
            ["bash", "-c", command, "prepare", str(self.sem), str(self.governance), self.base,
             str(terminal), json.dumps(claim_rows), str(self.root.parent / "governance-origin.git")],
            env=self.env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines()[-1], "prepared")

    def test_prepared_guard_appends_receipt_without_changing_frozen_claims(self):
        self.prepare()
        before = self.sem.read_bytes()
        result = self.note_publication()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(self.sem.read_bytes().startswith(before))
        result = subprocess.run(
            ["bash", "-c", self.prepared_functions + '\n_close_delivery_state "$1" one',
             "state", str(self.sem)], env=self.env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "prepared")
        self.assertTrue(self.verify())

    def test_prepared_changed_claim_set_is_rejected(self):
        self.prepare()
        self.claim(self.base)
        before = self.sem.read_bytes()
        result = self.note_publication()
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.sem.read_bytes(), before)

    def test_prepared_product_main_receipt_preserves_frozen_identity(self):
        self.git("push", "-q", "origin", "HEAD:refs/heads/main")
        self.prepare()
        before = self.sem.read_bytes()
        result = self.note_publication("refs/heads/main")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(self.sem.read_bytes().startswith(before))
        self.assertTrue(receipt.verify(self.repo, self.sem, "repo", self.source, self.anchor))
        result = self.close_proof()
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_prepared_main_recovery_accepts_legacy_close_path(self):
        self.git("push", "-q", "origin", "HEAD:refs/heads/main")
        self.sem.write_text(self.sem.read_text().replace("close_path: peer-session\n",
                                                    "close_path: unknown\n"))
        self.prepare()
        before = self.sem.read_bytes()
        result = self.note_publication("refs/heads/main")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(self.sem.read_bytes().startswith(before))
        self.assertTrue(receipt.verify(self.repo, self.sem, "repo", self.source, self.anchor))

    def test_same_origin_checkout_requires_exact_v2_anchor_binding(self):
        self.git("push", "-q", "origin", "HEAD:refs/heads/main")
        legacy = self.root / "repo"
        subprocess.run(["git", "clone", "-q", str(self.remote), str(legacy)], check=True)
        self.assertEqual(receipt.select_checkout(legacy, self.sem, "repo", self.anchor,
                                                 self.root), legacy)
        binding = {"path": "a.txt", "repo": str(self.repo / ".git")}
        with self.sem.open("a") as stream:
            stream.write("file: a.txt\nfile_v2: " + json.dumps(binding) + "\n")
        self.assertEqual(receipt.select_checkout(legacy, self.sem, "repo", self.anchor,
                                                 self.root), self.repo)
        with self.sem.open("a") as stream:
            stream.write("file: a.txt\nfile_v2: " + json.dumps(
                {"path": "a.txt", "repo": str(legacy / ".git")}) + "\n")
        self.assertEqual(receipt.select_checkout(legacy, self.sem, "repo", self.anchor,
                                                 self.root), legacy)

    def test_checkout_selection_rejects_foreign_origin_and_unpaired_scope(self):
        self.git("push", "-q", "origin", "HEAD:refs/heads/main")
        legacy = self.root / "repo"
        subprocess.run(["git", "clone", "-q", str(self.remote), str(legacy)], check=True)
        with self.sem.open("a") as stream:
            stream.write("file_v2: " + json.dumps(
                {"path": "a.txt", "repo": str(self.repo / ".git")}) + "\n")
        with self.assertRaises(receipt.ProofError):
            receipt.select_checkout(legacy, self.sem, "repo", self.anchor, self.root)
        self.sem.write_text(self.sem.read_text().replace("file_v2: ",
            "file: a.txt\nfile_v2: "))
        foreign = self.root.parent / "foreign-origin.git"
        subprocess.run(["git", "init", "--bare", "-q", str(foreign)], check=True)
        self.git("remote", "set-url", "origin", str(foreign))
        self.assertEqual(receipt.select_checkout(legacy, self.sem, "repo", self.anchor,
                                                 self.root), legacy)

    def test_unprepared_main_rejects_legacy_close_path(self):
        self.git("push", "-q", "origin", "HEAD:refs/heads/main")
        self.sem.write_text(self.sem.read_text().replace("close_path: peer-session\n",
                                                    "close_path: unknown\n"))
        before = self.sem.read_bytes()
        self.assertNotEqual(self.record_cli("refs/heads/main").returncode, 0)
        self.assertEqual(self.sem.read_bytes(), before)

    def test_prepared_main_requires_close_path_field(self):
        self.git("push", "-q", "origin", "HEAD:refs/heads/main")
        self.prepare()
        missing_path = self.sem.read_bytes().replace(b"close_path: peer-session\n", b"")
        self.sem.write_bytes(missing_path)
        self.assertNotEqual(self.note_publication("refs/heads/main").returncode, 0)
        self.assertEqual(self.sem.read_bytes(), missing_path)

    def test_prepared_main_recovery_rejects_changed_inventory(self):
        self.git("push", "-q", "origin", "HEAD:refs/heads/main")
        self.sem.write_text(self.sem.read_text().replace("close_path: peer-session\n",
                                                    "close_path: unknown\n"))
        self.prepare()
        original = self.sem.read_bytes()
        for raw in (original + ("commit: repo " + self.base + "\n").encode(),):
            self.sem.write_bytes(raw)
            self.assertNotEqual(self.note_publication("refs/heads/main").returncode, 0)
            self.assertEqual(self.sem.read_bytes(), raw)

    def test_legacy_close_path_cannot_use_alternate_target(self):
        self.sem.write_text(self.sem.read_text().replace("close_path: peer-session\n",
                                                    "close_path: unknown\n"))
        self.prepare()
        before = self.sem.read_bytes()
        self.assertNotEqual(self.note_publication("refs/heads/pilot").returncode, 0)
        self.assertEqual(self.sem.read_bytes(), before)

    def test_prepared_main_squash_is_accepted_by_real_close_reader(self):
        self.git("checkout", "-q", "--detach", self.source)
        second = self.commit("a.txt", "reviewed implementation\n")
        tip = self.commit("test.txt", "regression coverage\n")
        self.sem.write_text("\n".join(line for line in self.sem.read_text().splitlines()
                                      if not line.startswith("commit: ")) + "\n")
        for source in (self.source, second, tip):
            self.claim(source)
        self.git("checkout", "-q", "--detach", self.base)
        self.commit("parallel.txt", "concurrent change\n")
        self.git("merge", "--squash", tip)
        self.git("-c", "commit.gpgsign=false", "commit", "-qm", "squash")
        self.anchor = self.git("rev-parse", "HEAD")
        self.git("push", "-q", "origin", "HEAD:refs/heads/main")
        self.prepare()
        before = self.sem.read_bytes()
        result = self.note_publication("refs/heads/main")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(self.sem.read_bytes().startswith(before))
        result = self.close_proof()
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_squash_proves_only_its_independent_claimed_series(self):
        self.git("checkout", "-q", "--detach", self.source)
        first_tip = self.commit("a.txt", "reviewed series one\n")
        self.git("checkout", "-q", "--detach", self.base)
        other_root = self.commit("other.txt", "series two\n")
        other_tip = self.commit("other.txt", "reviewed series two\n")
        self.git("checkout", "-q", "--detach", self.base)
        self.commit("parallel.txt", "concurrent change\n")
        self.git("merge", "--squash", first_tip)
        self.git("-c", "commit.gpgsign=false", "commit", "-qm", "squash series one")
        self.anchor = self.git("rev-parse", "HEAD")
        self.git("push", "-q", "origin", "HEAD:refs/heads/main")
        self.sem.write_text("\n".join(line for line in self.sem.read_text().splitlines()
                                      if not line.startswith("commit: ")) + "\n")
        for source in (self.source, first_tip, other_root, other_tip):
            self.claim(source)
        self.prepare()
        result = self.note_publication("refs/heads/main")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(receipt.verify(self.repo, self.sem, "repo", self.source, self.anchor))
        self.assertTrue(receipt.verify(self.repo, self.sem, "repo", first_tip, self.anchor))
        self.assertFalse(receipt.verify(self.repo, self.sem, "repo", other_root, self.anchor))
        self.assertFalse(receipt.verify(self.repo, self.sem, "repo", other_tip, self.anchor))

    def test_branched_claimed_series_cannot_use_squash_proof(self):
        self.git("checkout", "-q", "--detach", self.source)
        first_tip = self.commit("a.txt", "first branch\n")
        self.git("checkout", "-q", "--detach", self.source)
        second_tip = self.commit("a.txt", "second branch\n")
        for source in (first_tip, second_tip):
            self.claim(source)
        with self.assertRaisesRegex(receipt.ProofError, "branched"):
            receipt.owned_chain(self.repo, self.sem.read_bytes(), "repo", self.source)

    def test_unclaimed_intermediate_cannot_join_squash_series(self):
        self.git("checkout", "-q", "--detach", self.source)
        self.commit("gap.txt", "unclaimed intermediate\n")
        final = self.commit("a.txt", "claimed final\n")
        self.claim(final)
        with self.assertRaises(receipt.ProofError):
            receipt.owned_chain(self.repo, self.sem.read_bytes(), "repo", self.source)

    def test_claimed_merge_cannot_extend_squash_series(self):
        self.git("checkout", "-q", "--detach", self.source)
        linear = self.commit("linear.txt", "linear branch\n")
        self.git("checkout", "-q", "--detach", self.base)
        self.commit("other.txt", "other branch\n")
        self.git("-c", "commit.gpgsign=false", "merge", "--no-ff", "-qm", "merge", linear)
        merged = self.git("rev-parse", "HEAD")
        self.claim(linear)
        self.claim(merged)
        with self.assertRaisesRegex(receipt.ProofError, "single-parent"):
            receipt.owned_chain(self.repo, self.sem.read_bytes(), "repo", self.source)

    def test_prepared_main_recovery_rejects_protected_repo_identity(self):
        self.git("push", "-q", "origin", "HEAD:refs/heads/main")
        self.prepare()
        subprocess.run(["git", "-C", str(self.governance), "remote", "set-url", "origin",
                        str(self.remote)], check=True)
        before = self.sem.read_bytes()
        self.assertNotEqual(self.note_publication("refs/heads/main").returncode, 0)
        self.assertEqual(self.sem.read_bytes(), before)

    def legacy_checkout(self):
        legacy = self.root / "repo"
        self.repo.rename(legacy)
        self.repo = legacy

    def claim_legacy_files(self):
        with self.sem.open("a") as out:
            for path in ("a.txt",):
                out.write("file_v2: " + json.dumps({"repo": str(self.repo / ".git"), "path": path}) + "\n")

    def test_legacy_root_product_requires_exact_file_scope_and_preserves_prepare(self):
        self.legacy_checkout()
        self.claim_legacy_files()
        self.prepare()
        before = self.sem.read_bytes()
        result = self.note_publication()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(self.sem.read_bytes().startswith(before))
        result = self.close_proof()
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_legacy_root_product_missing_foreign_or_incomplete_scope_is_rejected(self):
        self.legacy_checkout()
        original = self.sem.read_text()
        for binding in (None, {"repo": str(self.governance / ".git"), "path": "a.txt"},
                        {"repo": str(self.repo / ".git"), "path": "wrong.txt"},
                        {"repo": str(self.repo / ".git"), "path": "../a.txt"}):
            text = original + ("file_v2: " + json.dumps(binding) + "\n" if binding else "")
            self.sem.write_text(text)
            self.assertNotEqual(self.note_publication().returncode, 0)
            self.assertEqual(self.sem.read_text(), text)

    def test_frozen_wp167_legacy_bot_claims_require_exact_identity_scope_and_replay(self):
        self.legacy_checkout()
        bot = self.root / receipt.BOT_REPO
        self.repo.rename(bot)
        self.repo = bot
        self.git("remote", "set-url", "origin", "https://github.com/aisystant/aist_bot.git")
        claimed = sorted([f"{receipt.BOT_REPO} {self.source}",
                          f"{receipt.BOT_REPO} {self.anchor}"])
        self.sem.write_text(
            "agent: codex\nsession_id: one\nwp: WP-167\nclose_path: unknown\n"
            "close_delivery_version: isolate-push/v2\nclose_delivery_session_id: one\n"
            f"close_delivery_common_dir: {self.governance / '.git'}\n"
            f"close_delivery_claimed_commits: {json.dumps(claimed)}\n"
            f"governance_worktree: {self.governance}\norz_sessions_dir: {self.orz}\n"
            + "".join(f"commit: {item}\n" for item in claimed)
        )
        self.git("update-ref", "refs/remotes/origin/new-architecture", self.anchor)
        with (patch.object(receipt, "WP167_BOT_SESSION", "one"),
              patch.object(receipt, "WP167_BOT_CLAIMS", frozenset({self.source, self.anchor})),
              patch.object(receipt, "WP167_BOT_PATHS", frozenset({"a.txt"}))):
            raw = self.sem.read_bytes()
            receipt.product_target(self.repo, raw, receipt.BOT_REPO, self.root, receipt.BOT_REF)
            self.assertEqual(receipt.record(self.repo, self.sem, receipt.BOT_REPO,
                                            self.anchor, receipt.BOT_REF), 2)
            self.assertTrue(receipt.verify(self.repo, self.sem, receipt.BOT_REPO,
                                           self.source, self.anchor, receipt.BOT_REF))
            for damaged in (raw.replace(b"session_id: one", b"session_id: other", 1),
                            raw.replace(b"wp: WP-167", b"wp: WP-7"),
                            raw.replace(self.source.encode(), b"0" * 40)):
                with self.subTest(damaged=damaged[:80]):
                    with self.assertRaises(receipt.ProofError):
                        receipt.product_target(self.repo, damaged, receipt.BOT_REPO,
                                               self.root, receipt.BOT_REF)
            with patch.object(receipt, "WP167_BOT_PATHS", frozenset({"wrong.txt"})):
                with self.assertRaises(receipt.ProofError):
                    receipt.product_target(self.repo, raw, receipt.BOT_REPO,
                                           self.root, receipt.BOT_REF)

    def test_before_close_preparation_bot_receipt_requires_exact_production_commit(self):
        bot = self.root / receipt.BOT_REPO
        self.repo.rename(bot)
        self.repo = bot
        self.sem.write_text(
            "agent: codex\nsession_id: one\nwp: WP-262\nclose_path: unknown\n"
            f"governance_worktree: {self.governance}\norz_sessions_dir: {self.orz}\n"
            "file: a.txt\nfile_v2: "
            + json.dumps({"repo": str(bot / ".git"), "path": "a.txt"}) + "\n"
            + f"commit: {receipt.BOT_REPO} {self.source}\n"
        )
        real_identity = receipt.repository_identity

        def bot_identity(path):
            common, origin = real_identity(path)
            return common, ("github.com/aisystant/aist_bot" if path == bot else origin)

        self.git("push", "-q", "origin", self.anchor + ":" + receipt.BOT_REF)
        subprocess.run(["git", "-C", str(self.remote), "symbolic-ref", "HEAD",
                        receipt.BOT_REF], check=True)
        before = self.sem.read_bytes()
        with patch.object(receipt, "repository_identity", side_effect=bot_identity):
            receipt.product_target(bot, before, receipt.BOT_REPO, self.root, receipt.BOT_REF)
            with self.assertRaises(receipt.ProofError):
                receipt.product_target(bot, before, receipt.BOT_REPO, self.root, "refs/heads/pilot")
            for line in (b"file: a.txt\n", b"file_v2: "):
                with self.subTest(unbound=line), self.assertRaises(receipt.ProofError):
                    receipt.product_target(bot, before.replace(line, b""),
                                           receipt.BOT_REPO, self.root, receipt.BOT_REF)
            remote = receipt.fetch_target(bot, receipt.BOT_REF)
            with self.assertRaisesRegex(receipt.ProofError, "no claimed change"):
                receipt.record(bot, self.sem, receipt.BOT_REPO, remote, receipt.BOT_REF)
            self.assertEqual(self.sem.read_bytes(), before)

            self.git("-c", "commit.gpgsign=false", "merge", "--no-edit", self.source)
            self.git("push", "-q", "origin", "HEAD:" + receipt.BOT_REF)
            remote = receipt.fetch_target(bot, receipt.BOT_REF)
            self.assertEqual(receipt.record(bot, self.sem, receipt.BOT_REPO, remote, receipt.BOT_REF), 1)
            self.assertTrue(self.sem.read_bytes().startswith(before))
            self.assertTrue(receipt.verify_product(bot, self.sem, receipt.BOT_REPO, self.source, self.root))

    def test_ordinary_bot_close_accepts_only_scoped_published_claims(self):
        bot = self.root / receipt.BOT_REPO
        self.repo.rename(bot)
        self.repo = bot
        claimed = sorted(f"{receipt.BOT_REPO} {sha}" for sha in (self.source, self.anchor))
        self.sem.write_text(
            "agent: codex\nsession_id: one\nwp: WP-7\nclose_path: unknown\n"
            "close_delivery_version: isolate-push/v2\nclose_delivery_session_id: one\n"
            f"close_delivery_common_dir: {self.governance / '.git'}\n"
            f"close_delivery_claimed_commits: {json.dumps(claimed)}\n"
            f"governance_worktree: {self.governance}\norz_sessions_dir: {self.orz}\n"
            "file: a.txt\nfile_v2: "
            + json.dumps({"repo": str(bot / ".git"), "path": "a.txt"}) + "\n"
            + "".join(f"commit: {item}\n" for item in claimed)
        )
        real_identity = receipt.repository_identity

        def bot_identity(path):
            common, origin = real_identity(path)
            return common, ("github.com/aisystant/aist_bot" if path == bot else origin)

        with patch.object(receipt, "repository_identity", side_effect=bot_identity):
            raw = self.sem.read_bytes()
            receipt.product_target(bot, raw, receipt.BOT_REPO, self.root,
                                   "refs/heads/pilot")
            self.assertEqual(receipt.record(bot, self.sem, receipt.BOT_REPO,
                                            self.anchor, "refs/heads/pilot"), 2)
            self.assertTrue(receipt.verify_product(bot, self.sem, receipt.BOT_REPO,
                                                   self.source, self.root))
            for damaged in (
                raw.replace(b"file_v2: ", b"unbound: "),
                raw.replace(self.source.encode(), b"0" * 40, 1),
            ):
                with self.subTest(damaged=damaged[:80]):
                    with self.assertRaises(receipt.ProofError):
                        receipt.product_target(bot, damaged, receipt.BOT_REPO,
                                               self.root, "refs/heads/pilot")
            with self.assertRaises(receipt.ProofError):
                receipt.product_target(bot, raw, receipt.BOT_REPO,
                                       self.root, "refs/heads/unapproved")
        with self.assertRaises(receipt.ProofError):
            receipt.product_target(bot, raw, receipt.BOT_REPO,
                                   self.root, "refs/heads/pilot")

if __name__ == "__main__":
    unittest.main()
