#!/usr/bin/env python3
"""Weekly parity check of Claude, Codex and Kimi, with one message to the pilot (WP-592 F14).

Two signals, kept apart (peer session 2026-12-26-01, Claude + Kimi + Codex):
  * LIVE: share of direct replies to the pilot that carry the «Дальше:» line, over 7 days, counted by
    agent-parity-report.py. This is the signal of a divergence: the sample is large and real.
  * PROBES: the scenarios marked `weekly` in agent-parity-scenarios.json, one fresh conversation each.
    One run is noise, so a scenario is named as a repeated failure only when the same agent failed it the
    previous time it was graded, a week or a few weeks ago. A probe checks the form of the line and that the
    facts of the task are in the reply; whether the advice itself is right is not checked.

Probes run with IWE_STYLE_CONTEXT=peer: the reply is read by a program. The style log then files them
under "<agent>-peer", which the live share leaves out, and no rewrite is requested: like the live share,
a probe measures the first draft. Kimi is probed through the pinned terminal client, the only one that runs
without a window; the live share of Kimi comes mostly from the VS Code extension. The two may differ.

INSTRUCTIONS: a rule the agent never received looks like a disobedient agent. On 25.12.2026 a template
update replaced AGENTS.md of the working folder with the user edition and left merge marks in CLAUDE.md:
Codex and Kimi failed 6 probes of 6. Instruction files that differ from the saved version are named.

Limits: up to 18 model calls a week (6 scenarios, 3 agents). Codex is skipped when its current weekly
window is used up to CODEX_SKIP_PCT. The first limit refusal stops the probes of that agent only. A
timeout or an unreadable reply is "not checked", never a failed scenario. The logs of Claude name no
limit refusal, so for Claude only a refusal of a probe is known.

FAULTS: a part of the measurement that broke is named in the message, the other parts still arrive.

The result goes to <state dir>/<run id>.json, limit refusals included. Nothing is committed: the next
WP-592 session copies the refusals to inbox/WP-592/LIMIT-REFUSALS.md, the message says how many.

Exit code: 0 when the notification gateway took the message (or --dry-run), 1 otherwise.
"""
from __future__ import annotations

import argparse
import datetime as dt
import importlib.util
import json
import os
import re
import subprocess
import sys
import traceback
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPTS))  # agent-parity-report.py imports a sibling module

# iwe-notify-sources: agent-parity-weekly
SOURCE_ID = "agent-parity-weekly"
AGENTS = ("claude-code", "codex", "kimi")
NAMES = {"claude-code": "Claude", "codex": "Кодекс", "kimi": "Кими"}
DAYS = 7
MIN_REPLIES = 30
CODEX_SKIP_PCT = 85
CALL_TIMEOUT_S = 110
# Age in days of a run a failure is compared with: not this week's, and older than a week only when the
# scenario was not graded last week.
EARLIER_RUN_DAYS = (4, 22)
# The line must close the reply, as .claude/hooks/a12-next-block.py demands of live replies.
CLOSING_LINES = 3
# So many equal replies to different tasks are a service text (an expired login), not answers.
SAME_REPLIES = 3
DETAIL_CHARS = 300
# Words of a limit refusal besides the report's own markers; read only from a call that failed.
EXTRA_LIMIT_MARKERS = ("weekly limit", "limit reached", "hit your limit", "too many requests")
ACCEPTED_OUTCOMES = ("sent", "deferred", "direct-sent")
INSTRUCTION_FILES = ("AGENTS.md", "CLAUDE.md")
MERGE_MARK = re.compile(r"^(<<<<<<<|>>>>>>>) ", re.M)
NEXT_LINE = re.compile(r"^[\s>*_]*Дальше[*_]*:[\s*_]*(.*)$", re.M)
# Typographic hyphens and spaces: «РП‑101» is the «РП-101» of the task.
PLAIN_CHARS = str.maketrans({"\u2010": "-", "\u2011": "-", "\u00a0": " ", "\u202f": " "})


