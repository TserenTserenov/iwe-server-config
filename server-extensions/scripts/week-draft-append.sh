#!/usr/bin/env bash
# routing: helper  skill=week-close  called-by=sonnet  deterministic=true
# see DP.SC.159, DP.ROLE.059
# week-draft-append.sh — обновить метрики текущего дня в черновике недельного поста.
#
# Собирает: WakaTime (--today), коммиты (all repos, since today 00:00), закрытые РП
# (карточки, перенесённые сегодня в archive/wp-contexts/ на origin/main), прогресс месяца.
#
# Использование:
#   week-draft-append.sh              # текущий день, текущая неделя
#   week-draft-append.sh --week 16    # явная неделя (если нужно)
#   week-draft-append.sh --dry-run    # показать, но не писать
#
# Не редактирует содержательные секции (мир/сообщество/человек/личное) —
# только строку таблицы «Метрики недели» для текущего дня.

set -euo pipefail

IWE="${HOME}/IWE"
KNOWLEDGE="${IWE}/DS-Knowledge-Index-Tseren"
WAKATIME_CLI="${HOME}/.wakatime/wakatime-cli"

DRY_RUN=0
WEEK_ARG=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --week) WEEK_ARG="$2"; shift 2 ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

TODAY_ISO=$(date +%Y-%m-%d)
DOW=$(date +%u)  # 1=Mon...7=Sun
DOM=$(date +%d)
MONTH_NUM=$(date +%m)
YEAR=$(date +%Y)

DOW_RU=("Пн" "Вт" "Ср" "Чт" "Пт" "Сб" "Вс")
DOW_LABEL="${DOW_RU[$((DOW-1))]} ${DOM#0}"

WEEK=${WEEK_ARG:-$(date +%V)}

