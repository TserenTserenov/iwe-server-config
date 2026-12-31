#!/usr/bin/env python3
"""Per-agent parity report: «Дальше:» line share and changes made inside an open session.

WP-592 F6 (peer session 2026-12-11-17, Claude + Kimi + Codex). Measures the two
parity criteria agreed there, the same way for every agent (Claude included):

1. Share of direct replies to the pilot that end with a «Дальше:» line:
   checks of agent X (style-checks-total.log) minus its A12_NEXT_MISSING rows
   (style-violations.log). Peer turns (agent names ending in "-peer") are left
   out: the «Дальше:» rule does not apply to them. Target 99 %, interim 97 %.
2. Share of changes made inside an open session (agent-admission.log, Codex and
   Kimi only: Claude has its own gates and does not write this log): allowed
   changes against would_deny/deny. Target: at least 50 changes per agent, at
   most 1 refusal in 50 that turns out false on manual review. This report only
   counts; every would_deny still needs a manual look. Since 24.12 (WP-592 F11) a refusal
   carries `why_write`, the reason the shared read/write check took the call for a
   change; refusals are grouped by it, so a read-only command form that keeps being
   stopped shows up here instead of being rebuilt from conversation logs by hand.

2b. Commit-time session barrier (WP-592 F11, DRR 24.12.2026), observation week:
   .githooks/session-barrier writes commit-session-barrier.log; commits per repo
   that it would allow or refuse, and who made them. The block is switched on only
   after the hourly sync, Day Close, the pilot's own commits and scheduled jobs
   are seen passing here.

3. Model usage of Codex and Kimi (WP-592 F6, peer session 2026-12-13-02): per
   run kind (interactive conversation, subagent, guardian approval review,
   peer/probe `exec` run) — conversations, model calls, input tokens (cached
   part shown separately), output tokens; Codex weekly-limit percent snapshots
   with the reset time; limit refusals of both agents. Kimi does not log its
   limit, so its tokens are never turned into a limit share. Subagent totals are
   counted from their own calls only: a forked subagent log replays the parent's
   history, which is left out.

4. «Long choice» episodes of rule AR.351 (WP-592 И-42, pilot 21.12.2026: a week of recording
   before any live hint): the pilot disputed an agent recommendation in two consecutive messages.
   Counted over the conversation logs of all three agents by scripts/long_choice_count.py; an
   observation for manual marking, not a mechanism.

Logs from several machines: pass each folder holding copies of these files with
--source (repeatable). Default: this machine's ~/.claude/logs and ~/IWE/.iwe-runtime.
For usage and long choice, pass a folder holding copies of `.codex/sessions`,
`.kimi-code/sessions` and `.claude/projects` with --agent-home (repeatable). Default: this machine's home.
"""
from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import sys
from collections import Counter, defaultdict
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import long_choice_count  # noqa: E402  (sibling module, the folder is not a package)

STYLE_CHECKS = "style-checks-total.log"
STYLE_VIOLATIONS = "style-violations.log"
ADMISSION = "agent-admission.log"
BARRIER = "commit-session-barrier.log"
# Process names that say nothing about who made a commit: skipped when naming the caller.
PLAIN_PROCESSES = frozenset(("git", "bash", "sh", "zsh", "env", "-bash", "-zsh", "login", "python3", "Python"))
BARRIER_TOP = 10
NEXT_TARGET, NEXT_INTERIM = 99.0, 97.0
# Refusal bases written by .claude/hooks/lib/agent_admission.py, in plain words.
REASON_NAMES = {
    "no_session": "нет открытой сессии",
    "identity_override": "подменён номер беседы",
    "ritual_reminder": "нет согласования Ритуала (напоминание)",
    "ritual_full": "нет согласования Ритуала (полный)",
}


def reason_name(basis):
    if basis in REASON_NAMES:
        return REASON_NAMES[basis]
    return "не разобрана почта РП" if basis.startswith("inbox_") else basis
MIN_CHANGES = 50
# Refusals logged before 24.12 (or by an older copy of the check) carry no reason.
NO_WHY_WRITE = "причина не записана"
WHY_WRITE_TOP = 10


def find_logs(sources, name):
    return [os.path.join(src, name) for src in sources if os.path.isfile(os.path.join(src, name))]


