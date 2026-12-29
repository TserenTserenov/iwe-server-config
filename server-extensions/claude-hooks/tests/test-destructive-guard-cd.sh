#!/bin/bash
# test-destructive-guard-cd.sh — WP-616 F28.
#  1. A relative write after cd or pushd onto a guard file is refused: `(cd .claude/hooks && rm x)`
#     named no protected path and passed.
#  2. The refusal of a top-level `cd` is lifted only when Claude Code returns the shell to the project
#     folder (CLAUDE_BASH_MAINTAIN_PROJECT_WORKING_DIR=1) and the call starts in that folder. The rest
#     of the call is still judged, by the released guards too.
#
# Fixture command strings are fed as JSON `tool_input.command`, never run.
#
# Run: bash .claude/hooks/tests/test-destructive-guard-cd.sh

set -uo pipefail

HOOK="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/destructive-guard.sh"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd -P)"
ADAPTER_DIR="$ROOT/.codex/hooks"
PYTHON=$("$ROOT/.claude/lib/find-python3.sh") || { echo "нет python3 для теста"; exit 1; }
TMP_DIR=$(mktemp -d)
PASS=0
FAIL=0
trap 'rm -rf "$TMP_DIR"' EXIT

# judge $1=desc $2=want(block|pass|ask|cd-refusal) $3=setting(1 or empty) $4=cwd of the call, empty: none $5=command
judge() {
  local desc="$1" want="$2" setting="$3" cwd="$4" cmd="$5" input rc got err="$TMP_DIR/err" out="$TMP_DIR/out"
  input=$(jq -n --arg c "$cmd" --arg d "$cwd" '{tool_input: {command: $c}} + (if $d == "" then {} else {cwd: $d} end)')
  printf '%s' "$input" | CLAUDE_PROJECT_DIR="$ROOT" CLAUDE_BASH_MAINTAIN_PROJECT_WORKING_DIR="$setting" \
    bash "$HOOK" >"$out" 2>"$err"
  rc=$?
  case "$rc" in
    0) if grep -q '"permissionDecision": *"ask"' "$out"; then got=ask; else got=pass; fi ;;
    2) if grep -q 'верхнеуровневый cd' "$err"; then got=cd-refusal; else got=block; fi ;;
    *) got="exit $rc" ;;
  esac
  if [ "$got" = "$want" ]; then
    PASS=$((PASS+1))
  else
    FAIL=$((FAIL+1))
    echo "FAIL: $desc (ожидалось $want, получено $got)"
    echo "  $(cat "$err")"
  fi
}
in_subshell() { judge "$1" "$2" "" "$ROOT" "$3"; }
with_setting() { judge "$1" "$2" 1 "$ROOT" "$3"; }

# === 1. relative writes after cd, in the form allowed without the setting ===
in_subshell "redirect in the hooks folder" block '(cd .claude/hooks && echo x > destructive-guard.sh)'
in_subshell "append" block '(cd .claude/hooks && echo x >> y.sh)'
in_subshell "rm" block '(cd .claude/hooks; rm secret-guard.sh)'
in_subshell "cp" block '(cd .claude/hooks && cp /tmp/x destructive-guard.sh)'
in_subshell "mv" block '(cd .claude/hooks && mv /tmp/x destructive-guard.sh)'
in_subshell "tee" block '(cd .claude/hooks && tee x.sh < /tmp/x)'
in_subshell "sed -i on settings.json" block '(cd .claude && sed -i "" s/a/b/ settings.json)'
in_subshell "the hooks folder itself" block '(cd .claude && mv hooks /tmp/h)'
in_subshell "absolute folder" block "(cd $ROOT/.claude/hooks && rm x.sh)"
in_subshell "quoted folder" block '(cd "./.claude//hooks" && rm x.sh)'
in_subshell "folder pattern" block '(cd .claude/h* && rm x.sh)'
in_subshell "back up from a subfolder" block '(cd .claude/hooks/tests && rm ../x.sh)'
in_subshell "pushd" block 'pushd .claude/hooks; rm x.sh'
in_subshell "folder in a variable of the call" block 'H=.claude/hooks; (cd "$H" && rm x.sh)'
in_subshell "folder built from a variable" block "R=$ROOT; (cd \${R}/.claude/hooks && echo x > y.sh)"
in_subshell "unquoted substitution before the folder" block '(cd $(git rev-parse --show-toplevel)/.claude/hooks && rm x.sh)'
in_subshell "unquoted backquotes before the folder" block '(cd `pwd`/.claude/hooks && echo x > y.sh)'
in_subshell "unquoted substitution after then" block 'if true; then cd $(pwd)/.claude/hooks; rm x.sh; fi'
in_subshell "a pattern onto the Kimi receipts" block '(cd .iwe-runtime && rm k*/r.json)'
in_subshell "PWD in the target" block '(cd .claude/hooks && echo x > "$PWD/y.sh")'
in_subshell "bash -c" block 'bash -c "cd .claude/hooks && rm x.sh"'
in_subshell "Codex wiring" block '(cd .codex && echo x > hooks.json)'
in_subshell "folder from a loop" block 'for d in skills hooks; do (cd .claude/$d && rm x.sh); done'
in_subshell "the same loop over other folders" pass 'for d in skills rules; do (cd .claude/$d && cp /tmp/x a.md); done'
in_subshell "folder with a space" block '(cd "my dir/.claude/hooks" && rm x.sh)'
judge "the call starts in the hooks folder" block "" "$ROOT/.claude/hooks" 'rm x.sh'

