#!/usr/bin/env python3
"""Is a tool call a write? Shared by opening_gate.py (Claude) and agent_admission.py.

WP-561 F92, pilot decision 04.12.2026: a conversation that changes nothing
(research, a question, a check, showing the inbox) needs no Ritual, no session
mark and no inbox triage; the opening order starts at the first write. The
order lives in DS-my-strategy inbox/WP-561/WP-561.md, F92 ("Порядок открытия
и закрытия разговора", the 12.11 scheme moved there from WP-484 F304).

classify() returns one of:
  read        -- a known reader with arguments that only read;
  bookkeeping -- the opening steps themselves, run from the standard scripts
                 folder (session mark, intent record, inbox triage, sync bundle,
                 reopen licence, Day Close preparation) and edits of the named WP's card/INBOX.md:
                 the order puts them before the Ritual; and the conversation
                 journal -- edits of journal files (same allowlist as
                 scripts/journal-publish.sh: a text file under a dated
                 YYYY-MM/ folder of the sessions repository, no dot
                 components) and that script at its standard path (pilot
                 decision 04.12: publishing the journal needs no close); and
                 the standard session close (process-runner.py on a
                 quick-close run) that publishes nothing but the journal and WP
                 cards: it proves the session and the delivery, but not the
                 Ritual or the mail (pilot decision 01.01.2027, WP-561 F125);
  write       -- everything else. A command this module does not recognise as
                 a reader is a write (allowlist, not denylist): unknown
                 programs, shell keywords, wrappers (sudo, eval, xargs ...),
                 a command name with $, and anything the shell parser of
                 inbox_admission.py refuses (substitution, subshell, heredoc,
                 redirection to a file).

Residual risk, by design: a check script -- a .py or .sh file inside the IWE
workspace or the current folder, run by path or as `python3 path.py` /
`bash path.sh` without inline code -- is read unless its name is a known
writer. Such a script can still write files (the commit gate,
session-open-gate.sh, stops the commit) or publish on its own (gh, curl, a
database client inside it); nothing here sees that. A plain GET to an address
that acts (a bot's sendMessage URL) is read as well, and so is ffprobe on a
network address. The uuid one-liner imports `uuid`, and Python looks for it in
the current folder first.
"""
import json
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from inbox_admission import (  # noqa: E402  (shared shell parser and card matcher)
    NotAllowed,
    SESSION_ENDINGS,
    SYSTEM_BIN_DIRS,
    _abbrev_of,
    _check_session_ending,
    _check_session_ending_env,
    _trusted_script,
    card_target_wp,
    split_simple_commands,
)

READ, BOOKKEEPING, WRITE = "read", "bookkeeping", "write"

EDIT_TOOLS = frozenset(("Write", "Edit", "MultiEdit", "NotebookEdit"))
READ_TOOLS = frozenset(("Read", "Grep", "Glob"))

# Opening steps named in protocol-open.md before the Ritual; None = any subcommand.
# Ending a session or releasing an abandoned mark needs no session of the WP the
# pilot mentioned either (WP-561 F104, I-62).
BOOKKEEPING_SCRIPTS = {
    "session-guard.sh": frozenset(("open", "note-file", "reclaim")) | SESSION_ENDINGS,
    "declare-intent.sh": None,
    "wp-inbox.sh": frozenset(("list", "count", "digest", "mark", "resolve")),
    "wp-sync-bundle.sh": None,
    "wp-reopen-gate.sh": None,
    "journal-publish.sh": None,
    # WP-484, 16.12.2026: Day Close preparation comes before its session mark,
    # which can only be opened in the copy this step creates.
    "day-close-start.sh": frozenset(("--agent",)),
}
# The only variable an opening Day Close may set: Kimi, Hermes and Grok pass their
# session id this way. Any other (IWE_CLOSE_DATE, IWE_LEDGER_DIR ...) would be kept
# by --prepare for every later step of the close.
DAY_CLOSE_START_ENV = frozenset(("IWE_SESSION_ID",))
CLOSE_RUN_STEPS = frozenset(("next", "assign-r23", "submit-r23"))
GOVERNANCE_REPO = os.environ.get("IWE_GOVERNANCE_REPO") or "DS-my-strategy"
SESSION_GUARD_READS = frozenset(("owner-status", "markers"))
# Scripts that commit, publish, archive, sync or run agents.
WRITER_SCRIPTS = frozenset(
    (
        "commit-push.sh", "ds-publish.sh", "isolate-push.sh", "create-wp.sh",
        "template-sync.sh", "update.sh", "setup.sh", "process-runner.py",
        "sync-agent-instructions.sh", "archive-done-wp.sh", "day-close.sh",
        "memory-canon-sync.py", "sync-strategy-files.sh", "reader-copies-sync.py",
        "headless-runner.sh", "iwe-notify", "close_obligation.py", "publish_commit.sh",
    )
)
# Programs that only read with any arguments.
PLAIN_READERS = frozenset(
    (
        "cat", "grep", "egrep", "fgrep", "rg", "head", "tail", "ls", "wc", "echo",
        "printf", "pwd", "true", "false", "cut", "tr", "column", "jq", "diff", "comm",
        "date", "stat", "file", "du", "df", "which", "basename", "dirname", "realpath",
        "readlink", "test", "[", "whoami", "hostname", "uname", "nl", "paste", "fold",
        "rev", "tac", "md5", "shasum", "sha256sum", "cmp", "id", "sleep", "cd", "ps",
        "pgrep", "tree", "xxd", "type", "uuidgen",
    )
)
# A random id for the opening protocol's request numbers: these exact one-liners only.
UUID_ONE_LINERS = frozenset(("import uuid; print(uuid.uuid4())", "import uuid; print(uuid.uuid4().hex)"))
# `<prog> <sub> [<sub>] --help` prints help only for these CLIs (their parsers handle
# --help before running anything); git, gh, npm and railway are left out: aliases,
# extensions and `run`-style subcommands hand the flag to another program (Fable 18.12).
HELP_SUBCOMMAND_PROGRAMS = frozenset(("codex", "kimi"))
HELP_RUNNER_SUBCOMMANDS = frozenset(("run", "exec-server", "x", "foreach", "ssh", "alias", "sandbox"))
HELP_FLAGS = frozenset(("--help", "-h", "--version"))
# A bare `<prog> --help` is trusted only for CLIs known to honour it: some programs
# ignore the flag and act (pbcopy, yes, source in zsh; Fable review 18.12).
HELP_PROGRAMS = frozenset(("codex", "kimi", "claude", "gh", "git", "railway", "wrangler", "npm", "docker", "uv"))
# `set` that only switches shell options (set -euo pipefail).
SET_OPTION_RE = re.compile(r"^(?:[-+][euxo]+|pipefail|errexit|nounset|xtrace)$")
LAUNCHCTL_READS = frozenset(("list", "print", "print-disabled", "blame"))
GIT_CONFIG_LOCATION = frozenset(("--global", "--local", "--system", "--worktree"))
INTERPRETER_RE = re.compile(r"^(?:bash|sh|zsh|python(?:3(?:\.\d+)?)?)$")
# Option clusters an interpreter may carry before the script path.
SHELL_FLAGS = re.compile(r"^-[eux]+$")
PYTHON_FLAGS = re.compile(r"^-[IBuE]+$")
SCRIPT_EXTENSIONS = (".py", ".sh")
# Variables the protocol uses in script paths, with their documented defaults.
KNOWN_VAR_RE = re.compile(r"\$\{(IWE_SCRIPTS|IWE_WORKSPACE|IWE_GOVERNANCE_REPO)(?::-([^{}]*))?\}|\$\{HOME\}|\$HOME\b")
SUBSHELL_CD_RE = re.compile(r"^\s*\(\s*cd\s+(\"[^\"]*\"|'[^']*'|[^\s;&|()]+)\s*&&([^()`]*)\)\s*$", re.S)
GIT_READS = frozenset(
    (
        "status", "log", "show", "diff", "rev-parse", "ls-tree", "cat-file", "ls-files",
        "blame", "describe", "shortlog", "ls-remote", "merge-base", "for-each-ref",
        "rev-list", "name-rev", "show-ref", "check-ignore", "cherry",
    )
)
RG_EXEC_OPTIONS = ("--pre", "--pre-glob", "--hostname-bin")
# Programs whose arguments are checked here; an expansion in them hides the real argument.
# Commands with an option that writes a file (tree -o, xxd -r or a second file, file -C,
# sort -o, sed -i, an awk program …): an expansion in their arguments can become that
# option or program. printf is checked by its first argument only (see _simple).
ARG_CHECKED = frozenset(
    ("git", "gh", "curl", "find", "sort", "rg", "tree", "xxd", "file", "sed", "awk", "gawk", "uniq",
     "sqlite3", "ffprobe", "mdls", "base64"))
