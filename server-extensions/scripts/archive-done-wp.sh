#!/usr/bin/env bash
# routing: helper  called-by=day-close  deterministic=true
# see DP.SC.159, DP.ROLE.059
# archive-done-wp.sh — атомарная архивация завершённого РП
# see DP.M.010, DP.SC.033 (WP-297)
# see WP-5 (фаза «Проверка полноты переноса перед архивацией inbox/WP-N»,
# 2026-07-10) — переписан под папочную конвенцию WP-434 + подключён
# check-wp-transfer-completeness.sh
#
# Шаги:
#   1. Найти inbox/WP-{N}/WP-{N}.md (папочная конвенция WP-434);
#      fallback — устаревший плоский inbox/WP-{N}-*.md.
#   2. Прогнать check-wp-transfer-completeness.sh (warn-not-block).
#   3. Обновить frontmatter: status → done.
#   4. git mv папку (или файл) inbox/ → archive/wp-contexts/.
#
# Использование:
#   bash archive-done-wp.sh [--day-close] <WP_NUM> [IWE_ROOT]
#
# Совместимость: bash 3.2+ (macOS), bash 4+ (Linux)

set -uo pipefail
# BSD grep (macOS) still honours GREP_OPTIONS; the checks below must not be inverted by it.
unset GREP_OPTIONS

# --day-close: Day Close mode (РП-561 Ф32) — the repo must be an explicit isolated
# copy, never the shared checkout the default below would silently pick.
DAY_CLOSE_MODE=0
if [[ "${1:-}" == "--day-close" ]]; then DAY_CLOSE_MODE=1; shift; fi
WP_NUM="${1:-}"
IWE="${2:-${IWE_ROOT:-$HOME/IWE}}"
GOV_REPO="${IWE_GOVERNANCE_REPO:-DS-strategy}"
# IWE_GOVERNANCE_REPO_PATH: the repo to archive in (an isolated Day Close copy, WP-530); unset = the shared checkout.
STRATEGY_REPO="${IWE_GOVERNANCE_REPO_PATH:-$IWE/$GOV_REPO}"
if [[ "$DAY_CLOSE_MODE" == 1 ]]; then
  if [[ -z "${IWE_GOVERNANCE_REPO_PATH:-}" ]]; then
    echo "STOP: --day-close требует IWE_GOVERNANCE_REPO_PATH (корень изолированной копии)" >&2; exit 1
  fi
  if [[ "$(realpath "$IWE_GOVERNANCE_REPO_PATH")" == "$(realpath "$IWE/$GOV_REPO" 2>/dev/null)" ]]; then
    echo "STOP: --day-close: путь копии совпадает с общим каталогом планов" >&2; exit 1
  fi
fi
INBOX="$STRATEGY_REPO/inbox"
ARCHIVE="$STRATEGY_REPO/archive/wp-contexts"
# check-wp-transfer-completeness.sh lives next to this script — resolve relative to
# self so both the root copy and the promoted template copy find their own sibling.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHECK_SCRIPT="$SCRIPT_DIR/check-wp-transfer-completeness.sh"

if [[ -z "$WP_NUM" ]]; then
  echo "Использование: $0 <WP_NUM> [IWE_ROOT]" >&2
  exit 1
fi

# Убрать префикс WP- если передали
WP_NUM="${WP_NUM#WP-}"

WP_DIR="$INBOX/WP-${WP_NUM}"
WP_FILE_FOLDER="$WP_DIR/WP-${WP_NUM}.md"
WP_FILE_FLAT=$(find "$INBOX" -maxdepth 1 -name "WP-${WP_NUM}-*.md" 2>/dev/null | head -1)

if [[ -f "$WP_FILE_FOLDER" ]]; then
  MODE="folder"
  WP_FILE="$WP_FILE_FOLDER"
elif [[ -n "$WP_FILE_FLAT" ]]; then
  MODE="flat"
  WP_FILE="$WP_FILE_FLAT"
  echo "⚠️  WP-${WP_NUM}: найден только устаревший плоский файл (не папочная конвенция WP-434)" >&2
