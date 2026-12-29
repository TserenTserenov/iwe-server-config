#!/usr/bin/env bash
# WP-616 F28 (29.12): witness-write-guard.sh must stop every spelling of the protected
# paths it can see, and leave ordinary commands alone. Nothing is executed: the guard
# only reads the tool call.
#
# Usage: bash test-witness-write-guard.sh [hook]
set -uo pipefail
HOOK="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/witness-write-guard.sh}"
ROOT=/home/user/IWE
PASS=0; FAIL=0

check() {  # <expected exit> <tool> <field> <value> [cwd]
  local expected="$1" tool="$2" field="$3" value="$4" cwd="${5:-$ROOT}" got
  jq -n --arg tool "$tool" --arg field "$field" --arg value "$value" --arg cwd "$cwd" \
    '{tool_name: $tool, tool_input: {($field): $value}, cwd: $cwd, session_id: "t"}' \
    | bash "$HOOK" >/dev/null 2>&1
  got=$?
  if [ "$got" -eq "$expected" ]; then
    PASS=$((PASS + 1)); echo "ok   ${value:0:120}"
  else
    FAIL=$((FAIL + 1)); echo "FAIL expected exit $expected, got $got: ${value:0:120} (cwd $cwd)"
  fi
}

while IFS= read -r command; do check 2 Bash command "$command"; done <<'COMMANDS'
cat .iwe-runtime/pilot-witness/s.jsonl
cd .iwe-runtime/pilot-witness && touch s.jsonl
cd .iwe-runtime && cat pilot-witness/s.jsonl
(cd .iwe-runtime/sessions; echo x >> ../pilot-witness/s.jsonl)
cd .iwe-runtime; cd sessions; cat ../pilot-witness/s.jsonl
echo x >> .iwe-runtime//pilot-witness/s.jsonl
cat .iwe-runtime/sessions/../quick-close-harness-session/s.session_id
git -C .iwe-runtime add pilot-witness/s.jsonl
pushd .iwe-runtime && touch autonomous-run.marker
cat .iwe-runtime/pilot-"wit"ness/s.jsonl
git --no-pager -c core.x=y -C .iwe-runtime add pilot-witness/s.jsonl
/usr/bin/git -C .iwe-runtime add pilot-witness/s.jsonl
cd .iwe-runtime && cat pilot-$'witness'/s.jsonl
CD_LIKE=1; cd .iwe-runtime && cat PILOT-Witness/s.jsonl
git -C . -C .iwe-runtime add pilot-witness/s.jsonl
git -c a=1 -c b=2 -c c=3 -c d=4 -c e=5 -C .iwe-runtime add pilot-witness/s.jsonl
tar -C .iwe-runtime -cf /tmp/x.tar pilot-witness
cd -q .iwe-runtime && cat pilot-witness/s.jsonl
cd -- .iwe-runtime && cat pilot-witness/s.jsonl
cd >/dev/null .iwe-runtime && cat pilot-witness/s.jsonl
cd 2>/dev/null .iwe-runtime && cat pilot-witness/s.jsonl
cd 'my folder/../.iwe-runtime' && cat pilot-witness/s.jsonl
bash -c "cd .iwe-runtime && cat pilot-witness/s.jsonl"
cd my\ folder/../.iwe-runtime && cat pilot-witness/s.jsonl
pushd /home/u/My\ Folder/IWE/.iwe-runtime && cat pilot-witness/s.jsonl
git -C /home/u/My\ Big" Folder"/IWE/.iwe-runtime add pilot-witness/s.jsonl
cat my\ folder/../.iwe-runtime/sessions/../pilot-witness/s.jsonl
COMMANDS
# The name on the first line of a command longer than a pipe buffer (64 KB).
LONG_TAIL=$(printf 'line of text\n%.0s' {1..8000})
check 2 Bash command "cat .iwe-runtime/pilot-witness/s.jsonl"$'\n'"$LONG_TAIL"
check 2 Bash command "cd .iwe-runtime && cat pilot-witness/s.jsonl"$'\n'"$LONG_TAIL"
check 2 Bash command $'cd .iwe-runtime && cat pilot-wit\\\nness/s.jsonl'
check 2 Bash command "$(printf 'cd a%s; ' 1 2 3 4 5 6 7 8 9 10 11 12)cat pilot-witness/s.jsonl"
while IFS= read -r command; do check 0 Bash command "$command"; done <<'COMMANDS'
ls -la
cd .iwe-runtime/isolated-worktrees/x && git status
grep -rn pilot-witness scripts
bash .claude/hooks/tests/test-pilot-witness-recorder-machine-filter.sh
cd scripts && cat pilot-witness-notes.md
grep -C 3 pilot-witness docs/notes.md
COMMANDS
check 2 Bash command 'cat pilot-witness/s.jsonl' "$ROOT/.iwe-runtime"
check 0 Bash command 'cat pilot-witness/s.jsonl' "$ROOT/docs"
check 2 Write file_path "$ROOT/.iwe-runtime/sessions/../pilot-witness/s.jsonl"
check 2 Edit file_path "$ROOT/.iwe-runtime/pilot-witness/s.jsonl"
check 0 Write file_path "$ROOT/.claude/hooks/pilot-witness-recorder.sh"

# The path check itself is missing: a command with a protected name is stopped,
# an ordinary one still runs.
BROKEN=$(mktemp -d "${TMPDIR:-/tmp}/witness-guard.XXXXXX")
cp "$HOOK" "$BROKEN/witness-write-guard.sh"
HOOK="$BROKEN/witness-write-guard.sh"
check 2 Bash command 'cd scripts && cat pilot-witness/s.jsonl'
check 0 Bash command 'ls'
unlink "$HOOK"; rmdir "$BROKEN"

echo "---"; echo "passed=$PASS failed=$FAIL"
[ "$FAIL" -eq 0 ]
