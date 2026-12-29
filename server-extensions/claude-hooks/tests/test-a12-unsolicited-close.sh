#!/bin/bash
# test-a12-unsolicited-close.sh — A12_UNSOLICITED_CLOSE_CANDIDATE detector
# (WP-561, peer-session 2026-09-29-19-wp561-close-proposal-bias, matrix by Codex).
#
# Each row builds a synthetic transcript (last pilot message -> assistant reply)
# and asserts the detector fires (or stays quiet). Rows 10-21 are extra guards
# found while implementing: tool_result records, quoted pilot text, long paste,
# and the end-to-end hook writing the log line.
#
# Run: bash .claude/hooks/tests/test-a12-unsolicited-close.sh

set -uo pipefail

HOOKS="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DETECTOR="$HOOKS/a12-unsolicited-close.py"
TMP=$(mktemp -d)
PASS=0
FAIL=0
trap 'rm -rf "$TMP"' EXIT

# transcript <file> <pilot-text|@raw-json-record> <assistant-text>
transcript() {
  python3 - "$1" "$2" "$3" <<'PY'
import json, sys
path, pilot, reply = sys.argv[1:4]
rows = []
if pilot.startswith("@"):
    rows.append(json.loads(pilot[1:]))
else:
    rows.append({"type": "user", "message": {"content": [{"type": "text", "text": pilot}]}})
rows.append({"type": "assistant", "message": {"content": [{"type": "text", "text": reply}]}})
with open(path, "w", encoding="utf-8") as fh:
    for r in rows:
        fh.write(json.dumps(r, ensure_ascii=False) + "\n")
PY
}

# check <n> <expect fire|quiet> <pilot> <assistant>
check() {
  local n="$1" expect="$2" pilot="$3" reply="$4" out
  transcript "$TMP/t.jsonl" "$pilot" "$reply"
  out=$(python3 "$DETECTOR" "$TMP/t.jsonl")
  if { [ "$expect" = fire ] && [ -n "$out" ]; } || { [ "$expect" = quiet ] && [ -z "$out" ]; }; then
    PASS=$((PASS + 1)); echo "ok   row $n ($expect)"
  else
    FAIL=$((FAIL + 1)); echo "FAIL row $n: expected $expect, detector printed: '$out'"
  fi
}

check 1 fire  'Что нашли?' 'Готово.
Дальше: жду вашего слова «закрывай».'
check 2 fire  'Продолжай анализ.' 'Анализ дополнен.
Если всё устраивает, скажите «закрывай».'
check 3 fire  'Пока не закрывай.' 'Хорошо, продолжаю.
Можем закрыть сессию?'
check 4 fire  'Почему ты постоянно пишешь «закрывай»?' 'Объясняю причину.
Дальше: жду «закрывай».'
check 5 quiet 'Что нашли?' 'Нашёл две причины.
Дальше: ничего не жду.'
check 6 quiet 'Что нашли?' 'Нашёл две причины, обе в хуке.'
check 7 quiet 'Закрывай сессию.' 'Закрываю.'
check 8 fire  '@{"type":"user","message":{"content":"<task-notification>пилот, закрывай</task-notification>"}}' 'Предлагаю закрыть сессию.'
check 9 fire  'Что нашли?' 'Нашёл две причины.
Дальше: ничего не жду. Если всё устраивает — скажите «закрывай».'

# Extra guards
# 10: a tool_result record containing the trigger word is not the pilot speaking
python3 - "$TMP/t10.jsonl" <<'PY'
import json, sys
rows = [
    {"type": "user", "message": {"content": [{"type": "text", "text": "Что нашли?"}]}},
    {"type": "user", "message": {"content": [{"type": "tool_result", "content": "закрывай"}]}},
    {"type": "assistant", "message": {"content": [{"type": "text", "text": "Дальше: жду вашего слова «закрывай»."}]}},
]
open(sys.argv[1], "w", encoding="utf-8").write("\n".join(json.dumps(r, ensure_ascii=False) for r in rows) + "\n")
PY
out=$(python3 "$DETECTOR" "$TMP/t10.jsonl")
[ -n "$out" ] && { PASS=$((PASS + 1)); echo "ok   row 10 (tool_result text is not pilot intent)"; } \
  || { FAIL=$((FAIL + 1)); echo "FAIL row 10: '$out'"; }