else
  echo "❌ WP-${WP_NUM}: не найден ни $WP_FILE_FOLDER, ни плоский inbox/WP-${WP_NUM}-*.md" >&2
  exit 1
fi

FILENAME=$(basename "$WP_FILE")

# Hash взят сразу после определения WP_FILE — до check-wp-transfer-completeness.sh
# и любого другого чтения ниже, чтобы conflict-проверка ловила и правки,
# внесённые параллельной сессией между стартом этого скрипта и записью
# frontmatter (WP-530 Ф5 п.1, 17.08 peer-session с Kimi).
WP_FILE_HASH_BEFORE=$({ shasum -a 256 "$WP_FILE" 2>/dev/null || sha256sum "$WP_FILE" 2>/dev/null; } | cut -d' ' -f1)

if [[ "$MODE" == "folder" ]]; then
  ARCHIVE_TARGET="$ARCHIVE/WP-${WP_NUM}"
  MOVE_SRC="inbox/WP-${WP_NUM}"
  MOVE_DST="archive/wp-contexts/WP-${WP_NUM}"
else
  ARCHIVE_TARGET="$ARCHIVE/$FILENAME"
  MOVE_SRC="inbox/$FILENAME"
  MOVE_DST="archive/wp-contexts/$FILENAME"
fi

# WP-503 Phase 110: a WP with «новое» entries in its inbound mailbox is not
# archived. Checked before anything below writes or removes a file (the stub
# cleanup further down deletes), and independently of IWE_ARCHIVE_ALLOW_PENDING.
INBOX_BOX="$WP_DIR/INBOX.md"
if [[ "$MODE" == "folder" && -f "$INBOX_BOX" ]]; then
  INBOX_TOOL="$SCRIPT_DIR/wp-inbox.sh"
  if [[ ! -f "$INBOX_TOOL" ]]; then
    echo "❌ WP-${WP_NUM}: у РП есть ящик входящих, но рядом нет wp-inbox.sh ($INBOX_TOOL) — проверить ящик нельзя, не архивирую" >&2
    exit 1
  fi
  bash "$INBOX_TOOL" check-text --wp "$WP_NUM" < "$INBOX_BOX" >&2
  INBOX_RC=$?
  if [[ "$INBOX_RC" -ne 0 ]]; then
    exit 1
  fi
fi

# WP-484 И-79 (pilot 08.12): a card that still says "ждём #N" for a pull request that
# was merged or closed is not archived until the line is fixed. GitHub trouble never
# blocks (the checker exits 0 and says "не проверено"). IWE_MERGE_REFS_GATE=off skips;
# "report" (the close runner's mode for publishing) is not inherited here: the archive always holds.
MERGE_REFS_CHECK="$SCRIPT_DIR/wp-merge-refs-check.py"
if [[ "${IWE_MERGE_REFS_GATE:-}" != "off" && -f "$MERGE_REFS_CHECK" ]]; then
  IWE_MERGE_REFS_GATE=hold python3 "$MERGE_REFS_CHECK" "$WP_FILE" --workspace "$IWE" --gate >&2
  MERGE_REFS_RC=$?
  if [[ "$MERGE_REFS_RC" -eq 1 ]]; then
    echo "❌ WP-${WP_NUM}: карточка называет слитый или закрытый запрос ожидающим (см. выше) — исправьте строку и повторите архивацию" >&2
    exit 1
  fi
fi

echo "📦 Архивирую WP-${WP_NUM} ($MODE): $FILENAME"

# Проверка полноты переноса (warn-not-block) — WP-5, 2026-07-10
if [[ -x "$CHECK_SCRIPT" ]]; then
  bash "$CHECK_SCRIPT" "$WP_NUM" "$IWE" || true
fi

