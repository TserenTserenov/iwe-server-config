"""Read-only AR.005 proof for an exact session or an explicit no-owner close run.

Never accept a caller's success flag or a model verdict. Reconstruct publication
receipts against a freshly fetched authorized branch and inspect every attributed path.
"""
from __future__ import annotations

import argparse
from collections import defaultdict
import json
import os
from pathlib import Path
import re
import subprocess

import claim_line
import publication_receipt as proof
import session_receipt_scope as scope


require = scope.require
SAFE_ID = re.compile(r"[A-Za-z0-9_.-]+")
ISOLATED_CLONES = Path(".iwe-runtime/isolated-worktrees")
# A published claim cannot be forgotten, so a day-long session must fit under this bound.
MAX_CLAIMS_PER_REPOSITORY = 128


class MissingPublication(proof.ProofError):
    """The selected branch does not prove delivery of a claimed commit."""


def require_claim_syntax(raw: bytes) -> None:
    for line in raw.decode().splitlines():
        match = re.match(r"^\s*(file(?:_v2)?|commit)\s*:", line)
        if match:
            require(line.startswith(match.group(1) + ": "), "malformed claim prefix")


def common_dir(repo: Path) -> Path:
    return proof.repository_identity(repo)[0]


def anchored_outside_clone(workspace: Path, parents: set[Path], clone: Path) -> bool:
    """A clone outside the workspace counts only when a same-name workspace clone
    shares its origin: session-guard.sh resolves the commit claim to that clone."""
    if clone.is_relative_to(workspace):
        return False
    origin = proof.repository_identity(clone)[1]
    return any((parent / clone.name / ".git").exists()
               and proof.repository_identity(parent / clone.name)[1] == origin
               for parent in parents)


def task_named_clone(workspace: Path, parents: set[Path], clone: Path, name: str) -> bool:
    """A separate clone directly under .iwe-runtime/isolated-worktrees/<one name>, or
    anywhere outside the workspace, counts for a claim when its origin equals the
    canonical copy's. Such clones are named after the task, not the repository
    (WP-484 F345: the WP-625 reindex clone; WP-529: a scratch clone called `mb`)."""
    if clone.is_relative_to(workspace) and clone.parent != workspace / ISOLATED_CLONES:
        return False
    origin = proof.repository_identity(clone)[1]
    return any((parent / name / ".git").exists()
               and proof.repository_identity(parent / name)[1] == origin
               for parent in parents)


def session_repo(workspace: Path, name: str, files: dict[Path, set[str]],
                 declared: set[Path]) -> Path:
    if name == "iwe-root":
        return workspace
    # The repository-qualified claims disambiguate a top-level clone from a
    # canonical product clone under one of the workspace's product directories.
    parents = {workspace, workspace / "DS-MCP", workspace / "DS-IT-systems"}
    candidates = [
        common.parent for common in files
        if (common.parent.name == name
            and (common.parent.parent in parents
                 or anchored_outside_clone(workspace, parents, common.parent)))
        # Only a repository the semaphore itself names in file_v2: the report's
        # repository is added to `files` without such a record.
        or (common in declared
            and task_named_clone(workspace, parents, common.parent, name))
    ]
    top_level = workspace / name
    common_dirs = {common_dir(candidate): candidate for candidate in candidates}
    if (top_level / ".git").exists():
        common = common_dir(top_level)
        if common in files:
            common_dirs[common] = top_level.resolve(strict=True)
    require(len(common_dirs) == 1, "missing or ambiguous owned repository: " + name)
    return next(iter(common_dirs.values()))


def canonical_path(value: str) -> Path:
    path = Path(value)
    require(path.is_absolute() and path.resolve(strict=True) == path,
            "noncanonical session path")
    return path


