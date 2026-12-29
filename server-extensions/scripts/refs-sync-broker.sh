#!/usr/bin/env bash
# WP-530 Ф66 Требование А: refs-only sync broker (peer-session
# 2026-09-25-16-wp530-instant-sync-mandatory-reopen, round 3 with Codex,
# ArchGate-approved design). Fetches an EXPLICIT refspec per registered repo
# into refs/remotes/* only -- never touches the working tree or index, so a
# dirty/frozen canonical checkout (WP-520) is never an obstacle to VISIBILITY
# of a new origin commit. Merging into the working tree is a separate,
# unrelated stage (session-guard.sh's own freeze/isolate machinery already
# owns that) -- this script does not attempt it and never will. The
# registry (refs-sync-broker.repos.yaml) is trusted to name real remote-
# tracking destinations; this script itself REJECTS any entry that doesn't
# (cold review, 2026-09-26, Critical finding) rather than relying solely on
# registry review to keep that invariant.
#
# Honest scope limit (agreed in the peer session, not hidden): this is a
# short-poll broker (run on an interval by launchd/systemd/cron), not a real
# push-webhook. Detection latency is bounded by the poll interval, not
# instant. A push-triggered version would need a signal from the existing
# publish path (isolate-push.sh/ds-publish.sh) into this broker -- flagged as
# follow-up work in the WP-530 card, not implemented here (those scripts are
# used everywhere; wiring a new side-effect into them deserves its own
# reviewed change, not a rider on this one).
#
# Own state space, not a session-guard semaphore (Codex, round 3): this is a
# scheduled process like day-close-mechanical.sh, not an agent session. A
# non-blocking flock means a second concurrent invocation exits quietly
# instead of contending for or preempting the first; a stale heartbeat is an
# observability signal for a human, never an automatic license to steal the
# lock from a still-live process.
set -euo pipefail

IWE_ROOT="${IWE_ROOT:-$HOME/IWE}"
REGISTRY="${REFS_SYNC_REGISTRY:-$IWE_ROOT/scripts/refs-sync-broker.repos.yaml}"
# NOT $IWE_RUNTIME -- that env var is already claimed platform-wide (see
# .claude/settings.json) as an agent-runtime IDENTIFIER ("claude-code"), not
# a path; the same real-world bug already found and fixed in
# wp-reopen-gate.sh on 2026-09-26. Follow session-guard.sh's own convention:
# no env override, always $IWE_ROOT/.iwe-runtime.
STATE_DIR="$IWE_ROOT/.iwe-runtime/refs-sync-broker"
LOCK_FILE="$STATE_DIR/broker.lock"
HEARTBEAT_FILE="$STATE_DIR/heartbeat.json"
LOG_FILE="$STATE_DIR/broker.log"
STALE_AFTER_SECONDS="${REFS_SYNC_STALE_AFTER:-180}"   # ~3x the intended 60s poll interval
FETCH_TIMEOUT_SECONDS="${REFS_SYNC_FETCH_TIMEOUT:-30}"
LOG_MAX_BYTES="${REFS_SYNC_LOG_MAX_BYTES:-10485760}"
LOG_KEEP_BYTES="${REFS_SYNC_LOG_KEEP_BYTES:-1048576}"

mkdir -p "$STATE_DIR"

# Resolved once, used for the traversal check in run_once. Comparing a
# realpath'd candidate against the RAW $IWE_ROOT is a real bug on macOS,
# where /var is itself a symlink to /private/var -- mktemp-style paths stay
# unresolved while `pwd -P` resolves every symlink, so a perfectly legitimate
# path would (and did, caught by the smoke suite) fail the check. Both sides
# must go through the same resolution.
IWE_ROOT_RESOLVED=$(cd "$IWE_ROOT" 2>/dev/null && pwd -P) || IWE_ROOT_RESOLVED="$IWE_ROOT"

# Both the log file AND stderr (cold review's own tsekh-1 incident,
# 2026-09-26): systemd's journal only ever sees this process's stderr, not
# broker.log -- a FATAL written only to the file is invisible to
# `systemctl status`/journalctl, exactly the gap that let the missing-flock
# failure look silent from the operator's side even though the log file
# itself was accurate the whole time.
log() {
  local line
  line="$(date -u +%Y-%m-%dT%H:%M:%SZ) $*"
  printf '%s\n' "$line" >> "$LOG_FILE"
  printf '%s\n' "$line" >&2
}

