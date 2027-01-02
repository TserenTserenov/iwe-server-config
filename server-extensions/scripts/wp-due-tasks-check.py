#!/usr/bin/env python3
"""Show the tasks of a WP card whose date has passed or whose awaited merge has happened (WP-503 Ф116).

Why: a task in "Осталось" carries "срок: <date>" or "условие: слит <repo>#N", and
nothing read these fields again. On 02.01.2027 WP-608 still listed three tasks due
on 23.12 and dozens waiting for pull requests that had been merged long before.

What is a task: a line in the live place of the card ("Осталось" and sections of open
phases, the same rule as in wp-merge-refs-check.py) that has both "исполнитель:" and
"срок:" or "условие:". A ticked box and struck-out text are skipped. So is a line that
records its own outcome, but such lines are counted, so nothing disappears silently.

What is reported:
  * the latest date in "срок:" is before today (local date); "перенесён на <date>" or
    "новый срок <date>" anywhere in the fields wins; a date without a year is the one
    nearest to today;
  * every pull request named in a "условие:" that speaks of a merge is merged, or one
    of them was closed without a merge. Pull requests are named as "owner/repo#N",
    "<local checkout>#N" or a GitHub URL. A condition about a merge
    that names no request, or an unknown repository, is listed as "check by hand".

This is a reminder, not drift: nothing is written to the drift file and nothing is held.
Output: markdown on stdout. Exit 0 whenever the card was read, 2 on unreadable input.
Tests replace the GitHub CLI via WP_MERGE_REFS_GH and "today" via --today.
"""

from __future__ import annotations

import argparse
import importlib.util
import os
import re
import sys
import time
from collections.abc import Iterable
from concurrent.futures import ThreadPoolExecutor, wait
from dataclasses import dataclass
from datetime import date
from pathlib import Path
from types import ModuleType

BUDGET_S = 12.0  # whole GitHub part; the bundle runs at every session open
WORKERS = 12
MAX_LINES = 15  # per list
ACTION_LIMIT = 140

sys.path.insert(0, str(Path(__file__).resolve().parent / "lib"))
import phase_status  # noqa: E402 -- lib path set above

Ref = tuple[str, str]  # (owner/repo, number)

FIELD_RE = re.compile(r"(?:^|[\s;|(*])(исполнитель|срок|условие):(?:\*\*)?\s*", re.IGNORECASE)
BULLET = r"^\s*(?:>\s*)*(?:[-*+]|\d+[.)])"
ITEM_START = rf"(?:{BULLET}\s+|^\s*)(?:\[ \]\s*)?"
LABEL_RE = re.compile(ITEM_START + r"(?:\*\*)?((?:И-|Ф)\d+(?:\.\d+)?)?")
STRUCK_RE = re.compile(ITEM_START + "~~")
TICKED_RE = re.compile(BULLET + r"\s*\[[xX]\]")
ISO_DATE_RE = re.compile(r"\b(\d{4})-(\d{2})-(\d{2})(?!\d)")
DOTTED_DATE_RE = re.compile(r"(?<![\d.])(\d{1,2})\.(\d{2})(?:\.(\d{4}|\d{2}))?(?!\.?\d)")
MOVED_RE = re.compile(
    r"(?:нов\w+\s+срок|(?:перен[её]с[её]н|продл[её]н)\w*\s+(?:на|до))[^\d;]{0,5}"
    r"(\d{4}-\d{2}-\d{2}|\d{1,2}\.\d{2}(?:\.\d{2,4})?)(?!\.?\d)",
    re.IGNORECASE,
)
# "учтено" is left out on purpose: it means the letter was accepted, not that the work is done.
DONE_WORD = r"(?<!не )\b(?:выполнен|сделан|закрыт|снят|отменен|отменён|готов)[аоы]?\b"
DAY = r"\d{1,2}\.\d{2}"
# An outcome carries a date or bold type: "— **выполнено 10.12**", "29.12 сделано". A bare
# "готово" may be the wording of the condition itself.
OUTCOME_RE = re.compile(
    rf"{DONE_WORD}[^;.\d]{{0,15}}{DAY}|\*\*[^*]{{0,30}}{DONE_WORD}|{DAY}[.:,]?(?:\*\*)?[:\s]*{DONE_WORD}",
    re.IGNORECASE,
)
# Right after the label the word alone is enough; a field may begin with it ("условие: закрыты И-1 и И-2").
OUTCOME_START_RE = re.compile(rf"\s*(?:{DONE_WORD}|[✓✅☑])", re.IGNORECASE)
MERGE_WORD_RE = re.compile(r"(?<!не )\b(?:слит[аоы]?|слияни[еяи]|влит[аоы]?|merged)\b", re.IGNORECASE)
URL_RE = re.compile(r"github\.com/([\w.-]+/[\w.-]+)/pull/(\d+)")
MD_LINK_RE = re.compile(r"\[[^\]]*\]\([^)]*\)")
MORE_NUMBERS = r"((?:\s*(?:,|и)\s*#\d+)*)"  # "#29 и #30"
NAMED_RE = re.compile(r"(?<![\w/.-])([A-Za-z][\w.-]*(?:/[\w.-]+)?)\s*#(\d+)" + MORE_NUMBERS)


