#!/usr/bin/env bash
# day-close-start.sh -- step 0.5 of the Day Close skill as one call of a standard
# script (WP-484, 16.12.2026): logs the step start, fetches the owner-checking
# wrapper day-close-isolated.sh from origin/main of the governance repository and
# runs its --prepare, then prints the exact command that opens the Day Close mark
# inside the isolated copy that --prepare created.
#
# Why a script and not the inline block it replaces: the admission check of Kimi
# and Codex (.claude/hooks/lib/agent_admission.py, WP-592 F6, enforced since
# 11.12) refuses every write of a conversation that has no session mark yet, and
# the Day Close mark can only be opened inside the copy that --prepare creates
# (the main checkout is frozen for it). The inline block (case, $(...), mktemp)
# is a write to that check, so following the skill a Kimi or Codex Day Close was
# refused (Kimi, 11, 12 and 16.12). .claude/hooks/lib/write_call.py lists this script among the
# opening steps, like `session-guard.sh open`; every call after the mark is
# checked as before.
#
# Usage: day-close-start.sh --agent claude-code|codex|kimi|hermes|grok
# Output: --prepare's own (the owner token on stderr, the vars file on stdout),
# then two lines on stdout: «Рабочая копия: <path>» and «Отметка: <command>».
# Exit: --prepare's code on its failure; 1 when the wrapper cannot be fetched or
# the copy cannot be read back; 2 on a usage error.

set -uo pipefail

IWE_ROOT="${IWE_ROOT:-$HOME/IWE}"
GOV_REPO="${IWE_ROOT}/${IWE_GOVERNANCE_REPO:-DS-my-strategy}"
# The scripts beside this one, never the caller's IWE_SCRIPTS: an editor started
# before 06.12 still hands its agents the template's folder there, and the admission
# check refuses a mark opened by that guard (Kimi, 17.12).
SCRIPTS=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd) || exit 1
export IWE_SCRIPTS="$SCRIPTS"

[ "$#" -eq 2 ] && [ "$1" = "--agent" ] || {
  echo "usage: day-close-start.sh --agent claude-code|codex|kimi|hermes|grok" >&2
  exit 2
}
AGENT="$2"

# The conversation id travels into --prepare through the environment, as the
# inline block did: Claude Code and Codex get it from their harness, Kimi,
# Hermes and Grok have none and pass IWE_SESSION_ID (or get a fresh one).
case "$AGENT" in
  claude-code) [ -n "${CLAUDE_CODE_SESSION_ID:-}" ] || { echo "STOP: номер беседы Claude Code не передан в shell" >&2; exit 1; } ;;
  codex) [ -n "${CODEX_THREAD_ID:-}" ] || { echo "STOP: номер беседы Codex не передан в shell" >&2; exit 1; } ;;
  kimi|hermes|grok)
    if [ -z "${IWE_SESSION_ID:-}" ]; then
      IWE_SESSION_ID=$(python3 -c 'import uuid; print(uuid.uuid4())') || exit 1
    fi
    export IWE_SESSION_ID ;;
  *) echo "STOP: неизвестный агент закрытия дня: ${AGENT}" >&2; exit 2 ;;
esac
export IWE_AGENT="$AGENT"

bash "${SCRIPTS}/day-close-step-log.sh" start 0.5

WRAPPER=$(mktemp) || exit 1
trap 'rm -f "$WRAPPER"' EXIT
if ! git -C "$GOV_REPO" fetch -q origin main ||
   ! git -C "$GOV_REPO" show origin/main:scripts/day-close-isolated.sh > "$WRAPPER" ||
   ! grep -q 'MODE=context' "$WRAPPER"; then
  echo "STOP: не удалось получить обёртку с проверкой владельца" >&2
  exit 1
fi

VARS=$(bash "$WRAPPER" --prepare)
RC=$?
[ -n "$VARS" ] && printf '%s\n' "$VARS"
[ "$RC" -eq 0 ] || exit "$RC"

# From here on --prepare has succeeded: the copy and the host lock exist, so a
# stop must say how to cancel them, or the lock stays until someone notices.
stop_prepared() {
  echo "STOP: ${1}. Подготовка уже прошла: отменить её — bash ${IWE_ROOT}/.iwe-runtime/day-close-interactive.sh --abort '<токен выше>'" >&2
  exit 1
}

# The vars file was written by --prepare a moment ago; only the copy path is read.
# shellcheck source=/dev/null
WORKTREE=$(. "$VARS" && printf '%s' "${DAY_CLOSE_WORKTREE:-}") || WORKTREE=""
[ -n "$WORKTREE" ] && [ -d "$WORKTREE" ] || stop_prepared "путь рабочей копии не прочитан из ${VARS}"
# Printed unquoted and unresolved: Kimi's receipt check compares the command with
# shlex.join of its words and wants a path ending in scripts/session-guard.sh.
GUARD="${SCRIPTS}/session-guard.sh"
for path in "$WORKTREE" "$GUARD"; do
  [[ "$path" =~ ^/[A-Za-z0-9/._-]+$ ]] || stop_prepared "путь ${path} не абсолютный или требует кавычек"
done

MARK="(cd ${WORKTREE} && bash ${GUARD} open --housekeeping day-close --agent ${AGENT}"
# Kimi's mark is bound to its conversation by a request receipt that its
# PreToolUse hook writes for this exact command (.codex/hooks/kimi_housekeeping.py).
[ "$AGENT" = kimi ] && MARK="${MARK} --kimi-call <номер запроса>"
printf 'Рабочая копия: %s\n' "$WORKTREE"
printf 'Отметка: %s)\n' "$MARK"
