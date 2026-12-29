#!/usr/bin/env bash
# Smoke test for refs-sync-broker.sh (WP-530 F66 Требование А). Throwaway
# sandbox repos and registry only -- never touches a real IWE_ROOT.
set -euo pipefail

BROKER="${BROKER_UNDER_TEST:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/refs-sync-broker.sh}"
SANDBOX=$(mktemp -d)
trap 'rm -rf "$SANDBOX"' EXIT

fail() { echo "FAIL: $1" >&2; exit 1; }
pass() { echo "PASS: $1"; }

# IWE_ROOT only -- IWE_RUNTIME is a platform-wide agent-runtime identifier
# (.claude/settings.json), not a path; the broker derives its state dir from
# $IWE_ROOT/.iwe-runtime with no env override (real-world bug found and
# fixed 2026-09-26, same class as wp-reopen-gate.sh's).
export IWE_ROOT="$SANDBOX/root"
IWE_RUNTIME="$SANDBOX/root/.iwe-runtime"
mkdir -p "$IWE_ROOT"

# --- fixture: a bare origin and a clone the broker will fetch into ---
BARE="$SANDBOX/origin.git"
REPO="$IWE_ROOT/gov-repo"
git init -q --bare "$BARE"
git clone -q "$BARE" "$REPO"
echo "content v1" > "$REPO/card.md"
git -C "$REPO" add card.md
git -C "$REPO" -c user.email=t@t -c user.name=t commit -q -m "v1"
git -C "$REPO" push -q origin main

REGISTRY="$SANDBOX/registry.yaml"
cat > "$REGISTRY" <<EOF
repos:
  - path: gov-repo
    remote: origin
    refspec: "+refs/heads/main:refs/remotes/origin/main"
EOF
export REFS_SYNC_REGISTRY="$REGISTRY"

# 1. run: fetches into refs/remotes/*, does NOT touch the working tree.
echo "content v2 on remote, not yet in working tree" > /dev/null   # doc only
BARE_CLONE_FOR_PUSH="$SANDBOX/push-clone"
git clone -q "$BARE" "$BARE_CLONE_FOR_PUSH"
echo "content v2" > "$BARE_CLONE_FOR_PUSH/card.md"
git -C "$BARE_CLONE_FOR_PUSH" add card.md
git -C "$BARE_CLONE_FOR_PUSH" -c user.email=t@t -c user.name=t commit -q -m "v2"
git -C "$BARE_CLONE_FOR_PUSH" push -q origin main

bash "$BROKER" run
remote_head=$(git -C "$REPO" rev-parse origin/main)
bare_head=$(git -C "$BARE" rev-parse main)
[ "$remote_head" = "$bare_head" ] || fail "после run() refs/remotes/origin/main должен совпадать с origin, не совпал"
[ "$(cat "$REPO/card.md")" = "content v1" ] || fail "run() не должен трогать рабочее дерево, но card.md изменился"
pass "run() обновляет refs/remotes/origin/main и не трогает рабочее дерево"

# 2. dirty working tree + untracked file: run() must still succeed (fetch,
#    not merge -- freeze-safety is the whole point of Требование А).
echo "local WIP" >> "$REPO/card.md"
echo "untracked scratch" > "$REPO/scratch.md"
BARE_CLONE_FOR_PUSH2="$SANDBOX/push-clone2"
git clone -q "$BARE" "$BARE_CLONE_FOR_PUSH2"
echo "content v3" > "$BARE_CLONE_FOR_PUSH2/card.md"
git -C "$BARE_CLONE_FOR_PUSH2" add card.md
git -C "$BARE_CLONE_FOR_PUSH2" -c user.email=t@t -c user.name=t commit -q -m "v3"
git -C "$BARE_CLONE_FOR_PUSH2" push -q origin main

bash "$BROKER" run
remote_head=$(git -C "$REPO" rev-parse origin/main)
bare_head=$(git -C "$BARE" rev-parse main)
[ "$remote_head" = "$bare_head" ] || fail "run() на грязном дереве должен всё равно обновить refs/remotes, не обновил"
git -C "$REPO" diff --quiet -- card.md && fail "рабочее дерево не должно было измениться, но diff пуст (потеряна собственная грязь?)"
grep -q "local WIP" "$REPO/card.md" || fail "локальная незакоммиченная правка потерялась после run()"
[ -f "$REPO/scratch.md" ] || fail "untracked-файл потерялся после run()"
pass "run() на грязном/замороженном дереве обновляет только refs/remotes, чужая грязь не трогается"

