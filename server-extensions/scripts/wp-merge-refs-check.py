#!/usr/bin/env python3
"""Check pull requests, issues and branches named in a WP card against GitHub (WP-561 Ф60, Ф74).

Why: on 10.11.2026 an actualization of WP-616 repeated the card's own stale
claim "branch wp616-translator-role, merge request after close" although the
branch had already been merged as PACK-digital-platform #64; the merge was
recorded only in the pack repo. This helper puts the real merge state into
the sync bundle.

What it does:
  * finds references in the card text: "<repo> [PR] #N", GitHub pull URLs and
    "ветка `name`" (attributed to the nearest repo name on the same line);
    repo names are local checkouts with the ecosystem prefixes below, alias
    FMT -> FMT-exocortex-template;
  * asks GitHub once per repo for the recent pull requests, within one total
    time budget for the whole run;
  * flags a mismatch when the text next to a reference disagrees with the
    real state: merged but described as pending, open but called merged,
    closed without merge but not called closed, a branch merged by a pull
    request while the card still describes it as pending.
  Only merges and closures within --days are compared: older status words are
  history, not a claim about the present. Exception (WP-484 И-79): a pending
  claim ("ждём", "открыт", "будет слит") in the live place of the card -- the
  "Осталось" section and the sections of phases that are still open in the
  front matter `phases:` map -- is compared at any age. Case: WP-503 said
  "ждать FMT #1668" two weeks after #1668 was closed without merge.

  A number missing from the recent list (the list is capped at 300) is looked
  up on its own through `gh api`; a 404 means there is no such number, any
  other failure means "not checked", never "no mismatch".

  --gate: a separate, fast mode for holding the publication of the card or the
  archiving of the WP until the card is fixed. It runs inside the publication
  lock, so it asks GitHub only about the numbers the live place makes a claim
  about (one query per number, budget GATE_BUDGET_S, no 300-item lists) and
  judges each live line on its own. Exit 1 when such a claim disagrees. IWE_MERGE_REFS_GATE=report (set by the close runner) prints the same
  findings and exits 0: closing a session is not held. GitHub trouble never
  blocks. --today / WP_MERGE_REFS_TODAY fix "today" (UTC) for tests.

  A "<repo> #N" reference that is no pull request is looked up among the issues
  (WP-561 Ф74: on 17.11 the card said "start with #1567/#1568" while both issues
  were already closed; pull requests alone never showed it). A closed issue is
  a mismatch unless the text next to it says it is closed or done.

Output: markdown lines on stdout; one "DRIFT: ..." line per mismatch appended
to --drift-file. Exit 0 whenever the card was read (GitHub trouble is
reported in the output, it is not drift), 1 only with --gate (see above);
exit 2 on unreadable input.

The GitHub CLI binary can be replaced via WP_MERGE_REFS_GH (used by tests).
"""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor, wait
from dataclasses import dataclass, field
from datetime import date, datetime, timedelta, timezone
from pathlib import Path

REPO_ALIASES = {"FMT": "FMT-exocortex-template"}
REPO_NAME_RE = re.compile(r"^(?:(?:DS|PACK|FMT|iwe|MC)-[\w.-]+|FPF|SPF)$")
PR_WINDOW = 300
TOTAL_BUDGET_S = 30.0  # whole run; the bundle runs at every session open
GATE_BUDGET_S = 8.0  # --gate runs under the publication lock (ds-publish MAX_HOLD 30 s for normal)
GATE_WORKERS = 8  # parallel GitHub queries in --gate; a big card makes 20-40 live claims
MAX_REPOS = 12
CONTEXT_AFTER = 70
CONTEXT_BEFORE = 40
DEFAULT_DAYS = 14
DEFAULT_BRANCHES = {"main", "master"}

