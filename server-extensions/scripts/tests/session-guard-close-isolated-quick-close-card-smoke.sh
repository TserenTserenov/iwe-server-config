#!/usr/bin/env bash
# Regression for WP-484 (06.09): close's Quick Close terminal-card search
# derived the isolated worktree path as dirname($ORZ_SESSIONS_DIR). That was
# correct back when an isolated session's ORZ lived inside its own worktree
# ("$ISOLATED_WORKTREE_PATH/sessions/..."), but WP-526 Ф2 moved ORZ content
# out to a separate MC-sessions repo -- $ORZ_SESSIONS_DIR is MC-sessions
# itself now, and dirname(MC-sessions) is just $IWE_ROOT, never the actual
# isolated worktree. Every isolated session's close was silently searching
# the wrong directory for its own completed RUN-quick-close-*.md card and
# reporting "Quick Close не завершён" even though the card existed, was
# committed, and was pushed exactly where `open --isolate` put it.
#
# session_scope_dirty_paths() was already fixed for this exact class (same
# WP-526 Ф2 comment: "use isolated_worktree from the semaphore directly, no
# dirname()") -- this test guards the sibling code path in close() that
# stayed on the stale dirname() heuristic.
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
GUARD="$ROOT_DIR/scripts/session-guard.sh"
TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/session-guard-isolated-close.XXXXXX")
TEST_ROOT=$(cd "$TEST_ROOT" && pwd -P)
trap 'rm -rf "$TEST_ROOT"' EXIT
mkdir -p "$TEST_ROOT/scripts"
cat > "$TEST_ROOT/scripts/agent-status-report.sh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$TEST_ROOT/status-calls"
EOF
chmod +x "$TEST_ROOT/scripts/agent-status-report.sh"

# Canonical governance repo -- frozen in spirit (this test never writes to it
# directly, only via the isolated worktree `open --isolate` creates from it).
# --isolate always does its own `git fetch origin main`, so the fixture needs
# a real origin remote, not just a local repo (session-open-close-load-
# simulation.sh's bare-origin pattern, reused here).
ORIGIN="$TEST_ROOT/origin.git"
git init -q --bare -b main "$ORIGIN"
REPO="$TEST_ROOT/DS-strategy"
mkdir -p "$REPO/inbox/agent/tasks" "$REPO/scripts"
git -C "$REPO" init -q -b main
git -C "$REPO" config user.email test@example.com
git -C "$REPO" config user.name "Test"
git -C "$REPO" remote add origin "$ORIGIN"
cat > "$REPO/scripts/process-runner.py" <<'EOF'
#!/usr/bin/env python3
# Fixture runner: only cancel-session does real work -- like the real one it
# cancels parked quick-close cards of one owner in the cwd's cards dir and
# reports them as {"cancelled": [...]}; it logs its cwd, autocommit setting and
# arguments for the case that asserts the call.
import json, os, pathlib, sys
autocommit = os.environ.get("IWE_CARD_AUTOCOMMIT", "1")
args = sys.argv[1:]
log = os.environ.get("IWE_TEST_RUNNER_LOG")
if log:
    with open(log, "a", encoding="utf-8") as fh:
        fh.write(f"{os.getcwd()}\tautocommit={autocommit}\t{' '.join(args)}\n")
if args[:1] == ["cancel-session"] and len(args) >= 3:
    owner = args[2]
    excluded = {args[i + 1] for i, arg in enumerate(args) if arg == "--exclude" and i + 1 < len(args)}
    cancelled = []
    for card in pathlib.Path("inbox/agent/tasks").glob("RUN-*.md"):
        text = card.read_text(encoding="utf-8")
        run_id = next((l.split(": ", 1)[1] for l in text.splitlines() if l.startswith("run_id: ")), "")
        if (f"owner_session_id: {owner}\n" in text and run_id not in excluded
                and "status: waiting\n" in text):
            card.write_text(text.replace("status: waiting\n", "status: cancelled\ncancel_reason: session_closed\n"),
                            encoding="utf-8")
            cancelled.append(run_id)
            if os.environ.get("IWE_TEST_RUNNER_DIE_AFTER_CANCEL") == "1":
                sys.exit(124)  # like a timeout: card written, nothing reported
    print(json.dumps({"cancelled": cancelled, "count": len(cancelled)}))
    sys.exit(0)
print("{}")
EOF
cat > "$REPO/scripts/isolate-push.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[ "${IWE_TEST_ISOLATE_PUSH_FAIL:-0}" != 1 ] || exit 42
[ "${IWE_TEST_ISOLATE_PUSH_NOOP:-0}" != 1 ] || exit 0
git -C "$1" push -q origin HEAD:"$2"
EOF
cat > "$REPO/scripts/ledger-append.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
# One line per call (scale, period, kind, data): lets a case assert what the
# guard wrote to the day ledger.
if [ -n "${IWE_TEST_LEDGER_LOG:-}" ]; then
  printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" >> "$IWE_TEST_LEDGER_LOG"
fi
if [ "${IWE_TEST_DETACH_LEDGER:-0}" = 1 ]; then
  sleep 3 &
  detached_pid=$!
  printf '%s\n' "$detached_pid" > "$IWE_TEST_DETACH_MARKER"
  disown "$detached_pid" 2>/dev/null || true
fi
EOF
chmod +x "$REPO/scripts/process-runner.py" "$REPO/scripts/isolate-push.sh" \
  "$REPO/scripts/ledger-append.sh"
git -C "$REPO" add scripts/process-runner.py scripts/isolate-push.sh scripts/ledger-append.sh
git -C "$REPO" commit -qm init
git -C "$REPO" push -q origin main

# Separate MC-sessions-shaped repo, the same split WP-526 Ф2 introduced:
# ORZ content lives here, never inside the governance repo's own worktree.
SESSIONS_REPO="$TEST_ROOT/MC-sessions-fixture"
SESSIONS_ORIGIN="$TEST_ROOT/sessions-origin.git"
git init -q --bare -b main "$SESSIONS_ORIGIN"
mkdir -p "$SESSIONS_REPO"
git -C "$SESSIONS_REPO" init -q -b main
git -C "$SESSIONS_REPO" config user.email test@example.com
git -C "$SESSIONS_REPO" config user.name "Test"
git -C "$SESSIONS_REPO" remote add origin "$SESSIONS_ORIGIN"
echo placeholder > "$SESSIONS_REPO/00-index.md"
git -C "$SESSIONS_REPO" add 00-index.md
git -C "$SESSIONS_REPO" commit -qm init
git -C "$SESSIONS_REPO" push -q origin main

export IWE_ROOT="$TEST_ROOT"
export IWE_GOVERNANCE_REPO="DS-strategy"
export IWE_AGENT="fixture"
export IWE_SESSIONS_ROOT="$SESSIONS_REPO"
export CLAUDE_CODE_SESSION_ID="isolated-close-smoke"

OPEN_OUTPUT=$(cd "$REPO" && bash "$GUARD" open --wp WP-484 --task fixture --slug isolated-close-smoke --agent fixture --isolate --force)
WORKTREE_PATH=$(printf '%s\n' "$OPEN_OUTPUT" | grep -o '"worktree_path": "[^"]*"' | cut -d'"' -f4)
[ -n "$WORKTREE_PATH" ] && [ -d "$WORKTREE_PATH" ] || { echo "FAIL: fixture setup — open --isolate did not produce a worktree_path" >&2; exit 1; }

SEM=$(find "$TEST_ROOT/.iwe-runtime/sessions" -name 'fixture-*.open' -type f | head -1)
grep -q '^isolated_worktree: '"$WORKTREE_PATH"'$' "$SEM" || { echo "FAIL: fixture setup — semaphore did not record isolated_worktree=$WORKTREE_PATH" >&2; exit 1; }
grep -q '^orz_sessions_dir: '"$SESSIONS_REPO"'$' "$SEM" || { echo "FAIL: fixture setup — semaphore did not record orz_sessions_dir=$SESSIONS_REPO (expected the MC-sessions-shaped split)" >&2; exit 1; }

ORZ_BASENAME=$(grep '^orz_file: ' "$SEM" | cut -d' ' -f2-)
mkdir -p "$SESSIONS_REPO/$(dirname "$ORZ_BASENAME")"
cat > "$SESSIONS_REPO/$ORZ_BASENAME" <<'EOF'
---
date: 2026-09-01
type: work
wp: WP-484
duration_h: 0.1
artifacts: []
agent: fixture
---

# Fixture session

## Главный инсайт
fixture

## Контекст
fixture

## Достигнуто
fixture

## Ключевые решения
fixture
EOF
git -C "$SESSIONS_REPO" add "$ORZ_BASENAME"
git -C "$SESSIONS_REPO" commit -qm "orz"
git -C "$SESSIONS_REPO" push -q origin main

# The terminal Quick Close card lives where `open --isolate` actually put the
# session's code work -- the isolated worktree -- not next to the ORZ file.
mkdir -p "$WORKTREE_PATH/inbox/agent/tasks"
cat > "$WORKTREE_PATH/inbox/agent/tasks/RUN-quick-close-isolated-close-smoke.md" <<EOF
---
process_id: quick-close
run_id: quick-close-isolated-close-smoke
requested_slug: isolated-close-smoke
status: completed
current_step: done
owner_session_id: isolated-close-smoke
results:
  gather-session-facts:
    wp: WP-484
