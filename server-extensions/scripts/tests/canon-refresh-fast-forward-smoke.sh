#!/usr/bin/env bash
# Regression for WP-484 AF: canon-refresh.sh fast-forwards a clean, purely-behind
# checkout and, symmetrically, must never touch a repo in any other state.
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
SCRIPT="$ROOT_DIR/scripts/canon-refresh.sh"
REAL_GIT=$(command -v git)
TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/canon-refresh-smoke.XXXXXX")
trap 'rm -rf "$TEST_ROOT"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

assert_eq() {
  local label="$1" expected="$2" actual="$3"
  [ "$expected" = "$actual" ] || fail "$label — expected '$expected', got '$actual'"
}

assert_contains() {
  local label="$1" text="$2" needle="$3"
  case "$text" in
    *"$needle"*) ;;
    *) fail "$label — missing '$needle' in: $text" ;;
  esac
}

new_origin_and_clone() {
  local name="$1" origin seed clone
  origin="$TEST_ROOT/$name-origin.git"
  seed="$TEST_ROOT/$name-seed"
  clone="$TEST_ROOT/$name-clone"
  "$REAL_GIT" init --bare -q "$origin"
  "$REAL_GIT" init -q "$seed"
  "$REAL_GIT" -C "$seed" config user.name fixture
  "$REAL_GIT" -C "$seed" config user.email fixture@example.invalid
  printf 'initial\n' > "$seed/tracked.txt"
  "$REAL_GIT" -C "$seed" add tracked.txt
  "$REAL_GIT" -C "$seed" commit -qm initial
  "$REAL_GIT" -C "$seed" branch -M main
  "$REAL_GIT" -C "$seed" remote add origin "$origin"
  "$REAL_GIT" -C "$seed" push -q -u origin main
  "$REAL_GIT" -C "$origin" symbolic-ref HEAD refs/heads/main
  "$REAL_GIT" clone -q "$origin" "$clone"
  "$REAL_GIT" -C "$clone" config user.name fixture
  "$REAL_GIT" -C "$clone" config user.email fixture@example.invalid
  printf '%s\n' "$origin"
}

advance_origin() {
  local seed="$1" msg="$2"
  printf '%s\n' "$msg" >> "$seed/tracked.txt"
  "$REAL_GIT" -C "$seed" add tracked.txt
  "$REAL_GIT" -C "$seed" commit -qm "$msg"
  "$REAL_GIT" -C "$seed" push -q
}

# --- Scenario 1: clean and purely behind -> fast-forwards ---------------
new_origin_and_clone case1 >/dev/null
CLONE1="$TEST_ROOT/case1-clone"
SEED1="$TEST_ROOT/case1-seed"
advance_origin "$SEED1" "second"
REMOTE_HEAD1=$("$REAL_GIT" -C "$SEED1" rev-parse HEAD)
out1=$(bash "$SCRIPT" "$CLONE1" main 2>&1)
rc1=$?
assert_eq "case1 exit code" "0" "$rc1"
assert_contains "case1 diagnostic" "$out1" "fast-forwarded"
assert_eq "case1 HEAD advanced" "$REMOTE_HEAD1" "$("$REAL_GIT" -C "$CLONE1" rev-parse HEAD)"
assert_eq "case1 tree stays clean" "" "$("$REAL_GIT" -C "$CLONE1" status --porcelain)"

# --- Scenario 2: already at origin -> no-op, quiet ------------------------
out2=$(bash "$SCRIPT" "$CLONE1" main 2>&1)
rc2=$?
assert_eq "case2 exit code" "0" "$rc2"
assert_contains "case2 diagnostic" "$out2" "already at origin"
assert_eq "case2 HEAD unchanged" "$REMOTE_HEAD1" "$("$REAL_GIT" -C "$CLONE1" rev-parse HEAD)"

# --- Scenario 3: dirty tree -> left untouched -----------------------------
new_origin_and_clone case3 >/dev/null
CLONE3="$TEST_ROOT/case3-clone"
SEED3="$TEST_ROOT/case3-seed"
advance_origin "$SEED3" "second"
DIRTY_HEAD_BEFORE=$("$REAL_GIT" -C "$CLONE3" rev-parse HEAD)
printf 'local edit\n' >> "$CLONE3/tracked.txt"
DIRTY_DIFF=$("$REAL_GIT" -C "$CLONE3" diff -- tracked.txt)
out3=$(bash "$SCRIPT" "$CLONE3" main 2>&1)
rc3=$?
assert_eq "case3 exit code" "0" "$rc3"
assert_contains "case3 diagnostic" "$out3" "tree not clean"
assert_eq "case3 HEAD unchanged" "$DIRTY_HEAD_BEFORE" "$("$REAL_GIT" -C "$CLONE3" rev-parse HEAD)"
assert_eq "case3 dirty diff preserved" "$DIRTY_DIFF" "$("$REAL_GIT" -C "$CLONE3" diff -- tracked.txt)"

# --- Scenario 4: clean but has local unpushed commit -> left untouched ---
new_origin_and_clone case4 >/dev/null
CLONE4="$TEST_ROOT/case4-clone"
printf 'local only\n' > "$CLONE4/local.txt"
"$REAL_GIT" -C "$CLONE4" add local.txt
"$REAL_GIT" -C "$CLONE4" commit -qm local-only
LOCAL_HEAD=$("$REAL_GIT" -C "$CLONE4" rev-parse HEAD)
out4=$(bash "$SCRIPT" "$CLONE4" main 2>&1)
rc4=$?
assert_eq "case4 exit code" "0" "$rc4"
assert_contains "case4 diagnostic" "$out4" "not a pure staleness case"
assert_eq "case4 HEAD unchanged" "$LOCAL_HEAD" "$("$REAL_GIT" -C "$CLONE4" rev-parse HEAD)"

# --- Scenario 5: mid-rebase -> refuses loudly -----------------------------
new_origin_and_clone case5 >/dev/null
CLONE5="$TEST_ROOT/case5-clone"
SEED5="$TEST_ROOT/case5-seed"
advance_origin "$SEED5" "second"
CLONE5_GIT_DIR=$("$REAL_GIT" -C "$CLONE5" rev-parse --absolute-git-dir)
mkdir -p "$CLONE5_GIT_DIR/rebase-merge"
REBASE_HEAD=$("$REAL_GIT" -C "$CLONE5" rev-parse HEAD)
set +e
out5=$(bash "$SCRIPT" "$CLONE5" main 2>&1)
rc5=$?
set -e
rmdir "$CLONE5_GIT_DIR/rebase-merge"
assert_eq "case5 exit code" "1" "$rc5"
assert_contains "case5 diagnostic" "$out5" "mid-rebase/merge"
assert_eq "case5 HEAD unchanged" "$REBASE_HEAD" "$("$REAL_GIT" -C "$CLONE5" rev-parse HEAD)"

