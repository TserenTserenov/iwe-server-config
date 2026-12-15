#!/usr/bin/env bash
# routing: utility  deterministic=true
# see DP.SC.159, WP-484 AF (peer-session 2026-09-01-04-wp484-af-canon-staleness,
# consensus Claude+Kimi+Codex)
#
# canon-refresh.sh — fast-forwards a completely clean, purely-behind checkout
# to origin/<branch>.
#
# Correction (2026-09-01, found while updating this comment): an earlier
# draft of this note claimed git-dirty-guard.sh self-heals a byte-identical
# dirty mirror via `reset --hard`. That claim was based on reading a
# different agent's uncommitted local edit sitting in a shared checkout, not
# the actual committed script. The real committed git-dirty-guard.sh has no
# self-heal path at all — 2026-08-30 removed it entirely; the guard only
# diagnoses and refuses (exit 1), never mutates. So there is no dirty-mirror
# case for this script to avoid duplicating — git-dirty-guard.sh currently
# heals nothing, for any staleness shape.
#
# What this script closes: the one case neither git-dirty-guard.sh nor
# Pull-on-Touch's "first touch of a session" check covers — a tree that is
# already completely clean but whose HEAD simply never advanced, discovered
# only when someone happens to look. That is exactly what happened
# 2026-08-31: a canonical checkout sat untouched for ~5 hours while origin
# advanced ~90 commits, surfacing as a 69-path divergence discovered by
# accident.
#
# Safety condition: a fast-forward is safe if and only if the tree has zero
# uncommitted changes (tracked or untracked) and HEAD is a strict ancestor
# of origin/<branch>. If either fails, this script does nothing and exits 0
# — it is not this script's job to diagnose or alert on those cases
# (git-dirty-guard.sh and the pilot's own Pull-on-Touch flow already own
# diagnosing a genuinely dirty or diverged tree)...
#
# ...with one narrow, provable exception (WP-538 Ф5а, 2026-09-03, peer
# session with Kimi+Codex, root cause: sync-strategy-files.sh's `git
# checkout origin/$BRANCH -- $FILE` stages content that already matches
# origin for specific known paths, leaving the tree tracked-dirty relative
# to a stale HEAD even though nothing would actually be lost by catching up
# — this was blocking iwe-tsekh1-sync for 62 commits at a time, repeatedly).
# When the tracked-dirty set is provably a mirror of a captured remote OID —
# every touched path belongs to a declared automation in
# automation-contract.conf, the whole index tree equals that OID's tree, and
# the whole worktree equals the index — advancing HEAD with `git reset
# --soft` loses nothing (index/worktree are untouched, already correct) and
# is not a self-heal reset of unknown dirt. Any tree that fails even one of
# these checks (unknown path, real edit, partial mirror, mid-race change)
# falls straight through to the unchanged refusal below. git-dirty-guard.sh
# itself is not touched by this — its exit contract for its 20+ other
# callers stays exactly as it was.
#
# ...and a second, per-path variant of the same exception (peer session
# 2026-10-05-03-wp538-canon-mirror-drift): on the live canon the whole-tree
# condition above never held (origin moves non-contract paths in every
# batch), so the mirror was never resolved. When every tracked-dirty path is
# contract-owned and equal to origin at that path, the mirror copies are
# discarded (`git restore` to HEAD — the only mutation of index/worktree in
# this file, see try_contract_mirror_discard) and the ordinary ff-only merge
# below brings the whole tree, contract paths included, to origin.
#
# Usage: canon-refresh.sh <repo-path> [branch]
# Exit codes: 0 = nothing to do, or fast-forwarded successfully.
#             1 = real problem (mid-rebase/merge, tree became dirty between
#                 the two clean checks, or the ff-only merge itself failed
#                 despite a proven-safe ancestry — should not happen, but
#                 must not be swallowed if it does).
#             2 = usage/repo error.

set -uo pipefail

