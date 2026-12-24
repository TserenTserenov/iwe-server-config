#!/usr/bin/env bash
# routing: helper  skill=day-open  called-by=haiku  deterministic=true
# see DP.SC.159, DP.ROLE.059
# day-open-scaffold.sh — детерминированная генерация скелета DayPlan
# see WP-264 (~/IWE/${IWE_GOVERNANCE_REPO:-DS-strategy}/inbox/WP-264-day-open-enforcement.md), Ф2
#
# Принцип «Enforcement требует наблюдателя вне субъекта» (DP.ARCH.NNN, Ф5):
# секции, извлекаемые из конфига/файлов/git/scheduler reports — генерируются
# bash'ом без LLM. Секции, требующие синтеза или MCP, помечаются <!-- PENDING: X -->.
# Hook protocol-artifact-validate.sh уже проверяет 11 обязательных секций;
# Ф3 добавит проверку отсутствия PENDING перед commit.
#
# INVARIANT: ни одна render_*() функция не делает silent skip.
# При отключённой секции — всегда выводить явный статус в формате:
#   > `flag: false` в `config-file` — секция выключена. Нет данных.
# Нарушение = пропуск секции в DayPlan без объяснения причины.
#
# Использование:
#   bash day-open-scaffold.sh [YYYY-MM-DD] > "${IWE_GOVERNANCE_REPO:-DS-strategy}/current/DayPlan YYYY-MM-DD.md"
#   bash day-open-scaffold.sh                    # дата = сегодня
#   bash day-open-scaffold.sh 2026-04-26         # явная дата
#
# Все 10 обязательных секций (по hook protocol-artifact-validate.sh) присутствуют.

set -uo pipefail

# Load unified environment: WORKSPACE_DIR, IWE_ROOT, IWE_SCRIPTS, etc.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Bootstrap sets IWE_ROOT/WORKSPACE_DIR/etc. It may be ABSENT on some hosts — tsekh-1's
# extension sync does not copy .claude/lib/ — so source it only if present and never let
# its absence abort the scaffold (the old `|| exit 1` killed every run on tsekh-1, which
# is why the night generator always fell back to free-form synthesis).
if [ -f "$SCRIPT_DIR/../.claude/lib/iwe-env-bootstrap.sh" ]; then
  source "$SCRIPT_DIR/../.claude/lib/iwe-env-bootstrap.sh" || exit 1
fi
# Derive the essentials the scaffold + its helpers rely on. Bootstrap exports IWE_ROOT,
# but the script uses $IWE; a clean caller (launchd / pipeline subprocess) exports
# neither, so under `set -u` $IWE tripped «unbound variable» a few lines down.
IWE_ROOT="${IWE_ROOT:-$(cd "$SCRIPT_DIR/.." && pwd)}"
IWE="${IWE:-$IWE_ROOT}"
export IWE_ROOT IWE
# The template copy finds the library under its own .claude/; a copy promoted to
# the governance repo uses the workspace's installed one.
I18N_LIB="$SCRIPT_DIR/../.claude/lib/i18n.sh"
[ -f "$I18N_LIB" ] || I18N_LIB="$IWE/.claude/lib/i18n.sh"
source "$I18N_LIB" || { echo "FATAL: i18n.sh not found (looked next to the template and in $IWE/.claude/lib)" >&2; exit 1; }
DATE="${1:-$(date +%Y-%m-%d)}"
CONFIG="$IWE/.iwe-runtime/day-rhythm-config.yaml"
SERVER_MODE="${IWE_SERVER_MODE:-0}"  # WP-283: 1 = Linux server, Mac-only MCP недоступен

# --- Pre-flight healthcheck (WP-7 ФDay-Open-Hardening) ---
PREFLIGHT_JSON=$(bash "$IWE/scripts/day-open-preflight.sh" "$DATE" "$CONFIG" 2>/dev/null || echo '{"calendar":"unknown","scout":"unknown","triage":"unknown"}')
# WP-484 Ф275: finish close cards of dead owners before the plan is drawn.
SETTLE_SWEEP_LINE=$(IWE_ROOT="$IWE" bash "$IWE/scripts/settle-sweep.sh" 2>/dev/null || true)
CALENDAR_PF=$(echo "$PREFLIGHT_JSON" | jq -r '.calendar // "unknown"')
SCOUT_PF=$(echo "$PREFLIGHT_JSON" | jq -r '.scout // "unknown"')
TRIAGE_PF=$(echo "$PREFLIGHT_JSON" | jq -r '.triage // "unknown"')
MEMORY_PF=$(echo "$PREFLIGHT_JSON" | jq -r '.memory // "unknown"')

# --- Date helpers (cross-platform: macOS BSD date / Linux GNU date) ---
if [[ "$(uname -s)" == "Darwin" ]]; then
  WEEK_NUM=$(date -j -f "%Y-%m-%d" "$DATE" "+%V" 2>/dev/null)
  DOW_NUM=$(date -j -f "%Y-%m-%d" "$DATE" "+%u" 2>/dev/null)
  DAY_NUM=$(date -j -f "%Y-%m-%d" "$DATE" "+%-d" 2>/dev/null)
  MONTH_NUM=$(date -j -f "%Y-%m-%d" "$DATE" "+%-m" 2>/dev/null)
  YEAR=$(date -j -f "%Y-%m-%d" "$DATE" "+%Y" 2>/dev/null)
  MM=$(date -j -f "%Y-%m-%d" "$DATE" "+%m" 2>/dev/null)
  DD=$(date -j -f "%Y-%m-%d" "$DATE" "+%d" 2>/dev/null)
  YDAY=$(date -j -v-1d -f "%Y-%m-%d" "$DATE" "+%Y-%m-%d" 2>/dev/null)
  YDAY_NUM=$(date -j -v-1d -f "%Y-%m-%d" "$DATE" "+%-d" 2>/dev/null)
  YDAY_MNUM=$(date -j -v-1d -f "%Y-%m-%d" "$DATE" "+%-m" 2>/dev/null)
else
  # GNU date (Linux / NixOS)
  WEEK_NUM=$(date -d "$DATE" "+%V" 2>/dev/null)
  DOW_NUM=$(date -d "$DATE" "+%u" 2>/dev/null)
  DAY_NUM=$(date -d "$DATE" "+%-d" 2>/dev/null)
  MONTH_NUM=$(date -d "$DATE" "+%-m" 2>/dev/null)
  YEAR=$(date -d "$DATE" "+%Y" 2>/dev/null)
  MM=$(date -d "$DATE" "+%m" 2>/dev/null)
  DD=$(date -d "$DATE" "+%d" 2>/dev/null)
  YDAY=$(date -d "$DATE - 1 day" "+%Y-%m-%d" 2>/dev/null)
  YDAY_NUM=$(date -d "$DATE - 1 day" "+%-d" 2>/dev/null)
  YDAY_MNUM=$(date -d "$DATE - 1 day" "+%-m" 2>/dev/null)
fi

DOW_NAMES=("" "Понедельник" "Вторник" "Среда" "Четверг" "Пятница" "Суббота" "Воскресенье")
# Month names and the yesterday heading come from the language catalog (WP-610 F9);
# all keys are read here, before anything is written.
MONTH_NAMES=("")
for _m in 1 2 3 4 5 6 7 8 9 10 11 12; do
  MONTH_NAMES+=("$(i18n_msg "format.month_genitive.$_m")") || { echo "FATAL: month names missing from the language catalog" >&2; exit 1; }
done
DOW_RU="${DOW_NAMES[$DOW_NUM]}"
MONTH_RU="${MONTH_NAMES[$MONTH_NUM]}"
YDAY_MONTH_RU="${MONTH_NAMES[$YDAY_MNUM]}"
YESTERDAY_HEADING=$(i18n_msg format.dayplan.yesterday "$YDAY_NUM" "$YDAY_MONTH_RU") || { echo "FATAL: yesterday heading missing from the language catalog" >&2; exit 1; }