---
EOF
echo "file: inbox/agent/tasks/RUN-quick-close-isolated-close-smoke.md" >> "$SEM"
# WP-484 Ф165 put RUN-*.md under isolated worktrees' per-base-dir
# info/exclude so quick-close's own terminal-card autocommit (which already
# force-adds on this exact gitignore hit -- process-runner.py's
# _commit_terminal_card) still works. This fixture's own `git add` needs the
# same `-f` to keep simulating that production path, or it fails outright
# ("paths are ignored") instead of simulating a tracked terminal card.
git -C "$WORKTREE_PATH" add -f inbox/agent/tasks/RUN-quick-close-isolated-close-smoke.md
git -C "$WORKTREE_PATH" commit -qm "terminal card"

if bash "$GUARD" close --wp WP-484 --slug isolated-close-smoke --agent fixture; then
  echo "PASS: close finds an isolated session's own terminal Quick Close card"
else
  echo "FAIL: close did not find the terminal card sitting in the isolated worktree (WP-484, 06.09 regression)" >&2
  exit 1
fi
[ -z "$(find "$TEST_ROOT/.iwe-runtime/archived-run-cards" -name RUN-quick-close-isolated-close-smoke.md 2>/dev/null)" ] \
  || { echo "FAIL: close archived a committed card that git already keeps" >&2; exit 1; }

[ ! -e "$SEM" ] || { echo "FAIL: successful close left .open authoritative" >&2; exit 1; }
[ -f "$SEM.closed" ] || { echo "FAIL: successful close did not create exact .closed receipt" >&2; exit 1; }
[ ! -e "$WORKTREE_PATH" ] || { echo "FAIL: successful close left isolated worktree on disk" >&2; exit 1; }
grep -q '^checklist_status: closed$' "$SEM.closed" || { echo "FAIL: closed receipt lacks terminal checklist" >&2; exit 1; }
grep -q '^checklist_publish_state: clean$' "$SEM.closed" || { echo "FAIL: closed receipt lacks publish proof" >&2; exit 1; }
grep -q '^publication_receipt_v2: ' "$SEM.closed" || { echo "FAIL: PREPARED source inventory lacks historical publication receipt v2" >&2; exit 1; }

idle_count() {
  grep -c ' fixture idle ' "$TEST_ROOT/status-calls" 2>/dev/null || true
}

prepare_isolated_session() {  # <slug> <session-id>
  local slug="$1" session_id="$2" output orz_basename card
  export CLAUDE_CODE_SESSION_ID="$session_id"
  export IWE_SESSION_ID="$session_id"
  output=$(cd "$REPO" && /bin/bash "$GUARD" open \
    --wp WP-484 --task fixture --slug "$slug" --agent fixture --isolate --force)
  CASE_WORKTREE=$(printf '%s\n' "$output" | grep -o '"worktree_path": "[^"]*"' | cut -d'"' -f4)
  CASE_SEM="$TEST_ROOT/.iwe-runtime/sessions/fixture-$session_id.open"
  [ -d "$CASE_WORKTREE" ] && [ -f "$CASE_SEM" ] \
    || { echo "FAIL: fixture setup failed for $slug" >&2; exit 1; }
  cat > "$CASE_SEM.lease" <<EOF
renewed_at: 2026-09-12T00:00:00Z
session_id: $session_id
EOF

  orz_basename=$(grep '^orz_file: ' "$CASE_SEM" | cut -d' ' -f2-)
  mkdir -p "$SESSIONS_REPO/$(dirname "$orz_basename")"
  cat > "$SESSIONS_REPO/$orz_basename" <<EOF
---
date: 2026-09-12
type: work
wp: WP-484
duration_h: 0.1
artifacts: []
agent: fixture
---

# $slug

## Главный инсайт
fixture

## Контекст
fixture

## Достигнуто
fixture

## Ключевые решения
fixture
EOF
  git -C "$SESSIONS_REPO" add "$orz_basename"
  git -C "$SESSIONS_REPO" commit -qm "orz $slug"
  git -C "$SESSIONS_REPO" push -q origin main

  card="$CASE_WORKTREE/inbox/agent/tasks/RUN-quick-close-$slug.md"
  mkdir -p "$(dirname "$card")"
  cat > "$card" <<EOF
---
process_id: quick-close
run_id: quick-close-$slug
requested_slug: $slug
status: completed
current_step: done
owner_session_id: $session_id
results:
  gather-session-facts:
    wp: WP-484
---
EOF
  printf '%s\n' "file: inbox/agent/tasks/RUN-quick-close-$slug.md" >> "$CASE_SEM"
  # -f: see the first terminal card above -- WP-484 Ф165's info/exclude
  # covers every RUN-*.md in this isolated worktree, this one included.
  git -C "$CASE_WORKTREE" add -f "inbox/agent/tasks/RUN-quick-close-$slug.md"
  git -C "$CASE_WORKTREE" commit -qm "terminal card $slug"
}

assert_failed_close_preserved_projections() {  # <semaphore> <worktree> <idle-before>
  local semaphore="$1" worktree="$2" idle_before="$3"
  [ -f "$semaphore" ] || { echo "FAIL: failed close removed .open" >&2; exit 1; }
  [ ! -e "$semaphore.closed" ] || { echo "FAIL: failed close created .closed" >&2; exit 1; }
  [ -f "$semaphore.lease" ] || { echo "FAIL: failed close removed lease" >&2; exit 1; }
  [ -f "$TEST_ROOT/.iwe-runtime/sessions/current-fixture.ptr" ] || { echo "FAIL: failed close removed pointer" >&2; exit 1; }
  [ -d "$worktree" ] || { echo "FAIL: failed pre-cleanup close removed worktree" >&2; exit 1; }
  [ "$(idle_count)" = "$idle_before" ] || { echo "FAIL: failed close reported agent idle" >&2; exit 1; }
}

# The runner invokes close while its card is still at the release step.  The
# immutable terminal snapshot must read the real nested verify-r23 verdict and
# bind the exact running/current_step/owner/slug/WP shape from the same bytes.
prepare_isolated_session release-step-proof release-step-proof-session
RELEASE_SEM="$CASE_SEM"
RELEASE_WORKTREE="$CASE_WORKTREE"
cat > "$RELEASE_WORKTREE/inbox/agent/tasks/RUN-quick-close-release-step-proof.md" <<'EOF'
---
process_id: quick-close
run_id: quick-close-release-step-proof
requested_slug: release-step-proof
status: running
current_step: session-guard-release
owner_session_id: release-step-proof-session
results:
  gather-session-facts:
    wp: WP-484
  verify-r23:
    verdict: pass
---
EOF
git -C "$RELEASE_WORKTREE" add -f inbox/agent/tasks/RUN-quick-close-release-step-proof.md
git -C "$RELEASE_WORKTREE" commit -qm "release-step terminal proof"
printf '\nRunner persisted its release-step history after publication.\n' \
  >> "$RELEASE_WORKTREE/inbox/agent/tasks/RUN-quick-close-release-step-proof.md"
if /bin/bash "$GUARD" close --wp WP-484 --slug release-step-proof --agent fixture >/dev/null 2>&1; then
  echo "FAIL: isolated cleanup discarded unpublished runtime journal" >&2
  exit 1
fi
[ -d "$RELEASE_WORKTREE" ] && [ -f "$CASE_SEM" ] \
  || { echo "FAIL: refused cleanup lost worktree or semaphore" >&2; exit 1; }
git -C "$RELEASE_WORKTREE" add -f inbox/agent/tasks/RUN-quick-close-release-step-proof.md
git -C "$RELEASE_WORKTREE" commit -qm "persist runtime journal before isolated cleanup"
/bin/bash "$GUARD" close --wp WP-484 --slug release-step-proof --agent fixture >/dev/null
[ ! -e "$RELEASE_SEM" ] && [ -f "$RELEASE_SEM.closed" ] && [ ! -e "$RELEASE_WORKTREE" ] \
  || { echo "FAIL: nested verify-r23 release-step proof did not close exact isolated session" >&2; exit 1; }

# WP-484 F361: the runner skipped commit-push and rewrote its card while the
# first release left a PREPARED transaction. A retry may only verify delivery.
prepare_isolated_session skipped-push-retry skipped-push-retry-session
RETRY_SEM="$CASE_SEM"
RETRY_WORKTREE="$CASE_WORKTREE"
RETRY_CARD_REL="inbox/agent/tasks/RUN-quick-close-skipped-push-retry.md"
git -C "$RETRY_WORKTREE" rm -q --cached "$RETRY_CARD_REL"
git -C "$RETRY_WORKTREE" commit -qm "keep the active runner card out of Git"
printf 'Work that must reach main.\n' > "$RETRY_WORKTREE/skipped-push-deliverable.md"
git -C "$RETRY_WORKTREE" add skipped-push-deliverable.md
git -C "$RETRY_WORKTREE" commit -qm "prepare a deliverable for the retry"
printf '%s\n' 'file: skipped-push-deliverable.md' >> "$RETRY_SEM"

