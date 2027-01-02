#!/usr/bin/env bash
# wp-merge-refs-check-smoke.sh -- WP-561 Ф60: the bundle helper that compares
# pull requests / branches named in a WP card with their real GitHub state.
# Uses a stub `gh` (WP_MERGE_REFS_GH) and throwaway git repos, no network.
set -uo pipefail

HELPER="$(cd "$(dirname "$0")/.." && pwd)/wp-merge-refs-check.py"
[ -f "$HELPER" ] || { echo "FAIL: $HELPER not found"; exit 1; }

SANDBOX=$(mktemp -d)
trap 'rm -rf "$SANDBOX"' EXIT
fails=0
assert_contains() {
  if [[ "$1" == *"$2"* ]]; then echo "  ok   $3"; else echo "  FAIL $3 (missing: $2)"; fails=$((fails+1)); fi
}
assert_not_contains() {
  if [[ "$1" != *"$2"* ]]; then echo "  ok   $3"; else echo "  FAIL $3 (unexpectedly present: $2)"; fails=$((fails+1)); fi
}

WS="$SANDBOX/ws"
for repo in PACK-digital-platform FMT-exocortex-template iwe-local-config docs; do
  mkdir -p "$WS/$repo"
  git -C "$WS/$repo" init -q
  git -C "$WS/$repo" remote add origin "git@github.com:Org/$repo.git"
done

GH="$SANDBOX/gh"
cat > "$GH" <<'EOF'
#!/usr/bin/env bash
[ -n "${GH_SLEEP:-}" ] && sleep "$GH_SLEEP"
[ -n "${GH_FAIL_TOKEN:-}" ] && { echo "bad credentials for token ghp_abcdef1234567890" >&2; exit 1; }
case "$*" in
  "api repos/Org/PACK-digital-platform/issues/1668")
    [ -n "${GH_API_FAIL:-}" ] && { echo "HTTP 502: Bad Gateway" >&2; exit 1; }
    echo '{"number":1668,"state":"closed","closed_at":"2026-11-26T10:00:00Z","pull_request":{"url":"x"}}' ;;
  "api repos/Org/PACK-digital-platform/pulls/1668")
    echo '{"number":1668,"state":"closed","merged_at":null,"closed_at":"2026-11-26T10:00:00Z","head":{"ref":"wp503-old"}}' ;;
  "api repos/Org/PACK-digital-platform/issues/"*)  # every listed number is a pull request
    n=${2##*/}; case "$n" in 40|50|64|65|66) echo "{\"number\":$n,\"state\":\"x\",\"pull_request\":{}}" ;;
      *) echo '{"message":"Not Found"}'; echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;; esac ;;
  "api repos/Org/PACK-digital-platform/pulls/40") echo '{"state":"closed","merged_at":null,"closed_at":"2020-01-01T00:00:00Z","head":{"ref":"old-drop"}}' ;;
  "api repos/Org/PACK-digital-platform/pulls/50") echo '{"state":"closed","merged_at":"2020-01-01T00:00:00Z","closed_at":"2020-01-01T00:00:00Z","head":{"ref":"old-work"}}' ;;
  "api repos/Org/PACK-digital-platform/pulls/64") echo '{"state":"closed","merged_at":"2026-11-10T15:12:00Z","closed_at":"2026-11-10T15:12:00Z","head":{"ref":"wp616-translator-role"}}' ;;
  "api repos/Org/PACK-digital-platform/pulls/65") echo '{"state":"open","merged_at":null,"closed_at":null,"head":{"ref":"wp616-next"}}' ;;
  "api "*) echo '{"message":"Not Found"}'; echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;
  *"Org/PACK-digital-platform"*)
    echo '[{"number":64,"state":"MERGED","headRefName":"wp616-translator-role","mergedAt":"2026-11-10T15:12:00Z"},
          {"number":63,"state":"MERGED","headRefName":"wp616-ownership","mergedAt":"2026-11-10T12:00:00Z"},
          {"number":65,"state":"OPEN","headRefName":"wp616-next","mergedAt":null},
          {"number":66,"state":"CLOSED","headRefName":"wp616-dropped","mergedAt":null},
          {"number":50,"state":"MERGED","headRefName":"old-work","mergedAt":"2020-01-01T00:00:00Z"},
          {"number":40,"state":"CLOSED","headRefName":"old-drop","mergedAt":null,"closedAt":"2020-01-01T00:00:00Z"}]' ;;
  "pr list"*"Org/iwe-local-config"*) echo '[]' ;;
  "issue list"*"Org/iwe-local-config"*)
    echo '[{"number":1567,"state":"CLOSED","closedAt":"2026-11-17T12:00:00Z"},
          {"number":1568,"state":"CLOSED","closedAt":"2026-11-17T12:30:00Z"},
          {"number":1570,"state":"OPEN","closedAt":null}]' ;;
  *) echo "HTTP 404" >&2; exit 1 ;;
