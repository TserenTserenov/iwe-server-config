#!/usr/bin/env bash
# WP-484 F316 item 3: a close from an isolated copy names uncommitted files left in the
# shared governance checkout, without refusing and without guessing their owner.
set -uo pipefail

GUARD="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/session-guard.sh"
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/session-guard-shared-leftovers.XXXXXX")
trap 'rm -rf "$ROOT"' EXIT
GOV="$ROOT/DS-strategy"
SES="$ROOT/MC-sessions"
# The environment goes to the guard only: a host git wrapper would treat the fixture as canonical.
guard() {
  (cd "$SES" && IWE_ROOT="$ROOT" IWE_GOVERNANCE_REPO=DS-strategy IWE_SESSIONS_ROOT="$SES" \
    IWE_FROZEN_CANONICAL_PATH="" CLAUDE_CODE_SESSION_ID=shared-leftovers-fixture bash "$GUARD" "$@")
}
FAILURES=0
check() {  # <name> <expected> <actual>
  if [ "$2" = "$3" ]; then echo "  ok: $1"; else echo "  FAIL: $1 (expected '$2', got '$3')"; FAILURES=$((FAILURES + 1)); fi
}
count() { printf '%s\n' "$OUT" | grep -cF -- "$1"; }

for repo in "$GOV" "$SES"; do
  git init -q -b main "$repo"
  git -C "$repo" config user.email test@test.local
  git -C "$repo" config user.name test
  mkdir -p "$repo/inbox/WP-999"
  printf 'hypothesis_relation: "tests"\n' > "$repo/inbox/WP-999/WP-999.md"
  git -C "$repo" add inbox
  git -C "$repo" commit -q -m seed
  git init -q --bare "$repo-origin.git"
  git -C "$repo" remote add origin "$repo-origin.git"
  git -C "$repo" push -q origin main
done
guard open --wp WP-999 --agent fixture --slug leftovers --task t >/dev/null 2>&1
SEM=$(find "$ROOT/.iwe-runtime/sessions" -name 'fixture-*.open' | head -1)
[ -n "$SEM" ] || { echo "FAIL: fixture session did not open"; exit 1; }
close() { OUT=$(guard close --wp WP-999 --agent fixture --slug leftovers 2>&1); RC=$?; }

ORZ=$(sed -n 's/^orz_file: //p' "$SEM")
mkdir -p "$SES/$(dirname "$ORZ")"
{ printf -- '---\ndate: 2026-12-24\ntype: peer-session\nwp: WP-999\nagent: fixture\nduration_h: 0.1\nartifacts: []\n---\n'
  for heading in 'Главный инсайт' 'Контекст' 'Достигнуто' 'Ключевые решения'; do printf '\n## %s\ntest\n' "$heading"; done; } > "$SES/$ORZ"
git -C "$SES" add "$ORZ"
git -C "$SES" commit -q -m orz
git -C "$SES" push -q origin main

git -C "$GOV" worktree add -q -b isolated "$ROOT/copy" main
grep -vE '^(governance_worktree|isolated_worktree): ' "$SEM" > "$SEM.tmp"
awk -v copy="$ROOT/copy" '{ print } /^slug: / { print "governance_worktree: " copy; print "isolated_worktree: " copy }' "$SEM.tmp" > "$SEM"
rm -f "$SEM.tmp"

close
check "clean shared checkout: silent" 0 "$(count 'лежат неопубликованные правки')"
CLEAN_RC=$RC

echo letter >> "$GOV/inbox/WP-999/WP-999.md"
echo own > "$GOV/inbox/own note.md"
echo escape > "$GOV/inbox/$(printf 'bad\033[31m\nname.md')"
echo "file: inbox/own note.md" >> "$SEM"
close
check "the notice does not change the result of the close" "$CLEAN_RC" "$RC"
check "notice is printed once" 1 "$(count 'лежат неопубликованные правки')"
check "a foreign file is named without an owner" 1 "$(printf '%s\n' "$OUT" | grep -F 'WP-999.md (' | grep -cF 'владелец не установлен')"
check "a file claimed by the session is marked" 1 "$(printf '%s\n' "$OUT" | grep -F 'own' | grep -cF 'путь заявлен этой сессией')"
check "terminal escape is not printed raw" 0 "$(count "$(printf 'bad\033')")"

for n in $(seq 1 25); do echo x > "$GOV/inbox/extra-$n.md"; done
close
check "a long list is cut with a count" 1 "$(count '… и ещё 8')"

# The real function and its real call line, with a stderr that refuses every write.
{ echo 'set -euo pipefail'
  printf 'IWE_ROOT=%q GOV_REPO=DS-strategy SEM_FILE=%q\n' "$ROOT" "$SEM"
  printf 'semaphore_governance_worktree() { echo %q; }\n' "$ROOT/copy"
  sed -n '/^_warn_shared_checkout_leftovers()/,/^}/p' "$GUARD"
  grep -E '^ +_warn_shared_checkout_leftovers "\$SEM_FILE"' "$GUARD"
  echo 'echo reached'; } > "$ROOT/unwritable.sh"
check "an unwritable stderr does not stop the close" reached "$(bash "$ROOT/unwritable.sh" 2>&-)"

mv "$GOV/.git/index" "$GOV/.git/index.saved"
printf 'broken' > "$GOV/.git/index"
close
check "an unreadable shared checkout is reported" 1 "$(count 'не удалось проверить общую папку')"
mv "$GOV/.git/index.saved" "$GOV/.git/index"

[ "$FAILURES" -eq 0 ] || { printf '%s\n' "$OUT"; echo "FAIL: $FAILURES"; exit 1; }
echo "PASS: shared checkout leftovers notice"