# --- Scenario 6: stale lock (dead pid) is reclaimed and the fast-forward proceeds
new_origin_and_clone case6 >/dev/null
CLONE6="$TEST_ROOT/case6-clone"
SEED6="$TEST_ROOT/case6-seed"
advance_origin "$SEED6" "second"
REMOTE_HEAD6=$("$REAL_GIT" -C "$SEED6" rev-parse HEAD)
CLONE6_GIT_DIR=$("$REAL_GIT" -C "$CLONE6" rev-parse --absolute-git-dir)
mkdir -p "$CLONE6_GIT_DIR/dirty-guard.lock"
DEAD_PID6=$(( $(cat /proc/sys/kernel/pid_max 2>/dev/null || echo 999998) + 1 ))   # a pid that cannot exist: above pid_max (4194304 on Tsekh) and above every pid of macOS
printf 'node=%s\npid=%s\n' "${HOSTNAME:-$(hostname)}" "$DEAD_PID6" > "$CLONE6_GIT_DIR/dirty-guard.lock/owner"
out6=$(bash "$SCRIPT" "$CLONE6" main 2>&1)
rc6=$?
assert_eq "case6 stale-lock reclaim exit code" "0" "$rc6"
assert_contains "case6 stale-lock reclaim diagnostic" "$out6" "reclaiming the lock: owner pid $DEAD_PID6 is gone"
assert_eq "case6 fast-forwarded after reclaim" "$REMOTE_HEAD6" "$("$REAL_GIT" -C "$CLONE6" rev-parse HEAD)"
[ ! -d "$CLONE6_GIT_DIR/dirty-guard.lock" ] || fail "case6 lock directory left behind after success"

# --- Scenario 7: a live lock (own pid, alive) is respected, nothing touched --
new_origin_and_clone case7 >/dev/null
CLONE7="$TEST_ROOT/case7-clone"
SEED7="$TEST_ROOT/case7-seed"
advance_origin "$SEED7" "second"
LIVE_LOCK_HEAD=$("$REAL_GIT" -C "$CLONE7" rev-parse HEAD)
CLONE7_GIT_DIR=$("$REAL_GIT" -C "$CLONE7" rev-parse --absolute-git-dir)
mkdir -p "$CLONE7_GIT_DIR/dirty-guard.lock"
# $$ (this test's own shell pid) is guaranteed alive for the duration of the run.
printf 'node=%s\npid=%s\n' "${HOSTNAME:-$(hostname)}" "$$" > "$CLONE7_GIT_DIR/dirty-guard.lock/owner"
out7=$(bash "$SCRIPT" "$CLONE7" main 2>&1)
rc7=$?
assert_eq "case7 live-lock exit code" "0" "$rc7"
assert_contains "case7 live-lock diagnostic" "$out7" "lock busy"
assert_eq "case7 HEAD untouched under live lock" "$LIVE_LOCK_HEAD" "$("$REAL_GIT" -C "$CLONE7" rev-parse HEAD)"
[ -d "$CLONE7_GIT_DIR/dirty-guard.lock" ] || fail "case7 live lock directory must survive a losing contender"
rm -rf "$CLONE7_GIT_DIR/dirty-guard.lock"

# --- Scenario 8: untracked-only tree is left untouched (not just tracked dirt)
new_origin_and_clone case8 >/dev/null
CLONE8="$TEST_ROOT/case8-clone"
SEED8="$TEST_ROOT/case8-seed"
advance_origin "$SEED8" "second"
UNTRACKED_HEAD=$("$REAL_GIT" -C "$CLONE8" rev-parse HEAD)
printf 'new untracked file\n' > "$CLONE8/untracked.txt"
out8=$(bash "$SCRIPT" "$CLONE8" main 2>&1)
rc8=$?
assert_eq "case8 exit code" "0" "$rc8"
assert_contains "case8 diagnostic" "$out8" "tree not clean"
assert_eq "case8 HEAD unchanged" "$UNTRACKED_HEAD" "$("$REAL_GIT" -C "$CLONE8" rev-parse HEAD)"
[ -f "$CLONE8/untracked.txt" ] || fail "case8 untracked file must survive untouched"

# --- Scenario 9: true divergence (local AND remote each have a unique commit)
new_origin_and_clone case9 >/dev/null
CLONE9="$TEST_ROOT/case9-clone"
SEED9="$TEST_ROOT/case9-seed"
printf 'local divergent commit\n' > "$CLONE9/local-only.txt"
"$REAL_GIT" -C "$CLONE9" add local-only.txt
"$REAL_GIT" -C "$CLONE9" commit -qm local-divergent
DIVERGED_LOCAL_HEAD=$("$REAL_GIT" -C "$CLONE9" rev-parse HEAD)
advance_origin "$SEED9" "remote divergent commit"
out9=$(bash "$SCRIPT" "$CLONE9" main 2>&1)
rc9=$?
assert_eq "case9 exit code" "0" "$rc9"
assert_contains "case9 diagnostic" "$out9" "not a pure staleness case"
assert_eq "case9 HEAD unchanged" "$DIVERGED_LOCAL_HEAD" "$("$REAL_GIT" -C "$CLONE9" rev-parse HEAD)"

# --- Scenario 10: canon-refresh and git-dirty-guard.sh actually see each
# other's lock (the fix for Codex's Critical/High cross-tool race finding —
# both must use the identical $GIT_DIR/dirty-guard.lock directory, not just
# claim to in a comment).
DIRTY_GUARD="$ROOT_DIR/scripts/git-dirty-guard.sh"
new_origin_and_clone case10 >/dev/null
CLONE10="$TEST_ROOT/case10-clone"
CLONE10_GIT_DIR=$("$REAL_GIT" -C "$CLONE10" rev-parse --absolute-git-dir)
mkdir -p "$CLONE10_GIT_DIR/dirty-guard.lock"
printf 'node=%s\npid=%s\n' "${HOSTNAME:-$(hostname)}" "$$" > "$CLONE10_GIT_DIR/dirty-guard.lock/owner"
canon_under_guard_lock=$(bash "$SCRIPT" "$CLONE10" main 2>&1)
assert_contains "canon-refresh sees dirty-guard's live lock" "$canon_under_guard_lock" "lock busy"
rm -rf "$CLONE10_GIT_DIR/dirty-guard.lock"

