#!/usr/bin/env bash
# capture-bus.sh stops a hung detector, records the reason and still runs the next one (WP-545).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/capture-bus-timeout.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

command -v timeout >/dev/null 2>&1 || command -v gtimeout >/dev/null 2>&1 \
    || { echo "SKIP: neither timeout nor gtimeout is installed"; exit 0; }

# capture-bus.sh finds lib/ and config/ next to itself, so it needs a real .claude tree.
mkdir -p "$TMP/.claude/hooks" "$TMP/.claude/config" "$TMP/.claude/logs" "$TMP/detectors"
cp "$ROOT/.claude/hooks/capture-bus.sh" "$TMP/.claude/hooks/"
cp -R "$ROOT/.claude/lib" "$TMP/.claude/lib"

# add_detector NAME LINE... writes an executable detector.
add_detector() {
    local file="$TMP/detectors/$1.sh"
    shift
    printf '%s\n' '#!/usr/bin/env bash' "$@" > "$file"
    chmod +x "$file"
}
add_detector hung "sleep 20" ": > '$TMP/hung.completed'"
add_detector stubborn "trap '' TERM" "for _ in {1..20}; do sleep 1; done" ": > '$TMP/stubborn.completed'"
add_detector own124 "echo 'own code' >&2" "exit 124"
add_detector crash "echo 'injected crash' >&2" "exit 42"
add_detector last ": > '$TMP/last.ran'"

# write_config LIMIT_LINE NAME... writes the detector list of the fixture.
write_config() {
    local config="$TMP/.claude/config/capture-detectors.sh" name
    printf '%s\n' 'CAPTURE_COST_LEVEL=free' "$1" 'DETECTORS=(' > "$config"
    shift
    for name in "$@"; do
        printf '  "%s|detectors/%s.sh|capture|free|true|PostToolUse"\n' "$name" "$name" >> "$config"
    done
    echo ')' >> "$config"
}

unset CAPTURE_DETECTOR_TIMEOUT_SECONDS
export WORKSPACE_DIR="$TMP" IWE_ROOT="$TMP" CAPTURE_LOG_FILE="$TMP/.claude/logs/capture_log.jsonl"
run_bus() {
    jq -n --arg cwd "$TMP" '{hook_event_name: "PostToolUse", session_id: "smoke", tool_name: "Write", cwd: $cwd}' \
        | bash "$TMP/.claude/hooks/capture-bus.sh" || fail "the dispatcher must always exit 0"
}
expect_reason() {
    local actual
    actual=$(jq -r --arg d "$1" 'select(.detector == $d and .status == "detector_error") | .reason' "$CAPTURE_LOG_FILE")
    [ "$actual" = "$2" ] || fail "$1: expected reason '$2', got '$actual'"
}

write_config CAPTURE_DETECTOR_TIMEOUT_SECONDS=2 hung stubborn own124 crash last
started_at=$SECONDS
run_bus
[ $((SECONDS - started_at)) -lt 15 ] || fail "the dispatcher waited for a hung detector"
[ ! -e "$TMP/hung.completed" ] || fail "the hung detector ran to the end"
[ ! -e "$TMP/stubborn.completed" ] || fail "the detector that ignores TERM ran to the end"
expect_reason hung "timeout (2s)"
expect_reason stubborn "timeout (2s)"
expect_reason own124 "own code"
expect_reason crash "injected crash"
[ -e "$TMP/last.ran" ] || fail "the detector after the hung ones did not run"

# A config written before the limit existed must not break the dispatcher (set -u).
rm "$TMP/last.ran"
write_config "# no limit" last
run_bus
[ -e "$TMP/last.ran" ] || fail "no detector ran with a config that lacks the limit"

# shellcheck source=../../.claude/config/capture-detectors.sh
limit=$(. "$ROOT/.claude/config/capture-detectors.sh"; echo "$CAPTURE_DETECTOR_TIMEOUT_SECONDS")
[ "$limit" = 30 ] || fail "unexpected default limit: $limit"

echo "PASS: hung detectors are stopped and recorded, the rest still run"