# 3. status: never_run before first run (fresh sandbox), fresh after.
FRESH_SANDBOX=$(mktemp -d)
{ IWE_ROOT="$FRESH_SANDBOX" bash "$BROKER" status || true; } | grep -q "never_run" \
  || fail "status на чистом sandbox должен вернуть never_run"
rm -rf "$FRESH_SANDBOX"
out=$(bash "$BROKER" status)
echo "$out" | grep -q "state=fresh" || fail "status после недавнего run() должен вернуть state=fresh: $out"
pass "status: never_run на чистом sandbox, fresh сразу после run()"

# 4. status: stale after the heartbeat ages past STALE_AFTER.
REFS_SYNC_STALE_AFTER=0 bash "$BROKER" run
sleep 1
out=$(REFS_SYNC_STALE_AFTER=0 bash "$BROKER" status || true)
echo "$out" | grep -q "state=stale" || fail "status с REFS_SYNC_STALE_AFTER=0 должен вернуть state=stale: $out"
pass "status: stale, когда heartbeat старше порога"

# 4b. flock missing from PATH must fail LOUDLY, not silently look like "lock
#    already held" -- live incident, tsekh-1, 2026-09-26: the systemd unit's
#    PATH lacked util-linux, so every single invocation logged a plausible
#    "SKIP: another broker instance holds the lock" forever, no heartbeat
#    ever written, and systemd still reported exit 0/SUCCESS -- silence
#    that looked exactly like a healthy, contended broker.
rm -f "$IWE_RUNTIME/refs-sync-broker/heartbeat.json" "$IWE_RUNTIME/refs-sync-broker/broker.log"
BASH_ABS=$(command -v bash)
NO_FLOCK_BIN=$(mktemp -d)
for tool in git python3 mkdir mv date cat timeout mktemp rm printf grep; do
  real=$(command -v "$tool") || continue
  ln -s "$real" "$NO_FLOCK_BIN/$tool"
done
set +e
# shellcheck disable=SC2016 # Expand positional parameters in the child shell.
out=$("$BASH_ABS" -c 'export PATH="$1"; exec "$2" "$3" "$4"' _ "$NO_FLOCK_BIN" "$BASH_ABS" "$BROKER" run 2>&1)
rc=$?
set -e
rm -rf "$NO_FLOCK_BIN"
[ "$rc" -ne 0 ] || fail "run() без flock в PATH должен провалиться (exit != 0), вернул 0"
# log() now tees to stderr too (cold review's own tsekh-1 incident,
# 2026-09-26: it used to write ONLY to broker.log, invisible to systemd's
# journal -- the file was accurate the whole time, but nothing an operator
# actually looks at first showed it), so this is what the journal would see.
echo "$out" | grep -q "flock binary not found" || fail "вывод не называет отсутствие flock как причину: $out"
grep -q "flock binary not found" "$IWE_RUNTIME/refs-sync-broker/broker.log" \
  || fail "лог-файл тоже должен содержать эту причину, не только stderr"
[ ! -f "$IWE_RUNTIME/refs-sync-broker/heartbeat.json" ] || fail "heartbeat не должен быть записан при отсутствии flock"
pass "отсутствие flock в PATH -> явный отказ (FATAL), не молчаливое 'lock уже занят'"

# 5. concurrent run(): the second invocation must not block or error --
#    it observes the lock held and exits 0 quietly (own state space, non-
#    blocking flock, not a session-guard semaphore -- Codex, round 3).
(
  exec 9>"$IWE_RUNTIME/refs-sync-broker/broker.lock"
  flock 9
  sleep 2
) &
HOLDER_PID=$!
sleep 0.3
start=$(date +%s)
bash "$BROKER" run
elapsed=$(( $(date +%s) - start ))
wait "$HOLDER_PID"
[ "$elapsed" -lt 2 ] || fail "run() должен выйти немедленно при занятом локе (non-blocking flock), занял ${elapsed}с"
pass "run() при занятом локе выходит немедленно, не блокируется и не проваливается с ошибкой"