# test/[ unary file and string checks: a quoted expansion right after one is only an operand.
TEST_UNARY = frozenset(("-e", "-f", "-d", "-s", "-r", "-w", "-x", "-L", "-h", "-n", "-z", "-p", "-S", "-b", "-c"))


def _test_safe(base, args):
    """True when test/[ cannot evaluate an array subscript: no -v/-R, and every
    expansion is a quoted operand of a unary check in a two-argument test."""
    rest = args[:-1] if base == "[" and args and args[-1] == "]" else args
    if any(a in ("-v", "-R") for a in rest):
        return False
    if not any(_expands(a) for a in rest):
        return True
    # Only a word quoted in full cannot split: `""$x` is quoted but splits (Fable 18.12, round 3).
    return (len(rest) == 2 and rest[0] in TEST_UNARY and not _expands(rest[0])
            and getattr(rest[1], "fully_quoted", False))
# git options that write a file or run a program.
GIT_EXEC_OPTIONS = (
    "--output", "--upload-pack", "--exec", "--textconv", "--ext-diff", "--filters",
    "--show-signature", "--open-files-in-pager",
)
GIT_BRANCH_LIST = frozenset(("--show-current", "-a", "-r", "-v", "-vv", "--list", "--all"))
GIT_BRANCH_VALUE_FLAGS = frozenset(("--contains", "--no-contains", "--merged", "--no-merged", "--points-at"))
GIT_CONFIG_READS = frozenset(("--get", "--get-all", "--list", "-l", "--get-regexp"))
GIT_CONFIG_WRITES = frozenset(
    ("--add", "--unset", "--unset-all", "--edit", "-e", "--replace-all",
     "--rename-section", "--remove-section")
)
GH_READ_ACTIONS = frozenset(("view", "list", "status", "diff", "checks", "watch"))
GH_API_SAFE_FLAGS = frozenset(("-i", "--include", "--paginate", "--silent", "--verbose", "--slurp"))
GH_API_VALUE_FLAGS = frozenset(("-H", "--header", "-q", "--jq", "-t", "--template", "--hostname", "--cache"))
CURL_SAFE_CLUSTER = re.compile(r"^-[sSfLIivk]+$")
CURL_SAFE_LONG = frozenset(
    ("--silent", "--show-error", "--fail", "--location", "--head", "--include",
     "--verbose", "--compressed", "--insecure")
)
CURL_VALUE_OPTIONS = frozenset(
    ("-H", "--header", "-w", "--write-out", "-m", "--max-time", "--connect-timeout",
     "--retry", "-A", "--user-agent")
)
# Variables that change which program runs or what it loads.
RISKY_ENV_RE = re.compile(
    r"^(?:PATH|HOME|BASH_ENV|ENV|SHELLOPTS|PS4|IFS|LD_\w*|DYLD_\w*|PYTHON\w*|GIT_\w*|PERL5\w*|NODE_OPTIONS"
    r"|XDG_\w*|RIPGREP_CONFIG_PATH|CURL_HOME|WGETRC|GH_\w*|PAGER|MANPAGER|LESS\w*|BROWSER"
    # FFREPORT=file=x makes ffprobe write a report; SQLITE_* configure the sqlite3 shell.
    r"|FFREPORT|SQLITE_\w*"
    r"|IWE_(?:ROOT|WORKSPACE|SCRIPTS|SESSIONS_ROOT|GOVERNANCE_REPO|DS_PUBLISH)"
    # zsh ties these arrays to PATH, CDPATH, FPATH, MANPATH, MODULE_PATH.
    r"|path|cdpath|fpath|manpath|module_path"
    # Integer specials: assigning one evaluates the value as arithmetic, and an array
    # subscript there runs a command substitution: OPTIND='a[$(cmd)]' (Fable 18.12).
    r"|OPTIND|OPTERR|RANDOM|SRANDOM|SECONDS|LINENO|HISTCMD|HISTSIZE|SAVEHIST|HISTFILESIZE|SHLVL"
    r"|COLUMNS|LINES|TMOUT|KEYTIMEOUT|LISTMAX|MAILCHECK|DIRSTACKSIZE|ERRNO|TRY_BLOCK_\w*|BASH_\w*)="
)
ASSIGNMENT_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")
# A quoted value is still evaluated when the variable is an integer one: a command
# substitution or arithmetic inside any assigned value is not a read.
ASSIGNED_CODE_RE = re.compile(r"\$\(|`|\$\[")
# WP-592 F11 (18.12): `if [ -f x ]; then sed -n 1p x; fi` and
# `for f in results/*; do cat "$f"; done` were writes because the split leaves
# reserved words in front of the commands. Only these are dropped: every command
# after them (an if/while condition, a loop body) is still classified on its own.
# A loop variable stays an expansion in the body: the readers that take options or
# a program from arguments refuse it (ARG_CHECKED). Loop values are not put into
# the body: the shell's own rules for nested loops and special names made every
# such attempt bypassable (Fable review 18.12, round 2).
LEADING_RESERVED = ("if", "then", "elif", "else", "do", "while", "until", "!")
CLOSING_RESERVED = ("fi", "done")
# A loop name the shell treats as an ordinary variable: lowercase, no `_` (rewritten
# after every command) and none of the zsh lowercase specials.
LOOP_NAME_RE = re.compile(r"^[a-z][a-z0-9]{0,15}$")
ZSH_LOWERCASE_SPECIALS = frozenset((
    "argv", "status", "pipestatus", "psvar", "mailpath", "watch", "signals", "prompt",
    "histchars", "fignore", "options", "commands", "functions", "aliases", "parameters",
    "builtins", "modules", "nameddirs", "userdirs", "history", "historywords", "dirstack",
    "reswords", "patchars", "funcstack", "functrace", "sysparams", "termcap", "terminfo",
    "errnos", "keymaps", "widgets", "mapfile", "jobtexts", "jobdirs", "jobstates",
    "galiases", "saliases", "usergroups", "funcfiletrace", "funcsourcetrace",
))


