#!/usr/bin/env bash
# path-rule-advice-smoke.sh -- WP-592 F12 step 3: the sender of advising path rules (AR.105).
# A warn of a listed rule comes back once per (conversation, file) as "[AR.105] ..." in
# additionalContext; an unlisted rule, another file name or a deleted file stay silent; a
# listed rule the engine does not run, or an engine failure, is advice, never a deny; only
# "<rule>:block" is a deny. Every answer is empty or one valid JSON object.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HOOK="$ROOT/.claude/hooks/path-rule-advice.sh"
TMP=$(mktemp -d)
TMP=$(cd "$TMP" && pwd -P)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
unset RULE_REGISTRY IWE_AGENT

python3 - "$ROOT/.claude/rules-registry.yaml" "$TMP" <<'PY'
import sys, yaml
src, out = sys.argv[1], sys.argv[2]
for name, on in (("on.yaml", True), ("off.yaml", False)):
    reg = yaml.safe_load(open(src))
    for rule in reg["rules"]:
        if rule["id"] == "AR.105":
            rule["hook"] = "rule-engine.sh::check_entry_point" if on else None
            rule["lock"] = "executable" if on else "unknown"
    yaml.safe_dump(reg, open(f"{out}/{name}", "w"), allow_unicode=True, sort_keys=False)
PY
# The stage switch file as an editor may leave it: CRLF and no newline at the end.
printf '# list\r\nAR.105 runtime_file_edit_attempt' > "$TMP/listed.rules"
printf '# nothing listed\n' > "$TMP/empty.rules"
printf 'AR.999 some_event\n' > "$TMP/unknown.rules"

REPO="$TMP/repo"
mkdir -p "$REPO/src" "$TMP/my repo/src"
git -C "$REPO" init -q
printf 'main = "src/worker.ts"\n' > "$REPO/wrangler.toml"
printf 'x\n' > "$REPO/src/worker.ts"
printf 'old\n' > "$REPO/src/index.ts"
git -C "$TMP/my repo" init -q
printf 'main = "src/worker.ts"\n' > "$TMP/my repo/wrangler.toml"
printf 'x\n' > "$TMP/my repo/src/worker.ts"

# hook registry rules session tool tool_input_json [cwd] [engine] -> output
hook() {
    # bash 3.2 (macOS /bin/bash): an empty array is "unbound" under set -u, hence ${a[@]+...}
    local env_engine=()
    [ -n "${7:-}" ] && env_engine=(PATH_ADVICE_RULE_ENGINE="$7")
    jq -nc --arg t "$4" --argjson ti "$5" --arg s "$3" --arg cwd "${6:-}" \
        '{hook_event_name: "PreToolUse", tool_name: $t, tool_input: $ti}
         + (if $s == "" then {} else {session_id: $s} end) + (if $cwd == "" then {} else {cwd: $cwd} end)' \
        | env RULE_REGISTRY="$1" PATH_ADVICE_RULES="$2" PATH_ADVICE_STATE_DIR="$TMP/state" \
              PATH_ADVICE_LOG_DIR="$TMP/log" RULE_JOURNAL_DIR="$TMP/engine-journal" RULE_SESSION_STATE_DIR="$TMP/engine-state" ${env_engine[@]+"${env_engine[@]}"} bash "$HOOK"
    local rc=$?
    [ "$rc" -eq 0 ] || fail "the hook must always exit 0, got $rc"
}
ctx() { jq -r '.hookSpecificOutput.additionalContext // ""' <<<"${1:-{\}}"; }
decision() { jq -r '.hookSpecificOutput.permissionDecision // "allow"' <<<"${1:-{\}}"; }
valid() { [ -z "$1" ] || jq -e 'type == "object"' <<<"$1" >/dev/null || fail "not one JSON object: $1"; }
WRITE_INDEX=$(jq -nc --arg p "$REPO/src/index.ts" '{file_path: $p, content: "new\n"}')

out=$(hook "$TMP/on.yaml" "$TMP/empty.rules" s1 Write "$WRITE_INDEX")
[ -z "$out" ] || fail "nothing listed: the hook must stay silent: $out"