# 6. an explicitly optional missing repo is skipped, not fatal --
#    the rest of the registry still runs.
cat > "$REGISTRY" <<EOF
repos:
  - path: does-not-exist
    optional: true
    remote: origin
    refspec: "+refs/heads/main:refs/remotes/origin/main"
  - path: gov-repo
    remote: origin
    refspec: "+refs/heads/main:refs/remotes/origin/main"
EOF
bash "$BROKER" run
LOG="$IWE_RUNTIME/refs-sync-broker/broker.log"
grep -q "SKIP does-not-exist" "$LOG" || fail "отсутствующий репозиторий должен быть пропущен с записью в лог"
grep -q "OK gov-repo" "$LOG" || fail "существующий репозиторий в том же прогоне не должен страдать от отсутствующего"
pass "отсутствующий репозиторий в реестре пропускается, остальные всё равно обрабатываются"

# --- registry validation, added after cold review (2026-09-26, Critical +
# Medium findings): a bad entry must abort the WHOLE run loudly, never
# silently sync a narrower subset while looking healthy.

# 7. refspec destination not targeting refs/remotes/* -- would move a LOCAL
#    branch under a live/frozen working tree if it were ever allowed through.
cat > "$REGISTRY" <<EOF
repos:
  - path: gov-repo
    remote: origin
    refspec: "+refs/heads/main:refs/heads/main"
EOF
set +e
bash "$BROKER" run >/dev/null 2>&1
rc=$?
set -e
[ "$rc" -ne 0 ] || fail "refspec не на refs/remotes/* должен провалить run() целиком"
grep -q "registry_invalid" "$IWE_RUNTIME/refs-sync-broker/heartbeat.json" \
  || fail "heartbeat должен зафиксировать registry_invalid, не тихий успех"
pass "refspec не на refs/remotes/* -> run() проваливается целиком, не тихо принимается"

# 8. path containing ".." -- registry-level traversal guard.
cat > "$REGISTRY" <<EOF
repos:
  - path: "../escape"
    remote: origin
    refspec: "+refs/heads/main:refs/remotes/origin/main"
EOF
set +e
bash "$BROKER" run >/dev/null 2>&1
rc=$?
set -e
[ "$rc" -ne 0 ] || fail "path с .. должен провалить run() на этапе валидации реестра"
pass "path с .. в реестре -> run() проваливается на валидации"

# 9. one bad entry must not let a GOOD entry in the same file get fetched
#    partially -- the whole registry is rejected together (High finding:
#    "silently syncing a subset forever" must not be possible).
cat > "$REGISTRY" <<EOF
repos:
  - path: gov-repo
    remote: origin
    refspec: "+refs/heads/main:refs/remotes/origin/main"
  - path: also-broken
    remote: origin
    refspec: "bad-refspec-no-colon"
EOF
BEFORE_HEAD=$(git -C "$REPO" rev-parse origin/main)
BARE_CLONE_FOR_PUSH3="$SANDBOX/push-clone3"
git clone -q "$BARE" "$BARE_CLONE_FOR_PUSH3"
echo "content v4, should NOT be fetched" > "$BARE_CLONE_FOR_PUSH3/card.md"
git -C "$BARE_CLONE_FOR_PUSH3" add card.md
git -C "$BARE_CLONE_FOR_PUSH3" -c user.email=t@t -c user.name=t commit -q -m "v4"
git -C "$BARE_CLONE_FOR_PUSH3" push -q origin main
set +e
bash "$BROKER" run >/dev/null 2>&1
rc=$?
set -e
[ "$rc" -ne 0 ] || fail "смешанный реестр (валидная + сломанная запись) должен провалить весь run()"
AFTER_HEAD=$(git -C "$REPO" rev-parse origin/main)
[ "$BEFORE_HEAD" = "$AFTER_HEAD" ] || fail "валидная запись в том же реестре, что и сломанная, всё равно была fetch'нута -- частичная синхронизация недопустима"
pass "одна сломанная запись в реестре блокирует ВЕСЬ прогон, даже валидные записи не выполняются частично"

# reset registry to the known-good single entry for any future tests below.
cat > "$REGISTRY" <<EOF
repos:
  - path: gov-repo
    remote: origin
    refspec: "+refs/heads/main:refs/remotes/origin/main"
EOF

# A failed fetch must reach the scheduler and health reader as a failure.
git -C "$REPO" remote set-url origin "$SANDBOX/absent-origin.git"
if bash "$BROKER" run >"$SANDBOX/failed-run.log" 2>&1; then
  fail "fetch failure must return nonzero to the scheduler"