def _reserved(word, names):
    """A word the shell reads as one of these reserved words.

    Only an unquoted, unexpanded word in command position counts: not after an
    assignment (`X=1 if`) and not after a redirection anywhere earlier in the
    command (`! >/dev/null for …` runs a program named for in bash).
    """
    return (word in names and not getattr(word, "quoted", True) and not getattr(word, "expands", True)
            and not getattr(word, "after_redirect", True))


def _loop_header(words):
    """True for `for NAME` or `for NAME in WORDS…` with an ordinary NAME: it runs nothing."""
    if not (len(words) >= 2 and _reserved(words[0], ("for",))):
        return False
    name = words[1]
    if getattr(name, "quoted", True) or getattr(name, "expands", True) or getattr(name, "after_redirect", True):
        return False
    if not LOOP_NAME_RE.match(name) or name in ZSH_LOWERCASE_SPECIALS or RISKY_ENV_RE.match(name + "="):
        return False
    if any(ASSIGNED_CODE_RE.search(value) for value in words[3:]):
        return False  # a loop value is assigned like `NAME=value`: the same check applies
    return len(words) == 2 or _reserved(words[2], ("in",))


def _strip_reserved(words):
    """Words of one split command without the reserved words that run nothing.

    A lone `fi` or `done` closes a construct and runs nothing.
    """
    rest = list(words)
    while rest and _reserved(rest[0], LEADING_RESERVED):
        rest = rest[1:]
    if len(rest) == 1 and _reserved(rest[0], CLOSING_RESERVED):
        return []
    return rest
# One sed command that only prints, deletes or substitutes: [address[,address]][!] then
# p, q, d, = or s/re/repl/ with flags g, p, I or a number. Anything else (w, W, e, r, R,
# s///w, s///e, braces, labels) is not recognised and makes the call a write.
_SED_ADDR = r"(?:\d+(?:~\d+)?|\$|/(?:\\.|[^/\\])*/I?)"
SED_SAFE_COMMAND_RE = re.compile(
    r"\s*(?:" + _SED_ADDR + r"(?:\s*,\s*" + _SED_ADDR + r")?)?\s*!?\s*"
    r"(?:[pqd=]|s(?P<d>[^\s\w\\])(?:\\.|(?!(?P=d)).)*(?P=d)(?:\\.|(?!(?P=d)).)*(?P=d)[gpI0-9]*)"
    r"\s*(?:;|\n|$)"
)
SED_SAFE_FLAGS = frozenset(("-n", "-E", "-r", "-nE", "-En", "-nr", "-rn", "--quiet", "--silent", "--regexp-extended"))
FIND_WRITE_ACTIONS = frozenset(
    ("-exec", "-execdir", "-ok", "-okdir", "-delete", "-fprint", "-fprint0", "-fprintf", "-fls")
)


def _basename(word):
    return word.rstrip("/").rsplit("/", 1)[-1]


def _expands(word):
    """True when the shell would expand the word (a `$` outside single quotes).

    Every expansion counts, known variables too: zsh modifiers ($HOME:s/../),
    defaults (${X:-...}) and assignments (${X:=...}) turn them into options
    (Fable review 18.12). A plain str (not from the parser) keeps the old
    conservative test: any `$` counts.
    """
    return getattr(word, "expands", "$" in word)


def _help_only(base, args):
    """`prog --help`, or `codex|kimi <sub> [<sub>] --help`."""
    if base not in HELP_PROGRAMS or not args or args[-1] not in HELP_FLAGS:
        return False
    if len(args) == 1:
        return True
    subs = args[:-1]
    return (
        base in HELP_SUBCOMMAND_PROGRAMS
        and args[-1] == "--help"
        and len(subs) <= 2
        and all(re.fullmatch(r"[a-z][a-z0-9-]*", a) and a not in HELP_RUNNER_SUBCOMMANDS for a in subs)
    )