write_retry_card() {
  python3 - "$RETRY_WORKTREE/$RETRY_CARD_REL" "$TEST_ROOT/.iwe-runtime/run-card-audit" "$1" <<'PY'
import hashlib
import json
import sys
from pathlib import Path

import yaml

card, audit = map(Path, sys.argv[1:3])
resumed = sys.argv[3] == "resumed"
run_id = "quick-close-skipped-push-retry"
history = [{"step": "commit-push-gate-fallback", "type": "reflex"}]
if resumed:
    history.append({"step": "session-guard-release", "type": "reflex"})
data = {
    "kind": "process-run",
    "process_id": "quick-close",
    "run_id": run_id,
    "requested_slug": "skipped-push-retry",
    "owner_session_id": "skipped-push-retry-session",
    "status": "running",
    "current_step": "session-guard-release",
    "results": {
        "gather-session-facts": {"wp": "WP-484", "commit_needed": False, "session_file_exists": False},
        "verify-r23": {"verdict": "pass"},
    },
    "history": history,
}
body = ("\n# Карточка запуска: quick-close\n\n"
        "Автоматически обновляется `process-runner.py`. Не редактировать руками -- "
        "карточка производная, source-of-truth = `~/.iwe/gate-decisions.jsonl` "
        "и сам раннер (DP.SC.054 инвариант 3).\n")
raw = ("---\n" + yaml.safe_dump(data) + "---\n" + body).encode("utf-8")
card.write_bytes(raw)
if resumed:
    event = {"actor": "process-runner", "event": "written", "process_id": "quick-close",
             "run_id": run_id, "status": "running", "card_path": str(card),
             "sha256": hashlib.sha256(raw).hexdigest()}
    audit.mkdir(parents=True, exist_ok=True)
    (audit / f"{run_id}.jsonl").write_text(json.dumps(event) + "\n", encoding="utf-8")
PY
}

write_retry_card initial
retry_status=0
IWE_SESSION_GUARD_FAULT_POINT=after-prepared /bin/bash "$GUARD" close \
  --wp WP-484 --slug skipped-push-retry --agent fixture >"$TEST_ROOT/retry-prepared.log" 2>&1 \
  || retry_status=$?
[ "$retry_status" -eq 99 ] || { cat "$TEST_ROOT/retry-prepared.log" >&2; exit 1; }

write_retry_card resumed
retry_before=$(git -C "$ORIGIN" rev-parse refs/heads/main)
idle_before=$(idle_count)

assert_skipped_push_retry_refused() {
  local log="$1" expected="$2" close_status=0
  /bin/bash "$GUARD" close --wp WP-484 --slug skipped-push-retry --agent fixture >"$log" 2>&1 || close_status=$?
  if [ "$close_status" -ne 7 ] || ! grep -qF "$expected" "$log" ||
     grep -qF 'PREPARED source/head/scope/terminal snapshot изменился' "$log"; then
    cat "$log" >&2
    echo "FAIL: skipped-push retry did not report the delivery failure" >&2
    exit 1
  fi
  assert_failed_close_preserved_projections "$RETRY_SEM" "$RETRY_WORKTREE" "$idle_before"
}

# Keep the configured origin URL intact while making the repository unavailable.
mv "$ORIGIN" "$ORIGIN.offline"
assert_skipped_push_retry_refused "$TEST_ROOT/retry-offline.log" \
  'Не удалось обновить основную ветку для проверки доставки. Проверьте соединение и доступ к репозиторию, затем повторите Quick Close.'
mv "$ORIGIN.offline" "$ORIGIN"

assert_skipped_push_retry_refused "$TEST_ROOT/retry-undelivered.log" \
  'Доставка коммитов и заявок не подтверждена. Повторите публикацию через раннер, затем запустите Quick Close снова.'
[ "$(git -C "$ORIGIN" rev-parse refs/heads/main)" = "$retry_before" ] \
  || { echo "FAIL: skipped-push retry sent unpublished commits" >&2; exit 1; }
if grep -q '^close_publish_proof:' "$RETRY_SEM"; then
  echo "FAIL: skipped-push retry recorded an unverified publication" >&2
  exit 1
fi

# A squash publishes the same final tree under a different commit, leaving
# the original source commits outside the main ancestry.
retry_tree=$(git -C "$RETRY_WORKTREE" rev-parse 'HEAD^{tree}')
retry_published=$(git -C "$RETRY_WORKTREE" commit-tree "$retry_tree" -p "$retry_before" \
  -m "publish the retry deliverable as one squash commit")
git -C "$RETRY_WORKTREE" push -q origin "$retry_published:refs/heads/main"
IWE_TEST_ISOLATE_PUSH_FAIL=1 /bin/bash "$GUARD" close --wp WP-484 --slug skipped-push-retry --agent fixture \
  >"$TEST_ROOT/retry-delivered.log" 2>&1 || { cat "$TEST_ROOT/retry-delivered.log" >&2; exit 1; }
[ ! -e "$RETRY_SEM" ] && [ -f "$RETRY_SEM.closed" ] && [ ! -e "$RETRY_WORKTREE" ] &&
  grep -q '^close_publish_proof:' "$RETRY_SEM.closed" &&
  [ "$(git -C "$ORIGIN" rev-parse refs/heads/main)" = "$retry_published" ] \
  || { echo "FAIL: retry did not close with the recorded proof and the published squash intact" >&2; exit 1; }
echo "PASS: skipped-push retry verifies the published squash and never sends commits"

# WP-561 F90: the runner calls close from its own release step while its card
# is still non-terminal and, being git-ignored, untracked in the isolated copy.
# Close allows exactly that card and removes the copy with it; afterwards the
# run's last record pointed at a deleted file (8 of 44 unfinished Mac runs,
# 20-26.11). Close must leave a copy in the run-card archive.
prepare_isolated_session archive-active-card archive-active-card-session
ARCHIVE_SEM="$CASE_SEM"
ARCHIVE_WORKTREE="$CASE_WORKTREE"
ARCHIVE_CARD_NAME="RUN-quick-close-archive-active-card.md"
git -C "$ARCHIVE_WORKTREE" rm -q --cached "inbox/agent/tasks/$ARCHIVE_CARD_NAME"
git -C "$ARCHIVE_WORKTREE" commit -qm "active card is not committed in production"
cat > "$ARCHIVE_WORKTREE/inbox/agent/tasks/$ARCHIVE_CARD_NAME" <<'EOF'
---
process_id: quick-close
run_id: quick-close-archive-active-card
requested_slug: archive-active-card
status: running
current_step: session-guard-release
owner_session_id: archive-active-card-session
results:
  gather-session-facts:
    wp: WP-484
  verify-r23:
    verdict: pass
---
EOF
[ -z "$(git -C "$ARCHIVE_WORKTREE" status --porcelain)" ] \
  || { echo "FAIL: fixture setup — the active card is not git-ignored as in production" >&2; exit 1; }
/bin/bash "$GUARD" close --wp WP-484 --slug archive-active-card --agent fixture >/dev/null \
  || { echo "FAIL: close refused an isolated session whose active card is untracked" >&2; exit 1; }
[ ! -e "$ARCHIVE_SEM" ] && [ ! -e "$ARCHIVE_WORKTREE" ] \
  || { echo "FAIL: archive case did not close and remove the isolated worktree" >&2; exit 1; }
ARCHIVED_CARD="$TEST_ROOT/.iwe-runtime/archived-run-cards/${ARCHIVE_WORKTREE##*/}/$ARCHIVE_CARD_NAME"
grep -q '^current_step: session-guard-release$' "$ARCHIVED_CARD" 2>/dev/null \
  || { echo "FAIL: close removed the isolated worktree without archiving the active run card" >&2; exit 1; }
grep -q '^reason: close$' "$ARCHIVED_CARD.archived" 2>/dev/null \
  || { echo "FAIL: archived run card lacks the sidecar that says it was copied at close" >&2; exit 1; }
echo "PASS: close archives the untracked active run card before removing the isolated worktree"

# A superseded attempt of the closing session parked in the isolated copy
# (status waiting, untracked) made close refuse the copy as not clean; the
# session then ended on another path and the parked card left with the copy.
# Close must cancel it in the copy (no autocommit, the completed run excluded)
# and move the cancelled card into the run-card archive.
prepare_isolated_session cancel-parked cancel-parked-session
PARKED_WORKTREE="$CASE_WORKTREE"
PARKED_CARD="RUN-quick-close-cancel-parked-1.md"
cat > "$PARKED_WORKTREE/inbox/agent/tasks/$PARKED_CARD" <<'EOF'
---
process_id: quick-close
run_id: quick-close-cancel-parked-1
requested_slug: cancel-parked
status: waiting
current_step: verify-r23
owner_session_id: cancel-parked-session
---
EOF
RUNNER_LOG="$TEST_ROOT/runner-calls.log"
: > "$RUNNER_LOG"
IWE_TEST_RUNNER_LOG="$RUNNER_LOG" /bin/bash "$GUARD" close --wp WP-484 --slug cancel-parked --agent fixture >/dev/null \
  || { echo "FAIL: close refused a session whose superseded attempt is parked in the copy" >&2; exit 1; }
