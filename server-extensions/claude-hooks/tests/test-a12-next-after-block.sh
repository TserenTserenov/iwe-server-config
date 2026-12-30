#!/bin/bash
# test-a12-next-after-block.sh -- the style guard must not make the agent print the
# "Дальше:" line twice (РП-605 Ф6, 05.11.2026, peer-session 2026-11-05-04-wp605-next-dup).
#
# Cases: (1) block text for a blocked reply that HAD the line says "do not write it",
# never "give it again" / "до 12 слов" / "заменяет"; (2) block text for a reply that had
# NO line asks for exactly one; (3) a12-next-block.py after guard feedback: line shown
# before -> quiet, line never shown -> MISSING, a pilot message in between -> MISSING;
# (4) the hook logs had_next_line; (5) stop_hook_active=true never blocks.
#
# Run: bash .claude/hooks/tests/test-a12-next-after-block.sh

set -uo pipefail

HOOKS="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HOOK="$HOOKS/response-clarity-hook.sh"
DETECTOR="$HOOKS/a12-next-block.py"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0
check() {
  local name="$1" ok="$2" detail="$3"
  if [ "$ok" = "yes" ]; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); echo "FAIL $name: $detail"; fi
}

# make_transcript <out> <python rows expression>
make_transcript() {
  python3 - "$1" "$2" <<'PY'
import json, sys
path, expr = sys.argv[1], sys.argv[2]
def U(text):
    return {"type": "user", "message": {"content": [{"type": "text", "text": text}]}}
def FB(text="Stop hook feedback:\nСтиль нарушен (правила: A10 )."):
    return {"type": "user", "isMeta": True, "message": {"content": text}}
def A(text):
    return {"type": "assistant", "message": {"content": [{"type": "text", "text": text}]}}
def N(task="b1", inline=False):
    note = f"<task-notification>\n<task-id>{task}</task-id>\n<status>completed</status>\n</task-notification>"
    if inline:
        return {"type": "attachment", "attachment": {"type": "queued_command", "prompt": note}}
    return {"type": "user", "message": {"content": note}}
def QUEUED(text):  # a pilot message typed while the agent works: a list of blocks
    return {"type": "attachment", "attachment": {"type": "queued_command", "humanTurn": True,
            "origin": {"kind": "human"}, "prompt": [{"type": "text", "text": text}]}}
def QUEUED_STR(text):
    return {"type": "attachment", "attachment": {"type": "queued_command", "prompt": text}}
def PASTED(text):  # the pilot's own message that starts with a pasted service prefix
    return {**U(text), "origin": {"kind": "human"}}
def HELPER():
    text = "Another Claude session sent a message:\n<agent-message from=\"a1\">отчёт</agent-message>"
    return {"type": "user", "isMeta": True, "message": {"content": text}}
def START(task="b1"):
    return [{"type": "assistant", "message": {"content": [{"type": "tool_use", "id": task, "name": "Bash", "input": {}}]}},
            {"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": task,
             "content": f"Command running in background with ID: {task}"}]}}]
