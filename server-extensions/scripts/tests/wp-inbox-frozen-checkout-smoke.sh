#!/usr/bin/env bash
# wp-inbox-frozen-checkout-smoke.sh — write commands of wp-inbox.sh and postman.py never leave an
# entry in the frozen shared checkout of DS-my-strategy (WP-545 Ф41): nobody publishes from it, so
# the entry was lost for its addressee and stopped the sync (304 refused runs in 30 days).
# Run: bash scripts/tests/wp-inbox-frozen-checkout-smoke.sh  (WP_INBOX_UNDER_TEST: another copy)
set -euo pipefail

SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INBOX="${WP_INBOX_UNDER_TEST:-$SCRIPTS/wp-inbox.sh}"
T="$(cd -P "$(mktemp -d "${TMPDIR:-/tmp}/wp-inbox-frozen.XXXXXX")" && pwd -P)"
trap 'rm -rf "$T"' EXIT
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export IWE_WORKSPACE="$T/ws" IWE_GOVERNANCE_REPO=DS-my-strategy
unset IWE_GOVERNANCE_REPO_PATH IWE_FROZEN_CANONICAL_PATH CODEX_THREAD_ID
export CLAUDE_CODE_SESSION_ID=sess-1
SHARED="$IWE_WORKSPACE/DS-my-strategy"
COPY="$T/copy"
OTHER="$T/other"

mkdir -p "$SHARED/inbox/WP-7" "$IWE_WORKSPACE/.iwe-runtime/sessions" "$T/bin"
git init -q -b main "$SHARED"
git -C "$SHARED" remote add origin https://example.invalid/x/DS-my-strategy.git
echo card > "$SHARED/inbox/WP-7/WP-7.md"
printf '# box\n\n## И-1 · 2026-12-01 · из seed · новое\nУказатель: p\nВыжимка: s\n' > "$SHARED/inbox/WP-7/INBOX.md"
git -C "$SHARED" add inbox && git -C "$SHARED" commit -q -m seed
git -C "$SHARED" worktree add -q -b copy "$COPY"
git init -q "$OTHER"
printf '#!/bin/sh\necho "${FAKE_UNAME:-Linux}"\n' > "$T/bin/uname"
chmod +x "$T/bin/uname"
export PATH="$T/bin:$PATH"

fail=0
check() {  # <description> <expected> <actual>
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: expected '$2', got '$3'"; fail=1; fi
}
# <dir to stand in> <wp-inbox.sh args...>; sets RC and OUT
from_dir() {
  local dir="$1"
  shift
  RC=0
  OUT=$( (cd "$dir" && bash "$INBOX" "$@") 2>&1) || RC=$?
}
LETTER=(--to WP-7 --from "РП-1" --pointer p --summary s)
shared_state() { git -C "$SHARED" status --porcelain; }
copy_new() { bash "$INBOX" count --repo "$COPY" --wp 7; }

from_dir "$T" add "${LETTER[@]}"
check "add from nowhere: refused" 1 "$RC"
from_dir "$SHARED" add "${LETTER[@]}"
check "add from the shared checkout: refused" 1 "$RC"
from_dir "$OTHER" add "${LETTER[@]}"
check "add from another repository: refused" 1 "$RC"
from_dir "$COPY" add "${LETTER[@]}" --repo "$SHARED/."
check "an explicit path of the shared checkout: refused" 1 "$RC"
from_dir "$T" mark --wp WP-7 --id 1 --by x
check "mark: refused" 1 "$RC"
from_dir "$T" resolve --wp WP-7 --id 1 --by x
check "resolve: refused by the same rule" 1 "$(printf '%s\n' "$OUT" | grep -c 'запись в общую копию')"
check "resolve: the code of the refusal" 1 "$RC"
mkdir "$T/linked"
ln -s "$SHARED/inbox" "$T/linked/inbox"
from_dir "$T" add "${LETTER[@]}" --repo "$T/linked"
check "a folder whose inbox links to the shared one: refused" 1 "$RC"
mkdir -p "$T/linked-wp/inbox" "$T/linked-box/inbox/WP-7"
ln -s "$SHARED/inbox/WP-7" "$T/linked-wp/inbox/WP-7"
echo card > "$T/linked-box/inbox/WP-7/WP-7.md"
ln -s "$SHARED/inbox/WP-7/INBOX.md" "$T/linked-box/inbox/WP-7/INBOX.md"
for folder in linked-wp linked-box; do
  from_dir "$T" add "${LETTER[@]}" --repo "$T/$folder"
  check "$folder, add: refused" 1 "$RC"
  from_dir "$T" mark --wp 7 --id 1 --by x --repo "$T/$folder"
  check "$folder, mark: refused" 1 "$RC"