URL_RE = re.compile(r"github\.com/([\w.-]+)/([\w.-]+)/pull/(\d+)")
BRANCH_RE = re.compile(r"(?:ветк[а-яё]*|branch)\s+`([A-Za-z0-9][\w./-]*)`", re.IGNORECASE)
BARE_PR_RE = re.compile(r"#(\d+)\b")
MD_LINK_TAIL_RE = re.compile(r"^\]\([^)]*\)")
NEGATION = r"(?<![Нн]е )(?<!будет )(?<!был )(?<!быть )"
MERGED_RE = re.compile(NEGATION + r"\b(?:слит[аоы]?|влит[аоы]?|merged|смёрж\w*)\b", re.IGNORECASE)
CLOSED_RE = re.compile(r"\b(?:закрыт\w*|отклон\w*|closed)\b", re.IGNORECASE)
ISSUE_DONE_RE = re.compile(r"\b(?:закрыт\w*|исправл\w*|реш[её]н\w*|выполнен\w*|closed|fixed|resolved|done)\b", re.IGNORECASE)
# Words saying "not merged yet"; a bare reference or one next to a commit id is not a claim.
# "Wait" forms do not count after "не " ("не ждём"); "будет" only with a merge verb.
PENDING_RE = re.compile(
    r"(?:(?<![Нн]е )\bжд(?:[её]т|ать|[её]м|ут)\b|(?<![Нн]е )\bожида(?:ет|ем|ют|ю|ется|ни[еяи])\b|\bдождаться\b|\bподождать\b"
    r"|после\s+закрыти\w*|\bоткрыт\b|на\s+ревью|создать|создам|не\s+создан\w*"
    r"|(?<![Нн]е )\bбудет\s+(?:слит|влит|смёрж|заменён|заменен|отозван|снят)\w*"
    r"|не\s+(?:слит|влит|смёрж)\w*|черновиком|\bpending\b|\bdraft\b)",
    re.IGNORECASE,
)
# What holds a publication (WP-484 И-79): only "still waiting" words, narrower than PENDING_RE
# ("создать", "на ревью", "после закрытия" are about other work, Fable review 09.12).
HOLD_WAIT_RE = re.compile(
    r"(?<![Нн]е )\b(?:жд(?:[её]т|ать|[её]м|ут|али)|дождаться|подождать|ожида(?:ет|ем|ют|ю|ется|ние|ния|нии))\b"
    r"|(?<![Нн]е )\bбудет\s+(?:слит|влит|смёрж|заменён|заменен|отозван|снят)\w*"
    r"|\bне\s+(?:слит|влит|смёрж)\w*",
    re.IGNORECASE,
)
OPEN_RIGHT_AFTER_RE = re.compile(r"^[\s,:;—–-]*(?:запрос\w*\s+)?открыт\b", re.IGNORECASE)
DONE_LINE_RE = re.compile(r"^\s*(?:[-*]|\d+\.)\s*\[[xX]\]")
# Live place of a card (WP-484 И-79): "Осталось" and sections of open phases, headings of levels 2-4.
OPEN_PHASE_STATUSES = {"pending", "in_progress", "blocked", "implemented-partial", "active"}
HEADING_RE = re.compile(r"^(#{1,6})\s+(.*)$")
LIVE_HEADING_RE = re.compile(r"^(?:Что\s+)?осталось\b", re.IGNORECASE)
PHASE_HEADING_RE = re.compile(r"^(Ф[\d.]+)(?![\d.])(.*)$")
FM_PHASE_RE = re.compile(r"^\s+(Ф[\d.]+):\s*[\"']?([\w-]+)")
TOKEN_RE = re.compile(r"\b(gh[pousr]_|github_pat_)\w+")


@dataclass
class Mention:
    line_no: int
    line: str
    window: str  # text right around the reference, where a status word would sit
    live: bool = False  # in "Осталось" or in the section of an open phase
    after: str = ""  # text right after the reference ("#5 открыт")


@dataclass
class Ref:
    repo: str  # local directory name
    kind: str  # "pr" | "branch"
    key: str  # PR number as string, or branch name
    mentions: list[Mention] = field(default_factory=list)

    def label(self) -> str:
        return f"{self.repo} #{self.key}" if self.kind == "pr" else f"ветка `{self.key}` ({self.repo})"


