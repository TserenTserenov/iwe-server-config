#!/bin/bash
# capture-bus.sh
# see DP.SC.025 (capture-bus service clause), DP.ROLE.001#R47 (Детектор)
# Dispatcher для capture-механизма. Вызывается harness на PostToolUse / Stop / ...
# Source config/capture-detectors.sh → запускает enabled детекторы последовательно.
# Каждый детектор: stdin = harness JSON, stdout = event JSON (или пусто), exit 0.
# Dispatcher передаёт stdout детектора в capture_writer.sh.
#
# Dispatcher НИКОГДА не блокирует (exit 0 всегда).

set -uo pipefail  # без -e, чтобы ошибка одного детектора не рушила цикл

# Guard: harness может вызвать hook с урезанным PATH.
export PATH="/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

# Load unified environment: WORKSPACE_DIR, IWE_ROOT, IWE_SCRIPTS, etc.
HOOK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLAUDE_DIR="$(cd "$HOOK_DIR/.." && pwd)"
# shellcheck source=../lib/iwe-env-bootstrap.sh
source "$CLAUDE_DIR/lib/iwe-env-bootstrap.sh" || exit 1
LIB_DIR="$CLAUDE_DIR/lib"
LOG_FILE="${CAPTURE_LOG_FILE:-$CLAUDE_DIR/logs/capture_log.jsonl}"

# shellcheck source=../lib/log_formatter.sh
source "$LIB_DIR/log_formatter.sh"

CONFIG_FILE="$CLAUDE_DIR/config/capture-detectors.sh"
if [ ! -f "$CONFIG_FILE" ]; then
  exit 0  # нет конфига = nothing to do
fi

INPUT=$(cat)
if [ -z "$INPUT" ]; then
  exit 0
fi

HOOK_EVENT=$(echo "$INPUT" | jq -r '.hook_event_name // empty')
SESSION_ID=$(echo "$INPUT" | jq -r '.session_id // empty')
TOOL_NAME=$(echo "$INPUT" | jq -r '.tool_name // empty')
CWD=$(echo "$INPUT" | jq -r '.cwd // empty')
TOOL_FILE=$(echo "$INPUT" | jq -r '.tool_input.file_path // empty')

# shellcheck source=../config/capture-detectors.sh
source "$CONFIG_FILE"

export CAPTURE_CWD="$CWD"
export CAPTURE_TOOL_FILE="$TOOL_FILE"
export CAPTURE_SESSION_ID="$SESSION_ID"

# A hung detector must not block the whole hook (template issue #339).
# macOS coreutils installs the command as gtimeout.
DETECTOR_TIMEOUT_SECONDS="${CAPTURE_DETECTOR_TIMEOUT_SECONDS:-30}"
TIMEOUT_CMD=""
if command -v gtimeout >/dev/null 2>&1; then
  TIMEOUT_CMD="gtimeout"
elif command -v timeout >/dev/null 2>&1; then
  TIMEOUT_CMD="timeout"
else
  log_jsonl "$LOG_FILE" \
    detector="capture-bus" \
    status=detector_warn \
    reason="timeout command unavailable (CAPTURE_DETECTOR_TIMEOUT_SECONDS=${DETECTOR_TIMEOUT_SECONDS}s)"
fi

for entry in "${DETECTORS[@]}"; do
  IFS='|' read -r name path event_type cost_class enabled triggers <<< "$entry"

  [ "$enabled" != "true" ] && continue

  # cost_class фильтр
  if [ "$cost_class" = "llm" ] && [ "$CAPTURE_COST_LEVEL" != "llm" ]; then
    continue
  fi

  # trigger фильтр
  if [ -n "$HOOK_EVENT" ] && [[ ",$triggers," != *",$HOOK_EVENT,"* ]]; then
    continue
  fi

  detector_path="$IWE_ROOT/$path"
  if [ ! -x "$detector_path" ]; then
    log_jsonl "$LOG_FILE" \
      detector="$name" \
      status=detector_error \
      reason="not_executable: $path"
    continue
  fi

  # Запускаем детектор
  start_ns=$(perl -MTime::HiRes=time -e 'printf "%d\n", time()*1000000000' 2>/dev/null || echo 0)

  detector_cmd=("$detector_path")
  if [ -n "$TIMEOUT_CMD" ]; then
    # -k: a detector that ignores TERM gets KILL two seconds later.
    detector_cmd=("$TIMEOUT_CMD" -k 2 "$DETECTOR_TIMEOUT_SECONDS" "$detector_path")
  fi
  started_at=$SECONDS

  if detector_out=$(echo "$INPUT" | "${detector_cmd[@]}" 2>/tmp/capture_detector_err.$$); then
    :
  else
    detector_rc=$?
    err=$(cat /tmp/capture_detector_err.$$ 2>/dev/null | head -c 500)
    rm -f /tmp/capture_detector_err.$$
    reason="${err:-nonzero_exit}"
    # 124 = stopped by TERM, 137 = by KILL; a detector may also exit with either
    # code on its own, so the elapsed time has to confirm the timeout.
    if [ -n "$TIMEOUT_CMD" ] && [[ "$detector_rc" == 124 || "$detector_rc" == 137 ]] \
      && [ "$DETECTOR_TIMEOUT_SECONDS" -gt 0 ] \
      && [ $((SECONDS - started_at)) -ge "$DETECTOR_TIMEOUT_SECONDS" ]; then
      reason="timeout (${DETECTOR_TIMEOUT_SECONDS}s)"
    fi
    log_jsonl "$LOG_FILE" \
      detector="$name" \
      status=detector_error \
      reason="$reason"
    continue
  fi
  rm -f /tmp/capture_detector_err.$$

  end_ns=$(perl -MTime::HiRes=time -e 'printf "%d\n", time()*1000000000' 2>/dev/null || echo 0)
  latency_ms=$(( (end_ns - start_ns) / 1000000 ))

  if [ -z "$detector_out" ]; then
    log_jsonl "$LOG_FILE" \
      detector="$name" \
      status=skip \
      latency_ms="$latency_ms"
    continue
  fi

  # Передаём событие в writer (latency передаётся через env для лога)
  export CAPTURE_DETECTOR_NAME="$name"
  export CAPTURE_DETECTOR_LATENCY_MS="$latency_ms"
  if echo "$detector_out" | "$LIB_DIR/capture_writer.sh"; then
    :  # writer сам пишет fired в log
  fi
  unset CAPTURE_DETECTOR_NAME
  unset CAPTURE_DETECTOR_LATENCY_MS

  # Latency gate: порог 150ms — warn в capture_log (не блокирует)
  if [ "$latency_ms" -gt 150 ] 2>/dev/null; then
    log_jsonl "$LOG_FILE" \
      detector="$name" \
      status=latency_warn \
      latency_ms="$latency_ms" \
      threshold_ms=150
  fi
done

exit 0
