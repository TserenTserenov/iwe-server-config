#!/bin/bash
# detector_decision.sh
# see DP.SC.025 (capture-bus service clause), DP.ROLE.001#R47 (Детектор)
# event_type: decision_user
# cost_class: free (rule-based, regex на транскрипт)
# runtime: shell
# triggers: Stop
#
# WP-109 Ф7b. Детектирует решения пользователя в сессии.
# Читает transcript_path из Stop-события, ищет human-сообщения с паттернами
# решений (approve/reject/redirect/architectural/strategic).
# Эмитит по одному decision_user event на каждое найденное решение.
#
# ВАЖНО — инварианты (WP-206 Ф7 §2a):
#   1. ТОЛЬКО решения пользователя, не агента.
#   2. Фильтр консервативный: лучше пропустить, чем ложно сработать.
#   3. Timestamp = время из транскрипта (поле .timestamp), не NOW().
#   4. Каждая эмиссия содержит user_utterance — цитату (≤150 символов).
#   5. Типовые НЕ-решения (не писать): согласие запустить команду,
#      ответ «делай», одобрение автономного действия агента,
#      технические выборы агента (имя файла, структура теста и т.п.).
#
# v1: emit только approved-решений (тип decision_approve).
# Расширение v2: распознавание reject/redirect/architectural/strategic.
# Принцип warn-before-block: детектор НИКОГДА не блокирует (exit 0).
#
# WP-592 F12 (13.12.2026, решение пилота): детектор читает только последнее настоящее
# сообщение пользователя (ход, на котором сработал Stop), а событие — лишь кандидат:
# capture_writer.sh кладёт его в .claude/logs/decision-candidates-YYYY-MM.jsonl вне
# репозиториев; в decision-log решение попадает только после отбора при закрытии
# (protocol-close, правило decision-capture в protocol-work). Прежде детектор читал
# верхний уровень строки стенограммы, где у Claude Code текста нет, и не сработал ни разу.

set -uo pipefail
# GNU tr leaves Cyrillic capitals as is, so on tsekh-1 "Продолжаем?" was missed while the
# Mac (BSD tr) caught it (WP-592 F12, 13.12.2026); same fix as detector_access_claim.sh.
# shellcheck source=../hooks/lib/text-lower.sh
. "${BASH_SOURCE[0]%/*}/../hooks/lib/text-lower.sh" 2>/dev/null || lower_text() { tr '[:upper:]' '[:lower:]'; }
export PATH="/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

INPUT=$(cat)
if [ -z "$INPUT" ]; then
  exit 0
fi

HOOK_EVENT=$(echo "$INPUT" | jq -r '.hook_event_name // empty')
TRANSCRIPT_PATH=$(echo "$INPUT" | jq -r '.transcript_path // empty')
SESSION_ID=$(echo "$INPUT" | jq -r '.session_id // empty')
CWD=$(echo "$INPUT" | jq -r '.cwd // empty')

# Только Stop
[ "$HOOK_EVENT" != "Stop" ] && exit 0

# Нет транскрипта — пропустить (graceful degradation)
if [ -z "$TRANSCRIPT_PATH" ] || [ ! -f "$TRANSCRIPT_PATH" ]; then
  exit 0
fi