def frontmatter_phases(lines: list[str]) -> dict[str, str]:
    """Phase -> status from the first top-level `phases:` map of the front matter; strict line format."""
    if not lines or lines[0].strip() != "---":
        return {}
    phases: dict[str, str] = {}
    inside = False
    for line in lines[1:]:
        if line.strip() == "---":
            break
        if not line.strip():
            continue
        if not line[0].isspace():  # a top-level key ends the map
            if inside:
                break
            inside = line.rstrip() == "phases:"
            continue
        m = FM_PHASE_RE.match(line) if inside else None
        if m:
            phases[m.group(1)] = m.group(2)
    return phases


def heading_liveness(title: str, phases: dict[str, str]) -> bool | None:
    """True/False for "Осталось" and phase headings; None for any other heading (inherits its parent)."""
    if LIVE_HEADING_RE.match(title):
        return True
    m = PHASE_HEADING_RE.match(title)
    if not m:
        return None
    status = phases.get(m.group(1))
    if status is None:  # phase missing from the front matter: the word after the last "·" of the heading
        tail = m.group(2).rsplit("·", 1)
        words = tail[1].split() if len(tail) == 2 else []
        status = words[0] if words else ""
    return status in OPEN_PHASE_STATUSES


def live_line_numbers(text: str, phases: dict[str, str] | None = None) -> set[int]:
    """Line numbers of the live place; front matter and other sections are not live.

    A section runs to the next heading of the same or a higher level; a phase heading decides
    for itself ("### Ф12" of a closed phase under "## Осталось" is not live), any other heading
    inherits its parent. `phases` replaces the strict reader of the front matter (wp-due-tasks-check.py
    passes the statuses of cards that keep `phases:` as a list).
    """
    lines = text.splitlines()
    if phases is None:
        phases = frontmatter_phases(lines)
    live: set[int] = set()
    in_front_matter = bool(lines) and lines[0].strip() == "---"
    stack: list[tuple[int, bool]] = []  # (heading level, live) of the enclosing sections
    for line_no, line in enumerate(lines, start=1):
        if in_front_matter:
            if line_no > 1 and line.strip() == "---":
                in_front_matter = False
            continue
        m = HEADING_RE.match(line)
        if m:
            level = len(m.group(1))
            while stack and stack[-1][0] >= level:
                stack.pop()
            own = heading_liveness(m.group(2), phases) if level >= 2 else False
            stack.append((level, own if own is not None else bool(stack) and stack[-1][1]))
        if stack and stack[-1][1]:
            live.add(line_no)
    return live


def local_repos(workspace: Path) -> list[str]:
    if not workspace.is_dir():
        return []
    return sorted(p.name for p in workspace.iterdir() if REPO_NAME_RE.match(p.name) and (p / ".git").exists())


def repo_token_re(repos: list[str]) -> re.Pattern[str] | None:
    names = sorted(set(repos) | {a for a, target in REPO_ALIASES.items() if target in repos}, key=len, reverse=True)
    if not names:
        return None
    alternation = "|".join(re.escape(n) for n in names)
    return re.compile(rf"(?<![\w/-])({alternation})(?![\w-])")


def status_window(line: str, start: int, end: int, token_re: re.Pattern[str], own_repo: str | None = None) -> str:
    """Text a status word would occupy: bounded by the neighbouring references on both sides.

    `own_repo` (branches only): that repo name belongs to the reference itself, so it does not end the window.
    """
    after = line[end:]
    tail = MD_LINK_TAIL_RE.match(after)
    if tail:
        after = after[tail.end() :]
    after = re.split(r"[;#]", after[:CONTEXT_AFTER], maxsplit=1)[0]
    next_repo = next((m for m in token_re.finditer(after) if m.group(1) != own_repo), None)
    if next_repo:
        after = after[: next_repo.start()]
    before = line[max(0, start - CONTEXT_BEFORE) : start]
    if re.search(r"#\d+", before):
        before = ""  # words left of here belong to the previous reference
    before = re.split(r"[;)]", before)[-1]
    return before + line[start:end] + after


