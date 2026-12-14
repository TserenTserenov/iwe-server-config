#!/bin/bash
# path-rule-advice.sh — PreToolUse sender of path rules that advise (WP-592 F12 step 3).
#
# AR.105 (the entry point is what the build config names) had a check in rule-engine.sh but
# no caller, so it never ran. This hook is the caller: on Write/Edit/MultiEdit it sends the
# rules listed in path-rule-advice.rules to the rule engine and passes a warn back to the
# agent as a line "[AR.NNN] <reason>" in additionalContext.
#
# One hook for the agents whose client delivers that context to the model: Claude runs it
# directly; Codex through .codex/hooks/guard_adapter.py, which passes advice on from this
# file only (probe of 14.12: Codex 0.155 shows a PreToolUse additionalContext to the model).
# Kimi is not wired: kimi --print 1.43.0 showed the model neither PreToolUse nor
# PostToolUse output of an allowed call (probe of 14.12, 0 of 4).
#
# Contract (plan of 14.12, peer sessions 2026-12-14-02 and 2026-12-14-11, review of 14.12):
#   - always exit 0 with empty output or one valid JSON answer;
#   - deny only when the engine reports "<listed rule>:block"; an engine answer of
#     "block, rule none" is a technical failure: advice and a journal line, not a deny;
#   - a listed rule the engine does not run gets one advice per conversation;
#   - a file already advised in this conversation is not sent to the engine again, so the
#     engine's session warn log gets one line per (conversation, rule, file); without a
#     conversation id nothing is dropped and the journal says so. Hence a listed rule must
#     only advise (ok/warn): a rule that can block belongs in a gate of its own, not here;
#   - an advice is one line of bounded length: text from repository configs cannot add lines;
#   - every decision goes to a journal (~/logs/path-rule-advice), for the noise count.

set -uo pipefail
umask 077
export PATH="/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

HOOK_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ENGINE="${PATH_ADVICE_RULE_ENGINE:-$HOOK_DIR/rule-engine.sh}"
RULES_FILE="${PATH_ADVICE_RULES:-$HOOK_DIR/path-rule-advice.rules}"
STATE_ROOT="${PATH_ADVICE_STATE_DIR:-${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}/iwe-path-rule-advice-$(id -u)}"
LOG_DIR="${PATH_ADVICE_LOG_DIR:-$HOME/logs/path-rule-advice}"
AGENT="${IWE_AGENT:-claude-code}"
MAX_ADVICE_CHARS=600
# The engine runs in the agent's working folder: a json.py or yaml.py there must not be
# imported (Python 3.11+; -I would also hide a PyYAML installed in the user site).
export PYTHONSAFEPATH=1

ADVICE=()
TARGET=""
SESSION=""

journal() { # rule outcome detail
    mkdir -p "$LOG_DIR" 2>/dev/null || return 0
    jq -nc --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg agent "$AGENT" --arg session "$SESSION" \
        --arg rule "$1" --arg outcome "$2" --arg detail "$3" --arg path "$TARGET" \
        '{ts: $ts, agent: $agent, has_session: ($session != ""), rule: $rule, outcome: $outcome, path: $path, detail: $detail}' \
        >> "$LOG_DIR/$(date -u +%Y-%m-%d).jsonl" 2>/dev/null || true
}

digest() { printf '%s' "$1" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-32; }

# Markers per (conversation, key). Without a conversation id nothing is ever "seen", and a
# marker that cannot be written only means the advice may come again.
marker() { printf '%s/%s/%s' "$STATE_ROOT" "$(digest "$SESSION")" "$(digest "$1")"; }
seen() { [ -n "$SESSION" ] && [ -e "$(marker "$1")" ]; }
remember() {
    [ -n "$SESSION" ] || return 0
    local file dir
    file=$(marker "$1")
    dir=$(dirname "$file")
    if [ ! -d "$dir" ]; then
        # A new conversation: drop the state of conversations quiet for a week.
        find "$STATE_ROOT" -mindepth 1 -maxdepth 1 -type d -mtime +7 -exec rm -rf {} + 2>/dev/null
        mkdir -p "$dir" 2>/dev/null || return 0
    fi
    : > "$file" 2>/dev/null || true
}

one_line() { # text -> one line of at most MAX_ADVICE_CHARS characters (jq counts characters, not bytes)
    printf '%s' "$1" | tr '\r\n\t' '   ' | jq -Rrs --argjson n "$MAX_ADVICE_CHARS" '.[0:$n]'
}

advise() { # rule text key
    if seen "$3"; then
        journal "$1" deduped "$2"
        return
    fi
    remember "$3"
    ADVICE+=("[$1] $(one_line "$2")")
    journal "$1" advised "$2"
}

# --- which rules ---------------------------------------------------------------------------
# Read before the call is parsed: with nothing listed the hook costs one file read.

RULES=()
if [ -r "$RULES_FILE" ]; then
    while read -r rule event _ || [ -n "${rule:-}" ]; do
        rule=${rule%$'\r'}; event=${event%$'\r'}
        case "$rule" in ''|'#'*) continue ;; esac
        RULES+=("$rule $event")
    done < "$RULES_FILE"
fi
[ "${#RULES[@]}" -gt 0 ] || { cat >/dev/null; exit 0; }

