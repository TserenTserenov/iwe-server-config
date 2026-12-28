#!/usr/bin/env python3
"""Every check wired for Claude is wired for Codex and Kimi, or its absence is on record (WP-592 F13).

Reads the wiring from the repository: .claude/settings.json (Claude), .codex/hooks.json (Codex),
GUARDS in .codex/hooks/kimi_guard_adapter.py (Kimi). One connection is "event|program args|tool";
a Claude matcher is split into tools and each tool is translated into the agent's own one. Every
Claude connection must be, for each agent, exactly one of:
  wired      the same program with the same arguments on the same event and tool
  analog     another program of the agent does the job on a named tool (`analogs` in the records)
  exception  deliberately absent, with a reason and a condition for looking again (`exceptions`)
  debt       a gap known on the snapshot day and not yet judged by the pilot (`debt`)

Debt only shrinks: with --base-ref the debt of that git ref must contain the present one, key by
key, so an old gap cannot be swapped for a new one. The debt of the first snapshot must contain it
too: growth once merged is already in the target branch. A record that no longer matches a connection
is an error too. A Claude hook command of an unknown shape stops the check (exit 2): a program
that is not understood must not pass unseen. Not covered: settings.local.json and plugins of
Claude; hooks that live only in ~/.kimi-code/config.toml (`host_only` analogs are taken on
trust, only that the program exists is checked); the other paths of a rule to an agent -
instructions, skills, memory, hints. The shell grammar is not modelled: any word after an
operator counts as a command, so a branch that is never reached (true || bash x.sh), a pattern
of `case`, a comment, a heredoc body with an operator, an array (X=(x.sh)) and a word in [[ ]]
after && count as started.

Usage: agent-parity-wiring.py [--root DIR] [--base-ref REF [--snapshot REF]] [--print-debt]
Exit: 0 - fine, 1 - parity broken, 2 - the wiring or the records cannot be read
"""
import argparse
import ast
import datetime
import itertools
import json
import re
import shlex
import subprocess
import sys
from pathlib import Path

import yaml

AGENTS = ("codex", "kimi")
RECORDS = ".claude/agent-parity-exceptions.yaml"
ANY_TOOL = "*"
ANY_MCP_TOOL = "mcp__.*"
# Codex edits files with apply_patch; Kimi has one Edit tool. A tool that is not listed keeps its
# name. Codex reads files through the shell, but its adapter does not show a shell command to a
# guard as a Read call, so Read and Grep are not translated: a shell check is an analog there.
TOOL_OF_AGENT = {
    "codex": dict.fromkeys(("Write", "Edit", "MultiEdit", "NotebookEdit"), "apply_patch"),
    "kimi": {"MultiEdit": "Edit", "NotebookEdit": "Edit"},
}
# Codex runs a Claude guard through the adapter: "guard_adapter.py x.sh --agent codex --matcher M".
# Both options are the adapter's own; M is the set of Claude tools the guard is shown.
ADAPTER = "guard_adapter.py"
ADAPTER_OPTIONS = ("--agent", "--matcher")
# No "=": any form of assignment (X=/p/x.sh, X+=..., X[0]=...) is not a path to a program.
PROGRAM_RE = re.compile(r"(?:[^=]*/)?([\w-]+\.(?:sh|py))")
SHELL_OPERATOR_RE = re.compile(r"[();<>|&]+")
# Grammar of a Claude hook command: programs joined by operators, each maybe under a launcher.
ROOT_RE = re.compile(r"\$(?:CLAUDE_PROJECT_DIR|\{CLAUDE_PROJECT_DIR\}|HOME/IWE|\{HOME\}/IWE)(?=/|$)")
REDIRECT_RE = re.compile(r"(?<![^\s;&|()])(?:\d*|&)(?:>>|>&|>|<)\s*[^\s;&|()<>]+")
JOINING_RE = re.compile(r"[();|&]+")
# shlex drops the quotes, so a quoted operator would look like a real one, and a command named
# "A=1" like an assignment.
QUOTED_OPERATOR_RE = re.compile(r"""(['"])[();<>|&]+\1|\\[();<>|&]""")
QUOTED_ASSIGNMENT_RE = re.compile(r"""(?<![^\s;&|()])(?=[\w"'\\]*["'\\])[\w"'\\]*=""")
ASSIGNMENT_RE = re.compile(r"[A-Za-z_]\w*=.*", re.DOTALL)
SCRIPT_RE = re.compile(r".+/[\w.-]+\.(?:sh|py)")
LAUNCHERS = {"nohup", "python3", "bash"}
DEBT_SNAPSHOT = "2cfa86a5e1e8c4e455decc3d1b74c071dba520b8"
HELPERS = {"mkdir", "[", "exit", "true"}
ANALOG_FIELDS = {"event", "program", "tools", "by", "coverage", "note", "date"}
EXCEPTION_FIELDS = {"event", "program", "tools", "reason", "date", "agent_version", "mode", "retry_when"}