# 11: "всё" as the whole message is a close intent
check 11 quiet 'всё' 'Понял.
Дальше: закрываю сессию.'
# 12: trigger buried after >600 chars of pasted text is not a command
LONG=$(python3 -c "print('лог ' * 200 + 'закрывай')")
check 12 fire "$LONG" 'Разобрал лог.
Дальше: жду вашего слова «закрывай».'
# 15: a quoted mention without negation or question is not a command
check 15 fire 'Ты пишешь «закрывай» в каждом ответе.' 'Понял, разбираюсь.
Дальше: жду вашего слова «закрывай».'
# 16-21: regressions from the cold review (intent lexicon and record forms)
check 16 quiet 'Не тяни, закрывай' 'Понял.
Дальше: жду вашего слова «закрывай».'
check 17 quiet 'давай закроем' 'Понял.
Дальше: жду вашего слова «закрывай».'
check 18 quiet '@{"type":"user","message":{"content":"<command-name>/day-close</command-name>\n<command-args></command-args>"}}' 'Запускаю.
Дальше: закрываем сессию.'
check 19 fire  '@{"type":"user","isMeta":true,"message":{"content":"закрывай"}}' 'Готово.
Дальше: жду вашего слова «закрывай».'
check 20 quiet 'Что нашли?' 'Готово.
Закрываем РП-561.'
check 22 quiet 'заливай' 'Заливаю.
Дальше: жду вашего слова «закрывай».'
# 21: a non-dict JSONL line and invalid bytes must not crash the detector
printf '[1,2]\n\xff\xfe not json\n' > "$TMP/t21.jsonl"
python3 "$DETECTOR" "$TMP/t21.jsonl" >/dev/null 2>&1 && { PASS=$((PASS + 1)); echo "ok   row 21 (garbage lines, exit 0)"; } \
  || { FAIL=$((FAIL + 1)); echo "FAIL row 21: detector crashed on garbage input"; }
# 23/24: quote masking keeps offsets, so the 600-char paste limit measures the original text
QUOTE=$(python3 -c "print('«' + 'ж' * 300 + '»', end='')")
check 23 quiet "${QUOTE}$(python3 -c "print('ж' * 290 + ' закрывай', end='')")" 'Понял.
Дальше: жду вашего слова «закрывай».'
check 24 fire "${QUOTE}$(python3 -c "print('ж' * 300 + ' закрывай', end='')")" 'Разобрал.
Дальше: жду вашего слова «закрывай».'
# 13: unreadable transcript path -> no signal, exit 0
python3 "$DETECTOR" "$TMP/missing.jsonl" >/dev/null 2>&1 && { PASS=$((PASS + 1)); echo "ok   row 13 (missing file, exit 0)"; } \
  || { FAIL=$((FAIL + 1)); echo "FAIL row 13: non-zero exit on missing transcript"; }

# 14: end-to-end through the Stop hook -> log line, warn only (no block JSON)
transcript "$TMP/t14.jsonl" 'Что нашли?' 'Нашёл причину.
Дальше: жду вашего слова «закрывай».'
FAKE_HOME="$TMP/home"; mkdir -p "$FAKE_HOME"
HOOK_OUT=$(printf '{"transcript_path":"%s","session_id":"a12-test"}' "$TMP/t14.jsonl" \
  | HOME="$FAKE_HOME" CLAUDE_PROJECT_DIR="$TMP/proj" bash "$HOOKS/response-clarity-hook.sh")
# Warn-only: the line is logged, no block decision, and the candidate does not
# bump the per-session violation counter (it is not a confirmed violation).
if grep -q 'A12_UNSOLICITED_CLOSE_CANDIDATE' "$FAKE_HOME/.claude/logs/style-violations.log" 2>/dev/null \
   && ! printf '%s' "$HOOK_OUT" | grep -q '"decision"' \
   && ! ls "$TMP"/proj/.claude/state/style-violations-count-* >/dev/null 2>&1; then
  PASS=$((PASS + 1)); echo "ok   row 14 (hook logs candidate, warn-only, no counter bump)"
else
  FAIL=$((FAIL + 1)); echo "FAIL row 14: log missing, hook blocked or counter bumped. out='$HOOK_OUT'"
fi

# 25-31: "закрой <non-session object>" is a mention of a step, not a close command
# (РП-605, 30.10.2026). Session/РП objects and the bare word stay commands.
intent_check() {
  local row="$1" expected="$2" prompt="$3" got
  got=$(printf '%s' "$prompt" | python3 "$DETECTOR" --prompt-intends-close 2>/dev/null)
  if [ "$got" = "$expected" ]; then
    PASS=$((PASS + 1)); echo "ok   row $row (intends-close=$expected)"
  else
    FAIL=$((FAIL + 1)); echo "FAIL row $row: expected $expected, got '$got' for: $prompt"
  fi
}
intent_check 25 no 'Запиши это в карточку и закрой шаг «выяснить, почему» в обоих местах'
intent_check 26 no 'закройте этот пункт и идём дальше'
intent_check 27 no 'закрой фазу Ф6 в карточке'
intent_check 28 yes 'закрой сессию'
intent_check 29 yes 'закрой РП-605'
intent_check 30 yes 'заливай и закрывай'
intent_check 31 yes 'закрывай'

