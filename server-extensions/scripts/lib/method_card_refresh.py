"""Method card refresh (WP-620 F7): keep English Method Library cards aligned with their Russian sources.

A card of the Method Library pins the commit of the Russian source it was aligned with
(`origin.commit`). This module compares the pinned version with the current source in the pack,
asks a model for small local edits of the card (never a retranslation), applies them
deterministically, runs contract and term checks and prepares a draft for review.

Design (pilot decision 08.12.2026, ArchGate variant A, advice of Kimi and Codex, cold review by
Fable; session 2026-12-08-08-wp620-f7-estimate-inbox):
- the comparison and every write are deterministic; the model only proposes body edits;
- the state (what was already reported) lives in the strategy repository, next to the result;
- a draft is withheld while a term has no approved English name, the model reports a conflict
  or header fields need an editor;
- a model failure is never recorded as reported: the run exits non-zero and retries next time;
- nothing is written to the library repository.
"""

from __future__ import annotations

import copy
import difflib
import hashlib
import importlib.util
import json
import os
import re
import secrets
import shutil
import subprocess
import sys
import tempfile
import urllib.error
import urllib.request
from dataclasses import dataclass, field
from pathlib import Path
from typing import Callable

HEADER_RE = re.compile(r"^﻿?---\r?\n([\s\S]*?)\r?\n---(?:\r?\n|$)")
CARD_PATH_RE = re.compile(r"^sources/[^/]+/cards/[^/]+/METHOD\.md$")
CYRILLIC_RE = re.compile(r"[А-Яа-яЁё]")
VERSION_RE = re.compile(r"^(\d+)\.(\d+)\.(\d+)$")
URL_SHA_RE = re.compile(r"^(.*/blob/)[0-9a-f]{7,40}(/.+)$")
FIELD_NAME_RE = re.compile(r"[A-Za-z_]\w*(?:\.[A-Za-z_]\w*)*")
ABBREVIATION_RE = re.compile(r"^[A-Za-z](?:\.[A-Za-z])+$")  # e.g, i.e: not field names
# Header fields update_header() sets on every realignment; a model followup about them alone is noise.
PROGRAM_HEADER_FIELDS = frozenset({"origin.commit", "origin.url", "card_version"})
# update_header() only swaps the sha in origin.url; a moved or renamed source is an editor's job.
SOURCE_MOVE_RE = re.compile(r"\b(path|repo|repository|renamed?|moved?|relocated?|split|fork|upstream)\b", re.IGNORECASE)
HEADING_RE = re.compile(r"^(#{1,6}) +\S")
FENCE_RE = re.compile(r"^\s*(```|~~~)")
DIGITS_RE = re.compile(r"[0-9]+")
PHRASE_RE = re.compile(r"\*\*([^*\n]{2,60})\*\*|«([^»\n]{2,60})»")
PACK_NAME_RE = re.compile(r"^[A-Za-z0-9._-]+$")
NO_APPROVER = ("", "—", "-")

DRAFTS_DIR = "inbox/WP-608/card-drafts"
NOT_TERMS_FILE = f"{DRAFTS_DIR}/not-terms.txt"
PROMPT_FILE = Path(__file__).with_name("method-card-refresh-prompt.md")

MAX_PROMPT_CHARS = 400_000
MAX_EDITS = 40
MAX_EDIT_CHARS = 4_000
MAX_CHANGED_SHARE = 0.15
MIN_KEPT_SHARE = 0.3
MAX_SUMMARY_CHARS = 250

CURRENT, CHANGED = "current", "changed"
DRAFT_READY, POINTER_ONLY, NEEDS_EDITOR = "draft_ready", "pointer_only", "needs_editor"
AWAITS_TERM, EDIT_FAILED, MODEL_FAILED = "awaits_term", "edit_failed", "model_failed"
ORIGINAL_MISSING, BASE_UNREACHABLE = "original_missing", "base_unreachable"
SOURCE_MISMATCH, CARD_UNREADABLE = "source_mismatch", "card_unreadable"
SOURCE_UNAVAILABLE = "source_unavailable"
HAS_DRAFT = {DRAFT_READY, POINTER_ONLY}


class RefreshError(RuntimeError):
    """A failure that must stop the step it happened in (never swallowed)."""


class EnvironmentFailure(RefreshError):
    """The run cannot proceed: fetch, refs, credentials or a required tool is unavailable."""


# --- git helpers -------------------------------------------------------------------------


def git(repo: Path, *args: str, check: bool = True) -> str:
    result = subprocess.run(
        ["git", "-C", str(repo), *args], capture_output=True, text=True, encoding="utf-8"
    )
    if check and result.returncode != 0:
        raise RefreshError(f"git {' '.join(args)} in {repo}: {result.stderr.strip()[-800:]}")  # hooks put the reason last
    return result.stdout if result.returncode == 0 else ""


def git_show(repo: Path, rev: str, path: str) -> str | None:
    """File content at rev, byte-exact (no newline translation); None if the path is absent."""
    result = subprocess.run(["git", "-C", str(repo), "show", f"{rev}:{path}"], capture_output=True)
    if result.returncode != 0:
        return None
    try:
        return result.stdout.decode("utf-8")
    except UnicodeDecodeError as error:
        raise RefreshError(f"{path} at {rev} is not UTF-8") from error


def verify_ref(repo: Path, ref: str) -> str:
    sha = git(repo, "rev-parse", "--verify", "--quiet", f"{ref}^{{commit}}", check=False).strip()
    if not sha:
        raise EnvironmentFailure(f"ref {ref} does not resolve in {repo}")
    return sha


def commit_exists(repo: Path, sha: str) -> bool:
    if not re.fullmatch(r"[0-9a-f]{7,40}", sha):
        return False
    probe = subprocess.run(
        ["git", "-C", str(repo), "cat-file", "-e", f"{sha}^{{commit}}"], capture_output=True
    )
    return probe.returncode == 0


def run_checked(command: list[str], what: str, cwd: Path | None = None, env: dict[str, str] | None = None) -> str:
    result = subprocess.run(command, capture_output=True, text=True, cwd=cwd, env=env, stdin=subprocess.DEVNULL)
    if result.returncode != 0:
        tail = (result.stderr or result.stdout).strip()[-600:]
        raise RefreshError(f"{what} failed with code {result.returncode}: {tail}")
    return result.stdout


def sha256(*parts: str) -> str:
    digest = hashlib.sha256()
    for part in parts:
        digest.update(part.encode("utf-8"))
        digest.update(b"\x1f")
    return digest.hexdigest()


