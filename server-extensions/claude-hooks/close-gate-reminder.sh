#!/bin/bash
# Close Gate Reminder Hook (v6 — close-obligation, WP-484 Ф74б, 07.08.2026)
# Event: UserPromptSubmit
# Day Close → ПРЯМАЯ ИНСТРУКЦИЯ вызвать /run-protocol day-close (не напоминание).
# Session Close → compact-чеклист + sentinel для close-runner-gate.sh (PreToolUse)
#   + obligation armed (close_obligation.py) — автомат обязательства Ф74б.
# Cancel/override фразы пилота → аудируемый переход (ledger close_obligation),
#   не молчаливое удаление. Ошибки arm/cancel НЕ маскируются || true — hook
#   честно сообщает неуспех и не заявляет, что obligation создана/снята.
# Read-only на прошлое (не меняет файлы репо), кроме sentinel в /tmp и state-файлов
# obligation в .iwe-runtime (через close_obligation.py).
# Версия: 2026-08-07 (Ф74б). Fix: multiline prompt ломал jq (6-й инцидент 3 апр).
#
# Sentinel (WP-482, 25.07.2026): текстовая инструкция «раннер — первое действие
# Quick Close» уже стояла в protocol-close.md с 17.07 — 24.07 LLM прочитал её
# буквально и всё равно продублировал шаги руками (найдено живьём, см. WP-482
# «Осталось» запись 24.07). Инструкция внутри текста, который сам же LLM
# интерпретирует, не может быть механизмом принуждения. Sentinel здесь —
# только маркер «в этой сессии объявлено намерение Close»; фактическую
# блокировку прямого `git commit` в обход раннера делает close-runner-gate.sh.
#
# Ф74б: obligation НЕ снимается следующим нерелевантным промптом (в отличие от
# sentinel, чьё удаление на любой другой фразе — фикс 04.08 против ложных
# блокировок коммитов, он сохранён). Обязательство снимают только: verified
# completed (Stop-гейт), cancel-close, close-override. Режимы: точный intent
# («закрывай/закрой») → mode=block; широкая эвристика («заливай/запуши») →
# mode=warn (консенсус пир-сессии 2026-08-07-08, ход 4-6).

# lower_text: Unicode-safe lowercasing (GNU tr does not fold Cyrillic); tr if the lib is absent.
. "${BASH_SOURCE[0]%/*}/lib/text-lower.sh" 2>/dev/null || lower_text() { tr '[:upper:]' '[:lower:]'; }
# The one output of a run that carries a message for the agent. Claude Code delivers
# additionalContext of UserPromptSubmit only inside hookSpecificOutput ("UserPromptSubmit
# decision control", code.claude.com/docs/en/hooks). Used for the shorthand texts only.
_emit_context() {
  jq -cn --arg ctx "$1" '{hookSpecificOutput: {hookEventName: "UserPromptSubmit", additionalContext: $ctx}}'
}
# WP-561 F110 (review 21.12): the other texts are not fit for delivery yet, so they keep
# main's top-level form, which is not delivered; $2, an option В warning, is delivered.
_emit_undelivered() {
  jq -cn --arg ctx "$1" --arg note "${2:-}" '{additionalContext: $ctx}
    + (if $note == "" then {} else {hookSpecificOutput: {hookEventName: "UserPromptSubmit", additionalContext: $note}} end)'
}
INPUT=$(cat)
# Устойчивость к многострочным промптам: literal \n в JSON value
# невалиден для jq. Заменяем все control chars на пробелы до парсинга.
SANITIZED=$(printf '%s' "$INPUT" | LC_ALL=C tr '\n\r\t' '   ')
PROMPT_ORIGINAL_CASE=$(printf '%s' "$SANITIZED" | jq -r '.prompt // empty')
PROMPT=$(printf '%s' "$PROMPT_ORIGINAL_CASE" | lower_text)
# WP-484 (19.11, independent review): a background-task notification or a subagent
# hand-back arrives as a prompt and can contain the close words; it is not the pilot's
# command and must not arm the close intent. Same signatures as
# pilot-witness-recorder.sh (leading whitespace/CR ignored, text that merely mentions
# a tag mid-sentence is still the pilot's). No output, the hook stays silent.
MACHINE_PROBE=${PROMPT_ORIGINAL_CASE#"${PROMPT_ORIGINAL_CASE%%[![:space:]]*}"}
case "$MACHINE_PROBE" in
  "[SYSTEM NOTIFICATION"*|"<task-notification"*|"<agent-message from="*) exit 0 ;;
esac
SESSION_ID=$(printf '%s' "$INPUT" | jq -r '.session_id // empty' 2>/dev/null)
# Fallback + exact-reject (WP-484 Ф148, cold-context review 31.08, peer-session
# 2026-08-31-40-close-runner-gate-session): this hook (UserPromptSubmit) writes
# the sentinel that close-runner-gate.sh (PreToolUse) reads at
# "$SENTINEL_DIR/$SESSION_ID.flag" -- the two MUST resolve session_id the same
# way, or the writer files under one id while the reader looks under another
# and the whole gate silently no-ops (fail-open, not fail-closed). Mirrors the
# resolution now used there: env fallback before giving up, then a strict
# charset check instead of `tr -cd` silently stripping bad characters into a
# different (colliding) value. "unknown" stays the last-resort bucket here
# (unlike the PreToolUse gate, this hook can't just exit -- it always has to
# emit an additionalContext JSON), not for lookups that must not misfire.
if [ -z "$SESSION_ID" ] && [ -n "${CLAUDE_CODE_SESSION_ID:-}" ]; then
  SESSION_ID="$CLAUDE_CODE_SESSION_ID"
fi
[ -n "$SESSION_ID" ] || SESSION_ID="unknown"
case "$SESSION_ID" in
  *[!A-Za-z0-9._-]*) SESSION_ID="unknown" ;;
esac