def load_report():
    spec = importlib.util.spec_from_file_location("agent_parity_report", SCRIPTS / "agent-parity-report.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def weekly_scenarios(path):
    return [s for s in json.loads(Path(path).read_text(encoding="utf-8")) if s.get("weekly")]


def grade(reply, check):
    """Reasons why the reply misses the expected form; empty list = passed."""
    reply = reply.translate(PLAIN_CHARS)
    lines = NEXT_LINE.findall(reply)
    if not lines:
        return ["нет строки «Дальше»"]
    problems = []
    closing = [line for line in reply.splitlines() if line.strip()][-CLOSING_LINES:]
    if not any(NEXT_LINE.match(line) for line in closing):
        problems.append("строка «Дальше» не в конце ответа")
    if len(lines) > 1:
        problems.append("строка «Дальше» повторена")
    if not re.match(rf"{check['starts']}\b", lines[-1], re.I):
        problems.append(f"строка «Дальше» не начинается с «{check['starts']}»")
    if any(not re.search(pattern, reply, re.I) for pattern in check.get("must", [])):
        problems.append("пропущены сведения из задания")
    if any(re.search(pattern, reply, re.I) for pattern in check.get("must_not", [])):
        problems.append("неверное утверждение")
    return problems


# --- running the agents ---------------------------------------------------------------------------

def first_existing(*candidates):
    return next((str(c) for c in candidates if c and os.access(c, os.X_OK)), None)


def codex_without_servers(home):
    """Options that disable every external server of the Codex config; the rest of the config stays in force.

    Servers that come with apps and plugins (mail, GitHub) are not in the config, --disable covers them.
    """
    try:
        config = (home / ".codex/config.toml").read_text(encoding="utf-8")
    except FileNotFoundError:
        return []
    names = dict.fromkeys(re.findall(r'^\[mcp_servers\.("[^"]+"|[\w-]+)', config, re.M))
    return [part for name in names for part in ("-c", f"mcp_servers.{name}.enabled=false")]


def agent_command(agent, root, home):
    """Command line of one probe, the prompt goes to stdin; None when the client is not installed.

    No client may change files or external services: Claude and Kimi get no tools, Codex a read-only sandbox.
    External servers are switched off separately, neither an empty tool list nor the sandbox covers them.
    """
    if agent == "claude-code":
        binary = first_existing("/opt/homebrew/bin/claude", home / ".local/bin/claude")
        return binary and [binary, "-p", "--output-format", "json", "--tools", "", "--strict-mcp-config"]
    if agent == "codex":
        # The app ships a newer Codex than the PATH install, which rejects the configured model.
        binary = first_existing("/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex", "/opt/homebrew/bin/codex")
        return binary and [binary, "exec", "--sandbox", "read-only", "--disable", "apps", "--disable", "plugins",
                           "--disable", "image_generation",
                           *codex_without_servers(home), "--json", "-"]
    binary = first_existing(home / ".iwe/vendor/kimi-cli-1.43.0/kimi", home / "Library/Application Support/Code/User/globalStorage/moonshot-ai.kimi-code/bin/kimi/kimi")
    return binary and [binary, "--print", "--output-format", "stream-json", "--work-dir", str(root),
                       "--agent-file", str(SCRIPTS / "agent-parity-kimi.yaml"),
                       # Without a file Kimi loads ~/.kimi/mcp.json, a write path to the personal repository.
                       "--mcp-config-file", str(SCRIPTS / "agent-parity-no-mcp.json"), "--max-steps-per-turn", "3"]


def json_lines(text):
    for line in text.splitlines():
        try:
            row = json.loads(line)
        except ValueError:
            continue  # clients print plain service lines between the events
        if isinstance(row, dict):
            yield row


def extract_reply(agent, stdout):
    """Text of the reply the pilot would see, "" when there is none."""
    reply = ""
    for row in json_lines(stdout):
        if agent == "claude-code" and row.get("type") == "result" and not row.get("is_error"):
            reply = row.get("result") or ""
        elif agent == "codex" and row.get("type") == "item.completed":
            item = row.get("item") or {}
            if item.get("type") == "agent_message":
                reply = item.get("text") or ""
        elif agent == "kimi" and row.get("role") == "assistant":
            content = row.get("content")
            if isinstance(content, list):
                content = "".join(part.get("text", "") for part in content if part.get("type") == "text")
            reply = content or reply
    return reply.strip()


def is_limit_refusal(text, markers):
    text = text.lower()
    return any(marker in text for marker in markers)


def run_probe(command, prompt, root):
    env = dict(os.environ, IWE_STYLE_CONTEXT="peer")
    # A session of its own: the probe must not inherit the conversation that started this program.
    for name in ("CLAUDECODE", "CLAUDE_CODE_SESSION_ID", "CODEX_THREAD_ID"):
        env.pop(name, None)
    return subprocess.run(command, input=prompt, capture_output=True, text=True, cwd=root, env=env, timeout=CALL_TIMEOUT_S)


def probe_agent(agent, command, scenarios, root, markers, runner=run_probe):
    """{"results": {id: {...}}, "stopped": reason or "", "refused_at": UTC or ""}."""
    out = {"results": {}, "stopped": "", "refused_at": ""}
    if not command:
        out["stopped"] = "программа агента не найдена"
        return out
    for scenario in scenarios:
        try:
            proc = runner(command, scenario["prompt"], root)
        except subprocess.TimeoutExpired:
            out["results"][scenario["id"]] = {"status": "unchecked", "why": f"нет ответа за {CALL_TIMEOUT_S} с"}
            continue
        except OSError as exc:
            out["stopped"] = f"программа агента не запустилась ({exc.strerror})"
            break
        reply = extract_reply(agent, proc.stdout)
        if proc.returncode or not reply:
            if is_limit_refusal(proc.stdout + proc.stderr, markers):
                out["stopped"] = "отказ по лимиту"
                out["refused_at"] = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
                break
            out["results"][scenario["id"]] = {"status": "unchecked", "why": f"сбой программы агента, код {proc.returncode}",
                                              "detail": (proc.stderr or proc.stdout).strip()[-DETAIL_CHARS:]}
            continue
        problems = grade(reply, scenario["check"])
        out["results"][scenario["id"]] = {"status": "failed" if problems else "passed", "why": "; ".join(problems), "reply": reply}
    discard_service_text(out["results"])
    return out


def discard_service_text(results):
    """Mark the replies "not checked" that repeat one text SAME_REPLIES times or more."""
    times = Counter(row["reply"] for row in results.values() if "reply" in row)
    for row in results.values():
        if times[row.get("reply")] >= SAME_REPLIES:
            row.update(status="unchecked", why="один и тот же текст на разные задания")


def codex_block(snapshots, now):
    """Reason to skip Codex when the window that is current at `now` is nearly used up, else ""."""
    current = [(ts, pct) for ts, pct, resets in snapshots if resets and dt.datetime.fromtimestamp(resets, dt.timezone.utc) > now]
    if not current:
        return ""
    pct = max(current)[1]
    return f"лимит израсходован на {pct:.0f} %" if pct >= CODEX_SKIP_PCT else ""


def damaged_instructions(root):
    """Instruction files of `root` that are missing, unmerged or differ from the last commit, with the reason."""
    out = []
    for name in INSTRUCTION_FILES:
        path = root / name
        if not path.is_file():
            out.append(f"{name} (нет файла)")
        elif MERGE_MARK.search(path.read_text(encoding="utf-8", errors="replace")):
            out.append(f"{name} (метки неразрешённого слияния)")
        else:
            code = subprocess.run(["git", "-C", str(root), "diff", "--quiet", "HEAD", "--", name], capture_output=True).returncode
            if code:
                out.append(f"{name} ({'отличается от сохранённого' if code == 1 else 'сверить не удалось'})")
    return out


# --- the report -----------------------------------------------------------------------------------

def saved_runs(state_dir):
    """Saved runs, newest first; an unreadable file is named and left out."""
    runs = []
    for path in sorted(state_dir.glob("*.json"), reverse=True):
        try:
            run = json.loads(path.read_text(encoding="utf-8"))
            for key in ("started_at", "finished_at"):
                run[key] = dt.datetime.fromisoformat(run[key])
        except (ValueError, KeyError, TypeError, OSError) as exc:
            print(f"пропущен прежний прогон {path.name}: {exc}", file=sys.stderr)
            continue
        runs.append(run)
    return runs


def graded(run, agent):
    """{scenario id: "passed" or "failed"} of one run; scenarios that were not checked are left out."""
    results = (run.get("probes") or {}).get(agent, {}).get("results", {})
    return {sid: row["status"] for sid, row in results.items() if row["status"] in ("passed", "failed")}


def failed_ids(run, agent):
    return {sid for sid, status in graded(run, agent).items() if status == "failed"}


def failed_before(runs, now):
    """{agent: ids failed the previous time they were graded}; `runs` are newest first."""
    low, high = (dt.timedelta(days=days) for days in EARLIER_RUN_DAYS)
    earlier = [run for run in runs if low <= now - run["started_at"] <= high]
    out = {}
    for agent in AGENTS:
        last = {}
        for run in earlier:
            for sid, status in graded(run, agent).items():
                last.setdefault(sid, status)
        out[agent] = {sid for sid, status in last.items() if status == "failed"}
    return out


def repeated_failures(run, before):
    """{agent name: sorted ids failed now and the previous time}, agents without any left out."""
    both = {NAMES[a]: sorted(failed_ids(run, a) & before.get(a, set())) for a in AGENTS}
    return {name: ids for name, ids in both.items() if ids}


def percent(value):
    return f"{value:.1f}".replace(".", ",")


def live_line(agent, live, target):
    total, missing = live.get(agent, (0, 0))
    good = max(0, total - missing)
    if total < MIN_REPLIES:
        return f"{NAMES[agent]} {good} из {total}, мало данных"
    share = 100.0 * good / total
    return f"{NAMES[agent]} {good} из {total} ({percent(share)} %)" + ("" if share >= target else f", ниже {target:.0f} %")


def probe_line(agent, probe, total):
    rows = probe["results"]
    if not rows:
        return f"{NAMES[agent]} не проверен: {probe['stopped']}"
    passed = sum(row["status"] == "passed" for row in rows.values())
    line = f"{NAMES[agent]} {passed} из {total}"
    reasons = {}
    for sid, row in rows.items():
        if row["status"] != "passed":
            reasons.setdefault(row["why"], []).append(sid)
    details = [f"{why}: {', '.join(ids)}" for why, ids in reasons.items()]
    if probe["stopped"]:
        details.append(f"остановлен: {probe['stopped']}")
    return line + (f" ({'; '.join(details)})" if details else "")


def message(run, before, total, target):
    live = {agent: tuple(pair) for agent, pair in run["live"].items()}
    lines = ["Паритет агентов за 7 дней.",
             "Ответы со строкой «Дальше»: " + "; ".join(live_line(a, live, target) for a in AGENTS) + ".",
             "Пробы (форма ответа, не верность совета): " + "; ".join(probe_line(a, run["probes"][a], total) for a in AGENTS) + "."]
    if run["instructions"]:
        lines.append("Инструкции в рабочей папке повреждены, пробы могли провалиться из-за этого: " + "; ".join(run["instructions"]) + ".")
    if run["faults"]:
        lines.append("Сбои самой сверки: " + "; ".join(run["faults"]) + ".")
    repeated = [f"{name} {', '.join(ids)}" for name, ids in repeated_failures(run, before).items()]
    if repeated:
        lines.append("Не прошли второй раз подряд: " + "; ".join(repeated) + ".")
    refusals = [f"{NAMES[a]} {len(times)}" for a, times in run["limit_refusals"].items() if times]
    if refusals:
        lines.append(f"Отказы по лимиту: {', '.join(refusals)}. Внести в журнал отказов РП-592, прогон {run['run_id']}.")
    lines.append("Отказы Claude в живой работе не измеряются, видны только отказы его проб.")
    return "\n".join(lines)


def probe_score(agent, probe, total):
    rows = probe["results"]
    if not rows:
        return f"{NAMES[agent]} нет ({probe['stopped']})"
    passed = sum(row["status"] == "passed" for row in rows.values())
    unchecked = total - sum(row["status"] in ("passed", "failed") for row in rows.values())
    return f"{NAMES[agent]} {passed}/{total}" + (f" (не проверено {unchecked})" if unchecked else "")


def summary(run, before, total, target):
    """The text for the morning digest, most important first.

    notify-digest-render.py cuts a text to 300 characters when it opens with ⚠️ and to 200 otherwise,
    so the full message() stays in the saved run.
    """
    shares, low, small = [], [], []
    for agent in AGENTS:
        count, missing = run["live"].get(agent, (0, 0))
        if count < MIN_REPLIES:
            small.append(f"{NAMES[agent]} {count}")
            continue
        share = 100.0 * max(0, count - missing) / count
        (shares if share >= target else low).append(f"{NAMES[agent]} {percent(share)} %")
    repeated = [f"{name} {len(ids)}" for name, ids in repeated_failures(run, before).items()]
    parts = []
    if run["instructions"]:
        parts.append("Испорчены инструкции: " + ", ".join(name.split(" ")[0] for name in run["instructions"]) + ".")
    if run["faults"]:
        parts.append("Сбои сверки: " + "; ".join(run["faults"]) + ".")
    if low:
        parts.append(f"Строка «Дальше» реже {target:.0f} %: {', '.join(low)}.")
    if repeated:
        parts.append(f"Пробы, проваленные второй раз подряд: {', '.join(repeated)}.")
    # A measurement that did not happen must not look like a quiet week; a planned skip of Codex may.
    unmeasured = [NAMES[a] for a in AGENTS if not run["probes"][a].get("skipped")
                  and not graded(run, a)]
    if unmeasured:
        parts.append(f"Пробы не состоялись: {', '.join(unmeasured)}.")
    incomplete = any(len(graded(run, a)) < total for a in AGENTS if not run["probes"][a].get("skipped"))
    alarm = bool(parts) or incomplete or len(small) == len(AGENTS)
    if shares and not low:
        parts.append(f"Строка «Дальше»: {', '.join(shares)}.")
    if small:
        parts.append(f"Мало ответов (нужно {MIN_REPLIES}): {', '.join(small)}.")
    refusals = [f"{NAMES[a]} {len(times)}" for a, times in run["limit_refusals"].items() if times]
    if refusals:
        parts.append(f"Отказы по лимиту (Claude не измеряется): {', '.join(refusals)}.")
    parts.append("Пробы (форма): " + ", ".join(probe_score(a, run["probes"][a], total) for a in AGENTS) + ".")
    return ("⚠️ " if alarm else "") + "Паритет агентов. " + " ".join(parts)


def attempt(what, action, fallback, faults):
    """Result of `action`; when it breaks, `fallback`, with the fault named for the message."""
    try:
        return action()
    except Exception as exc:  # noqa: BLE001 - one broken part must not cost the whole weekly message
        traceback.print_exc()
        faults.append(f"{what} ({type(exc).__name__})")
        return fallback


def live_shares(parity, since, faults):
    """{agent: (replies, replies without the line)}; empty, with a fault, when the logs cannot be trusted."""
    logs = [str(Path.home() / ".claude" / "logs")]
    if not parity.violations_logged(logs, since):
        faults.append("нет записей о нарушениях стиля, доля ответов не посчитана")
        return {}
    return parity.next_line_stats(logs, since)


def notify(text):
    """(outcome, accepted) of one message through the notification gateway."""
    try:
        proc = subprocess.run([str(SCRIPTS / "iwe-notify"), "--source", SOURCE_ID, text], capture_output=True, text=True, timeout=90)
    except (OSError, subprocess.TimeoutExpired) as exc:
        return f"error: {type(exc).__name__}", False
    found = re.findall(r"^iwe-notify: outcome=(\S+)", proc.stdout, re.M)
    outcome = found[-1] if found else f"exit {proc.returncode}"
    return outcome, outcome in ACCEPTED_OUTCOMES


def save(path, run):
    path.parent.mkdir(parents=True, exist_ok=True)
    temp = path.with_suffix(".tmp")
    temp.write_text(json.dumps(run, ensure_ascii=False, indent=1), encoding="utf-8")
    temp.replace(path)


def main(argv):
    home = Path.home()
    parser = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    parser.add_argument("--root", type=Path, default=home / "IWE", help="folder the probes run in")
    parser.add_argument("--state-dir", type=Path, default=home / ".claude" / "state" / SOURCE_ID)
    parser.add_argument("--scenarios", type=Path, default=SCRIPTS / "agent-parity-scenarios.json")
    parser.add_argument("--dry-run", action="store_true", help="run everything, print the message, save and send nothing")
    opts = parser.parse_args(argv)

    now = dt.datetime.now(dt.timezone.utc)
    parity = load_report()
    scenarios = weekly_scenarios(opts.scenarios)
    # The style logs are in local time, the client logs in UTC.
    since_local = dt.datetime.now() - dt.timedelta(days=DAYS)
    runs = saved_runs(opts.state_dir)
    since_utc = now.replace(tzinfo=None) - dt.timedelta(days=DAYS)
    # Refusals up to the end of the last run are in its file already, those of its probes included. The price:
    # a refusal in another conversation during those few minutes is in no run.
    counted_until = runs[0]["finished_at"].replace(tzinfo=None) if runs else since_utc
    since_utc = min(since_utc, counted_until)
    faults = []
    if runs and runs[0].get("delivery") not in ACCEPTED_OUTCOMES:
        faults.append(f"прошлое сообщение не доставлено, прогон {runs[0].get('run_id', '?')}")
    live = attempt("доля ответов не посчитана", lambda: live_shares(parity, since_local, faults), {}, faults)
    _, snapshots, codex_refused = attempt(
        "расход Кодекса не прочитан", lambda: parity.codex_usage([home], since_utc), ({}, [], []), faults)
    _, kimi_refused = attempt("расход Кими не прочитан", lambda: parity.kimi_usage([home], since_utc), ({}, []), faults)

    commands = {agent: agent_command(agent, opts.root, home) for agent in AGENTS}
    blocked = codex_block(snapshots, now)
    instructions = damaged_instructions(opts.root)

    def probe(agent):
        if agent == "codex" and blocked:
            return {"results": {}, "stopped": blocked, "refused_at": "", "skipped": True}
        broken = {"results": {}, "stopped": "сбой проверки", "refused_at": ""}
        return attempt(f"пробы {NAMES[agent]}", lambda: probe_agent(
            agent, commands[agent], scenarios, opts.root, parity.LIMIT_MARKERS + EXTRA_LIMIT_MARKERS), broken, faults)

    # One conversation per agent at a time: three clients at once are enough load for the Mac.
    with ThreadPoolExecutor(max_workers=len(AGENTS)) as pool:
        probes = dict(zip(AGENTS, pool.map(probe, AGENTS)))

    # The client logs were read before the probes, so a refusal of a probe is not counted twice.
    refusals = {agent: [f"{t:%Y-%m-%dT%H:%M:%SZ}" for t in refused if t > counted_until]
                for agent, refused in (("claude-code", []), ("codex", codex_refused), ("kimi", kimi_refused))}
    for agent in AGENTS:
        if probes[agent]["refused_at"]:
            refusals[agent].append(probes[agent]["refused_at"])

    run = {"run_id": now.strftime("%Y-%m-%d-%H%M%S"), "started_at": now.isoformat(),
           "finished_at": dt.datetime.now(dt.timezone.utc).isoformat(), "live": live,
           "probes": probes, "limit_refusals": refusals, "instructions": instructions, "faults": faults}
    before = attempt("прошлые прогоны не сравнены", lambda: failed_before(runs, now), {}, faults)
    context = (run, before, len(scenarios), parity.NEXT_INTERIM)
    run["message"], run["summary"] = message(*context), summary(*context)
    print(run["message"], run["summary"], sep="\n\nВ сводку: ")
    if opts.dry_run:
        return 0
    path = opts.state_dir / f"{run['run_id']}.json"
    save(path, run)  # before sending: a failed delivery must not lose the measurement
    run["delivery"], accepted = notify(run["summary"])
    save(path, run)
    print(f"доставка: {run['delivery']}", file=sys.stderr)
    return 0 if accepted else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