mkdir -p "$CLONE10_GIT_DIR/dirty-guard.lock"
printf 'node=%s\npid=%s\n' "${HOSTNAME:-$(hostname)}" "$$" > "$CLONE10_GIT_DIR/dirty-guard.lock/owner"
# git-dirty-guard.sh's own contract exits 1 (not 0) for a busy lock — capture
# under set +e like the other refusal scenarios above, or set -e would abort
# this whole test script on that exit code before the assertion ever runs.
set +e
guard_under_canon_lock=$(GIT_DIRTY_GUARD_TG_ALERTS=false bash "$DIRTY_GUARD" "$CLONE10" main 2>&1)
set -e
assert_contains "git-dirty-guard.sh sees canon-refresh's live lock" "$guard_under_canon_lock" "lock busy"
rm -rf "$CLONE10_GIT_DIR/dirty-guard.lock"

# --- Scenario 11: usage error (no repo arg) -> exit 2, documented code -----
set +e
usage_out=$(bash "$SCRIPT" 2>&1)
usage_rc=$?
set -e
assert_eq "case11 usage exit code" "2" "$usage_rc"
assert_contains "case11 usage diagnostic" "$usage_out" "usage:"

# --- Scenario 12: detached HEAD -> refuses with exit 2, nothing touched ----
new_origin_and_clone case12 >/dev/null
CLONE12="$TEST_ROOT/case12-clone"
"$REAL_GIT" -C "$CLONE12" checkout -q --detach HEAD
DETACHED_HEAD=$("$REAL_GIT" -C "$CLONE12" rev-parse HEAD)
set +e
detached_out=$(bash "$SCRIPT" "$CLONE12" main 2>&1)
detached_rc=$?
set -e
assert_eq "case12 detached HEAD exit code" "2" "$detached_rc"
assert_contains "case12 detached HEAD diagnostic" "$detached_out" "detached HEAD"
assert_eq "case12 detached HEAD unchanged" "$DETACHED_HEAD" "$("$REAL_GIT" -C "$CLONE12" rev-parse HEAD)"

# --- Scenario 13: explicit branch mismatch -> refuses with exit 2 ----------
new_origin_and_clone case13 >/dev/null
CLONE13="$TEST_ROOT/case13-clone"
"$REAL_GIT" -C "$CLONE13" checkout -qb feature
MISMATCH_MAIN=$("$REAL_GIT" -C "$CLONE13" rev-parse main)
MISMATCH_FEATURE=$("$REAL_GIT" -C "$CLONE13" rev-parse feature)
set +e
mismatch_out=$(bash "$SCRIPT" "$CLONE13" main 2>&1)
mismatch_rc=$?
set -e
assert_eq "case13 branch mismatch exit code" "2" "$mismatch_rc"
assert_contains "case13 branch mismatch diagnostic" "$mismatch_out" "checked-out branch is feature"
assert_eq "case13 mismatch preserves main" "$MISMATCH_MAIN" "$("$REAL_GIT" -C "$CLONE13" rev-parse main)"
assert_eq "case13 mismatch preserves feature" "$MISMATCH_FEATURE" "$("$REAL_GIT" -C "$CLONE13" rev-parse feature)"
assert_eq "case13 mismatch leaves feature checked out" "feature" "$("$REAL_GIT" -C "$CLONE13" branch --show-current)"

# --- Scenario 14: a broken `git status` fails closed, not clean ------------
new_origin_and_clone case14 >/dev/null
CLONE14="$TEST_ROOT/case14-clone"
SEED14="$TEST_ROOT/case14-seed"
advance_origin "$SEED14" "second"
BROKEN_STATUS_HEAD=$("$REAL_GIT" -C "$CLONE14" rev-parse HEAD)
STATUS_FAIL_BIN="$TEST_ROOT/status-fail-bin"
mkdir -p "$STATUS_FAIL_BIN"
cat > "$STATUS_FAIL_BIN/git" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "status" ]; then
  echo "fatal: injected status failure" >&2
  exit 128
fi
exec "$REAL_GIT" "\$@"
EOF
chmod +x "$STATUS_FAIL_BIN/git"
set +e
broken_status_out=$(PATH="$STATUS_FAIL_BIN:$PATH" bash "$SCRIPT" "$CLONE14" main 2>&1)
broken_status_rc=$?
set -e
assert_eq "case14 broken status exit code" "0" "$broken_status_rc"
assert_contains "case14 broken status diagnostic" "$broken_status_out" "tree not clean"
assert_eq "case14 broken status HEAD unchanged" "$BROKEN_STATUS_HEAD" "$("$REAL_GIT" -C "$CLONE14" rev-parse HEAD)"

# --- WP-538 Ф5а: automation-mirror recovery scenarios (15-19) ---------------
# Each scenario gets its own isolated contract file (AUTOMATION_CONTRACT_FILE)
# rather than depending on the real scripts/automation-contract.conf, so a
# future edit to production contract data can't silently change what these
# scenarios exercise.
CONTRACT15="$TEST_ROOT/contract-sync-strategy-files.conf"
printf 'sync-strategy-files\tsync-strategy-files.sh\tinbox/WP-*.md,current/*.md,MEMORY.md\n' > "$CONTRACT15"

# --- Scenario 15: known-automation mirror -> recovered via reset --soft ---
new_origin_and_clone case15 >/dev/null
CLONE15="$TEST_ROOT/case15-clone"
SEED15="$TEST_ROOT/case15-seed"
mkdir -p "$SEED15/inbox"
printf 'card body\n' > "$SEED15/inbox/WP-999.md"
"$REAL_GIT" -C "$SEED15" add inbox/WP-999.md
"$REAL_GIT" -C "$SEED15" commit -qm "add WP-999 card"
"$REAL_GIT" -C "$SEED15" push -q
REMOTE_HEAD15=$("$REAL_GIT" -C "$SEED15" rev-parse HEAD)
"$REAL_GIT" -C "$CLONE15" fetch -q origin
# Simulate exactly what sync-strategy-files.sh does: stage the one path it
# owns from origin, without touching HEAD.
"$REAL_GIT" -C "$CLONE15" checkout -q "origin/main" -- inbox/WP-999.md
out15=$(AUTOMATION_CONTRACT_FILE="$CONTRACT15" bash "$SCRIPT" "$CLONE15" main 2>&1)
rc15=$?
assert_eq "case15 exit code" "0" "$rc15"
assert_contains "case15 diagnostic" "$out15" "resolved a sync-strategy-files mirror"
assert_eq "case15 HEAD advanced" "$REMOTE_HEAD15" "$("$REAL_GIT" -C "$CLONE15" rev-parse HEAD)"
assert_eq "case15 tree clean after recovery" "" "$("$REAL_GIT" -C "$CLONE15" status --porcelain)"
assert_eq "case15 card content correct" "card body" "$(cat "$CLONE15/inbox/WP-999.md")"