def nearest_repo(token_re: re.Pattern[str], line: str, pos: int) -> str | None:
    found = [(abs(m.start() - pos), m.group(1)) for m in token_re.finditer(line)]
    return min(found)[1] if found else None


def collect_refs(text: str, repos: list[str]) -> dict[tuple[str, str, str], Ref]:
    token_re = repo_token_re(repos)
    refs: dict[tuple[str, str, str], Ref] = {}
    live = live_line_numbers(text)

    def add(repo: str, kind: str, key: str, line_no: int, line: str, start: int, end: int) -> None:
        own = repo if kind == "branch" else None
        window = status_window(line, start, end, token_re, own)
        mention = Mention(line_no, line, window, line_no in live, line[end:end + CONTEXT_AFTER])
        repo = REPO_ALIASES.get(repo, repo)
        refs.setdefault((repo, kind, key), Ref(repo, kind, key)).mentions.append(mention)

    if token_re is None:
        return refs
    pr_re = re.compile(token_re.pattern + r"(?:\s+(?:PR|запрос[а-яё]*(?:\s+на\s+слияние)?))?\s*#(\d+)")
    for line_no, line in enumerate(text.splitlines(), start=1):
        for m in URL_RE.finditer(line):
            if m.group(2) in repos:
                add(m.group(2), "pr", m.group(3), line_no, line, m.start(), m.end())
        for m in pr_re.finditer(line):
            add(m.group(1), "pr", m.group(2), line_no, line, m.start(), m.end())
        for m in BRANCH_RE.finditer(line):
            repo = nearest_repo(token_re, line, m.start())
            if repo and m.group(1) not in DEFAULT_BRANCHES:
                add(repo, "branch", m.group(1), line_no, line, m.start(), m.end())
    return refs


def bare_merged_numbers(text: str, token_re: re.Pattern[str] | None) -> set[str]:
    """Numbers acknowledged as merged without a repo name ("запрос #46 слит")."""
    numbers = set()
    for line in text.splitlines():
        for m in BARE_PR_RE.finditer(line):
            preceding = " ".join(line[max(0, m.start() - 60) : m.start()].split()[-2:])
            if token_re and token_re.search(preceding):
                continue  # "<repo> [PR] #N" is a repo-bound reference, judged per repo
            window = re.split(r"[;#]", line[m.end() : m.end() + 30], maxsplit=1)[0]
            if MERGED_RE.search(window):
                numbers.add(m.group(1))
    return numbers


def github_slug(workspace: Path, repo: str) -> str | None:
    try:
        url = subprocess.run(
            ["git", "-C", str(workspace / repo), "remote", "get-url", "origin"],
            capture_output=True,
            text=True,
            check=True,
            timeout=10,
        ).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        return None
    m = re.search(r"github\.com[:/]([\w.-]+)/([\w.-]+?)(?:\.git)?$", url)
    return f"{m.group(1)}/{m.group(2)}" if m else None


class GitHubTimeout(Exception):
    pass


def fetch_items(kind: str, slug: str, timeout_s: float) -> list[dict] | str:
    """Recent pull requests ("pr") or issues ("issue") of one repo, or an error text; raises GitHubTimeout on a hang."""
    gh = os.environ.get("WP_MERGE_REFS_GH", "gh")
    fields = "number,state,headRefName,mergedAt,closedAt" if kind == "pr" else "number,state,closedAt"
    cmd = [gh, kind, "list", "-R", slug, "--state", "all", "--limit", str(PR_WINDOW), "--json", fields]
    try:
        done = subprocess.run(cmd, check=False, capture_output=True, text=True, timeout=timeout_s)
    except subprocess.TimeoutExpired as exc:
        raise GitHubTimeout from exc
    except (OSError, subprocess.SubprocessError) as exc:
        return type(exc).__name__
    if done.returncode != 0:
        last = (done.stderr.strip().splitlines() or [f"код {done.returncode}"])[-1][:160]
        return TOKEN_RE.sub(r"\1***", last)
    try:
        items = json.loads(done.stdout)
    except json.JSONDecodeError:
        return "ответ не JSON"
    if not isinstance(items, list) or not all(isinstance(p, dict) for p in items):
        return "неожиданная форма ответа"
    return items


