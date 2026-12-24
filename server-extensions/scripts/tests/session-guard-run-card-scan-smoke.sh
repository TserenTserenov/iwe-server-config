#!/usr/bin/env bash
# Regression for WP-561 F120: close asked git about every RUN card separately
# (two passes, about three minutes on 1828 tracked cards). Both passes must ask
# git once for the whole folder and still pick exactly the untracked cards.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GUARD="$SCRIPT_DIR/../session-guard.sh"
TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "$TEST_ROOT"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

for fn in _cancel_closing_copy_runs _untracked_run_card_names _run_card_archive_dir \
          _archive_run_card _archive_untracked_run_cards; do
  body=$(sed -n "/^${fn}() {/,/^}/p" "$GUARD")
  [ -n "$body" ] || fail "function $fn not found in session-guard.sh"
  eval "$body"
done

IWE_ROOT="$TEST_ROOT/iwe"
GOV_REPO="gov"
POST_CLOSE_CANCEL_MODE="happy"
TERMINAL_PROOF_REFERENCE=""
COPY="$TEST_ROOT/copy"
TASKS="$COPY/inbox/agent/tasks"
ARCHIVE="$IWE_ROOT/.iwe-runtime/archived-run-cards/copy"
mkdir -p "$IWE_ROOT/$GOV_REPO/scripts" "$IWE_ROOT/.iwe-runtime" "$TASKS"
printf '%s\n' 'import os' 'os.environ.get("IWE_CARD_AUTOCOMMIT")' \
  > "$IWE_ROOT/$GOV_REPO/scripts/process-runner.py"

card() {  # <name> <status>
  printf '%s\n' '---' "status: $2" 'cancel_reason: session_closed' '---' > "$TASKS/$1"
}

git init -q "$COPY"
git -C "$COPY" config user.email fixture@example.com
git -C "$COPY" config user.name fixture
i=0
while [ "$i" -lt 30 ]; do card "RUN-tracked-$i.md" cancelled; i=$((i + 1)); done
# Tracked names that must not hide the untracked RUN-short.md and RUN-active.md.
card RUN-long-RUN-short.md running
mkdir "$TASKS/RUN-dir.md"
card RUN-dir.md/RUN-active.md running
git -C "$COPY" add -- inbox/agent/tasks
git -C "$COPY" commit -qm fixture
# A custom init.templateDir (the pilot's Mac) may create no .git/info.
mkdir -p "$COPY/.git/info"
echo 'inbox/agent/tasks/RUN-*.md' >> "$COPY/.git/info/exclude"

ODD_NAME=$'RUN-с пробелом\nи переносом.md'
card RUN-parked.md cancelled
card "$ODD_NAME" cancelled
card RUN-active.md running
card RUN-short.md running
card RUN-proof.md cancelled
card other.md cancelled
card RUN-dir.md/RUN-nested.md cancelled
ln -s RUN-active.md "$TASKS/RUN-link.md"
TERMINAL_PROOF_REFERENCE="$TASKS/RUN-proof.md"

LS_LOG="$TEST_ROOT/ls-files.log"
GIT_LIST_FAILS=0
git() {
  case " $* " in
    *" ls-files "*)
      echo call >> "$LS_LOG"
      if [ "$GIT_LIST_FAILS" = 1 ]; then
        printf 'inbox/agent/tasks/RUN-tracked-0.md\0'
        return 128
      fi ;;
  esac
  command git "$@"
}
calls() { wc -l < "$LS_LOG" | tr -d ' '; }

: > "$LS_LOG"
_cancel_closing_copy_runs "$COPY" owner 2>/dev/null
[ "$(calls)" = 1 ] || fail "cancel pass asked git $(calls) times, expected 1"
for name in RUN-parked.md "$ODD_NAME"; do
  [ ! -e "$TASKS/$name" ] && [ -f "$ARCHIVE/$name" ] || fail "cancelled untracked card not moved: $name"
done
[ -f "$TASKS/RUN-proof.md" ] && [ ! -e "$ARCHIVE/RUN-proof.md" ] || fail "terminal proof card was moved"
[ -f "$TASKS/RUN-active.md" ] && [ ! -e "$ARCHIVE/RUN-active.md" ] || fail "active card was moved by the cancel pass"
[ -f "$TASKS/RUN-tracked-0.md" ] && [ ! -e "$ARCHIVE/RUN-tracked-0.md" ] || fail "tracked card was moved"
echo "PASS: cancel pass moves only untracked cancelled cards with one git call"

: > "$LS_LOG"
_archive_untracked_run_cards "$COPY" close
[ "$(calls)" = 1 ] || fail "archive pass asked git $(calls) times, expected 1"
[ -f "$ARCHIVE/RUN-active.md" ] && [ -f "$ARCHIVE/RUN-short.md" ] && [ -f "$ARCHIVE/RUN-proof.md" ] || fail "untracked card not archived"
grep -q '^reason: close$' "$ARCHIVE/RUN-active.md.archived" || fail "sidecar lacks the reason"
archived=$(find "$ARCHIVE" -name '*.md' | wc -l | tr -d ' ')
# The name with a line break counts as two lines: parked, odd (2), active, short, proof.
[ "$archived" = 6 ] || fail "archive holds unexpected cards: $(ls "$ARCHIVE")"
echo "PASS: archive pass copies only untracked cards with one git call"

# wp-session-launch.py runs close with this setting; magic pathspecs then match
# nothing and git still reports success.
rm -r "$ARCHIVE"
export GIT_LITERAL_PATHSPECS=1
_archive_untracked_run_cards "$COPY" close
unset GIT_LITERAL_PATHSPECS
[ -f "$ARCHIVE/RUN-active.md" ] || fail "untracked card lost under GIT_LITERAL_PATHSPECS=1"
[ ! -e "$ARCHIVE/RUN-tracked-0.md" ] || fail "tracked card archived under GIT_LITERAL_PATHSPECS=1"
echo "PASS: literal pathspecs do not hide untracked cards"

rm -r "$ARCHIVE"
GIT_LIST_FAILS=1
warning=$(_archive_untracked_run_cards "$COPY" close 2>&1) || fail "archive pass failed when git could not list"
case "$warning" in *"cannot list tracked run cards"*) ;; *) fail "no warning when git cannot list" ;; esac
[ -f "$ARCHIVE/RUN-active.md" ] && [ -f "$ARCHIVE/RUN-tracked-29.md" ] \
  || fail "a card git did not name as tracked was not kept"
[ ! -e "$ARCHIVE/RUN-tracked-0.md" ] || fail "a card git named as tracked was archived"
echo "PASS: when git dies halfway, every card it did not name is kept"
GIT_LIST_FAILS=0

# git does not look behind a symlinked folder, so it names no card there.
rm -r "$ARCHIVE"
mv "$TASKS" "$TEST_ROOT/tasks-elsewhere"
ln -s "$TEST_ROOT/tasks-elsewhere" "$TASKS"
_archive_untracked_run_cards "$COPY" close
[ -f "$ARCHIVE/RUN-active.md" ] || fail "untracked card lost behind a symlinked folder"
echo "PASS: cards behind a symlinked folder are kept"
