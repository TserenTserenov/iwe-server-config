#!/usr/bin/env bash
# session-guard-peer-obligation-clear-smoke.sh -- WP-484 "eighth case"
# (06.09, peer session 2026-09-05-33 with Kimi).
#
# A peer session that closes correctly leaves its `.open.closed` semaphore on disk
# forever, and close_obligation.py keeps exempting the whole conversation from the
# Stop gate as long as that semaphore is the newest one. Nothing on that path
# cleared the obligation, so it stayed armed and every later
# `process-runner.py start quick-close` in the same conversation refused to start.
# clear_peer_session_obligation() closes that hole at the moment of the close.
#
# Guards four properties, each of which was a real decision in that session:
#   1. an armed obligation is actually cleared;
#   2. a `running` obligation of ANOTHER work product in the same conversation is
#      NOT touched (cold review 03.09 found this hole in the first version);
#   3. a semaphore without harness_session_id is a silent no-op, not a crash;
#   4. a broken obligation CLI never fails the close ("never blocks the close").
#
# The function is extracted from the shipped session-guard.sh, so the test cannot
# drift away from the code it guards, and runs under `set -euo pipefail` exactly
# like the script itself.
set -euo pipefail

IWE_ROOT_REAL="${IWE_ROOT:-$HOME/IWE}"
# The guard under test is the file shipped next to this test (the snapshot the
# sync gate delivers), not whatever copy the host's $IWE_ROOT happens to hold;
# SESSION_GUARD_UNDER_TEST overrides it, same as the Python smoke test.
GUARD="${SESSION_GUARD_UNDER_TEST:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/session-guard.sh}"
GOV_REPO_REAL="${IWE_GOVERNANCE_REPO:-DS-my-strategy}"
# LIVE-COPY-OK: close_obligation.py lives in the governance repo, not next to this test.
OBLIGATION_CLI_REAL="$IWE_ROOT_REAL/$GOV_REPO_REAL/scripts/close_obligation.py"

# The guard ships next to this test: missing means a broken checkout (fail). The
# obligation CLI lives in the governance repo: missing means not verified (77, WP-484 F274).
[ -f "$GUARD" ] || { echo "FAIL: не найден $GUARD"; exit 1; }
[ -f "$OBLIGATION_CLI_REAL" ] || { echo "NOT VERIFIED: не найден $OBLIGATION_CLI_REAL"; exit 77; }

SANDBOX=$(mktemp -d)
trap 'rm -rf "$SANDBOX"' EXIT

