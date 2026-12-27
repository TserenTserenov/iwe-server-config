#!/usr/bin/env python3
"""Ritual and inbox admission for Codex and Kimi (WP-592 F6, pilot decision 08.12.2026).

Claude Code has ritual-hard-gate.sh and inbox-admission-gate.sh; both read the
Claude transcript, so they cannot run for Codex or Kimi. This check decides from
the agent's own open session semaphore instead and never reads a transcript:

  1. reads, opening steps, inbox triage and the session journal always pass
     (write_call.classify);
  2. a service semaphore of a known protocol (same closed list as
     session-open-gate.sh) passes: this conversation's own, or, when the
     protocol records no conversation id (Kimi week/month close, scheduled
     runs), one of this agent opened within 12 h;
  3. no semaphore of this conversation -> "open a session";
  4. ritual_verdict reminder/full -> an agreed Ritual recorded for this
     conversation and WP (declare-intent.sh --ritual, not older than 72 h);
     the record is the agent's word, the same limit as for Claude;
  5. the inbox -> inbox_admission.evaluate on this very semaphore and its copy;
     Codex and Kimi substantiate a deferral from their trusted pilot prompt records.

The conversation id comes only from the hook input (Codex: thread id, matched to
harness_session_id; Kimi: session_id, matched to kimi_conversation_id, which a
session opened with --kimi-call records).

Mode: by default the check only logs what it would deny. A file
.iwe-runtime/agent-admission-enforce-<agent> turns denial on for that agent
(pilot's word after a live probe); removing it turns it off.

CLI: agent_admission.py check --agent codex|kimi --root <workspace>
     stdin: the Claude-format PreToolUse call ({session_id, cwd, tool_name, tool_input}).
     stdout: {"outcome": allow|would_deny|deny|check_failed, "basis": ..., "message": ...}.
     Exit code 0 always; the caller turns only "deny" into a block.
"""
import argparse
import datetime as dt
import glob
import json
import os
import re
import signal
import sys
import time
import types

LIB_DIR = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, LIB_DIR)
import inbox_admission as ia  # noqa: E402
import write_call  # noqa: E402

