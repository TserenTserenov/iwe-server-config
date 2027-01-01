#!/bin/bash
# test-open-message-observer.sh -- WP-561 F110: the opening message the guard
# prints (scripts/session-open-message.py render) and the gate
# (opening-gate.sh, part 4) that stops a write made before it was shown.

set -uo pipefail

HOOK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HOOK="$HOOK_DIR/opening-gate.sh"
HELPER="$(cd "$HOOK_DIR/../.." && pwd)/scripts/session-open-message.py"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

PASS=0
FAIL=0
check() {
  local desc="$1" want="$2" got="$3"
  if [ "$want" = "$got" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL: $desc (ожидалось '$want', получено '$got')"; fi
}
has() { grep -qF -- "$2" "$1" && echo yes || echo no; }

# --- a governance repo: card on 01.12 with F1 pending, on 08.12 F1 done and F2 new
GOV="$TMP_DIR/gov"
mkdir -p "$GOV/inbox/WP-9"
git -C "$GOV" init -q
git -C "$GOV" config user.email t@example.com
git -C "$GOV" config user.name t
printf -- '---\nwp: 9\ntitle: "Пробный конвейер"\nphases:\n  Ф1: pending  # note\nstate: x\n---\n' > "$GOV/inbox/WP-9/WP-9.md"
git -C "$GOV" add inbox
GIT_COMMITTER_DATE=2026-12-01T10:00:00Z GIT_AUTHOR_DATE=2026-12-01T10:00:00Z git -C "$GOV" commit -qm base
printf -- '---\nwp: 9\ntitle: "Пробный конвейер"\nphases:\n  Ф1: done\n  Ф2: pending\nlinks:\n  Ф1: {needs: [1]}\n---\n' > "$GOV/inbox/WP-9/WP-9.md"
printf '%s\n' '# Входящие' '' \
  '## И-7 · 2026-12-08 · из WP-1 · просьба · новое' 'Просьба: сделать так, чтобы сообщение не пропускалось' '' \
  '## И-6 · 2026-12-07 · из WP-2 · учтено' 'Выжимка: старое' '' \
  '## И-8 · 2026-12-08 · из WP-3 · новое' 'Указатель: x' 'Выжимка: файлы проверок держат закрытие' > "$GOV/inbox/WP-9/INBOX.md"
git -C "$GOV" add inbox
GIT_COMMITTER_DATE=2026-12-08T10:00:00Z GIT_AUTHOR_DATE=2026-12-08T10:00:00Z git -C "$GOV" commit -qm change
git -C "$GOV" update-ref refs/remotes/origin/main HEAD

STATE="$TMP_DIR/state"

# === render: binding line first; new mail listed; reply needed
python3 "$HELPER" render --gov "$GOV" --wp WP-9 --session-id sid-1 --journal j.md --verdict none \
  --task "заменить текст в боте" --conversation conv-1 --inbox-new 2 --last-session 2026-12-05 \
  --state-dir "$STATE" > "$TMP_DIR/r1.txt"
check "render: first line names the WP, its title and the task" \
  '**Изменение пойдёт по РП-9** «Пробный конвейер»: заменить текст в боте' "$(sed -n 2p "$TMP_DIR/r1.txt")"
check "render: session line" yes "$(has "$TMP_DIR/r1.txt" '> **Сессия:** sid-1 · журнал j.md · беседа conv-1')"
check "render: new entry И-7 with its request" yes "$(has "$TMP_DIR/r1.txt" '- И-7: сделать так, чтобы сообщение не пропускалось')"
check "render: new entry И-8 with its summary" yes "$(has "$TMP_DIR/r1.txt" '- И-8: файлы проверок держат закрытие')"
check "render: accounted entry not listed" no "$(has "$TMP_DIR/r1.txt" 'И-6')"
check "render: phase status change" yes "$(has "$TMP_DIR/r1.txt" '- Ф1: pending → done')"
check "render: new phase" yes "$(has "$TMP_DIR/r1.txt" '- Ф2: новая (pending)')"
check "render: second mapping of the card ignored" no "$(has "$TMP_DIR/r1.txt" '{needs')"
check "render: reply needed for mail" yes "$(has "$TMP_DIR/r1.txt" 'Ответ пилота: нужен (разбор почты)')"
check "render: state keeps the block for the refusal" yes \
  "$(jq -r '.message' "$STATE/conv-1.json" | grep -qF 'Изменение пойдёт по РП-9' && echo yes || echo no)"

# === render: no mail, no Ritual -> no mail line, no reply needed (pilot decision 09.12)
python3 "$HELPER" render --gov "$GOV" --wp WP-9 --session-id sid-2 --journal j.md --verdict none \
  --conversation conv-2 --inbox-new 0 --last-session 2026-12-09 --state-dir "$STATE" > "$TMP_DIR/r2.txt"
check "render quiet: no mail line" no "$(has "$TMP_DIR/r2.txt" 'письма')"
check "render quiet: task missing is said" yes "$(has "$TMP_DIR/r2.txt" ': задача не указана')"
check "render quiet: no reply needed" yes "$(has "$TMP_DIR/r2.txt" 'Ответ пилота: не требуется')"
check "render quiet: no phase changes since 09.12" yes "$(has "$TMP_DIR/r2.txt" 'статусы фаз с 2026-12-09 не менялись')"

# === render: unknown previous session -> says so instead of guessing
python3 "$HELPER" render --gov "$GOV" --wp WP-9 --session-id sid-3 --journal j.md --verdict reminder \
  --inbox-new 0 --last-session unknown > "$TMP_DIR/r3.txt"
check "render unknown date: no comparison" yes "$(has "$TMP_DIR/r3.txt" 'дата прошлой сессии не записана')"
check "render unknown date: reply needed for the Ritual" yes "$(has "$TMP_DIR/r3.txt" 'Ответ пилота: нужен (Ритуал)')"

# --- hook runs
# transcript <path> <agent text> [timestamp]: one pilot record and one agent record
transcript() {
  python3 - "$1" "$2" "${3-2099-01-01T00:00:01Z}" <<'PY'
import json, sys
path, text, stamp = sys.argv[1], sys.argv[2], sys.argv[3]
rows = [{"type": "user", "timestamp": "2099-01-01T00:00:00Z", "message": {"content": "сделай"}}]
agent = {"type": "assistant", "message": {"content": [{"type": "text", "text": text}]}}
if stamp:
    agent["timestamp"] = stamp
rows.append(agent)
with open(path, "w", encoding="utf-8") as f:
    for r in rows:
        f.write(json.dumps(r, ensure_ascii=False) + "\n")
PY
}
run_hook() {  # <conversation> <transcript> <tool> <tool_input json>
  printf '{"session_id":"%s","transcript_path":"%s","tool_name":"%s","tool_input":%s}' "$1" "$2" "$3" "$4" |
    IWE_ROOT="$TMP_DIR" IWE_RUNTIME_DIR="$RUNTIME" bash "$HOOK" 2>"$TMP_DIR/err.txt"
}
settled() { [ -f "$RUNTIME/open-message/sid-1.done" ] && echo yes || echo no; }
# Empty stdout is how a PreToolUse hook lets a call through.
decision() { [ -z "$1" ] && { echo allow; return; }; printf '%s' "$1" | jq -r '.hookSpecificOutput.permissionDecision // "allow"' 2>/dev/null; }
RUNTIME="$TMP_DIR/.iwe-runtime"
LOG="$RUNTIME/opening-gate.log"
mkdir -p "$RUNTIME/open-message" "$RUNTIME/sessions"
cp "$STATE/conv-1.json" "$RUNTIME/open-message/conv-1.json"
: > "$RUNTIME/sessions/claude-code-sid-1.open"   # the guard session is open
WRITE_INPUT='{"file_path":"/tmp/x.py","content":"x"}'

# === message not shown -> the write is denied, the refusal carries the block
transcript "$TMP_DIR/t-skip.jsonl" "правлю код"
OUT=$(run_hook conv-1 "$TMP_DIR/t-skip.jsonl" Write "$WRITE_INPUT"); RC=$?
check "skipped: exit 0" 0 "$RC"
check "skipped: write denied" deny "$(decision "$OUT")"
check "skipped: refusal carries the block" yes \
  "$(printf '%s' "$OUT" | jq -r '.hookSpecificOutput.permissionDecisionReason' | grep -qF 'Изменение пойдёт по РП-9' && echo yes || echo no)"
check "skipped: the refusal is logged" yes "$(has "$LOG" 'event=deny session=conv-1 tool=Write wp= basis=message')"
check "skipped: guard session not settled" no "$(settled)"
# A call sent together with the refused one has not seen the refusal: stopped too (F125)
OUT=$(run_hook conv-1 "$TMP_DIR/t-skip.jsonl" Write "$WRITE_INPUT")
check "same batch: denied" deny "$(decision "$OUT")"
check "same batch: guard session not settled" no "$(settled)"
# The retry passes even if the block is not in the transcript yet (one stop per session)
touch -t 202612010000 "$RUNTIME/open-message/sid-1.denied"
OUT=$(run_hook conv-1 "$TMP_DIR/t-skip.jsonl" Write "$WRITE_INPUT")
check "retry: allowed" allow "$(decision "$OUT")"
check "retry: logged as unconfirmed, with what is missing" yes \
  "$(has "$LOG" 'event=message_unconfirmed session=conv-1 tool=Write wp=WP-9 missing=sid-1,РП-9')"
check "retry: guard session settled" yes "$(settled)"
reset_gate() { rm -f "$RUNTIME/open-message/sid-1.done" "$RUNTIME/open-message/sid-1.denied"; }

# === only the session id, no WP -> still denied
reset_gate
transcript "$TMP_DIR/t-sid.jsonl" "Сессия: sid-1"
OUT=$(run_hook conv-1 "$TMP_DIR/t-sid.jsonl" Write "$WRITE_INPUT")
check "no WP: denied" deny "$(decision "$OUT")"

# === message shown (session id and the WP in any form) -> passes and settles
rm -f "$LOG"
for form in "РП-9" "WP-9" "РП9"; do
  reset_gate
  transcript "$TMP_DIR/t-shown.jsonl" "**Изменение пойдёт по ${form}**: задача · Сессия:** sid-1"
  OUT=$(run_hook conv-1 "$TMP_DIR/t-shown.jsonl" Write "$WRITE_INPUT")
  check "shown with ${form}: allowed" allow "$(decision "$OUT")"
  check "shown with ${form}: guard session settled" yes "$(settled)"
done
check "shown: no log record" no "$([ -s "$LOG" ] && echo yes || echo no)"

# === another WP whose number starts the same does not count (РП-91 is not РП-9)
reset_gate
transcript "$TMP_DIR/t-other.jsonl" "РП-91 · Сессия:** sid-1"
OUT=$(run_hook conv-1 "$TMP_DIR/t-other.jsonl" Write "$WRITE_INPUT")
check "other WP number: denied" deny "$(decision "$OUT")"

# === the message in a record without a time does not count
reset_gate
transcript "$TMP_DIR/t-notime.jsonl" "РП-9 · Сессия:** sid-1" ""
OUT=$(run_hook conv-1 "$TMP_DIR/t-notime.jsonl" Write "$WRITE_INPUT")
check "no timestamp: denied" deny "$(decision "$OUT")"

# === a broken state file -> fails open, settles the guard session
reset_gate
cp "$RUNTIME/open-message/conv-1.json" "$TMP_DIR/conv-1.good"
jq 'del(.written_at)' "$TMP_DIR/conv-1.good" > "$RUNTIME/open-message/conv-1.json"
OUT=$(run_hook conv-1 "$TMP_DIR/t-skip.jsonl" Write "$WRITE_INPUT"); RC=$?
check "broken state: allowed" "0:allow" "$RC:$(decision "$OUT")"
check "broken state: guard session settled" yes "$(settled)"
cp "$TMP_DIR/conv-1.good" "$RUNTIME/open-message/conv-1.json"

# === a read before the message is not a write -> passes, not settled
reset_gate
OUT=$(run_hook conv-1 "$TMP_DIR/t-skip.jsonl" Bash '{"command":"ls"}')
check "read: allowed" allow "$(decision "$OUT")"
check "read: guard session not settled" no "$(settled)"

# === a subagent's write carries the parent's session: it passes (it could never clear the stop)
OUT=$(printf '{"session_id":"conv-1","agent_id":"a1","transcript_path":"%s","tool_name":"Write","tool_input":%s}' \
  "$TMP_DIR/t-skip.jsonl" "$WRITE_INPUT" | IWE_ROOT="$TMP_DIR" IWE_RUNTIME_DIR="$RUNTIME" bash "$HOOK" 2>/dev/null)
check "subagent: allowed" allow "$(decision "$OUT")"

# === the guard session is closed -> passes and settles (the close runner's own writes)
reset_gate
rm -f "$RUNTIME/sessions/claude-code-sid-1.open"
OUT=$(run_hook conv-1 "$TMP_DIR/t-skip.jsonl" Write "$WRITE_INPUT")
check "closed session: allowed" allow "$(decision "$OUT")"
check "closed session: settled" yes "$(settled)"

# === a conversation without an opening record -> passes silently
OUT=$(run_hook conv-x "$TMP_DIR/t-skip.jsonl" Write "$WRITE_INPUT"); RC=$?
check "no record: exit 0, silent" "0:" "$RC:$OUT"

echo "open-message-observer: $PASS прошло, $FAIL не прошло"
[ "$FAIL" -eq 0 ]