fi
if bash "$BROKER" status >"$SANDBOX/failed-status.log"; then
  fail "a recent failed fetch must not be reported as healthy"
fi
grep -q 'state=failed' "$SANDBOX/failed-status.log" || fail "status must name failed synchronization"
grep -q '"failed": 1' "$IWE_RUNTIME/refs-sync-broker/heartbeat.json" || fail "heartbeat must count the failed repository"
git -C "$REPO" remote set-url origin "$BARE"
bash "$BROKER" run
# Redirect to a file, not a direct pipe into grep -q (SIGPIPE race, found
# running this suite for real, 2026-09-26): grep -q exits the instant it
# matches the FIRST line ("state=fresh"), which can signal the still-writing
# producer before it emits its second line (the JSON snapshot) -- under
# `set -o pipefail` bash then reports the pipeline as failed even though
# grep matched, because it scans right-to-left for the last non-zero exit
# and finds the SIGPIPE'd producer, not grep's own success. The two direct
# `>file` redirects a few lines above this one don't have this race.
bash "$BROKER" status > "$SANDBOX/retry-status.log"
grep -q 'state=fresh' "$SANDBOX/retry-status.log" || fail "successful retry must restore healthy status"
pass "fetch failure is visible to scheduler/status; successful retry restores health"

# Explicit refspecs must not also honor a configured local-branch mapping or tags.
git -C "$REPO" config --add remote.origin.fetch '+refs/heads/main:refs/heads/unwanted'
git -C "$BARE_CLONE_FOR_PUSH" tag broker-test-tag
git -C "$BARE_CLONE_FOR_PUSH" push -q origin refs/tags/broker-test-tag
printf 'unchanged fetch-head sentinel\n' > "$REPO/.git/FETCH_HEAD"
cp "$REPO/.git/FETCH_HEAD" "$SANDBOX/fetch-head-before"
bash "$BROKER" run >/dev/null
if git -C "$REPO" show-ref --verify --quiet refs/heads/unwanted; then fail "fetch changed a local branch through configured refmap"; fi
if git -C "$REPO" show-ref --verify --quiet refs/tags/broker-test-tag; then fail "fetch imported a tag"; fi
cmp "$REPO/.git/FETCH_HEAD" "$SANDBOX/fetch-head-before" || fail "fetch rewrote FETCH_HEAD"
git -C "$REPO" config --unset-all remote.origin.fetch 'refs/heads/unwanted'
pass "fetch ignores extra refmaps, tags and preserves FETCH_HEAD"

# Missing required repositories and an empty registry are not successful syncs.
cat > "$REGISTRY" <<EOF
repos:
  - path: missing-required
    remote: origin
    refspec: "+refs/heads/main:refs/remotes/origin/main"
EOF
if bash "$BROKER" run >"$SANDBOX/missing.log" 2>&1; then
  fail "missing required repository must fail"
fi
printf 'repos: []\n' > "$REGISTRY"
if bash "$BROKER" run >"$SANDBOX/empty.log" 2>&1; then
  fail "empty registry must not report successful synchronization"
fi
pass "missing required repositories and empty registry fail visibly"

# --- notify-peer (WP-530, peer-session 2026-09-26-05-wp530-instant-sync-cleanup) ---

# No configured peer -> silent no-op, never an error the caller has to handle.
unset REFS_SYNC_PEER_HOST
if ! bash "$BROKER" notify-peer >"$SANDBOX/notify-noop.log" 2>&1; then
  fail "notify-peer without REFS_SYNC_PEER_HOST must succeed as a no-op"
fi
grep -q 'notify-peer: SKIP' "$SANDBOX/notify-noop.log" || fail "notify-peer no-op must log why it skipped"
pass "notify-peer without a configured peer is a silent no-op, not an error"

# Unreachable peer -> fails visibly, bounded by its own timeout (never hangs
# the caller). 192.0.2.1 is TEST-NET-1 (RFC 5737): guaranteed non-routable,
# so this fails on ConnectTimeout, not on a slow/flaky real DNS lookup.
export REFS_SYNC_PEER_HOST="192.0.2.1"
export REFS_SYNC_NOTIFY_TIMEOUT_SECONDS=8
if timeout 15 bash "$BROKER" notify-peer >"$SANDBOX/notify-unreachable.log" 2>&1; then
  fail "notify-peer against an unreachable peer must fail, not report success"
