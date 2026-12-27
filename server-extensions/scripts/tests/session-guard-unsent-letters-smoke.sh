#!/usr/bin/env bash
# WP-545 F41: a close is refused while a letter to another WP (inbox/WP-M/INBOX.md) sits uncommitted in
# the session's own worktree, although nothing registered the file; other unregistered files do not matter.
set -uo pipefail

GUARD="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/session-guard.sh"
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/session-guard-unsent-letters.XXXXXX")
trap 'rm -rf "$ROOT"' EXIT
GOV="$ROOT/DS-strategy"
SES="$ROOT/MC-sessions"
# The environment goes to the guard only: a host git wrapper would treat the fixture as canonical.
guard() {
  (cd "$SES" && IWE_ROOT="$ROOT" IWE_GOVERNANCE_REPO=DS-strategy IWE_SESSIONS_ROOT="$SES" \
    IWE_FROZEN_CANONICAL_PATH="" CLAUDE_CODE_SESSION_ID=unsent-letters-fixture bash "$GUARD" "$@")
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
  mkdir -p "$repo/scripts"
  echo 'print("{}")' > "$repo/scripts/process-runner.py"
  git -C "$repo" add inbox scripts
  git -C "$repo" commit -q -m seed
  git init -q --bare -b main "$repo-origin.git"
  git -C "$repo" remote add origin "$repo-origin.git"
  git -C "$repo" push -q origin main
done
guard open --wp WP-999 --agent fixture --slug letters --task t >/dev/null 2>&1
SEM=$(find "$ROOT/.iwe-runtime/sessions" -name 'fixture-*.open' | head -1)
[ -n "$SEM" ] || { echo "FAIL: fixture session did not open"; exit 1; }
close() { OUT=$(guard close --wp WP-999 --agent fixture --slug letters 2>&1); RC=$?; }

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

LETTER="$ROOT/copy/inbox/WP-998/INBOX.md"
refused() { count 'остались незакоммиченные файлы'; }

close
check "clean copy: no refusal" 0 "$(refused)"
echo note > "$ROOT/copy/inbox/scratch.md"
echo letter > "$GOV/inbox/WP-999/INBOX.md"
close
check "another unregistered file, a letter in the shared checkout: no refusal" 0 "$(refused)"

mkdir -p "$(dirname "$LETTER")"
echo first > "$LETTER"
close
check "a new mailbox: refused" 1 "$(refused)"
check "the code of the refusal" 7 "$RC"
check "the refusal names the mailbox" 1 "$(count 'inbox/WP-998/INBOX.md: ')"
check "the refusal says why it matters" 1 "$(count 'адресат их не увидит')"
check "the session stays open" yes "$([ -f "$SEM" ] && echo yes || echo no)"

git -C "$ROOT/copy" add inbox/WP-998/INBOX.md
git -C "$ROOT/copy" commit -q -m letter
git -C "$ROOT/copy" push -q origin isolated:main
close
check "published: no refusal" 0 "$(refused)"
echo second >> "$LETTER"
close
check "one more letter in a tracked mailbox: refused" 1 "$(refused)"

# Closes that run to the end: a peer session opened inside a hand-made copy needs no runner card.
peer_session() { # <slug> -- opens it in a new copy and publishes its session file; sets COPY and SEM
  COPY="$ROOT/peer-$1"
  git -C "$GOV" worktree add -q -b "peer-$1" "$COPY" origin/main
  in_copy open --slug "$1" --task t --close-path peer-session >/dev/null 2>&1
  SEM=$(grep -l "^slug: $1\$" "$ROOT"/.iwe-runtime/sessions/fixture-*.open)
  mkdir -p "$SES/$(dirname "$(sed -n 's/^orz_file: //p' "$SEM")")"
  cp "$SES/$ORZ" "$SES/$(sed -n 's/^orz_file: //p' "$SEM")"
  git -C "$SES" add "$(sed -n 's/^orz_file: //p' "$SEM")"
  git -C "$SES" commit -q -m "orz $1"
  git -C "$SES" push -q origin main
}
in_copy() { # <open|close> <args...>
  local verb="$1"; shift
  (cd "$COPY" && IWE_ROOT="$ROOT" IWE_GOVERNANCE_REPO=DS-strategy IWE_SESSIONS_ROOT="$SES" IWE_FROZEN_CANONICAL_PATH="" \
    IWE_PEER_CLOSE_WORD_ENFORCE=0 CLAUDE_CODE_SESSION_ID="peer-fixture" bash "$GUARD" "$verb" --wp WP-999 --agent fixture "$@")
}
peer_close() { OUT=$(in_copy close --slug "$1" 2>&1); RC=$?; }
push_from_elsewhere() { # <branch> -- the same mailbox text reaches origin, the refs of COPY stay old
  git clone -q "$GOV-origin.git" "$ROOT/other-$1"
  mkdir -p "$ROOT/other-$1/inbox/WP-997"
  cp "$COPY/inbox/WP-997/INBOX.md" "$ROOT/other-$1/inbox/WP-997/"
  git -C "$ROOT/other-$1" add inbox
  git -C "$ROOT/other-$1" -c user.name=t -c user.email=t@t commit -q -m "$1"
  git -C "$ROOT/other-$1" push -q origin "HEAD:$1"
}

peer_session clean
peer_close clean
check "peer session without letters: closed" "0 closed" "$RC $([ -f "$SEM" ] && echo open || echo closed)"

peer_session letter
mkdir -p "$COPY/inbox/WP-997"
echo hello > "$COPY/inbox/WP-997/INBOX.md"
push_from_elsewhere side
git -C "$COPY" fetch -q origin
peer_close letter
check "the letter is only on a side branch: refused" "7 open 1" "$RC $([ -f "$SEM" ] && echo open || echo closed) $(refused)"
push_from_elsewhere main
peer_close letter
check "the same text is on origin/main, refs not refreshed: closed" "0 closed" "$RC $([ -f "$SEM" ] && echo open || echo closed)"

peer_session committed
mkdir -p "$COPY/inbox/WP-996"
echo hello > "$COPY/inbox/WP-996/INBOX.md"
git -C "$COPY" add inbox
git -C "$COPY" commit -q -m "letter, not pushed"
peer_close committed
check "committed but not published: not closed" "yes open" "$([ "$RC" -ne 0 ] && echo yes) $([ -f "$SEM" ] && echo open || echo closed)"

[ "$FAILURES" -eq 0 ] || { printf '%s\n' "$OUT"; echo "FAIL: $FAILURES"; exit 1; }
echo "PASS: unsent letters stop the close"