[ ! -e "$PARKED_WORKTREE" ] || { echo "FAIL: cancel-parked case did not remove the isolated worktree" >&2; exit 1; }
PARKED_ARCHIVE="$TEST_ROOT/.iwe-runtime/archived-run-cards/${PARKED_WORKTREE##*/}"
grep -q '^status: cancelled$' "$PARKED_ARCHIVE/$PARKED_CARD" 2>/dev/null \
  && grep -q '^reason: cancelled-at-close$' "$PARKED_ARCHIVE/$PARKED_CARD.archived" 2>/dev/null \
  || { echo "FAIL: the parked run was not cancelled and archived before the copy was removed" >&2; exit 1; }
grep -q "^${PARKED_WORKTREE}	autocommit=0	cancel-session quick-close cancel-parked-session --exclude quick-close-cancel-parked$" "$RUNNER_LOG" \
  || { echo "FAIL: copy sweep ran outside the copy, with autocommit, or without excluding the completed run" >&2; cat "$RUNNER_LOG" >&2; exit 1; }
echo "PASS: close cancels the session's parked run in the copy and archives it"

# WP-484 Ф346: a forced close accepts a waiting card and removes the copy with
# it. `cancel` looks for the card in the canonical folder and never finds it, so
# the run stayed "waiting" for good; the close must name its receipt and retire.
prepare_isolated_session forced-waiting forced-waiting-session
FORCED_WORKTREE="$CASE_WORKTREE"
FORCED_CARD_NAME="RUN-quick-close-forced-waiting.md"
git -C "$FORCED_WORKTREE" rm -q --cached "inbox/agent/tasks/$FORCED_CARD_NAME"
git -C "$FORCED_WORKTREE" commit -qm "waiting card is not committed in production"
cat > "$FORCED_WORKTREE/inbox/agent/tasks/$FORCED_CARD_NAME" <<'EOF'
---
process_id: quick-close
run_id: quick-close-forced-waiting
requested_slug: forced-waiting
status: waiting
current_step: blocked-witness-unavailable
owner_session_id: forced-waiting-session
results:
  gather-session-facts:
    wp: WP-484
    commit_needed: false
---
EOF
: > "$RUNNER_LOG"
IWE_TEST_RUNNER_LOG="$RUNNER_LOG" /bin/bash "$GUARD" close --wp WP-484 --slug forced-waiting --agent fixture \
  --force-no-reflection "fixture" > "$TEST_ROOT/forced.log" 2>&1 \
  || { echo "FAIL: forced close refused a waiting card with nothing to commit" >&2; cat "$TEST_ROOT/forced.log" >&2; exit 1; }
[ ! -e "$FORCED_WORKTREE" ] && [ -f "$CASE_SEM.closed" ] \
  || { echo "FAIL: forced-waiting case did not close and remove the isolated worktree" >&2; exit 1; }
grep -q "^${REPO}	autocommit=1	retire-abandoned quick-close-forced-waiting --closed-session forced-waiting-session --actor session-guard " "$RUNNER_LOG" \
  || { echo "FAIL: the accepted run of a removed copy was not retired against its receipt" >&2; cat "$RUNNER_LOG" >&2; exit 1; }
if grep -q '	cancel quick-close-forced-waiting$' "$RUNNER_LOG"; then
  echo "FAIL: close still looks for the accepted card in the canonical folder" >&2; exit 1
fi
echo "PASS: forced close retires the accepted waiting run of the removed copy"

# The runner writes each cancelled card as it goes: if it dies (timeout, error)
# after a write, it reports nothing, and a retry no longer sees the card as
# parked. Close must still find the card it cancelled on disk and archive it.
prepare_isolated_session cancel-died cancel-died-session
DIED_WORKTREE="$CASE_WORKTREE"
DIED_CARD="RUN-quick-close-cancel-died-1.md"
cat > "$DIED_WORKTREE/inbox/agent/tasks/$DIED_CARD" <<'EOF'
---
process_id: quick-close
run_id: quick-close-cancel-died-1
requested_slug: cancel-died
status: waiting
current_step: verify-r23
owner_session_id: cancel-died-session
---
EOF
IWE_TEST_RUNNER_DIE_AFTER_CANCEL=1 /bin/bash "$GUARD" close --wp WP-484 --slug cancel-died --agent fixture >/dev/null 2>&1 \
  || { echo "FAIL: a runner that died after cancelling left close refusing the copy" >&2; exit 1; }
DIED_ARCHIVE="$TEST_ROOT/.iwe-runtime/archived-run-cards/${DIED_WORKTREE##*/}"
[ ! -e "$DIED_WORKTREE" ] && grep -q '^status: cancelled$' "$DIED_ARCHIVE/$DIED_CARD" 2>/dev/null \
  || { echo "FAIL: the card cancelled by a runner that died was not archived" >&2; exit 1; }
echo "PASS: close archives a card cancelled by a runner that died before reporting"

# The archive is best-effort: when its folder cannot be created, close still
# succeeds and removes the isolated worktree.
prepare_isolated_session archive-unavailable archive-unavailable-session
UNAVAILABLE_SEM="$CASE_SEM"
UNAVAILABLE_WORKTREE="$CASE_WORKTREE"
printf '%s\n' blocker > "$TEST_ROOT/.iwe-runtime/archived-run-cards/${UNAVAILABLE_WORKTREE##*/}"
/bin/bash "$GUARD" close --wp WP-484 --slug archive-unavailable --agent fixture >/dev/null 2>&1 \
  || { echo "FAIL: an unavailable run-card archive made close fail" >&2; exit 1; }
[ ! -e "$UNAVAILABLE_SEM" ] && [ -f "$UNAVAILABLE_SEM.closed" ] && [ ! -e "$UNAVAILABLE_WORKTREE" ] \
  || { echo "FAIL: an unavailable run-card archive changed the close outcome" >&2; exit 1; }
echo "PASS: an unavailable run-card archive never blocks close"

# isolate-push failure is non-terminal and preserves every live projection.
prepare_isolated_session push-failure push-failure-session
PUSH_FAIL_SEM="$CASE_SEM"
PUSH_FAIL_WORKTREE="$CASE_WORKTREE"
IDLE_BEFORE=$(idle_count)
if IWE_TEST_ISOLATE_PUSH_FAIL=1 /bin/bash "$GUARD" close \
   --wp WP-484 --slug push-failure --agent fixture >/dev/null 2>&1; then
  echo "FAIL: injected isolate-push failure reported close success" >&2
  exit 1
fi
assert_failed_close_preserved_projections "$PUSH_FAIL_SEM" "$PUSH_FAIL_WORKTREE" "$IDLE_BEFORE"

# Even after a successful push, a dirty worktree makes cleanup fail; `.open`
# remains the authority and close does not advertise terminal state.
prepare_isolated_session cleanup-failure cleanup-failure-session
CLEANUP_FAIL_SEM="$CASE_SEM"
CLEANUP_FAIL_WORKTREE="$CASE_WORKTREE"
printf '%s\n' fixture > "$CLEANUP_FAIL_WORKTREE/untracked-cleanup-blocker"
IDLE_BEFORE=$(idle_count)
if /bin/bash "$GUARD" close --wp WP-484 --slug cleanup-failure --agent fixture \
   >/dev/null 2>&1; then
  echo "FAIL: worktree cleanup failure reported close success" >&2
  exit 1
fi
assert_failed_close_preserved_projections "$CLEANUP_FAIL_SEM" "$CLEANUP_FAIL_WORKTREE" "$IDLE_BEFORE"

# A best-effort ledger publisher may detach a long-lived child.  Renew must
# release FD196 before invoking it; otherwise that child inherits the same
# flock open-description and an immediate exact-session mutator cannot acquire
# the lock even though renew itself has exited.
DETACH_MARKER="$TEST_ROOT/detached-ledger.pid"
IWE_TEST_DETACH_LEDGER=1 IWE_TEST_DETACH_MARKER="$DETACH_MARKER" \
  /bin/bash "$GUARD" renew --agent fixture --session-id cleanup-failure-session \
  --foreign --reason detached-ledger-fixture >/dev/null
DETACHED_LEDGER_PID=$(cat "$DETACH_MARKER")
kill -0 "$DETACHED_LEDGER_PID" 2>/dev/null \
  || { echo "FAIL: detached-ledger fixture did not leave a live child" >&2; exit 1; }
(cd "$CLEANUP_FAIL_WORKTREE" && IWE_SESSION_TRANSITION_WAIT_SEC=0 \
  /bin/bash "$GUARD" note-file untracked-cleanup-blocker --agent fixture \
  --session-id cleanup-failure-session >/dev/null) \
  || { echo "FAIL: detached ledger child inherited and prolonged FD196" >&2; exit 1; }

# An unrelated destination must never be overwritten by the terminal move.
prepare_isolated_session foreign-destination foreign-destination-session
FOREIGN_SEM="$CASE_SEM"
FOREIGN_WORKTREE="$CASE_WORKTREE"
printf '%s\n' foreign-receipt > "$FOREIGN_SEM.closed"
IDLE_BEFORE=$(idle_count)
if /bin/bash "$GUARD" close --wp WP-484 --slug foreign-destination --agent fixture \
   >/dev/null 2>&1; then
  echo "FAIL: unrelated .closed destination reported close success" >&2
  exit 1
