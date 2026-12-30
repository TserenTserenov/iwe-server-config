#!/bin/bash
# Pipeline Gate Reminder Hook (UserPromptSubmit)
# Зеркало close-gate-reminder.sh (WP-484 Ф74б) для WP-503 (умный конвейер).
#
# Проблема, которую решает: 17.08.2026, живой инцидент — агент объявил
# «запускаю умный конвейер (РП503) на список карточек 515,476,427,...»,
# фактически разведал их субагентами общего назначения и правил файлы
# напрямую, ни разу не вызвав wp-run-scheduled-tsekh1.sh. Работа была
# реальна, но заявленный конвейерный механизм подменён собой — обнаружено
# постфактум пилотом по отсутствию событий в ledger, не самим агентом.
#
# Sentinel здесь — только маркер «в этой сессии объявлено намерение прогнать
# конвейер на список WP-N». Фактическую блокировку прямого Edit/Write
# заявленных карточек делает pipeline-runner-gate.sh (PreToolUse).
#
# Команда (решение пилота 30.12.2026, WP-503 И-38): отдельная строка сообщения
#   конвейер: 515, 476
# Другие слова о конвейере запрет не включают. До этого хватало слова «конвейер»
# рядом с двумя числами, и запрет срабатывал на упоминания (bug-2026-09-03);
# распознать команду в свободной речи перечнем форм не удалось.

# lower_text: Unicode-safe lowercasing (GNU tr does not fold Cyrillic); tr if the lib is absent.
. "${BASH_SOURCE[0]%/*}/lib/text-lower.sh" 2>/dev/null || lower_text() { tr '[:upper:]' '[:lower:]'; }
INPUT=$(cat)
SANITIZED=$(printf '%s' "$INPUT" | LC_ALL=C tr '\n\r\t' '   ')
PROMPT=$(printf '%s' "$SANITIZED" | jq -r '.prompt // empty' | tr -d '\r' | lower_text)
SESSION_ID=$(printf '%s' "$INPUT" | jq -r '.session_id // "unknown"' 2>/dev/null)
[ -n "$SESSION_ID" ] || SESSION_ID="unknown"
SESSION_ID=$(printf '%s' "$SESSION_ID" | tr -cd 'A-Za-z0-9._-')
[ -n "$SESSION_ID" ] || SESSION_ID="unknown"

IWE_ROOT="${CLAUDE_PROJECT_DIR:-$HOME/IWE}"
OBLIGATION_CLI="$IWE_ROOT/${IWE_GOVERNANCE_REPO:-DS-my-strategy}/scripts/pipeline_obligation.py"

_obligation_available() {
  [ -x "$(command -v python3)" ] && [ -f "$OBLIGATION_CLI" ]
}

# Claude Code delivers additionalContext of UserPromptSubmit only inside hookSpecificOutput.
_emit_context() {
  jq -cn --arg ctx "$1" '{hookSpecificOutput: {hookEventName: "UserPromptSubmit", additionalContext: $ctx}}'
}

# --- arm: a line «конвейер: <card numbers>» and nothing else in that line ---
# A recognised command goes before the cancel phrases: «конвейер: 515, 476» followed by
# «остальные без конвейера» must arm the listed cards. An unrecognised one goes after them:
# «конвейер: не надо, работай сама» is a cancel.
# Two to four digits, no leading zero: pipeline-runner-gate.sh and the cancel below read
# card numbers the same way, so a shorter number could be armed but never released.
COMMAND_RE='^[[:space:]]*конвейер[[:space:]]*:'
CARD_RE='((рп|wp)[ -]?|№ ?)?[1-9][0-9]{1,3}'
LIST_RE="${COMMAND_RE}[[:space:]]*${CARD_RE}([[:space:],;]+(и +)?${CARD_RE})*[[:space:].,;]*\$"
COMMAND_LINES=$(printf '%s\n' "$PROMPT" | grep -E "$COMMAND_RE")
UNREAD=""
if printf '%s' "$COMMAND_LINES" | grep -qvE "$LIST_RE"; then
  UNREAD="Строка «конвейер: …» не распознана и запрета не включила: после двоеточия ждут только номера РП из 2–4 цифр, например «конвейер: 515, 476». Если пилот просил запустить конвейер, скажи ему об этом и попроси повторить команду."
fi
WP_LIST=$(printf '%s\n' "$COMMAND_LINES" | grep -E "$LIST_RE" | grep -oE '[0-9]+' | paste -sd, -)
if [ -n "$WP_LIST" ]; then
  if _obligation_available \
    && python3 "$OBLIGATION_CLI" arm --session-id "$SESSION_ID" --wp-numbers "$WP_LIST" --mode block >/dev/null 2>&1; then
    NOTE="Обязательство конвейера (WP-503) взведено для карточек: ${WP_LIST}. Прямая правка их файлов (Edit/Write) заблокирована, пока для каждой не вызван wp-run-scheduled-tsekh1.sh или wp-sync-bundle.sh либо пилот не отменил обязательство фразой «не через конвейер»/«работай сама». Разведка (Read, Agent-субагенты) не блокируется."
  else
    NOTE="Запрет прямой правки карточек ${WP_LIST} не включён: pipeline_obligation.py недоступен или завершился с ошибкой. Скажи об этом пилоту и веди карточки через wp-run-scheduled-tsekh1.sh."
  fi
  _emit_context "${NOTE}${UNREAD:+ Ещё одна строка: ${UNREAD}}"
  exit 0
fi

# --- явная отмена (полная или по одному WP) ---
# «не через конвейер», «работай сама» -- полная отмена.
# «515 не через конвейер» / «427 сама делай» -- отмена одного WP (номер уже
# должен быть в тексте фразы; при отсутствии числа падаем в полную отмену).
if echo "$PROMPT" | grep -qE '(не через конвейер|без конвейера|работай сама|сама делай|в обход конвейера)'; then
  if _obligation_available; then
    WP_IN_PHRASE=$(printf '%s' "$PROMPT" | grep -oE '[0-9]{2,4}' | head -1)
    if [ -n "$WP_IN_PHRASE" ]; then
      python3 "$OBLIGATION_CLI" cancel --session-id "$SESSION_ID" --wp "$WP_IN_PHRASE" \
        --actor pilot --reason "$(printf '%s' "$PROMPT" | cut -c1-200)" >/dev/null 2>&1
    else
      python3 "$OBLIGATION_CLI" cancel --session-id "$SESSION_ID" \
        --actor pilot --reason "$(printf '%s' "$PROMPT" | cut -c1-200)" >/dev/null 2>&1
    fi
  fi
fi

# Reached after a cancel as well: «конвейер: 515, 476 пожалуйста» followed by «остальные
# без конвейера» arms nothing, and the agent must know it.
if [ -n "$UNREAD" ]; then
  _emit_context "$UNREAD"
  exit 0
fi

echo '{}'
exit 0
