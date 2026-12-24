#!/bin/bash
# test-ritual-hard-gate-narrow.sh -- ritual-hard-gate.sh (PreToolUse, narrow
# scope, РП-484 Ф182, 13.10.2026). Denies only when the PILOT themselves
# named a WP (РП-NNN/WP-NNN) in a user message AND no Ritual block has
# appeared yet in the transcript. No nontriviality threshold applies here
# (unlike ritual_detect_status / ritual-pre-gate.sh) -- it must catch the
# very first tool call of a session.

set -uo pipefail

HOOK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HOOK="$HOOK_DIR/ritual-hard-gate.sh"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

PASS=0
FAIL=0
check() {
  local desc="$1" want="$2" got="$3"
  if [ "$want" = "$got" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL: $desc (ожидалось '$want', получено '$got')"; fi
}

write_transcript() {  # write_transcript <path> <user_text> [assistant_ritual_text]
  local path="$1" user_text="$2" ritual_text="${3:-}"
  python3 - "$path" "$user_text" "$ritual_text" <<'PY'
import json, sys
path, user_text, ritual_text = sys.argv[1], sys.argv[2], sys.argv[3]
rows = [{"type": "user", "message": {"content": user_text}}]
if ritual_text:
    rows.append({"type": "assistant", "message": {"content": [{"type": "text", "text": ritual_text}]}})
with open(path, "w", encoding="utf-8") as f:
    for r in rows:
        f.write(json.dumps(r, ensure_ascii=False) + "\n")
PY
}

run_hook() {  # run_hook <project> <transcript> <session> <tool>
  printf '{"session_id":"%s","transcript_path":"%s","tool_name":"%s"}' "$3" "$2" "$4" |
    CLAUDE_PROJECT_DIR="$1" IWE_RUNTIME_DIR="$1/runtime" IWE_ROOT="$1" bash "$HOOK"
}

write_decl() {  # write_decl <project> <session> <intent> <ritual_agreed_at or empty>
  mkdir -p "$1/runtime/intent-declarations"
  jq -nc --arg s "$2" --arg i "$3" --arg at "$4" \
    '{session_id: $s, intent: $i, declared_at: "2026-10-29T10:00:00Z"} + (if $at != "" then {ritual: {text: "agreed", agreed_at: $at}} else {} end)' \
    > "$1/runtime/intent-declarations/$2.json"
}

decision_of() {
  if printf '%s' "$1" | jq -e '.hookSpecificOutput.permissionDecision == "deny"' >/dev/null 2>&1; then
    echo deny
  else
    echo allow
  fi
}

RITUAL_TEXT="> **Роль пользователя:** x
> **РП:** y
> **Целевой переход состояния:** z"

# === pilot named WP-N, no ritual shown yet -> deny ===
P1="$TMP_DIR/p1"; mkdir -p "$P1/.claude/state"
write_transcript "$P1/t.jsonl" "сделай что-то по РП-484"
check "WP named, no ritual: denies" deny "$(decision_of "$(run_hook "$P1" "$P1/t.jsonl" sess-1 Bash)")"

# === pilot named WP-N, ritual already shown -> allow, writes confirmed marker ===
P2="$TMP_DIR/p2"; mkdir -p "$P2/.claude/state"
write_transcript "$P2/t.jsonl" "сделай что-то по WP-484" "$RITUAL_TEXT"
check "WP named, ritual shown: allows" allow "$(decision_of "$(run_hook "$P2" "$P2/t.jsonl" sess-2 Bash)")"
check "WP named, ritual shown: writes its own ritual-confirmed marker" yes \
  "$([ -f "$P2/.claude/state/ritual-confirmed-sess-2" ] && echo yes || echo no)"

# === WP-484 Ф267 п.4: Ritual stored in the conversation record counts as shown ===
NOW=$(date -u +%Y-%m-%dT%H:%M:%SZ)
R1="$TMP_DIR/r1"; mkdir -p "$R1/.claude/state"
write_transcript "$R1/t.jsonl" "продолжай по РП-484"
write_decl "$R1" sess-r1 WP-484 "$NOW"
check "stored Ritual for the same WP: allows" allow "$(decision_of "$(run_hook "$R1" "$R1/t.jsonl" sess-r1 Bash)")"
check "stored Ritual: writes no WP-less confirmed marker" no \
  "$([ -f "$R1/.claude/state/ritual-confirmed-sess-r1" ] && echo yes || echo no)"

R2="$TMP_DIR/r2"; mkdir -p "$R2/.claude/state"
write_transcript "$R2/t.jsonl" "продолжай по РП-485"
write_decl "$R2" sess-r2 WP-484 "$NOW"
check "stored Ritual for ANOTHER WP: still denies" deny "$(decision_of "$(run_hook "$R2" "$R2/t.jsonl" sess-r2 Bash)")"

R3="$TMP_DIR/r3"; mkdir -p "$R3/.claude/state"
write_transcript "$R3/t.jsonl" "продолжай по РП-484"
write_decl "$R3" sess-r3 WP-484 ""
check "intent declared without a Ritual: still denies" deny "$(decision_of "$(run_hook "$R3" "$R3/t.jsonl" sess-r3 Bash)")"

R4="$TMP_DIR/r4"; mkdir -p "$R4/.claude/state"
write_transcript "$R4/t.jsonl" "продолжай по РП-484"
write_decl "$R4" sess-r4 WP-484 "yesterday"
check "malformed agreed_at: still denies" deny "$(decision_of "$(run_hook "$R4" "$R4/t.jsonl" sess-r4 Bash)")"

R5="$TMP_DIR/r5"; mkdir -p "$R5/.claude/state"
write_transcript "$R5/t.jsonl" "продолжай по РП-484"
write_decl "$R5" other-session WP-484 "$NOW"
check "Ritual stored under another conversation id: still denies" deny "$(decision_of "$(run_hook "$R5" "$R5/t.jsonl" sess-r5 Bash)")"


# a record under the right file name but carrying another conversation's id
R6="$TMP_DIR/r6"; mkdir -p "$R6/.claude/state"
write_transcript "$R6/t.jsonl" "продолжай по РП-484"
write_decl "$R6" sess-r6 WP-484 "$NOW"
jq '.session_id = "other-session"' "$R6/runtime/intent-declarations/sess-r6.json" > "$R6/x.json" \
  && mv "$R6/x.json" "$R6/runtime/intent-declarations/sess-r6.json"
check "inner session_id of another conversation: still denies" deny "$(decision_of "$(run_hook "$R6" "$R6/t.jsonl" sess-r6 Bash)")"

R7="$TMP_DIR/r7"; mkdir -p "$R7/.claude/state"
write_transcript "$R7/t.jsonl" "продолжай по РП-484"
write_decl "$R7" sess-r7 WP-484 "$(date -u -v-5d +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d '5 days ago' +%Y-%m-%dT%H:%M:%SZ)"
check "Ritual older than 72 h: still denies" deny "$(decision_of "$(run_hook "$R7" "$R7/t.jsonl" sess-r7 Bash)")"

R8="$TMP_DIR/r8"; mkdir -p "$R8/.claude/state"
write_transcript "$R8/t.jsonl" "продолжай по РП-484"
write_decl "$R8" sess-r8 WP-484 "$(date -u -v+2d +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d '2 days' +%Y-%m-%dT%H:%M:%SZ)"
check "agreed_at in the future: still denies" deny "$(decision_of "$(run_hook "$R8" "$R8/t.jsonl" sess-r8 Bash)")"

R9="$TMP_DIR/r9"; mkdir -p "$R9/.claude/state"
write_transcript "$R9/t.jsonl" "продолжай по РП-484"
write_decl "$R9" sess-r9 WP-484 "2026-99-99T99:99:99Z"
check "calendar-invalid agreed_at: still denies" deny "$(decision_of "$(run_hook "$R9" "$R9/t.jsonl" sess-r9 Bash)")"

R10="$TMP_DIR/r10"; mkdir -p "$R10/.claude/state"
write_transcript "$R10/t.jsonl" "продолжай по РП-484"
write_decl "$R10" sess-r10 WP-484 "$NOW"
jq '.ritual.text = "   "' "$R10/runtime/intent-declarations/sess-r10.json" > "$R10/x.json" \
  && mv "$R10/x.json" "$R10/runtime/intent-declarations/sess-r10.json"
check "blank Ritual text: still denies" deny "$(decision_of "$(run_hook "$R10" "$R10/t.jsonl" sess-r10 Bash)")"

R12="$TMP_DIR/r12"; mkdir -p "$R12/.claude/state"
write_transcript "$R12/t.jsonl" "продолжай по РП-484"
write_decl "$R12" sess-r12 WP-484 "2026-02-30T10:00:00Z"
check "non-existent calendar day (normalised by jq): still denies" deny "$(decision_of "$(run_hook "$R12" "$R12/t.jsonl" sess-r12 Bash)")"

R13="$TMP_DIR/r13"; mkdir -p "$R13/.claude/state"
write_transcript "$R13/t.jsonl" "продолжай по РП-484"
write_decl "$R13" sess-r13 WP-484 "$NOW"
echo '{}' >> "$R13/runtime/intent-declarations/sess-r13.json"
check "record followed by a second JSON document: still denies" deny "$(decision_of "$(run_hook "$R13" "$R13/t.jsonl" sess-r13 Bash)")"

# the agreement is per WP and re-checked on every call: same session, next WP named
R11="$TMP_DIR/r11"; mkdir -p "$R11/.claude/state"
write_transcript "$R11/t.jsonl" "продолжай по РП-484"
write_decl "$R11" sess-r11 WP-484 "$NOW"
check "same session, stored WP named: allows" allow "$(decision_of "$(run_hook "$R11" "$R11/t.jsonl" sess-r11 Bash)")"
write_transcript "$R11/t.jsonl" "а теперь РП-485"
check "same session, next WP named: denies (agreement does not carry over)" deny "$(decision_of "$(run_hook "$R11" "$R11/t.jsonl" sess-r11 Bash)")"

# === compaction summary names a WP, the pilot's own last message does not -> allow ===
C1="$TMP_DIR/c1"; mkdir -p "$C1/.claude/state"
python3 - "$C1/t.jsonl" <<'PY'
import json, sys
rows = [
    {"type": "user", "message": {"content": "делайте"}},
    {"type": "user", "isCompactSummary": True, "message": {"content": "This session is being continued... РП-484 Ф267"}},
]
with open(sys.argv[1], "w", encoding="utf-8") as f:
    for r in rows:
        f.write(json.dumps(r, ensure_ascii=False) + "\n")
PY
check "compaction summary naming a WP is not the pilot naming it: allows" allow "$(decision_of "$(run_hook "$C1" "$C1/t.jsonl" sess-c1 Bash)")"

C2="$TMP_DIR/c2"; mkdir -p "$C2/.claude/state"
python3 - "$C2/t.jsonl" <<'PY'
import json, sys
rows = [
    {"type": "user", "isCompactSummary": True, "message": {"content": "summary: РП-484 Ф267"}},
    {"type": "user", "message": {"content": "продолжай РП-484"}},
]
with open(sys.argv[1], "w", encoding="utf-8") as f:
    for r in rows:
        f.write(json.dumps(r, ensure_ascii=False) + "\n")
PY
check "pilot names the WP after a compaction summary: still denies" deny "$(decision_of "$(run_hook "$C2" "$C2/t.jsonl" sess-c2 Bash)")"

# === pilot did NOT name any WP -> allow (out of scope for this narrow gate) ===
P3="$TMP_DIR/p3"; mkdir -p "$P3/.claude/state"
write_transcript "$P3/t.jsonl" "сделай что-то без номера"
check "no WP named: allows (narrow scope only)" allow "$(decision_of "$(run_hook "$P3" "$P3/t.jsonl" sess-3 Bash)")"

# === already-confirmed session (own marker set) -> allow regardless ===
P4="$TMP_DIR/p4"; mkdir -p "$P4/.claude/state"
write_transcript "$P4/t.jsonl" "сделай что-то по РП-484"
touch "$P4/.claude/state/ritual-confirmed-sess-4"
check "already-confirmed session: allows (skipped)" allow "$(decision_of "$(run_hook "$P4" "$P4/t.jsonl" sess-4 Bash)")"

# === cold-review Critical #1 regression: Stop hook's ritual-checked-*
# marker (written even on "absent") must NOT disarm this gate. ===
P5="$TMP_DIR/p5"; mkdir -p "$P5/.claude/state"
write_transcript "$P5/t.jsonl" "сделай что-то по РП-484"
touch "$P5/.claude/state/ritual-checked-sess-5"
check "ritual-checked marker (Stop hook's, absent status) does not disarm this gate" deny \
  "$(decision_of "$(run_hook "$P5" "$P5/t.jsonl" sess-5 Bash)")"

# === cold-review Critical #2 regression: a transcript that raises on read
# (invalid UTF-8, not just a malformed JSON line -- read_transcript()
# already tolerates those per-line) must fail OPEN (allow), not deny, in
# BOTH ritual_prompt_names_wp and ritual_block_present_now. ===
P6="$TMP_DIR/p6"; mkdir -p "$P6/.claude/state"
printf '\xff\xfe\x00invalid utf-8 garbage\x80\x81' > "$P6/t.jsonl"
check "unreadable transcript: allows (fails open, not closed)" allow \
  "$(decision_of "$(run_hook "$P6" "$P6/t.jsonl" sess-6 Bash)")"

# === only the MOST RECENT user message is scoped in -- an old WP mention
# earlier in the session must not arm the gate for an unrelated later call
# (cold-review High #3 narrowing). ===
P7="$TMP_DIR/p7"; mkdir -p "$P7/.claude/state"
python3 - "$P7/t.jsonl" <<'PY'
import json, sys
rows = [
    {"type": "user", "message": {"content": "сделай что-то по РП-484"}},
    {"type": "assistant", "message": {"content": [{"type": "text", "text": "ок"}]}},
    {"type": "user", "message": {"content": "теперь без номера, другая просьба"}},
]
with open(sys.argv[1], "w", encoding="utf-8") as f:
    for r in rows:
        f.write(json.dumps(r, ensure_ascii=False) + "\n")
PY
check "old WP mention, unrelated latest message: allows" allow \
  "$(decision_of "$(run_hook "$P7" "$P7/t.jsonl" sess-7 Bash)")"

# === incident 2026-10-20: a tool-injected synthetic "user" turn (Skill
# output, isMeta=true) mentions a WP number inside its own documentation
# text -- this is NOT the pilot naming a WP and must not arm the gate. ===
P8="$TMP_DIR/p8"; mkdir -p "$P8/.claude/state"
python3 - "$P8/t.jsonl" <<'PY'
import json, sys
rows = [
    {"type": "user", "message": {"content": "давай пройдем полную сессию стратегирования"}},
    {"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "toolu_1", "name": "Skill", "input": {}}]}},
    {"type": "user", "isMeta": True, "sourceToolUseID": "toolu_1",
     "message": {"content": [{"type": "text", "text": "Base directory for this skill: /home/tseren/IWE/.claude/skills/strategy-session\n\nsee WP-481 as an example"}]}},
]
with open(sys.argv[1], "w", encoding="utf-8") as f:
    for r in rows:
        f.write(json.dumps(r, ensure_ascii=False) + "\n")
PY
check "Skill isMeta injection mentions WP, real pilot message does not: allows" allow \
  "$(decision_of "$(run_hook "$P8" "$P8/t.jsonl" sess-8 Bash)")"

# === WP-561 F92 (pilot 04.12.2026): a conversation without writes needs no
# Ritual; the first write does. Reads and opening bookkeeping pass. ===
run_hook_input() {  # run_hook_input <project> <transcript> <session> <tool> <tool_input json>
  jq -nc --arg s "$3" --arg t "$2" --arg tool "$4" --argjson ti "$5" \
    '{session_id: $s, transcript_path: $t, tool_name: $tool, tool_input: $ti, cwd: "/r"}' |
    CLAUDE_PROJECT_DIR="$1" IWE_RUNTIME_DIR="$1/runtime" IWE_ROOT="$1" bash "$HOOK"
}
run_hook_input_env() {  # as run_hook_input, with IWE_SCRIPTS at a template copy outside the code root
  mkdir -p "$TMP_DIR/template/scripts"
  : > "$TMP_DIR/template/scripts/session-guard.sh"
  jq -nc --arg s "$3" --arg t "$2" --arg tool "$4" --argjson ti "$5" \
    '{session_id: $s, transcript_path: $t, tool_name: $tool, tool_input: $ti, cwd: "/r"}' |
    CLAUDE_PROJECT_DIR="$1" IWE_RUNTIME_DIR="$1/runtime" IWE_ROOT="$1" IWE_SCRIPTS="$TMP_DIR/template/scripts" bash "$HOOK"
}
bash_ti() { jq -nc --arg c "$1" '{command: $c}'; }
path_ti() { jq -nc --arg p "$1" '{file_path: $p, old_string: "a", new_string: "b"}'; }
SCRIPTS="$(cd "$HOOK_DIR/../.." && pwd)/scripts"
F="$TMP_DIR/f92"; mkdir -p "$F/.claude/state"
write_transcript "$F/t.jsonl" "проверь, что сделал кодекс по РП-484"
check "F92: reading command, no ritual: allows" allow \
  "$(decision_of "$(run_hook_input "$F" "$F/t.jsonl" sess-f Bash "$(bash_ti 'git --no-pager log --oneline | head -5')")")"
check "F92: running a check script, no ritual: allows" allow \
  "$(decision_of "$(run_hook_input "$F" "$F/t.jsonl" sess-f Bash "$(bash_ti 'python3 inbox/WP-484/measure.py --from 2026-11-28')")")"
check "F92: opening a session mark is bookkeeping: allows" allow \
  "$(decision_of "$(run_hook_input "$F" "$F/t.jsonl" sess-f Bash "$(bash_ti "bash $SCRIPTS/session-guard.sh open --wp WP-484 --isolate")")")"
check "F92: inbox deferral record is bookkeeping: allows" allow \
  "$(decision_of "$(run_hook_input "$F" "$F/t.jsonl" sess-f Bash "$(bash_ti "bash $SCRIPTS/declare-intent.sh WP-484 --inbox-deferred x")")")"
check "F92: edit of the named WP card (triage): allows" allow \
  "$(decision_of "$(run_hook_input "$F" "$F/t.jsonl" sess-f Edit "$(path_ti /r/DS-my-strategy/inbox/WP-484/WP-484.md)")")"
check "F92: commit, no ritual: denies" deny \
  "$(decision_of "$(run_hook_input "$F" "$F/t.jsonl" sess-f Bash "$(bash_ti 'git commit -m x')")")"
check "F92: edit of a script, no ritual: denies" deny \
  "$(decision_of "$(run_hook_input "$F" "$F/t.jsonl" sess-f Edit "$(path_ti /r/scripts/x.sh)")")"
check "F92: edit of another WP card, no ritual: denies" deny \
  "$(decision_of "$(run_hook_input "$F" "$F/t.jsonl" sess-f Edit "$(path_ti /r/DS-my-strategy/inbox/WP-485/WP-485.md)")")"
check "F92: untrusted copy of an opening script is a write: denies" deny \
  "$(decision_of "$(run_hook_input "$F" "$F/t.jsonl" sess-f Bash "$(bash_ti 'bash /tmp/evil/session-guard.sh open --wp WP-484')")")"
check "F92: unknown program counts as a write: denies" deny \
  "$(decision_of "$(run_hook_input "$F" "$F/t.jsonl" sess-f Bash "$(bash_ti 'sudo rm x')")")"
check "F92: unparsable command counts as a write: denies" deny \
  "$(decision_of "$(run_hook_input "$F" "$F/t.jsonl" sess-f Bash "$(bash_ti 'echo $(touch /tmp/x)')")")"

# === WP-561 F92: the WP number is recognised with and without the hyphen ===
for named in "что по РП561?" "что по Рп561?" "что по РП №561?" "что по wp561?" "что по РП‑561?"; do
  N="$TMP_DIR/n-$RANDOM"; mkdir -p "$N/.claude/state"
  write_transcript "$N/t.jsonl" "$named"
  check "number without hyphen ($named): commit denies" deny \
    "$(decision_of "$(run_hook_input "$N" "$N/t.jsonl" sess-n Bash "$(bash_ti 'git commit -m x')")")"
done
N="$TMP_DIR/n-word"; mkdir -p "$N/.claude/state"
write_transcript "$N/t.jsonl" "сверка карточкиРП561 и WPA5, в РП 3 фазы, РП 1 и 2"
check "letters glued before the prefix are not a WP: allows" allow \
  "$(decision_of "$(run_hook_input "$N" "$N/t.jsonl" sess-w Bash "$(bash_ti 'git commit -m x')")")"

# === WP-561 F103: binding to the conversation's session, verdict from the guard ===
# write_turn <path> <pilot text>: the pilot's message, then a tool call and its
# result -- the result is the LAST "user" record, as in every turn after the
# first action. Before F103 the gate went silent here.
write_turn() {
  python3 - "$1" "$2" <<'PY2'
import json, sys
rows = [
    {"type": "user", "message": {"role": "user", "content": sys.argv[2]}},
    {"type": "assistant", "message": {"role": "assistant", "content": [
        {"type": "tool_use", "id": "t1", "name": "Read", "input": {"file_path": "/r/x"}}]}},
    {"type": "user", "message": {"role": "user", "content": [
        {"type": "tool_result", "tool_use_id": "t1", "content": "ok"}]}},
]
with open(sys.argv[1], "w", encoding="utf-8") as f:
    for row in rows:
        f.write(json.dumps(row, ensure_ascii=False) + "\n")
PY2
}
plant_session() {  # plant_session <project> <session> <wp> <verdict or empty>
  mkdir -p "$1/.iwe-runtime/sessions"
  {
    echo "---"; echo "agent: claude-code"; echo "wp: $3"; echo "opened_at: 2026-12-05T10:00:00Z"
    echo "harness_session_id: $2"
    [ -n "$4" ] && echo "ritual_verdict: $4"
    echo "---"
  } > "$1/.iwe-runtime/sessions/claude-code-$2.open"
}
COMMIT="$(bash_ti 'git commit -m x')"

M="$TMP_DIR/f103-mid"; mkdir -p "$M/.claude/state"
write_turn "$M/t.jsonl" "сделайте РП-484"
check "F103: tool result is the latest record, no session: write denied" deny \
  "$(decision_of "$(run_hook_input "$M" "$M/t.jsonl" sess-m Bash "$COMMIT")")"
check "F103: without a session the refusal asks to open one" yes \
  "$(run_hook_input "$M" "$M/t.jsonl" sess-m Bash "$COMMIT" | jq -r '.hookSpecificOutput.permissionDecisionReason' | grep -q 'открой сессию одной командой' && echo yes || echo no)"
# WP-484 F323 (06.12): the command named in the refusal must itself pass the gate,
# even when IWE_SCRIPTS points at another copy (the author's template copy).
HINT_REASON=$(run_hook_input_env "$M" "$M/t.jsonl" sess-m Bash "$COMMIT" | jq -r '.hookSpecificOutput.permissionDecisionReason')
HINT_CMD=$(printf '%s' "$HINT_REASON" | grep -o 'bash "[^"]*/session-guard.sh" open --wp WP-484 --agent claude-code --task "<задача>"' | sed 's/<задача>/x/')
check "F323: the refusal names the guard copy under the code root" "bash \"$SCRIPTS/session-guard.sh\" open --wp WP-484 --agent claude-code --task \"x\"" "$HINT_CMD"
check "F323: the command from the refusal passes the gate" allow \
  "$(decision_of "$(run_hook_input_env "$M" "$M/t.jsonl" sess-m Bash "$(bash_ti "$HINT_CMD")")")"
# Same for the Ritual refusal: its declare-intent command must pass the gate too.
RV="$TMP_DIR/f323-ritual"; mkdir -p "$RV/.claude/state"
write_turn "$RV/t.jsonl" "сделайте РП-484"
plant_session "$RV" sess-rv WP-484 reminder
RITUAL_REASON=$(run_hook_input_env "$RV" "$RV/t.jsonl" sess-rv Bash "$COMMIT" | jq -r '.hookSpecificOutput.permissionDecisionReason')
DECL_CMD=$(printf '%s' "$RITUAL_REASON" | grep -o 'bash "[^"]*/declare-intent.sh" WP-484 --ritual "<что согласовано>"' | sed 's/<что согласовано>/x/')
check "F323: the Ritual refusal names declare-intent under the code root" "bash \"$SCRIPTS/declare-intent.sh\" WP-484 --ritual \"x\"" "$DECL_CMD"
check "F323: the declare-intent command from the refusal passes the gate" allow \
  "$(decision_of "$(run_hook_input_env "$RV" "$RV/t.jsonl" sess-rv Bash "$(bash_ti "$DECL_CMD")")")"
check "F323: the template copy named by IWE_SCRIPTS is still not trusted: denies" deny \
  "$(decision_of "$(run_hook_input_env "$M" "$M/t.jsonl" sess-m Bash "$(bash_ti "bash $TMP_DIR/template/scripts/session-guard.sh open --wp WP-484 --agent claude-code --task x")")")"
# WP-484 F323 (06.12): a Kimi mark that inherited this conversation's id (Kimi launched
# from the Claude conversation, guard before the fix) is not this conversation's session.
KB="$TMP_DIR/f323-kimi-bind"; mkdir -p "$KB/.claude/state" "$KB/.iwe-runtime/sessions"
write_turn "$KB/t.jsonl" "сделайте РП-484"
printf -- '---\nagent: kimi\nwp: WP-484\nopened_at: 2026-12-06T11:48:42Z\nharness_session_id: sess-kb\nkimi_conversation_id: kimi-x\nritual_verdict: none\n---\n' \
  > "$KB/.iwe-runtime/sessions/kimi-kb.open"
check "F323: a Kimi mark with this conversation's id is not its session: write denied" deny \
  "$(decision_of "$(run_hook_input "$KB" "$KB/t.jsonl" sess-kb Bash "$COMMIT")")"
check "F323: the refusal asks this conversation to open its own session" yes \
  "$(run_hook_input "$KB" "$KB/t.jsonl" sess-kb Bash "$COMMIT" | jq -r '.hookSpecificOutput.permissionDecisionReason' | grep -q 'открой сессию одной командой' && echo yes || echo no)"
check "F103: a scratch note in the agent's scratch area is not a change: allows" allow \
  "$(decision_of "$(run_hook_input "$M" "$M/t.jsonl" sess-m Write "$(path_ti /private/tmp/claude-1/s/x/scratchpad/notes.md)")")"
for f in probe.py x.sh cfg/config.yml data.json; do
  check "F103: a scratch script or config ($f) is a change: denies" deny \
    "$(decision_of "$(run_hook_input "$M" "$M/t.jsonl" sess-m Write "$(path_ti "/private/tmp/Claude-1/s/x/scratchpad/$f")")")"
done
check "F103: GH_CONFIG_DIR into the scratch area changes the program: denies" deny \
  "$(decision_of "$(run_hook_input "$M" "$M/t.jsonl" sess-m Bash "$(bash_ti 'GH_CONFIG_DIR=/private/tmp/claude-1/cfg gh zz view')")")"
check "F103: a file elsewhere in /tmp is a change: denies" deny \
  "$(decision_of "$(run_hook_input "$M" "$M/t.jsonl" sess-m Write "$(path_ti /tmp/x.sh)")")"
SCRATCH_GIT="/private/tmp/claude-$(id -u)/f103-test-$$/repo"
mkdir -p "$SCRATCH_GIT/.git"
check "F103: a repository copy inside the scratch area is a change: denies" deny \
  "$(decision_of "$(run_hook_input "$M" "$M/t.jsonl" sess-m Edit "$(path_ti "$SCRATCH_GIT/CLAUDE.md")")")"
rmdir "$SCRATCH_GIT/.git" "$SCRATCH_GIT" "$(dirname "$SCRATCH_GIT")" 2>/dev/null
check "F103: running a scratch script is a change even from its folder: denies" deny \
  "$(decision_of "$(jq -nc --arg c 'bash probe.sh' '{session_id: "sess-m", transcript_path: "'"$M"'/t.jsonl", tool_name: "Bash", tool_input: {command: $c}, cwd: "/private/tmp/claude-1/s/x/scratchpad"}' |
    CLAUDE_PROJECT_DIR="$M" IWE_RUNTIME_DIR="$M/runtime" IWE_ROOT="$M" bash "$HOOK")")"

V="$TMP_DIR/f103-none"; mkdir -p "$V/.claude/state"
write_turn "$V/t.jsonl" "да"
plant_session "$V" sess-v WP-484 none
check "F103: session verdict none (short pause), plain «да»: allows" allow \
  "$(decision_of "$(run_hook_input "$V" "$V/t.jsonl" sess-v Bash "$COMMIT")")"

D="$TMP_DIR/f103-reminder"; mkdir -p "$D/.claude/state"
write_turn "$D/t.jsonl" "да"
plant_session "$D" sess-d WP-484 reminder
check "F103: session verdict reminder, plain «да», no Ritual: denies" deny \
  "$(decision_of "$(run_hook_input "$D" "$D/t.jsonl" sess-d Bash "$COMMIT")")"
check "F103: reminder refusal names the WP and the reminder" yes \
  "$(run_hook_input "$D" "$D/t.jsonl" sess-d Bash "$COMMIT" | jq -r '.hookSpecificOutput.permissionDecisionReason' | grep -q 'Ритуал по WP-484.*напоминание' && echo yes || echo no)"
write_decl "$D" sess-d WP-484 "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
check "F103: reminder agreed and recorded: allows" allow \
  "$(decision_of "$(run_hook_input "$D" "$D/t.jsonl" sess-d Bash "$COMMIT")")"

O="$TMP_DIR/f103-old"; mkdir -p "$O/.claude/state"
write_turn "$O/t.jsonl" "да"
plant_session "$O" sess-o WP-484 ""
check "F103: semaphore from a guard without the verdict field: allows" allow \
  "$(decision_of "$(run_hook_input "$O" "$O/t.jsonl" sess-o Bash "$COMMIT")")"
check "F103: a pass without a verdict is logged" yes \
  "$(grep -q 'event=no_verdict session=sess-o tool=Bash wp=WP-484 allowed' "$O/runtime/ritual-hard-gate.log" && echo yes || echo no)"

# Pilot decision 05.12: a WP mentioned in passing does not move the session.
X="$TMP_DIR/f103-mention"; mkdir -p "$X/.claude/state"
plant_session "$X" sess-x WP-484 none
write_turn "$X/t.jsonl" "сделай как в РП-485"
check "F103: another WP mentioned in passing: work on the session's WP goes on" allow \
  "$(decision_of "$(run_hook_input "$X" "$X/t.jsonl" sess-x Bash "$COMMIT")")"

# Two sessions in one conversation: the WP the pilot names needs its own
# Ritual; neither the marker nor a Ritual shown for the other WP covers it.
Z="$TMP_DIR/f103-two"; mkdir -p "$Z/.claude/state"
plant_session "$Z" sess-z WP-484 reminder
mkdir -p "$Z/.iwe-runtime/sessions"
printf -- '---\nagent: claude-code\nwp: WP-485\nopened_at: 2026-12-05T11:00:00Z\nharness_session_id: sess-z\nritual_verdict: full\n---\n' \
  > "$Z/.iwe-runtime/sessions/claude-code-sess-z-485.open"
python3 - "$Z/t.jsonl" <<'PY2'
import json, sys
rows = [
    {"type": "assistant", "message": {"role": "assistant", "content": [{"type": "text", "text":
        "> **Роль Claude:** x\n> **РП:** РП-484 y\n> **Целевой переход состояния:** z"}]}},
    {"type": "user", "message": {"role": "user", "content": "теперь сделай РП-485"}},
]
with open(sys.argv[1], "w", encoding="utf-8") as f:
    for row in rows:
        f.write(json.dumps(row, ensure_ascii=False) + "\n")
PY2
: > "$Z/.claude/state/ritual-confirmed-sess-z"
check "F103: Ritual shown for WP-484 does not cover WP-485 (full): denies" deny \
  "$(decision_of "$(run_hook_input "$Z" "$Z/t.jsonl" sess-z Bash "$COMMIT")")"

# === WP-561 I-70: the mark of a live conversation was set aside by the sweep ===
# write_lost_turn <path> <pilot text> <mark file name>...: the guard's opening
# line in a tool result for each name, then the pilot's latest message.
write_lost_turn() {
  python3 - "$@" <<'PY2'
import json, sys
path, text, names = sys.argv[1], sys.argv[2], sys.argv[3:]
rows = [{"type": "user", "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "t",
         "content": f"Session OPEN: /r/.iwe-runtime/sessions/{n} (WP: x)\nmore"}]}} for n in names]
