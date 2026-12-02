#!/bin/bash
# create-wp-links-scoped-exception-smoke.sh -- bug 2026-11-30 (found while creating WP-628):
# create-wp.sh validated links as `--wp new`, so a pilot decision with `scope: [WP-N]`
# could never admit the WP it was written for. The links gate must check the number
# create-wp.sh is about to assign:
#   1) decision scope [WP-101], next number 101 -> WP-101 is created;
#   2) same decision, next number 102 -> refused, no card written.
set -uo pipefail

SCRIPTS_DIR="$(cd "$(dirname "$0")/.." && pwd)" || { echo "FAIL: cannot resolve scripts dir from $0"; exit 1; }
CREATE_WP="${CREATE_WP_UNDER_TEST:-$SCRIPTS_DIR/create-wp.sh}"
[ -f "$CREATE_WP" ] || { echo "FAIL: $CREATE_WP not found"; exit 1; }
# wp-links.py lives in the governance repo, not in this one. The extension delivery
# gate runs this test from a lone snapshot clone with IWE_* stripped, where the
# governance checkout is not inside the root folder (WP-503 I-22: create-wp.sh held
# back from the server since 2026-11-30). Look inside this root checkout, then in
# ~/IWE; nothing found -> 77 "not verified" (WP-484 F274), not a failure.
# An explicit WP_LINKS_UNDER_TEST that does not exist is the caller's error -> 1.
GOV_NAME="${IWE_GOVERNANCE_REPO:-DS-my-strategy}"
if [ -n "${WP_LINKS_UNDER_TEST:-}" ]; then
  WP_LINKS="$WP_LINKS_UNDER_TEST"
  [ -f "$WP_LINKS" ] || { echo "FAIL: WP_LINKS_UNDER_TEST=$WP_LINKS not found"; exit 1; }
else
  WP_LINKS=""
  candidates=("$SCRIPTS_DIR/../$GOV_NAME/scripts/wp-links.py")
  [ -n "${HOME:-}" ] && candidates+=("$HOME/IWE/$GOV_NAME/scripts/wp-links.py")
  for candidate in "${candidates[@]}"; do
    [ -f "$candidate" ] && { WP_LINKS="$candidate"; break; }
  done
  [ -n "$WP_LINKS" ] || { echo "NOT VERIFIED: wp-links.py not found inside this checkout or in ~/IWE (set WP_LINKS_UNDER_TEST)"; exit 77; }
fi
echo "wp-links.py under test: $WP_LINKS"
# wp-links.py imports yaml; create-wp.sh runs it with the python3 found on PATH.
python3 -c 'import yaml' 2>/dev/null || { echo "NOT VERIFIED: python3 on PATH has no PyYAML (wp-links.py needs it)"; exit 77; }

FAILURES=0
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

check() {  # check <name> <expected> <actual>
  if [ "$2" = "$3" ]; then
    echo "  ok: $1"
  else
    echo "  FAIL: $1 -- ожидалось '$2', получено '$3'"
    FAILURES=$((FAILURES + 1))
  fi
}

LINKS='{"needs":{"none":"personal","decision":"D-test-personal"},"promises":{"none":"personal","decision":"D-test-personal-p"},"changes":{"none":"personal","decision":"D-test-personal-c"}}'

make_sources() {  # make_sources <root>: minimal lists wp-links.py parses before any exception check
  local src="$1/SRC"
  mkdir -p "$src/promises"
  printf '| № | Потребность | Обещания |\n|---|---|---|\n| 1 | Тест | DP.SC.001 |\n' > "$src/needs.md"
  : > "$src/promises/DP.SC.001-test.md"
  printf '| Код | № потребности | Стадия | Система |\n|---|---|---|---|\n| Ц1-01 | 1 | план | Тест |\n' > "$src/changes.md"
  printf '| Код | Потребность | Изменение | РП |\n|---|---|---|---|\n| Ц1-01 | 1 | тест | РП-100 |\n' > "$src/owners.md"
  git -C "$src" init -q -b main
  git -C "$src" -c user.email=t@t -c user.name=t add -A
  git -C "$src" -c user.email=t@t -c user.name=t commit -q -m init
}

