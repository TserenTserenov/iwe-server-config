#!/bin/bash
# pii-write-gate.sh — PreToolUse sender for AR.011 (Security Gate: PII, payment
# credentials, secrets), WP-592 F12 step 2.
#
# AR.011 has had a check (rule-engine.sh::check_security_gate) since WP-272, but
# no hook ever emitted its event, so it never ran. This hook is that sender: on
# Write/Edit/MultiEdit of a code file it passes only the lines the agent adds to
# the rule engine as `pii_touch_attempt` and turns the verdict into the hook
# answer.
#
# "Added" = a line whose stripped text is not among the stripped lines it
# replaces (Edit/MultiEdit: old_string; Write: the file on disk). Moving or
# re-indenting an existing line is not adding it, and an old logging call does
# not block later edits of its file. Test files and fixtures are not judged:
# they hold samples on purpose.
#
# One hook for three agents: Claude runs it directly; Codex through
# .codex/hooks/guard_adapter.py (apply_patch arrives as Edit with the whole file
# before and after); Kimi through kimi_guard_adapter.py (WriteFile and
# StrReplaceFile arrive as Write and Edit). The adapters pass on a deny only:
# a warn reaches Claude alone.
#
# Verdicts: block -> deny; warn -> allowed, the reason goes back to the agent;
# ok -> silent. For a code file the gate fails closed: if the engine, the
# registry or AR.011 itself cannot run, the write is denied with the cause
# (CLAUDE.md "Protective Procedure Fallback": only the affected action stops).
# The added text goes to the engine in chunks: RULE_CONTEXT is one environment
# string, and Linux caps one at 128 KiB.

set -uo pipefail
umask 077
export PATH="/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

HOOK_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ENGINE="${PII_GATE_RULE_ENGINE:-$HOOK_DIR/rule-engine.sh}"

deny() {
    jq -n --arg reason "$1" \
        '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: $reason}}'
    exit 0
}

INPUT=$(cat)
[ -z "$INPUT" ] && exit 0

CHUNKS=$(mktemp -d "${TMPDIR:-/tmp}/pii-write-gate.XXXXXX") || deny "AR.011: не удалось создать временную папку проверки — запись остановлена"
trap 'rm -rf "$CHUNKS"' EXIT

# Writes one JSON context per chunk into $CHUNKS and prints the number of chunks
# (0: nothing to judge). Exit 3: not a code write, skip.
COUNT=$(printf '%s' "$INPUT" | python3 -c '
import collections, json, os, re, sys

CODE_EXT = (".py", ".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs", ".go", ".rb",
            ".java", ".kt", ".rs", ".php", ".sh", ".bash")
# Only the conventional test locations: a "tests"/"__tests__"/"fixtures" folder or a
# test file name (test_x.py, x_test.go, x.test.ts, x.spec.js). A folder named "test"
# or "spec" higher up is not enough: real code lives under such names too.
TEST_PATH = re.compile(r"(^|/)(tests|__tests__|fixtures)/|(^|/)test_[^/]*\.py$|_test\.(py|go)$|\.(test|spec)\.[jt]sx?$")
CHUNK_BYTES = 60000

def added(old, new):
    pool = collections.Counter(l.strip() for l in (old or "").splitlines())
    out = []
    for line in (new or "").splitlines():
        key = line.strip()
        if pool[key] > 0:
            pool[key] -= 1
        elif key:
            out.append(line)
    return out

data = json.load(sys.stdin)
tool = data.get("tool_name", "")
ti = data.get("tool_input") or {}
path = ti.get("file_path") or ti.get("path") or ""
if (data.get("hook_event_name") != "PreToolUse" or tool not in ("Write", "Edit", "MultiEdit")
        or not path.lower().endswith(CODE_EXT) or TEST_PATH.search(path)):
    sys.exit(3)
if tool == "Write":
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            on_disk = f.read()
    except FileNotFoundError:
        on_disk = ""
    lines = added(on_disk, ti.get("content"))
elif tool == "Edit":
    lines = added(ti.get("old_string"), ti.get("new_string"))
else:
    lines = [l for e in (ti.get("edits") or []) for l in added(e.get("old_string"), e.get("new_string"))]

def pieces(line, width=15000, overlap=500):
    # An overlong line (minified code) becomes overlapping pieces of at most 60 KB in
    # UTF-8, so a call in its tail is still judged and none is lost at a seam.
    if len(line) <= width:
        return [line]
    return [line[i:i + width] for i in range(0, len(line), width - overlap)]

chunks, cur, size = [], [], 0
for piece in (p for line in lines for p in pieces(line)):
    n = len(piece.encode("utf-8", "surrogatepass")) + 1
    if cur and size + n > CHUNK_BYTES:
        chunks.append(cur); cur, size = [], 0
    cur.append(piece); size += n
if cur:
    chunks.append(cur)
for i, chunk in enumerate(chunks):
    with open(os.path.join(sys.argv[1], f"{i:05d}.json"), "w", encoding="utf-8") as f:
        # ASCII escapes: a lone surrogate in the agent text must not break the write.
        json.dump({"file_path": path, "content_snippet": "\n".join(chunk)}, f)
print(len(chunks))
' "$CHUNKS" 2>/dev/null)
rc=$?
[ "$rc" -eq 3 ] && exit 0
[ "$rc" -eq 0 ] || deny "AR.011: проверка персональных данных не смогла разобрать запись (pii-write-gate.sh) — запись остановлена"
[ "$COUNT" = 0 ] && exit 0

[ -x "$ENGINE" ] || deny "AR.011: механизм правил не найден (${ENGINE}) — запись файла с кодом остановлена"
RULE_REGISTRY="${RULE_REGISTRY:-$HOOK_DIR/../rules-registry.yaml}"
[ -r "$RULE_REGISTRY" ] || deny "AR.011: список правил не найден (${RULE_REGISTRY}) — запись файла с кодом остановлена"
export RULE_REGISTRY

WARNINGS=()
for ctx_file in "$CHUNKS"/*.json; do
    CTX=$(cat "$ctx_file")
    [ -n "$CTX" ] || deny "AR.011: пустой контекст проверки — запись файла с кодом остановлена"
    RESULT=$(RULE_EVENT="pii_touch_attempt" RULE_CONTEXT="$CTX" "$ENGINE" dispatch 2>/dev/null) ||
        deny "AR.011: механизм правил завершился с ошибкой — запись файла с кодом остановлена"
    # The verdict counts only if AR.011 itself ran: "no rules match" means the rule
    # is off in the registry, which for this gate is a failure, not a pass.
    CHECKED=$(printf '%s' "$RESULT" | jq -r '
      if (.verdict | IN("ok", "warn", "block")) and ((.applied_rules // []) | map(split(":")[0]) | index("AR.011"))
      then .verdict else "invalid" end' 2>/dev/null) || CHECKED=invalid
    REASON=$(printf '%s' "$RESULT" | jq -r '.reason // "без пояснения"' 2>/dev/null)
    case "$CHECKED" in
        ok) ;;
        warn) WARNINGS+=("$REASON") ;;
        block) deny "AR.011 (персональные данные): ${REASON}" ;;
        *) deny "AR.011: правило не отработало (нет в списке правил или неверный ответ механизма) — запись файла с кодом остановлена" ;;
    esac
done

if [ "${#WARNINGS[@]}" -gt 0 ]; then
    jq -n --arg ctx "AR.011 (персональные данные): ${WARNINGS[0]}" \
        '{hookSpecificOutput: {hookEventName: "PreToolUse", additionalContext: $ctx}}'
fi
exit 0
