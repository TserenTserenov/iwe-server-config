#!/usr/bin/env bash
# wp-due-tasks-check-smoke.sh -- WP-503 Ф116: the bundle helper that reminds of
# card tasks whose date has passed or whose awaited pull request was merged.
# Uses a stub `gh` (WP_MERGE_REFS_GH) and throwaway git repos, no network.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
HELPER="$ROOT/scripts/wp-due-tasks-check.py"
[ -f "$HELPER" ] || { echo "FAIL: $HELPER not found"; exit 1; }

SANDBOX=$(mktemp -d)
trap 'rm -rf "$SANDBOX"' EXIT
fails=0
check() {  # <yes|no> <text> <needle> <name>
  local found=no
  [[ "$2" == *"$3"* ]] && found=yes
  if [ "$found" = "$1" ]; then echo "  ok   $4"; else echo "  FAIL $4 (expected $1: $3)"; fails=$((fails+1)); fi
}
equals() {  # <actual> <expected> <name>
  if [ "$1" = "$2" ]; then echo "  ok   $3"; else echo "  FAIL $3 (got '$1', expected '$2')"; fails=$((fails+1)); fi
}

WS="$SANDBOX/ws"
for repo in PACK-personal FMT-exocortex-template; do
  mkdir -p "$WS/$repo"
  git -C "$WS/$repo" init -q
  git -C "$WS/$repo" remote add origin "git@github.com:Org/$repo.git"
done

GH="$SANDBOX/gh"
cat > "$GH" <<'EOS'
#!/usr/bin/env bash
echo "$*" >> "$GH_LOG"
[ -n "${GH_SLEEP:-}" ] && sleep "$GH_SLEEP"
n=${2##*/}
case "$2" in
  repos/Org/Programs/issues/7) echo '{"number":7,"state":"closed"}' ;;
  repos/Org/Programs/issues/500) echo "HTTP 502: Bad Gateway" >&2; exit 1 ;;
  repos/Org/*/issues/404) echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;
  repos/Org/*/issues/*) echo "{\"number\":$n,\"state\":\"x\",\"pull_request\":{}}" ;;
  repos/Org/*/pulls/1|repos/Org/*/pulls/2) echo "{\"state\":\"closed\",\"merged_at\":\"2026-12-2${n}T10:00:00Z\",\"closed_at\":\"2026-12-2${n}T10:00:00Z\"}" ;;
  repos/Org/*/pulls/3) echo '{"state":"open","merged_at":null,"closed_at":null}' ;;
  repos/Org/*/pulls/4) echo '{"state":"closed","merged_at":null,"closed_at":"2026-12-24T10:00:00Z"}' ;;
  repos/Org/*/pulls/5) echo '{"state":"open","merged_at":null,"head":"not an object"}' ;;
  *) echo "unexpected call: $*" >&2; exit 1 ;;
esac
EOS
chmod +x "$GH"
export WP_MERGE_REFS_GH="$GH" GH_LOG="$SANDBOX/gh.log"

run() {  # <lines of "Осталось"> [helper flags] -> stdout of the helper
  printf -- '---\nphases:\n  Ф1: in_progress\n  Ф2: done\n---\n# Карточка\n\n## Осталось\n%s\n' "$1" > "$SANDBOX/card.md"
  : > "$GH_LOG"
  python3 "$HELPER" "$SANDBOX/card.md" --workspace "$WS" --today 2027-01-02 "${@:2}"
}