def one_line(text: str, limit: int = 300) -> str:
    return re.sub(r"\s+", " ", str(text)).strip()[:limit]


# --- card format -------------------------------------------------------------------------


@dataclass
class Card:
    path: str
    text: str
    header: dict
    body: str

    @property
    def method_id(self) -> str:
        return str(self.header.get("method_id") or self.path)


def render_card(header: dict, body: str) -> str:
    return "---\n" + json.dumps(header, indent=2, ensure_ascii=False) + "\n---\n" + body


def parse_card(text: str, path: str) -> Card:
    """Parse a card the way the library does and demand a lossless round trip."""
    match = HEADER_RE.match(text)
    if not match:
        raise RefreshError(f"{path}: missing or malformed frontmatter")
    try:
        header = json.loads(match.group(1))
    except json.JSONDecodeError as error:
        raise RefreshError(f"{path}: invalid JSON frontmatter: {error}") from error
    if not isinstance(header, dict):
        raise RefreshError(f"{path}: frontmatter must be an object")
    body = text[match.end():]
    if render_card(header, body) != text:
        raise RefreshError(
            f"{path}: header does not round-trip (BOM, CRLF or other layout); refusing to edit it"
        )
    return Card(path=path, text=text, header=header, body=body)


def list_card_paths(library: Path, ref: str) -> list[str]:
    names = git(library, "ls-tree", "-r", "--name-only", ref, "sources").splitlines()
    return sorted(name for name in names if CARD_PATH_RE.match(name))


# --- source comparison (no model) --------------------------------------------------------


@dataclass
class Comparison:
    status: str
    detail: str = ""
    base: str | None = None
    head: str | None = None
    head_commit: str = ""
    head_blob: str = ""
    repository: str = ""
    path: str = ""


def pack_name(repository: str) -> str:
    name = repository.rstrip("/").removesuffix(".git").rsplit("/", 1)[-1]
    if not PACK_NAME_RE.match(name) or name in (".", ".."):
        raise RefreshError(f"unsafe repository name: {repository!r}")
    return name


def pack_dir(packs_root: Path, repository: str) -> Path:
    name = pack_name(repository)
    directory = packs_root / name
    if not (directory / ".git").exists():
        raise RefreshError(f"no local clone of {name} in {packs_root}")
    remote = git(directory, "remote", "get-url", "origin", check=False).strip()
    if not remote.removesuffix(".git").endswith("/" + name):
        raise RefreshError(f"clone {directory} points to {remote!r}, expected {name}")
    return directory


def original_front_value(text: str, key: str) -> str:
    match = re.match(r"^---\n([\s\S]*?)\n---", text or "")
    if not match:
        return ""
    line = re.search(rf"^{re.escape(key)}:[ \t]*(.+)$", match.group(1), re.MULTILINE)
    return line.group(1).strip().strip("\"'") if line else ""


def compare_card(card: Card, packs_root: Path, pack_ref: str) -> Comparison:
    origin = card.header.get("origin")
    needed = ("repository", "path", "commit")
    if not isinstance(origin, dict) or any(not isinstance(origin.get(k), str) for k in needed):
        return Comparison(CARD_UNREADABLE, "card has no usable origin.repository/path/commit")
    repository, path, base_commit = origin["repository"], origin["path"], origin["commit"]
    found = {"repository": repository, "path": path}
    try:
        pack = pack_dir(packs_root, repository)
    except RefreshError as error:
        return Comparison(SOURCE_UNAVAILABLE, str(error), **found)
    head_commit = verify_ref(pack, pack_ref)
    entry = git(pack, "ls-tree", head_commit, "--", path, check=False).strip()
    if not entry:
        return Comparison(ORIGINAL_MISSING, f"{path} is not in {pack_ref}", **found)
    mode, _, rest = entry.partition(" ")
    blob = rest.split()[1] if len(rest.split()) > 1 else ""
    if mode != "100644":
        return Comparison(SOURCE_MISMATCH, f"{path} is not a regular file (mode {mode})", **found)
    if not commit_exists(pack, base_commit):
        return Comparison(BASE_UNREACHABLE, f"pinned commit {base_commit[:12]} not in clone", **found)
    try:
        base = git_show(pack, base_commit, path)
        head = git_show(pack, head_commit, path)
    except RefreshError as error:
        return Comparison(SOURCE_MISMATCH, str(error), **found)
    if base is None or head is None:
        return Comparison(BASE_UNREACHABLE, f"{path} missing at the pinned commit", **found)
    expected_id = origin.get("source_method_id")
    if expected_id and original_front_value(head, "id") != expected_id:
        return Comparison(SOURCE_MISMATCH, f"source id differs from {expected_id}", **found)
    status = CURRENT if base == head else CHANGED
    return Comparison(status, "", base, head, head_commit, blob, repository, path)


# --- terms -------------------------------------------------------------------------------


def load_terms_checker(path: Path):
    if not path.is_file():
        raise EnvironmentFailure(f"term checker not found: {path}")
    name = "check_card_terms"
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    # The checker declares dataclasses; before Python 3.13 the dataclass decorator looks the
    # module up in sys.modules, so it has to be registered before its body runs.
    sys.modules[name] = module
    try:
        spec.loader.exec_module(module)
    except BaseException:
        del sys.modules[name]
        raise
    return module


def collect_term_rows(checker, packs: dict[str, Path], pack_ref: str) -> list:
    """Every approved-terms table row of every pack, read at pack_ref (same SHAs as the sources)."""
    rows: list = []
    for name in sorted(packs):
        ref = verify_ref(packs[name], pack_ref)
        listing = git(packs[name], "grep", "-l", "-F", "Термин (RU)", ref, "--", "*.md", check=False)
        for line in sorted(listing.splitlines()):
            text = git_show(packs[name], ref, line.split(":", 1)[1])
            if text:
                rows += checker.parse_tables(text)
    return rows


def is_approved(row) -> bool:
    return bool((row.term_en or "").strip()) and (row.approved_by or "").strip() not in NO_APPROVER


def _normalize_phrase(phrase: str) -> str:
    return re.sub(r"\s+", " ", phrase.strip().strip(":.,;")).casefold()


def _ru_forms(term_ru: str) -> set[str]:
    return {_normalize_phrase(term_ru), _normalize_phrase(re.sub(r"\s*\(.*?\)\s*", " ", term_ru))}


WORD_RE = re.compile(r"[0-9A-Za-zА-Яа-яЁё]+")