# --- Scenario 16: mirror on a path outside the contract -> not recovered ---
new_origin_and_clone case16 >/dev/null
CLONE16="$TEST_ROOT/case16-clone"
SEED16="$TEST_ROOT/case16-seed"
mkdir -p "$SEED16/scripts"
printf 'new script\n' > "$SEED16/scripts/other.sh"
"$REAL_GIT" -C "$SEED16" add scripts/other.sh
"$REAL_GIT" -C "$SEED16" commit -qm "add scripts/other.sh"
"$REAL_GIT" -C "$SEED16" push -q
PRE16_HEAD=$("$REAL_GIT" -C "$CLONE16" rev-parse HEAD)
"$REAL_GIT" -C "$CLONE16" fetch -q origin
"$REAL_GIT" -C "$CLONE16" checkout -q "origin/main" -- scripts/other.sh
out16=$(AUTOMATION_CONTRACT_FILE="$CONTRACT15" bash "$SCRIPT" "$CLONE16" main 2>&1)
rc16=$?
assert_eq "case16 exit code" "0" "$rc16"
assert_contains "case16 diagnostic" "$out16" "tree not clean"
assert_eq "case16 HEAD unchanged" "$PRE16_HEAD" "$("$REAL_GIT" -C "$CLONE16" rev-parse HEAD)"
assert_contains "case16 staged file preserved" "$("$REAL_GIT" -C "$CLONE16" status --porcelain)" "scripts/other.sh"

# --- Scenario 17: an UNSTAGED worktree edit on top of already-mirrored
# staged content -> not recovered. This exercises the worktree-vs-index leg
# (`git diff-files`) of the whole-tree check, not the index-vs-remote leg
# (`git diff --cached`) — scenario 20 below covers that one, a genuinely
# staged edit (cold-context review, 2026-09-03: the checked-in scenarios
# didn't originally distinguish the two, even though the whole-tree check
# has two independent legs and either one failing must refuse recovery). --
new_origin_and_clone case17 >/dev/null
CLONE17="$TEST_ROOT/case17-clone"
SEED17="$TEST_ROOT/case17-seed"
mkdir -p "$SEED17/inbox"
printf 'origin body\n' > "$SEED17/inbox/WP-1000.md"
"$REAL_GIT" -C "$SEED17" add inbox/WP-1000.md
"$REAL_GIT" -C "$SEED17" commit -qm "add WP-1000 card"
"$REAL_GIT" -C "$SEED17" push -q
PRE17_HEAD=$("$REAL_GIT" -C "$CLONE17" rev-parse HEAD)
"$REAL_GIT" -C "$CLONE17" fetch -q origin
"$REAL_GIT" -C "$CLONE17" checkout -q "origin/main" -- inbox/WP-1000.md
printf 'origin body\nlocal edit on top\n' > "$CLONE17/inbox/WP-1000.md"
out17=$(AUTOMATION_CONTRACT_FILE="$CONTRACT15" bash "$SCRIPT" "$CLONE17" main 2>&1)
rc17=$?
assert_eq "case17 exit code" "0" "$rc17"
assert_contains "case17 diagnostic" "$out17" "tree not clean"
assert_eq "case17 HEAD unchanged" "$PRE17_HEAD" "$("$REAL_GIT" -C "$CLONE17" rev-parse HEAD)"
assert_eq "case17 local edit preserved" "origin body
local edit on top" "$(cat "$CLONE17/inbox/WP-1000.md")"

# --- Scenario 18: an unrelated untracked file blocks recovery --------------
new_origin_and_clone case18 >/dev/null
CLONE18="$TEST_ROOT/case18-clone"
SEED18="$TEST_ROOT/case18-seed"
mkdir -p "$SEED18/inbox"
printf 'card body\n' > "$SEED18/inbox/WP-1001.md"
"$REAL_GIT" -C "$SEED18" add inbox/WP-1001.md
"$REAL_GIT" -C "$SEED18" commit -qm "add WP-1001 card"
"$REAL_GIT" -C "$SEED18" push -q
PRE18_HEAD=$("$REAL_GIT" -C "$CLONE18" rev-parse HEAD)
"$REAL_GIT" -C "$CLONE18" fetch -q origin
"$REAL_GIT" -C "$CLONE18" checkout -q "origin/main" -- inbox/WP-1001.md
printf 'unrelated scratch file\n' > "$CLONE18/scratch.txt"
out18=$(AUTOMATION_CONTRACT_FILE="$CONTRACT15" bash "$SCRIPT" "$CLONE18" main 2>&1)
rc18=$?
assert_eq "case18 exit code" "0" "$rc18"
assert_contains "case18 diagnostic" "$out18" "tree not clean"
assert_eq "case18 HEAD unchanged" "$PRE18_HEAD" "$("$REAL_GIT" -C "$CLONE18" rev-parse HEAD)"
[ -f "$CLONE18/scratch.txt" ] || fail "case18 untracked file must survive untouched"

