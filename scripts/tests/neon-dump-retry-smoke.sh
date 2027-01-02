#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Runs the dump script embedded in modules/backup.nix against a stub pg_dump:
# a transient failure is retried, a permanent one is counted, other DBs still
# get dumped, the full error is logged and pieces of a password never are.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
mkdir "$work/bin"

# "slash", "at", "percent", "zero" and "query" get the texts pg_dump 17.6 prints when
# the password has an unencoded "/", "@", "%" or "&", or a %00.
cat > "$work/bin/pg_dump" <<'STUB'
#!/usr/bin/env bash
url="${*: -1}"
db=${url##*/}
db=${db%%\?*}
echo "$db" >> "$WORK/calls"
echo "$url" >> "$WORK/urls"
calls=$(grep -cx "$db" "$WORK/calls")
echo "dump of $db"
case "$db" in
  slash) error='invalid integer value "PWHEAD" for connection option "port"' ;;
  at) error='could not translate host name "PWTAIL@h" to address' ;;
  percent) error='invalid percent-encoded token: "PWHEAD%PWTAIL"' ;;
  zero) error='forbidden value %00 in percent-encoded value: "PWHEAD%00PWTAIL"' ;;
  query) error='missing key/value separator "=" in URI query parameter: "PWTAIL"' ;;
  *PWTAIL*) error='connection to server failed' ;;
  broken) error="server closed the connection: $url" ;;
  flaky) [ "$calls" -gt 1 ] || error="server closed the connection: $url" ;;
esac
[ -n "${error:-}" ] || exit 0
echo "pg_dump: error: $error" >&2
echo "pg_dump: detail: Query was: SET DATESTYLE = ISO" >&2
exit 1
STUB
cat > "$work/bin/sleep" <<'STUB'
#!/usr/bin/env bash
echo "$1" >> "$WORK/sleeps"
STUB
chmod +x "$work/bin/pg_dump" "$work/bin/sleep"

printf '# comment\n\n' > "$work/connections"
while read -r credentials tail; do
  echo "postgresql://${credentials}@$tail" >> "$work/connections"
done <<'DBS'
u:PWHEADPWTAIL h/broken?sslmode=require&channel_binding=require
u:PWHEAD/PWTAIL h/slash
u:PWHEAD@PWTAIL h/at
u:PWHEAD%PWTAIL h/percent
u:PWHEAD%00PWTAIL h/zero
u h/query?password=PWHEAD&PWTAIL
u:PWHEAD/PWTAIL h:5432
u:PWHEADPWTAIL h:5432
u:PWHEAD%2FPWTAIL h/flaky
u:PWHEADPWTAIL h/healthy
u:PWHEAD-pooler.PWTAIL ep-a-1-pooler.c-2.neon.tech/pooled?sslmode=require
DBS

awk '/writeShellScript "restic-neon-dump"/ { on = 1; next } on && /^  \047\047;$/ { exit } on' \
  "$root/modules/backup.nix" \
  | sed -e "s#\${pkgs.postgresql_17}/bin/pg_dump#$work/bin/pg_dump#" \
        -e "s#/etc/restic/neon-connections#$work/connections#" \
        -e "s#/tmp/restic-neon#$work/out#g" > "$work/dump.sh"
grep -q "$work/bin/pg_dump" "$work/dump.sh" || { echo "FAIL: dump script not extracted"; exit 1; }

WORK="$work" PATH="$work/bin:$PATH" bash "$work/dump.sh" > "$work/log" 2>&1

fail() { echo "FAIL: $1"; cat "$work/log"; exit 1; }
expect_calls() {
  [ "$(grep -cx "$1" "$work/calls")" -eq "$2" ] || fail "$1: expected $2 pg_dump calls"
}
if grep -qE 'PWHEAD|PWTAIL' "$work/log"; then fail "password leaked to the log"; fi
expect_calls broken 3
expect_calls flaky 2
expect_calls healthy 1
grep -q 'PWHEAD-pooler[.]PWTAIL@ep-a-1[.]c-2[.]neon[.]tech/pooled?sslmode=require$' "$work/urls" \
  || fail "the dump must bypass the pooler host and keep the rest of the URL"
[ "$(grep 'заменён на прямой' "$work/log")" = "  Адрес посредника заменён на прямой: pooled" ] \
  || fail "only the rewritten address is reported"
[ "$(cat "$work/out-fail-count")" = 8 ] || fail "fail count must be 8"
[ "$(cat "$work/out/flaky.dump")" = "dump of flaky" ] || fail "flaky dump missing"
[ "$(cat "$work/out/healthy.dump")" = "dump of healthy" ] || fail "healthy dump missing"
[ ! -e "$work/out/broken.dump" ] || fail "truncated dump left for the snapshot"
grep -q "OK=3 ОШИБКА=8" "$work/log" || fail "summary line"
grep -q "server closed the connection" "$work/log" || fail "first error line is not logged"
[ "$(tr '\n' ' ' < "$work/sleeps")" = "20 40 20 40 20 40 20 40 20 40 20 40 20 40 20 40 20 " ] || fail "pauses between attempts"
echo "neon-dump-retry-smoke: OK"