def _git(args):
    if any(_expands(a) for a in args):
        return WRITE, "git с подстановкой в аргументах"
    for arg in args:
        name = arg.split("=", 1)[0]
        if name.startswith("--no-no-"):
            return WRITE, "git: двойное отрицание параметра"
        if name.startswith("--") and any(_abbrev_of(name, opt) for opt in GIT_EXEC_OPTIONS):
            return WRITE, "git " + name + " пишет файл или запускает программу"
    i = 0
    while i < len(args) and args[i].startswith("-"):
        if args[i] == "-C":
            i += 2
        elif args[i] in ("--no-pager", "-P", "--version") or args[i].startswith(("--git-dir=", "--work-tree=")):
            i += 1
        else:
            return WRITE, "git " + args[i]
    if i >= len(args) or args[i] == "--version":
        return READ, ""
    sub, rest = args[i], args[i + 1 :]
    if sub in GIT_READS:
        return READ, ""
    if sub == "grep":
        return (WRITE, "git grep -O") if any(a.startswith("-O") for a in rest) else (READ, "")
    if sub == "fetch":
        if any(":" in a for a in rest) or any(_abbrev_of(a, "--set-upstream") for a in rest if a.startswith("--")):
            return WRITE, "git fetch пишет ветку или настройку"
        return READ, ""
    if sub == "reflog" and not (rest[:1] and rest[0] in ("expire", "delete")):
        return READ, ""
    if sub == "symbolic-ref" and len([a for a in rest if not a.startswith("-")]) == 1 and all(
        a in ("-q", "--quiet", "--short") or not a.startswith("-") for a in rest
    ):
        return READ, ""
    if sub == "branch" and _branch_lists(rest):
        return READ, ""
    if sub == "tag" and all(a in ("-l", "--list") for a in rest):
        return READ, ""
    if sub == "remote" and (rest in ([], ["-v"]) or rest[0] in ("show", "get-url")):
        return READ, ""
    if sub == "stash" and rest and rest[0] in ("list", "show"):
        return READ, ""
    if sub == "worktree" and rest[:1] == ["list"]:
        return READ, ""
    if sub == "config":
        where = 0
        while where < len(rest) and (rest[where] in GIT_CONFIG_LOCATION or rest[where] in ("--file", "-f")):
            where += 2 if rest[where] in ("--file", "-f") else 1
        if rest[where : where + 1] and rest[where] in GIT_CONFIG_READS and not set(rest) & GIT_CONFIG_WRITES:
            return READ, ""
    return WRITE, "git " + sub


def _branch_lists(rest):
    """git branch arguments that only list: list flags, or a commit after a filter flag."""
    k = 0
    while k < len(rest):
        if rest[k] in GIT_BRANCH_LIST:
            k += 1
        elif rest[k] in GIT_BRANCH_VALUE_FLAGS:
            k += 2
        elif rest[k].split("=", 1)[0] in GIT_BRANCH_VALUE_FLAGS:
            k += 1
        else:
            return False
    return True


def _gh_api(args):
    k = 0
    while k < len(args):
        arg = args[k]
        name = arg.split("=", 1)[0]
        if not arg.startswith("-") or arg in GH_API_SAFE_FLAGS:
            k += 1
        elif arg in GH_API_VALUE_FLAGS:
            k += 2
        elif name in GH_API_VALUE_FLAGS and arg.startswith("--"):
            k += 1
        elif arg in ("-X", "--method") and k + 1 < len(args) and args[k + 1].upper() == "GET":
            k += 2
        elif arg.upper() in ("-XGET", "--METHOD=GET"):
            k += 1
        else:
            return WRITE, "gh api " + arg
    return READ, ""


def _gh(args):
    i = 0
    while i < len(args) and args[i] in ("-R", "--repo"):
        i += 2
    args = args[i:]
    if not args:
        return READ, ""
    if args[0] == "api":
        return _gh_api(args[1:])
    if args[:2] == ["auth", "status"] or args[0] in ("--version", "search"):
        return READ, ""
    if len(args) >= 2 and args[1] in GH_READ_ACTIONS:
        return READ, ""
    return WRITE, "gh " + " ".join(args[:2])


def _curl_value_writes(option, value):
    """--write-out writes a file through %output{file} (curl 8.3+) or a format read from @file."""
    return option in ("-w", "--write-out") and (value.startswith("@") or "%output{" in value.lower())


def _curl(args):
    k = 0
    while k < len(args):
        arg = args[k]
        if not arg.startswith("-"):
            k += 1
        elif CURL_SAFE_CLUSTER.match(arg) or arg in CURL_SAFE_LONG:
            k += 1
        elif arg in ("-o", "--output") and args[k + 1 : k + 2] == ["/dev/null"]:
            # WP-592 F11 (21.12): `-o /dev/null -w '%{http_code}'` prints the status only.
            k += 2
        elif arg in CURL_VALUE_OPTIONS:
            if _curl_value_writes(arg, args[k + 1] if k + 1 < len(args) else ""):
                return WRITE, "curl " + arg + " пишет файл"
            k += 2
        elif arg.split("=", 1)[0] in CURL_VALUE_OPTIONS:
            if _curl_value_writes(*arg.split("=", 1)):
                return WRITE, "curl " + arg.split("=", 1)[0] + " пишет файл"
            k += 1
        else:
            return WRITE, "curl " + arg
    return READ, ""


SQLITE_FLAGS = frozenset((
    "-readonly", "-safe", "-json", "-csv", "-line", "-list", "-column", "-box", "-table", "-markdown",
    "-html", "-tabs", "-quote", "-ascii", "-header", "-noheader", "-bail", "-batch", "-echo",
))
SQLITE_VALUE_OPTIONS = frozenset(("-separator", "-newline", "-nullvalue"))
SQLITE_QUERY_RE = re.compile(r"\s*(?:select|with)\b", re.I)
# Statements that change a database (TEMP stays writable under -readonly) and shell
# functions that write a file, run a program or run SQL given as text.
SQLITE_WRITERS_RE = re.compile(
    r"\b(?:insert|update|delete|replace\s+into|create|drop|alter|attach|detach|vacuum|pragma|reindex|analyze"
    r"|writefile|load_extension|edit|zipfile|sha3_query|eval|fts3_tokenizer)\b",
    re.I,
)


