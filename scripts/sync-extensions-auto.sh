#!/usr/bin/env bash
# scripts/sync-extensions-auto.sh — автоматическая обёртка над sync-extensions.sh
#
# Root (iwe-local-config) доставляется на сервер декларативно через Nix, не через
# git pull — поэтому pullScript (systemd-timers.nix) его не покрывает; см. WP-485,
# находка 17.07. Эта обёртка автоматизирует ручной шаг с другой стороны: запускает
# sync-extensions.sh, и при реальном diff в server-extensions/ коммитит и пушит —
# push триггерит существующий Action «Deploy to tsekh-1» (nixos-rebuild).
#
# Никогда тихий пропуск на реальном событии: пустой diff — тихо (штатно); сбой
# pull/sync/push — алерт; успешный auto-push — тоже алерт (единственный путь без
# человека в петле перед пересборкой прод-сервера). Lock-коллизия с параллельной
# git-сессией — исключение: ожидаемо, тихий пропуск тика (следующий через 20 минут).
#
# Запускается: launchd com.iwe.sync-server-extensions (каждые 20 минут, см. plist).

set -uo pipefail

# Re-exec under a modern bash if one is installed (WP-7 Ф174, 24.09.2026):
# the launchd plist's restricted PATH resolves plain `bash` to /bin/bash,
# Apple's stock 3.2.57 — its brace-expansion scanner does not skip $(...),
# so `eval "$(sed -n "/^f() {/,/^}/p" "$1")"` (used by session-guard's own
# tests) silently splits into two broken sed invocations and every such
# test reports its target function "not found". That stalled this script's
# own commits for 5 days (test gate below, "GATE FAIL" on every tick) with
# no way to tell from the log that the interpreter, not the code, was at
# fault. Prepending a Homebrew bash to PATH fixes every subsequent bare
# `bash` call in this script too (the test gate's `test_runner=(bash ...)`).
if [ "${BASH_VERSINFO[0]}" -lt 5 ] && [ -z "${SYNC_EXTENSIONS_REEXEC:-}" ]; then
  for candidate in /opt/homebrew/bin/bash /usr/local/bin/bash; do
    [ -x "$candidate" ] || continue
    export SYNC_EXTENSIONS_REEXEC=1 PATH="$(dirname "$candidate"):$PATH"
    exec "$candidate" "$0" "$@"
  done
fi

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LOG_PREFIX="[sync-extensions-auto]"
RUN_ID="$(date -u +%Y%m%dT%H%M%SZ)-$$"
RUN_STARTED_EPOCH="$(date +%s)"
PUSH_COMPLETED=false
log_event() {
  local event="$1"
  shift
  printf '%s run_id=%s event=%s at=%s' "$LOG_PREFIX" "$RUN_ID" "$event" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  [ "$#" -eq 0 ] || printf ' %s' "$@"
  printf '\n'
}
LOCK_KEY="repo:iwe-server-config"
GATEWAY_LOCK_PY="$HOME/IWE/DS-my-strategy/scripts/lib/gateway-lock.py"
# WP-538 (06.10, пир-сессия с Codex): полный вывод тестового гейта раньше
# печатался только в stdout (launchd append-лог без ротации, строки находились
# только ручным grep) -- каждый провал сохраняется ещё и отдельным файлом
# здесь, с тем же 14-дневным сроком хранения, что day-open-run.sh:78 уже
# использует для похожего случая.
GATE_FAILURE_LOG_DIR="$HOME/IWE/DS-autonomous-agents/logs/sync-extensions-gate-failures"

AIST_ENV="$HOME/.config/aist/env"
if [ -f "$AIST_ENV" ]; then
  # A syntax error partway through this file (WP-7 Ф174, 24.09.2026: an
  # unquoted value on line 17 broke on `<`/`>`) makes `source` run every
  # line before the error and silently stop -- variables declared after
  # it, including TELEGRAM_BOT_TOKEN/TELEGRAM_CHAT_ID, never get set, and
  # alert()/send_telegram() then fail open with no message at all instead
  # of a warning. bash -n catches that before source runs anything.
  if ! bash -n "$AIST_ENV" 2>/dev/null; then
    echo "$LOG_PREFIX WARN: $AIST_ENV has a syntax error -- variables past the bad line will not load"
  fi
  set -a
  source "$AIST_ENV"
  set +a
fi

# Stateful-эскалация вместо слепого realtime-на-каждый-тик (WP-538 Ф7, 08.09,
# пир-сессия с Kimi+Codex — тогда этот скрипт срабатывал каждые 2 часа и слал
# идентичный текст на каждый повтор одного и того же хронического сбоя без
# подавления, до 4+ раз/ночь). notify_escalation_update() — DS-my-strategy,
# та же state-директория, что уже 3 месяца работает под notify_dedup_allow
# (bash 3.2-совместимость, per-key flock, fail-open) — не заводить свою
# отдельную реализацию. Все известные классы сбоя этого скрипта, для alert_ok
# (перечислять новый класс сюда при добавлении нового failure-branch):
ALERT_CLASSES=(cd pull source-behind source-snapshot sync-script test-env add commit push push-race)
# test-gate is deliberately NOT here (cold review 25.09): a tick that holds
# back some files still delivers the rest and reaches alert_ok() in the SAME
# run, so this blanket sweep would erase its own alert and defeat the 6h/24h
# escalation backoff. It recovers only when the gate runs clean (below).
# WP-484 F313 (18.11): "some files held back" and "all files held back" were
# two classes (test-gate-partial / test-gate) with two counters, so one stuck
# file produced two 🆘 with different durations. Now one class, one counter.
TEST_GATE_LEGACY_CLASS=test-gate-partial
# drop_unpushed_auto_commits: fetch, then reset to origin/main — but only when
# HEAD is on main, the copy REALLY diverged (origin/main is not an ancestor of
# HEAD: a push refused for another reason, e.g. a server-side hook, must stay a
# loud alert), and every local-ahead commit has EXACTLY the subject this script
# writes (a `git revert` of an auto-commit also carries the marker in its
# subject, and must count as foreign). Any foreign local commit → return 1 (a
# human must look). `reset --keep` refuses to overwrite uncommitted edits, so a
# parallel session's work is never lost; it does reset the index, so a change
# another session had only staged stays in the tree but becomes unstaged.
drop_unpushed_auto_commits() {
  git fetch --quiet origin 2>&1 || return 1
  [ "$(git symbolic-ref --short -q HEAD)" = "main" ] || return 1
  git merge-base --is-ancestor origin/main HEAD && return 1
  local ahead foreign
  ahead=$(git log --format=%s origin/main..HEAD) || return 1
  [ -n "$ahead" ] || return 1
  foreign=$(printf '%s\n' "$ahead" \
    | grep -v -E '^sync: auto extensions \([0-9]+ файлов\) \[sync-extensions-auto\]$' || true)
  [ -z "$foreign" ] || return 1
  local count
  count=$(printf '%s\n' "$ahead" | wc -l | tr -d ' ')
  git reset --keep origin/main || return 1
  echo "$LOG_PREFIX dropped $count unpushed auto-commit(s), recoverable via reflog"
}