AGENTS = {"codex": "harness_session_id", "kimi": "kimi_conversation_id"}
CONVERSATION_RE = re.compile(r"[A-Za-z0-9._-]{1,128}")
RITUAL_MAX_AGE = dt.timedelta(hours=72)
# One call of an adapter has 50 s for all guards, and the Codex adapter runs the
# check once per file of a patch. So: a short budget while only logging, and the
# inbox answer (allowed or failed, never a refusal) is reused for a minute.
BUDGET_SEC = {"observe": 5, "enforce": 15}
INBOX_REUSE_SEC = 60
# Closed list, as ALLOWED_HOUSEKEEPING_REASONS / SCHED_HOUSEKEEPING_REASON in
# session-open-gate.sh: an arbitrary --housekeeping reason switches nothing off.
PROTOCOL_REASON_RE = re.compile(r"day-open|day-close|week-close|month-close|update-delivery|sched-[A-Za-z0-9._-]+")
UNBOUND_MAX_AGE = dt.timedelta(hours=12)
WHY_WRITE_MAX = 100
ARGUMENT_MARK = "<аргумент>"
# Shapes of a reason word that are logged as is (see loggable_reason).
REASON_TEXT_RE = re.compile(
    r"\(?[А-Яа-яЁё]+[,.;:)]?"   # fixed Russian text of the reason
    r"|\(?[a-z][,)]"            # one-letter forms: (p, q, d,
    r"|[a-z]?[^\w\s]{1,8}"       # punctuation: {}, $(...), s///)
)
PROGRAM_RE = re.compile(r"[a-z0-9][a-z0-9._-]{0,31}[,;:)]?")  # rg, session-guard.sh
VARIABLE_RE = re.compile(r"[A-Z_][A-Z0-9_]{0,31}")  # IWE_ROOT, only after "переменная"
OPTION_NAME_RE = re.compile(r"[a-z0-9][a-z0-9-]{0,23}")
TOOL_NAME_RE = re.compile(r"[A-Za-z0-9_.-]{1,80}")  # Edit, mcp__server__tool
VARIABLE_WORDS = frozenset(("переменная", "переменной"))
HIDDEN_AFTER = frozenset(("файл",))  # the file a refused call runs: a path may carry data
GIT_COMMANDS = frozenset("""
    add am annotate apply archive backfill bisect blame branch bugreport bundle cat-file
    check-attr check-ignore check-mailmap check-ref-format checkout checkout-index cherry
    cherry-pick clean clone column commit commit-graph commit-tree config count-objects credential
    describe diagnose diff diff-files diff-index diff-pairs diff-tree difftool fast-export
    fast-import fetch fetch-pack filter-branch fmt-merge-msg for-each-ref for-each-repo
    format-patch fsck gc get-tar-commit-id grep hash-object help history hook imap-send index-pack init
    interpret-trailers last-modified lfs log ls-files ls-remote ls-tree mailinfo mailsplit
    maintenance merge merge-base merge-file merge-tree mergetool mktag mktree multi-pack-index mv
    name-rev notes pack-objects pack-refs patch-id prune pull push range-diff read-tree rebase
    reflog refs remote repack replace replay repo request-pull rerere reset restore rev-list
    rev-parse revert rm send-email shortlog show show-branch show-index show-ref sparse-checkout
    stage stash status stripspace submodule subtree switch symbolic-ref tag unpack-objects
    update-index update-ref var verify-commit verify-pack verify-tag version whatchanged worktree
    write-tree
""".split())  # git --list-cmds=main, 24.12.2026, without internal helpers
GH_COMMANDS = frozenset("""
    alias api attestation auth browse cache codespace completion config copilot extension gist
    gpg-key help issue label org pr project release repo ruleset run search secret ssh-key status
    variable version workflow
""".split())
GH_ACTIONS = frozenset("""
    add archive cancel checkout checks clone close comment create delete develop diff disable
    download edit enable fork get install list lock login logout merge pin ready refresh remove
    rename reopen rerun review set set-default setup-git status sync token transfer unarchive
    unlock unpin update-branch upgrade upload view watch
""".split())
# Words that may follow a program in a reason: git and gh subcommands, commands of
# the standard scripts that write_call allows by name.
SUBCOMMANDS = {
    "git": GIT_COMMANDS,
    "gh": GH_COMMANDS,
    **{name: allowed for name, allowed in write_call.BOOKKEEPING_SCRIPTS.items() if allowed},
}
SUBCOMMANDS["session-guard.sh"] = SUBCOMMANDS["session-guard.sh"] | write_call.SESSION_GUARD_READS | {
    "close", "status", "sweep", "list"}
SUBCOMMANDS["wp-inbox.sh"] = SUBCOMMANDS["wp-inbox.sh"] | {"add"}
# Fixed text write_call puts right after such a program instead of a subcommand.
FIXED_WORDS = frozenset(("(.py/.sh", "/dev/null));"))  # fixed text that is not Cyrillic
FIXED_TAILS = frozenset(("с подстановкой в аргументах", "без команды", "двойное отрицание параметра"))
NEXT_SUBCOMMANDS = {"gh": GH_ACTIONS}  # gh pr create: a second closed word
REQUEST_ID_COMMAND = "python3 -c 'import uuid; print(uuid.uuid4().hex)'"
ASSIGNMENT = r"[A-Za-z_][A-Za-z0-9_]*="
# Only an assignment the shell would apply (before a command, or after export/env),
# not the name merely mentioned in the arguments of a reading command.
IDENTITY_OVERRIDE_RE = re.compile(
    rf"(?:^|[;&|(\n]|\b(?:export|env)\s)\s*(?:{ASSIGNMENT}\S*\s+)*(?:CODEX_THREAD_ID|CLAUDE_CODE_SESSION_ID)=")