ENDING_LETTERS = set("аяыиеёуюоьйм")
LONG_ENDING_LETTERS = ENDING_LETTERS | set("вхг")  # -ов, -ах, -его


def same_word(a: str, b: str) -> bool:
    """Two Russian word forms of one word: «рабочий»/«рабочего», «цель»/«цели», not «план»/«планка»."""
    if a == b:
        return True
    common = next((i for i, (x, y) in enumerate(zip(a, b)) if x != y), min(len(a), len(b)))
    tails = (a[common:], b[common:])
    shorter = min(len(a), len(b))
    if shorter <= 5:  # short words: only a vowel-like ending may differ («тема»/«темп» stay apart)
        return common >= shorter - 2 and all(set(t) <= ENDING_LETTERS for t in tails)
    return common >= max(5, shorter - 3) and all(len(t) <= 3 and set(t) <= LONG_ENDING_LETTERS for t in tails)


def occurs_in(phrase: str, source_words: set[str]) -> bool:
    """Every word of the phrase occurs in the source in some inflected form."""
    words = WORD_RE.findall(re.sub(r"\s*\(.*?\)\s*", " ", phrase).casefold())
    return bool(words) and all(any(same_word(w, s) for s in source_words) for w in words)


def source_words(source: str) -> set[str]:
    return set(WORD_RE.findall(source.casefold()))


def same_term(a: str, b: str) -> bool:
    """Two Russian phrases name the same term up to inflection."""
    return occurs_in(a, source_words(b)) and occurs_in(b, source_words(a))


def relevant_rows(approved: list, source: str) -> list:
    """Approved rows whose Russian term occurs in the source (any inflection): this card's key depends on them."""
    words = source_words(source)
    return [r for r in approved if occurs_in(r.term_ru, words)]


def rows_signature(rows: list) -> str:
    return sha256(json.dumps(
        sorted((r.term_ru, r.term_en, list(r.forbidden), r.approved_by or "") for r in rows),
        ensure_ascii=False,
    ))


def _phrases(text: str) -> list[str]:
    found = []
    for match in PHRASE_RE.finditer(text):
        phrase = _normalize_phrase(match.group(1) or match.group(2))
        if CYRILLIC_RE.search(phrase):
            found.append(phrase)
    return found


def _is_approved_row(line: str, known: set[str]) -> bool:
    """A table row whose first cell is an approved term: its comments are not new terms."""
    cells = line.strip().strip("|").split("|")
    return line.lstrip().startswith("|") and _normalize_phrase(cells[0]) in known


def _without_digits(phrase: str) -> str:
    """A phrase that differs from an old one only in digits (a date, a number) names nothing new."""
    return DIGITS_RE.sub("", phrase)


def new_russian_phrases(old: str, new: str, approved: list, not_terms: set[str]) -> list[str]:
    """Bold or quoted Russian phrases the source change introduced and no approved row names.

    A phrase counts as already seen when it equals an old phrase up to digits: correcting a date inside a
    bold line is not a new term (found in the 08.12.2026 acceptance run, WP-620 Ф7).
    """
    known = set().union(*(_ru_forms(r.term_ru) for r in approved)) if approved else set()
    named = [r.term_ru for r in approved] + list(not_terms)
    seen_before = {_without_digits(phrase) for phrase in _phrases(old)}
    added = "\n".join(
        line[1:] for line in difflib.unified_diff(old.splitlines(), new.splitlines(), lineterm="", n=0)
        if line.startswith("+") and not line.startswith("+++") and not _is_approved_row(line[1:], known)
    )
    result: list[str] = []
    for phrase in _phrases(added):
        if _without_digits(phrase) in seen_before or phrase in result or any(same_term(phrase, n) for n in named):
            continue
        result.append(phrase)
    return result


# --- model -------------------------------------------------------------------------------


@dataclass
class ModelReply:
    text: str
    input_tokens: int = 0
    output_tokens: int = 0
    model: str = ""


Ask = Callable[[str, str], ModelReply]


def make_asker(model: str, base_url: str, api_key: str, timeout: int = 240) -> Ask:
    """Anthropic Messages API, directly or through the platform gateway (ANTHROPIC_BASE_URL)."""
    if not api_key:
        raise EnvironmentFailure("ANTHROPIC_API_KEY is empty: refusing to start (no model access)")
    url = base_url.rstrip("/") + "/v1/messages"

    def ask(system: str, user: str) -> ModelReply:
        payload = json.dumps({
            "model": model, "max_tokens": 8000, "temperature": 0, "system": system,
            "messages": [{"role": "user", "content": user}],
        }).encode("utf-8")
        headers = {"content-type": "application/json", "x-api-key": api_key,
                   "anthropic-version": "2023-06-01"}
        last_error = ""
        for _attempt in (1, 2):
            request = urllib.request.Request(url, data=payload, headers=headers, method="POST")
            try:
                with urllib.request.urlopen(request, timeout=timeout) as response:
                    data = json.loads(response.read().decode("utf-8"))
            except urllib.error.HTTPError as error:
                last_error = f"HTTP {error.code}"
                error.close()
                if error.code in (401, 403):
                    raise EnvironmentFailure(f"model access refused ({last_error}): check the key") from error
                if error.code not in (429, 500, 502, 503, 529):
                    raise RefreshError(f"model call failed: {last_error}") from error
                continue
            except (urllib.error.URLError, TimeoutError) as error:
                last_error = str(error)[:200]
                continue
            if data.get("stop_reason") == "max_tokens":
                raise RefreshError("model reply was cut off at max_tokens")
            text = "".join(b.get("text", "") for b in data.get("content", []) if b.get("type") == "text")
            usage = data.get("usage", {})
            return ModelReply(text, usage.get("input_tokens", 0), usage.get("output_tokens", 0), model)
        raise RefreshError(f"model call failed after retries: {last_error}")

    return ask


def _string_list(data: dict, key: str) -> list[str]:
    value = data.get(key, [])
    if not isinstance(value, list) or any(not isinstance(item, str) for item in value):
        raise RefreshError(f"model reply field {key} must be a list of strings")
    return value


def _object_list(data: dict, key: str, fields: tuple[str, ...]) -> list[dict]:
    value = data.get(key, [])
    if not isinstance(value, list):
        raise RefreshError(f"model reply field {key} must be a list")
    for item in value:
        if not isinstance(item, dict) or any(not isinstance(item.get(f), str) for f in fields):
            raise RefreshError(f"every {key} entry needs string fields {', '.join(fields)}")
    return value