# git_error_detail <git output>: the part of a git error worth showing in a
# Telegram alert — `hint:` advice and blank lines dropped, credentials in URLs
# masked, last two lines joined, capped at 300 chars. The alert used to say
# only "see the log on the Mac", and the urgent text replaced even that, so
# the pilot never saw why git failed (stuck 05-07.11.2026, WP-484 Ф294).
git_error_detail() {
  printf '%s\n' "$1" \
    | grep -v -E '^[[:space:]]*(hint:|$)' \
    | sed -E 's#(https?://)[^/@[:space:]]+@#\1***@#g' \
    | sed -E 's/(gh[pousr]_[A-Za-z0-9]{8,}|github_pat_[A-Za-z0-9_]{8,}|glpat-[A-Za-z0-9_-]{8,})/***/g' \
    | tail -2 | tr '\n' ' ' | sed -E 's/[[:space:]]+/ /g; s/ $//' | cut -c1-300
}

NOTIFY_LIB="${SYNC_EXTENSIONS_NOTIFY_LIB:-$HOME/IWE/DS-my-strategy/scripts/lib/notification-render.sh}"
NOTIFY_LIB_AVAILABLE=false
if [ -f "$NOTIFY_LIB" ]; then
  # shellcheck source=/dev/null
  . "$NOTIFY_LIB"
  NOTIFY_LIB_AVAILABLE=true
fi

# send_telegram <text> [needs_decision 0|1]: through the shared library
# (WP-568 Ф10) — its allowlist row (source-id sync-extensions-auto, channel
# "decision") decides live chat vs morning digest; only a send marked as
# needing the pilot's decision now may reach the live chat. No raw curl
# fallback: a direct Bot API call would bypass that decision, which
# scripts/telegram-direct-api-scan.sh (DS-my-strategy) rejects.
TG_LIB="${SYNC_EXTENSIONS_TG_LIB:-$HOME/IWE/DS-my-strategy/scripts/lib/telegram.sh}"
send_telegram() {
  local text="$1" needs_decision="${2:-0}"
  if [ ! -f "$TG_LIB" ]; then
    echo "$LOG_PREFIX WARN: Telegram library not found ($TG_LIB) -- message not sent: $text"
    return 0
  fi
  # shellcheck source=/dev/null
  . "$TG_LIB"
  # Credentials keep coming from ~/.config/aist/env (sourced above), as before
  # the library switch: an empty TG_SECRETS_FILE stops the library from
  # loading another bot/chat over them.
  TG_SECRETS_FILE=/dev/null TELEGRAM_SOURCE_ID=sync-extensions-auto TELEGRAM_NEEDS_DECISION="$needs_decision" \
    telegram_send "$text" \
    || echo "$LOG_PREFIX WARN: Telegram send failed (outcome: ${TELEGRAM_SEND_OUTCOME:-none}) -- message not delivered"
}

# alert <class> <text>: сбой класса <class>. Первый раз — сразу; повтор того
# же класса — не чаще раза в NOTIFY_ESCALATION_REPEAT_MIN (дефолт 360 = раз
# в 6 часов независимо от интервала таймера), с длительностью и числом попыток в
# тексте повтора вместо голого дубля.
#
# --urgent-after-sec (WP-484, 14.09, пир-сессия с Kimi+Codex): живой
# инцидент — этот же троттлинг 3 суток подряд подавлял один и тот же класс
# `pull`, и текст «повторяется N раз» никогда не ушёл пилоту, потому что
# каждый повтор попадал в то же 6-часовое окно подавления. Порог ниже
# работает НЕЗАВИСИМО от repeat_after_min: при пересечении длительности
# инцидента одно сообщение уходит немедленно, минуя частотный троттлинг,
# после чего откат на собственный цикл urgent_repeat_after_min — не «раз в
# сутки навсегда», а «раз в сутки, пока инцидент открыт».
NOTIFY_ESCALATION_URGENT_AFTER_SEC="${NOTIFY_ESCALATION_URGENT_AFTER_SEC:-21600}"
NOTIFY_ESCALATION_URGENT_REPEAT_MIN="${NOTIFY_ESCALATION_URGENT_REPEAT_MIN:-1440}"
# attempts_word <число> — «попытка / попытки / попыток» по правилу русского склонения.
attempts_word() {
  local n="$1" last two
  last=$((n % 10)); two=$((n % 100))
  if [ "$last" -eq 1 ] && [ "$two" -ne 11 ]; then printf 'попытка'
  elif [ "$last" -ge 2 ] && [ "$last" -le 4 ] && { [ "$two" -lt 12 ] || [ "$two" -gt 14 ]; }; then printf 'попытки'
  else printf 'попыток'
  fi
}

# times_word <число> — «раз / раза» (2-4 → «раза», кроме 12-14).
times_word() {
  local n="$1" last two
  last=$((n % 10)); two=$((n % 100))
  if [ "$last" -ge 2 ] && [ "$last" -le 4 ] && { [ "$two" -lt 12 ] || [ "$two" -gt 14 ]; }; then printf 'раза'
  else printf 'раз'
  fi
}

# alert_class_subject <class>: the urgent message names the stuck step in
# plain words instead of reusing the base text (which may say "no action
# needed" — the contradiction of the 29.10 dump).
alert_class_subject() {
  case "$1" in
    cd|source-behind|source-snapshot|pull) printf 'Доставка расширений на сервер стоит: не удаётся получить свежие файлы' ;;
    sync-script) printf 'Доставка расширений на сервер стоит: не проходит сборка файлов для сервера' ;;
    test-env|test-gate) printf 'Доставка расширений на сервер стоит: не проходят тесты' ;;
    add|commit|push|push-race) printf 'Доставка расширений на сервер стоит: не удаётся записать и отправить изменения' ;;
    *) printf 'Доставка расширений на сервер стоит (шаг %s)' "$1" ;;
  esac
}