IDENTITY_SCRIPTS = ("session-guard.sh", "declare-intent.sh", "day-close-start.sh")
# Day Close started for another agent would register that agent's conversation as its owner.
DAY_CLOSE_START_AGENT_RE = re.compile(r"day-close-start\.sh\s+--agent\s+(\S+)")
# Quotes, backslashes and line continuations the shell drops before the script sees its arguments.
SHELL_QUOTING_RE = re.compile(r"\\\n|[\"'\\]")
# Kimi's receipt of --kimi-call is bound to the folder of the call, and the guard moves into the
# strategy repository before it checks the number: a plain `bash .../session-guard.sh open ...`
# (no cd, no IWE_SESSION_ID) opened a session in none of 27 attempts (WP-592 F18). The form below, with `cd` into
# that repository and IWE_SESSION_ID inline (--isolate needs it, Kimi has no native session id), is
# the one that opened sessions. The admission parser cannot read round brackets or backticks inside
# `(cd ... && ...)`, so the text of --task must have none (the note below says so).
OPEN_COMMAND = {
    "codex": 'bash "{root}/scripts/session-guard.sh" open --wp WP-N --agent codex --task "<задача>"',
    "kimi": "(cd {governance} && IWE_SESSION_ID=<номер запроса> bash {root}/scripts/session-guard.sh open "
            '--isolate --wp WP-N --agent kimi --task "<задача>" --kimi-call <тот же номер>)',
}
OPEN_NOTE = {
    "codex": "",
    "kimi": " Номер запроса подставь буквально в оба места. "
            "Текст задачи одной строкой без круглых скобок, обратных кавычек и $(...): иначе команда "
            "отклоняется без объяснения. Номер одноразовый: после любой неудачи возьми новый для "
            "--kimi-call, а IWE_SESSION_ID оставь прежним, если копия уже создана.",
}


def governance_dir(root):
    """The strategy repository of this workspace."""
    return os.path.join(root, os.environ.get("IWE_GOVERNANCE_REPO") or "DS-my-strategy")


def no_session_message(agent, root):
    """The refusal of a write without a session. For Kimi both commands stand at the end, each with
    nothing glued to it: a command copied together with a full stop or a semicolon is refused."""
    command = OPEN_COMMAND[agent].format(root=root, governance=governance_dir(root))
    guard = " Охранник напечатает, нужен ли Ритуал и есть ли новые письма."
    day_close = (f' Закрытие дня начинается без сессии РП: bash "{root}/scripts/day-close-start.sh" '
                 f"--agent {agent}, затем служебная отметка по её выводу.")
    if agent == "kimi":
        return ("Перед первым изменением открой сессию РП." + OPEN_NOTE[agent] + guard + day_close
                + " Шаг 1, номер запроса отдельным вызовом: " + REQUEST_ID_COMMAND
                + " Шаг 2, открытие отдельным вызовом ровно в этой форме: " + command)
    return "Перед первым изменением открой сессию РП одной командой: " + command + "." + guard + day_close


class BudgetExceeded(Exception):
    pass


class RecentFailure(Exception):
    """The inbox read failed less than a minute ago; not repeated."""


def agent_semaphores(sessions_dir, agent):
    """Line lists of all open semaphores of this agent."""
    found = []
    for path in sorted(glob.glob(os.path.join(sessions_dir, "*.open"))):
        try:
            with open(path, encoding="utf-8") as f:
                lines = f.read().splitlines()
        except (OSError, UnicodeError):
            continue
        if ia._field(lines, "agent").split("-")[0] == agent:
            found.append(lines)
    return found


def is_protocol(lines):
    return bool(PROTOCOL_REASON_RE.fullmatch(ia._field(lines, "housekeeping")))


def bound_semaphore(semaphores, agent, conversation, now):
    """(lines, kind): this conversation's newest WP semaphore ("wp"), else its
    protocol semaphore ("protocol"), else a recent protocol semaphore without
    any conversation id ("unbound_protocol"), else (None, "")."""
    # session-guard.sh writes a Kimi service mark's conversation as harness_session_id.
    own = [s for s in semaphores if ia._field(s, AGENTS[agent]) == conversation
           or (is_protocol(s) and ia._field(s, "harness_session_id") == conversation)]
    with_wp = [s for s in own if re.fullmatch(r"WP-\d+", ia._field(s, "wp"))]
    if with_wp:
        return max(with_wp, key=lambda s: ia._field(s, "opened_at") or ia._field(s, "created_at")), "wp"
    for lines in own:
        if is_protocol(lines):
            return lines, "protocol"
    oldest = (now - UNBOUND_MAX_AGE).strftime("%Y-%m-%dT%H:%M:%SZ")
    for lines in semaphores:
        unbound = not ia._field(lines, "harness_session_id") and not ia._field(lines, "kimi_conversation_id")
        if is_protocol(lines) and unbound and ia._field(lines, "created_at") >= oldest:
            return lines, "unbound_protocol"
    return None, ""