fi
grep -q 'notify-peer: FAIL' "$SANDBOX/notify-unreachable.log" || fail "notify-peer failure must be logged with a reason"
unset REFS_SYNC_PEER_HOST REFS_SYNC_NOTIFY_TIMEOUT_SECONDS
pass "notify-peer against an unreachable peer fails visibly within its own timeout, never hangs the caller"

# Divergence alert (WP-568 Ф12, 05.11): names the machine, not a bare "хост"
# (the NixOS service PATH has no `hostname`), and names a work branch.
TG_LOG="$SANDBOX/tg.log"
mkdir -p "$IWE_ROOT/DS-my-strategy/scripts/lib"
cat > "$IWE_ROOT/DS-my-strategy/scripts/lib/telegram.sh" <<STUB
telegram_send() { printf '%s\n' "\$1" >> "$TG_LOG"; }
STUB
git -C "$REPO" checkout -q -b wp-test-branch
echo "local only" > "$REPO/local.md"
git -C "$REPO" add local.md
git -C "$REPO" -c user.email=t@t -c user.name=t commit -q -m "local work"
OTHER="$SANDBOX/other-clone"
git clone -q "$BARE" "$OTHER"
echo "server side" > "$OTHER/server.md"
git -C "$OTHER" add server.md
git -C "$OTHER" -c user.email=t@t -c user.name=t commit -q -m "server work"
git -C "$OTHER" push -q origin main
cat > "$REGISTRY" <<EOF
repos:
  - path: gov-repo
    remote: origin
    refspec: "+refs/heads/main:refs/remotes/origin/main"
EOF
rm -f "$IWE_RUNTIME"/refs-sync-broker/divergence-*
export REFS_SYNC_DIVERGENCE_ALERT_AFTER_SECONDS=0
bash "$BROKER" run >/dev/null 2>&1 || true   # first tick only records first-seen
bash "$BROKER" run >/dev/null 2>&1 || true
unset REFS_SYNC_DIVERGENCE_ALERT_AFTER_SECONDS
[ -s "$TG_LOG" ] || fail "divergence: no alert was sent"
grep -q '⚠️ хост:' "$TG_LOG" && fail "divergence: nameless 'хост' label: $(cat "$TG_LOG")"
case "$(uname -s)" in Darwin) EXPECT_LABEL="Мак" ;; *) EXPECT_LABEL="${HOSTNAME%%.*}" ;; esac
grep -qF "⚠️ ${EXPECT_LABEL}: репозиторий gov-repo (стоит на рабочей ветке wp-test-branch) разошёлся" "$TG_LOG" \
  || fail "divergence: machine name and work branch expected: $(cat "$TG_LOG")"
grep -qF "Не сводить: это незаконченная работа на ветке" "$TG_LOG" \
  || fail "divergence on a work branch must not advise a merge: $(cat "$TG_LOG")"
grep -qF "Что делать: ничего сейчас" "$TG_LOG" \
  || fail "divergence on a work branch must start its advice with 'Что делать:': $(cat "$TG_LOG")"
# The pattern notify-digest-render.py uses to recognise long-lived work branches.
grep -qE "репозиторий gov-repo \(стоит на рабочей ветке wp-test-branch\).*не слиты уже [0-9]+ мин" "$TG_LOG" \
  || fail "the digest renderer can no longer recognise this message: $(cat "$TG_LOG")"
pass "divergence alert names the machine and the work branch, without merge advice"

# WP-538 Ф10: a diverged main must tell the reader what to do in plain words,
# with no script name or "merge" jargon.
git -C "$REPO" checkout -q main
git -C "$REPO" -c user.email=t@t -c user.name=t cherry-pick wp-test-branch >/dev/null
: > "$TG_LOG"
rm -f "$IWE_RUNTIME"/refs-sync-broker/divergence-*
export REFS_SYNC_DIVERGENCE_ALERT_AFTER_SECONDS=0
bash "$BROKER" run >/dev/null 2>&1 || true
bash "$BROKER" run >/dev/null 2>&1 || true
unset REFS_SYNC_DIVERGENCE_ALERT_AFTER_SECONDS
grep -qF "Что делать: попросите любого агента в чате: «Сведи репозиторий gov-repo с общей версией»" "$TG_LOG" \
  || fail "divergence on main must carry a plain 'Что делать:' line: $(cat "$TG_LOG")"