class NotFound:
    """A number GitHub does not know in this repo (HTTP 404)."""


def api_get(path: str, timeout_s: float) -> dict | NotFound | str:
    """One `gh api` object, NotFound on 404, or an error text; raises GitHubTimeout on a hang."""
    gh = os.environ.get("WP_MERGE_REFS_GH", "gh")
    try:
        done = subprocess.run([gh, "api", path], check=False, capture_output=True, text=True, timeout=timeout_s)
    except subprocess.TimeoutExpired as exc:
        raise GitHubTimeout from exc
    except (OSError, subprocess.SubprocessError) as exc:
        return type(exc).__name__
    if done.returncode != 0:
        if re.search(r"\b404\b|Not Found", done.stderr + done.stdout):
            return NotFound()
        last = (done.stderr.strip().splitlines() or [f"код {done.returncode}"])[-1][:160]
        return TOKEN_RE.sub(r"\1***", last)
    try:
        data = json.loads(done.stdout)
    except json.JSONDecodeError:
        return "ответ не JSON"
    return data if isinstance(data, dict) else "неожиданная форма ответа"


def fetch_by_number(slug: str, number: str, deadline: float) -> tuple[str, dict] | NotFound | str:
    """A pull request or issue beyond the recent list, in the shape of `gh pr/issue list --json`."""
    issue = api_get(f"repos/{slug}/issues/{number}", max(deadline - time.monotonic(), 0.5))
    if not isinstance(issue, dict):
        return issue
    if "pull_request" not in issue:
        return "issue", {"number": int(number), "state": str(issue.get("state", "")).upper(), "closedAt": issue.get("closed_at")}
    pull = api_get(f"repos/{slug}/pulls/{number}", max(deadline - time.monotonic(), 0.5))
    if isinstance(pull, NotFound):
        return "запрос #" + number + " виден как обращение, но не найден как запрос на слияние"
    if not isinstance(pull, dict):
        return pull
    merged_at = pull.get("merged_at")
    return "pr", {
        "number": int(number),
        "state": "MERGED" if merged_at else str(pull.get("state", "")).upper(),
        "headRefName": (pull.get("head") or {}).get("ref"),
        "mergedAt": merged_at,
        "closedAt": pull.get("closed_at"),
    }


def says_merged(ref: Ref) -> bool:
    return any(MERGED_RE.search(m.window) for m in ref.mentions)


def says_closed(ref: Ref) -> bool:
    return any(CLOSED_RE.search(m.window) for m in ref.mentions)


def says_pending(ref: Ref) -> bool:
    return any(PENDING_RE.search(m.window) for m in ref.mentions)


def waits(m: Mention) -> bool:
    """The mention itself says "still waiting"; a done checkbox or struck-out text says nothing."""
    if DONE_LINE_RE.match(m.line) or "~~" in m.window:
        return False
    return bool(HOLD_WAIT_RE.search(m.window) or OPEN_RIGHT_AFTER_RE.match(m.after))


def live_pending(ref: Ref) -> bool:
    """A "still waiting" claim in the live place is compared at any age (WP-484 И-79)."""
    return any(m.live and waits(m) for m in ref.mentions)


def live_claims(ref: Ref) -> list[Mention]:
    """Live mentions that claim a status ("ждём" / "слит"); a bare mention there holds nothing."""
    return [
        m for m in ref.mentions if m.live and (waits(m) or (MERGED_RE.search(m.window) and not DONE_LINE_RE.match(m.line)))
    ]


def changed_since(pr: dict, since: datetime) -> bool:
    stamp = pr.get("mergedAt") or pr.get("closedAt")
    if not stamp:
        return True  # still open: always current
    try:
        return datetime.fromisoformat(str(stamp).replace("Z", "+00:00")) >= since
    except ValueError:
        return True  # unknown date: compare rather than hide