def stored_ritual(runtime_dir, conversation, wp, now):
    """True when this conversation recorded an agreed Ritual for this WP within 72 h."""
    path = os.path.join(runtime_dir, "intent-declarations", conversation + ".json")
    try:
        with open(path, encoding="utf-8") as f:
            record = json.load(f)
    except (OSError, UnicodeError, ValueError):
        return False
    if not isinstance(record, dict) or record.get("session_id") != conversation or record.get("intent") != wp:
        return False
    ritual = record.get("ritual")
    if not isinstance(ritual, dict) or not str(ritual.get("text") or "").strip():
        return False
    try:
        agreed = dt.datetime.strptime(str(ritual.get("agreed_at")), "%Y-%m-%dT%H:%M:%SZ")
    except ValueError:
        return False
    agreed = agreed.replace(tzinfo=dt.timezone.utc)
    return agreed <= now and now - agreed <= RITUAL_MAX_AGE


def inbox_verdict(root, runtime_dir, sessions_dir, conversation, wp, lines, blocked, *, agent):
    """inbox_admission.evaluate on the bound semaphore: {"decision", "basis", "message"}."""
    gov = governance_dir(root)
    copy = ia._field(lines, "governance_worktree") or ia._field(lines, "isolated_worktree")
    opts = types.SimpleNamespace(
        wp=wp, session=conversation, transcript=None, gov_repo=gov, root=root,
        runtime_dir=runtime_dir, sessions_dir=sessions_dir, blocked=blocked,
        inbox_script=os.path.join(root, "scripts", "wp-inbox.sh"),
        semaphore_lines=lines, copies=[copy] if copy else [],
        prompt_witness=agent in ("codex", "kimi"),
    )
    return ia.evaluate(opts, wp[3:])


def recent_inbox_verdict(root, runtime_dir, sessions_dir, conversation, wp, lines, blocked, *, agent):
    """inbox_verdict, reusing for a minute an answer that did not refuse."""
    path = os.path.join(runtime_dir, f"agent-admission-inbox-{conversation}-{wp}.json")
    try:
        with open(path, encoding="utf-8") as f:
            kept = json.load(f)
        if 0 <= time.time() - kept["at"] < INBOX_REUSE_SEC:  # a time from the future is not trusted
            if kept["failed"]:
                raise RecentFailure(kept["failed"])
            return {"decision": "allow"}
    except (OSError, ValueError, KeyError, TypeError):
        pass  # no usable recent answer: ask the server

    def keep(failed):
        ia.write_cache(path, json.dumps({"at": time.time(), "failed": failed}))

    try:
        verdict = inbox_verdict(root, runtime_dir, sessions_dir, conversation, wp, lines, blocked, agent=agent)
    except Exception as exc:
        keep(type(exc).__name__)
        raise
    # A deferral authorizes a particular mailbox snapshot. Check for urgent
    # arrivals on every write while that deferral is the basis for admission.
    if verdict.get("decision") == "allow" and verdict.get("basis") != "deferred_by_pilot":
        keep("")
    return verdict


def refusal(basis, message, wp=""):
    return {"outcome": "refuse", "basis": basis, "wp": wp, "message": message}


def decide(call, agent, root, now):
    """{"outcome": allow|refuse|check_failed, "basis": ..., "wp": ..., "message": ...}."""
    conversation = str(call.get("session_id") or "")
    if not CONVERSATION_RE.fullmatch(conversation):
        return {"outcome": "check_failed", "basis": "no_conversation_id"}
    runtime_dir = os.path.join(root, ".iwe-runtime")
    sessions_dir = os.path.join(runtime_dir, "sessions")
    lines, kind = bound_semaphore(agent_semaphores(sessions_dir, agent), agent, conversation, now)
    wp = ia._field(lines, "wp") if kind == "wp" else ""
    tool = call.get("tool_name") or ""
    tool_input = call.get("tool_input") if isinstance(call.get("tool_input"), dict) else {}
    command = str(tool_input.get("command") or "") if tool == "Bash" else ""
    if IDENTITY_OVERRIDE_RE.search(command) and any(name in command for name in IDENTITY_SCRIPTS):
        return refusal("identity_override", "Номер беседы задаёт программа агента: убери из команды "
                       "CODEX_THREAD_ID= и CLAUDE_CODE_SESSION_ID=.", wp)
    started_for = DAY_CLOSE_START_AGENT_RE.findall(SHELL_QUOTING_RE.sub("", command))
    if any(name != agent for name in started_for):
        return refusal("agent_mismatch", f"Закрытие дня начинается под своим именем: --agent {agent}.", wp)
    # REQUEST_ID_COMMAND and the other uuid one-liners are reads in write_call itself.
    call_kind, write_reason = write_call.classify(tool, tool_input, call.get("cwd") or "", wp)
    if call_kind != write_call.WRITE:
        return {"outcome": "allow", "basis": call_kind}
    result = admit_change(agent, root, now, conversation, tool, lines, kind, wp)
    if result["outcome"] == "refuse":
        result["why_write"] = loggable_reason(write_reason, tool)
    return result