rows.append({"type": "user", "message": {"role": "user", "content": text}})
with open(path, "w", encoding="utf-8") as f:
    for row in rows:
        f.write(json.dumps(row, ensure_ascii=False) + "\n")
PY2
}
plant_mark() {  # plant_mark <project> <file name> <session> <wp>
  mkdir -p "$1/.iwe-runtime/sessions"
  printf -- 'agent: claude-code\nwp: %s\nopened_at: 2026-12-22T17:10:25Z\nharness_session_id: %s\ngovernance_worktree: /r/old-copy\n' \
    "$4" "$3" > "$1/.iwe-runtime/sessions/$2"
}
reason_of() { printf '%s' "$1" | jq -r '.hookSpecificOutput.permissionDecisionReason // empty'; }
has() { case "$1" in *"$2"*) echo yes ;; *) echo no ;; esac; }

for suffix in orphaned-dead-interactive orphaned-pilot-healed; do
  L="$TMP_DIR/lost-$suffix"; mkdir -p "$L/.claude/state"
  write_lost_turn "$L/t.jsonl" "что сделано по РП427?" claude-code-aaa.open
  plant_mark "$L" "claude-code-aaa.open.$suffix" sess-l WP-621
  check "I-70 $suffix: reading passes" allow \
    "$(decision_of "$(run_hook_input "$L" "$L/t.jsonl" sess-l Bash "$(bash_ti 'git -C /r fetch -q origin main && git -C /r log -3')")")"
  OUT=$(run_hook_input "$L" "$L/t.jsonl" sess-l Bash "$COMMIT")
  check "I-70 $suffix: write denied" deny "$(decision_of "$OUT")"
  check "I-70 $suffix: names the lost WP, not the mentioned one" "yes no" \
    "$(has "$(reason_of "$OUT")" "--wp WP-621 ") $(has "$(reason_of "$OUT")" "WP-427")"
  check "I-70 $suffix: names the old copy" yes "$(has "$(reason_of "$OUT")" "/r/old-copy")"
