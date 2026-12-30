#!/bin/bash
# inject-communication-style.sh
# Event: UserPromptSubmit
# see DP.SC.050 (обещание «Единый разговорный стиль агентов»), WP-388 Ф8
#
# Назначение: доставить S0 базовый разговорный стиль (SoT в Pack) + S1 авторские
#             надстройки в контекст Claude Code ПЕРЕД ответом. Заменяет хрупкую
#             вклейку маркер-блока в генерируемые CLAUDE.md / AGENTS.md (которые
#             перезаписываются template-sync.sh / sync-agent-instructions.sh).
#
# Архитектура (WP-388 Ф8, АрхГейт пройден):
#   S0 = PACK-digital-platform/.../02-domain-entities/communication-style-base.md (read-only)
#   S1 = DS-my-strategy/memory/communication-style-author.md (additive-only,
#        только через личный диспетчер — доступен только автору с PACK-rhetoric)
#   S2 = memory/communication-style-personal.md (additive-only, файл-fallback — WP-412 Ф13,
#        тот же механизм, что у обычного пользователя шаблона без диспетчера).
#   Доставка = этот хук (UserPromptSubmit). Генерируемые файлы не трогаются.
#
# Поведение (WP-7 Ф299, пир-сессия 2026-11-05-05-wp7-system-prompt-budget, Claude+Kimi+Codex):
# - Платформа держит в контексте не больше 10 000 символов вывода одного хука, остальное
#   уводит в файл и показывает модели 2 КБ превью (замер 05.11, lib/platform_limits.py).
#   Полный стиль ~26K символов поэтому НЕ впрыскивается целиком: lib/style_rotation.py режет его
#   по границам правил на части ≤ 5 000 (7 000 − 2 000 запаса под A0, манифест и подсказку) и отдаёт по одной части за ход (разогрев — все части
#   подряд в начале сессии, дальше «Дальше:» и онтология раз в 3 хода, прочее раз в 12).
#   Ни одно правило не выбрасывается (запрет удаления, решение пилота 05.11.2026).
# - Каждый ход: строка-манифест части, строка главного правила A0 (РП-388 Ф39, выключатель
#   IWE_STYLE_A0_EVERY_TURN=0) и подсказка A13.1 (РП-388 Ф36, IWE_STYLE_NEXT_TURN_HINT=0).
# - Весь вывод хука ≤ 7 000 символов (0,7 × лимит); журнал доставки ~/.claude/logs/style-delivery.log.
# - Нет источника стиля → только A0 и подсказка (fail-open).
set -uo pipefail
export PATH="/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

# jq нужен для вывода JSON. Нет jq → тихий валидный '{}', не пустой stdout (иначе Claude Code не распарсит).
command -v jq >/dev/null 2>&1 || { echo '{}'; exit 0; }

INPUT=$(cat 2>/dev/null || echo '{}')
SESSION_ID=$(echo "$INPUT" | jq -r '.session_id // "unknown"' 2>/dev/null)
# Пустой/битый id → unknown; санитизация против path traversal в имени state-файла
[ -n "$SESSION_ID" ] || SESSION_ID="unknown"
SESSION_ID=$(printf '%s' "$SESSION_ID" | tr -cd 'A-Za-z0-9._-')
[ -n "$SESSION_ID" ] || SESSION_ID="unknown"

PROJECT_DIR="${CLAUDE_PROJECT_DIR:-$HOME/IWE}"
STATE_DIR="$PROJECT_DIR/.claude/state"

TRANSCRIPT_PATH=$(echo "$INPUT" | jq -r '.transcript_path // empty' 2>/dev/null || echo "")
mkdir -p "$STATE_DIR"

# $1 = additionalContext text; empty → '{}' (Claude Code needs valid JSON on stdout).
emit_context() {
  if [ -z "$1" ]; then echo '{}'; return; fi
  jq -n --arg ctx "$1" '{
    "hookSpecificOutput": {
      "hookEventName": "UserPromptSubmit",
      "additionalContext": $ctx
    }
  }'
}