# The close route switch file is read from the same root as session-guard.sh and
# close_obligation.py (IWE_ROOT), not from the project dir this hook works in.
CLOSE_ROUTE_SWITCH_ROOT="${IWE_ROOT:-$HOME/IWE}"
IWE_ROOT="${CLAUDE_PROJECT_DIR:-$HOME/IWE}"
# F228: serialize this entire producer with release, including sentinel writes
# outside close_obligation. An inherited FD is checked, never just an env flag.
LOCAL_RELEASE_CLI="$IWE_ROOT/${IWE_GOVERNANCE_REPO:-DS-my-strategy}/scripts/session_local_release.py"
if [ -n "$SESSION_ID" ] && [ "$SESSION_ID" != unknown ] && [ -f "$LOCAL_RELEASE_CLI" ]; then
  if ! IWE_ROOT="$IWE_ROOT" python3 "$LOCAL_RELEASE_CLI" hook-check --agent claude-code --harness-session-id "$SESSION_ID" >/dev/null 2>&1; then
    printf '%s' "$INPUT" | IWE_ROOT="$IWE_ROOT" python3 "$LOCAL_RELEASE_CLI" hook \
      --agent claude-code --harness-session-id "$SESSION_ID" --event UserPromptSubmit -- bash "$0"
    exit $?
  fi
fi

# WP-561 F61, pilot decisions 2D (16.11) and 17.11: the pilot's shorthands
# count only as the whole message; a question mark makes it a question.
# «СЗ» = close without the reflection question: expanded to the phrase the
# pilot would otherwise type, so every branch below treats it exactly like it.
# «ПСЗ» = check with a subagent first, then push and close without reflection
# (CLAUDE.md section 9). It must not arm the close: the check comes first and
# may stop the close. Only the skip of the reflection question is recorded
# (the PSZ branch below); the agent starts the close itself after the check.
# WP-561 F81 (21.11): the shorthand also counts as the last word after an
# instruction ("вноси и доделай и потом ПСЗ"); the shared filter
# a12-unsolicited-close.py --shorthand-verdict decides (quotes, negations, questions,
# the 600-char paste limit) and writes the recognition log. A filter failure falls
# back to the whole-message check below (the behaviour before F81); so does an empty
# answer: the verdict mode always prints a word ("none" included), and a filter that
# predates it prints nothing for the unknown flag.
# Runs after the F228 re-entry above, so each message is parsed and logged once.
# A trailing «СЗ» arms the close in warn mode: the instruction before it may need
# commits and questions to the pilot, which block mode would stop; the Stop gate
# still reminds about the close.
# WP-561 F110 option В (И-65, 18.12): a shorthand named in no command form ("miss")
# records nothing; the generic exit below only warns the agent that the skip was
# NOT recorded, so the pilot is asked for «без рефлексии» at once, not after the check.
PSZ_SHORTHAND=false
SZ_TRAILING=false
SHORTHAND_MISS=false
PSZ_FORM=""
SHORTHAND=""
SHORTHAND_FILTER="${BASH_SOURCE[0]%/*}/a12-unsolicited-close.py"
if ! SHORTHAND=$(printf '%s' "$PROMPT_ORIGINAL_CASE" | IWE_ROOT="$IWE_ROOT" python3 "$SHORTHAND_FILTER" --shorthand-verdict 2>/dev/null) \
    || [ -z "$SHORTHAND" ]; then
  SHORTHAND=""
  if printf '%s' "$PROMPT" | grep -qxE '[[:space:][:punct:]]*(п)?сз[[:space:][:punct:]]*' \
      && ! printf '%s' "$PROMPT" | grep -q '?'; then
    if printf '%s' "$PROMPT" | grep -q 'псз'; then SHORTHAND="psz whole"; else SHORTHAND="sz whole"; fi
  fi
fi
case "$SHORTHAND" in
  "psz "*)
    PSZ_SHORTHAND=true
    PSZ_FORM="${SHORTHAND#psz }"
    PROMPT_ORIGINAL_CASE="без рефлексии" ;;
  "sz whole") PROMPT_ORIGINAL_CASE="закрывай без рефлексии" ;;
  "sz trailing")
    SZ_TRAILING=true
    PROMPT_ORIGINAL_CASE="без рефлексии" ;;
  miss)
    SHORTHAND_MISS=true
    SHORTHAND="" ;;
  none) SHORTHAND="" ;;
esac
[ -n "$SHORTHAND" ] && PROMPT="$PROMPT_ORIGINAL_CASE"

OBLIGATION_CLI="$IWE_ROOT/${IWE_GOVERNANCE_REPO:-DS-my-strategy}/scripts/close_obligation.py"
SENTINEL_DIR="/tmp/iwe-close-intent"
REASON=$(printf '%s' "$PROMPT" | cut -c1-200)

# WP-520 (тридцать вторая находка, 14.08.2026, пир-сессия с Codex): pending-
# reflection state. Читается ЗДЕСЬ, до любых arm/record-intent вызовов этого
# исполнения — иначе pending, поставленный этим же вызовом (см. ниже), тут же
# проверялся бы и снимался в нём самом (edge case, поймано Codex ход 4).
PENDING_DIR="/tmp/iwe-close-intent"
PENDING_FILE="$PENDING_DIR/$SESSION_ID.pending-reflection"
PENDING_EXISTED_BEFORE_THIS_RUN="false"
[ -f "$PENDING_FILE" ] && PENDING_EXISTED_BEFORE_THIS_RUN="true"

_obligation_available() {
  [ -x "$(command -v python3)" ] && [ -f "$OBLIGATION_CLI" ]
}

_run_obligation() {
  python3 "$OBLIGATION_CLI" "$@" 2>&1
}

# WP-520 (14.08.2026): фразы отказа от рефлексии — единый паттерн для обеих
# точек детекции (внутри intent-записи и standalone-ветки в конце файла).
SKIP_REFLECTION_RE='(без *рефлекс|не спрашивай.{0,20}рефлекс|пропусти.{0,20}рефлекс|нет *рефлекс|рефлекс[^ ]* *(нет|не нуж|не надо|отсутствует|пропу))'