def short_time(pr: dict) -> str:
    return str(pr.get("mergedAt") or "")[:16].replace("T", " ")


def judge_issue(ref: Ref, issues: list[dict], since: datetime) -> str | None:
    """Mismatch for a "<repo> #N" reference that is an issue; LookupError when it is none or unchanged."""
    issue = next((i for i in issues if str(i.get("number")) == ref.key), None)
    if issue is None or not (changed_since(issue, since) or live_pending(ref)):
        raise LookupError
    if issue.get("state") == "CLOSED" and not any(ISSUE_DONE_RE.search(m.window) for m in ref.mentions):
        return f"обращение закрыто {str(issue.get('closedAt') or '')[:16].replace('T', ' ')} UTC, а карточка этого не говорит"
    return None


def judge(
    ref: Ref, pulls: list[dict], issues: list[dict], merged_numbers_in_card: set[str], since: datetime
) -> str | None:
    """Mismatch description, None when the card agrees; raises LookupError when there is nothing to compare."""
    if ref.kind == "pr":
        pr = next((p for p in pulls if str(p.get("number")) == ref.key), None)
        if pr is None:
            return judge_issue(ref, issues, since)
        if not (changed_since(pr, since) or live_pending(ref)):
            raise LookupError
        state, when = pr.get("state"), short_time(pr)
        if state == "MERGED" and ref.key not in merged_numbers_in_card and says_pending(ref) and not says_merged(ref):
            return f"слит {when} UTC, а карточка пишет о нём как о неслитом"
        if state == "OPEN" and says_merged(ref):
            return "открыт, а карточка называет его слитым"
        if state == "CLOSED" and not says_closed(ref):
            return "закрыт без слияния, а карточка этого не говорит"
        return None
    merged = [
        p
        for p in pulls
        if p.get("headRefName") == ref.key and p.get("state") == "MERGED" and (changed_since(p, since) or live_pending(ref))
    ]
    if not merged:
        raise LookupError
    numbers = [str(p.get("number")) for p in merged]
    if says_merged(ref) or not says_pending(ref) or any(n in merged_numbers_in_card for n in numbers):
        return None
    return f"слита запросом #{', #'.join(numbers)} ({short_time(merged[0])} UTC), а карточка пишет о ней как о неслитой"


def check_repo(
    refs: list[Ref], pulls: list[dict], issues: list[dict], bare_merged: set[str], since: datetime
) -> tuple[int, list[str]]:
    """Compared count and mismatches (bundle mode)."""
    merged_in_card = bare_merged | {r.key for r in refs if r.kind == "pr" and says_merged(r)}
    compared, mismatches = 0, []
    for ref in refs:
        try:
            problem = judge(ref, pulls, issues, merged_in_card, since)
        except LookupError:
            continue
        compared += 1
        if problem:
            first = next((m for m in ref.mentions if m.live), ref.mentions[0])
            item = f"{ref.label()} — {problem}; строка {first.line_no}: «{first.line.strip()[:200]}»"
            mismatches.append(item)
    return compared, mismatches