# Main rule A0 (РП-388 Ф39, pilot's decision 03.11): one line on every turn, on
# every exit below, before the hints. Text mirrors CLAUDE.md A0 and pack rule
# "Главное правило".
A0_LINE=""
if [ "${IWE_STYLE_A0_EVERY_TURN:-1}" != "0" ]; then
  A0_LINE="Главное правило стиля (A0, пилот её не видит): сначала — результат и что он значит для пилота, словами, понятными человеку, который не видел твоей работы; нужные ссылки — рядом с пунктом; слова внутренней кухни IWE (корень, канон, боевой, изолированная копия, холодная проверка) — простыми понятными словами, если пилот сам их не употребляет."
fi

# $1, $2 … non-empty parts joined by a blank line.
join_parts() {
  local out="" part
  for part in "$@"; do
    [ -n "$part" ] || continue
    if [ -n "$out" ]; then out="$out

$part"; else out="$part"; fi
  done
  printf '%s' "$out"
}

# Next-turn hint for A13.1 (РП-388 Ф36 step 5): replaces the old A13.1 block, which
# produced a second visible message. Runs on every turn, independent of reinjection.
# Off switch: IWE_STYLE_NEXT_TURN_HINT=0.
NEXT_TURN_HINT=""
HOOK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ "${IWE_STYLE_NEXT_TURN_HINT:-1}" != "0" ] && [ -n "$TRANSCRIPT_PATH" ]; then
  PROMPT_TEXT=$(echo "$INPUT" | jq -r '.prompt // empty' 2>/dev/null || echo "")
  mkdir -p "$HOME/.claude/logs" 2>/dev/null || true
  NEXT_TURN_HINT=$(PROMPT="$PROMPT_TEXT" SESSION_ID="$SESSION_ID" \
    python3 -B "$HOOK_DIR/a13-1-next-turn-hint.py" "$TRANSCRIPT_PATH" \
    2>>"$HOME/.claude/logs/style-next-turn-hints.err" || echo "")
fi

# Remarks deferred by Stop hooks of the previous turn (lib/next-turn-remark.sh, WP-605,
# 25.11.2026): delivered once, here, instead of a block that made a second visible message.
# Independent of IWE_STYLE_NEXT_TURN_HINT: the Stop hook already decided not to block.
# They go into the prefix with A0, which every exit below keeps: the rotation drops the
# suffix on overflow, and the file is already deleted once taken (Fable review 25.11).
# shellcheck source=lib/next-turn-remark.sh
DEFERRED_REMARKS=""
if . "$HOOK_DIR/lib/next-turn-remark.sh" 2>/dev/null; then
  DEFERRED_REMARKS=$(next_turn_remark_take "$STATE_DIR" "$SESSION_ID")
  [ -n "$DEFERRED_REMARKS" ] && A0_LINE=$(join_parts "$A0_LINE" "Замечания автоматических проверок к прошлому ответу (пилот их не видит):
$DEFERRED_REMARKS")
fi

# One-line mode (IWE_STYLE_ONE_LINE=1, set by style-hint-for-agent.sh --format line):
# for an agent that shows hook output to the pilot above the prompt (Kimi). Instead of
# A0 plus a style part it gets one rule per prompt, all rules in turn
# (lib/style_line.py), plus deferred remarks; no "the pilot does not see it" wording,
# because there the pilot does (WP-592, pilot's decision 15.12.2026).
ONE_LINE=0
if [ "${IWE_STYLE_ONE_LINE:-0}" = "1" ]; then
  ONE_LINE=1
  A0_LINE="${A0_LINE/ (A0, пилот её не видит)/}"
  A0_LINE="${A0_LINE/ (пилот их не видит)/}"
fi

# A turn opened by a background-task notification (WP-605, 26.12.2026): the pilot wrote
# nothing, so the reply must not repeat the "Дальше:" line. This note replaces the style part.
# The wrapper must also end the prompt: words after it are the pilot's own message.
MACHINE_PROMPT=$(echo "$INPUT" | jq -r '(.prompt // "") | gsub("^\\s+|\\s+$"; "")' 2>/dev/null || echo "")
case "$MACHINE_PROMPT" in
  "[SYSTEM NOTIFICATION"*"</task-notification>"|"<task-notification"*"</task-notification>"|"<agent-message from="*"</agent-message>"|"Another Claude session sent a message"*)
    emit_context "$(join_parts "$A0_LINE" "Этот ход начал не пилот, а служебное уведомление. Пилоту мешает, что таких сообщений много: закончи ход без текста, если можешь. Промежуточный результат не сообщай. 1) Ждёшь ответа пилота: если без текста нельзя, напиши только «Жду вашего ответа.» 2) Работа не закончена: продолжай её молча; новые связанные фоновые дела запускай одной задачей, чтобы она разбудила тебя один раз; если делать пока нечего, а другая задача ещё идёт и без текста нельзя, напиши только «Работаю.» 3) Работа закончена или остановилась из-за ошибки: один итог и одна новая строка «Дальше:». «Принято.» и прежнюю строку «Дальше:» не пиши. Исключение: сказанное раньше оказалось неверным или появился срочный риск. «Ваш шаг прежний» не пиши.")"
    exit 0 ;;