# Bounds broker.log (WP-530 F167: it had reached 179 MB on tsekh-1). Called
# under the run lock. The previous log stays as broker.log.1. The new log keeps
# the last OK line of every repo ahead of the recent tail, because
# convergence-report.py reads this file for the last confirmed fetch of each
# repo, however old. A notify-peer line written between the copy and the
# rename survives only in broker.log.1.
rotate_log() {
  local size tmp
  [ -f "$LOG_FILE" ] || return 0
  size=$(wc -c < "$LOG_FILE" | tr -d ' ') || return 1
  [ "$size" -gt "$LOG_MAX_BYTES" ] || return 0
  rm -f "$LOG_FILE".tmp.*   # left by a run killed halfway
  tmp=$(mktemp "${LOG_FILE}.tmp.XXXXXX") || return 1
  if awk '$2 == "OK" { last[$3 " " $6] = $0 } END { for (key in last) print last[key] }' "$LOG_FILE" | sort > "$tmp" \
      && tail -c "$LOG_KEEP_BYTES" "$LOG_FILE" | sed 1d >> "$tmp" \
      && chmod 644 "$tmp" \
      && ln -f "$LOG_FILE" "${LOG_FILE}.1" \
      && mv -f "$tmp" "$LOG_FILE"; then
    log "ROTATED broker.log: was $size bytes, previous log kept as broker.log.1"
    return 0
  fi
  rm -f "$tmp"
  return 1
}

require_registry() {
  [ -f "$REGISTRY" ] || { echo "refs-sync-broker: registry not found: $REGISTRY" >&2; exit 1; }
}

# Validates and prints "path<TAB>remote<TAB>refspec<TAB>optional" per repo, one
# repo per line, to stdout -- but ONLY if every entry in the registry is
# valid. Any invalid entry (missing key, refspec not targeting
# refs/remotes/*, path escaping IWE_ROOT) fails the WHOLE call loudly (exit
# 1, nothing on stdout, reasons on stderr) rather than silently dropping
# just that one entry -- a partially-broken registry must not look like a
# healthy, narrower one (cold review, 2026-09-26, High finding: process
# substitution used to swallow this kind of parse failure entirely).
read_registry() {
  python3 -c "
import re, sys
try:
    import yaml
except ImportError:
    print('ERROR: pyyaml not available', file=sys.stderr)
    sys.exit(1)

with open(sys.argv[1]) as f:
    data = yaml.safe_load(f) or {}

repos = data.get('repos')
if not isinstance(repos, list) or not repos:
    print('ERROR: registry top-level \"repos\" must be a nonempty list', file=sys.stderr)
    sys.exit(1)

errors = []
lines = []
for i, repo in enumerate(repos):
    if not isinstance(repo, dict):
        errors.append(f'entry {i}: not a mapping')
        continue
    path = repo.get('path')
    refspec = repo.get('refspec')
    remote = repo.get('remote', 'origin')
    optional = repo.get('optional', False)
    if not isinstance(optional, bool):
        errors.append(f'entry {i}: optional must be a boolean')
        continue
    if not isinstance(remote, str) or not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._/-]*', remote):
        errors.append(f'entry {i}: invalid remote name')
        continue
    if not path or not isinstance(path, str):
        errors.append(f'entry {i}: missing or non-string \"path\"')
        continue
    if path.startswith('/') or any(c in path for c in '\\t\\r\\n') or '..' in path.split('/'):
        errors.append(f'entry {i} ({path}): \"path\" must not contain \"..\" segments')
        continue
    if not refspec or not isinstance(refspec, str):
        errors.append(f'entry {i} ({path}): missing or non-string \"refspec\"')
        continue
    dest = refspec.split(':', 1)[-1] if ':' in refspec else ''
    if any(c.isspace() for c in refspec) or not dest.startswith('refs/remotes/'):
        errors.append(f'entry {i} ({path}): refspec destination must target refs/remotes/*, got {refspec!r}')
        continue
    lines.append(f'{path}\t{remote}\t{refspec}\t{str(optional).lower()}')

if errors:
    for e in errors:
        print(f'ERROR: {e}', file=sys.stderr)
    sys.exit(1)

for line in lines:
    print(line)
" "$REGISTRY"
}