alert() {
  local class="$1" text="$2" subject="${3:-}" detail="${4:-}"
  echo "$LOG_PREFIX $text"
  local full_text="$text" needs_decision=0
  if $NOTIFY_LIB_AVAILABLE; then
    if notify_escalation_update "sync-extensions-auto/$class" fail \
         --repeat-after-min 360 \
         --urgent-after-sec "$NOTIFY_ESCALATION_URGENT_AFTER_SEC" \
         --urgent-repeat-after-min "$NOTIFY_ESCALATION_URGENT_REPEAT_MIN"; then
      if [ "$NOTIFY_ESCALATION_PHASE" = "urgent" ]; then
        # The urgent text REPLACES the base text: the base text of a routine
        # class may say "no action needed", and gluing both into one message
        # told the pilot two opposite things at once (dump 29.10).
        full_text="🆘 ${subject:-$(alert_class_subject "$class")}: так уже $(notify_format_duration "$NOTIFY_ESCALATION_DURATION_SEC") ($NOTIFY_ESCALATION_COUNT $(attempts_word "$NOTIFY_ESCALATION_COUNT") подряд), само не проходит. Нужен разбор: скажите агенту «разбери доставку расширений»."
        needs_decision=1
      elif [ "$NOTIFY_ESCALATION_PHASE" = "ongoing" ]; then
        full_text="$text (повторяется $NOTIFY_ESCALATION_COUNT $(times_word "$NOTIFY_ESCALATION_COUNT") подряд, не решается уже $(notify_format_duration "$NOTIFY_ESCALATION_DURATION_SEC"))"
      fi
    else
      echo "$LOG_PREFIX подавлено (эскалация того же класса уже отправлена недавно, попытка #${NOTIFY_ESCALATION_COUNT:-?})"
      return 0
    fi
  fi
  # Appended after the phase text, so the urgent replacement keeps it too.
  [ -n "$detail" ] && full_text="$full_text
Ошибка git: $detail"
  send_telegram "$full_text" "$needs_decision"
}

# clear_test_gate_incident: nothing is held back by the test gate any more.
# Also closes an incident still open under the pre-F313 class name, so a
# file stuck before this change does not leave an escalation that never ends.
clear_test_gate_incident() {
  $NOTIFY_LIB_AVAILABLE || return 0
  local class
  for class in test-gate "$TEST_GATE_LEGACY_CLASS"; do
    notify_escalation_update "sync-extensions-auto/$class" ok >/dev/null || true
  done
}

# alert_ok <text>: успешный прогон — снимает активную эскалацию у КАЖДОГО
# класса, у которого она есть (cold-review WP-538 Ф7, 08.09: один прогон
# роняет максимум один класс, но между прогонами могут накопиться отдельные
# незакрытые инциденты в РАЗНЫХ классах — например pull упал на прогоне N,
# push упал на прогоне N+1 уже после того, как pull снова заработал; первый
# успешный прогон после этого восстанавливает оба сразу). Раньше цикл
# перезаписывал recovered_from на каждой итерации — восстановление первого
# класса терялось молча, пилот видел цифры только последнего.
alert_ok() {
  local text="$1"
  local full_text="$text"
  local recovered_parts=()
  if $NOTIFY_LIB_AVAILABLE; then
    local class
    for class in "${ALERT_CLASSES[@]}"; do
      if notify_escalation_update "sync-extensions-auto/$class" ok; then
        recovered_parts+=("$class: $NOTIFY_ESCALATION_COUNT $(attempts_word "$NOTIFY_ESCALATION_COUNT"), $(notify_format_duration "$NOTIFY_ESCALATION_DURATION_SEC")")
      fi
    done
    if [ "${#recovered_parts[@]}" -gt 0 ]; then
      local joined
      joined=$(printf '%s; ' "${recovered_parts[@]}")
      full_text="$text (восстановилось: ${joined%; })"
    fi
  fi
  echo "$LOG_PREFIX $full_text"
  # WP-568 Ф4: a clean delivery is routine, not news — only a recovery after a
  # failure reaches the pilot. Without the notify lib there is no way to tell
  # the two apart, so that path keeps sending.
  if [ "${#recovered_parts[@]}" -gt 0 ] || ! $NOTIFY_LIB_AVAILABLE; then
    send_telegram "$full_text"
  fi
}

lock_acquire() {
  [ -f "$GATEWAY_LOCK_PY" ] || { echo "$LOG_PREFIX WARN gateway-lock.py not found — proceeding without lock"; return 0; }
  local out rc
  out=$(python3 "$GATEWAY_LOCK_PY" acquire "$LOCK_KEY" 1800 2>&1)
  rc=$?
  [ -n "$out" ] && echo "$LOG_PREFIX $out"
  case "$rc" in
    0) return 0 ;;
    2) echo "$LOG_PREFIX WARN gateway unreachable — proceeding without lock"; return 0 ;;
    *)
      echo "$LOG_PREFIX lock collision on $LOCK_KEY — другая сессия пишет в репозиторий, тихо пропускаю тик"
      log_event lock_busy_skip
      return 1
      ;;
  esac
}
lock_release() {
  [ -f "$GATEWAY_LOCK_PY" ] || return 0
  python3 "$GATEWAY_LOCK_PY" release "$LOCK_KEY" >/dev/null 2>&1 || true
}

# gate_detail_text: ссылка на полный вывод гейта для журнала/дайджеста — на
# постоянный файл ($GATE_LOG_PERSISTED_PATH), либо, если сохранение не
# удалось, честно называет временный ($GATE_LOG) с оговоркой о его сроке
# жизни (peer-review с Codex, WP-538, 06.10 — не обещать постоянство того,
# чего не гарантировали). В текст пилоту в Telegram больше не вставляется
# (пир-сессия WP-568, 26.10: путь к логу в сообщении — шум, полный вывод
# остаётся на диске и в журнале).
gate_detail_text() {
  if [ -n "${GATE_LOG_PERSISTED_PATH:-}" ]; then
    printf 'полный вывод: %s' "$GATE_LOG_PERSISTED_PATH"
  else
    printf 'полный вывод не сохранён постоянно, временный лог: %s (может не прожить до следующего тика)' "$GATE_LOG"
  fi
}

