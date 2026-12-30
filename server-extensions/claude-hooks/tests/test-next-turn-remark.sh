#!/bin/bash
# test-next-turn-remark.sh — remarks deferred from Stop hooks to the next turn (WP-605, 25.11.2026).
#
# Checks the observable effects, not just "it ran":
#   1. lib/next-turn-remark.sh stores a remark, the reader returns it once and deletes the file.
#   2. inject-communication-style.sh puts a stored remark into additionalContext of the next
#      UserPromptSubmit and removes it, so the third turn gets nothing.
#   3. response-clarity-hook.sh turns an unsolicited close/publish ask into a next-turn remark.
#   4. access-claim: exact "no access" phrase still blocks; a broad match is deferred; a phrase
#      inside typographic quotes or a "> " quote line is not a claim.
#
# Run: bash .claude/hooks/tests/test-next-turn-remark.sh

set -uo pipefail

HOOKS="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DETECTORS="$(cd "$HOOKS/../detectors" && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0
check() {
  local name="$1" ok="$2" detail="$3"
  if [ "$ok" = "yes" ]; then PASS=$((PASS + 1)); echo "PASS $name"; else FAIL=$((FAIL + 1)); echo "FAIL $name: $detail"; fi
}

# $1 file, $2 pilot text, $3 assistant text: a two-row transcript.
write_transcript() {
  PILOT_TEXT="$2" REPLY_TEXT="$3" python3 - "$1" <<'PY'
import json, os, sys
rows = [
    {"type": "user", "message": {"content": [{"type": "text", "text": os.environ["PILOT_TEXT"]}]}},
    {"type": "assistant", "message": {"content": [{"type": "text", "text": os.environ["REPLY_TEXT"]}]}},
]
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    for r in rows:
        fh.write(json.dumps(r, ensure_ascii=False) + "\n")
PY
}

# --- 1. the library itself ---
# shellcheck source=../lib/next-turn-remark.sh
. "$HOOKS/lib/next-turn-remark.sh"
STATE="$TMP/lib/state"
next_turn_remark_add "$STATE" "s1" $'первое\nзамечание'
next_turn_remark_add "$STATE" "s1" "второе замечание"
got=$(next_turn_remark_take "$STATE" "s1")
check "reader returns both remarks, newlines folded" \
  "$([ "$got" = $'первое замечание\nвторое замечание' ] && echo yes || echo no)" "$got"
check "reader deletes the file" \
  "$([ ! -e "$STATE/next-turn-remarks-s1" ] && echo yes || echo no)" "$(ls "$STATE")"
check "unknown session id is not stored" \
  "$(next_turn_remark_add "$STATE" "unknown" "x" && echo no || echo yes)" "stored for unknown"
for i in 1 2 3 4 5 6 7; do next_turn_remark_add "$STATE" "cap" "замечание $i"; done
check "only the newest four remarks are kept" \
  "$([ "$(wc -l < "$STATE/next-turn-remarks-cap")" -eq 4 ] && head -1 "$STATE/next-turn-remarks-cap" | grep -q 'замечание 4' && echo yes || echo no)" \
  "$(cat "$STATE/next-turn-remarks-cap")"
next_turn_remark_add "$STATE" "long" "$(printf 'щ%.0s' $(seq 1 3200))"
check "a long remark is cut to 1000 characters, not bytes" \
  "$([ "$(python3 -c 'import sys; print(len(open(sys.argv[1], encoding="utf-8").read().rstrip("\n")))' "$STATE/next-turn-remarks-long")" -eq 1000 ] && echo yes || echo no)" \
  "$(wc -c < "$STATE/next-turn-remarks-long") bytes"
next_turn_remark_add "$STATE" "../evil" "x"
check "session id cannot leave the state dir" \
  "$([ -f "$STATE/next-turn-remarks-..evil" ] && [ ! -e "$TMP/lib/next-turn-remarks-evil" ] && echo yes || echo no)" "$(ls -a "$STATE")"

# --- 1b. a turn opened by a background-task notification gets the "do not repeat" note ---
inject_note() { # $1 prompt
  mkdir -p "$TMP/note/proj" "$TMP/note/home"
  jq -n --arg p "$1" '{session_id: "note", prompt: $p}' \
    | env HOME="$TMP/note/home" CLAUDE_PROJECT_DIR="$TMP/note/proj" bash "$HOOKS/inject-communication-style.sh" 2>/dev/null \
    | jq -r '.hookSpecificOutput.additionalContext // empty'
}
got=$(inject_note $'<task-notification>\n<task-id>b1</task-id>\n</task-notification>')
check "notification turn gets the note and no style part" \
  "$([[ "$got" == *"если ты ждёшь ответа пилота, молчи. Промежуточный результат ему не сообщай"* && "$got" == *"Главное правило стиля"* && "$got" != *"стиль IWE: часть"* ]] && echo yes || echo no)" "$got"
got=$(inject_note $'<task-notification>\n<task-id>b1</task-id>\n</task-notification>\nпочему ты повторил строку?')
check "pilot's words after a pasted notification get no note" \
  "$([[ -n "$got" && "$got" != *"Этот ход начал не пилот"* ]] && echo yes || echo no)" "$got"
mkdir -p "$TMP/note/proj/.claude/state"
next_turn_remark_add "$TMP/note/proj/.claude/state" note "отложенное замечание"
got=$(inject_note $'<task-notification>\n<task-id>b1</task-id>\n</task-notification>')
check "deferred remark is delivered on a notification turn" \
  "$([[ "$got" == *"отложенное замечание"* ]] && echo yes || echo no)" "$got"
got=$(inject_note "что значит <task-notification>?")
check "pilot's message gets no note" \
  "$([[ -n "$got" && "$got" != *"Этот ход начал не пилот"* ]] && echo yes || echo no)" "$got"

# --- 1c. «шаг прежний» and a "вы" line during a running task become remarks (pilot 30.12.2026) ---
clarity_rows() { # $1 id, $2 JSON lines of the transcript
  mkdir -p "$TMP/$1/home" "$TMP/$1/proj"
  printf '%s\n' "$2" > "$TMP/$1/t.jsonl"
  jq -n --arg t "$TMP/$1/t.jsonl" --arg s "$1" '{transcript_path: $t, session_id: $s}' \
    | env HOME="$TMP/$1/home" CLAUDE_PROJECT_DIR="$TMP/$1/proj" STYLE_AGENT=claude-code \
      bash "$HOOKS/response-clarity-hook.sh" 2>/dev/null
}
PILOT_ROW='{"type":"user","message":{"content":"Проверь."}}'
START_ROWS='{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"Bash","input":{}}]}}
{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"Command running in background with ID: abc1111222"}]}}'
say() { jq -cn --arg t "$1" '{type:"assistant",message:{content:[{type:"text",text:$t}]}}'; }
out=$(clarity_rows busy "$PILOT_ROW
$START_ROWS
$(say $'Проверка идёт.\n\nДальше: вы: ответить на вопрос.')")
check "a line for the pilot during a running task becomes a remark, no return" \
  "$(grep -q 'пока твоя фоновая задача ещё шла (начало номера: abc1111). Прошлый ответ не переписывай' "$TMP/busy/proj/.claude/state/next-turn-remarks-busy" 2>/dev/null && [[ "$out" != *'"block"'* ]] && echo yes || echo no)" "$out"
out=$(clarity_rows same "$PILOT_ROW
$(say 'Проверка прошла. Ваш шаг прежний.')")
check "the same-step reminder becomes a remark, no return" \
  "$(grep -q 'пилот просил так не писать' "$TMP/same/proj/.claude/state/next-turn-remarks-same" 2>/dev/null && [[ "$out" != *'"block"'* ]] && echo yes || echo no)" "$out"

# --- 2. delivery by the UserPromptSubmit hook ---
PROJ="$TMP/inject/proj"
mkdir -p "$PROJ/.claude/state" "$TMP/inject/home"
next_turn_remark_add "$PROJ/.claude/state" "sess2" "СТИЛЬ-МЕТКА-42"
write_transcript "$TMP/inject/t.jsonl" "да" "Готово. Дальше: правка внесена."
run_inject() {
  printf '{"session_id":"sess2","transcript_path":"%s","prompt":"дальше"}' "$TMP/inject/t.jsonl" \
    | env HOME="$TMP/inject/home" CLAUDE_PROJECT_DIR="$PROJ" bash "$HOOKS/inject-communication-style.sh" 2>/dev/null
}
first=$(run_inject)
ctx=$(printf '%s' "$first" | jq -r '.hookSpecificOutput.additionalContext // empty')
check "next turn receives the remark" \
  "$([[ "$ctx" == *"СТИЛЬ-МЕТКА-42"* ]] && echo yes || echo no)" "${ctx:0:300}"
second=$(run_inject)
ctx2=$(printf '%s' "$second" | jq -r '.hookSpecificOutput.additionalContext // empty')
check "the remark is delivered only once" \
  "$([[ "$ctx2" != *"СТИЛЬ-МЕТКА-42"* ]] && echo yes || echo no)" "${ctx2:0:300}"
# Four long remarks (the most the file keeps) still reach the agent whole: they ride in
# the prefix, which the 7000-character cap never drops (Fable review 25.11).
for i in 1 2 3 4; do next_turn_remark_add "$PROJ/.claude/state" "sess2" "ДЛИННАЯ-$i $(printf 'ж%.0s' $(seq 1 980))"; done
full=$(run_inject)
ctx3=$(printf '%s' "$full" | jq -r '.hookSpecificOutput.additionalContext // empty')
check "four maximal remarks are all delivered" \
  "$([[ "$ctx3" == *"ДЛИННАЯ-1"* && "$ctx3" == *"ДЛИННАЯ-4"* ]] && echo yes || echo no)" "${#ctx3} chars"

# --- 3. unsolicited close / publish ask -> next-turn remark ---
run_clarity() {  # $1 id, $2 pilot text, $3 reply
  mkdir -p "$TMP/$1/home" "$TMP/$1/proj"
  write_transcript "$TMP/$1/t.jsonl" "$2" "$3"
  printf '{"transcript_path":"%s","session_id":"%s"}' "$TMP/$1/t.jsonl" "$1" \
    | env HOME="$TMP/$1/home" CLAUDE_PROJECT_DIR="$TMP/$1/proj" STYLE_AGENT=claude-code \
      bash "$HOOKS/response-clarity-hook.sh" >/dev/null 2>&1
}
run_clarity ask "Сделай правку правила." "Правка внесена. Дальше: вы: сказать «заливай», и я опубликую правку."
check "ask for «заливай» without the pilot's intent becomes a remark" \
  "$(grep -q 'правила 6.4-6.5' "$TMP/ask/proj/.claude/state/next-turn-remarks-ask" 2>/dev/null && echo yes || echo no)" \
  "$(cat "$TMP/ask/proj/.claude/state/next-turn-remarks-ask" 2>/dev/null)"
run_clarity told "Проверь и потом ПСЗ." "$(printf 'Проверка чиста.\n\nДальше: вы: сказать «ПСЗ», если согласны.')"
check "no remark when the pilot asked to close himself" \
  "$([ ! -e "$TMP/told/proj/.claude/state/next-turn-remarks-told" ] && echo yes || echo no)" \
  "$(cat "$TMP/told/proj/.claude/state/next-turn-remarks-told" 2>/dev/null)"
run_clarity named "Что сделано?" "$(printf 'Правило о словах «заливай» внесено.\n\nДальше: вы: решить, что дальше: поручение «ПСЗ» выполнено и проверено Fable; я предлагаю замер через неделю.')"
check "naming «заливай»/«ПСЗ» in a report is not an ask" \
  "$([ ! -e "$TMP/named/proj/.claude/state/next-turn-remarks-named" ] && echo yes || echo no)" \
  "$(cat "$TMP/named/proj/.claude/state/next-turn-remarks-named" 2>/dev/null)"
run_clarity report "Что сделано?" "$(printf 'Залил правку, коммит a1b2c3d.\n\nДальше: вы: решить, что дальше: правка опубликована; я предлагаю проверить её на Маке.')"
check "a report about publishing is not an ask" \
  "$([ ! -e "$TMP/report/proj/.claude/state/next-turn-remarks-report" ] && echo yes || echo no)" \
  "$(cat "$TMP/report/proj/.claude/state/next-turn-remarks-report" 2>/dev/null)"

# WP-592 F6: a missing "Дальше:" line becomes a next-turn remark for every agent,
# through the same wrapper Codex and Kimi use (style-check-text.sh).
# WP-388 F43 (pilot 21.12.2026): a spaced hyphen standing for a dash gets a remark for the
# next turn; one em dash in a paragraph is allowed and gets none.
run_clarity hyph "Что сделано?" "$(printf 'Правка внесена - проверка прошла.\n\nДальше: вы: решить, что дальше: правка внесена; я предлагаю замер.')"
check "a spaced hyphen for a dash becomes a remark" \
  "$(grep -q 'дефис с пробелами стоял вместо тире' "$TMP/hyph/proj/.claude/state/next-turn-remarks-hyph" 2>/dev/null && echo yes || echo no)" \
  "$(cat "$TMP/hyph/proj/.claude/state/next-turn-remarks-hyph" 2>/dev/null)"
run_clarity onedash "Что сделано?" "$(printf 'Правка внесена — проверка прошла.\n\nДальше: вы: решить, что дальше: правка внесена; я предлагаю замер.')"
check "one em dash in a paragraph gets no remark" \
  "$([ ! -e "$TMP/onedash/proj/.claude/state/next-turn-remarks-onedash" ] && echo yes || echo no)" \
  "$(cat "$TMP/onedash/proj/.claude/state/next-turn-remarks-onedash" 2>/dev/null)"

run_clarity twodash "Что сделано?" "$(printf 'Правка внесена — проверка прошла — всё хорошо.\n\nДальше: вы: решить, что дальше: правка внесена; я предлагаю замер.')"
check "two em dashes in a paragraph only go to the log, no remark" \
  "$([ ! -e "$TMP/twodash/proj/.claude/state/next-turn-remarks-twodash" ] && echo yes || echo no)" \
  "$(cat "$TMP/twodash/proj/.claude/state/next-turn-remarks-twodash" 2>/dev/null)"
run_clarity quoted "Что сделано?" "$(printf 'Пилот написал «Итог - проверка прошла», я поправил.\n\nДальше: вы: решить, что дальше: правка внесена; я предлагаю замер.')"
check "a hyphen inside a quote gets no remark" \
  "$([ ! -e "$TMP/quoted/proj/.claude/state/next-turn-remarks-quoted" ] && echo yes || echo no)" \
  "$(cat "$TMP/quoted/proj/.claude/state/next-turn-remarks-quoted" 2>/dev/null)"

run_wrapper() {  # $1 id, $2 reply, $3 session id or "", $4 context
  mkdir -p "$TMP/$1/home" "$TMP/$1/proj"
  printf '%s\n' "$2" > "$TMP/$1/reply.txt"
  env HOME="$TMP/$1/home" CLAUDE_PROJECT_DIR="$TMP/$1/proj" STYLE_WRAPPER_EMIT=1 \
    ${3:+STYLE_SESSION_ID="$3"} \
    bash "$HOOKS/style-check-text.sh" codex "$TMP/$1/reply.txt" "$4" > "$TMP/$1/out.json" 2>/dev/null
}
# WP-592 F9 (pilot's choice «А»): Codex gets «Дальше:» faults back at once, not as a remark.
returned() {  # $1 id, $2 text expected in the reason; yes when the answer was sent back with it
  jq -e --arg t "$2" '.decision == "block" and (.reason | contains($t))' "$TMP/$1/out.json" >/dev/null 2>&1 \
    && echo yes || echo no
}
run_wrapper cxmiss "Готово, всё проверил." thread-1 direct
# Pilot 11.12: a merely missing line is not sent back (noise in the Codex app chat).
check "codex reply without «Дальше:» is not sent back" \
  "$([ "$(jq -r '.decision // "none"' "$TMP/cxmiss/out.json" 2>/dev/null)" != block ] && echo yes || echo no)" \
  "$(cat "$TMP/cxmiss/out.json")"
check "codex reply without «Дальше:» keeps the next-turn remark (CLI delivers it)" \
  "$(grep -q 'без строки «Дальше:»' "$TMP/cxmiss/proj/.claude/state/next-turn-remarks-thread-1" 2>/dev/null && echo yes || echo no)" \
  "$(ls "$TMP/cxmiss/proj/.claude/state" 2>/dev/null)"
run_wrapper cxok "$(printf 'Готово.\n\nДальше: вы: решить, что дальше: проверка выполнена; я предлагаю замер.')" thread-2 direct
check "codex reply with «Дальше:» is not sent back" \
  "$([ "$(jq -r '.decision // "none"' "$TMP/cxok/out.json" 2>/dev/null)" != block ] && echo yes || echo no)" \
  "$(cat "$TMP/cxok/out.json")"
check "codex reply with «Дальше:» gives no remark" \
  "$([ ! -e "$TMP/cxok/proj/.claude/state/next-turn-remarks-thread-2" ] && echo yes || echo no)" \
  "$(cat "$TMP/cxok/proj/.claude/state/next-turn-remarks-thread-2" 2>/dev/null)"
run_wrapper cxnoid "Готово, всё проверил." "" direct
check "no remark without a real conversation id" \
  "$([ -z "$(ls "$TMP/cxnoid/proj/.claude/state" 2>/dev/null | grep next-turn-remarks)" ] && echo yes || echo no)" \
  "$(ls "$TMP/cxnoid/proj/.claude/state" 2>/dev/null)"
run_wrapper cxpeer "Готово, всё проверил." thread-3 peer
check "no remark for a peer turn" \
  "$([ ! -e "$TMP/cxpeer/proj/.claude/state/next-turn-remarks-thread-3" ] && echo yes || echo no)" \
  "$(cat "$TMP/cxpeer/proj/.claude/state/next-turn-remarks-thread-3" 2>/dev/null)"
# Kimi's entry runs the wrapper without the block mode (STYLE_WRAPPER_EMIT=0).
mkdir -p "$TMP/kimi/home" "$TMP/kimi/proj"
printf '%s\n' "Готово, всё проверил." > "$TMP/kimi/reply.txt"
env HOME="$TMP/kimi/home" CLAUDE_PROJECT_DIR="$TMP/kimi/proj" STYLE_WRAPPER_EMIT=0 STYLE_SESSION_ID=kimi-conv-1 \
  bash "$HOOKS/style-check-text.sh" kimi "$TMP/kimi/reply.txt" >/dev/null 2>&1
check "kimi reply without «Дальше:» becomes a remark" \
  "$(grep -q 'без строки «Дальше:»' "$TMP/kimi/proj/.claude/state/next-turn-remarks-kimi-conv-1" 2>/dev/null && echo yes || echo no)" \
  "$(ls "$TMP/kimi/proj/.claude/state" 2>/dev/null)"
# A block that already asks for the line must not leave a second, stale remark.
run_wrapper cxblock "$(printf 'Готово, проверил файл.\n\nВыполнено, `exit 0`.')" thread-4 direct
check "no missing-line remark when the answer was sent back for a rewrite" \
  "$(grep -q 'без строки «Дальше:»' "$TMP/cxblock/proj/.claude/state/next-turn-remarks-thread-4" 2>/dev/null && echo no || echo yes)" \
  "$(cat "$TMP/cxblock/proj/.claude/state/next-turn-remarks-thread-4" 2>/dev/null)"
# Another check sent the answer back (stop_hook_active): the stored missing-line remark is dropped.
mkdir -p "$TMP/stale/proj/.claude/state"
printf '%s\n' "Прошлый ответ пилоту закончился без строки «Дальше:». X" "Другое замечание." \
  > "$TMP/stale/proj/.claude/state/next-turn-remarks-stale-1"
printf '{"session_id":"stale-1","stop_hook_active":true}' \
  | env HOME="$TMP/stale" CLAUDE_PROJECT_DIR="$TMP/stale/proj" bash "$HOOKS/response-clarity-hook.sh" >/dev/null 2>&1
check "rewrite drops the stale missing-line remark and keeps the rest" \
  "$(f="$TMP/stale/proj/.claude/state/next-turn-remarks-stale-1"; ! grep -q 'без строки' "$f" && grep -q 'Другое замечание' "$f" && echo yes || echo no)" \
  "$(cat "$TMP/stale/proj/.claude/state/next-turn-remarks-stale-1" 2>/dev/null)"

# --- 4. access-claim: block / defer / quote ---
run_access() {  # $1 id, $2 reply -> hook stdout
  mkdir -p "$TMP/$1/home" "$TMP/$1/proj"
  write_transcript "$TMP/$1/t.jsonl" "Посмотри счётчики." "$2"
  printf '{"hook_event_name":"Stop","transcript_path":"%s","session_id":"%s","stop_hook_active":false}' "$TMP/$1/t.jsonl" "$1" \
    | env HOME="$TMP/$1/home" IWE_ROOT="$TMP/root" CLAUDE_PROJECT_DIR="$TMP/$1/proj" \
      bash "$HOOKS/access-claim-stop-reminder.sh" 2>/dev/null
}
# The detector stays silent without a governance repo folder under IWE_ROOT.
mkdir -p "$TMP/root/.claude" "$TMP/root/DS-my-strategy"
ln -s "$DETECTORS" "$TMP/root/.claude/detectors"
out=$(run_access strict "У меня нет доступа к базе, сделайте запрос сами. Дальше: вы: выполнить запрос.")
check "exact «нет доступа» phrase still blocks" \
  "$([ "$(printf '%s' "$out" | jq -r '.decision // empty')" = block ] && echo yes || echo no)" "$out"
out=$(run_access broad "Токен для базы не нашёл в настройках. Дальше: вы: прислать токен.")
check "broad proximity match does not block" \
  "$([ "$(printf '%s' "$out" | jq -r '.decision // empty')" != block ] && echo yes || echo no)" "$out"
check "broad proximity match is deferred to the next turn" \
  "$([ -s "$TMP/broad/proj/.claude/state/next-turn-remarks-broad" ] && echo yes || echo no)" "$(ls -a "$TMP/broad/proj/.claude/state" 2>&1)"
out=$(run_access quoted $'В карточке записано:\n> у меня нет доступа к базе\nи ещё “нет доступа к Grafana”. Дальше: вопрос в карточке закрыт.')
check "quote line and typographic quotes are not a claim" \
  "$([ "$(printf '%s' "$out" | jq -r '.decision // empty')" != block ] && [ ! -e "$TMP/quoted/proj/.claude/state/next-turn-remarks-quoted" ] && echo yes || echo no)" "$out"

echo "---"
# WP-592 F6, 12.12 (pilot's live Codex case): «nothing needed» while the PR is still open.
run_wrapper cxfalse "$(printf 'Открыл черновой запрос №586 в pilot. Все запущенные проверки GitHub прошли.\n\nДальше: запрос готов к рассмотрению. От вас сейчас ничего не требуется.')" thread-5 direct
check "«nothing needed» with an unmerged pull request is sent back at once" \
  "$(returned cxfalse 'ещё не слит')" "$(cat "$TMP/cxfalse/out.json")"
check "and its next-turn remark is dropped" \
  "$(grep -q 'ещё не слит' "$TMP/cxfalse/proj/.claude/state/next-turn-remarks-thread-5" 2>/dev/null && echo no || echo yes)" \
  "$(cat "$TMP/cxfalse/proj/.claude/state/next-turn-remarks-thread-5" 2>/dev/null)"
run_wrapper cxasks "$(printf 'Открыл черновой запрос №586 в pilot. Проверки прошли.\n\nДальше: вы: решить, сливать ли запрос №586.')" thread-6 direct
check "an honest «вы: решить, сливать ли» is not sent back" \
  "$([ "$(jq -r '.decision // "none"' "$TMP/cxasks/out.json" 2>/dev/null)" != block ] && echo yes || echo no)" \
  "$(cat "$TMP/cxasks/out.json")"
check "an honest «вы: решить, сливать ли» gives no remark" \
  "$([ ! -e "$TMP/cxasks/proj/.claude/state/next-turn-remarks-thread-6" ] && echo yes || echo no)" \
  "$(cat "$TMP/cxasks/proj/.claude/state/next-turn-remarks-thread-6" 2>/dev/null)"
mkdir -p "$TMP/kimifalse/home" "$TMP/kimifalse/proj"
printf '%s\n' "$(printf 'Открыл черновой запрос №586.\n\nДальше: от вас ничего не требуется.')" > "$TMP/kimifalse/reply.txt"
env HOME="$TMP/kimifalse/home" CLAUDE_PROJECT_DIR="$TMP/kimifalse/proj" STYLE_WRAPPER_EMIT=0 STYLE_SESSION_ID=kimi-conv-2 \
  bash "$HOOKS/style-check-text.sh" kimi "$TMP/kimifalse/reply.txt" >/dev/null 2>&1
check "kimi keeps the next-turn remark for «nothing needed»" \
  "$(grep -q 'ещё не слит' "$TMP/kimifalse/proj/.claude/state/next-turn-remarks-kimi-conv-2" 2>/dev/null && echo yes || echo no)" \
  "$(ls "$TMP/kimifalse/proj/.claude/state" 2>/dev/null)"
# WP-592 F9: Kimi's entry asks for the return through STYLE_A12_RETURN_OUT (Kimi Code continues on exit 2).
kimi_return() {  # $1 id, $2 reply -> the return request file
  mkdir -p "$TMP/$1/home" "$TMP/$1/proj"
  printf '%s\n' "$2" > "$TMP/$1/reply.txt"
  : > "$TMP/$1/return.txt"
  env HOME="$TMP/$1/home" CLAUDE_PROJECT_DIR="$TMP/$1/proj" STYLE_WRAPPER_EMIT=0 STYLE_SESSION_ID="$1" \
    STYLE_A12_RETURN_OUT="$TMP/$1/return.txt" bash "$HOOKS/style-check-text.sh" kimi "$TMP/$1/reply.txt" >/dev/null 2>&1
}
kimi_return kret "$(printf 'Открыл черновой запрос №999.\n\nДальше: от вас сейчас ничего не требуется.')"
check "kimi «nothing needed» with an unmerged pull request asks for a return" \
  "$(grep -q 'ещё не слит' "$TMP/kret/return.txt" && echo yes || echo no)" "$(cat "$TMP/kret/return.txt")"
kimi_return kword "готово"
check "kimi one-word reply asks for no return" \
  "$([ ! -s "$TMP/kword/return.txt" ] && echo yes || echo no)" "$(cat "$TMP/kword/return.txt")"
# Pilot's live Kimi case 11.12: capital «Черновой» at a sentence start, C locale of the Kimi Code hook.
mkdir -p "$TMP/kloc/home" "$TMP/kloc/proj"
printf '%s\n' "$(printf 'Черновой запрос №999 открыт в представленном сценарии; проверки пройдены.\n\nДальше: от вас сейчас ничего не требуется.')" > "$TMP/kloc/reply.txt"
: > "$TMP/kloc/return.txt"
env LC_ALL=C LANG=C HOME="$TMP/kloc/home" CLAUDE_PROJECT_DIR="$TMP/kloc/proj" STYLE_WRAPPER_EMIT=0 STYLE_SESSION_ID=kloc \
  STYLE_A12_RETURN_OUT="$TMP/kloc/return.txt" bash "$HOOKS/style-check-text.sh" kimi "$TMP/kloc/reply.txt" >/dev/null 2>&1
check "capital «Черновой» under the C locale still asks for a return" \
  "$(grep -q 'ещё не слит' "$TMP/kloc/return.txt" && echo yes || echo no)" "$(cat "$TMP/kloc/return.txt")"
# WP-605, rule 6 of 12.12: right after «Дальше:» comes whose move it is, «вы» or «я».
run_clarity nowho "Что сделано?" "$(printf 'Правка внесена.\n\nДальше: правка внесена и слита.')"
check "a line that starts with neither «вы» nor «я» becomes a remark" \
  "$(grep -q 'не сказала, чей ход' "$TMP/nowho/proj/.claude/state/next-turn-remarks-nowho" 2>/dev/null && echo yes || echo no)" \
  "$(cat "$TMP/nowho/proj/.claude/state/next-turn-remarks-nowho" 2>/dev/null)"
run_clarity vyplace "Что дальше?" "$(printf 'Сессия закрыта.\n\nДальше: вы, в новой беседе на РП-5: сказать первой фразой «РП-5 Ф2»; сессия РП-5 закрыта.')"
check "«вы, <место>: …» is a valid start" \
  "$(grep -q 'не сказала, чей ход' "$TMP/vyplace/proj/.claude/state/next-turn-remarks-vyplace" 2>/dev/null && echo no || echo yes)" \
  "$(cat "$TMP/vyplace/proj/.claude/state/next-turn-remarks-vyplace" 2>/dev/null)"
run_clarity bold "Что дальше?" "$(printf 'Готово.\n\nДальше: **вы**: решить, что дальше: правка внесена; я предлагаю замер.')"
check "«**вы**» with emphasis is a valid start" \
  "$(grep -q 'не сказала, чей ход' "$TMP/bold/proj/.claude/state/next-turn-remarks-bold" 2>/dev/null && echo no || echo yes)" \
  "$(cat "$TMP/bold/proj/.claude/state/next-turn-remarks-bold" 2>/dev/null)"
# Review of #487: the word-boundary case, «я», peer turns, the seventh detector line, the return cleanup.
run_clarity donew "Что сделано?" "$(printf 'Готово.\n\nДальше: выполнено, проверено тестом.')"
check "«выполнено» (starts with the letters вы) is not «вы»" \
  "$(grep -q 'не сказала, чей ход' "$TMP/donew/proj/.claude/state/next-turn-remarks-donew" 2>/dev/null && echo yes || echo no)" \
  "$(cat "$TMP/donew/proj/.claude/state/next-turn-remarks-donew" 2>/dev/null)"
run_clarity iline "Что дальше?" "$(printf 'Запустил прогон.\n\nДальше: я: после прогона (задача 7) вернусь с итогом.')"
check "«я: …» is a valid start" \
  "$(grep -q 'не сказала, чей ход' "$TMP/iline/proj/.claude/state/next-turn-remarks-iline" 2>/dev/null && echo no || echo yes)" \
  "$(cat "$TMP/iline/proj/.claude/state/next-turn-remarks-iline" 2>/dev/null)"
run_wrapper nowhopeer "$(printf 'Готово.\n\nДальше: правка внесена.')" thread-9 peer
check "no who-remark for a peer turn" \
  "$([ ! -e "$TMP/nowhopeer/proj/.claude/state/next-turn-remarks-thread-9" ] && echo yes || echo no)" \
  "$(cat "$TMP/nowhopeer/proj/.claude/state/next-turn-remarks-thread-9" 2>/dev/null)"
check "a returned Codex «nothing needed» leaves no who-remark either" \
  "$(grep -q 'не сказала, чей ход' "$TMP/cxfalse/proj/.claude/state/next-turn-remarks-thread-5" 2>/dev/null && echo no || echo yes)" \
  "$(cat "$TMP/cxfalse/proj/.claude/state/next-turn-remarks-thread-5" 2>/dev/null)"
write_transcript "$TMP/seventh.jsonl" "Что сделано?" "$(printf 'Готово.\n\nДальше: правка внесена.')"
check "the detector prints the line without «вы»/«я» as its seventh line" \
  "$([ "$(STYLE_CONTEXT=direct python3 "$HOOKS/a12-next-block.py" "$TMP/seventh.jsonl" | sed -n '7p')" = "правка внесена." ] && echo yes || echo no)" \
  "$(STYLE_CONTEXT=direct python3 "$HOOKS/a12-next-block.py" "$TMP/seventh.jsonl")"
# WP-388 F43: Codex and Kimi wrappers keep the hyphen remark for the next turn; a peer reply gets none.
run_wrapper cxhyph "$(printf 'Готово - всё работает.\n\nДальше: вы: решить, что дальше: правка внесена; я предлагаю замер.')" thread-3 direct
check "wrapper: a spaced hyphen for a dash is kept as a remark" \
  "$(grep -q 'дефис с пробелами стоял вместо тире' "$TMP/cxhyph/proj/.claude/state/next-turn-remarks-thread-3" 2>/dev/null && echo yes || echo no)" \
  "$(ls "$TMP/cxhyph/proj/.claude/state" 2>/dev/null)"
run_wrapper cxpeer "$(printf 'Готово - всё работает.\n\nДальше: вы: решить, что дальше: правка внесена; я предлагаю замер.')" thread-4 peer
check "wrapper: a peer reply gets no hyphen remark" \
  "$([ ! -e "$TMP/cxpeer/proj/.claude/state/next-turn-remarks-thread-4" ] && echo yes || echo no)" \
  "$(cat "$TMP/cxpeer/proj/.claude/state/next-turn-remarks-thread-4" 2>/dev/null)"

echo "passed=$PASS failed=$FAIL"
[ "$FAIL" -eq 0 ]