def parse_model_json(text: str) -> dict:
    cleaned = re.sub(r"^```(?:json)?\s*|\s*```$", "", text.strip())
    try:
        data = json.loads(cleaned)
    except json.JSONDecodeError as error:
        raise RefreshError(f"model reply is not JSON: {error}") from error
    if not isinstance(data, dict):
        raise RefreshError("model reply is not an object")
    edits = _object_list(data, "edits", ("section", "old", "new", "reason"))
    if len(edits) > MAX_EDITS or any(len(e["old"]) > MAX_EDIT_CHARS or len(e["new"]) > MAX_EDIT_CHARS for e in edits):
        raise RefreshError("model edits are too many or too large")
    if not isinstance(data.get("no_semantic_change", False), bool):
        raise RefreshError("model reply field no_semantic_change must be boolean")
    return {
        "no_semantic_change": data.get("no_semantic_change", False),
        "summary": one_line(data.get("summary", ""), MAX_SUMMARY_CHARS),
        "edits": edits,
        "new_terms": _object_list(data, "new_terms", ("ru", "en", "where")),
        "out_of_scope": _string_list(data, "out_of_scope"),
        "conflicts": _string_list(data, "conflicts"),
        "header_followups": _string_list(data, "header_followups"),
    }


def source_diff(old: str, new: str) -> str:
    return "".join(
        line + "\n" for line in difflib.unified_diff(
            old.splitlines(), new.splitlines(), "source@pinned", "source@current", lineterm="", n=2
        )
    )


def fresh_tag_suffix(card: Card, base: str, diff: str) -> str:
    """A random tag suffix that occurs nowhere in the data (a collision is drawn again, not failed)."""
    data = card.text + base + diff
    for _attempt in range(5):
        suffix = secrets.token_hex(6)
        if suffix not in data:
            return suffix
    raise RefreshError("no tag suffix free of the data after 5 draws")


def build_user_message(card: Card, base: str, diff: str, rows: list, nonce: str) -> str:
    """Data blocks under tag names with a per-call suffix, so data cannot close a block."""
    terms = "\n".join(f"{r.term_ru} | {r.term_en} | not: {', '.join(r.forbidden)}" for r in rows)
    blocks = {
        "source_old": base,
        "source_diff": diff,
        "card_header": json.dumps(card.header, indent=2, ensure_ascii=False),
        "approved_terms": terms,
        "card": card.body,
    }
    if any(nonce in content for content in blocks.values()):
        raise RefreshError("tag suffix collides with the data; retry")
    message = f"The tag suffix for this request is {nonce}.\n\n" + "\n\n".join(
        f"<{name}_{nonce}>\n{content}\n</{name}_{nonce}>" for name, content in blocks.items()
    )
    if len(message) > MAX_PROMPT_CHARS:
        raise RefreshError(f"prompt too large: {len(message)} characters")
    return message


# --- applying edits (no model) -----------------------------------------------------------


def _sections(body: str) -> list[tuple[int, str, int, int]]:
    """(level, heading line, start, end) of every heading outside code fences."""
    found, offset, fence = [], 0, ""
    for line in body.splitlines(keepends=True):
        marker = FENCE_RE.match(line)
        if marker:
            fence = "" if fence == marker.group(1) else (fence or marker.group(1))
        match = None if fence else HEADING_RE.match(line)
        if match:
            found.append([len(match.group(1)), line.rstrip("\r\n").rstrip(), offset])
        offset += len(line)
    return [
        (level, heading, start, next((s for lv, _, s in found[i + 1:] if lv <= level), len(body)))
        for i, (level, heading, start) in enumerate(found)
    ]


def _check_edit(label: str, edit: dict) -> None:
    old, new = edit["old"], edit["new"]
    if not old or not new.strip() or old == new:
        raise RefreshError(f"{label}: empty, deleting or unchanged text")
    if len(old) >= 40 and len(new.strip()) < MIN_KEPT_SHARE * len(old):
        raise RefreshError(f"{label}: replaces a passage with much shorter text (a deletion in disguise)")
    if CYRILLIC_RE.search(new):
        raise RefreshError(f"{label}: Cyrillic in the new text")
    if any(HEADING_RE.match(line) for line in old.splitlines() + new.splitlines()):
        raise RefreshError(f"{label}: an edit may not touch or add a heading line")


def apply_edits(body: str, edits: list[dict]) -> str:
    """Apply every edit on one base text; all or nothing; never a retranslation."""
    sections = _sections(body)
    spans: list[tuple[int, int, str]] = []
    for number, edit in enumerate(edits, 1):
        label = f"edit {number}"
        _check_edit(label, edit)
        heading = edit["section"].rstrip()
        matches = [s for s in sections if s[1] == heading]
        if len(matches) != 1:
            raise RefreshError(f"{label}: heading {heading!r} found {len(matches)} times")
        _, _, start, end = matches[0]
        section_text = body[start:end]
        if section_text.count(edit["old"]) != 1:
            raise RefreshError(f"{label}: old text occurs {section_text.count(edit['old'])} times in {heading!r}")
        position = start + section_text.index(edit["old"])
        spans.append((position, position + len(edit["old"]), edit["new"]))
    if sum(max(end - start, len(new)) for start, end, new in spans) > MAX_CHANGED_SHARE * len(body):
        raise RefreshError(f"edits replace more than {int(MAX_CHANGED_SHARE * 100)}% of the card body")
    spans.sort()
    for (_, end, _), (start, _, _) in zip(spans, spans[1:]):
        if start < end:
            raise RefreshError("edits overlap")
    result = body
    for start, end, new in reversed(spans):
        result = result[:start] + new + result[end:]
    return result


def clean_summary(summary: str) -> str:
    line = one_line(summary, MAX_SUMMARY_CHARS)
    return line if line and not CYRILLIC_RE.search(line) else "source change reviewed"