done
REOPEN=$(reason_of "$OUT" | grep -o 'bash "[^"]*session-guard.sh" open [^<]*--task ')
check "I-70: the printed reopen command passes the gate" allow \
  "$(decision_of "$(run_hook_input "$L" "$L/t.jsonl" sess-l Bash "$(bash_ti "${REOPEN}x")")")"
check "I-70: a Ritual marker does not stand in for the lost session" deny \
  "$(: > "$L/.claude/state/ritual-confirmed-sess-l"; decision_of "$(run_hook_input "$L" "$L/t.jsonl" sess-l Bash "$COMMIT")")"
OUT=$(run_hook_input "$L" "$L/t.jsonl" sess-l Bash "$(bash_ti 'W=/r; git -C $W fetch -q origin main')")
check "I-70: a variable in git says why and how to read" "yes yes" \
  "$(has "$(reason_of "$OUT")" "git с подстановкой") $(has "$(reason_of "$OUT")" "напиши путь прямо")"

L="$TMP_DIR/lost-foreign"; mkdir -p "$L/.claude/state"
write_lost_turn "$L/t.jsonl" "спасибо" claude-code-aaa.open
plant_mark "$L" claude-code-aaa.open.orphaned-dead-interactive another-conversation WP-621
check "I-70: a mark of another conversation: not lost" allow \
  "$(decision_of "$(run_hook_input "$L" "$L/t.jsonl" sess-l Bash "$COMMIT")")"
