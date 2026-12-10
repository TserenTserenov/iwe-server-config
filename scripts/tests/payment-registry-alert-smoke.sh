#!/usr/bin/env bash
# Personal delivery and episode state, with only transport/clock/journal stubbed.
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export HOME="$T/home" IWE_NOTIFY_BIN="$T/bin/iwe-notify" CALLS="$T/calls" TEAM="$T/team" RESULT="$T/result"
mkdir -p "$T/bin" "$HOME"
export PATH="$T/bin:$PATH" TELEGRAM_BOT_TOKEN=test TELEGRAM_CHAT_ID=personal TELEGRAM_TEAM_CHAT_ID=team
cat > "$IWE_NOTIFY_BIN" <<'STUB'
#!/bin/bash
printf '%s|%s|%s\n' "${TELEGRAM_NEEDS_DECISION:-}" "${TELEGRAM_ACTION:-}" "${@: -1}" >> "$CALLS"
result=$(cat "$RESULT" 2>/dev/null || echo auto)
if [ "$result" = auto ]; then
  if [ "${TELEGRAM_NEEDS_DECISION:-0}" = 1 ]; then result=sent; else result=deferred; fi
fi
echo "iwe-notify: outcome=$result"
case "$result" in transport-failed|skipped) exit 2 ;; esac
STUB
cat > "$T/bin/curl" <<'STUB'
#!/bin/bash
printf '%q ' "$@" >> "$TEAM"
printf '\n' >> "$TEAM"
STUB
printf '#!/bin/bash\necho "Cannot read Aisystant"\n' > "$T/bin/journalctl"
printf '#!/bin/bash\nexit 0\n' > "$T/bin/flock"
chmod +x "$T/bin/"*
SCRIPT="$REPO_ROOT/scripts/payment-registry-alert.sh"
STATE="$HOME/IWE/.claude/state/failure-alert/payment-registry"
P=payment-registry-sync-payment.service
C=payment-registry-sync-contract.service
run() { bash "$SCRIPT" "$@" >/dev/null; }
count() { [ ! -f "$CALLS" ] && echo 0 || grep -c '^\(0\|1\)|' "$CALLS"; }
run failure "$P"
[ "$(count)" -eq 1 ] && [ -s "$STATE/announced-at" ]
grep -q '^1|проверить сервер LMS и сообщить его администратору' "$CALLS"
grep -q '^Что делать: проверить сервер LMS и сообщить его администратору' "$CALLS"
run failure "$C"
[ "$(count)" -eq 1 ]
echo "$(( $(date +%s) - 21601 ))" > "$STATE/announced-at"
run failure "$P"
[ "$(count)" -eq 2 ]
grep -q '^0|пока ничего|' "$CALLS"
run success "$P"
[ "$(count)" -eq 2 ]
run success "$C"
[ "$(count)" -eq 3 ] && [ ! -f "$STATE/announced-at" ]
[ "$(wc -l < "$TEAM")" -eq 2 ]
# The only raw requests are separately configured team copies.
! grep -q 'chat_id=personal' "$TEAM"
for outcome in transport-failed quarantined not-sent skipped; do
  echo "$outcome" > "$RESULT"
  before=$(count)
  if run failure "$P"; then echo "unexpected acceptance: $outcome" >&2; exit 1; fi
  [ "$(count)" -eq "$((before + 1))" ]
  [ ! -f "$STATE/announced-at" ]
  [ "$(wc -l < "$TEAM")" -eq 2 ]
done
# A durable deferral is accepted once, but never described as a phone delivery.
echo deferred > "$RESULT"
run failure "$P"
before=$(count)
run failure "$P"
[ "$(count)" -eq "$before" ] && [ -s "$STATE/announced-at" ]
# Unknown causes must still give a concrete pilot action, in metadata and text.
rm -rf "$STATE"
echo auto > "$RESULT"
printf '#!/bin/bash\necho "unclassified failure"\n' > "$T/bin/journalctl"
: > "$CALLS"
run failure "$P"
[ "$(count)" -eq 1 ]
grep -q '^1|открыть новую беседу с Claude' "$CALLS"
grep -q '^Что делать: открыть новую беседу с Claude' "$CALLS"
run success "$P"
[ "$(count)" -eq 2 ]
grep -q '^0|пока ничего|✅' "$CALLS"
# The nightly full subscription sync is a known service: its failure is announced.
F=payment-registry-sync-subscription-full.service
before=$(count)
run failure "$F"
[ "$(count)" -eq "$((before + 1))" ]
grep -q 'полная сверка подписок' "$CALLS"
run success "$F"
# flock is stubbed above, so the script runs here whatever the unit PATH is.
# Both units that run it must ship util-linux themselves: commonPath lacks it,
# and the recovery unit failed on every successful sync from 29.11.2026.
NIX="$REPO_ROOT/modules/systemd-timers.nix"
unit_path() {
  awk -v unit="$1" 'index($0, "systemd.services.\"" unit "\"") { inside = 1 }
    inside && /^ *path *=/ { print; exit }' "$NIX"
}
for unit in iwe-failure-alert@ payment-registry-recovered@; do
  unit_path "$unit" | grep -q 'util-linux' \
    || { echo "FAIL: $unit has no util-linux (flock) on its path" >&2; exit 1; }
done
echo 'payment delivery: first/repeat/recovery, 4 failures, durable deferral and team isolation passed'