class Unreadable(Exception):
    """The wiring or the records have a shape this program does not understand."""


def shell_tokens(command):
    lexer = shlex.shlex(command, posix=True, punctuation_chars=True)
    lexer.whitespace_split = True
    lexer.commenters = ""
    try:
        return list(lexer)
    except ValueError as error:
        raise Unreadable(f"hook command cannot be parsed ({error}): {command[:80]}") from error


def program_name(words):
    """Path from the workspace root; a guard in .claude/hooks goes by its file name."""
    program, *arguments = [ROOT_RE.sub("<root>", word) for word in words]
    path = program.removeprefix("<root>/")
    if "/" in path:  # a file right in the root keeps the prefix, or it would pass for a guard
        program = path.removeprefix(".claude/hooks/")
    return " ".join([program, *arguments])


def claude_programs(command):
    """[(program, {})] of a Claude hook command; Unreadable for anything outside the grammar."""
    plain = REDIRECT_RE.sub(" ", command)
    if re.search(r"\$\(|`|\n", plain.replace("$(uname)", "")):
        raise Unreadable(f"command substitution or line break in hook command: {command[:80]}")
    segments = [[]]
    for token in shell_tokens(plain):
        if JOINING_RE.fullmatch(token):
            segments.append([])
        elif SHELL_OPERATOR_RE.fullmatch(token):
            raise Unreadable(f"unknown redirection {token!r} in hook command: {command[:80]}")
        else:
            segments[-1].append(token)
    names = [claude_program(words, command) for words in segments if words]
    if not any(names):
        raise Unreadable(f"no program found in hook command: {command[:80]}")
    return [(name, {}) for name in names if name]


def claude_program(words, command):
    """Program with its arguments started by one simple command, None for a shell helper."""
    settings = list(itertools.takewhile(ASSIGNMENT_RE.fullmatch, words))
    words = words[len(settings):]
    if words and words[0] in HELPERS:
        return None
    words = list(itertools.dropwhile(LAUNCHERS.__contains__, words))
    if not words or not SCRIPT_RE.fullmatch(words[0]):
        raise Unreadable(f"unknown program {' '.join(words[:1])!r} in hook command: {command[:80]}")
    return " ".join([*settings, program_name(words)])


def agent_programs(command):
    """[(program, options of the adapter)] started anywhere in a hook command of an agent.

    A program counts when it is the command itself, maybe under a launcher, or an argument of the
    adapter; a program that is only mentioned (test -f x.sh) does not. The adapter is the command
    or follows the code of a launcher (python3 -I -c CODE adapter)."""
    if QUOTED_OPERATOR_RE.search(command) or QUOTED_ASSIGNMENT_RE.search(command):
        raise Unreadable(f"quoted shell operator or assignment in hook command: {command[:80]}")
    found, words, by_adapter, place = [], None, False, "command"
    # The order matters: the arguments of a found program and the code after -c may look like
    # a program, so they are taken before the program is looked for.
    for token in shell_tokens(command):
        match = PROGRAM_RE.fullmatch(token)
        if SHELL_OPERATOR_RE.fullmatch(token):
            is_redirect = "<" in token or ">" in token
            words, by_adapter, place = None, False, "argument" if is_redirect else "command"
        elif words is not None:
            words.append(token)
        elif place == "code":
            place = "after code"
        elif place == "command" and ASSIGNMENT_RE.fullmatch(token):
            continue
        elif match and match.group(1) == ADAPTER and place in ("command", "launched", "after code"):
            by_adapter, place = True, "argument"
        elif match and (by_adapter or place in ("command", "launched")):
            words = [token]
            found.append((words, by_adapter))
        elif place == "launched" and token == "-c":
            place = "code"
        elif place in ("command", "launched") and token in LAUNCHERS:
            place = "launched"
        elif place == "launched" and token == "-I":
            continue
        else:
            place = "argument"
    if not found:
        raise Unreadable(f"no program found in hook command: {command[:80]}")
    return [split_adapter_options(words) if by_adapter else (program_name(words), {}) for words, by_adapter in found]