# --- Scenario 19: origin also changed a path OUTSIDE the contract that the
# local mirror never touched (still equals the OLD head, so it never shows
# up as dirty on its own). The whole-tree reset --soft branch must still
# refuse this (a soft reset would leave a stale index entry for that path —
# Codex's cold-review finding, round 4 of the design session), but the
# per-path discard branch (peer session 2026-10-05-03-wp538-canon-mirror-
# drift) resolves it: the mirrored card is byte-equal to origin, so dropping
# it loses nothing, and the ff-only merge then brings scripts/other.sh to v2
# the way any fast-forward does. On a live canon this is the common shape —
# every batch of origin commits touches docs/, machine/ledger/ or scripts/ —
# which is why the whole-tree branch had never fired once in production. ----
new_origin_and_clone case19 >/dev/null
CLONE19="$TEST_ROOT/case19-clone"
SEED19="$TEST_ROOT/case19-seed"
mkdir -p "$SEED19/inbox" "$SEED19/scripts"
printf 'other v1\n' > "$SEED19/scripts/other.sh"
"$REAL_GIT" -C "$SEED19" add scripts/other.sh
"$REAL_GIT" -C "$SEED19" commit -qm "add scripts/other.sh v1"
"$REAL_GIT" -C "$SEED19" push -q
# The clone catches up to v1 first, so v1 is part of its own committed
# history (not just something it could fetch) — the point of this scenario
# is a path that is stale-but-clean locally, not a path the clone has never
# seen at all.
"$REAL_GIT" -C "$CLONE19" fetch -q origin
"$REAL_GIT" -C "$CLONE19" merge -q --ff-only origin/main
PRE19_HEAD=$("$REAL_GIT" -C "$CLONE19" rev-parse HEAD)
# Origin advances twice more: once on the contract path (what sync-strategy-
# files.sh will mirror), once on a path outside the contract (what it must
# NOT touch, by its own design) — exactly the "origin moved a second,
# unrelated file" shape.
printf 'card body\n' > "$SEED19/inbox/WP-1002.md"
"$REAL_GIT" -C "$SEED19" add inbox/WP-1002.md
"$REAL_GIT" -C "$SEED19" commit -qm "add WP-1002 card"
printf 'other v2\n' > "$SEED19/scripts/other.sh"
"$REAL_GIT" -C "$SEED19" add scripts/other.sh
"$REAL_GIT" -C "$SEED19" commit -qm "advance scripts/other.sh to v2"
"$REAL_GIT" -C "$SEED19" push -q
"$REAL_GIT" -C "$CLONE19" fetch -q origin
"$REAL_GIT" -C "$CLONE19" checkout -q "origin/main" -- inbox/WP-1002.md
REMOTE_HEAD19=$("$REAL_GIT" -C "$SEED19" rev-parse HEAD)
out19=$(AUTOMATION_CONTRACT_FILE="$CONTRACT15" bash "$SCRIPT" "$CLONE19" main 2>&1)
rc19=$?
assert_eq "case19 exit code" "0" "$rc19"
assert_contains "case19 discard diagnostic" "$out19" "discarded a sync-strategy-files mirror"
assert_contains "case19 ff diagnostic" "$out19" "fast-forwarded"
assert_eq "case19 HEAD advanced to origin" "$REMOTE_HEAD19" "$("$REAL_GIT" -C "$CLONE19" rev-parse HEAD)"
assert_eq "case19 tree clean after recovery" "" "$("$REAL_GIT" -C "$CLONE19" status --porcelain)"
assert_eq "case19 scripts/other.sh brought to v2 by the fast-forward" "other v2" "$(cat "$CLONE19/scripts/other.sh")"
assert_eq "case19 mirrored card content intact" "card body" "$(cat "$CLONE19/inbox/WP-1002.md")"
[ "$PRE19_HEAD" != "$REMOTE_HEAD19" ] || fail "case19 fixture must start behind origin"

# --- Scenario 20: a genuinely STAGED edit (git add, not a mirror checkout)
# on a contract-owned path, diverging from origin -> not recovered. This is
# the exact shape the whole feature exists to distinguish from a real mirror
# (a pilot or another agent commits-in-progress work on an inbox card while
# origin has also moved) — cold-context review, 2026-09-03, found the
# checked-in scenarios didn't construct it: 16/18/19 differ by path or
# untracked status, and 17 only covers the worktree-vs-index leg (unstaged
# on top of an already-mirrored stage), not this index-vs-remote leg
# (`git diff --cached "$remote_oid"`, canon-refresh.sh's other check). Both
# legs must independently refuse, not just one of them. ----------------------
new_origin_and_clone case20 >/dev/null
CLONE20="$TEST_ROOT/case20-clone"
SEED20="$TEST_ROOT/case20-seed"
mkdir -p "$SEED20/inbox"
printf 'origin body v1\n' > "$SEED20/inbox/WP-2000.md"
"$REAL_GIT" -C "$SEED20" add inbox/WP-2000.md
"$REAL_GIT" -C "$SEED20" commit -qm "add WP-2000 card"
"$REAL_GIT" -C "$SEED20" push -q
"$REAL_GIT" -C "$CLONE20" fetch -q origin
"$REAL_GIT" -C "$CLONE20" merge -q --ff-only origin/main
PRE20_HEAD=$("$REAL_GIT" -C "$CLONE20" rev-parse HEAD)
# Origin advances (what a real mirror would pick up)...
printf 'origin body v2\n' > "$SEED20/inbox/WP-2000.md"
"$REAL_GIT" -C "$SEED20" add inbox/WP-2000.md
"$REAL_GIT" -C "$SEED20" commit -qm "advance WP-2000 to v2"
"$REAL_GIT" -C "$SEED20" push -q
"$REAL_GIT" -C "$CLONE20" fetch -q origin
# ...but the clone has real, staged (not mirrored) local work on the SAME
# path instead — the pilot editing this exact card, not sync-strategy-files.sh.
printf 'pilot v1\nreal edit, not from origin\n' > "$CLONE20/inbox/WP-2000.md"
"$REAL_GIT" -C "$CLONE20" add inbox/WP-2000.md
out20=$(AUTOMATION_CONTRACT_FILE="$CONTRACT15" bash "$SCRIPT" "$CLONE20" main 2>&1)
rc20=$?
assert_eq "case20 exit code" "0" "$rc20"
assert_contains "case20 diagnostic" "$out20" "tree not clean"
assert_eq "case20 HEAD unchanged (real staged work must never be reset away)" \
  "$PRE20_HEAD" "$("$REAL_GIT" -C "$CLONE20" rev-parse HEAD)"
assert_eq "case20 staged pilot edit preserved" "pilot v1
real edit, not from origin" "$(cat "$CLONE20/inbox/WP-2000.md")"
assert_contains "case20 edit still staged, not lost" \
  "$("$REAL_GIT" -C "$CLONE20" diff --cached --name-only)" "inbox/WP-2000.md"

# --- Scenario 21: a mirrored contract path whose NAME CONTAINS A SPACE, plus
# an origin move outside the contract -> recovered by the per-path discard.
# `git status --porcelain` (v1, non -z) wraps such paths in double quotes, so
# a parser that reads it line-wise never matches the contract and fails closed
# forever — the live canon's current/DayPlan YYYY-MM-DD.md and WeekPlan files
# are exactly this shape (peer session 2026-10-05-03-wp538-canon-mirror-drift).
new_origin_and_clone case21 >/dev/null
CLONE21="$TEST_ROOT/case21-clone"
SEED21="$TEST_ROOT/case21-seed"
mkdir -p "$SEED21/current" "$SEED21/scripts"
printf 'plan v1\n' > "$SEED21/current/DayPlan 2026-10-05.md"
printf 'other v1\n' > "$SEED21/scripts/other.sh"
"$REAL_GIT" -C "$SEED21" add "current/DayPlan 2026-10-05.md" scripts/other.sh
"$REAL_GIT" -C "$SEED21" commit -qm "add day plan v1 and scripts/other.sh v1"
"$REAL_GIT" -C "$SEED21" push -q
"$REAL_GIT" -C "$CLONE21" fetch -q origin
"$REAL_GIT" -C "$CLONE21" merge -q --ff-only origin/main
printf 'plan v2\n' > "$SEED21/current/DayPlan 2026-10-05.md"
printf 'other v2\n' > "$SEED21/scripts/other.sh"
"$REAL_GIT" -C "$SEED21" add "current/DayPlan 2026-10-05.md" scripts/other.sh
"$REAL_GIT" -C "$SEED21" commit -qm "advance plan and other.sh to v2"
"$REAL_GIT" -C "$SEED21" push -q
REMOTE_HEAD21=$("$REAL_GIT" -C "$SEED21" rev-parse HEAD)
"$REAL_GIT" -C "$CLONE21" fetch -q origin
"$REAL_GIT" -C "$CLONE21" checkout -q "origin/main" -- "current/DayPlan 2026-10-05.md"
assert_contains "case21 fixture: porcelain quotes the spaced path" \
  "$("$REAL_GIT" -C "$CLONE21" status --porcelain)" '"current/DayPlan 2026-10-05.md"'