make_gov() {  # make_gov <dir> <last existing WP number>
  local gov="$1" last="$2"
  make_sources "$(dirname "$gov")"
  mkdir -p "$gov/inbox" "$gov/docs" "$gov/machine" "$gov/scripts"
  cp "$WP_LINKS" "$gov/scripts/wp-links.py"
  cat > "$gov/docs/WP-REGISTRY.md" <<REG
| # | P | Название | Ст | Репо | Ставка | Бюджет | Комментарий |
|---|---|----------|----|----|--------|--------|-------------|
| $last | P2 | Существующий РП | 🔄 | test | — | 1h | — |
REG
  cat > "$gov/machine/wp-links-policy.yaml" <<'POL'
schema: wp-links-policy/1
sources:
  needs: SRC/needs.md
  promises_dirs: [SRC/promises]
  changes: SRC/changes.md
  code_owners: SRC/owners.md
rules:
  new_wp: enforce
  new_phase: enforce
  systems: observe
decisions: machine/wp-links-decisions.yaml
POL
  cat > "$gov/machine/wp-links-decisions.yaml" <<'DEC'
- id: D-test-personal
  field: needs
  allows: {none: personal}
  scope: [WP-101]
  source: "smoke fixture"
- id: D-test-personal-p
  field: promises
  allows: {none: personal}
  scope: [WP-101]
  source: "smoke fixture"
- id: D-test-personal-c
  field: changes
  allows: {none: personal}
  scope: [WP-101]
  source: "smoke fixture"
DEC
  git -C "$gov" init -q -b main
  git -C "$gov" -c user.email=t@t -c user.name=t add -A
  git -C "$gov" -c user.email=t@t -c user.name=t commit -q -m init
}

run_create() {  # run_create <root> <gov name> <log>
  IWE_ROOT="$1" IWE_WORKSPACE="$1" IWE_GOVERNANCE_REPO="$2" IWE_SCRIPTS="$SCRIPTS_DIR" \
    bash "$CREATE_WP" --title "Личная система" --budget 1h --priority P3 \
    --no-consent-check --no-artifactor-check --no-weekplan \
    --links "$LINKS" > "$3" 2>&1
}

# 1) in scope: next number is 101
ROOT1="$TMP/in"; mkdir -p "$ROOT1/.claude/state"
make_gov "$ROOT1/DS-test-strategy" 100
run_create "$ROOT1" DS-test-strategy "$TMP/in.log"
check "РП-101 в области решения создан" "0" "$?"
check "карточка РП-101 записана" "yes" "$([ -f "$ROOT1/DS-test-strategy/inbox/WP-101/WP-101.md" ] && echo yes || echo no)"

# 2) out of scope: next number is 102
ROOT2="$TMP/out"; mkdir -p "$ROOT2/.claude/state"
make_gov "$ROOT2/DS-test-strategy" 101
run_create "$ROOT2" DS-test-strategy "$TMP/out.log"
check "РП-102 вне области решения отклонён" "1" "$?"
check "карточка РП-102 не записана" "no" "$([ -e "$ROOT2/DS-test-strategy/inbox/WP-102" ] && echo yes || echo no)"
check "отказ называет номер РП-102" "1" "$(grep -q 'РП-102 вне области решения D-test-personal' "$TMP/out.log" && echo 1 || echo 0)"

if [ "$FAILURES" -gt 0 ]; then
  echo "FAIL: $FAILURES проверок не прошло"
  echo "--- in.log ---"; cat "$TMP/in.log"
  echo "--- out.log ---"; cat "$TMP/out.log"
  exit 1
fi
echo "PASS: create-wp-links-scoped-exception-smoke"
