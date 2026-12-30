#!/usr/bin/env python3
"""WP-561 F23: verifiable historical publication receipts, stored in a session.

The caller holds session-guard's transition lock when recording. Receipts are
an index into Git evidence, not trusted attestations: verification reconstructs
the proof, including the original claim, from immutable Git objects.
"""
from __future__ import annotations

import argparse
import difflib
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile
import time

try:
    import claim_line
except ImportError:  # loaded by file path (guard, tests): this directory is not on sys.path
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import claim_line

PREFIX = "publication_receipt_v2: "
MAX_BYTES = 1024 * 1024
MAX_CANDIDATES = 256
MAIN_REF = "refs/heads/main"
# Delivery evidence only: this policy never authorizes a push or deployment.
PEER_PRODUCT_REFS = frozenset({"refs/heads/pilot", "refs/heads/new-architecture"})
PRODUCT_BRANCH_REGISTRY_PATH = Path(__file__).with_name("product-branch-registry.json")
BOT_REPO = "aist_bot_newarchitecture"
BOT_ORIGIN = "github.com/aisystant/aist_bot"
BOT_REF = "refs/heads/new-architecture"
BOT_SOURCE = "f058845b20ee134eca5904a7b0dab99f893dc4f3"
BOT_ANCHOR = "bb95977a0c7cd5bd9404a14b3e1b42033d42f066"
BOT_CLAIMS = frozenset({BOT_SOURCE, "b772ae59a644720912148a554f3394e194ec17ab",
                        "234f0bd4d25b287c5e08332449564aae8e5091b9"})
BOT_PATHS = ["requirements.in", "requirements.txt"]
WP167_BOT_SESSION = "1791187833-14d2"
WP167_BOT_CLAIMS = frozenset({
    "34d8038d1f62ef16a0a213d0295b838869075166",
    "5b1786a08fa36a2682c5da38ff6fd9068e6ea1e7",
})
WP167_BOT_PATHS = frozenset({
    "config/settings.py", "core/scheduler.py",
    "docs/processes/process-16-publisher-content-scan.md",
    "tests/smoke/test_publisher_scan.py",
})


class ProofError(Exception):
    """Missing, ambiguous or inconsistent publication evidence."""


def git_env() -> dict[str, str]:
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    env.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull,
               GIT_NO_REPLACE_OBJECTS="1", GIT_GRAFT_FILE=os.devnull,
               GIT_TERMINAL_PROMPT="0", GIT_OPTIONAL_LOCKS="0",
               GIT_NO_LAZY_FETCH="1", GIT_LITERAL_PATHSPECS="1")
    return env


def git(repo: Path, *args: str, env=None, input=None, allowed=(0,)) -> bytes:
    result = subprocess.run(["git", "-C", str(repo), *args], input=input,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            env=env or git_env(), timeout=15, check=False)
    if result.returncode not in allowed:
        raise ProofError("git " + args[0] + " failed: " +
                         result.stderr.decode("utf-8", "replace")[-400:])
    return result.stdout


def oid(repo: Path, ref: str) -> str:
    return git(repo, "rev-parse", "--verify", ref).decode().strip()


def default_tracking_ref(repo: Path) -> str:
    """origin/HEAD of the checkout, else origin/main: the rule of session-guard.sh."""
    value = git(repo, "symbolic-ref", "-q", "refs/remotes/origin/HEAD", allowed=(0, 1))
    return value.decode().strip() or "refs/remotes/origin/main"


def ancestor(repo: Path, before: str, after: str) -> bool:
    return subprocess.run(["git", "-C", str(repo), "merge-base", "--is-ancestor",
                           before, after], env=git_env(), stdout=subprocess.DEVNULL,
                          stderr=subprocess.DEVNULL, timeout=15).returncode == 0


def regular_file_snapshot(path: Path) -> bytes:
    fd = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
    try:
        info = os.fstat(fd)
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid()
                or info.st_nlink != 1 or not 0 < info.st_size <= MAX_BYTES):
            raise ProofError("unsafe session file")
        with os.fdopen(fd, "rb", closefd=False) as stream:
            raw = stream.read(MAX_BYTES + 1)
        current = os.lstat(path)
        if ((current.st_dev, current.st_ino, current.st_size) !=
                (info.st_dev, info.st_ino, len(raw)) or b"\0" in raw):
            raise ProofError("session changed or malformed")
        return raw
    finally:
        os.close(fd)


def snapshot(path: Path) -> bytes:
    raw = regular_file_snapshot(path)
    if not raw.endswith(b"\n"):
        raise ProofError("session changed or malformed")
    return raw


def field(raw: bytes, key: str) -> str:
    values = [line[len(key) + 2:] for line in raw.decode().splitlines()
              if line.startswith(key + ": ")]
    if len(values) != 1 or not values[0]:
        raise ProofError("missing/duplicate " + key)
    return values[0]


def claims(raw: bytes, repo_name: str, repo: Path) -> list[str]:
    result = []
    for line in raw.decode().splitlines():
        if not line.startswith("commit: " + repo_name + " "):
            continue
        # The claim is the pair (repo, sha); a 4-field line (WP-484 Ф275 precondition 3)
        # adds checkout and branch as context. The proof keeps the strict canonical sha.
        try:
            claim = claim_line.parse(line)
        except claim_line.ClaimError:
            raise ProofError("malformed source claim") from None
        if claim is None or not claim_line.is_canonical_sha(claim.sha):
            raise ProofError("malformed source claim")
        if claim.sha not in result:
            result.append(claim.sha)
    # PREPARED close already freezes its source inventory in this semaphore,
    # including commits which predate note-commit. Bind that inventory to the
    # same repository and session, never to caller-supplied source lists.
    if b'close_delivery_version: ' in raw:
        common = Path(git(repo, 'rev-parse', '--path-format=absolute', '--git-common-dir').decode().strip()).resolve()
        if Path(field(raw, 'close_delivery_common_dir')).resolve() == common:
            if (field(raw, 'close_delivery_version') != 'isolate-push/v2'
                    or field(raw, 'close_delivery_session_id') != field(raw, 'session_id')
                    or field(raw, 'close_delivery_target_ref') != 'refs/heads/main'):
                raise ProofError('invalid prepared source identity')
            sources = json.loads(field(raw, 'close_delivery_source_commits'))
            if (not isinstance(sources, list) or len(sources) > MAX_CANDIDATES
                    or any(not isinstance(sha, str) or not re.fullmatch(r'[0-9a-f]{40}|[0-9a-f]{64}', sha)
                           for sha in sources)):
                raise ProofError('invalid prepared source inventory')
            for sha in sources:
                if sha not in result:
                    result.append(sha)
    return result


def changed_paths(repo: Path, source: str) -> list[str]:
    raw = git(repo, "diff-tree", "--root", "--no-commit-id", "--name-only",
              "--no-renames", "-r", "-z", source)
    paths = [os.fsdecode(item) for item in raw.split(b"\0") if item]
    if not paths or len(paths) > 4096:
        raise ProofError("empty or excessive source scope")
    return paths