grep -qE "canon-reconcile|merge" "$TG_LOG" \
  && fail "divergence advice must not use script names or merge jargon: $(cat "$TG_LOG")"
pass "divergence alert on main says what to do in plain words"

# WP-530 F167: own commits are counted by content. The only own commit gets
# delivered by cherry-pick (new SHA on the server) -> no "unpublished" alert, only
# a calm late one on main that the copy is stuck; one more
# undelivered commit -> "1 of 2"; a merge commit is never counted as published.
diverged_ticks() {
  : > "$TG_LOG"
  rm -f "$IWE_RUNTIME"/refs-sync-broker/{divergence,stuck}-*
  REFS_SYNC_DIVERGENCE_ALERT_AFTER_SECONDS=0 bash "$BROKER" run >/dev/null 2>&1 || fail "broker run failed"
  REFS_SYNC_DIVERGENCE_ALERT_AFTER_SECONDS=0 bash "$BROKER" run >/dev/null 2>&1 || fail "broker run failed"
}
commit_in() { git -C "$1" -c user.email=t@t -c user.name=t "${@:2}" >/dev/null; }
BROKER_LOG="$IWE_RUNTIME/refs-sync-broker/broker.log"

git -C "$OTHER" pull -q origin main
git -C "$OTHER" fetch -q "$REPO" main
commit_in "$OTHER" cherry-pick FETCH_HEAD
git -C "$OTHER" push -q origin main
[ "$(git -C "$REPO" rev-parse HEAD)" != "$(git -C "$BARE" rev-parse main)" ] || fail "fixture: delivery must change the SHA"
: > "$BROKER_LOG"
diverged_ticks
[ ! -s "$TG_LOG" ] || fail "all own commits are on the server by content, no alert expected yet: $(cat "$TG_LOG")"
[ "$(grep -c "EPISODE gov-repo: stuck" "$BROKER_LOG")" -eq 1 ] \
  || fail "the stuck state must be logged once per episode"
[ ! -e "$IWE_RUNTIME/refs-sync-broker/divergence-first-seen.gov-repo" ] || fail "published-by-content must not age as a divergence"
REFS_SYNC_STUCK_ALERT_AFTER_SECONDS=0 diverged_ticks
grep -qF "для всех 1 своих коммитов на сервере есть такая же правка" "$TG_LOG" \
  || fail "a stuck main must be reported after its own threshold: $(cat "$TG_LOG")"
grep -qF "не найдено такой же правки" "$TG_LOG" && fail "published commits reported as unpublished: $(cat "$TG_LOG")"
git -C "$REPO" checkout -q -b wp-published-branch
REFS_SYNC_STUCK_ALERT_AFTER_SECONDS=0 diverged_ticks
[ ! -s "$TG_LOG" ] || fail "a fully published work branch needs no alert: $(cat "$TG_LOG")"
[ ! -e "$IWE_RUNTIME/refs-sync-broker/stuck-first-seen.gov-repo" ] || fail "a work branch must not age as a stuck main"
git -C "$REPO" checkout -q main
pass "own commits delivered by cherry-pick are never reported as unpublished"

echo "undelivered" > "$REPO/undelivered.md"
git -C "$REPO" add undelivered.md
commit_in "$REPO" commit -m "undelivered"
diverged_ticks
grep -qF "для 1 из 2 своих коммитов на сервере не найдено такой же правки;" "$TG_LOG" \
  || fail "expected '1 of 2 unpublished': $(cat "$TG_LOG")"
pass "alert counts only undelivered commits"

git -C "$REPO" checkout -q -b side HEAD~1
echo "side" > "$REPO/side.md"
git -C "$REPO" add side.md
commit_in "$REPO" commit -m "side"
git -C "$REPO" checkout -q main
commit_in "$REPO" merge --no-ff -m "merge side" side
diverged_ticks
grep -qF "для 3 из 4 своих коммитов на сервере не найдено такой же правки (в том числе слияний: 1)" "$TG_LOG" \
  || fail "a merge commit must count as unpublished: $(cat "$TG_LOG")"
pass "merge commit is counted as unpublished"

