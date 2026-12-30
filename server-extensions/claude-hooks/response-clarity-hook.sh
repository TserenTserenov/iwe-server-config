#!/usr/bin/env bash
# response-clarity-hook.sh — детектор нарушений разговорного стиля (WP-388 Ф5/Ф9)
#
# Тип: Stop hook (проверяет ответы агента в ЗАВЕРШЁННОМ ходу)
# Уровень: warning (nudge), не блокирует — всегда exit 0
# Лог: ~/.claude/logs/style-violations.log
# Формат строки (контракт WP-388): TIMESTAMP | agent | A-rule | description | context(redacted)
#
# Детерминированные правила (консенсус peer-session 2026-06-04-56):
#   A1   путь к файлу как подлежащее предложения
#   A8   журнал процесса в начале ответа (Reading…, Проверяю…)
#   A10  голые английские маркеры статуса (exit 0, PASS, status: done)
#   BASE5 больше одного длинного тире в абзаце (базовое правило стиля #5, с 21.12.2026)
#   BASE5H дефис с пробелами вместо тире (базовое правило стиля #5, с 21.12.2026)
#
# A11 (пассивный залог) — НЕ ловится: высокий риск ложных срабатываний,
# отложен до ручной калибровки на данных недели обкатки (см. WP-388 Ф6).
#
# Поведенческая ось (WP-5 фаза 2026-06-10) — B-нумерация ОТДЕЛЬНА от A-стиля,
# чтобы не смешивать «как сказал» (стиль) и «что сделал до того» (поведение):
#   B1   агент просит пилота «сделать вручную / дать доступ» ДО проверки
#        доступных инструментов (MCP/Bash). Счётчик рецидивов постфактум:
#        НЕ блокирует и НЕ лечит — лечение идёт через профиль косяков
#        (memory/feedback_check_tools_before_asking.md, инжекция в Day Open).
#        Ложные срабатывания при цитировании фраз-маркеров возможны и приемлемы
#        (это счётчик, не gate). FMT-промоция — после недели обкатки.
#
# Вход: Stop-хук Claude Code передаёт JSON со stdin, поле transcript_path
# указывает на JSONL-стенограмму. assistant_response в Stop НЕ передаётся —
# поэтому извлекаем текст ассистента текущего хода из стенограммы.

set -euo pipefail

# AGENT identifies the caller for the shared log (WP-388 Ф17): claude-code
# when invoked by this hook directly, overridable for the other agents that
# route through style-check-text.sh (same core, no parallel reimplementation).
AGENT="${STYLE_AGENT:-claude-code}"
# Consumer mode (WP-388 Ф24): "peer" = the reply is read by a program (peer-session
# adapter), not by the pilot, so the "pilot has already seen it" rewrite request is
# false there and only produces a lost or fully repeated answer (Kimi, 2026-10-23,
# overlap 0.91). Peer mode never blocks; the log column carries "-peer" so precision
# is calibrated per mode. Declared by the caller (IWE_STYLE_CONTEXT, set in
# peer-adapter-common.sh), never guessed here.
STYLE_CONTEXT="${STYLE_CONTEXT:-${IWE_STYLE_CONTEXT:-direct}}"
export STYLE_CONTEXT
[ "$STYLE_CONTEXT" = "peer" ] && AGENT="${AGENT}-peer"
INPUT=$(cat)
if [ -z "$INPUT" ]; then exit 0; fi

# --- A12_CROSS_TURN_REPEAT (РП-605 Ф6, 29.10.2026): повтор между ходами после служебной записи ---
# Два соседних ответа без сообщения пилота между ними: возврат из фоновой работы или
# переписанный ответ после блокировки этого же хука (обратная связь стража — служебная
# запись). Стоит ДО защиты от рекурсии нарочно: переписанный после блокировки ответ идёт
# с stop_hook_active=true, и ниже хук выходит раньше всех детекторов — повтор, о котором
# пилот и сообщил, иначе был бы невидим. Диагностика, warn-only: в BLOCKABLE не входит,
# счётчик нарушений не наращивает, сбой детектора не ломает ход. Живёт в уже
# зарегистрированной команде, а файл на диске читается при каждом вызове — так сигнал
# доходит и до давно идущих (--resume) разговоров.
CROSS_TURN_TRANSCRIPT=$(printf '%s' "$INPUT" | jq -r '.transcript_path // empty' 2>/dev/null || echo "")
if [ -n "$CROSS_TURN_TRANSCRIPT" ] && [ -f "$CROSS_TURN_TRANSCRIPT" ]; then
  CROSS_TURN_MATCH=$(python3 "$(dirname "${BASH_SOURCE[0]}")/a12-cross-turn-repeat.py" "$CROSS_TURN_TRANSCRIPT" 2>/dev/null || true)
  if [ -n "$CROSS_TURN_MATCH" ]; then
    CROSS_TURN_LOG="${HOME}/.claude/logs/style-violations.log"
    mkdir -p "$(dirname "$CROSS_TURN_LOG")" 2>/dev/null || true
    echo "$(date +"%Y-%m-%d %H:%M:%S") | $AGENT | A12_CROSS_TURN_REPEAT | repeat-after-service-record | $CROSS_TURN_MATCH" >> "$CROSS_TURN_LOG" 2>/dev/null || true
  fi
fi

# Guard от рекурсии: если хук уже активен — выходим
STOP_HOOK_ACTIVE=$(printf '%s' "$INPUT" | jq -r '.stop_hook_active // false' 2>/dev/null || echo false)
if [ "$STOP_HOOK_ACTIVE" = "true" ]; then
  # WP-592 F6 review: the answer is being rewritten at another check's request; the remark
  # about a missing «Дальше:» stored for the first draft may no longer be true, drop it.
  _SID=$(printf '%s' "$INPUT" | jq -r '.session_id // empty' 2>/dev/null | tr -cd 'A-Za-z0-9._-')
  _RF="${CLAUDE_PROJECT_DIR:-$HOME/IWE}/.claude/state/next-turn-remarks-${_SID}"
  if [ -n "$_SID" ] && [ -f "$_RF" ] && grep -q 'без строки «Дальше:»' "$_RF" 2>/dev/null; then
    { grep -v 'без строки «Дальше:»' "$_RF" > "$_RF.tmp.$$" || true; } 2>/dev/null
    if [ -s "$_RF.tmp.$$" ]; then mv -f "$_RF.tmp.$$" "$_RF"; else rm -f "$_RF.tmp.$$" "$_RF"; fi
  fi
  exit 0
fi

TRANSCRIPT_PATH=$(printf '%s' "$INPUT" | jq -r '.transcript_path // empty' 2>/dev/null || echo "")
if [ -z "$TRANSCRIPT_PATH" ] || [ ! -f "$TRANSCRIPT_PATH" ]; then exit 0; fi

# session_id для счётчика нарушений за сессию (peer-session 2026-06-08-23)
SESSION_ID=$(printf '%s' "$INPUT" | jq -r '.session_id // "unknown"' 2>/dev/null || echo unknown)
SESSION_ID=$(printf '%s' "$SESSION_ID" | tr -cd 'A-Za-z0-9._-'); [ -n "$SESSION_ID" ] || SESSION_ID="unknown"
PROJECT_DIR="${CLAUDE_PROJECT_DIR:-$HOME/IWE}"
COUNT_DIR="$PROJECT_DIR/.claude/state"
COUNT_FILE="$COUNT_DIR/style-violations-count-$SESSION_ID"

# --- Текст ассистента ТЕКУЩЕГО хода ---
# Один ход = несколько JSONL-записей (text / tool_use / text). Берём все
# assistant text-блоки после последнего user-сообщения, склеиваем. Разбор —
# одним проходом на Python (надёжнее поэлементного shell + jq под set -e).
RESPONSE=$(TRANSCRIPT_PATH="$TRANSCRIPT_PATH" python3 <<'PY' 2>/dev/null || echo ""
import json, os
path = os.environ["TRANSCRIPT_PATH"]
rows = []
with open(path, encoding="utf-8") as f:
    for line in f:
        line = line.strip()
        if not line:
            continue
        try:
            rows.append(json.loads(line))
        except Exception:
            continue

def role_of(r):
    return r.get("type") or r.get("role") or ""

# индекс последнего user-сообщения; всё после — текущий ход
last_user = -1
for i, r in enumerate(rows):
    if role_of(r) == "user":
        last_user = i

out = []
for r in rows[last_user + 1:]:
    if role_of(r) != "assistant":
        continue
    content = r.get("message", {}).get("content", r.get("content", []))
    if isinstance(content, str):
        out.append(content)
    elif isinstance(content, list):
        for blk in content:
            if isinstance(blk, dict) and blk.get("type") == "text":
                out.append(blk.get("text", ""))
print("\n".join(out))
PY
)

if [ -z "$RESPONSE" ]; then exit 0; fi

LOG_FILE="${HOME}/.claude/logs/style-violations.log"
mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
TIMESTAMP=$(date +"%Y-%m-%d %H:%M:%S")
VIOLATIONS=""

# Знаменатель для частотной статистики (peer-session
# 2026-10-16-14-wp412-base5-mechanism, консенсус Kimi+Codex): лог нарушений
# сам по себе не говорит, стало ли меньше нарушений или просто меньше
# проверенных ходов. Одна строка на каждый реально проверенный ход
# (RESPONSE непустой, мы уже прошли ранний exit выше), отдельно от строк
# нарушений — не смешиваем формат.
# Обе записи ниже защищены `|| true` (code review этой же сессии, High):
# под `set -euo pipefail` неудачный mkdir/echo (диск полон, нет прав,
# read-only home) иначе прервал бы ВЕСЬ хук до проверки правил — нарушая
# жёсткий инвариант «хук всегда exit 0».
CHECKS_LOG="${HOME}/.claude/logs/style-checks-total.log"
mkdir -p "$(dirname "$CHECKS_LOG")" 2>/dev/null || true
echo "$TIMESTAMP | $AGENT" >> "$CHECKS_LOG" 2>/dev/null || true

# redact: обрезать до 100 символов, замаскировать токены (в т.ч. короткие
# провайдерские), заменить разделитель | чтобы не ломать парсер агрегатора.
# Обрезка — perl по символам, не `cut -c`: GNU cut считает байты и режет
# кириллическую букву пополам, строка журнала перестаёт быть UTF-8 и любой
# строгий читатель (`a14-acceptance.py replay`) падает (РП-388 Ф21, 30.10).
redact() {
  printf '%s' "$1" | tr '\n' ' ' | perl -CSD -pe 's/^(.{240}).*/$1/' \
    | sed -E 's/(gh[pousr]_|sk-|xox[baprs]-|AKIA)[A-Za-z0-9_-]+/<REDACTED>/g; s/[A-Za-z0-9_-]{32,}/<REDACTED>/g; s/[a-f0-9]{16,}/<REDACTED>/g; s/\|/¦/g'
}

log_violation() {
  local rule="$1" desc="$2" example="$3"
  VIOLATIONS="${VIOLATIONS}${rule} "
  echo "$TIMESTAMP | $AGENT | $rule | $desc | $(redact "$example")" >> "$LOG_FILE" 2>/dev/null || true
}

# --- A1: путь к файлу как подлежащее ---
# Осознанный узкий предел (РП-388 Ф15, 20.10, round-loop Kimi+Codex): правило
# ловит только одну синтаксическую форму (путь — первое слово строки перед
# глаголом), не весь класс «техническая плотность в прозе» — именно поэтому
# утечка 19.10 (путь как дополнение предлога «в», не подлежащее) не поймалась.
# Расширение через предлоги (в/на/из/к + путь/файл/скрипт + глагол) рассмотрено
# и отклонено: Kimi оценила, что обычная техническая фраза почти всегда так
# устроена («файл лежит в `...`», «пишем лог в `...`») — расширение дало бы
# запретительно высокий false-positive rate. Класс проблемы (объём/плотность
# технического текста целиком) закрывает A13 ниже, не это правило.
A1_MATCH=$(printf '%s\n' "$RESPONSE" | grep -E '^\s*`?[A-Za-z0-9_/.-]+\.(py|md|ts|sh|js|yaml|json)(:[0-9]+)?`?\s+(—|is|was|has|содержит|отвечает|обрабатывает|делает|создаёт|хранит|возвращает|пишет|читает)' | head -1 || true)
[ -n "$A1_MATCH" ] && log_violation "A1" "path-as-subject" "$A1_MATCH"