def entries(repo: Path, commit: str, paths: list[str]) -> list[dict]:
    found = {}
    for row in git(repo, "ls-tree", "-rz", "--full-tree", commit, "--", *paths).split(b"\0"):
        if not row:
            continue
        meta, name = row.split(b"\t", 1)
        mode, kind, sha = meta.decode().split()
        found[os.fsdecode(name)] = {"mode": mode, "kind": kind, "oid": sha}
    return [{"path": path, "entry": found.get(path)} for path in paths]


def replay_matches(repo: Path, source: str, anchor: str) -> bool:
    source_line = git(repo, "rev-list", "--parents", "-n", "1", source).decode().split()
    if len(source_line) != 2:
        return False
    return range_replay_matches(repo, source_line[1], source, anchor)


def range_replay_matches(repo: Path, base: str, tip: str, anchor: str) -> bool:
    anchor_line = git(repo, "rev-list", "--parents", "-n", "1", anchor).decode().split()
    if len(anchor_line) != 2:
        return False
    if oid(repo, anchor + "^{tree}") == oid(repo, anchor_line[1] + "^{tree}"):
        return False
    objects = Path(git(repo, "rev-parse", "--path-format=absolute",
                       "--git-path", "objects").decode().strip())
    fmt = git(repo, "rev-parse", "--show-object-format").decode().strip()
    with tempfile.TemporaryDirectory(prefix="iwe-receipt-proof-") as directory:
        scratch = Path(directory)
        env = git_env()
        git(scratch, "init", "--bare", "--quiet", "--template=", "--object-format=" + fmt, env=env)
        env["GIT_ALTERNATE_OBJECT_DIRECTORIES"] = json.dumps(str(objects))
        env["GIT_ATTR_SOURCE"] = git(scratch, "mktree", env=env, input=b"").decode().strip()
        result = subprocess.run(
            ["git", "-C", str(scratch), "-c", "merge.renames=false", "merge-tree",
             "--write-tree", "--merge-base=" + base, anchor_line[1], tip],
            env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=30)
        return (result.returncode == 0 and result.stdout.decode().strip() ==
                oid(repo, anchor + "^{tree}"))


def owned_chain(repo: Path, raw: bytes, name: str, source: str) -> tuple[str, list[str]]:
    """The complete linear claimed series containing source.

    An independent series in the same session needs its own publication proof.
    Squash delivery proves the final revision of this series, not historical
    publication of intermediate versions subsequently edited by its owner.
    """
    owned = set(claims(raw, name, repo))
    if source not in owned or len(owned) > 256:
        raise ProofError("squash requires a bounded session-owned source")
    parents: dict[str, str] = {}
    children: dict[str, list[str]] = {}
    for commit in owned:
        row = git(repo, "rev-list", "--parents", "-n", "1", commit).decode().split()
        if len(row) == 2:
            parents[commit] = row[1]
        for parent in row[1:]:
            if parent in owned:
                children.setdefault(parent, []).append(commit)
    current = source
    while current in parents and parents[current] in owned:
        current = parents[current]
    if current not in parents:
        raise ProofError("squash series must have single-parent commits")
    base = parents[current]
    chain = [current]
    while children.get(current):
        following = children[current]
        if len(following) != 1 or len(chain) >= 32:
            raise ProofError("squash series is branched or excessive")
        current = following[0]
        if current not in parents or parents[current] != chain[-1]:
            raise ProofError("squash series must have single-parent commits")
        chain.append(current)
    if source not in chain or not 2 <= len(chain) <= 32:
        raise ProofError("squash requires a bounded session-owned series")
    if oid(repo, base + "^{tree}") == oid(repo, chain[-1] + "^{tree}"):
        raise ProofError("squash series has no net change")
    return base, chain


def squash_receipt(repo: Path, raw: bytes, name: str, source: str, anchor: str,
                   target_ref: str) -> dict:
    base, chain = owned_chain(repo, raw, name, source)
    anchor_row = git(repo, "rev-list", "--parents", "-n", "1", anchor).decode().split()
    if len(anchor_row) != 2 or not ancestor(repo, base, anchor_row[1]):
        raise ProofError("published commit does not reproduce the owned series")
    if not range_replay_matches(repo, base, chain[-1], anchor):
        # Work can continue after an earlier PR was squashed. Prove that
        # published prefix, leaving later claims to their own proof. Only an
        # unambiguous exact full-tree match is eligible; replay still checks it.
        anchor_tree = oid(repo, anchor + "^{tree}")
        prefixes = [chain[:end] for end in range(max(2, chain.index(source) + 1), len(chain))
                    if oid(repo, chain[end - 1] + "^{tree}") == anchor_tree]
        if len(prefixes) != 1 or not range_replay_matches(repo, base, prefixes[0][-1], anchor):
            raise ProofError("published commit does not reproduce the owned series")
        chain = prefixes[0]
    result = receipt_identity(repo, raw, name, source, anchor, target_ref)
    return {**result, "proof": "exact-squash-series", "series_base": base,
            "series_commits": chain, "series_tip_tree": oid(repo, chain[-1] + "^{tree}")}


def commit_tree_pair(repo: Path, source: str) -> tuple[str, str] | None:
    row = git(repo, "rev-list", "--parents", "-n", "1", source).decode().split()
    if len(row) != 2:
        return None
    return oid(repo, row[1] + "^{tree}"), oid(repo, source + "^{tree}")


def rebased_squash_receipt(repo: Path, raw: bytes, name: str, source: str,
                           alias: str, anchor: str, target_ref: str) -> dict:
    """Reconstruct both a whole-tree rebase equivalence and its squash proof."""
    owned = claims(raw, name, repo)
    if (source not in owned or alias not in owned or source == alias or len(owned) > 256):
        raise ProofError("rebase requires two bounded session-owned claims")
    pair = commit_tree_pair(repo, source)
    if pair is None or pair[0] == pair[1] or commit_tree_pair(repo, alias) != pair:
        raise ProofError("rebase does not preserve both complete trees")
    result = squash_receipt(repo, raw, name, alias, anchor, target_ref)
    return {**result, **receipt_identity(repo, raw, name, source, anchor, target_ref),
            "proof": "exact-rebased-squash-series", "series_source": alias}


def tracking_ref(repo: Path, target_ref: str) -> str:
    if (target_ref != MAIN_REF
            and target_ref not in PEER_PRODUCT_REFS | registered_product_refs(repository_identity(repo)[1])):
        raise ProofError("publication target is outside delivery policy")
    return "refs/remotes/origin/" + target_ref.removeprefix("refs/heads/")


def _reject_duplicate_keys(pairs: list[tuple[str, object]]) -> dict:
    seen = set()
    result = {}
    for key, value in pairs:
        if key in seen:
            raise ProofError("duplicate key in product branch registry")
        seen.add(key)
        result[key] = value
    return result