esac
EOF
chmod +x "$GH"
export WP_MERGE_REFS_GH="$GH"

run() {  # <card text> -> stdout of the helper; drift lines in $SANDBOX/drift
  printf '%s\n' "$1" > "$SANDBOX/card.md"
  : > "$SANDBOX/drift"
  python3 "$HELPER" "$SANDBOX/card.md" --workspace "$WS" --drift-file "$SANDBOX/drift" --days "${DAYS:-100000}"
}

echo "scenario A: the 10.11 case -- branch named, merge request already merged"
OUT=$(run '- [x] DP.ROLE.121 Переводчик (ветка `wp616-translator-role` PACK-digital-platform, запрос на слияние — после закрытия сессии)')
assert_contains "$OUT" "ветка \`wp616-translator-role\`" "reports the branch"
assert_contains "$OUT" "слита запросом #64" "names the merging pull request"
assert_contains "$(cat "$SANDBOX/drift")" "DRIFT: merge_ref_mismatch" "writes a drift line"

echo "scenario B: card already says merged -> no drift"
OUT=$(run '- [x] ([PACK-digital-platform #63](https://github.com/Org/PACK-digital-platform/pull/63), слит 2fe1c8b) принцип
- [x] PACK-digital-platform #64 слит f699c5e; ветку `wp616-translator-role` на сервере можно удалить')
assert_contains "$OUT" "расхождений: 0" "zero mismatches"
[ -s "$SANDBOX/drift" ] && { echo "  FAIL no drift expected"; fails=$((fails+1)); } || echo "  ok   no drift lines"

echo "scenario C: open PR called merged, closed PR not called closed, 'не слит' is not 'слит'"
OUT=$(run '- PACK-digital-platform #65 слит вчера
- PACK-digital-platform PR #66 ждёт ревью
- PACK-digital-platform #64 не слит')
assert_contains "$OUT" "#65 — открыт, а карточка называет его слитым" "open but called merged"
assert_contains "$OUT" "#66 — закрыт без слияния" "closed without merge"
assert_contains "$OUT" "#64 — слит 2026-11-10 15:12 UTC, а карточка пишет о нём как о неслитом" "negated word does not count as merged"

echo "scenario D: alias FMT and GitHub failure are reported as unavailable, not drift"
OUT=$(run '- FMT #1521 слит')
assert_contains "$OUT" "Проверка недоступна — FMT-exocortex-template" "unavailable repo reported"
[ -s "$SANDBOX/drift" ] && { echo "  FAIL unavailability must not be drift"; fails=$((fails+1)); } || echo "  ok   no drift on failure"

echo "scenario E: status word of a neighbour reference does not leak"
OUT=$(run '- PACK-digital-platform #63 слит; PACK-digital-platform #65 открыт')
assert_contains "$OUT" "расхождений: 0" "neighbour 'слит' is not attributed to #65"

echo "scenario F: unknown repo names and plain #N are ignored"
OUT=$(run '- в пак слиты #59–#64; other-repo #5')
assert_contains "$OUT" "нет ссылок" "nothing to check"
assert_not_contains "$OUT" "⚠️" "no warnings"

echo "scenario G: merged PR next to a commit id, no status word -> not a claim, no drift"
OUT=$(run '- [x] (09.11; PACK-digital-platform #63, 2fe1c8b) принцип записан')
assert_contains "$OUT" "расхождений: 0" "bare reference is not flagged"

echo "scenario H: merged PR still described as awaiting merge"
OUT=$(run '- Ф4 — PACK-digital-platform #64 ждёт слияния пилотом')
assert_contains "$OUT" "#64 — слит 2026-11-10 15:12 UTC, а карточка пишет о нём как о неслитом" "pending claim on merged PR"

echo "scenario I: merge older than the window is history, not a claim"
OUT=$(DAYS=30 run '- PACK-digital-platform #50 ждёт слияния')
assert_contains "$OUT" "расхождений: 0" "old merge ignored"

echo "scenario J: a bare '#64 слит' elsewhere in the card acknowledges the merge"
OUT=$(run '- PACK-digital-platform #64 открыт, ждёт пилота
- позже: запрос #64 слит 10.11')
assert_contains "$OUT" "расхождений: 0" "bare acknowledgment counts"

echo "scenario K: default branch and branch without a pending claim are not flagged"
OUT=$(run '- PACK-digital-platform: ветка `main` обновлена
- PACK-digital-platform ветка `wp616-translator-role` — исправления внесены')
assert_contains "$OUT" "расхождений: 0" "no claim, no drift"

echo "scenario L: path first, branch nearest to its own repo name (review В2)"
OUT=$(run '- DS-my-strategy/inbox/WP-616: ветка `wp616-translator-role` в PACK-digital-platform, запрос после закрытия')
assert_contains "$OUT" "слита запросом #64" "branch attributed to the nearest repo"
OUT=$(run '- docs: ветка `wp616-translator-role` ждёт')
assert_contains "$OUT" "нет ссылок" "non-ecosystem directory names are not repos"

echo "scenario M: comma-separated neighbours do not share status words (review С1)"
OUT=$(run '- PACK-digital-platform #63 слит, PACK-digital-platform #65 открыт')
assert_contains "$OUT" "расхождений: 0" "no false alarm for the open neighbour"
OUT=$(run '- PACK-digital-platform #63 слит, PACK-digital-platform #64 ждёт слияния')
assert_contains "$OUT" "#64 — слит" "pending neighbour still caught"

echo "scenario N: wider pending vocabulary (review С2)"
OUT=$(run '- PACK-digital-platform #64 ждет пилота')
assert_contains "$OUT" "#64 — слит" "'ждет' without ё"
OUT=$(run '- ветка `wp616-translator-role` PACK-digital-platform, запрос на слияние создам позже')
assert_contains "$OUT" "слита запросом #64" "'создам позже'"

echo "scenario O: bare acknowledgment is strict (review С3)"
OUT=$(run '- PACK-digital-platform #64 ждёт
- FMT #64 слит')
assert_contains "$OUT" "PACK-digital-platform #64 — слит" "another repo's '#64 слит' does not acknowledge"
OUT=$(run '- PACK-digital-platform #64 ждёт
- запрос #64 слить после закрытия')
assert_contains "$OUT" "PACK-digital-platform #64 — слит" "'слить' is not 'слит'"
OUT=$(run '- PACK-digital-platform #64 ждёт
- запрос #64 пока не будет слит')
assert_contains "$OUT" "PACK-digital-platform #64 — слит" "'не будет слит' is not 'слит'"

echo "scenario P: hanging GitHub stops within the total budget (review В1)"
start=$(date +%s)
OUT=$(GH_SLEEP=60 run '- PACK-digital-platform #64 ждёт
- FMT #1521 ждёт')
took=$(( $(date +%s) - start ))
assert_contains "$OUT" "опрос остановлен" "polling stopped after the first hang"
if [ "$took" -le 35 ]; then echo "  ok   finished in ${took}s"; else echo "  FAIL took ${took}s"; fails=$((fails+1)); fi

echo "scenario Q: tokens in GitHub error text are masked (review Н1)"
OUT=$(GH_FAIL_TOKEN=1 run '- PACK-digital-platform #64 ждёт')
assert_contains "$OUT" "ghp_***" "token masked"
assert_not_contains "$OUT" "abcdef1234567890" "token body absent"

echo "scenario R: issues (WP-561 Ф74) -- the card says 'start with #1567/#1568', both issues are closed"
OUT=$(run '- iwe-local-config #1567 начать с него; iwe-local-config #1568 следом')
assert_contains "$OUT" "iwe-local-config #1567 — обращение закрыто 2026-11-17 12:00 UTC, а карточка этого не говорит" "closed issue named as open work"
assert_contains "$OUT" "iwe-local-config #1568 — обращение закрыто" "second issue too"
OUT=$(run '- iwe-local-config #1567 закрыто, iwe-local-config #1568 исправлено')
assert_contains "$OUT" "расхождений: 0" "card that says closed/fixed agrees"
OUT=$(run '- iwe-local-config #1570 в работе')
assert_contains "$OUT" "расхождений: 0" "open issue is not a mismatch"

# WP-484 И-79: live place, lookup beyond the 300 window, --gate, --today.
gate_run() {  # <card text> -> stdout; exit code in $SANDBOX/rc
  printf '%s\n' "$1" > "$SANDBOX/card.md"
  python3 "$HELPER" "$SANDBOX/card.md" --workspace "$WS" --days 14 --today "${TODAY:-2026-12-09}" --gate
  echo $? > "$SANDBOX/rc"
}
assert_rc() { if [ "$(cat "$SANDBOX/rc")" = "$1" ]; then echo "  ok   $2"; else echo "  FAIL $2 (rc=$(cat "$SANDBOX/rc"))"; fails=$((fails+1)); fi; }
LIVE_CARD='---
phases:
  Ф1: pending  # comment
  Ф2: completed
progress: "PACK-digital-platform #40 ждём"
---
## Ф1 (01.12) · pending
- PACK-digital-platform #50 ждём слияния
## Ф2 (01.12) · completed
- PACK-digital-platform #40 ждём
## Осталось
- ждать PACK-digital-platform #40'

echo "scenario S: pending claims in the live place are compared at any age; gate holds"
OUT=$(gate_run "$LIVE_CARD")
assert_contains "$OUT" "#50 — слит 2020-01-01" "old merge under an open phase is caught"
assert_contains "$OUT" "#40 — закрыт без слияния" "old closure in «Осталось» is caught"
assert_contains "$OUT" "строка 12:" "the live line is quoted, not the closed phase or front matter"
assert_contains "$OUT" "держит публикацию" "gate verdict printed"
assert_not_contains "$OUT" "#40 — закрыт без слияния; строка 10" "the closed phase line is not judged"
assert_rc 1 "gate exits 1"

echo "scenario S2: the front matter decides: phase closed there is not live even if the heading says pending"
OUT=$(gate_run '---
phases:
  Ф1: completed
---
## Ф1 (01.12) · pending
- PACK-digital-platform #50 ждём слияния')
assert_contains "$OUT" "расхождений: 0" "closed phase keeps the window"
assert_rc 0 "gate passes"

echo "scenario S3: a phase without a front matter entry falls back to the heading status"
OUT=$(gate_run '## Ф7 (01.12) · in_progress
- PACK-digital-platform #50 ждём слияния')
assert_contains "$OUT" "#50 — слит" "heading status used"

echo "scenario S4: a bare mention in the live place does not hold a mismatch claimed elsewhere"
OUT=$(TODAY=2026-11-15 gate_run '## Ф2 (01.12) · completed
- PACK-digital-platform #64 ждёт слияния
## Осталось
- см. PACK-digital-platform #64')
assert_contains "$OUT" "расхождений: 0" "gate judges the live place only"
assert_rc 0 "no hold without a claim in the live place"
printf '%s\n' '## Ф2 (01.12) · completed
- PACK-digital-platform #64 ждёт слияния
## Осталось
- см. PACK-digital-platform #64' > "$SANDBOX/card.md"
OUT=$(python3 "$HELPER" "$SANDBOX/card.md" --workspace "$WS" --days 14 --today 2026-11-15)
assert_contains "$OUT" "#64 — слит" "the bundle still reports it"

echo "scenario T: negations and non-claims are not pending"
OUT=$(gate_run '## Осталось
- PACK-digital-platform #40 не ждём
- PACK-digital-platform #50 ожидаемый результат описан')
assert_contains "$OUT" "расхождений: 0" "'не ждём' and 'ожидаемый' are not claims"
assert_rc 0 "gate passes"
OUT=$(gate_run '## Осталось
- PACK-digital-platform #50 будет слит после ревью')
assert_contains "$OUT" "#50 — слит" "'будет слит' is a pending claim"

echo "scenario U: number beyond the recent list is looked up on its own (the WP-503 case)"
OUT=$(TODAY=2027-06-01 gate_run '## Осталось
- ждать PACK-digital-platform #1668')
assert_contains "$OUT" "#1668 — закрыт без слияния" "closed-without-merge found months later"
assert_rc 1 "gate holds"
OUT=$(gate_run '## Осталось
- PACK-digital-platform #9999 ждём')
assert_contains "$OUT" "расхождений: 0" "unknown number (404) is not a mismatch"
assert_not_contains "$OUT" "Проверка недоступна" "404 is not 'unavailable'"

echo "scenario V: GitHub error on the lookup is 'not checked', never a hold"
OUT=$(GH_API_FAIL=1 gate_run '## Осталось
- ждать PACK-digital-platform #1668')
assert_contains "$OUT" "Проверка недоступна — PACK-digital-platform #1668 — HTTP 502" "lookup failure reported"
assert_rc 0 "gate passes when GitHub fails"

echo "scenario W: close runner mode reports but does not hold"
OUT=$(IWE_MERGE_REFS_GATE=report gate_run "$LIVE_CARD")
assert_contains "$OUT" "только сообщить" "report verdict printed"
assert_rc 0 "report mode exits 0"

echo "scenario Y: Fable review 09.12 -- headings of levels 3-4, by place, words of other work"
OUT=$(gate_run '---
phases:
  Ф12: "pending"
  Ф13: completed
---
## Фазы
### Ф12 — проверка
- ждём PACK-digital-platform #50
## Осталось
### Ф13 (архив)
- ждём PACK-digital-platform #40')
assert_contains "$OUT" "#50 — слит" "### phase open in front matter (quoted status) is live"
assert_not_contains "$OUT" "#40" "### closed phase under «Осталось» is not live"
assert_rc 1 "held for #50 only"
OUT=$(gate_run '## История
- PACK-digital-platform #50 слит
## Что осталось
- ждём PACK-digital-platform #50')
assert_contains "$OUT" "#50 — слит" "acknowledgment elsewhere does not clear the live line"
assert_rc 1 "held by place"
OUT=$(gate_run '## Осталось
- после закрытия РП проверить PACK-digital-platform #50
- создать тест по образцу PACK-digital-platform #50
- вопрос открыт: как в PACK-digital-platform #40
- Ф5 на ревью у Codex (основа — PACK-digital-platform #50)
- [x] ждём PACK-digital-platform #50 — слияние подтверждено
- ~~ждём PACK-digital-platform #40~~ сделано
- PACK-digital-platform #65 пока не был слит
- PACK-digital-platform #65 должен быть слит')
assert_contains "$OUT" "расхождений: 0" "words about other work, done and struck lines, negations do not hold"
assert_rc 0 "no hold"
OUT=$(gate_run '## Осталось
- PACK-digital-platform #40 открыт, ждёт пилота
- дождаться PACK-digital-platform #50')
assert_contains "$OUT" "#40 — закрыт без слияния" "'#N открыт' right after the reference"
assert_contains "$OUT" "#50 — слит" "'дождаться'"
OUT=$(GH_SLEEP=3 WP_MERGE_REFS_GATE_BUDGET=1 gate_run '## Осталось
- ждём PACK-digital-platform #50')
# The pool and the query run out of the same second, so either of the two reasons may be printed.
assert_contains "$OUT" "Проверка недоступна — PACK-digital-platform #50 — " "own small budget"
assert_rc 0 "budget exhausted is not a hold"

echo "scenario X: without --gate the exit code stays 0; bad --today is refused"
printf '%s\n' "$LIVE_CARD" > "$SANDBOX/card.md"
python3 "$HELPER" "$SANDBOX/card.md" --workspace "$WS" --today 2026-12-09 >/dev/null; echo $? > "$SANDBOX/rc"
assert_rc 0 "bundle mode never fails"
python3 "$HELPER" "$SANDBOX/card.md" --workspace "$WS" --today 09.12.2026 >/dev/null 2>&1; echo $? > "$SANDBOX/rc"
assert_rc 2 "bad --today"

if [ "$fails" -gt 0 ]; then echo "FAILED: $fails"; exit 1; fi
echo "ALL OK"