def update_header(header: dict, *, commit: str, name_ru: str, summary: str, today: str) -> dict:
    """Header fields the program owns; the model never touches the header. Empty name_ru keeps title.ru."""
    result = copy.deepcopy(header)
    origin, edition = result.get("origin"), result.get("edition")
    if not isinstance(origin, dict) or not isinstance(edition, dict):
        raise RefreshError("origin or edition has an unexpected shape")
    origin["commit"] = commit
    if "url" in origin:  # cards may carry no public link to the original
        if not isinstance(origin["url"], str):
            raise RefreshError("origin.url is not a string")
        url_match = URL_SHA_RE.match(origin["url"])
        if not url_match:
            raise RefreshError("origin.url has no /blob/<sha>/ part to update")
        origin["url"] = f"{url_match.group(1)}{commit}{url_match.group(2)}"
    version = VERSION_RE.match(str(result.get("card_version", "")))
    if not version:
        raise RefreshError(f"card_version {result.get('card_version')!r} is not x.y.z")
    major, minor, patch = (int(part) for part in version.groups())
    result["card_version"] = f"{major}.{minor}.{patch + 1}"
    if name_ru:
        if not isinstance(result.get("title"), dict):
            raise RefreshError("title is not an object; cannot record the changed Russian name")
        result["title"]["ru"] = name_ru
    notes = edition.get("notes")
    if not isinstance(notes, list):
        raise RefreshError("edition.notes is not a list")
    notes.append(
        f"Edition {result['card_version']} ({today}): realigned with source commit {commit[:7]}: "
        f"{clean_summary(summary)} (automatic draft, reviewed before submission)."
    )
    return result


def header_field_names(header: dict) -> set[str]:
    """Top-level header keys and one level of nested keys (`origin.commit`)."""
    names = set()
    for key, value in header.items():
        names.add(key)
        if isinstance(value, dict):
            names.update(f"{key}.{sub}" for sub in value)
    return names


def split_header_followups(followups: list[str], header: dict) -> tuple[list[str], list[str]]:
    """(kept, dropped). Dropped only when the followup names at least one field the program sets
    itself (PROGRAM_HEADER_FIELDS), names no other field and does not speak of a moved source.
    A field is a header key matched case-insensitively or any token that looks like a field name
    (has `_` or `.`), even one the header lacks: a model proposing a new field keeps the followup."""
    known = {name.lower() for name in header_field_names(header)}
    kept, dropped = [], []
    for text in followups:
        named = {token.lower() for token in FIELD_NAME_RE.findall(text)
                 if token.lower() in known or "_" in token
                 or ("." in token and not ABBREVIATION_RE.match(token))}
        program_only = named and named <= PROGRAM_HEADER_FIELDS and not SOURCE_MOVE_RE.search(text)
        (dropped if program_only else kept).append(text)
    return kept, dropped


def changed_name_ru(base: str, head: str) -> str:
    """The Russian name of the source only if the change renamed it."""
    old, new = original_front_value(base, "name_ru"), original_front_value(head, "name_ru")
    return new if new and new != old else ""


def check_draft(current: str, draft: str, rows: list, checker) -> tuple[list[str], list[str]]:
    """(format problems, term problems in changed lines) of a draft; both empty means reviewable."""
    format_problems: list[str] = []
    try:
        card = parse_card(draft, "draft")
    except RefreshError as error:
        return [str(error)], []
    if not VERSION_RE.match(str(card.header.get("card_version", ""))):
        format_problems.append("card_version is not x.y.z")
    if CYRILLIC_RE.search(card.body):
        format_problems.append("Cyrillic in the card body")
    old_lines = set(current.splitlines())
    changed = {n for n, line in enumerate(draft.splitlines(), 1) if line not in old_lines}
    term_problems = [
        f"line {f.line}: {f.found!r} ({f.kind}) for {f.term_ru!r}, approved: {f.use_instead or '-'}"
        for f in checker.check_card(draft, rows) if f.line in changed
    ]
    return format_problems, term_problems


# --- outcome of one card -----------------------------------------------------------------


def folder_name(method_id: str) -> str:
    """A method id such as `iwe:DP.METHOD.263` as a folder name that is safe on every system."""
    name = re.sub(r"[^A-Za-z0-9._-]", "-", method_id).strip(".")
    return name or "unnamed-card"


@dataclass
class Outcome:
    method_id: str
    card_path: str
    status: str
    key: str
    detail: str = ""
    comparison: Comparison | None = None
    draft: str = ""
    changes: str = ""
    summary: str = ""
    edits: list[dict] = field(default_factory=list)
    new_terms: list[dict] = field(default_factory=list)
    phrases: list[str] = field(default_factory=list)
    out_of_scope: list[str] = field(default_factory=list)
    conflicts: list[str] = field(default_factory=list)
    header_followups: list[str] = field(default_factory=list)
    dropped_followups: list[str] = field(default_factory=list)
    problems: list[str] = field(default_factory=list)
    model: str = ""
    prompt_sha: str = ""
    input_tokens: int = 0
    output_tokens: int = 0

    @property
    def folder(self) -> str:
        return f"{DRAFTS_DIR}/{folder_name(self.method_id)}/{self.key[:12]}"


def make_key(card: Card, comparison: Comparison, terms_sig: str, not_terms_sig: str, status: str) -> str:
    """Inputs that decide the outcome; a change of any of them makes a new report."""
    return sha256(card.method_id, sha256(card.text), comparison.head_blob, terms_sig, not_terms_sig, status, comparison.detail)


@dataclass
class CardInputs:
    card: Card
    comparison: Comparison
    approved: list      # every approved row: shown to the model, known to the phrase check
    all_rows: list      # every row (forbidden alternatives, unapproved names)
    not_terms: set[str]  # the whole not-terms list
    key: str


def process_changed(inputs: CardInputs, checker, ask: Ask, today: str) -> Outcome:
    card, comparison = inputs.card, inputs.comparison
    prompt = PROMPT_FILE.read_text(encoding="utf-8")
    outcome = Outcome(card.method_id, card.path, MODEL_FAILED, inputs.key, comparison=comparison, prompt_sha=sha256(prompt)[:12])
    outcome.phrases = new_russian_phrases(comparison.base, comparison.head, inputs.approved, inputs.not_terms)
    try:
        diff = source_diff(comparison.base, comparison.head)
        message = build_user_message(card, comparison.base, diff, inputs.approved, fresh_tag_suffix(card, comparison.base, diff))
    except RefreshError as error:  # depends on the inputs only: a decided outcome, not a retry
        outcome.status, outcome.detail = EDIT_FAILED, str(error)
        return outcome
    try:
        reply = ask(prompt, message)
        outcome.model, outcome.input_tokens, outcome.output_tokens = reply.model, reply.input_tokens, reply.output_tokens
        result = parse_model_json(reply.text)
    except EnvironmentFailure:
        raise
    except RefreshError as error:
        outcome.detail = str(error)
        return outcome
    result["new_terms"] = [t for t in result["new_terms"] if not any(same_term(t["ru"], n) for n in inputs.not_terms)]
    outcome.summary, outcome.edits, outcome.new_terms = result["summary"], result["edits"], result["new_terms"]
    outcome.out_of_scope, outcome.conflicts = result["out_of_scope"], result["conflicts"]
    kept, dropped = split_header_followups(result["header_followups"], card.header)
    result["header_followups"] = kept
    outcome.header_followups, outcome.dropped_followups = kept, dropped
    if outcome.new_terms or outcome.phrases:
        outcome.status = AWAITS_TERM
        return outcome
    return finish_draft(outcome, inputs, result, checker, today)