def registered_product_refs(origin: str) -> frozenset[str]:
    """Human-curated extra delivery branches, keyed by repository origin.

    Separate from PEER_PRODUCT_REFS (built-in bot refs): adding a branch here
    is a trust-policy change, not a code change, and must name a full ref,
    never a wildcard or a pattern.
    """
    path = PRODUCT_BRANCH_REGISTRY_PATH
    try:
        raw = path.read_bytes()
    except FileNotFoundError:
        return frozenset()
    if path.is_symlink() or not (0 < len(raw) <= MAX_BYTES):
        raise ProofError("product branch registry unreadable")
    data = json.loads(raw, object_pairs_hook=_reject_duplicate_keys)
    if not isinstance(data, dict) or data.get("schema") != "product-branch-registry/v1":
        raise ProofError("unsupported product branch registry schema")
    products = data.get("products")
    if not isinstance(products, dict):
        raise ProofError("invalid product branch registry")
    refs = products.get(origin, [])
    if not isinstance(refs, list) or not all(
        isinstance(ref, str) and re.fullmatch(r"refs/heads/[A-Za-z0-9._/-]+", ref)
        for ref in refs
    ):
        raise ProofError("invalid product branch registry entry for " + origin)
    return frozenset(refs)


def repository_identity(repo: Path) -> tuple[Path, str]:
    value = git(repo, "rev-parse", "--path-format=absolute", "--git-common-dir")
    common = Path(value.decode().strip()).resolve(strict=True)
    origin = git(repo, "remote", "get-url", "origin").decode().strip()
    origin = re.sub(r"^[a-zA-Z][a-zA-Z0-9+.-]*://", "", origin)
    origin = re.sub(r"^[^@/]*@", "", origin).replace(":", "/")
    return common, re.sub(r"\.git$", "", origin)


def legacy_product_scope(repo: Path, raw: bytes, common: Path, name: str) -> None:
    """A legacy root checkout needs exact repository-qualified file claims."""
    scope = []
    for line in raw.decode().splitlines():
        if not line.startswith("file_v2: "):
            continue
        item = json.loads(line[len("file_v2: "):])
        if not isinstance(item, dict) or item.get("repo") != str(common):
            continue
        path = item.get("path")
        if (not isinstance(path, str) or not path or path.startswith("/")
                or any(part in {"", ".", ".."} for part in path.rstrip("/").split("/"))):
            raise ProofError("invalid repository-qualified file scope")
        scope.append(path)
    for commit in claims(raw, name, repo):
        for path in changed_paths(repo, commit):
            if not any(path == declared or (declared.endswith("/") and path.startswith(declared))
                       for declared in scope):
                raise ProofError("legacy product change lacks repository-qualified file scope")


def preclose_bot_release(raw: bytes, name: str, target_ref: str) -> bool:
    return (name == BOT_REPO and target_ref == BOT_REF
            and b"close_delivery_version: " not in raw
            and b"close_path: unknown" in raw.splitlines()
            and field(raw, "close_path") == "unknown")


def product_target(repo: Path, raw: bytes, name: str, root: Path, target_ref: str) -> None:
    """Bind product delivery to a claimed repository and an approved branch."""
    if target_ref not in PEER_PRODUCT_REFS | {MAIN_REF} | registered_product_refs(repository_identity(repo)[1]):
        raise ProofError("publication recovery requires a peer product delivery target")
    root = root.resolve(strict=True)
    common, origin = repository_identity(repo)
    prepared = (b"close_delivery_version: " in raw
                and field(raw, "close_delivery_version") == "isolate-push/v2")
    # Quick Close verifies delivery before freezing the close inventory.
    # Permit the ordinary bot's official release ref at that point, with
    # exact commit ancestry and repository-qualified files.
    exact_release = (origin == "github.com/aisystant/aist_bot"
                     and preclose_bot_release(raw, name, target_ref))
    legacy_bot = (field(raw, "close_path") == "unknown" and name == BOT_REPO
                  and target_ref == BOT_REF and origin == "github.com/aisystant/aist_bot"
                  and prepared
                  and frozenset(claims(raw, name, repo)) == BOT_CLAIMS)
    ordinary_bot = (field(raw, "close_path") == "unknown" and name == BOT_REPO
                    and origin == "github.com/aisystant/aist_bot"
                    and target_ref in PEER_PRODUCT_REFS
                    and prepared
                    and not legacy_bot)
    # WP-167 opened before repository-qualified file claims were recorded.
    # Admit only its immutable two-commit publisher scope; receipt construction
    # still has to prove each claimed commit by exact replay on the fetched ref.
    legacy_wp167 = (field(raw, "close_path") == "unknown" and name == BOT_REPO
                    and target_ref == BOT_REF and origin == "github.com/aisystant/aist_bot"
                    and field(raw, "wp") == "WP-167"
                    and field(raw, "session_id") == WP167_BOT_SESSION
                    and prepared
                    and frozenset(claims(raw, name, repo)) == WP167_BOT_CLAIMS
                    and all(frozenset(changed_paths(repo, commit)) == WP167_BOT_PATHS
                            for commit in WP167_BOT_CLAIMS))
    if (field(raw, "close_path") != "peer-session"
            and not (legacy_bot or legacy_wp167 or ordinary_bot or exact_release)
            and (target_ref != MAIN_REF or not prepared)):
        raise ProofError("publication recovery requires a peer product delivery target")
    if (common.name != ".git" or common.parent.name != name
            or common.parent.parent not in {root, root / "DS-MCP", root / "DS-IT-systems"}):
        raise ProofError("not a canonical product repository")
    protected = []
    # The server's workspace root may be a Nix mirror, not a Git checkout.
    if (root / ".git").exists():
        protected.append(root)
    for key in ("governance_worktree", "orz_sessions_dir"):
        value = Path(field(raw, key))
        if not value.is_absolute():
            raise ProofError("protected repository path must be absolute")
        protected.append(value.resolve(strict=True))
    for path in protected:
        other_common, other_origin = repository_identity(path)
        if common == other_common or origin == other_origin:
            raise ProofError("репозиторий защищён: в состоянии prepared квитанцию принимает только "
                             "закрытие (или ветка восстановления для MC-sessions)")
    sources = claims(raw, name, repo)
    if not sources:
        raise ProofError("no session-owned product claims")
    if exact_release:
        bindings = file_bindings(raw)
        if not all(source_bound(repo, raw, source, bindings) for source in sources):
            raise ProofError("bot release before close preparation requires exact file claims")
    elif common.parent.parent == root and not legacy_wp167:
        legacy_product_scope(repo, raw, common, name)
    if b"close_delivery_version: " in raw:
        frozen = json.loads(field(raw, "close_delivery_claimed_commits"))
        actual = sorted(set(line[8:] for line in raw.decode().splitlines() if line.startswith("commit: ")))
        if (not isinstance(frozen, list) or frozen != actual
                or field(raw, "close_delivery_session_id") != field(raw, "session_id")
                or field(raw, "close_delivery_version") != "isolate-push/v2"):
            raise ProofError("product claims differ from frozen session inventory")