def pipe_rows(paths, since):
    """Rows of the "ts | agent | ..." style logs, from `since` on."""
    for path in paths:
        with open(path, encoding="utf-8", errors="replace") as fh:
            for line in fh:
                parts = [p.strip() for p in line.split("|")]
                if len(parts) < 2:
                    continue
                try:
                    ts = dt.datetime.strptime(parts[0], "%Y-%m-%d %H:%M:%S")
                except ValueError:
                    continue
                if ts >= since:
                    yield parts


def violations_logged(sources, since):
    """False when the violations log is missing or has no row of any rule: every share would read 100 %."""
    return any(True for _ in pipe_rows(find_logs(sources, STYLE_VIOLATIONS), since))


def next_line_stats(sources, since):
    checks, missing, failed = Counter(), Counter(), Counter()
    for parts in pipe_rows(find_logs(sources, STYLE_CHECKS), since):
        checks[parts[1]] += 1
    for parts in pipe_rows(find_logs(sources, STYLE_VIOLATIONS), since):
        if len(parts) > 2 and parts[2] == "A12_NEXT_MISSING":
            missing[parts[1]] += 1
        elif len(parts) > 2 and parts[2] == "A12_NEXT_DETECTOR_FAILED":
            failed[parts[1]] += 1  # not checked at all: out of the denominator
    return {agent: (n - failed[agent], missing[agent])
            for agent, n in checks.items() if not agent.endswith("-peer") and n > failed[agent]}


def admission_stats(sources, since):
    """Per agent: outcome counts, refusal reasons, and conversations with and without refusals."""
    stats = {}
    for path in find_logs(sources, ADMISSION):
        with open(path, encoding="utf-8", errors="replace") as fh:
            for line in fh:
                if not line.strip():
                    continue
                try:
                    row = json.loads(line)
                    ts = dt.datetime.strptime(row["ts"], "%Y-%m-%dT%H:%M:%SZ")
                except (ValueError, KeyError, TypeError) as exc:
                    print(f"пропущена строка журнала замков {path}: {exc}", file=sys.stderr)
                    continue
                if ts < since or "probe" in str(row.get("conversation", "")):
                    continue  # probe conversations of WP-592 are not real work
                outcome = row.get("outcome", "?")
                if outcome == "allow" and not str(row.get("basis", "")).startswith("admitted_"):
                    continue  # allowed, but not a change admitted by an open session
                agent = stats.setdefault(row.get("agent", "?"),
                                         {"outcomes": Counter(), "reasons": Counter(), "why_write": Counter(),
                                          "convs": set(), "refused_convs": set()})
                agent["outcomes"][outcome] += 1
                conv = str(row.get("conversation") or "?")
                agent["convs"].add(conv)
                if outcome in ("would_deny", "deny"):
                    agent["reasons"][str(row.get("basis", "?"))] += 1
                    agent["why_write"][str(row.get("why_write") or NO_WHY_WRITE)] += 1
                    agent["refused_convs"].add(conv)
    return stats


def barrier_caller(row):
    """Who made the commit: the agent, else the first named program above git and the shells."""
    if row.get("agent") not in (None, "", "none"):
        return str(row["agent"])
    for name in str(row.get("callers") or "").split("<"):
        if name and name not in PLAIN_PROCESSES:
            return name
    return "не определён"


def barrier_stats(sources, since):
    """Commit-time session barrier (WP-592 F11, observation week): outcomes per repo and caller."""
    repos, callers = {}, Counter()
    for path in find_logs(sources, BARRIER):
        with open(path, encoding="utf-8", errors="replace") as fh:
            for line in fh:
                if not line.strip():
                    continue
                try:
                    row = json.loads(line)
                    ts = dt.datetime.strptime(row["ts"], "%Y-%m-%dT%H:%M:%SZ")
                except (ValueError, KeyError, TypeError) as exc:
                    print(f"пропущена строка журнала проверки при сохранении {path}: {exc}", file=sys.stderr)
                    continue
                if ts < since:
                    continue
                outcome = str(row.get("outcome") or "?")
                # Worktrees of one repository share repo_home; older rows only have repo.
                home = str(row.get("repo_home") or row.get("repo") or "?")
                repos.setdefault(home, Counter())[outcome] += 1
                callers[(barrier_caller(row), outcome)] += 1
    return repos, callers


