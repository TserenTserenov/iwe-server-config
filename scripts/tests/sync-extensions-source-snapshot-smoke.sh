#!/usr/bin/env bash
# Verifies that sync-extensions.sh reads every delivered tree from the explicit
# immutable source snapshot instead of the shared ~/IWE checkout.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/sync-extensions-source.XXXXXX")
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

FIXTURE_REPO="$WORK/server"
SOURCE="$WORK/source"
mkdir -p "$FIXTURE_REPO/scripts" "$FIXTURE_REPO/server-extensions"
git -C "$FIXTURE_REPO" init -q
cp "$REPO_ROOT/scripts/sync-extensions.sh" "$FIXTURE_REPO/scripts/"

mkdir -p \
  "$SOURCE/scripts" \
  "$SOURCE/extensions" \
  "$SOURCE/.claude/skills/demo" \
  "$SOURCE/.claude/hooks" \
  "$SOURCE/.claude/scripts" \
  "$SOURCE/.claude/lib" \
  "$SOURCE/.claude/rules" \
  "$SOURCE/.claude/rules-lazy" \
  "$SOURCE/.claude/agents" \
  "$SOURCE/.claude/detectors" \
  "$SOURCE/.claude/bin" \
  "$SOURCE/.claude/config"
printf 'snapshot-script\n' > "$SOURCE/scripts/from-snapshot.sh"
printf 'snapshot-extension\n' > "$SOURCE/extensions/from-snapshot.txt"
printf 'snapshot-skill\n' > "$SOURCE/.claude/skills/demo/SKILL.md"
printf 'snapshot-hook\n' > "$SOURCE/.claude/hooks/hook.sh"
printf 'snapshot-claude-script\n' > "$SOURCE/.claude/scripts/tool.sh"
printf 'snapshot-subagent\n' > "$SOURCE/.claude/agents/demo-agent.md"
printf 'snapshot-detector\n' > "$SOURCE/.claude/detectors/detector_demo.sh"
printf 'snapshot-bin\n' > "$SOURCE/.claude/bin/demo-tool"
printf 'snapshot-config\n' > "$SOURCE/.claude/config/demo-config.sh"
printf 'snapshot-instructions\n' > "$SOURCE/CLAUDE.md"
printf 'snapshot-agent-instructions\n' > "$SOURCE/AGENTS.md"
printf 'snapshot-agent-blocks\n' > "$SOURCE/AGENTS-agent-blocks.md"

git -C "$SOURCE" init -q
git -C "$SOURCE" config user.email test@example.invalid
git -C "$SOURCE" config user.name test
git -C "$SOURCE" add -- scripts/from-snapshot.sh extensions/from-snapshot.txt \
  .claude/skills/demo/SKILL.md .claude/hooks/hook.sh .claude/scripts/tool.sh \
  .claude/agents/demo-agent.md .claude/detectors/detector_demo.sh .claude/bin/demo-tool \
  .claude/config/demo-config.sh \
  CLAUDE.md AGENTS.md AGENTS-agent-blocks.md
git -C "$SOURCE" commit -qm fixture
EXPECTED_SHA=$(git -C "$SOURCE" rev-parse HEAD)

cat > "$WORK/lint.sh" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$WORK/lint.sh"
cat > "$WORK/classifier.py" <<'EOF'
raise SystemExit(0)
EOF
# WP-568 Ф12: a failing iwe-notify sources check must warn, not stop the
# sync, and must scan only the delivered scripts tree.
cat > "$WORK/sources-check.sh" <<EOF
#!/usr/bin/env bash
printf '%s' "\$IWE_NOTIFY_SOURCES_DIRS" > "$WORK/sources-dirs"
exit 1
EOF

IWE_EXTENSIONS_SOURCE_ROOT="$SOURCE" \
SYNC_EXTENSIONS_LINT="$WORK/lint.sh" \
SYNC_EXTENSIONS_CLASSIFIER="$WORK/classifier.py" \
SYNC_EXTENSIONS_SOURCES_CHECK="$WORK/sources-check.sh" \
  bash "$FIXTURE_REPO/scripts/sync-extensions.sh" >/dev/null 2>"$WORK/sync.err"

test "$(cat "$WORK/sources-dirs")" = "$SOURCE/scripts"
grep -q 'WARN: вызов iwe-notify без доверенной строки' "$WORK/sync.err"

test "$(cat "$FIXTURE_REPO/server-extensions/ROOT_COMMIT_SHA")" = "$EXPECTED_SHA"
test "$(cat "$FIXTURE_REPO/server-extensions/scripts/from-snapshot.sh")" = snapshot-script
test "$(cat "$FIXTURE_REPO/server-extensions/extensions/from-snapshot.txt")" = snapshot-extension
test "$(cat "$FIXTURE_REPO/server-extensions/claude-skills/demo/SKILL.md")" = snapshot-skill
test "$(cat "$FIXTURE_REPO/server-extensions/claude-hooks/hook.sh")" = snapshot-hook
test "$(cat "$FIXTURE_REPO/server-extensions/claude-scripts/tool.sh")" = snapshot-claude-script
test "$(cat "$FIXTURE_REPO/server-extensions/claude-agents/demo-agent.md")" = snapshot-subagent
test "$(cat "$FIXTURE_REPO/server-extensions/claude-detectors/detector_demo.sh")" = snapshot-detector
test "$(cat "$FIXTURE_REPO/server-extensions/claude-bin/demo-tool")" = snapshot-bin
test "$(cat "$FIXTURE_REPO/server-extensions/claude-config/demo-config.sh")" = snapshot-config
test "$(cat "$FIXTURE_REPO/server-extensions/CLAUDE.md")" = snapshot-instructions
test "$(cat "$FIXTURE_REPO/server-extensions/AGENTS.md")" = snapshot-agent-instructions
test "$(cat "$FIXTURE_REPO/server-extensions/AGENTS-agent-blocks.md")" = snapshot-agent-blocks

rm "$SOURCE/AGENTS.md"
if IWE_EXTENSIONS_SOURCE_ROOT="$SOURCE" \
  SYNC_EXTENSIONS_LINT="$WORK/lint.sh" \
  SYNC_EXTENSIONS_CLASSIFIER="$WORK/classifier.py" \
  bash "$FIXTURE_REPO/scripts/sync-extensions.sh" >/dev/null 2>&1; then
  echo "FAIL: missing AGENTS source must not silently retain the old projection" >&2
  exit 1
fi

echo "PASS: sync-extensions uses the explicit source snapshot"