def file_bindings(raw: bytes) -> set[tuple[str, str]]:
    """Reject malformed qualified claims before using their repository scope."""
    bindings = set()
    lines = raw.decode().splitlines()
    for index, line in enumerate(lines):
        if not line.startswith("file_v2: "):
            continue
        item = json.loads(line[len("file_v2: "):])
        if not isinstance(item, dict):
            raise ProofError("invalid repository-qualified file claim")
        path, declared_repo = item.get("path"), item.get("repo")
        if not isinstance(path, str) or not isinstance(declared_repo, str):
            raise ProofError("invalid repository-qualified file claim")
        if index == 0 or lines[index - 1] != "file: " + path:
            raise ProofError("unpaired repository-qualified file claim")
        bindings.add((declared_repo, path))
    return bindings


def source_bound(repo: Path, raw: bytes, source: str, bindings: set[tuple[str, str]]) -> bool:
    common, _ = repository_identity(repo)
    paths = changed_paths(repo, source)
    return bool(paths) and all((str(common), path) in bindings for path in paths)


def select_checkout(repo: Path, semaphore: Path, name: str, published: str,
                    root: Path) -> Path:
    """Prefer a same-origin product clone only for bound source changes."""
    raw = snapshot(semaphore)
    root = root.resolve(strict=True)
    if repo.resolve(strict=True) != root / name or repo.is_symlink():
        return repo
    original_common, original_origin = repository_identity(repo)
    if original_common != repo / ".git":
        return repo
    for container in (root / "DS-MCP", root / "DS-IT-systems"):
        candidate = container / name
        if not candidate.exists() or candidate.is_symlink():
            continue
        try:
            common, origin = repository_identity(candidate)
        except (OSError, ProofError, subprocess.SubprocessError, ValueError):
            continue
        if common != candidate / ".git" or origin != original_origin:
            continue
        if (git(candidate, "rev-parse", "--is-shallow-repository").strip() != b"false"
                or oid(candidate, published + "^{commit}") != published):
            continue
        bindings = file_bindings(raw)
        sources = claims(raw, name, candidate)
        if not sources or len(sources) > 64:
            continue
        bound = [source for source in sources if source_bound(candidate, raw, source, bindings)]
        if (bound and all((str(original_common), path) not in bindings
                          for source in bound for path in changed_paths(candidate, source))):
            if snapshot(semaphore) != raw:
                raise ProofError("session changed during checkout selection")
            return candidate
    if snapshot(semaphore) != raw:
        raise ProofError("session changed during checkout selection")
    return repo


def fetch_target(repo: Path, target_ref: str) -> str:
    tracking = tracking_ref(repo, target_ref)
    # A deleted branch must fail even if its old tracking ref still exists.
    # Network transport needs the user's credential helper. Proof commands
    # still use git_env(), which excludes global configuration and replacements.
    transport_env = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
    transport_env["GIT_TERMINAL_PROMPT"] = "0"
    git(repo, "fetch", "--quiet", "--no-tags", "--no-recurse-submodules",
        "origin", "+" + target_ref + ":" + tracking, env=transport_env)
    remote = oid(repo, tracking + "^{commit}")
    if target_ref == BOT_REF and repository_identity(repo)[1] == "github.com/aisystant/aist_bot":
        head = git(repo, "ls-remote", "--symref", "origin", "HEAD", target_ref,
                   env=transport_env).decode().splitlines()
        if head != ["ref: " + BOT_REF + "\tHEAD", remote + "\tHEAD",
                    remote + "\t" + BOT_REF]:
            raise ProofError("bot delivery target is not fresh origin HEAD")
    return remote


def verify_product(repo: Path, semaphore: Path, name: str, source: str, root: Path) -> bool:
    raw = snapshot(semaphore)
    allowed_refs = PEER_PRODUCT_REFS | registered_product_refs(repository_identity(repo)[1])
    targets = set()
    for line in raw.decode().splitlines():
        if not line.startswith(PREFIX):
            continue
        try:
            saved = json.loads(line[len(PREFIX):])
            if (isinstance(saved, dict) and saved.get("repo") == name
                    and saved.get("source_commit") == source
                    and saved.get("target_ref") in allowed_refs):
                targets.add(saved["target_ref"])
        except (TypeError, ValueError):
            continue
    for target in sorted(targets):
        product_target(repo, raw, name, root, target)
        remote = fetch_target(repo, target)
        if (snapshot(semaphore) == raw and
                verify(repo, semaphore, name, source, remote, target)):
            return True
    return False


def delivery_branches(origin: str) -> frozenset[str]:
    """Branches other than main that prove delivery without a recorded receipt.

    Bot only: a branch from the product registry still needs its receipt (verify_product).
    """
    return PEER_PRODUCT_REFS if origin == BOT_ORIGIN else frozenset()


def verify_delivery_branch(repo: Path, semaphore: Path, name: str, source: str) -> bool:
    """A claim that is an exact ancestor of a freshly fetched delivery branch is published.

    The bot ships through pilot and new-architecture, never main (WP-484, bug
    2026-12-24-session-release-checks-only-main-for-bot-commits). Same strength as the
    guard's own ancestor check on main, so a commit reverted later still counts as delivered.
    """
    raw = snapshot(semaphore)
    if source not in claims(raw, name, repo):
        raise ProofError("source commit is not claimed by this session")
    for target in sorted(delivery_branches(repository_identity(repo)[1])):
        try:
            remote = fetch_target(repo, target)
        except (ProofError, subprocess.SubprocessError) as error:
            print(f"delivery branch {target} not checked: {error}", file=sys.stderr)
            continue
        if ancestor(repo, source, remote):
            return snapshot(semaphore) == raw
    return False


def _claimed_pr_scope(repo: Path, semaphore: Path, name: str, source: str,
                      root: Path) -> tuple[bytes, str, str] | None:
    """Shared preconditions of the PR delivery proofs: (raw, agent, wp) or None.

    The commit is claimed by this session, the checkout is an own GitHub
    repository of the workspace, and it is neither the governance nor the
    sessions repository (those always need main).
    """
    raw = snapshot(semaphore)
    if source not in claims(raw, name, repo):
        return None
    if not re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", source):
        return None
    root = root.resolve(strict=True)
    common, origin = repository_identity(repo)
    common = common.resolve(strict=True)
    if (common.name != ".git" or common.parent.name != name
            or common.parent.parent not in {root, root / "DS-MCP", root / "DS-IT-systems"}
            or origin != "github.com/TserenTserenov/" + name):
        return None
    for key in ("governance_worktree", "orz_sessions_dir"):
        protected = Path(field(raw, key))
        if not protected.is_absolute():
            return None
        other_common, other_origin = repository_identity(protected.resolve(strict=True))
        if common == other_common or origin == other_origin:
            return None
    if oid(repo, source + "^{commit}") != source:
        return None
    agent = field(raw, "agent")
    wp = field(raw, "wp")
    if not re.fullmatch(r"[a-z][a-z0-9-]*", agent) or not re.fullmatch(r"WP-[0-9]+", wp):
        return None
    return raw, agent, wp