done
RC=0
(unset IWE_GOVERNANCE_REPO && bash "$INBOX" add "${LETTER[@]}" --repo "$SHARED") >/dev/null 2>&1 || RC=$?
check "no IWE_GOVERNANCE_REPO in the environment: refused" 1 "$RC"
GIT_DIR="$OTHER/.git" from_dir "$SHARED" add "${LETTER[@]}" --repo "$SHARED"
check "an inherited GIT_DIR of another repository: refused" 1 "$RC"
check "the shared checkout stays clean after every refusal" "" "$(shared_state)"

printf 'harness_session_id: sess-1\ngovernance_worktree: %s\n' "$COPY" > "$IWE_WORKSPACE/.iwe-runtime/sessions/a.open"
from_dir "$T" add "${LETTER[@]}"
check "the refusal names the session's own copy" 1 "$(printf '%s\n' "$OUT" | grep -cF -- "--repo $COPY ")"
printf 'harness_session_id: sess-1\ngovernance_worktree: %s\n' "$OTHER" > "$IWE_WORKSPACE/.iwe-runtime/sessions/b.open"
from_dir "$T" add "${LETTER[@]}"
check "two copies of one session: none is guessed" "1|0" "$RC|$(printf '%s\n' "$OUT" | grep -cF -- "--repo $COPY ")"

from_dir "$COPY/inbox" add "${LETTER[@]}"
check "add from inside a working copy goes to that copy" "0|2" "$RC|$(copy_new)"
IWE_GOVERNANCE_REPO_PATH="$COPY" from_dir "$OTHER" add "${LETTER[@]}"
check "IWE_GOVERNANCE_REPO_PATH names the copy" "0|3" "$RC|$(copy_new)"
from_dir "$COPY" mark --wp 7 --id 2 --by x
check "mark from inside a working copy goes to that copy" "0|2" "$RC|$(copy_new)"
from_dir "$COPY" count --wp 7
check "reading without --repo still reads the shared checkout" "0|1" "$RC|$OUT"
check "the shared checkout is still clean" "" "$(shared_state)"

post() {  # <dir> <extra args...>: prints the outcome and, for a delivered entry, the address
  local dir="$1"
  shift
  (cd "$dir" && python3 "$SCRIPTS/postman.py" deliver --to WP-7 --from "РП-1" --pointer p --summary почта "$@" 2>/dev/null || true) \
    | python3 -c 'import json, sys; r = json.load(sys.stdin); print(r["outcome"] + (" " + r["address"] if r["entry"] else ""))'
}
check "postman: the shared checkout is «отвергнуто», not «доставлено»" "отвергнуто" "$(post "$T")"
check "postman: --repo delivers into the copy" "доставлено $COPY/inbox/WP-7/INBOX.md|3" "$(post "$T" --repo "$COPY")|$(copy_new)"
check "postman: the shared checkout is still clean" "" "$(shared_state)"

FAKE_UNAME=Darwin from_dir "$T" add "${LETTER[@]}"
check "macOS: a warning, the entry is written" "0|1" "$RC|$(printf '%s\n' "$OUT" | grep -c 'предупреждение')"
IWE_FROZEN_CANONICAL_PATH='' from_dir "$T" add "${LETTER[@]}"
check "freeze lifted the way session-guard.sh lifts it: written, no warning" "0|0" "$RC|$(printf '%s\n' "$OUT" | grep -c 'предупреждение')"
mkdir "$T/install"
cp "$INBOX" "$T/install/wp-inbox.sh"
RC=0
bash "$T/install/wp-inbox.sh" add "${LETTER[@]}" --repo "$SHARED" >/dev/null 2>&1 || RC=$?
check "an install without the predicate file: written" 0 "$RC"
git -C "$SHARED" remote set-url origin https://example.invalid/x/DS-strategy.git
from_dir "$T" add "${LETTER[@]}"
check "a template user's repository is not frozen" 0 "$RC"

[ "$fail" -eq 0 ] && echo "all checks passed"
exit "$fail"
