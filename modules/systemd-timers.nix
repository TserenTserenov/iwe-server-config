# SPDX-License-Identifier: Apache-2.0
#
# modules/systemd-timers.nix — systemd-таймеры IWE (замена Mac launchd).
#
# Мигрирует 7 из 8 Mac launchd-задач на сервер.
# НЕ мигрируется: com.exocortex.pomodoro-alert (требует macOS GUI/notifications).
#
# Таймзона сервера: Europe/Helsinki (EEST=MSK летом, EET=MSK-1h зимой).
# Времена с пометкой «МСК» обязаны иметь явный Europe/Moscow в OnCalendar —
# без него таймер зимой срабатывает на час позже (профилировщик 26.10–02.11.2026
# шёл после stage-evaluator вместо до него, WP-545 Ф26).
#
# Секреты (создать вручную на сервере, не в git):
#   /etc/iwe/env — ANTHROPIC_API_KEY=...
#                  TELEGRAM_BOT_TOKEN=...
#                  TELEGRAM_CHAT_ID=...       (личный чат Tseren)
#                  TELEGRAM_TEAM_CHAT_ID=...  (командный канал, опционально)
#
# IWE-репозитории должны быть склонированы под iweHome до первого запуска.
# Список репозиториев: docs/repos-to-clone.md (создать в Ф3).
#
# Связь: WP-138 Ф3. see DP.SC.019 (autonomous cloud runtime)

{ config, lib, pkgs, ... }:

let
  cfg = config.tsekh.timers;
  iwe = cfg.iweHome;

  # One list for iwe-pull-repos and iwe-push-ahead: the checkouts that are committed to on this
  # host (`written_here: true` for tsekh-1 in the convergence registry, owned by iwe-local-config:
  # scripts/repo-convergence.registry.yaml). WP-539, pilot decision 03.11.2026; the hand-written
  # copies had already drifted apart (DS-principles-curriculum was in one list only). The JSON
  # copy exists because Nix has no YAML parser; a test there keeps it equal to the YAML.
  convergenceRegistry = builtins.fromJSON
    (builtins.readFile ../server-extensions/scripts/repo-convergence.registry.json);
  gitOpsRepos = lib.sort lib.lessThan (lib.concatMap
    (entry: map (c: c.path)
      (builtins.filter (c: c.host == "tsekh-1" && (c.written_here or false)) entry.checkouts))
    convergenceRegistry.repos);
  gitOpsReposBash = lib.throwIf (gitOpsRepos == [ ])
    "convergence registry lists no written_here checkouts for tsekh-1"
    (lib.concatMapStringsSep "\n      " (path: "\"${path}\"") gitOpsRepos);

  # caffeinate — macOS-специфичная команда (предотвращает сон).
  # На сервере не нужна: systemd сам не даёт процессам зависать.
  # Создаём no-op заглушку, чтобы scheduler.sh не падал с "command not found".
  caffeinate-stub = pkgs.writeShellScriptBin "caffeinate" ''
    # no-op: на Linux системный сон не применяется к серверу
    while [ $# -gt 0 ]; do
      case "$1" in
        -w) shift; shift ;;  # -w <PID> — ждём завершения PID, на сервере пропускаем
        -*) shift ;;
        *) break ;;
      esac
    done
  '';

  # Пакеты, доступные в PATH всех IWE-сервисов.
  # Используем опцию `path` (не environment.PATH) — NixOS-паттерн для systemd сервисов,
  # не конфликтует с auto-generated PATH от systemd module.
  # NixOS добавляет /bin и /sbin к КАЖДОМУ элементу path (и к пакетам, и к строкам).
  # Поэтому строку указываем как PREFIX ("/home/tseren/.npm-global"), не как готовый путь.
  # Результат: .npm-global/bin (claude CLI) и .npm-global/sbin (безвредно, не существует).
  # Python с зависимостями: pyyaml (rule-classifier), psycopg2 (dt-collect-neon).
  # Используется и в commonPath (чтобы python3 был доступен скриптам strategist/dt-collect),
  # и явно через ${pythonForIWE}/bin/python3 для rule-classifier.
  # asyncpg + aiohttp — для activity-hub sync-iwe (runner.py читает persona, пишет в learning).
  pythonForIWE = pkgs.python3.withPackages (ps: with ps; [ pyyaml psycopg2 cryptography asyncpg aiohttp ]);

  # postgresql — psql для unsatisfied-report.sh и других синхронизаторов.
  # nodejs — npx для knowledge-mcp/scripts/reindex.sh (mcp reindex task).
  # perl — используется в template-sync.sh (line 113, YAML парсинг).
  # /run/wrappers — setuid-обёртки NixOS (в т.ч. sudo); без неё скрипты, вызывающие
  # `sudo` под systemd (backup-stress-test.sh SC4/SC5), падают с "нет sudo?"
  # (WP-317 инцидент 25.07.2026: FAIL=2 WARN=3 из-за отсутствия sudo в PATH юнита).
  # restic — backup-stress-test.sh SC1/SC3 вызывают `restic` (в т.ч. внутри sudo bash -c,
  # который наследует этот же PATH — secure_path в sudoers не задан). Без пакета в commonPath —
  # "restic: command not found" (WP-317, тот же инцидент, довылавлено 25.07.2026).
  #
  # iweTgShim — узкий, управляемый shim только на iwe-tg (не весь DS-my-strategy/scripts/,
  # 300+ файлов там — риск коллизии имён с системными командами при попадании в PATH).
  # `command -v iwe-tg` внутри session-guard.sh (audit --cleanup-orphans) молча уходил
  # в "iwe-tg unavailable" на каждом из ~71 IWE-юнита — сторож видел зависшие семафоры
  # ночного цикла, но алерт в Telegram никогда не доходил (найдено 01.09.2026,
  # пир-сессия с Codex, tsekh-1 orphan-sweep не молчал в логе, но не в TG).
  iweTgShim = pkgs.runCommand "iwe-tg-shim" { } ''
    mkdir -p $out/bin
    ln -s ${iwe}/DS-my-strategy/scripts/iwe-tg $out/bin/iwe-tg
  '';

  # serverNotify <source-id> <text> — the one sending path for the watchers below
  # (WP-568 Ф12 С4 stage 2, 07.11.2026). iwe-notify hands the text to the gateway,
  # which picks live chat / morning digest by the source row in
  # DS-my-strategy/scripts/telegram-transport-allowlist.conf; a direct Bot API
  # send happens only inside iwe-notify when the gateway is unreachable, and is
  # counted in the digest. Exit 0 = delivered or deferred to the digest.
  # Without iwe-notify (root scripts not synced yet) nothing is sent and the
  # failure is logged — a fallback curl here would be the bypass this replaces.
  serverNotify = pkgs.writeShellScript "iwe-server-notify" ''
    set -uo pipefail
    export IWE_ROOT="${iwe}"
    export PATH="${lib.makeBinPath (with pkgs; [ coreutils curl bash gnugrep gnused jq ])}:$PATH"
    notify="${iwe}/scripts/iwe-notify"
    if [ ! -x "$notify" ]; then
      ${pkgs.util-linux}/bin/logger -p user.err -t iwe-server-notify "iwe-notify missing at $notify — message from $1 not sent"
      exit 1
    fi
    exec "$notify" --source "$1" -- "$2"
  '';

  # WP-467 Ф5: одна среда asyncpg и одно отображение Neon-переменных для
  # адаптера и сверки. Reference DSN получается из subscription без записи в лог.
  wp467Runner = name: pkgs.writeShellScript "wp467-${name}" ''
    set -euo pipefail
    export SUBSCRIPTION_DB_URL="''${NEON_SUBSCRIPTION_URL:?}"
    export LEARNING_DB_URL="''${NEON_LEARNING_URL:?}"
    REFERENCE_DB_URL="$(${pythonForIWE}/bin/python3 -c 'import os, urllib.parse; u=urllib.parse.urlsplit(os.environ["NEON_SUBSCRIPTION_URL"]); print(urllib.parse.urlunsplit(u._replace(path="/reference")))')"
    export REFERENCE_DB_URL
    exec ${pythonForIWE}/bin/python3 ${iwe}/DS-my-strategy/scripts/wp467-f4-entitlements-${name}.py
  '';

  wp467Cycle = pkgs.writeShellScript "wp467-entitlements-cycle" ''
    set -euo pipefail
    ${wp467Runner "adapter"}
    ${wp467Runner "reconcile"}
  '';

  # gnutar: day_open_materialize_inputs unpacks `git archive` with tar. Without
  # it iwe-night-cycle-verify-day failed silently every morning (15, 17, 18.11)
  # as "не смог прочитать current/DayPlan … с сервера" (WP-484 F313).
  commonPath = with pkgs; [ git openssh bash curl jq gawk gnutar caffeinate-stub postgresql pythonForIWE nodejs perl gh restic iweTgShim ]
    ++ [ "/home/tseren/.npm-global" "/run/wrappers" ];

  commonEnv = {
    HOME = "/home/tseren";
  };

  # WP-494 F30: mobile overview working folder (site/ is the only published part).
  mobileOverviewHome = "${commonEnv.HOME}/.local/share/iwe-mobile";

  # WP-455 Ф11: NixOS-фикс для python-bitcoinlib (см. комментарий у systemd.services.wp455-ots-*)
  # + PATH-добавка для user-space venv opentimestamps-client (нет в nixpkgs).
  wp455OtsLdPreload = "/nix/store/2fxp204b9jh1s3lpggdlnws44vvzw1w9-openssl-3.4.3/lib/libcrypto.so";
  wp455OtsPath = commonPath ++ [ "/home/tseren/.local" ];
  # X1 (F11-anchoring-rollout-design.md §4): off-DB копия .ots-доказательств,
  # закрывает класс "Neon PITR/branch-reset переписал историю ниже SQL". Клон
  # remote bare-репо DS-IT-systems/audit-timestamps уже на диске (pilot go 22.07).
  wp455OtsEnv = commonEnv // {
    LD_PRELOAD              = wp455OtsLdPreload;
    AUDIT_TIMESTAMPS_REPO_DIR = "${iwe}/DS-IT-systems/audit-timestamps";
  };

  # LMS database over the wg-lms tunnel (WP-542 F11): this file holds only
  # the LMS database address (pointing at 10.0.0.147 via the tunnel); listed
  # after /etc/iwe/env so it wins over the old, unreachable address there.
  lmsTunnelEnvFile = "/home/tseren/.secrets/lms-wg.env";

  commonServiceConfig = {
    User            = "tseren";
    Type            = "oneshot";
    EnvironmentFile = "/etc/iwe/env";
    StandardOutput  = "journal";
    StandardError   = "journal";
  };

  # OnFailure → iwe-failure-alert@<full-unit-name>.service
  # %n = полное имя юнита включая суффикс (iwe-scheduler.service).
  # Внутри template %i = "iwe-scheduler.service" — валидно для journalctl -u.
  # НЕ %N: для не-шаблонных юнитов %N тоже включает .service → двойной суффикс.
  commonUnitConfig = {
    OnFailure = "iwe-failure-alert@%n.service";
  };

  # Pre-tick fetch-сторож репозиториев — сообщает о возможном разрыве «GitHub ≠ сервер».
  # Запускается как ExecStartPre перед iwe-scheduler.service. Префикс `-` в ExecStartPre
  # → отказ сторожа НЕ блокирует ExecStart (scheduler стартует с тем кодом что есть).
  # WP-7 фаза S-A (7 мая 2026, см. inbox/WP-7-platform-tech-debt.md «Server (sync infra)»).
  #
  # Стратегия:
  #   - fetch --prune (не меняет рабочее дерево; продвижение HEAD — у verified-sync)
  #   - timeout 60s per repo (защита от network hang)
  #   - GIT_TERMINAL_PROMPT=0 + BatchMode=yes (детерминированный fail без password prompt)
  #   - skip dirty репо (защита локальных правок) + grace-період 30s + retry,
  #     чтобы не алертить на транзиентный dirty от фоновых синхронизаторов
  #     (synchronizer пишет sync-hashes/pulse state, knowledge-mcp reindex и т.п.)
  #   - алерт о dirty только если самая свежая правка старше
  #     PULL_REPOS_DIRTY_MIN_AGE_MIN (180 мин): свежие правки = живая сессия
  #   - exit 0 always (не блокирует scheduler tick)
  #
  # Исключения: DS-my-strategy обновляет собственный защищённый сервис;
  # FMT-exocortex-template не входит в список этого сторожа.
  pullScript = pkgs.writeShellScript "iwe-pull-repos" ''
    set -uo pipefail
    export GIT_TERMINAL_PROMPT=0
    export GIT_SSH_COMMAND="ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new"

    # WP-7: pullScript и pushAheadScript ходят по одному и тому же списку
    # репо и запускаются из ЧЕТЫРЁХ мест — своих таймеров iwe-pull-repos /
    # iwe-push-ahead (2h цикл) И как ExecStartPre юнита iwe-scheduler.
    # OnBootSec-сдвиг между двумя таймерами (5min vs 20min) переживает
    # только до первого рестарта/rebuild любого из них — за 72 дня аптайма
    # сдвиг схлопнулся, оба сервиса стартовали в одну секунду, конкурентный
    # прежний `git pull` на одном working tree задваивал FETCH_HEAD →
    # `fatal: Cannot rebase onto multiple branches` (peer-session
    # 2026-07-10-01-tsekh-timer-race, воспроизведено живьём). Non-blocking
    # flock на общий лок-файл сериализует все четыре источника разом; при
    # коллизии тик молча пропускается (нет смысла называть конкурента по
    # имени в логе — их несколько) — следующий тик через 2ч решит вопрос,
    # ждать здесь незачем.
    exec 200>"${iwe}/.iwe-git-ops.lock"
    if ! ${pkgs.util-linux}/bin/flock -n 200; then
      ${pkgs.util-linux}/bin/logger -t iwe-pull-repos "lock busy, skipping tick"
      exit 0
    fi

    # iwesys/guide-kit removed 08.09.2026 (WP-545 Ф12): no unit, timer or
    # scheduler task on this host reads it — an unwatched clone is not a risk,
    # a watched-but-unused one is only alert noise.
    repos=(
      ${gitOpsReposBash}
    )

    failed=()
    fetch_pending_dir="''${PULL_REPOS_FETCH_PENDING_DIR:-${iwe}/.iwe-runtime/iwe-pull-repos-fetch-pending.d}"
    ${pkgs.coreutils}/bin/mkdir -p "$fetch_pending_dir" 2>/dev/null || true
    # One retry of a fast fetch failure costs ~12 s under the shared lock held
    # for the whole loop; during a GitHub-wide refusal every repo would retry,
    # so the run gets at most this many retries in total.
    fetch_retries_left=2
    for repo in "''${repos[@]}"; do
      dir="${iwe}/$repo"
      # Marker of a failed fetch on the previous tick (WP-545 Ф28, see the fetch below);
      # any tick that does not reach the fetch clears it, so "два запуска подряд" stays true.
      fetch_pending="$fetch_pending_dir/''${repo//\//__}"
      if [ ! -d "$dir/.git" ]; then
        echo "SKIP: $repo (не клонирован)"
        ${pkgs.coreutils}/bin/rm -f "$fetch_pending"
        continue
      fi
      cd "$dir" || { failed+=("$repo (cd failed)"); ${pkgs.coreutils}/bin/rm -f "$fetch_pending"; continue; }
      # DS-agent-workspace: исключить scheduler/feedback-triage/ из dirty-check.
      # Это output ночного агента, коммитится auto-commit.sh (git add -A + push,
      # synchronizer agent-workspace-commit, 05:00+ МСК, см. DS-agent-workspace/scripts/auto-commit.sh).
      # Алерт в окне до auto-commit = ложное срабатывание (peer-session 2026-06-11-01).
      # auditor/ убран из hardcoded grep (BDR8): теперь он в .gitignore DS-agent-workspace
      # (BDR6) → git status его не показывает, спецобработка не нужна (gitignore-driven).
      if [ "$repo" = "DS-agent-workspace" ]; then
        dirty_non_triage=$(${pkgs.git}/bin/git status --porcelain 2>/dev/null | ${pkgs.gnugrep}/bin/grep -v '^?? scheduler/feedback-triage/' || true)
      else
        dirty_non_triage=$(${pkgs.git}/bin/git status --porcelain 2>/dev/null)
      fi
      if [ -n "$dirty_non_triage" ]; then
        # Grace-период: фоновые синхронизаторы (DS-ai-systems synchronizer auto-commits,
        # knowledge-mcp reindex и т.п.) могут оставлять untracked/modified файлы на
        # секунды до собственного коммита. Ждём 30s и проверяем повторно — если всё
        # ещё dirty, считаем настоящим локальным изменением и алертим.
        # Auto-stash для двух репо удалён (WP-7 WD, 2026-05-30) — он маскировал
        # broken auto-commit (f70e466 regression) и накапливал бы stash@{N}.
        # Истинный fix — починить writer (DS-agent-workspace auto-commit.sh) и
        # gitignore (DS-ecosystem-development) — см. runbook docs/runbooks/watchdog-dirty-alert.md.
        echo "DIRTY: $repo (transient? grace 30s)"
        ${pkgs.coreutils}/bin/sleep 30
        if [ "$repo" = "DS-agent-workspace" ]; then
          dirty_non_triage_after=$(${pkgs.git}/bin/git -c core.quotePath=false status --porcelain 2>/dev/null | ${pkgs.gnugrep}/bin/grep -v '^?? scheduler/feedback-triage/' || true)
        else
          dirty_non_triage_after=$(${pkgs.git}/bin/git -c core.quotePath=false status --porcelain 2>/dev/null)
        fi
        if [ -n "$dirty_non_triage_after" ]; then
          # Включаем `git status --porcelain` вывод (первые 5 путей) в failed[],
          # чтобы TG-алерт сразу показывал ЧТО dirty, а не только факт dirty.
          # head -3 чтобы при worst-case (15 dirty repos) не упереться в TG message limit ~4096 chars
          dirty_paths=$(echo "$dirty_non_triage_after" | ${pkgs.coreutils}/bin/head -3 | ${pkgs.coreutils}/bin/tr '\n' '|')
          dirty_paths="''${dirty_paths%|}"
          echo "DIRTY: $repo (uncommitted changes — пропускаю pull): $dirty_paths"
          # WP-484 (07.11): a live session edits files for tens of minutes before
          # committing (PACK-rhetoric 09:01 edit → 09:23 alert → 09:52 commit), and
          # the 30s grace above cannot tell that from abandoned edits. Alert only
          # when the newest dirty file is older than the threshold; fresher edits
          # still skip the pull but stay in the log only. A path without a readable
          # mtime (deleted, oddly quoted) counts as old, so the alert is never lost.
          dirty_min_age_min="''${PULL_REPOS_DIRTY_MIN_AGE_MIN:-180}"
          [[ "$dirty_min_age_min" =~ ^[0-9]+$ ]] || dirty_min_age_min=180
          newest_mtime=0
          while IFS= read -r dirty_line; do
            dirty_path="''${dirty_line:3}"
            dirty_path="''${dirty_path##* -> }"
            path_mtime=$(${pkgs.coreutils}/bin/stat -c %Y -- "$dirty_path" 2>/dev/null) || continue
            [ "$path_mtime" -gt "$newest_mtime" ] && newest_mtime=$path_mtime
          done <<< "$dirty_non_triage_after"
          if [ "$newest_mtime" -gt 0 ]; then
            dirty_age_min=$(( ($(${pkgs.coreutils}/bin/date +%s) - newest_mtime) / 60 ))
            if [ "$dirty_age_min" -lt "$dirty_min_age_min" ]; then
              echo "DIRTY-FRESH: $repo (newest edit ''${dirty_age_min}min old < ''${dirty_min_age_min}min — likely a live session, no alert)"
              ${pkgs.coreutils}/bin/rm -f "$fetch_pending"
              continue
            fi
          fi
          # A checkout on a work branch holds another session's unfinished
          # edits (05.11: PACK-agent-rules on a WP-7 branch); the bare text read
          # to the pilot as "your rules are not saved" (WP-568 Ф12).
          dirty_branch=$(${pkgs.git}/bin/git rev-parse --abbrev-ref HEAD 2>/dev/null || echo "")
          case "$dirty_branch" in
            ""|HEAD|main|master)
              failed+=("$repo (несохранённые правки, обновление пропущено: $dirty_paths)") ;;
            *)
              failed+=("$repo (незаконченная работа другой сессии на ветке $dirty_branch, обновление пропущено; вам делать ничего не нужно: $dirty_paths)") ;;
          esac
          ${pkgs.coreutils}/bin/rm -f "$fetch_pending"
          continue
        fi
        echo "RECOVERED: $repo (был транзиентный dirty, продолжаю pull)"
      fi
      # WP-484 Ф108/Ф111 (17.08, peer-session with Codex,
      # DS-my-strategy/sessions/2026-08/17/2026-08-17-14-ds-publish-migration-tails/):
      # fetch --prune, not pull --ff-only. This sentinel is a WATCHER
      # (checks divergence, alerts, never expected to change the working
      # tree by design — the comment on its own docstring calls it that
      # explicitly), so it never needed to touch the checkout's files at
      # all. `pull --ff-only` did so anyway, which is exactly the class of
      # unrelated write this whole migration exists to remove from a
      # checkout shared with 9+ concurrent agent sessions: a fast-forward
      # pull still mutates the working tree, still can collide with a
      # session's own uncommitted edit mid-flight, and the old
      # `-c pull.rebase=false` defense-in-depth comment above (FETCH_HEAD
      # race routing --ff-only through the rebase backend) is now moot --
      # `fetch` never invokes any merge/rebase backend, so that race can't
      # occur in the first place. `--prune` keeps the one useful side
      # effect (stale remote-tracking branches removed) without touching a
      # single tracked or untracked file on disk.
      # WP-545 Ф28 (05.11, peer-session 2026-11-05-11-wp545-sync-alert-fixes,
      # pilot's decision): same policy as iwe-verified-sync — one retry after
      # 10 s for a fast failure (not a timeout), and a fetch failure reaches
      # Telegram only on the second consecutive tick; the first leaves a marker,
      # a successful fetch clears it. GitHub refused the server key for minutes
      # on 04.11 and 05.11 and it passed by itself.
      fetch_rc=0
      fetch_out=$(${pkgs.coreutils}/bin/timeout 60s ${pkgs.git}/bin/git fetch --prune 2>&1) || fetch_rc=$?
      if [ "$fetch_rc" -ne 0 ] && [ "$fetch_rc" -ne 124 ] && [ "$fetch_retries_left" -gt 0 ]; then
        fetch_retries_left=$((fetch_retries_left - 1))
        [ -n "$fetch_out" ] && echo "$fetch_out"
        echo "RETRY: $repo (rc=$fetch_rc) in 10s"
        ${pkgs.coreutils}/bin/sleep 10
        fetch_rc=0
        fetch_out=$(${pkgs.coreutils}/bin/timeout 60s ${pkgs.git}/bin/git fetch --prune 2>&1) || fetch_rc=$?
      fi
      [ -n "$fetch_out" ] && echo "$fetch_out"
      if [ "$fetch_rc" -eq 0 ]; then
        echo "OK: $repo"
        ${pkgs.coreutils}/bin/rm -f "$fetch_pending"
        continue
      fi
      if [ "$fetch_rc" -eq 124 ]; then
        fetch_reason="GitHub уже два запуска подряд не отвечает вовремя"
      else
        case "$fetch_out" in
          *"Permission denied (publickey)"*|*"Repository not found"*|*"Authentication failed"*)
            fetch_reason="GitHub уже два запуска подряд не принимает ключ сервера; часто это временное ограничение GitHub" ;;
          *"Could not resolve host"*|*"Connection refused"*|*"Connection reset"*|*"Connection closed"*|*"Connection timed out"*|*"Network is unreachable"*)
            fetch_reason="сервер уже два запуска подряд не может связаться с GitHub" ;;
          *) fetch_reason="git уже два запуска подряд не может получить обновления, причина в журнале сервера" ;;
        esac
      fi
      if [ -f "$fetch_pending" ]; then
        echo "FAIL: $repo (rc=$fetch_rc, second consecutive tick)"
        failed+=("$repo ($fetch_reason)")
      else
        echo "FAIL: $repo (rc=$fetch_rc, first tick - alert deferred)"
        ${pkgs.coreutils}/bin/touch "$fetch_pending" 2>/dev/null || true
      fi
    done

    # Telegram-алерт для отдельных отказов, кроме DS-agent-workspace.
    # exit 0 always — не блокируем scheduler tick.
    # WP-568/538, 23.10.2026 (пир-сессия razbor-dampa-bota): до этой правки
    # дедуп был на уровне ВСЕГО набора failed[] одним общим hash — смена
    # состава (один repo вылечился, другой заболел) меняла общий hash и
    # переотправляла алерт по ВСЕМ repo, даже тем, чей dirty-diff не менялся
    # тиками подряд (живой случай: DS-Knowledge-Index-Tseren слал одно и то
    # же предупреждение про один и тот же некоммиченный файл 8 раз за ночь).
    # Теперь дедуп — per-repo: каждый repo дедупится по hash СВОЕЙ записи
    # отдельно, а при истечении TTL повтор уходит с пометкой возраста
    # (сколько часов без изменений), не молча и не как будто впервые.
    if [ "''${#failed[@]}" -gt 0 ]; then
      # Одна и та же неизменная проблема repo напоминается раз в сутки, не раз
      # в час (WP-568, peer-session 2026-10-24-07: тот же dirty-файл приходил
      # пилоту каждый тик 26-27ч подряд). Новая или изменившаяся проблема
      # (другой набор путей/статус) имеет другой хэш и уходит сразу.
      # Некорректный PULL_REPOS_DEDUP_TTL_MIN откатывается на 1440 минут по
      # умолчанию (не exit 1 — весь файл держит инвариант "exit 0 всегда, не
      # блокируем тик планировщика"), но сигнал не тихий: логируется с
      # приоритетом user.warning, заметным в `journalctl -p warning`.
      dedup_ttl_min="''${PULL_REPOS_DEDUP_TTL_MIN:-1440}"
      if ! [[ "$dedup_ttl_min" =~ ^[0-9]+$ ]]; then
        ${pkgs.util-linux}/bin/logger -p user.warning -t iwe-pull-repos "invalid PULL_REPOS_DEDUP_TTL_MIN='$dedup_ttl_min' — используется значение по умолчанию 1440 минут"
        dedup_ttl_min=1440
      fi
      dedup_state_dir="''${PULL_REPOS_DEDUP_STATE_DIR:-${iwe}/.iwe-runtime/iwe-pull-repos-dedup.d}"
      ${pkgs.coreutils}/bin/mkdir -p "$dedup_state_dir" 2>/dev/null || true

      now=$(${pkgs.coreutils}/bin/date -u +%s)
      to_send=()
      for item in "''${failed[@]}"; do
        # DS-agent-workspace уже присутствует в суточной сводке источников
        # индекса. Сторож сохраняет причину в журнале, но не дублирует её в TG.
        if [[ "$item" == 'DS-agent-workspace '* ]]; then
          ${pkgs.util-linux}/bin/logger -t iwe-pull-repos "DS-agent-workspace routed to index digest: $item"
          continue
        fi
        # Санитизация имени repo для state-файла (холодное ревью, 23.10):
        # 4 из 16 repos в списке выше несут "/" в каноническом имени
        # (DS-IT-systems/DS-ai-systems и т.п.) — без замены "/" state_file
        # превращался бы в путь во вложенной, никогда не созданной
        # директории, printf падал тихо (`|| true`), и именно для этих repo
        # дедуп вообще не работал бы — тот же класс спама, который эта
        # правка и закрывает.
        repo_key="''${item%% *}"
        repo_key="''${repo_key//\//__}"
        item_hash=$(${pkgs.coreutils}/bin/printf '%s' "$item" | ${pkgs.coreutils}/bin/sha256sum | ${pkgs.coreutils}/bin/cut -c1-16)
        state_file="$dedup_state_dir/$repo_key"
        prev_hash="" prev_ts=0 first_ts=0
        if [ -f "$state_file" ]; then
          read -r prev_hash prev_ts first_ts < "$state_file" 2>/dev/null || true
        fi
        if [ "$prev_hash" = "$item_hash" ] && [[ "$prev_ts" =~ ^[0-9]+$ ]] \
            && [ "$prev_ts" -le "$now" ] \
            && [ $(( (now - prev_ts) / 60 )) -lt "$dedup_ttl_min" ]; then
          continue
        fi
        if [ "$prev_hash" = "$item_hash" ] && [[ "$first_ts" =~ ^[0-9]+$ ]] && [ "$first_ts" -gt 0 ]; then
          age_h=$(( (now - first_ts) / 3600 ))
          to_send+=("$item [без изменений ''${age_h}ч]")
        else
          first_ts=$now
          to_send+=("$item")
        fi
        # Запись state ТОЛЬКО здесь, при фактической отправке этого repo
        # (тот же мотив, что в прежней версии, WP-538 01.09) — безусловная
        # запись на каждом тике продлевала бы TTL-окно бесконечно, и
        # длящаяся проблема замолчала бы навсегда вместо периодического
        # напоминания раз в dedup_ttl_min минут.
        ${pkgs.coreutils}/bin/printf '%s %s %s\n' "$item_hash" "$now" "$first_ts" > "$state_file" 2>/dev/null || true
      done

      # Уборка state-файлов repo, вылечившихся с прошлого тика — иначе
      # каталог растёт бесконечно записями о давно решённых проблемах.
      for sf in "$dedup_state_dir"/*; do
        [ -e "$sf" ] || continue
        sf_repo=$(${pkgs.coreutils}/bin/basename "$sf")
        if [ "$sf_repo" = DS-agent-workspace ]; then
          ${pkgs.coreutils}/bin/rm -f "$sf"
          continue
        fi
        still_failed=0
        for item in "''${failed[@]}"; do
          item_repo_key="''${item%% *}"
          item_repo_key="''${item_repo_key//\//__}"
          if [ "$item_repo_key" = "$sf_repo" ]; then
            still_failed=1
            break
          fi
        done
        [ "$still_failed" -eq 0 ] && ${pkgs.coreutils}/bin/rm -f "$sf"
      done

      if [ "''${#to_send[@]}" -gt 0 ]; then
        msg="⚠️ На tsekh-1 сторож свежести не завершил проверку: ''${to_send[*]}. Рабочие файлы не менялись. Дальше: поручите агенту проверить журнал и владельцев локальных правок. Решение от вас пока не требуется. Повтор той же проблемы — не чаще раза в сутки."
        ${serverNotify} iwe-pull-repos "$msg" || true
      else
        ${pkgs.util-linux}/bin/logger -t iwe-pull-repos "all ''${#failed[@]} problem(s) withheld from Telegram (dedup or index-digest route)"
      fi
    fi

    exit 0
  '';

  # verified-sync — WP-545 Ф12 (08.09.2026, peer-session
  # 2026-09-08-15-wp545-pull-repos-audit with Codex, АрхГейт f12-archgate.md).
  # Generalises the Ф11 inline script (which advanced only DS-ai-systems) into
  # one pinned binary for every clone consumed by headless units: pull-only,
  # ff-only, fail-closed, provenance state per clone, deduplicated alerts.
  # The source is a plain shell file (shellcheck at build time, smoke test in
  # scripts/tests/); it is pinned into /nix/store so a bad commit in an
  # auto-updated checkout can never break the verifier that checks it.
  # Policy, state format and failure classes: scripts/iwe-verified-sync.sh header.
  verifiedSync = pkgs.writeShellApplication {
    name = "iwe-verified-sync";
    runtimeInputs = with pkgs; [ git coreutils util-linux gnugrep gnused ];
    runtimeEnv.IWE_SERVER_NOTIFY = "${serverNotify}";
    text = builtins.readFile ../scripts/iwe-verified-sync.sh;
  };
  # ExecStartPre pair for a consumer unit: `-sync` never blocks (its refusal
  # already alerts), `fresh` blocks the start (exit 1 → OnFailure alert).
  # Order matters: sync first, then the gate on the state it just wrote.
  verifiedSyncPre = repo: branch: state: [
    "-${verifiedSync}/bin/iwe-verified-sync sync --repo ${iwe}/${repo} --branch ${branch} --state ${state}"
    "${verifiedSync}/bin/iwe-verified-sync fresh --repo ${iwe}/${repo} --branch ${branch} --state ${state}"
  ];

  # Writer-delivery: пушит локальные коммиты, сделанные сессиями НА СЕРВЕРЕ,
  # которые иначе зависают (commit-without-push) → divergence → pull-repos alert
  # каждые 2ч (см. инцидент DS-Knowledge-Index-Tseren, peer-session 2026-06-11-01).
  # Архитектурный инвариант (выбор пилота): сторож `iwe-pull-repos` остаётся
  # НАБЛЮДАТЕЛЕМ (только pull + alert), доставка committed-work — отдельный сервис.
  # Push строго при: clean tree AND ahead>0 AND behind==0 (нет divergence, нет merge,
  # нет мутации истории). Diverged-репо НЕ трогаем — их ловит pull-repos alert.
  pushAheadScript = pkgs.writeShellScript "iwe-push-ahead" ''
    set -uo pipefail
    export GIT_TERMINAL_PROMPT=0
    export GIT_SSH_COMMAND="ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new"

    # WP-7: тот же lock-файл, что и iwe-pull-repos (см. комментарий там) —
    # оба сервиса ходят по идентичному списку репо, non-blocking flock
    # предотвращает конкурентный git fetch/pull на одном working tree.
    exec 200>"${iwe}/.iwe-git-ops.lock"
    if ! ${pkgs.util-linux}/bin/flock -n 200; then
      ${pkgs.util-linux}/bin/logger -t iwe-push-ahead "lock busy, skipping tick"
      exit 0
    fi

    repos=(
      ${gitOpsReposBash}
    )

    failed=()
    for repo in "''${repos[@]}"; do
      dir="${iwe}/$repo"
      [ -d "$dir/.git" ] || continue
      cd "$dir" || continue
      # Только чистое дерево — dirty-репо не наша забота (их обрабатывает sync/pull).
      [ -z "$(${pkgs.git}/bin/git status --porcelain 2>/dev/null)" ] || continue
      # Должен быть upstream tracking branch, иначе push некуда.
      up=$(${pkgs.git}/bin/git rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null) || continue
      ${pkgs.coreutils}/bin/timeout 30s ${pkgs.git}/bin/git fetch --quiet 2>/dev/null || continue
      ahead=$(${pkgs.git}/bin/git rev-list --count "$up"..HEAD 2>/dev/null || echo 0)
      behind=$(${pkgs.git}/bin/git rev-list --count HEAD.."$up" 2>/dev/null || echo 0)
      # Push только когда строго впереди и не позади — никакого merge/rebase.
      if [ "$ahead" -gt 0 ] && [ "$behind" -eq 0 ]; then
        if ${pkgs.coreutils}/bin/timeout 30s ${pkgs.git}/bin/git push 2>&1; then
          echo "PUSHED: $repo ($ahead commit(s))"
        else
          echo "PUSH-FAIL: $repo"
          failed+=("$repo (push failed)")
        fi
      fi
    done

    # TG-алерт только при реальном push-failure (не на каждый skip). exit 0 always.
    if [ "''${#failed[@]}" -gt 0 ]; then
      msg="⚠️ На tsekh-1 не удалось отправить на GitHub сохранённые правки: ''${failed[*]}. Правки на сервере целы, следующая попытка через 2 часа. Что делать: если повторится, поручите агенту разобрать журнал отправки правок."
      ${serverNotify} iwe-push-ahead "$msg" || true
    fi

    exit 0
  '';

  paymentRegistryAlert = pkgs.writeShellScript "payment-registry-alert"
    (builtins.readFile ../scripts/payment-registry-alert.sh);
  # OnSuccess закрывает инцидент реестра: OnFailure сам о восстановлении не узнаёт.
  paymentRegistryUnitConfig = commonUnitConfig // {
    OnSuccess = "payment-registry-recovered@%n.service";
  };
  # Shared by the 30-min and the nightly subscription sync (flock).
  subscriptionSyncLock = "${iwe}/.iwe-runtime/payment-registry-subscription-sync.lock";

  # Скрипт TG-алерта.
  # TELEGRAM_BOT_TOKEN / TELEGRAM_CHAT_ID — из EnvironmentFile /etc/iwe/env (личный чат).
  # TELEGRAM_TEAM_CHAT_ID — опционально; если задан, алерт дублируется в командный канал.
  # Вызывается как: iwe-alert <unit-name> (С суффиксом .service -- %i внутри
  # iwe-failure-alert@ template это полный %n упавшего юнита, стале-комментарий
  # "без суффикса" исправлен 26.08, journalctl -u работает с суффиксом так же).
  alertScript = pkgs.writeShellScript "iwe-alert" ''
    set -euo pipefail
    unit="$1"
    host="tsekh-1"
    # Человекочитаемое имя (WP-545, 26.08, находка из РП538 сессии 12): голое
    # имя юнита ("iwe-day-close-pipeline-watchdog.service") нечитаемо без
    # агента. Лёгкий фикс (решение пилота: не заводить базу описаний на 34
    # сервиса с прод-деплоем NixOS ради неё) -- срезать iwe-/.service и
    # дефисы на пробелы, полное служебное имя остаётся в сообщении отдельной
    # строкой для journalctl.
    human_name="''${unit%.service}"
    human_name="''${human_name#iwe-}"
    human_name="''${human_name//-/ }"
    # Служебное имя юнита и команда journalctl (WP-538 Ф7, 08.09, пир-сессия
    # с Kimi+Codex) -- только в собственный журнал этого сервиса
    # (StandardOutput/Error = journal ниже), не в текст пилоту: сырая
    # английская команда и голое имя юнита с точкой-service нарушали
    # разговорный стиль (DP.SC.050). Агент ищет деталь через
    # `journalctl -u iwe-failure-alert@<unit>.service`.
    echo "unit=$unit journal_hint=journalctl -u $unit --since -1h"
    send_tg() {
      ${pkgs.curl}/bin/curl -s --max-time 10 -X POST \
        "https://api.telegram.org/bot''${TELEGRAM_BOT_TOKEN}/sendMessage" \
        -d "chat_id=$1" \
        --data-urlencode "text=$2" \
        > /dev/null
    }
    # Payment alerts use the same personal delivery path and own their retry state.
    case "$unit" in
      payment-registry-sync-*)
        exec ${paymentRegistryAlert} failure "$unit"
        ;;
    esac
    # Остальные сбои (WP-568, пир-сессия 2026-10-30-02): один сбой - строка в
    # сводку; срочное сообщение только если задача не выполняется 15 минут и
    # дольше (минимум 3 сбоя подряд), не чаще раза в 6 часов на задачу.
    # Одиночный сбой связи (брокер ссылок, 30.10: 3 сообщения за 3 минуты из-за
    # временного отказа ключа GitHub) в чат не идёт.
    state_dir="''${HOME:-/home/tseren}/IWE/.claude/state/failure-alert"
    log="$state_dir/$unit.log"
    now=$(${pkgs.coreutils}/bin/date +%s)
    count=1
    first=$now
    # Цепочка сбоев: пауза больше 20 минут между сбоями начинает счёт заново
    # (успех между сбоями в журнал не пишется, поэтому редкие одиночные сбои
    # частой задачи в одну цепочку не склеиваются). Любая ошибка с состоянием
    # не должна помешать отправке: все чтения проверяются на число.
    if ${pkgs.coreutils}/bin/mkdir -p "$state_dir" 2>/dev/null; then
      prev=$(${pkgs.coreutils}/bin/tail -n 1 "$log" 2>/dev/null) || true
      case "$prev" in ""|*[!0-9]*) prev=0 ;; esac
      keep=""
      # Chain window: a caller whose own failures are spaced by its timer
      # period plus a kill (iwe-tsekh1-sync: 20 min ticks, 600 s timeout)
      # widens it, or every failure would restart the chain at 1 (WP-539 Ф22).
      chain_window="''${IWE_ALERT_CHAIN_WINDOW_SEC:-1200}"
      case "$chain_window" in ""|*[!0-9]*) chain_window=1200 ;; esac
      if [ $((now - prev)) -le "$chain_window" ]; then
        keep=$(awk -v c="$((now - 14400))" '$1 ~ /^[0-9]+$/ && $1 >= c' "$log" 2>/dev/null) || true
      fi
      { if [ -n "$keep" ]; then ${pkgs.coreutils}/bin/printf '%s\n' "$keep"; fi; echo "$now"; } > "$log.tmp" 2>/dev/null \
        && ${pkgs.coreutils}/bin/mv "$log.tmp" "$log" 2>/dev/null || true
      count=$(${pkgs.coreutils}/bin/wc -l < "$log" 2>/dev/null | ${pkgs.coreutils}/bin/tr -d ' ') || true
      first=$(${pkgs.coreutils}/bin/head -n 1 "$log" 2>/dev/null) || true
    fi
    case "$count" in ""|*[!0-9]*) count=1 ;; esac
    case "$first" in ""|*[!0-9]*) first=$now ;; esac
    last_urgent=$(${pkgs.coreutils}/bin/cat "$state_dir/$unit.urgent" 2>/dev/null) || true
    case "$last_urgent" in ""|*[!0-9]*) last_urgent=0 ;; esac
    urgent=0
    if [ "$count" -ge 3 ] && [ $((now - first)) -ge 900 ] && [ $((now - last_urgent)) -ge 21600 ]; then
      urgent=1
    fi
    # One attempt through iwe-notify. Its outcome is authoritative, including a
    # durable digest acceptance; a failed/ambiguous attempt never triggers raw curl.
    gate_ok() {
      local out rc=0
      out=$(${serverNotify} iwe-failure-alert "$1") || rc=$?
      echo "$out"
      [ "$rc" = 0 ] || return 1
      case "$out" in
        "iwe-notify: outcome=sent"|"iwe-notify: outcome=direct-sent"|"iwe-notify: outcome=deferred") return 0 ;;
      esac
      return 1
    }
    if [ "$urgent" = 1 ]; then
      minutes=$(( (now - first) / 60 ))
      umsg=$(${pkgs.coreutils}/bin/printf \
        "🚨 Задача IWE не выполняется уже %s мин (сбоев подряд: %s): %s\nСервер: %s" \
        "$minutes" "$count" "$human_name" "$host")
      action="Что делать: открыть новую беседу с Claude и сказать «разбери сбой задачи $human_name на ''${host}»; журнал и причину он найдёт сам."
      if TELEGRAM_NEEDS_DECISION=1 TELEGRAM_ACTION="$action" gate_ok "$umsg"; then
        echo "$now" > "$state_dir/$unit.urgent" || true
        if [ -n "''${TELEGRAM_TEAM_CHAT_ID:-}" ]; then send_tg "''${TELEGRAM_TEAM_CHAT_ID}" "$umsg"; fi
        exit 0
      fi
    else
      # A job on a one-minute timer would add a digest line a minute while the LMS
      # is down: one accepted line per failure chain, the urgent one still fires.
      noted="$state_dir/$unit.noted"
      if [ "$count" -eq 1 ]; then ${pkgs.coreutils}/bin/rm -f "$noted"; fi
      # Units that fail every few minutes in a chain: one digest line per chain.
      case "$unit" in
        lms-identity-etl.service|iwe-mobile-overview-export.service|iwe-claude-remote-control.service) [ -e "$noted" ] && exit 0 ;;
      esac
      if [ "$last_urgent" -gt 0 ] && [ $((now - last_urgent)) -lt 21600 ]; then
        tail_note="Срочное сообщение по этой задаче уже отправлено, повторное придёт не раньше чем через 6 часов."
      else
        tail_note="Срочного действия нет: если сбои продолжатся 15 минут, придёт отдельное срочное сообщение."
      fi
      dmsg=$(${pkgs.coreutils}/bin/printf \
        "⚠️ Не выполнилась запланированная задача IWE: %s (сбоев подряд: %s, сервер %s). %s" \
        "$human_name" "$count" "$host" "$tail_note")
      if TELEGRAM_NEEDS_DECISION=0 TELEGRAM_ACTION="пока ничего" gate_ok "$dmsg"; then
        : > "$noted" || true
        exit 0
      fi
    fi
    echo "personal alert was not accepted; no second send, retry on the next failure" >&2
    exit 1
  '';

  # Contract-sync wrapper: запускает sync-contracts.sh, затем (только при success)
  # health-check active-but-expired + BetterStack heartbeat — портирует шаги
  # payment-registry/.github/workflows/contract-sync.yml, которые GHA делал
  # отдельными steps после основного sync. NEON_SUBSCRIPTION_URL/HEARTBEAT_URL/
  # TELEGRAM_* приходят из commonServiceConfig.EnvironmentFile (/etc/iwe/env).
  contractSyncWrapper = pkgs.writeShellScript "payment-registry-contract-sync" ''
    set -uo pipefail
    "${pkgs.bash}/bin/bash" "${iwe}/payment-registry/scripts/sync-contracts.sh"
    sync_status=$?
    if [ "$sync_status" -ne 0 ]; then
      exit "$sync_status"
    fi

    # WP-7 Ф159 (19.09): sync-contracts.sh now skips a row whose date range is
    # malformed instead of aborting the whole tick on it (contract_check used
    # to reject one bad LMS row and roll back all ~580 subscribers' updates
    # with it, every 15 min, with a repeat OnFailure alert each time). The
    # tick now succeeds even with rejects, so OnFailure=iwe-failure-alert@
    # (commonUnitConfig) no longer fires for this class at all -- without a
    # replacement signal, a permanently-skipped row would go silent forever.
    # Notify once when the REJECT SET actually changes (new/cleared rows),
    # not once per tick: diff the reject file's hash against the hash from
    # the last time this sent a message.
    rejectLog="${iwe}/.iwe-runtime/payment-registry-contract-reject.csv"
    rejectState="${iwe}/.iwe-runtime/payment-registry-contract-reject.notified-sha256"
    # Parse CSV records, not physical lines: malformed source values can
    # contain newlines. Missing/corrupt output must not clear delivery state.
    rejectedCount=$(${pkgs.python3}/bin/python3 -c '
    import csv, sys
    with open(sys.argv[1], newline="") as stream:
        rows = csv.DictReader(stream, strict=True)
        if not rows.fieldnames or "lms_subscription_id" not in rows.fieldnames:
            raise ValueError("contract reject CSV header missing")
        print(sum(1 for _ in rows))
    ' "$rejectLog") || exit 1
    if [ "$rejectedCount" -gt 0 ]; then
      rejectHash=$(${pkgs.coreutils}/bin/sha256sum "$rejectLog" | ${pkgs.coreutils}/bin/cut -d' ' -f1) || exit 1
      prevHash=$(${pkgs.coreutils}/bin/cat "$rejectState" 2>/dev/null || true)
      if [ "$rejectHash" != "$prevHash" ]; then
        # serverNotify exits 0 only when the gateway delivered the text or put it
        # into the morning digest, so a failed delivery does not consume the retry.
        # A crash after delivery but before persisting the hash may duplicate the
        # message (at-least-once).
        if ${serverNotify} payment-registry-contract-sync \
          "⚠️ Сверка подписок с LMS на tsekh-1: ''${rejectedCount} подписок пропущено, у них в LMS неверный период действия. Остальные сверены. Что делать: поручите агенту разобрать список пропущенных подписок на сервере."; then
          stateTmp=$(${pkgs.coreutils}/bin/mktemp "''${rejectState}.XXXXXX") || exit 1
          if ! { printf '%s\n' "$rejectHash" > "$stateTmp" \
            && ${pkgs.coreutils}/bin/mv -f "$stateTmp" "$rejectState"; }; then
            ${pkgs.coreutils}/bin/rm -f "$stateTmp"
            echo "contract reject notification: could not persist delivery state" >&2
            exit 1
          fi
        else
          echo "contract reject notification failed; next successful sync will retry" >&2
        fi
      fi
    else
      # Reject list cleared (nothing malformed this tick) -- drop the state
      # so a future reappearance (same row or a new one) reads as new again.
      ${pkgs.coreutils}/bin/rm -f "$rejectState"
    fi

    # Health check: active-but-expired (см. contract-sync.yml для источника запроса/порога).
    attempt=1
    abe=""
    while [ "$attempt" -le 3 ]; do
      # public.contract явно: после миграции схем 21.08.2026 search_path у части
      # коннектов пула нестабилен (pg_catalog-only), unqualified имя не резолвится.
      abe=$(${pkgs.postgresql}/bin/psql "$NEON_SUBSCRIPTION_URL" -tAc \
        "SELECT count(*) FROM public.contract WHERE status='active' AND valid_to <= now();" 2>/dev/null | tr -d '[:space:]')
      if [ -n "$abe" ] && echo "$abe" | ${pkgs.gnugrep}/bin/grep -Eq '^[0-9]+$'; then
        break
      fi
      attempt=$((attempt + 1))
      ${pkgs.coreutils}/bin/sleep 30
    done
    if [ -z "$abe" ] || ! echo "$abe" | ${pkgs.gnugrep}/bin/grep -Eq '^[0-9]+$'; then
      echo "health check: bad ABE value=[$abe] after 3 attempts"
      exit 1
    fi
    # The tick runs every minute: a lasting condition is repeated once in 6 hours.
    abeAlerted="${iwe}/.iwe-runtime/payment-registry-contract-abe.alerted"
    if [ "$abe" -le 20 ]; then
      ${pkgs.coreutils}/bin/rm -f "$abeAlerted"
    elif [ -z "$(${pkgs.findutils}/bin/find "$abeAlerted" -mmin -360 2>/dev/null)" ]; then
      TELEGRAM_NEEDS_DECISION=1 ${serverNotify} payment-registry-contract-sync \
        "⚠️ Сверка подписок с LMS на tsekh-1 прошла, но ''${abe} подписок числятся активными с уже истёкшим сроком (порог 20). Похоже, продления не доходят до реестра. Что делать: поручите агенту проверить, доходят ли продления из LMS." \
        && ${pkgs.coreutils}/bin/touch "$abeAlerted"
    fi

    # Dead-man's switch: пинг только при полном успехе (как в contract-sync.yml).
    [ -n "''${HEARTBEAT_URL:-}" ] && ${pkgs.curl}/bin/curl -s --max-time 10 "$HEARTBEAT_URL" > /dev/null
    exit 0
  '';

  # Package 6 (audit-2026-07-30-yellow-verdict-fixes.md, checks/2026-07-31.md, провенанс
  # «база знаний: отсутствует»): server-side эквивалент Mac launchd-обёртки
  # (DS-autonomous-agents/scripts/prefetch-knowledge-snapshot-wrapper.sh) — та же причина
  # обёртки: ExecStart (как и launchd ProgramArguments) не делает $(...) подстановку inline,
  # нужен --now таймстамп для prefetch-knowledge-snapshot.py.
  prefetchKnowledgeSnapshotWrapper = pkgs.writeShellScript "iwe-prefetch-knowledge-snapshot" ''
    set -uo pipefail
    OUT="${iwe}/DS-autonomous-agents/scripts/seeds/knowledge-snapshot.yaml"
    NOW=$(${pkgs.coreutils}/bin/date -u +%Y-%m-%dT%H:%M:%SZ)
    ${pkgs.coreutils}/bin/mkdir -p "$(${pkgs.coreutils}/bin/dirname "$OUT")"
    exec ${pythonForIWE}/bin/python3 \
      "${iwe}/DS-autonomous-agents/scripts/prefetch-knowledge-snapshot.py" \
      --out "$OUT" \
      --now "$NOW"
  '';
in
{
  options.tsekh.timers = {
    enable = lib.mkEnableOption "IWE systemd-таймеры (замена Mac launchd)";

    iweHome = lib.mkOption {
      type        = lib.types.str;
      default     = "/home/tseren/IWE";
      description = "Корневая директория IWE-репозиториев на сервере";
    };

    panelAccountId = lib.mkOption {
      type        = lib.types.str;
      default     = "local";
      description = "Идентификатор учётной записи, для которой считается панель пользователя (WP-417); задаётся в instances/";
    };
  };

  config = lib.mkIf cfg.enable {

    environment.systemPackages = with pkgs; [
      git
      bash
      python3
      caffeinate-stub  # no-op для совместимости с Mac-скриптами
    ];

    systemd.tmpfiles.rules = [
      "d /etc/iwe                              0700 root   root   -"
      "d /home/tseren/logs/synchronizer        0755 tseren tseren -"
      "d /home/tseren/logs/rule-engine         0755 tseren tseren -"
      "d /home/tseren/.local/state/exocortex   0755 tseren tseren -"
      "d /home/tseren/.config/aist             0700 tseren tseren -"
      "d /home/tseren/logs/render-pilot-guides 0755 tseren tseren -"
    ];

    # =========================================================
    # 1. ГЛАВНЫЙ ДИСПЕТЧЕР — com.exocortex.scheduler
    # =========================================================
    # Запускает: strategist (morning/note-review/week-review),
    # extractor (inbox-check), code-scan, update.sh --all,
    # template-sync, consistency-check, daily-report,
    # unsatisfied-report, feedback-watchdog, agent-workspace-commit.
    # scheduler.sh dispatch читает config.yaml и проверяет маркеры —
    # не запустит задачу дважды в один день.

    systemd.services."iwe-scheduler" = {
      description = "IWE Scheduler — центральный диспетчер агентов";
      unitConfig   = commonUnitConfig;
      serviceConfig = commonServiceConfig // {
        # WP-7 S-A: pre-tick git fetch для IWE-репо (сторож-наблюдатель). Префикс `-` → fail не блокирует ExecStart.
        # peer-session 2026-06-11-01: push-ahead доставляет clean+ahead коммиты сессий (commit-without-push fix).
        # WP-545 Ф12 (08.09): verified-sync advances the three clones this
        # dispatcher runs code from (DS-ai-systems, knowledge-mcp,
        # DS-autonomous-agents); their fresh gates are in scheduler.sh
        # (repo_fresh) because only it knows which consumer runs this tick.
        ExecStartPre = [ "-${pullScript}" ]
          ++ [ (builtins.head (verifiedSyncPre "DS-IT-systems/DS-ai-systems" "main" "ds-ai-systems")) ]
          ++ [ (builtins.head (verifiedSyncPre "DS-MCP/knowledge-mcp" "main" "knowledge-mcp")) ]
          ++ [ (builtins.head (verifiedSyncPre "DS-autonomous-agents" "main" "ds-autonomous-agents")) ]
          ++ [ "-${pushAheadScript}" ];
        ExecStart    = "${pkgs.bash}/bin/bash ${iwe}/DS-IT-systems/DS-ai-systems/synchronizer/scripts/scheduler.sh dispatch";
        # strategist-morning may legitimately use its 40-minute CLI budget;
        # leave five minutes for the pre-tick sync and scheduler bookkeeping.
        TimeoutSec   = 2700;
        # WP-484 (20.07): scheduler.sh запускает strategist.sh, который вызывает claude CLI
        # напрямую (`"$CLAUDE_PATH" -p "$prompt"`) — тот же класс потребителя, что уже
        # переведён на прокси у iwe-overnight-auditor ниже (WP-7, 18.07). claude CLI сам
        # читает ANTHROPIC_API_KEY/ANTHROPIC_BASE_URL из окружения; второй EnvironmentFile
        # даёт рабочий proxy shared secret тем же приёмом.
        #
        # WP-7 (21.07): пилот перевёл этот сервис с платного API-ключа на личную
        # подписку Claude (claude-subscription-secret.nix). WP-538 (03.09): организация
        # заблокировала доступ к подписке Claude Code целиком (`claude -p` отвечает
        # «organization has disabled Claude subscription access»), не только истёкшим
        # токеном — переподключение подписки не решит это. Вернулись на общий API-ключ,
        # тот же приём, что у iwe-overnight-auditor. Модуль claude-subscription-secret.nix
        # оставлен как есть (не удалён) — включить обратно, если организация вернёт доступ.
        EnvironmentFile = [ "/etc/iwe/env" "-/home/tseren/.iwe/.proxy-env" ];
      };
      path = commonPath ++ [ verifiedSync ];
      # WP-484 (14.12): run note-review and session-prep in a throwaway worktree
      # of origin/main (strategist.sh isolated mode, WP-530 Ф72) instead of the
      # frozen canonical DS-my-strategy checkout. session-prep got its path
      # allowlist in DS-ai-systems#68, week-review in WP-545 Ф41 (26.12): its
      # direct weekly commit used to stop the checkout sync every Monday.
      environment = commonEnv // {
        ANTHROPIC_BASE_URL = "https://iwe-llm-proxy-production.up.railway.app";
        STRATEGIST_ISOLATED_SCENARIOS = "note-review,session-prep,week-review";
      };
    };

    systemd.timers."iwe-scheduler" = {
      wantedBy    = [ "timers.target" ];
      description = "IWE Scheduler — 13 ежедневных запусков и недельный запуск в воскресенье";
      timerConfig = {
        # Соответствует plist com.exocortex.scheduler:
        # 00:00 code-scan+update+week-review(Пн)+unsatisfied-report
        # 02:00 mcp-reindex
        # 03:00 подготовка к template-sync (03:30)
        # 04:30 strategist-morning (штатно, WP-484 — открытие дня перенесено раньше)
        # 06:20 и 06:30 — последний catch-up Day Open: первый потребляет уже
        # готовый триаж, второй — точную границу его допустимого ожидания.
        # 08:00 catch-up для остальных задач синхронизатора (code-scan/dt-collect/template-sync/…);
        #       открытие дня сюда больше не попадает (WP-484, окно сокращено 18.07) — см. scheduler.sh
        # 09:00/12:00/15:00/18:00/21:00 extractor inbox-check
        # 23:00 note-review + autonomous day-close
        OnCalendar = [
          "*-*-* 00:00:00"
          "*-*-* 02:00:00"
          "*-*-* 03:00:00"
          "*-*-* 04:30:00"
          "*-*-* 06:20:00"
          "*-*-* 06:30:00"
          "*-*-* 08:00:00"
          "*-*-* 09:00:00"
          "*-*-* 12:00:00"
          "*-*-* 15:00:00"
          "*-*-* 18:00:00"
          "*-*-* 21:00:00"
          "*-*-* 23:00:00"
          "Sun *-*-* 23:50:00 Europe/Moscow"  # autonomous week-close (если не было ручного)
        ];
        Persistent = true;  # catch-up если сервер был недоступен
      };
    };

    # =========================================================
    # 2. SYNC FLEETING NOTES — removed 11.11.2026 (WP-568, pilot decision).
    # =========================================================
    # sync-files.sh no longer writes into a checkout whose HEAD lags origin
    # (DS-ai-systems 18f26ea): an unpublished working-tree change blocked the
    # whole iwe-tsekh1-sync chain for 3.5 h on 10–11.11. Notes now reach
    # DS-my-strategy with its own fast-forward sync (every 20 min).

    # =========================================================
    # 2a-2. REFS-SYNC-BROKER — WP-530 Ф66 Требование А (26.09.2026, peer-session
    # 2026-09-25-16-wp530-instant-sync-mandatory-reopen, Claude+Codex)
    # =========================================================
    # Mirrors the Mac launchd job (com.iwe.refs-sync-broker.plist) on the same
    # 60s interval. Fetch-only into refs/remotes/* per the explicit registry
    # (scripts/refs-sync-broker.repos.yaml) -- never touches the working tree
    # or index, so it cannot collide with iwe-sync-strategy-files/iwe-tsekh1-sync
    # the way two working-tree writers did (see the WP-538 note above this
    # block: staged-mirage deadlock between two commit-capable services). This
    # job never stages or commits anything -- it only keeps GIT_SYNC_STATUS
    # checks elsewhere from lagging behind reality for hours while the
    # canonical checkout stays dirty/frozen. Honest scope limit, stated in the
    # script itself: short poll, not a real push-webhook.
    systemd.services."iwe-refs-sync-broker" = {
      description = "IWE — refs-only sync broker (WP-530 F66, fetch into refs/remotes/* only)";
      unitConfig   = commonUnitConfig;
      serviceConfig = commonServiceConfig // {
        ExecStart = "${pkgs.bash}/bin/bash ${iwe}/scripts/refs-sync-broker.sh run";
      };
      # util-linux (flock) is NOT in commonPath -- live incident, 2026-09-26:
      # every invocation post-first-deploy logged a plausible "SKIP: another
      # broker instance holds the lock" (the missing-binary case the script
      # itself now also fails loudly on, see refs-sync-broker.sh's own
      # comment at cmd_run) while never actually fetching anything, and
      # systemd still reported exit 0/SUCCESS the whole time.
      path = commonPath ++ [ pkgs.util-linux ];
      environment = commonEnv // {
        IWE_ROOT = iwe;
      };
    };

    systemd.timers."iwe-refs-sync-broker" = {
      wantedBy    = [ "timers.target" ];
      description = "IWE refs-sync-broker — каждые 60с";
      timerConfig = {
        OnBootSec       = "1min";
        OnUnitActiveSec = "60s";
      };
    };

    # =========================================================
    # 2a-3. READER-COPIES-SYNC — WP-539 Ф21 Б3 (14.11.2026, pilot decision,
    # peer-session 2026-11-14-04-wp539-scheduled-writers-isolation)
    # =========================================================
    # Mirrors the Mac launchd job (com.iwe.reader-copies-sync.plist, every 5 min).
    # Fast-forwards the checkouts of class `reader` for tsekh-1 in
    # scripts/repo-convergence.registry.yaml (MC-sessions, FMT-exocortex-template,
    # iwe-server-config) to the upstream ref refs-sync-broker already fetched:
    # clean copy on its branch, ff-only, anything else is logged as BLOCKED and left
    # untouched. No fetch here and no commits. Not a replacement for the fetch-only
    # iwe-pull-repos (WP-484 Ф108): that list is the `written_here` copies, which
    # this job never moves.
    systemd.services."iwe-reader-copies-sync" = {
      description = "IWE — fast-forward reader checkouts (WP-539 Ф21 Б3)";
      unitConfig   = commonUnitConfig;
      serviceConfig = commonServiceConfig // {
        ExecStart = "${pythonForIWE}/bin/python3 ${iwe}/scripts/reader-copies-sync.py --root ${iwe} --host tsekh-1";
      };
      path = commonPath;
      environment = commonEnv // {
        IWE_ROOT = iwe;
      };
    };

    systemd.timers."iwe-reader-copies-sync" = {
      wantedBy    = [ "timers.target" ];
      description = "IWE reader-copies-sync — каждые 5 мин";
      timerConfig = {
        OnBootSec       = "3min";
        OnUnitActiveSec = "5min";
      };
    };

    # =========================================================
    # 2a-4. SHARED-COPIES-REFRESH — WP-484 Ф310 fix 5 (17.11.2026)
    # =========================================================
    # Puts the shared copies (registry classes reader/service, PACK-* and
    # DS-IT-systems/*) back on their expected branch when an agent switched
    # them: only a copy with no tracked edits, no untracked files, a HEAD that
    # has not moved for 2 hours and a tip already in the upstream ref; anything
    # else is logged as BLOCKED and left untouched. Most of these copies are
    # written by sessions (class service), hence the quiet window. No fetch, no
    # commits. Fast-forward stays with iwe-reader-copies-sync above. The script
    # reaches tsekh-1 through server-extensions.
    # restartIfChanged = false: activation must not run the job (WP-545 Ф28
    # rationale below); the next timer tick picks up a changed definition.
    systemd.services."iwe-shared-copies-refresh" = {
      description = "IWE — return shared copies to their main branch (WP-484 Ф310)";
      restartIfChanged = false;
      unitConfig   = commonUnitConfig;
      serviceConfig = commonServiceConfig // {
        ExecStart = "${pythonForIWE}/bin/python3 ${iwe}/scripts/shared-copies-refresh.py --root ${iwe} --host tsekh-1";
      };
      path = commonPath;
      environment = commonEnv // {
        IWE_ROOT = iwe;
      };
    };

    systemd.timers."iwe-shared-copies-refresh" = {
      wantedBy    = [ "timers.target" ];
      description = "IWE shared-copies-refresh — каждый час";
      timerConfig = {
        OnBootSec       = "10min";
        OnUnitActiveSec = "1h";
      };
    };

    # WP-389 F12 slice 1 (09.12.2026): project WP card deadlines into the
    # pilot's «Сроки РП» Google calendar (DP.ARCH.014 rev.3, path 1). The card
    # is the source; the script creates, moves and removes only its own events.
    # Runs 5 min after iwe-tsekh1-sync (07/27/47) so it reads fresh cards.
    # Credentials: ~/.secrets/google-calendar (tsekh.calendarSecrets).
    systemd.services."iwe-calendar-project-deadlines" = {
      description = "IWE — сроки РП из карточек в календарь «Сроки РП» (WP-389 Ф12)";
      restartIfChanged = false;
      unitConfig   = commonUnitConfig;
      serviceConfig = commonServiceConfig // {
        WorkingDirectory = "${iwe}/DS-my-strategy/scripts";
        ExecStart = "${pythonForIWE}/bin/python3 ${iwe}/DS-my-strategy/scripts/calendar-project-deadlines.py";
        TimeoutStartSec = 300;
      };
      path = commonPath;
      environment = commonEnv;
    };

    systemd.timers."iwe-calendar-project-deadlines" = {
      wantedBy    = [ "timers.target" ];
      description = "IWE сроки РП → календарь — каждые 20 мин";
      timerConfig = {
        OnCalendar = "*-*-* *:12,32,52:00";
        AccuracySec = "1s";
        Persistent = true;
      };
    };

    # WP-389 F20 (12.12.2026): once a night, write a reference entry into the mailbox of every WP
    # whose card has a deadline due today or overdue (code: DS-my-strategy/scripts/deadline-mail.py).
    # Publication follows the method-card-refresh pattern: a throwaway worktree of origin/main, one
    # commit of the changed INBOX.md files inside a housekeeping session the job opens and closes,
    # ds-publish.sh as session-less automation. Failure exits non-zero, iwe-failure-alert fires
    # (commonUnitConfig), the next night retries. Rollback: delete this service and timer, push.
    # ds-publish.sh and the session guard need flock (util-linux), hostname (nettools), diff/cmp
    # (diffutils), ps (procps) and file; commonPath has none of them (see iwe-method-card-refresh).
    # restartIfChanged = false: activation must not run the job; the timer starts it.
    systemd.services."iwe-deadline-mail" = {
      description = "IWE — сроки РП в ящики входящих тех же РП (WP-389 Ф20)";
      restartIfChanged = false;
      unitConfig   = commonUnitConfig;
      serviceConfig = commonServiceConfig // {
        WorkingDirectory = "${iwe}/DS-my-strategy/scripts";
        ExecStart = "${pythonForIWE}/bin/python3 ${iwe}/DS-my-strategy/scripts/deadline-mail-nightly.py";
        TimeoutSec = 900;
      };
      path = commonPath ++ (with pkgs; [ util-linux nettools diffutils procps file ]);
      environment = commonEnv // {
        IWE_WORKSPACE = iwe;
      };
    };

    systemd.timers."iwe-deadline-mail" = {
      wantedBy    = [ "timers.target" ];
      description = "IWE deadline-mail — daily 00:20 UTC (03:20 Moscow, apart from the 03:40 and 04:00 writers)";
      timerConfig = {
        OnCalendar         = "*-*-* 00:20:00 UTC";
        RandomizedDelaySec = "2min";
        Persistent         = true;
      };
    };

    # WP-389 F20 (12.12.2026, peer session 2026-12-12-08): read-only agent checks of due WP
    # deadlines marked `auto: read-only` (code: DS-my-strategy/scripts/deadline-agent-run.py).
    # Off unless ~/IWE/.iwe-runtime/deadline-agent-run.enabled exists; limits live in the script
    # (3 runs/24 h, 10 runs and 1.5M tokens per rolling 7 days, 15 min, haiku|sonnet).
    # Pilot 12.12: run on the pilot's Claude subscription, not the shared proxy key. The unit
    # runs as tseren with HOME set, so claude CLI uses the login in ~/.claude (live probes 12.12
    # passed that way; the 03.09 subscription block of WP-538 did not reproduce). No proxy env
    # here on purpose: the script also strips ANTHROPIC_* so an API key never takes over.
    # Runs after iwe-deadline-mail (00:20) so both do not publish at once.
    systemd.services."iwe-deadline-agent-run" = {
      description = "IWE — read-only agent checks of due WP deadlines (WP-389 Ф20)";
      restartIfChanged = false;
      unitConfig   = commonUnitConfig;
      serviceConfig = commonServiceConfig // {
        WorkingDirectory = "${iwe}/DS-my-strategy/scripts";
        ExecStart = "${pythonForIWE}/bin/python3 ${iwe}/DS-my-strategy/scripts/deadline-agent-run.py";
        TimeoutSec = 3300;  # 3 runs x 15 min + publication
      };
      path = commonPath ++ (with pkgs; [ util-linux nettools diffutils procps file ]);
      environment = commonEnv // {
        IWE_WORKSPACE = iwe;
      };
    };

    systemd.timers."iwe-deadline-agent-run" = {
      wantedBy    = [ "timers.target" ];
      description = "IWE deadline-agent-run — daily 00:45 UTC (03:45 Moscow), after iwe-deadline-mail";
      timerConfig = {
        OnCalendar         = "*-*-* 00:45:00 UTC";
        RandomizedDelaySec = "2min";
        Persistent         = true;
      };
    };

    # WP-389 F12 (09.12.2026): project the process catalog into the pilot's
    # «Системные таймеры» Google calendar — one recurring series per daily /
    # weekly / monthly process. Show only: the schedulers run the work.
    systemd.services."iwe-calendar-project-timers" = {
      description = "IWE — расписание каталога процессов в календарь «Системные таймеры» (WP-389 Ф12)";
      restartIfChanged = false;
      unitConfig   = commonUnitConfig;
      serviceConfig = commonServiceConfig // {
        WorkingDirectory = "${iwe}/DS-my-strategy/scripts";
        ExecStart = "${pythonForIWE}/bin/python3 ${iwe}/DS-my-strategy/scripts/calendar-project-timers.py";
        TimeoutStartSec = 300;
      };
      path = commonPath;
      environment = commonEnv;
    };

    systemd.timers."iwe-calendar-project-timers" = {
      wantedBy    = [ "timers.target" ];
      description = "IWE каталог процессов → календарь — каждый час";
      timerConfig = {
        OnCalendar = "*-*-* *:17:00";
        Persistent = true;
      };
    };

    # =========================================================
    # 2b. SYNC STRATEGY FILES — WP-WP-files + current/* + MEMORY.md
    # =========================================================
    # WP-7 S-C (7 мая 2026). Точечный pull WP-карточек и плана недели для DS-my-strategy.
    # Не делает full git pull (DS-my-strategy почти всегда dirty из-за iwe-sync-fleeting-notes).
    #
    # Было отключено (WP-538, 03.09): каждый прогон кладёт свежие карточки в
    # git-индекс канонического чекаута; iwe-tsekh1-sync (2c ниже) видел
    # staged-файлы как реальную незакоммиченную работу и отказывал в
    # fast-forward — оба сервиса блокировали друг друга, канон отставал от
    # origin на 62 коммита.
    #
    # Включено обратно (WP-538 Ф5а, 03.09, пир-сессия с Kimi+Codex): критерий
    # «зеркала» реализован не в самом git-dirty-guard.sh (контракт для его
    # 20+ вызывающих остался нетронутым), а узкой recovery-веткой в
    # canon-refresh.sh — тот уже безопасно двигает HEAD под тем же
    # dirty-guard.lock (WP-484 AF) и теперь распознаёт staged-мираж известной
    # автоматизации (полное совпадение дерева с origin, allowlist путей из
    # scripts/automation-contract.conf) и продвигает HEAD через
    # `git reset --soft`, не оставляя канон застрявшим. canon-refresh.sh уже
    # вызывается после каждой успешной публикации (ds-publish.sh) — отдельного
    # нового триггера не требуется. sync-strategy-files.sh сам теперь тоже
    # участвует в общем dirty-guard.lock. Подробности → wp-context WP-538 Ф5а.

    systemd.services."iwe-sync-strategy-files" = {
      description = "IWE — sync inbox/WP-*.md + current/*.md в DS-my-strategy (каждые 10 мин)";
      unitConfig   = commonUnitConfig;
      serviceConfig = commonServiceConfig // {
        ExecStart = "${pkgs.bash}/bin/bash ${iwe}/scripts/sync-strategy-files.sh ${iwe}/DS-my-strategy";
      };
      path = commonPath;
      environment = commonEnv;
    };

    # Disabled again by WP-539 F21 B2a (2026-10-29): iwe-tsekh1-sync now
    # fast-forwards the whole canon every 20 min, and this job's per-file
    # mirrors were the index dirt that canon-refresh kept discarding (55x in
    # 3 days) and that blocked the guard. Consumer audit: the only card reader
    # that needed fresher data, wp-pool-cascade, now skips on stale cards like
    # wp-secretary-queue. Re-enable by flipping `enable` back.
    systemd.timers."iwe-sync-strategy-files" = {
      enable      = false;
      wantedBy    = [ "timers.target" ];
      description = "IWE strategy-files sync — каждые 10 мин (выключен РП-539 Ф21: канон перематывается целиком, копии давали грязь в индексе)";
      timerConfig = {
        # Фиксированные минуты не дают таймеру уплыть к git-sync после долгого прогона.
        # Git-sync стартует через 3 мин после каждого второго тика этой службы.
        OnCalendar = "*-*-* *:04,14,24,34,44,54:00";
        AccuracySec = "1s";
      };
    };

    # =========================================================
    # 2c. TSEKH-1 GIT SYNC SAFETY NET — WP-484 Ф70/Ф77
    # =========================================================
    # Подтягивает DS-my-strategy каждые 20 минут независимо от Day Open.
    # Скрипт сам различает безопасный stale mirror и реальную работу, не применяет
    # autostash и агрегирует повторные ошибки перед Telegram-уведомлением.
    # Юнит ранее устанавливался вручную из DS-my-strategy/scripts/systemd, поэтому
    # очередной nixos-rebuild удалил его как недекларативный. Здесь находится
    # каноническое описание запуска; прикладной репозиторий хранит сам скрипт.

    systemd.services."iwe-tsekh1-sync" = {
      description = "IWE — безопасная git-синхронизация DS-my-strategy (каждые 20 мин)";
      # Не используем commonUnitConfig с OnFailure: exit 1 здесь означает
      # ожидаемый заблокированный тик, а уведомления уже порогово агрегирует
      # сам tsekh1-git-sync.sh. Общий обработчик снова создал бы дубль каждый тик.
      unitConfig = {
        After = [ "network-online.target" ];
        Wants = [ "network-online.target" ];
      };
      serviceConfig = commonServiceConfig // {
        WorkingDirectory = "${iwe}/DS-my-strategy";
        ExecStart = "${pkgs.bash}/bin/bash ${iwe}/DS-my-strategy/scripts/tsekh1-git-sync.sh";
        # WP-539 (И-2/И-3, пир-сессия 2026-11-13-09): 150 -> 600 с, без
        # запланированного возврата. 12-13.11 заявка 385 путей по одному
        # процессу на путь не уложилась в 150 с 37 раз подряд. Пакетная
        # заявка снимает причину; 600 с остаётся запасом на случай отката
        # пакета. Менять бюджет — отдельным решением по длительностям из
        # журнала (строка «scope claim: M paths in S s»).
        TimeoutStartSec = 600;
        # Обрыв по таймауту (и любое иное аварийное завершение) раньше был
        # немым: SIGTERM обрывает скрипт до записи состояния и тревоги, а
        # общего OnFailure здесь нет намеренно (см. выше). exit-code —
        # ожидаемый отказ, его тревожит сам скрипт; success — норма.
        ExecStopPost = "${pkgs.writeShellScript "iwe-tsekh1-sync-stop-alert" ''
          case "$SERVICE_RESULT" in
            success) exit 0 ;;
            # Exit status 1 is the script's own accounted refusal (it alerts
            # itself). Any other status (2 after a broken self-update, 126/127
            # missing file) never reached the script's alert code.
            exit-code) [ "$EXIT_STATUS" != 1 ] || exit 0 ;;
          esac
          echo "iwe-tsekh1-sync ended abnormally: SERVICE_RESULT=$SERVICE_RESULT EXIT_CODE=$EXIT_CODE EXIT_STATUS=$EXIT_STATUS"
          IWE_ALERT_CHAIN_WINDOW_SEC=1800 exec ${alertScript} iwe-tsekh1-sync.service
        ''}";
      };
      # hostname labels sync state; cmp proves that a dirty mirror matches the
      # published path list before canon-refresh may recover it. Neither tool
      # is provided by commonPath on NixOS.
      path = commonPath ++ [ pkgs.util-linux pkgs.nettools pkgs.diffutils ];
      # The system service launches a transient user unit for wp-pool wake.
      # Without the user runtime directory, systemd-run --user cannot reach
      # tseren's lingering user manager and silently skips every wake.
      # Signal C alert (unpublished local commits / stuck sync): off by default in
      # the script, switched on by pilot decision 16.11.2026 (WP-503 F109, WP-538).
      environment = commonEnv // {
        XDG_RUNTIME_DIR = "/run/user/1000";
        TSEKH1_SIGNAL_C_ALERT_ENABLED = "1";
      };
    };

    systemd.timers."iwe-tsekh1-sync" = {
      wantedBy    = [ "timers.target" ];
      description = "IWE DS-my-strategy git sync — каждые 20 мин";
      timerConfig = {
        # 07/27/47 отделены на 3 мин от sync-strategy-files (04/24/44):
        # обе службы используют общий dirty-guard.lock. Проверено по живым
        # журналам 25.10.2026: прежние таймеры сталкивались в 07:14 и 08:34.
        OnCalendar = "*-*-* *:07,27,47:00";
        AccuracySec = "1s";
        Persistent = true;
      };
    };

    # =========================================================
    # 3. ACTIVITY HUB SYNC — ДЕАКТИВИРОВАН (WP-268 Ф-migration, 2 мая 2026)
    # =========================================================
    # sync-lms и sync-iwe заменены новой архитектурой:
    #   - LMS уроки → bridge-2-lms-poller → learning.domain_event (102K+ событий)
    #   - IWE коммиты/события → event-gateway (iwe source) → learning.domain_event
    # Запускать дублирующие sync-скрипты против несуществующей БД platform нет смысла.
    # Код в DS-IT-systems/activity-hub/ сохранён для истории/109-Ф9 рефакторинга.

    # =========================================================
    # 5. OVERNIGHT SCOUT — com.iwe.overnight-scout
    # =========================================================
    # Ночной разведчик: мировые события, отраслевые новости.
    # 04:00 МСК — тот же час, что strategist morning в scheduler.sh.
    # scheduler.sh тоже вызывает SCOUT_SH, но этот таймер запускает его
    # напрямую как fallback и для независимости от диспетчера.

    systemd.services."iwe-overnight-scout" = {
      description = "IWE — ночной разведчик (overnight-scout)";
      unitConfig   = commonUnitConfig;
      serviceConfig = commonServiceConfig // {
        ExecStartPre = verifiedSyncPre "DS-autonomous-agents" "main" "ds-autonomous-agents";
        ExecStart  = "${pkgs.bash}/bin/bash ${iwe}/DS-autonomous-agents/scripts/overnight-scout.sh";
        TimeoutSec = 1800;
      };
      path = commonPath;
      environment = commonEnv;
    };

    systemd.timers."iwe-overnight-scout" = {
      wantedBy    = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "*-*-* 04:00:00 Europe/Moscow";
        Persistent = true;
      };
    };

    # =========================================================
    # 6. RULE CLASSIFIER (daily) — com.exocortex.rule-classifier
    # =========================================================
    # Классификация правил агента (AR.NNN → registry).
    # 23:55 — после note-review (23:00) и Day Close.

    systemd.services."iwe-rule-classifier" = {
      description = "IWE — классификатор правил агента (daily, 23:55)";
      unitConfig   = commonUnitConfig;
      serviceConfig = commonServiceConfig // {
        ExecStart  = "${pythonForIWE}/bin/python3 ${iwe}/.claude/scripts/rule-classifier.py";
        TimeoutSec = 300;
        # rule-classifier.py вызывает `claude -p` напрямую (call_haiku) в расчёте на
        # личную OAuth-подписку — рабочую на момент написания скрипта, но с 03.09.2026
        # (WP-538) организация заблокировала автоматизированный доступ по подписке
        # целиком (не только истёкшим токеном), из-за чего каждый вызов сначала висел
        # ровно TIMEOUT_S=60 (внутренний хард-таймаут на подпроцесс в самом скрипте),
        # а сейчас, когда сессии не осталось вовсе, падает сразу с "Not logged in"
        # (пир-сессия 2026-09-11-22-bot-alerts-tsekh1, инцидент 11.09 00:00 — прогон
        # не смог классифицировать ни одной записи за TimeoutSec=300 и был убит).
        # Тот же приём, что уже стоит у iwe-overnight-auditor/iwe-scheduler/iwe-llm-health:
        # claude CLI сам читает ANTHROPIC_API_KEY/ANTHROPIC_BASE_URL из окружения —
        # второй EnvironmentFile даёт рабочий proxy shared secret вместо личной подписки.
        EnvironmentFile = [ "/etc/iwe/env" "-/home/tseren/.iwe/.proxy-env" ];
      };
      path = commonPath;
      environment = commonEnv // { ANTHROPIC_BASE_URL = "https://iwe-llm-proxy-production.up.railway.app"; };
    };

    systemd.timers."iwe-rule-classifier" = {
      wantedBy    = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "*-*-* 23:55:00";
        Persistent = true;
      };
    };

    # =========================================================
    # 6b. IWE PULL REPOS — каждые 2 часа (WP-7 S-A, peer 2026-06-11-01)
    # =========================================================
    # Проверяет 16 IWE-репо через fetch --prune без продвижения рабочих копий.

    systemd.services."iwe-pull-repos" = {
      description = "IWE — fetch-сторож репозиториев (каждые 2 часа)";
      unitConfig   = commonUnitConfig;
      serviceConfig = commonServiceConfig // {
        ExecStart  = "${pullScript}";
        TimeoutSec = 900;  # 15 мин на 16 наблюдаемых репозиториев
      };
      path = commonPath;
      environment = commonEnv;
    };

    systemd.timers."iwe-pull-repos" = {
      wantedBy    = [ "timers.target" ];
      description = "IWE pull-repos — каждые 2 часа";
      timerConfig = {
        OnBootSec       = "5min";
        OnUnitActiveSec = "2h";
        Persistent = true;
      };
    };

    # =========================================================
    # 6c. IWE PUSH AHEAD — каждые 2 часа (WP-7 S-A, peer 2026-06-11-01)
    # =========================================================
    # Доставляет локальные ahead-коммиты (сделанные сессиями на сервере) обратно на GitHub.
    # Запускается ПОСЛЕ pull-repos, чтобы свежие изменения не зависали на сервере.

    systemd.services."iwe-push-ahead" = {
      description = "IWE — git push ahead коммитов (каждые 2 часа)";
      # After = только гигиена порядка (если оба юнита queue'ятся в одной
      # systemd-транзакции — push подождёт завершения pull). Это НЕ защита
      # от гонки: если таймеры дрейфанули и стартуют по отдельным транзакциям
      # секунда в секунду, After= не спасает — от этого защищает flock
      # в самих скриптах (см. pullScript/pushAheadScript, WP-7).
      unitConfig   = commonUnitConfig // { After = [ "iwe-pull-repos.service" ]; };
      serviceConfig = commonServiceConfig // {
        ExecStart  = "${pushAheadScript}";
        TimeoutSec = 600;  # 10 мин
      };
      path = commonPath;
      environment = commonEnv;
    };

    systemd.timers."iwe-push-ahead" = {
      wantedBy    = [ "timers.target" ];
      description = "IWE push-ahead — каждые 2 часа (+15 мин после pull)";
      timerConfig = {
        OnBootSec       = "20min";
        OnUnitActiveSec = "2h";
        Persistent = true;
      };
    };

    # =========================================================
    # 6d. NIGHT CYCLE WEEK — ОТКЛЮЧЁН 27.07 (WP-484: дубль week-open-orchestrator.sh)
    # =========================================================
    # Закрытие/открытие недели (close день → close неделя → актуализация РП → open неделя + Пн).
    # Скрипт-логика (night-cycle-week.sh) остаётся в DS-my-strategy — прикладной репо
    # не декларирует ЗАПУСК, только ЧТО запускать. Раньше юнит был raw .service/.timer
    # внутри DS-my-strategy/.iwe-runtime/systemd + install-night-cycle-timer.sh —
    # тот же класс дрейфа деплой↔репо, что уже ловился дважды (litellm-конфиг в
    # DS-my-strategy/deploy/ 09.07, планировщик вовлечённости искали не в *-config 07.07).
    # См. memory/project_deploy_config_repo_drift_night_cycle.md, WP-7 Ф-NightCycle-Repo-Drift.
    #
    # ОТКЛЮЧЕНО 27.07 (WP-484 Ф16.3, архитектурное решение пилота): этот таймер и
    # week-open-orchestrator.sh дублировали друг друга — оба реально исполнялись в
    # ночь 26→27.07. Пилот выбрал week-open-orchestrator.sh каноническим, `wantedBy`
    # снят.
    #
    # ПРОВЕРЕНО ПОВТОРНО 2026-08-03 (WP-484 Ф46, пир-сессия Claude+Codex+Hermes) —
    # оставлено отключённым, НЕ переназначено. Первая гипотеза этой сессии была
    # "week-open-orchestrator.sh не подключён ни к одному триггеру, значит нужно
    # включить этот таймер обратно" — отвергнута после дальнейшей проверки: у
    # `iwe-scheduler.timer` (отдельный, уже активный юнит, 13 ежедневных запусков) есть
    # СОБСТВЕННЫЙ блок в scheduler.sh (`dispatch()`, "Недельный оркестратор WP-484
    # Ф16.3", условие Вс час≥23), который уже вызывает week-open-orchestrator.sh —
    # и `night_cycle.ticks.week` в params.yaml включён с 31.07 (пир-сессия
    # Kimi+Codex+Hermes), первое боевое окно было в ночь на 02.08. Включение ЭТОГО
    # таймера поверх уже живого пути scheduler.sh воспроизвело бы ровно ту же
    # дупликацию, из-за которой его отключили 27.07 — только с новым партнёром по
    # гонке. Живой путь — scheduler.sh, не этот юнит; правки week-cycle логики
    # делать там, не здесь. Для отката к этому таймеру нужно сначала убрать
    # эквивалентный блок из scheduler.sh, иначе снова получится дублирование.

    systemd.services."night-cycle-week" = {
      description = "IWE — Night Cycle: close/open недели (Вс 04:00) — ОТКЛЮЧЁН, см. комментарий выше";
      unitConfig   = commonUnitConfig;
      serviceConfig = commonServiceConfig // {
        ExecStart      = "${pkgs.bash}/bin/bash ${iwe}/DS-my-strategy/scripts/night-cycle-week.sh";
        WorkingDirectory = "${iwe}/DS-my-strategy";
        TimeoutSec     = 1800;  # 30 мин (как в исходном .service)
        Restart        = "no";
      };
      path = commonPath;
      environment = commonEnv;
    };

    systemd.timers."night-cycle-week" = {
      # wantedBy НЕ задан (было [ "timers.target" ]) → таймер не активируется автоматически.
      # Для отката вернуть wantedBy = [ "timers.target" ];
      description = "Night Cycle Week — Вс 04:00 (ОТКЛЮЧЁН 27.07, дубль week-open-orchestrator.sh)";
      timerConfig = {
        OnCalendar = "Sun *-*-* 04:00:00";
        Persistent = true;
        AccuracySec = "1s";
      };
    };

    # =========================================================
    # =========================================================
    # 7. RULE CLASSIFIER (hourly) — ОТКЛЮЧЁН (дубль daily 23:55)
    # =========================================================
    # daily (23:55) достаточно — hourly не несёт пользы при текущем объёме журналов.
    # Оставлен как unit для будущего включения через timerConfig.enable если нужно.

    systemd.services."iwe-rule-classifier-hourly" = {
      description = "IWE — классификатор правил агента (hourly, резерв)";
      unitConfig   = commonUnitConfig;
      serviceConfig = commonServiceConfig // {
        ExecStart  = "${pythonForIWE}/bin/python3 ${iwe}/.claude/scripts/rule-classifier.py";
        TimeoutSec = 300;
      };
      path = commonPath;
      environment = commonEnv;
    };

    systemd.timers."iwe-rule-classifier-hourly" = {
      # wantedBy НЕ задан → таймер не запускается автоматически.
      # Для включения добавить: wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec       = "15min";
        OnUnitActiveSec = "1h";
      };
    };

    # =========================================================
    # 8. RENDER PILOT GUIDES — weekly (WP-149 Ф12, WP-245 Ф28.7)
    # =========================================================
    # Полный рендер всех 6 файлов персонального руководства каждому пилоту.
    # Понедельник 02:00 EEST — перед рабочей неделей, с запасом до утра.

    systemd.services."iwe-render-pilot-guides-weekly" = {
      description = "IWE — рендер руководств пилотов (weekly, Пн 02:00 EEST)";
      unitConfig   = commonUnitConfig;
      serviceConfig = commonServiceConfig // {
        # 2026-08-10 (директива пилота, WP-149 п.4): открытый раскат — снят --user,
        # обрабатываются все пилоты с enabled=true (по умолчанию — любой, кто прошёл
        # стандартный онбординг; конкретный состав команды в этом репозитории не
        # прописывается, см. WP-406). Было: --user=TserenTserenov, генерация
        # приостановлена для managed-пилотов до отдельных путей (2026-07-10).
        ExecStartPre = verifiedSyncPre "DS-autonomous-agents" "main" "ds-autonomous-agents";
        ExecStart  = "${pythonForIWE}/bin/python3 ${iwe}/DS-autonomous-agents/scripts/render-pilot-guides.py";
        TimeoutSec = 1800;
      };
      path = commonPath;
      environment = commonEnv;
    };

    systemd.timers."iwe-render-pilot-guides-weekly" = {
      wantedBy    = [ "timers.target" ];
      description = "IWE рендер руководств — Пн 02:00 EEST";
      timerConfig = {
        # 2026-07-20 (директива пилота): перенос с 05:00 на 02:00 — руководство
        # должно быть готово к утру с запасом. Явный TZ-суффикс (было наследование
        # от системной зоны хоста, Europe/Helsinki) — 02:00 EEST держится и зимой,
        # когда Хельсинки уходит на UTC+2, а Кипр/EEST-эквивалент — нет.
        OnCalendar = "Mon *-*-* 02:00:00 Europe/Nicosia";
        Persistent = true;
      };
    };

    # =========================================================
    # 9. RENDER PILOT GUIDES — daily (WP-149 Ф12, WP-245 Ф28.7)
    # =========================================================
    # Новый guide/YYYY-MM-DD.md — каждый день, 02:45 Europe/Nicosia (с 25.11.2026; было 02:00).
    # WP-149 (2026-07-06, bug-2026-07-06-monday-no-daily-guide): понедельник раньше
    # был исключён на предположении «weekly (#8) уже делает полный рендер» — это
    # предположение неверно, weekly-режим пишет только guide/{ISO-неделя}.md, дневной
    # файл не пишет никогда. Без дневного прогона по понедельникам пилот не получал
    # дневное занятие ни разу в неделю.
    # 2026-07-07 (директива пилота): перенос с 06:00 на 03:00 МСК — руководство должно
    # быть готово раньше утра. Разовая запись на 06:00 07.07 сохраняет уже ожидаемый
    # сегодняшний запуск по старому расписанию; с 08.07 действует только 03:00.
    # Разовую запись можно удалить после того, как она сработает.

    systemd.services."iwe-render-pilot-guides-daily" = {
      description = "IWE — рендер руководств пилотов (daily, каждый день 02:45 Europe/Nicosia)";
      unitConfig   = commonUnitConfig;
      serviceConfig = commonServiceConfig // {
        # 2026-08-10 (директива пилота, WP-149 п.4): см. пометку у weekly-сервиса выше.
        # 2026-08-11 (bug-2026-08-11-daily-render-timeout-team-rollout, WP-149): 600с
        # хватало на батч из 1 пилота (~2 мин), но первый же прогон на реальном
        # многопилотном ростере (9 записей) упёрся в лимит и убил процесс, не дойдя
        # до TserenTserenov — поднято до 1800 (как у weekly-сервиса, тот же батч,
        # тот же профиль нагрузки). Владелец платформы дополнительно защищён
        # ORDER BY-приоритетом в load_pilots_from_db(). Временный пластырь: лимит
        # снова не выдержит рост ростера — постоянное решение (масштабирование
        # таймаута/юнитов на пилота) см. acceptance criteria в баг-файле.
        ExecStartPre = verifiedSyncPre "DS-autonomous-agents" "main" "ds-autonomous-agents";
        ExecStart  = "${pythonForIWE}/bin/python3 ${iwe}/DS-autonomous-agents/scripts/render-pilot-guides.py --daily";
        TimeoutSec = 1800;
      };
      path = commonPath;
      environment = commonEnv;
    };

    systemd.timers."iwe-render-pilot-guides-daily" = {
      wantedBy    = [ "timers.target" ];
      description = "IWE рендер руководств (daily) — каждый день 02:45 Europe/Nicosia (см. OnCalendar)";
      timerConfig = {
        # 2026-07-20 (директива пилота): перенос с 03:00 на 02:00 — тот же мотив,
        # что у weekly-таймера выше. Явный TZ-суффикс вместо наследования от
        # системной зоны хоста (Europe/Helsinki) — держит 02:00 EEST и зимой.
        # 2026-11-25 (WP-417 Ф9, решение пилота): перенос с 02:00 на 02:45 — рендер идёт
        # ПОСЛЕ ночной записи табло (iwe-dashboard-nightly-writer, 02:30, ~15 с работы) и
        # читает снимок за сегодняшнюю дату; раньше страница panel/<date>.md каждый день
        # показывала снимок за вчера («сегодняшний снимок ещё не готов»). Рендер занимает
        # ~2 мин (02:45→~02:47), открытие дня — в 03:00.
        # ВНИМАНИЕ (UTC): дата снимка берётся по Гринвичу (dashboard_worker.py,
        # dashboard-nightly-writer.sh), а таймеры — по Europe/Nicosia. Зимой (UTC+2) 02:30
        # = 00:30 UTC, дата совпадает с локальной. Летом (EEST, UTC+3) 02:30 = 23:30 UTC
        # предыдущих суток — снимок получит вчерашнюю дату, и отставание вернётся; при
        # переходе на летнее время (последнее воскресенье марта) пересмотреть расписание
        # или датировку снимка.
        OnCalendar = "*-*-* 02:45:00 Europe/Nicosia";
        Persistent = true;
      };
    };

    # =========================================================
    # 9.5 RENDER PILOT GUIDES — queue processor (WP-309 Ф7)
    # =========================================================
    # Обрабатывает pending-строки в learning.guide_render_queue каждые 10 мин.
    # Триггеры: repo_created (gateway), stage_transition (listener), manual.
    # Зависимости: NEON_KNOWLEDGE_URL, PERSONA_URL, ANTHROPIC_API_KEY, GITHUB_TOKEN.

    systemd.services."iwe-render-pilot-guides-queue" = {
      description = "IWE — рендер очереди персональных руководств (queue, каждые 10 мин)";
      unitConfig   = commonUnitConfig;
      serviceConfig = commonServiceConfig // {
        ExecStartPre = verifiedSyncPre "DS-autonomous-agents" "main" "ds-autonomous-agents";
        ExecStart  = "${pythonForIWE}/bin/python3 ${iwe}/DS-autonomous-agents/scripts/render-pilot-guides.py --queue-only";
        TimeoutSec = 900;  # LIMIT=3 x 2 пути x 1x120с = 720с (weekly); LIMIT=3 x 225с = 675с (daily)
      };
      path = commonPath;
      environment = commonEnv;
    };

    systemd.timers."iwe-render-pilot-guides-queue" = {
      # 2026-07-10 (директива пилота, WP-149): отключено вместе с daily/weekly.
      # process_queue() не поддерживает --user — фильтр по пилоту здесь невозможен
      # без правки кода, поэтому таймер целиком остановлен, а не сужен.
      enable      = false;
      wantedBy    = [ "timers.target" ];
      description = "IWE рендер очереди руководств — каждые 10 мин";
      timerConfig = {
        OnBootSec       = "2min";
        OnUnitActiveSec = "10min";
        Persistent      = false;
      };
    };

    # =========================================================
    # 10. PROFILER (daily) — recalculate_derived.py
    # =========================================================
    # Запускает R28 Профилировщик (AISYS.018) ежедневно в ночной цепочке профиля (10z).
    # Читает 2_collected из digital_twins → пишет 3_derived в:
    #   - indicators.calculated_profile (F2 dual-write, всегда)
    #   - event-gateway → projection-worker (F1.A, если EVENT_GATEWAY_URL задан)
    # 3_4_qualification берёт из журнала learning.stage_transitions (мост v6), поэтому
    # идёт ПОСЛЕ stage-evaluator и engagement-collector — иначе видит их результаты
    # только на следующий день (WP-602 И-13, 21.11). Свой таймер снят: старт — от 10z.
    # Зависимости: ~/.secrets/neon (INDICATORS_DIRECT, LEARNING_DIRECT, EVENT_GATEWAY_URL)
    # Связь: WP-253 Ф9.6, system.yaml AISYS.018

    systemd.services."iwe-profiler" = {
      description = "IWE — Профилировщик (recalculate_derived, ночная цепочка 04:35 МСК)";
      # Ordering only (no Requires): a failed stage-evaluator or collector does not
      # cancel the profiler, it recalculates from the freshest data available.
      after = [ "iwe-stage-evaluator.service" "iwe-engagement-collector.service" ];
      unitConfig   = commonUnitConfig;
      serviceConfig = commonServiceConfig // {
        ExecStart  = "${pkgs.bash}/bin/bash ${iwe}/DS-IT-systems/DS-ai-systems/synchronizer/scripts/recalculate.sh";
        TimeoutSec = 600;  # 10 мин — 7 пользователей × ~1 мин каждый
      };
      path = commonPath;
      environment = commonEnv;
    };

    # =========================================================
    # 10b. STAGE EVALUATOR — SR.001-SR.004 transitions (WP-253 Блок 2 Ф2.4)
    # =========================================================
    # Первый шаг ночной цепочки профиля (10z, 04:35 МСК). Читает learning.domain_event +
    # learning.w_reflections для opt-in пилотов, INSERT'ит learning.stage_transitions
    # при изменении ступени мастерства (FORM.089 §5).
    # Env vars (требуются в /etc/iwe/env): LEARNING_URL (или DATABASE_URL_STAGE_EVALUATOR).
    # see DP.SC.020, B7.3.6 privacy spec, миграции 109/110/111.

    # =========================================================
    # 10a. SUBSCRIPTION CONSENT — согласие data_analysis по подписке (WP-602 Ф16.4.4)
    # =========================================================
    # Первый шаг ночной цепочки (10z): ДО stage-evaluator записывает согласие подписчикам и
    # закрывает строки тех, кто перестал подписываться или отказался (neon-migrations mvp/326,
    # activity-hub runner.py subscription-consent). Решение АрхГейта —
    # DS-my-strategy inbox/WP-602/DRR-f16-consent-by-subscription.md.
    # ВЫКЛЮЧАТЕЛЬ: пока на сервере нет файла /etc/iwe/subscription-consent-enabled, юнит
    # пропускается (не падает, тревоги нет). Файл создаёт пилот, когда выполнено всё из списка:
    #   1) миграции 326 и 327 применены к рабочим базам learning и subscription;
    #   2) в /etc/iwe/env заданы DATABASE_URL_SUBSCRIPTION_CONSENT (роль
    #      tsekh1_subscription_consent_learning), SUBSCRIPTION_READER_URL (роль
    #      tsekh1_consent_subscribers_subscription) и SUBSCRIPTION_TERMS_EFFECTIVE_FROM (дата
    #      вступления условий с пунктом о согласии, как в learning.subscription_consent_terms);
    #   3) правка сборщика двойника (пропуск строк с причиной снятия) выложена в activity-hub;
    #   4) первый запуск сделан оператором: `runner.py subscription-consent --allow-mass` с DSN
    #      оператора (потолок новых людей за вызов действует на роль задачи).
    # Ordering only (no Requires): сбой этого шага не отменяет расчёт ступени, но юнит поднимает
    # свою тревогу (OnFailure); расчёт ступени идёт по согласиям, записанным предыдущей ночью.

    systemd.services."iwe-subscription-consent" = {
      description = "IWE — согласие на анализ данных по подписке (WP-602 Ф16.4.4, ночная цепочка 04:35 МСК)";
      unitConfig  = commonUnitConfig // {
        ConditionPathExists = "/etc/iwe/subscription-consent-enabled";
      };
      serviceConfig = commonServiceConfig // {
        ExecStartPre = verifiedSyncPre "DS-IT-systems/activity-hub" "main" "activity-hub";
        ExecStart  = "${pythonForIWE}/bin/python3 ${iwe}/DS-IT-systems/activity-hub/runner.py subscription-consent";
        WorkingDirectory = "${iwe}/DS-IT-systems/activity-hub";
        TimeoutSec = 420;  # a minute for the job + up to ~105 s of verified-sync ExecStartPre, as the stage evaluator
      };
      path = commonPath;
      environment = commonEnv;
    };

    systemd.services."iwe-stage-evaluator" = {
      description = "IWE — Stage Evaluator (FORM.089 §5, ночная цепочка 04:35 МСК)";
      # Согласия подписчиков записываются до расчёта (ordering only, юнит может быть пропущен выключателем).
      after       = [ "iwe-subscription-consent.service" ];
      unitConfig  = commonUnitConfig;
      serviceConfig = commonServiceConfig // {
        ExecStartPre = verifiedSyncPre "DS-IT-systems/activity-hub" "main" "activity-hub";
        ExecStart  = "${pythonForIWE}/bin/python3 ${iwe}/DS-IT-systems/activity-hub/runner.py stage-evaluator";
        WorkingDirectory = "${iwe}/DS-IT-systems/activity-hub";
        # The job takes 6-7 min since 2026-12-20 (WP-602 F18); 420 s was nearly hit on 2026-12-23.
        # Leaves room for up to ~105 s of verified-sync ExecStartPre (lock-wait 60 + fetch 45), WP-545 Ф12.
        TimeoutSec = 900;
      };
      path = commonPath;
      environment = commonEnv;
    };
    # Свой таймер снят 21.11 (WP-602 И-13): старт — от ночной цепочки профиля (10z).

    # =========================================================
    # 10z. NIGHT PROFILE CHAIN — stage-evaluator → engagement-collector → profiler
    # =========================================================
    # WP-602 И-13 (21.11, peer session 2026-11-21-17, Claude + Kimi + Codex): before this
    # the profiler fired at 04:30, ahead of the stage evaluator (04:35) and the collector
    # (04:40), so it always computed from the previous night's 2_collected and stage
    # journal. A clock shift does not guarantee completion (TimeoutSec 420-900), so the
    # order is enforced by unit ordering: one timer starts this oneshot, which pulls in
    # the three jobs; collector is ordered after stage-evaluator (the old 04:35 → 04:40
    # order), profiler after both. Wants (not Requires): a failure in one step does not
    # cancel the next; each unit still raises its own OnFailure alert.
    # 04:35, not 04:30: keeps stage-evaluator's verified-sync clear of the scheduler git
    # lock (iwe-scheduler fires 04:30 server time, = MSK in summer; same reason as before). Manual `systemctl start` of a single
    # unit runs only that unit — ordering applies only when the jobs are queued together.

    systemd.services."iwe-night-profile" = {
      description = "IWE — ночная цепочка профиля (ступень → сборщик → Профилировщик)";
      wants = [ "iwe-subscription-consent.service" "iwe-stage-evaluator.service" "iwe-engagement-collector.service" "iwe-profiler.service" ];
      after = [ "iwe-profiler.service" ];
      serviceConfig = {
        Type      = "oneshot";
        ExecStart = "${pkgs.coreutils}/bin/true";
      };
    };

    systemd.timers."iwe-night-profile" = {
      wantedBy    = [ "timers.target" ];
      description = "Ночная цепочка профиля — ежедн 04:35 МСК";
      timerConfig = {
        OnCalendar = "*-*-* 04:35:00 Europe/Moscow";
        Persistent = true;  # catch-up если сервер был недоступен
      };
    };

    # =========================================================
    # 10c. IWE STAGE CONTROLLER — двумерная карта мастерства IWE (WP-326 Ф3)
    # =========================================================
    # Service Clause: DP.SC.139, Role: DP.ROLE.046, Pack: PD.FORM.089 §6.3
    # Запускается после profiler+stage_evaluator (04:30/04:35) — в 05:30 МСК — чтобы видеть
    # свежие stage_transitions и не пересечься с render-pilot-guides (05:00 Пн / 06:00 daily).
    # render-pilot-guides-queue (каждые 10 мин) подхватит enqueued render-задачи.
    # Env vars (требуются в /etc/iwe/env): IWE_STAGE_CONTROLLER_URL — DSN роли iwe_stage_controller
    # на learning DB (создана миграциями 219/220).

    systemd.services."iwe-stage-controller" = {
      description = "IWE — Stage Controller (cp.iwe × cp.cre, ежедн 05:30 МСК)";
      unitConfig  = commonUnitConfig;
      serviceConfig = commonServiceConfig // {
        ExecStart  = "${pythonForIWE}/bin/python3 ${iwe}/DS-autonomous-agents/scripts/iwe-stage-controller.py";
        TimeoutSec = 300;  # 5 мин — небольшой объём opt-in (9 пилотов на 17 мая, рост ожидается)
      };
      path = commonPath;
      environment = commonEnv;
    };

    systemd.timers."iwe-stage-controller" = {
      wantedBy    = [ "timers.target" ];
      description = "IWE Stage Controller — ежедн 05:30 МСК (между stage_evaluator и render)";
      timerConfig = {
        OnCalendar = "*-*-* 05:30:00 Europe/Moscow";
        Persistent = true;
      };
    };

    # =========================================================
    # 11. ACTIVITY HUB — sync IWE engagement (GitHub + WakaTime → Neon learning)
    # =========================================================
    # Заменяет Mac launchd com.iwe.activity-hub-sync-iwe (23:00 МСК).
    # runner.py sync-iwe тянет коммиты GitHub и активность WakaTime пилотов,
    # пишет в learning.public.domain_event. Читает OAuth-токены из persona DB.
    # Env vars: LEARNING_URL, PERSONA_URL, GITHUB_TOKEN_ENCRYPTION_KEY (в /etc/iwe/env).

    systemd.services."iwe-activity-hub-sync" = {
      description = "IWE Activity Hub — sync IWE→Neon (GitHub + WakaTime, 23:05 МСК)";
      unitConfig  = commonUnitConfig;
      serviceConfig = commonServiceConfig // {
        ExecStartPre = verifiedSyncPre "DS-IT-systems/activity-hub" "main" "activity-hub";
        ExecStart  = "${pythonForIWE}/bin/python3 ${iwe}/DS-IT-systems/activity-hub/runner.py sync-iwe";
        WorkingDirectory = "${iwe}/DS-IT-systems/activity-hub";
        TimeoutSec = 1800;  # 30 min — GitHub/WakaTime API могут быть медленными
      };
      path = commonPath;
      environment = commonEnv;
    };

    systemd.timers."iwe-activity-hub-sync" = {
      wantedBy    = [ "timers.target" ];
      description = "Activity Hub sync — ежедн 23:05 МСК";
      timerConfig = {
        # 23:05, не 23:00: iwe-scheduler тоже просыпается ровно в 23:00:00 и внутри
        # гоняет iwe-pull-repos по всем репо — на dirty-репо тот держит общий
        # .iwe-git-ops.lock по несколько минут (30s grace на каждый), из-за чего
        # verifiedSyncPre для этого юнита не успевал взять лок и падал в stale
        # (пир-сессия 2026-09-11-22-bot-alerts-tsekh1, инцидент 11.09 23:01).
        # Тот же приём уже применён к ночной цепочке профиля (04:35 МСК, после
        # scheduler 04:30 по времени сервера, летом = МСК) — здесь тот же сдвиг для 23:00.
        # Явный TZ → детерминированно МСК круглый год.
        # Без него systemd использует Europe/Helsinki: летом EEST=MSK, зимой EET=MSK-1h.
        OnCalendar = "*-*-* 23:05:00 Europe/Moscow";
        Persistent = true;
      };
    };

    # =========================================================
    # 4. OVERNIGHT AUDITOR — R24 Аудитор безопасности (daily B7.4)
    # =========================================================
    # Запускает VR.R.002 Аудитор в headless-режиме.
    # 04:45 МСК — после strategist morning (04:00); ночная цепочка профиля (04:35) обычно
    # заканчивается к 04:41, данных профиля аудитор не читает.
    # Таймер: ежедневно, Persistent=true.

    systemd.services."iwe-overnight-auditor" = {
      description = "IWE — R24 Аудитор безопасности (daily B7.4 audit)";
      unitConfig   = commonUnitConfig;
      serviceConfig = commonServiceConfig // {
        ExecStart  = "${pkgs.bash}/bin/bash ${iwe}/DS-autonomous-agents/scripts/overnight-auditor.sh";
        TimeoutSec = 1200;
        # WP-7 (18.07): claude CLI читает ANTHROPIC_API_KEY/ANTHROPIC_BASE_URL сам;
        # /etc/iwe/env хранит устаревший нативный ключ Anthropic. Тот же приём, что
        # у iwe-llm-health — второй EnvironmentFile даёт рабочий proxy shared secret.
        EnvironmentFile = [ "/etc/iwe/env" "-/home/tseren/.iwe/.proxy-env" ];
      };
      path = commonPath;
      environment = commonEnv // { ANTHROPIC_BASE_URL = "https://iwe-llm-proxy-production.up.railway.app"; };
    };

    systemd.timers."iwe-overnight-auditor" = {
      wantedBy    = [ "timers.target" ];
      description = "IWE Аудитор — ежедн 04:45 МСК";
      timerConfig = {
        OnCalendar = "*-*-* 04:45:00 Europe/Moscow";
        Persistent = true;
      };
    };

    # =========================================================
    # NIGHT CYCLE VERIFY — внешний верификатор дня/недели (WP-484 Ф83/Ф84)
    # =========================================================
    # scripts/night-cycle-verify.sh проверяет факт на origin/main, не код
    # возврата оркестраторов — закрывает класс сбоя Ф79 (STEP 5 отрапортовал
    # успех, коммит не дошёл до origin). Код и один ручной прогон подтверждены
    # 10.08 (peer-сессия с Codex), таймера не было вообще (не подключён ни к
    # одному расписанию — Ф84, подтверждено grep по этому репозиторию). Два
    # отдельных таймера (day/week), не один с объединённым ExecStart — тот же
    # приём, что у iwe-engagement-collector/-full: раздельные unit'ы дают
    # раздельные OnFailure-алерты, не смешивая day- и week-сбой в одном письме.
    # 08:00/08:10 МСК, не 05:00/05:10 (WP-484: triage-gated Day Open):
    # strategist-morning ("день") реально стартует не только в 03:00, но и
    # повторно до 06:30 (scheduler.sh:428, окно 3:00-6:59) с бюджетом
    # TASK_TIMEOUT_LONG=2400s (40 мин, scheduler.sh:49) на попытку -- то есть
    # легитимный прогон вправе доработать до 07:10 после финальной попытки
    # в 06:30. Верификатор запускается в 08:00: уже после окна создания, но
    # достаточно рано, чтобы сообщить о сбое до рабочего утра. Для недельной
    # ветки (Вс, scheduler.sh:341-380) последняя попытка -- около 23:50
    # + 40 мин таймаут ≈ 00:39, у 05:40 больше четырёх часов запаса. Недельный
    # верификатор не переносится: его последняя попытка не зависит от нового
    # ожидания triage, которое относится только к дневному конвейеру.

    # XDG_RUNTIME_DIR: verify-скрипт после успешной записи в ledger дёргает
    # `systemctl --user start ledger-publish.service` (ledger-publish-kick.sh);
    # из системного unit'а user-шина недоступна без этого пути → каждый прогон
    # завершался exit 1 при фактически выполненной проверке (найдено 30.08,
    # peer-сессия с Codex). Linger для tseren включён, шина живёт постоянно.
    systemd.services."iwe-night-cycle-verify-day" = {
      description = "IWE — внешний верификатор ночного цикла (день)";
      # Не используем commonUnitConfig с OnFailure (WP-538 Ф7, 08.09, пир-сессия
      # с Kimi+Codex) — тот же приём, что уже применён к iwe-tsekh1-sync выше:
      # night-cycle-verify.sh сам шлёт человекочитаемый Telegram-текст на любой
      # результат (успех/сбой/частично), общий OnFailure-обработчик дублировал
      # бы это ВТОРЫМ, менее читаемым сообщением с сырым journalctl-хвостом.
      unitConfig   = { };
      serviceConfig = commonServiceConfig // {
        ExecStart  = "${pkgs.bash}/bin/bash ${iwe}/DS-my-strategy/scripts/night-cycle-verify.sh day";
        TimeoutSec = 300;
      };
      path = commonPath;
      environment = commonEnv // { XDG_RUNTIME_DIR = "/run/user/1000"; };
    };

    systemd.timers."iwe-night-cycle-verify-day" = {
      wantedBy    = [ "timers.target" ];
      description = "IWE Ночной верификатор (день) — ежедн 08:00 МСК";
      timerConfig = {
        OnCalendar = "*-*-* 08:00:00 Europe/Moscow";
        Persistent = true;
      };
    };

    systemd.services."iwe-night-cycle-verify-week" = {
      description = "IWE — внешний верификатор ночного цикла (неделя)";
      # Тот же opt-out, что у verify-day выше — свой человекочитаемый Telegram
      # уже есть, generic OnFailure только дублировал бы его сырым текстом.
      unitConfig   = { };
      serviceConfig = commonServiceConfig // {
        ExecStart  = "${pkgs.bash}/bin/bash ${iwe}/DS-my-strategy/scripts/night-cycle-verify.sh week";
        TimeoutSec = 300;
      };
      path = commonPath;
      # same ledger-publish-kick reason as verify-day above
      environment = commonEnv // { XDG_RUNTIME_DIR = "/run/user/1000"; };
    };

    systemd.timers."iwe-night-cycle-verify-week" = {
      wantedBy    = [ "timers.target" ];
      description = "IWE Ночной верификатор (неделя) — ежедн 05:40 МСК";
      timerConfig = {
        OnCalendar = "*-*-* 05:40:00 Europe/Moscow";
        Persistent = true;
      };
    };

    # WP-545 Ф25 — ночная запись личного табло (PD-dashboard): единственный
    # писатель с 04.11 (две ночи сверки в пробном режиме совпали со снимком Мака).
    # Задание com.iwe.dashboard-nightly-writer на Маке должно быть выгружено,
    # иначе писателей станет два. Откат: вернуть DASHBOARD_DRY_RUN = "1" в environment.
    # Ключи чтения баз лежат в ~/.config/aist/env, не в /etc/iwe/env, поэтому
    # запуск через scripts/with-aist-env.sh. Запись в GitHub — ключ с правом
    # записи через ssh-псевдоним github-pd-dashboard-rw у пользователя tseren.
    systemd.services."iwe-dashboard-nightly-writer" = {
      description = "IWE — ночная запись личного табло (PD-dashboard)";
      unitConfig   = commonUnitConfig;
      serviceConfig = commonServiceConfig // {
        ExecStart  = "${pkgs.bash}/bin/bash ${iwe}/scripts/with-aist-env.sh ${pkgs.bash}/bin/bash ${iwe}/DS-my-strategy/scripts/dashboard-nightly-writer.sh";
        TimeoutSec = 900;
      };
      path = commonPath;
      environment = commonEnv;
    };

    # WP-417 Ф9, решение пилота 18.11.2026 (вариант 4А): снимок пишется до открытия
    # дня (iwe-day-open, 03:00), иначе план дня читал снимок предыдущего дня.
    # С 25.11.2026 снимок также должен быть записан ДО рендера руководств (02:45).
    # Время 02:30 не переносить раньше 02:00 по Никосии: дата снимка — по Гринвичу,
    # в 01:30 по Никосии (UTC+2) по Гринвичу ещё вчера.
    # Снимок считается сам (dashboard_gather.py), расчёта панели 04:00 не ждёт.
    systemd.timers."iwe-dashboard-nightly-writer" = {
      wantedBy    = [ "timers.target" ];
      description = "IWE Ночная запись табло — ежедн 02:30 Europe/Nicosia";
      timerConfig = {
        OnCalendar = "*-*-* 02:30:00 Europe/Nicosia";
        Persistent = true;
      };
    };

    # WP-417 Ф3, РП-417 03.12.2026 — ночной расчёт панели пользователя (строки
    # user_panel_daily за сутки). До 03.12 жил только как служба пользователя на
    # tsekh-1 (~/.config/systemd/user), вне репозитория, с СВОЕЙ копией ключа
    # WakaTime в ~/.iwe/panel.env: после замены ключа 19.11 копия устарела, и с 02.11
    # расчёт каждую ночь получал 403 (сторож называл это «упал»). Теперь ключ берётся
    # только из общего файла секретов (scripts/with-aist-env.sh, в список имён входит
    # один WAKATIME_API_KEY); из ~/.iwe/panel.env остаётся доступ к базе панели.
    # Окружение уже, чем у соседей: /etc/iwe/env сюда не подключается (раньше расчёт
    # его не получал). Перед включением снять службу пользователя:
    #   systemctl --user disable --now iwe-wp417-panel-worker.timer
    # иначе расчётов станет два (замок репозитория защищает данные, но журнал и
    # сторож получат лишние записи).
    # Проверено 03.12 (имена, без значений): в общем файле секретов нет ни одной из
    # переменных, которые читает расчёт (PANEL_*, PYTHONPATH, AGENT_ACTIVITY_HOST и др.);
    # обёртка со списком имён снимает любые одноимённые — при появлении таких имён
    # в общем файле расчёт их потеряет. Отказ самой обёртки (нет файла — код 66, нет
    # ключа — код 67) валит службу и поднимает OnFailure-оповещение (commonUnitConfig).
    # Известный пробел данных: итоги 2026-11-01..2026-11-25 не записаны (отказ 403 с 02.11,
    # догонка по умолчанию — 7 суток, PANEL_BACKFILL_DAYS); решение о ручном досчёте — за пилотом.
    systemd.services."iwe-wp417-panel-worker" = {
      description = "IWE — ночной расчёт панели пользователя (WP-417)";
      unitConfig   = commonUnitConfig;
      serviceConfig = commonServiceConfig // {
        ExecStart  = "${pkgs.bash}/bin/bash ${iwe}/scripts/with-aist-env.sh ${pkgs.bash}/bin/bash ${iwe}/DS-my-strategy/scripts/wp417-panel-worker.sh";
        # Догонка пропущенных суток 03.12 заняла около шести минут.
        TimeoutSec      = 1800;
        EnvironmentFile = "-/home/tseren/.iwe/panel.env";
        StandardOutput  = "append:${iwe}/DS-my-strategy/logs/wp417-panel-worker.log";
        StandardError   = "append:${iwe}/DS-my-strategy/logs/wp417-panel-worker.err.log";
      };
      path = commonPath;
      environment = commonEnv // {
        AIST_ENV_ALLOW      = "WAKATIME_API_KEY";
        PANEL_ACCOUNT_ID    = cfg.panelAccountId;
        PANEL_DATABASE_URL  = "/home/tseren/.iwe/panel.db";
        PANEL_REPO_ROOT     = "${iwe}/DS-my-strategy";
        AGENT_ACTIVITY_HOST = "tsekh-1";
      };
    };

    systemd.timers."iwe-wp417-panel-worker" = {
      wantedBy    = [ "timers.target" ];
      description = "IWE Ночной расчёт панели (WP-417) — ежедн 04:00 Europe/Nicosia";
      timerConfig = {
        OnCalendar = "*-*-* 04:00:00 Europe/Nicosia";
        Persistent = true;
      };
    };

    # =========================================================
    # WP-494 — WP PANEL SNAPSHOT (многоплощадочная панель VS Code, Ф12)
    # =========================================================
    # Снимок сессий/раннеров этой площадки для панели iwe-wp-panel: клиент
    # читает его по SSH (`ssh tsekh-1 cat ~/IWE/.iwe-runtime/wp-panel-snapshot.json`,
    # см. fetchAndCacheSnapshot в DS-iwe-wp-panel/src/ui/wpDashboard.ts), сам
    # процесс сервер не слушает порт. `--snapshot-out`/`--site-id` — штатные
    # флаги build-process-board.py (WP-482 Ф3); тот же вызов без них уже
    # пересобирает current/process-board.md (gitignored, не трогает git-дерево).
    systemd.services."iwe-wp-panel-snapshot" = {
      description = "IWE — снимок панели РП (WP-494) для площадки tsekh-1";
      unitConfig   = commonUnitConfig;
      serviceConfig = commonServiceConfig // {
        ExecStart = "${pythonForIWE}/bin/python3 ${iwe}/DS-my-strategy/scripts/build-process-board.py --snapshot-out ${iwe}/.iwe-runtime/wp-panel-snapshot.json --site-id tsekh-1";
        # 180 s: with the card reader at ~1.5 s the job is far from the limit; the margin
        # covers server load spikes (load average 24 on 8 cores, 09.12.2026, WP-494).
        TimeoutSec = 180;
      };
      path = commonPath;
      environment = commonEnv;
    };

    systemd.timers."iwe-wp-panel-snapshot" = {
      wantedBy    = [ "timers.target" ];
      description = "IWE снимок панели РП — каждые 5 минут";
      timerConfig = {
        OnCalendar = "*:0/5";
        Persistent = true;
      };
    };

    # WP-494 F30: mobile overview for Safari, served by the private Tailscale Serve
    # path /iwe/ (the "/" handler is left as is). Config, Mac snapshot and programs
    # live in mobileOverviewHome, outside the published site/ folder. A oneshot per
    # minute instead of `export.cjs --watch`: a busy unit is not started twice, a
    # failed pass ends. The /iwe/ route itself is kept by tailscaled in its own
    # state (set once with `tailscale serve --bg --set-path /iwe/ <site>`); a boot
    # unit for it races tailscaled startup and was dropped after review.
    # Rollback: remove the two units below, then `tailscale serve --set-path /iwe/ off`.
    systemd.services."iwe-mobile-overview-export" = {
      description = "IWE — экспорт мобильного обзора РП (WP-494 Ф30)";
      unitConfig   = commonUnitConfig;
      serviceConfig = commonServiceConfig // {
        ExecStart = "${pkgs.nodejs}/bin/node ${mobileOverviewHome}/bin/export.cjs --config ${mobileOverviewHome}/config.json";
        TimeoutSec = 55;
      };
      path = commonPath;
      environment = commonEnv;
    };

    systemd.timers."iwe-mobile-overview-export" = {
      wantedBy    = [ "timers.target" ];
      description = "IWE мобильный обзор РП — каждую минуту";
      timerConfig = {
        OnCalendar = "*:*:15";
        Persistent = true;
      };
    };

    # WP-494 F30: Claude Code Remote Control on tsekh-1, so the pilot starts and
    # drives agent conversations from the Claude iPhone app (pilot decision 10.12:
    # vendor feature instead of an own "start session" endpoint). It is an
    # interactive program, so it lives in the Herdr terminal `claude-rc` (Herdr
    # keeps it after logout); this unit only (re)creates that terminal after a
    # reboot or a crash. No EnvironmentFile: /etc/iwe/env carries API keys, and
    # Remote Control must use the pilot's full Claude login, not an inference-only
    # token or a paid key. Rollback: remove both units, then `hc kill claude-rc`.
    systemd.services."iwe-claude-remote-control" = {
      description = "IWE — удалённое управление Claude на Цехе (WP-494 Ф30)";
      unitConfig   = commonUnitConfig;
      serviceConfig = {
        User           = "tseren";
        Type           = "oneshot";
        StandardOutput = "journal";
        StandardError  = "journal";
        TimeoutSec     = 90;
      };
      path = commonPath;
      environment = commonEnv // {
        XDG_RUNTIME_DIR          = "/run/user/1000";
        DBUS_SESSION_BUS_ADDRESS = "unix:path=/run/user/1000/bus";
      };
      script = ''
        set -u
        hc="$HOME/.local/bin/herdr-core"
        state=$("$hc" get claude-rc 2>/dev/null | jq -r '.state // empty' || true)
        if [ "$state" != live ]; then
          # A finished terminal keeps the name taken until it is removed.
          [ -n "$state" ] && "$hc" rm claude-rc >/dev/null 2>&1
          "$hc" run --bg --no-parent --name claude-rc --cwd "$HOME/IWE" \
            --label iwe.origin=remote-control -- \
            env -u CLAUDE_CODE_OAUTH_TOKEN -u ANTHROPIC_API_KEY -u ANTHROPIC_BASE_URL \
            claude remote-control --name "Цех IWE" >/dev/null
        fi
        # A live terminal is healthy only once connected: it may also sit on the
        # start prompt (the pilot enabled Remote Control on 10.12, the prompt may
        # repeat per start) or on an error screen.
        for _ in $(seq 1 30); do
          screen=$("$hc" read claude-rc 2>/dev/null | sed '/^[[:space:]]*$/d' || true)
          if printf '%s' "$screen" | grep -q 'Connected'; then
            [ "$state" = live ] || echo "remote control connected"
            exit 0
          fi
          if printf '%s' "$screen" | tail -n 3 | grep -q 'Enable Remote Control? (y/n) *$'; then
            "$hc" send claude-rc y >/dev/null
          fi
          sleep 2
        done
        echo "remote control is not connected after 60 s" >&2
        exit 1
      '';
    };

    systemd.timers."iwe-claude-remote-control" = {
      wantedBy    = [ "timers.target" ];
      description = "IWE удалённое управление Claude — проверка каждые 5 минут";
      timerConfig = {
        OnBootSec       = "2min";
        OnUnitActiveSec = "5min";
      };
    };

    # =========================================================
    # FAILURE ALERT — template service (iwe-failure-alert@.service)
    # =========================================================
    # Вызывается через OnFailure=iwe-failure-alert@%N.service от каждого IWE-сервиса.
    # %N = имя упавшего юнита без суффикса (iwe-scheduler, iwe-sync-fleeting-notes, …).
    # Отправляет TG-сообщение через TELEGRAM_BOT_TOKEN / TELEGRAM_CHAT_ID из /etc/iwe/env.

    systemd.services."iwe-failure-alert@" = {
      description = "IWE — TG-алерт при сбое %i";
      serviceConfig = {
        User           = "tseren";   # как все остальные IWE-сервисы
        Type           = "oneshot";
        EnvironmentFile = "/etc/iwe/env";  # читается systemd (root) до смены User
        ExecStart      = "${alertScript} %i";
        StandardOutput = "journal";
        StandardError  = "journal";
      };
      path = [ pkgs.curl pkgs.coreutils pkgs.gawk pkgs.util-linux ] ++ commonPath;
    };

    systemd.services."payment-registry-recovered@" = {
      description = "Payment Registry — снять инцидент после успеха %i";
      serviceConfig = {
        User            = "tseren";
        Type            = "oneshot";
        EnvironmentFile = "/etc/iwe/env";
        ExecStart       = "${paymentRegistryAlert} success %i";
        StandardOutput  = "journal";
        StandardError   = "journal";
      };
      # The alert script takes flock (util-linux) before branching on the mode,
      # so the success path needs it too. Without it every successful tick
      # since 29.11.2026 failed here and an announced incident could never be
      # cleared or reported as recovered (WP-7 F313, 10.12.2026).
      path = commonPath ++ [ pkgs.util-linux ];
    };

    # =========================================================
    # 10d. ONBOARDING CONTROLLER (WP-346)
    # =========================================================
    # SC: DP.SC.151, Role: DP.ROLE.046 profil Onboarding, WP-343.
    # 3x/den: 05:30, 12:00, 18:00 MSK.
    # Env: ONBOARDING_CONTROLLER_URL, BOT_NOTIFY_URL, INTERNAL_NOTIFY_SECRET (v /etc/iwe/env).

    systemd.services."iwe-onboarding-controller" = {
      description = "IWE Onboarding Controller (R2, 3x/day)";
      unitConfig  = commonUnitConfig;
      serviceConfig = commonServiceConfig // {
        ExecStartPre = verifiedSyncPre "DS-IT-systems/iwe-server" "main" "iwe-server";
        ExecStart   = "${pythonForIWE}/bin/python3 ${iwe}/DS-IT-systems/iwe-server/scripts/onboarding_controller.py";
        WorkingDirectory = "${iwe}/DS-IT-systems/iwe-server/scripts";
        TimeoutSec = 420;  # 300 for the job + up to ~105 s of verified-sync ExecStartPre (lock-wait 60 + fetch 45), WP-545 Ф12
      };
      path = commonPath;
      environment = commonEnv;
    };

    systemd.timers."iwe-onboarding-controller" = {
      wantedBy    = [ "timers.target" ];
      description = "IWE Onboarding Controller 05:30/12:00/18:00 MSK";
      timerConfig = {
        OnCalendar = [
          "*-*-* 05:30:00 Europe/Moscow"
          "*-*-* 12:00:00 Europe/Moscow"
          "*-*-* 18:00:00 Europe/Moscow"
        ];
        Persistent = true;
      };
    };

    # =========================================================
    # LLM HEALTH CHECK — end-to-end probe LLM endpoint
    # =========================================================
    # Режимы: 1) LITELLM_PROXY_URL → /v1/chat/completions; 2) ANTHROPIC_API_KEY (+ опционально
    # ANTHROPIC_BASE_URL) → Anthropic Messages API, напрямую или через шлюз iwe-llm-proxy.
    # Здесь используем режим 2 через шлюз — ANTHROPIC_API_KEY в /etc/iwe/env это proxy shared
    # secret (WP-7, 13.07), не настоящий ключ Anthropic, поэтому режим "напрямую" даёт 401.
    # max_tokens=10 (1→10 fix: Anthropic при max_tokens=1 отдаёт content:[], ds-ai-systems 3eea6d3).
    # При FAIL → TG-алерт немедленно. Каждые 5 мин. Bug 3 (WP-46 peer-session 2026-06-15).

    systemd.services."iwe-llm-health" = {
      description = "IWE — LLM endpoint health probe (every 5 min)";
      unitConfig   = commonUnitConfig;
      serviceConfig = commonServiceConfig // {
        ExecStart  = "${pkgs.bash}/bin/bash ${iwe}/DS-IT-systems/DS-ai-systems/synchronizer/scripts/llm-health-check.sh";
        TimeoutSec = 45;
        # /etc/iwe/env (commonServiceConfig) не содержит proxy shared secret —
        # он живёт в ~/.iwe/.proxy-env (тот же файл, что читает rhetoric-miner.service).
        # Второй EnvironmentFile переопределяет ANTHROPIC_API_KEY для запросов к шлюзу.
        EnvironmentFile = [ "/etc/iwe/env" "-/home/tseren/.iwe/.proxy-env" ];
      };
      path = commonPath;
      # WP-7: без LITELLM_PROXY_URL проба падает в режим 2 (прямой api.anthropic.com)
      # и тратит нативный ключ Anthropic на probe-трафик каждые 5 минут.
      # WP-484 Ф48c (04.08): поправлено на домен сервиса iwe-llm-proxy (auth-gateway.py,
      # проект iwe-llm-proxy) — старый auth-gateway-production-52bf был дубликатом,
      # удалённым 23.07 (WP-501); домен с тех пор отдаёт 404, эта строка молча
      # переживала каждый nixos-rebuild с 23.07 (см. incident-2026-07-27-litellm-
      # internal-key-broken-reference.md).
      environment = commonEnv // { ANTHROPIC_BASE_URL = "https://iwe-llm-proxy-production.up.railway.app"; };
    };

    systemd.timers."iwe-llm-health" = {
      wantedBy    = [ "timers.target" ];
      description = "IWE LLM health probe — каждые 5 мин";
      timerConfig = {
        OnBootSec       = "1min";
        OnUnitActiveSec = "5min";
        Persistent      = true;
      };
    };

    # =========================================================
    # 11b. METHOD-CARD-REFRESH — WP-620 Ф7 (ArchGate variant A, pilot decision 08.12.2026)
    # =========================================================
    # Once a day compares every English card of the Method Library with the Russian source
    # it pins (origin.commit in the card header). Only where the source has changed does it
    # ask a model (through the platform gateway, same as iwe-llm-health) for local edits of
    # the card, applies them deterministically and publishes a draft plus an inbox entry of
    # WP-608 into DS-my-strategy through ds-publish.sh. It never writes to the library
    # repository; the draft goes to review. State ("already reported") lives in the strategy
    # repository next to the result. A failed fetch, a missing key or a failed model call
    # exits non-zero and iwe-failure-alert fires (commonUnitConfig).
    # Code: root scripts/method-card-refresh.py (+ scripts/lib/method_card_refresh.py).
    # restartIfChanged = false: activation must not run the job; the timer starts it.
    systemd.services."iwe-method-card-refresh" = {
      description = "IWE — realign English library cards with their Russian sources (WP-620 Ф7)";
      restartIfChanged = false;
      unitConfig   = commonUnitConfig;
      serviceConfig = commonServiceConfig // {
        ExecStart   = "${pythonForIWE}/bin/python3 ${iwe}/scripts/method-card-refresh.py run";
        TimeoutSec  = 3600;
        # The second EnvironmentFile carries the gateway shared secret (same file as iwe-llm-health).
        EnvironmentFile = [ "/etc/iwe/env" "-/home/tseren/.iwe/.proxy-env" ];
      };
      # ds-publish.sh and the session guard need flock (util-linux), hostname (nettools),
      # diff/cmp (diffutils), ps (procps) and file; commonPath has none of them. The first
      # live run (08.12.2026) failed at publication on the missing flock.
      path = commonPath ++ (with pkgs; [ util-linux nettools diffutils procps file ]);
      environment = commonEnv // {
        ANTHROPIC_BASE_URL = "https://iwe-llm-proxy-production.up.railway.app";
        IWE_WORKSPACE = iwe;
      };
    };

    systemd.timers."iwe-method-card-refresh" = {
      wantedBy    = [ "timers.target" ];
      description = "IWE method-card-refresh — daily 01:40 UTC (04:40 Moscow)";
      timerConfig = {
        OnCalendar         = "*-*-* 01:40:00 UTC";
        RandomizedDelaySec = "5min";
        Persistent         = true;
      };
    };

    # =========================================================
    # 12. ENGAGEMENT COLLECTOR — восстановление 2_collected (WP-463 Ф2)
    # =========================================================
    # Заменяет отключённый _dt_sync_engagement бота (aist_bot_newarchitecture,
    # закомментирован в core/scheduler.py с конца апреля 2026 после переезда на Railway).
    # Два таймера, один ExecStart (флаг различает режим):
    #   - iwe-engagement-collector: ежедневно в ночной цепочке профиля (10z, после stage-evaluator),
    #     windowed-recompute (7d/30d/90d) для всех согласившихся пользователей.
    #   - iwe-engagement-collector-full: еженедельно (вс 05:15 МСК), + флаг --full-history —
    #     пересчёт *_count_total для новых групп (2_9_agency/2_10_worldview/2_11_impact).
    #     2_6_coding/2_7_iwe исторически windowed-only — full-history их не расширяет.
    # Env vars (требуются в /etc/iwe/env): LEARNING_URL (или DATABASE_URL_ENGAGEMENT_COLLECTOR)
    # для domain_event/consent_grant + DT_PROFILER_NEON_URL для digital_twins (отдельная
    # Neon-база — та же, что у Profiler, см. profiler_subscriber.py:14).
    # activity-hub commit: см. git log DS-IT-systems/activity-hub -- activity_hub/workers/engagement_collector.py
    # see inbox/WP-463/WP-463.md, peer-session 2026-07-04-08-wp463-f2-implementation

    systemd.services."iwe-engagement-collector" = {
      description = "IWE — Engagement Collector, windowed (WP-463 Ф2, ночная цепочка 04:35 МСК)";
      after = [ "iwe-stage-evaluator.service" ];  # old 04:35 → 04:40 order, now by ordering (10z)
      unitConfig  = commonUnitConfig;
      serviceConfig = commonServiceConfig // {
        ExecStart  = "${pythonForIWE}/bin/python3 ${iwe}/DS-IT-systems/activity-hub/runner.py engagement-collector";
        WorkingDirectory = "${iwe}/DS-IT-systems/activity-hub";
        TimeoutSec = 600;
      };
      path = commonPath;
      environment = commonEnv;
    };

    # Свой таймер снят 21.11 (WP-602 И-13): старт — от ночной цепочки профиля (10z).

    systemd.services."iwe-engagement-collector-full" = {
      description = "IWE — Engagement Collector, full-history (WP-463 Ф2, воскр 05:15 МСК)";
      unitConfig  = commonUnitConfig;
      serviceConfig = commonServiceConfig // {
        ExecStart  = "${pythonForIWE}/bin/python3 ${iwe}/DS-IT-systems/activity-hub/runner.py engagement-collector --full-history";
        WorkingDirectory = "${iwe}/DS-IT-systems/activity-hub";
        TimeoutSec = 1800;  # полный recompute всех согласившихся — дороже windowed-прогона
      };
      path = commonPath;
      environment = commonEnv;
    };

    systemd.timers."iwe-engagement-collector-full" = {
      wantedBy    = [ "timers.target" ];
      description = "Engagement Collector full-history — еженед вс 05:15 МСК";
      timerConfig = {
        OnCalendar = "Sun *-*-* 05:15:00 Europe/Moscow";
        Persistent = true;
      };
    };

    # =========================================================
    # 13. PAYMENT REGISTRY SYNC — перенос с GitHub Actions (billing quota)
    # =========================================================
    # payment-registry/.github/workflows/{payment,subscription,contract}-sync.yml
    # исчерпывали месячную квоту минут GHA (3 крон-джоба каждые 10-30 мин).
    # Чистые bash+psql скрипты без ИИ/macOS-зависимостей — переносимы 1:1 на
    # always-on цех-1 (репозиторий уже клонирован в ${iwe}/payment-registry).
    # OnFailure=iwe-failure-alert уже покрывает случай «синк упал» — как
    # GHA failure-алерт в contract-sync.yml. Health-check (active-but-expired)
    # + BetterStack heartbeat contract-sync реализованы отдельным враппером,
    # т.к. GHA-версия шлёт их только при success.
    # Env vars (требуются в /etc/iwe/env): AISYSTANT_PG_URL, NEON_DIRECTUS_URL,
    # NEON_AIST_BOT_URL, NEON_SUBSCRIPTION_URL, NEON_PERSONA_URL, HEARTBEAT_URL
    # (BetterStack heartbeat contract-sync). TELEGRAM_BOT_TOKEN/CHAT_ID уже есть.

    # restartIfChanged = false on the three timer-driven sync units (WP-545 Ф28,
    # 05.11): the activation must not run a scheduled job. With the Aisystant DB
    # down since 02.11 every run fails, so any change to their definition (e.g.
    # verifiedSyncPre) made switch-to-configuration exit 4 and deploy-rs roll the
    # whole server back. The next timer tick picks up the new definition.
    systemd.services."payment-registry-sync-payment" = {
      description = "Payment Registry — incremental payment sync (10 мин)";
      restartIfChanged = false;
      unitConfig  = paymentRegistryUnitConfig;
      serviceConfig = commonServiceConfig // {
        EnvironmentFile = [ "/etc/iwe/env" lmsTunnelEnvFile ];
        ExecStartPre = verifiedSyncPre "payment-registry" "main" "payment-registry";
        ExecStart  = "${pkgs.bash}/bin/bash ${iwe}/payment-registry/scripts/incremental-sync.sh";
        TimeoutSec = 420;
      };
      path = commonPath;
      environment = commonEnv;
    };

    systemd.timers."payment-registry-sync-payment" = {
      wantedBy    = [ "timers.target" ];
      description = "Payment Registry payment sync — каждые 10 мин";
      timerConfig = {
        OnBootSec       = "2min";
        OnUnitActiveSec = "10min";
        Persistent      = true;
      };
    };

    systemd.services."payment-registry-sync-subscription" = {
      description = "Payment Registry — subscription sync (30 мин)";
      restartIfChanged = false;
      unitConfig  = paymentRegistryUnitConfig;
      serviceConfig = commonServiceConfig // {
        EnvironmentFile = [ "/etc/iwe/env" lmsTunnelEnvFile ];
        ExecStartPre = verifiedSyncPre "payment-registry" "main" "payment-registry";
        # Same lock as the nightly full run below: the script's advisory lock
        # makes the second writer fail, so the two runs wait for each other.
        ExecStart  = "${pkgs.util-linux}/bin/flock -w 300 ${subscriptionSyncLock} ${pkgs.bash}/bin/bash ${iwe}/payment-registry/scripts/sync-subscriptions.sh";
        TimeoutSec = 420;
      };
      path = commonPath;
      environment = commonEnv;
    };

    systemd.timers."payment-registry-sync-subscription" = {
      wantedBy    = [ "timers.target" ];
      description = "Payment Registry subscription sync — каждые 30 мин";
      timerConfig = {
        OnBootSec       = "3min";
        OnUnitActiveSec = "30min";
        Persistent      = true;
      };
    };

    # Nightly full subscription sync (WP-7 Ф313, 09.12). The 30-min tick only
    # re-reads the last 200 subscriptions, so a renewal of an older one (LMS
    # updates to_date in place) never reaches Neon; --full re-reads all of them.
    systemd.services."payment-registry-sync-subscription-full" = {
      description = "Payment Registry — full subscription sync (ночью)";
      restartIfChanged = false;
      unitConfig  = paymentRegistryUnitConfig;
      serviceConfig = commonServiceConfig // {
        EnvironmentFile = [ "/etc/iwe/env" lmsTunnelEnvFile ];
        ExecStartPre = verifiedSyncPre "payment-registry" "main" "payment-registry";
        ExecStart  = "${pkgs.util-linux}/bin/flock -w 300 ${subscriptionSyncLock} ${pkgs.bash}/bin/bash ${iwe}/payment-registry/scripts/sync-subscriptions.sh --full";
        TimeoutSec = 900;
      };
      path = commonPath;
      environment = commonEnv;
    };

    systemd.timers."payment-registry-sync-subscription-full" = {
      wantedBy    = [ "timers.target" ];
      description = "Payment Registry full subscription sync — каждую ночь в 03:40 МСК";
      timerConfig = {
        OnCalendar = "*-*-* 03:40:00 Europe/Moscow";
        Persistent = true;
      };
    };

    systemd.services."payment-registry-sync-contract" = {
      description = "Payment Registry — contract sync + health-check + heartbeat (15 мин)";
      restartIfChanged = false;
      unitConfig  = paymentRegistryUnitConfig;
      serviceConfig = commonServiceConfig // {
        EnvironmentFile = [ "/etc/iwe/env" lmsTunnelEnvFile ];
        ExecStartPre = verifiedSyncPre "payment-registry" "main" "payment-registry";
        ExecStart  = "${contractSyncWrapper}";
        TimeoutSec = 600;
      };
      path = commonPath;
      # BetterStack heartbeat contract-sync (monitor id 463852, session
      # 2026-06-09-07-contract-sync-heartbeat) — найден 16.07.2026 (WP-244).
      # period=30min grace=15min, восстановлено 04.09.2026 (WP-556 Ф4) синхронно
      # с возвратом тика на 15min — см. таймер ниже. Монитор 463852 в BetterStack
      # переведён на period=1800/grace=900 тем же днём через API.
      environment = commonEnv // {
        HEARTBEAT_URL = "https://uptime.betterstack.com/api/v1/heartbeat/q4B73eNRTJp13T8RvGHeaqB4";
      };
    };

    systemd.timers."payment-registry-sync-contract" = {
      wantedBy    = [ "timers.target" ];
      # 1h-тик (22.08.2026, миграция схем Neon 21.08) возвращён на штатные
      # 15min 04.09.2026 (WP-556 Ф4, живой инцидент): корневой фикс —
      # схема-квалификация + SET LOCAL search_path в sync-contracts.sh
      # (payment-registry commit 23ea851) — стоит с 21.08 и держится чисто
      # 13 дней (ноль сбоев тика с 22.08 08:00 по журналу sync-контракта);
      # подтверждения от разработчика миграции, что миграция закрыта, дождаться не успели —
      # решение принял пилот по факту стабильности, не по формальному ответу.
      description = "Payment Registry contract sync — каждые 15 мин";
      timerConfig = {
        OnBootSec       = "4min";
        OnUnitActiveSec = "15min";
        Persistent      = true;
      };
    };

    # Напоминания об окончании подписки (WP-560, решение пилота 06.12): за 7, 3
    # и 1 день (вид subscription_renewal_reminder) и после окончания (вид
    # subscription_status) через центр уведомлений. Повторы отсекает центр по
    # ключу выпуска, состояния у программы нет. Ключ отправителя на оба вида
    # выдан центром (WP-568) и лежит в /etc/iwe/env. Пробный подсчёт без
    # отправки: запустить скрипт вручную с --dry-run.
    systemd.services."payment-registry-subscription-reminders" = {
      description = "Payment Registry — напоминания об окончании подписки (ежедневно 08:00 МСК)";
      restartIfChanged = false;
      unitConfig  = commonUnitConfig;
      serviceConfig = commonServiceConfig // {
        EnvironmentFile = [ "/etc/iwe/env" ];
        ExecStartPre = verifiedSyncPre "payment-registry" "main" "payment-registry";
        ExecStart  = "${pythonForIWE}/bin/python3 ${iwe}/payment-registry/scripts/subscription-reminders.py";
        TimeoutSec = 600;
      };
      path = commonPath;
      environment = commonEnv;
    };

    systemd.timers."payment-registry-subscription-reminders" = {
      wantedBy    = [ "timers.target" ];
      description = "Напоминания об окончании подписки — 08:00 МСК";
      timerConfig = {
        OnCalendar = "*-*-* 08:00:00 Europe/Moscow";
        Persistent = true;
      };
    };

    # =========================================================
    # 14. BACKUP STRESS TEST — restore-тест бэкапа (WP-486, weekly)
    # =========================================================
    # Пир-сессия 17.07 (sessions/2026-07/2026-07-17-20-wp486-systemd-unit-timer/report.md):
    # суббота 05:00 МСК — после ночных бэкапов (03:30), до ручной активности пилота,
    # не пересекается с engagement-collector-full (воскресенье 05:15, TimeoutSec 1800).
    # Отчёты пишутся в DS-ecosystem-development (репозиторий уже в pullScript — путь доступен).
    # PG fallback скрипта (pg_dump) закрывает commonPath — pythonForIWE/postgresql уже там.

    systemd.services."iwe-backup-stress-test" = {
      description = "IWE — restore-тест бэкапа Neon-БД (weekly, Сб 05:00)";
      unitConfig   = commonUnitConfig;
      serviceConfig = commonServiceConfig // {
        ExecStart  = "${pkgs.bash}/bin/bash ${iwe}/scripts/backup-stress-test.sh";
        TimeoutSec = 3600;
        # Heartbeat против silent-skip (WP-7 Ф-Backup-Resilience-Audit, находка 2):
        # OnFailure=iwe-failure-alert@ (commonUnitConfig) уже ловит краш/FAIL самого
        # теста (скрипт делает exit 1 при FAIL>0) — но не ловит случай "таймер вообще
        # не сработал" (систем выключена/таймер отключён в момент тика). ExecStartPost
        # выполняется ТОЛЬКО при exit 0 основного скрипта — значит при FAIL пинг не
        # уйдёт, что и нужно: сигнал "провалился" уже есть отдельно, этот пинг —
        # только "тест реально запускался и прошёл". Требует ручного шага пилота:
        # создать heartbeat-монитор в BetterStack (UI, 2 мин) и положить его
        # ping-URL в /etc/monitoring/backup-heartbeat-url-stresstest (не в git).
        # Файла нет → скрипт тихо пропускает пинг, юнит не падает.
        ExecStartPost = pkgs.writeShellScript "backup-stress-test-heartbeat-ping" ''
          url_file="/etc/monitoring/backup-heartbeat-url-stresstest"
          if [ ! -f "$url_file" ]; then
            echo "Stress-test heartbeat: $url_file не найден, пропускаю" >&2
            exit 0
          fi
          url=$(tr -d '[:space:]' < "$url_file")
          if [ -z "$url" ]; then
            echo "Stress-test heartbeat: пустой URL, пропускаю" >&2
            exit 0
          fi
          ${pkgs.curl}/bin/curl \
            --silent --show-error \
            --max-time 10 --retry 3 --retry-delay 5 \
            "$url" > /dev/null \
            && echo "Stress-test heartbeat OK" \
            || echo "Stress-test heartbeat FAIL (не критично)" >&2
        '';
      };
      path = commonPath;
      environment = commonEnv;
    };

    systemd.timers."iwe-backup-stress-test" = {
      wantedBy    = [ "timers.target" ];
      description = "IWE backup stress-test — Сб 05:00 МСК";
      timerConfig = {
        OnCalendar = "Sat *-*-* 05:00:00 Europe/Moscow";
        Persistent = true;
      };
    };

    # НЕ МИГРИРОВАНО: com.exocortex.pomodoro-alert
    # =========================================================
    # pomodoro-alert.py использует macOS Notification Center / osascript.
    # Остаётся на Mac. Серверная альтернатива — Telegram-алерт (Ф5).

    # =========================================================
    # WP-455 Ф11 — OTS Bitcoin-анкоринг hash-chain (2026-07-27)
    # =========================================================
    # Ввод в эксплуатацию регулярного якорения tip'ов domain_event hash-chain
    # через OpenTimestamps. Дизайн: DS-my-strategy/inbox/WP-455/F11-anchoring-rollout-design.md.
    # Go пилота получен 22.07; хост-независимая часть (миграции 295/296,
    # ots-anchor.py/ots-upgrade.py) применена в тот же день.
    #
    # Референсные .service/.timer файлы лежат в DS-my-strategy/scripts/systemd/
    # (написаны для обычного Linux с `cp` в /etc/systemd/system) — на NixOS этот
    # путь read-only, поэтому единицы объявлены здесь декларативно; файлы в
    # DS-my-strategy остаются как переносимая документация дизайна, не как то,
    # что реально устанавливается на tsekh-1.
    #
    # Секрет LEARNING_OTS_WRITER (узкая роль ots_anchor_writer — INSERT + column-scoped
    # UPDATE(ots_file, verified_at) на public.ots_anchors, см. миграция 296) добавлен
    # в общий /etc/iwe/env (не в отдельный файл — тот же паттерн, что у всех
    # остальных джоб в этом модуле) вручную 27.07.
    #
    # NixOS-специфичный фикс: python-bitcoinlib (зависимость otsclient) грузит
    # libssl/libcrypto через ctypes.util.find_library(), который на NixOS ничего
    # не находит (нет глобального ldconfig-кэша) — без LD_PRELOAD падает
    # AttributeError на BN_add. Путь ниже — openssl-3.4.3, часть closure
    # /run/current-system на момент реализации (не будет собран GC, пока жива эта
    # генерация); при апгрейде openssl в конфиге — перепроверить путь.
    #
    # opentimestamps-client не упакован в nixpkgs — установлен user-space venv
    # (~/.local/venvs/wp455-ots, `python3 -m venv` + `pip install opentimestamps-client`),
    # бинарник симлинкнут в ~/.local/bin/ots. `path` ниже добавляет ~/.local/bin
    # в PATH джобы, чтобы `shutil.which("ots")` внутри ots-anchor.py его нашёл.

    systemd.services."wp455-ots-anchor" = {
      description = "WP-455 OTS Anchor — daily Bitcoin anchoring of domain_event hash-chain tips";
      unitConfig   = commonUnitConfig;
      serviceConfig = commonServiceConfig // {
        ExecStart        = "${pkgs.bash}/bin/bash ${iwe}/DS-my-strategy/scripts/wp455-ots-anchor.sh";
        WorkingDirectory = "${iwe}/DS-my-strategy/scripts";
        TimeoutSec       = 300;
      };
      path        = wp455OtsPath;
      environment = wp455OtsEnv;
    };

    systemd.timers."wp455-ots-anchor" = {
      wantedBy    = [ "timers.target" ];
      description = "WP-455 OTS Anchor — ежедн 03:00 UTC";
      timerConfig = {
        OnCalendar = "*-*-* 03:00:00 UTC";
        Persistent = true;
      };
    };

    systemd.services."wp455-ots-upgrade" = {
      description = "WP-455 OTS Upgrade — verify Bitcoin confirmations every 4h";
      unitConfig   = commonUnitConfig;
      serviceConfig = commonServiceConfig // {
        ExecStart        = "${pkgs.bash}/bin/bash ${iwe}/DS-my-strategy/scripts/wp455-ots-upgrade.sh";
        WorkingDirectory = "${iwe}/DS-my-strategy/scripts";
        TimeoutSec       = 300;
      };
      path        = wp455OtsPath;
      environment = wp455OtsEnv;
    };

    systemd.timers."wp455-ots-upgrade" = {
      wantedBy    = [ "timers.target" ];
      description = "WP-455 OTS Upgrade — каждые 4ч (:15, смещено от anchor)";
      timerConfig = {
        OnCalendar = "*-*-* 00/4:15:00 UTC";
        Persistent = true;
      };
    };

    systemd.services."wp455-ots-watchdog" = {
      description = "WP-455 OTS Watchdog — dead-man's switch for anchoring (F12)";
      unitConfig   = commonUnitConfig;
      serviceConfig = commonServiceConfig // {
        ExecStart        = "${pkgs.bash}/bin/bash ${iwe}/DS-my-strategy/scripts/wp455-ots-watchdog.sh";
        WorkingDirectory = "${iwe}/DS-my-strategy/scripts";
        TimeoutSec       = 60;
      };
      path        = commonPath;
      environment = commonEnv;
    };

    systemd.timers."wp455-ots-watchdog" = {
      wantedBy    = [ "timers.target" ];
      description = "WP-455 OTS Watchdog — ежечасно";
      timerConfig = {
        OnCalendar = "*-*-* *:00:00 UTC";
        Persistent = true;
      };
    };

    # Notification Center availability canary (WP-568 F19 E0, DRR-f16:56): polls the
    # program's /health on Railway every 5 minutes and reports to the service centre
    # through notification-center-bridge.sh (source class state 5m).
    systemd.services."iwe-notification-center-canary" = {
      description = "WP-568 Notification Center canary — /health of the Railway program";
      unitConfig   = commonUnitConfig;
      serviceConfig = commonServiceConfig // {
        ExecStart        = "${pkgs.bash}/bin/bash ${iwe}/DS-my-strategy/scripts/notification-center-canary.sh";
        WorkingDirectory = "${iwe}/DS-my-strategy/scripts";
        TimeoutSec       = 60;
        SuccessExitStatus = "1";
      };
      path        = commonPath;
      environment = commonEnv;
    };

    systemd.timers."iwe-notification-center-canary" = {
      wantedBy    = [ "timers.target" ];
      description = "WP-568 Notification Center canary — каждые 5 минут";
      timerConfig = {
        OnCalendar = "*:0/5";
        Persistent = false;
      };
    };

    # Better Stack relay (WP-581 F41): reads the states of the Aisystant Open monitors
    # and reports them to the service centre (source class state 15m). Until the source
    # is listed in notification-center-sources.conf the bridge sends nothing, so the
    # run only prints the states to the journal.
    systemd.services."iwe-better-stack-relay" = {
      description = "WP-581 Better Stack relay — monitor states to the Notification Center";
      unitConfig   = commonUnitConfig;
      serviceConfig = commonServiceConfig // {
        ExecStart        = "${pythonForIWE}/bin/python3 ${iwe}/DS-my-strategy/scripts/better-stack-relay.py";
        WorkingDirectory = "${iwe}/DS-my-strategy/scripts";
        # BETTERSTACK_API_TOKEN is in the second file, the one iwe-day-open reads.
        EnvironmentFile  = [ "/etc/iwe/env" "-/home/tseren/.config/iwe-governance.env" ];
        TimeoutSec       = 300;
        SuccessExitStatus = "1";
      };
      path        = commonPath;
      environment = commonEnv;
    };

    systemd.timers."iwe-better-stack-relay" = {
      wantedBy    = [ "timers.target" ];
      description = "WP-581 Better Stack relay — каждые 15 минут";
      timerConfig = {
        OnCalendar = "*:7/15";
        Persistent = false;
      };
    };

    # =========================================================
    # 15. PREFETCH KNOWLEDGE SNAPSHOT — универсальные руководства для рендера (WP-149 B2)
    # =========================================================
    # Package 6 (audit-2026-07-30-yellow-verdict-fixes.md, checks/2026-07-31.md,
    # провенанс «база знаний: отсутствует / неожиданно»): таймер собирал снимок
    # только на Mac (com.iwe.prefetch-knowledge-snapshot, 04:30 локально) — ночной
    # рендер идёт на tsekh-1 и никогда его не видел, снимок физически не доезжал.
    # Запускается ДО ночного рендера (iwe-render-pilot-guides-daily, 02:45
    # Europe/Nicosia с 25.11.2026, раньше 02:00) — тот же часовой пояс, запас 75 мин.
    # Приватность (B7.3, см. докстринг prefetch-knowledge-snapshot.py): запросы к
    # knowledge-mcp анонимные, PII/owner не передаётся — тот же контракт, что на Mac.

    systemd.services."iwe-prefetch-knowledge-snapshot" = {
      description = "IWE — снимок универсальных руководств для рендера (WP-149 B2)";
      unitConfig   = commonUnitConfig;
      serviceConfig = commonServiceConfig // {
        ExecStart  = "${prefetchKnowledgeSnapshotWrapper}";
        # Worst-case скрипта (cold-context review 31.07, В3): _trim_result верифицирует
        # ссылку у всех RESULTS_LIMIT=10 кандидатов (до 15s HEAD + 15s GET-fallback
        # каждый) + search с ретраем 40-80s — до ~6.5 мин на программу × 3 программы.
        # 1500s покрывает это и укладывается в окно 01:30→02:45 до рендера; убитый
        # по таймауту юнит НЕ пишет файл (запись в конце main) → «отсутствует» + алерт.
        TimeoutSec = 1500;
      };
      path = commonPath;
      environment = commonEnv;
    };

    systemd.timers."iwe-prefetch-knowledge-snapshot" = {
      wantedBy    = [ "timers.target" ];
      description = "IWE prefetch-knowledge-snapshot — ежедн 01:30 Europe/Nicosia (до рендера 02:45)";
      timerConfig = {
        OnCalendar = "*-*-* 01:30:00 Europe/Nicosia";
        Persistent = true;
      };
    };

    # =========================================================
    # NOTIFICATION CENTER COUNTER — WP-568 Ф3
    # =========================================================
    # Стоячий счётчик неразобранных алертов в закреплённом Telegram-сообщении
    # (пир-сессия 2026-09-16-06-wp568-standing-counter, Claude+Kimi). Timer
    # 60s, oneshot — тот же паттерн, что все остальные джобы этого файла
    # (проверили прецедент: ни одного демона с Restart=always здесь нет).
    #
    # НЕ commonUnitConfig: этот сервис тикает чаще любого другого в файле
    # (60s против минимум 20 мин у iwe-tsekh1-sync), а общий
    # iwe-failure-alert@ не дедуплицирует — тот же класс флуда, ради
    # которого iwe-tsekh1-sync уже отказался от commonUnitConfig (см. выше).
    # Свой OnFailure с дедупом (notify_escalation_update, тот же примитив,
    # что уже в проде в sync-extensions-auto.sh).
    #
    # Недоступность самой Grafana НЕ считается сбоем этого сервиса — счётчик
    # тогда показывает явный деградированный статус в самом закреплённом
    # сообщении (решение пилота, escalation-00.md той же сессии) и завершается
    # exit 0. OnFailure здесь — только на случай, если сломался сам скрипт.
    systemd.services."iwe-notification-center-counter" = {
      description = "IWE — Центр уведомлений: счётчик неразобранных (60s)";
      unitConfig = {
        OnFailure = "iwe-notification-center-counter-alert.service";
      };
      serviceConfig = commonServiceConfig // {
        ExecStart = "${pkgs.bash}/bin/bash ${iwe}/DS-my-strategy/scripts/notification-center-counter.sh";
        TimeoutStartSec = 45;
      };
      path = commonPath;
      environment = commonEnv;
    };

    systemd.timers."iwe-notification-center-counter" = {
      wantedBy    = [ "timers.target" ];
      description = "IWE Notification Center counter — каждые 60s";
      timerConfig = {
        OnBootSec       = "1min";
        OnUnitActiveSec = "60s";
        # Пропущенный тик при простое сервера не нужно нагонять — счётчик
        # заботится только о ТЕКУЩЕМ состоянии, не об истории тиков.
        Persistent      = false;
      };
    };

    systemd.services."iwe-notification-center-counter-alert" = {
      description = "IWE — TG-алерт при сбое счётчика Центра уведомлений (с дедупом)";
      serviceConfig = commonServiceConfig // {
        ExecStart = "${pkgs.bash}/bin/bash ${iwe}/DS-my-strategy/scripts/notification-center-counter-alert.sh";
      };
      path = commonPath;
      environment = commonEnv;
    };

    # WP-467 Ф5: один последовательный цикл исключает перекрытие адаптера и
    # сверки. Код 2 при расхождении идёт в общий админский OnFailure.
    systemd.services."wp467-entitlements-cycle" = {
      description = "WP-467 — адаптер и сверка проекции прав";
      restartIfChanged = false;
      unitConfig = commonUnitConfig;
      serviceConfig = commonServiceConfig // {
        ExecStartPre = verifiedSyncPre "DS-my-strategy" "main" "DS-my-strategy";
        ExecStart = "${wp467Cycle}";
        TimeoutStartSec = 900;
      };
      path = commonPath;
      environment = commonEnv;
    };

    systemd.timers."wp467-entitlements-cycle" = {
      wantedBy = [ "timers.target" ];
      description = "WP-467 — обновление и сверка прав каждые 15 минут";
      timerConfig = {
        OnCalendar = "*-*-* *:00,15,30,45:00 Europe/Moscow";
        Persistent = true;
      };
    };

  };
}