# Guard (issue #224): create-wp.sh уже мог создать pending-заготовку по этому
# же пути (Шаг 2/6 "archive stub") — перезаписываем только саму
# pending-заготовку, не случайный уже-заполненный §Закрытие. Проверка ДО
# правки inbox-файла — иначе при отказе inbox остаётся тронутым (frontmatter
# уже переписан), а archive нет: смоук-тест 2026-07-05 поймал именно этот
# порядок как баг.
if [[ -e "$ARCHIVE_TARGET" ]]; then
  STUB_FILE="$ARCHIVE_TARGET"
  [[ -d "$ARCHIVE_TARGET" ]] && STUB_FILE="$ARCHIVE_TARGET/WP-${WP_NUM}.md"
  if [[ ! -f "$STUB_FILE" ]] || ! grep -q "^status: pending" "$STUB_FILE" 2>/dev/null; then
    echo "❌ $ARCHIVE_TARGET уже существует и не помечен status: pending — не перезаписываю, проверьте вручную" >&2
    exit 1
  fi
  # Это pending-заготовка — безопасно освободить путь под git mv.
  rm -rf "$ARCHIVE_TARGET"
fi

# Guard (урок 11.05, WP-175 Ф9-B; РП-7 Ф309 пачка 2; после ревью Grok):
# РП с незавершёнными фазами нельзя архивировать как done — такая фаза исчезает
# из active-wp-sweep, WeekPlan и Day Open (hidden carry-over). Ищем: ⏳;
# «status: pending» (с кавычками/без); «ФN: pending» (дефис/точка внутри токена
# — «Ф9-B», «Ф8.7»; двоеточие обязательно — иначе ловится проза «Фаза pending»,
# «Fix pending review»); ячейки таблиц «| pending |». Комментарии (# после
# номера строки grep, с отступом или без) исключаем. Регистр — grep -i.
# Без set -e/pipefail в этом скрипте; || true — на случай его появления
# (grep на чистой карточке возвращает 1, pipefail с head убивает архивацию).
if [[ "${IWE_ARCHIVE_ALLOW_PENDING:-0}" != "1" ]]; then
  PENDING_HITS=$(grep -niE "⏳|(^|[^a-zA-Z])status:[[:space:]]*[\"']?pending([^a-zA-Z]|$)|^[[:space:]]*[-*]?[[:space:]]*(Ф|F)[0-9А-Яа-яA-Za-z.-]*:[[:space:]]*(pending|⏳|blocked|in_progress)([^a-zA-Z_-]|$)|\|[[:space:]]*(pending|⏳|blocked|in_progress)[[:space:]]*\|" "$WP_FILE" 2>/dev/null | grep -vE "^[0-9]+:[[:space:]]*#" | head -20 || true)
  if [[ -n "$PENDING_HITS" ]]; then
    echo "❌ WP-${WP_NUM}: в карточке найдены незавершённые (pending/blocked/in_progress) фазы:" >&2
    echo "$PENDING_HITS" | sed 's/^/   /' >&2
    echo "   Не архивирую: вынесите остаток в отдельный РП (create-wp.sh) или" >&2
    echo "   разберите явно. Принудительно — IWE_ARCHIVE_ALLOW_PENDING=1 (пилот решает)." >&2
    exit 1
  fi
fi

# 1. Обновить frontmatter status → done
# Ищем первый фронтматтер (между --- и ---)
TMP=$(mktemp)
python3 - "$WP_FILE" "$TMP" <<'PYEOF'
import sys, re

src, dst = sys.argv[1], sys.argv[2]
with open(src, "r", encoding="utf-8") as f:
    content = f.read()

# Заменить status: in_progress | status: active → status: done
# Только внутри первого frontmatter блока
lines = content.split("\n")
in_fm = False
fm_closed = False
new_lines = []
for line in lines:
    if line.strip() == "---" and not fm_closed:
        if not in_fm:
            in_fm = True
        else:
            in_fm = False
            fm_closed = True
        new_lines.append(line)
        continue
    if in_fm and re.match(r"^status:\s*(in_progress|active)\s*$", line):
        line = "status: done"
    new_lines.append(line)

with open(dst, "w", encoding="utf-8") as f:
    f.write("\n".join(new_lines))
print("ok")
PYEOF

if [[ $? -ne 0 ]]; then
  echo "❌ Ошибка обновления frontmatter" >&2
  rm -f "$TMP"
  exit 1
fi

# Проверить что статус изменился
if ! grep -q "^status: done" "$TMP" 2>/dev/null; then
  echo "⚠️  frontmatter status уже done или не найден — продолжаю"