# Определяем target_repo: cwd → IWE repo
# Load unified environment: WORKSPACE_DIR, IWE_ROOT, IWE_SCRIPTS, etc.
DETECTOR_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLAUDE_DIR="$(cd "${DETECTOR_DIR}/.." && pwd)"
# shellcheck source=../lib/iwe-env-bootstrap.sh
source "$CLAUDE_DIR/lib/iwe-env-bootstrap.sh" || exit 1
TARGET_REPO_HINT=""
if [ -n "$CWD" ] && [[ "$CWD" == "$IWE_ROOT"/* ]]; then
  REL="${CWD#$IWE_ROOT/}"
  FIRST_SEG="${REL%%/*}"
  if [ -n "$FIRST_SEG" ] && [ -d "$IWE_ROOT/$FIRST_SEG" ]; then
    TARGET_REPO_HINT="$IWE_ROOT/$FIRST_SEG"
  fi
fi

# Fallback: governance-репо из env IWE_GOVERNANCE_REPO
if [ -z "$TARGET_REPO_HINT" ]; then
  if [ -n "${IWE_GOVERNANCE_REPO:-}" ] && [ -d "$IWE_ROOT/$IWE_GOVERNANCE_REPO" ]; then
    TARGET_REPO_HINT="$IWE_ROOT/$IWE_GOVERNANCE_REPO"
  else
    exit 0
  fi
fi

# ── Последнее настоящее сообщение пользователя ──────────────────────────────
# Claude Code пишет его строкой {"type":"user","message":{"content":...}}, а сообщение,
# набранное, пока агент работает, — строкой {"type":"attachment","attachment":
# {"type":"queued_command","commandMode":"prompt","prompt":...}} (часто без строки user;
# если строка user тоже есть, source_uuid совпадает с её uuid, и писатель берёт одну).
# Не сообщения человека: служебные вставки (isMeta: письма агентов, тексты навыков),
# сводка после сжатия беседы, ветки помощников, результаты инструментов и блоки,
# начинающиеся с «<» (уведомления задач, system-reminder, выделение в редакторе).
# Вставленный материал (<pasted_content id=…>…</pasted_content id=…>; Claude Code ставит
# номер и в закрывающую метку; незакрытая вставка режется до конца блока) вырезается, а текст
# пилота вокруг него остаётся: слова внутри вставки — не его решение.
LAST_USER=$(jq -c '
  def blocks: if type == "string" then .
              elif type == "array" then (.[] | select(.type == "text") | .text)
              else empty end;
  # A paste-only message is still the last human message (with no own text), so the
  # message is kept when it has any human block and only its own text is matched.
  def human_blocks: [blocks | select(test("\\S") and ((test("^\\s*<") | not) or test("^\\s*<pasted_content")))];
  def own_text: [human_blocks[]
                 | gsub("<pasted_content[^>]*>[\\s\\S]*?(</pasted_content[^>]*>|$)"; "")] | join("\n");
  if .type == "user"
     and (.isMeta // false) == false
     and (.isCompactSummary // false) == false
     and (.isVisibleInTranscriptOnly // false) == false
     and (.isSidechain // false) == false then
    {uuid: (.uuid // ""), ts: (.timestamp // ""), human: (.message.content | human_blocks | length),
     text: (.message.content | own_text)}
  elif .type == "attachment"
       and (.isSidechain // false) == false
       and .attachment.type == "queued_command"
       and .attachment.commandMode == "prompt" then
    {uuid: (.attachment.source_uuid // .uuid // ""), ts: (.timestamp // ""),
     human: (.attachment.prompt | human_blocks | length), text: (.attachment.prompt | own_text)}
  else empty end
  | select(.human > 0)
' "$TRANSCRIPT_PATH" 2>/dev/null | tail -1)

[ -z "$LAST_USER" ] && exit 0

# ── Паттерны решений пользователя ───────────────────────────────────────────
# Консервативный фильтр v1: только явные развилки + выборы.
# Каждый паттерн: (regex, event_type, cognitive_weight)
#
# НЕ попадают: "делай", "ok", "да" без контекста (слишком шумно для v1).
# Попадают: "выбираю X", "принято", "решение: X", "берём вариант X",
#            "да, [конкретное решение]", "нет, [конкретный reject]".

detect_decisions() {
  local msg="$1"
  local msg_lower
  msg_lower=$(echo "$msg" | lower_text)

  # decision_approve — пользователь явно принял архитектурное/стратегическое решение
  if echo "$msg_lower" | grep -qE \
    '(выбираю|принято|берём|берем|решение:|решили|выбрали|остановились на|берём вариант|варианте [a-zа-я]|stop-list|в план|добавь в план|закрываем|делать не будем|откладываем|заморозим)'; then
    echo "decision_approve|1"
    return
  fi

  # decision_reject — явный отказ от предложения
  if echo "$msg_lower" | grep -qE \
    '(нет, не (надо|нужно|делай)|отклоняем|отклони|отвергаем|не берём|не берем|откажемся|убираем это|дроп|drop)'; then
    echo "decision_reject|3"
    return
  fi

  # decision_redirect — смена направления
  if echo "$msg_lower" | grep -qE \
    '(переформулируем|меняем подход|другой путь|иначе|переделай|перепиши концепцию|пересмотрим)'; then
    echo "decision_redirect|3"
    return
  fi
}

# ── Кандидат по последнему сообщению ────────────────────────────────────────
msg=$(printf '%s' "$LAST_USER" | jq -r '.text')
[ ${#msg} -lt 10 ] && exit 0  # слишком короткое — не решение

result=$(detect_decisions "$msg")
[ -z "$result" ] && exit 0

event_type="${result%%|*}"
cognitive_weight="${result##*|}"

# Цитата: первые 150 символов сообщения (schema-фильтр WP-206 Ф7 §4a)
utterance="${msg:0:150}"
MESSAGE_UUID=$(printf '%s' "$LAST_USER" | jq -r '.uuid')
# Время сообщения из стенограммы (инвариант 3); нет его — время срабатывания.
TS=$(printf '%s' "$LAST_USER" | jq -r '.ts')
[ -n "$TS" ] || TS=$(date -u +"%Y-%m-%dT%H:%M:%SZ")

# Ory UUID владельца IWE (из env, v1: single-user IWE)
OWNER_UUID="${IWE_OWNER_ORY_UUID:-}"

# event_type на уровне события = "decision_user" (routing key для writer).
# Специфичный тип (decision_approve|reject|...) передаётся внутри payload.
jq -n \
  --arg decision_subtype "$event_type" \
  --arg session_id "$SESSION_ID" \
  --arg message_uuid "$MESSAGE_UUID" \
  --arg user_utterance "$utterance" \
  --arg ts "$TS" \
  --argjson cognitive_weight "$cognitive_weight" \
  --arg hint "$TARGET_REPO_HINT" \
  --arg ory_uuid "$OWNER_UUID" \
  '{
    event_type: "decision_user",
    payload: {
      event_type: $decision_subtype,
      session_id: $session_id,
      message_uuid: $message_uuid,
      ory_uuid: $ory_uuid,
      user_utterance: $user_utterance,
      cognitive_weight: $cognitive_weight,
      source: "iwe",
      ts: $ts
    },
    repo_ctx: {
      target_repo_hint: $hint
    }
  }'

exit 0