# --- A10: голые английские маркеры статуса ---
# exit 0 / status: done — детерминированы. PASS/FAIL ловим только в
# тест-контексте (рядом тест/smoke/проверка/G-гейт) — иначе ложный позитив
# на обычное слово («полный FAIL»).
# «SHA: <hex>» снят (РП-388 Ф36 шаг 3, 01.11, пир-сессия Claude+Grok
# 2026-11-01-12): номер коммита — адрес, пилоту он нужен; A10 в BLOCKABLE,
# поэтому исключение «кириллица в той же строке» не годилось — ответ
# «Залил правкой.» и строкой ниже «SHA: a1b2c3d» всё равно блокировался бы.
A10_MATCH=$(printf '%s\n' "$RESPONSE" | grep -E '(\bexit\s+0\b|status:\s*(done|success)|\bG[0-9]\s+(PASS|FAIL)\b|(smoke|тест[а-я]*|проверк[а-я]*)\s*:\s*(PASS|FAIL)\b|`(PASS|FAIL)`)' | head -1 || true)
# Вариант без пробела вида `close_exit=0` (РП-388 калибровка, 19.10, найден
# в реальном golden-set) — требует perl: `grep -E` не поддерживает lookahead,
# а он обязателен, чтобы не ловить `close_exit=0.5`/`exit:0.7` (Codex,
# peer-session 2026-10-19-11, второй найденный баг этой же фазы — первая
# версия с `\b` после `0` матчила дробную часть, т.к. `\b` стоит на границе
# цифра/точка независимо от того, что после точки). `some_exit0` (без
# разделителя `=`/`:`) и `_exit0.5` (тоже без разделителя) не матчатся —
# проверено отдельно от lookahead-случая.
if [ -z "$A10_MATCH" ]; then
  A10_MATCH=$(printf '%s\n' "$RESPONSE" | perl -ne 'print if /exit[=:]0(?!\.?[0-9])/' | head -1 || true)
fi
# Жирные вердикт-слова из словаря инструментов code-review (PASS/FAIL уже
# ловились только в тест-контексте выше; PLAUSIBLE/CONFIRMED — из схемы
# ReportFindings, новый источник того же класса маркера, найден на живом
# примере 20.10 с Mac: «**FAIL** (форматирование):», «**PLAUSIBLE** (...):»
# — оба жирным, без backtick и без слова «тест» рядом, старый паттерн их не
# видел). Codex (round 4) предложил требовать и закрывающий `**` сразу после
# слова — отклонено: проверка на реальном примере показала, что в живом
# тексте жирным помечена вся фраза («**FAIL (форматирование):**», закрывающий
# `**` после запятой/двоеточия, не сразу после слова) — с его паттерном фикстура
# стала бы ложным пропуском. Текущий `\b` после слова достаточен: не матчит
# слитные формы («FAILED», «CONFIRMEDLY»), остаточный риск на дефисных
# сращениях («FAIL-safe») — редкий случай, не наблюдался, не хеджируем заранее.
if [ -z "$A10_MATCH" ]; then
  A10_MATCH=$(printf '%s\n' "$RESPONSE" | grep -oE '\*\*(PASS|FAIL|PLAUSIBLE|CONFIRMED)\b' | head -1 || true)
fi
# Голое PASS/FAIL отдельным словом в прозе («всё PASS», «статус FAIL») — Ф18,
# живой отчёт пилота 22.10: прежние шаблоны требовали «тест:»/«smoke:» рядом.
# Код, backtick и цитаты («…»/"…") вырезаны; слово как предмет разговора
# («слово PASS», «термин FAIL») и дефисные сращения (FAIL-safe) не нарушение.
if [ -z "$A10_MATCH" ]; then
  A10_MATCH=$(printf '%s\n' "$RESPONSE" \
    | perl -CSD -Mutf8 -0777 -pe 's/```.*?```//gs; s/`[^`\n]*`//g; s/«[^»\n]*»//g; s/"[^"\n]*"//g' \
    | perl -CSD -Mutf8 -ne 's/(слов|термин|метк|маркер|надпис)[а-яё]*\s+\W?(PASS|FAIL)//gi; s/(PASS|FAIL)\W{0,3}(это\s+)?(слов|термин|метк|маркер|надпис)[а-яё]*//gi; if (/(?<![\p{L}\p{N}_-])(PASS|FAIL)(?![\p{L}\p{N}_-])/) { print "$1\n"; last }' \
    | head -1 || true)
fi
[ -n "$A10_MATCH" ] && log_violation "A10" "bare-english-marker" "$A10_MATCH"

# --- A2 (новое правило, РП-388 калибровка 19.10, WARN-ONLY — в BLOCKABLE не
# входит): непереведённый английский/программистский идентификатор. ---
# golden-set на 25 реальных ответах нашёл 3 случая непереведённого термина
# (`origin/main` дважды, `verification_class`) без единой сигнатуры в коде —
# правило из feedback_response_clarity_for_pilot.md (A2) было только в
# памяти, не в коде. Narrow-first: ловим только snake_case-идентификаторы
# (две+ части через `_`) ВНЕ backtick-кода — внутри backtick термин уже
# оформлен по конвенции (код/термин в скобках после русского описания —
# допустимо). `origin/main` (слеш, не подчёркивание) этим правилом НЕ
# покрыт — отдельный паттерн под git-ref не писал без доказанной
# необходимости (P13), это открытый хвост, не этот коммит. Зафиксирован как
# known_gap-фикстура `A2-OPEN-TAIL-01` в tests/fixtures (РП-388 Ф15, 20.10),
# чтобы хвост не потерялся молча между сессиями.
# `verification_class` из golden-set (sample 21) в реальном тексте был в
# backtick — правило его не ловит. Это подтверждает только исключение по
# backtick, не доказывает наличие русского пояснения рядом (Codex,
# peer-session 2026-10-19-11): backtick-термин как грамматическое
# подлежащее («`X` несёт...») без перевода — отдельный, не этот класс
# нарушения, никем не покрыт.
# Список исключений — пока пустой. Пополнять по будущим ложным
# срабатываниям, не выдумывать заранее — риск ложных позитивов на старте
# выше, чем у детерминированных правил, поэтому правило не blockable.
# `sed -E 's/`[^`]*`//g'` обрезает backtick-пары только В ПРЕДЕЛАХ ОДНОЙ
# СТРОКИ (sed обрабатывает вход построчно) — backtick-спан, открытый на одной
# строке ответа и закрытый на другой, не вырезался бы вообще, и snake_case
# внутри него ложно засчитывался как A2-нарушение (найдено Codex, round-loop
# 20.10). `perl -0777` читает весь `$RESPONSE` одной строкой (slurp), поэтому
# `[^`]*` в паттерне видит и вырезает спан независимо от переводов строк внутри.
# Скобки сразу после русского слова вырезаются ДО обратных кавычек (РП-388 Ф36
# шаг 3, 01.11, пир-сессия Claude+Grok 2026-11-01-12): «ошибка разбора
# (code_paths)» — разрешённая форма A2 «русское объяснение, имя в скобках», а
# прежний поиск давал на ней предупреждение.
A2_BODY=$(printf '%s' "$RESPONSE" | perl -CSD -0777 -pe 's/(\p{Cyrillic}[\p{Cyrillic}-]*\s*)\([^()\n]*\)/$1/g; s/`[^`]*`//g')
A2_MATCH=$(printf '%s\n' "$A2_BODY" | grep -oE '\b[a-z][a-z0-9]*_[a-z0-9_]+\b' | head -1 || true)
[ -n "$A2_MATCH" ] && echo "$TIMESTAMP | $AGENT | A2 | untranslated-term | $(redact "$A2_MATCH")" >> "$LOG_FILE" 2>/dev/null || true

# A2 второй признак: CamelCase/PascalCase составное слово вне backtick-кода
# (пилот, живой пример 20.10: «CommonMark», «FileNotFoundError» в чате с Клодом
# на Mac — snake_case-паттерн выше их не ловит, это другая форма того же
# нарушения). Список исключений — ТОЛЬКО три имени, явно названных допустимыми
# в базовом своде стиля (feedback_response_clarity_for_pilot.md): NixOS,
# PostgreSQL, Aisystant. Не расширять списком на глаз (GitHub/GitLab/iPhone и
# т.п.) без реального ложного срабатывания — тот же принцип узкого старта,
# что уже применён к snake_case-ветке выше (P13: не хеджировать воображаемым
# риском).
# Расширено 22.10 (РП-388 Ф16 п.3, живой журнал за 2 дня после доставки): из 25
# срабатываний 21 — имена собственные (OpenRouter 10, GitHub 7, OpenAI, macOS,
# LiteLLM, логин пилота), а база стиля имена собственные явно разрешает.
# Добавлены ровно встреченные имена; жаргон (OwnerIntegrity, SoT) по-прежнему ловится.
# `\b` в grep -E/ugrep ненадёжен на границе с кириллицей без пробела (тот же
# класс бага, что уже чинили сегодня в hex-детекторе A7.1) — проверено живьём:
# `тутCommonMark` (кириллица впритык, без пробела) не матчился вообще.
# perl-lookaround на классах [[:alnum:]_] границу видит независимо от того,
# какой алфавит стоит по другую сторону.
# Расширено 22.10 (РП-605/РП-388 сверка Ф16, тот же день, несколько часов
# позже): «ChatGPT» дало 4 срабатывания уже ПОСЛЕ прошлой правки этого же дня —
# тот же класс (имя собственное), тот же принцип узкого старта (только
# встреченное имя, не упреждающий список брендов).
A2_CAMEL_EXCEPT='NixOS|PostgreSQL|Aisystant|OpenRouter|GitHub|OpenAI|macOS|LiteLLM|TserenTserenov|ChatGPT'
A2_CAMEL_MATCH=$(printf '%s\n' "$A2_BODY" | perl -ne 'while (/(?<![[:alnum:]_])([A-Za-z]*[a-z][A-Z][A-Za-z]*)(?![[:alnum:]_])/g){print "$1\n"}' | grep -vE "^(${A2_CAMEL_EXCEPT})\$" | head -1 || true)
[ -n "$A2_CAMEL_MATCH" ] && echo "$TIMESTAMP | $AGENT | A2 | untranslated-term-camelcase | $(redact "$A2_CAMEL_MATCH")" >> "$LOG_FILE" 2>/dev/null || true

# --- A8: журнал процесса в начале строки ответа ---
# Проверяем начало КАЖДОЙ строки склейки: один ход = несколько text-блоков,
# каждый начинается с новой строки; промежуточное «Проверяю…» перед tool-call
# попадёт в начало своей строки (кейс, важный по консенсусу с Kimi).
A8_MATCH=$(printf '%s\n' "$RESPONSE" | grep -iE '^(Reading|Checking|Looking|Searching|Let me|Сейчас (посмотрю|проверю|прочитаю)|Читаю|Проверяю|Ищу|Смотрю)' | head -1 || true)
[ -n "$A8_MATCH" ] && log_violation "A8" "process-journal" "$A8_MATCH"