def session_files(raw: bytes, report: str,
                  reports_common: Path) -> tuple[dict[Path, set[str]], set[Path]]:
    """Owned paths per repository, and the repositories named by file_v2 records."""
    groups: dict[Path, set[str]] = defaultdict(set)
    pending = None
    unpaired = []
    for line in raw.decode().splitlines() + [""]:
        if pending is not None and not line.startswith("file_v2: "):
            unpaired.append(pending)
            pending = None
        if line.startswith("file: "):
            pending = line[6:]
            require(scope.exact_path(pending), "invalid file claim")
        elif line.startswith("file_v2: "):
            item = json.loads(line[9:], object_pairs_hook=scope.unique_object)
            require(isinstance(item, dict) and set(item) == {"path", "repo"}
                    and pending is not None and item["path"] == pending
                    and isinstance(item["repo"], str), "unpaired file attribution")
            common = canonical_path(item["repo"])
            require(common.name == ".git" and common.is_dir(), "invalid repository identity")
            groups[common].add(pending)
            pending = None
    require(unpaired == [report, "inbox/open-sessions.log"],
            "unqualified files outside the session report and runtime opening log")
    declared = set(groups)
    groups[reports_common].add(report)
    return dict(groups), declared


def session_commits(raw: bytes) -> dict[str, list[claim_line.Claim]]:
    groups: dict[str, list[claim_line.Claim]] = defaultdict(list)
    for line in raw.decode().splitlines():
        if not line.startswith("commit: "):
            continue
        claim = claim_line.parse(line)
        require(claim is not None and SAFE_ID.fullmatch(claim.repo) is not None
                and claim.repo not in {".", ".."}
                and claim_line.is_canonical_sha(claim.sha), "invalid commit claim")
        groups[claim.repo].append(claim)
        require(len(groups[claim.repo]) <= MAX_CLAIMS_PER_REPOSITORY, "too many claims in one repository")
    require(bool(groups), "no owned publication claims")
    return dict(groups)


def registered_checkout(repo: Path, candidate: Path) -> None:
    require(common_dir(candidate) == common_dir(repo), "checkout belongs to another repository")
    registered = proof.git(repo, "worktree", "list", "--porcelain", "-z").split(b"\0")
    require(registered.count(b"worktree " + os.fsencode(candidate)) == 1,
            "checkout is not uniquely registered")


def claims_by_repository(workspace: Path, declared: set[Path],
                         commits: dict[str, list[claim_line.Claim]]
                         ) -> dict[str, list[claim_line.Claim]]:
    """Move claims named after a linked session worktree to the repository it belongs to.

    session-guard.sh (_resolve_repo_checkout) already reads such a name this way, so it
    cannot be forgotten once published. Every moved commit is still proved under the
    repository name. A canonical copy with the claimed name always wins."""
    parents = (workspace, workspace / "DS-MCP", workspace / "DS-IT-systems")
    grouped: dict[str, list[claim_line.Claim]] = defaultdict(list)
    for name, claims in commits.items():
        linked = workspace / ISOLATED_CLONES / name
        if (name != "iwe-root" and (linked / ".git").is_file()
                and not any((parent / name / ".git").exists() for parent in parents)):
            common = common_dir(linked)
            if common in declared:
                registered_checkout(common.parent, linked)
                name = "iwe-root" if common.parent == workspace else common.parent.name
        grouped[name].extend(claims)
        require(len(grouped[name]) <= MAX_CLAIMS_PER_REPOSITORY, "too many claims in one repository")
    return dict(grouped)


def repository_checkouts(repo: Path, claims: list[claim_line.Claim],
                         governance: Path, reports: Path) -> set[Path]:
    checkouts = set()
    for claim in claims:
        if claim.checkout not in (None, "-"):
            checkout = canonical_path(claim.checkout)
            registered_checkout(repo, checkout)
            checkouts.add(checkout)
        else:
            checkouts.add(repo)
    for recorded in (governance, reports):
        if common_dir(repo) == common_dir(recorded):
            registered_checkout(repo, recorded)
            checkouts.add(recorded)
    return checkouts


def receipt_holds(repo: Path, raw: bytes, name: str, source: str, row: dict,
                  remote: str, target_ref: str) -> bool:
    """One receipt row, fully reconstructed. A failure of the row itself means it does
    not hold; a Git timeout or an OS error propagates and blocks the close instead."""
    try:
        anchor = row["anchor_commit"]
        return (isinstance(anchor, str) and claim_line.is_canonical_sha(anchor)
                and proof.ancestor(repo, anchor, remote)
                and row == proof.reconstruct_receipt(repo, raw, name, source, row, target_ref))
    except (KeyError, TypeError, ValueError, proof.ProofError):
        return False