def finish_draft(outcome: Outcome, inputs: CardInputs, result: dict, checker, today: str) -> Outcome:
    card, comparison = inputs.card, inputs.comparison
    needs_editor = bool(result["conflicts"] or result["header_followups"])
    if not result["edits"] and not result["no_semantic_change"]:
        outcome.status = NEEDS_EDITOR if needs_editor else EDIT_FAILED
        outcome.detail = "the model proposed no edits and did not declare the change as non-semantic"
        return outcome
    outcome.status = EDIT_FAILED
    try:
        body = apply_edits(card.body, result["edits"])
        header = update_header(
            card.header, commit=comparison.head_commit,
            name_ru=changed_name_ru(comparison.base, comparison.head), summary=result["summary"], today=today,
        )
    except RefreshError as error:
        outcome.detail = str(error)
        return outcome
    draft = render_card(header, body)
    format_problems, term_problems = check_draft(card.text, draft, inputs.all_rows, checker)
    outcome.problems = format_problems + term_problems
    if format_problems:
        outcome.detail = "draft failed the contract checks"
        return outcome
    if term_problems:
        outcome.status = AWAITS_TERM
        return outcome
    outcome.changes = "".join(
        line + "\n" for line in difflib.unified_diff(
            card.text.splitlines(), draft.splitlines(), "card@current", "card@draft", lineterm="", n=3
        )
    )
    if needs_editor:
        outcome.status = NEEDS_EDITOR
        return outcome
    outcome.draft = draft
    outcome.status = POINTER_ONLY if not result["edits"] else DRAFT_READY
    return outcome


def anomaly_outcome(card: Card, comparison: Comparison, key: str) -> Outcome:
    return Outcome(card.method_id, card.path, comparison.status, key, comparison.detail, comparison)


# --- report ------------------------------------------------------------------------------

STATUS_TEXT = {
    DRAFT_READY: "черновик готов, нужен просмотр",
    POINTER_ONLY: "в оригинале нет изменений по существу: обновляется только указатель на версию, нужен взгляд проверяющего",
    NEEDS_EDITOR: "черновик не выдан: модель назвала противоречие или поля шапки, которые нужно править редактору",
    AWAITS_TERM: "черновик не выдан: есть термин без утверждённого английского имени",
    EDIT_FAILED: "черновик не получился: правка не применена или не прошла проверки",
    MODEL_FAILED: "модель не ответила или ответила не по формату",
    ORIGINAL_MISSING: "русский оригинал пропал из пака (переименован или удалён)",
    BASE_UNREACHABLE: "закреплённая версия оригинала недоступна на сервере",
    SOURCE_MISMATCH: "по пути лежит не тот документ или не файл",
    CARD_UNREADABLE: "карточка не разобрана",
    SOURCE_UNAVAILABLE: "пака нет на сервере",
}

NEXT_STEP = {
    DRAFT_READY: "Просмотреть changes.diff и METHOD.md; при согласии РП-608 подаёт карточку запросом в Библиотеку.",
    POINTER_ONLY: "Убедиться, что в оригинале правда нет изменений по существу; при согласии РП-608 подаёт обновлённый указатель.",
    NEEDS_EDITOR: "Редактору РП-608: разобрать противоречия и поля шапки ниже; предложенные правки тела — в changes.diff.",
    AWAITS_TERM: "Утвердить английское имя в таблице пака (обработка возобновится сама) или, если выражение не термин, добавить его строкой в not-terms.txt (тоже возобновит).",
    EDIT_FAILED: "Правку сделать вручную по изменению оригинала; причина выше. Повторно с теми же входами программа об этом не сообщит.",
}


def render_report(outcome: Outcome, library_commit: str, today: str) -> str:
    c = outcome.comparison
    lines = [
        "---",
        f"key: {outcome.key}",
        f"method_id: {one_line(outcome.method_id)}",
        f"status: {outcome.status}",
        f"date: {today}",
        f"card: {one_line(outcome.card_path)}",
        f"library_commit: {library_commit}",
        f"original: {c.repository}:{c.path}" if c else "original: -",
        f"original_commit: {c.head_commit or '-'}" if c else "original_commit: -",
        f"model: {outcome.model or '-'}",
        f"prompt_sha: {outcome.prompt_sha or '-'}",
        f"tokens: {outcome.input_tokens}+{outcome.output_tokens}",
        "---",
        "",
        f"# {one_line(outcome.method_id)}: {STATUS_TEXT.get(outcome.status, outcome.status)}",
        "",
    ]
    if outcome.detail:
        lines += [f"Причина: {one_line(outcome.detail, 600)}", ""]
    if outcome.summary:
        lines += [f"Что изменилось (слова модели): {one_line(outcome.summary)}", ""]
    sections = [
        ("Правки карточки", [f"- [{one_line(e['section'], 80)}] {one_line(e['reason'])}" for e in outcome.edits]),
        ("Термины без утверждённого имени (предложение модели)", [f"- {one_line(t['ru'], 80)} → {one_line(t['en'], 80)} ({one_line(t['where'], 120)})" for t in outcome.new_terms]),
        ("Новые русские выражения в оригинале, которых нет в таблицах терминов", [f"- {one_line(p, 80)}" for p in outcome.phrases]),
        ("Поля шапки, которые нужно поправить редактору", [f"- {one_line(x)}" for x in outcome.header_followups]),
        ("Отброшено: просьбы модели о полях, которые программа обновляет сама", [f"- {one_line(x)}" for x in outcome.dropped_followups]),
        ("Противоречия", [f"- {one_line(x)}" for x in outcome.conflicts]),
        ("Вне карточки", [f"- {one_line(x)}" for x in outcome.out_of_scope]),
        ("Замечания проверок", [f"- {one_line(x)}" for x in outcome.problems]),
    ]
    for title, items in sections:
        if items:
            lines += [f"## {title}", *items, ""]
    lines += ["## Что делать", NEXT_STEP.get(outcome.status, "Разобрать причину.")]
    return "\n".join(lines) + "\n"


# --- state, orchestration -----------------------------------------------------------------