def barrier_lines(sources, since):
    out = ["", "2б. Проверка открытой сессии при сохранении (git), неделя наблюдения: ничего не останавливает"]
    repos, callers = barrier_stats(sources, since)
    if not repos:
        return out + ["   данных нет"]
    out.append(f"   хранилищ с проверкой (по журналу): {len(repos)}")
    for home, c in sorted(repos.items()):
        out.append(f"   {os.path.basename(home):24} сохранений {sum(c.values()):4}  пропустила бы {c['allow']:4}"
                   f"  остановила бы {c['would_deny']:4}  сбоев проверки {c['check_failed']:3}")
    out.append("   кто сохранял (сверить: штатная ли это работа без сессии?):")
    for (caller, outcome), n in callers.most_common(BARRIER_TOP):
        out.append(f"   {'':2}{n:4}  {caller} — {outcome}")
    return out


USAGE_KINDS = {
    "conversation": "беседа",
    "subagent": "помощник беседы",
    "guardian": "проверка одобрения",
    "exec": "пир-вызов или проба",
}
TOKEN_FIELDS = ("input_tokens", "cached_input_tokens", "output_tokens")
# Kimi peer adapter runs in this fixed folder (scripts/kimi-peer-adapter.sh).
KIMI_PEER_WORKDIR = "kimi-text-only-workdir"
# Only quota refusals; a per-minute "rate limit" 429 is a transient retry, not a spent limit.
LIMIT_MARKERS = ("usage limit", "quota")
# A forked rollout replays the parent's history as one burst stamped with the fork time.
FORK_BURST = dt.timedelta(seconds=2)
# resets_at jitters by a few seconds inside one window; a real weekly reset moves it by days.
WINDOW_TOLERANCE_S = 3600
# Kimi retries one refused turn every 1-2 minutes; refusals closer than this are one refusal.
REFUSAL_GAP = dt.timedelta(minutes=10)


def parse_utc(stamp):
    """ISO-8601 time (Z or an offset) as naive UTC."""
    moment = dt.datetime.fromisoformat(str(stamp).replace("Z", "+00:00"))
    if moment.tzinfo is not None:
        moment = moment.astimezone(dt.timezone.utc).replace(tzinfo=None)
    return moment


def utc_from_epoch(seconds):
    return dt.datetime.fromtimestamp(seconds, dt.timezone.utc).replace(tzinfo=None)


def new_usage():
    return {"convs": 0, "calls": 0, "input": 0, "cached": 0, "output": 0}


def as_dict(value):
    return value if isinstance(value, dict) else {}


def token_numbers(usage):
    """Token fields of a usage record as ints; missing or null fields count as 0."""
    usage = as_dict(usage)
    return {name: int(usage.get(name) or 0) for name in TOKEN_FIELDS}


def codex_kind(meta):
    source = meta.get("source")
    if source == "exec":
        return "exec"
    if isinstance(source, dict) and "subagent" in source:
        return "guardian" if meta.get("thread_source") == "guardian_review" else "subagent"
    return "conversation"