def split_adapter_options(words):
    options, own, rest = {}, [], iter(words)
    for word in rest:
        if word in ADAPTER_OPTIONS:
            options[word] = next(rest, "")
        else:
            own.append(word)
    if len(own) > 1:
        raise Unreadable(f"{ADAPTER} takes no arguments of the guard: {' '.join(own)}")
    return program_name(own), options


def hook_wiring(path, programs_of):
    """{(event, program, tool): Claude tools shown to the program, None for all} of a hooks file."""
    wiring = {}
    for event, groups in json.loads(path.read_text(encoding="utf-8"))["hooks"].items():
        for group in groups:
            tools = (group.get("matcher") or ANY_TOOL).split("|")
            for hook in group["hooks"]:
                if hook.get("type") != "command":
                    raise Unreadable(f"{path.name}: {event}: hook type {hook.get('type')!r}")
                if "args" in hook:
                    raise Unreadable(f"{path.name}: {event}: 'args' of a hook are not compared, put them in command")
                for program, options in programs_of(hook["command"]):
                    matcher = options.get("--matcher")
                    for tool in tools:
                        key = (event, program, tool)
                        before = wiring.get(key, set())
                        wiring[key] = before | set(matcher.split("|")) if matcher and before is not None else None
    if not wiring:
        raise Unreadable(f"{path.name}: no hooks")
    return wiring


def kimi_wiring(path):
    """GUARDS read as a literal: importing the adapter would run it.

    The literal is what runs only while nothing changes it, so one assignment and reads by key
    (GUARDS[tool]) are the only uses of the name allowed. Not seen: a change that does not name it
    (globals(), sys.modules, import *) and a binding without a plain name, such as def or except."""
    tree = ast.parse(path.read_text(encoding="utf-8"))
    nodes = list(ast.walk(tree))
    targets = [n.targets[0] for n in tree.body if isinstance(n, ast.Assign) and len(n.targets) == 1]
    values = [n.value for n in tree.body
              if isinstance(n, ast.Assign) and getattr(n.targets[0], "id", None) == "GUARDS"]
    if not values:
        raise Unreadable(f"{path.name}: GUARDS not found")
    allowed = {id(t) for t in targets} | {
        id(n.value) for n in nodes if isinstance(n, ast.Subscript) and isinstance(n.ctx, ast.Load)}
    other_uses = [n for n in nodes if isinstance(n, ast.Name) and n.id == "GUARDS" and id(n) not in allowed]
    imported = [n for n in nodes if isinstance(n, ast.alias) and "GUARDS" in (n.name, n.asname)]
    if len(values) > 1 or other_uses or imported:
        raise Unreadable(f"{path.name}: GUARDS may be assigned once and then only read by key")
    try:
        guards = ast.literal_eval(values[0])
        if not all(isinstance(names, tuple) for names in guards.values()):
            raise TypeError("a list could be changed in place")
        wiring = {("PreToolUse", guard, tool): None for tool, names in guards.items() for guard in names}
    except (ValueError, AttributeError, TypeError) as error:
        raise Unreadable(f"{path.name}: GUARDS is not a literal dict of tuples") from error
    if not wiring:
        raise Unreadable(f"{path.name}: GUARDS is empty")
    with_arguments = sorted(guard for _, guard, _ in wiring if " " in guard)
    if with_arguments:
        raise Unreadable(f"{path.name}: GUARDS takes file names only: {', '.join(with_arguments)}")
    return wiring


