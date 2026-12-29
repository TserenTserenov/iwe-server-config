#!/usr/bin/env python3
"""Hints about commit messages that a reader without the task and the chat will not understand.

Usage: commit_text.py hint <file with the message>    the commit-msg hook; never stops a commit
       commit_text.py sample <folder with repositories> <since> <count> <seed>
                                                      random commits for the reading test
       commit_text.py report <folder with repositories> <since>
                                                      commits that still have a hint, by agent and repository

<since> is a date without a time, the day starts at local midnight.

The log has a line for every attempt: time, repository, hints, agent. An amended commit gives a
new line, and the history keeps only the last text. So the share of hints in the log against the
share in the report shows, roughly, whether agents rewrite the text after a hint.

The program sees only the form: whether there is an explanation and whether the title says
more than a task number. Whether the text is clear is checked by the reading test.
It does not know that a commit is amended: with new changes only they are counted, and an empty
commit is taken for an amended text of the last one.
Rules: memory/change-request-rules.md. Settings: settings.json next to this file.
A repository without a remote, or with only a folder as a remote, is skipped: tests create such
repositories by the dozen.
COMMIT_TEXT_CHECK=off turns the hint off for a program that writes commits itself.
"""

import datetime
import json
import os
import random
import re
import subprocess
import sys
from pathlib import Path

SETTINGS = Path(__file__).resolve().parent / "settings.json"
LOG = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local/state") / "commit-text/log.tsv"
SCISSORS = re.compile(r"^. -+ >8 -+$")
COMMENT = re.compile(r"^#(\s|$)")  # "#123 fix the parser" is a title
SERVICE_LINE = re.compile(
    r"^(🤖|[A-Za-z][\w-]*-(by|intent|tag|source|session|id):\s|(refs|closes|fixes):?\s+\S+$)", re.IGNORECASE
)
PREFIX = re.compile(r"^[\w.-]+(\([^)]*\))?!?:\s*")
TAG = re.compile(r"\[[^\]]*\]")
CODE = re.compile(
    r"\b(WP|РП|PR|AR|DP|PD|ECO)[-. ]?[\w.]*\d[\w.-]*|\b[ФFИHЦRSU]-?\d[\w.-]*|[#№]\s?\d+|\b\d[\d.:-]*\b", re.IGNORECASE
)
AGENT = re.compile(r"^co-authored-by:\s*(claude|kimi|codex|hermes)\b", re.IGNORECASE | re.MULTILINE)
WORD = re.compile(r"[^\W\d_]{2,}")
NETWORK_REMOTE = re.compile(r"\t(?!file:)[^/\s]+:")  # https://host/…, git@host:… or host:…, but not a folder
LINE_LIMIT = 500  # the search for codes is slow on a very long line
IN_PROGRESS = ("MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-merge", "rebase-apply")


def git(*arguments, folder="."):
    command = ["git", "-c", "core.quotePath=false", "-C", str(folder), *arguments]
    return subprocess.run(command, check=True, capture_output=True, encoding="utf-8", errors="replace").stdout


def split(message):
    """Return the title and the explanation: no comments, no trailers and task numbers at the end."""
    lines = []
    for line in message.splitlines():
        if SCISSORS.match(line):
            break
        if not COMMENT.match(line):
            lines.append(line)
    title, _, rest = "\n".join(lines).strip().partition("\n")
    explanation = rest.splitlines()
    while explanation and (SERVICE_LINE.match(explanation[-1]) or not words(explanation[-1])):
        explanation.pop()
    return title.strip(), "\n".join(explanation).strip()


def find_agent(message):
    """The family of the first agent named in the trailers; other names are personal data and are not kept."""
    found = AGENT.search(message)
    return found.group(1).lower() if found else "-"


def words(text):
    return WORD.findall(CODE.sub(" ", TAG.sub(" ", text[:LINE_LIMIT])))


def is_automatic(title, settings):
    return any(re.search(pattern, title) for pattern in settings["automatic_titles"])


def find_hints(message, changed_lines, settings):
    """Return [(short name, text for the author of the commit)]."""
    title, explanation = split(message)
    if not title or is_automatic(title, settings):
        return []
    is_small = changed_lines <= settings["small_change_lines"]
    enough = settings["min_title_words_small" if is_small else "min_title_words"]
    meaning = PREFIX.sub("", title)
    rest = meaning
    for pattern in settings["vague_titles"]:
        rest = re.sub(pattern, " ", rest)
    hints = []
    if len(words(meaning)) < enough:
        hints.append(("short-title", "заголовок слишком короткий, чтобы понять, что изменилось; номер задачи этого не объясняет"))
    elif rest != meaning and len(words(rest)) < enough:
        hints.append(("vague", "заголовок говорит, что были правки, а не что теперь работает иначе"))
    if not explanation and not is_small:
        hints.append(("no-explanation", "нет пояснения: зачем изменение, что проверено и что нет"))
    return hints


def count_lines(numstat):
    pairs = (line.split("\t")[:2] for line in numstat.splitlines() if line)
    return sum(int(number) for pair in pairs for number in pair if number.isdigit())  # "-" is a binary file