def codex_events(path):
    """(timestamp, type, payload) of every readable line; partial or odd lines are skipped."""
    with open(path, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            try:
                event = json.loads(line)
                yield parse_utc(event["timestamp"]), event.get("type"), as_dict(event.get("payload"))
            except (ValueError, KeyError, TypeError, AttributeError):
                continue  # e.g. the partial last line of a live conversation


def read_codex_rollout(path, since):
    """Own usage of one Codex conversation from `since` on, its limit snapshots and refusals.

    Per-call `token_usage_record` events (Codex since 12.12.2026) are summed when present, only
    those of this thread and once per response. Older files only have cumulative `token_count`
    totals: own usage is then the last total minus the baseline - the replayed parent history of a
    forked file, or the last total before `since`.
    """
    meta, records, seen = None, new_usage(), set()
    fork_end, baseline, last_total, counted_calls = None, None, None, 0
    snapshots, refusals = [], []
    for ts, kind, payload in codex_events(path):
        if kind == "session_meta":
            if meta is None:  # a forked file also carries the parent's meta later on
                meta = payload
                if payload.get("forked_from_id"):
                    fork_end = ts + FORK_BURST
            continue
        replayed = fork_end is not None and ts <= fork_end
        ptype = payload.get("type")
        if ptype == "token_usage_record" and ts >= since:  # thread_id check below drops replayed parent records
            if payload.get("thread_id") != (meta or {}).get("id") or payload.get("response_id") in seen:
                continue
            seen.add(payload.get("response_id"))
            nums = token_numbers(payload.get("usage"))
            records["calls"] += 1
            records["input"] += nums["input_tokens"]
            records["cached"] += nums["cached_input_tokens"]
            records["output"] += nums["output_tokens"]
        elif ptype == "token_count":
            total = as_dict(payload.get("info")).get("total_token_usage")
            if isinstance(total, dict):
                nums = token_numbers(total)
                if replayed or ts < since:
                    baseline = nums
                elif nums != last_total:
                    counted_calls += 1
                last_total = nums
            limits = as_dict(payload.get("rate_limits"))
            pct = as_dict(limits.get("primary")).get("used_percent")
            if not replayed and isinstance(pct, (int, float)):
                snapshots.append((ts, pct, as_dict(limits.get("primary")).get("resets_at")))
            if limits.get("rate_limit_reached_type") and not replayed:
                refusals.append(ts)
        elif ptype == "error" and not replayed and any(m in str(payload.get("message", "")).lower() for m in LIMIT_MARKERS):
            refusals.append(ts)
    if records["calls"]:
        usage = records
    elif last_total and counted_calls:
        base = baseline or dict.fromkeys(TOKEN_FIELDS, 0)
        usage = {"convs": 0, "calls": counted_calls,
                 "input": last_total["input_tokens"] - base["input_tokens"],
                 "cached": last_total["cached_input_tokens"] - base["cached_input_tokens"],
                 "output": last_total["output_tokens"] - base["output_tokens"]}
    else:
        usage = None
    return codex_kind(meta or {}), usage, snapshots, refusals


def codex_usage(homes, since):
    kinds = defaultdict(new_usage)
    snapshots, refusals = [], []
    for home in homes:
        for path in sorted(Path(home, ".codex", "sessions").rglob("rollout-*.jsonl")):
            try:
                if utc_from_epoch(path.stat().st_mtime) < since:
                    continue
                kind, usage, snaps, refused = read_codex_rollout(path, since)
            except OSError as exc:  # a live log can vanish between listing and reading
                print(f"пропущен журнал Codex {path}: {exc}", file=sys.stderr)
                continue
            snapshots += [s for s in snaps if s[0] >= since]
            refusals += [r for r in refused if r >= since]
            if not usage:
                continue
            row = kinds[kind]
            row["convs"] += 1
            for field in ("calls", "input", "cached", "output"):
                row[field] += usage[field]
    return kinds, sorted(snapshots, key=lambda s: s[0]), refusal_episodes(refusals)


def kimi_turn_usage(wire, since):
    """(calls, input, cached, output) of the turn records of one Kimi wire log from `since` on."""
    totals = [0, 0, 0, 0]
    with open(wire, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            if '"usageScope"' not in line:
                continue  # cheap pre-filter: most wire records carry no usage
            try:
                event = json.loads(line)
                ts = utc_from_epoch(event["time"] / 1000)
            except (ValueError, KeyError, TypeError, AttributeError, OverflowError):
                continue
            usage = as_dict(event.get("usage"))
            if ts < since or not usage or event.get("usageScope") != "turn":
                continue
            values = {k: int(usage.get(k) or 0) for k in ("inputOther", "inputCacheRead", "inputCacheCreation", "output")}
            totals[0] += 1
            totals[1] += values["inputOther"] + values["inputCacheRead"] + values["inputCacheCreation"]
            totals[2] += values["inputCacheRead"]
            totals[3] += values["output"]
    return totals


def refusal_episodes(moments):
    """First moment of every refusal episode: retries and parallel conversations hit the same limit together."""
    collapsed = []
    for ts in sorted(moments):
        if not collapsed or ts - collapsed[-1][1] > REFUSAL_GAP:
            collapsed.append([ts, ts])
        else:
            collapsed[-1][1] = ts
    return [first for first, _ in collapsed]


def kimi_refusals(log, since):
    """Moments of the quota refusals of one Kimi session, retries included."""
    moments = []
    with open(log, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            if "llm request failed" not in line or not any(m in line.lower() for m in LIMIT_MARKERS):
                continue
            try:
                ts = parse_utc(line.split(" ", 1)[0])
            except ValueError:
                continue
            if ts >= since:
                moments.append(ts)
    return moments


def kimi_usage(homes, since):
    kinds = defaultdict(new_usage)
    refusals = []
    for home in homes:
        for session in Path(home, ".kimi-code", "sessions").glob("*/session_*"):
            workdir = session.parent.name[len("wd_"):]
            kind = "exec" if workdir.startswith(KIMI_PEER_WORKDIR) else "conversation"
            try:
                session_calls = 0
                for wire in session.glob("agents/*/wire.jsonl"):
                    calls, inp, cached, out = kimi_turn_usage(wire, since)
                    row = kinds[kind] if calls else None
                    if row is not None:
                        row["calls"] += calls
                        row["input"] += inp
                        row["cached"] += cached
                        row["output"] += out
                    session_calls += calls
                if session_calls:
                    kinds[kind]["convs"] += 1
                log = session / "logs" / "kimi-code.log"
                if log.is_file():
                    refusals += kimi_refusals(log, since)
            except OSError as exc:
                print(f"пропущена сессия Kimi {session}: {exc}", file=sys.stderr)
    return kinds, refusal_episodes(refusals)


def usage_lines(kinds):
    if not kinds:
        return ["   данных нет"]
    lines = []
    for kind in USAGE_KINDS:
        if kind not in kinds:
            continue
        row = kinds[kind]
        lines.append(f"   {USAGE_KINDS[kind]:22} бесед {row['convs']:4}  вызовов модели {row['calls']:6}"
                     f"  вход {row['input'] / 1e6:8.1f} млн (из кэша {row['cached'] / 1e6:7.1f})"
                     f"  выход {row['output'] / 1e3:7.0f} тыс.")
    return lines


def refusal_line(refusals):
    if not refusals:
        return "   отказов по лимиту в журналах нет"
    return (f"   отказов по лимиту {len(refusals)} (повторы подряд — один): первый {refusals[0]:%d.%m %H:%M}, "
            f"последний {refusals[-1]:%d.%m %H:%M} UTC")


def limit_windows(snapshots):
    """Group Codex limit snapshots into reset windows: [(reset_epoch or None, [(ts, pct), ...]), ...]."""
    windows = []
    for ts, pct, resets in sorted(snapshots, key=lambda s: (s[2] or 0, s[0])):
        if windows and (resets or 0) - (windows[-1][0] or 0) <= WINDOW_TOLERANCE_S:
            windows[-1][1].append((ts, pct))
            windows[-1][0] = max(windows[-1][0] or 0, resets or 0) or None
        else:
            windows.append([resets, [(ts, pct)]])
    for _, points in windows:
        points.sort(key=lambda p: p[0])
    return windows


def limit_lines(snapshots):
    """Codex weekly percent per limit window: first and last snapshot of each window."""
    if not snapshots:
        return ["   снимков недельного лимита нет"]
    lines = []
    for resets, points in limit_windows(snapshots):
        (first_ts, first_pct), (last_ts, last_pct) = points[0], points[-1]
        reset = f"сброс {utc_from_epoch(resets):%d.%m %H:%M} UTC" if resets else "сброс неизвестен"
        lines.append(f"   окно лимита ({reset}): {first_pct:.0f} % на {first_ts:%d.%m %H:%M}"
                     f" → {last_pct:.0f} % на {last_ts:%d.%m %H:%M} UTC, снимков {len(points)}")
    return lines


def usage_section(homes, since_utc):
    out = ["", "3. Расход моделей (только собственные вызовы каждой беседы за период)"]
    kinds, snapshots, refusals = codex_usage(homes, since_utc)
    out.append("   Codex:")
    out += usage_lines(kinds) + limit_lines(snapshots) + [refusal_line(refusals)]
    kinds, refusals = kimi_usage(homes, since_utc)
    out.append("   Kimi (процент лимита Kimi в журнал не пишет — только токены):")
    out += usage_lines(kinds) + [refusal_line(refusals)]
    return out


def verdict_next(share):
    if share >= NEXT_TARGET:
        return "цель достигнута"
    return "промежуточный порог" if share >= NEXT_INTERIM else "ниже порога"


def report(sources, days, agent_homes):
    since = dt.datetime.now() - dt.timedelta(days=days)
    # The admission log is written in UTC, the style logs in local time.
    since_utc = dt.datetime.now(dt.timezone.utc).replace(tzinfo=None) - dt.timedelta(days=days)
    out = [f"Замер паритета агентов за {days} дн. (с {since:%d.%m %H:%M}), источники: {', '.join(sources)}", ""]
    out.append("1. Строка «Дальше:» в первой редакции прямых ответов (цель 99 %, промежуточно 97 %)")
    stats = next_line_stats(sources, since)
    if not stats:
        out.append("   данных нет")
    elif not violations_logged(sources, since):
        out.append("   журнала нарушений нет или он пуст за период: доли ниже недостоверны")
    for agent, (n, miss) in sorted(stats.items()):
        share = max(0.0, 100.0 * (n - miss) / n)
        out.append(f"   {agent:12} ответов {n:5}  без «Дальше» {miss:4}  с «Дальше» {share:5.1f} %  — {verdict_next(share)}")
    out += ["", f"2. Изменения, допущенные проверкой открытия сессии (Codex и Kimi; нужно ≥{MIN_CHANGES} изменений и ручной разбор каждого отказа)"]
    adm = admission_stats(sources, since_utc)
    if not adm:
        out.append("   данных нет")
    for agent, a in sorted(adm.items()):
        c = a["outcomes"]
        refused = c["would_deny"] + c["deny"]
        total = c["allow"] + refused
        share = f"{100.0 * c['allow'] / total:5.1f} %" if total else "  —  "
        enough = "выборка достаточна" if total >= MIN_CHANGES else f"мало данных ({total} из {MIN_CHANGES})"
        out.append(f"   {agent:12} изменений {total:4}  допущено {c['allow']:4}  запрет остановил бы {refused:4}"
                   f"  сбоев проверки {c['check_failed']:3}  доля {share} — {enough}")
        out.append(f"   {'':12} бесед {len(a['convs'])}, из них с такими правками {len(a['refused_convs'])}")
        if a["reasons"]:
            reasons = ", ".join(f"{reason_name(r)} {n}" for r, n in a["reasons"].most_common())
            out.append(f"   {'':12} причины: {reasons}")
            out.append(f"   {'':12} почему вызов сочли изменением (сверить: только ли читал?):")
            for why, n in a["why_write"].most_common(WHY_WRITE_TOP):
                out.append(f"   {'':14}{n:4}  {why}")
            rest = sum(a["why_write"].values()) - sum(n for _, n in a["why_write"].most_common(WHY_WRITE_TOP))
            if rest:
                out.append(f"   {'':14}{rest:4}  прочие причины")
    out += barrier_lines(sources, since_utc)
    out += usage_section(agent_homes, since_utc)
    out.append("")
    try:
        out += long_choice_count.section_lines(agent_homes, since_utc)
    except Exception as exc:  # noqa: BLE001 - any failure of the optional section is printed, never hidden
        # One unreadable log must not cost the whole parity report its first three sections.
        out.append(f"4. Затяжной выбор: раздел не собран ({type(exc).__name__}: {exc})")
    return "\n".join(out)


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    parser.add_argument("--days", type=int, default=7)
    parser.add_argument("--source", action="append",
                        help="folder with copies of the logs (repeatable); default: this machine")
    parser.add_argument("--agent-home", action="append",
                        help="folder holding .codex/sessions, .kimi-code/sessions and .claude/projects (repeatable); default: this machine's home")
    opts = parser.parse_args(argv)
    home = os.path.expanduser("~")
    sources = opts.source or [os.path.join(home, ".claude", "logs"), os.path.join(home, "IWE", ".iwe-runtime")]
    print(report(sources, opts.days, opts.agent_home or [home]))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