write_heartbeat() {
  local fetched="$1" failed="$2" status="$3" tmp
  tmp=$(mktemp "${HEARTBEAT_FILE}.tmp.XXXXXX")
  python3 -c "
import json, sys
print(json.dumps({'ts': int(sys.argv[1]), 'fetched': int(sys.argv[2]), 'failed': int(sys.argv[3]), 'status': sys.argv[4], 'pid': int(sys.argv[5])}))
" "$(date -u +%s)" "$fetched" "$failed" "$status" "$$" > "$tmp"
  mv -f "$tmp" "$HEARTBEAT_FILE"
}

# start_clock <kind> <safe path> <now>: records when a condition was first seen;
# keeps a running clock, replaces an unreadable one.
start_clock() {
  local file="$STATE_DIR/$1-first-seen.$2"
  if ! [[ "$(cat "$file" 2>/dev/null)" =~ ^[0-9]+$ ]]; then
    echo "$3" > "$file"
    log "EPISODE $2: $1"
  fi
}

# Ahead>0 and behind>0 together means real two-sided divergence, not a
# normal lag. Alert only (this script's whole contract is fetch-only);
# resolution is scripts/canon-reconcile-published.sh or a manual merge.
# Own commits are counted by content, not by SHA (WP-530 F167): ds-publish.sh
# delivers by cherry-pick, so a published commit keeps its old SHA locally.
# Two kinds of alert, each with its own clock:
#   divergence -- some own commits have no equivalent on the server (a squash
#                 or a rebuilt hot file also looks like this, so the message
#                 says "no same change found", not "unpublished");
#   stuck      -- all of them do. No work waits for delivery, but main no longer
#                 fast-forwards, and tsekh-1 has no other alarm for that
#                 (02.12: 2554 min). Reported on main only and much later.
# Debounced twice: age (must persist past the threshold of its kind, not a
# one-tick mid-rebase blip) and repeat interval (don't re-page every tick).
check_divergence_alert() {
  local path="$1" full_path="$2" remote_ref="$3" safe_path counts ahead behind branch head_sha remote_sha
  safe_path=$(printf '%s' "$path" | tr '/' '_')
  branch=$(git -C "$full_path" rev-parse --abbrev-ref HEAD 2>/dev/null) || branch=""
  # Both counts below must describe the same pair of commits: other processes
  # move HEAD and the remote ref while this one runs.
  head_sha=$(git -C "$full_path" rev-parse HEAD 2>/dev/null) || return 0
  remote_sha=$(git -C "$full_path" rev-parse "$remote_ref" 2>/dev/null) || return 0
  counts=$(git -C "$full_path" rev-list --left-right --count "$head_sha...$remote_sha" 2>/dev/null) || return 0
  read -r ahead behind <<< "$counts"
  if [ "${ahead:-0}" -eq 0 ] || [ "${behind:-0}" -eq 0 ]; then
    rm -f "$STATE_DIR/divergence-first-seen.$safe_path" "$STATE_DIR/stuck-first-seen.$safe_path"
    return 0
  fi

  # `git cherry` marks a commit "-" when the server has the same patch. It
  # skips merge commits, so subtracting keeps those counted as unpublished.
  local cherry published unpublished merges own_note
  if cherry=$(git -C "$full_path" cherry "$remote_sha" "$head_sha" 2>>"$LOG_FILE"); then
    published=$(printf '%s\n' "$cherry" | grep -c '^-') || true
    unpublished=$(( ahead - published ))
    merges=$(( ahead - $(printf '%s\n' "$cherry" | grep -c '^[-+]' || true) ))
    own_note="для ${unpublished} из ${ahead} своих коммитов на сервере не найдено такой же правки"
    [ "$merges" -eq 0 ] || own_note="${own_note} (в том числе слияний: ${merges})"
  else
    log "WARN $path: git cherry failed, the number of unpublished commits is unknown"
    unpublished=unknown
    own_note="своих коммитов ${ahead}, сколько из них уже на сервере, проверить не удалось"
  fi

  # Two independent clocks. "stuck" covers the whole time main cannot follow the
  # server, whatever the state of its own commits: a busy checkout gains and
  # delivers new ones all day, and restarting on each would hide a stuck main.
  local now kind first_seen alert_after age
  now=$(date +%s)
  case "$branch" in
    main|master) start_clock "stuck" "$safe_path" "$now" ;;
    *) rm -f "$STATE_DIR/stuck-first-seen.$safe_path" ;;
  esac
  if [ "$unpublished" = 0 ]; then
    rm -f "$STATE_DIR/divergence-first-seen.$safe_path"
    kind=stuck
    alert_after="${REFS_SYNC_STUCK_ALERT_AFTER_SECONDS:-21600}"
    own_note="для всех ${ahead} своих коммитов на сервере есть такая же правка, но копия сама не обновляется"
  else
    start_clock "divergence" "$safe_path" "$now"
    kind=divergence
    alert_after="${REFS_SYNC_DIVERGENCE_ALERT_AFTER_SECONDS:-1800}"
  fi
  first_seen=$(cat "$STATE_DIR/$kind-first-seen.$safe_path" 2>/dev/null) || return 0
  age=$(( now - first_seen ))
  [ "$age" -ge "$alert_after" ] || return 0

  local alert_state="$STATE_DIR/$kind-alerted.$safe_path" last_alert interval
  interval="${REFS_SYNC_DIVERGENCE_ALERT_INTERVAL_SECONDS:-21600}"
  last_alert=$(cat "$alert_state" 2>/dev/null || echo 0)
  [[ "$last_alert" =~ ^[0-9]+$ ]] || last_alert=0
  [ $(( now - last_alert )) -ge "$interval" ] || return 0
  # The counts and the advice describe one branch and one pair of commits: if
  # another process moved any of them meanwhile, leave the message to the next tick.
  if [ "$(git -C "$full_path" rev-parse --abbrev-ref HEAD 2>/dev/null)" != "$branch" ] \
      || [ "$(git -C "$full_path" rev-parse HEAD 2>/dev/null)" != "$head_sha" ] \
      || [ "$(git -C "$full_path" rev-parse "$remote_ref" 2>/dev/null)" != "$remote_sha" ]; then
    log "WARN $path: branch, HEAD or remote ref changed during the check, alert postponed"
    return 0
  fi
  echo "$now" > "$alert_state"

  log "DIVERGED $path: ahead=$ahead unpublished=$unpublished behind=$behind vs $remote_ref (age ${age}s)"
  local telegram_lib="$IWE_ROOT/DS-my-strategy/scripts/lib/telegram.sh"
  [ -f "$telegram_lib" ] || return 0
  # shellcheck disable=SC1090
  . "$telegram_lib"
  local host_label branch_note=""
  local advice="Что делать: попросите любого агента в чате: «Сведи репозиторий ${path} с общей версией». Он сверит сам и спросит вас только если нужен выбор."
  # The NixOS service PATH has no `hostname` binary, so the old fallback
  # printed a nameless "хост" for tsekh-1 (WP-568 Ф12, 05.11). Bash sets
  # HOSTNAME itself, without any external program.
  case "$(uname -s 2>/dev/null)" in
    Darwin) host_label="Мак" ;;
    *) host_label="${HOSTNAME%%.*}"; [ -n "$host_label" ] || host_label="сервер" ;;
  esac
  # A checkout left on a work branch (05.11: PACK-personal on a WP-518 branch)
  # is not the same case as a diverged main; name the branch so the reader
  # does not try to merge someone's unfinished work.
  case "$branch" in
    ""|HEAD|main|master) ;;
    *)
      branch_note=" (стоит на рабочей ветке ${branch})"
      advice="Что делать: ничего сейчас. Не сводить: это незаконченная работа на ветке; решение - у владельца этой работы."
      ;;
  esac
  # notify-digest-render.py (DS-my-strategy) matches "не слиты уже N мин".
  telegram_send "⚠️ ${host_label}: репозиторий ${path}${branch_note} разошёлся с сервером: ${own_note}; отстаёт на ${behind} серверных; не слиты уже $(( age / 60 )) мин. ${advice}" || true
}