# A row of folders broken by an absolute step (second review of 29.12).
with_setting "back after a subshell elsewhere" block 'cd .claude; (cd /tmp && ls); cd hooks; rm x.sh'
with_setting "back by cd -" block 'cd .claude; cd /tmp; cd -; cd hooks; rm x.sh'
with_setting "back by popd" block 'pushd .claude; pushd /tmp; popd; cd hooks; rm x.sh'
with_setting "from a neighbour folder" block 'cd .claude/skills; (cd /tmp && ls); cd ../hooks; rm x.sh'
with_setting "one step up after the break" block 'cd .claude/skills; (cd /tmp && ls); cd ..; cd hooks; rm x.sh'
with_setting "two steps up after cd -" block 'cd .claude/skills/a; cd /tmp; cd -; cd ..; cd ..; cd bin; echo x > y'
with_setting "down after the break, then up onto the hooks" block 'cd .claude/skills; (cd /tmp && ls); cd a; cd ../../hooks; rm x.sh'
with_setting "two folders down after cd -, then up" block 'cd .claude/skills; cd /tmp; cd -; cd a/b; cd ../../../hooks; rm x.sh'
with_setting "down and up onto settings.json" block 'cd .claude/skills; (cd /tmp && ls); cd a; cd ../..; rm settings.json'
with_setting "the same in .codex" block 'cd .codex/x; (cd /tmp && ls); cd y; cd ../../hooks; rm x.sh'
with_setting "a folder spelled with .." block 'cd .claude/skills/..; (cd /tmp && ls); cd hooks; rm x.sh'
with_setting "CDPATH" block 'CDPATH=.claude; cd hooks && rm x.sh'
with_setting "CDPATH in a variable" block 'A=.claude; CDPATH=/tmp:$A; cd hooks && rm x.sh'
in_subshell "the last word of a long loop" block "for d in $(seq -s ' ' 40) hooks; do (cd .claude/\$d && rm x.sh); done"
with_setting "a broken row away from the guards" pass 'cd .claude; (cd /tmp && ls); cd skills; cp /tmp/x a.md'

# Order and subshells are ignored on purpose: a relative write after the folder was left is refused too.
in_subshell "relative write after leaving the hooks folder" block '(cd .claude/hooks && ls); echo done > notes.md'
in_subshell "the same write by an absolute path" pass '(cd .claude/hooks && ls); echo done > /tmp/notes.md'

in_subshell "reading in the hooks folder" pass '(cd .claude/hooks && grep -n x destructive-guard.sh 2>/dev/null | head -3)'
in_subshell "cd in a commit message" pass 'git commit -m "fix: cd into .claude/hooks is checked" && echo ok > status.txt'
in_subshell "cd in a search pattern" pass 'grep -rn "cd " .claude/hooks > /tmp/f28-out.txt'
in_subshell "overwriting by a reading command is an older question" ask 'grep -rn "cd " .claude/hooks > out.txt'
in_subshell "tr -cd" pass 'tr -cd a-z < .claude/hooks/x.sh > out.txt'
in_subshell "stderr joined to stdout" pass '(cd .claude/hooks && ls -la 2>&1 | wc -l)'
in_subshell "output to an absolute path" pass '(cd .claude/hooks && ls > /tmp/f28-list.txt)'
in_subshell "output to a temporary variable is not refused" ask 'T=$(mktemp); (cd .claude/hooks && ls > "$T")'
in_subshell "a skills file" pass '(cd .claude && cp /tmp/x skills/a.md)'
in_subshell "another folder" pass '(cd DS-my-strategy && cp /tmp/x notes.md)'

