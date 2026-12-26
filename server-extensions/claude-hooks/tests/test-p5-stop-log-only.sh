#!/usr/bin/env bash
# test-p5-stop-log-only.sh -- WP-605, 26.12.2026: p5-stop-reminder.sh records a permission
# question and never returns the answer to the agent (no second message to the pilot).
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
FAILED=0
PASSED=0

mkdir -p "$TMP/iwe/DS-my-strategy" "$TMP/iwe/.claude/hooks"
cp -R "$ROOT/.claude/detectors" "$TMP/iwe/.claude/detectors"
cp -R "$ROOT/.claude/hooks/lib" "$TMP/iwe/.claude/hooks/lib"
# Stand-in for rule-engine.sh: keeps the context the hook hands over.
printf '#!/bin/bash\nprintf "%%s\\n" "$RULE_CONTEXT" >> "%s/rule-context.jsonl"\n' "$TMP" \
  > "$TMP/iwe/.claude/hooks/rule-engine.sh"
chmod +x "$TMP/iwe/.claude/hooks/rule-engine.sh"
LOG="$TMP/iwe/.claude/logs/gate_log.jsonl"

check() { # NAME EXPECTED ACTUAL
  if [ "$2" = "$3" ]; then
    PASSED=$((PASSED + 1))
  else
    FAILED=$((FAILED + 1))
    printf 'FAIL: %s\n  expected: %s\n  actual:   %s\n' "$1" "$2" "$3" >&2
  fi
}

run_hook() { # TEXT [STOP_HOOK_ACTIVE]; prints the hook output, starts from empty journals
  rm -f "$LOG" "$TMP/rule-context.jsonl"
  jq -nc --arg t "$1" '{type: "user", message: {role: "user", content: "сделай"}},
    {type: "assistant", message: {role: "assistant", content: [{type: "text", text: $t}]}}' \
    > "$TMP/transcript.jsonl"
  jq -n --arg tp "$TMP/transcript.jsonl" --arg cwd "$TMP/iwe" --argjson active "${2:-false}" \
    '{transcript_path: $tp, hook_event_name: "Stop", session_id: "t", cwd: $cwd, stop_hook_active: $active}' \
    | IWE_ROOT="$TMP/iwe" bash "$ROOT/.claude/hooks/p5-stop-reminder.sh"
}

recorded() { [ -e "$LOG" ] && echo yes || echo no; }

LONG_INTRO=$(printf 'Правка готова, проверки прошли. %.0s' {1..10})
QUESTION="Разрешаете внести правку в общий файл настроек?"
ASK="${LONG_INTRO}

${QUESTION}

Дальше: вы: ответить."

check "a permission question is not returned to the agent" "{}" "$(run_hook "$ASK")"
check "the journal keeps the question, not the start of the answer" "$QUESTION" "$(jq -r .question "$LOG")"
check "the journal action is log" "log P5 true 1" \
  "$(jq -r '"\(.action) \(.pattern) \(.fired) \(.count)"' "$LOG")"
check "rule-engine receives the same question" "$QUESTION" \
  "$(jq -r .response_text "$TMP/rule-context.jsonl")"

check "a tail question is not returned" "{}" "$(run_hook "Сделал правку.
Всё верно?")"
check "a tail question is recorded" "Всё верно?" "$(jq -r .question "$LOG")"

run_hook "Разрешаете $(printf 'ё%.0s' {1..400})?" >/dev/null
check "a long question is cut by characters" "300" "$(jq -r '.question | length' "$LOG")"

LIST=$(printf -- '- пункт отчёта без точки в конце строки\n%.0s' {1..20})
run_hook "## Итог
${LIST}
${QUESTION}" >/dev/null
RECORDED=$(jq -r .question "$LOG")
check "a question after a list without full stops is kept whole" "$QUESTION" \
  "${RECORDED: -${#QUESTION}}"

run_hook "Готово. Разрешаете удалить C:\\temp\\a и \"b?" >/dev/null
check "backslashes and a lone quote keep the journal valid" 'Разрешаете удалить C:\temp\a и "b?' \
  "$(jq -r .question "$LOG")"

run_hook $'Готово.\r\nСогласны?\r\n' >/dev/null
check "a carriage return is dropped" "Согласны?" "$(jq -r .question "$LOG")"

check "an answer without a question stays quiet" "{}" "$(run_hook "Сделал правку и залил её.")"
check "nothing is recorded without a question" "no" "$(recorded)"
run_hook "Правило запрещает вопрос «продолжить?» в конце." >/dev/null
check "a quoted question is not recorded" "no" "$(recorded)"
run_hook "$ASK" true >/dev/null
check "a repeated stop is not recorded twice" "no" "$(recorded)"

echo "passed: $PASSED, failed: $FAILED"
[ "$FAILED" -eq 0 ]