IWE_ROOT="$SANDBOX/iwe"
GOV_REPO="$GOV_REPO_REAL"
export IWE_ROOT IWE_GOVERNANCE_REPO="$GOV_REPO"
mkdir -p "$IWE_ROOT/$GOV_REPO/scripts"
cp "$OBLIGATION_CLI_REAL" "$IWE_ROOT/$GOV_REPO/scripts/"
# close_obligation.py imports sibling modules (some lazily, inside functions); copying the CLI
# alone fails with ModuleNotFoundError, so take every sibling module and lib/ instead of a list
cp "$(dirname "$OBLIGATION_CLI_REAL")"/*.py "$IWE_ROOT/$GOV_REPO/scripts/"
cp -R "$(dirname "$OBLIGATION_CLI_REAL")/lib" "$IWE_ROOT/$GOV_REPO/scripts/lib"
cat > "$IWE_ROOT/$GOV_REPO/scripts/ledger-append.sh" <<'SH'
#!/usr/bin/env bash
python3 - "$@" <<'PY'
import json, os, pathlib, sys
import yaml
_, day, kind, payload, actor = sys.argv[1:]
path = pathlib.Path(os.environ["IWE_LEDGER_DIR"]) / ("day-" + day + ".yaml")
path.parent.mkdir(parents=True, exist_ok=True)
data = yaml.safe_load(path.read_text()) if path.exists() else {"events": []}
data["events"].append({"kind": kind, "data": json.loads(payload), "actor": actor})
path.write_text(yaml.safe_dump(data))
PY
SH
# Obligation state lives in its own runtime dir, never the real one.
export IWE_RUNTIME_DIR="$SANDBOX/runtime"
export IWE_LEDGER_DIR="$SANDBOX/ledger" IWE_PROCESS_CARDS_DIR="$SANDBOX/cards"
mkdir -p "$IWE_RUNTIME_DIR"

OBLIGATION_CLI="$IWE_ROOT/$GOV_REPO/scripts/close_obligation.py"

# Extract the function from the live script rather than copying its body here.
python3 - "$GUARD" "$SANDBOX/clear_fn.sh" <<'PY'
import sys
from pathlib import Path

lines = Path(sys.argv[1]).read_text(encoding="utf-8").split("\n")
try:
    start = next(i for i, line in enumerate(lines)
                 if line.startswith("clear_peer_session_obligation() {"))
except StopIteration:
    raise SystemExit("clear_peer_session_obligation() не найдена в session-guard.sh")
end = next(i for i in range(start + 1, len(lines)) if lines[i] == "}")
Path(sys.argv[2]).write_text("\n".join(lines[start:end + 1]), encoding="utf-8")
PY

# shellcheck source=/dev/null
. "$SANDBOX/clear_fn.sh"

PASS=0
FAIL=0
check() {
  if [ "$2" = "$3" ]; then
    PASS=$((PASS + 1)); echo "  ok: $1"
  else
    FAIL=$((FAIL + 1)); echo "  ПРОВАЛ: $1 (ожидал '$3', получил '$2')"
  fi
}

make_semaphore() {  # <path> [harness_session_id]
  {
    echo "wp: WP-484"
    echo "close_path: peer-session"
    echo "opened_at: 2026-10-02T00:00:00Z"
    if [ -n "${2:-}" ]; then
      echo "harness_session_id: $2"
    fi
  } > "$1"
}

# State is read from the stored record, not from a CLI verb: close_obligation.py
# has no read-only "what state is this in" command, and the verbs that would tell
# us (stop-check) mutate state as a side effect -- an observer must not do that.
obligation_state() {  # <session_id> -> state or "none"
  python3 - "$IWE_RUNTIME_DIR/close-obligation" "$1" <<'PY'
import json, pathlib, sys
directory, session_id = pathlib.Path(sys.argv[1]), sys.argv[2]
for path in sorted(directory.glob("*.json")) if directory.is_dir() else []:
    try:
        record = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        continue
    if record.get("session_id") == session_id:
        print(record.get("state") or "unknown")
        break
else:
    print("none")
PY
}

echo "1. взведённое обязательство пир-сессии снимается"
SID_ARMED="11111111-1111-1111-1111-111111111111"
mkdir -p "$IWE_RUNTIME_DIR/sessions"
make_semaphore "$IWE_RUNTIME_DIR/sessions/armed.open" "$SID_ARMED"
python3 "$OBLIGATION_CLI" arm --session-id "$SID_ARMED" --mode block >/dev/null
check "до закрытия обязательство взведено" "$(obligation_state "$SID_ARMED")" "armed"
mv "$IWE_RUNTIME_DIR/sessions/armed.open" "$IWE_RUNTIME_DIR/sessions/armed.open.closed"
clear_peer_session_obligation "$IWE_RUNTIME_DIR/sessions/armed.open.closed" "wp484-peer" 2>/dev/null
check "после закрытия обязательства нет" "$(obligation_state "$SID_ARMED")" "none"

echo "2. выполняющееся обязательство чужого РП не трогаем"
SID_RUNNING="22222222-2222-2222-2222-222222222222"
python3 "$OBLIGATION_CLI" arm --session-id "$SID_RUNNING" --mode block >/dev/null
TICKET=$(python3 "$OBLIGATION_CLI" issue-ticket --session-id "$SID_RUNNING" --slug other-wp \
  --tool-use-id smoke-tool-use 2>/dev/null | tr -d '[:space:]')
[ -n "$TICKET" ] || { echo "  ПРОВАЛ: issue-ticket не выдал nonce"; exit 1; }
python3 "$OBLIGATION_CLI" consume-ticket --nonce "$TICKET" --slug other-wp --run-id run-other >/dev/null
check "обязательство доведено до состояния running" "$(obligation_state "$SID_RUNNING")" "running"
make_semaphore "$SANDBOX/running.open.closed" "$SID_RUNNING"
clear_peer_session_obligation "$SANDBOX/running.open.closed" "wp484-peer" 2>/dev/null
check "выполняющееся обязательство уцелело" "$(obligation_state "$SID_RUNNING")" "running"

echo "3. семафор без идентификатора разговора — тихий no-op"
SID_BYSTANDER="44444444-4444-4444-4444-444444444444"
python3 "$OBLIGATION_CLI" arm --session-id "$SID_BYSTANDER" --mode block >/dev/null
make_semaphore "$SANDBOX/no-sid.open.closed"
set +e
NOISE=$(clear_peer_session_obligation "$SANDBOX/no-sid.open.closed" "wp484-peer" 2>&1)
RC=$?
set -e
check "функция вернула 0, ничего не сломав" "$RC" "0"
check "молча: ни слова в вывод" "$NOISE" ""
# "No-op" has to mean "touched nothing", not just "exited 0": without a conversation
# id there is nobody to clear, so a bystander obligation must survive untouched.
check "чужое обязательство не задето" "$(obligation_state "$SID_BYSTANDER")" "armed"

echo "4. сломанный обязательственный клиент не роняет закрытие"
SID_BROKEN="33333333-3333-3333-3333-333333333333"
printf '#!/usr/bin/env python3\nimport sys\nsys.exit(9)\n' > "$OBLIGATION_CLI"
make_semaphore "$SANDBOX/broken.open.closed" "$SID_BROKEN"
set +e
STDERR=$(clear_peer_session_obligation "$SANDBOX/broken.open.closed" "wp484-peer" 2>&1 >/dev/null)
RC=$?
set -e
check "функция вернула 0 вместо падения всего close" "$RC" "0"
case "$STDERR" in
  *"close_obligation cancel не прошёл"*) PASS=$((PASS + 1)); echo "  ok: отказ назван вслух, а не проглочен" ;;
  *) FAIL=$((FAIL + 1)); echo "  ПРОВАЛ: отказ не сообщён (stderr: '$STDERR')" ;;
esac

echo "5. функция действительно подключена к закрытию"
# Everything above tests the function in isolation. If the call site is deleted,
# renamed or re-guarded, those checks stay green and the defect comes back
# (cold review 06.09, Medium). This one reads the shipped script and asserts the
# wiring itself: the call exists, and it is guarded by the semaphore's own
# `close_path: peer-session` rather than by anything derived elsewhere.
WIRING=$(python3 - "$GUARD" <<'PY'
import re, sys
from pathlib import Path

text = Path(sys.argv[1]).read_text(encoding="utf-8")
calls = [m for m in re.finditer(r"^\s*clear_peer_session_obligation ", text, re.M)]
if len(calls) != 2:
    print(f"ожидались обычное закрытие и повтор, вызовов: {len(calls)}")
    raise SystemExit(0)
for call in calls:
    guard = "\n".join(text[:call.start()].rsplit("\n", 5)[-5:])
    # The condition may be spelled inline (`close_path` + `peer-session`) or
    # through the _close_path_clears_obligation predicate. In the helper form the
    # call must be an `if` over the semaphore's own close_path field, and the
    # predicate must have a case arm that names peer-session and returns 0
    # (a bare mention of the word, e.g. in a log line, does not count).
    inline = "close_path" in guard and "peer-session" in guard
    via_helper = re.search(r'if\s+_close_path_clears_obligation\s+"\$\([^)]*close_path', guard)
    # WP-561 F61 stage 2: the record-level helper picks the clear action; for a
    # close that is not a proven empty one it asks the same close_path question.
    record_helper = re.search(r"^_record_obligation_clear_action\(\) \{.*?^\}", text, re.M | re.S)
    if not via_helper and re.search(r"_record_obligation_clear_action\s+\"", guard) and record_helper:
        via_helper = re.search(r'_close_path_clears_obligation\s+"\$\(_unique_record_field "\$1" close_path',
                               record_helper.group(0))
    if not (inline or via_helper):
        print(f"вызов не под нужным условием: {guard!r}")
        break
else:
    helper = re.search(r"^_close_path_clears_obligation\(\) \{.*?^\}", text, re.M | re.S)
    inline_all = all("peer-session" in "\n".join(text[:c.start()].rsplit("\n", 5)[-5:]) for c in calls)
    arm = helper and re.search(r"peer-session\b[^)\n]*\)\s*return 0", helper.group(0))
    if not inline_all and not arm:
        print("_close_path_clears_obligation не возвращает 0 для peer-session")
    else:
        print("ok")
PY
)
check "обычное закрытие и повтор стоят под проверкой close_path" "$WIRING" "ok"

echo "6. обязательство беседы не снимается, пока в ней есть живая отметка (WP-484 Ф301, И-11)"
# Real incident: the WP Gate opened semaphore A, the peer skill opened semaphore B in
# the same conversation; closing B cleared the conversation's obligation, so A
# answered `no_obligation` to every cancel. Both close paths must therefore ask
# _closed_peer_has_no_live_owner before clearing. The helpers are extracted from the
# shipped script, same as above.
python3 - "$GUARD" "$SANDBOX/live_owner_fn.sh" <<'PY'
import sys
from pathlib import Path

lines = Path(sys.argv[1]).read_text(encoding="utf-8").split("\n")
out = []
for name in ("_unique_record_field() {", "_closed_peer_has_no_live_owner() {"):
    try:
        start = next(i for i, line in enumerate(lines) if line.startswith(name))
    except StopIteration:
        raise SystemExit(name + " не найдена в session-guard.sh")
    end = next(i for i in range(start + 1, len(lines)) if lines[i] == "}")
    out.extend(lines[start:end + 1])
Path(sys.argv[2]).write_text("\n".join(out) + "\n", encoding="utf-8")
PY
# shellcheck source=/dev/null
. "$SANDBOX/live_owner_fn.sh"
SESSION_DIR="$SANDBOX/live-owner-sessions"
mkdir -p "$SESSION_DIR"
SID_CONV="55555555-5555-5555-5555-555555555555"
make_semaphore "$SESSION_DIR/peer.open.closed" "$SID_CONV"
set +e
_closed_peer_has_no_live_owner "$SESSION_DIR/peer.open.closed"; RC_ALONE=$?
make_semaphore "$SESSION_DIR/gate.open" "$SID_CONV"
_closed_peer_has_no_live_owner "$SESSION_DIR/peer.open.closed"; RC_SIBLING=$?
make_semaphore "$SESSION_DIR/gate.open" "66666666-6666-6666-6666-666666666666"
_closed_peer_has_no_live_owner "$SESSION_DIR/peer.open.closed"; RC_OTHER=$?
set -e
check "в беседе других отметок нет — обязательство можно снять" "$RC_ALONE" "0"
check "живая отметка той же беседы — обязательство остаётся" "$RC_SIBLING" "1"
check "живая отметка чужой беседы не мешает" "$RC_OTHER" "0"

LIVE_WIRING=$(python3 - "$GUARD" <<'PY'
import re, sys
from pathlib import Path

text = Path(sys.argv[1]).read_text(encoding="utf-8")
calls = list(re.finditer(r"^\s*clear_peer_session_obligation ", text, re.M))
bad = []
for call in calls:
    guard = "\n".join(text[:call.start()].rsplit("\n", 5)[-5:])
    if "_closed_peer_has_no_live_owner" not in guard:
        bad.append(guard)
print("ok" if len(calls) == 2 and not bad else f"вызовов {len(calls)}, без проверки живого владельца: {len(bad)}")
PY
)
check "оба пути закрытия спрашивают про живого владельца" "$LIVE_WIRING" "ok"

echo
echo "session-guard-peer-obligation-clear-smoke: прошло $PASS, провалено $FAIL"
[ "$FAIL" -eq 0 ]
