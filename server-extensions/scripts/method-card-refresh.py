#!/usr/bin/env python3
"""method-card-refresh: keep English Method Library cards aligned with their Russian sources (WP-620 F7).

Usage:
  method-card-refresh.py compare [--only METHOD_ID]      statuses of all cards, no model, no writes
  method-card-refresh.py run [--dry-run-dir DIR]         compare, ask the model for edits where the
                                                         source changed, publish drafts and inbox entries
  method-card-refresh.py run --only METHOD_ID --again    process one card again even if already reported

Environment: ANTHROPIC_API_KEY (required for `run`), ANTHROPIC_BASE_URL (gateway; default api.anthropic.com),
IWE_CARD_REFRESH_MODEL (model name), IWE_WORKSPACE (root of the IWE workspace).
Exit codes: 0 done (including "nothing to do"); 3 environment failure (fetch, refs, credentials, tools,
another run in progress, a leftover session that cannot be closed); 4 the model failed for some cards
(the rest is published, those are retried next run); 5 published, but the housekeeping session did not
close; 1 anything else. SIGTERM unwinds like an error, so the session and the worktree are cleaned up.
"""

from __future__ import annotations

import argparse
import fcntl
import json
import os
import signal
import sys
import traceback
from datetime import date
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent / "lib"))

import method_card_refresh as mcr  # noqa: E402

DEFAULT_MODEL = "claude-sonnet-4-6"
STATE_DIR = Path.home() / ".iwe" / "method-card-refresh"
EXIT_ENVIRONMENT, EXIT_MODEL, EXIT_SESSION_LEFT = 3, 4, 5


def workspace() -> Path:
    return Path(os.environ.get("IWE_WORKSPACE") or Path(__file__).resolve().parents[1])


def guard_script() -> Path:
    """The same guard the strategy repo's commit hook calls (${IWE_ROOT:-$HOME/IWE}/scripts)."""
    return Path(os.environ.get("IWE_ROOT") or Path.home() / "IWE") / "scripts" / "session-guard.sh"


def stop_on_sigterm(signum, frame):
    raise SystemExit(128 + signum)  # unwinds through every finally: session close, worktree removal


def build_config(args: argparse.Namespace) -> mcr.Config:
    root = workspace()
    return mcr.Config(
        library=Path(args.library) if args.library else STATE_DIR / "library",
        library_ref=args.library_ref,
        packs_root=Path(args.packs_root) if args.packs_root else root,
        pack_ref=args.pack_ref,
        strategy=Path(args.strategy_repo) if args.strategy_repo else root / "DS-my-strategy",
        strategy_ref=args.strategy_ref,
        terms_checker=Path(args.terms_checker) if args.terms_checker else root / "FMT-exocortex-template" / "scripts" / "check-card-terms.py",
        fetch=not args.no_fetch,
        only=args.only or "",
        again=getattr(args, "again", False),
    )


def add_common(parser: argparse.ArgumentParser) -> None:
    parser.add_argument("--library", help="local clone of the method library (cloned if missing)")
    parser.add_argument("--library-ref", default="origin/HEAD")
    parser.add_argument("--packs-root", help="folder with the pack clones (default: the IWE workspace)")
    parser.add_argument("--pack-ref", default="origin/HEAD")
    parser.add_argument("--strategy-repo")
    parser.add_argument("--strategy-ref", default="origin/main")
    parser.add_argument("--terms-checker")
    parser.add_argument("--no-fetch", action="store_true", help="do not fetch (local experiments)")
    parser.add_argument("--only", help="process one card by method_id")


def cmd_compare(args: argparse.Namespace) -> int:
    config = build_config(args)
    cards, _, _ = mcr.prepare(config)
    rows = [
        {"method_id": card.method_id, "status": comparison.status, "detail": comparison.detail,
         "original": f"{comparison.repository}:{comparison.path}" if comparison.repository else ""}
        for card, comparison in mcr.compare_all(config, cards)
    ]
    print(json.dumps(rows, ensure_ascii=False, indent=2))
    return 0


def cmd_run(args: argparse.Namespace) -> int:
    if args.again and not args.only:
        raise mcr.EnvironmentFailure("--again needs --only METHOD_ID")
    config = build_config(args)
    model = args.model or os.environ.get("IWE_CARD_REFRESH_MODEL") or DEFAULT_MODEL
    ask = mcr.make_asker(model, os.environ.get("ANTHROPIC_BASE_URL") or "https://api.anthropic.com", os.environ.get("ANTHROPIC_API_KEY", ""))
    today = date.today().isoformat()
    scripts = mcr.Scripts(
        inbox=workspace() / "scripts" / "wp-inbox.sh",
        publish=config.strategy / "scripts" / "ds-publish.sh",
        guard=guard_script(),
    )
    cleared = "" if args.dry_run_dir else mcr.clear_leftover_session(scripts)
    result = mcr.run_refresh(config, ask, today)
    published = mcr.PublishResult("nothing to report")
    if result.outcomes:
        published = mcr.publish_outcomes(
            config, result.outcomes, result.library_commit, today, scripts,
            out_dir=Path(args.dry_run_dir) if args.dry_run_dir else None,
        )
    summary = {
        "outcomes": [{"method_id": o.method_id, "status": o.status} for o in result.outcomes],
        "model_failed": [{"method_id": o.method_id, "detail": o.detail} for o in result.failed],
        "result": published.message,
        "problems": ([cleared] if cleared else []) + published.problems,
    }
    print(json.dumps(summary, ensure_ascii=False))
    if published.problems:
        print("method-card-refresh: " + "; ".join(published.problems), file=sys.stderr)
        return EXIT_SESSION_LEFT
    if result.failed:
        print(f"method-card-refresh: the model failed for {len(result.failed)} card(s); retried next run", file=sys.stderr)
        return EXIT_MODEL
    return 0


def single_run_lock():
    """One run at a time on this machine (the timer and a manual run must not overlap)."""
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    handle = open(STATE_DIR / "run.lock", "w")
    try:
        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError as error:
        handle.close()
        raise mcr.EnvironmentFailure("another method-card-refresh run is in progress") from error
    return handle


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    compare = commands.add_parser("compare")
    add_common(compare)
    run = commands.add_parser("run")
    add_common(run)
    run.add_argument("--model")
    run.add_argument("--dry-run-dir", help="write results here instead of publishing")
    run.add_argument("--again", action="store_true", help="with --only: ignore that the card was already reported")
    args = parser.parse_args()
    signal.signal(signal.SIGTERM, stop_on_sigterm)
    try:
        if args.command == "compare":
            return cmd_compare(args)
        lock = single_run_lock()
        try:
            return cmd_run(args)
        finally:
            lock.close()
    except mcr.EnvironmentFailure as error:
        print(f"method-card-refresh: environment failure: {error}", file=sys.stderr)
        return EXIT_ENVIRONMENT
    except Exception:  # noqa: BLE001 - last resort: report the traceback, exit non-zero
        traceback.print_exc()
        return 1


if __name__ == "__main__":
    sys.exit(main())