def verified_receipt(repo: Path, raw: bytes, name: str, source: str, remote: str,
                     target_ref: str) -> dict:
    """Exactly one receipt row for (repo, source, target ref) must hold on its own.

    The old library could leave several rows for one commit (WP-484 F345, WP-625:
    two exact-squash rows, one of them stale); counting rows refused such a close
    even though one row proves delivery. Two holding rows stay ambiguous."""
    rows = []
    for line in raw.decode().splitlines():
        if line.startswith(proof.PREFIX):
            value = json.loads(line[len(proof.PREFIX):])
            if (isinstance(value, dict) and value.get("repo") == name
                    and value.get("source_commit") == source
                    and value.get("target_ref") == target_ref):
                rows.append(value)
    holding = [row for row in rows if receipt_holds(repo, raw, name, source, row, remote, target_ref)]
    if not holding:
        raise MissingPublication(
            f"owned commit lacks verified publication: {name} {source[:12]} on {target_ref}"
        )
    require(len(holding) == 1, f"ambiguous publication receipts: {name} {source[:12]}")
    return holding[0]


def published_empty_commit(repo: Path, sha: str, remote: str) -> bool:
    """A one-parent commit with its parent's tree, reachable from the checked branch,
    changes no path; anything else keeps the ordinary source-scope check."""
    pair = proof.commit_tree_pair(repo, sha)
    return pair is not None and pair[0] == pair[1] and proof.ancestor(repo, sha, remote)


def published_merge_commit(repo: Path, sha: str, remote: str) -> bool:
    """A merge commit reachable from the checked branch is already published and
    carries no path of its own for this check: `git diff-tree` without `-m` lists
    nothing for a merge, so `changed_paths` rejects it as an empty scope.
    Everything the session owns is still verified by `verify_paths` against the
    remote content, so skipping the merge loses no proof of owned files. What it
    does lose: the "commit changes an unattributed path" check for the merge
    itself (a conflict resolution touching an unclaimed file is not reported).
    An unpublished merge keeps the ordinary source-scope check."""
    parents = proof.git(repo, "rev-list", "--parents", "-n", "1", sha).decode().split()
    return len(parents) > 2 and proof.ancestor(repo, sha, remote)


def published_entries(repo: Path, raw: bytes, name: str,
                      claims: list[claim_line.Claim], remote: str,
                      paths: set[str], target_ref: str) -> dict[str, list[tuple[str, dict | None]]]:
    published: dict[str, list[tuple[str, dict | None]]] = defaultdict(list)
    needs_exact_receipt = proof.preclose_bot_release(raw, name, target_ref)
    for claim in claims:
        if published_empty_commit(repo, claim.sha, remote) or published_merge_commit(repo, claim.sha, remote):
            continue
        changed = set(proof.changed_paths(repo, claim.sha))
        require(changed <= paths, "commit changes an unattributed path")
        if not needs_exact_receipt and proof.ancestor(repo, claim.sha, remote):
            anchor = claim.sha
            rows = proof.entries(repo, claim.sha, sorted(changed))
        else:
            receipt = verified_receipt(repo, raw, name, claim.sha, remote, target_ref)
            anchor, rows = receipt["anchor_commit"], receipt["published_paths"]
        for row in rows:
            candidate = (anchor, row["entry"])
            if candidate not in published[row["path"]]:
                published[row["path"]].append(candidate)
    return dict(published)


def published_repository(workspace: Path, repo: Path, raw: bytes,
                         name: str, claims: list[claim_line.Claim], paths: set[str]
                         ) -> tuple[str, str, dict[str, list[tuple[str, dict | None]]]]:
    main = proof.fetch_target(repo, proof.MAIN_REF)
    try:
        return (proof.MAIN_REF, main,
                published_entries(repo, raw, name, claims, main, paths, proof.MAIN_REF))
    except MissingPublication as main_error:
        _, origin = proof.repository_identity(repo)
        allowed = proof.registered_product_refs(origin)
        if name == proof.BOT_REPO and origin == "github.com/aisystant/aist_bot":
            allowed |= proof.PEER_PRODUCT_REFS
        sources = {claim.sha for claim in claims}
        targets = set()
        for line in raw.decode().splitlines():
            if line.startswith(proof.PREFIX):
                receipt = json.loads(line[len(proof.PREFIX):])
                if (isinstance(receipt, dict) and receipt.get("repo") == name
                        and isinstance(receipt.get("source_commit"), str)
                        and receipt.get("source_commit") in sources
                        and isinstance(receipt.get("target_ref"), str)
                        and receipt.get("target_ref") in allowed
                        and receipt["target_ref"] != proof.MAIN_REF):
                    targets.add(receipt["target_ref"])
        verified = []
        for target in sorted(targets):
            proof.product_target(repo, raw, name, workspace, target)
            remote = proof.fetch_target(repo, target)
            try:
                entries = published_entries(repo, raw, name, claims, remote, paths, target)
            except MissingPublication:
                continue
            verified.append((target, remote, entries))
        if not verified:
            raise main_error
        require(len(verified) == 1, "ambiguous verified publication branches: " + name)
        return verified[0]


