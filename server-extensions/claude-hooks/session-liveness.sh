#!/usr/bin/env bash
# session-liveness.sh -- SessionStart + UserPromptSubmit (WP-561, 24.12).
#
# A restarted or resumed conversation runs as a new OS process, but its session
# marks keep the old `pid:` until the next guarded write. The sweep then proves
# the owner "dead" and sets aside the mark of a working conversation. This hook
# hands the guard the current claude pid for every open mark of the conversation.
# With an up-to-date pid it only reads: no guard call, no write.
#
# Fail-open and silent: stdout of these events goes into the conversation.
set -uo pipefail
export PATH="${PATH:-}:/run/current-system/sw/bin:/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"

IWE_ROOT="${IWE_ROOT:-${CLAUDE_PROJECT_DIR:-$HOME/IWE}}"
SESSIONS_DIR="$IWE_ROOT/.iwe-runtime/sessions"
LOG="$IWE_ROOT/.iwe-runtime/logs/session-liveness.log"

log_line() {
  { mkdir -p "$(dirname "$LOG")" \
      && printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" >> "$LOG"; } 2>/dev/null || true
}

# Nearest ancestor whose program is claude. `comm` is a full path on macOS.
claude_pid() {
  local pid="$PPID" hops=0 comm
  while [ "$hops" -lt 8 ] && [[ "$pid" =~ ^[1-9][0-9]*$ ]]; do
    comm=$(ps -p "$pid" -o comm= 2>/dev/null)
    case "${comm##*/}" in *claude*) printf '%s\n' "$pid"; return 0 ;; esac
    pid=$(ps -p "$pid" -o ppid= 2>/dev/null | tr -d '[:space:]')
    hops=$((hops + 1))
  done
  return 1
}

field() { sed -n "s/^$2: //p" "$1" 2>/dev/null | head -1; }

SESSION_ID=$(jq -r '.session_id // empty' 2>/dev/null)
[[ "$SESSION_ID" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,255}$ ]] || exit 0

MARKS=$(grep -lxF "harness_session_id: $SESSION_ID" "$SESSIONS_DIR"/claude-code-*.open 2>/dev/null)
[ -n "$MARKS" ] || exit 0
if ! PID=$(claude_pid); then
  log_line "session=$SESSION_ID skipped: no claude process among the ancestors"
  exit 0
fi

while IFS= read -r mark; do
  recorded=$(field "$mark" pid)
  { [ -n "$recorded" ] && [ "$recorded" != "$PID" ]; } || continue
  host=$(field "$mark" host)
  { [ -z "$host" ] || [ "$host" = "$(uname -n)" ]; } || continue
  id=$(basename "$mark" .open)
  id="${id#claude-code-}"
  # The guard accepts a new owner only from the conversation that opened the mark.
  # A claude started from Codex inherits its thread id, which would disown the mark.
  out=$(env -u CODEX_THREAD_ID CLAUDE_CODE_SESSION_ID="$SESSION_ID" IWE_AGENT=claude-code \
    IWE_SESSION_TRANSITION_WAIT_SEC=1 \
    bash "$IWE_ROOT/scripts/session-guard.sh" heartbeat --agent claude-code \
    --session-id "$id" --owner-pid "$PID" 2>&1 </dev/null)
  rc=$?
  if [ "$(field "$mark" pid)" = "$PID" ]; then
    log_line "session=$SESSION_ID mark=$id pid $recorded -> $PID"
  elif [ "$rc" -eq 0 ]; then
    log_line "session=$SESSION_ID mark=$id pid $recorded kept: the guard did not accept pid $PID as the owner"
  else
    log_line "session=$SESSION_ID mark=$id pid $recorded kept: $(printf '%s' "$out" | tail -1)"
  fi
done <<< "$MARKS"
exit 0