def _gh_json(endpoint: str, paginate: bool = False):
    args = ["gh", "api", *(["--paginate", "--slurp"] if paginate else []), endpoint]
    result = subprocess.run(args, env=git_env(), stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL, timeout=20)
    if result.returncode != 0 or len(result.stdout) > MAX_BYTES:
        return None
    return json.loads(result.stdout)


def _open_prs_with_commit(name: str, source: str) -> list[dict] | None:
    """Open, unmerged PRs of this repository into main that contain the commit."""
    pages = _gh_json("repos/TserenTserenov/" + name + "/commits/" + source + "/pulls",
                     paginate=True)
    if not isinstance(pages, list) or any(not isinstance(page, list) for page in pages):
        return None
    found = []
    for page in pages:
        for pr in page:
            if not isinstance(pr, dict):
                continue
            head, base = pr.get("head"), pr.get("base")
            if not isinstance(head, dict) or not isinstance(base, dict):
                continue
            head_repo, base_repo = head.get("repo"), base.get("repo")
            if not isinstance(head_repo, dict) or not isinstance(base_repo, dict):
                continue
            if (pr.get("state") == "open" and pr.get("merged_at") is None
                    and head_repo.get("full_name") == "TserenTserenov/" + name
                    and base_repo.get("full_name") == "TserenTserenov/" + name
                    and base.get("ref") == "main" and isinstance(head.get("ref"), str)
                    and isinstance(head.get("sha"), str)):
                found.append(pr)
    return found


def _remote_branch_is(repo: Path, branch: str, sha: str) -> bool:
    transport_env = {key: value for key, value in os.environ.items()
                     if not key.startswith("GIT_")}
    transport_env["GIT_TERMINAL_PROMPT"] = "0"
    remote = git(repo, "ls-remote", "origin", "refs/heads/" + branch,
                 env=transport_env).decode().strip()
    return remote == sha + "\trefs/heads/" + branch


def verify_review_pr(repo: Path, semaphore: Path, name: str, source: str,
                     root: Path) -> bool:
    """A live draft PR is delivery evidence for an explicitly claimed product commit.

    This does not attest deployment or merge. Both GitHub's current PR record
    and the remote Git ref must still point at the exact claimed commit.
    """
    scope = _claimed_pr_scope(repo, semaphore, name, source, root)
    if scope is None:
        return False
    raw, agent, wp = scope
    prs = _open_prs_with_commit(name, source)
    if prs is None:
        return False
    session_branch = (r"session-isolate/" + re.escape(agent) + r"-"
                      + re.escape(wp.lower().replace("-", "")) + r"-[a-zA-Z0-9._/-]+")
    matches = [pr["head"]["ref"] for pr in prs
               if pr.get("draft") is True and pr["head"]["sha"] == source
               and re.fullmatch(session_branch, pr["head"]["ref"])]
    if len(matches) != 1:
        return False
    return _remote_branch_is(repo, matches[0], source) and snapshot(semaphore) == raw


REPO_SHORT_NAMES = {"FMT-exocortex-template": "FMT"}
INBOX_ENTRY_RE = re.compile(r"^## И-\d+ · [^\n]*$", re.M)


def _wp_number(wp: str) -> str:
    return wp.removeprefix("WP-")


def _handoff_recorded(governance: Path, wp: str, name: str, number: int) -> bool:
    """Another WP's inbox, as committed in the session governance copy, holds an
    entry from this session's WP whose pointer names this PR.

    The governance copy itself has to reach main for the close to succeed, so
    the record is published together with the session, not trusted on its own.
    """
    names = "|".join(re.escape(item) for item in {name, REPO_SHORT_NAMES.get(name, name)})
    pr_ref = re.compile(
        r"github\.com/TserenTserenov/" + re.escape(name) + r"/pull/" + str(number) + r"(?!\d)"
        r"|(?<![\w-])(?:" + names + r")\s+(?:PR\s+)?[#№]\s?" + str(number) + r"(?!\d)")
    sender = re.compile(r"(?<![\w-])(?:WP|РП)-?" + _wp_number(wp) + r"(?!\d)")
    paths = set(git(governance, "ls-tree", "-r", "--name-only", "HEAD", "--", "inbox").decode().splitlines())
    for path in sorted(paths):
        match = re.fullmatch(r"inbox/(WP-\d+)/INBOX\.md", path)
        # The receiver is a real WP: its card sits next to its inbox (peer review 11.12).
        if (not match or match.group(1) == wp
                or f"inbox/{match.group(1)}/{match.group(1)}.md" not in paths):
            continue
        text = git(governance, "show", "HEAD:" + path).decode("utf-8", "replace")
        headers = list(INBOX_ENTRY_RE.finditer(text))
        for index, header in enumerate(headers):
            end = headers[index + 1].start() if index + 1 < len(headers) else len(text)
            origin_part = header.group(0).split(" · ")[2:3]
            if not origin_part or not sender.search(origin_part[0]):
                continue
            body = text[header.end():end]
            pointers = [line for line in body.splitlines() if line.startswith("Указатель:")]
            if any(pr_ref.search(line) for line in pointers):
                return True
    return False


def verify_handed_off_pr(repo: Path, semaphore: Path, name: str, source: str,
                         root: Path) -> bool:
    """An open PR handed to another WP is delivery evidence for the session's claimed commit.

    WP-561 F114: the session's work ends in a PR that another WP (its inbox
    entry from this WP names the PR) reviews and merges later, possibly after
    review commits on top. Neither merge nor deployment is attested: the claim
    is "handed over, still alive". Holds only while the PR is open, the claimed
    commit is in it (GitHub's commit-to-PR association plus an ancestry compare
    against the live head) and its branch on the remote points at that head.
    """
    scope = _claimed_pr_scope(repo, semaphore, name, source, root)
    if scope is None:
        return False
    raw, _agent, wp = scope
    prs = _open_prs_with_commit(name, source)
    if not prs:
        return False
    governance = Path(field(raw, "governance_worktree")).resolve(strict=True)
    for pr in prs:
        number, head = pr.get("number"), pr["head"]["sha"]
        if not isinstance(number, int) or not re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", head):
            continue
        if head != source:
            compare = _gh_json("repos/TserenTserenov/" + name + "/compare/" + source + "..." + head)
            if not isinstance(compare, dict) or compare.get("status") not in {"ahead", "identical"}:
                continue
        if (_handoff_recorded(governance, wp, name, number)
                and _remote_branch_is(repo, pr["head"]["ref"], head)
                and snapshot(semaphore) == raw):
            return True
    return False