def reported_folders(strategy: Path, ref: str) -> set[tuple[str, str]]:
    sha = verify_ref(strategy, ref)
    names = git(strategy, "ls-tree", "-r", "--name-only", sha, "--", DRAFTS_DIR).splitlines()
    found = set()
    for name in names:
        parts = name.split("/")
        if name.endswith("/report.md") and len(parts) >= 5:
            found.add((parts[-3], parts[-2]))
    return found


def read_not_terms(strategy: Path, ref: str) -> set[str]:
    text = git_show(strategy, verify_ref(strategy, ref), NOT_TERMS_FILE) or ""
    return {line.strip() for line in text.splitlines() if line.strip() and not line.startswith("#")}


@dataclass
class Config:
    library: Path
    library_ref: str
    packs_root: Path
    pack_ref: str
    strategy: Path
    strategy_ref: str
    terms_checker: Path
    fetch: bool = True
    only: str = ""
    again: bool = False
    library_url: str = "https://github.com/aisystant/method-library.git"


@dataclass
class RunResult:
    outcomes: list[Outcome]   # new results to publish
    failed: list[Outcome]     # model failures: never published, the run exits non-zero
    library_commit: str


def fetch_all(config: Config, pack_dirs: dict[str, Path]) -> None:
    for repo in [config.library, config.strategy, *pack_dirs.values()]:
        result = subprocess.run(["git", "-C", str(repo), "fetch", "-q", "origin"], capture_output=True, text=True)
        if result.returncode != 0:
            raise EnvironmentFailure(f"fetch failed in {repo}: {result.stderr.strip()[:200]}")


def ensure_library(config: Config) -> None:
    if (config.library / ".git").exists():
        return
    config.library.parent.mkdir(parents=True, exist_ok=True)
    result = subprocess.run(["git", "clone", "-q", config.library_url, str(config.library)], capture_output=True, text=True)
    if result.returncode != 0:
        raise EnvironmentFailure(f"cannot clone the library: {result.stderr.strip()[:200]}")


def read_cards(config: Config) -> list[tuple[Card, str]]:
    """Every card of the library with its parse error ('' when it parsed)."""
    cards = []
    for path in list_card_paths(config.library, verify_ref(config.library, config.library_ref)):
        text = ""
        try:
            text = git_show(config.library, config.library_ref, path) or ""
            cards.append((parse_card(text, path), ""))
        except RefreshError as error:
            cards.append((Card(path, text, {}, ""), str(error)))  # the text keeps the report key per breakage
    return cards


def referenced_packs(config: Config, cards: list[tuple[Card, str]]) -> dict[str, Path]:
    packs: dict[str, Path] = {}
    for card, error in cards:
        origin = card.header.get("origin") if not error else None
        repository = origin.get("repository") if isinstance(origin, dict) else None
        if not isinstance(repository, str):
            continue  # reported per card by compare_card as card_unreadable
        try:
            packs[pack_name(repository)] = pack_dir(config.packs_root, repository)
        except RefreshError:
            continue  # reported per card by compare_card as source_unavailable
    return packs


def compare_all(config: Config, cards: list[tuple[Card, str]]) -> list[tuple[Card, Comparison]]:
    """Statuses of the selected cards, no model, no writes (also the first half of a refresh)."""
    results = []
    for card, error in cards:
        if config.only and card.method_id != config.only:
            continue
        comparison = Comparison(CARD_UNREADABLE, error) if error else compare_card(card, config.packs_root, config.pack_ref)
        results.append((card, comparison))
    return results


def prepare(config: Config) -> tuple[list[tuple[Card, str]], dict[str, Path], str]:
    if config.fetch:
        ensure_library(config)
    cards = read_cards(config)
    packs = referenced_packs(config, cards)
    if config.fetch:
        fetch_all(config, packs)
        cards = read_cards(config)
        new_packs = {name: path for name, path in referenced_packs(config, cards).items() if name not in packs}
        fetch_all(config, new_packs)  # a card that arrived with this fetch may point to another pack
        packs.update(new_packs)
    return cards, packs, verify_ref(config.library, config.library_ref)


def run_refresh(config: Config, ask: Ask, today: str) -> RunResult:
    cards, packs, library_commit = prepare(config)
    comparisons = compare_all(config, cards)
    checker = load_terms_checker(config.terms_checker)
    all_rows = collect_term_rows(checker, packs, config.pack_ref)
    approved = [r for r in all_rows if is_approved(r)]
    done = set() if config.again else reported_folders(config.strategy, config.strategy_ref)
    not_terms = read_not_terms(config.strategy, config.strategy_ref)
    result = RunResult([], [], library_commit)
    for card, comparison in comparisons:
        if comparison.status == CURRENT:
            continue
        words = source_words(comparison.head or "")
        rows = relevant_rows(approved, comparison.head or "")
        card_not_terms = sorted(n for n in not_terms if occurs_in(n, words))
        key = make_key(card, comparison, rows_signature(rows), sha256(*card_not_terms), comparison.status)
        if (folder_name(card.method_id), key[:12]) in done:
            continue
        if comparison.status != CHANGED:
            result.outcomes.append(anomaly_outcome(card, comparison, key))
            continue
        try:
            outcome = process_changed(CardInputs(card, comparison, approved, all_rows, not_terms, key), checker, ask, today)
        except (AttributeError, KeyError, TypeError, ValueError) as error:
            # One oddly shaped card must not stop the run (and waste the other cards' model calls).
            outcome = Outcome(card.method_id, card.path, EDIT_FAILED, key, f"unexpected card shape: {error!r}"[:300], comparison)
        (result.failed if outcome.status == MODEL_FAILED else result.outcomes).append(outcome)
    return result


# --- output and publication ---------------------------------------------------------------


def write_outcome(root: Path, outcome: Outcome, library_commit: str, today: str) -> list[str]:
    folder = root / outcome.folder
    folder.mkdir(parents=True, exist_ok=True)
    files = {"report.md": render_report(outcome, library_commit, today)}
    if outcome.status in HAS_DRAFT:
        files["METHOD.md"] = outcome.draft
    if outcome.changes:
        files["changes.diff"] = outcome.changes
    for name, content in files.items():
        (folder / name).write_text(content, encoding="utf-8")
    return [f"{outcome.folder}/{name}" for name in files]


def delivery_id(outcome: Outcome, again: bool, today: str) -> str:
    """One inbox entry per result; every manual --again run is a new delivery of the same result."""
    return f"d-{outcome.key[:16]}" + (f"-again-{today}-{secrets.token_hex(3)}" if again else "")