def _sqlite3(args):
    """`sqlite3 -readonly DB 'SELECT …'`: one query on a read-only database, no dot command.

    Without a query argument the shell reads commands, dot commands too, from stdin.
    """
    positional, readonly, k = [], False, 0
    while k < len(args):
        arg = args[k]
        option = arg[1:] if arg.startswith("--") else arg  # the shell takes --x for -x
        if option in SQLITE_VALUE_OPTIONS:
            k += 2
            continue
        if option in SQLITE_FLAGS:
            readonly = readonly or option == "-readonly"
        elif arg.startswith("-"):
            return WRITE, "sqlite3 " + arg
        else:
            positional.append(arg)
        k += 1
    if not readonly:
        return WRITE, "sqlite3 без -readonly"
    if len(positional) != 2:
        return WRITE, "sqlite3: нужны база и один запрос"
    if not SQLITE_QUERY_RE.match(positional[1]) or SQLITE_WRITERS_RE.search(positional[1]):
        return WRITE, "sqlite3: запрос не только читает"
    return READ, ""


FFPROBE_FLAGS = frozenset((
    "-hide_banner", "-show_format", "-show_streams", "-show_packets", "-show_frames", "-show_chapters",
    "-show_programs", "-show_error", "-show_data", "-show_private_data", "-count_frames", "-count_packets",
    "-pretty", "-sexagesimal", "-unit", "-prefix", "-byte_binary_prefix", "-bitexact",
))
FFPROBE_VALUE_OPTIONS = frozenset((
    "-v", "-loglevel", "-show_entries", "-select_streams", "-of", "-print_format", "-output_format",
    "-read_intervals", "-i",
))


def _ffprobe(args):
    """Options that only print. Not -o or -report (files), not -f (lavfi filters write files)."""
    k = 0
    while k < len(args):
        arg = args[k]
        if arg in FFPROBE_VALUE_OPTIONS:
            k += 2
        elif arg in FFPROBE_FLAGS or not arg.startswith("-"):
            k += 1
        else:
            return WRITE, "ffprobe " + arg
    return READ, ""


def _mdls(args):
    """mdls prints metadata; -plist writes it to a file unless the file is `-`."""
    k = 0
    while k < len(args):
        arg = args[k]
        if arg in ("-name", "-nullMarker"):
            k += 2
        elif arg == "-plist":
            if args[k + 1 : k + 2] != ["-"]:
                return WRITE, "mdls -plist пишет файл"
            k += 2
        elif arg == "-raw" or not arg.startswith("-"):
            k += 1
        else:
            return WRITE, "mdls " + arg
    return READ, ""


def _base64(args):
    """base64 prints to stdout unless -o/--output (macOS) names a file."""
    for arg in args:
        name = arg.split("=", 1)[0]
        if name.startswith("--") and name != "--" and ("--output".startswith(name) or name.startswith("--output")):
            return WRITE, "base64 --output пишет файл"
        if not name.startswith("--") and name.startswith("-") and "o" in name[1:]:
            return WRITE, "base64 -o пишет файл"
    return READ, ""


def _sed_script_safe(script):
    pos = 0
    while pos < len(script):
        match = SED_SAFE_COMMAND_RE.match(script, pos)
        if not match or match.end() == pos:
            return False
        pos = match.end()
    return True


def _sed(args):
    scripts, positional, k = [], [], 0
    while k < len(args):
        arg = args[k]
        if arg in ("-e", "--expression") and k + 1 < len(args):
            scripts.append(args[k + 1])
            k += 2
            continue
        if arg.startswith("--expression="):
            scripts.append(arg.split("=", 1)[1])
        elif arg.startswith("-") and arg != "-":
            if arg not in SED_SAFE_FLAGS:
                return WRITE, "sed " + arg
        else:
            positional.append(arg)
        k += 1
    if not scripts:
        if not positional:
            return WRITE, "sed без программы"
        scripts.append(positional[0])
    for script in scripts:
        if not _sed_script_safe(script):
            return WRITE, "sed: программа не из читающих форм (p, q, d, =, s///)"
    return READ, ""


# Checked on the raw program text, string literals included.
AWK_RUNS_RE = re.compile(r"system\s*\(|getline\s*<|\|\s*getline|\|&|close\s*\(|@\s*(?:load|include)\b")
AWK_PRINT_TO_RE = re.compile(r"\b(?:print|printf)\b[^;}]*[>|]")
# After one of these a `/` can only start a regex: no operand stands before it.
AWK_OPERAND_NEXT = frozenset("{};(,!~&|=+-*%^<>?:")


def _awk_literal_end(program, i, close):
    """Index of the `close` quote or slash ending the literal opened at program[i];
    None for a line break, a bracket expression in a regex or no end."""
    j, n = i + 1, len(program)
    while j < n and program[j] != close:
        if program[j] == "\n" or (close == "/" and program[j] == "["):
            return None  # awks disagree on `/` inside [...] in a regex
        j += 2 if program[j] == "\\" else 1
    return j if j < n else None


def _awk_code(program):
    """The program with string and regex literals blanked, or None when unsure.

    WP-592 F11 (21.12): `{print $2 "|" $5}` was a write for the `|` inside a string.
    awk tells a regex `/…/` from a division by its grammar; here a `/` counts as a
    regex only where no operand can stand before it. Anywhere else (after `)`, a
    name, a number, `++`) the answer is None and the caller checks the raw text:
    a misplaced literal would hide a `print > file` written after it.
    """
    out, i, n, regex_ok = [], 0, len(program), True
    while i < n:
        ch = program[i]
        if ch in "\"/":
            if ch == "/" and not regex_ok:
                return None
            end = _awk_literal_end(program, i, ch)
            if end is None:
                return None
            out.append(" S " if ch == '"' else " R ")
            i, regex_ok = end + 1, False
        elif ch == "#":
            end = program.find("\n", i)
            i = n if end < 0 else end
        elif ch in " \t":
            out.append(ch)
            i += 1
        elif ch in "+-" and program[i + 1 : i + 2] == ch:
            out.append(ch * 2)
            i, regex_ok = i + 2, False  # x++ / 2 is a division
        else:
            out.append(ch)
            i, regex_ok = i + 1, ch in AWK_OPERAND_NEXT
    return "".join(out)