def receipt(repo: Path, raw: bytes, repo_name: str, source: str, anchor: str,
            target_ref: str = MAIN_REF) -> dict:
    result = receipt_identity(repo, raw, repo_name, source, anchor, target_ref)
    if source == anchor:
        proof = "exact-commit"
    elif replay_matches(repo, source, anchor):
        proof = "exact-replay"
    else:
        raise ProofError("anchor does not reproduce the source change")
    return {**result, "proof": proof}


def receipt_identity(repo: Path, raw: bytes, repo_name: str, source: str, anchor: str,
                     target_ref: str) -> dict:
    if source not in claims(raw, repo_name, repo):
        raise ProofError("source is not claimed by this session")
    if oid(repo, source + "^{commit}") != source or oid(repo, anchor + "^{commit}") != anchor:
        raise ProofError("non-canonical commit identity")
    paths = changed_paths(repo, source)
    identity = {"agent": field(raw, "agent"), "session_id": field(raw, "session_id"),
                "repo": repo_name, "origin_sha256": hashlib.sha256(
                    git(repo, "remote", "get-url", "origin").strip()).hexdigest(),
                "target_ref": target_ref, "source_commit": source}
    return {"version": 2, **identity,
            "claim_id": hashlib.sha256(json.dumps(identity, sort_keys=True).encode()).hexdigest(),
            "source_tree": oid(repo, source + "^{tree}"),
            "source_paths": entries(repo, source, paths),
            "anchor_commit": anchor, "anchor_tree": oid(repo, anchor + "^{tree}"),
            "published_paths": entries(repo, anchor, paths)}


def bot_line_superset_receipt(repo: Path, raw: bytes, name: str, source: str,
                              anchor: str, target_ref: str) -> dict:
    """Prove the two exact dependency replacements within a wider bot commit."""
    if ((name, source, anchor, target_ref) != (BOT_REPO, BOT_SOURCE, BOT_ANCHOR, BOT_REF)
            or repository_identity(repo)[1] != "github.com/aisystant/aist_bot"
            or sorted(changed_paths(repo, source)) != BOT_PATHS
            or sorted(changed_paths(repo, anchor)) != BOT_PATHS):
        raise ProofError("unsupported line-superset publication")
    parents = []
    for commit in (source, anchor):
        row = git(repo, "rev-list", "--parents", "-n", "1", commit).decode().split()
        if len(row) != 2 or row[0] != commit:
            raise ProofError("line-superset commit is not linear")
        parents.append(row[1])
    before_source = entries(repo, parents[0], BOT_PATHS)
    before_anchor = entries(repo, parents[1], BOT_PATHS)
    if before_source != before_anchor or any(
            row["entry"] is None or row["entry"]["mode"] != "100644"
            or row["entry"]["kind"] != "blob" for row in before_source):
        raise ProofError("line-superset preimage differs")
    for path in BOT_PATHS:
        def lines(commit: str) -> list[str]:
            blob = git(repo, "show", commit + ":" + path)
            if len(blob) > 65536 or b"\0" in blob:
                raise ProofError("line-superset file exceeds text budget")
            return blob.decode("utf-8").splitlines(keepends=True)

        old = lines(parents[0])
        source_lines = lines(source)
        anchor_lines = lines(anchor)
        source_ops = [(tag, i1, i2, j1, j2) for tag, i1, i2, j1, j2 in
                      difflib.SequenceMatcher(None, old, source_lines, autojunk=False).get_opcodes()
                      if tag != "equal"]
        if len(source_ops) != 1:
            raise ProofError("source has more than one line replacement")
        tag, i1, i2, j1, j2 = source_ops[0]
        if tag != "replace" or i2 != i1 + 1 or j2 != j1 + 1:
            raise ProofError("source replacement is not a single line")
        old_line, new_line = old[i1], source_lines[j1]
        if (old.count(old_line) != 1 or old.count(new_line) != 0
                or source_lines.count(new_line) != 1
                or anchor_lines.count(old_line) != 0
                or anchor_lines.count(new_line) != 1):
            raise ProofError("line-superset replacement is ambiguous")
        anchor_ops = [(tag, a1, a2, b1, b2) for tag, a1, a2, b1, b2 in
                      difflib.SequenceMatcher(None, old, anchor_lines, autojunk=False).get_opcodes()
                      if tag != "equal"]
        if not any(tag == "replace" and a1 == i1 and a2 == i2 and b2 == b1 + 1
                   and anchor_lines[b1] == new_line for tag, a1, a2, b1, b2 in anchor_ops):
            raise ProofError("published commit lacks exact source replacement")
    return {**receipt_identity(repo, raw, name, source, anchor, target_ref),
            "proof": "exact-line-superset"}


def find_receipt(repo: Path, raw: bytes, name: str, source: str, published: str,
                 target_ref: str = MAIN_REF) -> dict:
    deadline = time.monotonic() + 20
    if ancestor(repo, source, published):
        return receipt(repo, raw, name, source, source, target_ref)
    if preclose_bot_release(raw, name, target_ref):
        raise ProofError("source is not on the bot release branch")
    if ((name, source, target_ref) == (BOT_REPO, BOT_SOURCE, BOT_REF)
            and ancestor(repo, BOT_ANCHOR, published)):
        return bot_line_superset_receipt(repo, raw, name, source, BOT_ANCHOR, target_ref)
    # A commit delivered on its own keeps this proof for good; the series proof
    # below stops verifying once the claimed series grows (WP-484 F345).
    if replay_matches(repo, source, published):
        return receipt(repo, raw, name, source, published, target_ref)
    try:
        aggregate = squash_receipt(repo, raw, name, source, published, target_ref)
    except ProofError:
        aggregate = None  # Individual historical publication may still prove this claim.
    if aggregate is not None:
        return aggregate
    pair = commit_tree_pair(repo, source)
    owned = claims(raw, name, repo)
    if pair is not None and pair[0] != pair[1] and len(owned) <= 256:
        for alias in owned:
            if time.monotonic() > deadline:
                raise ProofError("publication search exceeded time budget")
            try:
                if alias == source or commit_tree_pair(repo, alias) != pair:
                    continue
                return rebased_squash_receipt(repo, raw, name, source, alias, published, target_ref)
            except ProofError:
                continue
    candidates = git(repo, "rev-list", "--max-count=" + str(MAX_CANDIDATES),
                     published, "--", *changed_paths(repo, source)).decode().splitlines()
    for candidate in candidates:
        if time.monotonic() > deadline:
            raise ProofError("publication search exceeded time budget")
        if replay_matches(repo, source, candidate):
            return receipt(repo, raw, name, source, candidate, target_ref)
    raise ProofError("no exact publication anchor within search budget")


