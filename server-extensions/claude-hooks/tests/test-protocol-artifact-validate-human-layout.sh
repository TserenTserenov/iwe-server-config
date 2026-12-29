#!/bin/bash
# test-protocol-artifact-validate-human-layout.sh -- WP-561 F122
# (bug-2026-12-29-artifact-validate-hook-blocks-human-layout-dayplan): a DayPlan
# in the human layout is judged by the governance repo's own checker, an old
# draft keeps the old rules, and a missing or crashed checker blocks.
#
# Run: bash .claude/hooks/tests/test-protocol-artifact-validate-human-layout.sh
set -uo pipefail

HOOK="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/protocol-artifact-validate.sh"
WORKDIR=$(mktemp -d)
trap 'rm -rf "$WORKDIR"' EXIT
PASS=0
FAIL=0
GOV="$WORKDIR/gov-repo"
PLAN="current/DayPlan 2026-12-30.md"
CHECKER="$GOV/scripts/day-open-human-layout.py"
MARKER='<!-- dayplan-layout: human-v1 -->'
mkdir -p "$GOV/current" "$GOV/scripts"
git -C "$GOV" init -q

# Stand-in with the real checker's contract: 0 = ok, 3 + "❌ ..." lines = refused.
cat > "$CHECKER" <<'PY'
import sys

assert sys.argv[1] == "check"
if "План на сегодня" in open(sys.argv[2], encoding="utf-8").read():
    sys.exit(0)
print("❌ раскладка плана дня: нет раздела «План на сегодня»")
sys.exit(3)
PY

write_plan() { printf '%s\n' "$@" > "$GOV/$PLAN"; }
stage_plan() { git -C "$GOV" add "$PLAN"; }

expect() { # <name> <block|pass> <text the output must contain>
  local out got=pass
  out=$(jq -n --arg cwd "$GOV" '{tool_name: "Bash", tool_input: {command: "git commit -m x"}, cwd: $cwd}' \
    | IWE_GOVERNANCE_REPO=gov-repo IWE_WORKSPACE="$WORKDIR" bash "$HOOK" 2>/dev/null)
  [ "$(jq -r '.decision // empty' <<<"$out")" = block ] && got=block
  if [ "$got" = "$2" ] && grep -qF -- "$3" <<<"$out"; then
    PASS=$((PASS + 1)); echo "PASS: $1"
  else
    FAIL=$((FAIL + 1)); echo "FAIL: $1 (expected $2 with '$3', got $got: $out)"
  fi
}

write_plan "$MARKER" 'План на сегодня'
stage_plan
expect "human layout accepted by its checker" pass "прошёл валидацию"

write_plan "$MARKER" 'сломано'
expect "valid in the index, broken on disk -> labelled block" block "[копия на диске]"
stage_plan
expect "human layout refused -> the checker's finding is shown" block "нет раздела «План на сегодня»"

write_plan 'План на сегодня'
stage_plan
expect "old draft keeps the old rules" block "Портфель в работе"

write_plan "в тексте $MARKER упомянута отметка" 'План на сегодня'
stage_plan
expect "marker inside a sentence does not switch the rules" block "Портфель в работе"

write_plan "$MARKER" 'План на сегодня'
stage_plan
echo 'raise RuntimeError("boom")' > "$CHECKER"
expect "crashed checker blocks" block "не отработала (код 1)"

rm "$CHECKER"
expect "missing checker blocks" block "проверка не найдена"

echo
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