def _awk(args):
    for arg in args:
        if arg.startswith("-") and arg != "-":
            # -F and -v only: gawk's -f, -i, -l, -E load programs, -o, -p, -d write files.
            if arg.startswith(("-F", "-v")) or arg in ("--", "--version"):
                continue
            return WRITE, "awk " + arg
        code = _awk_code(arg)
        if AWK_RUNS_RE.search(arg) or AWK_PRINT_TO_RE.search(arg if code is None else code):
            return WRITE, "awk с записью или запуском"
    return READ, ""


def _expand_known(word):
    """Expand the protocol's own variables (${IWE_SCRIPTS:-$HOME/IWE/scripts} ...)."""
    home = os.path.expanduser("~")

    def repl(match):
        name, default = match.group(1), match.group(2)
        if name is None:
            return home
        value = os.environ.get(name)
        return value if value else _expand_known(default or "")

    previous = None
    while previous != word:
        previous, word = word, KNOWN_VAR_RE.sub(repl, word)
    return os.path.expanduser(word)


def _inside(path, root):
    root = os.path.realpath(root).rstrip("/")
    return path == root or path.startswith(root + "/")


def _check_script(script, cwd):
    """A .py/.sh file inside the IWE workspace or the current folder."""
    if not script.endswith(SCRIPT_EXTENSIONS) or "$" in script:
        return False
    real = os.path.realpath(os.path.join(cwd or "/", script))
    if real.startswith(("/dev/", "/proc/")):
        return False
    # A script written into the scratch area without a session (temp_path)
    # is not a check script even when it is in the current folder (WP-561 F103).
    if SCRATCH_RE.match(real):
        return False
    workspace = os.environ.get("IWE_WORKSPACE") or os.path.join(os.path.expanduser("~"), "IWE")
    roots = (workspace,) if cwd == UNKNOWN_CWD else (workspace, cwd)
    return any(_inside(real, root) for root in roots if root)


def _runs_session_close(args):
    """process-runner.py arguments: start quick-close, or a step of such a run."""
    return args[:2] == ["start", "quick-close"] or (
        len(args) > 1 and args[0] in CLOSE_RUN_STEPS and args[1].startswith("quick-close-"))


def _standard_runner(script, cwd):
    """scripts/process-runner.py inside the workspace: session copies live there too."""
    workspace = os.environ.get("IWE_WORKSPACE") or os.path.join(os.path.expanduser("~"), "IWE")
    real = os.path.realpath(os.path.join(cwd or "/", script))
    return _inside(real, workspace) and real.endswith("/scripts/process-runner.py") and not SCRATCH_RE.match(real)


def _published_by_close(args):
    """The first path a close run would commit besides the journal and WP cards, or ""."""
    for arg in args:
        if "{" not in arg:
            continue
        try:  # from the brace on: the value may be glued to its option ('--input={…}')
            for item in json.loads(arg[arg.index("{"):]).get("commits") or ():
                if not item["paths"] or "commit" in item or "hash" in item:
                    return "готовый коммит"
                repo = os.path.basename(item["repo"])
                for path in item["paths"]:
                    journal = repo == "MC-sessions" and (path == "00-index.md" or JOURNAL_FILE_RE.match(path))
                    card = repo == GOVERNANCE_REPO and path.startswith("inbox/") and card_target_wp("/" + path, "")
                    if ".." in path.split("/") or not (journal or card):
                        return path
        except (ValueError, KeyError, TypeError, AttributeError):
            return "список commits не разобран"
    return ""


def _script(script, args, cwd):
    """Kind of a script run by path; None when the word is not a path or a known script."""
    script = _expand_known(script)
    base = _basename(script)
    if base == "process-runner.py" and _runs_session_close(args) and _standard_runner(script, cwd):
        try:
            _check_session_ending(args)
        except NotAllowed as why:
            return WRITE, str(why)
        published = _published_by_close(args)
        if published:
            return WRITE, "закрытие публикует изменения: " + published
        return BOOKKEEPING, ""
    if base in WRITER_SCRIPTS:
        return WRITE, base
    if base in BOOKKEEPING_SCRIPTS:
        if not _trusted_script(script, cwd):
            return WRITE, "нужен точный путь к штатному скрипту " + base
        sub = args[0] if args else ""
        if base == "session-guard.sh" and sub in SESSION_GUARD_READS:
            return READ, ""
        allowed = BOOKKEEPING_SCRIPTS[base]
        if allowed is not None and sub not in allowed:
            return WRITE, base + " " + (sub or "без команды")
        if base == "session-guard.sh" and sub in SESSION_ENDINGS:
            try:
                _check_session_ending(args)
            except NotAllowed as why:
                return WRITE, str(why)
        return BOOKKEEPING, ""
    if "/" not in script:
        return None
    if _check_script(script, cwd):
        return READ, ""  # a check script: residual risk, see the module docstring
    return WRITE, "файл " + base + " — не программа проверки (.py/.sh в рабочей папке)"


def _interpreter(base, args, cwd):
    if base.startswith("python") and len(args) == 2 and args[0] == "-c" and args[1] in UUID_ONE_LINERS:
        return READ, ""
    flags = PYTHON_FLAGS if base.startswith("python") else SHELL_FLAGS
    k = 0
    while k < len(args) and args[k].startswith("-"):
        if not flags.match(args[k]):
            return WRITE, base + " " + args[k]
        k += 1
    if k >= len(args):
        return WRITE, base + " без пути к скрипту"
    script = args[k]
    return _script(script if "/" in script else "./" + script, args[k + 1 :], cwd)


# Readers whose arguments decide whether they only read.
ARGUMENT_CHECKERS = {
    "git": _git, "gh": _gh, "curl": _curl, "sed": _sed, "awk": _awk, "gawk": _awk,
    "sqlite3": _sqlite3, "ffprobe": _ffprobe, "mdls": _mdls, "base64": _base64,
}


