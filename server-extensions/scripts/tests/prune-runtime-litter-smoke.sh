#!/usr/bin/env bash
# prune-runtime-litter-smoke.sh -- WP-484 F351 item 4: orphan session leases are removed,
# live ones and evidence files are not. Ticket pruning has its own test in DS-my-strategy
# (test-close-ticket-prune.py); here no close_obligation.py exists in the sandbox, so the
# ticket step must report "not run" and leave the exit code 0.
set -euo pipefail

SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/prune-runtime-litter.sh"
[ -f "$SCRIPT" ] || { echo "NOT VERIFIED: $SCRIPT missing"; exit 77; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok: $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL: $1"; }

# Never touch a real runtime folder from the caller's shell (Fable review 09.12).
unset IWE_RUNTIME_DIR IWE_GOVERNANCE_REPO
SANDBOX=$(mktemp -d)
trap 'rm -rf "$SANDBOX"' EXIT
# Portable "set mtime N days back": `touch -d "N days ago"` is GNU-only and fails on the
# macOS sync gate, which then holds the script back from delivery (F351, 09.12).
age_days() { python3 -c 'import os, sys, time
t = time.time() - int(sys.argv[1]) * 86400
for p in sys.argv[2:]:
    os.utime(p, (t, t))' "$@"; }
export IWE_ROOT="$SANDBOX/iwe"
S="$IWE_ROOT/.iwe-runtime/sessions"
mkdir -p "$S"
touch "$S/old-orphan.open.lease" "$S/old-live.open.lease" "$S/old-live.open" \
      "$S/young-orphan.open.lease" "$S/evidence.open.lease.orphaned-x" "$S/closed.open.closed" \
      "$S/quarantined.open.lease" "$S/quarantined.open.orphaned-dead-pid" \
      "$S/stale-q.open.lease" "$S/stale-q.open.orphaned-dead-interactive" \
      "$S/revived.open" "$S/revived.open.orphaned-dead-pid" \
      "$S/healing.open.orphaned-dead-pid" "$S/healing.open.orphaned-dead-pid.recovery-pending" \
      "$S/drained.open.orphaned-scheduled-drained" "$S/night.ptr.orphaned-2026-09-15-peer-audit" \
      "$S/twice.open.orphaned-dead-pid" "$S/twice.open.orphaned-dead-pid-1765700000" "$S/twice.open.lease" \
      "$S/split.open.lease.orphaned-dead-pid" "$S/split.open.orphaned-dead-pid"
age_days 30 "$S/old-orphan.open.lease" "$S/old-live.open.lease" "$S/quarantined.open.lease"
age_days 40 "$S/evidence.open.lease.orphaned-x" "$S/stale-q.open.lease" "$S/stale-q.open.orphaned-dead-interactive" "$S/revived.open.orphaned-dead-pid" \
      "$S/healing.open.orphaned-dead-pid" "$S/drained.open.orphaned-scheduled-drained" "$S/night.ptr.orphaned-2026-09-15-peer-audit" \
      "$S/twice.open.orphaned-dead-pid" "$S/twice.open.lease" "$S/split.open.lease.orphaned-dead-pid"
age_days 1 "$S/young-orphan.open.lease"

out=$(bash "$SCRIPT" --dry-run)
[ -e "$S/old-orphan.open.lease" ] && ok "dry-run removes nothing" || bad "dry-run removed a file"
printf '%s' "$out" | grep -q 'leases removed=1 quarantine archived=3 dry_run=1' && ok "dry-run counts the orphan lease and three quarantine files (two records and a lease)" || bad "dry-run output: $out"
[ -e "$S/stale-q.open.orphaned-dead-interactive" ] && ok "dry-run archives nothing" || bad "dry-run moved a quarantine record"

out=$(bash "$SCRIPT" --force)
[ ! -e "$S/old-orphan.open.lease" ] && ok "old orphan lease removed" || bad "old orphan lease still there"
[ -e "$S/old-live.open.lease" ] && ok "lease with a live semaphore kept" || bad "live lease removed"
[ -e "$S/young-orphan.open.lease" ] && ok "young orphan lease kept" || bad "young lease removed"
A="$IWE_ROOT/.iwe-runtime/sessions-quarantine-archive"
[ ! -e "$S/evidence.open.lease.orphaned-x" ] && ls "$A"/*/evidence.open.lease.orphaned-x >/dev/null 2>&1 \
  && ok "quarantine evidence older than 30 days moved to the archive" || bad "old evidence file not archived"
[ ! -e "$S/stale-q.open.orphaned-dead-interactive" ] && ls "$A"/*/stale-q.open.orphaned-dead-interactive >/dev/null 2>&1 \
  && ok "old quarantine record moved to the archive" || bad "old quarantine record not archived"
[ ! -e "$S/stale-q.open.lease" ] && ls "$A"/*/stale-q.open.lease >/dev/null 2>&1 \
  && ok "its lease moved along" || bad "lease of the archived session left behind"
[ -e "$S/revived.open.orphaned-dead-pid" ] && ok "record of a session that is live again kept" || bad "record of a live session archived"
[ -e "$S/healing.open.orphaned-dead-pid" ] && ok "record under recovery kept" || bad "record under recovery archived"
[ -e "$S/drained.open.orphaned-scheduled-drained" ] && ok "scheduled-drained mark kept" || bad "scheduled-drained mark archived"
[ -e "$S/night.ptr.orphaned-2026-09-15-peer-audit" ] && ok "non-session quarantine file kept" || bad "non-session file archived"
printf '%s' "$out" | grep -q 'quarantine archived=3 ' && ok "run reports three archived files" || bad "run output: $out"
[ -e "$S/twice.open.orphaned-dead-pid" ] && [ -e "$S/twice.open.lease" ] \
  && ok "old record of a session with a younger record stays, with its lease" || bad "session with a young record touched"
[ -e "$S/split.open.lease.orphaned-dead-pid" ] && ok "old lease evidence of a session with a young record stays" || bad "split session touched"
grep -q 'stale-q.open.orphaned-dead-interactive' "$A/archived.log" 2>/dev/null \
  && ok "archive log names the released session" || bad "archive log missing the move"
[ -e "$S/quarantined.open.lease" ] && [ -e "$S/quarantined.open.orphaned-dead-pid" ] \
  && ok "young quarantine record and its lease kept for review" || bad "young quarantine touched"
[ -e "$S/closed.open.closed" ] && ok "closed semaphore kept" || bad "closed semaphore removed"
printf '%s' "$out" | grep -q 'tickets=not run' && ok "no ticket CLI: step skipped, exit 0" || bad "ticket step: $out"

age_days 30 "$S/young-orphan.open.lease"
bash "$SCRIPT" >/dev/null
[ -e "$S/young-orphan.open.lease" ] && ok "second run within a day is a no-op (stamp)" || bad "ran again within a day"
out=$(bash "$SCRIPT" --force --older-than-days 0 2>&1)
printf '%s' "$out" | grep -q 'must be an integer >= 1' && ok "bad cutoff rejected without failing" || bad "bad cutoff output: $out"

echo "prune-runtime-litter-smoke: passed $PASS, failed $FAIL"
[ "$FAIL" -eq 0 ]
