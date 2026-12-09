#!/usr/bin/env bash
# prune-runtime-litter.sh -- WP-484 F351 item 4: runtime litter that never had a cleaner.
#
#   1. session leases `<semaphore>.open.lease` whose `<semaphore>.open` is gone
#      (closed/orphaned sessions left 76 of them next to 3 live marks);
#   2. close tickets older than N days (close_obligation.py prune-tickets).
#
# Never touches a lease with a live `.open`, a lease younger than the cutoff, `.lease.orphaned-*`
# evidence files, or anything else in the sessions folder. Runs at most once a day unless --force.
# Best-effort: any failure is reported on stderr and the exit code stays 0 so a caller
# (the close hook) is never blocked by cleanup.
#
# Usage: prune-runtime-litter.sh [--dry-run] [--force] [--older-than-days N]
set -uo pipefail

IWE_ROOT="${IWE_ROOT:-$HOME/IWE}"
DAYS=7
DRY=0
FORCE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY=1; shift ;;
    --force) FORCE=1; shift ;;
    --older-than-days) DAYS="${2:-}"; shift 2 || exit 0 ;;
    *) echo "usage: prune-runtime-litter.sh [--dry-run] [--force] [--older-than-days N]" >&2; exit 0 ;;
  esac
done
case "$DAYS" in ''|*[!0-9]*|0) echo "prune-runtime-litter: older-than-days must be an integer >= 1" >&2; exit 0 ;; esac

RUNTIME="${IWE_RUNTIME_DIR:-$IWE_ROOT/.iwe-runtime}"
STAMP="$RUNTIME/.prune-runtime-litter.stamp"
if [ "$FORCE" -eq 0 ] && [ "$DRY" -eq 0 ] && [ -f "$STAMP" ] && [ -z "$(find "$STAMP" -mmin +1440 2>/dev/null)" ]; then
  exit 0
fi

# Stamp first: a sweep killed by a timeout must not retry (and delay a close) on every close.
[ "$DRY" -eq 0 ] && { mkdir -p "$RUNTIME" 2>/dev/null; : > "$STAMP" 2>/dev/null; }

removed_leases=0
SESS="$RUNTIME/sessions"
if [ -d "$SESS" ]; then
  while IFS= read -r -d '' lease; do
    sem="${lease%.lease}"
    [ -e "$sem" ] && continue   # live semaphore: the lease is in use
    # Quarantined or recovering sessions keep their lease for manual review.
    compgen -G "$sem.orphaned-*" >/dev/null && continue
    [ -e "$sem.recovery-pending" ] && continue
    if [ "$DRY" -eq 0 ]; then
      rm -f -- "$lease" || { echo "prune-runtime-litter: cannot remove $lease" >&2; continue; }
    fi
    removed_leases=$((removed_leases + 1))
  done < <(find "$SESS" -maxdepth 1 -type f -name '*.open.lease' -mmin "+$((DAYS * 1440))" -print0 2>/dev/null)
fi

CLI="$IWE_ROOT/${IWE_GOVERNANCE_REPO:-DS-my-strategy}/scripts/close_obligation.py"
tickets="not run"
if [ -f "$CLI" ]; then
  args=(prune-tickets --older-than-days "$DAYS")
  [ "$DRY" -eq 1 ] && args+=(--dry-run)
  if ! tickets=$(IWE_RUNTIME_DIR="$RUNTIME" python3 "$CLI" "${args[@]}" 2>&1); then
    echo "prune-runtime-litter: ticket prune failed: $tickets" >&2
    tickets="failed"
  fi
fi

echo "prune-runtime-litter: leases removed=$removed_leases dry_run=$DRY tickets=$tickets"
exit 0
