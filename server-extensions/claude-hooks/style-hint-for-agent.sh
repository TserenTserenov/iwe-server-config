#!/bin/bash
# style-hint-for-agent.sh — the Claude style hook for other agents (WP-7 F309).
#
# Claude gets the communication style every turn from inject-communication-style.sh
# (UserPromptSubmit). Codex and Kimi got only AGENTS.md, so the style rules past
# A12/A14 never reached them. This wrapper runs the same hook for them:
#   --format json   Codex: same hookSpecificOutput.additionalContext JSON as Claude
#   --format plain  plain stdout with A0 and a style part (Kimi adds non-empty
#                   stdout of a UserPromptSubmit hook to the context)
#   --format line   Kimi: plain stdout, one style rule per prompt, all rules in
#                   turn. Kimi shows hook output to the pilot above the prompt, so a
#                   page of style text there is noise (WP-592, pilot's decision 15.12.2026)
# The transcript-based next-turn hint reads Claude transcripts only, so it is off.
# Fail-open: any error prints nothing extra and exits 0 (never blocks a prompt).
set -uo pipefail

FORMAT="json"
[ "${1:-}" = "--format" ] && FORMAT="${2:-json}"
HOOK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export CLAUDE_PROJECT_DIR="${CLAUDE_PROJECT_DIR:-$(cd "$HOOK_DIR/../.." && pwd)}"
export IWE_STYLE_NEXT_TURN_HINT=0
[ "$FORMAT" = "line" ] && export IWE_STYLE_ONE_LINE=1

OUT=$(bash "$HOOK_DIR/inject-communication-style.sh" 2>/dev/null) || OUT='{}'
case "$FORMAT" in
  plain|line) printf '%s' "$OUT" | jq -r '.hookSpecificOutput.additionalContext // empty' 2>/dev/null || true ;;
  *)     [ -n "$OUT" ] || OUT='{}'; printf '%s\n' "$OUT" ;;
esac
exit 0