def _split_assignments(words):
    """(names of the leading assignments, the command after them)."""
    k = 0
    while k < len(words) and ASSIGNMENT_RE.match(words[k]):
        k += 1
    return [w.split("=", 1)[0] for w in words[:k]], words[k:]


def _session_ending(command):
    """"guard" for session-guard.sh close|heal, "runner" for the close runner, run
    directly or through an interpreter; "" for anything else."""
    if command and INTERPRETER_RE.match(_basename(command[0])):
        command = command[1:]
        while command and command[0].startswith("-"):
            command = command[1:]
    base = _basename(_expand_known(command[0])) if len(command) > 1 else ""
    if base == "session-guard.sh" and command[1] in SESSION_ENDINGS:
        return "guard"
    return "runner" if base == "process-runner.py" and _runs_session_close(command[1:]) else ""


def _check_session_ending_chain(commands):
    """A variable set anywhere in the chain may reach the guard: an assignment on its
    own changes an already exported variable for every later command."""
    parts = [_split_assignments(_strip_reserved(words)) for words in commands]
    endings = {_session_ending(command) for _, command in parts} - {""}
    if endings:
        # Codex and Kimi name their session to the runner this way; it checks the owner.
        known = {"IWE_SESSION_ID"} if endings == {"runner"} else set()
        _check_session_ending_env({name for names, _ in parts for name in names} - known)


def _simple(words, cwd):
    k = 0
    while k < len(words) and ASSIGNMENT_RE.match(words[k]):
        if RISKY_ENV_RE.match(words[k]):
            return WRITE, "переменная " + words[k].split("=", 1)[0] + " меняет запускаемую программу"
        if ASSIGNED_CODE_RE.search(words[k].split("=", 1)[1]):
            return WRITE, "в значении переменной " + words[k].split("=", 1)[0] + " подстановка команды"
        k += 1
    if k == len(words):
        return READ, ""
    names = {w.split("=", 1)[0] for w in words[:k]}
    if names - DAY_CLOSE_START_ENV and any(_basename(_expand_known(w)) == "day-close-start.sh" for w in words[k:]):
        return WRITE, "переменная " + ", ".join(sorted(names - DAY_CLOSE_START_ENV)) + " меняет подготовку закрытия дня"
    command, args = words[k], words[k + 1 :]
    if "$" in command:
        return WRITE, "имя команды с подстановкой"
    if "/" in command:
        normalized = os.path.normpath(command)
        if os.path.dirname(normalized) in SYSTEM_BIN_DIRS:
            command = os.path.basename(normalized)  # /bin/../bin/rm is rm, not a check script
    base = _basename(command)
    if INTERPRETER_RE.match(base):
        return _interpreter(base, args, cwd)
    if "/" in command or base in BOOKKEEPING_SCRIPTS or base in WRITER_SCRIPTS:
        found = _script(command, args, cwd)
        if found:
            return found
    if base in ARG_CHECKED and any(_expands(a) for a in args):
        return WRITE, base + " с подстановкой в аргументах"
    if any(getattr(a, "braces", False) for a in args):
        return WRITE, base + " с раскрытием скобок {} в аргументах"
    if base == "tree" and any(a.startswith("-") and not a.startswith("--") and "o" in a[1:] for a in args):
        return WRITE, "tree -o пишет файл"
    if base == "xxd" and (any(a.startswith("-r") or a == "-revert" for a in args) or len(_xxd_files(args)) > 1):
        return WRITE, "xxd пишет файл"
    if not any(_expands(a) for a in args) and _help_only(base, args):
        return READ, ""
    if base == "command" and args[:1] in (["-v"], ["-V"]) and len(args) > 1:
        return READ, ""
    if base == "printenv" and args and not any(a.startswith("-") for a in args):
        return READ, ""  # named variables only: a bare printenv dumps every token
    if base == "set" and args and all(SET_OPTION_RE.match(a) for a in args):
        return READ, ""
    if base == "launchctl" and args[:1] and args[0] in LAUNCHCTL_READS:
        return READ, ""
    if base == "rg" and any(
        a.startswith("--") and any(_abbrev_of(a.split("=", 1)[0], opt) for opt in RG_EXEC_OPTIONS) for a in args
    ):
        return WRITE, "rg запускает программу"
    checker = ARGUMENT_CHECKERS.get(base)
    if checker:
        return checker(args)
    if base == "find":
        return (WRITE, "find с действием") if set(args) & FIND_WRITE_ACTIONS else (READ, "")
    if base == "sort":
        writes = any(
            (a.startswith("--") and _abbrev_of(a.split("=", 1)[0], "--output"))
            or (a.startswith("-") and not a.startswith("--") and "o" in a[1:])
            for a in args
        )
        return (WRITE, "sort -o") if writes else (READ, "")
    if base == "uniq":
        return (WRITE, "uniq в файл") if len(_uniq_files(args)) > 1 else (READ, "")
    if base == "file" and any(
            a == "--compile" or (a.startswith("-") and not a.startswith("--") and "C" in a[1:]) for a in args):
        return WRITE, "file -C записывает файл magic.mgc"
    if base in ("test", "[") and not _test_safe(base, args):
        # bash 5 evaluates an array subscript in `test -v 'x[$(cmd)]'`, and an
        # expansion can become that -v (Fable review 18.12).
        return WRITE, base + " с -v или с подстановкой вне проверки файла"
    if base == "printf" and args and _expands(args[0]):
        # Options come before the format: an expansion there can become -v.
        return WRITE, "printf с подстановкой вместо формата"
    if base == "printf" and any(a.startswith("-v") for a in args):
        return WRITE, "printf -v присваивает переменную"
    if base in PLAIN_READERS:
        return READ, ""
    return WRITE, "команда " + base + " не из списка чтения"


XXD_VALUE_OPTIONS = frozenset(("-c", "-g", "-l", "-o", "-s", "-n", "-cols", "-groupsize", "-len", "-seek", "-name"))


