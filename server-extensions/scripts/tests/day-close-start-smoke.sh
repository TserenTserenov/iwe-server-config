#!/usr/bin/env bash
# Smoke test for scripts/day-close-start.sh (WP-484, 16.12.2026).
# A throwaway IWE root with a stub wrapper on a local "origin" checks the output
# contract the Day Close skill relies on, the exit codes, the session id each
# agent gets, and that the printed mark command passes Kimi's receipt check
# (.codex/hooks/kimi_housekeeping.py) and the shared write classifier as an
# opening step.
# Run: bash scripts/tests/day-close-start-smoke.sh

set -uo pipefail
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
FIX=$(mktemp -d)
trap 'rm -rf "$FIX"' EXIT
# Never inherit the caller's workspace: the script must not touch the real one.
# IWE_SCRIPTS is then set to a foreign folder on purpose: Kimi runs with one.
unset IWE_ROOT IWE_SCRIPTS IWE_GOVERNANCE_REPO IWE_SESSION_ID CODEX_THREAD_ID CLAUDE_CODE_SESSION_ID
export HOME="$FIX/home"
mkdir -p "$HOME" "$FIX/iwe/scripts" "$FIX/origin/scripts"
ROOT="$FIX/iwe"
cp "$REPO/scripts/day-close-start.sh" "$ROOT/scripts/"
printf '#!/bin/bash\necho "$*" >> "%s/steps"\n' "$FIX" > "$ROOT/scripts/day-close-step-log.sh"
: > "$ROOT/scripts/session-guard.sh"

PASS=0; FAIL=0
check() {  # <name> <expected> <actual>
  if [ "$2" = "$3" ]; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); echo "FAIL: $1 (expected '$2', got '$3')"; fi
}

publish_wrapper() {  # <body after the MODE=context line>
  printf '# MODE=context\n%s\n' "$1" > "$FIX/origin/scripts/day-close-isolated.sh"
  git -C "$FIX/origin" add scripts/day-close-isolated.sh
  git -C "$FIX/origin" -c user.email=t@t -c user.name=t commit -qm wrapper
}
git -C "$FIX/origin" init -q -b main
publish_wrapper "[ \"\$1\" = --prepare ] || exit 9
mkdir -p $ROOT/.iwe-runtime/isolated-worktrees/dc
printf 'export DAY_CLOSE_WORKTREE=%s\n' $ROOT/.iwe-runtime/isolated-worktrees/dc > $FIX/vars
echo \"day-close-isolated: prepared; retain owner token for --context/--finish/--abort: interactive|1|2\" >&2
echo \"\$IWE_AGENT \${IWE_SESSION_ID:-none}\" > $FIX/seen
echo $FIX/vars"
git clone -q "$FIX/origin" "$ROOT/DS-my-strategy"

run() { env IWE_ROOT="$ROOT" "$@" bash "$ROOT/scripts/day-close-start.sh" --agent "${AGENT}" >"$FIX/out" 2>"$FIX/err"; echo $?; }

export IWE_SCRIPTS="$FIX/template/scripts"
mkdir -p "$IWE_SCRIPTS"; : > "$IWE_SCRIPTS/session-guard.sh"

AGENT=kimi; check "kimi exit" 0 "$(run)"
check "kimi stdout lines" 3 "$(wc -l < "$FIX/out" | tr -d ' ')"
check "token stays on stderr" 1 "$(grep -c 'retain owner token' "$FIX/err")"
check "vars path first" "$FIX/vars" "$(sed -n 1p "$FIX/out")"
check "copy line" "Рабочая копия: $ROOT/.iwe-runtime/isolated-worktrees/dc" "$(sed -n 2p "$FIX/out")"
read -r seen_agent seen_id < "$FIX/seen"
check "kimi agent passed" kimi "$seen_agent"
check "kimi gets a session id" 1 "$([ "$seen_id" != none ] && echo 1)"
check "step start logged" "start 0.5" "$(cat "$FIX/steps")"
check "foreign IWE_SCRIPTS ignored" 1 "$(grep -c "bash $ROOT/scripts/session-guard.sh open" "$FIX/out")"

# The printed mark, with a request number substituted, as Kimi sends it.
MARK=$(sed -n 's/^Отметка: //p' "$FIX/out" | sed 's/<номер запроса>/0123456789abcdef0123456789abcdef/')
VERDICT=$(IWE_WORKSPACE="$ROOT" python3 - "$REPO" "$ROOT" "$MARK" <<'EOF'
import shlex, sys
from pathlib import Path
repo, root, mark = sys.argv[1:]
sys.path[:0] = [repo + "/.codex/hooks", repo + "/.claude/hooks/lib"]
import kimi_housekeeping, write_call
inner = mark[1:-1].partition(" && ")[2]
action, reason, _ = kimi_housekeeping._day_marker_call(Path(root).resolve(), inner, shlex.split(inner))
print(action, reason, write_call.classify_bash(mark, root)[0])
EOF
)
check "kimi mark accepted by both checks" "open day-close bookkeeping" "$VERDICT"

AGENT=codex; check "codex without id" 1 "$(run)"
check "codex with id" 0 "$(run CODEX_THREAD_ID=t1)"
check "codex mark has no request number" 0 "$(grep -c 'kimi-call' "$FIX/out")"
IWE_SESSION_ID_GIVEN=given-1; AGENT=grok; run IWE_SESSION_ID="$IWE_SESSION_ID_GIVEN" >/dev/null
check "given session id kept" "grok ${IWE_SESSION_ID_GIVEN}" "$(cat "$FIX/seen")"
AGENT=someone; check "unknown agent" 2 "$(run)"

publish_wrapper 'echo "day-close-isolated: prior interactive state exists" >&2; exit 4'
AGENT=kimi; check "prepare refusal passed through" 4 "$(run)"
check "no mark after a refusal" 0 "$(grep -c '^Отметка' "$FIX/out")"

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