def runs_on(wiring, event, program, tool, claude_tool):
    """Whether the agent runs the program on its tool and shows it the Claude tool."""
    accepted = {tool, ANY_TOOL} | ({ANY_MCP_TOOL} if tool.startswith("mcp__") else set())
    found = [wiring[key] for key in ((event, program, name) for name in accepted) if key in wiring]
    return any(shown is None or claude_tool in shown for shown in found)


def is_wired(connection, agent, wiring):
    event, program, tool = connection
    return runs_on(wiring, event, program, TOOL_OF_AGENT[agent].get(tool, tool), tool)


def parse_records(text, origin):
    records = yaml.safe_load(text)
    if not isinstance(records, dict) or not {"analogs", "exceptions", "debt"} <= set(records):
        raise Unreadable(f"{origin}: needs analogs, exceptions and debt")
    for section in ("analogs", "exceptions", "debt"):
        if not isinstance(records[section], dict) or set(records[section]) != set(AGENTS):
            raise Unreadable(f"{origin}: {section} must have exactly {', '.join(AGENTS)}")
    return records


def debt_of(records, agent):
    """Debt is stored as {"event|program": [tools]}."""
    keys = set()
    for name, tools in (records["debt"][agent] or {}).items():
        event, _, program = name.partition("|")
        if not program or not isinstance(tools, list) or not tools:
            raise Unreadable(f"debt.{agent}: {name!r} must be 'event|program: [tools]'")
        keys.update((event, program, tool) for tool in tools)
    return keys


def show(connection):
    return "|".join(connection)


def named_connections(entry, where, required, claude, errors):
    """Claude connections named by an analog or an exception; none when a field is missing."""
    blank = sorted(field for field in required if not entry.get(field))
    if blank:
        errors.append(f"{where}: empty or missing {', '.join(blank)}")
        return set()
    if not isinstance(entry["date"], datetime.date):
        errors.append(f"{where}: date must be YYYY-MM-DD")
    named = {(entry["event"], entry["program"], tool) for tool in entry["tools"]}
    errors.extend(f"{where}: Claude has no such connection: {show(c)}" for c in sorted(named - claude))
    return named & claude


def host_only_errors(entry, agent, root):
    """The wiring on the machine is not visible here: only Kimi has such, and the program must exist."""
    if agent != "kimi":
        return ["host_only is for kimi, the hooks of codex are in the repository"]
    program = next(iter(entry["by"].split()), "")
    if program.startswith("/") or ".." in program or not PROGRAM_RE.fullmatch(program):
        return [f"{program} is not a .sh or .py path inside the repository"]
    if not any((root / folder / program).is_file() for folder in ("", ".claude/hooks", ".codex/hooks")):
        return [f"{program} is not in the repository"]
    return []


def analog_connections(entry, agent, claude, wiring, root, errors):
    """`tools` of an analog maps a Claude tool to the agent's tool on which `by` runs."""
    where = f"{agent}: analog {entry.get('event')}|{entry.get('program')}"
    found = named_connections(entry, where, ANALOG_FIELDS, claude, errors)
    if not found:
        return found
    if entry["coverage"] not in ("full", "partial"):
        errors.append(f"{where}: coverage is full or partial")
    if not isinstance(entry["tools"], dict):
        errors.append(f"{where}: tools must map a Claude tool to the agent's tool")
        return set()
    if entry.get("host_only"):
        errors.extend(f"{where}: {error}" for error in host_only_errors(entry, agent, root))
    else:
        errors.extend(f"{where}: {entry['by']} is not wired for the agent on {entry['event']}, {tool}"
                      for claude_tool, tool in entry["tools"].items()
                      if not runs_on(wiring, entry["event"], entry["by"], tool, claude_tool))
    return found


def exception_connections(entry, agent, claude, errors):
    where = f"{agent}: exception {entry.get('event')}|{entry.get('program')}"
    return named_connections(entry, where, EXCEPTION_FIELDS, claude, errors)


