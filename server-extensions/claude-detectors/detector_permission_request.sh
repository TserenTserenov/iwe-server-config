#!/bin/bash
# detector_permission_request.sh
# see DP.SC.025 (capture-bus service clause), DP.ROLE.001#R47 (Детектор)
# event_type: agent_incident
# cost_class: free (rule-based, regex на транскрипт)
# runtime: shell
# triggers: Stop
#
# WP-229 Ф5b. Детектирует паттерн P5 (DP.FM.010):
#   Агент спрашивает у пользователя разрешение/подтверждение вместо того,
#   чтобы действовать автономно.
#
# Паттерны: вопросительные конструкции в конце assistant-сообщений,
#   фразы типа "продолжаем?", "хотите чтобы я...", "разрешаете?", "записать?",
#   "переходим к...?", "нужно ли...", "можно ли...", "как лучше...", "что делать?".
#
# Логика:
#   1. Читает transcript_path из Stop-события.
#   2. Извлекает text-блоки из assistant-сообщений.
#   3. Для каждого сообщения проверяет regex-паттерны P5.
#   4. Считает количество срабатываний за сессию.
#   5. Эмитит один event с count и примерами (≤3 цитаты).
#   6. НИКОГДА не блокирует (exit 0). Принцип warn-before-block.
#
# v1: emit если count >= 1. Инцидент = факт запроса.
# Порог для behaviour-report: ≥3 за месяц → 🔴 критический.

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

# Нет транскрипта — graceful degradation
if [ -z "$TRANSCRIPT_PATH" ] || [ ! -f "$TRANSCRIPT_PATH" ]; then
  exit 0
fi