out21=$(AUTOMATION_CONTRACT_FILE="$CONTRACT15" bash "$SCRIPT" "$CLONE21" main 2>&1)
rc21=$?
assert_eq "case21 exit code" "0" "$rc21"
assert_contains "case21 discard diagnostic" "$out21" "discarded a sync-strategy-files mirror"
assert_eq "case21 HEAD advanced to origin" "$REMOTE_HEAD21" "$("$REAL_GIT" -C "$CLONE21" rev-parse HEAD)"
assert_eq "case21 tree clean after recovery" "" "$("$REAL_GIT" -C "$CLONE21" status --porcelain)"
assert_eq "case21 spaced path at v2" "plan v2" "$(cat "$CLONE21/current/DayPlan 2026-10-05.md")"
assert_eq "case21 non-contract path at v2" "other v2" "$(cat "$CLONE21/scripts/other.sh")"

# --- Scenario 22: a STAGED DELETION left by the automation (origin moved
# current/DayPlan.md to archive/, sync-strategy-files.sh ran `git rm` on the
# contract path) plus an origin move outside the contract -> recovered. This
# is the once-a-day Day Close shape; a parser that accepts only M/A stalls the
# canon on it every morning (cold review of this patch, 2026-10-05). ---------
new_origin_and_clone case22 >/dev/null
CLONE22="$TEST_ROOT/case22-clone"
SEED22="$TEST_ROOT/case22-seed"
mkdir -p "$SEED22/current" "$SEED22/scripts"
printf 'plan body\n' > "$SEED22/current/DayPlan 2026-10-04.md"
printf 'other v1\n' > "$SEED22/scripts/other.sh"
"$REAL_GIT" -C "$SEED22" add "current/DayPlan 2026-10-04.md" scripts/other.sh
"$REAL_GIT" -C "$SEED22" commit -qm "day plan + other v1"
"$REAL_GIT" -C "$SEED22" push -q
"$REAL_GIT" -C "$CLONE22" fetch -q origin
"$REAL_GIT" -C "$CLONE22" merge -q --ff-only origin/main
mkdir -p "$SEED22/archive"
"$REAL_GIT" -C "$SEED22" mv "current/DayPlan 2026-10-04.md" "archive/DayPlan 2026-10-04.md"
printf 'other v2\n' > "$SEED22/scripts/other.sh"
"$REAL_GIT" -C "$SEED22" add -A archive current scripts/other.sh
"$REAL_GIT" -C "$SEED22" commit -qm "archive day plan, other v2"
"$REAL_GIT" -C "$SEED22" push -q
REMOTE_HEAD22=$("$REAL_GIT" -C "$SEED22" rev-parse HEAD)
"$REAL_GIT" -C "$CLONE22" fetch -q origin
"$REAL_GIT" -C "$CLONE22" rm -q -f -- "current/DayPlan 2026-10-04.md"
assert_contains "case22 fixture: staged deletion present" "$("$REAL_GIT" -C "$CLONE22" status --porcelain)" 'D  "current/DayPlan 2026-10-04.md"'
out22=$(AUTOMATION_CONTRACT_FILE="$CONTRACT15" bash "$SCRIPT" "$CLONE22" main 2>&1)
rc22=$?
assert_eq "case22 exit code" "0" "$rc22"
assert_contains "case22 discard diagnostic" "$out22" "discarded a sync-strategy-files mirror"
assert_eq "case22 HEAD advanced to origin" "$REMOTE_HEAD22" "$("$REAL_GIT" -C "$CLONE22" rev-parse HEAD)"
assert_eq "case22 tree clean after recovery" "" "$("$REAL_GIT" -C "$CLONE22" status --porcelain)"
[ ! -e "$CLONE22/current/DayPlan 2026-10-04.md" ] || fail "case22 old path must be gone after the fast-forward"
assert_eq "case22 archived copy present" "plan body" "$(cat "$CLONE22/archive/DayPlan 2026-10-04.md")"

# --- Scenario 23: MIXED set — one byte-equal mirror plus one REAL staged
# edit on another contract path -> the whole set is refused, both preserved.
# Whole-set-or-nothing is the load-bearing guarantee of the discard branch. --
new_origin_and_clone case23 >/dev/null
CLONE23="$TEST_ROOT/case23-clone"
SEED23="$TEST_ROOT/case23-seed"
mkdir -p "$SEED23/inbox" "$SEED23/current"
printf 'card v1\n' > "$SEED23/inbox/WP-3001.md"
printf 'plan v1\n' > "$SEED23/current/WeekPlan.md"
"$REAL_GIT" -C "$SEED23" add inbox/WP-3001.md current/WeekPlan.md
"$REAL_GIT" -C "$SEED23" commit -qm "card v1, plan v1"
"$REAL_GIT" -C "$SEED23" push -q
"$REAL_GIT" -C "$CLONE23" fetch -q origin
"$REAL_GIT" -C "$CLONE23" merge -q --ff-only origin/main
PRE23_HEAD=$("$REAL_GIT" -C "$CLONE23" rev-parse HEAD)
printf 'card v2\n' > "$SEED23/inbox/WP-3001.md"
"$REAL_GIT" -C "$SEED23" add inbox/WP-3001.md
"$REAL_GIT" -C "$SEED23" commit -qm "card v2"
"$REAL_GIT" -C "$SEED23" push -q
"$REAL_GIT" -C "$CLONE23" fetch -q origin
"$REAL_GIT" -C "$CLONE23" checkout -q "origin/main" -- inbox/WP-3001.md
printf 'plan v1\npilot edit, not on origin\n' > "$CLONE23/current/WeekPlan.md"
"$REAL_GIT" -C "$CLONE23" add current/WeekPlan.md
out23=$(AUTOMATION_CONTRACT_FILE="$CONTRACT15" bash "$SCRIPT" "$CLONE23" main 2>&1)
rc23=$?
assert_eq "case23 exit code" "0" "$rc23"
assert_contains "case23 diagnostic" "$out23" "tree not clean"
assert_eq "case23 HEAD unchanged" "$PRE23_HEAD" "$("$REAL_GIT" -C "$CLONE23" rev-parse HEAD)"
assert_eq "case23 mirror entry preserved" "card v2" "$(cat "$CLONE23/inbox/WP-3001.md")"
assert_eq "case23 pilot edit preserved" "plan v1
pilot edit, not on origin" "$(cat "$CLONE23/current/WeekPlan.md")"
assert_contains "case23 both still staged" "$("$REAL_GIT" -C "$CLONE23" diff --cached --name-only)" "current/WeekPlan.md"

