#!/usr/bin/env bash
# ritual-hard-gate.sh -- TACT-01 hard pre-action ritual gate, NARROW scope
# (pilot decision 13.10.2026, peer-session
# MC-sessions:2026-10/13/2026-10-13-19-retroactive-ritual-gate, confirmed in
# follow-up chat the same day -- РП-484 Ф182).
#
# Scope (WP-561 F103, 05.12): the WP of this conversation's open session, or,
# before a session exists, the WP the pilot named in his own latest message.
# With a session the guard's opening verdict decides whether a Ritual is due;
# without one the first write asks to open a session. Reads and the opening
# bookkeeping (session mark, intent record, inbox triage) always pass. When
# no WP is bound at all, this hook stays silent -- ritual-pre-gate.sh (same
# PreToolUse point, warn-only) watches that case.
#
# Why PreToolUse and not UserPromptSubmit: verified same day
# (claude-code-guide agent, two rounds) that a UserPromptSubmit block
# rejects the prompt before the model ever runs -- the assistant gets no
# chance to compose the Ritual text itself, so the pilot would just be
# stuck resubmitting the same blocked message forever. PreToolUse fires
# AFTER the model has already started this turn (so it has had the chance
# to write the Ritual as plain text) and a deny here feeds back into the
# SAME turn (standard tool-denial semantics, same as destructive-guard.sh
# etc.) -- no new human message needed.
#
# Contract (Claude Code PreToolUse hook): stdin JSON {"tool_name",
# "session_id", "transcript_path", ...}. Returns
# {"hookSpecificOutput": {"hookEventName": "PreToolUse",
#  "permissionDecision": "deny", "permissionDecisionReason": "..."}}
# to block, or nothing (exit 0) to allow.

set -uo pipefail
export PATH="/run/current-system/sw/bin:/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

INPUT=$(cat)
[ -z "$INPUT" ] && exit 0

SESSION_ID=$(printf '%s' "$INPUT" | jq -r '.session_id // empty' 2>/dev/null)
TRANSCRIPT_PATH=$(printf '%s' "$INPUT" | jq -r '.transcript_path // empty' 2>/dev/null)
TOOL_NAME=$(printf '%s' "$INPUT" | jq -r '.tool_name // empty' 2>/dev/null)
[ -n "$SESSION_ID" ] && [ -n "$TRANSCRIPT_PATH" ] && [ -f "$TRANSCRIPT_PATH" ] || exit 0
# session_id feeds a filesystem path below (CONFIRMED_MARKER) -- reject
# anything outside the safe charset before that, not after (path traversal,
# found by peer-session shell-safety-critic 22.10.2026, WP-484).
case "$SESSION_ID" in
  *[!A-Za-z0-9._-]*) exit 0 ;;
esac

PROJECT_DIR="${CLAUDE_PROJECT_DIR:-$HOME/IWE}"
STATE_DIR="$PROJECT_DIR/.claude/state"
# ritual-confirmed-<session_id>: same OWN marker as ritual-pre-gate.sh (see
# that file's comment -- NOT ritual-shown-detector.sh's ritual-checked-*,
# which gets written on ANY ritual_status including "absent" and would
# permanently disarm this gate on the first Stop otherwise, cold-review
# 13.10.2026 Critical #1).
CONFIRMED_MARKER="$STATE_DIR/ritual-confirmed-$SESSION_ID"

# shellcheck source=lib/ritual-detect.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/ritual-detect.sh"