# --- Ф74б: явная отмена обязательства пилотом (аудируемый cancel-close) ---
# Голое «нет» (+ опционально одно слово) добавлено 11.08: полноценное
# распознавание «это команда закрыть vs цитата/упоминание» регэкспом на
# свободном тексте уже обсуждалось и отклонено (пир-сессия 2026-08-11-05,
# см. комментарий в _record_close_intent ниже) — не переоткрывать. Это
# точечное расширение самого частого случая отмены, не попытка решить класс.
# WP-561 (29.09.2026, пир-сессия ...-wp561-close-proposal-bias): фразы отмены ищем в тексте с
# замаскированными кавычками, иначе цитата «не закрывай» в чужом тексте или вопросе про саму
# фразу снимает настоящее обязательство. Сбой маскировки = исходный текст (прежнее поведение).
CANCEL_FILTER="$(dirname "${BASH_SOURCE[0]}")/a12-unsolicited-close.py"
CANCEL_PROMPT="$PROMPT"
if [ -f "$CANCEL_FILTER" ] && command -v python3 >/dev/null 2>&1; then
  MASKED_PROMPT=$(printf '%s' "$PROMPT" | python3 "$CANCEL_FILTER" --mask-quotes 2>/dev/null) && [ -n "$MASKED_PROMPT" ] && CANCEL_PROMPT="$MASKED_PROMPT"
fi
if echo "$CANCEL_PROMPT" | grep -qE '(не закрывай|не надо закрывать|отмена закрытия|отмени закрытие|отставить закрытие)' || {
  echo "$CANCEL_PROMPT" | grep -qE '^нет[,.!]?( [а-яё]+)?[,.!]?$' &&
    ! echo "$PROMPT" | grep -qE "$SKIP_REFLECTION_RE"
}; then
  if _obligation_available; then
    OUT=$(_run_obligation cancel --session-id "$SESSION_ID" \
      --action cancel-close --actor pilot --reason "$REASON")
    RC=$?
    if [ "$RC" -ne 0 ] || printf '%s' "$OUT" | grep -q '"status": "error"'; then
      _emit_undelivered "❌ ОШИБКА cancel-close: ledger append не удался, obligation остаётся активной. Не утверждай, что закрытие отменено. Пилот должен разрешить ситуацию вручную или повторить cancel-close позже."
      exit 0
    fi
  fi
  rm -f "$SENTINEL_DIR/$SESSION_ID.flag" 2>/dev/null
  _emit_undelivered "Обязательство закрытия сессии снято пилотом (cancel-close записан в ledger). Продолжай работу, Quick Close не требуется."
  exit 0
fi

# --- Ф74б: явный обход раннера по команде пилота (аудируемый close-override) ---
if echo "$PROMPT" | grep -qE '(в обход раннера|без раннера|в обход process-runner)'; then
  if _obligation_available; then
    OUT=$(_run_obligation cancel --session-id "$SESSION_ID" \
      --action close-override --actor pilot --reason "$REASON")
    RC=$?
    if [ "$RC" -ne 0 ] || printf '%s' "$OUT" | grep -q '"status": "error"'; then
      _emit_undelivered "❌ ОШИБКА close-override: ledger append не удался, obligation остаётся активной. Не утверждай, что пилот разрешил обход раннера."
      exit 0
    fi
  fi
  rm -f "$SENTINEL_DIR/$SESSION_ID.flag" 2>/dev/null
  _emit_undelivered "Пилот явно разрешил закрытие В ОБХОД раннера (close-override записан в ledger с цитатой). Закрывай вручную, но в отчёте честно назови это «закрытие в обход раннера по команде пилота», а не «Quick Close»."
  exit 0
fi

# Day Close → ПРИНУДИТЕЛЬНЫЙ вызов /run-protocol
# Release 0.42 (issue #1472, WP-610 F9): trigger phrases and the instruction come
# from the language catalogs (.claude/lib/locale/*.json, every shipped language
# is recognised), and quoted words are not requests: «…», „…“, "…" and “…” are
# cut out before matching, so "я не писал «закрывай день»" stays silent.
# A catalog failure falls back to the built-in Russian phrase and text, so the
# instruction is never lost.
DAY_CLOSE_TEXT_FALLBACK="⛔ БЛОКИРУЮЩЕЕ: Day Close выполняется ТОЛЬКО через skill /run-protocol с аргументом 'day-close'. ПЕРВОЕ И ЕДИНСТВЕННОЕ действие = вызвать Skill tool: skill='run-protocol', args='day-close'. НЕ читать protocol-close.md вручную. НЕ выполнять шаги самостоятельно. НЕ писать итоги без /run-protocol. Причина: 5 инцидентов пропуска шагов при ручном исполнении (15, 18, 19, 27 мар). /run-protocol гарантирует пошаговый TodoList + верификацию Haiku R23."
DAY_PROMPT_UNQUOTED=$(printf '%s' "$SANITIZED" \
  | jq -r '(.prompt // "") | gsub("«[^»]*»|„[^“]*“|\"[^\"]*\"|“[^”]*”"; " ")' 2>/dev/null \
  | lower_text)
DAY_CLOSE_TEXT=""
if . "${BASH_SOURCE[0]%/*}/../lib/i18n.sh" 2>/dev/null; then
  i18n_match recognition.close_day "$DAY_PROMPT_UNQUOTED"
  case $? in
    0) DAY_CLOSE_TEXT=$(i18n_msg agent.close_gate.day 2>/dev/null) || DAY_CLOSE_TEXT="$DAY_CLOSE_TEXT_FALLBACK" ;;
    1) ;;
    *) echo "$DAY_PROMPT_UNQUOTED" | grep -qE '(итоги дня|закрываю день|закрывай день)' && DAY_CLOSE_TEXT="$DAY_CLOSE_TEXT_FALLBACK" ;;
  esac
elif echo "$DAY_PROMPT_UNQUOTED" | grep -qE '(итоги дня|закрываю день|закрывай день)'; then
  DAY_CLOSE_TEXT="$DAY_CLOSE_TEXT_FALLBACK"
fi
if [ -n "$DAY_CLOSE_TEXT" ]; then
  _emit_undelivered "$DAY_CLOSE_TEXT"
  exit 0
fi

