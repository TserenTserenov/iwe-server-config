#!/usr/bin/env bash
# prune-runtime-litter.sh -- WP-484 F351 item 4: runtime litter that never had a cleaner.
#
#   1. session leases `<semaphore>.open.lease` whose `<semaphore>.open` is gone
#      (closed/orphaned sessions left 76 of them next to 3 live marks);
#   2. close tickets older than N days (close_obligation.py prune-tickets);
#   3. quarantined sessions whose every record `<semaphore>.open.orphaned-*` /
#      `.open.lease.orphaned-*` is older than 30 days (IWE_QUARANTINE_ARCHIVE_DAYS): nobody
#      reviews the quarantine (280 records since July on the server, 14.12), so the pilot
#      decided 14.12 (WP-484 F351, D-24) that such a session is released: its records and
#      lease are moved -- not deleted -- to `sessions-quarantine-archive/<YYYY-MM>/` and the
#      move is logged in `archived.log` there. A live `.open` of the same name, a recovery in
#      progress, an `orphaned-scheduled-drained` mark or any younger record keeps the whole
#      session in place. heal / recover-orphaned no longer see an archived session.
#
# Never touches a lease with a live `.open`, a lease younger than the cutoff, a quarantine record
# younger than its cutoff, or anything else in the sessions folder. Runs at most once a day unless --force.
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

QDAYS="${IWE_QUARANTINE_ARCHIVE_DAYS:-30}"
case "$QDAYS" in ''|*[!0-9]*|0) echo "prune-runtime-litter: IWE_QUARANTINE_ARCHIVE_DAYS must be an integer >= 1" >&2; QDAYS="" ;; esac
archived=0
QARCHIVE="$RUNTIME/sessions-quarantine-archive"

# Decided per session, not per file: every quarantine record of the session must be older
# than the cutoff, otherwise its records and lease stay together for review.
_quarantine_session_ready() {  # <base .open path>
  local base="$1" sibling
  [ -e "$base" ] && return 1                       # the same session is live again
  [ -e "$base.recovery-pending" ] && return 1
  for sibling in "$base".orphaned-* "$base".lease.orphaned-*; do
    [ -e "$sibling" ] || continue
    case "$sibling" in *.recovery-pending|*.orphaned-scheduled-drained) return 1 ;; esac
    [ -n "$(find "$sibling" -maxdepth 0 -mmin "+$((QDAYS * 1440))" 2>/dev/null)" ] || return 1
  done
  return 0
}

_archive_quarantine_session() {  # <base .open path>; moves every record and the lease, logs them
  local base="$1" first="" month dest file moved=()
  for file in "$base".orphaned-* "$base".lease.orphaned-*; do
    [ -e "$file" ] && { first="$file"; break; }
  done
  month=$(date -r "$first" +%Y-%m 2>/dev/null) || month=unknown
  dest="$QARCHIVE/$month"
  mkdir -p "$dest" || { echo "prune-runtime-litter: cannot create $dest" >&2; return 1; }
  for file in "$base".orphaned-* "$base".lease.orphaned-* "$base.lease"; do
    [ -e "$file" ] || continue
    mv -n -- "$file" "$dest/" 2>/dev/null
    if [ -e "$file" ]; then
      echo "prune-runtime-litter: cannot archive $file" >&2
      continue
    fi
    moved+=("${file##*/}")
  done
  [ "${#moved[@]}" -gt 0 ] || return 1
  # Archiving is the release of a quarantined session (pilot 14.12): keep a trace of it.
  printf '%s\tarchived after %s days\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$QDAYS" "${moved[*]}" \
    >>"$QARCHIVE/archived.log" 2>/dev/null
  archived=$((archived + ${#moved[@]}))
}

if [ -d "$SESS" ] && [ -n "$QDAYS" ]; then
  bases=()
  while IFS= read -r -d '' record; do
    base="${record%%.orphaned-*}"
    base="${base%.lease}"
    case "$base" in *.open) ;; *) continue ;; esac
    case " ${bases[*]+"${bases[*]}"} " in *" $base "*) continue ;; esac
    bases+=("$base")
  done < <(find "$SESS" -maxdepth 1 -type f -name '*.open*.orphaned-*' -mmin "+$((QDAYS * 1440))" -print0 2>/dev/null)
  for base in "${bases[@]+"${bases[@]}"}"; do
    _quarantine_session_ready "$base" || continue
    if [ "$DRY" -eq 1 ]; then
      for file in "$base".orphaned-* "$base".lease.orphaned-* "$base.lease"; do
        [ -e "$file" ] && archived=$((archived + 1))
      done
    else
      _archive_quarantine_session "$base"
    fi
  done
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

echo "prune-runtime-litter: leases removed=$removed_leases quarantine archived=$archived dry_run=$DRY tickets=$tickets"
exit 0