# --- the call ------------------------------------------------------------------------------

INPUT=$(cat)
[ -n "$INPUT" ] || exit 0
# Separated by \x1f (not a tab: read collapses empty tab fields): real absolute path,
# conversation id, 1 if the write deletes or empties the whole file.
FIELDS=$(printf '%s' "$INPUT" | python3 -I -c '
import json, os, sys
try:
    data = json.load(sys.stdin)
except ValueError:
    sys.exit(3)
ti = data.get("tool_input") if isinstance(data.get("tool_input"), dict) else {}
path = ti.get("file_path") or ti.get("path") or ""
if data.get("hook_event_name") != "PreToolUse" or data.get("tool_name") not in ("Write", "Edit", "MultiEdit") \
        or not isinstance(path, str) or not path or "\x1f" in path or "\n" in path:
    sys.exit(3)
cwd = data.get("cwd") if isinstance(data.get("cwd"), str) and data.get("cwd") else os.getcwd()
path = os.path.realpath(os.path.join(cwd, os.path.expanduser(path)))
# Codex shows a deleted file as an Edit of the whole file to nothing: not a write to judge.
# Deleting a fragment (old_string is only part of the file) is still judged.
emptied = False
if data.get("tool_name") == "Edit" and ti.get("new_string") == "" and ti.get("old_string"):
    try:
        with open(path, encoding="utf-8", errors="replace", newline="") as f:  # Codex keeps CRLF
            emptied = f.read() == ti.get("old_string")
    except OSError:
        emptied = False
session = data.get("session_id") if isinstance(data.get("session_id"), str) else ""
print("\x1f".join((path, session.replace("\x1f", " ").replace("\n", " "), "1" if emptied else "0")))
' 2>/dev/null)
[ $? -eq 0 ] || exit 0
IFS=$'\x1f' read -r TARGET SESSION EMPTIED <<< "$FIELDS"
[ "$EMPTIED" = 1 ] && exit 0

DENY=""
for entry in "${RULES[@]}"; do
    read -r RULE EVENT <<< "$entry"
    case "$RULE" in
        AR.105) [[ "$(basename "$TARGET")" =~ ^(index|main|app)\.(ts|js|py|html)$ ]] || continue ;;
        *) journal "$RULE" unknown_rule "path-rule-advice.rules lists a rule this sender cannot filter"; continue ;;
    esac
    [ -n "$SESSION" ] || journal "$RULE" missing_conversation_id "repeats are not dropped"
    if seen "$RULE:$TARGET"; then
        journal "$RULE" deduped "advised earlier in this conversation"
        continue
    fi

    ACTIVE=$(bash "$ENGINE" active-rules "$EVENT" 2>/dev/null)
    if ! printf '%s' "$ACTIVE" | jq -e --arg r "$RULE" 'index($r)' >/dev/null 2>&1; then
        advise "$RULE" "правило включено в проверке записи, но механизм правил его не исполняет (нет привязки к проверке или списка правил) — совет не проверялся" "inactive:$RULE"
        continue
    fi
    CTX=$(jq -nc --arg p "$TARGET" --argjson new "$([ -e "$TARGET" ] && echo false || echo true)" '{target_path: $p, is_new_file: $new}')
    RESULT=$(CLAUDE_SESSION_ID="${SESSION:-default}" RULE_EVENT="$EVENT" RULE_CONTEXT="$CTX" bash "$ENGINE" dispatch 2>/dev/null)
    # Decided by this rule's entry in applied_rules only; the reason is the engine's final one,
    # which belongs to this rule only when rule_id names it.
    OUTCOME=$(printf '%s' "$RESULT" | jq -r --arg r "$RULE" '
        if (.verdict | type) != "string" then "invalid"
        elif ((.applied_rules // []) | index($r + ":block")) then "block"
        elif ((.applied_rules // []) | index($r + ":warn")) then "warn"
        elif ((.applied_rules // []) | index($r + ":ok")) then "ok"
        elif .verdict == "block" and .rule_id == "none" then "engine_failure"
        else "invalid" end' 2>/dev/null) || OUTCOME=invalid
    REASON=$(printf '%s' "$RESULT" | jq -r --arg r "$RULE" \
        'if .rule_id == $r then (.reason // "без пояснения") else "правило сработало, пояснение перекрыто другим правилом того же события" end' 2>/dev/null)
    case "$OUTCOME" in
        ok) journal "$RULE" ok "$REASON" ;;
        warn) advise "$RULE" "$REASON" "$RULE:$TARGET" ;;
        block) DENY="[$RULE] $(one_line "$REASON")"; journal "$RULE" denied "$REASON" ;;
        engine_failure) advise "$RULE" "проверка не отработала: $REASON" "failure:$RULE" ;;
        *) advise "$RULE" "механизм правил не дал разборчивого ответа — совет не проверялся" "failure:$RULE" ;;
    esac
done

if [ -n "$DENY" ]; then
    jq -n --arg reason "$DENY" \
        '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: $reason}}'
elif [ "${#ADVICE[@]}" -gt 0 ]; then
    jq -n --arg ctx "$(printf '%s\n' "${ADVICE[@]}")" \
        '{hookSpecificOutput: {hookEventName: "PreToolUse", additionalContext: ($ctx | rtrimstr("\n"))}}'
fi
exit 0
