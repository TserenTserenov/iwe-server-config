#!/usr/bin/env bash
# WP-561 (24.12): `reclaim` gives a conversation back its own mark that the real
# sweep set aside, with a fresh lease and the current pid, and refuses every
# other mark without changing anything.

set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
GUARD="$ROOT_DIR/scripts/session-guard.sh"
TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/session-guard-reclaim.XXXXXX")
trap 'rm -rf "$TEST_ROOT"' EXIT
SESSION_DIR="$TEST_ROOT/.iwe-runtime/sessions"
REGISTRY="$TEST_ROOT/.iwe-runtime/zombie-semaphores.jsonl"
SUFFIX=orphaned-dead-interactive
mkdir -p "$TEST_ROOT/DS-strategy" "$SESSION_DIR" "$TEST_ROOT/bin"
git -C "$TEST_ROOT/DS-strategy" init -q
ln -s "$ROOT_DIR/scripts" "$TEST_ROOT/scripts"
ln -s . "$TEST_ROOT/same-root"
printf '#!/usr/bin/env bash\nexit 0\n' > "$TEST_ROOT/bin/iwe-tg"
chmod +x "$TEST_ROOT/bin/iwe-tg"

export IWE_ROOT="$TEST_ROOT" IWE_GOVERNANCE_REPO=DS-strategy IWE_ZOMBIE_ESCALATE_SEC=1
export DS_PUBLISH_DIGEST_DIR="$TEST_ROOT/digest" PATH="$TEST_ROOT/bin:$PATH"
unset CLAUDE_PID CLAUDE_PROJECT_DIR CLAUDE_CODE_SESSION_ID CODEX_THREAD_ID IWE_AGENT IWE_FROZEN_CANONICAL_PATH

fail() { echo "FAIL: $*" >&2; exit 1; }
DEAD_PID=99999999
kill -0 "$DEAD_PID" 2>/dev/null && fail "fixture dead PID unexpectedly exists: $DEAD_PID"

mark() {  # <id> <conversation> [wp] [opened_at] [copy]
  local copy="${5-$TEST_ROOT/copies/$1}"
  mkdir -p "$copy/.git"
  {
    printf -- '---\nagent: claude-code\nwp: %s\nslug: %s\n' "${3:-WP-561}" "$1"
    printf 'opened_at: %s\nsession_id: %s\n' "${4:-2000-01-01T00:00:00Z}" "$1"
    printf 'harness_session_id: %s\nisolated_worktree: %s\n' "$2" "$copy"
    printf 'pid: %s\nhost: %s\n---\nfile: claimed/%s.md\n' "$DEAD_PID" "$(uname -n)" "$1"
  } > "$SESSION_DIR/claude-code-$1.open"
}
sweep() {  # spells the root unlike reclaim does: through a symlink, with a double slash
  IWE_ROOT="$TEST_ROOT/same-root/" bash "$GUARD" audit --cleanup-orphans --quarantine-dead-interactive > "$TEST_ROOT/audit.out" 2>&1 || true
}
reclaim() {  # <conversation> [args...]
  local conversation="$1"; shift
  CLAUDE_CODE_SESSION_ID="$conversation" CLAUDE_PID="$$" bash "$GUARD" reclaim "$@" 2>&1
}
refused() {  # <label> <id> <expected text> <conversation> [args...]
  local label="$1" id="$2" expected="$3" out before; shift 3
  before=$(cat "$SESSION_DIR/claude-code-$id.open.$SUFFIX")
  if out=$(reclaim "$@"); then fail "$label: reclaimed: $out"; fi
  grep -qF "$expected" <<< "$out" || fail "$label: unexpected refusal: $out"
  [ "$(cat "$SESSION_DIR/claude-code-$id.open.$SUFFIX")" = "$before" ] || fail "$label: the set-aside mark changed"
}
rewrite_registry() {  # <python expression over event `e`>
  python3 - "$REGISTRY" "$1" <<'PY'
import json, sys
path, code = sys.argv[1:]
events = [json.loads(line) for line in open(path, encoding="utf-8")]
for e in events:
    exec(code)
open(path, "w", encoding="utf-8").write("".join(json.dumps(e) + "\n" for e in events))
PY
}

mark own conv-own
mark foreign conv-foreign
mark edited conv-edited
mark old conv-old
mark healed conv-healed
mark nocopy conv-nocopy
mark continued conv-continued
mark twin-a conv-twin WP-1
mark twin-b conv-twin WP-2
mark busy conv-busy WP-561 2000-01-01T00:00:00Z "$TEST_ROOT/copies/shared"
mark closing conv-closing
mark delivering conv-delivering
printf 'close_delivery_version: isolate-push/v2\n' >> "$SESSION_DIR/claude-code-delivering.open"
mark extra conv-extra
mark moved conv-moved
mark renamed conv-renamed
mark owner conv-owner
awk '/^pid: / { print "canonical_owner: probe" } { print }' "$SESSION_DIR/claude-code-owner.open" > "$TEST_ROOT/owner" \
  && mv "$TEST_ROOT/owner" "$SESSION_DIR/claude-code-owner.open"
sweep
for id in own foreign edited old healed nocopy continued twin-a twin-b busy closing delivering extra owner moved renamed; do
  [ -f "$SESSION_DIR/claude-code-$id.open.$SUFFIX" ] || fail "fixture: the sweep did not take $id: $(cat "$TEST_ROOT/audit.out")"
done