# --- YAML reader: parse config once, then do pure-bash lookup per call ---
# _YAML_KEYS / _YAML_VALS are parallel arrays built by a single python3 invocation.
#
# WP-7 DOSCAF1 (2026-07-04): the field separator between key and value used to be
# \x01 (introduced 2026-06-26, commit 043864e). /bin/bash on this machine is 3.2.57
# (macOS's frozen pre-GPLv3 build) — verified live that `IFS=$'\x01' read -r k v`
# NEVER splits on that byte under 3.2, in a heredoc, a pipe, or a file-read alike;
# the whole "key+value" glob lands in $k and $v stays empty. Every read_yaml() call
# has therefore returned "" for every real key since 2026-06-26, so every render_*()
# gated on a config flag (news.enabled here, but the same mechanism backs video/
# pomodoro/budget_spread) has been silently taking its "unset" branch regardless of
# what day-rhythm-config.yaml actually says. \x1f (ASCII Unit Separator) splits
# correctly under 3.2 too, per peer-review (kimi-headless, 2026-07-04) — it's the
# stronger choice over a plain tab, which is ordinary whitespace and could
# legitimately appear inside a YAML scalar; \x1f exists specifically to delimit
# fields and cannot occur in a meaningful config value.
_YAML_KEYS=()
_YAML_VALS=()
if [ -f "$CONFIG" ] && command -v python3 >/dev/null 2>&1; then
  while IFS=$'\x1f' read -r k v; do
    _YAML_KEYS+=("$k")
    _YAML_VALS+=("$v")
  done < <(python3 -c "
import yaml, sys

def flatten(d, prefix=''):
    for k, v in (d or {}).items():
        full = f'{prefix}{k}'
        if isinstance(v, dict):
            yield from flatten(v, full + '.')
        else:
            yield full, '' if v is None else str(v)

# A bare 'except: pass' here made EVERY read_yaml() lookup silently return '' on
# any parse error too — config breakage and deliberate opt-out became
# indistinguishable. Emit an explicit ok/error sentinel instead (bug-2026-06-05,
# bug-2026-06-09, bug-2026-07-04).
try:
    with open('$CONFIG') as f:
        d = yaml.safe_load(f) or {}
    for k, v in flatten(d):
        print(k + '\x1f' + v)
    print('__yaml_parse_ok__\x1ftrue')
except Exception as e:
    print('__yaml_parse_ok__\x1ffalse')
    print('__yaml_parse_error__\x1f' + str(e).replace(chr(10), ' ')[:200])
" 2>/dev/null)
fi

read_yaml() {
  local key="$1" i
  for i in "${!_YAML_KEYS[@]}"; do
    if [ "${_YAML_KEYS[$i]}" = "$key" ]; then
      echo "${_YAML_VALS[$i]}"
      return
    fi
  done
}

# YAML_PARSE_OK=false covers both a parse exception (see sentinel above) and the
# block above being skipped entirely (config missing / no python3) — either way,
# every read_yaml() result for this run is unreliable and callers must say so.
YAML_PARSE_OK="$(read_yaml "__yaml_parse_ok__")"
YAML_PARSE_ERROR="$(read_yaml "__yaml_parse_error__")"
if [ -z "$YAML_PARSE_OK" ]; then
  YAML_PARSE_OK="false"
  YAML_PARSE_ERROR="$CONFIG not found or python3 unavailable"
fi

# Calendar ids for the day plan come from day_open.calendar_ids in the settings
# file outside git: personal addresses and calendar ids do not belong in this
# open repository (WP-526 F22). Empty list = all available calendars; an
# unreadable config is reported, not taken for "empty".
render_calendar_ids() {
  local ids rc=0
  ids=$(python3 - "$CONFIG" 2>&1 <<'PY'
import sys, yaml
with open(sys.argv[1]) as f:
    d = yaml.safe_load(f) or {}
for cid in (d.get("day_open") or {}).get("calendar_ids") or []:
    print(f"  - {cid}")
PY
  ) || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "  - (календари не прочитаны из $CONFIG: ${ids##*$'\n'}; спросить пилота, какие календари смотреть)"
  elif [ -z "$ids" ]; then
    echo "  - все доступные календари (day_open.calendar_ids пуст)"
  else
    printf '%s\n' "$ids"
  fi
}

# --- Deterministic context extractors (WP-7 DAP: strategy + day-close) ---
extract_day_close_carry_over() {
  local yday="$1"
  local sessions_dir="${IWE_SESSIONS_ROOT:-$IWE/MC-sessions}"  # WP-526 Ф2
  local month="${yday:0:7}"
  local carry_over=""

  # 1. Peer-session day-close report.md
  local dc_report
  dc_report=$(find "$sessions_dir/$month" -maxdepth 2 -type f -name "report.md" 2>/dev/null | grep -F "${yday}-" | grep -F "day-close" | head -1)
  if [ -z "$dc_report" ]; then
    dc_report=$(find "$sessions_dir/$month" -maxdepth 1 -type f -name "${yday}-day-close.md" 2>/dev/null | head -1)
  fi
  if [ -n "$dc_report" ] && [ -f "$dc_report" ]; then
    carry_over=$(awk '
      /^## [0-9]+\. Открытые вопросы/ || /^## Открытые вопросы/ { found=1; next }
      /^## [0-9]+\. / && found { exit }
      /^## / && found && !(/^## [0-9]+\. Открытые вопросы/ || /^## Открытые вопросы/) { exit }
      found { print }
    ' "$dc_report" | sed '/^$/d' | head -20)
    if [ -n "$carry_over" ]; then
      echo "$carry_over"
      return 0
    fi
  fi

  # 2. Yesterday DayPlan archive: section "Завтра начать с"
  local ydayplan="$IWE/${IWE_GOVERNANCE_REPO:-DS-strategy}/archive/day-plans/DayPlan ${yday}.md"
  if [ -f "$ydayplan" ]; then
    carry_over=$(awk '
      /Завтра начать с/ { found=1; next }
      found && /^## / { exit }
      found && /^<\/details>/ { exit }
      found { print }
    ' "$ydayplan" | sed '/^$/d' | head -10)
    if [ -n "$carry_over" ]; then
      echo "$carry_over"
      return 0
    fi
  fi

  echo "нет (Day Close за $yday не найден)"
}

extract_strategy_context() {
  local week_num="$1"
  local sessions_dir="${IWE_SESSIONS_ROOT:-$IWE/MC-sessions}"  # WP-526 Ф2
  local strategy_file=""

  # 1. Strategy session markdown. Search current AND previous month: the session for a
  # week usually happens at week start, which can fall in the prior month (W27 session
  # was 2026-06-29, but Day Open runs in 2026-07 — the old current-month-only search
  # missed it and printed "не найден").
  local strategy_file d
  for d in "$(date -j -v-0m -f "%Y-%m-%d" "$DATE" "+%Y-%m" 2>/dev/null || date -d "$DATE" "+%Y-%m" 2>/dev/null)" \
           "$(date -j -v-1m -f "%Y-%m-%d" "$DATE" "+%Y-%m" 2>/dev/null || date -d "$DATE -1 month" "+%Y-%m" 2>/dev/null)"; do
    [ -n "$d" ] || continue
    local md="$sessions_dir/$d"
    [ -d "$md" ] || continue
    strategy_file=$(find "$md" -maxdepth 1 -type f -iname "*strategy*W${week_num}*.md" 2>/dev/null | sort | tail -1)
    [ -n "$strategy_file" ] && break
  done

  if [ -n "$strategy_file" ] && [ -f "$strategy_file" ]; then
    # Extract the first matching priorities-like section. This session format uses
    # "## Ключевые решения" rather than "## Приоритеты", so accept both.
    local priorities
    priorities=$(awk '
      /^## (Приоритеты|Ключевые решения)/ { found=1; next }
      /^## / && found { exit }
      found { print }
    ' "$strategy_file" | sed '/^$/d' | head -12)
    if [ -n "$priorities" ]; then
      echo "$priorities"
      return 0
    fi
  fi

  # 2. Fallback: pull R-goal / ТОС / priority lines from WeekPlan (formats vary).
  # Glob tolerates both naming conventions — "WeekPlan W{N} ..." (pre-27.07) and
  # "WeekPlan {year}-W{N} ... (night-cycle)" (week-open-orchestrator.sh) — newest
  # by mtime wins, probe artifacts excluded (same defense as day-open-pipeline.sh).
  local weekplan
  weekplan=$(ls -t "$IWE/${IWE_GOVERNANCE_REPO:-DS-strategy}/current"/WeekPlan\ *W"${week_num}"*.md 2>/dev/null | grep -v '(probe)' | head -1)
  if [ -n "$weekplan" ] && [ -f "$weekplan" ]; then
    local tos
    tos=$(grep -E "^\s*[-*]\s*(П[0-9]+|ТОС|R[0-9])" "$weekplan" 2>/dev/null | head -10)
    if [ -n "$tos" ]; then
      echo "$tos"
      return 0
    fi
  fi

  echo "не найден"
}

read_morning_priorities() {
  local prio_file="$IWE/${IWE_GOVERNANCE_REPO:-DS-strategy}/current/priorities.yaml"

  if [ ! -f "$prio_file" ]; then
    return 0
  fi

  # Stale check (>= 3 days)
  local last_updated stale_warn=""
  last_updated=$(grep "^last_updated:" "$prio_file" 2>/dev/null | sed 's/last_updated:[[:space:]]*//' | tr -d '"' | head -1)
  if [ -n "$last_updated" ]; then
    local today_epoch last_epoch diff_days
    today_epoch=$(date +%s)
    last_epoch=$(date -j -f "%Y-%m-%d" "$last_updated" +%s 2>/dev/null \
      || date -d "$last_updated" +%s 2>/dev/null || echo 0)
    if [ "$last_epoch" -gt 0 ]; then
      diff_days=$(( (today_epoch - last_epoch) / 86400 ))
      if [ "$diff_days" -ge 3 ]; then
        stale_warn="⚠️ приоритеты устарели: обновлены $last_updated (${diff_days}д назад) — обнови priorities.yaml"
      fi
    fi
  fi

  local wps
  wps=$(awk '
    /^today:/ { found=1; next }
    /^[^[:space:]]/ && found { exit }
    found && /^[[:space:]]*-/ {
      gsub(/^[[:space:]]*-[[:space:]]*/,"")
      print "- "$0
    }
  ' "$prio_file" 2>/dev/null)

  if [ -z "$wps" ]; then
    return 0
  fi

  [ -n "$stale_warn" ] && echo "$stale_warn"
  echo "$wps"
}

# --- Strategy_day guard (Ф6 WP-264) ---
# Если сегодня strategy_day → не генерировать DayPlan (SKILL.md шаг 4).
# Возвращает exit 2; extension обрабатывает этот код и выводит сообщение Claude.
# DAY_OPEN_FORCE_STRATEGY_DAY=1 bypasses the guard without changing default behavior —
# needed by week-open-day-section-patch.sh (WP-484 Ф3), which reuses this same
# scaffold to build the "Открытие дня" section inside WeekPlan on strategy_day.
STRATEGY_DAY_NAME=$(read_yaml "day_open.strategy_day" || true)
case "${STRATEGY_DAY_NAME:-monday}" in
  monday)    STRATEGY_DOW=1 ;;
  tuesday)   STRATEGY_DOW=2 ;;
  wednesday) STRATEGY_DOW=3 ;;
  thursday)  STRATEGY_DOW=4 ;;
  friday)    STRATEGY_DOW=5 ;;
  saturday)  STRATEGY_DOW=6 ;;
  sunday)    STRATEGY_DOW=7 ;;
  *)         STRATEGY_DOW=0 ;;
esac
if [ "${DOW_NUM:-0}" = "$STRATEGY_DOW" ] && [ "${DAY_OPEN_FORCE_STRATEGY_DAY:-0}" != "1" ]; then
  exit 2
fi

# --- Section: Pomodoro/ритм ---
render_pomodoro() {
  local work brk long n
  work=$(read_yaml "pomodoro.work_minutes")
  brk=$(read_yaml "pomodoro.break_minutes")
  long=$(read_yaml "pomodoro.long_break_minutes")
  n=$(read_yaml "pomodoro.sessions_before_long_break")
  echo "**Помидорки:** ${work:-?} мин работа / ${brk:-?} мин перерыв / ${long:-?} мин длинный после ${n:-?} сессий"
}

# --- Section: Видео (новые сегодня) ---
render_video() {
  local enabled
  enabled=$(read_yaml "video.enabled")
  if [ "$enabled" != "True" ]; then
    echo "> \`video.enabled: false\` в \`day-rhythm-config.yaml\` — секция выключена. Нет данных."
    return
  fi
  local dirs=("$HOME/Documents/Zoom" "$HOME/Documents/Телемост" "$HOME/Видеозаписи Телемост")
  local count=0 any_dir_seen=0
  for d in "${dirs[@]}"; do
    [ -d "$d" ] || continue
    any_dir_seen=1
    local n
    n=$(find "$d" -mtime 0 \( -name "*.mp4" -o -name "*.mov" -o -name "*.webm" -o -name "*.m4a" -o -name "*.mp3" \) 2>/dev/null | wc -l | tr -d ' ')
    count=$((count + n))
  done
  if [ "$any_dir_seen" -eq 0 ]; then
    # Day Open runs server-primary (WP-484) — recording folders live on the Mac only,
    # this host can't see them. Explicit no-data beats a false "0 recordings".
    echo "> нет данных — папки записи (Zoom/Телемост) не видны из этого окружения (Открытие дня сервер-primary, проверка доступна только с мака)"
  elif [ "$count" -eq 0 ]; then
    echo "**Видео:** 0 новых записей сегодня"
  else
    echo "**Видео:** $count новых записей сегодня (директории: Zoom / Телемост / Видеозаписи Телемост)"
  fi
}

