#!/usr/bin/env bash
# archive-done-wp-merge-refs-gate-smoke.sh -- WP-484 И-79: a WP whose card still says
# "ждём #N" for a pull request that was closed is not archived; the card stays in inbox/.
# GitHub trouble does not block; IWE_MERGE_REFS_GATE=off skips the check. Stub gh, no network.
set -uo pipefail

ARCHIVER="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/archive-done-wp.sh"
[ -f "$ARCHIVER" ] || { echo "FAIL: $ARCHIVER not found"; exit 1; }

SANDBOX=$(mktemp -d)
trap 'rm -rf "$SANDBOX"' EXIT
fails=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fails=$((fails + 1)); }

IWE="$SANDBOX/iwe"
mkdir -p "$IWE/PACK-digital-platform" "$IWE/DS-strategy/archive/wp-contexts"
git -C "$IWE/PACK-digital-platform" init -q
git -C "$IWE/PACK-digital-platform" remote add origin "git@github.com:Org/PACK-digital-platform.git"

GH="$SANDBOX/gh"
cat > "$GH" <<'EOF'
#!/usr/bin/env bash
[ -n "${GH_FAIL:-}" ] && { echo "HTTP 502: Bad Gateway" >&2; exit 1; }
case "$*" in
  "api repos/Org/PACK-digital-platform/issues/40") echo '{"number":40,"state":"closed","pull_request":{}}' ;;
  "api repos/Org/PACK-digital-platform/pulls/40") echo '{"state":"closed","merged_at":null,"closed_at":"2020-01-01T00:00:00Z","head":{"ref":"x"}}' ;;
  "pr list"*) echo '[{"number":40,"state":"CLOSED","headRefName":"x","mergedAt":null,"closedAt":"2020-01-01T00:00:00Z"}]' ;;
  *) echo '[]' ;;
esac
EOF
chmod +x "$GH"
export WP_MERGE_REFS_GH="$GH" IWE_GOVERNANCE_REPO=DS-strategy

make_card() {
  rm -rf "$IWE/DS-strategy/inbox"
  mkdir -p "$IWE/DS-strategy/inbox/WP-9"
  printf '%s\n' '---' 'wp: 9' 'status: done' '---' '## Осталось' '- ждём PACK-digital-platform #40' \
    > "$IWE/DS-strategy/inbox/WP-9/WP-9.md"
}

echo "scenario 1: stale 'ждём #40' (closed without merge) holds the archive"
make_card
OUT=$(bash "$ARCHIVER" 9 "$IWE" 2>&1); RC=$?
[ "$RC" -eq 1 ] && ok "exit 1" || bad "exit $RC"
printf '%s' "$OUT" | grep -q "исправьте строку и повторите архивацию" && ok "says what to fix" || bad "message: $OUT"
[ -f "$IWE/DS-strategy/inbox/WP-9/WP-9.md" ] && ok "card stays in inbox" || bad "card moved"

echo "scenario 2: GitHub failure does not hold the archive"
make_card
OUT=$(GH_FAIL=1 bash "$ARCHIVER" 9 "$IWE" 2>&1)
printf '%s' "$OUT" | grep -q "Проверка недоступна" && ok "reported as not checked" || bad "no 'not checked' line: $OUT"
printf '%s' "$OUT" | grep -q "исправьте строку" && bad "held on GitHub failure" || ok "not held"

echo "scenario 2b: the close runner's report mode is not inherited by the archive"
make_card
IWE_MERGE_REFS_GATE=report bash "$ARCHIVER" 9 "$IWE" >/dev/null 2>&1; RC=$?
[ "$RC" -eq 1 ] && ok "still held under report" || bad "exit $RC under report"

echo "scenario 3: IWE_MERGE_REFS_GATE=off skips the check"
make_card
OUT=$(IWE_MERGE_REFS_GATE=off bash "$ARCHIVER" 9 "$IWE" 2>&1)
printf '%s' "$OUT" | grep -q "Запросы на слияние" && bad "check ran" || ok "check skipped"

if [ "$fails" -gt 0 ]; then echo "FAILED: $fails"; exit 1; fi
echo "ALL OK"