fi
[ -f "$FOREIGN_SEM" ] && [ -d "$FOREIGN_WORKTREE" ] \
  || { echo "FAIL: foreign destination failure removed .open/worktree" >&2; exit 1; }
[ -f "$FOREIGN_SEM.lease" ] && [ -f "$TEST_ROOT/.iwe-runtime/sessions/current-fixture.ptr" ] \
  || { echo "FAIL: foreign destination failure removed live projections" >&2; exit 1; }
[ "$(idle_count)" = "$IDLE_BEFORE" ] \
  || { echo "FAIL: foreign destination failure reported idle" >&2; exit 1; }
[ "$(cat "$FOREIGN_SEM.closed")" = foreign-receipt ] || { echo "FAIL: unrelated .closed receipt was overwritten" >&2; exit 1; }

# Crash after the worktree was removed must be retryable from the durable
# PUBLISHED receipt.  The first call is non-terminal and preserves every live
# projection; the retry records CLEANED and completes the exact link/unlink.
prepare_isolated_session post-cleanup-retry post-cleanup-retry-session
BOUNDARY_SEM="$CASE_SEM"
BOUNDARY_WORKTREE="$CASE_WORKTREE"
IDLE_BEFORE=$(idle_count)
if IWE_SESSION_GUARD_FAULT_POINT=after-worktree-remove /bin/bash "$GUARD" close \
   --wp WP-484 --slug post-cleanup-retry --agent fixture >/dev/null 2>&1; then
  echo "FAIL: injected post-cleanup crash reported close success" >&2
  exit 1
fi
[ -f "$BOUNDARY_SEM" ] && [ ! -e "$BOUNDARY_SEM.closed" ] \
  || { echo "FAIL: post-cleanup fault removed .open or created .closed" >&2; exit 1; }
[ ! -e "$BOUNDARY_WORKTREE" ] || { echo "FAIL: boundary fixture did not reach successful cleanup" >&2; exit 1; }
[ -f "$BOUNDARY_SEM.lease" ] && [ -f "$TEST_ROOT/.iwe-runtime/sessions/current-fixture.ptr" ] \
  || { echo "FAIL: post-cleanup fault removed projections" >&2; exit 1; }
[ "$(idle_count)" = "$IDLE_BEFORE" ] || { echo "FAIL: post-cleanup fault reported idle" >&2; exit 1; }
grep -q '^close_publish_proof: isolate-push-exit0/v1$' "$BOUNDARY_SEM" \
  || { echo "FAIL: post-cleanup fault lacks durable PUBLISHED receipt" >&2; exit 1; }
/bin/bash "$GUARD" close --wp WP-484 --slug post-cleanup-retry --agent fixture >/dev/null
[ ! -e "$BOUNDARY_SEM" ] && [ -f "$BOUNDARY_SEM.closed" ] \
  || { echo "FAIL: retry did not complete terminal transition from PUBLISHED" >&2; exit 1; }
grep -q '^close_cleanup_proof: worktree-absent/v1$' "$BOUNDARY_SEM.closed" \
  || { echo "FAIL: retry did not persist CLEANED proof" >&2; exit 1; }

prepare_machine_session() {  # <session UUID> <slug> <close-path>
  local machine_session="$1" machine_slug="$2" machine_close_path="$3" output
  unset CLAUDE_CODE_SESSION_ID
  output=$(cd "$REPO" && IWE_SESSION_ID="$machine_session" /bin/bash "$GUARD" open \
    --wp WP-539 --task fixture --slug "$machine_slug" --agent night-cycle \
    --isolate --force --owner-pid "$$" --close-path "$machine_close_path")
  MACHINE_WORKTREE=$(printf '%s\n' "$output" | grep -o '"worktree_path": "[^"]*"' | cut -d'"' -f4)
  MACHINE_SEM="$TEST_ROOT/.iwe-runtime/sessions/night-cycle-$machine_session.open"
  [ -d "$MACHINE_WORKTREE" ] && [ -f "$MACHINE_SEM" ] \
    || { echo "FAIL: machine fixture setup failed for $machine_slug" >&2; exit 1; }
}

# Only the explicit machine-publish-only schema may bypass the mutable ORZ
# dependency.  The guard itself produces PREPARED/PUBLISHED/CLEANED and removes
# the worktree before terminal state.
MACHINE_SID=$(python3 -c 'import uuid; print(uuid.uuid4())')
prepare_machine_session "$MACHINE_SID" machine-success machine-publish-only
printf '%s\n' machine > "$MACHINE_WORKTREE/machine-owned.txt"
git -C "$MACHINE_WORKTREE" add machine-owned.txt
git -C "$MACHINE_WORKTREE" commit -qm "machine-owned change"
MACHINE_LEDGER_LOG="$TEST_ROOT/machine-ledger-calls.tsv"
: > "$MACHINE_LEDGER_LOG"
IWE_TEST_LEDGER_LOG="$MACHINE_LEDGER_LOG" \
  /bin/bash "$GUARD" machine-close --agent night-cycle --session-id "$MACHINE_SID" >/dev/null
[ ! -e "$MACHINE_SEM" ] && [ -f "$MACHINE_SEM.closed" ] && [ ! -e "$MACHINE_WORKTREE" ] \
  || { echo "FAIL: machine-close did not publish, clean and terminate exact session" >&2; exit 1; }
# WP-484 F313: Day Open counts a night run without session_closed as stuck.
MACHINE_CLOSED_EVENTS=$(awk -F'\t' -v sid="$MACHINE_SID" \
  '$3 == "session_closed" && index($4, "\"session_id\": \"" sid "\"") && index($4, "\"close_channel\": \"machine-publish-only\"")' \
  "$MACHINE_LEDGER_LOG" | wc -l | tr -d ' ')
[ "$MACHINE_CLOSED_EVENTS" = 1 ] \
  || { echo "FAIL: machine-close wrote $MACHINE_CLOSED_EVENTS session_closed events for its session, expected 1" >&2; cat "$MACHINE_LEDGER_LOG" >&2; exit 1; }
grep -q '^close_delivery_version: isolate-push/v2$' "$MACHINE_SEM.closed" \
  && grep -q '^close_publish_proof: isolate-push-exit0/v1$' "$MACHINE_SEM.closed" \
  && grep -q '^close_cleanup_proof: worktree-absent/v1$' "$MACHINE_SEM.closed" \
  || { echo "FAIL: machine-close terminal receipt lacks durable delivery stages" >&2; exit 1; }
[ ! -e "$TEST_ROOT/.iwe-runtime/sessions/current-night-cycle.ptr" ] \
  || { echo "FAIL: machine-close left its exact current pointer" >&2; exit 1; }

# PREPARED binds the destination identity.  A retry after origin changes may
# neither publish to the replacement remote nor consume the original receipt.
REMOTE_BOUND_SID=$(python3 -c 'import uuid; print(uuid.uuid4())')
prepare_machine_session "$REMOTE_BOUND_SID" machine-remote-bound machine-publish-only
REMOTE_BOUND_SEM="$MACHINE_SEM"
REMOTE_BOUND_WORKTREE="$MACHINE_WORKTREE"
printf '%s\n' remote-bound > "$REMOTE_BOUND_WORKTREE/remote-bound.txt"
git -C "$REMOTE_BOUND_WORKTREE" add remote-bound.txt
git -C "$REMOTE_BOUND_WORKTREE" commit -qm "remote-bound change"
set +e
IWE_SESSION_GUARD_FAULT_POINT=after-prepared /bin/bash "$GUARD" machine-close \
  --agent night-cycle --session-id "$REMOTE_BOUND_SID" >/dev/null 2>&1
REMOTE_PREPARE_RC=$?
set -e
[ "$REMOTE_PREPARE_RC" -eq 99 ] || { echo "FAIL: remote-bound fixture did not stop after PREPARED" >&2; exit 1; }
PREPARED_SNAPSHOT="$TEST_ROOT/prepared-claims.snapshot"
cp "$REMOTE_BOUND_SEM" "$PREPARED_SNAPSHOT"
REMOTE_BOUND_HEAD=$(git -C "$REMOTE_BOUND_WORKTREE" rev-parse HEAD)
if /bin/bash "$GUARD" note-commit "$REMOTE_BOUND_HEAD" --repo DS-strategy \
   --agent night-cycle --session-id "$REMOTE_BOUND_SID" >/dev/null 2>&1; then
  echo "FAIL: note-commit extended frozen PREPARED claims" >&2
  exit 1
fi
cmp -s "$REMOTE_BOUND_SEM" "$PREPARED_SNAPSHOT" \
  || { echo "FAIL: refused note-commit mutated PREPARED" >&2; exit 1; }
if /bin/bash "$GUARD" note-file extra.txt --agent night-cycle \
   --session-id "$REMOTE_BOUND_SID" >/dev/null 2>&1; then
  echo "FAIL: note-file extended frozen PREPARED scope" >&2
  exit 1
fi
cmp -s "$REMOTE_BOUND_SEM" "$PREPARED_SNAPSHOT" \
  || { echo "FAIL: refused note-file mutated PREPARED" >&2; exit 1; }
