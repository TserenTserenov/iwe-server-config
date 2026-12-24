#!/usr/bin/env bash
# Regression (WP-561, 24.12): the editor restarts the claude process of a live
# conversation, its marks keep the dead launch-time pid, and the sweep sets them
# aside. The session-liveness.sh hook must correct the pid of every own mark
# through the guard, and nothing else may become the recorded owner.

set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
HOOK="$ROOT_DIR/.claude/hooks/session-liveness.sh"
TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/session-liveness.XXXXXX")
OWNER=""
cleanup() {
  if [ -n "$OWNER" ]; then kill "$OWNER" 2>/dev/null || true; fi
  rm -rf "$TEST_ROOT"
}
trap cleanup EXIT

SESSION_DIR="$TEST_ROOT/.iwe-runtime/sessions"
LOG="$TEST_ROOT/.iwe-runtime/logs/session-liveness.log"
mkdir -p "$TEST_ROOT/DS-strategy" "$SESSION_DIR" "$TEST_ROOT/bin"
git -C "$TEST_ROOT/DS-strategy" init -q
ln -s "$ROOT_DIR/scripts" "$TEST_ROOT/scripts"
printf '#!/usr/bin/env bash\nexit 0\n' > "$TEST_ROOT/bin/iwe-tg"
chmod +x "$TEST_ROOT/bin/iwe-tg"

export IWE_ROOT="$TEST_ROOT" IWE_GOVERNANCE_REPO=DS-strategy IWE_ZOMBIE_ESCALATE_SEC=1
export PATH="$TEST_ROOT/bin:$PATH"
unset CLAUDE_PID CLAUDE_PROJECT_DIR CLAUDE_CODE_SESSION_ID CODEX_THREAD_ID IWE_AGENT

fail() { echo "FAIL: $*" >&2; exit 1; }

DEAD_PID=99999999
kill -0 "$DEAD_PID" 2>/dev/null && fail "fixture dead PID unexpectedly exists: $DEAD_PID"

mark() {  # <agent> <id> <conversation> [host]
  {
    printf 'agent: %s\nwp: WP-561\nslug: %s\n' "$1" "$2"
    printf 'opened_at: 2000-01-01T00:00:00Z\ncreated_at: 2000-01-01T00:00:00Z\n'
    printf 'session_id: %s\nharness_session_id: %s\n' "$2" "$3"
    printf 'pid: %s\nhost: %s\n---\n' "$DEAD_PID" "${4:-$(uname -n)}"
  } > "$SESSION_DIR/$1-$2.open"
}
pid_of() { sed -n 's/^pid: //p' "$SESSION_DIR/$1.open"; }

# A process named "claude" that runs the hook as its child, then stays alive
# until its stdin closes: the shape of the real harness.
cp "$(command -v bash)" "$TEST_ROOT/bin/claude"
mkfifo "$TEST_ROOT/hold"
cat > "$TEST_ROOT/harness.sh" <<'EOF'
export CODEX_THREAD_ID=parent-codex  # inherited when claude runs under Codex
printf '{"session_id":"conv-own"}' | bash "$1" > "$2/hook.out" 2>&1
echo "$?" > "$2/hook.rc"
touch "$2/hook.done"
read -r _ < "$2/hold" || true
EOF

mark claude-code own-a conv-own
mark claude-code own-b conv-own
mark claude-code foreign conv-other
mark claude-code elsewhere conv-own other-host
mark kimi own-kimi conv-own

"$TEST_ROOT/bin/claude" "$TEST_ROOT/harness.sh" "$HOOK" "$TEST_ROOT" &
OWNER=$!
for _ in $(seq 1 300); do [ -e "$TEST_ROOT/hook.done" ] && break; sleep 0.1; done
[ -e "$TEST_ROOT/hook.done" ] || fail "the hook did not finish in 30s"

[ "$(cat "$TEST_ROOT/hook.rc")" = 0 ] || fail "the hook must never fail the event"
[ ! -s "$TEST_ROOT/hook.out" ] || fail "the hook printed into the conversation: $(cat "$TEST_ROOT/hook.out")"
[ "$(pid_of claude-code-own-a)" = "$OWNER" ] || fail "first own mark keeps a dead pid: $(cat "$LOG")"
[ "$(pid_of claude-code-own-b)" = "$OWNER" ] || fail "second own mark keeps a dead pid: $(cat "$LOG")"
for other in claude-code-foreign claude-code-elsewhere kimi-own-kimi; do
  [ "$(pid_of "$other")" = "$DEAD_PID" ] || fail "$other was touched"
done

# The sweep spares the refreshed marks and still takes a dead one.
bash "$ROOT_DIR/scripts/session-guard.sh" audit --cleanup-orphans --quarantine-dead-interactive \
  > "$TEST_ROOT/audit.out" 2>&1 || true
[ -f "$SESSION_DIR/claude-code-own-a.open" ] || fail "the sweep took a live conversation: $(cat "$TEST_ROOT/audit.out")"
[ -f "$SESSION_DIR/claude-code-own-b.open" ] || fail "the sweep took the second live mark"
[ -f "$SESSION_DIR/claude-code-foreign.open.orphaned-dead-interactive" ] \
  || fail "control: a dead owner must still be quarantined: $(cat "$TEST_ROOT/audit.out")"

echo > "$TEST_ROOT/hold"
wait "$OWNER"
OWNER=""

# An up-to-date pid costs no guard call: the mark stays byte-identical.
rm -f "$TEST_ROOT/hook.done"
"$TEST_ROOT/bin/claude" -c '
  sed "s/^pid: .*/pid: $$/" "$1" > "$1.new" && mv "$1.new" "$1"
  cp "$1" "$3/before"
  printf "{\"session_id\":\"conv-same\"}" | bash "$2"
  cmp -s "$1" "$3/before" && touch "$3/unchanged"
' _ "$(mark claude-code same conv-same; echo "$SESSION_DIR/claude-code-same.open")" "$HOOK" "$TEST_ROOT"
[ -e "$TEST_ROOT/unchanged" ] || fail "a mark with the current pid was rewritten"

# A claude process of another conversation beats this mark: never its owner.
beat_as() {  # <conversation> <mark id>
  CLAUDE_CODE_SESSION_ID="$1" "$TEST_ROOT/bin/claude" -c '
    bash "$1" heartbeat --agent claude-code --session-id "$2" --owner-pid "$$" > /dev/null || exit 1
    echo "$$"' _ "$ROOT_DIR/scripts/session-guard.sh" "$2"
}
mark claude-code steal conv-victim
beat_as conv-thief steal > /dev/null || fail "a foreign heartbeat must still be recorded"
[ "$(pid_of claude-code-steal)" = "$DEAD_PID" ] || fail "another conversation became the owner"
VICTIM=$(beat_as conv-victim steal)
[ "$(pid_of claude-code-steal)" = "$VICTIM" ] || fail "control: the own conversation must become the owner"

# agent-heartbeat.sh hands over its own shell pid: a heartbeat, never an owner.
mark claude-code shell-beat conv-beat
bash "$ROOT_DIR/scripts/session-guard.sh" heartbeat --agent claude-code \
  --session-id shell-beat --owner-pid "$$" > /dev/null || fail "a plain heartbeat must still work"
[ "$(pid_of claude-code-shell-beat)" = "$DEAD_PID" ] || fail "a non-claude process became the owner"
grep -q '^heartbeat_at: ' "$SESSION_DIR/claude-code-shell-beat.open" || fail "the heartbeat was not recorded"

echo "PASS: the hook refreshes every own mark on this host, the sweep spares them, others stay untouched"