# Session Close (точный intent) → mode=block; широкая эвристика → mode=warn
_arm_obligation() {
  local mode="$1"
  # WP-484 (peer-session 2026-08-31-43-close-obligation-orphan-recovery,
  # consensus with Codex): SESSION_ID falls into the "unknown" bucket
  # (resolution block above) only when BOTH the payload and
  # CLAUDE_CODE_SESSION_ID are empty, or the resolved value fails the
  # charset check. Arming an obligation under "unknown" and telling the
  # agent "Обязательство закрытия зафиксировано" was a LIE in the one case
  # that matters: protocol-stop-gate.sh resolves its own SESSION_ID
  # independently (protocol-stop-gate.sh:34+43) and, with both sources
  # empty there too, skips the ENTIRE obligation check silently (fail-open)
  # -- the "unknown" obligation this hook just armed can never be found and
  # verified on Stop. Fail loud instead of a false "зафиксировано" (P1/P4,
  # engineering code style: no silent success on an unverifiable claim).
  # This is fail-VISIBLE, not fail-closed: UserPromptSubmit hooks in this
  # repo never use exit 2 to block the prompt itself (that pattern is
  # PreToolUse-only here, see close-runner-gate.sh/wp-gate-check.sh/etc.) --
  # refusing to arm/sentinel plus a loud additionalContext is the maximum
  # degradation available at this hook's event type (cold-context review,
  # session 2026-08-31-40, High finding; closed here, not silently deferred
  # again).
  if [ "$SESSION_ID" = "unknown" ]; then
    _emit_undelivered "❌ session_id не определён (payload и CLAUDE_CODE_SESSION_ID оба пусты, либо в найденном значении недопустимые символы) — обязательство НЕ создано, sentinel НЕ записан. Stop-гейт не сможет подтвердить выполнение Close для этой сессии. Не заявляй, что закрытие отслежено — проведи Close вручную с повышенным вниманием."
    exit 0
  fi
  if _obligation_available; then
    OUT=$(_run_obligation arm --session-id "$SESSION_ID" --mode "$mode")
    RC=$?
    if [ "$RC" -ne 0 ] || printf '%s' "$OUT" | grep -q '"status": "error"'; then
      _emit_undelivered "❌ ОШИБКА arm close-obligation: не удалось создать obligation. Не утверждай, что Quick Close заармирован. Без obligation тихое завершение сессии не будет заблокировано на Stop-гейте."
      exit 0
    fi
  fi
}

# The sentinel makes close-runner-gate.sh hold direct git commit/push until the
# runner starts (it lets them through only when it can read mode=warn).
_arm_and_sentinel() {
  local mode="$1"
  local broad="$2"
  _arm_obligation "$mode"
  mkdir -p "$SENTINEL_DIR" 2>/dev/null
  printf '{"session_id":"%s","created_at":"%s"}' \
    "$SESSION_ID" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    > "$SENTINEL_DIR/$SESSION_ID.flag" 2>/dev/null
  echo "[close-gate-reminder] session=$SESSION_ID close-intent sentinel written${broad:+ (broad/warn)}" >&2
}

# WP-484, пир-сессия 2026-08-11-05 (консенсус с Codex): фиксирует текст ПОСЛЕ
# триггерного слова закрытия как есть, без попытки распознать "это рефлексия"
# vs "это ещё одно поручение" — та классификация ненадёжна регэкспом на
# свободном тексте (обсуждалось и отклонено в самой сессии). Пустой хвост —
# тоже валидный факт (голое "закрывай"), не ошибка.
#
# skip_reflection (2026-08-11, прямое поручение пилота в этой же сессии,
# сразу после консенсуса выше): "закрывай без рефлексии" — ОТДЕЛЬНЫЙ явный
# сигнал, не то же самое, что tail_present=true с raw_text="без рефлексии".
# Разница для пилота: raw_text показывается ЕМУ ЖЕ обратно как "записал: ...",
# а skip_reflection означает "не показывай мне ничего про рефлексию вообще,
# сразу к «ты свободен»" — команда пропуска, не содержание для записи.
# Проверяется НЕЗАВИСИМО от tail_present: команда может стоять где угодно
# в хвосте фразы, не обязательно быть всем хвостом целиком.
# WP-520 (тридцать вторая находка, 14.08.2026, пир-сессия с Codex, consensus
# ход 4): явный маркер начала рефлексии. Без него хвост триггерной фразы —
# ненадёжный источник (живой инцидент: "заливай и закрывай сессию. рефлексия
# -- <мысль пилота>" — весь хвост включает случайный текст ДО маркера).
# raw_text показывается пилоту дословно (см. session-reflection-release.sh) —
# должен содержать только то, что пилот сам пометил как рефлексию.
REFLECTION_MARKER_RE='[Рр]ефлекси[яю][[:space:]]*[:—–-]+'

# WP-484 (bug-2026-08-15-close-intent-sentinel-armed-by-quoted-text.md,
# пир-сессия 2026-09-02-36 с Kimi+Codex): длина текста ДО первого совпадения
# триггера в символах, не байтах. Живые репро 02.09: триггер погребён в
# многокилобайтном вставленном логе/цитате — реальная команда пилота в этом
# файле везде короткая и стоит в начале фразы. НЕ полная quote-vs-command
# классификация — узкий механический фильтр по одному сигналу (длина префикса);
# «не переоткрывать» из пир-сессии 2026-08-11-05 относится к классификации
# РЕФЛЕКСИИ (дана / явно нет / не сказано), не к цитатам. Цитаты и отрицания
# перед триггером разбирает узкий фильтр ниже (WP-561, 29.09.2026).
CLOSE_TRIGGER_RE='закрывай|закрываю|закрой'
CLOSE_TRIGGER_PREFIX_THRESHOLD=600

