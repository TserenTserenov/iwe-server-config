#!/usr/bin/env bash
# agent-admission-gate.sh -- Ritual and inbox admission for Codex and Kimi (WP-592 F6,
# pilot decision 08.12.2026). Runs only through the agents' guard adapters
# (.codex/hooks/guard_adapter.py, .codex/hooks/kimi_guard_adapter.py), which set
# IWE_AGENT; it is not in .claude/settings.json, so Claude Code keeps its own gates.
# The decision lives in lib/agent_admission.py; by default it only logs
# (.iwe-runtime/agent-admission.log) and blocks for an agent only while the file
# .iwe-runtime/agent-admission-enforce-<agent> exists.
#
# Contract: stdin is a Claude-format PreToolUse call. Prints a deny JSON or
# nothing; exit 0 either way (the adapters treat a crash as a deny).

set -uo pipefail
export PATH="/run/current-system/sw/bin:/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

HOOK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${HOOK_DIR}/../.." && pwd)"

case "${IWE_AGENT:-}" in
  codex*) AGENT=codex ;;
  kimi*) AGENT=kimi ;;
  *) cat >/dev/null; exit 0 ;;
esac

RESULT=$(python3 "${HOOK_DIR}/lib/agent_admission.py" check --agent "${AGENT}" --root "${ROOT_DIR}") || {
  echo "[agent-admission-gate] проверка не запустилась, вызов пропущен без неё" >&2
  exit 0
}
[ "$(printf '%s' "${RESULT}" | jq -r '.outcome // empty')" = "deny" ] || exit 0
REASON=$(printf '%s' "${RESULT}" | jq -r '.message // empty')
jq -n --arg reason "${REASON:-Изменение не допущено: нет открытой сессии, Ритуала или разбора почты.}" \
  '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: $reason}}'