def count_changed_lines():
    staged = count_lines(git("diff", "--cached", "--numstat"))
    if staged or subprocess.run(["git", "rev-parse", "-q", "--verify", "HEAD"], check=False, capture_output=True).returncode:
        return staged
    return count_lines(git("show", "--numstat", "--format=", "HEAD"))  # only the text of the last commit is amended


def write_log(names, agent):
    """The titles are not kept: they may hold personal data."""
    folder = Path(git("rev-parse", "--path-format=absolute", "--git-common-dir").strip())
    repository = folder.parent.name if folder.name == ".git" else folder.name
    now = datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds")
    LOG.parent.mkdir(parents=True, exist_ok=True)
    with LOG.open("a", encoding="utf-8") as log:
        log.write("\t".join([now, repository, ",".join(names) or "ok", agent]) + "\n")


def hint(path):
    if os.environ.get("COMMIT_TEXT_CHECK") == "off":
        return
    if any(Path(git("rev-parse", "--git-path", name).strip()).exists() for name in IN_PROGRESS):
        return  # the text was written earlier, in another commit
    if not NETWORK_REMOTE.search(git("remote", "-v")):
        return  # a test repository: no remote or only a folder; its commits would spoil the log
    settings = json.loads(SETTINGS.read_text(encoding="utf-8"))
    message = Path(path).read_text(encoding="utf-8", errors="replace")
    title = split(message)[0]
    if not title or is_automatic(title, settings):
        return
    hints = find_hints(message, count_changed_lines(), settings)
    if hints:
        print("Подсказка о тексте коммита (она ничего не останавливает):", file=sys.stderr)
        for _, text in hints:
            print(f"  - {text}", file=sys.stderr)
        print(f"  Как писать, с примерами: {settings['rules_page']}", file=sys.stderr)
        print("  Дописать, пока коммит последний, ваш и не отправлен: git commit --amend", file=sys.stderr)
    write_log([name for name, _ in hints], find_agent(message))


def published_commits(root, since, settings):
    """Yield the user's own commits, without the messages of programs: repository, commit, message, changed lines."""
    seen = set()
    for repository in sorted(path.parent for path in Path(root).glob("*/.git")) + [Path(root)]:
        try:
            me = git("config", "user.email", folder=repository).strip()
            log = git("log", "origin/HEAD", "--no-merges", f"--since={since} 00:00", f"--author={me}", "--shortstat",
                      "--format=%x01%H%x02%B%x02", folder=repository)  # fmt: skip
        except subprocess.CalledProcessError:
            print(f"skipped, no author or no origin/HEAD: {repository.name}", file=sys.stderr)
            continue
        for record in log.split("\x01")[1:]:
            commit, message, stat = record.split("\x02")
            lines = sum(int(number) for number in re.findall(r"(\d+) (?:insertion|deletion)", stat))
            title = split(message)[0]
            if commit in seen or not title or is_automatic(title, settings):
                continue
            seen.add(commit)
            yield repository.resolve().name, commit, message.strip(), lines


def sample(root, since, count, seed):
    """Print random commits written by hand; short ones are left out, as the hint skips them too."""
    settings = json.loads(SETTINGS.read_text(encoding="utf-8"))
    found = [
        {"repository": repository, "commit": commit, "message": message, "agent": find_agent(message)}
        for repository, commit, message, lines in published_commits(root, since, settings)
        if lines > settings["small_change_lines"]
    ]
    chosen = random.Random(seed).sample(found, min(count, len(found)))
    print(json.dumps({"from": len(found), "commits": chosen}, ensure_ascii=False, indent=1))


def report(root, since):
    """Print how many published commits still have a hint."""
    settings = json.loads(SETTINGS.read_text(encoding="utf-8"))
    totals = {}
    for repository, _, message, lines in published_commits(root, since, settings):
        has_hint = bool(find_hints(message, lines, settings))
        for key in ("all", f"agent {find_agent(message)}", f"repository {repository}"):
            commits, with_hint = totals.get(key, (0, 0))
            totals[key] = (commits + 1, with_hint + has_hint)
    print("group\tcommits\twith a hint")
    for key, (commits, with_hint) in sorted(totals.items(), key=lambda item: (item[0].split()[0], -item[1][0])):
        print(f"{key}\t{commits}\t{with_hint}")


def main(arguments):
    if arguments[:1] == ["sample"] and len(arguments) == 5:
        sample(arguments[1], arguments[2], int(arguments[3]), int(arguments[4]))
        return 0
    if arguments[:1] == ["report"] and len(arguments) == 3:
        report(arguments[1], arguments[2])
        return 0
    if arguments[:1] != ["hint"] or len(arguments) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    try:
        hint(arguments[1])
    except Exception as error:  # noqa: BLE001 - any failure, a broken setting too, must let the commit pass
        print(f"commit text hint did not run: {error!r}", file=sys.stderr)
    return 0  # a hint never stops a commit


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
