#!/usr/bin/env bash
# open-message-observer.sh -- WP-561 F110, observing only (pilot decision 09.12).
#
# After `session-guard.sh open` the agent must show the pilot the opening
# message (session line, WP mail, card changes) before changing anything.
# On 08.12 an agent skipped it and nothing noticed (mail I-47). The guard now
# prints the message ready-made and records what it must contain
# (scripts/session-open-message.py render -> .iwe-runtime/open-message/
# <conversation>.json). This hook checks, on the first write of the
# conversation after the opening, that the agent's messages since then carry
# the session id, the new mail entry numbers and the words "почта"/"карточка".
#
# It NEVER blocks: always exit 0, no stdout. A miss goes to stderr and to
# logs/open-message-would-block.jsonl, once per guard session. Turning it into
# a block is a separate pilot decision after a week of records (same rollout
# as ritual-pre-gate.sh).
#
# Contract (Claude Code PreToolUse hook): stdin JSON {"tool_name",
# "tool_input", "session_id", "transcript_path", ...}.

set -uo pipefail
export PATH="/run/current-system/sw/bin:/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

INPUT=$(cat)
[ -z "$INPUT" ] && exit 0

SESSION_ID=$(printf '%s' "$INPUT" | jq -r '.session_id // empty' 2>/dev/null)
TRANSCRIPT_PATH=$(printf '%s' "$INPUT" | jq -r '.transcript_path // empty' 2>/dev/null)
TOOL_NAME=$(printf '%s' "$INPUT" | jq -r '.tool_name // empty' 2>/dev/null)
[ -n "$SESSION_ID" ] && [ -n "$TRANSCRIPT_PATH" ] && [ -f "$TRANSCRIPT_PATH" ] || exit 0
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

# Only writes count: reads and the opening bookkeeping (mail triage, the WP
# card) happen before the message by design (WP-561 F92). A failed
# classification counts as a write, as in ritual-hard-gate.sh.
KIND=$(printf '%s' "$INPUT" | python3 "$HOOK_DIR/lib/write_call.py" classify --wp "$WP" 2>/dev/null \
  | jq -r '.kind // empty' 2>/dev/null)
case "$KIND" in read | bookkeeping) exit 0 ;; esac

RESULT=$(python3 "$HELPER" check --state-dir "$STATE_DIR" --conversation "$SESSION_ID" \
  --transcript "$TRANSCRIPT_PATH" </dev/null 2>/dev/null)
# Any outcome settles this guard session: shown, the first miss recorded, or a
# failed check (otherwise every later write would reparse the whole transcript).
: > "$DONE_MARKER" 2>/dev/null || true
[ "$(printf '%s' "$RESULT" | jq -r '.applies // false' 2>/dev/null)" = "true" ] || exit 0
[ "$(printf '%s' "$RESULT" | jq -r '.shown // false' 2>/dev/null)" = "true" ] && exit 0

MISSING=$(printf '%s' "$RESULT" | jq -c '.missing // []' 2>/dev/null || echo '[]')
echo "open-message-observer: WOULD BLOCK tool=${TOOL_NAME} session=${GUARD_SID} -- сообщение об открытии не показано пилоту до первой записи; нет: ${MISSING} (только наблюдение, РП-561 Ф110)" >&2
LOG="${IWE_OPEN_MESSAGE_LOG:-${HOME:-/nonexistent}/IWE/logs/open-message-would-block.jsonl}"
mkdir -p "$(dirname "$LOG")" 2>/dev/null || exit 0
jq -nc --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg conv "$SESSION_ID" --arg sid "$GUARD_SID" \
  --arg wp "$WP" --arg tool "$TOOL_NAME" --argjson missing "$MISSING" \
  '{ts: $ts, event: "would_block", conversation: $conv, guard_session_id: $sid, wp: $wp, tool: $tool, missing: $missing}' \
  >> "$LOG" 2>/dev/null || true
exit 0