# Deliberate corruption of a disposable fixture, never a live semaphore.
printf 'commit: DS-strategy %s\n' "$REMOTE_BOUND_HEAD" >> "$REMOTE_BOUND_SEM"
if /bin/bash "$GUARD" machine-close --agent night-cycle --session-id "$REMOTE_BOUND_SID" \
   >/dev/null 2>&1; then
  echo "FAIL: PREPARED retry accepted a changed claim snapshot" >&2
  exit 1
fi
[ -f "$REMOTE_BOUND_SEM" ] && [ ! -e "$REMOTE_BOUND_SEM.closed" ] && [ -d "$REMOTE_BOUND_WORKTREE" ] \
  || { echo "FAIL: claim tampering consumed PREPARED/worktree" >&2; exit 1; }
cp "$PREPARED_SNAPSHOT" "$REMOTE_BOUND_SEM"
REPLACEMENT_ORIGIN="$TEST_ROOT/replacement-origin.git"
git init -q --bare -b main "$REPLACEMENT_ORIGIN"
git -C "$REPO" remote set-url origin "$REPLACEMENT_ORIGIN"
if /bin/bash "$GUARD" machine-close --agent night-cycle --session-id "$REMOTE_BOUND_SID" \
   >/dev/null 2>&1; then
  echo "FAIL: PREPARED retry accepted a replacement destination remote" >&2
  exit 1
fi
[ -f "$REMOTE_BOUND_SEM" ] && [ -d "$REMOTE_BOUND_WORKTREE" ] \
  || { echo "FAIL: destination mismatch consumed PREPARED/worktree" >&2; exit 1; }
git --git-dir="$REPLACEMENT_ORIGIN" show-ref --verify refs/heads/main >/dev/null 2>&1 \
  && { echo "FAIL: destination mismatch published into replacement origin" >&2; exit 1; }
git -C "$REPO" remote set-url origin "$ORIGIN"
/bin/bash "$GUARD" machine-close --agent night-cycle --session-id "$REMOTE_BOUND_SID" >/dev/null

# isolate-push exit 0 is not sufficient delivery proof.  If a retry helper
# returns success without publishing the PREPARED source set, PUBLISHED and
# cleanup remain forbidden until fresh origin proves every source commit.
SOURCE_PROOF_SID=$(python3 -c 'import uuid; print(uuid.uuid4())')
prepare_machine_session "$SOURCE_PROOF_SID" machine-source-proof machine-publish-only
SOURCE_PROOF_SEM="$MACHINE_SEM"
SOURCE_PROOF_WORKTREE="$MACHINE_WORKTREE"
printf '%s\n' source-proof > "$SOURCE_PROOF_WORKTREE/source-proof.txt"
git -C "$SOURCE_PROOF_WORKTREE" add source-proof.txt
git -C "$SOURCE_PROOF_WORKTREE" commit -qm "source proof change"
set +e
IWE_SESSION_GUARD_FAULT_POINT=after-prepared /bin/bash "$GUARD" machine-close \
  --agent night-cycle --session-id "$SOURCE_PROOF_SID" >/dev/null 2>&1
SOURCE_PREPARE_RC=$?
set -e
[ "$SOURCE_PREPARE_RC" -eq 99 ] || { echo "FAIL: source-proof fixture did not stop after PREPARED" >&2; exit 1; }
if IWE_TEST_ISOLATE_PUSH_NOOP=1 /bin/bash "$GUARD" machine-close \
   --agent night-cycle --session-id "$SOURCE_PROOF_SID" >/dev/null 2>&1; then
  echo "FAIL: helper exit 0 replaced fresh PREPARED source-set proof" >&2
  exit 1
fi
[ -f "$SOURCE_PROOF_SEM" ] && [ -d "$SOURCE_PROOF_WORKTREE" ] \
  || { echo "FAIL: missing source proof consumed PREPARED/worktree" >&2; exit 1; }
grep -q '^close_publish_proof: ' "$SOURCE_PROOF_SEM" \
  && { echo "FAIL: missing source proof recorded PUBLISHED" >&2; exit 1; }
/bin/bash "$GUARD" machine-close --agent night-cycle --session-id "$SOURCE_PROOF_SID" >/dev/null

# An empty PREPARED source set means the exact source HEAD is already on the
# bound remote.  It must never invoke moving isolate-push on retry.
EMPTY_SET_SID=$(python3 -c 'import uuid; print(uuid.uuid4())')
prepare_machine_session "$EMPTY_SET_SID" machine-empty-set machine-publish-only
EMPTY_SET_SEM="$MACHINE_SEM"
set +e
IWE_SESSION_GUARD_FAULT_POINT=after-prepared /bin/bash "$GUARD" machine-close \
  --agent night-cycle --session-id "$EMPTY_SET_SID" >/dev/null 2>&1
EMPTY_PREPARE_RC=$?
set -e
[ "$EMPTY_PREPARE_RC" -eq 99 ] || { echo "FAIL: empty-set fixture did not stop after PREPARED" >&2; exit 1; }
grep -q '^close_delivery_source_commits: \[\]$' "$EMPTY_SET_SEM" \
  || { echo "FAIL: empty-set fixture recorded a non-empty source set" >&2; exit 1; }
IWE_TEST_ISOLATE_PUSH_FAIL=1 /bin/bash "$GUARD" machine-close \
  --agent night-cycle --session-id "$EMPTY_SET_SID" >/dev/null
[ ! -e "$EMPTY_SET_SEM" ] && [ -f "$EMPTY_SET_SEM.closed" ] \
  || { echo "FAIL: empty PREPARED set did not finish without moving isolate-push" >&2; exit 1; }

# A crash after the durable no-clobber terminal link may be retried.  Projection
# cleanup is exact compare-and-swap and must preserve a newer generation's
# pointer written after that terminal boundary.
POINTER_CAS_SID=$(python3 -c 'import uuid; print(uuid.uuid4())')
prepare_machine_session "$POINTER_CAS_SID" machine-pointer-cas machine-publish-only
POINTER_CAS_SEM="$MACHINE_SEM"
printf '%s\n' pointer-cas > "$MACHINE_WORKTREE/pointer-cas.txt"
git -C "$MACHINE_WORKTREE" add pointer-cas.txt
git -C "$MACHINE_WORKTREE" commit -qm "pointer CAS change"
if IWE_SESSION_GUARD_FAULT_POINT=after-terminal-link /bin/bash "$GUARD" machine-close \
   --agent night-cycle --session-id "$POINTER_CAS_SID" >/dev/null 2>&1; then
  echo "FAIL: terminal-link fault reported machine-close success" >&2
  exit 1
fi
[ -f "$POINTER_CAS_SEM" ] && [ -f "$POINTER_CAS_SEM.closed" ] \
  && [ "$POINTER_CAS_SEM" -ef "$POINTER_CAS_SEM.closed" ] \
  || { echo "FAIL: terminal-link fault did not retain exact two-name inode" >&2; exit 1; }
NEW_POINTER_TARGET="$TEST_ROOT/.iwe-runtime/sessions/night-cycle-new-generation.open"
printf '%s\n' "$NEW_POINTER_TARGET" > "$TEST_ROOT/.iwe-runtime/sessions/current-night-cycle.ptr"
/bin/bash "$GUARD" machine-close --agent night-cycle --session-id "$POINTER_CAS_SID" >/dev/null
[ ! -e "$POINTER_CAS_SEM" ] && [ -f "$POINTER_CAS_SEM.closed" ] \
  || { echo "FAIL: terminal-link retry did not finish exact unlink" >&2; exit 1; }
[ "$(cat "$TEST_ROOT/.iwe-runtime/sessions/current-night-cycle.ptr")" = "$NEW_POINTER_TARGET" ] \
  || { echo "FAIL: machine-close projection cleanup removed a newer pointer" >&2; exit 1; }
rm -f "$TEST_ROOT/.iwe-runtime/sessions/current-night-cycle.ptr"

# A legacy publish-only semaphore is not machine authority. `open` refuses
# publish-only since WP-561 F61 (1B), so the pre-ban semaphore is written by hand.
LEGACY_MACHINE_SID=$(python3 -c 'import uuid; print(uuid.uuid4())')
prepare_machine_session "$LEGACY_MACHINE_SID" machine-spoof machine-publish-only
sed -i.bak 's/^close_path: machine-publish-only$/close_path: publish-only/' "$MACHINE_SEM" && rm -f "$MACHINE_SEM.bak"
grep -qx 'close_path: publish-only' "$MACHINE_SEM" \
  || { echo "FAIL: legacy machine spoof fixture setup" >&2; exit 1; }
if /bin/bash "$GUARD" machine-close --agent night-cycle --session-id "$LEGACY_MACHINE_SID" \
   >/dev/null 2>&1; then
  echo "FAIL: machine-close accepted a legacy publish-only semaphore" >&2
  exit 1
fi
[ -f "$MACHINE_SEM" ] && [ -d "$MACHINE_WORKTREE" ] \
  || { echo "FAIL: rejected machine spoof mutated live state" >&2; exit 1; }

# Initial machine close may not bless an externally removed worktree.
ABSENT_MACHINE_SID=$(python3 -c 'import uuid; print(uuid.uuid4())')
prepare_machine_session "$ABSENT_MACHINE_SID" machine-absent machine-publish-only
git -C "$REPO" worktree remove --force "$MACHINE_WORKTREE"
if /bin/bash "$GUARD" machine-close --agent night-cycle --session-id "$ABSENT_MACHINE_SID" \
   >/dev/null 2>&1; then
  echo "FAIL: initial machine-close accepted an externally removed worktree" >&2
  exit 1