echo "scenario A: dates"
OUT=$(run '- И-1: вчера; исполнитель: Claude; срок: 2027-01-01
- И-2: сегодня; исполнитель: Claude; срок: 2027-01-02
- И-3: перенос; исполнитель: Claude; срок: 2026-12-20, перенесён на 2027-01-10
- И-4: день впереди; исполнитель: Claude; срок: 31.12.2026. Указатель: отчёт 2027-02-01
И-5: без маркера списка; исполнитель: Claude; срок: 2026-12-11
- И-6: слова вместо даты; исполнитель: Claude; срок: после ответа РП-1
- И-7: опечатка; исполнитель: Claude; срок: 2026-13-45
- И-8: без года; исполнитель: Claude; срок: 11.12 и 19.12
- И-9: без года, впереди; исполнитель: Claude; срок: 11.01
- И-10: перенос вторым предложением; исполнитель: Claude; срок: 2026-12-21. Перенесён на 2027-02-01
- И-11: перенос в условии; исполнитель: Claude; срок: 2026-12-21; условие: ответ (новый срок — 04.01.2027)
- И-12: перенос тоже прошёл; исполнитель: Claude; срок: 2026-12-01, перенесён на 20.12.26
1. И-13: нумерованный пункт; исполнитель: Claude; срок: 2026-12-02
- И-14: перенос с прежней даты; исполнитель: Claude; срок: 2027-02-01. Перенесён с 2026-12-21
- И-15: число после слова; исполнитель: Claude; срок: 2026-12-03. Продлён доступ до 30 дней
- [ ] Просто дело; исполнитель: Claude; срок: 2026-12-30')
check yes "$OUT" "⏰ И-1, срок 2027-01-01" "a date before today is reported"
check no  "$OUT" "⏰ И-2" "today is not overdue"
check no  "$OUT" "⏰ И-3" "a moved deadline counts by its latest date"
check yes "$OUT" "⏰ И-4, срок 2026-12-31" "dotted date; a date in the next sentence is not the deadline"
check yes "$OUT" "⏰ И-5, срок 2026-12-11" "a task without a list marker"
check yes "$OUT" "⏰ дело без номера, срок 2026-12-30" "a task without a number"
check yes "$OUT" "дел со сроком или условием: 16; срок прошёл: 8" "counts"
check yes "$OUT" "⏰ И-8, срок 2026-12-19" "a date without a year is the nearest one"
check no  "$OUT" "⏰ И-9" "a date without a year may be ahead, in the next year"
check no  "$OUT" "⏰ И-10" "a move in the next sentence wins"
check no  "$OUT" "⏰ И-11" "a new deadline written in the condition wins"
check yes "$OUT" "⏰ И-12, срок 2026-12-20" "a moved deadline can pass too; two-digit year"
check no  "$OUT" "⏰ И-14" "the date a deadline was moved from is not the deadline"
check yes "$OUT" "⏰ И-15, срок 2026-12-03" "a plain number is not a new deadline"
check yes "$OUT" "⏰ И-13, срок 2026-12-02" "a numbered item keeps its label"
equals "$(grep -o '⏰ [^,]*' <<< "$OUT" | head -1)" "⏰ И-13" "the oldest deadline comes first"
equals "$(wc -c < "$GH_LOG")" 0 "GitHub is not asked when no condition names a merge"

echo "scenario B: finished and foreign lines stay silent"
OUT=$(run '- [x] И-1: отмечено; исполнитель: Claude; срок: 2026-12-01
+ [x] И-13: плюс; исполнитель: Claude; срок: 2026-12-01
1) [x] И-14: скобка; исполнитель: Claude; срок: 2026-12-01
> - [x] И-15: цитата; исполнитель: Claude; срок: 2026-12-01
- И-16: жирные поля; **исполнитель:** Claude; **срок:** 2026-12-01
- ~~И-2: зачёркнуто; исполнитель: Claude; срок: 2026-12-01~~ выполнено 02.12
- И-3: исход в конце; исполнитель: Claude; срок: 2026-12-11 — **выполнено 10.12**: ответ отправлен
- И-4 (сделано 30.12): исход в начале; исполнитель: Claude; срок: 2026-12-01
- И-5: сверить, что сделано 01.12 соседом; исполнитель: Claude; срок: 2026-12-01
- И-9 (✓ 23.12, ответ отправлен): исход галочкой; исполнитель: Claude; срок: 2026-12-01
- И-10: исход у исполнителя; исполнитель: Claude (выполнено 30.12); срок: 2026-12-01
- И-12: условие со словом исхода; исполнитель: Claude; срок: 2026-12-01; условие: закрыты И-1 и И-2
- И-11 (из письма, учтено 09.12): принято, не сделано; исполнитель: Claude; срок: 2026-12-01
- просто заметка со словами срок: 2026-12-01

## История
- И-6: не живое место; исполнитель: Claude; срок: 2026-12-01

### Ф2
- И-7: закрытая фаза; исполнитель: Claude; срок: 2026-12-01

### Ф1
- И-8: открытая фаза; исполнитель: Claude; срок: 2026-12-01')
for n in 1 2 3 4 6 7 9 10; do check no "$OUT" "⏰ И-${n}," "И-${n} is silent"; done
check yes "$OUT" "⏰ И-5," "an outcome word inside the action does not hide the task"
check yes "$OUT" "⏰ И-8," "a section of an open phase is a live place"
check yes "$OUT" "⏰ И-12," "a condition that begins with an outcome word is not an outcome"
check yes "$OUT" "⏰ И-16, срок 2026-12-01" "bold field names"
check yes "$OUT" "⏰ И-11," "an accepted letter is not finished work"
check yes "$OUT" "срок прошёл: 5" "nothing else is reported, with or without a label"
check yes "$OUT" "исход уже записан в строке: 4" "lines with a recorded outcome are counted"
check no  "$OUT" "просто заметка" "a line without an executor is no task"

echo "scenario C: awaited pull requests"
OUT=$(run '- И-1: адрес владельца; исполнитель: Claude; условие: слит Org/Programs#1
- И-2: местная копия; исполнитель: Claude; условие: слит PACK-personal#1
- И-3: ещё одно; исполнитель: Claude; условие: слит PACK-personal #1
- И-4: оба слиты; исполнитель: Claude; условие: слиты PACK-personal#1 и #2
- И-5: один открыт; исполнитель: Claude; условие: слиты PACK-personal#1 и #3
- И-6: закрыт; исполнитель: Claude; условие: слит [Programs №4](https://github.com/Org/Programs/pull/4)
- И-7: без хранилища; исполнитель: Claude; условие: слит №1
- И-8: незнакомое хранилище; исполнитель: Claude; условие: слиты PACK-personal#1 и Unknown#1
- И-9: не про слияние; исполнитель: Claude; условие: ответ в Org/Programs#2
- И-10: приписка; исполнитель: Claude; условие: слит Org/Programs#2. Состояние: Org/Programs#3 не слит
- И-11: псевдоним; исполнитель: Claude; условие: слит FMT#2
- И-12: ссылка; исполнитель: Claude; условие: слит [Programs #2](https://github.com/Org/Programs/pull/2)')
check yes "$OUT" "🔔 слит Org/Programs#1 (2026-12-21): И-1 (строка 9)" "owner/repo#N merged"
check yes "$OUT" "🔔 слит Org/PACK-personal#1 (2026-12-21): И-2 (строка 10), И-3 (строка 11)" "tasks with one condition share a line"
check yes "$OUT" "🔔 слиты Org/PACK-personal#1, Org/PACK-personal#2 (2026-12-22): И-4" "all named requests merged"
check no  "$OUT" "И-5" "one open request keeps the task waiting"
check yes "$OUT" "⚠️ закрыт без слияния Org/Programs#4, условие так не наступит: И-6" "closed without a merge, by URL"
check yes "$OUT" "проверьте сами: И-7 (строка 15), И-8 (строка 16)" "no repository or an unknown one: by hand, not guessed"
check yes "$OUT" "🔔 слит Org/Programs#2 (2026-12-22): И-10 (строка 18), И-12 (строка 20)" "a note after the condition is not the condition; a link is read by its address"
check yes "$OUT" "🔔 слит Org/FMT-exocortex-template#2 (2026-12-22): И-11" "alias of the template repository"
check yes "$OUT" "Ждут слияния: 9; запрос уже слит: 7" "merge counts"
check no  "$OUT" "И-9" "a condition without a merge word is not a merge"
equals "$(grep -c 'PACK-personal/pulls/1$' "$GH_LOG")" 1 "one request is asked once"

echo "scenario D: GitHub trouble is unknown, never an answer"
OUT=$(run '- И-1: сбой; исполнитель: Claude; условие: слит Org/Programs#500
- И-2: нет номера; исполнитель: Claude; условие: слит Org/Programs#404
- И-3: обращение; исполнитель: Claude; условие: слит Org/Programs#7
- И-4: сбой рядом со слитым; исполнитель: Claude; условие: слиты Org/Programs#1 и #500
- И-5: странный ответ; исполнитель: Claude; условие: слит Org/Programs#5'); RC=$?
equals "$RC" 0 "exit 0"
check no  "$OUT" "🔔" "nothing is announced"
check yes "$OUT" "HTTP 502: Bad Gateway: Org/Programs#500" "server error"
check yes "$OUT" "нет доступа: Org/Programs#404" "unknown number"
check yes "$OUT" "это обращение, а не запрос на слияние: Org/Programs#7" "an issue is not a pull request"
check yes "$OUT" "разбор ответа не удался (AttributeError): Org/Programs#5" "a malformed answer"
START=$SECONDS
OUT=$(GH_SLEEP=20 run '- И-1: зависло; исполнитель: Claude; условие: слит Org/Programs#1
- И-2: срок виден и без сети; исполнитель: Claude; срок: 2026-12-01' --budget 1)
check yes "$OUT" ": Org/Programs#1" "a hang is reported as unknown"
check yes "$OUT" "⏰ И-2" "dates do not depend on GitHub"
[ $((SECONDS-START)) -lt 10 ] && echo "  ok   the time budget holds" || { echo "  FAIL budget exceeded: $((SECONDS-START)) s"; fails=$((fails+1)); }

echo "scenario E: long lists are capped, unreadable card is an error"
LINES=$(for i in $(seq 1 18); do echo "- И-${i}: дело; исполнитель: Claude; срок: 2026-12-01"; done)
OUT=$(run "$LINES")
equals "$(grep -c '⏰' <<< "$OUT")" 15 "fifteen lines"
check yes "$OUT" "… и ещё 3" "the rest is counted"
python3 "$HELPER" "$SANDBOX/missing.md" > /dev/null 2>&1
equals "$?" 2 "exit 2 for a missing card"

echo "scenario F: phases kept as a list in the front matter"
printf -- '---\nphases:\n- id: Ф1\n  status: in_progress\n- id: Ф2\n  status: done\n---\n### Ф1\n- И-1: дело; исполнитель: Claude; срок: 2026-12-01\n### Ф2\n- И-2: дело; исполнитель: Claude; срок: 2026-12-01\n' > "$SANDBOX/card.md"
OUT=$(python3 "$HELPER" "$SANDBOX/card.md" --workspace "$WS" --today 2027-01-02)
check yes "$OUT" "⏰ И-1," "an open phase of the list is live"
check no  "$OUT" "⏰ И-2," "a closed one is not"

echo "scenario G: the bundle block, run as written"
BUNDLE="$ROOT/.claude/scripts/wp-sync-bundle.sh"
BLOCK=$(awk '/^  local due_py$/{p=1; next} p{print} p && /^  fi$/{exit}' "$BUNDLE")
ASSIGN=$(grep '^DUE_TASKS_SCRIPT=' "$BUNDLE" | sed "s#\${BASH_SOURCE\[0\]}#$BUNDLE#")
bundle_block() {  # <shell line run after the real assignment of the path>
  wp_file="$SANDBOX/card.md" IWE_WORKSPACE="$WS" FIND_PYTHON3="$ROOT/scripts/lib/find-python3.sh" \
    bash -euo pipefail -c "$ASSIGN
$1
$BLOCK
echo survived"
}
OUT=$(bundle_block "")
check yes "$OUT" "⏰ И-1," "the path in the bundle leads to the helper"
check yes "$(bundle_block 'wp_file=/nonexistent' 2>/dev/null)" "не выполнена (код 2)
" "a failed helper is reported"
check yes "$(bundle_block 'wp_file=/nonexistent' 2>/dev/null)" "survived" "and the bundle goes on"
check yes "$(bundle_block 'DUE_TASKS_SCRIPT=/nonexistent')" "проверка недоступна" "a missing helper is reported"
check no  "$BLOCK" "--drift-file" "a reminder is not drift"

if [ "$fails" -eq 0 ]; then echo "ALL PASS"; else echo "$fails FAILED"; exit 1; fi