# file_list_brief <общее-число> <путь>... — «первые переданные имени полностью,
# дальше "и ещё N"», без многоточий: обрезанное «...» читается как битый путь
# и не даёт понять, что именно стоит (пир-сессия WP-538/WP-568, 26.10).
# Вызывать с первыми тремя путями: file_list_brief "$N" "${arr[@]:0:3}".
# Переводы строк внутри имени (допустимы в git) заменяются на ⏎ — иначе одно
# имя распадётся на несколько строк алерта (холодное ревью Codex, 26.10, ит.3).
file_list_brief() {
  local total="$1"; shift
  local shown="" p q base same
  for p in "$@"; do
    p="${p//$'\n'/⏎}"
    # The pilot reads a file name, not a repository path (WP-538 F24, 16.11: the alert
    # opened with "server-extensions/scripts/week-close-commit-guard.sh"). Only when two
    # listed files share a name does the parent directory come back, so they stay apart.
    base="${p##*/}"
    same=0
    for q in "$@"; do
      q="${q//$'\n'/⏎}"
      [ "${q##*/}" = "$base" ] && same=$((same + 1))
    done
    # SKILL.md / README.md / CLAUDE.md exist in dozens of directories: the name alone says nothing.
    case "$base" in SKILL.md|README.md|CLAUDE.md|__init__.py) same=2 ;; esac
    if [ "$same" -gt 1 ] && [ "$p" != "$base" ]; then
      p="${p%/*}"; p="${p##*/}/$base"
    else
      p="$base"
    fi
    if [ -z "$shown" ]; then shown="$p"; else shown="$shown, $p"; fi
  done
  if [ "$total" -gt "$#" ]; then
    printf '%s и ещё %s' "$shown" $((total - $#))
  else
    printf '%s' "$shown"
  fi
}

# changed_paths — пути изменённых файлов server-extensions/, NUL-записи.
# Разбор через `git status --porcelain -z`: awk '{print $2}' ломался
# на именах с пробелами (путь обрезался на первом пробеле) и на
# переименованиях (статус "R  старый -> новый", холодное ревью Codex 26.10).
# Запись переименования в -z — две NUL-записи (новый путь, затем исходный);
# исходную пропускаем: гейту нужен доставляемый путь. Вывод NUL-разделённый
# до самого читателя (read -d ''): имя файла с переводом строки допустимо
# и не должно распадаться на два пути (холодное ревью Codex, 26.10, итерация 2).
# Сырой вывод git сначала пишется во временный файл: код возврата git status
# внутри process substitution теряется, и ошибка читалась бы как «нет
# изменений» → ложный чистый тик (холодное ревью Codex, 26.10, итерация 3).
changed_paths() {
  local raw rec status skip_next=0
  raw=$(mktemp) || return 1
  if ! git status --porcelain -z -- server-extensions/ > "$raw" 2>/dev/null; then
    rm -f "$raw"
    return 1
  fi
  while IFS= read -r -d '' rec; do
    if [ "$skip_next" = 1 ]; then skip_next=0; continue; fi
    status="${rec:0:2}"
    case "$status" in *R*|*C*) skip_next=1 ;; esac
    printf '%s\0' "${rec:3}" || { rm -f "$raw"; return 1; }
  done < "$raw"
  rm -f "$raw"
}

SYNC_LOG=""
SOURCE_CLONE_LOG=""
SOURCE_SNAPSHOT=""

# Test env shim (WP-530, peer-session 2026-09-16 с Kimi): ~15 скриптов в
# server-extensions/scripts/*.sh делают `source ".../.claude/lib/..."`, но
# этот checkout хранит ту же библиотеку под именем `claude-lib/` (без точки)
# — на tsekh-1 разрыва нет, там modules/iwe-extensions-sync.nix rsync'ит
# claude-lib/ в реальный .claude/lib/ при деплое. Здесь символические ссылки
# только на время прогона тестового гейта: коммитить их нельзя — на Цехе уже
# есть настоящий .claude/lib/ от Nix, симлинк с тем же именем поверх него
# столкнётся с деплоем непредсказуемо.
EXT_DIR="$REPO_ROOT/server-extensions"
TEST_ENV_CREATED=()
setup_test_env() {
  local pairs=(claude-lib:.claude/lib claude-skills:.claude/skills claude-hooks:.claude/hooks claude-scripts:.claude/scripts claude-rules:.claude/rules claude-rules-lazy:.claude/rules-lazy)
  local pair src target rel
  for pair in "${pairs[@]}"; do
    src="${pair%%:*}"
    target="${pair#*:}"
    rel="../$src"
    mkdir -p "$EXT_DIR/$(dirname "$target")"
    if [ -e "$EXT_DIR/$target" ] || [ -L "$EXT_DIR/$target" ]; then
      if [ -L "$EXT_DIR/$target" ] && [ "$(readlink "$EXT_DIR/$target")" = "$rel" ]; then
        continue  # уже настроено (например, хвост незавершённого прошлого прогона) — не наш симлинк, cleanup его не трогает
      fi
      echo "$LOG_PREFIX ABORT: $EXT_DIR/$target уже существует и это не ожидаемый симлинок на $src — окружению нельзя доверять, тестовый гейт не запускаю" >&2
      return 1
    fi
    ln -s "$rel" "$EXT_DIR/$target"
    TEST_ENV_CREATED+=("$EXT_DIR/$target")
  done
}
cleanup_test_env() {
  local path
  for path in "${TEST_ENV_CREATED[@]:-}"; do
    [ -n "$path" ] && rm -f "$path"
  done
}

on_exit() {
  local exit_status=$?
  [ -n "$SYNC_LOG" ] && rm -f "$SYNC_LOG"
  [ -n "$SOURCE_CLONE_LOG" ] && rm -f "$SOURCE_CLONE_LOG"
  [ -n "$SOURCE_SNAPSHOT" ] && rm -rf "$SOURCE_SNAPSHOT"
  cleanup_test_env
  lock_release
  log_event tick_finished "exit_code=$exit_status" "elapsed_sec=$(($(date +%s) - RUN_STARTED_EPOCH))" "push_completed=$PUSH_COMPLETED"
}
trap on_exit EXIT
log_event tick_started

cd "$REPO_ROOT" || { alert cd "🚨 sync-extensions-auto: cd в $REPO_ROOT провалился"; exit 1; }

lock_acquire || exit 0