def require_clean_path(checkout: Path, path: str, actual: dict | None,
                       remote_entry: dict | None) -> None:
    status = proof.git(checkout, "status", "--porcelain=v1", "-z", "--untracked-files=all",
                       "--ignored", "--", path)
    if not status:
        return
    # A stale shared checkout may hold the exact published report as an
    # untracked projection. Never extend this exception to index changes.
    require(status == b"?? " + os.fsencode(path) + b"\0" and remote_entry is not None
            and actual == remote_entry
            and not proof.git(checkout, "ls-files", "--stage", "-z", "--", path)
            and proof.entries(checkout, "HEAD", [path])[0]["entry"] is None,
            "uncommitted owned path: " + path)


def lag_note(checkout: Path, remote: str, target_ref: str) -> str:
    """Name the checkout and how far it trails the published tip, so a stalled copy is not
    mistaken for a broken session or a broken sync service (WP-484 F327, 22.11: a session
    read this refusal as "the sync service is dead" while the copy was held by two dirty files)."""
    raw = proof.git(checkout, "rev-list", "--count", f"HEAD..{remote}", allowed=(0, 128)).decode().strip()
    behind = int(raw) if raw.isdigit() else None
    if behind:
        branch = target_ref.removeprefix("refs/heads/")
        return (f" (checkout {checkout} is {behind} commits behind published {branch}: "
                "advance that copy, then close again)")
    return f" (checkout {checkout})"


def verify_paths(repo: Path, checkouts: set[Path], paths: set[str], remote: str,
                 published: dict[str, list[tuple[str, dict | None]]], target_ref: str) -> dict:
    algorithm = proof.git(repo, "rev-parse", "--show-object-format").decode().strip()
    require(algorithm in {"sha1", "sha256"}, "unsupported Git object format")
    snapshots = {}
    remote_entries = {row["path"]: row["entry"] for row in proof.entries(repo, remote, sorted(paths))}
    for path in paths:
        expected = scope.latest_entry(repo, published[path]) if path in published else remote_entries[path]
        for checkout in checkouts:
            actual = scope.local_entry(checkout, path, algorithm)
            require_clean_path(checkout, path, actual, remote_entries[path])
            if not (actual == expected or actual == remote_entries[path]):
                # The diagnostic git call runs only on the failure path: a slow or failing
                # rev-list must never turn a valid close into a refusal.
                require(False, "owned path differs from published content: " + path
                        + lag_note(checkout, remote, target_ref))
            snapshots[(checkout, path)] = (actual, remote_entries[path])
    return snapshots


def report_filled(path: Path) -> None:
    text = proof.snapshot(path).decode()
    match = re.search(r"(?ms)^#{1,2} Главный инсайт[ \t\r]*\n(.*?)(?=^#{1,6} |\Z)", text)
    require(match is not None and bool(match.group(1).strip()), "session report is missing its insight")


