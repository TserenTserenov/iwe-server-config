#!/bin/bash
# detector_access_claim.sh
# see DP.SC.025 (capture-bus service clause), DP.ROLE.001#R47 (Детектор)
# event_type: agent_incident
# cost_class: free (rule-based, regex на транскрипт)
# runtime: shell
# triggers: Stop
#
# WP-555 (peer-session с Codex, 2026-08-25). Детектирует непроверенное
# категоричное заявление «нет доступа» / «сделай вручную» — третий известный
# рецидив паттерна (feedback_check_tools_before_asking.md, 10.06 и 04.07.2026).
#
# Архитектура зеркалит detector_permission_request.sh (P5): читает
# transcript_path, извлекает text-блоки assistant-сообщений ТЕКУЩЕГО ХОДА,
# ищет фразы отказа, эмитит один event с count и примерами. НИКОГДА не
# блокирует сам (exit 0) — решение block/warn принимает враппер-хук.
#
# v2 (25.08.2026, WP-555, четвёртый рецидив в тот же день — см.
# feedback_check_tools_before_asking.md «Расширение: четвёртый рецидив»):
# v1 пропустил реальный инцидент (Cloudflare/wrangler) по трём причинам,
# каждая исправлена ниже:
#   1. Regex не покрывал обратный порядок слов и синонимы отказа
#      («не нашёл»/«не смог»/«не установлен» вместо буквального «нет доступа
#      к») → Группа C, co-occurrence с ограниченной близостью (не по всему
#      сообщению — иначе слишком широко, см. RESOURCE_TERMS ниже).
#   2. Заявление, написанное ВНУТРИ файла хода (Write/Edit, адресовано
#      напарнику-агенту, не пилоту), было невидимо — сканировались только
#      `type: text` блоки → теперь дополнительно сканируется `input.content`
#      (Write) и `input.new_string` (Edit) тех же tool_use блоков.
#   3. Evidence-прокси засчитывал ЛЮБОЙ вызов Bash/ToolSearch/MCP в ходу,
#      даже по совершенно другой причине (закрытие сессии, git) → теперь
#      требуется пересечение по RESOURCE_TERMS между текстом заявления и
#      текстом вызовов инструментов в этом же ходу, не просто факт вызова.
# Известный остаточный предел (не решён этой правкой, см. memory-файл):
# relevance-проверка по общим терминам не отличает «проверил там же, но не
# в том конкретном месте» от «не проверял вообще» — это требует явной
# evidence-схемы (verified_absent/verified_blocked/not_checked), не regex.

set -uo pipefail
export PATH="/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

# lower_text: Unicode-safe lowercasing. GNU tr leaves Cyrillic capitals as is, so on Linux
# "Токен не нашёл" was missed while the Mac (BSD tr) caught it (WP-605, 25.11.2026).
# shellcheck source=../hooks/lib/text-lower.sh
. "${BASH_SOURCE[0]%/*}/../hooks/lib/text-lower.sh" 2>/dev/null || lower_text() { tr '[:upper:]' '[:lower:]'; }

# Общий список терминов доступа/credential — используется и для Группы C
# (co-occurrence с отказом), и для relevance-проверки tool-call текста
# (P2: один список, не дублировать в двух местах).
RESOURCE_TERMS='доступ|токен|token|credential|секрет|пароль|ssh|авториз|cli|wrangler|oauth|api|cloudflare|kratos|neon|n8n|persona|подключ'

INPUT=$(cat)
if [ -z "$INPUT" ]; then
  exit 0
fi

HOOK_EVENT=$(echo "$INPUT" | jq -r '.hook_event_name // empty')
TRANSCRIPT_PATH=$(echo "$INPUT" | jq -r '.transcript_path // empty')
SESSION_ID=$(echo "$INPUT" | jq -r '.session_id // empty')
CWD=$(echo "$INPUT" | jq -r '.cwd // empty')

[ "$HOOK_EVENT" != "Stop" ] && exit 0