# Peer session 2026-09-21-17-wp7-f163-ancestry-hardening (Claude+Codex), WP-7
# Ф163: every ancestry check below (`merge-base --is-ancestor`, both call
# sites) must be blind to local replacement refs and legacy grafts, or a
# forged remote tip can make a genuinely diverged HEAD look like a pure
# fast-forward case -- reproduced live (WP-7 Ф163 report): without this, a
# forged origin/<branch> made `merge --ff-only` actually discard an
# unpublished local commit.
export GIT_NO_REPLACE_OBJECTS=1
export GIT_GRAFT_FILE=/dev/null/iwe-no-grafts

SCRIPT_DIR="${BASH_SOURCE[0]}"; case "$SCRIPT_DIR" in */*) SCRIPT_DIR="${SCRIPT_DIR%/*}" ;; *) SCRIPT_DIR=. ;; esac; case "$SCRIPT_DIR" in /*) ;; *) SCRIPT_DIR="./$SCRIPT_DIR" ;; esac; SCRIPT_DIR=$(cd "$SCRIPT_DIR" >/dev/null 2>&1 && pwd && printf x); SCRIPT_DIR="${SCRIPT_DIR%x}"; SCRIPT_DIR="${SCRIPT_DIR%$'\n'}"   # computed before the cd below, without dirname (a minimal PATH has none) and without CDPATH; the marker x keeps a newline at the end of a directory name: the lock library is found next to this script
# shellcheck source=lib/automation-contract.sh
. "$SCRIPT_DIR/lib/automation-contract.sh"
# shellcheck source=lib/sync-owned-canon.sh
# Fail closed: without the predicate the main checkout would be merged unclaimed.
. "$SCRIPT_DIR/lib/sync-owned-canon.sh" || { echo "canon-refresh: cannot load $SCRIPT_DIR/lib/sync-owned-canon.sh; nothing was done" >&2; exit 1; }

if [ -z "${1:-}" ]; then
  echo "usage: canon-refresh.sh <repo-path> [branch] [--owner-sync]" >&2
  exit 2
fi
REPO="$1"
BRANCH="${2:-}"
# --owner-sync: passed only by tsekh1-git-sync.sh, the owner of the main
# DS-my-strategy checkout. It keeps the contract-mirror cleanup there; the
# fast-forward stays deferred because the owner merges itself after its claim.
OWNER_SYNC=false
case "${3:-}" in
  "") ;;
  --owner-sync) OWNER_SYNC=true ;;
  *) echo "canon-refresh: unknown argument '$3'" >&2; exit 2 ;;
esac

cd "$REPO" 2>/dev/null || { echo "canon-refresh: cannot cd to $REPO" >&2; exit 2; }
git rev-parse --is-inside-work-tree >/dev/null 2>&1 || { echo "canon-refresh: $REPO is not a git repo" >&2; exit 2; }
# Porcelain paths are toplevel-relative while pathspecs are cwd-relative; a
# caller passing a subdirectory would make every per-path check below miss.
cd "$(git rev-parse --show-toplevel)" || { echo "canon-refresh: cannot cd to the worktree toplevel of $REPO" >&2; exit 2; }

GIT_DIR=$(git rev-parse --git-dir && printf x); GIT_DIR="${GIT_DIR%x}"; GIT_DIR="${GIT_DIR%$'\n'}"   # the marker x keeps a newline at the end of the name (the lock is made where the guard says)

# Same class of hazard as git-dirty-guard.sh: resetting/merging through an
# in-progress rebase or merge would compound the mess, not clean it up.
if [ -d "$GIT_DIR/rebase-merge" ] || [ -d "$GIT_DIR/rebase-apply" ] || [ -f "$GIT_DIR/MERGE_HEAD" ]; then
  echo "canon-refresh: $REPO is mid-rebase/merge — refusing to touch, needs manual recovery" >&2
  exit 1
fi

CURRENT_BRANCH=$(git rev-parse --abbrev-ref HEAD 2>/dev/null)
if [ -z "$CURRENT_BRANCH" ] || [ "$CURRENT_BRANCH" = "HEAD" ]; then
  echo "canon-refresh: detached HEAD in $REPO, refusing" >&2
  exit 2
fi
[ -n "$BRANCH" ] || BRANCH="$CURRENT_BRANCH"

# Cold-review finding (Codex, 2026-09-01): a caller passing a --branch
# argument that differs from what's actually checked out would fast-forward
# the WRONG branch (e.g. checked out on `feature`, called with `main` —
# ancestry could still hold and silently move `feature` onto origin/main).
# This tool only ever refreshes the branch that's actually checked out.
if [ "$CURRENT_BRANCH" != "$BRANCH" ]; then
  echo "canon-refresh: checked-out branch is $CURRENT_BRANCH, not requested $BRANCH — refusing" >&2
  exit 2
fi

# mkdir-based lock. Reuses git-dirty-guard.sh's own lock directory name
# (same $GIT_DIR/dirty-guard.lock, not a separate canon-refresh.lock) so the
# two tools serialize against each other for free: whichever acquires it
# first runs to completion before the other's mkdir can succeed. git-dirty-
# guard.sh takes this lock for the full duration of every run regardless of
# whether that run ends up mutating anything, so a separate lock namespace
# here would still let both tools inspect/touch the same worktree at once
# with no coordination between them (cold-review, Codex, 2026-09-01 —
# Critical/High findings on an earlier draft that used a separate lock).
# The lock itself (the takeover rule: only when the owner is PROVEN gone; the owner record; the release: only a lock with our token) lives
# in scripts/lib/dirty-guard-lock.sh, shared by the five guard scripts (WP-530 Ф81 remainder, peer session 2026-10-02-01). What THIS script
# does when the lock is busy stays here.
DGLOCK_LIB="$SCRIPT_DIR/lib/dirty-guard-lock.sh"
unset DGLOCK_LIB_READY   # a marker inherited from the environment must not vouch for a library that was cut short
# shellcheck source=lib/dirty-guard-lock.sh
if [ -r "$DGLOCK_LIB" ] && . "$DGLOCK_LIB" && [ "${DGLOCK_LIB_READY:-}" = 1 ]; then :; else
  echo "canon-refresh: the lock library is missing or unusable: $DGLOCK_LIB (scripts/ and scripts/lib/ are updated together); nothing was done" >&2
  exit 1
fi
trap 'dglock_release' EXIT   # set BEFORE the lock is asked for: a signal that arrives between the library's mkdir and its owner record must still remove the empty directory
rc=0; dglock_acquire "$GIT_DIR" canon-refresh || rc=$?
case "$rc" in
  0) ;;
  1) echo "canon-refresh: lock busy (another refresh in progress), skipping this cycle -- $DGLOCK_REASON" >&2; exit 0 ;;
  *) echo "canon-refresh: $DGLOCK_REASON" >&2; exit 1 ;;
esac

if ! git fetch origin "$BRANCH" --quiet 2>/dev/null; then
  echo "canon-refresh: fetch failed (offline?) — nothing to check"
  exit 0
fi

if ! git show-ref --verify --quiet "refs/remotes/origin/$BRANCH"; then
  echo "canon-refresh: no origin/$BRANCH — nothing to check"
  exit 0
fi

# Fail-closed on a broken `git status` (cold-review, Codex, 2026-09-01):
# command substitution swallows a non-zero exit and returns an empty string,
# which the old `[ -z "$(...)" ]` form would misread as "clean" instead of
# "unknown, could not verify" — the opposite of what this tool ever wants to
# assume for a mutation it initiates unattended.
is_clean() {
  local status_file entry rc=0
  status_file=$(mktemp "${TMPDIR:-/tmp}/canon-refresh-clean.XXXXXX") || return 1
  # --untracked-files=normal: a user's status.showUntrackedFiles=no must not hide stray files.
  if ! git status --porcelain=v1 -z --untracked-files=normal > "$status_file" 2>/dev/null; then
    rm -f "$status_file"
    return 1
  fi
  while IFS= read -r -d '' entry; do
    case "$entry" in
      '?? '*) is_nested_repository "${entry#?? }" && continue ;;
    esac
    rc=1
    break
  done < "$status_file"
  rm -f "$status_file"
  return "$rc"
}

# is_nested_repository <untracked status path>
# A separate repository cloned inside this checkout (its own .git) is not a change of the
# checkout. Until someone lists it in .gitignore, git shows it as one untracked "name/"
# entry, and that manual step kept being missed (it-meetings 08.11, DS-iwe-releases 17.11,
# DS-security 15.12), freezing the root fast-forward. It counts as clean only when the path
# is the top of its own repository (not a symlink, not a folder with a stray .git) and
# origin/$BRANCH tracks nothing at or under it, compared case- and normalization-insensitively
# (the Mac file system folds both) and including submodule entries: otherwise the merge
# would write into the separate repository.
is_nested_repository() {
  local path=${1%/} top
  [ -n "$path" ] && [ -d "$path" ] && [ ! -L "$path" ] && [ -e "$path/.git" ] || return 1
  top=$(git -C "$path" rev-parse --show-toplevel 2>/dev/null) || return 1
  # Same directory on disk, not the same string: git and the file system may spell a
  # non-ASCII name in different Unicode forms.
  [ "$top" -ef "$path" ] || return 1
  ! origin_tracks_path "$path"
}

# origin_tracks_path <path>: true when origin/$BRANCH has an entry at or under <path>, or when
# that cannot be decided (fail-closed: an unknown answer must not let the merge proceed).
origin_tracks_path() {
  git ls-tree -r --full-tree --name-only -z "origin/$BRANCH" 2>/dev/null | python3 -c '
import os, sys, unicodedata
def key(text):
    return unicodedata.normalize("NFC", text).casefold()
want = key(os.fsencode(sys.argv[1]).decode("utf-8", "surrogateescape"))
names = sys.stdin.buffer.read().decode("utf-8", "surrogateescape").split("\0")
sys.exit(0 if any(key(n) == want or key(n).startswith(want + "/") for n in names if n) else 1)
' "$1"
  local status=("${PIPESTATUS[@]}")
  [ "${status[0]}" -eq 0 ] && [ "${status[1]}" -eq 1 ] && return 1
  return 0
}

# automation_mirror_snapshot <automation-name> <remote-oid>
# Fails closed (return 1) on anything that isn't a provable, whole-tree
# mirror of <remote-oid> made entirely of paths <automation-name> owns:
#   - no untracked files (status must be tracked-changes-only)
#   - every changed path has a plain modify/add status (no delete, rename,
#     copy, type-change or unmerged entry — sync-strategy-files.sh never
#     produces those, so seeing one means this isn't that automation's work)
#   - every changed path is declared for <automation-name> in
#     automation-contract.conf
#   - the whole index tree equals <remote-oid>'s tree, and the whole
#     worktree equals the index (not just the paths git-status flagged —
#     Codex's cold-review finding: origin could have also changed a path
#     outside the automation's allowlist that still matches the old,
#     stale HEAD locally, so it never shows up as dirty on its own)
automation_mirror_snapshot() {
  local automation="$1" remote_oid="$2"
  local status_output line xy x y path touched_paths=""

  status_output=$(git status --porcelain=v1 --untracked-files=all 2>/dev/null) || return 1
  [ -n "$status_output" ] || return 1

  while IFS= read -r line; do
    [ -n "$line" ] || continue
    xy="${line:0:2}"
    path="${line:3}"
    x="${xy:0:1}"
    y="${xy:1:1}"
    case "$x" in
      ' '|'M'|'A') ;;
      *) return 1 ;;  # delete/rename/copy/unmerged/untracked marker in X
    esac
    case "$y" in
      ' '|'M') ;;
      *) return 1 ;;  # anything but "matches index" or "modified since staged"
    esac
    touched_paths="${touched_paths}${path}"$'\n'
  done <<EOF
$status_output
EOF

  [ -n "$touched_paths" ] || return 1
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    automation_contract_path_allowed "$automation" "$path" || return 1
  done <<EOF
$touched_paths
EOF

  git diff --cached --quiet "$remote_oid" -- 2>/dev/null || return 1
  git diff-files --quiet -- 2>/dev/null || return 1
  return 0
}

# try_automation_mirror_recovery <remote-oid>
# Returns 0 and leaves HEAD reset onto <remote-oid> only when every check in
# automation_mirror_snapshot passes twice in a row — once to decide, once
# again immediately before the mutation (same narrowing-the-window spirit as
# the pre-existing re-check above the ff-only merge below). Returns 1 with
# nothing touched for every other case, including a snapshot that stops
# passing between the two checks.
try_automation_mirror_recovery() {
  local remote_oid="$1" automation="sync-strategy-files" old_head new_head

  old_head=$(git rev-parse HEAD 2>/dev/null) || return 1
  git merge-base --is-ancestor "$old_head" "$remote_oid" 2>/dev/null || return 1
  automation_mirror_snapshot "$automation" "$remote_oid" || return 1

  # Re-check immediately before mutating: narrows the race window to the
  # width of these two calls — same spirit as the ff-only path's own late
  # re-check below. A HEAD that moved between the two checks means some
  # other process touched this repo concurrently; bail rather than trust a
  # snapshot taken against a HEAD that's no longer current.
  #
  # This narrows, but — same as every other check in this file and in
  # git-dirty-guard.sh — does not close the window outright: "This lock does
  # not authorize mutation: ordinary editors do not honor it, which is why
  # automatic reset/self-heal is deliberately absent" (git-dirty-guard.sh's
  # own words for the identical caveat). What makes this safe regardless is
  # `git reset --soft` itself, not the lock: it only moves the branch ref,
  # never touches the index or worktree, so even a same-instant edit by
  # something outside this lock's three cooperating scripts can't be
  # overwritten or lost by this call — the postcondition check right below
  # would catch the resulting mismatch and hard-fail instead of masking it.
  [ "$(git rev-parse HEAD 2>/dev/null)" = "$old_head" ] || return 1
  automation_mirror_snapshot "$automation" "$remote_oid" || return 1

  if ! git reset --soft "$remote_oid" 2>&1; then
    echo "canon-refresh: automation-mirror reset failed unexpectedly" >&2
    return 1
  fi

  new_head=$(git rev-parse HEAD 2>/dev/null)
  if [ "$new_head" != "$remote_oid" ] || ! git diff --cached --quiet 2>/dev/null \
    || ! git diff-files --quiet -- 2>/dev/null; then
    echo "canon-refresh: automation-mirror reset postcondition violated (HEAD=$new_head, expected $remote_oid) — investigate manually" >&2
    exit 1
  fi

  echo "canon-refresh: resolved a $automation mirror in $REPO — HEAD ${old_head:0:12} -> ${new_head:0:12} (git reset --soft, no index/worktree change)"
  return 0
}

# contract_mirror_paths <automation-name> <remote-oid> <out-file>
# Writes the tracked-dirty paths, NUL-separated, to <out-file> when, and only
# when, every one of them is a per-path mirror of <remote-oid> left by
# <automation-name>:
#   - no untracked files; no rename/copy/type-change/unmerged entries
#   - index status M, A or D with the worktree equal to the index (Y blank);
#     D is the automation's own `git rm` of a contract path origin no longer
#     has (the daily Day Close move of current/DayPlan *.md to archive/)
#   - path declared for <automation-name> in automation-contract.conf
#   - index entry equal to <remote-oid> at that path: present in the index
#     with the same blob and mode for M/A, absent on origin for D. The
#     pathspec is anchored at the toplevel (cd above), so `diff --cached
#     --quiet` can never pass vacuously on an unmatched pathspec.
# Anything else leaves <out-file> empty and returns 1. Unlike
# automation_mirror_snapshot this does NOT require the whole index to equal
# <remote-oid>'s tree: on a live canon origin moves paths outside the contract
# (docs/, machine/ledger/, archive/, scripts/) in almost every batch, so the
# whole-tree condition never held and the reset --soft branch never fired
# (WP-538 Ф5а follow-up, peer session 2026-10-05-03-wp538-canon-mirror-drift).
# Those paths are exactly what the ff-only merge below brings in; discarding
# mirror copies first loses nothing because origin holds the same bytes.
# Status is read with -z: porcelain v1 quotes paths containing spaces
# ("current/DayPlan 2026-10-04.md"), and a quoted path never matches the
# contract — the second reason the whole-tree branch never recovered anything.
contract_mirror_paths() {
  local automation="$1" remote_oid="$2" out_file="$3" status_file entry x y path rc=0
  # NUL-separated output cannot travel through a command substitution (bash
  # drops the NULs), so both lists go through files; a failed or empty status
  # is fail-closed, same as is_clean above.
  status_file=$(mktemp "${TMPDIR:-/tmp}/canon-refresh-status.XXXXXX") || return 1
  : > "$out_file"
  if ! git status --porcelain=v1 -z --untracked-files=all > "$status_file" 2>/dev/null || [ ! -s "$status_file" ]; then
    rm -f "$status_file"
    return 1
  fi
  while IFS= read -r -d '' entry; do
    [ -n "$entry" ] || continue
    x="${entry:0:1}"
    y="${entry:1:1}"
    path="${entry:3}"
    case "$x" in M|A|D) ;; *) rc=1; break ;; esac
    if [ "$y" != ' ' ] || ! automation_contract_path_allowed "$automation" "$path"; then
      rc=1
      break
    fi
    if [ "$x" = D ]; then
      # a staged deletion mirrors origin only if origin has dropped the path too
      if git cat-file -e "$remote_oid:$path" 2>/dev/null; then rc=1; break; fi
    elif ! git ls-files --error-unmatch -- "$path" >/dev/null 2>&1; then
      rc=1
      break
    fi
    if ! git diff --cached --quiet "$remote_oid" -- "$path" 2>/dev/null; then
      rc=1
      break
    fi
    printf '%s\0' "$path" >> "$out_file"
  done < "$status_file"
  rm -f "$status_file"
  if [ "$rc" -ne 0 ] || [ ! -s "$out_file" ]; then
    : > "$out_file"
    return 1
  fi
  return 0
}

# try_contract_mirror_discard <remote-oid>
# Returns 0 with a clean tree (ready for the ff-only merge below) only when
# contract_mirror_paths passes twice in a row with the same path set and HEAD
# did not move in between; the mutation is `git restore --source=<head>
# --staged --worktree` on exactly those paths. Returns 1 with nothing touched
# otherwise. This is the one branch of this file that touches the index and
# the worktree: the residual race is a writer that ignores dirty-guard.lock
# and edits a contract path between the last check and the restore — every
# known writer (sync-strategy-files.sh, git-dirty-guard.sh, canon-reconcile.sh)
# takes that lock, the canon is frozen for direct writes (WP-520), and the
# per-file re-hash right before the restore narrows the window to the width
# of one hash-object call. It does not close it.
try_contract_mirror_discard() {
  local remote_oid="$1" automation="sync-strategy-files" head_oid list_a list_b path
  local -a paths=()
  head_oid=$(git rev-parse HEAD 2>/dev/null) || return 1
  git merge-base --is-ancestor "$head_oid" "$remote_oid" 2>/dev/null || return 1
  list_a=$(mktemp "${TMPDIR:-/tmp}/canon-refresh-mirror.XXXXXX") || return 1
  list_b=$(mktemp "${TMPDIR:-/tmp}/canon-refresh-mirror.XXXXXX") || { rm -f "$list_a"; return 1; }
  # shellcheck disable=SC2064  # paths are fixed at trap time on purpose
  trap "rm -f '$list_a' '$list_b'" RETURN
  contract_mirror_paths "$automation" "$remote_oid" "$list_a" || return 1
  contract_mirror_paths "$automation" "$remote_oid" "$list_b" || return 1
  cmp -s "$list_a" "$list_b" || return 1
  [ "$(git rev-parse HEAD 2>/dev/null)" = "$head_oid" ] || return 1
  mapfile -d '' -t paths < "$list_a"
  [ "${#paths[@]}" -gt 0 ] || return 1
  for path in "${paths[@]}"; do
    [ -f "$path" ] || continue   # D entries have no worktree file
    [ "$(git hash-object -- "$path" 2>/dev/null)" = "$(git rev-parse "$remote_oid:$path" 2>/dev/null)" ] || return 1
  done

  if ! git restore --source="$head_oid" --staged --worktree -- "${paths[@]}" 2>&1; then
    echo "canon-refresh: contract-mirror restore failed unexpectedly" >&2
    exit 1
  fi
  if ! is_clean; then
    echo "canon-refresh: contract-mirror discard left the tree dirty — investigate manually" >&2
    exit 1
  fi
  echo "canon-refresh: discarded a $automation mirror of ${remote_oid:0:12} in $REPO (${#paths[@]} path(s), each equal to origin) — fast-forwarding"
  return 0
}

# try_flush_append_only <>
# WP-538 (incident 2026-10-09/10, Claude+Kimi+Codex): fpf-check-references
# and wp-reopen-gate only ever append to their own declared files (see
# automation-contract.conf mode "append") — they never produce a mirror of
# any origin commit, so try_automation_mirror_recovery/try_contract_mirror_discard
# above can never resolve them, and the resulting permanent dirt blocked the
# ff-only merge below for every OTHER contract path too, every cycle, for
# three days straight (373 commits of drift by the time this was found).
#
# Safety proof is against this repo's own HEAD, not against any origin tree:
# commit the path only if the bytes on disk are an exact superset of HEAD's
# committed bytes for that same path, old content first, byte for byte. Any
# other difference (truncation, an edit in the middle, a changed byte
# anywhere before the old length) fails closed and leaves the path
# untouched — same default as every other check in this file. This commits
# local-only content ahead of origin; nothing here pushes it (out of scope
# for a script whose only other mutations are `git reset --soft`/`git
# restore` — WP-538 round 4, Codex: pushing it is a separate, already-
# existing periodic job's job, not this script's).
try_flush_append_only() {
  local status_file entry x path automation old_len flushed=0
  # -z/NUL-read, not plain --porcelain=v1 line-splitting: core.quotePath
  # (on by default) quotes/escapes any path with a space, quote, backslash
  # or non-ASCII byte -- which includes the Cyrillic names this repo's own
  # CLAUDE.md mandates for РП artifacts. A quoted literal would miss every
  # lookup below and silently report "nothing to flush" (cold review, WP-538
  # round 4) -- contract_mirror_paths above already learned this the same
  # way and already uses -z; this function must match it, not relearn it.
  status_file=$(mktemp "${TMPDIR:-/tmp}/canon-refresh-append.XXXXXX") || return 1
  # shellcheck disable=SC2064  # path is fixed at trap time on purpose
  trap "rm -f '$status_file'" RETURN
  git status --porcelain=v1 -z > "$status_file" 2>/dev/null || return 1
  [ -s "$status_file" ] || return 1
  while IFS= read -r -d '' entry; do
    [ -n "$entry" ] || continue
    x="${entry:0:1}"
    path="${entry:3}"
    # Append-only automations write in place and never stage: a staged (X
    # != ' ') or added/deleted/untracked path is not this function's case —
    # leave it for try_automation_mirror_recovery/try_contract_mirror_discard
    # or the plain refusal below, whichever applies.
    [ "$x" = ' ' ] || continue
    # `head -c` reads through a symlink to its TARGET's bytes, while git's
    # blob for a symlinked path is the link-target string read via
    # readlink() -- comparing the two would be a meaningless pass/fail on
    # unrelated byte streams (cold review, WP-538 round 4). No declared
    # append-only glob is a symlink today, but nothing enforces that stays
    # true, so check it the same way the mirror-discard path above already
    # checks `-f` before trusting a path (line ~367).
    [ -L "$path" ] && continue
    automation=$(automation_contract_append_owner "$path") || continue
    old_len=$(git cat-file -s "HEAD:$path" 2>/dev/null) || continue
    # cmp on two process-substitution streams, not a `$()`-captured string:
    # command substitution strips trailing newlines, which would silently
    # accept a file whose last committed byte was dropped (Codex, round 4).
    cmp -s <(git show "HEAD:$path" 2>/dev/null) <(head -c "$old_len" -- "$path" 2>/dev/null) || continue
    if ! git add -- "$path"; then
      echo "canon-refresh: append-only flush — git add failed for '$path' (owner: $automation), leaving it dirty" >&2
      continue
    fi
    flushed=1
  done < "$status_file"
  [ "$flushed" = 1 ] || return 1
  if ! git commit -q -m "chore(sync): flush append-only automation writes (canon-refresh.sh)"; then
    echo "canon-refresh: append-only flush — git commit failed after staging; paths remain staged, not committed" >&2
    return 1
  fi
  echo "canon-refresh: committed append-only writes in $REPO — HEAD now ahead of origin, a later push delivers them"
  return 0
}

if ! is_clean; then
  try_flush_append_only || true
fi

if ! is_clean; then
  REMOTE_OID_FOR_RECOVERY=$(git rev-parse "origin/$BRANCH" 2>/dev/null) || REMOTE_OID_FOR_RECOVERY=""
  if [ -n "$REMOTE_OID_FOR_RECOVERY" ] && try_automation_mirror_recovery "$REMOTE_OID_FOR_RECOVERY"; then
    exit 0
  fi
  # The contract-mirror discard rewrites files on disk (git restore), so the
  # main DS-my-strategy checkout stops here; the reset --soft above changes no
  # file and stays allowed (WP-530 Ф150).
  if [ "$OWNER_SYNC" != true ] && sync_owned_canon .; then
    echo "canon-refresh: deferred — $SYNC_OWNED_CANON_NOTE"
    exit 0
  fi
  if [ -z "$REMOTE_OID_FOR_RECOVERY" ] || ! try_contract_mirror_discard "$REMOTE_OID_FOR_RECOVERY"; then
    echo "canon-refresh: tree not clean — nothing to do (git-dirty-guard.sh/pilot own that case)"
    exit 0
  fi
fi

HEAD_OID=$(git rev-parse HEAD)
REMOTE_OID=$(git rev-parse "origin/$BRANCH")

if [ "$HEAD_OID" = "$REMOTE_OID" ]; then
  echo "canon-refresh: already at origin/$BRANCH"
  exit 0
fi

if ! git merge-base --is-ancestor HEAD "origin/$BRANCH" 2>/dev/null; then
  echo "canon-refresh: HEAD has commit(s) origin/$BRANCH doesn't have — not a pure staleness case, leaving untouched"
  exit 0
fi

if sync_owned_canon .; then
  echo "canon-refresh: deferred — $SYNC_OWNED_CANON_NOTE"
  exit 0
fi

# Re-check clean immediately before mutating: narrows the window between the
# first check and the merge to the width of one more git-status call, same
# spirit as git-dirty-guard.sh's own late-race checks.
if ! is_clean; then
  echo "canon-refresh: tree became dirty during the check — aborting fast-forward" >&2
  exit 1
fi

# The proven commit, not the name: a concurrent fetch may move origin/$BRANCH meanwhile.
if ! git merge --ff-only -q "$REMOTE_OID" 2>&1; then
  echo "canon-refresh: fast-forward failed despite proven ancestry — investigate manually" >&2
  exit 1
fi

echo "canon-refresh: fast-forwarded $REPO from ${HEAD_OID:0:12} to ${REMOTE_OID:0:12} (origin/$BRANCH)"
exit 0