# DOC5/DOC10 (WP-7): секция «Мир» рендерится ВСЕГДА.
# При news.enabled: false — секция содержит явное «выключено», не опускается.
# При true — данные из server-news.sh или PENDING-маркеры.
# DOC5/DOC10 (WP-7) + WP-7 DOSCAF1 (2026-07-04): секция «Мир» рендерится ВСЕГДА —
# never a silent `return 0` (violates the no-silent-skip invariant at the top of this
# file). Three explicit states: config didn't parse at all / news.enabled: false /
# enabled (data from server-news.sh or PENDING-маркеры).
render_world() {
  local enabled
  echo "<details>"
  echo "<summary><b>Мир</b></summary>"
  echo ""
  if [ "$YAML_PARSE_OK" != "true" ]; then
    echo "> ⚠️ \`day-rhythm-config.yaml\` не распарсился ($YAML_PARSE_ERROR) — не удалось прочитать \`news.enabled\`. Нет данных, пока конфиг не починен."
    echo ""
    echo "</details>"
    return 0
  fi
  enabled=$(read_yaml "news.enabled")
  if [ "$enabled" != "True" ]; then
    echo "> \`news.enabled: false\` в \`day-rhythm-config.yaml\` — секция выключена. Нет данных."
    echo ""
    echo "</details>"
    return 0
  fi
  # Ф32 п.1 (WP-484, 31.07): пустой/упавший источник раньше давал непроходимую пару
  # проверок (News Lens требует заполненный Вывод, «Мир без URL» запрещает вывод без
  # ссылок) — LLM «решал» это галлюцинациями. Теперь Вывод остаётся PENDING ТОЛЬКО
  # когда есть реальный список новостей; пустой и упавший источники получают
  # детерминированный Вывод «нет данных» — честно и проходимо для обеих проверок.
  local news_out news_rc
  news_out=$(bash "$IWE/scripts/server-news.sh" "$CONFIG" 2>/dev/null); news_rc=$?
  if [ "$news_rc" -eq 0 ] && [ -n "$(printf '%s' "$news_out" | tr -d '[:space:]')" ]; then
    echo "$news_out"
    echo ""
    echo "**Вывод:** <!-- PENDING: news-lens — 2-4 предложения: какие из этих новостей релевантны активным РП. Использовать контекст WeekPlan + WP-Registry. -->"
  elif [ "$news_rc" -eq 0 ]; then
    echo "> нет новых материалов за сегодня (server-news.sh вернул пустой список)"
    echo ""
    echo "**Вывод:** нет данных — источники не вернули новых материалов."
  else
    echo "<!-- PENDING: world — RSS feeds недоступны (server-news.sh завершился с ошибкой). Каждый пункт = markdown URL. -->"
    echo ""
    echo "> ⚠️ RSS-фиды недоступны — пометить 🔴 в «Требует внимания»."
    echo ""
    echo "**Вывод:** нет данных — RSS-источники недоступны (server-news.sh упал)."
  fi
  echo ""
  echo "</details>"
}

# --- Section: Здоровье платформы (feedback-triage report) ---
render_bot_qa() {
  local file="$IWE/DS-agent-workspace/scheduler/feedback-triage/$DATE.md"
  if [ -f "$file" ]; then
    awk '/^\*\*Дельта/,/^### ✏️/' "$file" 2>/dev/null | head -40
    echo
    echo "*Полный отчёт: \`$file\`*"
  else
    if [ "${TRIAGE_PF:-unknown}" = "fail" ]; then
      echo "**Дельта:** ⚠️ Отчёт feedback-triage за $DATE отсутствует. Scheduler, вероятно, не запущен (простой ≥1 дня)."
    elif [ "${TRIAGE_PF:-unknown}" = "disabled" ]; then
      echo "**Дельта:** feedback-triage не установлен на этой машине"
    else
      echo "**Дельта:** нет данных (отчёт за $DATE отсутствует)"
    fi
    echo
    echo "| Метрика | Значение |"
    echo "|---------|----------|"
    echo "| Сегодня | нет данных |"
    echo "| Urgent | нет данных |"
  fi
  echo
  # Шаг 5 SKILL: core smoke синхронно. Раньше оставлялся PENDING-placeholder (bug-2026-06-12).
  local smoke_script="$IWE/${IWE_GOVERNANCE_REPO:-DS-strategy}/scripts/day-open-smoke.sh" smoke_json
  if [ -f "$smoke_script" ]; then
    smoke_json=$(bash "$smoke_script" 2>/dev/null)
    if [ -n "$smoke_json" ]; then
      echo "**Smoke-tests:** \`$smoke_json\`"
    else
      echo "**Smoke-tests:** скрипт вернул пусто — проверить \`$smoke_script\`"
    fi
  else
    echo "**Smoke-tests:** скрипт не найден (\`$smoke_script\`)"
  fi
}

# Portable per-call timeout — no `timeout`/`gtimeout` dependency (often missing on
# macOS, see issue #230). Bounds a backgrounded command to $2 seconds; on timeout,
# kills it and returns whatever it had already written to stdout.
# Usage: run_bounded <seconds> <cmd...>
run_bounded() {
  local secs="$1"; shift
  local out_file start
  out_file=$(mktemp)
  ("$@" >"$out_file" 2>/dev/null) &
  local pid=$!
  start=$SECONDS
  while kill -0 "$pid" 2>/dev/null; do
    sleep 0.2
    [ $((SECONDS - start)) -ge "$secs" ] && { kill "$pid" 2>/dev/null; break; }
  done
  wait "$pid" 2>/dev/null
  cat "$out_file"
  rm -f "$out_file"
}

# iwe_repo_dirs — печатает поддиректории с .git, дедуплицированные по реальному
# физическому пути. Без этого repo-symlink алиас (напр. DS-strategy → DS-my-strategy
# на tsekh-1, оставлен как compat-шим после переименования репозитория) считается
# отдельным репозиторием наравне с оригиналом — двойные строки в таблицах активности,
# завышенный вдвое счётчик коммитов в «Итогах вчера» (найдено 2026-07-17).
iwe_repo_dirs() {
  local repo real seen=""
  for repo in "$@"; do
    [ -d "$repo/.git" ] || continue
    real=$(cd -P "$repo" 2>/dev/null && pwd) || continue
    case " $seen " in
      *" $real "*) continue ;;
    esac
    seen="$seen $real"
    echo "$repo"
  done
}

# --- Section: Новые задачи в репозиториях (issue sweep, 2 дня) ---
# Сигнальный канал из day-open/SKILL.md:54 (раньше был только в спеке, не в коде).
# Ленивый: кэш 1ч + fallback при недоступности gh — не ломает pipeline (требование peer-сессии 2026-06-04-32).
# Каждый `gh issue list` ограничен $ISSUE_SWEEP_TIMEOUT секунд (issue #241: на WSL2
# один зависший сетевой вызов без тайм-бокса вешал весь sweep на 180с+ без вывода).
render_repo_issues() {
  command -v gh >/dev/null 2>&1 || { echo "_gh CLI недоступен — обзор задач пропущен._"; return; }
  local cache="/tmp/iwe-issue-sweep-$DATE.md"
  if [ -f "$cache" ] && [ -n "$(find "$cache" -mmin -60 2>/dev/null)" ]; then
    cat "$cache"; return
  fi
  # issue #241 (остаточная дыра): gh auth status делает сетевой запрос к GitHub API
  # для валидации токена — на WSL2 с проблемной сетью может зависнуть тем же классом
  # бага, что уже закрыт для gh issue list ниже. run_bounded не пробрасывает exit-код
  # обёрнутой команды (возвращает статус cat/rm) — поэтому результат передаём через
  # маркер в stdout, а не через "if ! run_bounded ...".
  local auth_ok
  auth_ok=$(run_bounded "${ISSUE_SWEEP_TIMEOUT:-10}" bash -c "gh auth status >/dev/null 2>&1 && echo ok")
  if [ "$auth_ok" != "ok" ]; then
    echo "_gh не авторизован или GitHub недоступен — обзор задач пропущен (проверьте \`gh auth login\` и сеть)._"; return
  fi
  local since
  since=$(date -v-2d +%Y-%m-%d 2>/dev/null || date -d "2 days ago" +%Y-%m-%d 2>/dev/null)
  [ -z "$since" ] && { echo "_не удалось вычислить дату фильтра — пропуск._"; return; }
  local out="" any=0 repo slug rows stale_count stale_url
  while IFS= read -r repo; do
    git -C "$repo" remote get-url origin 2>/dev/null | grep -qi github || continue
    slug=$(basename "$repo")
    # New issues (last 2 days)
    rows=$(run_bounded "${ISSUE_SWEEP_TIMEOUT:-10}" bash -c \
      "cd '$repo' && gh issue list --state open --search 'created:>=$since' \
       --json number,title --jq '.[] | \"| #\(.number) | \(.title) |\"'")
    if [ -n "$rows" ]; then
      out="${out}\n**${slug} (новые):**\n\n| # | Заголовок |\n|---|---|\n${rows}\n"
      any=1
    fi
    # Stale issues: open + labeled stale-unattended (pipeline gap fix, issue #pipeline)
    stale_count=$(run_bounded "${ISSUE_SWEEP_TIMEOUT:-10}" bash -c \
      "cd '$repo' && gh issue list --state open --label 'stale-unattended' --json number --jq 'length'")
    [ -z "$stale_count" ] && stale_count=0
    if [ "${stale_count:-0}" -gt 0 ] 2>/dev/null; then
      local remote_url
      remote_url=$(git -C "$repo" remote get-url origin 2>/dev/null \
                   | sed 's|git@github.com:|https://github.com/|; s|\.git$||')
      stale_url="${remote_url}/issues?q=is:open+label:stale-unattended"
      out="${out}\n⚠️ **${slug}:** ${stale_count} старых issues без движения → [открыть фильтр](${stale_url})\n"
      any=1
    fi
  done < <(iwe_repo_dirs "$IWE"/*/)
  if [ "$any" = "1" ]; then
    printf "%b" "$out" | tee "$cache"
  else
    echo "Новых задач за 2 дня нет. Зависших (stale-unattended) тоже нет." | tee "$cache"
  fi
}

# --- Section: Обзор активности по всем репо (коммиты, 2 дня) — WP-5 Ф 2026-06-11 П2 ---
# Дополняет issue-sweep: что менялось в каждом репо (включая Шаблон IWE / FMT),
# а не только новые issues. Сигнал «где шла работа» для плана дня/недели.
render_repo_activity() {
  local since out="" any=0 repo slug n last
  since=$(date -v-2d +%Y-%m-%d 2>/dev/null || date -d "2 days ago" +%Y-%m-%d 2>/dev/null)
  [ -z "$since" ] && { echo "_не удалось вычислить дату фильтра — пропуск._"; return; }
  out="| Репозиторий | Коммитов (2д) | Последний |\n|---|---|---|\n"
  while IFS= read -r repo; do
    slug=$(basename "$repo")
    n=$(git -C "$repo" log --since="$since 00:00:00" --oneline 2>/dev/null | wc -l | tr -d ' ')
    [ "${n:-0}" -eq 0 ] && continue
    last=$(git -C "$repo" log -1 --format='%s' 2>/dev/null | cut -c1-50)
    out="${out}| ${slug} | ${n} | ${last} |\n"
    any=1
  done < <(iwe_repo_dirs "$IWE"/*/)
  if [ "$any" = "1" ]; then
    printf "%b" "$out"
  else
    echo "Активности в репозиториях за 2 дня нет."
  fi
}