def reconstruct_receipt(repo: Path, raw: bytes, name: str, source: str, saved: dict,
                        target_ref: str = MAIN_REF) -> dict:
    if preclose_bot_release(raw, name, target_ref) and (
        saved.get("proof") != "exact-commit" or saved["anchor_commit"] != source
    ):
        raise ProofError("bot release before close preparation requires the exact source commit")
    if saved.get("proof") == "exact-squash-series":
        return squash_receipt(repo, raw, name, source, saved["anchor_commit"], target_ref)
    if saved.get("proof") == "exact-rebased-squash-series":
        return rebased_squash_receipt(repo, raw, name, source, saved["series_source"],
                                     saved["anchor_commit"], target_ref)
    if saved.get("proof") == "exact-line-superset":
        return bot_line_superset_receipt(repo, raw, name, source, saved["anchor_commit"], target_ref)
    return receipt(repo, raw, name, source, saved["anchor_commit"], target_ref)


def verify(repo: Path, semaphore: Path, name: str, source: str, remote: str,
           target_ref: str = MAIN_REF) -> bool:
    raw = snapshot(semaphore)
    for line in raw.decode().splitlines():
        if not line.startswith(PREFIX):
            continue
        try:
            saved = json.loads(line[len(PREFIX):])
            if not isinstance(saved, dict):
                continue
            if saved.get("repo") != name or saved.get("source_commit") != source:
                continue
            anchor = saved["anchor_commit"]
            if not re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", anchor):
                continue
            if (ancestor(repo, anchor, remote) and
                    saved == reconstruct_receipt(repo, raw, name, source, saved, target_ref) and
                    oid(repo, tracking_ref(repo, target_ref) + "^{commit}") == remote and
                    snapshot(semaphore) == raw):
                return True
        except (KeyError, TypeError, ValueError, ProofError):
            continue
    return False


def verified_anchors(repo: Path, semaphore: Path, name: str, remote: str) -> list[str]:
    """Reconstruct exact receipts before returning published candidate OIDs.

    Each anchor proves delivery of its own source claim. Callers must still
    independently prove preservation of an older claim against that anchor.
    """
    raw = snapshot(semaphore)
    anchors = set()
    for line in raw.decode().splitlines():
        if not line.startswith(PREFIX):
            continue
        try:
            saved = json.loads(line[len(PREFIX):])
            if not isinstance(saved, dict) or saved.get("repo") != name:
                continue
            source, anchor = saved["source_commit"], saved["anchor_commit"]
            if any(not isinstance(value, str) or not re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", value)
                   for value in (source, anchor)):
                continue
            if (ancestor(repo, anchor, remote)
                    and saved == reconstruct_receipt(repo, raw, name, source, saved)):
                anchors.add(anchor)
        except (KeyError, TypeError, ValueError, ProofError):
            continue
    if (oid(repo, default_tracking_ref(repo) + "^{commit}") != remote
            or snapshot(semaphore) != raw):
        raise ProofError("session or remote changed while verifying anchors")
    if len(anchors) > 32:
        raise ProofError("verified anchors exceed supersession proof budget")
    return sorted(anchors)


def append_receipts(repo: Path, semaphore: Path, raw: bytes, added: list[str],
                    remote: str, target_ref: str, recheck=None) -> None:
    """Append receipt lines atomically; the caller holds the session transition lock.

    Re-snapshots the session and re-reads the fetched target ref right before
    the replace; recheck() returning True means the caller's extra binding broke.
    """
    updated = raw + ("\n".join(added) + "\n").encode()
    if len(updated) > MAX_BYTES:
        raise ProofError("receipt would exceed session size limit")
    fd, temporary = tempfile.mkstemp(prefix=semaphore.name + ".receipt-", dir=semaphore.parent)
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(updated)
            stream.flush()
            os.fsync(stream.fileno())
        if snapshot(semaphore) != raw or oid(repo, tracking_ref(repo, target_ref) + "^{commit}") != remote:
            raise ProofError("session or remote changed while recording")
        if recheck is not None and recheck():
            raise ProofError("alternative checkout changed while recording")
        os.replace(temporary, semaphore)
        directory_fd = os.open(semaphore.parent, os.O_RDONLY)
        try:
            os.fsync(directory_fd)
        finally:
            os.close(directory_fd)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def record(repo: Path, semaphore: Path, name: str, published: str,
           target_ref: str = MAIN_REF, workspace: Path | None = None) -> int:
    raw = snapshot(semaphore)
    alternate = (workspace is not None and (workspace / name).exists()
                 and repo.resolve(strict=True) != (workspace / name).resolve())
    if (alternate
            and select_checkout(workspace / name, semaphore, name, published, workspace) != repo):
        raise ProofError("alternative checkout is no longer bound to source claims")
    bindings = file_bindings(raw) if alternate else set()
    remote = oid(repo, tracking_ref(repo, target_ref) + "^{commit}")
    if not ancestor(repo, published, remote):
        raise ProofError("publication is not on fetched " + target_ref)
    sources = claims(raw, name, repo)
    if not sources:
        raise ProofError("session has no commit claims for this repository")
    added = []
    proven = 0
    for source in sources:
        if verify(repo, semaphore, name, source, remote, target_ref):
            proven += 1
            continue
        try:
            evidence = find_receipt(repo, raw, name, source, published, target_ref)
        except ProofError:
            # A publisher may deliver one of several already declared claims.
            # Leave the others unproven; close still checks every claim.
            continue
        if alternate and not source_bound(repo, raw, source, bindings):
            raise ProofError("new receipt source lacks alternative checkout file scope")
        proven += 1
        added.append(PREFIX + json.dumps(evidence, sort_keys=True, separators=(",", ":")))
    if not proven:
        raise ProofError("no claimed change has a publication proof")
    if not added:
        return 0
    append_receipts(repo, semaphore, raw, added, remote, target_ref,
                    recheck=(lambda: select_checkout(workspace / name, semaphore, name,
                                                     published, workspace) != repo)
                    if alternate else None)
    return len(added)


def verify_checkout(repo: Path, semaphore: Path, name: str, remote: str) -> bool:
    """Strict alternative for a clean isolated checkout, never foreign history."""
    raw = snapshot(semaphore)
    head = oid(repo, "HEAD^{commit}")
    if git(repo, "status", "--porcelain=v1", "--untracked-files=all"):
        return False
    pending = git(repo, "rev-list", remote + ".." + head).decode().splitlines()
    owned = set(claims(raw, name, repo))
    if not pending or not set(pending).issubset(owned):
        return False
    return (all(verify(repo, semaphore, name, source, remote) for source in pending)
            and snapshot(semaphore) == raw and oid(repo, "HEAD^{commit}") == head
            and oid(repo, default_tracking_ref(repo) + "^{commit}") == remote
            and not git(repo, "status", "--porcelain=v1", "--untracked-files=all"))


MERGED_PR_ORIGIN_RE = re.compile(r"github\.com/((?:TserenTserenov|aisystant)/[A-Za-z0-9._-]+)")
MERGED_PRS_QUERY = """
query($owner: String!, $name: String!) {
  repository(owner: $owner, name: $name) {
    pullRequests(states: MERGED, last: 50, orderBy: {field: UPDATED_AT, direction: ASC}) {
      nodes {
        number baseRefName mergeCommit { oid }
        commits(first: 100) { nodes { commit { oid } } }
        timelineItems(first: 50, itemTypes: [HEAD_REF_FORCE_PUSHED_EVENT]) {
          nodes { ... on HeadRefForcePushedEvent { beforeCommit { oid } } }
        }
      }
    }
  }
}"""