def check_agent(agent, claude, wiring, records, root, errors):
    """Append what is wrong for one agent; return its counts and unrecorded gaps."""
    wired = {c for c in claude if is_wired(c, agent, wiring)}
    recorded = {"analog": set(), "exception": set(), "debt": debt_of(records, agent)}
    for entry in records["analogs"][agent] or []:
        recorded["analog"] |= analog_connections(entry, agent, claude, wiring, root, errors)
    for entry in records["exceptions"][agent] or []:
        recorded["exception"] |= exception_connections(entry, agent, claude, errors)

    for connection in sorted(recorded["debt"] - claude):
        errors.append(f"{agent}: stale debt, Claude has no such connection: {show(connection)}")
    states = {"wired": wired, **recorded}
    for connection in sorted(claude):
        present = [state for state, members in states.items() if connection in members]
        if len(present) > 1:
            errors.append(f"{agent}: {show(connection)} is recorded twice: {', '.join(present)}")
    gaps = claude.difference(*states.values())
    for connection in sorted(gaps):
        errors.append(f"{agent}: no record for {show(connection)}: wire it, or add an analog or an exception")
    return {state: len(members & claude) for state, members in states.items()}, gaps | (recorded["debt"] & claude)


def base_records(root, ref):
    """Records at a git ref; without them there is nothing to compare the debt with."""
    def git(*args):
        return subprocess.run(["git", "-C", str(root), *args], capture_output=True, text=True)
    if git("rev-parse", "--verify", "--quiet", f"{ref}^{{commit}}").returncode:
        raise Unreadable(f"base ref {ref!r} not found")
    if not git("ls-tree", "--name-only", ref, "--", RECORDS).stdout.strip():
        raise Unreadable(f"{ref} has no {RECORDS}")
    shown = git("show", f"{ref}:{RECORDS}")
    if shown.returncode:
        raise Unreadable(f"cannot read {RECORDS} at {ref}: {shown.stderr.strip()}")
    return parse_records(shown.stdout, f"{RECORDS} at {ref}")


def debt_yaml(debt):
    grouped = {}
    for event, program, tool in sorted(debt):
        grouped.setdefault(f"{event}|{program}", []).append(tool)
    return grouped


def parse_args():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument("--base-ref", help="git ref whose debt must contain the present debt")
    parser.add_argument("--snapshot", default=DEBT_SNAPSHOT,
                        help="commit of the first debt, compared together with --base-ref")
    parser.add_argument("--print-debt", action="store_true",
                        help="print every gap without an analog or exception, as the debt section")
    return parser.parse_args()


def run(args):
    root = args.root.resolve()
    claude = set(hook_wiring(root / ".claude/settings.json", claude_programs))
    wiring = {"codex": hook_wiring(root / ".codex/hooks.json", agent_programs),
              "kimi": kimi_wiring(root / ".codex/hooks/kimi_guard_adapter.py")}
    records = parse_records((root / RECORDS).read_text(encoding="utf-8"), RECORDS)
    errors, counts, gaps = [], {}, {}
    for agent in AGENTS:
        counts[agent], gaps[agent] = check_agent(agent, claude, wiring[agent], records, root, errors)
    if args.print_debt:
        print(yaml.safe_dump({"debt": {a: debt_yaml(gaps[a]) for a in AGENTS}}, sort_keys=False, width=1000), end="")
        return 0
    for ref in () if args.base_ref is None else (args.base_ref, args.snapshot):
        base = base_records(root, ref)
        for agent in AGENTS:
            errors.extend(f"{agent}: debt may only shrink, new entry since {ref}: {show(c)}"
                          for c in sorted(debt_of(records, agent) - debt_of(base, agent)))
    print(f"Claude connections: {len(claude)}")
    for agent in AGENTS:
        print(f"  {agent}: " + ", ".join(f"{state} {n}" for state, n in counts[agent].items()))
        trusted = [e["program"] for e in records["analogs"][agent] or [] if e.get("host_only")]
        if trusted:
            print(f"  {agent}: on the machine only, not verified here: {', '.join(trusted)}")
    if errors:
        print(f"PARITY BROKEN: {len(errors)}", file=sys.stderr)
        for error in errors:
            print(f"  {error}", file=sys.stderr)
        return 1
    print("OK: every connection is wired or on record")
    return 0


def main():
    try:
        return run(parse_args())
    except (Unreadable, OSError, KeyError, TypeError, AttributeError,
            json.JSONDecodeError, SyntaxError, yaml.YAMLError) as error:
        print(f"CANNOT CHECK: {type(error).__name__}: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