def render_gate(refs: dict[tuple[str, str, str], Ref], workspace: Path) -> int:
    """--gate: judge only the live claims, one GitHub query per number, under GATE_BUDGET_S."""
    budget = float(os.environ.get("WP_MERGE_REFS_GATE_BUDGET", "") or GATE_BUDGET_S)
    deadline = time.monotonic() + budget
    claims = [(ref, live) for ref in refs.values() if ref.kind == "pr" and (live := live_claims(ref))]
    mismatches, unavailable = [], []
    slugs = {repo: github_slug(workspace, repo) for repo in {ref.repo for ref, _ in claims}}
    pool = ThreadPoolExecutor(max_workers=GATE_WORKERS)
    futures = {
        ref.key + "@" + ref.repo: pool.submit(fetch_by_number, slugs[ref.repo], ref.key, deadline)
        for ref, _ in claims
        if slugs[ref.repo]
    }
    wait(futures.values(), timeout=max(deadline - time.monotonic(), 0))
    pool.shutdown(wait=False, cancel_futures=True)  # stragglers are killed by their own subprocess timeout
    for ref, live in claims:
        future = futures.get(ref.key + "@" + ref.repo)
        if future is None:
            unavailable.append(f"{ref.label()} — нет адреса origin на GitHub")
            continue
        if not future.done() or future.cancelled():
            unavailable.append(f"{ref.label()} — исчерпан бюджет {budget:.0f} с")
            continue
        try:
            found = future.result()
        except GitHubTimeout:
            unavailable.append(f"{ref.label()} — GitHub не ответил")
            continue
        if isinstance(found, NotFound):
            continue
        if isinstance(found, str):
            unavailable.append(f"{ref.label()} — {found}")
            continue
        kind, item = found
        own = Ref(ref.repo, ref.kind, ref.key, live)  # by place: other lines of the card do not count
        try:
            problem = judge(own, [item] if kind == "pr" else [], [item] if kind == "issue" else [], set(), datetime.min.replace(tzinfo=timezone.utc))
        except LookupError:
            continue
        if problem:
            mismatches.append(f"{ref.label()} — {problem}; строка {live[0].line_no}: «{live[0].line.strip()[:200]}»")
    held = bool(mismatches) and os.environ.get("IWE_MERGE_REFS_GATE", "") != "report"
    print(f"- Утверждений о запросах в «Осталось» и открытых фазах: {len(claims)}; расхождений: {len(mismatches)}")
    for item in mismatches:
        print(f"- ⚠️ {item}")
    for item in unavailable:
        print(f"- Проверка недоступна — {item} (это не расхождение, состояние не известно)")
    if mismatches:
        verdict = "держит публикацию карточки и архив РП" if held else "режим «только сообщить» (закрытие), не держит"
        print(f"- ⛔ {verdict}; исправьте строки выше")
    print()
    return 1 if held else 0


def render(card: Path, workspace: Path, drift_file: Path | None, days: int, now: datetime, gate: bool) -> int:
    text = card.read_text(encoding="utf-8")
    repos = local_repos(workspace)
    refs = collect_refs(text, repos)
    bare_merged = bare_merged_numbers(text, repo_token_re(repos))
    since = now - timedelta(days=days)
    print("## Запросы на слияние и ветки из карточки (РП-561 Ф60)")
    if not refs:
        print("- В карточке нет ссылок на запросы на слияние или ветки известных хранилищ.")
        print()
        return 0
    if gate:
        return render_gate(refs, workspace)

    by_repo: dict[str, list[Ref]] = {}
    for ref in refs.values():
        by_repo.setdefault(ref.repo, []).append(ref)

    deadline = time.monotonic() + TOTAL_BUDGET_S
    compared, mismatches, unavailable = 0, [], []
    order = sorted(by_repo)
    for index, repo in enumerate(order[:MAX_REPOS]):
        remaining = deadline - time.monotonic()
        if remaining <= 1:
            unavailable.append(f"{', '.join(order[index:MAX_REPOS])}: исчерпан бюджет {TOTAL_BUDGET_S:.0f} с")
            break
        slug = github_slug(workspace, repo)
        try:
            pulls = fetch_items("pr", slug, remaining) if slug else "нет адреса origin на GitHub"
            unknown_numbers = isinstance(pulls, list) and any(
                r.kind == "pr" and not any(str(p.get("number")) == r.key for p in pulls) for r in by_repo[repo]
            )
            issues = fetch_items("issue", slug, max(deadline - time.monotonic(), 1)) if unknown_numbers else []
        except GitHubTimeout:
            unavailable.append(f"{', '.join(order[index:MAX_REPOS])}: GitHub не ответил, опрос остановлен")
            break
        if isinstance(pulls, str):
            unavailable.append(f"{repo}: {pulls}")
            continue
        if isinstance(issues, str):
            unavailable.append(f"{repo}: обращения — {issues}")
            issues = []
        try:
            lookup_failures = lookup_missing_numbers(by_repo[repo], slug, pulls, issues, deadline)
        except GitHubTimeout:
            unavailable.append(f"{', '.join(order[index:MAX_REPOS])}: GitHub не ответил, опрос остановлен")
            break
        unavailable += [f"{repo}: {item}" for item in lookup_failures]
        repo_compared, repo_mismatches = check_repo(by_repo[repo], pulls, issues, bare_merged, since)
        compared += repo_compared
        mismatches += repo_mismatches

    print(
        f"- Сверено ссылок: {compared} (слияния и закрытия за {days} дн.; «ждём» в «Осталось» и открытых фазах — "
        f"без срока); расхождений: {len(mismatches)}"
    )
    for item in mismatches:
        print(f"- ⚠️ {item}")
    for item in unavailable:
        print(f"- Проверка недоступна — {item} (это не расхождение, состояние не известно)")
    if order[MAX_REPOS:]:
        print(f"- Не проверялись (лимит {MAX_REPOS} хранилищ): {', '.join(order[MAX_REPOS:])}")
    print()

    if drift_file and mismatches:
        with drift_file.open("a", encoding="utf-8") as out:
            out.writelines(f"DRIFT: merge_ref_mismatch — {item}\n" for item in mismatches)
    return 0


