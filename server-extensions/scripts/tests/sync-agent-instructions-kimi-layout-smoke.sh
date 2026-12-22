#!/usr/bin/env bash
# Smoke: sync-agent-instructions.sh moves the Kimi bootstrap to the top of AGENTS.md
# and keeps it and the tail marker inside Kimi's 32 KiB budget (WP-589 F29, 15.12.2026).
set -uo pipefail

SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/sync-agent-instructions.sh"
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILS=0
fail() { echo "FAIL: $*"; FAILS=$((FAILS + 1)); }

# A fixture root: core of the given size in CLAUDE.md, agent blocks with a bootstrap.
make_root() {
  local root="$1" core_bytes="$2"
  mkdir -p "$root"
  {
    echo '# CLAUDE'
    echo '<!-- SYNC-CORE-START -->'
    echo '## Core rule'
    python3 -c "import sys; print('x' * int(sys.argv[1]))" "$core_bytes"
    echo '<!-- SYNC-CORE-END -->'
  } > "$root/CLAUDE.md"
  cat > "$root/AGENTS-agent-blocks.md" <<'EOF'
<!-- AGENT-SPECIFIC-START -->
<!--
  fixture
-->

<!-- KIMI-BOOTSTRAP-START -->
## Сначала для Kimi

Bootstrap body: `awk '/^<!-- AGENT-BLOCKS-START -->$/{f=1;next} f' AGENTS.md`, last line `<!-- AGENT-BLOCKS-END -->`.
<!-- KIMI-BOOTSTRAP-END -->

## Tail section

Tail body.

Контрольное слово для Kimi: тест.
<!-- AGENT-SPECIFIC-END -->
EOF
}

run() { IWE_ROOT="$1" bash "$SCRIPT" "${@:2}"; }

# Pad the tail section by 5 KB and add a hidden section after it; with "yes" a short
# section goes first, so the long one is not the first agent section.
grow_tail() {
  python3 - "$1" "$2" <<'PY'
import sys
path, short_first = sys.argv[1], sys.argv[2] == "yes"
t = open(path, encoding="utf-8").read()
if short_first:
    t = t.replace("## Tail section", "## Short first\n\nok\n\n## Tail section")
t = t.replace("Tail body.", "Tail body.\n" + "y" * 5000 + "\n\n## Hidden section\n\nz")
open(path, "w", encoding="utf-8").write(t)
PY
}

# 1. Layout, one bootstrap, rebuild is byte-identical, check passes.
R="$TMP/ok"; make_root "$R" 100
run "$R" --force >/dev/null 2>"$R/err" || fail "build of a small file failed"
[ "$(grep -c '^## Сначала для Kimi$' "$R/AGENTS.md")" = 1 ] || fail "bootstrap heading not exactly once"
first=$(grep -n '^## ' "$R/AGENTS.md" | head -1 | cut -d: -f2-)
[ "$first" = "## Сначала для Kimi" ] || fail "bootstrap is not the first section: $first"
[ "$(tail -1 "$R/AGENTS.md")" = '<!-- AGENT-BLOCKS-END -->' ] || fail "file does not end with the tail end marker"
grep -q 'WARN' "$R/err" && fail "small file warned about the Kimi budget"
cp "$R/AGENTS.md" "$R/first"
run "$R" --force >/dev/null 2>&1
cmp -s "$R/first" "$R/AGENTS.md" || fail "second build differs from the first"
run "$R" --check >/dev/null 2>&1 || fail "check right after the build reports drift"

# 2. The tail command Kimi is told to run returns the tail ending with the end marker.
# The command is the one in AGENTS-agent-blocks.md, not a copy that could drift from it.
TAIL_AWK='/^<!-- AGENT-BLOCKS-START -->$/{f=1;next} f&&!/^Контрольное/{print;n++} END{exit !n}'
grep -qF "awk '$TAIL_AWK'" "$REPO/AGENTS-agent-blocks.md" || fail "tail command differs from AGENTS-agent-blocks.md"
out=$(awk "$TAIL_AWK" "$R/AGENTS.md") || fail "tail command failed"
printf '%s\n' "$out" | grep -q '^## Tail section$' || fail "tail lacks the agent section"
printf '%s\n' "$out" | grep -q 'Bootstrap body' && fail "tail repeats the bootstrap"
[ "$(printf '%s\n' "$out" | tail -1)" = '<!-- AGENT-BLOCKS-END -->' ] || fail "tail does not end with the end marker"
# Kimi learns the control word only from a file it sees whole: a word printed here would
# survive a compaction in the summary and skip the tail on the repeat (WP-592 F19).
printf '%s\n' "$out" | grep -q '^Контрольное' && fail "tail prints the control word line"

# 2c. The same command on the real AGENTS.md: the tail ends with the end marker and
# leaves out the control word line the file does have.
grep -q '^Контрольное слово для Kimi: ' "$REPO/AGENTS.md" || fail "real AGENTS.md: no control word line"
real=$(awk "$TAIL_AWK" "$REPO/AGENTS.md") || fail "real AGENTS.md: tail command failed"
[ "$(printf '%s\n' "$real" | tail -1)" = '<!-- AGENT-BLOCKS-END -->' ] || fail "real AGENTS.md: tail does not end with the end marker"
printf '%s\n' "$real" | grep -q '^Контрольное' && fail "real AGENTS.md: tail prints the control word line"