# A failing `git cherry` must keep the alert and say the count is unverified.
FAKE_BIN="$SANDBOX/fake-bin"
mkdir -p "$FAKE_BIN"
cat > "$FAKE_BIN/git" <<STUB
#!/usr/bin/env bash
case " \$* " in *" cherry "*) echo "forced cherry failure" >&2; exit 128 ;; esac
exec "$(command -v git)" "\$@"
STUB
chmod +x "$FAKE_BIN/git"
PATH="$FAKE_BIN:$PATH" diverged_ticks
grep -qF "своих коммитов 4, сколько из них уже на сервере, проверить не удалось" "$TG_LOG" \
  || fail "a failed content check must still alert: $(cat "$TG_LOG")"
STATE="$IWE_RUNTIME/refs-sync-broker"

# A branch switched between the check and the alert postpones the alert.
SWITCH_BIN="$SANDBOX/switch-bin"
mkdir -p "$SWITCH_BIN"
cat > "$SWITCH_BIN/git" <<STUB
#!/usr/bin/env bash
case " \$* " in *" cherry "*) "$(command -v git)" -C "$REPO" symbolic-ref HEAD refs/heads/side ;; esac
exec "$(command -v git)" "\$@"
STUB
chmod +x "$SWITCH_BIN/git"
diverged_ticks   # starts the clock on main
: > "$TG_LOG"
rm -f "$STATE/divergence-alerted.gov-repo"
PATH="$SWITCH_BIN:$PATH" REFS_SYNC_DIVERGENCE_ALERT_AFTER_SECONDS=0 bash "$BROKER" run >/dev/null 2>&1 || fail "broker run failed"
git -C "$REPO" symbolic-ref HEAD refs/heads/main
[ ! -s "$TG_LOG" ] || fail "alert sent about a branch that was switched meanwhile: $(cat "$TG_LOG")"
[ ! -e "$STATE/divergence-alerted.gov-repo" ] || fail "a postponed alert must not be marked as sent"
grep -q "WARN gov-repo: branch, HEAD or remote ref changed" "$BROKER_LOG" || fail "a postponed alert must be logged"
# So does a delivery that moves only the remote ref.
cat > "$SWITCH_BIN/git" <<STUB
#!/usr/bin/env bash
case " \$* " in *" cherry "*)
  "$(command -v git)" "\$@"
  exec "$(command -v git)" -C "$REPO" update-ref refs/remotes/origin/main HEAD ;;
esac
exec "$(command -v git)" "\$@"
STUB
PATH="$SWITCH_BIN:$PATH" REFS_SYNC_DIVERGENCE_ALERT_AFTER_SECONDS=0 bash "$BROKER" run >/dev/null 2>&1 || fail "broker run failed"
[ ! -s "$TG_LOG" ] || fail "alert sent from an outdated remote ref: $(cat "$TG_LOG")"
[ ! -e "$STATE/divergence-alerted.gov-repo" ] || fail "an outdated remote ref must not mark the alert as sent"
pass "a branch or a remote ref moved during the check postpones the alert"

echo 1000 > "$STATE/stuck-first-seen.gov-repo"
echo 2000 > "$STATE/divergence-first-seen.gov-repo"
PATH="$FAKE_BIN:$PATH" bash "$BROKER" run >/dev/null 2>&1 || fail "broker run failed"
[ "$(cat "$STATE/stuck-first-seen.gov-repo") $(cat "$STATE/divergence-first-seen.gov-repo")" = "1000 2000" ] \
  || fail "a failed content check must not reset any clock"
pass "failed content check still alerts and keeps both clocks"