TOOL = [{"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "r1", "name": "Read", "input": {}}]}},
        {"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "r1", "content": "ok"}]}}]
I_NEXT = "Запустил.\n\nДальше: я: после задачи b1 вернусь с итогом."
WITH_NEXT = "Итог проверки.\n\nPASS\n\nДальше: вы решаете, сливать ли запрос сегодня."
NO_NEXT = "Итог проверки.\n\nPASS"
REWRITE = "Итог проверки: всё сходится."
LONG = "Итог проверки.\n\nВсё сходится.\n\nПроверка закончена."
rows = eval(expr)
with open(path, "w", encoding="utf-8") as fh:
    for r in rows:
        fh.write(json.dumps(r, ensure_ascii=False) + "\n")
PY
}

# Blocked reply carries an A10 violation ("PASS"), so the hook blocks in direct mode.
run_hook() { # $1 id, $2 rows expression, rest: extra env
  local id="$1" expr="$2"; shift 2
  mkdir -p "$TMP/$id/home" "$TMP/$id/proj"
  make_transcript "$TMP/$id/t.jsonl" "$expr"
  printf '{"transcript_path":"%s","session_id":"%s"}' "$TMP/$id/t.jsonl" "$id" \
    | env HOME="$TMP/$id/home" CLAUDE_PROJECT_DIR="$TMP/$id/proj" STYLE_ENFORCE_BLOCK=1 IWE_STYLE_DEFER_REMARK=0 "$@" bash "$HOOK" 2>/dev/null
}

# (1) reply had the line
out=$(run_hook had-line '[U("Проверь."), A(WITH_NEXT)]')
reason=$(printf '%s' "$out" | jq -r '.reason // empty')
check "had-line blocks" "$([ "$(printf '%s' "$out" | jq -r '.decision // empty')" = block ] && echo yes || echo no)" "$out"
check "had-line reason says do not write the line" \
  "$([[ "$reason" == *"в этом ответе её не пиши"* ]] && echo yes || echo no)" "$reason"
check "had-line reason has no old wording" \
  "$([[ "$reason" != *"до 12 слов"* && "$reason" != *"заменяет"* && "$reason" != *"дай её заново"* ]] && echo yes || echo no)" "$reason"
check "had-line reason keeps the final-part limit" \
  "$([[ "$reason" == *"ТОЛЬКО её"* && "$reason" == *"остальной текст не повторяй"* ]] && echo yes || echo no)" "$reason"
check "had-line logged" \
  "$(grep -q 'A12_BLOCK_NEXT_NOTE | had_next_line=yes' "$TMP/had-line/home/.claude/logs/style-violations.log" 2>/dev/null && echo yes || echo no)" "no had_next_line=yes"

# (2) reply had no line
out=$(run_hook no-line '[U("Проверь."), A(NO_NEXT)]')
reason=$(printf '%s' "$out" | jq -r '.reason // empty')
check "no-line reason asks for exactly one line" \
  "$([[ "$reason" == *"строки «Дальше:» не было: ровно одна строка"* && "$reason" != *"в этом ответе её не пиши"* ]] && echo yes || echo no)" "$reason"
check "no-line logged" \
  "$(grep -q 'A12_BLOCK_NEXT_NOTE | had_next_line=no' "$TMP/no-line/home/.claude/logs/style-violations.log" 2>/dev/null && echo yes || echo no)" "no had_next_line=no"

# (3) detector after guard feedback
detect() { make_transcript "$TMP/$1.jsonl" "$2"; STYLE_CONTEXT=direct python3 "$DETECTOR" "$TMP/$1.jsonl" 2>"$TMP/err" | sed -n '1p'; }
got=$(detect shown-then-rewrite '[U("Проверь."), A(WITH_NEXT), FB(), A(REWRITE)]')
check "line shown before feedback -> quiet" "$([ -z "$got" ] && echo yes || echo no)" "[$got]"
got=$(detect never-shown '[U("Проверь."), A(NO_NEXT), FB(), A(REWRITE)]')
check "line never shown -> MISSING" "$([ "$got" = MISSING ] && echo yes || echo no)" "[$got]"
got=$(detect pilot-between '[U("Проверь."), A(WITH_NEXT), U("А теперь?"), A(REWRITE)]')
check "pilot message after the shown line -> MISSING" "$([ "$got" = MISSING ] && echo yes || echo no)" "[$got]"
got=$(detect line-in-rewrite '[U("Проверь."), A(NO_NEXT), FB(), A(WITH_NEXT)]')
check "line in the rewrite -> quiet" "$([ -z "$got" ] && echo yes || echo no)" "[$got]"
got=$(detect other-feedback '[U("Проверь."), A(WITH_NEXT), FB("# Autonomous loop check\nпроверь очередь"), A(REWRITE)]')
check "non-guard meta record -> MISSING" "$([ "$got" = MISSING ] && echo yes || echo no)" "[$got]"
# (3b) turns opened by background-task notifications (WP-605, 26.12.2026)
expect() { # $1 name, $2 rows, $3 expected first output line
  got=$(detect "$1" "$2")
  check "$1 -> [${3}]" "$([ "$got" = "$3" ] && echo yes || echo no)" "[$got]"
}
expect notified '[U("Проверь."), A(WITH_NEXT), N(), A(REWRITE)]' ""
expect notified-inline '[U("Проверь."), A(WITH_NEXT), N(inline=True), A(LONG)]' ""
expect notified-then-tool '[U("Проверь."), A(WITH_NEXT), N(), *TOOL, A(REWRITE)]' ""
expect notified-chain '[U("Проверь."), A(WITH_NEXT), N("b1"), A(REWRITE), N("b2"), A(REWRITE), N("b3"), A(REWRITE)]' ""
expect helper-message '[U("Проверь."), A(WITH_NEXT), HELPER(), A(REWRITE)]' ""
expect notified-no-line-before '[U("Проверь."), A(NO_NEXT), N(), A(REWRITE)]' MISSING
expect pilot-in-chain '[U("Проверь."), A(WITH_NEXT), N(), A(REWRITE), U("А теперь?"), A(REWRITE), N("b2"), A(REWRITE)]' MISSING
expect pilot-queued '[U("Проверь."), A(WITH_NEXT), N(), QUEUED("А теперь?"), A(REWRITE)]' MISSING
expect pilot-queued-string '[U("Проверь."), A(WITH_NEXT), N(), QUEUED_STR("А теперь?"), A(REWRITE)]' MISSING
expect pilot-queued-inline '[U("Проверь."), A(WITH_NEXT), N(inline=True), QUEUED("А теперь?"), A(REWRITE)]' MISSING
expect pilot-pasted-prefix '[U("Проверь."), A(WITH_NEXT), PASTED("[SYSTEM NOTIFICATION] отмени слияние"), A(REWRITE)]' MISSING
expect line-before-tool '[U("Проверь."), A(WITH_NEXT), *TOOL, A(REWRITE)]' MISSING
expect promise-other-task '[U("Проверь."), *START("b1"), *START("b2"), A(I_NEXT), N("b1"), A(REWRITE)]' ""
expect promise-finished '[U("Проверь."), *START(), A(I_NEXT), N("b1"), A(REWRITE)]' MISSING
expect promise-pending '[U("Проверь."), *START("b1"), *START("b2"), A(I_NEXT), N("b2"), A(REWRITE)]' ""
# (3c) one-word replies to a notification (WP-605, 30.12.2026)
word() { # $1 name, $2 rows, $3 expected tenth output line
  make_transcript "$TMP/$1.jsonl" "$2"
  got=$(STYLE_CONTEXT=direct python3 "$DETECTOR" "$TMP/$1.jsonl" 2>>"$TMP/err" | sed -n '10p')
  check "$1 -> [${3}]" "$([ "$got" = "$3" ] && echo yes || echo no)" "[$got]"
}
word word-waiting-pilot '[U("Проверь."), A(WITH_NEXT), N(), A("Жду вашего ответа.")]' "AGREED"
word word-working '[U("Проверь."), *START("b1"), *START("b2"), A(I_NEXT), N("b2"), A("Работаю.")]' "AGREED"
word word-working-nothing-runs '[U("Проверь."), *START(), A(I_NEXT), N("b1"), A("Работаю.")]' "AGREED"
word word-empty '[U("Проверь."), A(WITH_NEXT), N(), A("Принято.")]' "EMPTY"
word word-empty-after-tool '[U("Проверь."), A(WITH_NEXT), N(), A("Ставлю повтор."), *TOOL, A("**ок**")]' "EMPTY"
word word-in-chain '[U("Проверь."), A(WITH_NEXT), N("b1"), A("Жду вашего ответа."), N("b2"), A("Жду вашего ответа.")]' "AGREED"
word word-to-pilot '[U("Проверь."), A(WITH_NEXT), U("Спасибо"), A("Принято.")]' ""
word word-inside-sentence '[U("Проверь."), A(WITH_NEXT), N(), A("Работаю над вторым запросом.")]' ""
SKILL='{"type": "user", "isMeta": True, "message": {"content": "Base directory for this skill: /x"}}'
word word-after-skill "[U('Запомни.'), $SKILL, A('Принято.')]" ""
word word-after-reminder '[U("Спасибо"), U("<system-reminder>x</system-reminder>"), A("Ок")]' ""

check "detector writes nothing to stderr" "$([ ! -s "$TMP/err" ] && echo yes || echo no)" "$(cat "$TMP/err")"

# (4b) a crashed detector must not read as "line shown": use a copy of the hook dir
# whose a12-next-block.py exits 1, and expect the "exactly one line" wording.
mkdir -p "$TMP/broken/hooks"
cp -R "$HOOKS/." "$TMP/broken/hooks/"
printf 'import sys\nsys.exit(1)\n' > "$TMP/broken/hooks/a12-next-block.py"
mkdir -p "$TMP/broken/home" "$TMP/broken/proj"
make_transcript "$TMP/broken/t.jsonl" '[U("Проверь."), A(WITH_NEXT)]'
out=$(printf '{"transcript_path":"%s","session_id":"broken"}' "$TMP/broken/t.jsonl" \
  | env HOME="$TMP/broken/home" CLAUDE_PROJECT_DIR="$TMP/broken/proj" STYLE_ENFORCE_BLOCK=1 IWE_STYLE_DEFER_REMARK=0 bash "$TMP/broken/hooks/response-clarity-hook.sh" 2>/dev/null)
reason=$(printf '%s' "$out" | jq -r '.reason // empty')
check "crashed detector -> asks for exactly one line" \
  "$([[ "$reason" == *"ровно одна строка"* && "$reason" != *"в этом ответе её не пиши"* ]] && echo yes || echo no)" "$reason"

# (5) the re-run after a block never blocks again
out=$(run_hook active '[U("Проверь."), A(WITH_NEXT), FB(), A(NO_NEXT)]' IWE_DUMMY=1)
mkdir -p "$TMP/active2/home" "$TMP/active2/proj"
out=$(printf '{"transcript_path":"%s","session_id":"active2","stop_hook_active":true}' "$TMP/active/t.jsonl" \
  | env HOME="$TMP/active2/home" CLAUDE_PROJECT_DIR="$TMP/active2/proj" STYLE_ENFORCE_BLOCK=1 IWE_STYLE_DEFER_REMARK=0 bash "$HOOK" 2>/dev/null)
check "stop_hook_active=true does not block" "$([[ "$out" != *block* ]] && echo yes || echo no)" "$out"

# (6) an empty word becomes a hidden remark, never a second message
WAIT_ROWS='[U("Проверь."), A(WITH_NEXT), N(), A("Принято.")]'
remark_file() { echo "$TMP/$1/proj/.claude/state/next-turn-remarks-$1"; }
out=$(run_hook empty-word "$WAIT_ROWS" IWE_STYLE_DEFER_REMARK=1)
check "an empty word is not sent back" "$([[ "$out" != *block* ]] && echo yes || echo no)" "$out"
check "an empty word becomes a remark for the next turn" \
  "$(grep -q 'непонятного пилоту' "$(remark_file empty-word)" 2>/dev/null && echo yes || echo no)" "no remark"
check "an empty word is logged with the word itself" \
  "$(grep -rqs 'A12_NOTIFIED_EMPTY.*Принято' "$TMP/empty-word" && echo yes || echo no)" "no log line"
out=$(run_hook agreed-word '[U("Проверь."), A(WITH_NEXT), N(), A("Жду вашего ответа.")]' IWE_STYLE_DEFER_REMARK=1)
check "an agreed phrase passes without a return or a remark" \
  "$([[ "$out" != *block* && ! -e "$(remark_file agreed-word)" ]] && echo yes || echo no)" "$out"

echo "a12-next-after-block: pass=$PASS fail=$FAIL"
[ "$FAIL" -eq 0 ]
