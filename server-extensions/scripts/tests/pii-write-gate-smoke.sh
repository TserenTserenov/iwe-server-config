#!/usr/bin/env bash
# pii-write-gate-smoke.sh -- WP-592 F12 step 2: the AR.011 sender. Only the lines an agent
# adds to a code file are judged; block -> deny, warn -> allowed with the reason, other
# files skipped; the gate fails closed when AR.011 cannot run.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
GATE="$ROOT/.claude/hooks/pii-write-gate.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
unset RULE_REGISTRY

# Two registries built from the live one: AR.011 bound to its check (on) and AR.011 as a
# dormant note (off), so the test does not depend on the live state of the rule.
python3 - "$ROOT/.claude/rules-registry.yaml" "$TMP" <<'PY'
import sys, yaml
src, out = sys.argv[1], sys.argv[2]
for name, on in (("registry.yaml", True), ("registry-off.yaml", False)):
    reg = yaml.safe_load(open(src))
    for rule in reg["rules"]:
        if rule["id"] == "AR.011":
            rule["hook"] = "rule-engine.sh::check_security_gate" if on else None
            rule["lock"] = "executable" if on else "unknown"
    yaml.safe_dump(reg, open(f"{out}/{name}", "w"), allow_unicode=True, sort_keys=False)
PY

gate() {  # registry tool tool_input_json -> gate output
    jq -n --arg t "$2" --argjson ti "$3" '{hook_event_name: "PreToolUse", tool_name: $t, tool_input: $ti}' \
        | RULE_REGISTRY="$1" RULE_JOURNAL_DIR="$TMP/journal" bash "$GATE"
}
decision() { jq -r '.hookSpecificOutput.permissionDecision // "allow"' <<<"${1:-{\}}"; }

REG="$TMP/registry.yaml"
out=$(gate "$REG" Write '{"file_path": "/x/app.py", "content": "logger.info(\"user %s\", telegram_id)\n"}')
[ "$(decision "$out")" = deny ] || fail "telegram_id in a logging call must be denied: $out"
grep -q 'AR.011' <<<"$out" || fail "the denial must name AR.011: $out"

out=$(gate "$REG" Edit '{"file_path": "/x/app.py", "old_string": "logger.info(\"user %s\", telegram_id)\n", "new_string": "logger.info(\"user %s\", telegram_id)\nx = 1\n"}')
[ -z "$out" ] || fail "a line already in the file must not be judged again: $out"

out=$(gate "$REG" Edit '{"file_path": "/x/app.py", "old_string": "a = 1\nb = 2\n", "new_string": "a = 1\nlogger.info(\"pay %s\", payment_method_id)\nb = 2\n"}')
[ "$(decision "$out")" = deny ] || fail "a whole-file Edit (Codex shape) adding payment_method_id logging must be denied: $out"

out=$(gate "$REG" MultiEdit '{"file_path": "/x/app.ts", "edits": [{"old_string": "a", "new_string": "a"}, {"old_string": "b", "new_string": "console.log(user.email)"}]}')
[ "$(decision "$out")" = allow ] && jq -e '.hookSpecificOutput.additionalContext | test("AR.011")' <<<"$out" >/dev/null \
    || fail "email in a logging call must be allowed with the reason: $out"

out=$(gate "$REG" Write '{"file_path": "/x/notes.md", "content": "logger.info(telegram_id)"}')
[ -z "$out" ] || fail "a non-code file must be skipped: $out"
out=$(gate "$REG" Write '{"file_path": "/x/app.py", "content": "def f(account_id):\n    logger.info(\"acc %s\", account_id)\n"}')
[ -z "$out" ] || fail "account_id logging is allowed silently: $out"

# Review 13.12: ordinary code with the words in names, strings or non-logging calls is
# not a logging leak; f-string placeholders are.
for code in 'fingerprint = sha256(str(telegram_id))' 'def print_profile(telegram_id):' \
            'sprint_users = [u.telegram_id for u in users]' 'blueprint.route("/tg/<telegram_id>")' \
            'logger.warning("telegram_id missing for account %s", account_id)' 'print(f"email sent")'; do
    out=$(gate "$REG" Write "$(jq -n --arg c "$code" '{file_path: "/x/app.py", content: $c}')")
    [ -z "$out" ] || fail "ordinary code must pass silently: $code -> $out"
done
out=$(gate "$REG" Write '{"file_path": "/x/app.py", "content": "logger.info(f\"user {telegram_id} joined\")"}')
[ "$(decision "$out")" = deny ] || fail "an f-string placeholder with telegram_id must be denied: $out"