# Синхронизируемся с origin ДО генерации diff — иначе можем закоммитить поверх
# устаревшей базы и словить push-reject на каждом последующем тике.
if ! PULL_OUT=$(git pull --ff-only --quiet 2>&1); then
  # Real git error goes to the log, not only the alert (the old text guessed
  # "diverged" for any failure). A diverged copy whose only local-ahead commits
  # are our own auto-commits is safe to drop: the next copy regenerates them.
  echo "$LOG_PREFIX pull error: $(git_error_detail "$PULL_OUT")"
  if drop_unpushed_auto_commits && PULL_OUT=$(git pull --ff-only --quiet 2>&1); then
    log_event self_healed "reason=pull_diverged"
  else
    alert pull "🚨 sync-extensions-auto: git pull --ff-only провалился и само не лечится (в iwe-server-config есть чужие локальные коммиты или правки, либо origin недоступен) — auto-sync пропущен. Что делать: скажите любому агенту в чате «разбери доставку расширений» — он сверит копию на сервере и скажет, что сохранить, а что убрать" "" "$(git_error_detail "$PULL_OUT")"
    exit 1
  fi
fi

# Канонический ~/IWE — общая рабочая копия нескольких живых сессий. Защитный
# iwe-safe-pull по контракту только проверяет её и никогда не двигает HEAD,
# поэтому прежняя связка «safe-pull, затем ожидаем обновлённый HEAD» навсегда
# блокировала доставку после первого push из изолированной worktree. Берём
# отдельный снимок origin/main и вообще не меняем общую копию.
SOURCE_REMOTE=$(git -C "$HOME/IWE" remote get-url origin 2>/dev/null || true)
if [ -z "$SOURCE_REMOTE" ]; then
  alert source-snapshot "🚨 sync-extensions-auto: не удалось определить origin источника ~/IWE — auto-sync пропущен"
  exit 1
fi
SOURCE_SNAPSHOT=$(mktemp -d "${TMPDIR:-/tmp}/iwe-extension-source.XXXXXX")
SOURCE_CLONE_LOG=$(mktemp)
if ! git clone --quiet --depth 1 --branch main "$SOURCE_REMOTE" "$SOURCE_SNAPSHOT" > "$SOURCE_CLONE_LOG" 2>&1; then
  echo "$LOG_PREFIX source snapshot error tail: $(tail -3 "$SOURCE_CLONE_LOG" | tr '\n' ' ')"
  alert source-snapshot "🚨 sync-extensions-auto: не удалось получить чистый снимок origin/main для ~/IWE — auto-sync пропущен"
  exit 1
fi
SOURCE_SHA=$(git -C "$SOURCE_SNAPSHOT" rev-parse HEAD) || {
  alert source-snapshot "🚨 sync-extensions-auto: чистый снимок источника не содержит HEAD — auto-sync пропущен"
  exit 1
}
log_event source_observed "source_sha=$SOURCE_SHA"

SYNC_LOG="$(mktemp)"
if ! IWE_EXTENSIONS_SOURCE_ROOT="$SOURCE_SNAPSHOT" \
     bash "$REPO_ROOT/scripts/sync-extensions.sh" > "$SYNC_LOG" 2>&1; then
  echo "$LOG_PREFIX sync-extensions.sh error tail: $(tail -3 "$SYNC_LOG" | tr '\n' ' ')"
  alert sync-script "🚨 sync-extensions-auto: sync-extensions.sh упал с ошибкой — подробности в логе на Маке"
  exit 1
fi

CHANGED_PATHS=()
CHANGED_TMP=$(mktemp) || { alert test-env "🚨 sync-extensions-auto: не удалось подготовить временный файл — auto-sync пропущен"; exit 1; }
if ! changed_paths > "$CHANGED_TMP"; then
  rm -f "$CHANGED_TMP"
  alert test-env "🚨 sync-extensions-auto: git status провалился — состояние репозитория не проверено, тик прерван (это НЕ «нет изменений»)"
  exit 1
fi
while IFS= read -r -d '' p; do CHANGED_PATHS+=("$p"); done < "$CHANGED_TMP"
rm -f "$CHANGED_TMP"
if [ "${#CHANGED_PATHS[@]}" -eq 0 ]; then
  log_event no_changes "source_sha=$SOURCE_SHA"
  # Nothing differs from the source any more, so nothing is held back either.
  clear_test_gate_incident
  echo "$LOG_PREFIX нет изменений, выход"
  exit 0
fi

FILE_COUNT=${#CHANGED_PATHS[@]}
FILE_LIST=$(printf '%s\n' "${CHANGED_PATHS[@]}" | head -5 | tr '\n' ', ')

# Test gate (WP-7 Ф111, живой инцидент 06.09: черновик хука со всеми
# известными позже дефектами уехал на сервер через 5 минут после написания,
# раньше первого ревью — это тик, который его бы синхронизировал). Для
# каждого изменённого файла ищем соседний tests/-каталог и любой тест,
# чьё имя содержит имя файла (обе конвенции этого репо: test-<name>.sh и
# <name>-<scenario>-smoke.sh), запускаем; провал исключает из тика только
# сам этот файл (WP-530, bug-2026-09-16), остальные едут как обычно.
#
# Честная граница (peer-review с Kimi, 06.09): гейт снижает вероятность
# ПОВТОРА уже известной регрессии — он не ловит то, для чего теста ещё не
# написано. Сегодняшний инцидент был именно такого рода (тесты прошли,
# два круга холодного ревью потом нашли то, что тесты ещё не проверяли) —
# этот гейт его не поймал бы. Файл без соседнего теста проходит без
# проверки, как и раньше.
#
# Открытое несогласие (peer, зафиксировано дословно по требованию
# Kimi — WP-7 карточка, пир-сессия 2026-09-06-13): «ленивый гейт (skip if
# no test) создаёт перверсный стимул к удалению тестов вместо их починки.
# Рекомендуется при следующем ревизии рассмотреть обязательность тестового
# покрытия для всех файлов в server-extensions/ либо альтернативный
# механизм стимула (например, блокировка merge при снижении покрытия)».
# The re-exec at the top of this script already tried to get a bash >= 5
# onto PATH; if none was installed, every `test_runner=(bash "$test_file")`
# call below still runs under Apple's stock 3.2 and can reproduce the
# false-failure class this fixes (WP-7 Ф174) again. Fail loud instead of
# silently testing under the interpreter that caused the 5-day stall.
GATE_BASH_VERSION=$(bash -c 'echo "$BASH_VERSION"')
case "$GATE_BASH_VERSION" in
  [0-4].*)
    alert test-env "🚨 sync-extensions-auto: только bash $GATE_BASH_VERSION найден -- тестовый гейт не запускаю, нужен bash >= 5 (например, brew install bash)"
    exit 1
    ;;
esac

if ! setup_test_env; then
  alert test-env "🚨 sync-extensions-auto: тестовое окружение (.claude/lib и соседи) не удалось подготовить — auto-sync отменён, подробности в логе на Маке"
  exit 1