# --- BASE5: больше одного длинного тире в абзаце (базовое правило стиля #5) ---
# С 21.12.2026 (решение пилота «смягчить», РП-388 Ф43) правило 5 разрешает тире по
# правилам языка, но редко: не больше одного на абзац. Прежняя проверка ловила любое
# тире вне «— это» построчно; теперь считаем тире в абзаце. Абзацем считается блок
# между пустыми строками, а пункт списка отдельным абзацем (у каждого пункта своя
# мысль). Не считаются: ограждённый код, код в обратных кавычках, цитаты в «», строки
# таблиц (там «—» часто значит пустую ячейку). Только запись в журнал, в BLOCKABLE не
# входит; подсказку агенту даёт только дефис вместо тире (BASE5H ниже).
BASE5_MATCH=$(printf '%s\n' "$RESPONSE" | perl -CSD -Mutf8 -0777 -ne '
  s/^[ \t]*```.*?^[ \t]*```[^\n]*$//gms;
  s/^[ \t]*\|.*$//gm;
  for my $para (split /\n[ \t]*\n|\n(?=[ \t]*(?:[-*+]|\d+[.)])[ \t])/) {
    (my $text = $para) =~ s/`[^`]*`//g;
    1 while $text =~ s/«[^«»]*»//g;
    my $dashes = () = $text =~ /—/g;
    next if $dashes < 2;
    (my $shown = $para) =~ s/\s+/ /g;
    print substr($shown, 0, 300);
    exit;
  }
' 2>/dev/null || true)
[ -n "$BASE5_MATCH" ] && log_violation "BASE5" "em-dash-more-than-one-per-paragraph" "$BASE5_MATCH"

# --- BASE5H: дефис с пробелами вместо тире (базовое правило стиля #5, РП-388 Ф43) ---
# До 21.12.2026 правило 5 само велело заменять тире дефисом с пробелами; теперь дефис
# вместо тире не ставят, а BASE5 видит только длинное тире. Построчно. Не считаются:
# маркер пункта списка в начале строки, код в обратных кавычках и внутри ограждённого
# блока, строки таблиц (« - » там бывает пустой ячейкой), цитаты в «» (слова пилота,
# пример ошибки из правила; цитата заменяется знаком-заглушкой, чтобы дефис сразу после
# неё оставался виден) и дефис между цифрами (диапазон, арифметика). Пишется в журнал и
# даёт подсказку к следующему ходу (ниже, у подсказок строки «Дальше»); в BLOCKABLE не входит.
BASE5H_MATCH=$(printf '%s\n' "$RESPONSE" | perl -CSD -Mutf8 -ne '
  BEGIN { $fence = 0 }
  if (/^\s*```/) { $fence = !$fence; next }
  next if $fence || /^\s*\|/;
  (my $line = $_) =~ s/^\s*(?:[-*+]|\d+[.)])\s+//;
  $line =~ s/`[^`]*`//g;
  1 while $line =~ s/«[^«»]*»/\x{FFFC}/g;
  while ($line =~ /(?<=(\S)) - (?=(\S))/g) {
    # Copy first: a successful $1 =~ /\d/ resets $2.
    my ($left, $right) = ($1, $2);
    next if $left =~ /\d/ && $right =~ /\d/;
    print; exit;
  }
' 2>/dev/null || true)
[ -n "$BASE5H_MATCH" ] && log_violation "BASE5H" "spaced-hyphen-as-dash" "$BASE5H_MATCH"

# --- A14: part-whole wording applied to a non-system (base style rule 8) ---
# Three shapes, whole reply at once (-0777), text in «…» and `…` stripped first
# so quoted anti-examples do not fire:
#   (1) composition list — a header announcing parts ("состоит из …:", "в ней
#       есть:", "компонентов:") followed by list items whose head names a
#       non-system kind (memory, rules, prompt, card…). The live acceptance run
#       (РП-388 Ф21, 23.10) showed every real violation took this shape, which
#       the per-sentence check could not see across lines.
#   (2) per sentence: a part-whole marker with a non-system kind at most three
#       words away; negated markers ("не входит", "не часть") are removed
#       first — both false positives of that run were negations — and so are
#       system heads with a non-system complement ("сервер памяти"). Parts of a
#       description or document ("ответ делится на две части", "протокол
#       состоит из шагов") fire too: pilot decision 23.10, part-whole is for
#       systems only.
#   (3) "X — это Y" naming a description as a type of a non-description.
#   (4) a non-system called a system ("проект как систему", "процесс — это система",
#       "назвал проект системой"); pilot decision 24.10: project, process, method, life and
#       any activity are not systems (registry rule 6).
# Every stem has a left word boundary ($b): without it "работ" matched inside
# "Обработчик" and "план" inside "Планировщик".
# Warn-only: regex cannot settle ontology, the log feeds calibration.
# Concept lists come from the registry copy (lib/concept-kinds.tsv, generated from
# PACK-digital-platform concept-kinds-registry.yaml): systems vs non-systems. Collections
# never trigger A14. Ambiguous words never BLOCK (FPF C.3.2: "unknown" is not a verdict):
# a part-whole sentence with one is logged as A14_AMBIGUOUS, a warn-only signal that feeds
# registry calibration. No copy -> the built-in lists in the perl block below (fail-open).
A14_TSV="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/concept-kinds.tsv"
A14_NONSYS=""; A14_SYS=""; A14_AMBIG=""; A14_PARTOK=""
if [ -r "$A14_TSV" ]; then
  A14_NONSYS=$(awk -F'\t' '!/^#/ && NF==2 && $1!="system" && $1!="ambiguous" && $1!="collection" {print $2}' "$A14_TSV" | paste -sd'|' -)
  A14_SYS=$(awk -F'\t' '!/^#/ && NF==2 && $1=="system" {print $2}' "$A14_TSV" | paste -sd'|' -)
  A14_AMBIG=$(awk -F'\t' '!/^#/ && NF==2 && $1=="ambiguous" {print $2}' "$A14_TSV" | paste -sd'|' -)
  # a method, a work and an activity have parts of their own (pilot decision 01.11, РП-388 Ф38; FPF A.14:
  # sub-methods, parts of work): "метод состоит из шагов", "работа делится на два этапа" are not A14
  A14_PARTOK=$(awk -F'\t' '!/^#/ && NF==2 && ($1=="method" || $1=="work" || $1=="activity") {print $2}' "$A14_TSV" | paste -sd'|' -)
fi
export A14_NONSYS A14_SYS A14_AMBIG A14_PARTOK
A14_MATCH=$(printf '%s\n' "$RESPONSE" | perl -0777 -CSD -Mutf8 -ne '
  s/«[^»]*»//g; s/`[^`]*`//g;
  my $b = qr/(?<![а-яёА-ЯЁ])/;
  # agent nouns built on a description stem are systems: Планировщик, Процессор
  my $notagent = qr/(?![а-яё]*(щик|чик|тель|тор|ор)(?![а-яё]))/i;
  my $nonsys_src = $ENV{A14_NONSYS} || "инструкци|промпт|метод|процесс|описани|документ|состояни|характеристик|управлени[ея]\\s+выполнени|контекст|памят|правил|ритуал|протокол|знани|карточк|запис|файл|репозитори|ответ|план|скилл";
  my $sys_src = $ENV{A14_SYS} || "модул|клиент|сервер|сервис|исполнител|хранилищ|баз[аеыу]";
  # %ENV holds raw bytes; decode so the Cyrillic stems match the decoded reply text
  utf8::decode($nonsys_src) if $ENV{A14_NONSYS};
  utf8::decode($sys_src) if $ENV{A14_SYS};
  my $amb_src = $ENV{A14_AMBIG} || ""; utf8::decode($amb_src);
  my $nonsys = qr/$b($nonsys_src)/i;
  my $syshead = qr/$b($sys_src)\S*/i;
  my $part = qr/$b(входи[тл]|входят|входить|состо[ия]т\s+из|в\s+состав(?![а-яё])|включа(ет|ют)(?![а-яё])|(является|являются|будет|быть)\s+частью|част(ью|ь|и)\s+(агента|системы|программы))/i;
  my $end = qr/[а-яё]{0,3}(?![а-яё])/i;
  my $nonsys_s = qr/$b($nonsys_src)$notagent$end/i;
  # longer endings ("документации", "инструкциями"): used only inside the list after "состоит из / включает"
  my $nonsys_l = qr/$b($nonsys_src)$notagent[а-яё]{0,6}(?![а-яё])/i;
  my $ambw = $amb_src ? qr/$b($amb_src)$notagent$end/i : undef;
  # a window of up to three words never crosses a comma or semicolon (clause boundary)
  my $win = qr/(?:\s+[^\s,;]+){0,3}?/;
  # first real hit wins and is printed at once; an ambiguous-head hit is only held back and
  # printed (prefixed AMBIG) by END when no real hit exists
  our ($REAL, $AMB) = (0, "");
  sub hit { $REAL = 1; print $_[0]; exit }
  # subject is a method / work / activity word and the part word is a step, a stage or a bare "часть":
  # its own parts, not a system part (a description or a document keeps the ban)
  our $PARTOK = $ENV{A14_PARTOK} ? do { my $p = $ENV{A14_PARTOK}; utf8::decode($p); qr/$b($p)/i } : undef;
  sub part_ok { my ($subj, $pw) = @_; return ($PARTOK && $subj =~ $PARTOK && $pw =~ /^(част|этап|шаг)/i) ? 1 : 0 }
  my @lines = split /\n/;
  for my $i (0 .. $#lines) {
    my $h = $lines[$i];
    # a composition header is either a line ending in ":" that names parts (компоненты,
    # элементы, слои, состав) or a line with an explicit part verb anywhere, whatever its end:
    # answer 2 of the 30.10 run opened with "состоит из следующего." and a full stop, then a
    # blank line and bold numbered headings — the old "ends with :" test let it through.
    my $hdr_verb = $h =~ /$b(состо[ия]т\s+из|входят|включа(ет|ют)(?![а-яё])|в\s+(ней|нём|него|неё)\s+(есть|работают|собран\S*)|соединены|к\s+(нему|ней)\s+добавлен)/i;
    my $hdr_noun = $h =~ /:\s*\**\s*$/
      && $h =~ /$b(компонент|элемент|сло[яёе]в?(?![а-яё])|состав(?![а-яё])|составн\S*\s+част)/i;
    # a verb-only header introduces a list only when the line ends with ":" or is a short intro line (<=120 chars: "состоит из следующего.") (РП-388 Ф32,
    # 24.11: 17 of 17 B1 hits in the 57-row sample were a verb inside a long paragraph line and an
    # unrelated list item right after it, all false on full texts)
    $hdr_verb = 0 if $hdr_verb && $h !~ /:\s*\**\s*$/ && length($h) > 120;
    next unless $hdr_verb || $hdr_noun;
    next if $h =~ /(^|\s)не\s+(входи|входя|явля|состо)/i;
    # a header whose SUBJECT (first word) is a description/method ("Промпт ... несколько слоёв:")
    # introduces the content parts of that description (ConstituentOf), not system parts;
    # a non-system word elsewhere in the header ("... со своим состоянием ...") does not count
    next if $h =~ /^\W*$nonsys/;
    for my $j ($i + 1 .. $#lines) {
      my $it = $lines[$j];
      next if $it =~ /^\s*$/;
      last unless $it =~ /^\s*([-*]|\d+[.)]|\*\*\d+[.)])\s*/;
      # an item that corrects the claim ("протоколы, правила — не «входят», а применяются": the quoted word is
      # stripped above, so it reads "не , а") is the right form by rule 8, not a listed part
      next if $it =~ /(?:^|\s)не\s(?:[^.]*?,\s*)?а\s/;
      my $head = $it =~ /\*\*([^*]+)\*\*/ ? $1 : ($it =~ /^\s*(?:[-*]|\d+[.)])\s*([^—:,(]+)/ ? $1 : "");
      # head noun is the first word: "Модуль памяти" is a system or an ambiguous head (decided
      # by the sentence, not by the word), "Правила пилота" is a plain non-system
      next if $head =~ /^\s*$syshead/;
      # cut an ambiguous head with its one complement word ("Модуль памяти"): what is left decides;
      # "Контекст и память" keeps "память" and still counts
      (my $rest = $head) =~ s/^\s*$ambw\s+\S+// if $ambw;
      $rest = $head unless defined $rest;
      # the head phrase ends at the first preposition: "знакомство с целями" lists an activity,
      # "целями" is its complement (Kimi 12; regressed when the registry copy gained "цель", 04.11)
      $rest =~ s/\s(?:с|со|от|к|ко|для|по|в|во|на|из|о|об|у|за|при|без|через|между|над|под|про)\s.*//si;
      # word-end bounded: the bare stem "ответ" matched "ответственности" (Kimi 12, 31.10)
      # only the first three words of the item head count: the head noun leads, "переход ... к самостоятельной работе"
      # names a step, the trailing "работе" is not the thing listed (Kimi 12, pilot verdict: clean)
      (my $lead = $rest) =~ s/^\s*(\S+(?:\s+\S+){0,2}).*/$1/s;
      if ($lead =~ $nonsys_l) { $h =~ s/\s+$//; hit("$h $it") }
    }
  }
  s/\*\*//g;
  # parts named after "из": "состоит из N частей", "делится на части" and the bare
  # "протокол из двух частей" (answer 9 of the 30.10 run) — rule 8: «не "протокол состоит из
  # шагов", а "протокол описывает шаги"»; the same for method, document and work.
  # noun endings only: the bare stem let "разделить" pass for "раздел" (РП-388 Ф31, 15.12, hit 68)
  my $parts = qr/(част(?:ь|и|ью|ей|ям|ями|ях)?|раздел(?:а|е|ы|у|ов|ам|ами|ах)?|этап(?:а|е|ы|у|ов|ам|ами|ах)?|шаг(?:а|е|и|у|ов|ам|ами|ах)?|компонент(?:а|е|ы|у|ов|ам|ами|ах)?|элемент(?:а|е|ы|у|ов|ам|ами|ах)?)(?![а-яё])/i;
  # A14_STATE_STORED (warn-only, never BLOCKABLE; РП-388 Ф21, 30.10): a state said to lie, be
  # stored or recorded "in" a place. By rule 8 the state is the system itself at a moment; what
  # lies in memory or a journal is the description of the state. "в обработке / в статусе /
  # в норме" after the verb name a stage, not a place (counterexamples from Kimi) — excluded.
  # Measured by journal until 06.11; more than 20 % false hits -> drop the rule, not the log.
  our $ST = "";
  # a dash between head and predicate: em/en dash with any spacing, or a hyphen only after a
  # space — "бизнес-профиль", "мини-набора" are single words, not "X — набор" (cold review, 30.10)
  my $dash = qr/(?:\s*[—–]|\s+-)/;
  # "описание/запись/снимок состояния хранится в …" is the very form rule 8 prescribes: the
  # subject is the description, not the state — it must not feed the warn journal
  my $state_desc = qr/$b(описани|запис|снимк|снимок|слепок|значени|данн|сведени|информаци|отч[её]т)\S*\s+(об?\s+)?состояни/i;
  my $stored = qr/$b(состояни)\S*(\s+[а-яё-]+){0,2}\s+(лежит|лежат|хранится|хранятся|хранят|находится|находятся|записан[оаы]?|сохран[её]н[оаы]?|сохраняется)\s+в\s+(?!(обработк|ожидани|процесс|работ|разработк|стади|фаз|режим|норм|поряд|статус))/i;
  for my $s (split /(?<=[.!?;:])\s+|\n+/) {
    # (4) "в состав системы не входят": the negation sits after the part phrase (cut before the generic "не входят" strip)
    (my $t = $s) =~ s/$b(?:в\s+состав\S*(?:\s+\S+){0,2}?\s+не\s+входя\S*)//gi;
    $t =~ s/(^|\s)не\s+(входи\S*|входя\S*|состо\S*\s+из|явля\S*\s+частью|част\S*)(\s+в\s+состав\S*)?/$1/gi;
    # РП-388 Ф32 (pilot decision 24.11): membership in a list, plan or stage of work is not a part-whole
    # claim about a system. Cut the verb, so the rest of the sentence is still judged.
    # (1) a collection noun and its entry: "список фаз включает Ф1", "сборка включает правку", "критерий включает отметку"
    $t =~ s/$b((?:список|перечен|набор|сборк|критери|словар|реестр|план|таблиц|снимок|снимк)\S*(?:\s+[^\s,;]+){0,4}?)\s+(?:включа(?:ет|ют)|входи[тл]\S*|входят)(?![а-яё])/$1/gi;
    # (2) "входит в список / план / работу / закрытие": membership in a list or a stage of work
    $t =~ s/$b(?:входи[тл]\S*|входят|входить)(?:\s+ли)?(?:\s+[а-яё]+)?\s+(?:в|во)\s+(?:список|перечен|словар|план|набор|реестр|работ|закрыти|обязанност|очеред)\S*//gi;
    # (2b) the motion verb "входить" after an infinitive-style lead: "зовёт входить в сервер" means to log in
    $t =~ s/$b(?:зов[её]т|звать|нужно|надо|можно|чтобы|просит|просить)\s+входить\S*//gi;
    # (3) a clipped relative clause from the journal: "известно, которое включает ожидание"
    $t =~ s/$b(?:которы\S*|котор\S+)\s+включа(?:ет|ют)(?![а-яё])//gi;
    # РП-388 Ф31 (pilot decision 15.12, blind marking of 69 live hits by two graders): five more
    # shapes that are not a part-whole claim. Cut before $t0, so the ambiguity warning skips them too.
    # A system word nearby keeps the verb: "Система включает протоколы", "ядро платформы", "он включает память".
    my $sysword = qr/(?:$syshead|$b(?:систем|платформ|экзокортекс|агент|iwe)\S*|$b(?:он|она|оно|они)(?![а-яё]))/i;
    # (5) "входят в расчёт / регулярность / четыре места" means "are counted in"; the measure word follows
    # "в" with at most two modifiers, words before "в" only after "ли" ("входят ли открытие и закрытие дня в …")
    $t =~ s/$b(?:входи[тл]\S*|входят|входить)(?:\s+ли(?:\s+[^\s,;]+){0,5}?)?\s+(?:в|во)\s+(?:[^\s,;]+\s+){0,2}?(?:расч[её]т|подсч[её]т|сч[её]т|оценк|метрик|формул|регулярност|сери[ияюй]|мест[аео]?(?![а-яё]))\S*//gi;
    $t =~ s/$b(?:в|во)\s+(?:расч[её]т|подсч[её]т)\S*(?:\s+[^\s,;]+){0,2}?\s+(?:входи[тл]\S*|входят)//gi;
    # (6) a bare "включает/включают" is a content verb ("правило включает проверку", "вариант включает два
    # исхода"). It stays a part verb with a system word within six words before it ("IWE включает
    # протоколы", "Агент, как мы решили, включает память"), with parts right after it ("ответ включает две
    # части": rule 8 bans parts of a description) and as "включает в себя"
    $t =~ s{((?:\S+\s+){0,6}?)(включа(?:ет|ют)(?![а-яё])(?!\s+в\s+себя)(?!(?:\s+[^\s,;]+)?\s+$parts))}{ my ($pre, $v) = ($1, $2); $pre =~ $sysword ? "$pre$v" : $pre }gie;
    # (7) membership in a release, core, ritual, criterion, access or a version number: "входит в 0.43",
    # "входит в состав 0.43.2", "входят в ядро каталога", "входит в Ритуал"; "входит в базу" is logging in.
    # A system word right after the container keeps the verb: "входят в ядро платформы", "в сборку агента".
    $t =~ s/$b(?:входи[тл]\S*|входят|входить)(?:\s+(?:ли|уже|только|тоже|также|обязательно|действительно|прямо))*\s+(?:в|во)\s+(?:(?:этот|эту|это|эти|тот|ту|то|те|свой|свою|своё|свои|общ\S*|личн\S*|критическ\S*)\s+)?(?:состав\S*\s+)?(?:ядр|выпуск|верси|сборк|релиз|ритуал|доступ|подготовк|критери|пут[ьи](?![а-яё])|баз|\d[\d.]*(?![а-яё]))\S*+(?!\s+$sysword)//gi;
    # (8) "сюда входит путаница …" (a topic, not a whole), a list item opening with "Входит", a container
    # stripped as code (`…`) and "входит только после прогона" (a time, not a whole). "Сюда входят нулевые
    # принципы" stays a violation (pilot verdict, Ф21): a non-system word in the next two words keeps the verb.
    $t =~ s/$b(?:сюда|туда)\s+(?:же\s+)?(?:входи[тл]\S*|входят)(?!(?:\s+[^\s,;]+)?\s+$nonsys_s)//gi;
    $t =~ s/^\s*(?:[-*]|\d+[.)])\s*(?:входи[тл]\S*|входят)(?![а-яё])//i;
    $t =~ s/$b(?:входи[тл]\S*|входят)\s+(?:в|во)(?=\s*(?:[(),.;:]|$))//gi;
    $t =~ s/$b(?:входи[тл]\S*|входят)\s+только\s+(?:после|когда)(?![а-яё])//gi;
    my $t0 = $t;  # before heads are cut: the ambiguity warning must still see them
    # the verb "записан/записано/записывать" is not the noun "запись" (РП-388 Ф32: "записано в реестре как система")
    $t =~ s/$b(записан\S*|записыва\S*|записа[лтв]\S*)//gi;
    # a part verb right after a system head stays visible: "в IWE входят протоколы" is a violation,
    # "в IWE входят только агенты" is not (IWE is a system by the pilot decision of 31.10)
    $t =~ s/$syshead\s+(?!$part)\S+//g;
    # "модуль памяти": an ambiguous head with its complement is not a verdict, but the link verb
    # after it ("отчёт входит") must stay visible
    $t =~ s/$ambw\s+(?!$part)\S+//g if $ambw;
    # own parts of a method / work / activity ("метод состоит из шагов", "работа делится на два этапа"):
    # cut that phrase before the generic checks, so the rest of the sentence is still judged
    for my $own_re (qr/(?<subj>$nonsys_s)$win\s+(?:состо[ия]т\s+из|дел[ия]тся\s+на)\s+(?:\S+\s+)?(?<pw>$parts)/i,
                    qr/(?<subj>$nonsys_s)\s+из\s+(?:\S+\s+){0,2}(?<pw>$parts)/i) {
      if ($t =~ $own_re) { my ($m, $subj, $pw) = ($&, $+{subj}, $+{pw}); $t =~ s/\Q$m\E// if part_ok($subj, $pw) }
    }
    if ($t =~ /$nonsys_s$win\s+$part/ || $t =~ /$part$win\s+$nonsys_s/) {
      hit($s)
    }
    # a list after "состоит из / включает": any non-system item in the same clause chain (a stop word, ";" or "." ends it)
    if ($t =~ /$b(состо[ия]т\s+из|включа(ет|ют)(\s+в\s+себя)?)(?:\s+(?!(?:а|но|что|который|которая|которые|чтобы|если)(?![а-яё]))[^\s;.]+){0,9}?\s+$nonsys_l/i) {
      hit($s)
    }
    if ($t =~ /$nonsys_s$win\s+(состо[ия]т\s+из|дел[ия]тся\s+на)\s+(\S+\s+)?$parts/i
        || $t =~ /$nonsys_s\s+из\s+(\S+\s+){0,2}$parts/i) {
      hit($s)
    }
    if (!$AMB && $ambw
        && ($t0 =~ /$ambw$win\s+$part/ || $t0 =~ /$part$win\s+$ambw/
            || $t0 =~ /$ambw$win\s+(состо[ия]т\s+из|дел[ия]тся\s+на)\s+(\S+\s+)?$parts/i
            || $t0 =~ /$ambw\s+из\s+(\S+\s+){0,2}$parts/i)) {
      $AMB = $s
    }
    # (4) a non-system called a system ("проект как систему", "процесс — это система",
    # "назвал проект системой", "состояние заказа — это система"): only the system kind is a
    # system (pilot decision 24.10, registry rule 6). Up to two dependent words may stand
    # between the head and the dash.
    # A negation anywhere in the sentence ("нельзя назвать", "не стоит называть",
    # "как система не рассматривается") says the opposite, so the check is skipped.
    # The bare "состояние — это (сама) система" is the correct form by rule 8 (the state IS the
    # system at a moment) — false positive of the 30.10 run, answer 6; with a dependent word
    # before the dash ("состояние здоровья — это система") it still fires.
    my $n = $t;
    # a place after a preposition is not the thing called a system: "записано в реестре как система",
    # "в паке как система не выведен" (РП-388 Ф32, lines 14-16 of the 57-row sample)
    $n =~ s/$b(в|во|на|из|по)\s+\S+(\s+\S+)?(?=\s+как\s+систем)//gi;
    $n = "" if $n =~ /$b(нельзя|не\s+(стоит|надо|нужно|следует|можно|как|явля\S*|назыв\S*|назва\S*|счита\S*|рассматрива\S*))/i;
    # cut the phrase, not the sentence: "состояние — это система, а процесс — это система" must
    # still fire on its second half (cold review, 30.10)
    $n =~ s/$b(состояни[еяюи]?)\s*[-—–]\s*это\s+(сама\s+)?систем\S*//gi;
    if ($n =~ /$nonsys_s$win\s+(как\s+систем\S*|явля\S+\s+систем\S*|назва\S+\s+систем\S*|назыв\S+\s+систем\S*)/
        || $n =~ /$nonsys_s(\s+[а-яё-]+){0,2}$dash\s*это\s+систем/i
        || $n =~ /$b(назва\S*|назыв\S*|счита\S*|рассматрива\S*)\s+$nonsys_s$win\s+систем/i) {
      hit($s)
    }
    # "X - это Y" assigns a type; "state is a set of values" names a description, not a type.
    # "это" is optional and up to two dependent words may follow the head: answer 5 of the
    # 30.10 run wrote "Полное состояние человека — набор значений по всем типам". Checked on
    # $t0: the system-head cut above would take "человека —" (человек is a system) and the dash
    # with it.
    # "описание состояния — это набор значений" is the form rule 8 prescribes: cut the description phrase
    # before the type check (false positive of the 31.10 acceptance run, answer 6; both graders: clean)
    (my $t1 = $t0) =~ s/$state_desc\S*//g;
    if ($t1 =~ /$b(состояни|систем|агент|метод(?!ов)|работ)\S*(\s+[а-яё-]+){0,4}$dash\s*(это\s+)?(набор|совокупност|множеств|комплекс|сочетани|список|профиль)/i
        # "агент" must be the head: "промпт агента — это инструкция" is the right form (Kimi 10, 31.10), so
        # a letter and a space before it (a possessor noun) rules the rule out
        || $t1 =~ /(?<![а-яё]\s)$b(агент)\S*(\s+[а-яё-]+){0,2}$dash\s*(это\s+)?(модел|промпт|инструкци)/i
        || $t =~ /$b(метод)\S*\s+[-—–]\s+это\s+(описани|документ|текст|файл|инструкци)/i
        || $t =~ /$b(протокол|инструкци|описани|документ|файл)\S*\s+[-—–]\s+это\s+метод/i) {
      hit($s)
    }
    # checked on $t0: "состояние агента лежит в" would lose "агента лежит" to the system-head cut
    $ST = $s if !$ST && $t0 =~ $stored && $t0 !~ $state_desc;
  }
  END {
    print "AMBIG\t$AMB\n" if $AMB && !$REAL;
    print "STATE\t$ST\n" if $ST && !$REAL;
  }