def loggable_reason(reason, tool):
    """Why write_call took the call for a change, safe for the log (WP-592 F11, 24.12).

    For any tool but Bash the reason is the tool name (Edit, mcp__server__tool): kept
    if it has the shape of a name. For Bash, write_call builds the reason from fixed
    Russian text plus words of the command, and a command word may be a value (a
    header with a token, a URL with a password, a file name, a message text). A word
    is kept only where it cannot be a value: Cyrillic text and punctuation of the
    reason; the first Latin word (the program or script name); after git, gh and the
    standard scripts, words from the closed sets in SUBCOMMANDS and NEXT_SUBCOMMANDS
    (any other word there ends the reason) or one of FIXED_TAILS; variable names after
    "переменная". The file name between "файл" and the last dash is always hidden. Every other word becomes ARGUMENT_MARK;
    an option keeps only its name and ends the reason. The program name itself is
    not checked: a command whose first word is a secret would still log it.
    Single-dash options are cut to two characters (sqlite3 -cmd -> "sqlite3 -c"):
    a longer cut would let `curl -uPASSWORD` through.

    The weekly parity report groups refusals by this field, so false refusals of
    read-only commands show up without rebuilding commands from conversation logs.
    """
    reason = str(reason or "")
    if tool != "Bash":
        known = TOOL_NAME_RE.fullmatch(reason) or reason == write_call.UNKNOWN_TOOL
        return reason if known else ARGUMENT_MARK
    kept = []
    program = None
    expected = None  # closed set the next word must come from
    variables = False
    words = reason.split()
    hiding_file = False
    last_dash = max((i for i, w in enumerate(words) if w == "—"), default=-1)
    for index, word in enumerate(words):
        bare = word.rstrip(",;:)")
        if hiding_file:
            if index != last_dash:
                continue
            hiding_file = False
        if word.startswith("--"):
            option = word.split("=", 1)[0]
            kept.append(option if OPTION_NAME_RE.fullmatch(option[2:]) else ARGUMENT_MARK)
            break
        if word.startswith("-") and len(word) > 1:
            kept.append(word[:2])
            break
        if expected is not None:
            tail = " ".join(words[index:])
            if tail in FIXED_TAILS:
                kept.append(tail)
                break
            if bare not in expected:
                kept.append(ARGUMENT_MARK)
                break
            kept.append(word)
            expected = NEXT_SUBCOMMANDS.get(program) if expected is SUBCOMMANDS.get(program) else None
            continue
        if variables and VARIABLE_RE.fullmatch(bare):
            kept.append(word)
            continue
        variables = bare in VARIABLE_WORDS
        if kept and kept[-1] in HIDDEN_AFTER and last_dash > index:
            kept.append(ARGUMENT_MARK)
            hiding_file = True
            continue
        if REASON_TEXT_RE.fullmatch(word) or word in FIXED_WORDS:
            safe = True
        elif program is None and PROGRAM_RE.fullmatch(word):
            safe, program = True, bare
            expected = SUBCOMMANDS.get(bare)
        else:
            safe = False
        kept.append(word if safe else ARGUMENT_MARK)
    return " ".join(kept)[:WHY_WRITE_MAX]