run_once() {
  require_registry
  local registry_out fetched=0 failed=0
  registry_out=$(mktemp)
  if ! read_registry > "$registry_out" 2>>"$LOG_FILE"; then
    log "ABORT: registry validation failed, see errors above -- no repo was fetched this run"
    rm -f "$registry_out"
    write_heartbeat 0 0 "registry_invalid"
    exit 1
  fi

  local path remote refspec optional full_path resolved
  while IFS=$'\t' read -r path remote refspec optional; do
    [ -n "$path" ] || continue
    full_path="$IWE_ROOT/$path"
    # Belt-and-suspenders against the registry's own ".." guard: resolve the
    # real path and re-check it stays under IWE_ROOT (symlink escape, not
    # just a textual ".." segment) -- cold review, 2026-09-26, Medium finding.
    if resolved=$(cd "$full_path" 2>/dev/null && pwd -P); then
      case "$resolved" in
        "$IWE_ROOT_RESOLVED"|"$IWE_ROOT_RESOLVED"/*) : ;;
        *) log "SKIP $path: resolves outside IWE_ROOT ($resolved) -- refusing"; failed=$((failed + 1)); continue ;;
      esac
    fi
    if [ ! -e "$full_path/.git" ]; then
      if [ "$optional" = true ]; then
        log "SKIP $path: optional repository absent at $full_path"
      else
        log "FAIL $path: required repository absent at $full_path"
        failed=$((failed + 1))
      fi
      continue
    fi
    # One retry after a short pause: transient GitHub/SSH drops (publickey
    # denied, 30s hang) were clearing on the next attempt, and each single
    # failure paged Telegram via OnFailure. Worst case 2*timeout+pause stays
    # near one timer period; the run lock makes any overlap a quiet exit.
    local fetch_rc=0 attempt
    for attempt in 1 2; do
      fetch_rc=0
      GIT_TERMINAL_PROMPT=0 timeout --kill-after=5s "$FETCH_TIMEOUT_SECONDS" git -C "$full_path" fetch \
        --no-tags --no-recurse-submodules --no-auto-maintenance --no-write-fetch-head \
        --refmap= "$remote" "$refspec" >>"$LOG_FILE" 2>&1 || fetch_rc=$?
      [ "$fetch_rc" -eq 0 ] && break
      [ "$attempt" -eq 1 ] && { log "RETRY $path (attempt 1 exit $fetch_rc)"; sleep 3; }
    done
    if [ "$fetch_rc" -eq 0 ]; then
      fetched=$((fetched + 1))
      log "OK $path <- $remote $refspec"
      check_divergence_alert "$path" "$full_path" "${refspec#*:}"
    else
      failed=$((failed + 1))
      log "FAIL $path <- $remote $refspec (exit $fetch_rc after $attempt attempts, timeout ${FETCH_TIMEOUT_SECONDS}s)"
    fi
  done < "$registry_out"
  rm -f "$registry_out"
  if [ "$failed" -gt 0 ]; then
    write_heartbeat "$fetched" "$failed" "failed"
    return 1
  fi
  if [ "$fetched" -eq 0 ]; then
    log "FAIL: no repositories were fetched"
    write_heartbeat 0 0 "no_repositories"
    return 1
  fi
  write_heartbeat "$fetched" "$failed" "ok"
}

cmd_run() {
  # Not "SKIP: lock held" -- a missing flock binary looks EXACTLY like a
  # held lock to the check below (bash reports "command not found", exit
  # 127, which the `if ! flock ...` negation happily treats as "contended"),
  # and every run since would log a plausible-sounding SKIP forever while
  # never fetching anything -- silence that looks identical to healthy.
  # Live incident, 2026-09-26: tsekh-1's systemd unit PATH (commonPath in
  # modules/systemd-timers.nix) didn't include util-linux, so THIS exact
  # failure mode fired on every single invocation post-deploy.
  command -v flock >/dev/null 2>&1 || { log "FATAL: flock binary not found in PATH -- cannot take the run lock"; exit 1; }
  exec 9>"$LOCK_FILE"
  local lock_rc=0
  flock -n 9 || lock_rc=$?
  if [ "$lock_rc" -eq 1 ]; then
    log "SKIP: another broker instance holds the lock"
    return 0
  elif [ "$lock_rc" -ne 0 ]; then
    log "FATAL: flock failed (exit $lock_rc)"
    return "$lock_rc"
  fi
  # A log that cannot be rotated must not stop the sync itself.
  rotate_log || log "WARN: broker.log rotation failed"
  run_once
}

cmd_notify_peer() {
  # WP-530 (Codex, peer-session 2026-09-26-05-wp530-instant-sync-cleanup):
  # point improvement on top of the 60s poll -- fire-and-forget SSH nudge so
  # a fresh push is visible on the OTHER host in seconds instead of waiting
  # for its next poll tick. Deliberately NOT wired into ds-publish.sh/
  # isolate-push.sh here (those scripts are used everywhere -- Codex/Kimi,
  # same session: "wiring a new side-effect into them deserves its own
  # reviewed change, not a rider on this one", echoing the same call already
  # made for THIS script's own creation in Ф66). This subcommand exists so
  # that follow-up wiring has something ready to call; until then it is a
  # standalone, manually-invokable accelerator.
  #
  # No configured peer -- silent no-op, not an error. Most invocations of
  # this script (the 60s timer on either host) never call this subcommand at
  # all; this only matters for the rarer manual/future-wired call path, and
  # an unconfigured peer must never turn into a failure the caller has to
  # handle.
  local peer_host="${REFS_SYNC_PEER_HOST:-}"
  if [ -z "$peer_host" ]; then
    log "notify-peer: SKIP (REFS_SYNC_PEER_HOST not set -- feature not enabled on this host)"
    return 0
  fi
  if ! command -v ssh >/dev/null 2>&1; then
    log "notify-peer: FAIL peer=$peer_host reason=no_ssh_binary"
    return 1
  fi
  # BatchMode: never prompt for a password/passphrase -- a hung prompt on a
  # broken connection would block whatever just triggered this notify.
  # ConnectTimeout+outer timeout(+--kill-after, matching the fetch timeout's
  # own pattern above): this is a best-effort accelerator, not a dependency
  # -- it must give up fast, never hang the caller.
  #
  # The remote side backgrounds the actual `run` (nohup ... & disown; exit 0)
  # and returns immediately -- ssh here only confirms the nudge was
  # DELIVERED, not that the peer's full multi-repo fetch cycle finished
  # (cold review, 2026-09-26: waiting for completion would need a timeout
  # comfortably longer than the peer's own worst-case fetch budget, which
  # defeats the "fire-and-forget accelerator" this exists to be). `--` before
  # the host stops a value starting with `-` from being parsed as an ssh
  # option (e.g. `-oProxyCommand=...`).
  # Single-quoted on purpose: these expand on the REMOTE shell, not here.
  # shellcheck disable=SC2016
  local remote_cmd='IWE_ROOT="${IWE_ROOT:-$HOME/IWE}"; nohup bash "$IWE_ROOT/scripts/refs-sync-broker.sh" run >/dev/null 2>&1 & disown; exit 0'
  if timeout --kill-after=5s "${REFS_SYNC_NOTIFY_TIMEOUT_SECONDS:-10}" \
      ssh -o BatchMode=yes -o ConnectTimeout=5 -- "$peer_host" "$remote_cmd" \
      >/dev/null 2>&1; then
    log "notify-peer: OK peer=$peer_host (nudge delivered, peer's own run completes async)"
    return 0
  else
    local rc=$?
    log "notify-peer: FAIL peer=$peer_host exit=$rc (60s poll on the peer remains the fallback)"
    return 1
  fi
}

cmd_status() {
  if [ ! -f "$HEARTBEAT_FILE" ]; then
    echo "state=never_run"
    return 1
  fi
  local heartbeat_fields ts age status failed snapshot
  snapshot=$(cat "$HEARTBEAT_FILE")
  if ! heartbeat_fields=$(python3 -c '
import json, sys
data = json.loads(sys.argv[1])
assert isinstance(data.get("ts"), int) and data["ts"] > 0
assert isinstance(data.get("failed"), int) and data["failed"] >= 0
assert isinstance(data.get("status"), str)
print(data["ts"], data["failed"], data["status"])
' "$snapshot" 2>/dev/null); then
    echo "state=invalid_heartbeat"
    return 1
  fi
  read -r ts failed status <<< "$heartbeat_fields"
  age=$(( $(date -u +%s) - ts ))
  if [ "$age" -lt 0 ] || [ "$age" -gt "$STALE_AFTER_SECONDS" ]; then
    echo "state=stale age_seconds=$age"
    printf '%s\n' "$snapshot"
    return 1
  elif [ "$status" != ok ] || [ "$failed" -gt 0 ]; then
    echo "state=failed age_seconds=$age reason=$status"
    printf '%s\n' "$snapshot"
    return 1
  fi
  echo "state=fresh age_seconds=$age"
  printf '%s\n' "$snapshot"
}

main() {
  case "${1:-}" in
    run) cmd_run ;;
    status) cmd_status ;;
    notify-peer) cmd_notify_peer ;;
    *) echo "Usage: refs-sync-broker.sh run|status|notify-peer" >&2; exit 1 ;;
  esac
}

main "$@"