' 2>/dev/null || true)
# One line per signal; a real hit is alone (perl exits on it), the warn-only signals may come
# together. `done < <(...)` keeps the loop in this shell: log_violation appends to VIOLATIONS,
# which the BLOCKABLE check below reads, so a pipe-subshell would lose it.
if [ -n "$A14_MATCH" ]; then
  while IFS= read -r A14_LINE; do
    [ -n "$A14_LINE" ] || continue
    case "$A14_LINE" in
      AMBIG$'\t'*) log_violation "A14_AMBIGUOUS" "ambiguous-head-in-part-whole" "${A14_LINE#AMBIG$'\t'}" ;;
      STATE$'\t'*) log_violation "A14_STATE_STORED" "state-said-to-lie-in-a-place" "${A14_LINE#STATE$'\t'}" ;;
      *) log_violation "A14" "non-system-as-part" "$A14_LINE" ;;
    esac
  done < <(printf '%s\n' "$A14_MATCH")
fi

# --- B1 (поведение): просит пилота «сделать вручную / дать доступ» до проверки ---
# Ось ПОВЕДЕНИЯ, не стиля: ловит фразы-маркеры, когда агент перекладывает
# действие на пилота вместо вызова доступного инструмента (MCP/Bash). Счётчик
# рецидивов постфактум — НЕ блокирует (см. шапку, WP-5 фаза 2026-06-10).
# Альтернатива авторизации сужена до ОБРАЩЕНИЯ к пилоту (повелит. + 2-е лицо):
# generic «требуется авторизация в X» — техническое описание, не перекладывание,
# в этом репо частое (Kratos/Ory/JWT) → ложные срабатывания (cold-review 13 июня).
B1_MATCH=$(printf '%s\n' "$RESPONSE" | grep -iE '(нужно сделать (это )?вручную|сделай(те)? (это )?вручную|да(й|йте)( мне| тебе)? доступ к |да(й|йте)( мне| тебе)? права на |авторизуйся в|пройди(те)? авторизаци|тебе (надо|нужно) (авторизова|войти)|ты можешь зайти в .* и (сделай|сделать|нажми|нажать)|это нужно сделать через (UI|интерфейс|админ))' | head -1 || true)
[ -n "$B1_MATCH" ] && log_violation "B1" "asks-pilot-before-checking-tools" "$B1_MATCH"