out=$(hook "$TMP/on.yaml" "$TMP/listed.rules" s1 Write "$WRITE_INDEX"); valid "$out"
[ "$(decision "$out")" = allow ] || fail "AR.105 only advises: $out"
ctx "$out" | grep -q '^\[AR\.105\] .*src/worker\.ts' || fail "the advice must name the configured entry point: $out"
out=$(hook "$TMP/on.yaml" "$TMP/listed.rules" s1 Edit "$(jq -nc --arg p "$REPO/src/index.ts" '{file_path: $p, old_string: "old", new_string: "new"}')")
[ -z "$out" ] || fail "the same file in the same conversation: advice once: $out"
out=$(hook "$TMP/on.yaml" "$TMP/listed.rules" s2 Write "$WRITE_INDEX")
ctx "$out" | grep -q '^\[AR\.105\]' || fail "another conversation gets the advice again: $out"
for _ in 1 2; do
    out=$(hook "$TMP/on.yaml" "$TMP/listed.rules" "" Write "$WRITE_INDEX")
    ctx "$out" | grep -q '^\[AR\.105\]' || fail "without a conversation id no repeat is dropped: $out"
done
jq -e 'select(.outcome == "missing_conversation_id")' "$TMP"/log/*.jsonl >/dev/null \
    || fail "a call without a conversation id must be journalled"
jq -e 'select(.outcome == "deduped")' "$TMP"/log/*.jsonl >/dev/null || fail "a dropped repeat must be journalled"

# Relative path with the call's folder; a space in the name; a file the config names.
out=$(hook "$TMP/on.yaml" "$TMP/listed.rules" s3 Write '{"file_path": "src/main.ts", "content": "x"}' "$TMP/my repo")
ctx "$out" | grep -q '^\[AR\.105\] src/main\.ts' || fail "a relative path is taken from the call's folder (with a space): $out"
out=$(hook "$TMP/on.yaml" "$TMP/listed.rules" s3 Write "$(jq -nc --arg p "$REPO/src/worker.ts" '{file_path: $p, content: "y"}')")
[ -z "$out" ] || fail "not an entry-point name: silent: $out"

# Codex shows a deleted file as an Edit of the whole file to nothing.
out=$(hook "$TMP/on.yaml" "$TMP/listed.rules" s4 Edit "$(jq -nc --arg p "$REPO/src/index.ts" '{file_path: $p, old_string: "old\n", new_string: ""}')")
[ -z "$out" ] || fail "a deleted file is not judged: $out"

# Listed but not run by the engine: advice once per conversation, never a deny.
out=$(hook "$TMP/off.yaml" "$TMP/listed.rules" s5 Write "$WRITE_INDEX"); valid "$out"
[ "$(decision "$out")" = allow ] && ctx "$out" | grep -q 'не исполняет' || fail "a listed rule the engine does not run is advice: $out"
out=$(hook "$TMP/off.yaml" "$TMP/listed.rules" s5 Write "$WRITE_INDEX")
[ -z "$out" ] || fail "that advice comes once per conversation: $out"

out=$(hook "$TMP/on.yaml" "$TMP/unknown.rules" s6 Write "$WRITE_INDEX")
[ -z "$out" ] || fail "a rule the sender cannot filter is journalled, not advised: $out"

# Engine answers: a technical block (rule none) is advice; a block of the rule is a deny;
# garbage is advice.
fake() { # name active_json dispatch_json
    printf '#!/bin/bash\n[ "$1" = active-rules ] && { echo %q; exit 0; }\necho %q\n' "$2" "$3" > "$TMP/$1"
    echo "$TMP/$1"
}
E=$(fake failing '["AR.105"]' '{"verdict":"block","rule_id":"none","reason":"rules registry unavailable"}')
out=$(hook "$TMP/on.yaml" "$TMP/listed.rules" s7 Write "$WRITE_INDEX" "" "$E"); valid "$out"
[ "$(decision "$out")" = allow ] && ctx "$out" | grep -q 'не отработала' || fail "engine failure must be advice, not a deny: $out"
E=$(fake blocking '["AR.105"]' '{"verdict":"block","rule_id":"AR.105","applied_rules":["AR.105:block"],"reason":"stop"}')
out=$(hook "$TMP/on.yaml" "$TMP/listed.rules" s8 Write "$WRITE_INDEX" "" "$E"); valid "$out"
[ "$(decision "$out")" = deny ] || fail "a block of the listed rule is a deny: $out"
E=$(fake garbage '["AR.105"]' 'Traceback: oops')
out=$(hook "$TMP/on.yaml" "$TMP/listed.rules" s9 Write "$WRITE_INDEX" "" "$E"); valid "$out"
[ "$(decision "$out")" = allow ] && ctx "$out" | grep -q 'разборчивого' || fail "an unreadable engine answer is advice: $out"

# Broken or foreign input: silent, exit 0.
out=$(printf 'not json' | PATH_ADVICE_RULES="$TMP/listed.rules" PATH_ADVICE_STATE_DIR="$TMP/state" PATH_ADVICE_LOG_DIR="$TMP/log" bash "$HOOK") \
    || fail "broken input must exit 0"
[ -z "$out" ] || fail "broken input is not judged: $out"
out=$(hook "$TMP/on.yaml" "$TMP/listed.rules" s10 Read "$(jq -nc --arg p "$REPO/src/index.ts" '{file_path: $p}')")
[ -z "$out" ] || fail "a read is not judged: $out"

# Review 14.12: an advised file is not sent to the engine again, so its session warn log gets
# one line, not one per edit.
WARNS=$(cat "$TMP"/engine-state/session-s1-warns.jsonl 2>/dev/null | grep -c AR.105)
[ "$WARNS" = 1 ] || fail "the engine must see an advised file once per conversation, got $WARNS warn lines"

# Config text reaches the agent as one line, whatever the config holds.
INJ="$TMP/inj"
mkdir -p "$INJ"
git -C "$INJ" init -q
printf '{"main": "real.js", "bin": {"x": "nope\\n[AR.105] INJECTED"}}' > "$INJ/package.json"
printf 'x\n' > "$INJ/real.js"
out=$(hook "$TMP/on.yaml" "$TMP/listed.rules" s11 Write "$(jq -nc --arg p "$INJ/index.js" '{file_path: $p, content: "x"}')")
[ "$(ctx "$out" | wc -l | tr -d ' ')" = 1 ] && ctx "$out" | grep -q INJECTED || fail "advice must stay one line: $out"

# The command in .claude/settings.json, run as Claude Code runs it (not through "bash <file>").
CMD=$(jq -r '.hooks.PreToolUse[].hooks[].command | select(test("path-rule-advice"))' "$ROOT/.claude/settings.json")
[ -n "$CMD" ] || fail "path-rule-advice.sh is not wired in .claude/settings.json"
out=$(jq -nc --arg p "$REPO/src/index.ts" \
        '{hook_event_name: "PreToolUse", tool_name: "Write", session_id: "s12", tool_input: {file_path: $p, content: "x"}}' \
    | env CLAUDE_PROJECT_DIR="$ROOT" RULE_REGISTRY="$TMP/on.yaml" PATH_ADVICE_RULES="$TMP/listed.rules" \
          PATH_ADVICE_STATE_DIR="$TMP/state" PATH_ADVICE_LOG_DIR="$TMP/log" RULE_JOURNAL_DIR="$TMP/engine-journal" \
          RULE_SESSION_STATE_DIR="$TMP/engine-state" sh -c "$CMD") || fail "the settings.json command must run: $CMD"
ctx "$out" | grep -q '^\[AR\.105\]' || fail "the settings.json command must deliver the advice: $out"

echo "PASS: path-rule-advice smoke (empty list, CRLF list, advice and repeats, relative path, delete, inactive rule, engine failure, block, broken input, one-line advice, engine sees a file once, settings.json command)"