def admit_change(agent, root, now, conversation, tool, lines, kind, wp):
    """Decision for a call that changes something: protocol mark, session, Ritual, inbox."""
    runtime_dir = os.path.join(root, ".iwe-runtime")
    sessions_dir = os.path.join(runtime_dir, "sessions")
    if kind in ("protocol", "unbound_protocol"):
        return {"outcome": "allow", "basis": kind}
    if lines is None:
        return refusal("no_session", no_session_message(agent, root))
    verdict = ia._field(lines, "ritual_verdict").split(" ")[0]
    if verdict in ("reminder", "full") and not stored_ritual(runtime_dir, conversation, wp, now):
        record = f"bash \"{root}/scripts/declare-intent.sh\" {wp} --ritual \"<что согласовано>\""
        if agent == "codex":
            record = "IWE_AGENT=codex " + record
        else:
            record += (f" --kimi-call <номер запроса> (номер: {REQUEST_ID_COMMAND}, "
                       "команду — отдельным вызовом Shell)")
        return refusal("ritual_" + verdict, f"Ритуал по {wp}: при открытии охранник решил «{verdict}». "
                       f"Покажи пилоту Ритуал и после его согласия запиши: {record}.", wp)
    try:
        inbox = recent_inbox_verdict(
            root, runtime_dir, sessions_dir, conversation, wp, lines, f"изменение ({tool})", agent=agent,
        )
    except Exception as exc:  # logged with its WP; never a stop
        return {"outcome": "check_failed", "basis": type(exc).__name__, "wp": wp}
    if inbox.get("decision") != "allow":
        message = (inbox.get("message") or "Почта РП не разобрана.").replace(
            "--agent claude-code", f"--agent {agent}")
        return refusal("inbox_" + str(inbox.get("basis")), message, wp)
    return {"outcome": "allow", "basis": "admitted_" + (verdict or "no_verdict"), "wp": wp}


def enforced(root, agent):
    return os.path.exists(os.path.join(root, ".iwe-runtime", f"agent-admission-enforce-{agent}"))


def log_line(root, entry):
    path = os.path.join(root, ".iwe-runtime", "agent-admission.log")
    try:
        with open(path, "a", encoding="utf-8") as f:
            f.write(json.dumps(entry, ensure_ascii=False) + "\n")
    except OSError as exc:
        print(f"[agent-admission] журнал {path} не записан: {exc}", file=sys.stderr)


def on_budget(_signum, _frame):
    raise BudgetExceeded("проверка не уложилась в отведённое время")


def program_of(call):
    """Program of a shell command, for reading the log; values and arguments may carry secrets."""
    tool_input = call.get("tool_input")
    command = tool_input.get("command") if isinstance(tool_input, dict) else None
    words = [word for word in str(command or "").split() if not re.match(ASSIGNMENT, word)]
    return os.path.basename(words[0])[:40] if words else ""


def cmd_check(agent, root, raw):
    started = dt.datetime.now(dt.timezone.utc)
    call = {}
    signal.signal(signal.SIGALRM, on_budget)
    signal.alarm(BUDGET_SEC["enforce" if enforced(root, agent) else "observe"])
    try:
        call = json.loads(raw)
        if not isinstance(call, dict):
            raise ValueError("вход не объект JSON")
        result = decide(call, agent, root, started)
    except Exception as exc:  # the check must never stop work by its own failure
        result = {"outcome": "check_failed", "basis": type(exc).__name__, "message": str(exc)[:300]}
    finally:
        signal.alarm(0)
    if result["outcome"] == "refuse":
        result["outcome"] = "deny" if enforced(root, agent) else "would_deny"
    if result["outcome"] != "allow" or result["basis"] not in (write_call.READ, write_call.BOOKKEEPING):
        log_line(root, {
            "ts": started.strftime("%Y-%m-%dT%H:%M:%SZ"), "agent": agent,
            "conversation": str(call.get("session_id") or ""), "tool": call.get("tool_name"), "program": program_of(call),
            "outcome": result["outcome"], "basis": result["basis"], "wp": result.get("wp", ""),
            **({"why_write": result["why_write"]} if "why_write" in result else {}),
            "ms": int((dt.datetime.now(dt.timezone.utc) - started).total_seconds() * 1000),
        })
    return result


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    sub = parser.add_subparsers(dest="command", required=True)
    check = sub.add_parser("check")
    check.add_argument("--agent", required=True, choices=sorted(AGENTS))
    check.add_argument("--root", required=True)
    opts = parser.parse_args(argv)
    result = cmd_check(opts.agent, os.path.realpath(opts.root), sys.stdin.read())
    sys.stdout.write(json.dumps(result, ensure_ascii=False) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