def lookup_missing_numbers(refs: list[Ref], slug: str, pulls: list[dict], issues: list[dict], deadline: float) -> list[str]:
    """Look up "<repo> #N" numbers absent from both lists (beyond the 300 window); adds what is found in place.

    Only references with a status claim in the live place: an older number elsewhere is history and
    would spend the time budget (WP-7 card: hundreds of old numbers).
    """
    known = {str(p.get("number")) for p in pulls} | {str(i.get("number")) for i in issues}
    failures = []
    for ref in refs:
        if ref.kind != "pr" or ref.key in known or not live_pending(ref):
            continue
        if deadline - time.monotonic() <= 1:
            failures.append(f"#{ref.key} и дальше — исчерпан бюджет {TOTAL_BUDGET_S:.0f} с")
            break
        found = fetch_by_number(slug, ref.key, deadline)
        if isinstance(found, NotFound):
            continue
        if isinstance(found, str):
            failures.append(f"#{ref.key} — {found}")
            continue
        kind, item = found
        (pulls if kind == "pr" else issues).append(item)
        known.add(ref.key)
    return failures


def parse_today(raw: str) -> datetime:
    """Midnight UTC of the given YYYY-MM-DD, or now when empty."""
    if not raw:
        return datetime.now(timezone.utc)
    day = date.fromisoformat(raw)
    return datetime(day.year, day.month, day.day, tzinfo=timezone.utc)


def env_days() -> int:
    raw = os.environ.get("WP_SYNC_GIT_DAYS", "")
    return int(raw) if raw.isdigit() else DEFAULT_DAYS


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("card", type=Path)
    parser.add_argument("--workspace", type=Path, default=Path(os.environ.get("IWE_WORKSPACE", Path.home() / "IWE")))
    parser.add_argument("--drift-file", type=Path)
    parser.add_argument("--days", type=int, default=env_days())
    parser.add_argument("--today", default=os.environ.get("WP_MERGE_REFS_TODAY", ""), help="YYYY-MM-DD, UTC")
    parser.add_argument("--gate", action="store_true", help="exit 1 on a mismatch in the live place")
    args = parser.parse_args()
    try:
        now = parse_today(args.today)
    except ValueError:
        print(f"[ERROR] wp-merge-refs-check: --today must be YYYY-MM-DD, got {args.today!r}", file=sys.stderr)
        return 2
    try:
        return render(args.card, args.workspace, args.drift_file, args.days, now, args.gate)
    except (OSError, UnicodeDecodeError) as exc:
        print(f"[ERROR] wp-merge-refs-check: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
