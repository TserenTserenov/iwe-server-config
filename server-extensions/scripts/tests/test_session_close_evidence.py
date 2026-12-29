"""AR.005 integration cases use temporary repositories, never real session state."""
from __future__ import annotations

import json
import datetime as dt
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

LIB = Path(__file__).resolve().parents[1] / "lib"
sys.path.insert(0, str(LIB))
import publication_receipt as proof  # noqa: E402
import session_close_evidence as close  # noqa: E402


def git(repo: Path, *args: str) -> str:
    return subprocess.check_output(["git", "-C", str(repo), *args], text=True,
                                   stderr=subprocess.DEVNULL).strip()


class SessionCloseEvidenceTest(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name).resolve()
        self.root = self.base / "workspace"
        self.root.mkdir()
        self.gov = self.clone("DS-my-strategy")
        self.reports = self.clone("MC-sessions")
        self.report = "2026-11/2026-11-14-WP-484.md"
        self.content = "# Сессия\n\n## Главный инсайт\n\nПроверяем сохранность работы.\n\n## Достигнуто\n\nРезультат.\n"
        self.gov_sha = self.publish(self.gov, "inbox/WP-484.md", "Own work\n")
        self.report_sha = self.publish(self.reports, self.report, self.content)
        self.sem = self.root / ".iwe-runtime/sessions/codex-owned.open"
        self.sem.parent.mkdir(parents=True)
        self.sem.write_text(
            "---\nagent: codex\nsession_id: owned\nharness_session_id: native-thread\n"
            "close_path: quick-close\n"
            f"governance_worktree: {self.gov}\norz_sessions_dir: {self.reports}\n"
            f"orz_file: {self.report}\n---\n"
            f"file: {self.report}\nfile: inbox/open-sessions.log\n"
            + self.file_claim(self.gov, "inbox/WP-484.md")
            + self.file_claim(self.reports, self.report)
            + f"commit: DS-my-strategy {self.gov_sha}\n"
            + f"commit: MC-sessions {self.report_sha}\n"
        )

    def clone(self, name: str) -> Path:
        remote = self.base / (name + ".git")
        subprocess.run(["git", "init", "--bare", "--initial-branch=main", str(remote)],
                       check=True, capture_output=True)
        repo = self.root / name
        subprocess.run(["git", "clone", str(remote), str(repo)], check=True, capture_output=True)
        git(repo, "config", "user.name", "Test")
        git(repo, "config", "user.email", "test@example.invalid")
        return repo

    @staticmethod
    def file_claim(repo: Path, path: str) -> str:
        return f"file: {path}\nfile_v2: {json.dumps({'path': path, 'repo': str(repo / '.git')})}\n"

    def publish(self, repo: Path, path: str, content: str) -> str:
        target = repo / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(content)
        git(repo, "add", "--", path)
        git(repo, "commit", "-m", path)
        git(repo, "push", "origin", "HEAD:main")
        return git(repo, "rev-parse", "HEAD")

    def verify(self) -> dict:
        return close.verify_session(self.root, "codex", "owned", "native-thread")

    def refused(self) -> None:
        with self.assertRaises((proof.ProofError, OSError, ValueError)):
            self.verify()

    def test_published_session_with_yesterday_report(self) -> None:
        result = self.verify()
        self.assertEqual(result["result"], "ok")
        self.assertEqual(result["files_checked"], 2)
        self.assertEqual(result["commits_checked"], 2)
        self.assertEqual(result["report"], str(self.reports / self.report))

    def product_checkout(self, *, branch: str = "pilot", name: str = "product") -> tuple[Path, str, str]:
        product = self.clone(name)
        self.publish(product, "README.md", "Product base\n")
        (self.root / "DS-MCP").mkdir()
        nested = self.root / "DS-MCP" / product.name
        product.rename(nested)
        git(nested, "switch", "-c", branch)
        (nested / "delivery.py").write_text("def delivered():\n    return True\n")
        git(nested, "add", "--", "delivery.py")
        git(nested, "commit", "-m", "Pilot delivery")
        git(nested, "push", "origin", f"HEAD:{branch}")
        source = git(nested, "rev-parse", "HEAD")
        self.sem.write_text(
            self.sem.read_text().replace("close_path: quick-close", "close_path: peer-session")
            + self.file_claim(nested, "delivery.py")
            + f"commit: {nested.name} {source}\n"
        )
        return nested, source, f"refs/heads/{branch}"

    def test_owned_nested_product_published_to_registered_pilot_branch(self) -> None:
        product, source, target = self.product_checkout()
        with mock.patch.object(proof, "registered_product_refs", return_value=frozenset({target})):
            self.refused()  # Reachability alone cannot select another branch.
            self.assertEqual(proof.record(product, self.sem, product.name, source, target), 1)
            self.assertEqual(self.verify()["commits_checked"], 3)
            (product / "delivery.py").write_text("Unpublished owned edit.\n")
            self.refused()

    def test_product_receipt_cannot_select_an_unregistered_branch(self) -> None:
        product, source, target = self.product_checkout(branch="unapproved")
        with mock.patch.object(proof, "registered_product_refs", return_value=frozenset({target})):
            self.assertEqual(proof.record(product, self.sem, product.name, source, target), 1)
        self.refused()

    def test_preclose_bot_release_requires_complete_receipt(self) -> None:
        branch = proof.BOT_REF.removeprefix("refs/heads/")
        product, source, target = self.product_checkout(branch=branch, name=proof.BOT_REPO)
        git(self.base / (proof.BOT_REPO + ".git"), "symbolic-ref", "HEAD", target)
        raw = self.sem.read_text().replace("close_path: peer-session",
                                           "close_path: unknown\nwp: WP-262")
        self.sem.write_text(raw)
        identity = proof.repository_identity

        def bot_identity(repo: Path) -> tuple[Path, str]:
            common, origin = identity(repo)
            return common, "github.com/aisystant/aist_bot" if repo == product else origin

        with mock.patch.object(proof, "repository_identity", side_effect=bot_identity):
            self.refused()
            selector = {"repo": product.name, "source_commit": source, "target_ref": target}
            self.sem.write_text(raw + proof.PREFIX + json.dumps(selector) + "\n")
            self.refused()
            self.sem.write_text(raw)
            self.assertEqual(proof.record(product, self.sem, product.name, source, target), 1)
            self.assertEqual(self.verify()["commits_checked"], 3)

    def test_foreign_dirty_and_unpublished_files_do_not_block(self) -> None:
        (self.gov / "foreign").write_text("foreign work\n")
        git(self.gov, "add", "foreign")
        git(self.gov, "commit", "-m", "foreign unpublished work")
        (self.gov / "foreign").write_text("foreign edit\n")
        self.assertEqual(self.verify()["result"], "ok")

    def site_remote(self, label: str = "site") -> Path:
        remote = self.base / f"{label}.git"
        if not remote.exists():
            subprocess.run(["git", "init", "--bare", "--initial-branch=main", str(remote)],
                           check=True, capture_output=True)
        return remote

    def site_clone(self, path: Path, remote: Path) -> Path:
        path.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run(["git", "clone", str(remote), str(path)], check=True, capture_output=True)
        git(path, "config", "user.name", "Test")
        git(path, "config", "user.email", "test@example.invalid")
        return path

    def claimed_site_clone(self, parent: Path, *, push: bool = True,
                           claim_repo: str = "", folder: str = "site") -> Path:
        """A claimed clone of `site`, by default a scratch clone outside the workspace."""
        site = self.site_clone(parent / folder, self.site_remote())
        content = f"export default {{}}  // {parent / folder}\n"
        if push:
            sha = self.publish(site, "config.mts", content)
        else:
            (site / "config.mts").write_text(content)
            git(site, "add", "--", "config.mts")
            git(site, "commit", "-m", "config.mts")
            sha = git(site, "rev-parse", "HEAD")
        repo = claim_repo or str(site / ".git")
        claim = json.dumps({"path": "config.mts", "repo": repo})
        self.sem.write_text(self.sem.read_text() + f"file: config.mts\nfile_v2: {claim}\n"
                            + f"commit: site {sha}\n")
        return site

    def workspace_site(self, remote_label: str = "site") -> Path:
        """The unclaimed same-name workspace clone that session-guard.sh resolves to."""
        return self.site_clone(self.root / "site", self.site_remote(remote_label))

    def test_published_clone_outside_workspace_passes(self) -> None:
        self.workspace_site()
        self.claimed_site_clone(self.base / "scratch")
        result = self.verify()
        self.assertEqual(result["result"], "ok")
        self.assertEqual(result["files_checked"], 3)
        self.assertEqual(result["commits_checked"], 3)

    def test_sibling_prefix_directory_counts_as_outside(self) -> None:
        self.workspace_site()
        self.claimed_site_clone(self.base / (self.root.name + "2"))
        self.assertEqual(self.verify()["commits_checked"], 3)

    def test_outside_clone_without_workspace_clone_blocks(self) -> None:
        self.claimed_site_clone(self.base / "scratch")
        with self.assertRaisesRegex(proof.ProofError, "missing or ambiguous owned repository: site"):
            self.verify()

    def test_outside_clone_with_another_origin_blocks(self) -> None:
        self.workspace_site(remote_label="fork")
        self.claimed_site_clone(self.base / "scratch")
        with self.assertRaisesRegex(proof.ProofError, "missing or ambiguous owned repository: site"):
            self.verify()

    def test_unpublished_edit_in_clone_outside_workspace_blocks(self) -> None:
        self.workspace_site()
        site = self.claimed_site_clone(self.base / "scratch")
        (site / "config.mts").write_text("export default { edited: true }\n")
        with self.assertRaisesRegex(proof.ProofError, "uncommitted owned path: config.mts"):
            self.verify()

    def test_unpushed_commit_in_clone_outside_workspace_blocks(self) -> None:
        self.workspace_site()
        self.claimed_site_clone(self.base / "scratch", push=False)
        with self.assertRaises(proof.ProofError):
            self.verify()

    def test_two_claimed_clones_with_one_name_block(self) -> None:
        self.workspace_site()
        self.claimed_site_clone(self.base / "scratch")
        self.claimed_site_clone(self.base / "other")
        with self.assertRaisesRegex(proof.ProofError, "missing or ambiguous owned repository: site"):
            self.verify()

    def test_claimed_product_and_outside_clones_with_one_name_block(self) -> None:
        self.claimed_site_clone(self.root / "DS-MCP")
        self.claimed_site_clone(self.base / "scratch")
        with self.assertRaisesRegex(proof.ProofError, "missing or ambiguous owned repository: site"):
            self.verify()

    def test_clone_in_unlisted_workspace_directory_still_blocks(self) -> None:
        self.workspace_site()
        self.claimed_site_clone(self.root / "scratch")
        with self.assertRaisesRegex(proof.ProofError, "missing or ambiguous owned repository: site"):
            self.verify()

    def test_outside_clone_named_after_task_passes(self) -> None:
        self.workspace_site()
        self.claimed_site_clone(self.base / "scratch", folder="mb")
        result = self.verify()
        self.assertEqual(result["result"], "ok")
        self.assertEqual(result["files_checked"], 3)
        self.assertEqual(result["commits_checked"], 3)

    def test_outside_task_named_clone_without_canonical_copy_blocks(self) -> None:
        self.claimed_site_clone(self.base / "scratch", folder="mb")
        with self.assertRaisesRegex(proof.ProofError, "missing or ambiguous owned repository: site"):
            self.verify()

    def test_outside_task_named_clone_with_another_origin_blocks(self) -> None:
        self.workspace_site(remote_label="fork")
        self.claimed_site_clone(self.base / "scratch", folder="mb")
        with self.assertRaisesRegex(proof.ProofError, "missing or ambiguous owned repository: site"):
            self.verify()

    def test_unpublished_edit_in_outside_task_named_clone_blocks(self) -> None:
        self.workspace_site()
        site = self.claimed_site_clone(self.base / "scratch", folder="mb")
        (site / "config.mts").write_text("export default { edited: true }\n")
        with self.assertRaisesRegex(proof.ProofError, "uncommitted owned path: config.mts"):
            self.verify()

    def test_unpushed_commit_in_outside_task_named_clone_blocks(self) -> None:
        self.publish(self.workspace_site(), "README.md", "Site base\n")
        self.claimed_site_clone(self.base / "scratch", push=False, folder="mb")
        with self.assertRaisesRegex(proof.ProofError, "owned commit lacks verified publication"):
            self.verify()

    def test_two_outside_clones_of_one_repository_block(self) -> None:
        self.workspace_site()
        self.claimed_site_clone(self.base / "scratch")
        self.claimed_site_clone(self.base / "scratch", folder="mb")
        with self.assertRaisesRegex(proof.ProofError, "missing or ambiguous owned repository: site"):
            self.verify()

    def test_canonical_copy_and_outside_clone_both_claimed_block(self) -> None:
        site = self.workspace_site()
        sha = self.publish(site, "README.md", "Site base\n")
        self.sem.write_text(self.sem.read_text() + self.file_claim(site, "README.md")
                            + f"commit: site {sha}\n")
        self.claimed_site_clone(self.base / "scratch", folder="mb")
        with self.assertRaisesRegex(proof.ProofError, "missing or ambiguous owned repository: site"):
            self.verify()

    def isolated_site_clone(self, folder: str = "wp625-reindex-source") -> Path:
        """A session clone named after its task under .iwe-runtime/isolated-worktrees."""
        return self.claimed_site_clone(self.root / ".iwe-runtime/isolated-worktrees",
                                       folder=folder)

    def test_isolated_session_clone_named_after_task_passes(self) -> None:
        self.workspace_site()
        self.isolated_site_clone()
        result = self.verify()
        self.assertEqual(result["result"], "ok")
        self.assertEqual(result["commits_checked"], 3)

    def test_nested_isolated_clone_blocks(self) -> None:
        self.workspace_site()
        self.isolated_site_clone(folder="wp625/reindex-source")
        with self.assertRaisesRegex(proof.ProofError, "missing or ambiguous owned repository: site"):
            self.verify()

    def test_isolated_clone_with_another_origin_blocks(self) -> None:
        self.workspace_site(remote_label="fork")
        self.isolated_site_clone()
        with self.assertRaisesRegex(proof.ProofError, "missing or ambiguous owned repository: site"):
            self.verify()

    def test_isolated_clone_without_canonical_copy_blocks(self) -> None:
        self.isolated_site_clone()
        with self.assertRaisesRegex(proof.ProofError, "missing or ambiguous owned repository: site"):
            self.verify()

    def test_two_isolated_clones_of_one_repository_block(self) -> None:
        self.workspace_site()
        self.isolated_site_clone()
        self.isolated_site_clone(folder="wp625-second")
        with self.assertRaisesRegex(proof.ProofError, "missing or ambiguous owned repository: site"):
            self.verify()

    def worktree_named_claim(self, *, push: bool = True, declare: bool = True) -> Path:
        """A commit claimed under the name of the linked worktree it was made in."""
        site = self.workspace_site()
        self.publish(site, "README.md", "Site base\n")
        linked = self.root / ".iwe-runtime/isolated-worktrees/site-wp578"
        git(site, "worktree", "add", "-b", "wp578", str(linked))
        (linked / "config.mts").write_text("export default {}\n")
        git(linked, "add", "--", "config.mts")
        git(linked, "commit", "-m", "config.mts")
        if push:
            git(linked, "push", "origin", "HEAD:main")
            git(site, "pull", "--ff-only", "origin", "main")
        files = self.file_claim(site, "config.mts") if declare else ""
        self.sem.write_text(self.sem.read_text() + files
                            + f"commit: site-wp578 {git(linked, 'rev-parse', 'HEAD')}\n")
        return linked

    def test_claim_named_after_linked_worktree_passes(self) -> None:
        self.worktree_named_claim()
        self.assertEqual(self.verify()["commits_checked"], 3)

    def test_worktree_name_and_repository_name_claims_are_checked_together(self) -> None:
        linked = self.worktree_named_claim()
        self.sem.write_text(self.sem.read_text()
                            + f"commit: site {git(linked, 'rev-parse', 'HEAD')}\n")
        self.assertEqual(self.verify()["commits_checked"], 4)

    def test_unpublished_claim_named_after_linked_worktree_blocks(self) -> None:
        self.worktree_named_claim(push=False)
        with self.assertRaisesRegex(proof.ProofError, "lacks verified publication: site "):
            self.verify()

    def test_linked_worktree_of_undeclared_repository_blocks(self) -> None:
        self.worktree_named_claim(declare=False)
        with self.assertRaisesRegex(proof.ProofError, "owned repository: site-wp578"):
            self.verify()

    def test_canonical_copy_wins_over_linked_worktree_with_its_name(self) -> None:
        self.worktree_named_claim()
        self.site_clone(self.root / "site-wp578", self.site_remote("other"))
        with self.assertRaisesRegex(proof.ProofError, "owned repository: site-wp578"):
            self.verify()

    def test_33_claims_pass(self) -> None:
        for number in range(32):
            sha = self.publish(self.gov, "inbox/WP-484.md", f"Step {number}\n")
            self.sem.write_text(self.sem.read_text() + f"commit: DS-my-strategy {sha}\n")
        self.assertEqual(self.verify()["commits_checked"], 34)

    def test_claims_over_limit(self) -> None:
        extra = f"commit: DS-my-strategy {self.gov_sha}\n" * close.MAX_CLAIMS_PER_REPOSITORY
        self.sem.write_text(self.sem.read_text() + extra)
        with self.assertRaisesRegex(proof.ProofError, "too many claims"):
            self.verify()

    def workspace_repository(self) -> str:
        """Make the workspace itself a claimed repository and return its commit."""
        remote = self.site_remote("root")
        git(self.root, "init", "--initial-branch=main")
        git(self.root, "remote", "add", "origin", str(remote))
        git(self.root, "config", "user.name", "Test")
        git(self.root, "config", "user.email", "test@example.invalid")
        sha = self.publish(self.root, "root.md", "Root\n")
        self.sem.write_text(self.sem.read_text() + self.file_claim(self.root, "root.md"))
        return sha

    def test_worktree_called_iwe_root_does_not_take_root_claims(self) -> None:
        self.worktree_named_claim()
        sha = self.workspace_repository()
        git(self.root / "site", "worktree", "add", "--detach",
            str(self.root / ".iwe-runtime/isolated-worktrees/iwe-root"))
        self.sem.write_text(self.sem.read_text() + f"commit: iwe-root {sha}\n")
        self.assertEqual(self.verify()["commits_checked"], 4)

    def test_claim_named_after_worktree_of_the_workspace_repository_passes(self) -> None:
        sha = self.workspace_repository()
        git(self.root, "worktree", "add", "--detach",
            str(self.root / ".iwe-runtime/isolated-worktrees/root-wp578"))
        self.sem.write_text(self.sem.read_text() + f"commit: root-wp578 {sha}\n")
        self.assertEqual(self.verify()["commits_checked"], 3)

    def test_claim_limit_holds_after_names_are_merged(self) -> None:
        linked = self.worktree_named_claim()
        sha = git(linked, "rev-parse", "HEAD")
        self.sem.write_text(self.sem.read_text() + f"commit: site {sha}\n" * close.MAX_CLAIMS_PER_REPOSITORY)
        with self.assertRaisesRegex(proof.ProofError, "too many claims"):
            self.verify()

    def test_differently_cased_workspace_path_is_not_outside(self) -> None:
        self.workspace_site()
        cased = self.base / self.root.name.upper() / "scratch" / "site" / ".git"
        self.claimed_site_clone(self.root / "scratch", claim_repo=str(cased))
        # Git reports the true-case common dir, which then mismatches the claim.
        self.refused()

    def test_dirty_owned_file_blocks(self) -> None:
        (self.gov / "inbox/WP-484.md").write_text("Unpublished\n")
        self.refused()

    def test_stale_checkout_refusal_names_checkout_and_lag(self) -> None:
        # A linked worktree of the governance repo trails the remote and carries its own commit
        # on the owned path: the refusal must say which checkout it is and how far behind.
        stale = self.base / "stale-worktree"
        git(self.gov, "worktree", "add", "-q", "--detach", str(stale), "HEAD")
        git(stale, "config", "user.name", "Test")
        git(stale, "config", "user.email", "test@example.invalid")
        (stale / "inbox/WP-484.md").write_text("diverged local copy\n")
        git(stale, "commit", "-q", "-am", "local divergence")
        self.publish(self.gov, "inbox/other.md", "server moved on\n")
        self.sem.write_text(self.sem.read_text().replace(
            f"governance_worktree: {self.gov}", f"governance_worktree: {stale}"))
        with self.assertRaises((proof.ProofError, ValueError, OSError)) as ctx:
            self.verify()
        message = str(ctx.exception)
        self.assertIn("owned path differs from published content", message)
        self.assertIn(str(stale), message)
        self.assertIn("commits behind published main", message)

    def test_staged_owned_file_blocks(self) -> None:
        (self.gov / "inbox/WP-484.md").write_text("Unpublished\n")
        git(self.gov, "add", "inbox/WP-484.md")
        self.refused()

    def test_staged_edit_with_published_working_bytes_blocks(self) -> None:
        target = self.gov / "inbox/WP-484.md"
        original = target.read_text()
        target.write_text("Unpublished staged edit\n")
        git(self.gov, "add", "inbox/WP-484.md")
        target.write_text(original)
        self.assertTrue(git(self.gov, "diff", "--cached", "--", "inbox/WP-484.md"))
        self.refused()

    def test_clean_unclaimed_commit_on_owned_path_blocks(self) -> None:
        (self.gov / "inbox/WP-484.md").write_text("Unpublished\n")
        git(self.gov, "add", "inbox/WP-484.md")
        git(self.gov, "commit", "-m", "unregistered unpublished work")
        self.refused()

    def test_missing_owned_report_blocks(self) -> None:
        (self.reports / self.report).unlink()
        self.refused()

    def test_insight_may_mention_an_issue_number(self) -> None:
        report = self.base / "report.md"
        report.write_text("# Сессия\n\n## Главный инсайт\n\nЗапрос #656 доехал.\n\n## Достигнуто\n\nДа.\n",
                          encoding="utf-8")
        close.report_filled(report)
        report.write_bytes("# Сессия\r\n\r\n## Главный инсайт\r\n#656 доехал.\r\n".encode())
        close.report_filled(report)
        report.write_text("# Сессия\n\n## Главный инсайт\n\n## Достигнуто\n\nЗапрос #656.\n", encoding="utf-8")
        with self.assertRaises(proof.ProofError):
            close.report_filled(report)

    def test_published_empty_insight_blocks(self) -> None:
        sha = self.publish(self.reports, self.report, "# Session\n\n## Главный инсайт\n\n## Достигнуто\nDone\n")
        self.sem.write_text(self.sem.read_text().replace(self.report_sha, sha))
        self.refused()

    def test_foreign_harness_blocks(self) -> None:
        with self.assertRaises(proof.ProofError):
            close.verify_session(self.root, "codex", "owned", "different-thread")

    def test_kimi_conversation_identity_proves_session_ownership(self) -> None:
        kimi_sem = self.root / ".iwe-runtime/sessions/kimi-owned.open"
        self.sem.rename(kimi_sem)
        kimi_sem.write_text(kimi_sem.read_text().replace(
            "agent: codex\nsession_id: owned\nharness_session_id: native-thread",
            "agent: kimi\nsession_id: owned\nkimi_conversation_id: session-kimi-native"))
        result = close.verify_session(self.root, "kimi", "owned", "session-kimi-native")
        self.assertEqual(result["result"], "ok")
        with self.assertRaises(proof.ProofError):
            close.verify_session(self.root, "kimi", "owned", "session-other")

    def test_missing_session_does_not_fall_back(self) -> None:
        with self.assertRaises(OSError):
            close.verify_session(self.root, "codex", "missing", "native-thread")

    def test_mismatched_identity_blocks(self) -> None:
        self.sem.write_text(self.sem.read_text().replace("session_id: owned", "session_id: foreign"))
        self.refused()

    def test_symlink_semaphore_blocks(self) -> None:
        target = self.sem.with_suffix(".saved")
        self.sem.rename(target)
        self.sem.symlink_to(target)
        self.refused()

    def test_missing_report_attribution_blocks(self) -> None:
        self.sem.write_text(self.sem.read_text().replace(f"orz_file: {self.report}", "orz_file: ../foreign"))
        self.refused()

    def test_unqualified_file_blocks(self) -> None:
        self.sem.write_text(self.sem.read_text() + "file: unexpected.txt\n")
        self.refused()

    def test_ignored_owned_file_blocks(self) -> None:
        (self.gov / ".git/info").mkdir(exist_ok=True)
        (self.gov / ".git/info/exclude").write_text("secret-output\n")
        (self.gov / "secret-output").write_text("not published\n")
        self.sem.write_text(self.sem.read_text() + self.file_claim(self.gov, "secret-output"))
        self.refused()

    def test_duplicate_attribution_key_blocks(self) -> None:
        self.sem.write_text(self.sem.read_text().replace('"path": "inbox/WP-484.md"',
                           '"path": "wrong", "path": "inbox/WP-484.md"'))
        self.refused()

    def test_malformed_commit_blocks(self) -> None:
        self.sem.write_text(self.sem.read_text() + "commit: malformed\n")
        self.refused()

    def test_claim_prefix_without_delimiter_blocks(self) -> None:
        original = self.sem.read_text()
        for extra in ("file:unpublished", "file_v2:{}", "commit:unpublished", " file: hidden", "commit : hidden"):
            with self.subTest(extra=extra):
                self.sem.write_text(original + extra + "\n")
                self.refused()

    def test_recorded_report_checkout_is_always_checked(self) -> None:
        checkout = self.base / "report-worktree"
        git(self.reports, "worktree", "add", "-b", "report-owned", str(checkout))
        self.sem.write_text(self.sem.read_text().replace(f"orz_sessions_dir: {self.reports}",
                                                       f"orz_sessions_dir: {checkout}"))
        self.assertEqual(self.verify()["result"], "ok")
        (checkout / self.report).write_text(self.content + "Unpublished report change\n")
        self.refused()

    def test_unregistered_report_checkout_blocks(self) -> None:
        checkout = self.base / "report-worktree"
        git(self.reports, "worktree", "add", "-b", "report-owned", str(checkout))
        copied = self.base / "copied-worktree"
        shutil.copytree(checkout, copied)
        self.sem.write_text(self.sem.read_text().replace(f"orz_sessions_dir: {self.reports}",
                                                       f"orz_sessions_dir: {copied}"))
        self.refused()

    def test_published_untracked_report_projection_requires_exact_bytes_and_empty_index(self) -> None:
        checkout = self.base / "report-source"
        git(self.reports, "worktree", "add", "-b", "report-source", str(checkout))
        new_report = "2026-11/2026-11-15-WP-484.md"
        source = self.publish(checkout, new_report, self.content)
        self.sem.write_text(self.sem.read_text().replace(self.report, new_report).replace(
            f"commit: MC-sessions {self.report_sha}",
            f"commit: MC-sessions {source} {checkout} report-source"))
        target = self.reports / new_report
        target.write_text(self.content)
        self.assertTrue(git(self.reports, "status", "--porcelain", "--", new_report).startswith("??"))
        self.assertEqual(self.verify()["result"], "ok")
        target.write_text("Unpublished projection\n")
        self.refused()
        git(self.reports, "add", new_report)
        target.write_text(self.content)
        self.refused()

    def test_missing_remote_blocks(self) -> None:
        git(self.gov, "remote", "set-url", "origin", str(self.base / "nonexistent"))
        self.refused()

    def test_remote_deleted_after_previous_fetch_blocks(self) -> None:
        remote = Path(git(self.gov, "remote", "get-url", "origin"))
        git(remote, "update-ref", "-d", "refs/heads/main")
        self.refused()

    def test_cherry_pick_in_registered_worktree(self) -> None:
        worktree = self.base / "owned-worktree"
        git(self.gov, "worktree", "add", "-b", "owned", str(worktree))
        (worktree / "inbox/WP-484.md").write_text("Owned change\n")
        git(worktree, "add", "inbox/WP-484.md")
        git(worktree, "commit", "-m", "own change")
        source = git(worktree, "rev-parse", "HEAD")
        self.publish(self.gov, "foreign", "parallel remote change\n")
        git(self.gov, "cherry-pick", source)
        git(self.gov, "push", "origin", "HEAD:main")
        anchor = git(self.gov, "rev-parse", "HEAD")
        self.sem.write_text(self.sem.read_text().replace(f"governance_worktree: {self.gov}",
                            f"governance_worktree: {worktree}").replace(
                            f"commit: DS-my-strategy {self.gov_sha}",
                            f"commit: DS-my-strategy {source} {worktree} owned"))
        proof.record(self.gov, self.sem, "DS-my-strategy", anchor)
        (self.gov / "inbox/WP-484.md").write_text("another agent's ongoing edit\n")
        self.assertEqual(self.verify()["result"], "ok")
        self.sem.write_text("\n".join(line for line in self.sem.read_text().splitlines()
                                     if not line.startswith(proof.PREFIX)) + "\n")
        self.refused()

    def test_changed_path_missing_from_scope_blocks(self) -> None:
        self.sem.write_text(self.sem.read_text().replace(self.file_claim(self.gov, "inbox/WP-484.md"),
                           self.file_claim(self.gov, "unrelated")))
        self.refused()

    def test_multiple_owned_commits_in_one_squash(self) -> None:
        checkout = self.base / "squashed-worktree"
        git(self.gov, "worktree", "add", "-b", "owned-squash", str(checkout))
        sources = []
        for content in ("First owned change\n", "Second owned change\n"):
            (checkout / "inbox/WP-484.md").write_text(content)
            git(checkout, "add", "inbox/WP-484.md")
            git(checkout, "commit", "-m", "owned change")
            sources.append(git(checkout, "rev-parse", "HEAD"))
        git(self.gov, "merge", "--squash", "owned-squash")
        git(self.gov, "commit", "-m", "published squash")
        git(self.gov, "push", "origin", "HEAD:main")
        anchor = git(self.gov, "rev-parse", "HEAD")
        claims = "\n".join(f"commit: DS-my-strategy {sha} {checkout} owned-squash" for sha in sources)
        self.sem.write_text(self.sem.read_text().replace(f"governance_worktree: {self.gov}",
                            f"governance_worktree: {checkout}").replace(
                            f"commit: DS-my-strategy {self.gov_sha}", claims))
        proof.record(self.gov, self.sem, "DS-my-strategy", anchor)
        self.assertEqual(self.verify()["result"], "ok")

    def cherry_picked_claim(self) -> str:
        """An owned commit delivered as a cherry-pick: the claim needs a receipt."""
        worktree = self.base / "owned-worktree"
        git(self.gov, "worktree", "add", "-b", "owned", str(worktree))
        (worktree / "inbox/WP-484.md").write_text("Owned change\n")
        git(worktree, "add", "inbox/WP-484.md")
        git(worktree, "commit", "-m", "own change")
        source = git(worktree, "rev-parse", "HEAD")
        self.publish(self.gov, "foreign", "parallel remote change\n")
        git(self.gov, "cherry-pick", source)
        git(self.gov, "push", "origin", "HEAD:main")
        self.sem.write_text(self.sem.read_text().replace(f"governance_worktree: {self.gov}",
                            f"governance_worktree: {worktree}").replace(
                            f"commit: DS-my-strategy {self.gov_sha}",
                            f"commit: DS-my-strategy {source} {worktree} owned"))
        proof.record(self.gov, self.sem, "DS-my-strategy", git(self.gov, "rev-parse", "HEAD"))
        receipts = [line for line in self.sem.read_text().splitlines()
                    if line.startswith(proof.PREFIX)]
        self.assertEqual(len(receipts), 1)
        return receipts[0]

    def test_stale_duplicate_receipt_does_not_hide_the_holding_one(self) -> None:
        receipt = json.loads(self.cherry_picked_claim()[len(proof.PREFIX):])
        stale = dict(receipt, anchor_commit=git(self.gov, "rev-parse", "HEAD~1"))
        self.sem.write_text(self.sem.read_text() + proof.PREFIX + json.dumps(stale) + "\n")
        self.assertEqual(self.verify()["result"], "ok")

    def test_two_holding_receipts_for_one_commit_block(self) -> None:
        line = self.cherry_picked_claim()
        self.sem.write_text(self.sem.read_text() + line + "\n")
        with self.assertRaisesRegex(proof.ProofError, "ambiguous publication receipts"):
            self.verify()

    def test_only_stale_receipts_block(self) -> None:
        line = self.cherry_picked_claim()
        receipt = json.loads(line[len(proof.PREFIX):])
        stale = dict(receipt, anchor_commit=git(self.gov, "rev-parse", "HEAD~1"))
        self.sem.write_text(self.sem.read_text().replace(line, proof.PREFIX + json.dumps(stale)))
        with self.assertRaisesRegex(proof.ProofError, "lacks verified publication"):
            self.verify()

    def test_git_timeout_while_checking_a_receipt_propagates(self) -> None:
        self.cherry_picked_claim()
        timeout = subprocess.TimeoutExpired(["git"], 15)
        with mock.patch.object(proof, "reconstruct_receipt", side_effect=timeout):
            with self.assertRaises(subprocess.TimeoutExpired):
                self.verify()

    def move_report_to_clone(self, clone: Path) -> None:
        """Record the report in a separate clone that no file_v2 line names."""
        subprocess.run(["git", "clone", str(self.base / "MC-sessions.git"), str(clone)],
                       check=True, capture_output=True)
        git(clone, "config", "user.name", "Test")
        git(clone, "config", "user.email", "test@example.invalid")
        sha = self.publish(clone, self.report, self.content + "Из отдельной копии.\n")
        self.sem.write_text(self.sem.read_text()
                            .replace(f"orz_sessions_dir: {self.reports}", f"orz_sessions_dir: {clone}")
                            .replace(self.file_claim(self.reports, self.report), "")
                            .replace(f"commit: MC-sessions {self.report_sha}", f"commit: MC-sessions {sha}"))

    def test_report_clone_without_file_v2_outside_workspace_passes(self) -> None:
        self.move_report_to_clone(self.base / "scratch/MC-sessions")
        self.assertEqual(self.verify()["commits_checked"], 2)

    def test_report_clone_without_file_v2_is_not_an_isolated_candidate(self) -> None:
        self.move_report_to_clone(self.root / ".iwe-runtime/isolated-worktrees/report-task")
        with self.assertRaisesRegex(proof.ProofError, "missing or ambiguous owned repository: MC-sessions"):
            self.verify()

    def claim_merge_commit(self, *, push: bool) -> None:
        git(self.gov, "checkout", "-q", "-b", "side")
        git(self.gov, "commit", "--allow-empty", "-m", "empty side commit")
        git(self.gov, "checkout", "-q", "main")
        git(self.gov, "merge", "--no-ff", "-m", "empty merge", "side")
        if push:
            git(self.gov, "push", "origin", "HEAD:main")
        sha = git(self.gov, "rev-parse", "HEAD")
        self.sem.write_text(self.sem.read_text() + f"commit: DS-my-strategy {sha}\n")

    def test_published_content_merge_commit_claim_passes(self) -> None:
        """The real case (FMT 7e523081): both sides changed files, merge is on main."""
        git(self.gov, "checkout", "-q", "-b", "side")
        (self.gov / "side-only.txt").write_text("side\n")
        git(self.gov, "add", "side-only.txt")
        git(self.gov, "commit", "-m", "side change")
        git(self.gov, "checkout", "-q", "main")
        (self.gov / "main-only.txt").write_text("main\n")
        git(self.gov, "add", "main-only.txt")
        git(self.gov, "commit", "-m", "main change")
        git(self.gov, "merge", "--no-ff", "-m", "content merge", "side")
        git(self.gov, "push", "origin", "HEAD:main")
        sha = git(self.gov, "rev-parse", "HEAD")
        self.sem.write_text(self.sem.read_text() + f"commit: DS-my-strategy {sha}\n")
        self.assertEqual(self.verify()["result"], "ok")

    def test_published_octopus_merge_commit_claim_passes(self) -> None:
        for branch in ("side-a", "side-b"):
            git(self.gov, "checkout", "-q", "-b", branch, "main")
            git(self.gov, "commit", "--allow-empty", "-m", branch)
        git(self.gov, "checkout", "-q", "main")
        git(self.gov, "merge", "--no-ff", "-m", "octopus", "side-a", "side-b")
        git(self.gov, "push", "origin", "HEAD:main")
        sha = git(self.gov, "rev-parse", "HEAD")
        self.sem.write_text(self.sem.read_text() + f"commit: DS-my-strategy {sha}\n")
        self.assertEqual(self.verify()["result"], "ok")

    def test_unpublished_merge_commit_claim_blocks(self) -> None:
        self.claim_merge_commit(push=False)
        with self.assertRaisesRegex(proof.ProofError, "empty or excessive source scope"):
            self.verify()

    def test_published_merge_commit_claim_passes(self) -> None:
        """WP-484 F361: a merge that is an ancestor of origin/main adds no owned path
        (diff-tree without -m is empty), so it used to block Quick Close forever and
        the claim could not be withdrawn either (REPLACE-proof says it is published)."""
        self.claim_merge_commit(push=True)
        result = self.verify()
        self.assertEqual(result["result"], "ok")

    def claim_empty_commit(self, *, push: bool) -> None:
        git(self.gov, "commit", "--allow-empty", "-m", "empty owned commit")
        if push:
            git(self.gov, "push", "origin", "HEAD:main")
        sha = git(self.gov, "rev-parse", "HEAD")
        self.sem.write_text(self.sem.read_text() + f"commit: DS-my-strategy {sha}\n")

    def test_published_empty_commit_claim_passes(self) -> None:
        self.claim_empty_commit(push=True)
        result = self.verify()
        self.assertEqual(result["result"], "ok")
        self.assertEqual(result["commits_checked"], 3)

    def test_unpublished_empty_commit_claim_blocks(self) -> None:
        self.claim_empty_commit(push=False)
        with self.assertRaisesRegex(proof.ProofError, "empty or excessive source scope"):
            self.verify()

    def trace(self, session_id: str = "owned", manual_marker: bool = False,
              section: str | None = "Quick Close") -> subprocess.CompletedProcess:
        protocol = self.base / "protocol.md"
        protocol.write_text("## Quick Close\n\n1. Publish [[gate:AR.005]]\n")
        state = self.base / "state"
        state.mkdir(exist_ok=True)
        if manual_marker:
            (state / "trace-owned-AR.005.done").touch()
        env = dict(os.environ, IWE_ROOT=str(self.root), IWE_AGENT="codex", IWE_SESSION_ID=session_id,
                   CODEX_THREAD_ID="native-thread", CLAUDE_SESSION_ID="owned",
                   RULE_SESSION_STATE_DIR=str(state), RULE_JOURNAL_DIR=str(self.base / "logs"))
        hook = LIB.parents[1] / ".claude/hooks/rule-engine.sh"
        command = ["bash", str(hook), "check-trace-satisfaction", "--protocol", str(protocol)]
        if section is not None:
            command.extend(["--section", section])
        return subprocess.run(command, env=env, text=True, capture_output=True)

    def test_rule_engine_consumes_real_session_proof(self) -> None:
        result = self.trace()
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        parsed = json.loads(result.stdout)
        self.assertEqual(parsed["verdict"], "ok")
        self.assertEqual(parsed["publication_evidence"]["commits_checked"], 2)

    def test_manual_marker_cannot_override_failed_publication(self) -> None:
        (self.gov / "inbox/WP-484.md").write_text("not published\n")
        result = self.trace(manual_marker=True)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertEqual(json.loads(result.stdout)["unsatisfied"][0]["key"], "AR.005")

    def test_rule_engine_unknown_session_blocks(self) -> None:
        result = self.trace(session_id="missing", manual_marker=True)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertEqual(json.loads(result.stdout)["verdict"], "block")

    def test_rule_engine_missing_identity_blocks(self) -> None:
        result = self.trace(session_id="", manual_marker=True)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        parsed = json.loads(result.stdout)
        self.assertEqual(parsed["publication_evidence"]["result"], "block")
        self.assertEqual(parsed["unsatisfied"][0]["key"], "AR.005")

    def test_short_or_omitted_scope_cannot_restore_legacy_permission(self) -> None:
        for section in ("Quick", None):
            with self.subTest(section=section):
                result = self.trace(session_id="", manual_marker=True, section=section)
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertEqual(json.loads(result.stdout)["publication_evidence"]["result"], "block")

    def calendar_trace(self, section: str | None) -> subprocess.CompletedProcess:
        today = dt.date.today()
        self.publish(self.gov, f"sessions/{today:%Y-%m}/{today:%Y-%m-%d}-calendar.md", self.content)
        protocol = self.root / ".claude/skills/day-close/SKILL.md"
        protocol.parent.mkdir(parents=True)
        protocol.write_text("## " + (section or "Day Close") + "\n\n1. Publish [[gate:AR.005]]\n")
        env = dict(os.environ, IWE_ROOT=str(self.root), IWE_AGENT="codex", IWE_SESSION_ID="",
                   CODEX_THREAD_ID="native-thread", RULE_REPO_DIR=str(self.gov),
                   RULE_SESSION_STATE_DIR=str(self.base / "calendar-state"),
                   RULE_JOURNAL_DIR=str(self.base / "calendar-logs"))
        command = ["bash", str(LIB.parents[1] / ".claude/hooks/rule-engine.sh"),
                   "check-trace-satisfaction", "--protocol", str(protocol)]
        if section is not None:
            command.extend(["--section", section])
        return subprocess.run(command, env=env, text=True, capture_output=True)

    def test_explicit_calendar_scope_keeps_existing_proof(self) -> None:
        result = self.calendar_trace("Week Close")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(json.loads(result.stdout)["verdict"], "ok")

    def test_registered_day_close_keeps_existing_proof(self) -> None:
        result = self.calendar_trace(None)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(json.loads(result.stdout)["verdict"], "ok")