fi

GATE_LOG=$(mktemp)
GATE_FAILED=false
# Exit 77 = "not verified" (WP-484 F274): the test could not run here (a tool
# or another repo's file is missing on this host). It does not hold the file
# back -- a missing prerequisite on the Mac is not a defect of the file -- but
# it is named in the log, so a silent "SKIP ... exit 0" no longer reads as a pass.
NOT_VERIFIED_TESTS=()
# Paths whose own test failed (WP-530, bug-2026-09-16): excluded from this
# tick's commit below instead of cancelling the whole batch for everyone else.
FAILED_PATHS=()
# "<path><TAB><test file name>" per failed test: the full output stays on the
# Mac, so without the name the server side could not tell what to fix.
FAILED_TESTS=()
# WP-530 Ф90 follow-up (07.10.2026, found live while delivering Ф90 itself):
# this operator's shell exports IWE_ROOT/IWE_GOVERNANCE_REPO/IWE_SESSIONS_ROOT
# for everyday interactive use, and that ambient env silently overrides every
# test's OWN fixture IWE_ROOT -- a test is supposed to be a closed world. Live
# count that tick: 11 of 13 session-guard.sh tests failed only because of
# this, one of them (session-guard-quick-close-owner-session-smoke.sh) by
# WRITING its fixture ORZ files straight into the real MC-sessions repo. The
# one test in this family already written defensively (the Python smoke
# test) already strips exactly this prefix set; a test author should not
# have to remember to repeat that, and the gate itself must not keep
# excluding a file forever because of a developer's personal shell config --
# same class of silent, permanent block this file's own GATE FAIL mechanism
# (WP-530, bug-2026-09-16) exists to avoid. Computed once -- ambient env does
# not change mid-run -- and applied to every test subprocess below.
STRIP_ENV_ARGS=()
while IFS= read -r ambient_var; do
  [ -n "$ambient_var" ] || continue
  STRIP_ENV_ARGS+=(-u "$ambient_var")