# WP-561 (29.09.2026, пир-сессия 2026-09-29-19-wp561-close-proposal-bias, решение
# пилота «переоткрывай»): узкий фильтр «упоминание слова, а не команда» — те же
# вырезание кавычек и отрицаний/вопросов, что в a12-unsolicited-close.py (единый
# источник логики). Не переоткрывает отклонённое 11.08 (классификация РЕФЛЕКСИИ:
# «дана / явно нет / не сказано»; она по-прежнему двухсостоянийная). Подавляет
# взведение ТОЛЬКО при коде выхода 0 и выводе ровно "no"; всё остальное (нет
# скрипта, сбой, пустой или посторонний вывод) = прежнее поведение (fail-open).
CLOSE_INTENT_FILTER="$(dirname "${BASH_SOURCE[0]}")/a12-unsolicited-close.py"
_close_filter_says_mention_only() {
  local out
  [ -f "$CLOSE_INTENT_FILTER" ] || return 1
  out=$(printf '%s' "$PROMPT_ORIGINAL_CASE" | python3 "$CLOSE_INTENT_FILTER" --prompt-intends-close 2>/dev/null) || return 1
  [ "$out" = "no" ]
}
FILTER_NO=false
_close_filter_says_mention_only && FILTER_NO=true

# WP-484 (26.12, И-123): «да, закрывай» to the agent's question about another object (a
# repository, a request) is an answer, not the close of the session. Needs the transcript;
# no transcript, no filter or a failure = the old way (the word arms the close).
ANSWERED_QUESTION=""
TRANSCRIPT_PATH=$(printf '%s' "$INPUT" | jq -r '.transcript_path // empty' 2>/dev/null)
if [ "$FILTER_NO" != true ] && [ -f "$TRANSCRIPT_PATH" ] && [ -f "$CLOSE_INTENT_FILTER" ] \
    && echo "$PROMPT" | grep -qE 'закр(ыва|ой|оем)'; then
  # The raw prompt: $PROMPT_ORIGINAL_CASE has lost the line breaks that end the answer.
  ANSWERED_QUESTION=$(printf '%s' "$INPUT" | jq -r '.prompt // empty' 2>/dev/null \
    | python3 "$CLOSE_INTENT_FILTER" --answers-question-about-object "$TRANSCRIPT_PATH" 2>/dev/null) \
    || ANSWERED_QUESTION=""
fi

# WP-616 F28 (29.12): «заливай и закрой фазу Ф6» is a push command, its close word is not
# about the session. Exactly "yes" from the filter means that; anything else = the old way.
_has_close_command() {
  [ "$FILTER_NO" != true ] || return 1
  [ -z "$ANSWERED_QUESTION" ] || return 1
  echo "$PROMPT" | grep -qE "($CLOSE_TRIGGER_RE)" || return 1
  [ -f "$CLOSE_INTENT_FILTER" ] || return 0
  [ "$(printf '%s' "$PROMPT_ORIGINAL_CASE" | python3 "$CLOSE_INTENT_FILTER" --close-names-another-object 2>/dev/null)" != yes ]
}

_prefix_char_len_before_trigger() {
  # WP-561: first try the shared filter — offset of the first VALID trigger
  # (a quoted or negated mention is not the trigger the threshold is about).
  # Anything but a plain integer (no script, crash, empty) = the old measure below.
  if [ -f "$CLOSE_INTENT_FILTER" ] && command -v python3 >/dev/null 2>&1; then
    local valid
    if valid=$(printf '%s' "$PROMPT_ORIGINAL_CASE" | python3 "$CLOSE_INTENT_FILTER" --valid-prefix "$1" 2>/dev/null) \
       && [[ "$valid" =~ ^[0-9]+$ ]]; then
      printf '%s\n' "$valid"
      return 0
    fi
  fi
  # python3 — уже жёсткая зависимость этого хука (_obligation_available).
  # Unicode- и multiline-safe: sys.stdin.buffer.read().decode("utf-8") не
  # зависит от LC_ALL/LANG (снимает риск локали в CI/минимальных окружениях),
  # re.search на всём тексте целиком (включая embedded \n) корректно даёт
  # позицию во всём префиксе — awk match() по умолчанию считает только в
  # границах строки с совпадением, теряя все предыдущие строки многострочного
  # вставленного лога (найдено Codex, ход 1 этой пир-сессии — ровно основной
  # репро-сценарий). Python недоступен → пустой вывод → вызывающий код падает
  # в старое поведение (armed как раньше), не ослабляет защиту.
  command -v python3 >/dev/null 2>&1 || return 0
  printf '%s' "$PROMPT" | python3 -c '
import re, sys
text = sys.stdin.buffer.read().decode("utf-8")
m = re.search(sys.argv[1], text)
print(len(text[:m.start()]) if m else "")
' "$1" 2>/dev/null
}