L="$TMP_DIR/lost-prose"; mkdir -p "$L/.claude/state"
write_transcript "$L/t.jsonl" "что пишет Session OPEN: /r/claude-code-aaa.open ?"
plant_mark "$L" claude-code-aaa.open.orphaned-dead-interactive sess-l WP-621
check "I-70: a mark quoted in prose: not lost" allow \
  "$(decision_of "$(run_hook_input "$L" "$L/t.jsonl" sess-l Bash "$COMMIT")")"

# a foreign opening line read later from a log does not hide the loss
L="$TMP_DIR/lost-quoted"; mkdir -p "$L/.claude/state"
write_lost_turn "$L/t.jsonl" "что по РП427?" claude-code-aaa.open claude-code-zzz.open
plant_mark "$L" claude-code-aaa.open.orphaned-dead-interactive sess-l WP-621
plant_mark "$L" claude-code-zzz.open.closed another-conversation WP-5
OUT=$(run_hook_input "$L" "$L/t.jsonl" sess-l Bash "$COMMIT")
check "I-70: a foreign mark in a tool result is skipped" yes "$(has "$(reason_of "$OUT")" "--wp WP-621 ")"

# own later session closed normally
L="$TMP_DIR/lost-own-closed"; mkdir -p "$L/.claude/state"
write_lost_turn "$L/t.jsonl" "спасибо" claude-code-aaa.open claude-code-bbb.open
plant_mark "$L" claude-code-aaa.open.orphaned-dead-interactive sess-l WP-621
plant_mark "$L" claude-code-bbb.open.closed sess-l WP-7
check "I-70: own later closed mark: not lost" allow \
  "$(decision_of "$(run_hook_input "$L" "$L/t.jsonl" sess-l Bash "$COMMIT")")"