done < <(env | grep -oE '^(IWE|CLAUDE|CODEX)_[A-Za-z0-9_]*' | sort -u)
delivery_source_path() {
  local delivered_path="$1"
  case "$delivered_path" in
    server-extensions/scripts/*)
      printf '%s/scripts/%s\n' "$SOURCE_SNAPSHOT" "${delivered_path#server-extensions/scripts/}"
      ;;
    server-extensions/extensions/*)
      printf '%s/extensions/%s\n' "$SOURCE_SNAPSHOT" "${delivered_path#server-extensions/extensions/}"
      ;;
    server-extensions/claude-skills/*)
      printf '%s/.claude/skills/%s\n' "$SOURCE_SNAPSHOT" "${delivered_path#server-extensions/claude-skills/}"
      ;;
    server-extensions/claude-hooks/*)
      printf '%s/.claude/hooks/%s\n' "$SOURCE_SNAPSHOT" "${delivered_path#server-extensions/claude-hooks/}"
      ;;
    server-extensions/claude-scripts/*)
      printf '%s/.claude/scripts/%s\n' "$SOURCE_SNAPSHOT" "${delivered_path#server-extensions/claude-scripts/}"
      ;;
    *) return 1 ;;
  esac
}
# Тесты .py идут в общей среде с jsonschema/PyYAML/pytest (памятка пакетов — DS-my-strategy/scripts/iwe-requirements.txt);
# голый python3 после обновления homebrew остаётся без пакетов и валит gate. Нет среды (сервер) — прежний python3.
GATE_TEST_PYTHON="${IWE_GATE_PYTHON:-$HOME/.iwe-venv/common/bin/python}"
[ -x "$GATE_TEST_PYTHON" ] || GATE_TEST_PYTHON=python3
# Оболочечные тесты зовут python3 из PATH; под launchd первым стоит системный 3.9 (сторож сессий на нём не работает) —
# общая среда идёт в PATH первой. Нет среды — PATH не меняется.
GATE_TEST_PATH="$PATH"
case "$GATE_TEST_PYTHON" in
  /*) GATE_TEST_PATH="$(dirname "$GATE_TEST_PYTHON"):$PATH" ;;
esac
for rel_path in "${CHANGED_PATHS[@]}"; do
  [ -n "$rel_path" ] || continue
  case "$rel_path" in
    */tests/*) continue ;;  # тест сам себя не тестирует
  esac
  source_path=$(delivery_source_path "$rel_path" || true)
  [ -n "$source_path" ] && [ -f "$source_path" ] || continue
  base_noext=$(basename "$source_path")
  base_noext="${base_noext%.*}"
  test_dir="$(dirname "$source_path")/tests"
  [ -d "$test_dir" ] || continue
  found_tests=$(find "$test_dir" -maxdepth 1 -type f \( -name "*.sh" -o -name "*.py" \) 2>/dev/null | grep -F -- "$base_noext" || true)
  [ -n "$found_tests" ] || continue
  while IFS= read -r test_file; do
    [ -n "$test_file" ] || continue
    case "$test_file" in
      *.py) test_runner=("$GATE_TEST_PYTHON" "$test_file") ;;
      *)    test_runner=(bash "$test_file") ;;
    esac
    test_rc=0
    env "${STRIP_ENV_ARGS[@]}" PATH="$GATE_TEST_PATH" "${test_runner[@]}" >> "$GATE_LOG" 2>&1 || test_rc=$?
    if [ "$test_rc" -eq 77 ]; then
      echo "GATE NOT VERIFIED: $test_file (для $rel_path)" >> "$GATE_LOG"
      NOT_VERIFIED_TESTS+=("$(basename "$test_file") (для $rel_path)")
    elif [ "$test_rc" -ne 0 ]; then
      echo "GATE FAIL: $test_file (для $rel_path)" >> "$GATE_LOG"
      GATE_FAILED=true
      FAILED_PATHS+=("$rel_path")
      FAILED_TESTS+=("$rel_path"$'\t'"$(basename "$test_file")")
    fi
  done <<< "$found_tests"
done

if [ "${#NOT_VERIFIED_TESTS[@]}" -gt 0 ]; then
  echo "$LOG_PREFIX test-gate not verified (exit 77, file delivered): $(printf '%s; ' "${NOT_VERIFIED_TESTS[@]}")"
fi

if [ "$GATE_FAILED" = true ]; then
  # Раньше в лог (и в Telegram) шёл tail -5 всего GATE_LOG — при нескольких
  # запущенных тестах в одном тике хвост почти всегда состоит из PASS-строк
  # ПОСЛЕДНЕГО (прошедшего) теста, а сама строка "GATE FAIL: <file>" от более
  # раннего провалившегося теста тонет выше и не попадает даже в лог агенту
  # (найдено этой сессией по факту: живой лог 09.09 показывал только PASS/WARN,
  # не саму причину провала). Явно выделяем FAIL-маркеры + пишем полный лог.
  echo "$LOG_PREFIX test-gate failed: $(grep '^GATE FAIL:' "$GATE_LOG" | tr '\n' ' ')"
  echo "$LOG_PREFIX test-gate full output follows:"
  cat "$GATE_LOG"

  # Постоянная копия ДО rm -f "$GATE_LOG" ниже (WP-538, 06.10): штамп+PID
  # исключает коллизию имён даже при двух прогонах подряд; хранение 14 дней —
  # то же правило, что day-open-run.sh:78 уже использует для похожего случая.
  # Не удалось сохранить -> не трогаем $GATE_LOG (см. gate_detail_text выше),
  # данные остаются доступными хотя бы до конца этого прогона.
  mkdir -p "$GATE_FAILURE_LOG_DIR" 2>/dev/null
  GATE_LOG_PERSISTED_PATH="$GATE_FAILURE_LOG_DIR/$(date -u +%Y%m%dT%H%M%SZ)-$$.log"
  if ! { cp "$GATE_LOG" "$GATE_LOG_PERSISTED_PATH" 2>/dev/null && [ -s "$GATE_LOG_PERSISTED_PATH" ]; }; then
    # cold-review (06.10): cp может упасть НЕ сразу (диск заполнился в процессе
    # копирования) и оставить обрезанный файл по правдоподобному имени — не
    # оставляем его сбивать с толку будущий разбор инцидента.
    rm -f "$GATE_LOG_PERSISTED_PATH" 2>/dev/null
    echo "$LOG_PREFIX WARN: не удалось сохранить полный вывод гейта в $GATE_LOG_PERSISTED_PATH — временный $GATE_LOG не удаляю"
    GATE_LOG_PERSISTED_PATH=""
  fi
  # Ротация — ВСЕГДА при провале гейта, не только при успешном сохранении
  # этого тика (cold-review, Medium): иначе именно в момент "диск заполнен"
  # самоочистка отключается, хотя старые файлы старше 14 дней могли бы
  # освободить место.
  find "$GATE_FAILURE_LOG_DIR" -maxdepth 1 -name '*.log' -mtime +14 -delete 2>/dev/null || true

  # Revert only the failed paths to their last-committed state (WP-530,
  # bug-2026-09-16: one flaky test used to block every unrelated file for
  # 2-58+ hours). They get regenerated from source and retried next tick.
  #
  # Cold review 25.09: `git checkout -- <path>` restores from the INDEX, not
  # HEAD -- if a prior tick's `git add` succeeded but `git commit` then failed
  # (crash, disk hiccup; both already-alerted paths above), stale staged
  # content from that dead run would win here instead of the real last-good
  # commit, and the file would stay staged afterward and slip into the
  # commit below despite having just failed its test. `git cat-file -e
  # HEAD:<path>` (not the working-tree status code) is the reliable test for
  # "does this path have a committed version at all" -- a path staged-but-
  # never-committed reads as untracked-from-HEAD's perspective too.
  while IFS= read -r failed_path; do
    [ -n "$failed_path" ] || continue
    if git cat-file -e "HEAD:$failed_path" 2>/dev/null; then
      git checkout --quiet HEAD -- "$failed_path" 2>/dev/null || true
    else
      git reset --quiet -- "$failed_path" 2>/dev/null || true
      rm -f "$failed_path"
    fi
  done < <(printf '%s\n' "${FAILED_PATHS[@]}" | sort -u)
  # WP-484 Ф282 measure 2: ROOT_COMMIT_SHA already names this tick's source
  # commit, but the files held back above stay older than it. 01.11 Tsekh read
  # "8ab2455" while its session-guard.sh was the 31.10 one. The list next to the
  # SHA keeps the receipt honest; a clean tick removes it below.
  printf '%s\n' "${FAILED_PATHS[@]}" | sort -u > server-extensions/ROOT_COMMIT_EXCLUDED
  printf '%s\n' "${FAILED_TESTS[@]}" | sort -u > server-extensions/ROOT_COMMIT_EXCLUDED_TESTS
  FAILED_TEST_NAMES=()
  while IFS= read -r test_name; do
    FAILED_TEST_NAMES+=("$test_name")
  done < <(printf '%s\n' "${FAILED_TESTS[@]}" | cut -f2 | sort -u)
  FAILED_TESTS_BRIEF=$(file_list_brief "${#FAILED_TEST_NAMES[@]}" "${FAILED_TEST_NAMES[@]:0:3}")
elif $NOTIFY_LIB_AVAILABLE; then
  # The gate ran clean this tick -- test-gate's own cross-tick recovery point
  # (see why it's excluded from ALERT_CLASSES above).
  clear_test_gate_incident
fi
[ "$GATE_FAILED" = true ] || rm -f server-extensions/ROOT_COMMIT_EXCLUDED server-extensions/ROOT_COMMIT_EXCLUDED_TESTS
# Не удалять, если постоянное сохранение выше явно отказало (GATE_FAILED=true
# и GATE_LOG_PERSISTED_PATH=="") -- это единственный оставшийся экземпляр
# полного вывода в таком случае.
if [ "$GATE_FAILED" != true ] || [ -n "${GATE_LOG_PERSISTED_PATH:-}" ]; then
  rm -f "$GATE_LOG"
fi

# Явно, не полагаясь на on_exit() в конце скрипта (cold-review, Critical,
# WP-530 2026-09-16): trap срабатывает ПОСЛЕ git add/commit/push ниже --
# симлинки setup_test_env() ещё лежат бы в дереве в момент add и реально
# закоммитились бы (`git add -n` живьём подтвердил: подхватывает все 4
# .claude/{lib,skills,hooks,scripts}), нарушая ровно то, ради чего они
# сделаны временными (см. комментарий у setup_test_env выше).
cleanup_test_env

# Пересчитываем diff уже ПОСЛЕ отката провалившихся файлов выше — FILE_COUNT/
# FILE_LIST ниже (коммит, алерты) должны описывать то, что реально едет, а не
# исходный, ещё не просеянный гейтом список.
DELIVERED_PATHS=()
DELIVERED_TMP=$(mktemp) || { alert test-env "🚨 sync-extensions-auto: не удалось подготовить временный файл — auto-sync пропущен"; exit 1; }
if ! changed_paths > "$DELIVERED_TMP"; then
  rm -f "$DELIVERED_TMP"
  alert test-env "🚨 sync-extensions-auto: git status провалился после отката — состояние репозитория не проверено, тик прерван"
  exit 1
fi
while IFS= read -r -d '' p; do
  # The held-back lists describe a delivery; on their own they are not one.
  case "$p" in server-extensions/ROOT_COMMIT_EXCLUDED|server-extensions/ROOT_COMMIT_EXCLUDED_TESTS) continue ;; esac
  DELIVERED_PATHS+=("$p")
done < "$DELIVERED_TMP"
rm -f "$DELIVERED_TMP"
if [ "${#DELIVERED_PATHS[@]}" -eq 0 ]; then
  # Первые три УНИКАЛЬНЫХ пути — массивом, не строковым конвейером:
  # имя с переводом строки не должно распадаться на несколько (Codex, ит.3).
  FAILED_UNIQ=()
  declare -A _fp_seen=()
  for p in ${FAILED_PATHS[@]+"${FAILED_PATHS[@]}"}; do
    [ -n "${_fp_seen[$p]:-}" ] && continue
    _fp_seen[$p]=1
    FAILED_UNIQ+=("$p")
  done
  FAILED_TOP3=("${FAILED_UNIQ[@]:0:3}")
  FAILED_BRIEF=$(file_list_brief "${#FAILED_UNIQ[@]}" "${FAILED_TOP3[@]}")
  # No "intervention only if a 🆘 arrives" here: the digest prints this base
  # text even after the 🆘 went out (18.11), and then contradicts it.
  alert test-gate "🚨 sync-extensions-auto: тестовый гейт нашёл провал во всех ${FILE_COUNT} изменённых файлах (${FAILED_BRIEF}) — доставлять на этом тике нечего. Упавшие тесты: ${FAILED_TESTS_BRIEF}. Сторож продолжит попытки по расписанию." \
    "Доставка расширений на сервер: ${FAILED_BRIEF} не проходит тесты (${FAILED_TESTS_BRIEF}) и не доезжает до сервера"
  exit 0
fi
FILE_COUNT=${#DELIVERED_PATHS[@]}
FILE_LIST=$(printf '%s\n' "${DELIVERED_PATHS[@]}" | head -5 | tr '\n' ', ')

if [ "$GATE_FAILED" = true ]; then
  EXCLUDED_UNIQ=()
  declare -A _fx_seen=()
  for p in ${FAILED_PATHS[@]+"${FAILED_PATHS[@]}"}; do
    [ -n "${_fx_seen[$p]:-}" ] && continue
    _fx_seen[$p]=1
    EXCLUDED_UNIQ+=("$p")
  done
  EXCLUDED_TOP3=("${EXCLUDED_UNIQ[@]:0:3}")
  EXCLUDED_BRIEF=$(file_list_brief "${#EXCLUDED_UNIQ[@]}" "${EXCLUDED_TOP3[@]}")
  DELIVERED_TOP3=("${DELIVERED_PATHS[@]:0:3}")
  DELIVERED_BRIEF=$(file_list_brief "$FILE_COUNT" "${DELIVERED_TOP3[@]}")
  alert test-gate "⚠️ Доставка расширений на сервер: не прошли тесты и пока не доставлены ${#EXCLUDED_UNIQ[@]} файл(ов) (${EXCLUDED_BRIEF}); остальные ${FILE_COUNT} (${DELIVERED_BRIEF}) доставлены. Упавшие тесты: ${FAILED_TESTS_BRIEF}. Следующая попытка по расписанию." \
    "Доставка расширений на сервер: ${EXCLUDED_BRIEF} не проходит тесты (${FAILED_TESTS_BRIEF}) и не доезжает до сервера, остальные файлы доставляются"
fi

# Pathspec на commit (не только на add) — если параллельная сессия уже держит
# в индексе свою незакоммиченную правку вне server-extensions/, она сюда не
# попадёт (CLAUDE.md: несколько агентов работают в одном репозитории разом).
if ! git add server-extensions/; then
  alert add "🚨 sync-extensions-auto: git add провалился — auto-sync пропущен"
  exit 1
fi
if ! git commit -m "sync: auto extensions (${FILE_COUNT} файлов) [sync-extensions-auto]" --quiet -- server-extensions/; then
  alert commit "🚨 sync-extensions-auto: git commit провалился — auto-sync пропущен"
  exit 1
fi

PUSH_OUT=""
log_event copy_committed "source_sha=$SOURCE_SHA" "config_sha=$(git rev-parse HEAD)" "file_count=$FILE_COUNT" "gate_partial=$GATE_FAILED"
if ! PUSH_OUT=$(git push 2>&1); then
  echo "$LOG_PREFIX push error tail: $(git_error_detail "$PUSH_OUT")"
  # Long tick (test gate can take 25+ min): origin moved meanwhile, push is
  # rejected as non-fast-forward. Drop our unpushed auto-commit now, otherwise
  # every later pull --ff-only fails (WP-485, stuck 05-07.11.2026). The next
  # tick re-copies from the source; nothing is lost. If this repeats (every
  # tick longer than origin stays still) nothing is delivered, so it is an
  # alert of its own class, not a silent exit.
  if echo "$PUSH_OUT" | grep -q -E 'non-fast-forward|fetch first' \
     && drop_unpushed_auto_commits; then
    log_event self_healed "reason=push_rejected_origin_moved"
    alert push-race "⚠️ Доставка расширений на сервер: пока шёл тест, GitHub ушёл вперёд, отправку отменил и пересоберу на следующем тике (само, действие не нужно; если сообщение повторяется — тик слишком долгий)"
    exit 1
  fi
  alert push "🚨 sync-extensions-auto: коммит создан локально, но push провалился (${FILE_COUNT} файлов: ${FILE_LIST}...) — требуется ручное вмешательство" "" "$(git_error_detail "$PUSH_OUT")"
  exit 1
fi
PUSH_COMPLETED=true
log_event push_completed "source_sha=$SOURCE_SHA" "config_sha=$(git rev-parse HEAD)" "file_count=$FILE_COUNT" "gate_partial=$GATE_FAILED"

alert_ok "✅ Автосинк конфигурации на сервер: ${FILE_COUNT} файлов (${FILE_LIST}...) — деплой на tsekh-1 запущен"