# WP-561 F103 (pilot decision 05.12, two Fable reviews): which WP and whether
# its Ritual is due come from this conversation's open session, not from chat
# text. Until 05.12 the gate read the number from the "latest user message",
# which after the first tool call is a tool result: it saw the WP only on the
# first action of a turn and, since reads pass without a Ritual (F92), almost
# never fired. Binding: lib/inbox_admission.py `binding` (shared with the inbox
# gate). Verdict: written by `session-guard.sh open` from the day ledger's last
# session close -- none (pause up to 3 days), reminder (longer or unknown),
# full (new WP).
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib"
# WP-484 F323 (06.12): refusals name the opening scripts by the copy the opening-step
# check trusts (lib/inbox_admission.py _trusted_script: <code root>/scripts/<name>).
# On the author's host IWE_SCRIPTS points at the template copy, which that check
# treats as a write, so a hint built from it led into the same refusal again.
OPENING_SCRIPTS="$(cd "$LIB_DIR/../../.." && pwd)/scripts"
[ -f "$OPENING_SCRIPTS/session-guard.sh" ] || OPENING_SCRIPTS="${IWE_SCRIPTS:-${HOME:-/nonexistent}/IWE/scripts}"
SESSIONS_DIR="${IWE_ROOT:-${HOME:-/nonexistent}/IWE}/.iwe-runtime/sessions"
# Silent passes leave one line here, so a fail-open is visible (Fable 05.12).
GATE_LOG="${IWE_RUNTIME_DIR:-${HOME:-/nonexistent}/IWE/.iwe-runtime}/ritual-hard-gate.log"
gate_log() {  # <event> <detail>
  { mkdir -p "$(dirname "$GATE_LOG")" \
      && printf '%s event=%s session=%s tool=%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" "$SESSION_ID" "$TOOL_NAME" "$2" >> "$GATE_LOG"; } 2>/dev/null || true
}
deny() {  # <reason>
  jq -n --arg reason "$1" \
    '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: $reason}}'
  exit 0
}
# Fail OPEN when the binding cannot be computed (same discipline as the
# "error" outcome below): a broken helper must not lock the pilot out.
if ! BIND=$(python3 "$LIB_DIR/inbox_admission.py" binding --session "$SESSION_ID" \
  --transcript "$TRANSCRIPT_PATH" --sessions-dir "$SESSIONS_DIR" </dev/null 2>/dev/null); then
  gate_log binding_failed "allowed"
  exit 0
fi
NAMED_WP=$(printf '%s' "$BIND" | jq -r '.wp // empty' 2>/dev/null)
VERDICT=$(printf '%s' "$BIND" | jq -r '.verdict // empty' 2>/dev/null)
SOURCE=$(printf '%s' "$BIND" | jq -r '.source // empty' 2>/dev/null)

[ -n "$NAMED_WP" ] || exit 0

# WP-484 Ф267 п.4: after compaction the Ritual text may be out of view. The
# agreed Ritual stored by `declare-intent.sh WP-N --ritual "..."` counts as
# shown: THIS conversation's id and the SAME WP, non-blank text, a valid
# agreed_at not in the future and not older than 72 h. The record is written by
# the agent itself: a reflex against re-asking, not proof of the pilot's word.
stored_ritual() {
  local decl="${IWE_RUNTIME_DIR:-${HOME:-/nonexistent}/IWE/.iwe-runtime}/intent-declarations/$SESSION_ID.json"
  [ "$(jq -rs --arg wp "$NAMED_WP" --arg sid "$SESSION_ID" '
    select(length == 1) | first | select(.session_id == $sid and .intent == $wp)
    | .ritual
    | select(type == "object" and ((.text // "") | type == "string" and test("\\S")))
    | .agreed_at as $at
    | (try ($at | fromdateiso8601) catch null) as $t
    | select($t != null and ($t | todate) == $at and $t <= now and now - $t <= 259200)
    | "yes"' "$decl" 2>/dev/null || true)" = "yes" ]
}
# WP-561 F92 (pilot decision 04.12.2026): a conversation that changes nothing
# needs no Ritual. Reads and the opening bookkeeping (session mark, intent
# record, inbox triage incl. the bound WP's card and INBOX.md) pass. A failed
# classification leaves KIND empty and counts as a write. WRITE_NOTE tells the
# agent why its call was taken for a write (WP-561 I-70: a `git -C "$W" fetch`
# was refused with no reason, so it could not know to spell the path out).
WRITE_NOTE=""
is_write() {
  local verdict reason
  verdict=$(printf '%s' "$INPUT" \
    | python3 "$LIB_DIR/write_call.py" classify --wp "$NAMED_WP" 2>/dev/null)
  case "$(printf '%s' "$verdict" | jq -r '.kind // empty' 2>/dev/null)" in read | bookkeeping) return 1 ;; esac
  reason=$(printf '%s' "$verdict" | jq -r '.reason // empty | .[0:200]' 2>/dev/null)
  [ -z "$reason" ] || WRITE_NOTE=" Вызов сочтён изменением: ${reason}."
  case "$reason" in *подстановк*) WRITE_NOTE="${WRITE_NOTE} Если это чтение, напиши путь прямо, без переменных." ;; esac
  return 0
}

# WP-561 I-70: the conversation had a session and its mark was set aside. A
# Ritual shown earlier does not stand in for the session. The slug is new on
# purpose: the guard derives the copy from conversation+WP+slug and refuses to
# re-enter a copy that has no mark.
if [ "$SOURCE" = "lost_session" ]; then
  is_write || exit 0
  gate_log lost_session "wp=$NAMED_WP denied"
  OLD_COPY=$(printf '%s' "$BIND" | jq -r '.worktree // empty' 2>/dev/null)
  deny "Отметка сессии этой беседы по ${NAMED_WP} потеряна: уборка сняла её как брошенную. Номер РП из сообщения пилота переходом не считается. Верни отметку командой «bash \"${OPENING_SCRIPTS}/session-guard.sh\" reclaim --agent claude-code»; если охранник откажет, открой сессию заново: bash \"${OPENING_SCRIPTS}/session-guard.sh\" open --wp ${NAMED_WP} --agent claude-code --slug ${NAMED_WP}-reopen-$(date +%s)-${RANDOM} --task \"<задача>\".${OLD_COPY:+ В прежней копии могли остаться несохранённые правки: ${OLD_COPY}.}${WRITE_NOTE}"
fi

if [ "$SOURCE" = "session" ]; then
  case "$VERDICT" in
    none) exit 0 ;;          # continuation after a short pause: no Ritual
    reminder | full) ;;
    *)                       # semaphore from a guard older than the verdict field
      gate_log no_verdict "wp=$NAMED_WP allowed"
      exit 0 ;;
  esac
  # The Ritual must name THIS WP: a marker or a Ritual shown for another WP of
  # the conversation does not cover it (second Fable review).
  SHOWN=$(python3 "$LIB_DIR/inbox_admission.py" ritual-shown --transcript "$TRANSCRIPT_PATH" \
    --wp "$NAMED_WP" </dev/null 2>/dev/null | jq -r 'if has("shown") then (.shown | tostring) else "" end' 2>/dev/null)  # `//` drops false
  case "$SHOWN" in
    true) exit 0 ;;
    false) ;;
    *) gate_log ritual_shown_failed "wp=$NAMED_WP allowed"; exit 0 ;;
  esac
  stored_ritual && exit 0
  is_write || exit 0
  case "$VERDICT" in
    full) WANTED="полный Ритуал (новый РП): роль, работа, РП, ставка, класс, метод, оценка, модель — и согласие пилота" ;;
    *) WANTED="короткое напоминание записанного в карточке (пауза больше 3 дней или дата прошлой сессии неизвестна): роль, РП, класс, метод, ставка, оценка — и подтверждение пилота" ;;
  esac
  deny "Ритуал по ${NAMED_WP}: при открытии сессии охранник решил, что нужен ${WANTED}. Покажи его текстом сейчас (строки «> **Роль Claude:**», «> **РП:** ${NAMED_WP} …», «> **Целевой переход состояния:**» и строка «Сессия» из вывода охранника), вместе с разбором почты и сверкой карточки, до вызова инструмента ${TOOL_NAME}. После согласия пилота запиши его: bash \"${OPENING_SCRIPTS}/declare-intent.sh\" ${NAMED_WP} --ritual \"<что согласовано>\" (действует 72 часа).${WRITE_NOTE}"
fi

# No session of this conversation yet, the pilot named the WP: the first
# write needs a session (a Ritual shown before the session still counts).
[ -f "$CONFIRMED_MARKER" ] && exit 0
ALREADY_SHOWN=$(ritual_block_present_now "$TRANSCRIPT_PATH")
if [ "$ALREADY_SHOWN" = "yes" ]; then
  mkdir -p "$STATE_DIR"
  : > "$CONFIRMED_MARKER"
  exit 0
fi
# Fail OPEN on "error" (transcript unreadable): only an explicit "no" denies
# (cold-review 13.10.2026 Critical #2).
[ "$ALREADY_SHOWN" = "error" ] && exit 0
stored_ritual && exit 0
is_write || exit 0
deny "Перед первым изменением по ${NAMED_WP} открой сессию одной командой из любой папки: bash \"${OPENING_SCRIPTS}/session-guard.sh\" open --wp ${NAMED_WP} --agent claude-code --task \"<задача>\". Охранник напечатает итог открытия: новые письма почты, дату прошлой сессии и нужен ли Ритуал. Затем разбери почту, сверь карточку и покажи пилоту одним сообщением.${WRITE_NOTE}"