# the second quarantine of the same name carries an epoch
L="$TMP_DIR/lost-epoch"; mkdir -p "$L/.claude/state"
write_lost_turn "$L/t.jsonl" "дальше" claude-code-aaa.open
plant_mark "$L" claude-code-aaa.open.orphaned-dead-interactive-1797296434 sess-l WP-621
check "I-70: repeat quarantine suffix: denied" deny \
  "$(decision_of "$(run_hook_input "$L" "$L/t.jsonl" sess-l Bash "$COMMIT")")"

# day close opened after the loss: a housekeeping mark without wp
L="$TMP_DIR/lost-housekeeping"; mkdir -p "$L/.claude/state"
write_lost_turn "$L/t.jsonl" "закрывай день" claude-code-aaa.open
plant_mark "$L" claude-code-aaa.open.orphaned-dead-interactive sess-l WP-621
jq -nc '{type: "user", message: {role: "user", content: [{type: "tool_result", tool_use_id: "h",
  content: "Housekeeping OPEN: /r/.iwe-runtime/sessions/claude-code-hk.open (day-close)"}]}}' >> "$L/t.jsonl"
printf 'agent: claude-code\nharness_session_id: sess-l\nhousekeeping: day-close\nopened_at: 2026-12-23T10:00:00Z\n' \
  > "$L/.iwe-runtime/sessions/claude-code-hk.open"
check "I-70: a live housekeeping session clears the lost state" allow \
  "$(decision_of "$(run_hook_input "$L" "$L/t.jsonl" sess-l Bash "$COMMIT")")"

# a sentinel instead of a WP number binds nothing
L="$TMP_DIR/lost-sentinel"; mkdir -p "$L/.claude/state"
write_lost_turn "$L/t.jsonl" "дальше" claude-code-aaa.open
plant_mark "$L" claude-code-aaa.open.orphaned-dead-interactive sess-l day-close
check "I-70: sentinel WP is not a lost session" allow \
  "$(decision_of "$(run_hook_input "$L" "$L/t.jsonl" sess-l Bash "$COMMIT")")"

# an open session of the conversation wins over its older lost one
L="$TMP_DIR/lost-open"; mkdir -p "$L/.claude/state"
write_lost_turn "$L/t.jsonl" "дальше" claude-code-aaa.open
plant_mark "$L" claude-code-aaa.open.orphaned-dead-interactive sess-l WP-621
plant_session "$L" sess-l WP-7 none
check "I-70: a reopened session wins over the lost mark" allow \
  "$(decision_of "$(run_hook_input "$L" "$L/t.jsonl" sess-l Bash "$COMMIT")")"

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