# Second review: logger as an attribute, a value by dict key, Go/Ruby/shell forms and a
# call split over lines are logging leaks too.
for pair in 'app.py|self.logger.info("u %s", telegram_id)' 'app.py|logger.info("u %s", row["telegram_id"])' \
            'main.go|log.Printf("user %d", u.telegram_id)' 'job.rb|Rails.logger.info("u #{telegram_id}")' \
            'run.sh|echo "user $telegram_id"' 'app.py|logger.info(
    "user %s",
    telegram_id,
)'; do
    out=$(gate "$REG" Write "$(jq -n --arg p "/x/${pair%%|*}" --arg c "${pair#*|}" '{file_path: $p, content: $c}')")
    [ "$(decision "$out")" = deny ] || fail "must be denied: ${pair#*|} -> $out"
done
# Third review: prefixed logger names and Java/Rust/PHP forms are leaks; shell output into
# a file or the next command is data; a lone surrogate must not blank the content.
for pair in 'app.py|audit_logger.info("u", telegram_id)' 'App.java|System.out.println(telegram_id);' \
            'main.rs|println!("u {}", telegram_id);' 'index.php|error_log("u " . $telegram_id);'; do
    out=$(gate "$REG" Write "$(jq -n --arg p "/x/${pair%%|*}" --arg c "${pair#*|}" '{file_path: $p, content: $c}')")
    [ "$(decision "$out")" = deny ] || fail "must be denied: ${pair#*|} -> $out"
done
for code in 'echo "$telegram_id" > "$tmp/id"' 'echo "$INPUT" | jq -r .telegram_id'; do
    out=$(gate "$REG" Write "$(jq -n --arg c "$code" '{file_path: "/x/run.sh", content: $c}')")
    [ -z "$out" ] || fail "shell output into a file or a pipe is not logging: $code -> $out"
done
printf '%s' '{"hook_event_name": "PreToolUse", "tool_name": "Write", "tool_input": {"file_path": "/x/app.py", "content": "x = \"\ud800\"\nlogger.info(telegram_id)"}}' > "$TMP/surrogate.json"
out=$(RULE_REGISTRY="$REG" RULE_JOURNAL_DIR="$TMP/journal" bash "$GATE" < "$TMP/surrogate.json")
[ "$(decision "$out")" = deny ] || fail "a lone surrogate must not let a leak through: $out"

# The tail of an overlong (minified) line is judged.
python3 -c 'import json; print(json.dumps({"hook_event_name": "PreToolUse", "tool_name": "Write",
    "tool_input": {"file_path": "/x/min.js", "content": "var a=1;" * 5000 + "console.log(u.telegram_id);"}}))' > "$TMP/min.json"
out=$(RULE_REGISTRY="$REG" RULE_JOURNAL_DIR="$TMP/journal" bash "$GATE" < "$TMP/min.json")
[ "$(decision "$out")" = deny ] || fail "a violation at the end of a 40 KB line must be denied"
# A folder named spec or test above real code is not a test location.
out=$(gate "$REG" Write '{"file_path": "/x/spec/app.py", "content": "logger.info(telegram_id)"}')
[ "$(decision "$out")" = deny ] || fail "code under a folder named spec must be judged: $out"

# Write over an existing file judges only the new lines; re-indenting is not adding.
printf 'def f(telegram_id):\n    logger.info("u %%s", telegram_id)\n' > "$TMP/old.py"
out=$(gate "$REG" Write "$(jq -n --arg p "$TMP/old.py" '{file_path: $p, content: "def f(telegram_id):\n    logger.info(\"u %s\", telegram_id)\n    return 1\n"}')")
[ -z "$out" ] || fail "rewriting a file must not re-judge its old lines: $out"
out=$(gate "$REG" Edit '{"file_path": "/x/app.py", "old_string": "logger.info(telegram_id)", "new_string": "    if x:\n        logger.info(telegram_id)"}')
[ -z "$out" ] || fail "re-indenting an existing line is not adding it: $out"

# Test files hold samples on purpose and are skipped.
out=$(gate "$REG" Write '{"file_path": "/x/tests/test_log.py", "content": "logger.info(telegram_id)"}')
[ -z "$out" ] || fail "a test file must be skipped: $out"

# A write larger than one environment string (128 KiB) is judged in chunks, not waved through.
# The payload is built in a file: a 200 KB jq --arg would hit the same limit in the test.
python3 -c 'import json; print(json.dumps({"hook_event_name": "PreToolUse", "tool_name": "Write",
    "tool_input": {"file_path": "/x/big.py", "content": "x = 1\n" * 40000 + "logger.info(\"u %s\", telegram_id)"}}))' \
    > "$TMP/big.json"
out=$(RULE_REGISTRY="$REG" RULE_JOURNAL_DIR="$TMP/journal" bash "$GATE" < "$TMP/big.json")
[ "$(decision "$out")" = deny ] || fail "a 200 KB write with telegram_id logging must be denied: $(head -c 300 <<<"$out")"

# 400 rewritten similar lines (Codex whole-file shape) stay fast.
old=$(python3 -c 'print("".join(f"value_{i} = compute({i})\n" for i in range(400)))')
new=$(python3 -c 'print("".join(f"value_{i} = compute({i}, cache=True)\n" for i in range(400)))')
start=$SECONDS
gate "$REG" Edit "$(jq -n --arg o "$old" --arg n "$new" '{file_path: "/x/big.py", old_string: $o, new_string: $n}')" >/dev/null
[ $((SECONDS - start)) -lt 15 ] || fail "400 rewritten lines took $((SECONDS - start)) s"

# Fail closed: AR.011 off in the registry or the engine missing.
out=$(gate "$TMP/registry-off.yaml" Write '{"file_path": "/x/app.py", "content": "x = 1\n"}')
[ "$(decision "$out")" = deny ] || fail "a registry where AR.011 does not run must deny: $out"
out=$(jq -n '{hook_event_name: "PreToolUse", tool_name: "Write", tool_input: {file_path: "/x/app.py", content: "x = 1\n"}}' \
    | RULE_REGISTRY="$REG" PII_GATE_RULE_ENGINE="$TMP/missing-engine.sh" bash "$GATE")
[ "$(decision "$out")" = deny ] || fail "a missing engine must deny: $out"

echo "PASS: pii-write-gate judges added lines of code files and fails closed"