# A busy main (new own commits come and get delivered all day) stays stuck: its
# clock runs through all of them, while the divergence clock ends on delivery.
bash "$BROKER" run >/dev/null 2>&1 || fail "broker run failed"
[ "$(cat "$STATE/stuck-first-seen.gov-repo")" = 1000 ] || fail "an undelivered commit must not restart the stuck clock"
git -C "$REPO" reset -q --hard HEAD~2   # leaves only the delivered commit
: > "$TG_LOG"
rm -f "$STATE"/*-alerted.gov-repo
bash "$BROKER" run >/dev/null 2>&1 || fail "broker run failed"
[ "$(cat "$STATE/stuck-first-seen.gov-repo")" = 1000 ] || fail "delivery must not restart the stuck clock"
[ ! -e "$STATE/divergence-first-seen.gov-repo" ] || fail "delivery must end the divergence clock"
grep -qF "копия сама не обновляется" "$TG_LOG" || fail "a long stuck main must be reported with default thresholds: $(cat "$TG_LOG")"
pass "a stuck main is reported however often its own commits come and go"

# Trouble with one repo must not stop the others.
git clone -q "$BARE" "$IWE_ROOT/second-repo"
cp "$REGISTRY" "$SANDBOX/registry.one"
cat >> "$REGISTRY" <<EOF
  - path: second-repo
    remote: origin
    refspec: "+refs/heads/main:refs/remotes/origin/main"
EOF
: > "$BROKER_LOG"
PATH="$FAKE_BIN:$PATH" bash "$BROKER" run >/dev/null 2>&1 || fail "broker run failed"
grep -q "WARN gov-repo: git cherry failed" "$BROKER_LOG" || fail "fixture: the first repo must hit the failure"
grep -q " OK second-repo " "$BROKER_LOG" || fail "a failure in one repo stopped the rest"
cp "$SANDBOX/registry.one" "$REGISTRY"
pass "a failed content check does not stop the other repos"

# WP-530 F167: log rotation keeps the newest lines and the last OK of a repo
# whose fetch has been failing for longer than the kept tail.
{
  echo "2026-01-01T00:00:00Z OK long-broken <- origin +refs/heads/main:refs/remotes/origin/main"
  for i in $(seq 1 200); do echo "2026-01-02T00:00:00Z FAIL long-broken filler $i"; done
} > "$BROKER_LOG"
REFS_SYNC_LOG_MAX_BYTES=1000000 bash "$BROKER" run >/dev/null 2>&1 || fail "broker run failed"
[ ! -e "$BROKER_LOG.1" ] || fail "a log under the limit must not be rotated"
# A rotation failing at its last step leaves the log as it was.
cat > "$FAKE_BIN/mv" <<STUB
#!/usr/bin/env bash
case " \$* " in *broker.log*) exit 1 ;; esac
exec "$(command -v mv)" "\$@"
STUB
chmod +x "$FAKE_BIN/mv"
PATH="$FAKE_BIN:$PATH" REFS_SYNC_LOG_MAX_BYTES=5000 bash "$BROKER" run >/dev/null 2>&1 || fail "a failed rotation must not fail the run"
grep -q "filler 1$" "$BROKER_LOG" || fail "a failed rotation must keep the log"
grep -q "WARN.*rotat" "$BROKER_LOG" || fail "a failed rotation must be logged"
[ -z "$(find "$(dirname "$BROKER_LOG")" -name 'broker.log.tmp.*')" ] || fail "a failed rotation left a temporary file"
rm -f "$BROKER_LOG.1"
OLD_SUM=$(cksum < "$BROKER_LOG")
REFS_SYNC_LOG_MAX_BYTES=5000 REFS_SYNC_LOG_KEEP_BYTES=1000 bash "$BROKER" run >/dev/null 2>&1 || fail "broker run failed"
[ "$(cksum < "$BROKER_LOG.1")" = "$OLD_SUM" ] || fail "the previous log must be kept unchanged as broker.log.1"
[ -n "$(find "$BROKER_LOG" -perm 644)" ] || fail "rotation must keep the log readable by others"
[ "$(wc -c < "$BROKER_LOG")" -lt 5000 ] || fail "rotated log is still over the limit"
grep -q "^2026-01-01T00:00:00Z OK long-broken" "$BROKER_LOG" || fail "rotation lost the last OK of a failing repo"
REFS_SYNC_LOG_MAX_BYTES=1200 REFS_SYNC_LOG_KEEP_BYTES=100 bash "$BROKER" run >/dev/null 2>&1 || fail "broker run failed"
grep -q "^2026-01-01T00:00:00Z OK long-broken" "$BROKER_LOG" || fail "a second rotation lost the last OK of a failing repo"
grep -q "filler 200$" "$BROKER_LOG.1" || fail "rotation lost the recent tail"
grep -q "filler 1$" "$BROKER_LOG" && fail "rotation kept old filler lines"
grep -vqE "^[0-9]{4}-[0-9]{2}-[0-9]{2}T[^ ]+ (OK|FAIL|ROTATED|EPISODE|DIVERGED|RETRY|SKIP|WARN)" <(grep -v "^From \|^ " "$BROKER_LOG") \
  && fail "rotation left a torn line"
pass "log rotation keeps the tail and the last OK of every repo"

echo "ALL PASS"
