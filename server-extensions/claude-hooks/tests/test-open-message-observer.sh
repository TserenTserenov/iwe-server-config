#!/bin/bash
# test-open-message-observer.sh -- WP-561 F110: the opening message the guard
# prints (scripts/session-open-message.py render) and the observing hook
# (open-message-observer.sh) that records a write made before it was shown.

set -uo pipefail

HOOK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HOOK="$HOOK_DIR/open-message-observer.sh"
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
printf -- '---\nwp: 9\nphases:\n  Ф1: pending  # note\nstate: x\n---\n' > "$GOV/inbox/WP-9/WP-9.md"
git -C "$GOV" add inbox
GIT_COMMITTER_DATE=2026-12-01T10:00:00Z GIT_AUTHOR_DATE=2026-12-01T10:00:00Z git -C "$GOV" commit -qm base
printf -- '---\nwp: 9\nphases:\n  Ф1: done\n  Ф2: pending\nlinks:\n  Ф1: {needs: [1]}\n---\n' > "$GOV/inbox/WP-9/WP-9.md"
printf '%s\n' '# Входящие' '' \
  '## И-7 · 2026-12-08 · из WP-1 · просьба · новое' 'Просьба: сделать так, чтобы сообщение не пропускалось' '' \
  '## И-6 · 2026-12-07 · из WP-2 · учтено' 'Выжимка: старое' '' \
  '## И-8 · 2026-12-08 · из WP-3 · новое' 'Указатель: x' 'Выжимка: файлы проверок держат закрытие' > "$GOV/inbox/WP-9/INBOX.md"
git -C "$GOV" add inbox
GIT_COMMITTER_DATE=2026-12-08T10:00:00Z GIT_AUTHOR_DATE=2026-12-08T10:00:00Z git -C "$GOV" commit -qm change
git -C "$GOV" update-ref refs/remotes/origin/main HEAD

STATE="$TMP_DIR/state"

# === render: mail and Ritual -> reply needed, entries and phase changes listed
python3 "$HELPER" render --gov "$GOV" --wp WP-9 --session-id sid-1 --journal j.md --verdict none \
  --conversation conv-1 --inbox-new 2 --last-session 2026-12-05 --state-dir "$STATE" > "$TMP_DIR/r1.txt"
check "render: session line" yes "$(has "$TMP_DIR/r1.txt" '> **Сессия:** sid-1 · журнал j.md · беседа conv-1')"
check "render: new entry И-7 with its request" yes "$(has "$TMP_DIR/r1.txt" '- И-7: сделать так, чтобы сообщение не пропускалось')"
check "render: new entry И-8 with its summary" yes "$(has "$TMP_DIR/r1.txt" '- И-8: файлы проверок держат закрытие')"
check "render: accounted entry not listed" no "$(has "$TMP_DIR/r1.txt" 'И-6')"
check "render: phase status change" yes "$(has "$TMP_DIR/r1.txt" '- Ф1: pending → done')"
check "render: new phase" yes "$(has "$TMP_DIR/r1.txt" '- Ф2: новая (pending)')"
check "render: second mapping of the card ignored" no "$(has "$TMP_DIR/r1.txt" '{needs')"
check "render: reply needed for mail" yes "$(has "$TMP_DIR/r1.txt" 'Ответ пилота: нужен (разбор почты)')"
check "render: state lists session and entries" '["sid-1","И-7","И-8"]' "$(jq -c '.required' "$STATE/conv-1.json")"

# === render: no mail, no Ritual -> no reply needed (pilot decision 09.12)
python3 "$HELPER" render --gov "$GOV" --wp WP-9 --session-id sid-2 --journal j.md --verdict none \
  --conversation conv-2 --inbox-new 0 --last-session 2026-12-09 --state-dir "$STATE" > "$TMP_DIR/r2.txt"
check "render quiet: no reply needed" yes "$(has "$TMP_DIR/r2.txt" 'Ответ пилота: не требуется')"
check "render quiet: no phase changes since 09.12" yes "$(has "$TMP_DIR/r2.txt" 'статусы фаз с 2026-12-09 не менялись')"
check "render quiet: answer_required false" false "$(jq -r '.answer_required' "$STATE/conv-2.json")"

# === render: unknown previous session -> says so instead of guessing
python3 "$HELPER" render --gov "$GOV" --wp WP-9 --session-id sid-3 --journal j.md --verdict reminder \
  --inbox-new 0 --last-session unknown > "$TMP_DIR/r3.txt"
check "render unknown date: no comparison" yes "$(has "$TMP_DIR/r3.txt" 'дата прошлой сессии не записана')"
check "render unknown date: reply needed for the Ritual" yes "$(has "$TMP_DIR/r3.txt" 'Ответ пилота: нужен (Ритуал)')"