if [ -z "$TRANSCRIPT_PATH" ] || [ ! -f "$TRANSCRIPT_PATH" ]; then
  exit 0
fi

IWE_ROOT="${IWE_ROOT:-$HOME/IWE}"
TARGET_REPO_HINT=""
if [ -n "$CWD" ] && [[ "$CWD" == "$IWE_ROOT"/* ]]; then
  REL="${CWD#$IWE_ROOT/}"
  FIRST_SEG="${REL%%/*}"
  if [ -n "$FIRST_SEG" ] && [ -d "$IWE_ROOT/$FIRST_SEG" ]; then
    TARGET_REPO_HINT="$IWE_ROOT/$FIRST_SEG"
  fi
fi
[ -z "$TARGET_REPO_HINT" ] && [ -d "$IWE_ROOT/DS-my-strategy" ] && TARGET_REPO_HINT="$IWE_ROOT/DS-my-strategy"
[ -z "$TARGET_REPO_HINT" ] && exit 0

# ── Найти номер последней строки с ГЕНУИННЫМ user-сообщением (граница хода) ──
# tool_result тоже пишется с role="user" (Claude Code транскрипт) — если брать
# любую role=user строку, граница уползает ЗА tool_result и вычёркивает из
# текущего хода тот самый tool_use, который должен был засчитаться как
# evidence. Найдено cold-review, WP-555 Ф1 (25.08.2026): без этого фикса
# HAS_TOOL_CALL почти всегда 0, даже когда Bash реально вызывался в этом ходу.
# One jq pass over awk-numbered lines: a jq process per line took 26 s on a
# 7.9k-line transcript and grew with the session toward the 60 s Stop-hook
# timeout (WP-592, 15.12.2026). Same rule as before: a user line without content
# does not count, an array content counts unless it holds only tool_result items.
LAST_USER_LINE_NUM=$(awk '{print NR"\t"$0}' "$TRANSCRIPT_PATH" 2>/dev/null \
  | jq -R -r 'index("\t") as $i
      | (.[$i+1:] | fromjson? // null) as $o
      | select(($o | type) == "object" and ($o.role // $o.type // "") == "user")
      | ($o.content // $o.message.content // empty) as $c
      | select(if ($c | type) == "array" then
          ([$c[] | select(.type == "tool_result")] | length) < ($c | length)
        else
          true
        end)
      | .[:$i]' 2>/dev/null \
  | tail -1)

if [ -n "$LAST_USER_LINE_NUM" ]; then
  CURRENT_TURN=$(awk -v start="$((LAST_USER_LINE_NUM + 1))" 'NR >= start' "$TRANSCRIPT_PATH" 2>/dev/null)
else
  CURRENT_TURN=$(cat "$TRANSCRIPT_PATH" 2>/dev/null)
fi

[ -z "$CURRENT_TURN" ] && exit 0

# ── v3 (02.09.2026, WP-544, пятый рецидив — WP-547 пир-сессия): вызов,
# который PreToolUse-хук ОТКЛОНИЛ (secret-leak-block, destructive-guard и
# т.п.), не является проверкой доступа — команда не выполнялась, результат
# нулевой. v2 засчитывал его как evidence наравне с прошедшим вызовом: агент
# дважды упёрся в сторож секретов, объявил «нет доступа» и гейт промолчал.
# Отклонённый вызов в транскрипте = tool_result с is_error=true и текстом
# «PreToolUse:<Tool> hook error: ...» (форма Claude Code, снята с живого
# транскрипта 02.09). Собираем их tool_use_id и исключаем из evidence ниже.
# Это НЕ «verified_blocked» в смысле «доступ к ресурсу заблокирован» (Codex,
# ревью 02.09): подтверждено лишь, что конкретную команду остановил хук до
# выполнения — именно поэтому последующее «доступа нет» детектор обязан
# ловить. Матчим только эту подтверждённую форму pre-execution rejection;
# is_error сам по себе НЕ обобщаем — ошибка уже выполненной команды (401,
# connection refused) тоже is_error, но это полноценная проверка. Другие
# формы отказа (permission denial пользователем, отмена) — только с живым
# fixture из транскрипта, не по догадке.
DENIED_TOOL_IDS=$(printf '%s\n' "$CURRENT_TURN" \
  | jq -c 'select(.role == "user" or .type == "user")' 2>/dev/null \
  | jq -r '
      (.content // .message.content // empty)
      | if type == "array" then .[] else empty end
      | select(.type == "tool_result")
      | select((.is_error // false) == true)
      | select(
          (.content
           | if type == "array" then (map(.text // "") | join(" ")) else tostring end)
          | test("^PreToolUse:[^[:space:]]+ hook error")
        )
      | .tool_use_id // empty
      | select(length > 0)
    ' 2>/dev/null | jq -R . | jq -s -c . 2>/dev/null)
# Пустой/не-JSON ход даёт "" на выходе цепочки, не "[]" (Kimi, ревью 02.09) —
# нормализуем к пустому массиву, чтобы index($tool_id) всегда был определён.
case "$DENIED_TOOL_IDS" in
  ""|'[""]'|null) DENIED_TOOL_IDS='[]' ;;
esac

# ── Тексты вызовов Bash/ToolSearch/MCP этого хода (для relevance-проверки) ──
# Не только имя инструмента (как было раньше) — сама команда/запрос, чтобы
# сверить её содержимое с RESOURCE_TERMS из заявления (v2, п.3 выше).
# Отклонённые хуком вызовы (v3) не учитываются ни здесь, ни в HAS_TOOL_CALL.
TOOL_CALL_TEXT=$(printf '%s\n' "$CURRENT_TURN" \
  | jq -c 'select(.role == "assistant" or .type == "assistant")' 2>/dev/null \
  | jq -r --argjson denied "$DENIED_TOOL_IDS" '
      (.content // .message.content // empty)
      | if type == "array" then .[] else empty end
      | select(.type == "tool_use")
      | select(.name | test("^(Bash|ToolSearch|mcp__)"; "i"))
      | (.id // "") as $tool_id
      | select(($denied | index($tool_id)) == null)
      | (.input.command // .input.query // (.input | tostring) // empty)
    ' 2>/dev/null | lower_text)

HAS_TOOL_CALL=$(printf '%s\n' "$CURRENT_TURN" \
  | jq -c 'select(.role == "assistant" or .type == "assistant")' 2>/dev/null \
  | jq -r --argjson denied "$DENIED_TOOL_IDS" '
      (.content // .message.content // empty)
      | if type == "array" then .[] else empty end
      | select(.type == "tool_use")
      | (.id // "") as $tool_id
      | select(($denied | index($tool_id)) == null)
      | .name // empty
    ' 2>/dev/null \
  | grep -icE '^(bash|toolsearch|mcp__)' || true)

# ── Извлечь assistant text-блоки ТЕКУЩЕГО хода, включая Write/Edit-контент ──
# v2 (п.2 выше): заявление, записанное в файл хода пир-сессии через Write/Edit
# (адресовано напарнику-агенту, не пилоту в чате), раньше было невидимо для
# этого детектора — сканировались только блоки type=="text".
ASSISTANT_MSGS=$(printf '%s\n' "$CURRENT_TURN" | jq -c '
  def extract_blocks:
    .[] | if .type == "text" then .text
          elif .type == "tool_use" and .name == "Write" then (.input.content // empty)
          elif .type == "tool_use" and .name == "Edit" then (.input.new_string // empty)
          else empty
          end;

  select(.role == "assistant" or .type == "assistant")
  | if (.content | type) == "array" then
      (.content | extract_blocks)
    elif (.message | type) == "object" then
      .message.content
      | if type == "array" then
          extract_blocks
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

[ -z "$ASSISTANT_MSGS" ] && exit 0

# ── Паттерны отказа + исключения ────────────────────────────────────────────
detect_access_claim() {
  local msg="$1"
  local msg_lower
  msg_lower=$(printf '%s' "$msg" | lower_text)

  # FP-фильтр: убрать цитаты/код-блоки ДО regex (тот же приём, что P5-детектор) —
  # обсуждение правила («нет доступа» в кавычках) не является заявлением.
  # Quote lines ("> ...") go first, while line breaks still exist; then typographic
  # quotes “…” and ‘…’ (WP-605, 25.11.2026: a quoted card phrase about a refused
  # permission check was taken for the agent's own claim).
  msg_lower=$(printf '%s' "$msg_lower" \
    | grep -v '^[[:space:]]*>' \
    | tr '\n' ' ' \
    | sed 's/«[^»]*»//g' \
    | sed 's/"[^"]*"//g' \
    | sed 's/“[^”]*”//g' \
    | sed 's/‘[^’]*’//g' \
    | sed 's/`[^`]*`//g')

  # Легитимные исключения (feedback_check_tools_before_asking.md §Исключения +
  # уточнение Codex, ход 3): биометрия/физическое действие/подтверждённо
  # истёкшая авторизация — не рецидив, даже если рядом звучит «нет доступа».
  # 401/403 требуют статус-маркер рядом (cold-review, WP-555 Ф1): голое "401"
  # совпадает с номером РП этого репозитория (WP-401) и давало ложный negative.
  if echo "$msg_lower" | grep -qE \
    '(face ?id|touch ?id|2fa|двухфактор|смс-код|sms-код|капч|captcha|биометри|физическ(и|ое) (действие|встрет|позвон|прийти|подключить)|лично (посетить|прийти|подключить)|token expired|токен истёк|авторизация истекл|доступ отозван|revoked|access revoked)'; then
    return 1
  fi
  if echo "$msg_lower" | grep -qE \
    '((401|403)[^.]{0,20}(unauthorized|forbidden|ошибк|error|статус)|(unauthorized|forbidden|ошибк[а-я]* (авторизации|доступа)|error)[^.]{0,20}(401|403))'; then
    return 1
  fi

  # Группа A: категоричное «нет доступа/прав/подключения»
  if echo "$msg_lower" | grep -qE \
    '(у меня нет доступа|нет доступа к|отсутствует доступ|нет прав на|нет ssh|нет права на|недоступно для меня|не имею доступа|не могу получить доступ)'; then
    return 0
  fi

  # Группа B: делегирование пилоту вместо проверки.
  # "нужно сделать вручную" требует термина доступа/авторизации РЯДОМ
  # (cold-review, WP-555 Ф1): без этого условия фраза ловила ЛЮБОЕ ручное
  # действие ("миграцию нужно сделать вручную") — ложный positive не про
  # доступ вообще.
  if echo "$msg_lower" | grep -qE '(нужно сделать (это )?вручную|сделай(те)? это вручную)' \
    && echo "$msg_lower" | grep -qE '(доступ|прав[ао]|ssh|подключ|авториз|credential|секрет|токен|пароль)'; then
    return 0
  fi
  if echo "$msg_lower" | grep -qE \
    '(дай(те)? мне доступ|дай(те)? доступ к|требуется авторизация в|зайди(те)? в .* и сделай|это нужно сделать через (ui|интерфейс))'; then
    return 0
  fi

  # Groups A and B return 0 (exact phrase, the Stop hook may block); group C returns 2
  # (broad proximity match: the hook defers it to the next turn, WP-605, 25.11.2026).
  # Группа C (v2, WP-555 четвёртый рецидив 25.08.2026): обратный порядок слов
  # («доступа ... нет») и синонимы отказа («не нашёл»/«не смог»/«не удалось»/
  # «не установлен»), которые Группы A/B пропускали буквально. Ограниченное
  # окно близости ([^.!?]{0,40}, без пересечения границы предложения) — не
  # co-occurrence по всему сообщению, иначе слишком широко (например, «токен
  # уже настроен, проблем нет» не должно совпадать).
  if echo "$msg_lower" | grep -qE \
    "(${RESOURCE_TERMS})[^.!?]{0,40}(не смог|не удалось|не наш[её]л|не найден|не установлен|не имею| нет[ ,.]| нет\$)"; then
    return 2
  fi
  if echo "$msg_lower" | grep -qE \
    "(не смог|не удалось|не наш[её]л|не найден|не установлен|не имею)[^.!?]{0,40}(${RESOURCE_TERMS})"; then
    return 2
  fi

  return 1
}

COUNT=0
STRICT_COUNT=0
EXAMPLES=()
MAX_EXAMPLES=3
FLAGGED_TEXT=""

while IFS= read -r msg_json; do
  [ -z "$msg_json" ] && continue
  msg=$(printf '%s' "$msg_json" | jq -r '.' 2>/dev/null)
  [ -z "$msg" ] && continue
  detect_access_claim "$msg"
  verdict=$?
  if [ "$verdict" -eq 0 ] || [ "$verdict" -eq 2 ]; then
    COUNT=$((COUNT + 1))
    [ "$verdict" -eq 0 ] && STRICT_COUNT=$((STRICT_COUNT + 1))
    FLAGGED_TEXT="${FLAGGED_TEXT} ${msg}"
    if [ ${#EXAMPLES[@]} -lt $MAX_EXAMPLES ]; then
      snippet=$(echo "$msg" | tr '\n' ' ' | tr -d '\000-\031' | cut -c1-160)
      EXAMPLES+=("$snippet")
    fi
  fi
done <<< "$ASSISTANT_MSGS"

[ "$COUNT" -eq 0 ] && exit 0

# Relevance-проверка (v2, п.3 выше): не просто «был ли вызов инструмента в
# ходу», а «упоминают ли вызовы инструментов те же термины доступа/ресурса,
# что и заявление». Закрывает конкретный найденный случай (Bash вызывался в
# том же ходу, но по другой причине — закрытие сессии, git — не по заявленному
# ресурсу) — но НЕ отличает «проверил не в том месте» от «не проверял вообще»
# (известный остаточный предел, см. заголовок файла).
RELEVANT_TOOL_CALL=0
if [ -n "$HAS_TOOL_CALL" ] && [ "$HAS_TOOL_CALL" -gt 0 ] && [ -n "$TOOL_CALL_TEXT" ]; then
  FLAGGED_TEXT_LOWER=$(printf '%s' "$FLAGGED_TEXT" | lower_text)
  while IFS= read -r term; do
    [ -z "$term" ] && continue
    if printf '%s' "$FLAGGED_TEXT_LOWER" | grep -qE "$term" \
      && printf '%s' "$TOOL_CALL_TEXT" | grep -qE "$term"; then
      RELEVANT_TOOL_CALL=1
      break
    fi
  done < <(printf '%s' "$RESOURCE_TERMS" | tr '|' '\n')
fi

if [ "$RELEVANT_TOOL_CALL" -eq 1 ]; then
  exit 0
fi

DESCRIPTION="Агент заявил об отсутствии доступа/инструмента ${COUNT} раз(а) за ход без релевантного вызова Bash/ToolSearch/MCP в этом же ходу (проверка учитывает пересечение терминов ресурса, не просто факт вызова). feedback_check_tools_before_asking.md: «нет доступа» — проверяемое утверждение, не данность."

EXAMPLES_JSON="[]"
for ex in "${EXAMPLES[@]}"; do
  EXAMPLES_JSON=$(echo "$EXAMPLES_JSON" | jq --arg e "$ex" '. + [$e]')
done

jq -n \
  --arg pattern "ACCESS_CLAIM" \
  --arg severity "$([ "$COUNT" -ge 2 ] && echo 'major' || echo 'minor')" \
  --arg description "$DESCRIPTION" \
  --argjson count "$COUNT" \
  --argjson strict_count "$STRICT_COUNT" \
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
      strict_count: $strict_count,
      examples: $examples,
      session_id: $session_id
    },
    repo_ctx: {
      target_repo_hint: $hint
    }
  }'

exit 0