fi
[ -f "$MACHINE_SEM" ] && [ ! -e "$MACHINE_SEM.closed" ] \
  || { echo "FAIL: absent-worktree rejection removed the operational barrier" >&2; exit 1; }

# Once PREPARED/PUBLISHED is durable, retry is monotonic and no longer depends
# on the original wrapper PID being alive.
RETRY_MACHINE_SID=$(python3 -c 'import uuid; print(uuid.uuid4())')
IWE_ROOT="$TEST_ROOT" IWE_GOVERNANCE_REPO=DS-strategy IWE_SESSIONS_ROOT="$SESSIONS_REPO" \
  /bin/bash -c '
set -euo pipefail
repo=$1
guard=$2
session=$3
worktree=$4
cd "$repo"
IWE_SESSION_ID=$session /bin/bash "$guard" open --wp WP-539 --task fixture \
  --slug machine-dead-owner --agent night-cycle --isolate --force --owner-pid "$$" \
  --close-path machine-publish-only >/dev/null
printf "%s\n" retry > "$worktree/retry-owned.txt"
git -C "$worktree" add retry-owned.txt
git -C "$worktree" commit -qm "machine retry change"
set +e
IWE_SESSION_GUARD_FAULT_POINT=after-published /bin/bash "$guard" machine-close \
  --agent night-cycle --session-id "$session" >/dev/null 2>&1
rc=$?
set -e
[ "$rc" -eq 99 ]
' _ "$REPO" "$GUARD" "$RETRY_MACHINE_SID" \
  "$TEST_ROOT/.iwe-runtime/isolated-worktrees/night-cycle-$RETRY_MACHINE_SID"
RETRY_MACHINE_SEM="$TEST_ROOT/.iwe-runtime/sessions/night-cycle-$RETRY_MACHINE_SID.open"
grep -q '^close_publish_proof: isolate-push-exit0/v1$' "$RETRY_MACHINE_SEM" \
  || { echo "FAIL: machine fault did not preserve PUBLISHED stage" >&2; exit 1; }
/bin/bash "$GUARD" machine-close --agent night-cycle --session-id "$RETRY_MACHINE_SID" >/dev/null
[ ! -e "$RETRY_MACHINE_SEM" ] && [ -f "$RETRY_MACHINE_SEM.closed" ] \
  || { echo "FAIL: dead-owner retry did not complete exact staged transition" >&2; exit 1; }

# isolate-push commits through the repository's normal pre-commit hook.  Once
# PREPARED is durable the source semaphore is intentionally no longer ACTIVE,
# so the hook gets a narrowly reconstructed authority: exact attempt passport,
# exact prepared commit/index tree and exact literal scope, all from an inode+
# hash snapshot that is rechecked after the decision.  A filename containing
# pathspec magic exercises the literal lookup; an extra staged path must not be
# admitted by that scope or by the prepared receipt.
HOOK_MACHINE_SID=$(python3 -c 'import uuid; print(uuid.uuid4())')
prepare_machine_session "$HOOK_MACHINE_SID" machine-recursive-hook machine-publish-only
printf '%s\n' literal > "$MACHINE_WORKTREE/a*"
(cd "$MACHINE_WORKTREE" && /bin/bash "$GUARD" note-file 'a*' \
  --agent night-cycle --session-id "$HOOK_MACHINE_SID" >/dev/null)
git -C "$MACHINE_WORKTREE" add -- 'a*'
git -C "$MACHINE_WORKTREE" commit -qm "machine recursive hook change"
HOOK_SOURCE_COMMIT=$(git -C "$MACHINE_WORKTREE" rev-parse HEAD)
set +e
IWE_SESSION_GUARD_FAULT_POINT=after-prepared /bin/bash "$GUARD" machine-close \
  --agent night-cycle --session-id "$HOOK_MACHINE_SID" >/dev/null 2>&1
HOOK_PREPARE_RC=$?
set -e
[ "$HOOK_PREPARE_RC" -eq 99 ] \
  || { echo "FAIL: recursive-hook fixture did not stop at durable PREPARED" >&2; exit 1; }

HOOK_ATTEMPT_ID="attempt-1-4242-deadbeef"
HOOK_TEMP_STORE="$TEST_ROOT/.iwe-runtime/isolated-worktrees/.isolate-push-tmp"
HOOK_TEMP_WORKTREE="$HOOK_TEMP_STORE/$HOOK_ATTEMPT_ID"
HOOK_REGISTRY="$TEST_ROOT/.iwe-runtime/isolate-push-attempts"
mkdir -p "$HOOK_TEMP_STORE" "$HOOK_REGISTRY"
git -C "$REPO" worktree add --detach "$HOOK_TEMP_WORKTREE" refs/remotes/origin/main -q
git -C "$HOOK_TEMP_WORKTREE" cherry-pick --no-commit "$HOOK_SOURCE_COMMIT"
HOOK_CHERRY_PICK_HEAD=$(git -C "$HOOK_TEMP_WORKTREE" rev-parse --git-path CHERRY_PICK_HEAD)
printf '%s\n' "$HOOK_SOURCE_COMMIT" > "$HOOK_CHERRY_PICK_HEAD"
python3 - "$HOOK_REGISTRY/$HOOK_ATTEMPT_ID.json" "$HOOK_ATTEMPT_ID" \
  "$MACHINE_WORKTREE" "$HOOK_TEMP_WORKTREE" "$HOOK_SOURCE_COMMIT" <<'PY'
import json
import sys

path, attempt, source, worktree, commit = sys.argv[1:]
with open(path, "w", encoding="utf-8") as target:
    json.dump({
        "attempt_id": attempt,
        "owner": "isolate-push",
        "source_commits": [commit],
        "source_worktree": source,
        "status": "active",
        "target_branch": "main",
        "worktree_path": worktree,
    }, target)
PY
HOOK_OUTPUT=$(cd "$HOOK_TEMP_WORKTREE" && /bin/bash "$GUARD" pre-commit-check)
printf '%s\n' "$HOOK_OUTPUT" | grep -q 'exact PREPARED isolate-push commit подтверждён' \
  || { echo "FAIL: exact PREPARED recursive pre-commit was not authorized" >&2; exit 1; }

printf '%s\n' foreign > "$HOOK_TEMP_WORKTREE/abc"
git -C "$HOOK_TEMP_WORKTREE" add -- abc
if (cd "$HOOK_TEMP_WORKTREE" && /bin/bash "$GUARD" pre-commit-check >/dev/null 2>&1); then
  echo "FAIL: PREPARED recursive pre-commit accepted an extra staged path" >&2
  exit 1
fi
git -C "$REPO" worktree remove --force "$HOOK_TEMP_WORKTREE"
/bin/bash "$GUARD" machine-close --agent night-cycle --session-id "$HOOK_MACHINE_SID" >/dev/null
[ ! -e "$MACHINE_SEM" ] && [ -f "$MACHINE_SEM.closed" ] \
  || { echo "FAIL: recursive-hook machine session did not finish after PREPARED test" >&2; exit 1; }

echo "PASS: machine-close is exact, proof-staged, spoof-safe and crash-retryable"
echo "PASS: PREPARED isolate-push pre-commit authority is snapshot-bound and literal"

echo "PASS: session-guard close resolves the isolated worktree from the semaphore, not from dirname(orz_sessions_dir)"

# A published PREPARED result can retain foreign edits in the same files.
# Accept only clean three-way absorption into the pinned current remote tree,
# bound to the complete frozen source range; historical patch equality is not
# enough. Fixtures also prove that an early whole-set check skips obsolete
# replay while failed proof still reaches the original exact-commit publisher.
python3 - "$GUARD" "$TEST_ROOT" <<'PY'
from pathlib import Path
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest

GUARD_SOURCE = Path(sys.argv[1]).read_text()
FIXTURE_ROOT = Path(sys.argv[2]).resolve()
REAL_GIT = shutil.which('git')


def extract(name):
    start = GUARD_SOURCE.index(name + '() {')
    end = GUARD_SOURCE.index('\n}\n', start) + 3
    return GUARD_SOURCE[start:end]


def git(repo, *args):
    return subprocess.check_output([REAL_GIT, '-C', str(repo), *args],
                                   text=True, stderr=subprocess.PIPE).strip()


def commit(repo, text, message):
    (repo / 'result.txt').write_text(text)
    git(repo, 'add', '--', 'result.txt')
    git(repo, 'commit', '-qm', message)
    return git(repo, 'rev-parse', 'HEAD')