# --- hook runs
# transcript <path> <mode>: shown -> the agent showed the message after the
# state was written; skipped -> only work text
transcript() {
  python3 - "$1" "$2" <<'PY'
import json, sys
path, mode = sys.argv[1], sys.argv[2]
rows = [{"type": "user", "timestamp": "2099-01-01T00:00:00Z", "message": {"content": "сделай"}}]
text = ("Сессия:** sid-1 · почта: И-7 и И-8 разобраны, карточка сверена" if mode == "shown"
        else "правлю код")
rows.append({"type": "assistant", "timestamp": "2099-01-01T00:00:01Z",
             "message": {"content": [{"type": "text", "text": text}]}})
with open(path, "w", encoding="utf-8") as f:
    for r in rows:
        f.write(json.dumps(r, ensure_ascii=False) + "\n")
PY
}
run_hook() {  # <conversation> <transcript> <tool> <tool_input json>
  printf '{"session_id":"%s","transcript_path":"%s","tool_name":"%s","tool_input":%s}' "$1" "$2" "$3" "$4" |
    IWE_RUNTIME_DIR="$TMP_DIR" IWE_OPEN_MESSAGE_LOG="$TMP_DIR/log.jsonl" bash "$HOOK" 2>"$TMP_DIR/err.txt"
}
mkdir -p "$TMP_DIR/open-message"
cp "$STATE/conv-1.json" "$TMP_DIR/open-message/conv-1.json"
WRITE_INPUT='{"file_path":"/tmp/x.py","content":"x"}'

# === skipped message, first write -> warning, one log record, never blocks
transcript "$TMP_DIR/t-skip.jsonl" skipped
OUT=$(run_hook conv-1 "$TMP_DIR/t-skip.jsonl" Write "$WRITE_INPUT"); RC=$?
check "skipped: exit 0" 0 "$RC"
check "skipped: no stdout (never blocks)" "" "$OUT"
check "skipped: WOULD BLOCK on stderr" yes "$(has "$TMP_DIR/err.txt" 'WOULD BLOCK')"
check "skipped: one log record for the guard session" sid-1 "$(jq -r '.guard_session_id' "$TMP_DIR/log.jsonl")"
check "skipped: missing names the session and entries" '["sid-1","И-7","И-8","почт","карточк"]' "$(jq -c '.missing' "$TMP_DIR/log.jsonl")"
run_hook conv-1 "$TMP_DIR/t-skip.jsonl" Write "$WRITE_INPUT" >/dev/null
check "skipped: second write not logged again" 1 "$(wc -l < "$TMP_DIR/log.jsonl" | tr -d ' ')"

# === shown message -> no warning, no record
rm -f "$TMP_DIR/open-message/sid-1.done" "$TMP_DIR/log.jsonl"
transcript "$TMP_DIR/t-shown.jsonl" shown
run_hook conv-1 "$TMP_DIR/t-shown.jsonl" Write "$WRITE_INPUT" >/dev/null
check "shown: no warning" no "$(has "$TMP_DIR/err.txt" 'WOULD BLOCK')"
check "shown: no log record" no "$([ -s "$TMP_DIR/log.jsonl" ] && echo yes || echo no)"
check "shown: guard session settled" yes "$([ -f "$TMP_DIR/open-message/sid-1.done" ] && echo yes || echo no)"

# === the message in a record without a time does not count (cannot be placed after the opening)
rm -f "$TMP_DIR/open-message/sid-1.done" "$TMP_DIR/log.jsonl"
python3 - "$TMP_DIR/t-notime.jsonl" <<'PY'
import json, sys
row = {"type": "assistant", "message": {"content": [{"type": "text",
       "text": "Сессия:** sid-1 · почта: И-7 и И-8, карточка сверена"}]}}
open(sys.argv[1], "w", encoding="utf-8").write(json.dumps(row, ensure_ascii=False) + "\n")
PY
run_hook conv-1 "$TMP_DIR/t-notime.jsonl" Write "$WRITE_INPUT" >/dev/null
check "no timestamp: counted as not shown" yes "$(has "$TMP_DIR/err.txt" 'WOULD BLOCK')"

# === a broken state file -> silent, and the guard session is settled (no reparse on every write)
rm -f "$TMP_DIR/open-message/sid-1.done" "$TMP_DIR/log.jsonl"
cp "$TMP_DIR/open-message/conv-1.json" "$TMP_DIR/conv-1.good"
jq '.required = 5' "$TMP_DIR/conv-1.good" > "$TMP_DIR/open-message/conv-1.json"
OUT=$(run_hook conv-1 "$TMP_DIR/t-skip.jsonl" Write "$WRITE_INPUT"); RC=$?
check "broken state: exit 0, silent" "0:" "$RC:$OUT"
check "broken state: guard session settled" yes "$([ -f "$TMP_DIR/open-message/sid-1.done" ] && echo yes || echo no)"
cp "$TMP_DIR/conv-1.good" "$TMP_DIR/open-message/conv-1.json"

# === a read before the message is not a write -> nothing recorded
rm -f "$TMP_DIR/open-message/sid-1.done"
run_hook conv-1 "$TMP_DIR/t-skip.jsonl" Bash '{"command":"ls"}' >/dev/null
check "read: no warning" no "$(has "$TMP_DIR/err.txt" 'WOULD BLOCK')"
check "read: guard session not settled" no "$([ -f "$TMP_DIR/open-message/sid-1.done" ] && echo yes || echo no)"

# === a conversation without an opening record -> nothing
OUT=$(run_hook conv-x "$TMP_DIR/t-skip.jsonl" Write "$WRITE_INPUT"); RC=$?
check "no record: exit 0, silent" "0:" "$RC:$OUT"
check "no record: no warning" no "$(has "$TMP_DIR/err.txt" 'WOULD BLOCK')"

echo "open-message-observer: $PASS прошло, $FAIL не прошло"
[ "$FAIL" -eq 0 ]