def inbox_summary(outcome: Outcome) -> str:
    return f"{one_line(outcome.method_id, 80)}: {STATUS_TEXT.get(outcome.status, outcome.status)}. Подробности — report.md в папке черновика."


@dataclass
class Scripts:
    inbox: Path      # wp-inbox.sh
    publish: Path    # ds-publish.sh
    guard: Path      # session-guard.sh; its folder's ../.iwe-runtime/sessions holds the marks

    @property
    def sessions_dir(self) -> Path:
        return self.guard.resolve().parent.parent / ".iwe-runtime" / "sessions"


@dataclass
class PublishResult:
    message: str
    problems: list[str] = field(default_factory=list)  # published, but something must be looked at


GUARD_AGENT = "claude-code"  # same as the headless extractor's housekeeping sessions
HOUSEKEEPING_REASON = "method-card-refresh"  # fixed: one run at a time holds the run lock


def guard_env() -> dict[str, str]:
    """The job's own identity: a conversation id inherited from a manual run would bind the mark to it."""
    env = dict(os.environ)
    env.pop("CLAUDE_CODE_SESSION_ID", None)
    return env


def housekeeping_mark(scripts: Scripts) -> Path:
    return scripts.sessions_dir / f"{GUARD_AGENT}-housekeeping-{HOUSEKEEPING_REASON}.open"


def clear_leftover_session(scripts: Scripts) -> str:
    """Close a mark left by a run that died between open and close; only a dead owner is closed."""
    if not housekeeping_mark(scripts).exists():
        return ""
    closed = subprocess.run(
        ["bash", str(scripts.guard), "close", "--housekeeping", HOUSEKEEPING_REASON, "--agent", GUARD_AGENT,
         "--prove-owner-dead"], capture_output=True, text=True, env=guard_env(), stdin=subprocess.DEVNULL,
    )
    if closed.returncode != 0:
        raise EnvironmentFailure(
            f"a leftover housekeeping session {HOUSEKEEPING_REASON} could not be closed: "
            f"{(closed.stderr or closed.stdout).strip()[-400:]}"
        )
    return f"closed a leftover housekeeping session {HOUSEKEEPING_REASON}"


def publish_outcomes(
    config: Config, outcomes: list[Outcome], library_commit: str, today: str,
    scripts: Scripts, out_dir: Path | None,
) -> PublishResult:
    """One commit with the files and the inbox entries; dry run writes to out_dir only."""
    if out_dir is not None:
        for outcome in outcomes:
            write_outcome(out_dir, outcome, library_commit, today)
        return PublishResult(f"dry run: {len(outcomes)} result(s) written to {out_dir}")
    temp = Path(tempfile.mkdtemp(prefix="card-refresh-"))
    work = temp / "tree"
    problems: list[str] = []
    try:
        git(config.strategy, "worktree", "add", "-q", "--detach", str(work), verify_ref(config.strategy, config.strategy_ref))
        paths = [p for o in outcomes for p in write_outcome(work, o, library_commit, today)]
        for outcome in outcomes:
            run_checked(
                ["bash", str(scripts.inbox), "add", "--repo", str(work), "--to", "WP-608",
                 "--from", "method-card-refresh (РП-620 Ф7)", "--pointer", f"DS-my-strategy: {outcome.folder}/report.md",
                 "--summary", inbox_summary(outcome), "--delivery-id", delivery_id(outcome, config.again, today)],
                "inbox entry for WP-608 (is the WP-608 card still open?)",
            )
        staged = [*paths, "inbox/WP-608/INBOX.md"]
        git(work, "add", "--", *staged)
        if subprocess.run(["git", "-C", str(work), "diff", "--cached", "--quiet"]).returncode == 0:
            return PublishResult("nothing new to publish (the same results are already published)")
        sha = commit_in_housekeeping_session(work, staged, len(outcomes), scripts, problems)
        # Declared session-less automation: no v2 receipt to bind (isolate-push.sh, WP-539 F21 B5).
        env = {k: v for k, v in os.environ.items() if k != "IWE_AGENT"} | {"IWE_PUBLICATION_SESSIONLESS": "1"}
        run_checked(
            ["bash", str(scripts.publish), str(config.strategy), "normal", "--from-commit", sha,
             "--exact-commit", sha, "--reason", "method-card-refresh results"],
            "publication through ds-publish.sh", env=env,
        )
        return PublishResult(f"published {len(outcomes)} result(s) as {sha[:12]}", problems)
    finally:
        if work.exists():
            git(config.strategy, "worktree", "remove", "--force", str(work), check=False)
        shutil.rmtree(temp, ignore_errors=True)


def commit_in_housekeeping_session(work: Path, staged: list[str], count: int, scripts: Scripts, problems: list[str]) -> str:
    """The strategy repo accepts a commit only from an open session that claimed every file.

    A scheduled job has no conversation, so it opens a housekeeping session of its own
    (the extractor's pattern) owned by this process, claims its files, commits and always
    tries to close it; a mark left behind is reported and cleared by the next run.
    """
    guard_cmd = ["bash", str(scripts.guard)]
    if housekeeping_mark(scripts).exists():  # not ours: never close a mark this run did not open
        raise RefreshError(f"a housekeeping session {HOUSEKEEPING_REASON} is already open; not committing")
    try:
        run_checked([*guard_cmd, "open", "--housekeeping", HOUSEKEEPING_REASON, "--agent", GUARD_AGENT,
                     "--canonical-owner", HOUSEKEEPING_REASON, "--owner-pid", str(os.getpid())],
                    "housekeeping session open", cwd=work, env=guard_env())
        for path in staged:
            run_checked([*guard_cmd, "note-file", str(work / path), "--agent", GUARD_AGENT, "--slug", HOUSEKEEPING_REASON],
                        f"claim of {path} in the housekeeping session", cwd=work, env=guard_env())
        git(work, "commit", "-q", "-m", f"inbox(WP-608): card refresh results ({count}) [no-registry-touch]")
        return git(work, "rev-parse", "HEAD").strip()
    finally:
        closed = subprocess.run([*guard_cmd, "close", "--housekeeping", HOUSEKEEPING_REASON, "--agent", GUARD_AGENT],
                                capture_output=True, text=True, cwd=work, env=guard_env(), stdin=subprocess.DEVNULL)
        if housekeeping_mark(scripts).exists():
            problems.append(
                f"housekeeping session {HOUSEKEEPING_REASON} is still open: "
                f"{(closed.stderr or closed.stdout).strip()[-400:]}"
            )