# --- Scenario 24: a staged RENAME entry (R, two NUL fields in -z output) on
# contract paths -> refused before the second field could be read as a path.
new_origin_and_clone case24 >/dev/null
CLONE24="$TEST_ROOT/case24-clone"
SEED24="$TEST_ROOT/case24-seed"
mkdir -p "$SEED24/inbox"
printf 'card body\n' > "$SEED24/inbox/WP-4001.md"
"$REAL_GIT" -C "$SEED24" add inbox/WP-4001.md
"$REAL_GIT" -C "$SEED24" commit -qm "card"
"$REAL_GIT" -C "$SEED24" push -q
"$REAL_GIT" -C "$CLONE24" fetch -q origin
"$REAL_GIT" -C "$CLONE24" merge -q --ff-only origin/main
advance_origin "$SEED24" "behind by one"
"$REAL_GIT" -C "$CLONE24" fetch -q origin
PRE24_HEAD=$("$REAL_GIT" -C "$CLONE24" rev-parse HEAD)
"$REAL_GIT" -C "$CLONE24" mv inbox/WP-4001.md inbox/WP-4002.md
assert_contains "case24 fixture: rename staged" "$("$REAL_GIT" -C "$CLONE24" status --porcelain)" "R  inbox/WP-4001.md -> inbox/WP-4002.md"
out24=$(AUTOMATION_CONTRACT_FILE="$CONTRACT15" bash "$SCRIPT" "$CLONE24" main 2>&1)
rc24=$?
assert_eq "case24 exit code" "0" "$rc24"
assert_contains "case24 diagnostic" "$out24" "tree not clean"
assert_eq "case24 HEAD unchanged" "$PRE24_HEAD" "$("$REAL_GIT" -C "$CLONE24" rev-parse HEAD)"
assert_eq "case24 renamed file kept" "card body" "$(cat "$CLONE24/inbox/WP-4002.md")"

# --- Scenario 25: a LOCAL-ONLY added file on a contract path that origin
# does not have -> refused, file kept (an A entry is a mirror only when the
# same blob exists at that path on origin). --------------------------------
new_origin_and_clone case25 >/dev/null
CLONE25="$TEST_ROOT/case25-clone"
SEED25="$TEST_ROOT/case25-seed"
advance_origin "$SEED25" "behind by one"
"$REAL_GIT" -C "$CLONE25" fetch -q origin
PRE25_HEAD=$("$REAL_GIT" -C "$CLONE25" rev-parse HEAD)
mkdir -p "$CLONE25/inbox"
printf 'local draft, never pushed\n' > "$CLONE25/inbox/WP-5001.md"
"$REAL_GIT" -C "$CLONE25" add inbox/WP-5001.md
out25=$(AUTOMATION_CONTRACT_FILE="$CONTRACT15" bash "$SCRIPT" "$CLONE25" main 2>&1)
rc25=$?
assert_eq "case25 exit code" "0" "$rc25"
assert_contains "case25 diagnostic" "$out25" "tree not clean"
assert_eq "case25 HEAD unchanged" "$PRE25_HEAD" "$("$REAL_GIT" -C "$CLONE25" rev-parse HEAD)"
assert_eq "case25 local draft kept" "local draft, never pushed" "$(cat "$CLONE25/inbox/WP-5001.md")"
assert_contains "case25 draft still staged" "$("$REAL_GIT" -C "$CLONE25" diff --cached --name-only)" "inbox/WP-5001.md"

# entries_besides_git <dir>: names of the folder's own entries other than .git, sorted.
entries_besides_git() {
  find "$1" -mindepth 1 -maxdepth 1 ! -name .git -exec basename {} \; | sort
}

# --- Scenario 26: a separate repository cloned inside, not in .gitignore -> fast-forwards,
# the nested repository untouched (DS-security, 15.12: one "?? DS-security/" froze the root).
new_origin_and_clone case26 >/dev/null
CLONE26="$TEST_ROOT/case26-clone"
SEED26="$TEST_ROOT/case26-seed"
"$REAL_GIT" init -q "$CLONE26/nested-repo"
printf 'own work\n' > "$CLONE26/nested-repo/notes.md"
advance_origin "$SEED26" "second"
REMOTE_HEAD26=$("$REAL_GIT" -C "$SEED26" rev-parse HEAD)
out26=$(bash "$SCRIPT" "$CLONE26" main 2>&1)
assert_contains "case26 diagnostic" "$out26" "fast-forwarded"
assert_eq "case26 HEAD advanced" "$REMOTE_HEAD26" "$("$REAL_GIT" -C "$CLONE26" rev-parse HEAD)"
assert_eq "case26 nested repository untouched" "own work" "$(cat "$CLONE26/nested-repo/notes.md")"
assert_eq "case26 nothing written into it" "notes.md" "$(entries_besides_git "$CLONE26/nested-repo")"

# --- Scenario 27: origin starts tracking the nested repository's path -> it counts as dirt,
# nothing is touched (the merge would write into the separate repository).
new_origin_and_clone case27 >/dev/null
CLONE27="$TEST_ROOT/case27-clone"
SEED27="$TEST_ROOT/case27-seed"
"$REAL_GIT" init -q "$CLONE27/nested-repo"
mkdir -p "$SEED27/nested-repo"
printf 'tracked upstream\n' > "$SEED27/nested-repo/file.txt"
"$REAL_GIT" -C "$SEED27" add nested-repo/file.txt
"$REAL_GIT" -C "$SEED27" commit -qm "track nested-repo path"
"$REAL_GIT" -C "$SEED27" push -q
"$REAL_GIT" -C "$CLONE27" fetch -q origin
PRE27_HEAD=$("$REAL_GIT" -C "$CLONE27" rev-parse HEAD)
out27=$(bash "$SCRIPT" "$CLONE27" main 2>&1)
assert_contains "case27 diagnostic" "$out27" "tree not clean"
assert_eq "case27 HEAD unchanged" "$PRE27_HEAD" "$("$REAL_GIT" -C "$CLONE27" rev-parse HEAD)"