def _xxd_files(args):
    """Positional arguments of xxd; a second one is the output file."""
    files, k = [], 0
    while k < len(args):
        if args[k] in XXD_VALUE_OPTIONS:
            k += 2
            continue
        if args[k] == "-" or not args[k].startswith("-"):
            files.append(args[k])  # a bare "-" is stdin, still a positional
        k += 1
    return files


def _uniq_files(args):
    files, k = [], 0
    while k < len(args):
        if args[k] in ("-f", "-s", "-w", "--skip-fields", "--skip-chars", "--check-chars"):
            k += 2
            continue
        if not args[k].startswith("-"):
            files.append(args[k])
        k += 1
    return files


def classify_bash(command, cwd=""):
    if not (command or "").strip():
        return WRITE, "пустая команда"
    match = SUBSHELL_CD_RE.match(command)
    if match:  # the protocol's own form: (cd <repo> && bash <script> ...)
        folder = _expand_known(match.group(1).strip("'\""))
        if "$" in folder:
            return WRITE, "папка с неизвестной подстановкой"
        return classify_bash(match.group(2), os.path.join(cwd or os.getcwd(), folder))
    try:
        commands = split_simple_commands(command)
    except NotAllowed as why:
        return WRITE, "команда не разобрана (" + str(why) + "); разделите её"
    try:
        _check_session_ending_chain(commands)
    except NotAllowed as why:
        return WRITE, str(why)
    kind = READ
    cwd = cwd or os.getcwd()
    for words in commands:
        words = _strip_reserved(words)
        if not words or _loop_header(words):
            continue
        # WP-561 F103 (Fable reviews): `cd <dir> && bash x.sh` resolved x.sh
        # against the caller's folder. Follow a plain cd. A cd with a leading
        # assignment (CDPATH=…) or an unknown target leaves the folder unknown:
        # readers still read, but a script run by a relative path no longer
        # counts as a check script (it resolves outside every allowed root).
        rest = words
        while rest and ASSIGNMENT_RE.match(rest[0]):
            rest = rest[1:]
        if rest and _basename(rest[0]) == "cd":
            for assignment in words[: len(words) - len(rest)]:
                if RISKY_ENV_RE.match(assignment) or ASSIGNED_CODE_RE.search(assignment.split("=", 1)[1]):
                    return WRITE, "переменная " + assignment.split("=", 1)[0] + " перед cd"
            target = _expand_known(rest[1]) if len(rest) == 2 and rest is words else ""
            if not target or "$" in target or target in ("-", "--"):
                cwd = UNKNOWN_CWD
            else:
                cwd = os.path.join(cwd, target)
            continue
        part, why = _simple(words, cwd)
        if part == WRITE:
            return WRITE, why
        if part == BOOKKEEPING:
            kind = BOOKKEEPING
    return kind, ""


JOURNAL_FILE_RE = re.compile(r"^\d{4}-\d{2}/(?:[^/.][^/]*/)*[^/.][^/]*\.(?:md|txt|json|jsonl|yaml|yml)$")


# Claude Code's own per-user scratch area: /tmp/claude-<uid>/... (/private/tmp
# on macOS). Not the whole temp area and not $TMPDIR: test fixtures and copies
# of repositories live there (Fable review 05.12).
SCRATCH_RE = re.compile(r"^/(?:private/)?tmp/claude-\d+/", re.IGNORECASE)  # macOS disks ignore case
# Notes and reports only. No scripts and no formats programs read as
# configuration (json, yaml, ini): a scratch file must not be runnable or
# loadable without a session (final Fable review 06.12).
SCRATCH_EXTENSIONS = (".md", ".txt", ".log", ".csv")
# A folder no script lives in: set after a cd whose target cannot be known.
UNKNOWN_CWD = "/nonexistent-cd-target"


def _in_git_tree(real):
    folder = os.path.dirname(real)
    while folder and folder != "/":
        if os.path.exists(os.path.join(folder, ".git")):
            return True
        folder = os.path.dirname(folder)
    return False


def temp_path(path, cwd=""):
    """A scratch note of the agent: Claude Code's scratch area, outside any git tree.

    WP-561 F103: writing one is not a change of the workspace, so a reading
    conversation may do it without a session. Only note and report formats
    qualify, so the exemption never puts a script or a config file in place.
    """
    if not path:
        return False
    real = os.path.realpath(os.path.join(cwd or "/", os.path.expanduser(path)))
    # Notes and reports only (SCRATCH_EXTENSIONS); a .git component in any case
    # or a file inside a git tree is repository content, never a scratch note.
    return (
        bool(SCRATCH_RE.match(real))
        and real.lower().endswith(SCRATCH_EXTENSIONS)
        and ".git" not in real.lower().split("/")
        and not _in_git_tree(real)
    )


def journal_path(path, cwd=""):
    """A journal file: same allowlist as scripts/journal-publish.sh."""
    if not path:
        return False
    iwe_root = os.environ.get("IWE_ROOT") or os.path.join(os.path.expanduser("~"), "IWE")
    root = os.path.realpath(os.environ.get("IWE_SESSIONS_ROOT") or os.path.join(iwe_root, "MC-sessions"))
    full = os.path.join(cwd or "/", os.path.expanduser(path))
    if os.path.islink(full) or any(part in (".", "..") for part in path.split("/")):
        return False
    real = os.path.realpath(full)
    if not _inside(real, root) or real == root:
        return False
    return bool(JOURNAL_FILE_RE.match(os.path.relpath(real, root)))


UNKNOWN_TOOL = "неизвестный инструмент"


def classify(tool_name, tool_input, cwd="", named_wp=""):
    """named_wp ("WP-N"): edits of that WP's card and INBOX.md are inbox triage."""
    tool_input = tool_input or {}
    if tool_name in READ_TOOLS:
        return READ, ""
    if tool_name in EDIT_TOOLS:
        path = tool_input.get("file_path") or tool_input.get("notebook_path") or ""
        if named_wp and card_target_wp(path, cwd) == named_wp:
            return BOOKKEEPING, ""
        if journal_path(path, cwd):
            return BOOKKEEPING, ""
        if temp_path(path, cwd):
            return READ, ""
        return WRITE, tool_name
    if tool_name == "Bash":
        return classify_bash(tool_input.get("command") or "", cwd)
    return WRITE, tool_name or UNKNOWN_TOOL