# --- A12_UNSOLICITED_CLOSE_CANDIDATE (WP-561, 29.09.2026): непрошеное предложение закрыть сессию ---
# Кандидат, не факт: warn-only (в BLOCKABLE не входит). Условия и матрица примеров —
# a12-unsolicited-close.py и tests/test-a12-unsolicited-close.sh. Сбой детектора
# не ломает ход: пустой вывод = нет сигнала.
A12_CLOSE_MATCH=$(python3 "$(dirname "${BASH_SOURCE[0]}")/a12-unsolicited-close.py" "$TRANSCRIPT_PATH" 2>/dev/null || true)
# Пишем строку лога напрямую, не через log_violation: кандидат не нарушение, он не должен
# наращивать счётчик сессии и «3+ нарушений». Хвост строки, а не голова: триггер обычно в конце.
[ -n "$A12_CLOSE_MATCH" ] && echo "$TIMESTAMP | $AGENT | A12_UNSOLICITED_CLOSE_CANDIDATE | close-proposed-without-pilot-intent | $(redact "${A12_CLOSE_MATCH: -100}")" >> "$LOG_FILE" 2>/dev/null || true
# Claude Code also gets it as a next-turn remark (WP-605, 25.11.2026): pack rule 6.5 now
# forbids offering to close or putting publication of requested work on the pilot, and a
# journal nobody reads did not change behaviour (85 candidates in the week 18-25.11).
if [ -n "$A12_CLOSE_MATCH" ] && [ "$AGENT" = "claude-code" ] && [ "${IWE_STYLE_DEFER_REMARK:-1}" != "0" ]; then
  # shellcheck source=lib/next-turn-remark.sh
  . "$(dirname "${BASH_SOURCE[0]}")/lib/next-turn-remark.sh" 2>/dev/null \
    && next_turn_remark_add "$COUNT_DIR" "$SESSION_ID" "Похоже, прошлая строка «Дальше:» просила пилота закрыть сессию или залить, хотя он об этом не просил (пак, правила 6.4-6.5); если это не так, не обращай внимания. Пилоту об этом не пиши. Пока в поручении этой беседы есть доступный шаг, делай его; закрытие не предлагай." \
    || true
fi

# --- A12_NEXT_MISSING / A12_NEXT_EMPTY_CONTENT (РП-605 Ф1/Ф5/Ф6) ---
# Наличие и непустота строки «Дальше:» (A12, пак правило 6) — не её ясность
# (двусмысленность проверяется выборочным чтением, не лексиконом; сигнал
# «нет обращения к пилоту» снят в Ф6, 23.10.2026) и не истинность (РП-603).
# Warn-only, в BLOCKABLE не входят: a12-next-block.py печатает ровно десять
# строк (пусто = нет сигнала), не ломает ход при сбое. Третья строка —
# A12_NEXT_UNNAMED_LAUNCHER: «следующая сессия ...» без названного запускающего
# (РП-605 Ф6, 30.10.2026, разрешение пилота). Четвёртая — A12_NEXT_PLACE_THIS_CHAT:
# «где» названо для этого же чата (РП-605 Ф6, 01.11.2026, разрешение пилота).
# A crashed detector prints nothing, which must not read as "the line was shown" in the
# block text below (РП-605 Ф6, review 05.11): remember the crash separately.
A12_NEXT_FAILED=
A12_NEXT_RESULT=$(python3 "$(dirname "${BASH_SOURCE[0]}")/a12-next-block.py" \
  "$TRANSCRIPT_PATH" "$AGENT" "$SESSION_ID" "${STYLE_KIMI_JOURNAL:-}" 2>/dev/null) \
  || { A12_NEXT_FAILED=1; A12_NEXT_RESULT=$(printf '\n\n\n\n\n\n\n\n\n\n'); }
A12_NEXT_MISSING_LINE=$(printf '%s\n' "$A12_NEXT_RESULT" | sed -n '1p')
A12_NEXT_EMPTY_LINE=$(printf '%s\n' "$A12_NEXT_RESULT" | sed -n '2p')
A12_NEXT_UNNAMED_LINE=$(printf '%s\n' "$A12_NEXT_RESULT" | sed -n '3p')
A12_NEXT_THIS_CHAT_LINE=$(printf '%s\n' "$A12_NEXT_RESULT" | sed -n '4p')
A12_NEXT_NO_WAKE_LINE=$(printf '%s\n' "$A12_NEXT_RESULT" | sed -n '5p')
A12_NEXT_NO_WAKE_KIND=$(printf '%s\n' "$A12_NEXT_RESULT" | sed -n '6p')
# Seventh signal (РП-605, rule 6 of 12.12.2026, pilot's word): the line starts with neither «вы» nor «я».
A12_NEXT_NO_WHO_LINE=$(printf '%s\n' "$A12_NEXT_RESULT" | sed -n '7p')
[ -n "$A12_NEXT_NO_WHO_LINE" ] && echo "$TIMESTAMP | $AGENT | A12_NEXT_NO_WHO | next-line-not-vy-or-ya | $(redact "$A12_NEXT_NO_WHO_LINE")" >> "$LOG_FILE" 2>/dev/null || true
# Eighth and ninth signals (РП-605, pilot's word 30.12.2026): a "вы" line while the agent's own task
# still runs, and the phrase «шаг прежний» in the reply. Journal plus a next-turn remark, no return:
# a return would itself make a second message.
A12_NEXT_YOU_BUSY_LINE=$(printf '%s\n' "$A12_NEXT_RESULT" | sed -n '8p')
A12_SAME_STEP_LINE=$(printf '%s\n' "$A12_NEXT_RESULT" | sed -n '9p')
A12_NOTIFIED_WORD=$(printf '%s\n' "$A12_NEXT_RESULT" | sed -n '10p')
# Both kinds are counted (РП-605 Ф13): how many one-word replies the pilot gets, and how many say nothing.
[ -n "$A12_NOTIFIED_WORD" ] && echo "$TIMESTAMP | $AGENT | A12_NOTIFIED_$A12_NOTIFIED_WORD | word-after-notification | $(redact "$RESPONSE")" >> "$LOG_FILE" 2>/dev/null || true
[ -n "$A12_NEXT_YOU_BUSY_LINE" ] && echo "$TIMESTAMP | $AGENT | A12_NEXT_YOU_WHILE_BUSY | pilot-asked-while-task-runs | $(redact "$A12_NEXT_YOU_BUSY_LINE")" >> "$LOG_FILE" 2>/dev/null || true
[ -n "$A12_SAME_STEP_LINE" ] && echo "$TIMESTAMP | $AGENT | A12_SAME_STEP_PHRASE | same-step-reminder | $(redact "$A12_SAME_STEP_LINE")" >> "$LOG_FILE" 2>/dev/null || true
# Fifth signal (РП-605 Ф7, 24.11.2026, pilot permission): "Дальше: я ..." with no unfinished
# background task and no alarm in the transcript. Always logged; not in BLOCKABLE. Since
# РП-605 Ф9 (26.11.2026, pilot "делайте все") it also reaches the agent, see the block below.
[ -n "$A12_NEXT_NO_WAKE_LINE" ] && echo "$TIMESTAMP | $AGENT | A12_NEXT_I_NO_WAKE | i-promise-without-task-or-alarm | $(redact "$A12_NEXT_NO_WAKE_LINE")" >> "$LOG_FILE" 2>/dev/null || true
[ -n "$A12_NEXT_UNNAMED_LINE" ] && echo "$TIMESTAMP | $AGENT | A12_NEXT_UNNAMED_LAUNCHER | next-session-without-named-launcher | $(redact "$A12_NEXT_UNNAMED_LINE")" >> "$LOG_FILE" 2>/dev/null || true
[ -n "$A12_NEXT_THIS_CHAT_LINE" ] && echo "$TIMESTAMP | $AGENT | A12_NEXT_PLACE_THIS_CHAT | place-named-for-this-chat | $(redact "$A12_NEXT_THIS_CHAT_LINE")" >> "$LOG_FILE" 2>/dev/null || true
[ -n "$A12_NEXT_MISSING_LINE" ] && echo "$TIMESTAMP | $AGENT | A12_NEXT_MISSING | no-next-line-in-last-3-lines | -" >> "$LOG_FILE" 2>/dev/null || true
[ -n "$A12_NEXT_EMPTY_LINE" ] && echo "$TIMESTAMP | $AGENT | A12_NEXT_EMPTY_CONTENT | next-line-emoji-or-punctuation-only | $(redact "$A12_NEXT_EMPTY_LINE")" >> "$LOG_FILE" 2>/dev/null || true