# Reverse month numbering: Jan=12, Feb=11, Mar=10, Apr=09, May=08, Jun=07, Jul=06, Aug=05, Sep=04, Oct=03, Nov=02, Dec=01
MONTH_REVERSE=$((13 - 10#$MONTH_NUM))
MONTH_REVERSE_PADDED=$(printf "%02d" "$MONTH_REVERSE")
MONTH_NAME_RU=("январь" "февраль" "март" "апрель" "май" "июнь" "июль" "август" "сентябрь" "октябрь" "ноябрь" "декабрь")
MONTH_NAME="${MONTH_NAME_RU[$((10#$MONTH_NUM-1))]}"

DRAFT_DIR="${KNOWLEDGE}/docs/${YEAR}/${MONTH_REVERSE_PADDED}-${MONTH_NAME}"
DRAFT_FILE="${DRAFT_DIR}/week-draft-w${WEEK}.md"

if [[ ! -f "$DRAFT_FILE" ]]; then
  echo "ERR: черновик не найден: $DRAFT_FILE" >&2
  echo "Создай вручную или запусти week-draft-init.sh (W${WEEK})." >&2
  exit 1
fi

# 1. WakaTime
WAKA="—"
if [[ -x "$WAKATIME_CLI" ]]; then
  WAKA=$("$WAKATIME_CLI" --today 2>/dev/null | awk -F'[ ,]' '{
    total=0
    for(i=1;i<=NF;i++){
      if($i=="hrs"||$i=="hr") total += $(i-2)*60 + ($(i-1)=="and"?0:$(i-1))
      else if($i=="mins"||$i=="min") total += $(i-1)
    }
    if(total>=60) printf "%dh %02dmin", int(total/60), total%60
    else printf "%dmin", total
  }')
  [[ -z "$WAKA" ]] && WAKA="—"
fi
# Servers have no WakaTime CLI: fall back to the same HTTP endpoint the day-close
# digest uses (status_bar/today, the one endpoint a plugin key may read).
if [[ "$WAKA" == "—" ]]; then
  WAKA=$(python3 - "${WAKATIME_ENV_FILE:-$HOME/.config/aist/env}" <<'PYEOF' || echo "—"
import base64, json, subprocess, sys, urllib.request
from pathlib import Path

env_file = sys.argv[1]
if not Path(env_file).is_file():
    print("—"); sys.exit(0)
key = subprocess.run(
    ["bash", "-c", 'set -a; source "$1" >/dev/null 2>&1; set +a; printf %s "${WAKATIME_API_KEY:-}"', "_", env_file],
    capture_output=True, text=True, timeout=10,
).stdout.strip()
if not key:
    print("—"); sys.exit(0)
req = urllib.request.Request(
    "https://wakatime.com/api/v1/users/current/status_bar/today",
    headers={"Authorization": "Basic " + base64.b64encode(key.encode()).decode()},
)
try:
    with urllib.request.urlopen(req, timeout=15) as resp:
        seconds = json.load(resp)["data"]["grand_total"]["total_seconds"]
except Exception as exc:  # network/auth/shape errors leave the cell empty, never a guess
    print(f"week-draft-append: WakaTime API unavailable: {type(exc).__name__}", file=sys.stderr)
    print("—"); sys.exit(0)
minutes = int(seconds // 60)
print(f"{minutes // 60}h {minutes % 60:02d}min" if minutes >= 60 else f"{minutes}min")
PYEOF
)
fi

# iwe_repo_dirs — печатает поддиректории с .git, дедуплицированные по реальному
# физическому пути (repo-symlink алиас иначе считается отдельным репозиторием
# наравне с оригиналом — завышенный счётчик коммитов, найдено 2026-07-17).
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

# 2. Commits across all repos since today 00:00
COMMITS=0
while IFS= read -r repo; do
  count=$(git -C "$repo" log --since="today 00:00" --oneline --no-merges 2>/dev/null | wc -l | tr -d ' ')
  COMMITS=$((COMMITS + count))
done < <(iwe_repo_dirs "$IWE"/*/)

# 3. Closed WPs today: distinct WP cards moved into archive/wp-contexts/ today on
# origin/main (archive-done-wp.sh is the only way a card gets there). Commit
# subjects are not a signal: "закрытие сессии", "№203 закрыт" overcounted.
GOV="${IWE}/${IWE_GOVERNANCE_REPO:-DS-my-strategy}"
WPS_CLOSED="—"
if git -C "$GOV" rev-parse --verify -q origin/main >/dev/null 2>&1; then
  git -C "$GOV" fetch -q origin main 2>/dev/null || echo "week-draft-append: fetch failed, counting on local origin/main" >&2
  WPS_CLOSED=$(git -C "$GOV" log origin/main --since="today 00:00" --diff-filter=A --name-only --pretty=format: -- archive/wp-contexts \
    | { grep -oE '^archive/wp-contexts/WP-[0-9]+' || true; } | sort -u | wc -l | tr -d ' ')
else
  echo "week-draft-append: governance repo $GOV not found, closed WP left empty" >&2
fi

# 4. Progress month — parse from draft itself (user maintains R done count manually)
# Читаем строку «Закрыто на конец W» и используем если заполнена, иначе «—»
R_TOTAL=10  # апрель: R1-R10
R_DONE="?"
# Пробуем найти явно зафиксированное число в черновике; если не нашли — оставляем ?
if grep -qE "Закрыто на начало W${WEEK}.*R2.*R9.*1\.5" "$DRAFT_FILE" 2>/dev/null; then
  R_DONE_BASELINE="1.5"
fi
PROGRESS="—"
[[ "$R_DONE" != "?" ]] && PROGRESS=$(awk -v d="$R_DONE" -v t="$R_TOTAL" 'BEGIN{printf "%d%%", (d/t)*100}')

# Budget closed — пока оставляем для ручного заполнения (сложно посчитать автоматически)
BUDGET="—"

NEW_ROW="| ${DOW_LABEL} | ${WAKA} | ${COMMITS} | ${WPS_CLOSED} | ${BUDGET} | ${PROGRESS} |"

echo "== Черновик: $DRAFT_FILE"
echo "== Новая строка:"
echo "$NEW_ROW"
echo

if [[ $DRY_RUN -eq 1 ]]; then
  echo "(dry-run — изменения не записаны)"
  exit 0
fi

# Найти строку «| ${DOW_LABEL} |» в таблице и заменить
if grep -qE "^\| ${DOW_LABEL} \|" "$DRAFT_FILE"; then
  # macOS sed — нужен -i ''
  python3 - "$DRAFT_FILE" "$DOW_LABEL" "$NEW_ROW" <<'PYEOF'
import sys, re
path, label, new_row = sys.argv[1], sys.argv[2], sys.argv[3]
with open(path) as f:
    content = f.read()
pattern = re.compile(r"^\| " + re.escape(label) + r" \|[^\n]*$", re.MULTILINE)
if pattern.search(content):
    content = pattern.sub(new_row, content, count=1)
    with open(path, "w") as f:
        f.write(content)
    print(f"OK: строка «{label}» обновлена")
else:
    print(f"ERR: не нашёл строку «{label}»", file=sys.stderr)
    sys.exit(1)
PYEOF
else
  echo "ERR: не нашёл строку для ${DOW_LABEL} в таблице черновика" >&2
  exit 1
fi

# Commit and push the metrics row right here, not as a separate step of the
# Day Close instructions: on 22.10 the LLM-driven Day Close on tsekh-1 skipped
# that step, the row stayed uncommitted, and pull-repos reported the repo as
# dirty to the pilot every hour for two days (WP-568, peer-session
# 2026-10-24-07). Only this one file is staged; a failed push keeps the local
# commit and only warns -- the row is already saved, pull-repos rebases it.
publish_metrics_row() {
  local rel
  git -C "$KNOWLEDGE" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0
  rel="${DRAFT_FILE#"$KNOWLEDGE"/}"
  [ -n "$(git -C "$KNOWLEDGE" status --porcelain -- "$rel")" ] || return 0   # also catches a draft that was never committed
  if ! { git -C "$KNOWLEDGE" add -- "$rel" \
      && git -C "$KNOWLEDGE" commit -q -m "docs: week-draft W${WEEK} metrics ${DOW_LABEL}" -- "$rel"; }; then
    echo "WARN: строка метрик записана, но не закоммичена (см. вывод git выше)" >&2
    return 0
  fi
  if ! git -C "$KNOWLEDGE" push -q 2>/dev/null; then
    git -C "$KNOWLEDGE" pull -q --rebase 2>/dev/null && git -C "$KNOWLEDGE" push -q 2>/dev/null \
      || echo "WARN: строка метрик сохранена локальным коммитом, но не отправлена на GitHub" >&2
  fi
}
publish_metrics_row
