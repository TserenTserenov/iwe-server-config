#!/usr/bin/env bash
# session-guard-open-wp-switch-smoke.sh -- WP-561 F104: opening another WP in the same
# conversation needs the pilot's consent (warn by default, refuse with the enforce file).
# Drives the real hook and the real guard; all state stays in a temporary IWE root.
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
GUARD="$ROOT_DIR/scripts/session-guard.sh"
HOOK="$ROOT_DIR/.claude/hooks/pilot-witness-recorder.sh"
TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/session-guard-wp-switch.XXXXXX")
trap 'rm -rf "$TEST_ROOT"' EXIT

for n in 561 700 701; do
    mkdir -p "$TEST_ROOT/DS-strategy/inbox/WP-$n"
    printf '%s\n' 'hypothesis_relation: "tests"' > "$TEST_ROOT/DS-strategy/inbox/WP-$n/WP-$n.md"
done

# A run from inside a live session must not leak its identity into the fixture.
for inherited in $(env | sed -n 's/^\(IWE_[A-Z_]*\)=.*/\1/p'); do unset "$inherited"; done
export CLAUDE_CODE_SESSION_ID="conv-switch"
export CODEX_THREAD_ID="conv-switch-codex"
slug_n=0
OUT=""
open_wp() {  # open_wp <wp> [agent]; sets OUT and returns the guard's status
    local rc=0
    slug_n=$((slug_n + 1))
    OUT=$(IWE_ROOT="$TEST_ROOT" IWE_GOVERNANCE_REPO="DS-strategy" IWE_FROZEN_CANONICAL_PATH="" \
        bash "$GUARD" open --wp "$1" --agent "${2:-claude-code}" --slug "switch-$slug_n" 2>&1) || rc=$?
    return "$rc"
}
pilot_says() {
    jq -cn --arg sid "$CLAUDE_CODE_SESSION_ID" --arg prompt "$1" '{session_id: $sid, prompt: $prompt}' \
        | IWE_ROOT="$TEST_ROOT" bash "$HOOK"
}
die() { echo "FAIL: $1" >&2; echo "$OUT" >&2; exit 1; }
warned() { printf '%s' "$OUT" | grep -q 'без согласия пилота'; }
marks_for() { grep -lx "wp: $1" "$TEST_ROOT"/.iwe-runtime/sessions/*.open 2>/dev/null | wc -l | tr -d ' '; }

open_wp WP-561 || die "first open must pass"
! warned || die "first WP of a conversation is not a switch"
open_wp WP-561 || die "same WP must pass"
! warned || die "same WP is not a switch"
echo "OK: first and same WP open silently"

open_wp WP-700 || die "warn mode must not refuse"
warned || die "switch without consent must warn"
echo "OK: switch without consent warns and opens"

# Closed marks still tell the guard which WP the conversation worked on last.
for mark in "$TEST_ROOT"/.iwe-runtime/sessions/*.open; do mv "$mark" "$mark.closed"; done
: > "$TEST_ROOT/.iwe-runtime/wp-switch-enforce"
rc=0; open_wp WP-701 || rc=$?
[ "$rc" -ne 0 ] || die "enforce mode must refuse a switch without consent"
[ "$(marks_for WP-701)" = 0 ] || die "refused open left a mark"
echo "OK: enforce mode refuses and leaves no mark"

pilot_says "сделайте РП-701"
jq -es '.[-1].switch.grant == [701]' "$TEST_ROOT/.iwe-runtime/pilot-witness/$CLAUDE_CODE_SESSION_ID.jsonl" >/dev/null \
    || die "the hook did not record the consent"
open_wp WP-701 || die "consented switch must pass"
! warned || die "consented switch must be silent"
grep -qx 'switch_from: WP-700' "$TEST_ROOT"/.iwe-runtime/sessions/*.open || die "mark lacks switch_from"
grep -q '^switch_consent_ts: ' "$TEST_ROOT"/.iwe-runtime/sessions/*.open || die "mark lacks the spent consent"
echo "OK: the pilot's order lets the switch through and is recorded in the mark"

rc=0; open_wp WP-700 || rc=$?
[ "$rc" -ne 0 ] || die "going back needs its own consent"
echo "OK: going back needs its own consent"

open_wp WP-700 codex || die "codex has its own marks: first open passes"
open_wp WP-561 codex || die "codex is never refused"
warned || die "codex switch must warn"
echo "OK: another agent family is warned, never refused"

[ "$(jq -s 'map(select(.verdict == "consented")) | length' "$TEST_ROOT/.iwe-runtime/wp-switch-observations.jsonl")" = 1 ] \
    || die "observations must record the consented switch"
echo "OK: switches are recorded in the observation log"

# A broken parser must neither block an open (even with enforcement) nor lose a pilot message.
mkdir "$TEST_ROOT/shim"
REAL_PYTHON=$(command -v python3)
printf '#!/bin/sh\ncase "$*" in *wp_switch_consent*) exit 1 ;; esac\nexec "%s" "$@"\n' "$REAL_PYTHON" \
    > "$TEST_ROOT/shim/python3"
chmod +x "$TEST_ROOT/shim/python3"
PATH="$TEST_ROOT/shim:$PATH" open_wp WP-561 || die "a broken check must not refuse an open"
printf '%s' "$OUT" | grep -q 'не отработала' || die "a broken check must say so"
PATH="$TEST_ROOT/shim:$PATH" pilot_says "сделайте РП-700"
jq -es '.[-1] | .text == "сделайте РП-700" and (has("switch") | not)' \
    "$TEST_ROOT/.iwe-runtime/pilot-witness/$CLAUDE_CODE_SESSION_ID.jsonl" >/dev/null \
    || die "a broken parser lost the pilot message"
echo "OK: a broken check warns and lets work continue"
echo "PASS: WP switch consent"