def no_owner_run(workspace: Path, agent: str, harness: str,
                 run_id: str) -> tuple[Path, bytes, list[Path]]:
    """Require an explicit active run before considering an absent owner."""
    import yaml

    class UniqueLoader(yaml.SafeLoader):
        pass

    def unique_mapping(loader, node):
        pairs = loader.construct_pairs(node, deep=True)
        require(all(isinstance(key, str) for key, _ in pairs), "non-string run card key")
        return scope.unique_object(pairs)

    UniqueLoader.add_constructor(
        yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG,
        unique_mapping,
    )
    require(SAFE_ID.fullmatch(run_id) is not None and run_id.startswith("quick-close-"),
            "no-owner close requires an exact quick-close run id")
    governance = os.environ.get("IWE_GOVERNANCE_REPO", "DS-my-strategy")
    require(SAFE_ID.fullmatch(governance) is not None and governance not in {".", ".."},
            "invalid governance repository")
    card = workspace / governance / "inbox/agent/tasks" / f"RUN-{run_id}.md"
    raw = proof.snapshot(card)
    require(raw.startswith(b"---\n"), "run card has no frontmatter")
    parts = raw.decode().split("\n---\n", 1)
    require(len(parts) == 2, "run card frontmatter is incomplete")
    try:
        data = yaml.load(parts[0][4:], Loader=UniqueLoader)
    except yaml.YAMLError as error:
        raise ValueError("invalid run card frontmatter") from error
    require(isinstance(data, dict) and data.get("process_id") == "quick-close"
            and data.get("run_id") == run_id and data.get("owner_session_id") == harness
            and data.get("status") == "waiting" and data.get("current_step") == "verify-r23",
            "run is not this owner's active quick-close verification")
    results = data.get("results")
    require(isinstance(results, dict), "run results are missing")
    facts = results.get("gather-session-facts")
    required = {"agent", "wp", "session_file", "session_file_exists", "has_diff", "commit_needed",
                "repos", "repos_resolved"}
    require(isinstance(facts, dict) and required <= facts.keys()
            and facts["agent"] == agent and facts["wp"] in (None, "")
            and facts["session_file"] in (None, "")
            and facts["session_file_exists"] is False and facts["has_diff"] is False
            and facts["commit_needed"] is False and facts["repos_resolved"] is True,
            "no-owner close has a WP, report, changes, or incomplete gathered facts")
    declared = facts["repos"]
    require(isinstance(declared, list) and bool(declared)
            and all(isinstance(repo, str) for repo in declared), "no-owner repository scope is missing")
    repositories = [canonical_path(repo) for repo in declared]
    require(workspace in repositories and len(set(repositories)) == len(repositories),
            "no-owner repository scope must include the workspace exactly once")
    mapping = workspace / ".iwe-runtime/quick-close-harness-session" / f"{run_id}.session_id"
    require(proof.regular_file_snapshot(mapping).decode().strip() == harness,
            "run harness mapping mismatch")
    return card, raw, repositories


def require_clean_repository(repo: Path) -> None:
    require(not proof.git(repo, "status", "--porcelain=v1", "-z", "--untracked-files=normal"),
            "no-owner repository has uncommitted changes: " + str(repo))


def published_repositories(repositories: list[Path]) -> dict[Path, tuple[str, str]]:
    snapshots = {}
    for repo in repositories:
        remote = proof.fetch_target(repo, proof.MAIN_REF)
        head = proof.oid(repo, "HEAD^{commit}")
        require(proof.ancestor(repo, head, remote),
                "no-owner repository has unpublished commits: " + str(repo))
        require_clean_repository(repo)
        snapshots[repo] = (head, remote)
    return snapshots


def verify_no_owner(workspace: Path, agent: str, harness: str, run_id: str) -> dict:
    """Use the same locked absence proof as the runner's no-op release."""
    require(SAFE_ID.fullmatch(agent) is not None and SAFE_ID.fullmatch(harness) is not None
            and harness not in {".", "..", "default"}, "missing exact no-owner identity")
    workspace = workspace.resolve(strict=True)
    card, raw, repositories = no_owner_run(workspace, agent, harness, run_id)
    snapshots = published_repositories(repositories)
    result = subprocess.run(
        ["bash", str(workspace / "scripts/session-guard.sh"), "owner-status",
         "--owner-session-id", harness, "--owner-agent", agent],
        check=True, capture_output=True, text=True, timeout=30,
        env={**os.environ, "IWE_ROOT": str(workspace), "IWE_WORKSPACE": str(workspace)},
    )
    owner = json.loads(result.stdout, object_pairs_hook=scope.unique_object)
    require(isinstance(owner, dict) and owner.get("schema_version") == 1
            and owner.get("owner_session_id") == harness and owner.get("state") == "absent"
            and owner.get("proof") == "admission-locked-snapshot/v1"
            and owner.get("blockers") == [], "owner absence is not proved")
    current_card, current_raw, current_repositories = no_owner_run(workspace, agent, harness, run_id)
    require(current_card == card and current_raw == raw and current_repositories == repositories,
            "run changed during absence proof")
    for repo, (head, remote) in snapshots.items():
        require(proof.oid(repo, "HEAD^{commit}") == head
                and proof.oid(repo, proof.tracking_ref(repo, proof.MAIN_REF) + "^{commit}") == remote,
                "repository changed during absence proof")
        require_clean_repository(repo)
    return {"check": "session_close", "result": "ok", "run_id": run_id,
            "owner_session_id": harness, "reason": "no_owner_semaphore",
            "scope": "declared_repositories",
            "proof": owner["proof"], "files_checked": 0, "commits_checked": 0,
            "repos_checked": [str(repo) for repo in repositories]}