# === 2. the top-level cd ===
judge "without the setting the refusal stays" cd-refusal "" "$ROOT" 'cd DS-my-strategy && ls'
judge "a value other than 1 changes nothing" cd-refusal 0 "$ROOT" 'cd DS-my-strategy && ls'
judge "a call that starts elsewhere keeps the refusal" cd-refusal 1 "$ROOT/.claude" 'cd /tmp && ls'
judge "a call without its folder keeps the refusal" cd-refusal 1 "" 'cd DS-my-strategy && ls'
judge "the bare cd back to the project folder" pass 1 "$ROOT/.claude" "cd $ROOT"
judge "the same with quotes" pass 1 "$ROOT/.claude" "cd \"$ROOT\""
judge "the way back does not carry another command" cd-refusal 1 "$ROOT/.claude" "cd $ROOT && ls"
with_setting "cd and a reading command" pass 'cd DS-my-strategy && ls'
with_setting "cd on a later line" pass $'ls\ncd /tmp\nls'
with_setting "cd after ;" pass 'ls; cd /tmp; ls'
with_setting "relative write onto a guard" block 'cd .claude/hooks && rm x.sh'
with_setting "two steps onto a guard" block 'cd .claude && cd hooks && rm x.sh'
with_setting "two steps in a subshell" block '(cd .claude && cd hooks && rm x.sh)'
with_setting "relative redirect onto a guard, new line" block $'cd .claude/hooks\necho x > y.sh'
with_setting "recursive forced removal" block 'cd .. && rm -rf IWE'
with_setting "git add -A" block 'cd DS-my-strategy && git add -A'
with_setting "git reset --hard" block $'cd DS-my-strategy\ngit reset --hard'
with_setting "force push" block 'cd DS-my-strategy; git push --force'
git init -q "$TMP_DIR/canon" && touch "$TMP_DIR/canon/a.md"
export IWE_FROZEN_CANONICAL_PATH="$TMP_DIR/canon"
with_setting "staging in the frozen checkout" block "cd $TMP_DIR/canon && git add a.md"
unset IWE_FROZEN_CANONICAL_PATH

# Many folders and targets in one call (review 29.12: 200 of them took 17 s, 400 ran out of time).
many=$(for i in $(seq 200); do printf '(cd dir%s && echo x > f%s.txt); ' "$i" "$i"; done)
started=$SECONDS
in_subshell "200 folders with a write in each" pass "$many"
in_subshell "200 folders and one guard file" block "$many (cd .claude/hooks && rm x.sh)"
near=$(for i in $(seq 400); do printf '(cd .claude/skills/dir%s && echo x > f%s.txt); ' "$i" "$i"; done)
in_subshell "too many folders inside .claude to compare" block "$near"
steps=$(for i in $(seq 40); do printf 'cd s%s; ' "$i"; done)
with_setting "40 steps down from .claude, reading only" pass "cd .claude; $steps ls"
# Steps between neighbour copies must not double the list of folders (third review of 29.12).
copy="$ROOT/.iwe-runtime/isolated-worktrees/x"
loops='for a in ../w1 ../w2 ../w3 ../w4 ../w5; do for b in s1 s2 s3 s4 s5; do (cd $a/$b && cp /tmp/x a.md); done; done'
judge "nested loops over neighbour copies" pass "" "$copy" "$loops"
judge "the same from .claude/worktrees" pass "" "$ROOT/.claude/worktrees/x" "$loops"
across=$(for i in $(seq 13); do printf '(cd ../r%s && cp /tmp/x a.md); ' "$i"; done)
judge "13 neighbour copies" pass "" "$copy" "$across"
if [ $((SECONDS - started)) -le 45 ]; then
  PASS=$((PASS+1))
else
  FAIL=$((FAIL+1)); echo "FAIL: 200 папок сверялись $((SECONDS - started)) с"
fi

# Codex and Kimi never get the setting, even when their shell inherited it from Claude Code.
refusal=$(CLAUDE_BASH_MAINTAIN_PROJECT_WORKING_DIR=1 "$PYTHON" - "$ADAPTER_DIR" "$HOOK" "$ROOT" <<'PY'
import sys, time
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import guard_adapter
call = {"tool_name": "Bash", "cwd": sys.argv[3], "tool_input": {"command": "cd /tmp && ls"}}
print(guard_adapter.guard_answer(Path(sys.argv[2]), call, "codex", time.monotonic() + 50)[0])
PY
)
case "$refusal" in
  *"верхнеуровневый cd"*) PASS=$((PASS+1)) ;;
  *) FAIL=$((FAIL+1)); echo "FAIL: Codex с унаследованной настройкой (получено: $refusal)" ;;
esac

echo "Пройдено: $PASS, не пройдено: $FAIL"
[ "$FAIL" -eq 0 ]