def _merged_prs(slug: str) -> list[dict]:
    owner, name = slug.split("/")
    result = subprocess.run(
        ["gh", "api", "graphql", "-f", "query=" + MERGED_PRS_QUERY,
         "-f", "owner=" + owner, "-f", "name=" + name],
        env=git_env(), stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=30)
    if result.returncode != 0 or len(result.stdout) > MAX_BYTES:
        raise ProofError("merged pull requests of " + slug + " not read: "
                         + result.stderr.decode("utf-8", "replace")[-200:].strip())
    data = json.loads(result.stdout)
    try:
        return [{"number": pr["number"], "base": pr["baseRefName"],
                 "merge": (pr["mergeCommit"] or {}).get("oid"),
                 "commits": {node["commit"]["oid"] for node in pr["commits"]["nodes"]},
                 "replaced_heads": {node["beforeCommit"]["oid"]
                                    for node in pr["timelineItems"]["nodes"] if node.get("beforeCommit")}}
                for pr in data["data"]["repository"]["pullRequests"]["nodes"]]
    except (KeyError, TypeError) as error:
        raise ProofError("unexpected answer about merged pull requests of " + slug) from error


def _merge_answers_for(repo: Path, source: str, merge: str) -> bool:
    """Every path of `source` was settled by `merge`: changed by it or left as `source` had it.

    Without this a change dropped from the branch before the merge would count as delivered.
    """
    # Against the first parent: diff-tree alone prints nothing for a two-parent merge.
    raw = git(repo, "diff-tree", "--name-only", "--no-renames", "-r", "-z", merge + "^1", merge)
    settled = {os.fsdecode(item) for item in raw.split(b"\0") if item}
    paths = changed_paths(repo, source)
    for claimed, merged in zip(entries(repo, source, paths), entries(repo, merge, paths)):
        # A file that exists on one side only was lost or kept against the claim, not reviewed.
        undone = (claimed["entry"] is None) != (merged["entry"] is None)
        if undone or (claimed != merged and claimed["path"] not in settled):
            return False
    return True


def verify_merged_pr(repo: Path, semaphore: Path, name: str, source: str, remote: str) -> bool:
    """A claimed commit that went through a pull request merged into the default branch.

    A squash merge leaves neither the commit nor its patch in the branch (WP-484 Ф367:
    method-library PR 54, three claims, one commit in master). GitHub keeps the link: the
    commits of the PR and every head its author replaced by a force-push. The merge commit
    itself must be in the freshly fetched branch and settle every path of the claimed commit.
    Lines inside a settled file are not compared: what review changed there, it changed.
    """
    raw = snapshot(semaphore)
    if source not in claims(raw, name, repo):
        raise ProofError("source commit is not claimed by this session")
    _, origin = repository_identity(repo)
    match = MERGED_PR_ORIGIN_RE.fullmatch(origin)
    if match is None:
        return False
    for key in ("governance_worktree", "orz_sessions_dir"):
        # These two are published without pull requests and always need the branch itself.
        if repository_identity(Path(field(raw, key)).resolve(strict=True))[1] == origin:
            return False
    default_branch = default_tracking_ref(repo).removeprefix("refs/remotes/origin/")
    for pr in _merged_prs(match[1]):
        if (pr["base"] == default_branch and pr["merge"]
                and source in pr["commits"] | pr["replaced_heads"]
                and ancestor(repo, pr["merge"], remote)
                and _merge_answers_for(repo, source, pr["merge"])):
            print(f"claim {source} is part of merged pull request {match[1]}#{pr['number']}",
                  file=sys.stderr)
            return snapshot(semaphore) == raw
    return False


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("record", "verify", "verify-checkout", "verify-product",
                                           "verify-delivery-branch",
                                           "verify-review-pr", "verify-handed-off-pr",
                                           "verify-merged-pr", "select-checkout"))
    parser.add_argument("semaphore", type=Path)
    parser.add_argument("repo", type=Path)
    parser.add_argument("repo_name")
    parser.add_argument("commit")
    parser.add_argument("remote", nargs="?")
    parser.add_argument("--target-ref", default=MAIN_REF)
    parser.add_argument("--workspace", type=Path)
    args = parser.parse_args()
    try:
        if args.action == "select-checkout":
            if args.workspace is None:
                raise ProofError("checkout selection requires workspace identity")
            print(select_checkout(args.repo, args.semaphore, args.repo_name, args.commit,
                                  args.workspace))
            return 0
        if args.action == "verify-product":
            if args.workspace is None:
                raise ProofError("product proof requires workspace identity")
            return 0 if verify_product(args.repo, args.semaphore, args.repo_name, args.commit, args.workspace) else 1
        if args.action == "verify-delivery-branch":
            return 0 if verify_delivery_branch(args.repo, args.semaphore, args.repo_name, args.commit) else 1
        if args.action == "verify-review-pr":
            if args.workspace is None:
                raise ProofError("review PR proof requires workspace identity")
            return 0 if verify_review_pr(args.repo, args.semaphore, args.repo_name,
                                         args.commit, args.workspace) else 1
        if args.action == "verify-handed-off-pr":
            if args.workspace is None:
                raise ProofError("handed-off PR proof requires workspace identity")
            return 0 if verify_handed_off_pr(args.repo, args.semaphore, args.repo_name,
                                             args.commit, args.workspace) else 1
        if args.action == "record":
            if args.target_ref != MAIN_REF or args.workspace is not None:
                if args.workspace is None:
                    raise ProofError("product receipt requires workspace identity")
                raw = snapshot(args.semaphore)
                product_target(args.repo, raw, args.repo_name, args.workspace, args.target_ref)
                fetch_target(args.repo, args.target_ref)
                if snapshot(args.semaphore) != raw:
                    raise ProofError("session changed while fetching product target")
            print("publication receipts v2: " + str(record(args.repo, args.semaphore, args.repo_name,
                                                    args.commit, args.target_ref, args.workspace)))
            return 0
        if args.action == "verify-checkout":
            return 0 if verify_checkout(args.repo, args.semaphore, args.repo_name, args.commit) else 1
        if not args.remote:
            raise ProofError(args.action + " requires the fetched remote commit")
        if args.action == "verify-merged-pr":
            return 0 if verify_merged_pr(args.repo, args.semaphore, args.repo_name,
                                         args.commit, args.remote) else 1
        return 0 if verify(args.repo, args.semaphore, args.repo_name, args.commit, args.remote, args.target_ref) else 1
    except (ProofError, OSError, UnicodeError, ValueError, subprocess.SubprocessError) as error:
        print("publication receipt refused: " + str(error), file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