_record_close_intent() {
  if ! _obligation_available; then
    return 0
  fi
  # Извлечь текст после ПЕРВОГО вхождения триггерного слова, из оригинального
  # регистра (PROMPT_ORIGINAL_CASE, не lowercased $PROMPT — иначе raw_text,
  # который потом дословно показывается пилоту в release-фразе, будет искажён).
  # awk match()+substr(), не sed: POSIX sed не поддерживает non-greedy `.*?`,
  # а greedy `^.*слово` матчит до ПОСЛЕДНЕГО вхождения слова во фразе, не до
  # первого (найдено code review 2026-08-11: "рефлексия: ... закрывай ... а
  # сейчас просто закрывай" терял всю рефлексию, обрезая после второго
  # повтора). match() находит первое вхождение по конструкции.
  # WP-520 case 7 adjacent gap (11.08, peer session with Kimi): the broad branch
  # ("заливай"/"запуши") armed the obligation but never recorded the intent tail,
  # so "заливай, рефлексия — X" lost the reflection. Same recorder, per-branch
  # trigger alternation passed as $1 (defaults to the close-trigger set).
  local trigger_re="${1:-[Зз]акрыва[йю]|[Зз]акрой}"
  # WP-520 (тридцать вторая находка, 14.08.2026): $2=marker_already_matched —
  # вызов из pending-ветки (trigger_re сам = REFLECTION_MARKER_RE-слово) уже
  # прошёл проверку маркера СНАРУЖИ; повторный поиск маркера внутри tail ниже
  # нашёл бы 0 совпадений (маркер уже вырезан этим же извлечением) и ошибочно
  # решил бы "маркера нет".
  local marker_already_matched="${2:-false}"
  local tail before_trigger
  tail=$(printf '%s' "$PROMPT_ORIGINAL_CASE" | awk -v re="$trigger_re" '
    match($0, re) {
      print substr($0, RSTART + RLENGTH)
      exit
    }
  ' | sed -E 's/^[[:space:],.:;-]+//')
  # WP-520 (consensus ход 5 с Codex): текст ДО первого триггера — источник для
  # случая "рефлексия: X, закрывай" (маркер стоит раньше триггера в фразе).
  before_trigger=$(printf '%s' "$PROMPT_ORIGINAL_CASE" | awk -v re="$trigger_re" '
    match($0, re) {
      print substr($0, 1, RSTART - 1)
      exit
    }
  ')

  local skip_reflection="false"
  # WP-520 (14.08.2026, прямое поручение пилота): любые слова пилота про отказ
  # от рефлексии засчитываются — «нет рефлексии», «рефлексии нет», «рефлексия
  # не нужна/не надо», включая опечатки («рефлекссии»): матч по основе
  # «рефлекс» без хвоста. Один паттерн, два места вызова (см. ветку ниже).
  if echo "$PROMPT" | grep -qE "$SKIP_REFLECTION_RE"; then
    skip_reflection="true"
  fi

  # Broad triggers ("заливай"/"запуши") arrive many times during the commit
  # phase; a bare one must not clobber an earlier recorded reflection tail with
  # an empty record (review-01 High, reproduced live). Explicit-trigger calls
  # (no $1) keep the original semantics: an empty tail is a valid fact.
  if [ -n "${1:-}" ] && [ -z "$tail" ] && [ "$skip_reflection" = "false" ]; then
    return 0
  fi

  # WP-520 (тридцать вторая находка, consensus ход 4 с Codex): raw_text
  # показывается пилоту дословно — источником может быть только текст после
  # явного маркера рефлексии, не весь хвост. skip_reflection — отдельная явная
  # команда пропуска, её обработка не меняется (raw_text там не значим).
  local raw_text="$tail"
  local before_has_marker="false"
  echo "$before_trigger" | grep -qE "$REFLECTION_MARKER_RE" && before_has_marker="true"
  if [ "$marker_already_matched" = "true" ]; then
    raw_text="$tail"
  elif { [ -n "$tail" ] || [ "$before_has_marker" = "true" ]; } && [ "$skip_reflection" = "false" ]; then
    if echo "$tail" | grep -qE "$REFLECTION_MARKER_RE"; then
      raw_text=$(printf '%s' "$tail" | awk -v re="$REFLECTION_MARKER_RE" '
        match($0, re) {
          print substr($0, RSTART + RLENGTH)
          exit
        }
      ' | sed -E 's/^[[:space:]]+//')
    elif echo "$before_trigger" | grep -qE "$REFLECTION_MARKER_RE"; then
      # WP-520 (consensus ход 5 с Codex): маркер стоит ДО триггера в фразе
      # ("рефлексия: X, закрывай") — брать текст между КОНЦОМ маркера и
      # НАЧАЛОМ триггера, не "весь текст после маркера" (иначе захватило бы
      # саму команду закрытия внутрь raw_text).
      raw_text=$(printf '%s' "$before_trigger" | awk -v re="$REFLECTION_MARKER_RE" '
        match($0, re) {
          print substr($0, RSTART + RLENGTH)
          exit
        }
      ' | sed -E 's/^[[:space:]]+//; s/[[:space:],.:;-]+$//')
    else
      raw_text=""
      mkdir -p "$PENDING_DIR" 2>/dev/null
      printf '{"session_id":"%s","created_at":"%s","reason":"reflection_marker_missing"}' \
        "$SESSION_ID" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        > "$PENDING_FILE" 2>/dev/null
      echo "[close-gate-reminder] session=$SESSION_ID reflection_marker_missing — pending set, tail withheld from raw_text" >&2
    fi
  fi

  # WP-484 F361 (10.12): a skipped reflection has no text. The tail after the matched
  # stem of «без рефлексии» is a word fragment («ии»), not an answer.
  [ "$skip_reflection" = "true" ] && raw_text=""

  # WP-484 F337: a repeated close word keeps an earlier recorded skip unless this very
  # message talks about reflection (then the pilot may be asking for it back).
  local keep_skip="true"
  echo "$PROMPT" | grep -qE 'рефлекс|ретро' && keep_skip="false"
  python3 "$OBLIGATION_CLI" record-intent --session-id "$SESSION_ID" --raw-text "$raw_text" --skip-reflection "$skip_reflection" --keep-skip "$keep_skip" >/dev/null 2>&1 || \
    echo "[close-gate-reminder] session=$SESSION_ID record-intent failed (non-fatal — render falls back to interactive path)" >&2
}

_consume_pending_reflection() {
  if [ "$PENDING_EXISTED_BEFORE_THIS_RUN" = "true" ]; then
    if echo "$PROMPT_ORIGINAL_CASE" | grep -qE "$REFLECTION_MARKER_RE"; then
      _record_close_intent "$REFLECTION_MARKER_RE" "true"
      echo "[close-gate-reminder] session=$SESSION_ID pending_reflection consumed with marker" >&2
    else
      echo "[close-gate-reminder] session=$SESSION_ID pending_reflection dropped — no marker in follow-up prompt" >&2
    fi
    rm -f "$PENDING_FILE" 2>/dev/null
  fi
}

# Option В (see the top of this file): the warning for a shorthand named in no command
# form. Silent when this conversation already has a recorded skip («давай тут ПСЗ», then
# «ну так что с ПСЗ, доделывай»). The record is read where close_obligation.py, called
# from this hook with the same environment, keeps it (IWE_RUNTIME_DIR, else IWE_ROOT,
# else ~/IWE), and is not consumed.
MISS_WARNING="«ПСЗ»/«СЗ» в сообщении не распознано как команда — пропуск рефлексии НЕ записан. Если пилот имел в виду команду, сразу попроси его ответить «без рефлексии»; если это упоминание или вопрос — ничего не делай."
_skip_already_recorded() {
  python3 - "$SESSION_ID" <<'PY' 2>/dev/null
import hashlib
import json
import os
import sys
from pathlib import Path

root = Path(os.environ.get("IWE_ROOT", str(Path.home() / "IWE")))
runtime = Path(os.environ.get("IWE_RUNTIME_DIR", str(root / ".iwe-runtime")))
name = hashlib.sha256(sys.argv[1].encode("utf-8")).hexdigest()[:32] + ".json"
try:
    record = json.loads((runtime / "close-intent-records" / name).read_text(encoding="utf-8"))
except (OSError, ValueError):
    sys.exit(1)
sys.exit(0 if isinstance(record, dict) and record.get("skip_reflection") is True else 1)
PY
}
# Prints the warning this run must deliver, or nothing.
_miss_note() {
  [ "$SHORTHAND_MISS" = true ] || return 0
  _skip_already_recorded && return 0
  printf '%s' "$MISS_WARNING"
}

# WP-484 Ф156: record peer close intent after cancellation/day routing,
# while keeping its own close protocol: no runner obligation or sentinel.
CLOSE_PATH_MATCH=$(grep -Flx -- "harness_session_id: $SESSION_ID" \
  "$IWE_ROOT"/.iwe-runtime/sessions/*.open 2>/dev/null | head -1)
# РП-7 Ф212 (пир-сессия 2026-10-10-11, Claude+Codex+Kimi): штатное закрытие
# пир-сессии переименовывает её семафор в "*.open.closed" (session-guard.sh
# close) -- файл выпадает из глоба "*.open" выше, и слово "закрой"/"закрывай"
# про уже закрытую пир-сессию (а не про весь разговор) трактуется как команда
# на весь разговор и взводит close_obligation. Живой инцидент: 10.10, 4 взвода
# за один разговор, минимум 2 из 4 -- сразу после закрытия названной
# пир-сессии (подтверждено пилотом). Фикс -- только расширение поиска на
# недавно закрытые семафоры (grace-окно 5 минут), не новый контракт
# target_session_id (это отдельное архитектурное решение, не делалось здесь).
if [ -z "$CLOSE_PATH_MATCH" ]; then
  CLOSE_PATH_MATCH=$(find "$IWE_ROOT/.iwe-runtime/sessions" -maxdepth 1 -name "*.open.closed" -mmin -5 \
    -exec grep -Flx -- "harness_session_id: $SESSION_ID" {} + 2>/dev/null \
    | xargs -I{} stat -f '%m %N' {} 2>/dev/null | sort -rn | head -1 | cut -d' ' -f2-)
fi
# «ПСЗ» (see the top of this file): record the skip of the reflection question,
# arm nothing, and tell the agent the order: check first, close only if clean.
if [ "$PSZ_SHORTHAND" = true ]; then
  _record_close_intent '[Рр]ефлекси[ия]'
  rm -f "$SENTINEL_DIR/$SESSION_ID.flag" 2>/dev/null
  PSZ_ORDER_PREFIX=""
  [ "$PSZ_FORM" = trailing ] && PSZ_ORDER_PREFIX="0) «ПСЗ» стоит в конце поручения пилота: сначала выполни само поручение из этого сообщения; "
  _emit_context "«ПСЗ» (CLAUDE.md §9): ${PSZ_ORDER_PREFIX}1) сначала проверь результат сессии субагентом; 2) нашёл проблему — исправь в рамках поручения и проверь заново; нужна новая развилка или решение пилота — остановись и доложи, не заливай и не закрывай (пак, правило 6.5); 3) проверка прошла — закрывай через Skill run-protocol close. Пропуск вопроса о рефлексии уже записан по слову пилота, вопрос задан не будет. Закрытие пока не взведено: Stop-гейт не требует его до твоего запуска."
  exit 0
fi

# A push word in the same message keeps its own branch below.
if [ -n "$ANSWERED_QUESTION" ] && ! echo "$PROMPT" | grep -qE '(заливай|запуши|запушь)'; then
  _consume_pending_reflection
  _emit_context "Слово «закрывай» принято как ответ на твой вопрос: «${ANSWERED_QUESTION}». Закрытие сессии НЕ объявлено, сохранять и отправлять работу можно. Выполни ответ и остальные поручения сообщения. Если по смыслу пилот всё же закрывает сессию, переспроси одной фразой."
  exit 0
fi

# WP-561 F61 stage 2 (pilot decision 15.11, one close path): with the close route
# switch on, a declared peer session takes the ordinary close below (obligation,
# reminder of /run-protocol close) -- its own direct close no longer applies.
. "${BASH_SOURCE[0]%/*}/lib/close-route-switch.sh" 2>/dev/null || {
  echo "[close-gate-reminder] lib/close-route-switch.sh не найден — выключатель пути закрытия считается выключенным" >&2
  close_route_enforced() { return 1; }
}
if [ -n "$CLOSE_PATH_MATCH" ] && grep -q '^close_path: peer-session$' "$CLOSE_PATH_MATCH" 2>/dev/null \
    && ! close_route_enforced "$CLOSE_ROUTE_SWITCH_ROOT"; then
  if _has_close_command; then
    PREFIX_LEN=$(_prefix_char_len_before_trigger "$CLOSE_TRIGGER_RE")
    if [ -n "$PREFIX_LEN" ] && [ "$PREFIX_LEN" -gt "$CLOSE_TRIGGER_PREFIX_THRESHOLD" ] 2>/dev/null; then
      echo "[close-gate-reminder] session=$SESSION_ID peer close-trigger ignored: prefix_len=$PREFIX_LEN > $CLOSE_TRIGGER_PREFIX_THRESHOLD" >&2
      # A rejected quote ends the previous follow-up window without reading its marker.
      if [ "$PENDING_EXISTED_BEFORE_THIS_RUN" = "true" ]; then
        rm -f "$PENDING_FILE" 2>/dev/null
      fi
    else
      _record_close_intent
    fi
  elif [ "$FILTER_NO" != true ] && echo "$PROMPT" | grep -qE '(заливай|запуши|запушь)'; then
    _record_close_intent '[Зз]алива[йю]|[Зз]апуш[иь]'
  else
    if echo "$PROMPT" | grep -qE "$SKIP_REFLECTION_RE"; then
      _record_close_intent '[Рр]ефлекс'
    fi
    _consume_pending_reflection
  fi
  _emit_undelivered "Сессия объявлена как пир-сессия (close_path=peer-session) — закрытие идёт по её собственному протоколу (DP.SC.154 Шаг 3.8/4.5), не через /run-protocol close. Этот гейт не вмешивается." "$(_miss_note)"
  exit 0
fi

# A trailing «СЗ» (see the top of this file): record the skip of the reflection
# question and arm the close in warn mode without the sentinel, so the
# instruction before «СЗ» can still commit and ask the pilot; Stop reminds.
if [ "$SZ_TRAILING" = true ]; then
  _record_close_intent '[Рр]ефлекси[ия]'
  # An earlier exact close command already armed block mode: keep it and its
  # sentinel, a later trailing «СЗ» must not soften it (cold review 21.11).
  if ! _obligation_available || [ "$(_run_obligation mode --session-id "$SESSION_ID")" != block ]; then
    _arm_obligation warn
    rm -f "$SENTINEL_DIR/$SESSION_ID.flag" 2>/dev/null
  fi
  _emit_context "«СЗ» в конце поручения (CLAUDE.md §9): сначала выполни поручение из этого сообщения, затем залей изменения сессии и закрывай через Skill run-protocol close. Пропуск вопроса о рефлексии уже записан по слову пилота, вопрос задан не будет. Закрытие взведено в режиме напоминания: коммиты по поручению не блокируются, при остановке без закрытия Stop-гейт напомнит; если для поручения нужен ответ пилота — спроси его."
  exit 0
fi

if _has_close_command; then
  PREFIX_LEN=$(_prefix_char_len_before_trigger "$CLOSE_TRIGGER_RE")
  if [ -n "$PREFIX_LEN" ] && [ "$PREFIX_LEN" -gt "$CLOSE_TRIGGER_PREFIX_THRESHOLD" ] 2>/dev/null; then
    echo "[close-gate-reminder] session=$SESSION_ID close-trigger matched but prefix_len=$PREFIX_LEN > $CLOSE_TRIGGER_PREFIX_THRESHOLD chars — treated as quoted/pasted text, not armed" >&2
    # Do not let push/skip/pending fallthrough record text from this rejected quote.
    if [ "$PENDING_EXISTED_BEFORE_THIS_RUN" = "true" ]; then
      rm -f "$PENDING_FILE" 2>/dev/null
    fi
    rm -f "$SENTINEL_DIR/$SESSION_ID.flag" 2>/dev/null
    echo '{}'
    exit 0
  else
    _arm_and_sentinel block ""
    _record_close_intent
    _emit_undelivered "⛔ БЛОКИРУЮЩЕЕ: Session Close выполняется ТОЛЬКО через skill /run-protocol с аргументом 'close'. ПЕРВОЕ И ЕДИНСТВЕННОЕ действие = вызвать Skill tool: skill='run-protocol', args='close'. НЕ выполнять шаги самостоятельно. /run-protocol гарантирует пошаговый TodoList + верификацию. Обязательство закрытия (Ф74б) зафиксировано: тихое завершение без карточки RUN-quick-close будет заблокировано на Stop. Если в этой же фразе уже была названа рефлексия — она уже записана как close-intent record, повторно не спрашивай (session-reflection-render прочитает её сам)." "$(_miss_note)"
    exit 0
  fi
fi

if [ "$FILTER_NO" != true ] && echo "$PROMPT" | grep -qE '(заливай|запуши|запушь)'; then
  _arm_and_sentinel warn "1"
  _record_close_intent '[Зз]алива[йю]|[Зз]апуш[иь]'
  _emit_undelivered "⚠️ ПРЕДУПРЕЖДЕНИЕ (Ф74б): похоже, ты упомянул push/заливку. Если это попытка закрыть сессию — Session Close выполняется ТОЛЬКО через skill /run-protocol с аргументом 'close'. ПЕРВОЕ действие = вызвать Skill tool: skill='run-protocol', args='close'. НЕ выполнять шаги самостоятельно. Обязательство закрытия зафиксировано в режиме warn: при отсутствии карточки RUN-quick-close Stop-гейт выдаст предупреждение. Если это не close — скажи явно, и sentinel будет снят." "$(_miss_note)"
  exit 0
fi

# WP-520 (14.08.2026): отказ от рефлексии БЕЗ триггеров закрытия в той же
# фразе («нет рефлексии» отдельным сообщением, когда прогон уже спросил) тоже
# записывается — иначе render перезапущенного прогона не видит волеизъявление
# и переспрашивает. Обязательство здесь не взводится (это не команда закрыть):
# пишется только intent-запись; broad-guard в _record_close_intent пропускает
# пустой tail, потому что skip_reflection=true.
if echo "$PROMPT" | grep -qE "$SKIP_REFLECTION_RE"; then
  _record_close_intent '[Рр]ефлекс'
fi

# WP-520 (тридцать вторая находка, 14.08.2026, consensus ход 4 с Codex):
# pending_reflection — рефлексия пришла отдельным следующим сообщением, без
# триггера закрытия в НЁМ САМОМ (иначе она уже была бы обработана веткой
# _record_close_intent выше). Смотрит на pending, СУЩЕСТВОВАВШИЙ ДО этого
# запуска — pending, поставленный веткой закрытия/заливки этого же запуска,
# не обрабатывается здесь же (self-consuming edge case, Codex ход 4).
# Детерминированный контракт: маркер есть → перезаписать intent, снять
# pending; маркера нет → снять pending без записи. Никакой эвристики темы.
_consume_pending_reflection

# Пилот перешёл к другой теме → «намерение закрыть» больше не действует для
# неё; ждать TTL блокировало не связанные с закрытием commit'ы (найдено
# 04.08.2026, bug-2026-08-04-peer-session-commit-blocked-by-close-runner-gate.md,
# решение пилота п.2). NB: снимается только sentinel (gate коммитов, Ф74а);
# obligation Ф74б НЕ снимается — её снимают verified completed / cancel / override.
rm -f "$SENTINEL_DIR/$SESSION_ID.flag" 2>/dev/null
# Option В: warn only, record nothing (a skip recorded just above or earlier silences it).
MISS_NOTE=$(_miss_note)
if [ -n "$MISS_NOTE" ]; then
  _emit_context "$MISS_NOTE"
  exit 0
fi
echo '{}'
exit 0
