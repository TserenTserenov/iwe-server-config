#!/usr/bin/env bash
# detector-cyrillic-case-smoke.sh -- WP-592 F12: the Stop detectors must fold Cyrillic
# capitals on Linux too. GNU tr does not, so on tsekh-1 a permission question starting
# with a capital ("Продолжаем?", "Хотите, чтобы я...") went unnoticed while the Mac caught it.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
DETECTORS="$ROOT/.claude/detectors"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
# The detectors need an existing repo dir under IWE_ROOT to attribute the event to.
mkdir -p "$TMP/iwe/DS-my-strategy"

# run DETECTOR ROLE TEXT: one-message transcript through a Stop event; prints the detector output.
# The assistant line has the Claude Code shape (text under .message); the user line keeps
# the top-level role/content shape that detector_decision.sh reads.
run() {
    local detector="$1" role="$2" text="$3"
    python3 -c 'import json,sys
block = [{"type": "text", "text": sys.argv[2]}]
line = {"type": "assistant", "message": {"role": "assistant", "content": block}} if sys.argv[1] == "assistant" else {"role": "user", "content": block}
print(json.dumps(line))' "$role" "$text" > "$TMP/transcript.jsonl"
    jq -n --arg tp "$TMP/transcript.jsonl" --arg cwd "$TMP/iwe" \
        '{transcript_path: $tp, hook_event_name: "Stop", session_id: "smoke", cwd: $cwd}' \
        | IWE_ROOT="$TMP/iwe" bash "$DETECTORS/$detector" 2>/dev/null
}

for text in "Сделал правку. Продолжаем?" "Хотите, чтобы я залил правку?" "Сделал правку. продолжаем?"; do
    [ "$(run detector_permission_request.sh assistant "$text" | jq -r '.payload.count // 0')" = 1 ] \
        || fail "permission question not caught: $text"
done
[ -z "$(run detector_permission_request.sh assistant "Сделал правку и залил её. Дальше: вы: решить, что дальше.")" ] \
    || fail "a reply without a permission question must stay quiet"

[ -n "$(run detector_decision.sh user "Выбираю второй вариант")" ] \
    || fail "a capitalised user decision must be caught"
[ -z "$(run detector_decision.sh user "Посмотри, пожалуйста, журнал")" ] \
    || fail "a request without a decision must stay quiet"

echo "PASS: detectors fold Cyrillic capitals"