@dataclass(frozen=True)
class Task:
    line_no: int
    label: str
    action: str
    due: str
    moved: str
    condition: str


def load_merge_refs() -> ModuleType:
    """The sibling helper owns the live-place rule and the GitHub access; its file name is not importable."""
    path = Path(__file__).resolve().with_name("wp-merge-refs-check.py")
    spec = importlib.util.spec_from_file_location("wp_merge_refs_check", path)
    if spec is None or spec.loader is None:
        raise ImportError(path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module  # dataclasses look the module up by name
    spec.loader.exec_module(module)
    return module


def split_fields(line: str) -> tuple[str, dict[str, str]]:
    """Text before the first field, and field name -> its text up to the next field."""
    marks = list(FIELD_RE.finditer(line))
    if not marks:
        return line, {}
    fields: dict[str, str] = {}
    for mark, following in zip(marks, [*marks[1:], None]):
        end = following.start() if following else len(line)
        fields.setdefault(mark.group(1).lower(), line[mark.end() : end])
    return line[: marks[0].start()], fields


def records_outcome(after_label: str, fields: dict[str, str]) -> bool:
    """The outcome stands between the label and its colon or in the last fields, never in the action."""
    intro = after_label.split(":", 1)[0] if ":" in after_label else ""
    if OUTCOME_START_RE.match(intro.lstrip(" (")):
        return True
    return any(OUTCOME_RE.search(text) for text in [intro, *fields.values()])


def collect_tasks(text: str, live: set[int]) -> tuple[list[Task], int]:
    """Open tasks of the live place and the number of lines that record their own outcome."""
    tasks, with_outcome = [], 0
    for line_no, line in enumerate(text.splitlines(), start=1):
        if line_no not in live or TICKED_RE.match(line) or STRUCK_RE.match(line):
            continue
        head, fields = split_fields(line)
        if "исполнитель" not in fields or not ({"срок", "условие"} & fields.keys()):
            continue
        label = LABEL_RE.match(head)
        after_label = head[label.end() :]
        if records_outcome(after_label, fields):
            with_outcome += 1
            continue
        name = label.group(1) or "дело без номера"
        moved = MOVED_RE.search(" ".join(fields.values()))
        tasks.append(
            Task(
                line_no=line_no,
                label=name,
                action=after_label.strip(" :;*"),
                due=fields.get("срок", ""),
                moved=moved.group(1) if moved else "",
                condition=fields.get("условие", ""),
            )
        )
    return tasks, with_outcome


def make_date(year: int, month: str, day: str) -> date | None:
    try:
        return date(year, int(month), int(day))
    except ValueError:
        return None  # "2026-13-45" is a typo, not a deadline


def dotted_date(day: str, month: str, year: str, today: date) -> date | None:
    """ДД.ММ.ГГГГ, ДД.ММ.ГГ or ДД.ММ; without a year, the one nearest to today."""
    if year:
        return make_date(int(year) + (2000 if len(year) == 2 else 0), month, day)
    nearby = [d for y in (today.year - 1, today.year, today.year + 1) if (d := make_date(y, month, day))]
    return min(nearby, key=lambda d: abs(d - today), default=None)


def due_date(task: Task, today: date) -> date | None:
    """Latest date of the first sentence of "срок:", unless the deadline was moved."""
    value = task.moved or re.split(r";|\.\s", task.due, maxsplit=1)[0]
    dates = [make_date(int(y), m, d) for y, m, d in ISO_DATE_RE.findall(value)]
    dates += [dotted_date(d, m, y, today) for d, m, y in DOTTED_DATE_RE.findall(value)]
    return max((d for d in dates if d), default=None)


def merge_clause(condition: str) -> str:
    """The condition without later notes about its state, or nothing when it does not speak of a merge."""
    clause = re.split(rf";|\.\s|\*\*{DAY}", condition, maxsplit=1)[0]
    return clause if MERGE_WORD_RE.search(clause) else ""


def awaited_merges(condition: str, slugs: dict[str, str]) -> frozenset[Ref]:
    """Every pull request the condition waits for; `slugs` maps a local checkout name to owner/repo."""
    clause = merge_clause(condition)
    refs = set(URL_RE.findall(clause))
    for name, first, more in NAMED_RE.findall(MD_LINK_RE.sub(" ", clause)):  # a link is taken by its address
        slug = name if "/" in name else slugs.get(name)
        if not slug:
            return frozenset()  # one unknown repository: the whole condition cannot be judged
        refs.update((slug, number) for number in [first, *re.findall(r"#(\d+)", more)])
    return frozenset(refs)


def local_slugs(tasks: list[Task], workspace: Path, helper: ModuleType) -> dict[str, str]:
    names = {name for task in tasks for name, _, _ in NAMED_RE.findall(merge_clause(task.condition)) if "/" not in name}
    slugs = {}
    for name in names:
        repo = helper.REPO_ALIASES.get(name, name)
        slug = helper.github_slug(workspace, repo) if (workspace / repo / ".git").exists() else None
        if slug:
            slugs[name] = slug
    return slugs


def ask_github(refs: set[Ref], helper: ModuleType, budget: float) -> dict[Ref, dict | str]:
    """Pull request by reference, or the reason why its state is unknown."""
    deadline = time.monotonic() + budget
    pool = ThreadPoolExecutor(max_workers=WORKERS)
    futures = {ref: pool.submit(helper.fetch_by_number, *ref, deadline) for ref in refs}
    wait(futures.values(), timeout=budget)
    pool.shutdown(wait=False, cancel_futures=True)  # stragglers are killed by their own subprocess timeout
    answers: dict[Ref, dict | str] = {}
    for ref, future in futures.items():
        if not future.done() or future.cancelled():
            answers[ref] = f"исчерпан бюджет {budget:.0f} с"
            continue
        try:
            found = future.result()
        except helper.GitHubTimeout:
            answers[ref] = "GitHub не ответил"
            continue
        except Exception as exc:  # a malformed answer must not take the dates down with it
            answers[ref] = f"разбор ответа не удался ({type(exc).__name__})"
            continue
        if isinstance(found, helper.NotFound):
            answers[ref] = "GitHub не знает такого номера или нет доступа"
        elif isinstance(found, str):
            answers[ref] = found
        elif found[0] != "pr":
            answers[ref] = "это обращение, а не запрос на слияние"
        else:
            answers[ref] = found[1]
    return answers


def merged_line(refs: frozenset[Ref], answers: dict[Ref, dict | str]) -> str | None:
    """Text about the awaited pull requests once all of them are merged, else None."""
    pulls = [answers[ref] for ref in refs]
    if not all(isinstance(pull, dict) and pull["state"] == "MERGED" for pull in pulls):
        return None
    last = max(str(pull.get("mergedAt") or "")[:10] for pull in pulls)
    return f"{'слит' if len(refs) == 1 else 'слиты'} {names(refs)} ({last})"


def dropped_line(refs: frozenset[Ref], answers: dict[Ref, dict | str]) -> str | None:
    """Text about awaited pull requests that were closed without a merge, else None."""
    dropped = [ref for ref in refs if isinstance(answers[ref], dict) and answers[ref]["state"] == "CLOSED"]
    return f"закрыт без слияния {names(dropped)}, условие так не наступит" if dropped else None


def names(refs: Iterable[Ref]) -> str:
    return ", ".join(f"{slug}#{number}" for slug, number in sorted(refs, key=lambda ref: (ref[0], int(ref[1]))))


def more(count: int) -> str:
    return f" и ещё {count}" if count > 0 else ""


def places(tasks: list[Task]) -> str:
    return ", ".join(f"{task.label} (строка {task.line_no})" for task in tasks)


def print_capped(lines: list[str]) -> None:
    for line in lines[:MAX_LINES]:
        print(f"- {line}")
    if len(lines) > MAX_LINES:
        print(f"- … и ещё {len(lines) - MAX_LINES}")


def print_overdue(tasks: list[Task], today: date) -> None:
    overdue = [(due, task) for task in tasks if (due := due_date(task, today)) and due < today]
    overdue.sort(key=lambda pair: (pair[0], pair[1].line_no))
    print(f"- Открытых дел со сроком или условием: {len(tasks)}; срок прошёл: {len(overdue)}")
    print_capped(
        [f"⏰ {t.label}, срок {due}, строка {t.line_no}: «{t.action[:ACTION_LIMIT]}»" for due, t in overdue]
    )


def print_merges(waiting: dict[frozenset[Ref], list[Task]], answers: dict[Ref, dict | str]) -> None:
    merged = [(line, group) for refs, group in waiting.items() if (line := merged_line(refs, answers))]
    dropped = [(line, group) for refs, group in waiting.items() if (line := dropped_line(refs, answers))]
    print(f"- Ждут слияния: {sum(map(len, waiting.values()))}; запрос уже слит: {sum(len(g) for _, g in merged)}")
    print_capped([f"🔔 {line}: {places(group)}" for line, group in merged])
    print_capped([f"⚠️ {line}: {places(group)}" for line, group in dropped])
    unknown: dict[str, list[Ref]] = {}
    for ref, answer in answers.items():
        if isinstance(answer, str):
            unknown.setdefault(answer, []).append(ref)
    print_capped(
        [f"Состояние не известно, {reason}: {names(refs[:3])}{more(len(refs) - 3)}" for reason, refs in unknown.items()]
    )


def render(card: Path, workspace: Path, today: date, budget: float) -> None:
    helper = load_merge_refs()
    text = card.read_text(encoding="utf-8")
    phases = phase_status.parse_phases(phase_status.frontmatter_lines(text)) or {}
    tasks, with_outcome = collect_tasks(text, helper.live_line_numbers(text, phases))
    slugs = local_slugs(tasks, workspace, helper)

    print("## Дела с прошедшим сроком или наступившим условием, сверьте с фактом (РП-503 Ф116)")
    print_overdue(tasks, today)
    waiting: dict[frozenset[Ref], list[Task]] = {}
    by_hand = []
    for task in tasks:
        refs = awaited_merges(task.condition, slugs)
        if refs:
            waiting.setdefault(refs, []).append(task)
        elif merge_clause(task.condition):
            by_hand.append(task)
    if waiting:
        print_merges(waiting, ask_github({ref for refs in waiting for ref in refs}, helper, budget))
    if by_hand:
        print(f"- Условие о слиянии без понятного адреса запроса, проверьте сами: {places(by_hand)}")
    if with_outcome:
        print(f"- Не показаны, исход уже записан в строке: {with_outcome}")
    print()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("card", type=Path)
    parser.add_argument("--workspace", type=Path, default=Path(os.environ.get("IWE_WORKSPACE", Path.home() / "IWE")))
    parser.add_argument("--today", type=date.fromisoformat, default=date.today(), help="YYYY-MM-DD, local date by default")
    parser.add_argument("--budget", type=float, default=BUDGET_S, help="seconds for GitHub")
    args = parser.parse_args()
    try:
        render(args.card, args.workspace, args.today, args.budget)
    except (OSError, UnicodeDecodeError, ImportError) as exc:
        print(f"[ERROR] wp-due-tasks-check: {exc}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