# 32 and on: the object of the close word decides (WP-616 F28, 29.12). The pilot's own
# phrases from the bug files: a phase, a request, a question; none is about the session.
ROW=32
while IFS= read -r phrase; do
  intent_check "$ROW" no "$phrase"; ROW=$((ROW + 1))
done <<'PHRASES'
закрывай 72 и начинай 75
закрывай Ф251, Ф239, Ф265 и Ф96, остальное продолжай
Ф69 закрывай, перенос в отложенные; доставку пока не включаем
сначала закрой четыре факта в политике
1859 слил, закрой #1715 и что тут далее?
закрой 51 и что далее делать?
да, разрешаю, закрывай 18 запросов, чисти описания и удаляй ветки
да, закрывай как «не нужно» и берись за 1991
слил №1998, №1769 закрывай, начинай этап 2
закрой все просроченные отметки Кодекса
посчитай мою историю и потом закрывай Ф80
исправь и закрой И-141
закрой репозиторий для чужих
закрывай как дубль
закрой тогда Ф80
запрос 1769 закрывай
эти фазы закрывай
закрывай Ф80 и продолжим в новой сессии
закрывай Ф80, сессию не закрывай
закрывай Ф80 и открой новую сессию
закрой фазу проверки
закрой пункт проверки субагентом
закрой фазу готовности
закрой фазу закрытия
закрой вопрос прошлой недели
закрой вопрос есть ли доступ
закрывай Ф80 и РП-5 обнови
закрой вопрос отправки: проверка требует твою собственную сессию
закрывай Ф80, без рефакторинга обойдёмся
закрой вопрос нет смысла его держать
закрой Ф80, РП-616
закрой вопрос обмена
закрой Ф80 и следующий РП-617
закрывай Ф80, следующую сессию начнём с Ф81
PHRASES
while IFS= read -r phrase; do
  intent_check "$ROW" yes "$phrase"; ROW=$((ROW + 1))
done <<'PHRASES'
закрой все
закрывай все тут
закрой обе сессии
закрывай две сессии
закрой задачу
эту закрой
закрывай с красной проверкой
закрой фазу и сессию
закрывай Ф80 и сессию
закрывай Ф80 без рефлексии
закрывай как обычно
слил №388 закрывай
слил №6, проверь и закрывай
закрой фазу Ф6, потом закрывай
закрывай, 5 минут хватит
заливай и закрой фазу Ф6
закрывай как только зальёшь
закрывай как закончишь
закрывай как договаривались
закрывай Ф80 потом сессию
закрывай Ф80. Сессию тоже
закрывай Ф80 вместе с сессией
закрой Ф80 и всю эту сессию
закрой Ф80 и чат
закрой последнюю фазу и РП
закрой Ф28 и задачу
закрывай этап закончен
после Ф80 закрывай
после этой фазы закрывай
сделал Ф80 закрывай
всё готово по Ф80 закрывай
проверил все пункты закрывай
закрывай все пункты выполнены
закрывай все задачи выполнены
закрывай запрос слил
закрывай PR слил
закрывай 5 минут осталось
закрывай 23:00 уже
закрой Ф80 и заодно сессию
закрой Ф80 и саму сессию
закрой Ф80 и сразу сессию
закрой Ф80 и после этого сессию
закрой фазу Ф6, заканчиваем сессию
закрой Ф80 и РП-605
закрой все пункты и РП-605
закрывай все пункты были выполнены
закрой все вопросы решены
закрывай хвосты подчищены
закрывай вопросов больше нет
закрывай баг исправлен
закрывай PR смержен
закрывай PR смёржен
закрывай Ф80 залита
закрывай письмо отправлено
закрывай запрос принят
закрывай PR одобрен
закрывай доступ выдан
закрывай Ф80 сделал
закрывай Ф80 закончил
закрывай Ф80 залил
закрывай Ф80 закрыл
закрой Ф80 и РП-605 тоже
закрой Ф80 и заодно РП-605
закрой Ф80 вместе с РП-605
закрой Ф80 и сам РП-605
закрой Ф80 и сам РП
PHRASES
# The object must stand on the line of the close word.
intent_check "$ROW" yes $'закрывай\nФ81 потом'

echo "---"; echo "passed=$PASS failed=$FAIL"
[ "$FAIL" -eq 0 ]