def verify_session(workspace: Path, agent: str, session_id: str, harness: str,
                   *, run_id: str = "") -> dict:
    if not session_id and run_id:
        return verify_no_owner(workspace, agent, harness, run_id)
    require(SAFE_ID.fullmatch(agent) is not None and SAFE_ID.fullmatch(session_id) is not None
            and session_id not in {".", "..", "default"} and bool(harness), "missing exact session identity")
    workspace = workspace.resolve(strict=True)
    semaphore = workspace / ".iwe-runtime" / "sessions" / f"{agent}-{session_id}.open"
    raw = proof.snapshot(semaphore)
    require_claim_syntax(raw)
    conversation_key = "kimi_conversation_id" if agent == "kimi" else "harness_session_id"
    require(proof.field(raw, "agent") == agent and proof.field(raw, "session_id") == session_id
            and proof.field(raw, conversation_key) == harness, "session owner mismatch")
    require(proof.field(raw, "close_path") in {"quick-close", "peer-session", "unknown"},
            "unsupported session close path")
    governance = canonical_path(proof.field(raw, "governance_worktree"))
    reports = canonical_path(proof.field(raw, "orz_sessions_dir"))
    report = proof.field(raw, "orz_file")
    require(scope.exact_path(report), "invalid recorded report address")
    files, declared = session_files(raw, report, common_dir(reports))
    commits = claims_by_repository(workspace, declared, session_commits(raw))
    checked_common = set()
    all_snapshots = []
    tips = []
    for name, claims in commits.items():
        repo = session_repo(workspace, name, files, declared)
        common = common_dir(repo)
        require(common in files and common not in checked_common, "ambiguous repository attribution")
        checked_common.add(common)
        checkouts = repository_checkouts(repo, claims, governance, reports)
        target_ref, remote, published = published_repository(
            workspace, repo, raw, name, claims, files[common]
        )
        tips.append((repo, target_ref, remote))
        snapshots = verify_paths(repo, checkouts, files[common], remote, published, target_ref)
        algorithm = proof.git(repo, "rev-parse", "--show-object-format").decode().strip()
        all_snapshots.append((algorithm, snapshots))
    require(checked_common == set(files), "file repository has no verified publication claims")
    report_filled(reports / report)
    for algorithm, snapshots in all_snapshots:
        for (checkout, path), (entry, remote_entry) in snapshots.items():
            actual = scope.local_entry(checkout, path, algorithm)
            require(actual == entry, "owned path changed during proof")
            require_clean_path(checkout, path, actual, remote_entry)
    require(all(proof.oid(repo, proof.tracking_ref(repo, target_ref) + "^{commit}") == remote
                for repo, target_ref, remote in tips)
            and proof.snapshot(semaphore) == raw, "session or publication changed during proof")
    return {"check": "session_close", "result": "ok", "session_id": session_id,
            "files_checked": sum(map(len, files.values())),
            "commits_checked": sum(map(len, commits.values())), "report": str(reports / report)}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--workspace", required=True, type=Path)
    parser.add_argument("--agent", required=True)
    parser.add_argument("--session-id", required=True)
    parser.add_argument("--harness-session-id", required=True)
    parser.add_argument("--run-id", default="", help="exact active quick-close run for a no-owner close")
    args = parser.parse_args()
    try:
        result = verify_session(args.workspace, args.agent, args.session_id, args.harness_session_id,
                                run_id=args.run_id)
    except (OSError, ValueError, ImportError, proof.ProofError, subprocess.SubprocessError) as error:
        print(json.dumps({"check": "session_close", "result": "block", "detail": str(error)}, ensure_ascii=False))
        return 1
    print(json.dumps(result, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