# 2b. Check and dry-run leave nothing behind in the root.
run "$R" --check >/dev/null 2>&1; run "$R" >/dev/null 2>&1
find "$R" -maxdepth 1 -name 'AGENTS.md.tmp.*' | grep -q . && fail "check or dry-run left a temp file in the root"

# 3. A hand edit of AGENTS.md is drift.
echo 'hand edit' >> "$R/AGENTS.md"
run "$R" --check >/dev/null 2>&1 && fail "check missed a hand edit"

# 4. Broken bootstrap section: build refuses, AGENTS.md is kept.
broken() {
  local name="$1" sed_expr="$2" rc
  local B="$TMP/$name"; make_root "$B" 100
  run "$B" --force >/dev/null 2>&1
  cp "$B/AGENTS.md" "$B/before"
  sed -i.orig "$sed_expr" "$B/AGENTS-agent-blocks.md"
  run "$B" --force >/dev/null 2>&1; rc=$?
  [ "$rc" = 4 ] || fail "$name: exit $rc, expected 4"
  run "$B" --check >/dev/null 2>&1; rc=$?
  [ "$rc" = 4 ] || fail "$name: --check exit $rc, expected 4"
  cmp -s "$B/before" "$B/AGENTS.md" || fail "$name: AGENTS.md changed"
}
broken missing '/KIMI-BOOTSTRAP/d'
broken duplicate 's/^## Tail section$/<!-- KIMI-BOOTSTRAP-START -->\
x\
<!-- KIMI-BOOTSTRAP-END -->/'
broken empty '/^Bootstrap body/d;/^## Сначала для Kimi$/d'
broken reversed 's/KIMI-BOOTSTRAP-START/KIMI-BOOTSTRAP-TMP/;s/KIMI-BOOTSTRAP-END/KIMI-BOOTSTRAP-START/;s/KIMI-BOOTSTRAP-TMP/KIMI-BOOTSTRAP-END/'

# 5. A core grown past the budget pushes the tail marker out: build refuses, file kept.
G="$TMP/grown"; make_root "$G" 100
run "$G" --force >/dev/null 2>&1; cp "$G/AGENTS.md" "$G/before"
make_root "$G" 33000
run "$G" --force >/dev/null 2>"$G/err"; rc=$?
[ "$rc" = 4 ] || fail "grown core: exit $rc, expected 4"
grep -q 'AGENT-BLOCKS-START' "$G/err" || fail "grown core: error does not name the tail marker"
cmp -s "$G/before" "$G/AGENTS.md" || fail "grown core: AGENTS.md changed"

# 5b. A long first agent section (the identity block) pushed past the budget: build refuses.
I="$TMP/identity"; make_root "$I" 30000
grow_tail "$I/AGENTS-agent-blocks.md" no
run "$I" --force >/dev/null 2>"$I/err"; rc=$?
[ "$rc" = 4 ] || fail "long first agent section: exit $rc, expected 4"
grep -q 'Tail section' "$I/err" || fail "long first agent section: error does not name it"

# 5c. Kimi CLI puts a source note ("<!-- From: <path> -->") before the file and counts it
# against the budget: a tail marker ending in the bytes the note takes is refused (WP-592 F19).
tail_marker_end() {
  python3 -c 'import sys; d=open(sys.argv[1],"rb").read(); m=b"\n<!-- AGENT-BLOCKS-START -->\n"; print(d.index(m)+len(m))' "$1"
}
N="$TMP/note"; make_root "$N" 100
run "$N" --force >/dev/null 2>&1
end=$(tail_marker_end "$N/AGENTS.md")
make_root "$N" $((100 + 32768 - 10 - end))
run "$N" --force >/dev/null 2>"$N/err"; rc=$?
[ "$rc" = 4 ] || fail "source note: tail marker 10 bytes under 32768, exit $rc, expected 4"
grep -q 'AGENT-BLOCKS-START' "$N/err" || fail "source note: error does not name the tail marker"

# 5d. The edge: the tail marker may end on the last byte kept for Kimi (the budget less the
# note for this path and the 128-byte reserve for longer paths), not one byte later.
E="$TMP/edge"; make_root "$E" 100
run "$E" --force >/dev/null 2>&1
end=$(tail_marker_end "$E/AGENTS.md")
edge=$(python3 -c 'import os, sys; print(32768 - len(f"<!-- From: {os.path.abspath(sys.argv[1])} -->\n".encode()) - 128)' "$E/AGENTS.md")
make_root "$E" $((100 + edge - end))
run "$E" --force >/dev/null 2>"$E/err" || fail "edge: tail marker ending on byte $edge refused: $(cat "$E/err")"
[ "$(tail_marker_end "$E/AGENTS.md")" = "$edge" ] || fail "edge: tail marker does not end on byte $edge"
make_root "$E" $((100 + edge - end + 1))
run "$E" --force >/dev/null 2>"$E/err"; rc=$?
[ "$rc" = 4 ] || fail "edge: tail marker one byte past byte $edge, exit $rc, expected 4"

# 6. A large file within coverage only warns and names the cut section.
L="$TMP/large"; make_root "$L" 30000
grow_tail "$L/AGENTS-agent-blocks.md" yes
run "$L" --force >/dev/null 2>"$L/err" || fail "large file: build failed"
grep -q 'WARN' "$L/err" || fail "large file: no budget warning"
grep -q 'обрезан внутри: ## Tail section' "$L/err" || fail "large file: cut section not named"

if [ "$FAILS" -eq 0 ]; then echo "OK: sync-agent-instructions Kimi layout smoke"; else echo "$FAILS failure(s)"; exit 1; fi