# --- Scenarios 28-31: untracked entries that are not a separate repository's top still block.
# refuses_untouched <case> <description>: origin advances, the clone must stay where it was.
refuses_untouched() {
  local name="$1" what="$2" clone seed pre out
  clone="$TEST_ROOT/$name-clone"
  seed="$TEST_ROOT/$name-seed"
  advance_origin "$seed" "second"
  pre=$("$REAL_GIT" -C "$clone" rev-parse HEAD)
  out=$(bash "$SCRIPT" "$clone" main 2>&1)
  assert_contains "$name $what diagnostic" "$out" "tree not clean"
  assert_eq "$name $what HEAD unchanged" "$pre" "$("$REAL_GIT" -C "$clone" rev-parse HEAD)"
}
new_origin_and_clone case28 >/dev/null
mkdir -p "$TEST_ROOT/case28-clone/plain-dir" && printf 'x\n' > "$TEST_ROOT/case28-clone/plain-dir/f"
refuses_untouched case28 "plain untracked folder"
new_origin_and_clone case29 >/dev/null
"$REAL_GIT" init -q "$TEST_ROOT/case29-elsewhere"
ln -s "$TEST_ROOT/case29-elsewhere" "$TEST_ROOT/case29-clone/linked-repo"
refuses_untouched case29 "symlink to a repository"
new_origin_and_clone case30 >/dev/null
"$REAL_GIT" init -q "$TEST_ROOT/case30-clone/nested-repo"
printf 'stray\n' > "$TEST_ROOT/case30-clone/stray.txt"
refuses_untouched case30 "nested repository next to a stray file"
new_origin_and_clone case31 >/dev/null
mkdir -p "$TEST_ROOT/case31-clone/fake-repo/.git" && printf 'x\n' > "$TEST_ROOT/case31-clone/fake-repo/f"
refuses_untouched case31 "folder with an empty .git"

# --- Scenarios 32-33: origin occupies the nested repository's path in a way an exact-name
# object lookup misses -> refuses, nothing written into the nested repository.
# 32: the path differs only in letter case (the Mac file system folds case);
# 33: the path is a submodule entry (its commit object is absent from this repository).
occupied_refuses() {
  local name="$1" what="$2" clone pre out
  clone="$TEST_ROOT/$name-clone"
  "$REAL_GIT" -C "$clone" fetch -q origin
  pre=$("$REAL_GIT" -C "$clone" rev-parse HEAD)
  out=$(bash "$SCRIPT" "$clone" main 2>&1)
  assert_contains "$name $what diagnostic" "$out" "tree not clean"
  assert_eq "$name $what HEAD unchanged" "$pre" "$("$REAL_GIT" -C "$clone" rev-parse HEAD)"
  assert_eq "$name $what nothing written into it" "" "$(entries_besides_git "$clone/nested-repo")"
}
new_origin_and_clone case32 >/dev/null
"$REAL_GIT" init -q "$TEST_ROOT/case32-clone/nested-repo"
mkdir -p "$TEST_ROOT/case32-seed/Nested-Repo"
printf 'upstream\n' > "$TEST_ROOT/case32-seed/Nested-Repo/file.txt"
"$REAL_GIT" -C "$TEST_ROOT/case32-seed" add Nested-Repo/file.txt
"$REAL_GIT" -C "$TEST_ROOT/case32-seed" commit -qm "track Nested-Repo"
"$REAL_GIT" -C "$TEST_ROOT/case32-seed" push -q
occupied_refuses case32 "case-differing path"
new_origin_and_clone case33 >/dev/null
"$REAL_GIT" init -q "$TEST_ROOT/case33-clone/nested-repo"
SEED33="$TEST_ROOT/case33-seed"
"$REAL_GIT" -C "$SEED33" update-index --add --cacheinfo "160000,$("$REAL_GIT" -C "$SEED33" rev-parse HEAD),nested-repo"
"$REAL_GIT" -C "$SEED33" commit -qm "submodule entry at nested-repo"
"$REAL_GIT" -C "$SEED33" push -q
occupied_refuses case33 "submodule entry"

# --- Scenario 34: a user's status.showUntrackedFiles=no does not hide a stray file.
new_origin_and_clone case34 >/dev/null
"$REAL_GIT" -C "$TEST_ROOT/case34-clone" config status.showUntrackedFiles no
printf 'stray\n' > "$TEST_ROOT/case34-clone/stray.txt"
refuses_untouched case34 "stray file hidden by status config"

# --- Scenario 35: origin tracks the nested repository's name in another Unicode form
# (decomposed "й"); the Mac file system treats both forms as one folder -> refuses.
new_origin_and_clone case35 >/dev/null
NAME35_NFC=$(printf 'r\xd0\xb9')
NAME35_NFD=$(printf 'r\xd0\xb8\xcc\x86')
"$REAL_GIT" init -q "$TEST_ROOT/case35-clone/$NAME35_NFC"
SEED35="$TEST_ROOT/case35-seed"
BLOB35=$(printf 'upstream\n' | "$REAL_GIT" -C "$SEED35" hash-object -w --stdin)
# The Mac git precomposes command-line paths; keep the decomposed spelling in the tree.
"$REAL_GIT" -c core.precomposeunicode=false -C "$SEED35" update-index --add --cacheinfo "100644,$BLOB35,$NAME35_NFD/file.txt"
"$REAL_GIT" -C "$SEED35" commit -qm "track decomposed name"
"$REAL_GIT" -C "$SEED35" push -q
"$REAL_GIT" -C "$TEST_ROOT/case35-clone" fetch -q origin
PRE35=$("$REAL_GIT" -C "$TEST_ROOT/case35-clone" rev-parse HEAD)
out35=$(bash "$SCRIPT" "$TEST_ROOT/case35-clone" main 2>&1)
assert_contains "case35 diagnostic" "$out35" "tree not clean"
assert_eq "case35 HEAD unchanged" "$PRE35" "$("$REAL_GIT" -C "$TEST_ROOT/case35-clone" rev-parse HEAD)"
assert_eq "case35 nothing written into it" "" "$(entries_besides_git "$TEST_ROOT/case35-clone/$NAME35_NFC")"

echo "PASS: canon-refresh-fast-forward-smoke.sh (35 scenarios)"