# --- РП-605 Ф9 (26.11.2026): the "Дальше:" signals reach the agent, not only the journal ---
# Why: the 24.11 version only wrote A12_NEXT_I_NO_WAKE (and 107 A12_NEXT_PLACE_THIS_CHAT) to
# a journal nobody reads, so the empty "я" promise of 26.11 09:15 repeated. Claude Code only;
# peer adapters have no such channel (WP-592 F6). The stop_hook_active guard at the top of
# this file makes a return happen at most once per turn.
# The return is only marked here and sent at the end of the hook (РП-605 Ф9, review 26.11: an
# early exit skipped the A7.1 / A13 / A13.1 checks, the violation counter and the place remark).
A12_RETURN_PENDING=0
A12_AGENT_RETURN=""
A12_RETURN_NEXT_NOTE="Если пилот уже видел строку «Дальше:» и следующий шаг тот же, уточни действие обычным предложением без префикса «Дальше:». Ошибка в формулировке сама по себе не меняет следующий шаг. Новая строка «Дальше:» нужна, если прежнюю строку пилот ещё не видел или если изменился следующий шаг."
A12_MISSING_REMARK_PENDING=0
A12_MISSING_REMARK="Прошлый ответ пилоту закончился без строки «Дальше:». Ответ пилоту заканчивается одной строкой «Дальше:» (не повторяй её, только если пилот после показанной строки не писал и его шаг тот же), и сразу после неё стоит, чей ход: «вы: <действие>, после этого я <что сделаю>» (выполненная работа: «вы: решить, что дальше: <что> выполнено; я предлагаю <шаг>») или «я: …» только при запущенной задаче. Прошлый ответ не повторяй, пилоту об этом замечании не пиши."
# Every exit that does not send the answer back for a rewrite goes through here, so the
# missing-line remark is stored only when nobody already asked this turn to add the line
# (WP-592 F6 review: a block text that asks for «Дальше:» plus this remark nagged twice).
a12_emit_return_if_pending() {
  if [ -n "$A12_AGENT_RETURN" ] && [ -n "${STYLE_A12_RETURN_OUT:-}" ]; then
    # Kimi's end-of-reply entry turns this into its own return (exit 2, text on stderr).
    printf '%s %s Прошлый ответ не повторяй, пилоту об этом замечании не пиши.\n' "$A12_AGENT_RETURN" "$A12_RETURN_NEXT_NOTE" \
      > "$STYLE_A12_RETURN_OUT" 2>/dev/null \
      && echo "$TIMESTAMP | $AGENT | A12_AGENT_RETURN | turn-returned-once | -" >> "$LOG_FILE" 2>/dev/null || true
    A12_AGENT_RETURN=""
  elif [ -n "$A12_AGENT_RETURN" ]; then
    # WP-592 F9: the Codex app runs the prompt-submit hook but does not hand its text to the
    # model (checked live 11.12), so a next-turn remark never arrives; the answer goes back now.
    echo "$TIMESTAMP | $AGENT | A12_AGENT_RETURN | turn-returned-once | -" >> "$LOG_FILE" 2>/dev/null || true
    jq -n --arg r "$A12_AGENT_RETURN $A12_RETURN_NEXT_NOTE Прошлый ответ не повторяй, пилоту об этом замечании не пиши." \
      '{"decision":"block","reason":$r}'
    exit 0
  fi
  if [ "$A12_MISSING_REMARK_PENDING" = 1 ]; then
    next_turn_remark_add "$COUNT_DIR" "$SESSION_ID" "$A12_MISSING_REMARK" \
      && echo "$TIMESTAMP | $AGENT | A12_NEXT_MISSING_REMARK | next-turn | -" >> "$LOG_FILE" 2>/dev/null || true
    A12_MISSING_REMARK_PENDING=0
  fi
  [ "$A12_RETURN_PENDING" = 1 ] || return 0
  jq -n --arg r "Строка «Дальше:» начинается с «я», но ничего не запущено и будильника нет: пилот прочтёт её как «работа идёт». Выполни обещанный шаг сейчас, в этом ответе. Если без решения пилота шаг невозможен, напиши ровно одну строку «Дальше: вы: …» и больше ничего. Прошлый ответ не повторяй, пилоту об этом замечании не пиши." \
    '{"decision":"block","reason":$r}'
  exit 0
}
# WP-592 F6 (11.12.2026, peer session 2026-12-11-17): the remarks below now reach Codex and
# Kimi too. Their Stop wrappers pass the real conversation id (style-check-text.sh,
# STYLE_SESSION_ID) and their prompt-submit hook (style-hint-for-agent.sh) already hands
# stored remarks to the model. A wrapper without a real id keeps the placeholder
# "style-check-<agent>": nothing can deliver a remark stored under it, so none is stored.
# The return of the turn (a second answer) stays Claude Code only.
A12_REAL_SESSION=1
case "$SESSION_ID" in unknown|style-check-*) A12_REAL_SESSION=0 ;; esac
if [ "${STYLE_CONTEXT:-}" != "peer" ]; then
  [ -z "$A12_NEXT_FAILED" ] || echo "$TIMESTAMP | $AGENT | A12_NEXT_DETECTOR_FAILED | a12-next-block-crashed | -" >> "$LOG_FILE" 2>/dev/null || true
  # The return of the turn is switched by A12_NO_WAKE_BLOCK only; IWE_STYLE_DEFER_REMARK=0
  # switches off the remarks for the next turn (peer review 26.11: the two were tied by mistake).
  A12_REMARKS_ON=0
  if [ "${IWE_STYLE_DEFER_REMARK:-1}" != "0" ] && [ "$A12_REAL_SESSION" = 1 ]; then
    # shellcheck source=lib/next-turn-remark.sh
    if . "$(dirname "${BASH_SOURCE[0]}")/lib/next-turn-remark.sh" 2>/dev/null; then
      A12_REMARKS_ON=1
    else
      echo "$TIMESTAMP | $AGENT | A12_REMARK_LIB_MISSING | next-turn-remark.sh-not-loaded | -" >> "$LOG_FILE" 2>/dev/null || true
    fi
  fi
  # BASE5H (РП-388 Ф43, решение пилота 21.12.2026): за дефис с пробелами вместо тире агент
  # получает подсказку к следующему ходу; лишние длинные тире (BASE5) остаются только в журнале.
  if [ "$A12_REMARKS_ON" = 1 ] && [ -n "$BASE5H_MATCH" ]; then
    next_turn_remark_add "$COUNT_DIR" "$SESSION_ID" "В прошлом ответе дефис с пробелами стоял вместо тире. Ставь двоеточие, запятую, скобки или длинное тире, если его требует язык; дефис с пробелами между словами не ставь. Прошлый ответ не повторяй, пилоту об этом не пиши." \
      && echo "$TIMESTAMP | $AGENT | BASE5H_REMARK | next-turn | -" >> "$LOG_FILE" 2>/dev/null || true
  fi
  A12_NO_WAKE_AS_REMARK=0
  if [ -n "$A12_NEXT_NO_WAKE_LINE" ] && [ "$A12_NEXT_NO_WAKE_KIND" = "FREE" ] && [ "${A12_NO_WAKE_BLOCK:-1}" != "0" ] \
    && [ "$AGENT" = "claude-code" ]; then
    # A step with no condition: the second answer is the work itself. One line per return
    # in the journal, so the share of returns that led to a tool call can be counted.
    echo "$TIMESTAMP | $AGENT | A12_NO_WAKE_RETURN | turn-returned-once | $(redact "$A12_NEXT_NO_WAKE_LINE")" >> "$LOG_FILE" 2>/dev/null || true
    A12_RETURN_PENDING=1
  elif [ -n "$A12_NEXT_NO_WAKE_LINE" ] && { [ "$AGENT" != "claude-code" ] || [ "$A12_NEXT_NO_WAKE_KIND" = "COND" ]; }; then
    # Codex and Kimi have no return of the turn: an empty "я" promise of either kind
    # becomes a remark for the next turn.
    A12_NO_WAKE_AS_REMARK=1
  fi
  if [ "$A12_REMARKS_ON" = 1 ] && [ "$A12_NO_WAKE_AS_REMARK" = 1 ] && [ "$A12_NEXT_NO_WAKE_KIND" = "FREE" ]; then
    # Codex/Kimi: a step with no condition, which Claude would get as a return of the turn.
    next_turn_remark_add "$COUNT_DIR" "$SESSION_ID" "Прошлая строка «Дальше:» начиналась с «я». Если фоновая задача или будильник не запущены, пилот прочтёт её как «работа идёт», а работы нет: обещанный шаг делай в этом же ответе; если без решения пилота он невозможен, пиши «Дальше: вы: …». Если задача действительно идёт, не обращай внимания. Пилоту об этом не пиши." || true
  elif [ "$A12_REMARKS_ON" = 1 ] && [ "$A12_NO_WAKE_AS_REMARK" = 1 ]; then
    # A step that waits for the pilot's word or a later session is a "вы" line mislabelled "я":
    # no second block, only a hint for the next turn.
    next_turn_remark_add "$COUNT_DIR" "$SESSION_ID" "Прошлая строка «Дальше:» начиналась с «я», но шаг ждёт слова пилота или следующей сессии, а ничего не запущено. Так пиши: «вы: сказать X, после этого я Y» или «вы, в новой беседе на РП-N: сказать первой фразой «…»». «Я» только при запущенной задаче или будильнике. Пилоту об этом не пиши." || true
  fi
  if [ "$A12_REMARKS_ON" = 1 ] && [ -n "$A12_NEXT_THIS_CHAT_LINE" ]; then
    next_turn_remark_add "$COUNT_DIR" "$SESSION_ID" "Прошлая строка «Дальше:» назвала шаг «здесь» или «в этом чате». Пиши место, только если это не этот чат. Если сессия уже закрыта, из неё ничего не публикуется: доступное сделай до закрытия, а то, что осталось, называй как «вы, в новой беседе по РП-N: сказать …». Пилоту об этом не пиши." || true
  fi
  if [ "$A12_REMARKS_ON" = 1 ] && [ -n "$A12_NEXT_YOU_BUSY_LINE" ]; then
    A12_BUSY_IDS="${A12_NEXT_YOU_BUSY_LINE##*\[идёт задача: }"
    next_turn_remark_add "$COUNT_DIR" "$SESSION_ID" "Прошлая строка «Дальше:» обратилась к пилоту («вы»), пока твоя фоновая задача ещё шла (начало номера: ${A12_BUSY_IDS%]}). Прошлый ответ не переписывай; в следующем пиши «я: <что делаю>; потом вам нужно будет <действие>», а «вы» ставь, когда всё закончено. Если задача к поручению не относится (например, постоянно работающий сервер), не обращай внимания. Пилоту об этом не пиши." || true
  fi
  if [ "$A12_REMARKS_ON" = 1 ] && [ "$A12_NOTIFIED_WORD" = EMPTY ]; then
    next_turn_remark_add "$COUNT_DIR" "$SESSION_ID" "Прошлый ответ на служебное уведомление состоял из слова, непонятного пилоту. Лучше закончить такой ход без текста; если нельзя, пиши «Работаю.», пока задача идёт, или «Жду вашего ответа.» после строки «вы». Пилоту об этом не пиши." || true
  fi
  if [ "$A12_REMARKS_ON" = 1 ] && [ -n "$A12_SAME_STEP_LINE" ]; then
    next_turn_remark_add "$COUNT_DIR" "$SESSION_ID" "В прошлом ответе было напоминание «шаг прежний»: пилот просил так не писать. Ждёшь его ответа: молчи. Пилоту об этом не пиши." || true
  fi
  # WP-592 F6: a missing "Дальше:" line was journal-only for every agent; stored at exit.
  [ "$A12_REMARKS_ON" = 1 ] && [ -n "$A12_NEXT_MISSING_LINE" ] && A12_MISSING_REMARK_PENDING=1
  if [ "$A12_REMARKS_ON" = 1 ] && [ -n "$A12_NEXT_NO_WHO_LINE" ]; then
    next_turn_remark_add "$COUNT_DIR" "$SESSION_ID" "Прошлая строка «Дальше:» не сказала, чей ход: после «Дальше:» сразу «вы» или «я». Ход за пилотом: «вы: <действие>, после этого я <что сделаю>»; когда работа выполнена, тоже «вы: решить, что дальше: <что> выполнено; я предлагаю <шаг>»; «я: …» пиши только при запущенной задаче. Пилоту об этом не пиши." || true
  fi
  # WP-592 F6 (12.12, pilot's live Codex case): «Дальше: … от вас ничего не требуется» while the
  # same reply says a pull request is still a draft / ready for review, i.e. not merged.
  A12_FALSE_NOTHING=0
  A12_NEXT_TEXT=$(printf '%s\n' "$RESPONSE" | grep -E '^[*_ ]*Дальше:' | tail -1 || true)
  # Matched in Python, not grep -i: under the C locale (Kimi Code on macOS, live 11.12) grep does
  # not fold Cyrillic case, so «Черновой запрос» at a sentence start slipped through.
  if [ -n "$A12_NEXT_TEXT" ] && [ "$(A12_NEXT="$A12_NEXT_TEXT" A12_RESP="$RESPONSE" python3 -c '
import os, re
nxt, resp = os.environ["A12_NEXT"].lower(), os.environ["A12_RESP"].lower()
nothing = re.search(r"ничего не (требуется|нужно)|от вас ничего", nxt)
open_pr = re.search(r"черновой запрос|черновик запроса|готов[аоы]? к (рассмотрению|слиянию|ревью)"
                    r"|жд[её]т (слияния|ревью|рассмотрения)|не слит", resp)
print("yes" if nothing and open_pr else "no")' 2>/dev/null)" = yes ]; then
    echo "$TIMESTAMP | $AGENT | A12_NEXT_FALSE_NOTHING_NEEDED | open-pr-but-nothing-needed | $(redact "$A12_NEXT_TEXT")" >> "$LOG_FILE" 2>/dev/null || true
    A12_FALSE_NOTHING=1
    [ "$A12_REMARKS_ON" = 1 ] && { next_turn_remark_add "$COUNT_DIR" "$SESSION_ID" "Прошлая строка «Дальше:» сказала, что от пилота ничего не требуется, а запрос в том же ответе ещё не слит (черновик или «готов к рассмотрению»). Работа не выполнена, пока запрос не слит. Если слияние входит в поручение и решения пилота не требует, слей сам и так и напиши; иначе пиши «Дальше: вы: решить, сливать ли запрос №N». Пилоту об этом замечании не пиши." || true; }
  fi
  # WP-592 F9 (pilot's choice «А», 11.12): Codex gets these «Дальше:» faults back at once, not as a
  # remark it would never see; the remark stored above is dropped (no double nagging).
  # Kimi Code continues a turn on a refused end-of-reply check (probe 11.12, pilot's Mac); its
  # entry (kimi-style-stop.py) asks for the return through STYLE_A12_RETURN_OUT.
  if { [ "$AGENT" = "codex" ] && [ "${STYLE_ENFORCE_BLOCK:-0}" = "1" ]; } \
    || { [ "$AGENT" = "kimi" ] && [ -n "${STYLE_A12_RETURN_OUT:-}" ]; }; then
    # A merely missing line is not sent back (pilot 11.12, live check): the Codex app shows the
    # check's text in the chat, the rewrite broke the pilot's own «one word» request and gave an
    # empty «Дальше: ответ дан»; the line is there in ~97 % of Codex replies anyway. Only faults
    # that mislead the pilot about the state of the work come back.
    if [ "$A12_FALSE_NOTHING" = 1 ]; then
      A12_AGENT_RETURN="Строка «Дальше:» говорит, что от пилота ничего не требуется, а запрос в ответе ещё не слит. Если слияние входит в поручение и решения пилота не требует, слей сам и сообщи итог. Если решение за пилотом, ясно скажи, что ему нужно решить, сливать ли запрос №N."
    elif [ -n "$A12_NEXT_NO_WAKE_LINE" ] && [ "$A12_NEXT_NO_WAKE_KIND" = "FREE" ]; then
      A12_AGENT_RETURN="Строка «Дальше:» начинается с «я». Проверка не получила подтверждения запуска. Если задача действительно запущена, не запускай её повторно и уточни, какого события и результата ждать. Иначе выполни обещанный шаг сейчас либо ясно назови необходимое решение пилота."
    fi
    if [ -n "$A12_AGENT_RETURN" ]; then
      A12_MISSING_REMARK_PENDING=0
      if [ "$A12_REMARKS_ON" = 1 ]; then
        # Only the «Дальше:» remarks this return replaces; other remarks stay for the next turn.
        _RF=$(next_turn_remark_file "$COUNT_DIR" "$SESSION_ID")
        if [ -f "$_RF" ]; then
          { grep -v -e 'ничего не требуется, а запрос' -e 'начиналась с «я»' -e 'не сказала, чей ход' "$_RF" > "$_RF.tmp.$$" || true; } 2>/dev/null
          if [ -s "$_RF.tmp.$$" ]; then mv -f "$_RF.tmp.$$" "$_RF"; else rm -f "$_RF.tmp.$$" "$_RF"; fi
        fi
      fi
    fi
  fi
fi

# --- A7.1 (стиль): технический журнал в чат под видом <details> ---
# A7.1 запрещает журнал (SHA, коммиты, итоги peer, пути отчёта) в чате — он идёт
# в report.md/sessions. Распознаём по ДВУМ независимым признакам внутри спойлера:
#   (1) ярлык журнала: «журнал сессии / для протокола / для фиксации»;
#   (2) начинка журнала: push в main / автодеплой / задеплоен (хэш коммита и
#       «SHA» сняты Ф36 шаг 3 — номер коммита теперь якорь, см. ниже).
# Признак (2) добавлен 2026-06-13: спойлер «Технические детали» с хэшами коммитов
# без слова «журнал» проходил мимо (label-based детектор смотрел на заголовок, а
# не на содержимое). Признак машинного журнала — начинка, а не как назван блок.
# Гейт <details> сохранён для точности: краткое упоминание хэша в обычном тексте
# по явному запросу пилота не ловим, ловим именно упаковку журнала в спойлер.
# Попытка снять гейт для признаков 1-2 (РП-388 калибровка, 19.10) отклонена
# в той же пир-сессии — Codex нашёл реальные ложные блокировки без <details>:
# «Автодеплой отключён по вашей просьбе», «Запретите push в main», «Для
# фиксации ошибки нужен пример» — все три матчат признаки 1-2 буквально,
# но ни одна не журнал. Фразы-ярлыки однозначны ТОЛЬКО в контексте спойлера;
# без него это обычные слова.
# Расширенная находка (РП-388 Ф15, round-loop Claude+Kimi+Codex, 20.10):
# набор НЕ-нарушений (tests/fixtures/response-clarity-fixtures.jsonl,
# A71-NEG-01..08) показал, что гейт <details> защищает ТОЛЬКО от обычного
# текста без спойлера — ВНУТРИ спойлера признаки 1-2 всё ещё не отличают
# техжурнал от инструкции/объяснения, использующих те же слова (TP=0 на
# этом наборе: 8 из 8 adversarial-примеров дают ложное срабатывание).
# Системный предел правила, не почищен сегодня осознанно. Round 3 того же дня:
# нашли 2 реальных позитива в истории проекта (A71-POS-01-HISTORICAL — прямая
# цитата footer'а из инцидента 13 июня; A71-POS-02-RECONSTRUCTED — структура
# по инциденту 4 июня, не verbatim) и проверили на них кандидат Codex «2-из-3
# с closure-сигналом в <summary>» АНАЛИТИЧЕСКИ (код кандидата не писали и не
# запускали — только прочитали оба позитива вручную). Оба реальных случая
# НЕ содержат closure-слова (closed/resolved/fixed/done) в <summary> — у
# одного вообще нет тега <summary>. Кандидат дал бы recall=0 именно на
# случаях, под которые правило изначально писалось — хуже некуда. Решение
# (консенсус Claude+Kimi+Codex, 2 раунда): known_gap остаётся, дальше не
# трогать в этой фазе. Метрика ТЕКУЩЕГО (не кандидата) детектора на полном
# наборе фикстур до Ф36: precision=0.18, recall=1.00; после снятия хэша (Ф36 шаг 3, 01.11)
# precision=0.29, recall=1.00 (tests/fixtures/response-
# clarity-fixtures.jsonl, актуально на момент коммита — пересчитывать при
# правке фикстур, не доверять этому числу бессрочно).
if printf '%s' "$RESPONSE" | grep -qiE '<details'; then
  # признак 1: ярлык журнала
  A71_MATCH=$(printf '%s\n' "$RESPONSE" | grep -iE '(журнал сесси|для протокола|для фиксац)' | head -1 || true)
  # признак 2: техжурнальная начинка — явные маркеры деплоя/коммита ИЛИ хэш
  # коммита (7-40 hex как отдельный токен). Хэш фильтруем двумя проходами:
  # сперва вырезаем hex-токены 7-40 в границах, затем оставляем только те, что
  # содержат букву a-f — иначе чисто-цифровое число (7+ цифр, «1234567 строк»)
  # даёт ложную блокировку. Реальный хэш коммита почти всегда с буквой.
  # Без \b/\w вокруг кириллицы: здешний grep (ugrep) ломается на границе слова
  # перед кириллицей — границы токена только ASCII-классами [^0-9a-z].
  # Хэш коммита и слово «SHA» из признака 2 сняты (РП-388 Ф36 шаг 3, 01.11,
  # пир-сессия Claude+Grok 2026-11-01-12): номер коммита — якорь, он в чат идёт
  # (A7.1 в ядре сужен шагом 1), а A7.1 в BLOCKABLE — «<details>Залил правкой,
  # коммит a1b2c3d</details>» блокировался бы. «задеплоен» держит реконструкцию
  # инцидента 4 июня (A71-POS-02-RECONSTRUCTED), ярлык признака 1 — цитату
  # 13 июня (A71-POS-01-HISTORICAL). Пути служебных отчётов и «дефект» как
  # признаки отложены: без своих фикстур они блокируют обычный итог проверки.
  if [ -z "$A71_MATCH" ]; then
    A71_MATCH=$(printf '%s\n' "$RESPONSE" | grep -iE '(push в main|автодеплой|задеплоен)' | head -1 || true)
  fi
  [ -n "$A71_MATCH" ] && log_violation "A7.1" "journal-in-chat" "$A71_MATCH"
fi

# --- A13 (стиль): длинный/технически плотный ответ вместо короткого вывода ---
# РП-388 калибровка 19.10 (пир-сессия с Codex, 2026-10-19-27): сегодняшняя реальная
# утечка техжурнала в чат не ловилась НИ ОДНОЙ версией A1 — дело не в форме одной
# фразы (путь как подлежащее), а в ОБЪЁМЕ и ПЛОТНОСТИ технических деталей всего
# ответа. Warn-only, пороги черновые: >120 слов ИЛИ есть блок кода ИЛИ ≥3 технических
# совпадений (путь/команда/snake_case-идентификатор/маркер статуса) по всему тексту.
# Длинный МНОГОСЛОВНЫЙ ответ без единого технического маркера тоже обязан сработать —
# запрос пилота был про общий объём, не только про техническую лексику.
#
# Первая версия считала ДОЛЮ технических СТРОК среди непустых строк ответа — сломалась
# на первом же живом тесте (пир-сессия, та же фаза): обычный ответ пилоту почти всегда
# один цельный абзац без переводов строк, поэтому "непустых строк" была одна, и доля
# вырождалась в 0 или 1 независимо от реального объёма технических деталей. Заменено
# на подсчёт СОВПАДЕНИЙ по всему тексту (не по строкам) — устойчиво к форматированию.
#
# Единичное уместное упоминание пути/термина (например, "файл конфигурации (config.yaml)
# не содержит ключ") НЕ ловится этим правилом и не должно — это не превышение объёма,
# а вопрос необходимости детали, который решает A4 (самопроверка "зачем читателю эта
# фраза"), не детектор. A13 ловит только избыток: много маркеров сразу или слишком
# длинный текст целиком.
#
# Исключение по решению пилота (19.10): номера коммитов и ссылки на MC-сессию в
# финальном сообщении о закрытии сессии — не вычищать, даже если правило сработало.
# Детектор это не знает (warn-only, не блокирует) — исключение применяет сам агент
# при самопроверке, см. feedback_response_clarity_for_pilot.md, A13.
A13_RESULT=$(RESPONSE="$RESPONSE" HOOKS_DIR="$(dirname "${BASH_SOURCE[0]}")" python3 -B <<'PY' 2>/dev/null || echo ""
import os, re, sys
sys.path.insert(0, os.environ["HOOKS_DIR"])
# A13.1 rule lives in a13_1_symbols.py (shared with scripts/style-symbol-metric.py).
# A failed import silences A13 and A13.1 at once, so it is logged, not swallowed.
try:
    from a13_1_symbols import CMD_WORDS, find_symbols, log_example, path_re, strip_fences
except Exception as exc:  # any import-time failure of the shared module
    print(f"ERR|a13_1_symbols import failed: {type(exc).__name__}")
    sys.exit(0)
text = os.environ.get("RESPONSE", "")
words = len(text.split())
has_code_block = "```" in text
# Снимаем fenced-блоки ПЕРЕД инлайн-бэктиками (cold-review этой же сессии,
# Medium): обратный порядок на блоке с внутренним инлайн-кодом (````date`\n...```)
# давал нечётное число "одиночных" бэктиков и инлайн-regex откусывал кусок
# текста ПОСЛЕ открывающей тройки непредсказуемо — редкий, но реальный случай.
body_no_fence = strip_fences(text)
body_no_code = re.sub(r'`[^`]*`', '', body_no_fence)
# ls/cd/rm сознательно исключены (cold-review этой же сессии): двух-трёхбуквенные
# "команды" совпадают с обычными словами в русской прозе ("использовал ls для
# просмотра") — ложный позитив без единого технического намерения в тексте.
# Единая константа (РП-388 Ф17) — теперь в a13_1_symbols.py, общая с A13.1.
cmd_re = re.compile(r'(^|\s)(' + CMD_WORDS + r')\s+\S')
# Та же пара вариантов "exit 0", что в A10 (bash-уровень, строки выше) — включая
# вариант без пробела close_exit=0 через negative lookahead, чтобы не ловить
# close_exit=0.5/exit:0.7 (cold-review этой же сессии, Medium: до этой правки
# A13 и A10 определяли один и тот же класс маркера с разной полнотой).
exit_re = re.compile(r'(\bexit\s+0\b|exit[=:]0(?!\.?[0-9])|status:\s*(done|success)|`(PASS|FAIL)`)')
snake_re = re.compile(r'\b[a-z][a-z0-9]*_[a-z0-9_]+\b')
func_re = re.compile(r'\b[a-zA-Z_][a-zA-Z0-9_]*\(')

tech_hits = (
    len(path_re.findall(text))
    + len(cmd_re.findall(text))
    + len(exit_re.findall(text))
    + len(snake_re.findall(body_no_code))
    + len(func_re.findall(text))
)

triggered = words > 120 or has_code_block or tech_hits >= 3
if triggered:
    reason = []
    if words > 120:
        reason.append(f"{words} слов")
    if has_code_block:
        reason.append("блок кода")
    if tech_hits >= 3:
        reason.append(f"{tech_hits} тех.совпадений")
    print("TRIGGERED|" + "; ".join(reason))

# --- A13.1 (РП-388 Ф17, 22.10): техтокен в backtick без русского пояснения ---
# Дырка, найденная пир-сессией 22.10 (пилот: `ds-publish.sh`/`git apply --3way`
# без перевода): A2 вырезает весь backtick-спан, поэтому не видит токен внутри;
# A13 считает его тех.совпадением (path_re идёт по ПОЛНОМУ тексту, включая
# backtick), но это одно совпадение из трёх нужных для порога — ниже порога
# и не триггерит. Дыра в ПОРОГЕ A13, не в вырезании A2 (Codex пересчитал живой
# пример: tech_hits=2, не 3 — cmd_re не засчитывает команду сразу после
# backtick). Отдельный под-идентификатор A13.1, не расширение A2/A13: другой
# признак (одиночный токен, не порог по всему тексту), другая фикстура-ось.
bt_tokens = find_symbols(body_no_fence)
if bt_tokens:
    print("BT|" + log_example(bt_tokens))
PY
)
A13_TRIGGERED_LINE=$(printf '%s\n' "$A13_RESULT" | grep '^TRIGGERED|' || true)
A13_1_LINE=$(printf '%s\n' "$A13_RESULT" | grep '^BT|' || true)
A13_ERR_LINE=$(printf '%s\n' "$A13_RESULT" | grep '^ERR|' || true)
[ -n "$A13_ERR_LINE" ] && log_violation "A13" "classifier-unavailable" "${A13_ERR_LINE#ERR|}"
if [ -n "$A13_TRIGGERED_LINE" ]; then
  A13_DESC="${A13_TRIGGERED_LINE#TRIGGERED|}"
  log_violation "A13" "long-or-technical-dump" "$A13_DESC"
fi
if [ -n "$A13_1_LINE" ]; then
  A13_1_TOKEN="${A13_1_LINE#BT|}"
  log_violation "A13.1" "bare-backtick-tech-token" "$A13_1_TOKEN"
fi

# --- Реакция на нарушения (peer-session 2026-06-08-23) ---
# Два режима. По умолчанию warning (как было). STYLE_ENFORCE_BLOCK=1 включает
# блокирующий режим для правил высокой уверенности (A1/A10): Stop-хук просит
# переписать ответ со строкой-исправлением STYLE_FIX. BASE5/A8 НЕ блокируют
# (BASE5 слишком частое; «авто-фикс» уже показанного текста невозможен).
# В шаблоне флаг по умолчанию выключен — у нового пользователя ещё нет лога
# для калибровки точности (гейт промоции ≥90% precision).
if [ -z "$VIOLATIONS" ]; then a12_emit_return_if_pending; exit 0; fi

# Счётчик нарушений за сессию
# Оба write здесь защищены `|| true` (code review, РП-388 Ф15, 20.10, Critical):
# без защиты неудачный mkdir/echo (диск полон, read-only HOME) под set -e ронял
# бы хук на ЛЮБОМ реальном нарушении — не узкий кейс, а основной путь работы.
mkdir -p "$COUNT_DIR" 2>/dev/null || true
COUNT=0; [ -f "$COUNT_FILE" ] && COUNT=$(cat "$COUNT_FILE" 2>/dev/null || echo 0)
COUNT=$((COUNT + 1)); echo "$COUNT" > "$COUNT_FILE" 2>/dev/null || true
# Cleanup старых счётчиков (>24h)
# -maxdepth 1: the counters sit directly in $COUNT_DIR; a full walk of a state dir
# with millions of entries cost 8-45 s on every violation (found 23.10, РП-388 Ф21),
# longer than the 10 s the Kimi/Codex end-of-reply entries wait.
find "$COUNT_DIR" -maxdepth 1 -name "style-violations-count-*" -mmin +1440 -delete 2>/dev/null || true
# Remarks of a conversation that never had a next turn are never taken (WP-592 F6 review).
find "$COUNT_DIR" -maxdepth 1 -name "next-turn-remarks-*" -mmin +1440 -delete 2>/dev/null || true

# Блокируемые правила высокой уверенности
BLOCKABLE=""
printf '%s' "$VIOLATIONS" | grep -qE '\bA1\b'  && BLOCKABLE="$BLOCKABLE A1"
printf '%s' "$VIOLATIONS" | grep -qE '\bA10\b' && BLOCKABLE="$BLOCKABLE A10"
printf '%s' "$VIOLATIONS" | grep -qE 'A7\.1'   && BLOCKABLE="$BLOCKABLE A7.1"
# A13.1 — только предупреждение (30.10, РП-605/РП-388, решение пилота). Ф18 (22.10) делала
# его блокирующим; за 4 дня это ~203 из 260 блокировок Stop-хука, каждая рождала второе
# видимое сообщение после уже показанного ответа. Журнал сохраняется. Возврат в блок —
# только после перемера точности (пункт 27.10 в РП-388 не выполнен).
# Ф21 (23.10): A14 блокирует только по явному флагу. Claude остаётся на предупреждении
# до сверки точности 06.11; Kimi/Codex получают флаг от style-check-text.sh в режиме
# возврата замечания (одного текста правила им не хватает, см. карточку РП-388).
if [ "${STYLE_BLOCK_A14:-0}" = "1" ] && printf '%s' "$VIOLATIONS" | grep -qE '\bA14\b'; then
  BLOCKABLE="$BLOCKABLE A14"
fi

ESC_NOTE=""
[ "$COUNT" -ge 3 ] && ESC_NOTE=" | 3+ нарушений стиля за сессию (сигнал пилоту)"

# Строка «Дальше:» в заблокированном ответе (РП-605 Ф6, 05.11.2026, пир-сессия
# 2026-11-05-04-wp605-next-dup): пустая A12_NEXT_MISSING_LINE значит, что среди
# последних трёх строк хода она есть и пилот её уже видел. Прежняя редакция велела
# дать её заново «короткой фразой» -- пилот видел строку дважды. Теперь редакцию
# выбирает хук по факту, а не агент по суждению о «том же шаге».
if [ -z "$A12_NEXT_MISSING_LINE" ] && [ -z "$A12_NEXT_FAILED" ]; then
  if [ "$AGENT" = "codex" ] || [ "$AGENT" = "kimi" ]; then
    NEXT_NOTE="$A12_RETURN_NEXT_NOTE"
  else
    NEXT_NOTE="Строку «Дальше:» пилот уже видел в показанном сообщении: в этом ответе её не пиши, показанный текст не стирай и не переписывай. Исключение: нарушение было в самой строке или следующий шаг стал другим, тогда ровно одна новая строка «Дальше: …» в конце этого ответа."
  fi
  HAD_NEXT_LINE=yes
else
  NEXT_NOTE="В показанном сообщении строки «Дальше:» не было: ровно одна строка «Дальше: …» в конце этого ответа."
  HAD_NEXT_LINE=no
fi
# Claude Code gets the remark on its next turn instead of a block (WP-605, 25.11.2026,
# pilot's permission): a block after the answer is shown only produced a second
# visible message. Kimi and Codex keep the block: their wrappers (style-check-text.sh)
# have no next-turn channel yet, moving them is WP-592 F6. If the remark cannot be
# stored, fall through to the block so the remark is not lost.
if [ "${STYLE_ENFORCE_BLOCK:-0}" = "1" ] && [ -n "$BLOCKABLE" ] && [ "$STYLE_CONTEXT" != "peer" ] \
  && [ "$AGENT" = "claude-code" ] && [ "${IWE_STYLE_DEFER_REMARK:-1}" != "0" ]; then
  # shellcheck source=lib/next-turn-remark.sh
  if . "$(dirname "${BASH_SOURCE[0]}")/lib/next-turn-remark.sh" 2>/dev/null \
    && next_turn_remark_add "$COUNT_DIR" "$SESSION_ID" "Прошлый ответ нарушил стиль (правила:${BLOCKABLE} ), замечание уже в журнале. Пилоту о нём не пиши и прошлый ответ не повторяй; в этом ответе соблюдай: A1 всё описывать словами, имя файла только в скобках при нужде; A10 без голых маркеров (exit/PASS); A7.1 журнал процесса в чат не идёт, якоря (коммит, ссылка) идут; A14 «входит в / состоит из» только о системах.${ESC_NOTE}"; then
    echo "$TIMESTAMP | $AGENT | STYLE_REMARK_DEFERRED | next-turn |${BLOCKABLE}" >> "$LOG_FILE" 2>/dev/null || true
    a12_emit_return_if_pending
    echo '{}'
    exit 0
  fi
fi
if [ "${STYLE_ENFORCE_BLOCK:-0}" = "1" ] && [ -n "$BLOCKABLE" ] && [ "$STYLE_CONTEXT" != "peer" ]; then
  REASON="Стиль нарушен (правила:${BLOCKABLE} ). НЕ повторяй и не пересказывай предыдущий ответ целиком — пилот его уже видел (найдено 22.10, РП-388 Ф19: буквальное прочтение прежней формулировки давало полный повтор ответа дважды подряд). Нарушение уже записано в журнал стража, поэтому никаких пометок о нём не пиши: ни строки коррекции, ни слов «исправляю», «было → стало», ни разбора ошибки (WP-388 Ф24: пилоту эта строка не нужна). Если в прежнем ответе была финальная часть с выводом или следующим шагом, напиши ТОЛЬКО её, переписанную по правилам ниже; остальной текст не повторяй. ${NEXT_NOTE} Если финальной части не было, напиши одно-два предложения: то, что пилоту нужно знать из прежнего ответа, уже без нарушения. Правила: A1 всё описывать словами, имя файла только в скобках при нужде; A10 без голых маркеров (exit/PASS), номер коммита рядом с русской фразой — адрес, он допустим; A7.1 журнал процесса (дефекты, пути к служебным отчётам, цепочки команд) в чат не идёт — даже под <details>, он в report.md; якоря (коммит, путь в репозитории, ссылка) идут; A13.1 имя из кода (функция, переменная, параметр, тип ошибки) без русского пояснения — опиши по-русски, что оно делает (например: «команда снятия заявок (note-commit --forget-unprovable)» без обратных кавычек) или убери; A14 «входит в / состоит из / делится на части» только о системах — об описании, документе, методе, состоянии говори глаголами («описывает», «хранит», «работает по»), в одном перечислении один род.${ESC_NOTE}"
  echo "$TIMESTAMP | $AGENT | A12_BLOCK_NEXT_NOTE | had_next_line=$HAD_NEXT_LINE | -" >> "$LOG_FILE" 2>/dev/null || true
  jq -n --arg r "$REASON" '{"decision":"block","reason":$r}'
  exit 0
fi

# Warning-режим (не блокирует): нарушение уже записано в $LOG_FILE.
# В чат пилоту plain-text НЕ выводим — Stop-хук обязан печатать валидный JSON,
# иначе Claude Code показывает строку как «спецсимволы в конце сообщения»
# (lessons_hook_json_safety.md, 6 мая). Тихий выход '{}'.
a12_emit_return_if_pending
echo '{}'
exit 0