class NoOwnerCloseEvidenceTest(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        base = Path(self.temp.name).resolve()
        remote = base / "remote.git"
        self.root = base / "workspace"
        subprocess.run(["git", "init", "--bare", "--initial-branch=main", str(remote)],
                       check=True, capture_output=True)
        subprocess.run(["git", "clone", str(remote), str(self.root)], check=True, capture_output=True)
        git(self.root, "config", "user.name", "Test")
        git(self.root, "config", "user.email", "test@example.invalid")
        git(self.root, "config", "core.hooksPath", "/dev/null")
        (self.root / "README.md").write_text("baseline\n")
        git(self.root, "add", "README.md")
        git(self.root, "commit", "-m", "baseline")
        git(self.root, "push", "origin", "HEAD:main")
        (self.root / ".git/info").mkdir(exist_ok=True)
        (self.root / ".git/info/exclude").write_text(
            "DS-my-strategy/\n.iwe-runtime/\nscripts/\nowner-status.json\nprotocol.md\nstate/\njournal/\n")
        self.run_id = "quick-close-external-task-1"
        self.harness = "native-thread"
        self.facts = {"agent": "codex", "wp": "", "session_file": "",
                      "session_file_exists": False, "has_diff": False, "commit_needed": False,
                      "repos": [str(self.root)], "repos_resolved": True}
        self.data = {"process_id": "quick-close", "run_id": self.run_id,
                     "owner_session_id": self.harness, "status": "waiting",
                     "current_step": "verify-r23", "results": {"gather-session-facts": self.facts}}
        self.card = self.root / "DS-my-strategy/inbox/agent/tasks" / f"RUN-{self.run_id}.md"
        self.card.parent.mkdir(parents=True)
        self.write_card()
        self.mapping = self.root / ".iwe-runtime/quick-close-harness-session" / f"{self.run_id}.session_id"
        self.mapping.parent.mkdir(parents=True)
        self.mapping.write_text(self.harness)
        self.owner = {"schema_version": 1, "owner_session_id": self.harness,
                      "state": "absent", "blockers": [], "proof": "admission-locked-snapshot/v1"}
        self.owner_file = self.root / "owner-status.json"
        self.write_owner()
        self.guard = self.root / "scripts/session-guard.sh"
        self.guard.parent.mkdir()
        self.guard.write_text('#!/bin/bash\ncat "$IWE_ROOT/owner-status.json"\n')

    def write_card(self) -> None:
        self.card.write_text("---\n" + json.dumps(self.data) + "\n---\n\n# Run\n")

    def write_owner(self) -> None:
        self.owner_file.write_text(json.dumps(self.owner))

    def verify(self) -> dict:
        return close.verify_session(self.root, "codex", "", self.harness, run_id=self.run_id)

    def test_exact_no_owner_run_passes_without_claiming_published_files(self) -> None:
        result = self.verify()
        self.assertEqual(result["result"], "ok")
        self.assertEqual(result["reason"], "no_owner_semaphore")
        self.assertEqual(result["scope"], "declared_repositories")
        self.assertEqual(result["repos_checked"], [str(self.root)])
        self.assertEqual(result["run_id"], self.run_id)
        self.assertEqual(result["files_checked"], 0)
        self.assertEqual(result["commits_checked"], 0)

    def test_no_run_id_does_not_turn_absence_into_success(self) -> None:
        with self.assertRaises(proof.ProofError):
            close.verify_session(self.root, "codex", "", self.harness)

    def test_mapping_accepts_runner_format_but_session_snapshot_still_requires_lf(self) -> None:
        self.assertEqual(proof.regular_file_snapshot(self.mapping), self.harness.encode())
        with self.assertRaises(proof.ProofError):
            proof.snapshot(self.mapping)

    def test_explicit_missing_session_never_falls_back_to_no_owner(self) -> None:
        with self.assertRaises(OSError):
            close.verify_session(self.root, "codex", "missing", self.harness, run_id=self.run_id)

    def test_wp_report_changes_and_missing_facts_block(self) -> None:
        original = self.facts.copy()
        for key, value in [("wp", "WP-484"), ("session_file", "report.md"),
                           ("session_file_exists", True), ("has_diff", True),
                           ("commit_needed", True), ("agent", "kimi"), ("has_diff", None),
                           ("repos_resolved", False)]:
            with self.subTest(key=key, value=value):
                self.facts.clear()
                self.facts.update(original)
                self.facts[key] = value
                self.write_card()
                with self.assertRaises(proof.ProofError):
                    self.verify()
        self.facts.clear()
        self.facts.update(original)
        del self.facts["wp"]
        self.write_card()
        with self.assertRaises(proof.ProofError):
            self.verify()

    def test_foreign_terminal_or_wrong_step_run_blocks(self) -> None:
        for key, value in [("owner_session_id", "foreign"), ("run_id", "quick-close-foreign"),
                           ("process_id", "day-close"), ("status", "failed"),
                           ("current_step", "gather-session-facts")]:
            with self.subTest(key=key):
                old = self.data[key]
                self.data[key] = value
                self.write_card()
                with self.assertRaises(proof.ProofError):
                    self.verify()
                self.data[key] = old

    def test_ambiguous_yaml_owner_blocks(self) -> None:
        self.card.write_text("---\nowner_session_id: foreign\n" +
                             "\n".join(f"{k}: {json.dumps(v)}" for k, v in self.data.items()) +
                             "\n---\n")
        with self.assertRaises(proof.ProofError):
            self.verify()

    def test_mapping_must_match_and_be_a_regular_file(self) -> None:
        self.mapping.write_text("foreign\n")
        with self.assertRaises(proof.ProofError):
            self.verify()
        self.mapping.unlink()
        self.mapping.symlink_to(self.owner_file)
        with self.assertRaises((proof.ProofError, OSError)):
            self.verify()

    def test_non_string_yaml_key_blocks(self) -> None:
        self.card.write_text("---\n? [ambiguous, key]\n: value\n---\n")
        with self.assertRaises(proof.ProofError):
            self.verify()

    def test_existing_unknown_or_unlocked_owner_blocks(self) -> None:
        original = self.owner.copy()
        for key, value in [("state", "present"), ("state", "unknown"),
                           ("owner_session_id", "foreign"), ("proof", "unlocked"),
                           ("blockers", ["live-session"])]:
            with self.subTest(key=key, value=value):
                self.owner = {**original, key: value}
                self.write_owner()
                with self.assertRaises(proof.ProofError):
                    self.verify()

    def test_owner_probe_error_blocks(self) -> None:
        self.guard.write_text("#!/bin/bash\nexit 7\n")
        with self.assertRaises(subprocess.CalledProcessError):
            self.verify()

    def test_run_change_during_probe_blocks(self) -> None:
        relative = self.card.relative_to(self.root)
        self.guard.write_text('#!/bin/bash\ncat "$IWE_ROOT/owner-status.json"\n' +
                              f'printf "\\nchanged\\n" >> "$IWE_ROOT/{relative}"\n')
        with self.assertRaises(proof.ProofError):
            self.verify()

    def test_empty_or_missing_repository_scope_blocks(self) -> None:
        self.facts["repos"] = []
        self.write_card()
        with self.assertRaises(proof.ProofError):
            self.verify()
        del self.facts["repos"]
        self.write_card()
        with self.assertRaises(proof.ProofError):
            self.verify()

    def test_new_file_after_gather_blocks(self) -> None:
        (self.root / "new.txt").write_text("unpublished\n")
        with self.assertRaisesRegex(proof.ProofError, "uncommitted changes"):
            self.verify()

    def test_clean_unpublished_commit_blocks(self) -> None:
        (self.root / "README.md").write_text("unpublished\n")
        git(self.root, "add", "README.md")
        git(self.root, "commit", "-m", "not published")
        self.assertEqual(git(self.root, "status", "--porcelain"), "")
        with self.assertRaisesRegex(proof.ProofError, "unpublished commits"):
            self.verify()

    def test_repository_change_during_probe_blocks(self) -> None:
        self.guard.write_text('#!/bin/bash\ncat "$IWE_ROOT/owner-status.json"\n' +
                              'printf "changed\\n" >> "$IWE_ROOT/README.md"\n')
        with self.assertRaisesRegex(proof.ProofError, "uncommitted changes"):
            self.verify()

    def test_trace_uses_exact_run_and_native_agent(self) -> None:
        protocol = self.root / "protocol.md"
        protocol.write_text("## Quick Close\n\n1. Publish [[gate:AR.005]]\n")
        env = dict(os.environ, IWE_ROOT=str(self.root), IWE_AGENT="", IWE_SESSION_ID="",
                   IWE_GOVERNANCE_REPO="DS-my-strategy", IWE_CLOSE_RUN_ID=self.run_id,
                   CODEX_THREAD_ID=self.harness, RULE_SESSION_STATE_DIR=str(self.root / "state"),
                   RULE_JOURNAL_DIR=str(self.root / "journal"))
        command = ["bash", str(LIB.parents[1] / ".claude/hooks/rule-engine.sh"),
                   "check-trace-satisfaction", "--protocol", str(protocol), "--section", "Quick Close"]
        result = subprocess.run(command, env=env, text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        evidence = json.loads(result.stdout)
        self.assertEqual(evidence["verdict"], "ok")
        self.assertEqual(evidence["publication_evidence"]["reason"], "no_owner_semaphore")
        env["IWE_CLOSE_RUN_ID"] = ""
        refused = subprocess.run(command, env=env, text=True, capture_output=True)
        self.assertNotEqual(refused.returncode, 0)
        self.assertEqual(json.loads(refused.stdout)["verdict"], "block")


if __name__ == "__main__":
    unittest.main()