class PreparedAbsorption(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='prepared-proof-fixture-', dir=FIXTURE_ROOT)
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.repo = self.root / 'source'
        self.repo.mkdir()
        git(self.repo, 'init', '-q', '-b', 'main')
        git(self.repo, 'config', 'user.name', 'Fixture')
        git(self.repo, 'config', 'user.email', 'fixture@example.invalid')
        git(self.repo, 'config', 'core.hooksPath', '/dev/null')
        git(self.repo, 'config', 'commit.gpgsign', 'false')
        self.base_text = ''.join(f'line {n}\n' for n in range(30))
        self.base = commit(self.repo, self.base_text, 'base')
        git(self.repo, 'checkout', '-qb', 'source')
        self.own_text = self.base_text.replace('line 2\n', 'owned change\n')
        self.head = commit(self.repo, self.own_text, 'own work')
        git(self.repo, 'checkout', '-q', 'main')
        self.remote_text = self.own_text.replace('line 25\n', 'foreign change\n')
        self.remote = commit(self.repo, self.remote_text, 'published own and foreign work')
        git(self.repo, 'checkout', '-q', 'source')
        git(self.repo, 'update-ref', 'refs/remotes/origin/main', self.remote)
        self.sem = self.root / 'prepared.open'
        self.write_sem()
        self.helper = self.root / 'proof.sh'
        self.helper.write_text('\n'.join(extract(name) for name in (
            '_unique_record_field', '_prepared_source_set_has_publish_proof', '_publish_prepared_source'
        )) + '\n"$@"\n')
        self.env = {**os.environ, 'GIT_OPTIONAL_LOCKS': '0'}
        self.env.pop('IWE_SESSION_GUARD_ANCHORED_FALLBACK', None)

    def write_sem(self, *, base=None, commits=None):
        self.sem.write_text('\n'.join([
            'close_delivery_source_base: ' + (base or self.base),
            'close_delivery_source_head: ' + self.head,
            'close_delivery_source_commits: ' + json.dumps([self.head] if commits is None else commits),
        ]) + '\n')

    def replace_remote(self, text):
        git(self.repo, 'checkout', '-q', 'main')
        self.remote = commit(self.repo, text, 'remote revision')
        git(self.repo, 'checkout', '-q', 'source')
        git(self.repo, 'update-ref', 'refs/remotes/origin/main', self.remote)

    def fault_wrapper(self, mode):
        # WP-484 (21.09): the fault is injected into `git rev-list`, the command EVERY proof path runs
        # (the integrity check of the prepared set), not into `merge-tree`, which only the whole-tree
        # proof uses: a text-absorption proof reaches success without it, so a fault hooked there
        # never fired. The contract under test: the proof fails closed when the snapshot moves or a
        # step times out while it runs, whichever proof was chosen.
        commands = self.root / 'commands'
        commands.mkdir()
        wrapper = commands / 'git'
        wrapper.write_text("#!/usr/bin/env python3\n"
            "import os, sys, subprocess, time\nfrom pathlib import Path\n"
            "real = os.environ['FIXTURE_REAL_GIT']\n"
            "if 'rev-list' not in sys.argv[1:]:\n"
            "    os.execv(real, [real, *sys.argv[1:]])\n"
            "if os.environ['FIXTURE_FAULT'] == 'timeout': time.sleep(30)\n"
            "result = subprocess.run([real, *sys.argv[1:]], stdout=subprocess.PIPE, stderr=subprocess.PIPE)\n"
            "mode = os.environ['FIXTURE_FAULT']\n"
            "if mode == 'semaphore':\n"
            "    with Path(os.environ['FIXTURE_SEM']).open('a') as stream: stream.write('file: changed.txt\\n')\n"
            "elif mode in ('head', 'remote'):\n"
            "    ref = 'refs/heads/source' if mode == 'head' else 'refs/remotes/origin/main'\n"
            "    subprocess.run([real, '-C', os.environ['FIXTURE_REPO'], 'update-ref', ref, os.environ['FIXTURE_BASE']], check=True)\n"
            "sys.stdout.buffer.write(result.stdout)\nsys.stderr.buffer.write(result.stderr)\nsys.exit(result.returncode)\n")
        wrapper.chmod(0o755)
        self.env.update(PATH=str(commands) + os.pathsep + self.env['PATH'],
                        FIXTURE_REAL_GIT=REAL_GIT, FIXTURE_FAULT=mode,
                        FIXTURE_REPO=str(self.repo), FIXTURE_BASE=self.base, FIXTURE_SEM=str(self.sem))

    def invoke(self, function='_prepared_source_set_has_publish_proof', *extra):
        return subprocess.run(['bash', str(self.helper), function, str(self.sem), str(self.repo), *extra],
                              env=self.env, text=True, capture_output=True, timeout=35)

    def assert_proof(self, expected):
        before = self.sem.read_bytes()
        head = git(self.repo, 'rev-parse', 'HEAD')
        result = self.invoke()
        self.assertEqual(result.returncode == 0, expected, result.stderr)
        self.assertEqual(self.sem.read_bytes(), before)
        self.assertEqual(git(self.repo, 'rev-parse', 'HEAD'), head)

    def test_current_remote_absorbs_own_and_foreign_changes(self):
        self.assertNotEqual(git(self.repo, 'rev-parse', self.head + '^{tree}'),
                            git(self.repo, 'rev-parse', self.remote + '^{tree}'))
        self.assert_proof(True)

    def test_missing_own_change_fails(self):
        self.replace_remote(self.base_text.replace('line 25\n', 'foreign change\n'))
        self.assert_proof(False)

    def test_historically_published_then_reverted_change_fails(self):
        # The independent publication remains an ancestor of current remote,
        # but the current result no longer contains the prepared change.
        delivered = self.remote
        self.replace_remote(self.base_text.replace('line 25\n', 'foreign change\n'))
        git(self.repo, 'merge-base', '--is-ancestor', delivered, self.remote)
        self.assert_proof(False)

    def test_conflicting_current_remote_fails(self):
        self.replace_remote(self.base_text.replace('line 2\n', 'conflicting replacement\n'))
        self.assert_proof(False)

    def test_arbitrary_merge_base_cannot_erase_the_source_delta(self):
        self.write_sem(base=self.head)
        self.assert_proof(False)

    def test_incomplete_source_set_cannot_enable_absorption(self):
        first = self.head
        self.own_text = self.own_text.replace('line 7\n', 'second owned change\n')
        self.head = commit(self.repo, self.own_text, 'second own commit')
        self.replace_remote(self.own_text.replace('line 25\n', 'foreign change\n'))
        self.write_sem(commits=[first])
        self.assert_proof(False)

    def test_duplicate_source_commit_fails(self):
        self.write_sem(commits=[self.head, self.head])
        self.assert_proof(False)

    def test_invalid_source_base_fails(self):
        self.write_sem(base='not-a-commit')
        self.assert_proof(False)

    def test_changed_source_head_fails(self):
        git(self.repo, 'checkout', '-q', '--detach', self.base)
        self.assert_proof(False)

    def test_source_moves_during_the_proof_fails(self):
        self.fault_wrapper('head')
        self.assertNotEqual(self.invoke().returncode, 0)

    def test_semaphore_moves_during_the_proof_fails(self):
        self.fault_wrapper('semaphore')
        self.assertNotEqual(self.invoke().returncode, 0)

    def test_remote_moves_during_the_proof_fails(self):
        self.fault_wrapper('remote')
        self.assertNotEqual(self.invoke().returncode, 0)

    def test_absorption_timeout_fails_closed(self):
        self.fault_wrapper('timeout')
        started = time.monotonic()
        self.assertNotEqual(self.invoke().returncode, 0)
        self.assertLess(time.monotonic() - started, 20)

    def test_custom_merge_driver_is_not_executed(self):
        self.replace_remote(self.base_text.replace('line 2\n', 'conflicting replacement\n'))
        marker = self.root / 'driver-executed'
        (self.repo / '.git/info').mkdir(exist_ok=True)
        (self.repo / '.git/info/attributes').write_text('result.txt merge=unsafe\n')
        git(self.repo, 'config', 'merge.unsafe.driver', 'touch ' + str(marker))
        self.assert_proof(False)
        self.assertFalse(marker.exists())

    def local_origin(self):
        origin = self.root / 'origin.git'
        subprocess.run([REAL_GIT, 'init', '--bare', '-q', str(origin)], check=True)
        git(self.repo, 'remote', 'add', 'origin', str(origin))
        git(self.repo, 'push', '-q', 'origin', self.remote + ':refs/heads/main')

    def replay_stub(self):
        stub = self.root / 'replay.sh'
        stub.write_text('#!/usr/bin/env bash\nprintf "%s\\n" "$*" >> "' + str(self.root / 'replay-calls') + '"\nexit 42\n')
        stub.chmod(0o755)
        return str(stub)

    def test_fresh_whole_set_proof_skips_obsolete_replay(self):
        self.local_origin()
        # Ref initially stale: early success must follow the actual fetch.
        git(self.repo, 'update-ref', 'refs/remotes/origin/main', self.base)
        result = self.invoke('_publish_prepared_source', self.replay_stub())
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(git(self.repo, 'rev-parse', 'origin/main'), self.remote)
        self.assertFalse((self.root / 'replay-calls').exists())

    def test_unproved_set_keeps_existing_exact_replay_failure(self):
        self.replace_remote(self.base_text.replace('line 25\n', 'foreign change\n'))
        self.local_origin()
        result = self.invoke('_publish_prepared_source', self.replay_stub())
        self.assertEqual(result.returncode, 42, result.stderr)
        self.assertIn('--exact-commit ' + self.head, (self.root / 'replay-calls').read_text())


if __name__ == '__main__':
    unittest.main(argv=[sys.argv[0]], verbosity=2)
PY