fi

# Guarded write (WP-530 Ф5 п.1): конфликт → безусловная эскалация, никакого
# автоповтора — это move-операция (git mv ниже), автоматически повторять
# статус-правку файла, который кто-то ещё правит прямо сейчас, рискованнее,
# чем просто остановиться и показать причину.
SESSION_GUARD="$SCRIPT_DIR/session-guard.sh"
if [[ -x "$SESSION_GUARD" ]] && [[ -n "$WP_FILE_HASH_BEFORE" ]]; then
  if ! bash "$SESSION_GUARD" wp-context-guarded-edit "$WP_FILE" --expected-hash "$WP_FILE_HASH_BEFORE" -- cp "$TMP" "$WP_FILE"; then
    echo "❌ WP-${WP_NUM}: $WP_FILE изменился с момента чтения — архивация прервана, ничего не тронуто." >&2
    echo "   Перечитайте файл и запустите архивацию заново." >&2
    rm -f "$TMP"
    exit 1
  fi
else
  # Нет session-guard.sh рядом (напр. урезанная копия шаблона) или hash не
  # посчитался — не блокируем архивацию тем, чего нет, но и не притворяемся,
  # что conflict-проверка сработала.
  cp "$TMP" "$WP_FILE"
fi
rm -f "$TMP"

# 2. git mv (из STRATEGY_REPO); -f — см. guard-комментарий выше (issue #224)
if ! git -C "$STRATEGY_REPO" mv -f "$MOVE_SRC" "$MOVE_DST" 2>/dev/null; then
  echo "⚠️  git mv -f не удался — пробую обычный mv + ручной re-stage"
  mkdir -p "$(dirname "$STRATEGY_REPO/$MOVE_DST")"
  mv "$STRATEGY_REPO/$MOVE_SRC" "$STRATEGY_REPO/$MOVE_DST"
  git -C "$STRATEGY_REPO" add "$MOVE_DST" 2>/dev/null
  if [[ "$MODE" == "folder" ]]; then
    git -C "$STRATEGY_REPO" rm -r --cached "$MOVE_SRC" 2>/dev/null
  else
    git -C "$STRATEGY_REPO" rm --cached "$MOVE_SRC" 2>/dev/null
  fi
fi

echo "✅ WP-${WP_NUM} → $MOVE_DST"
echo "   Следующий шаг: сверить WP-REGISTRY.md (если статус там ещё не done) + коммит"

# ОПТ-7: уведомление related.enables
ARCHIVED_FILE="$STRATEGY_REPO/$MOVE_DST"
[[ "$MODE" == "folder" ]] && ARCHIVED_FILE="$STRATEGY_REPO/$MOVE_DST/WP-${WP_NUM}.md"

ENABLES=$(python3 - "$ARCHIVED_FILE" "$WP_NUM" <<'PYEOF'
import sys, re

archive_file, closed_wp = sys.argv[1], sys.argv[2]
enables = []
try:
    with open(archive_file, "r", encoding="utf-8") as f:
        content = f.read()
    # Найти frontmatter (между первыми ---)
    fm_match = re.match(r"^---\n(.*?)\n---", content, re.DOTALL)
    if not fm_match:
        sys.exit(0)
    fm = fm_match.group(1)
    # Найти блоки - wp: N / relation: enables
    # YAML-like поиск без yaml-парсера (bash 3.2 совместимость)
    blocks = re.split(r"\n\s*-\s+", fm)
    for block in blocks:
        if re.search(r"relation:\s*enables", block):
            m = re.search(r"wp:\s*(\d+)", block)
            if m:
                enables.append(m.group(1))
except Exception:
    pass

for n in enables:
    print(n)
PYEOF
)

if [[ -n "$ENABLES" ]]; then
  echo ""
  echo "🔓 WP-${WP_NUM} закрыт → разблокированы РП (relation: enables):"
  while IFS= read -r wp_n; do
    echo "   → WP-${wp_n} (проверьте: был ли blocked_by WP-${WP_NUM}?)"
  done <<< "$ENABLES"
fi
