#!/usr/bin/env bash
# WP-484 F361 (10.12.2026): live case WP-568 10.12, the pilot wrote «без рефлексии» and the
# close-intent record kept raw_text "ии" (the tail after the matched stem «рефлекс»).
# A skipped reflection has no text: the record must carry skip_reflection=true, raw_text="".
# Usage: bash test-close-gate-reminder-skip-raw-text.sh [close_obligation.py]
set -euo pipefail
HOOK="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/close-gate-reminder.sh"
CLOSE_CLI="${1:-$HOME/IWE/DS-my-strategy/scripts/close_obligation.py}"
FAKE_ROOT=$(mktemp -d)
SID_BASE="f361-skip-$$-$RANDOM"
trap 'rm -rf "$FAKE_ROOT" "/tmp/iwe-close-intent/$SID_BASE"-*' EXIT
case_no=0

# Only the obligation CLI and the modules it imports at start-up; no session_local_release.py,
# so the hook runs directly instead of through the release wrapper.
SRC_DIR=$(dirname "$CLOSE_CLI")
mkdir -p "$FAKE_ROOT/DS-my-strategy/scripts/lib"
cp "$CLOSE_CLI" "$SRC_DIR/close_expect.py" "$FAKE_ROOT/DS-my-strategy/scripts/"
cp "$SRC_DIR/lib/ledger_path.py" "$SRC_DIR/lib/ledger-event-diff.py" "$FAKE_ROOT/DS-my-strategy/scripts/lib/"

fail=0
check_record() { # $1 = prompt, $2 = expected skip (true|false), $3 = expected raw_text
  local prompt="$1" sid
  case_no=$((case_no + 1))
  sid="$SID_BASE-$case_no"
  python3 -c 'import json,sys; print(json.dumps({"prompt": sys.argv[1], "session_id": sys.argv[2]}))' \
    "$prompt" "$sid" \
    | CLAUDE_PROJECT_DIR="$FAKE_ROOT" IWE_ROOT="$FAKE_ROOT" env -u CLAUDE_CODE_SESSION_ID bash "$HOOK" >/dev/null
  python3 - "$FAKE_ROOT" "$sid" "$2" "$3" "$prompt" <<'PY' || fail=1
import hashlib
import json
from pathlib import Path
import sys

root, sid, skip, raw, prompt = sys.argv[1:]
sid_hash = hashlib.sha256(sid.encode("utf-8")).hexdigest()[:32]
path = Path(root) / ".iwe-runtime" / "close-intent-records" / f"{sid_hash}.json"
try:
    data = json.loads(path.read_text(encoding="utf-8"))
except FileNotFoundError:
    sys.exit(f"FAIL: «{prompt}»: no close-intent record written")
if data["skip_reflection"] is not (skip == "true") or data["raw_text"] != raw:
    print(f"FAIL: «{prompt}»: skip_reflection={data['skip_reflection']!r} raw_text={data['raw_text']!r}, "
          f"expected {skip} / {raw!r}")
    sys.exit(1)
print(f"PASS: «{prompt}» -> skip_reflection={skip}, raw_text={raw!r}")
PY
}

# Standalone refusals (the live message of WP-568 10.12 08:46). Phrases with a close word
# take the arming branch, which needs the release wrapper this sandbox deliberately omits.
check_record "без рефлексии" true ""
check_record "рефлексии нет" true ""
exit "$fail"