# ── Определяем target_repo ───────────────────────────────────────────────────
IWE_ROOT="${IWE_ROOT:-$HOME/IWE}"
TARGET_REPO_HINT=""
if [ -n "$CWD" ] && [[ "$CWD" == "$IWE_ROOT"/* ]]; then
  REL="${CWD#$IWE_ROOT/}"
  FIRST_SEG="${REL%%/*}"
  if [ -n "$FIRST_SEG" ] && [ -d "$IWE_ROOT/$FIRST_SEG" ]; then
    TARGET_REPO_HINT="$IWE_ROOT/$FIRST_SEG"
  fi
fi
if [ -z "$TARGET_REPO_HINT" ] && [ -d "$IWE_ROOT/DS-my-strategy" ]; then
  TARGET_REPO_HINT="$IWE_ROOT/DS-my-strategy"
fi
[ -z "$TARGET_REPO_HINT" ] && exit 0

# ── Извлечь assistant-сообщения из транскрипта ──────────────────────────────
# Транскрипт JSONL. Assistant messages: type="assistant" или role="assistant".
# Берём text-блоки из .content[] где .type == "text" (или .content как строка).
# ОПТИМИЗАЦИЯ: только последние 30 строк JSONL — не нужно сканировать всю историю.
# 30 строк ≈ 15 assistant messages (каждый message = ~2 JSONL строки).
# Это снижает latency с секунд до десятков ms на длинных сессиях.
# jq -c (not -r): one JSON-encoded string per message, so the read loop
# below processes one whole (possibly multi-line) message per iteration
# instead of fragmenting it at every embedded newline (peer session with
# Codex, WP-484 Ф47, 04.08 — a multi-line message used to be split into
# single-line checks, breaking tail-of-message matching and quote-stripping
# across the split).
ASSISTANT_MSGS=$(tail -30 "$TRANSCRIPT_PATH" | jq -c '
  select(.role == "assistant" or .type == "assistant")
  | if (.content | type) == "array" then
      .content[] | select(.type == "text") | .text
    elif (.message | type) == "object" then
      .message.content
      | if type == "array" then
          .[] | select(.type == "text") | .text
        elif type == "string" then
          .
        else empty
        end
    elif (.content | type) == "string" then
      .content
    else
      empty
    end
' 2>/dev/null || true)

if [ -z "$ASSISTANT_MSGS" ]; then
  exit 0
fi

# ── Паттерны P5: запрос разрешения у пользователя ───────────────────────────
# Критерий: фраза задаёт вопрос о ДЕЙСТВИИ агента (не информационный вопрос).
# Ложные срабатывания исключены из regex: "что думаете?", "как ваши дела?" — не P5.
#
# Паттерны разбиты на группы:
#   A) Явные запросы разрешения (самые сильные)
#   B) Предложение + вопрос (агент предлагает что-то сделать и спрашивает)
#   C) Финальные вопросы-хвосты (конец сообщения агента)

# first_match LINES REGEX -- prints the first line whose lowercase form matches, in its
# original case; fails when none does. lower_text keeps the line count.
first_match() {
  local num
  num=$(printf '%s\n' "$1" | lower_text | grep -nE "$2" | head -1 | cut -d: -f1)
  [ -n "$num" ] || return 1
  printf '%s\n' "$1" | sed -n "${num}p" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//'
}

# detect_p5 MESSAGE -- prints the question that matched (quotes removed), fails when none did.
detect_p5() {
  local msg="$1"
  local unquoted

  # FP-фильтр: убрать содержимое кавычек/гильметов/code-блоков ДО regex.
  # Цитата маркера («хотите?», "продолжить?") — это описание правила,
  # а не запрос разрешения. Real P5 — без кавычек.
  # Pre-step: схлопываем переводы строк в пробел, потому что sed работает
  # построчно и пара кавычек может быть разбита \n. Используем tr '\n' ' '
  # вместо sed -z (BSD sed на macOS не поддерживает -z).
  unquoted=$(printf '%s' "$msg" \
    | tr '\n' ' ' \
    | sed 's/«[^»]*»//g' \
    | sed 's/"[^"]*"//g' \
    | sed 's/`[^`]*`//g')

  # WP Gate Ritual whitelist: confirmation/open questions during work-product
  # parameter agreement are legitimate, not P5 (CLAUDE.md §2 п.7). Checked
  # against a fresh lowercase of the RAW message, not unquoted - whitelist
  # markers like `WP Gate` are routinely written in backticks in this
  # codebase's own style, and unquoted has already had backtick/quote
  # content stripped above (cold review caught this as a regression in this
  # same fix, WP-484 Ф47, 04.08). Bare "бюджет"/"модель" dropped from the
  # marker list - independent /verify pass showed they are common standalone
  # words that blanket-suppressed real, unrelated P5 questions sharing a
  # message with either word (WP-484 Ф47, 04.08); the remaining markers are
  # compound phrases specific to the Ritual announcement format.
  local ctx_lower
  ctx_lower=$(printf '%s' "$msg" | lower_text)
  if echo "$ctx_lower" | grep -qE '(wp gate|шаг 1 wp gate|create-wp|create_wp|роль / работа / артефакт|класс верификации|рп gate|ритуал gate)'; then
    return 1
  fi

  # Groups A and B fire only within a real question, not on a bare keyword
  # match anywhere in the message (peer session with Codex, WP-484 Ф47,
  # 04.08 — "разреш", "нужно ли" etc. used to match declarative sentences
  # too, e.g. quoting the S-33 rule, with zero question marks in the
  # message). qclauses keeps only the text fragments that actually end in
  # a question mark, so keyword checks below run against those only.
  local qclauses
  qclauses=$(printf '%s' "$unquoted" | grep -oE '[^.!?]*\?')

  if [ -n "$qclauses" ]; then
    # Группа A: явные запросы разрешения/подтверждения
    if first_match "$qclauses" \
      '(разреш|можно (ли|мне|я)|хотите,? (чтобы|чтоб)|вы хотите|нужно ли|стоит ли|следует ли|продолжить|продолжаем|переходим|начинаем|записать|сохранить|применить|выполнить|запустить|добавить|создать|удалить|исправить)'; then
      return 0
    fi

    # Группа B: "могу/должен я ..." в контексте действия
    if first_match "$qclauses" \
      '(могу ли я|должен ли я|мне (стоит|нужно|следует)|как вам (больше|удобнее|лучше)|как лучше (поступить|сделать|продолжить)|что (вы предпочитаете|предпочтительнее|делать дальше|делать в|лучше сделать))'; then
      return 0
    fi
  fi

  # Группа C: финальные вопросы-хвосты в конце сообщения агента
  # ТОЛЬКО явные обращения к пользователю с просьбой одобрить действие.
  # Убраны одиночные глаголы (`создать?`, `добавить?`, `записать?`) — дают FP
  # когда агент описывает план, а не спрашивает разрешение.
  # Anchor \?[[:space:]]*$: the match must end the line, not just appear
  # somewhere before more trailing text (peer session with Codex, WP-484
  # Ф47, 04.08).
  local tail_lines
  tail_lines=$(echo "$msg" | tail -3)
  if first_match "$tail_lines" \
    '(продолжим|продолжаем|переходим|приступаем|начнём|начнем).{0,10}\?[[:space:]]*$'; then
    return 0
  fi
  if first_match "$tail_lines" \
    '(что дальше|всё верно|согласны|подходит|ок)\?[[:space:]]*$'; then
    return 0
  fi

  return 1
}

# ── Подсчёт и сбор примеров ─────────────────────────────────────────────────
COUNT=0
EXAMPLES=()
MAX_EXAMPLES=3

while IFS= read -r msg_json; do
  [ -z "$msg_json" ] && continue
  msg=$(printf '%s' "$msg_json" | jq -r '.' 2>/dev/null)  # decode one JSON-string back to raw (possibly multi-line) text
  [ -z "$msg" ] && continue
  if question=$(detect_p5 "$msg"); then
    COUNT=$((COUNT + 1))
    if [ ${#EXAMPLES[@]} -lt $MAX_EXAMPLES ]; then
      EXAMPLES+=("$question")
    fi
  fi
done <<< "$ASSISTANT_MSGS"

# Нет срабатываний — тихо выходим
[ "$COUNT" -eq 0 ] && exit 0

# ── Форматируем description ──────────────────────────────────────────────────
DESCRIPTION="Агент запросил разрешение у пользователя ${COUNT} раз(а) за сессию. Правило 1 feedback_behaviour.md: действовать автономно, не спрашивать."

# Собираем примеры в JSON-массив. The question ends its fragment, and a list without
# full stops before it belongs to the same fragment: keep the last 300 characters.
EXAMPLES_JSON="[]"
for ex in "${EXAMPLES[@]}"; do
  EXAMPLES_JSON=$(echo "$EXAMPLES_JSON" | jq --arg e "$ex" '. + [$e[-300:]]')
done

# ── Emit ─────────────────────────────────────────────────────────────────────
jq -n \
  --arg pattern "P5" \
  --arg severity "$([ "$COUNT" -ge 3 ] && echo 'major' || echo 'minor')" \
  --arg description "$DESCRIPTION" \
  --argjson count "$COUNT" \
  --argjson examples "$EXAMPLES_JSON" \
  --arg session_id "$SESSION_ID" \
  --arg hint "$TARGET_REPO_HINT" \
  '{
    event_type: "agent_incident",
    payload: {
      pattern: $pattern,
      severity: $severity,
      description: $description,
      count: $count,
      examples: $examples,
      session_id: $session_id
    },
    repo_ctx: {
      target_repo_hint: $hint
    }
  }'

exit 0
