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
      "$S/quarantined.open.lease" "$S/quarantined.open.orphaned-dead-pid"
age_days 30 "$S/old-orphan.open.lease" "$S/old-live.open.lease" "$S/evidence.open.lease.orphaned-x" "$S/quarantined.open.lease"
age_days 1 "$S/young-orphan.open.lease"

out=$(bash "$SCRIPT" --dry-run)
[ -e "$S/old-orphan.open.lease" ] && ok "dry-run removes nothing" || bad "dry-run removed a file"
printf '%s' "$out" | grep -q 'leases removed=1 dry_run=1' && ok "dry-run counts the one orphan" || bad "dry-run output: $out"

out=$(bash "$SCRIPT" --force)
[ ! -e "$S/old-orphan.open.lease" ] && ok "old orphan lease removed" || bad "old orphan lease still there"
[ -e "$S/old-live.open.lease" ] && ok "lease with a live semaphore kept" || bad "live lease removed"
[ -e "$S/young-orphan.open.lease" ] && ok "young orphan lease kept" || bad "young lease removed"
[ -e "$S/evidence.open.lease.orphaned-x" ] && ok "orphaned-evidence file kept" || bad "evidence file removed"
[ -e "$S/quarantined.open.lease" ] && ok "lease of a quarantined session kept for review" || bad "quarantined lease removed"
[ -e "$S/closed.open.closed" ] && ok "closed semaphore kept" || bad "closed semaphore removed"
printf '%s' "$out" | grep -q 'tickets=not run' && ok "no ticket CLI: step skipped, exit 0" || bad "ticket step: $out"

age_days 30 "$S/young-orphan.open.lease"
bash "$SCRIPT" >/dev/null
[ -e "$S/young-orphan.open.lease" ] && ok "second run within a day is a no-op (stamp)" || bad "ran again within a day"
out=$(bash "$SCRIPT" --force --older-than-days 0 2>&1)
printf '%s' "$out" | grep -q 'must be an integer >= 1' && ok "bad cutoff rejected without failing" || bad "bad cutoff output: $out"

echo "prune-runtime-litter-smoke: passed $PASS, failed $FAIL"
[ "$FAIL" -eq 0 ]