esac

# Контент: диспетчер реестра (если доступен) → файл-снимок s0-core.md → пропуск.
# Диспетчер: WP-412 Ф6 (тонкий хук с каскадом L0+L1+author). Путь к нему через PROJECT_DIR.
# Файл-снимок: WP-412 Ф11 (FMT-fallback, самодостаточен). Путь через BASH_SOURCE — работает в env -i.
# Рантайм-механика (переинъекция, state) остаётся в хуке. Откат: git revert.
S0_CORE="$HOOK_DIR/../styles/s0-core.md"

DISPATCHER="$PROJECT_DIR/PACK-rhetoric/pack/language-style/registry/dispatcher.py"
# Session-pinned snapshot of the packs (lib/style-pin.sh, WP-539); any failure keeps the live one.
# shellcheck source=lib/style-pin.sh
if [ -f "$HOOK_DIR/lib/style-pin.sh" ] && . "$HOOK_DIR/lib/style-pin.sh"; then
  PINNED=$(style_pin_dispatcher "$PROJECT_DIR" "$SESSION_ID" 2>/dev/null) && [ -n "$PINNED" ] && DISPATCHER="$PINNED"
fi
if [ -f "$DISPATCHER" ]; then
  FRAGMENT=$(python3 "$DISPATCHER" --event userpromptsubmit-ide --quiet --no-cache 2>/dev/null)
fi

# Если диспетчер не дал контент — читаем файл-снимок (обрезаем frontmatter между --- --- )
if [ -z "${FRAGMENT:-}" ] && [ -f "$S0_CORE" ]; then
  FRAGMENT=$(awk '/^---/{n++; if(n==2){found=1; next}} found' "$S0_CORE" 2>/dev/null)
fi

[ -n "${FRAGMENT:-}" ] || { emit_context "$(join_parts "$A0_LINE" "$NEXT_TURN_HINT")"; exit 0; }   # оба источника пусты/упали → только подсказка (safe)

