#!/usr/bin/env bash
# open-message-observer.sh -- WP-561 F110 opening-message gate (pilot 09.12:
# «включай и явно пиши РП»). The file keeps its first name; since 09.12 it stops.
#
# After `session-guard.sh open` the agent must show the pilot the opening
# message before changing anything. The message is the receipt of the
# binding: which WP the change goes to (first line), the session line, new
# mail if any, card changes. On 08.12 an agent skipped it and nothing noticed
# (mail I-47). The guard prints the message ready-made and records it
# (scripts/session-open-message.py render -> .iwe-runtime/open-message/
# <conversation>.json).
#
# On the first write of the conversation after the opening, this hook denies
# the call unless the agent's messages since the opening carry the guard
# session id and the WP number. The refusal carries the block; the agent shows
# it and retries, and the retry passes (one stop per guard session, see below).
# No pilot word is needed. Events go to logs/open-message-gate.jsonl:
# blocked, passed_unconfirmed (retry passed, the block not yet seen in the
# transcript).
#
# Fails OPEN: no state, an unsafe id, a failed check -> the call passes and the
# guard session is settled (no reparse on every later write).
#
# Contract (Claude Code PreToolUse hook): stdin JSON {"tool_name",
# "tool_input", "session_id", "transcript_path", ...}; a refusal is the
# permissionDecision "deny" JSON on stdout, built with jq.

set -uo pipefail
export PATH="/run/current-system/sw/bin:/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

INPUT=$(cat)
[ -z "$INPUT" ] && exit 0

SESSION_ID=$(printf '%s' "$INPUT" | jq -r '.session_id // empty' 2>/dev/null)
TRANSCRIPT_PATH=$(printf '%s' "$INPUT" | jq -r '.transcript_path // empty' 2>/dev/null)
TOOL_NAME=$(printf '%s' "$INPUT" | jq -r '.tool_name // empty' 2>/dev/null)
[ -n "$SESSION_ID" ] && [ -n "$TRANSCRIPT_PATH" ] && [ -f "$TRANSCRIPT_PATH" ] || exit 0
# A subagent's calls carry the parent's session and transcript, but its own
# text never lands there: it could never clear the stop. The parent shows the block.
[ -z "$(printf '%s' "$INPUT" | jq -r '.agent_id // empty' 2>/dev/null)" ] || exit 0
case "$SESSION_ID" in
  *[!A-Za-z0-9._-]*) exit 0 ;;
esac

# Same root as the writer (session-guard.sh: $IWE_ROOT/.iwe-runtime/open-message).
RUNTIME_DIR="${IWE_RUNTIME_DIR:-${IWE_ROOT:-${HOME:-/nonexistent}/IWE}/.iwe-runtime}"
STATE_DIR="$RUNTIME_DIR/open-message"
[ -f "$STATE_DIR/$SESSION_ID.json" ] || exit 0

HOOK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CODE_ROOT="$(cd "$HOOK_DIR/../.." && pwd)"
HELPER="$CODE_ROOT/scripts/session-open-message.py"
[ -f "$HELPER" ] || exit 0

GUARD_SID=$(jq -r '.guard_session_id // empty' "$STATE_DIR/$SESSION_ID.json" 2>/dev/null)
WP=$(jq -r '.wp // empty' "$STATE_DIR/$SESSION_ID.json" 2>/dev/null)
case "$GUARD_SID" in
  "" | *[!A-Za-z0-9._-]*) exit 0 ;;
esac
DONE_MARKER="$STATE_DIR/$GUARD_SID.done"
[ -f "$DONE_MARKER" ] && exit 0
# The stop belongs to an open session only: once it is closed (or its mark is
# gone), nothing is left to bind, and the close runner's own writes pass.
set -- "$RUNTIME_DIR"/sessions/*-"$GUARD_SID".open
[ -e "$1" ] || { : > "$DONE_MARKER" 2>/dev/null; exit 0; }

# Only writes count: reads and the opening bookkeeping (mail triage, the WP
# card) happen before the message by design (WP-561 F92). A failed
# classification counts as a write, as in ritual-hard-gate.sh.
KIND=$(printf '%s' "$INPUT" | python3 "$HOOK_DIR/lib/write_call.py" classify --wp "$WP" 2>/dev/null \
  | jq -r '.kind // empty' 2>/dev/null)
case "$KIND" in read | bookkeeping) exit 0 ;; esac

RESULT=$(python3 "$HELPER" check --state-dir "$STATE_DIR" --conversation "$SESSION_ID" \
  --transcript "$TRANSCRIPT_PATH" </dev/null 2>/dev/null)
if [ "$(printf '%s' "$RESULT" | jq -r '.applies // false' 2>/dev/null)" != "true" ] \
  || [ "$(printf '%s' "$RESULT" | jq -r '.shown // false' 2>/dev/null)" = "true" ]; then
  : > "$DONE_MARKER" 2>/dev/null || true
  exit 0
fi

MISSING=$(printf '%s' "$RESULT" | jq -c '.missing // []' 2>/dev/null || echo '[]')
MESSAGE=$(printf '%s' "$RESULT" | jq -r '.message // empty' 2>/dev/null)
LOG="${IWE_OPEN_MESSAGE_LOG:-${HOME:-/nonexistent}/IWE/logs/open-message-gate.jsonl}"
log_event() {  # <event>
  mkdir -p "$(dirname "$LOG")" 2>/dev/null || return 0
  jq -nc --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg ev "$1" --arg conv "$SESSION_ID" --arg sid "$GUARD_SID" \
    --arg wp "$WP" --arg tool "$TOOL_NAME" --argjson missing "$MISSING" \
    '{ts: $ts, event: $ev, conversation: $conv, guard_session_id: $sid, wp: $wp, tool: $tool, missing: $missing}' \
    >> "$LOG" 2>/dev/null || true
}
# One stop per guard session. The agent's text written right before a tool
# call may reach the transcript only later (seen live 09.12), so a block the
# agent did show can be invisible here; a second stop would then need the
# pilot to type something. The retry after a refusal passes and is logged as
# unconfirmed for the weekly count.
DENIED_MARKER="$STATE_DIR/$GUARD_SID.denied"
if [ -f "$DENIED_MARKER" ]; then
  log_event passed_unconfirmed
  : > "$DONE_MARKER" 2>/dev/null || true
  exit 0
fi
# Without the marker the retry would be stopped again: fail open instead.
: > "$DENIED_MARKER" 2>/dev/null || exit 0
log_event blocked
jq -n --arg wp "$WP" --arg sid "$GUARD_SID" --arg tool "$TOOL_NAME" --arg msg "$MESSAGE" \
  '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny",
    permissionDecisionReason: ("Сначала покажи пилоту сообщение об открытии сессии " + $sid + " по " + $wp
      + " (РП-561 Ф110): к какому РП привязано изменение. Покажи текстом блок ниже как есть, затем повтори вызов " + $tool
      + ". Ответ пилота ждать, только если в блоке написано «Ответ пилота: нужен».\n\n" + $msg)}}'
exit 0
