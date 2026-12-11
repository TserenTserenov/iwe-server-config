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
   counts; every would_deny still needs a manual look.

Logs from several machines: pass each folder holding copies of these files with
--source (repeatable). Default: this machine's ~/.claude/logs and ~/IWE/.iwe-runtime.
"""
from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import sys
from collections import Counter

STYLE_CHECKS = "style-checks-total.log"
STYLE_VIOLATIONS = "style-violations.log"
ADMISSION = "agent-admission.log"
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
                                         {"outcomes": Counter(), "reasons": Counter(), "convs": set(), "refused_convs": set()})
                agent["outcomes"][outcome] += 1
                conv = str(row.get("conversation") or "?")
                agent["convs"].add(conv)
                if outcome in ("would_deny", "deny"):
                    agent["reasons"][str(row.get("basis", "?"))] += 1
                    agent["refused_convs"].add(conv)
    return stats


def verdict_next(share):
    if share >= NEXT_TARGET:
        return "цель достигнута"
    return "промежуточный порог" if share >= NEXT_INTERIM else "ниже порога"


def report(sources, days):
    since = dt.datetime.now() - dt.timedelta(days=days)
    # The admission log is written in UTC, the style logs in local time.
    since_utc = dt.datetime.now(dt.timezone.utc).replace(tzinfo=None) - dt.timedelta(days=days)
    out = [f"Замер паритета агентов за {days} дн. (с {since:%d.%m %H:%M}), источники: {', '.join(sources)}", ""]
    out.append("1. Строка «Дальше:» в первой редакции прямых ответов (цель 99 %, промежуточно 97 %)")
    stats = next_line_stats(sources, since)
    if not stats:
        out.append("   данных нет")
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
    return "\n".join(out)


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    parser.add_argument("--days", type=int, default=7)
    parser.add_argument("--source", action="append",
                        help="folder with copies of the logs (repeatable); default: this machine")
    opts = parser.parse_args(argv)
    home = os.path.expanduser("~")
    sources = opts.source or [os.path.join(home, ".claude", "logs"), os.path.join(home, "IWE", ".iwe-runtime")]
    print(report(sources, opts.days))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