# --- Section: IWE за ночь (светофор) ---
render_iwe_status() {
  echo "| Подсистема | Статус | Детали |"
  echo "|------------|--------|--------|"

  # Per-role launchd agents (старый com.exocortex.scheduler отключён с марта 2026)
  # com.strategist.morning намеренно отключён 2026-06-13 (bug-2026-06-12-day-open-dual-writer-race.md):
  # сервер = единственный владелец Day Open. На Mac владельцем конвейера Day Open теперь
  # является com.iwe.day-open (WP-356). Проверяем его + остальные per-role агенты.
  if command -v launchctl &>/dev/null; then
    local agents_bad=""
    for agent in com.iwe.day-open com.strategist.notereview com.pulse.daily com.aisystant.profiler.recalculate; do
      local line status
      line=$(launchctl list 2>/dev/null | awk -v a="$agent" '$3==a{print}')
      [ -z "$line" ] && { agents_bad="$agents_bad $agent(missing)"; continue; }
      status=$(echo "$line" | awk '{print $2}')
      [ "$status" != "0" ] && [ "$status" != "-" ] && agents_bad="$agents_bad $agent(exit=$status)"
    done
    if [ -z "$agents_bad" ]; then
      echo "| LaunchAgents | 🟢 | per-role агенты OK |"
    else
      echo "| LaunchAgents | 🟡 |${agents_bad} |"
    fi
  elif [ "$(uname -s)" = "Darwin" ]; then
    echo "| LaunchAgents | ⚪ | launchctl недоступен |"
  else
    # Day Open runs server-primary (WP-484) — no launchd on the Linux host, so this
    # check can't reach the Mac's agents. Explicit no-data beats a silent ⚪.
    echo "| LaunchAgents | ⚪ | нет данных — проверка мак-агентов недоступна с сервера (Открытие дня сервер-primary) |"
  fi

  # template-sync (FMT last commit)
  if [ -d "$IWE/FMT-exocortex-template/.git" ]; then
    local fmt_last
    fmt_last=$(git -C "$IWE/FMT-exocortex-template" log -1 --format="%cr" 2>/dev/null || echo "?")
    echo "| template-sync | 🟢 | FMT last commit: $fmt_last |"
  else
    echo "| template-sync | 🔴 | FMT не найден |"
  fi

  # Scout findings
  if [ "${SCOUT_PF:-unknown}" = "ok" ]; then
    local scout_dir="$IWE/DS-agent-workspace/scout/results/$YEAR/$MM/$DD"
    if [ -d "$scout_dir" ]; then
      local findings=0 captures=0
      [ -f "$scout_dir/report.md" ] && findings=$(grep -c '^### ' "$scout_dir/report.md" 2>/dev/null || echo 0)
      [ -f "$scout_dir/capture-candidates.md" ] && captures=$(grep -c '^### ' "$scout_dir/capture-candidates.md" 2>/dev/null || echo 0)
      echo "| Scout | 🟢 | $findings находок, $captures capture-кандидатов |"
    else
      echo "| Scout | 🟡 | нет отчёта на $DATE |"
    fi
  elif [ "${SCOUT_PF:-unknown}" = "fail" ]; then
    local last_log
    last_log=$(ls -t "$IWE/DS-autonomous-agents/logs/scout-"*.log 2>/dev/null | head -1 || echo "")
    if [ -n "$last_log" ]; then
      local last_date
      last_date=$(basename "$last_log" | grep -oE '[0-9]{4}-[0-9]{2}-[0-9]{2}')
      echo "| Scout | 🔴 | нет отчёта на $DATE. Последний лог: $last_date (>20 дней простоя) — диагностика службы |"
    else
      echo "| Scout | 🔴 | нет отчёта на $DATE. Логи не найдены — служба не настроена |"
    fi
  elif [ "${SCOUT_PF:-unknown}" = "disabled" ]; then
    echo "| Scout | ⚪ | не установлен на этой машине |"
  else
    echo "| Scout | 🟡 | статус Scout не определён (preflight unavailable) |"
  fi

  # Scheduler / feedback-triage healthcheck с failure mode A/B/C
  # see: peer-сессия 2026-05-30-07-gap-list-day-open подэтап 4
  # Mode A — cron не запущен (нет юнита, нет логов 7+ дней)
  # Mode B — cron запустился, отчёт пустой (всё чисто, жалоб нет) = норм 🟢
  # Mode C — юнит загружен, но cron ещё не сработал (grace window до 06:30) = 🟡 pending
  local triage_file="$IWE/DS-agent-workspace/scheduler/feedback-triage/$DATE.md"
  local watchdog_log="$HOME/logs/synchronizer/feedback-watchdog-$DATE.log"
  local feedback_triage_log="$IWE/${IWE_GOVERNANCE_REPO:-DS-strategy}/logs/feedback-triage.log"
  local last_watchdog_log
  last_watchdog_log=$(ls -t "$HOME/logs/synchronizer/feedback-watchdog-"*.log 2>/dev/null | head -1 || echo "")
  local last_feedback_triage_log
  last_feedback_triage_log=$(ls -t "$IWE/${IWE_GOVERNANCE_REPO:-DS-strategy}/logs/feedback-triage"*.log 2>/dev/null | head -1 || echo "")
  # Фактический артефакт triage на этом хосте -- markdown-отчёт в этой папке
  # (та же, что $triage_file выше), а не .log двух переменных над этой строкой:
  # их имена/пути устарели относительно реального пайплайна (найдено 19.10).
  # Сортировка по имени файла (YYYY-MM-DD.md), не по mtime (`ls -t`): несвязанный
  # ночной процесс трогает старые файлы в этой папке, mtime там не монотонен
  # с реальной датой отчёта (найдено 19.10 -- сентябрьский файл "новее" сегодняшнего).
  local last_triage_report
  last_triage_report=$(ls "$IWE/DS-agent-workspace/scheduler/feedback-triage/"*.md 2>/dev/null | sort | tail -1 || echo "")
  local has_launchd_unit=false
  if launchctl list 2>/dev/null | grep -qE "iwe\.(scheduler|feedback-watchdog|synchronizer|feedback-triage)"; then
    has_launchd_unit=true
  fi

  # Grace window: feedback-triage запускается в 06:00, до 06:30 отсутствие отчёта — норма
  local current_hour current_min in_grace_window=false
  current_hour=$(date +%H)
  current_min=$(date +%M)
  if [ "$current_hour" -lt 6 ] || { [ "$current_hour" -eq 6 ] && [ "$current_min" -lt 30 ]; }; then
    in_grace_window=true
  fi

  if [ -f "$triage_file" ] || [ -f "$watchdog_log" ] || [ -f "$feedback_triage_log" ]; then
    # Mode B-1: отчёт/лог за сегодня есть → норм
    echo "| Scheduler/триаж | 🟢 | отчёт/лог за $DATE присутствует (Mode B норм) |"
  elif [ "$has_launchd_unit" = "true" ] && [ "$in_grace_window" = "true" ]; then
    # Mode C: юнит загружен, но cron ещё не сработал (до 06:30)
    echo "| Scheduler/триаж | 🟡 | Mode C: юнит загружен, ожидание cron (06:00) — grace window до 06:30 |"
  elif [ -n "$last_triage_report" ] || [ -n "$last_watchdog_log" ] || [ -n "$last_feedback_triage_log" ]; then
    # Mode B-2: есть свежий лог/отчёт < 2 дней → норм (тишина = нет жалоб). Раньше
    # требовала has_launchd_unit, которая на systemd-хостах (нет launchctl)
    # всегда false -- 7 недель подряд ложного Mode A при реально живом триаже.
    local last_log_age_days=-1
    local last_log_file=""
    if [ -n "$last_triage_report" ]; then
      last_log_file="$last_triage_report"
    elif [ -n "$last_feedback_triage_log" ]; then
      last_log_file="$last_feedback_triage_log"
    else
      last_log_file="$last_watchdog_log"
    fi
    if [ -n "$last_log_file" ]; then
      local last_log_epoch
      if [ "$last_log_file" = "$last_triage_report" ]; then
        # Дата отчёта -- само имя файла (YYYY-MM-DD.md), не mtime (см. находку
        # 19.10 над выбором last_triage_report выше).
        last_log_epoch=$(date -d "$(basename "$last_log_file" .md)" +%s 2>/dev/null || echo 0)
      else
        # WP-537: GNU stat -f leaks garbage on Linux (filesystem-status mode, not
        # a format flag) -- GNU form first so it short-circuits before BSD form runs.
        last_log_epoch=$(stat -c %Y "$last_log_file" 2>/dev/null || stat -f %m "$last_log_file" 2>/dev/null || echo 0)
      fi
      last_log_age_days=$(( ( $(date +%s) - last_log_epoch ) / 86400 ))
    fi
    if [ "$last_log_age_days" -le 1 ] || [ "$last_log_age_days" -eq -1 ]; then
      echo "| Scheduler/триаж | 🟢 | Mode B: feedback-triage зарегистрирован, последний лог присутствует (нет жалоб = тишина) |"
    else
      echo "| Scheduler/триаж | 🟡 | Mode B: feedback-triage зарегистрирован, но лог не обновлялся ${last_log_age_days}д — возможно cron skipped |"
    fi
  else
    # Mode A: cron не запущен (нет юнита в launchctl) + нет свежих логов
    local last_log_age_days="∞"
    if [ -n "$last_feedback_triage_log" ]; then
      # WP-537: GNU stat -f leaks garbage on Linux -- GNU form first.
      last_log_age_days=$(( ( $(date +%s) - $(stat -c %Y "$last_feedback_triage_log" 2>/dev/null || stat -f %m "$last_feedback_triage_log" 2>/dev/null || echo 0) ) / 86400 ))
    elif [ -n "$last_watchdog_log" ]; then
      last_log_age_days=$(( ( $(date +%s) - $(stat -c %Y "$last_watchdog_log" 2>/dev/null || stat -f %m "$last_watchdog_log" 2>/dev/null || echo 0) ) / 86400 ))
    fi
    echo "| Scheduler/триаж | 🔴 | **Mode A** (cron не отработал): юнит feedback-triage не зарегистрирован в launchctl, последний лог ${last_log_age_days}д назад |"

    # Auto-create incident-файл если ещё нет за сегодня
    local incident_file="$IWE/${IWE_GOVERNANCE_REPO:-DS-strategy}/inbox/INCIDENT-scheduler-cron-not-fired-$DATE.md"
    if [ ! -f "$incident_file" ]; then
      mkdir -p "$IWE/${IWE_GOVERNANCE_REPO:-DS-strategy}/inbox"
      cat > "$incident_file" <<INCEOF
---
type: incident
incident_id: INC-$DATE-scheduler-cron-not-fired
severity: critical
opened: $DATE
detected_by: day-open-scaffold.sh (auto Mode A)
mode: A (cron не запущен)
status: open
owner: pilot
related_wp: WP-7, WP-178, WP-356
auto_generated: true
---

# Инцидент: scheduler/feedback-watchdog не запущен ($DATE)

## Симптом (auto-detected)

- launchctl: юнит \`iwe.scheduler\` или \`iwe.feedback-watchdog\` отсутствует
- Последний лог \`~/logs/synchronizer/feedback-watchdog-*.log\` старше 24ч (или отсутствует)
- Mode A классификация (см. peer-сессия 2026-05-30-07 §Gap 3)

## Action items

1. Проверить \`~/Library/LaunchAgents/\` на наличие plist
2. \`bash $IWE/${IWE_GOVERNANCE_REPO:-DS-strategy}/scripts/install-launchd.sh\` для регистрации
3. Запустить руками: \`bash \${IWE_SCHEDULER_PATH:-$IWE/scripts/scheduler.sh} --dry-run\`

## Auto-generation note

Этот файл создан автоматически day-open-scaffold.sh при каждом обнаружении Mode A.
Если решено отложить fix — поставить \`status: deferred\` и убрать \`auto_generated\` поле, чтобы скаффолд не перезаписывал контекст.
INCEOF
    fi
  fi

  # gate_log активность (Ф1 проверка)
  local gate_log="$IWE/.claude/logs/gate_log.jsonl"
  if [ -f "$gate_log" ]; then
    local recent
    recent=$(awk -v d="$DATE" '$0 ~ d' "$gate_log" 2>/dev/null | wc -l | tr -d ' ')
    echo "| gate_log | 🟢 | $recent записей за $DATE |"
  else
    echo "| gate_log | 🟡 | $gate_log не найден |"
  fi

  # active-wp freshness
  if [ "${MEMORY_PF:-unknown}" = "ok" ]; then
    echo "| active-wp | 🟢 | актуален (<7 дней) |"
  elif [ "${MEMORY_PF:-unknown}" = "stale" ]; then
    echo "| active-wp | 🟡 | устарел (>7 дней) — обновить через build-active-wp.py |"
  else
    echo "| active-wp | ⚪ | статус не определён |"
  fi

  # update.sh check (FMT)
  # issue #241 (остаточная дыра): вызов делает сетевой ls-remote/fetch внутри —
  # без тайм-бокса тот же класс зависания на WSL2 воспроизводится даже после
  # фикса a3d0b95 (тот фикс закрыл только gh issue list ниже по heredoc).
  if [ -d "$IWE/FMT-exocortex-template" ]; then
    local upd_status
    upd_status=$(run_bounded "${ISSUE_SWEEP_TIMEOUT:-10}" bash -c \
      "cd '$IWE/FMT-exocortex-template' && bash update.sh --check 2>&1 | grep -oE '[0-9]+ обновлен|нет обновлен|актуал' | head -1")
    echo "| Update IWE | 🟢 | ${upd_status:-проверено} |"
  fi

  # Base repos (FPF/SPF/ZP) — fetch + behind count
  for repo in FPF SPF ZP; do
    local d="$IWE/$repo"
    if [ -d "$d/.git" ]; then
      # issue #268: run_bounded не пробрасывает exit-код fetch — результат
      # передаём через маркер в stdout (тот же паттерн, что в render()).
      local fetch_ok
      fetch_ok=$(run_bounded "${ISSUE_SWEEP_TIMEOUT:-10}" \
        bash -c "git -C '$d' fetch --quiet 2>/dev/null && echo ok")
      if [ "$fetch_ok" != "ok" ]; then
        echo "| $repo | 🟡 | upstream не проверен (fetch не удался/тайм-аут) |"
        continue
      fi
      local behind
      behind=$(git -C "$d" rev-list --count HEAD..origin/main 2>/dev/null || echo 0)
      if [ "$behind" -gt 0 ]; then
        echo "| $repo | 🟡 | $behind новых коммитов upstream |"
      else
        echo "| $repo | 🟢 | актуален |"
      fi
    fi
  done
}

# --- Section: Scout (ссылка на отчёт) ---
render_scout() {
  local scout_dir="$IWE/DS-agent-workspace/scout/results/$YEAR/$MM/$DD"
  if [ -d "$scout_dir" ]; then
    local findings=0 captures=0
    [ -f "$scout_dir/report.md" ] && findings=$(grep -c '^### ' "$scout_dir/report.md" 2>/dev/null || echo 0)
    [ -f "$scout_dir/capture-candidates.md" ] && captures=$(grep -c '^### ' "$scout_dir/capture-candidates.md" 2>/dev/null || echo 0)
    echo "> Отчёт за $DAY_NUM $MONTH_RU — $findings находок, $captures capture-кандидатов"
    echo "> **Статус ревью:** ⬜ не проверен"
    echo
    echo "Путь: \`$scout_dir/\`"
  elif [ "${SCOUT_PF:-unknown}" = "disabled" ]; then
    # WP-7 DOC4: DS-agent-workspace отсутствует на этой машине — Scout не установлен, не сбой.
    echo "> Scout не установлен на этой машине — секция неактуальна"
    echo "> **Статус ревью:** — (не установлен)"
  elif [ "${SCOUT_PF:-unknown}" = "ok" ]; then
    # WP-7 DOC4: preflight уже отличил «нет задач в очереди» (NO_TASKS, штатно) от
    # реального сбоя — раньше здесь показывалось то же самое сообщение об аварии.
    echo "> Нет отчёта на $DATE — этой ночью не было задач в очереди сканирования, это штатно"
    echo "> **Статус ревью:** — (нет находок)"
  elif [ "${SCOUT_PF:-unknown}" = "fail" ]; then
    echo "> Нет отчёта на $DATE — Scout не отчитывался, хотя в очереди есть незакрытые задачи (см. «Требует внимания»)"
    echo "> **Статус ревью:** ⬜ требует внимания"
  else
    echo "> Нет отчёта на $DATE — Scout не запускался или ещё не закончил"
    echo "> **Статус ревью:** — (нет находок)"
  fi
}

# --- Section: Разбор заметок (fleeting-notes) ---
# Pilot-only review (2026-07-30, WP-484 F29): lists EVERY note still awaiting the
# pilot's decision — bold "**Title**" (new) plus agent-marked "**Title** 🔄" and
# "**Title** ✅предложено" tails. A note leaves this list only when the pilot's
# decision is recorded in archive/notes/Notes-Archive.md, so undecided notes
# reappear in every DayPlan by construction.
# Empty → "нет неразобранных заметок" without PENDING marker → LLM leaves section alone.
# Otherwise → rows with real titles, PENDING on Тип/Предложение; decision cell is
# the pilot's — rendered as ⏳ and never auto-filled.
# Bold **text** creates no GitHub anchors — links carry no #anchor.
render_fleeting_notes() {
  local notes_file="$IWE/${IWE_GOVERNANCE_REPO:-DS-strategy}/inbox/fleeting-notes.md"
  local archive_file="$IWE/${IWE_GOVERNANCE_REPO:-DS-strategy}/archive/notes/Notes-Archive.md"

  # Every bold-titled note counts as undecided, incl. 🔄 / ✅предложено tails
  local new_notes
  new_notes=$(grep -E '^\*\*[^*]+\*\*[[:space:]]*(🔄|✅предложено.*)?$' "$notes_file" 2>/dev/null \
    | sed -E 's/^\*\*//; s/\*\*[[:space:]]*(🔄|✅предложено.*)?$//')

  # fleeting-notes.md is bot-owned — a resolved note's title is never removed from it, so cross-check the archive.
  local archive_norm=""
  [ -f "$archive_file" ] && archive_norm=$(tr 'Ёё' 'Ее' < "$archive_file")

  local rows=""
  while IFS= read -r title; do
    [ -z "$title" ] && continue
    local title_norm
    title_norm=$(printf '%s' "$title" | tr 'Ёё' 'Ее')
    if [ -n "$archive_norm" ] && printf '%s' "$archive_norm" | grep -qF "$title_norm"; then
      continue
    fi
    # Link to file without anchor — bold text has no GitHub markdown anchor
    rows="${rows}$(printf '| [«%s»](../inbox/fleeting-notes.md) | <!-- PENDING --> | <!-- PENDING --> | ⏳ ждёт пилота |\n' "$title")"
  done <<< "$new_notes"

  if [ -z "$rows" ]; then
    printf '| нет неразобранных заметок | — | — | — |\n'
  else
    printf '%s' "$rows"
  fi
}

# --- Section: Gate-метрики (WP-423 Ф6.4) ---
render_gate_metrics() {
  local script="$IWE/${IWE_GOVERNANCE_REPO:-DS-strategy}/scripts/gate-metrics.sh"
  local log="${HOME}/.iwe/gate-decisions.jsonl"
  echo "<details>"
  echo "<summary><b>Gate-метрики</b></summary>"
  echo ""
  if [ ! -f "$script" ]; then
    echo "> ⚠️ Скрипт gate-metrics.sh не найден: \`$script\`"
  elif [ ! -f "$log" ]; then
    echo "> Лог gate-решений не найден: \`$log\`"
    echo "> Запустите \`iwe-agent-dispatcher.py\` или \`overnight-auditor.sh\`, чтобы появились данные."
  else
    bash "$script" "$log" 2>/dev/null || echo "> ⚠️ gate-metrics.sh завершился с ошибкой"
  fi
  echo ""
  echo "</details>"
}

# --- Section: KE-очередь (отчёты на разбор) ---
# Считает extraction-reports со status: pending-review. Якорь '^status:' обязателен:
# без него grep ловит упоминания статуса в теле отчётов (cross-batch ID awareness, баг-файлы)
# и инфлейтит счёт. Выводит ИМЕНА файлов, не только число — самопроверка для пилота.
# SLA на разбор — ≤24ч (DP.SC.004). Заменил ручной <!-- PENDING -->, где 10.06.2026
# проскользнул ложный «0 pending-review» при реально висящем отчёте (bug-2026-06-10-ke-queue-drift).
render_ke_candidates() {
  local dir="$IWE/${IWE_GOVERNANCE_REPO:-DS-strategy}/inbox/extraction-reports"
  local files
  files=$(grep -l -- '^status:[[:space:]]*pending-review' "$dir"/*.md 2>/dev/null)
  if [ -z "$files" ]; then
    echo "> Очередь чиста — 0 отчётов ожидают разбора."
    return
  fi
  local count
  count=$(printf '%s\n' "$files" | grep -c . )
  echo "> **$count ожидают разбора** (SLA ≤24ч, DP.SC.004) → запустить /apply-captures"
  echo
  printf '%s\n' "$files" | while read -r f; do
    [ -n "$f" ] && echo "- \`$(basename "$f")\`"
  done
}

# --- Section: Content-cleanup backlog (WP-376 surfacing into the plan) ---
# Lists open knowledge-base cleanup signals so the pilot triages them in the plan.
# Open signal = <summary> starts with "CC-NNN" (no leading ~~ strikethrough) and
# carries no checkmark marker. Mirrors render_ke_candidates: graceful skip if absent.
render_content_cleanup() {
  local file="$IWE/${IWE_GOVERNANCE_REPO:-DS-strategy}/current/content-cleanup-backlog.md"
  if [ ! -f "$file" ]; then
    echo "> Реестр сигналов очистки базы знаний не настроен."
    return
  fi
  # Only CC-entries before the first "## Архив"/"## Разобрано" heading are open --
  # resolved entries move under those headings but their <summary> line itself never
  # gets a ✅ marker (only a prose note in "## Метрики"), so filtering on ✅ alone
  # kept surfacing months-old closed signals as "N на разбор" (found 2026-07-28: CC-103,
  # closed 2026-06-14, still showed up because its heading had no ✅).
  local open
  open=$(awk '/^## (Архив|Разобрано)/{exit} {print}' "$file" \
    | grep -E '<summary><strong>CC-[0-9]' || true)
  if [ -z "$open" ]; then
    echo "> Разобрано — открытых сигналов нет."
    return
  fi
  local count
  count=$(printf '%s\n' "$open" | grep -c .)
  echo "> **$count на разбор** → открыть реестр и решить по каждому сигналу."
  echo
  printf '%s\n' "$open" \
    | sed -E 's#.*<summary><strong>##; s#</strong></summary>.*##' \
    | while read -r title; do
        [ -n "$title" ] && echo "- $title"
      done
  echo
  echo "Реестр: \`${IWE_GOVERNANCE_REPO:-DS-strategy}/current/content-cleanup-backlog.md\`"
}

# --- Section: Требует внимания (bug 2026-07-15: PENDING synthesis had no source data) ---
# day-open-llm-fill.py fills PENDING chunks in per-section isolation (see its header
# comment) — a chunk never sees any other section's rendered text. This section's old
# PENDING comment asked the model to "collect from steps 1-6", which it structurally
# could not do, so it paraphrased the instruction itself instead of real findings.
# Every check below only reads facts this script already computed elsewhere — no
# synthesis, so no LLM call, matching the file's own "Enforcement требует наблюдателя
# вне субъекта" principle at the top of this file.
render_attention() {
  local items=()

  # Carry-over WP explicitly deferred (not folded into today's plan) — extract_day_close_carry_over
  # marks these with "(отложено" (see render output in current/DayPlan for the exact wording).
  if printf '%s' "${DAY_CLOSE_CARRY_OVER:-}" | grep -q '(отложено'; then
    local deferred_count
    deferred_count=$(printf '%s' "$DAY_CLOSE_CARRY_OVER" | grep -c '(отложено')
    items+=("carry-over: $deferred_count РП из вчерашнего Day Close отложены и не попали в сегодняшний план — решить, брать ли")
  fi

  # IWE-светофор: любая строка 🟡/🔴 в уже отрендеренной таблице (Scout, Scheduler/триаж,
  # Update IWE, FPF/SPF/ZP и т.д.) — таблица сама уже несёт конкретику, просто цитируем её.
  local status_row
  while IFS= read -r status_row; do
    [ -z "$status_row" ] && continue
    items+=("светофор: ${status_row}")
  done < <(printf '%s\n' "${IWE_STATUS_TABLE:-}" | grep -E '🟡|🔴' | sed -E 's/^\| *//; s/ *\|$//; s/ *\| */: /g')

  # Мир без ссылок — проверяем уже отрендеренную секцию напрямую, без второго PENDING.
  # Явное «выключено»/«конфиг сломан» уже видно в самой секции «Мир» — не дублируем.
  if ! printf '%s' "${WORLD_SECTION:-}" | grep -q 'news.enabled: false\|не распарсился'; then
    if ! printf '%s' "${WORLD_SECTION:-}" | grep -q '](http'; then
      items+=("Мир: секция без единой ссылки на источник — заполнить руками")
    fi
  fi

  # KE-SLA: oldest ≥3 дня — 🔴, не 🟡 (peer-консенсус 2026-05-30-07, см. day-open/SKILL.md).
  local smoke_script="$IWE/${IWE_GOVERNANCE_REPO:-DS-strategy}/scripts/day-open-smoke.sh"
  if [ -f "$smoke_script" ]; then
    local ke_oldest
    ke_oldest=$(bash "$smoke_script" 2>/dev/null | jq -r '.ke_oldest_days // empty' 2>/dev/null)
    if [[ "$ke_oldest" =~ ^[0-9]+$ ]] && [ "$ke_oldest" -ge 3 ]; then
      items+=("🔴 очередь фиксации знаний (KE) копится ${ke_oldest} дн. подряд (SLA ≤24ч) — разобрать через /apply-captures")
    fi
  fi

  # Орг-сигналы R31 — только строки со статусом ⚠, остальное (✅) не пилотский сигнал.
  local orgdev_file="$IWE/${IWE_GOVERNANCE_REPO:-DS-strategy}/current/orgdev-signals.md"
  if [ -f "$orgdev_file" ]; then
    local warn_row
    while IFS= read -r warn_row; do
      [ -z "$warn_row" ] && continue
      items+=("орг-сигнал (R31): ${warn_row}")
    done < <(grep -E '^\|.*⚠' "$orgdev_file" | sed -E 's/^\| *[0-9]+ *\| *//; s/ *\|$//; s/ *\| */: /g')
  fi

  # WP-561 Ф15: WeekState warnings (⚠️/🗓️) belong here too — the directions
  # section is collapsed, «Требует внимания» is what reaches the compact dashboard.
  local weekstate="$IWE/${IWE_GOVERNANCE_REPO:-DS-strategy}/current/WeekState W$((10#$WEEK_NUM)).md"
  if [ -f "$weekstate" ]; then
    local ws_row
    while IFS= read -r ws_row; do
      [ -z "$ws_row" ] && continue
      items+=("направления недели: ${ws_row}")
    done < <(grep -E '^(⚠️|🗓️)' "$weekstate")
  fi

  # WP-484 Ф275: undelivered close remainder. The runner prints one line, empty
  # when nothing is held; a runner without the command stays silent.
  local remainder_runner="$IWE/${IWE_GOVERNANCE_REPO:-DS-strategy}/scripts/process-runner.py"
  if [ -f "$remainder_runner" ]; then
    local remainder_line
    remainder_line=$(cd "$IWE/${IWE_GOVERNANCE_REPO:-DS-strategy}" && python3 "$remainder_runner" remainder-summary 2>/dev/null \
      | python3 -c 'import json,sys; print(json.load(sys.stdin).get("line",""))' 2>/dev/null || true)
    [ -n "$remainder_line" ] && items+=("🔴 ${remainder_line} — разобрать: process-runner.py remainder-resolve")
  fi

  # WP-484 Ф275: the settle sweep ran at the start of the script; its line says
  # what it finished or handed back to the pilot.
  [ -n "${SETTLE_SWEEP_LINE:-}" ] && items+=("$SETTLE_SWEEP_LINE")

  if [ "${#items[@]}" -eq 0 ]; then
    echo "— нет сигналов, требующих внимания."
    return
  fi
  local item
  for item in "${items[@]}"; do
    echo "- $item"
  done
}

# --- Section: Итоги вчера (commits stats + sessions) ---
render_directions_today() {
  # WP-561 Ф14 (пир-сессия 2026-09-15-12): рендерит уже готовое содержимое —
  # никакого <!-- PENDING --> здесь никогда не появляется, поэтому
  # day-open-llm-fill.py (снапшот из FMT-exocortex-template, правится только
  # через template-sync.sh, не отсюда) эту секцию не трогает по своему же
  # инварианту "секция без PENDING = неизменна". Best-effort: скрипт
  # деградирует сам (см. его docstring), поэтому здесь нет отдельного
  # || echo fallback — падение самого python3 (не найден, синтаксис) —
  # единственный случай, когда нужен запасной текст.
  local repo="$IWE/${IWE_GOVERNANCE_REPO:-DS-strategy}"
  local out
  out=$(python3 "$repo/scripts/day-open-weekstate-render.py" \
    --governance-repo "$repo" --for-date "$DATE" 2>/dev/null)
  if [ -z "$out" ]; then
    echo "<details>"
    echo "<summary><b>Направления сегодня</b></summary>"
    echo
    echo "> нет данных — day-open-weekstate-render.py не вернул вывод (см. stderr прогона)"
    echo
    echo "</details>"
  else
    printf '%s\n' "$out"
  fi
}

render_yesterday() {
  local total=0 repos=0
  while IFS= read -r repo; do
    local n
    n=$(git -C "$repo" log --since="$YDAY 00:00" --until="$YDAY 23:59" --oneline 2>/dev/null | wc -l | tr -d ' ')
    if [ "$n" -gt 0 ]; then
      total=$((total + n))
      repos=$((repos + 1))
    fi
  done < <(iwe_repo_dirs "$IWE"/*/)
  # "РП закрыто" needs a real Day Close as its source. If yesterday's close isn't
  # committed, the LLM has no ground truth and invents a count (2026-07-01: "10 закрыто"
  # was pure hallucination). Detect the close deterministically; only defer to the LLM
  # when it exists. The pipeline's race guard normally prevents this path, but --force
  # runs can still reach it.
  # Hardcoded repo name, not ${IWE_GOVERNANCE_REPO:-DS-strategy}: that default points at a
  # repo that doesn't exist (renamed to DS-my-strategy) and silently makes this `cd` fail,
  # which always empties dc_committed regardless of the grep below (bug 2026-07-02).
  local dc_committed
  dc_committed=$(cd "$IWE/DS-my-strategy" && git log --since="$YDAY 00:00:00" -i \
    --grep="day-close.*$YDAY" --format=%H 2>/dev/null | head -1)
  if [ -n "$dc_committed" ]; then
    echo "**Коммиты:** $total в $repos репо | **РП закрыто:** <!-- PENDING: count из Day Close отчёта за $YDAY -->"
  else
    echo "**Коммиты:** $total в $repos репо | **РП закрыто:** нет данных (Day Close за $YDAY не найден)"
  fi
  echo
  # Extension point: авторские hooks для дополнительных сигналов состояния (напр. сон/пульс
  # покоя, Focus To-Do время). L1 не знает, что именно печатает hook — вся логика в
  # extensions/, которых у пользователей шаблона без своих extension-файлов просто не будет.
  #
  # Glob по маске `day-open.*-extra.sh` (не одно жёстко зашитое имя) — WP-470 26.07 нашёл,
  # что второй источник (Focus To-Do) не мог подключиться без правки этого файла заново на
  # каждый новый источник. Все остальные extension-точки шаблона (week-close/month-close/
  # strategy-session summary, day-open before/after/checks) уже используют паттерн
  # `<protocol>.<hook>.<suffix>.md` через load-extensions.sh; здесь тот же принцип для
  # исполняемых .sh-хуков, чей stdout идёт напрямую в детерминированный bash-рендер
  # DayPlan, а не читается агентом как .md-инструкция — поэтому load-extensions.sh (ищет
  # только *.md) не переиспользован, а сделан параллельный glob под тем же соглашением
  # об именах.
  local extra_hook
  for extra_hook in "$IWE"/extensions/day-open.*-extra.sh; do
    [ -x "$extra_hook" ] || continue
    local extra_summary
    extra_summary=$("$extra_hook" "$YDAY" 2>/dev/null)
    [ -n "$extra_summary" ] && { echo "$extra_summary"; echo; }
  done
  # Sessions consolidation (DAP1-B/1-C, WP-7): включить РП сессий вчерашнего дня
  local day_report_file="$IWE/${IWE_GOVERNANCE_REPO:-DS-strategy}/current/DayReport-${YDAY}.md"
  if [ -f "$day_report_file" ]; then
    grep "^| " "$day_report_file" | grep -v "^| РП\|^| Время\|^|---" | sed 's/^/- /'
  else
    # 00-index.md is the one place that covers every session-record layout (flat .md files and nested peer-turn folders).
    local sessions_dir="${IWE_SESSIONS_ROOT:-$IWE/MC-sessions}"  # WP-526 Ф2
    local yday_rows
    # WP-484/WP-585 (21.09): read the PUBLISHED table (origin/main), not the working-tree copy. The
    # snapshotter no longer writes into the shared checkout, which is busy and often cannot be
    # fast-forwarded, so its copy of the index can lag behind by any amount; origin/main holds the union
    # of every host's rows. Offline: fall back to the working-tree copy.
    yday_rows=$( { git -C "$sessions_dir" fetch -q origin main 2>/dev/null \
                     && git -C "$sessions_dir" show origin/main:00-index.md 2>/dev/null \
                     || cat "$sessions_dir/00-index.md" 2>/dev/null; } \
      | grep -F "| $YDAY |" \
      | awk -F'|' '{gsub(/^[ \t]+|[ \t]+$/,"",$4); print $4}')
    if [ -n "$yday_rows" ]; then
      echo "$yday_rows" | sed 's/^/- /'
    else
      echo "_Нет сессий за вчера_"
    fi
  fi
  echo
  if [ -n "$dc_committed" ]; then
    echo "<!-- PENDING: ключевое — 1-3 значимых результата вчерашнего дня (требует синтеза из коммитов) -->"
  else
    echo "_Ключевое появится после Day Close за $YDAY._"
  fi
}

# --- Section: Compact Dashboard (WP-7 Block DOC) ---
# Выводится в stdout ПОСЛЕ EOF-блока DayPlan через маркер ---COMPACT-DASHBOARD---
# Читается агентом/пилотом как сводка дня; не входит в DayPlan-файл.
# INVARIANT: скаффолд НЕ заполняет топ-7 РП — план ещё пуст (PENDING).
# Топ-7 формирует day-open-llm-fill.py из готовой секции «План на сегодня»
# (функция rebuild_compact_dashboard, WP-5 Ф 2026-06-11 П1).
render_compact_dashboard() {
  echo ""
  echo "---COMPACT-DASHBOARD---"
  echo "## Compact Dashboard — $DAY_NUM $MONTH_RU $YEAR ($DOW_RU)"
  echo ""

  # Placeholder для топ-7 — будет заменён LLM-fill после наполнения плана.
  # Если видишь эту строку в итоговом файле — значит LLM-fill не отработал
  # или rebuild_compact_dashboard не сработала (bug-2026-06-11).
  echo "**Сегодня (топ-7 по приоритету):** <!-- filled by day-open-llm-fill.py from 'План на сегодня' -->"
  echo ""

  # Дедлайны из календаря (если preflight OK)
  if [[ "$CALENDAR_PF" == "ok" ]]; then
    echo "**Календарь:** доступен — запустить server-calendar.sh для деталей"
  else
    echo "**Календарь:** недоступен (${CALENDAR_PF})"
  fi
  echo ""

  # Светофор — критические позиции
  echo "**IWE за ночь:**"
  echo "  Scheduler: $(launchctl list 2>/dev/null | grep -qE 'iwe\.(scheduler|feedback)' && echo '🟢' || echo '🔴 не запущен')"
  local fpf_status fpf_fetch_ok
  # issue #241 (остаточная дыра): та же незащищённая git fetch, тот же класс зависания.
  # run_bounded не пробрасывает exit-код — результат передаём через маркер в stdout.
  fpf_fetch_ok=$([ -d "$IWE/FPF/.git" ] && run_bounded "${ISSUE_SWEEP_TIMEOUT:-10}" \
    bash -c "git -C '$IWE/FPF' fetch --quiet 2>/dev/null && echo ok")
  if [ "$fpf_fetch_ok" = "ok" ]; then
    local behind; behind=$(git -C "$IWE/FPF" rev-list --count HEAD..origin/main 2>/dev/null || echo "?")
    fpf_status=$( [ "$behind" = "0" ] && echo "🟢" || echo "🟡 новых: $behind" )
  else
    fpf_status="⚪ недоступен"
  fi
  echo "  FPF upstream: $fpf_status"
  echo ""
  echo "---END-COMPACT-DASHBOARD---"
}

# --- Section: Саморазвитие (active draft, deterministic) ---
# The active draft comes from topic-log.yaml, not the LLM. Handing this to the LLM
# with the file absent produced a hallucinated "D-001" (2026-07-01). "Где остановился"
# is the pilot's own progress — we never fabricate it (see feedback_no_invented_personal_history).
#
# 2026-07-06 (WP-442 Ф11): drafts/draft-list.md retired — registry moved to
# DS-Tseren-Brand/content/topic-log.yaml (topics: list, one entry per id, `status`
# replaces the old markdown "stage" column). "черновик" maps to status: written
# (draft file exists, needs work) — proposed/accepted have no file yet, ready/published
# are past the editing stage this section prompts for.
#
# WP-484 Этап 2 п.12 (issue #636, пир-сессия 08.09 с Kimi+Codex): single source of
# truth for the active-topic lookup, shared between this section and the
# "План на сегодня" table row below (§ SELF_DEV_TOPIC_ROW). Before this, the table
# row was a bare `[тема]` placeholder never wired to topic-log.yaml at all — the
# LLM filling that row had no grounded data and invented a plausible-sounding topic
# (live case: fabricated topic carried forward by carry-over 12.08→02.09 with no
# revalidation). Returns four \x1f-separated fields: status flag (ok/no-file/
# no-python/no-entry/error), id, hook (human-readable topic title), draft_path.
resolve_self_dev_topic() {
  local topic_log="$IWE/DS-Tseren-Brand/content/topic-log.yaml"
  if [ ! -f "$topic_log" ]; then
    echo "no-file"
    return
  fi
  if ! command -v python3 >/dev/null 2>&1; then
    echo "no-python"
    return
  fi
  local row
  row=$(python3 -c "
import yaml
try:
    with open('$topic_log') as f:
        d = yaml.safe_load(f) or {}
    for t in reversed(d.get('topics') or []):
        if t.get('status') == 'written' and t.get('draft_path'):
            print('ok\x1f' + str(t.get('id', '')) + '\x1f' + str(t.get('hook', '')) + '\x1f' + str(t['draft_path']))
            break
except Exception as e:
    print('error\x1f' + str(e).replace(chr(10), ' ')[:200])
" 2>/dev/null)
  if [ -z "$row" ]; then
    echo "no-entry"
    return
  fi
  echo "$row"
}
SELF_DEV_TOPIC_RAW=$(resolve_self_dev_topic)

render_self_dev() {
  local raw="$SELF_DEV_TOPIC_RAW"
  case "$raw" in
    no-file)
      echo "**Активный черновик:** нет данных (DS-Tseren-Brand/content/topic-log.yaml не найден)"
      return ;;
    no-python)
      echo "**Активный черновик:** нет данных (python3 недоступен для чтения topic-log.yaml)"
      return ;;
    no-entry)
      echo "**Активный черновик:** нет активных черновиков (status: written) в topic-log.yaml"
      return ;;
    error*)
      echo "**Активный черновик:** нет данных (ошибка чтения topic-log.yaml: ${raw#error$'\x1f'})"
      return ;;
  esac
  local id path
  id=$(cut -d$'\x1f' -f2 <<<"$raw")
  path=$(cut -d$'\x1f' -f4 <<<"$raw")
  echo "**Активный черновик:** [$id]($path)"
  echo "**Где остановился:** открой файл черновика — прогресс ведёт пилот."
  echo "**Сегодня:** 60-90 мин на редактирование / структурирование."
}
SELF_DEV_BLOCK=$(render_self_dev)

# Table row for "План на сегодня" — the pre-fill half of the WP-484 п.12 fix.
# The LLM pass over that table (day-open-llm-fill.py) can still reformulate or
# drop this row (it isn't part of the protected wp_facts JSON) — the second,
# mandatory half is the post-LLM deterministic retrofit in fill_chunk().
render_self_dev_topic_row() {
  local raw="$SELF_DEV_TOPIC_RAW"
  case "$raw" in
    ok*)
      local id hook path
      # Unescaped |/]/) from topic-log.yaml would split the table row or truncate
      # the markdown link (cold-review, WP-484 п.12 session) — the title field
      # (`hook`) is free-form prose most likely to carry that punctuation.
      id=$(cut -d$'\x1f' -f2 <<<"$raw" | sed -e 's/|/\\|/g' -e 's/\]/\\]/g')
      hook=$(cut -d$'\x1f' -f3 <<<"$raw" | sed -e 's/|/\\|/g' -e 's/\]/\\]/g')
      path=$(cut -d$'\x1f' -f4 <<<"$raw" | sed -e 's/|/\\|/g' -e 's/)/%29/g')
      if [ -n "$hook" ]; then
        echo "**Саморазвитие** — [$id: $hook]($path)"
      else
        echo "**Саморазвитие** — [$id]($path)"
      fi
      ;;
    *)
      echo "**Саморазвитие** — тема не задана, выбрать с пилотом"
      ;;
  esac
}
SELF_DEV_TOPIC_ROW=$(render_self_dev_topic_row)

# --- Pre-compute sweep list (single call, reused below) ---
# SWEEP_WP_FULL: raw active-wp-sweep.sh output, kept only as input to SWEEP_WP_LIST below.
# WP-7 DOSCAF1 (2026-07-04): no longer feeds an "Активные РП" DayPlan section — that
# section was removed as a duplicate of current/priorities.yaml + current/active-wp.md.
# SWEEP_WP_LIST: WP-NNN IDs for the "План на сегодня" PENDING instructions (line ~973) —
# tells the LLM which open WPs beyond priorities.yaml to consider for today's plan.
#
# WP-544 Ф2 Д9 (21.08, пир-сессия с Codex): пять тяжёлых блоков ниже раньше
# считались строго последовательно (~165с, доминирует render_repo_issues — до
# 88 серийных `gh issue list` по репо). Распараллелены через background jobs +
# явный сбор PID-статусов вместо голого `wait` (нужно знать, какой конкретно
# блок упал, не просто "что-то упало"). render_repo_issues/render_repo_activity
# раньше вызывались inline в heredoc ниже — вынесены в переменные, как три
# остальных, иначе их нельзя запустить в фоне до heredoc. Проверено (grep):
# active-wp-sweep.sh читает $INBOX только через паттерны `WP-*.md`/`WP-*/`, не
# видит incident-файл, который создаёт render_iwe_status — happens-before
# между sweep и render_iwe_status не требуется, все пять блоков независимы.
TMPDIR_D9=$(mktemp -d)
cleanup_d9() { rm -rf -- "$TMPDIR_D9"; }
trap cleanup_d9 EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

bash "$IWE/scripts/active-wp-sweep.sh" "$IWE/${IWE_GOVERNANCE_REPO:-DS-strategy}/inbox" "$IWE" \
  > "$TMPDIR_D9/sweep" 2>/dev/null &
PID_SWEEP=$!
render_iwe_status > "$TMPDIR_D9/status" &
PID_STATUS=$!
render_world > "$TMPDIR_D9/world" &
PID_WORLD=$!
render_repo_issues > "$TMPDIR_D9/issues" &
PID_ISSUES=$!
render_repo_activity > "$TMPDIR_D9/activity" &
PID_ACTIVITY=$!

# Собрать статусы всех детей явно, не полагаться на порядок wait-вызовов.
# Каждый блок пишет свой собственный fallback-маркер при сбое процесса —
# без этого падение самого background job (killed/OOM, не путать с внутренними
# defensive-проверками функций) тихо оставляло бы файл пустым без диагностики
# (найдено code review, WP-544 Ф2 Д9 21.08 — асимметрия: раньше только sweep
# имел маркер, остальные четыре молча глотали ошибку через `|| true`).
wait "$PID_SWEEP" || { echo "<!-- active-wp-sweep: ошибка запуска -->" > "$TMPDIR_D9/sweep"; }
wait "$PID_STATUS" || { echo "<!-- render_iwe_status: ошибка запуска -->" > "$TMPDIR_D9/status"; }
wait "$PID_WORLD" || { echo "<!-- render_world: ошибка запуска -->" > "$TMPDIR_D9/world"; }
wait "$PID_ISSUES" || { echo "<!-- render_repo_issues: ошибка запуска -->" > "$TMPDIR_D9/issues"; }
wait "$PID_ACTIVITY" || { echo "<!-- render_repo_activity: ошибка запуска -->" > "$TMPDIR_D9/activity"; }

SWEEP_WP_FULL=$(cat "$TMPDIR_D9/sweep")
SWEEP_WP_LIST=$(echo "$SWEEP_WP_FULL" \
  | grep -oE '\*\*WP-[0-9]+\*\*' | tr -d '*' | tr '\n' ' ' | sed 's/  */ /g' || true)
IWE_STATUS_TABLE=$(cat "$TMPDIR_D9/status")
WORLD_SECTION=$(cat "$TMPDIR_D9/world")
REPO_ISSUES_SECTION=$(cat "$TMPDIR_D9/issues")
REPO_ACTIVITY_SECTION=$(cat "$TMPDIR_D9/activity")

# --- Deterministic context injection (WP-7 DAP) ---
DAY_CLOSE_CARRY_OVER=$(extract_day_close_carry_over "$YDAY" | sed 's/^/  /')
STRATEGY_CONTEXT=$(extract_strategy_context "$WEEK_NUM" | sed 's/^/  /')
MORNING_PRIORITIES=$(read_morning_priorities | sed 's/^/  /')

# --- Output ---
cat <<EOF
---
type: daily-plan
date: $DATE
week: W$WEEK_NUM
status: active
agent: Стратег
generated_by: day-open-scaffold.sh (WP-264 Ф2)
---

# Day Plan: $DAY_NUM $MONTH_RU $YEAR ($DOW_RU)

<!-- СРОЧНОЕ (ТВС=С): вывести ТОЛЬКО при 🔴 (упавший smoke / сломанная интеграция / EMERGENCY в priorities.yaml / заблокированный конвейер). В зелёный день — «нет срочного». -->
<details>
<summary><b>🚨 Срочное</b></summary>

<!-- PENDING: urgent — если в «Здоровье платформы» есть 🔴 ИЛИ в priorities.yaml пометка EMERGENCY: таблица | Что | Система | Действие | ETA |. Иначе одна строка: «— нет срочного (зелёный день)». -->

</details>

<details>
<summary><b>Саморазвитие</b></summary>

$SELF_DEV_BLOCK

</details>

<details open>
<summary><b>План на сегодня</b></summary>

<!-- PENDING: today_plan — синтез таблицы плана дня.

АВТОРИТЕТНЫЙ ИСТОЧНИК ПОРЯДКА: «Утренние приоритеты (priorities.yaml)» ниже.
ПРАВИЛО: КАЖДЫЙ РП из priorities.yaml ОБЯЗАН быть в таблице — в том же порядке (первый = самая верхняя строка).
ИСКЛЮЧЕНИЕ: РП можно не включать только если его status в inbox/WP-NNN.md явно равен 'done' или 'closed' (или он помечен ✅ в WP-REGISTRY с зачёркиванием). Перед исключением — проверить.
ЛОВУШКА: «Ф1-Ф3 ✅ закрыто вчера» НЕ означает, что весь РП закрыт. Фаза ≠ РП. Проверить status в inbox/WP-NNN.md.
ЗАПРЕЩЕНО: включать в план РП, закрытые вчера (есть в «закрыто вчера» + ✅ в REGISTRY). Например, WP-362 закрыт — его нет в плане.

После priorities.yaml — дополнить из carry-over и SWEEP_WP_LIST теми РП, которых нет в priorities.yaml и которые ещё open.
Применить mandatory_daily_wps + daily_checkpoint_wps из day-rhythm-config.yaml.
KE-строка: bash $IWE/${IWE_GOVERNANCE_REPO:-DS-strategy}/scripts/ke-queue-stats.sh --dayplan-row (реальный бюджет, не литерал «1h»).
Active WPs to include (открытые карточки из inbox, не план недели; сверку с планом недели делает шаг 4.45): $SWEEP_WP_LIST
-->

**Утренние приоритеты (priorities.yaml):**
${MORNING_PRIORITIES:-  (не задано — обнови current/priorities.yaml)}

**Стратегические приоритеты (из Strategy Session W${WEEK_NUM}):**
${STRATEGY_CONTEXT:-не найдены}

| 🚦 | ТВС | # | РП | h | Статус |
|----|-----|---|-----|---|--------|
| ⚫ | В | N | $SELF_DEV_TOPIC_ROW | 1-2 | pending |
| <!-- PENDING: 🚦 (🔴/🟡/🟢) --> | <!-- PENDING: ТВС (С/В/Т) --> | <!-- PENDING: № РП --> | **<!-- PENDING: формулировка РП -->** | <!-- PENDING: оценка часов --> | <!-- PENDING: статус --> |

> ТВС: **В** = Важное (развитие / критичное для R1-R6) · **Т** = Текущее (плановая работа) · **С** = Срочное (угроза конвейеру, дублируется в шапке 🚨)

**Портфель в работе:** <!-- PENDING: budget — посчитать после плана, формат см. templates-dayplan.md (переименовано из «Бюджет дня» 2026-09-01, Ф148/WP-484 — портфель РП всего / физ / мультипликатор). -->

**Mandatory check:** WP-7 (техдолг бота, ≥30 мин) + ≥1 контентный РП — <!-- PENDING: проверить наличие в плане -->

**Carry-over из Day Close вчера ($YDAY):**
${DAY_CLOSE_CARRY_OVER:-нет (Day Close не найден)}

</details>

<details>
<summary><b>Разбор заметок</b></summary>

<!-- Источник: inbox/fleeting-notes.md. Решает ТОЛЬКО пилот (30.07.2026, WP-484 Ф29): агент заполняет лишь Тип/Предложение. Неразобранные повторяются здесь каждый день; решение пилота фиксируется в archive/notes/Notes-Archive.md («Разбор: дата — Решение пилота: …»). Ссылки без якоря — bold не создаёт GitHub-якорей. -->

> Решает только пилот: ниже — предложения. Заметка уходит из очереди только после вашего решения (запись с датой в Notes-Archive.md); неразобранное вернётся завтра.

| Заметка | Тип | Предложение | Решение пилота |
|---------|-----|-------------|----------------|
$(render_fleeting_notes)

</details>

<details>
<summary><b>Календарь ($DAY_NUM $MONTH_RU)</b></summary>

<!-- PENDING: calendar — вызвать mcp__ext-google-calendar__list-events для calendar_ids:
$(render_calendar_ids)
  timeMin=$DATE 00:00 МСК, timeMax=$DATE 23:59 МСК.
  Показать ВСЕ события дня, включая платформенные напоминания из IWE Platform Ops.
  Формат: таблица + строка свободных блоков ≥1h. -->

| Время (МСК) | Событие | Длит. | Связь с РП |
|-------------|---------|-------|------------|
| <!-- PENDING --> | <!-- PENDING --> | — | — |

⏱ Свободных блоков ≥1h: <!-- PENDING -->

</details>

<details>
<summary><b>Здоровье платформы (QA)</b></summary>

$(render_bot_qa)

**IWE за ночь (светофор):**

$IWE_STATUS_TABLE

**Новые задачи в репозиториях (за 2 дня):**

$REPO_ISSUES_SECTION

**Активность по репозиториям (за 2 дня, включая Шаблон IWE):**

$REPO_ACTIVITY_SECTION

</details>

<details>
<summary><b>Наработки агентов</b></summary>

<details>
<summary><b>Ночные отчёты</b></summary>

$(render_scout)

</details>

<details>
<summary><b>📚 KE-кандидаты (Knowledge Extraction)</b></summary>

$(render_ke_candidates)

</details>

$(render_gate_metrics)

<details>
<summary><b>Авторская очистка базы знаний</b></summary>

$(render_content_cleanup)

</details>

</details>

<details>
<summary><b>Контент-план</b></summary>

**Стратегия:** <!-- PENDING: 1 строка из Strategy.md (пример: club → Telegram → Дзен/Habr, N постов/нед) -->
**TTL просрочены:** <!-- PENDING: D-NNN (истёк YYYY-MM-DD), ... или «нет просроченных» -->
**TTL скоро:** <!-- PENDING: D-NNN (истекает YYYY-MM-DD, через N дн), ... или «нет» -->

<!-- PENDING: content — таблица 1-3 тем из плана публикаций W{N}. Источник: WeekPlan или Strategy.md. -->

</details>

$WORLD_SECTION

<details>
<summary><b>Контекст недели (W$WEEK_NUM)</b></summary>

<!-- PENDING: bottleneck-week — запустить /bottleneck-pick --target weekplan --layer intra --horizon week --depth 1 и вставить 4-6 строк ПЕРВОЙ подсекцией: SC-failing, Bottleneck, Class (Policy/Resource/Cognitive), Этап 1, Сигнал. Source: extensions/day-open.after.md:158-191 -->

**Горлышко недели (SC-first, $DATE):** <!-- PENDING -->

<!-- PENDING: week_context — фокус недели + текущий бюджет/мультипликатор + ТОС. Источник: ${IWE_GOVERNANCE_REPO:-DS-strategy}/current/WeekPlan W$WEEK_NUM*.md. -->

</details>

$(render_directions_today)

<details>
<summary><b>$YESTERDAY_HEADING</b></summary>

$(render_yesterday)

</details>

<details>
<summary><b>Помидорки/ритм</b></summary>

$(render_pomodoro)

</details>

<details>
<summary><b>Видео</b></summary>

$(render_video)

</details>

<details>
<summary><b>Требует внимания</b></summary>

$(render_attention)

</details>

*Создан: $DATE (Day Open / day-open-scaffold.sh WP-264 Ф2)*
EOF

# Compact Dashboard (WP-7 Block DOC) — append after the DayPlan's own EOF block,
# per render_compact_dashboard()'s own docstring contract. Bug (found 2026-09-03,
# WP-417 morning check): this call was missing entirely since this file's own
# init commit — render_compact_dashboard() existed, fully implemented, complete
# with its own bug-2026-06-11 fix (top-7 from "План на сегодня" instead of a
# raw active-WP sweep), but was never invoked, so day-open-llm-fill.py's
# rebuild_compact_dashboard()/inject_panel_tile() (WP-417 Ф-cutover-switch,
# 2026-09-02) had no ---COMPACT-DASHBOARD--- marker to find and rebuild —
# every DayPlan silently shipped without the tile block, not because of any
# scheduling race between the two nightly jobs (that theory was checked and
# ruled out), purely because of this missing call.
render_compact_dashboard
