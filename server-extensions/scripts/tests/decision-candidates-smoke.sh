#!/usr/bin/env bash
# decision-candidates-smoke.sh -- WP-592 F12: the decision detector reads a real Claude
# Code transcript, looks only at the last genuine user message, and the writer puts the
# result into the candidates file outside every repository, once per message, never into
# a repo's decision-log and never into the database.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
DETECTOR="$ROOT/.claude/detectors/detector_decision.sh"
WRITER="$ROOT/.claude/lib/capture_writer.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

IWE="$TMP/iwe"
mkdir -p "$IWE/DS-my-strategy" "$TMP/candidates"
export IWE_ROOT="$IWE" IWE_GOVERNANCE_REPO=DS-my-strategy
export CAPTURE_DECISION_CANDIDATES_DIR="$TMP/candidates" CAPTURE_LOG_FILE="$TMP/capture.log"
export CAPTURE_CONFIG="$TMP/no-capture-config.sh"
# Raw events on with a database URL: the writer must still not try the database.
export CAPTURE_RAW_EVENTS=1 IWE_DATABASE_URL="postgres://nowhere.invalid/db"

user() {  # uuid text [extra jq object merged into the line]
    jq -cn --arg u "$1" --arg t "$2" --argjson x "${3:-{\}}" \
        '{type: "user", uuid: $u, timestamp: "2026-12-13T15:00:00Z", message: {role: "user", content: [{type: "text", text: $t}]}} + $x'
}
assistant() { jq -cn --arg t "$1" '{type: "assistant", message: {role: "assistant", content: [{type: "text", text: $t}]}}'; }
transcript() {  # last real user text: earlier decision, then the given message, then noise
    {
        user u-old "Выбираю первый вариант, откладываем второй"
        assistant "Сделал."
        user u-last "$1"
        assistant "Запускаю проверку."
        jq -cn '{type: "user", message: {role: "user", content: [{type: "tool_result", tool_use_id: "t1", content: "Принято"}]}}'
        user u-meta "Another Claude session sent a message: решили закрываем" '{"isMeta": true}'
        user u-note "<task-notification> принято, в план </task-notification>"
        user u-summary "This session is being continued: выбираю вариант" '{"isCompactSummary": true}'
        assistant "Готово."
    } > "$TMP/transcript.jsonl"
}
detect() {
    jq -n --arg tp "$TMP/transcript.jsonl" --arg cwd "$IWE/DS-my-strategy" \
        '{transcript_path: $tp, hook_event_name: "Stop", session_id: "smoke-session", cwd: $cwd}' \
        | bash "$DETECTOR" 2>"$TMP/detector.err"
}

# 1. The last genuine message is a decision: one event about it, not about older ones.
transcript "Принято: берём вариант Б и откладываем остальное"
out=$(detect)
[ "$(printf '%s' "$out" | jq -s 'length')" = 1 ] || fail "expected exactly one event, got: $out $(cat "$TMP/detector.err")"
[ "$(printf '%s' "$out" | jq -r '.payload.message_uuid')" = u-last ] || fail "event must be about the last genuine message: $out"
[ "$(printf '%s' "$out" | jq -r '.payload.ts')" = 2026-12-13T15:00:00Z ] || fail "event must carry the message time: $out"
printf '%s' "$out" | jq -e '.payload.user_utterance | startswith("Принято: берём вариант Б")' >/dev/null || fail "utterance wrong: $out"

# 2. The writer files it as a candidate outside the repositories, once per message.
printf '%s' "$out" | bash "$WRITER" || fail "writer failed: $(cat "$TMP/capture.log")"
printf '%s' "$out" | bash "$WRITER" || fail "writer failed on the repeat"
FILE="$TMP/candidates/decision-candidates-$(date +%Y-%m).jsonl"
[ "$(wc -l < "$FILE" | tr -d ' ')" = 1 ] || fail "candidate must be written once: $(cat "$FILE")"
grep -q '"status":"duplicate"' "$TMP/capture.log" || fail "the repeat must be logged as a duplicate"
! grep -q 'raw_insert' "$TMP/capture.log" || fail "a candidate must never reach the database"
[ -z "$(find "$IWE" -name 'decision-log-*')" ] || fail "nothing may be written into a repository decision-log"

# 3. A last message without a decision stays quiet even though older ones had one.
transcript "Посмотри, пожалуйста, журнал проверок"
[ -z "$(detect)" ] || fail "a request without a decision must stay quiet"

# 4. A message typed while the agent works exists only as a queued_command attachment.
transcript "Посмотри журнал"
jq -cn '{type: "attachment", uuid: "att-1", timestamp: "2026-12-13T15:05:00Z", attachment: {type: "queued_command", commandMode: "prompt", source_uuid: "u-queued", prompt: [{type: "text", text: "Решили: откладываем подключение"}]}}' >> "$TMP/transcript.jsonl"
[ "$(detect | jq -r '.payload.message_uuid')" = u-queued ] || fail "a queued message must be seen, with its source uuid"

# 5. Words inside pasted material are not the pilot's decision; the pilot's own text is.
transcript '<pasted_content id="p1">
Принято: берём вариант Б
</pasted_content id="p1">'
[ -z "$(detect)" ] || fail "decision words only inside a paste must stay quiet"
transcript '<pasted_content id="p3">
лог: принято, берём вариант Б'
[ -z "$(detect)" ] || fail "an unclosed paste is cut to the end of the block"
transcript '<pasted_content id="p2">
лог проверки
</pasted_content id="p2">
Принято, откладываем это до понедельника'
[ "$(detect | jq -r '.payload.message_uuid')" = u-last ] || fail "the pilot's text after a paste must be caught"

# 6. A broken line in the candidates file does not switch off the duplicate check.
printf '{"broken\n' >> "$FILE"
transcript "Принято: берём вариант Б и откладываем остальное"
detect | bash "$WRITER"
[ "$(grep -c '"u-last"' "$FILE")" = 1 ] || fail "duplicate written after a broken line: $(cat "$FILE")"

echo "PASS: decision detector files candidates from the last genuine user message"
