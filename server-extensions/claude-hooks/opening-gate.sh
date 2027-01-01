#!/usr/bin/env bash
# opening-gate.sh -- PreToolUse admission to the first change of a conversation:
# session, Ritual, WP mailbox, opening message, all in one refusal (WP-561 F125,
# pilot decision 01.01.2027). The decision lives in lib/opening_gate.py.
#
# A crash of the program lets the call through and says so: a broken check must
# never lock the pilot out. Test knob: IWE_INBOX_ADMISSION_PYTHON (interpreter).
set -uo pipefail
export PATH="/run/current-system/sw/bin:/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

HOOK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ANSWER=$("${IWE_INBOX_ADMISSION_PYTHON:-python3}" "${HOOK_DIR}/lib/opening_gate.py") || {
  RUNTIME_DIR="${IWE_RUNTIME_DIR:-${IWE_ROOT:-${HOME:-/nonexistent}/IWE}/.iwe-runtime}"
  echo "[opening-gate] ВНИМАНИЕ: проверка не запустилась, вызов пропущен без неё" >&2
  { mkdir -p "${RUNTIME_DIR}" && printf '%s event=internal_error allowed: program failed\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "${RUNTIME_DIR}/opening-gate.log"; } 2>/dev/null \
    || echo "[opening-gate] журнал в ${RUNTIME_DIR} не записан" >&2
  exit 0
}
[ -z "${ANSWER}" ] || printf '%s\n' "${ANSWER}"
exit 0