# S2: личный оверрайд пользователя шаблона (WP-412 Ф13). Отдельный файл от
# шаблона-образца (communication-style-personal-template.md) — его хук
# никогда не читает, иначе placeholder-инструкция попала бы в промпт как
# «стиль пользователя» на каждой чистой установке. Пусто/нет файла → просто
# не добавляем, FRAGMENT остаётся как был (additive-only, не блокирует S0).
PERSONAL_OVERRIDE="$PROJECT_DIR/memory/communication-style-personal.md"
if [ -f "$PERSONAL_OVERRIDE" ]; then
  PERSONAL_FRAGMENT=$(awk '/^---/{n++; if(n==2){found=1; next}} found' "$PERSONAL_OVERRIDE" 2>/dev/null)
  if [ -n "${PERSONAL_FRAGMENT//[$' \t\n']/}" ]; then
    FRAGMENT="$FRAGMENT

$PERSONAL_FRAGMENT"
  fi
fi

CONTEXT="## 🗣 Разговорный стиль IWE (S0 база + S1 автор) — применять при ответе человеку

Источник истины: \`DP.SC.050\` (Pack). Канал-детектор: технический режим — для стенограмм; текст коммита и описание запроса — для читателя, который не видел задачи (memory/change-request-rules.md); «на пальцах» — для чата с пилотом и §1-§4 синтеза report.md.

$FRAGMENT"

# Rotation: one part of the full style per turn, whole output capped (lib/style_rotation.py).
# The log dir must exist before the 2>> redirect below, or the shell fails the redirect,
# python never runs and the style is silently not delivered (found by /verify, F299).
mkdir -p "$HOME/.claude/logs" 2>/dev/null || true
SOURCE_FILE="$STATE_DIR/comm-style-source-$SESSION_ID.md"
ROTATION_STATE="$STATE_DIR/comm-style-rotation-$SESSION_ID.json"
printf '%s' "$CONTEXT" > "$SOURCE_FILE"
if [ "$ONE_LINE" = "1" ]; then
  # The cursor is shared by all sessions and outlives the 24h cleanup below, so the
  # rules keep going in order from one session to the next.
  if RULE_LINE=$(python3 -B "$HOOK_DIR/lib/style_line.py" --source "$SOURCE_FILE" \
      --cursor "$STATE_DIR/style-line-cursor.json" 2>>"$HOME/.claude/logs/style-rotation.err") \
      && [ -n "$RULE_LINE" ]; then
    REMARKS=""
    [ -n "$DEFERRED_REMARKS" ] && REMARKS="Замечания автоматических проверок к прошлому ответу:
$DEFERRED_REMARKS"
    ROTATED=$(join_parts "$REMARKS" "$RULE_LINE")
  else
    ROTATED="$A0_LINE"
  fi
else
  ROTATED=$(STYLE_PREFIX="$A0_LINE" STYLE_SUFFIX="$NEXT_TURN_HINT" python3 -B "$HOOK_DIR/lib/style_rotation.py" \
    --source "$SOURCE_FILE" --state "$ROTATION_STATE" --session "$SESSION_ID" \
    --log "$HOME/.claude/logs/style-delivery.log" 2>>"$HOME/.claude/logs/style-rotation.err") \
    || ROTATED=$(join_parts "$A0_LINE" "$NEXT_TURN_HINT")
fi
# The fallback above bypasses the rotation's cap: never let it outgrow the harness limit,
# drop the hint first (an oversized hook output is not delivered at all).
if [ "$(printf '%s' "$ROTATED" | python3 -c 'import sys; print(len(sys.stdin.read()))')" -gt 7000 ]; then
  ROTATED="$A0_LINE"
fi

emit_context "$ROTATED"

# Cleanup old per-session state (>24h), after the output so a slow disk never costs the turn
# its style part. -maxdepth 1: these files live only at the top of STATE_DIR, and a recursive
# walk crossed leftover publish worktrees there (15 GB) for 18-20 s, past the Codex/Kimi 15 s
# and Claude 30 s hook timeouts (WP-592, 14.12.2026).
find "$STATE_DIR" -maxdepth 1 \( -name "comm-style-source-*" -o -name "comm-style-rotation-*" \) \
  -mmin +1440 -delete 2>/dev/null || true