# 1. The own mark comes back whole, owned by the current process, commit-capable.
OUT=$(reclaim conv-own) || fail "own mark refused: $OUT"
OPEN="$SESSION_DIR/claude-code-own.open"
[ -f "$OPEN" ] && [ ! -e "$OPEN.$SUFFIX" ] || fail "the mark did not move back"
grep -qx "pid: $$" "$OPEN" || fail "the current pid was not recorded"
grep -qx 'file: claimed/own.md' "$OPEN" || fail "claims were lost"
grep -q '^renewed_at: ' "$OPEN.lease" || fail "no fresh lease"
grep '"action":"reclaimed"' "$REGISTRY" | grep 'claude-code-own.open' | grep -q '"source":"session-guard.sh reclaim"' || fail "the return is not in the registry"

# 2. The next sweep spares it; once the process is gone and the lease expires, it goes again.
sweep
[ -f "$OPEN" ] || fail "the sweep took the reclaimed mark"
sed "s/^pid: .*/pid: $DEAD_PID/" "$OPEN" > "$OPEN.new" && mv "$OPEN.new" "$OPEN" && rm "$OPEN.lease"
sweep
[ -f "$OPEN.$SUFFIX" ] || fail "a second death of the same mark is not swept"
reclaim conv-own > /dev/null || fail "the second return refused"

# 3. Everything that is not provably this conversation's recent loss is refused.
refused "foreign conversation" foreign "нет отметки" conv-stranger
refused "foreign mark by id" foreign "нет отметки" conv-stranger --session-id foreign
echo 'file: added/later.md' >> "$SESSION_DIR/claude-code-edited.open.$SUFFIX"
refused "edited after the sweep" edited "изменена после" conv-edited
rewrite_registry 'if "code-old.open" in e["semaphore"]: e["recorded_at"] = "2001-01-01T00:00:00Z"'
refused "older than the limit" old "снята больше 72 ч" conv-old
rewrite_registry 'if "code-healed.open" in e["semaphore"]: e["source"] = "session-guard.sh heal"'
rewrite_registry 'if "code-moved.open" in e["semaphore"]: e["semaphore"] = "/elsewhere/claude-code-moved.open"'
refused "swept in another directory" moved "нет записи о снятии" conv-moved
rewrite_registry 'if "code-renamed.open" in e["semaphore"]: e["semaphore"] = e["semaphore"].replace("renamed", "other")'
refused "swept under another name" renamed "нет записи о снятии" conv-renamed
refused "released by heal" healed "снята иначе" conv-healed
rm -r "$TEST_ROOT/copies/nocopy"
refused "working copy gone" nocopy "рабочей копии больше нет" conv-nocopy
mark later conv-continued WP-561 2000-01-02T00:00:00Z
mv "$SESSION_DIR/claude-code-later.open" "$SESSION_DIR/claude-code-later.open.closed"
refused "work continued by a later session" continued "более поздняя сессия later" conv-continued
mark holder conv-other WP-561 2000-01-01T00:00:00Z "$TEST_ROOT/same-root//copies/shared"
refused "copy held by a live session" busy "уже занимает сессия holder" conv-busy
cp "$SESSION_DIR/claude-code-closing.open.$SUFFIX" "$SESSION_DIR/claude-code-closing.open.closed"
refused "a close already began" delivering "закрытие сессии" conv-delivering
refused "exclusive owner of a shared copy" owner "единственным владельцем" conv-owner
refused "an argument it does not read" extra "принимает только" conv-extra --force
IWE_RECLAIM_MAX_AGE_SEC=9999999999 refused "the limit is not negotiable" old "снята больше 72 ч" conv-old
refused "already closed" closing "уже открыта, закрыта" conv-closing
if OUT=$(CLAUDE_CODE_SESSION_ID="" bash "$GUARD" reclaim 2>&1); then fail "a caller without a conversation id passed"; fi

# 4. Two lost marks: the caller names one, the other stays. Registry lines with
# an unusable path are skipped, not fatal.
SOURCE=$(grep -m1 'quarantined' "$REGISTRY" | python3 -c 'import json, sys; print(json.load(sys.stdin)["source"])')
for unusable in null 7 '["x"]' '"a\u0000b"' '"\ud800"'; do
  printf '{"action":"quarantined","source":"%s","semaphore":%s,"reason":"x:snapshot=%064d"}\n' \
    "$SOURCE" "$unusable" 0 >> "$REGISTRY"
done
refused "ambiguous" twin-a "назови одну через --session-id" conv-twin
OUT=$(reclaim conv-twin --session-id twin-b) || fail "the named mark was refused: $OUT"
grep -q 'негодным путём' <<< "$OUT" || fail "unusable registry lines went unreported"
[ -f "$SESSION_DIR/claude-code-twin-b.open" ] || fail "the named mark did not come back"
[ -f "$SESSION_DIR/claude-code-twin-a.open.$SUFFIX" ] || fail "the other mark moved too"

# 5. A mark that wrote in the frozen shared checkout does not come back.
mark frozen conv-frozen
sed "s|^isolated_worktree: .*|governance_worktree: $TEST_ROOT/DS-strategy|" "$SESSION_DIR/claude-code-frozen.open" \
  > "$TEST_ROOT/frozen" && mv "$TEST_ROOT/frozen" "$SESSION_DIR/claude-code-frozen.open"
sweep
IWE_FROZEN_CANONICAL_PATH="$TEST_ROOT/DS-strategy" refused "frozen shared copy" frozen "заморожена" conv-frozen

echo "PASS: reclaim returns only the conversation's own, unchanged, recently swept mark"
