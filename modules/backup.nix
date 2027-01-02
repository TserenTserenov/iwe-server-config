# SPDX-License-Identifier: Apache-2.0
#
# modules/backup.nix — декларативные резервные копии через restic → B2.
#
# Два задания:
#   neon-dbs  — pg_dump ЛЮБЫХ PostgreSQL-серверов из списка URL (не только Neon,
#               несмотря на название файла/задания — см. ниже)
#   local     — /home/tseren + /etc/restic (сами конфиги секретов)
#
# Секреты (создаются вручную на сервере, не в git):
#   /etc/restic/password          — пароль шифрования restic (одна строка)
#   /etc/restic/b2-env            — B2_ACCOUNT_ID=xxx / B2_ACCOUNT_KEY=xxx
#   /etc/restic/neon-connections  — одна строка = один PostgreSQL URL
#
# Формат neon-connections:
#   # комментарии игнорируются
#   postgresql://user:pass@ep-xxx.neon.tech/dbname?sslmode=require
#
# WP-7 Ф-Backup-Resilience-Audit (27.07): дамп-скрипт не привязан к хосту neon.tech —
# читает любой postgresql:// URL построчно. Переиспользовано для Railway Postgres
# bot_data (peaceful-vision, публичный TCP-прокси *.proxy.rlwy.net — *.railway.internal
# с этого сервера недостижим). SC4 стресс-теста (drift-проверка полноты) написан под
# regex `neon.tech/` и Railway-запись не учитывает — покрытие Railway проверяется только
# общим fail_count/heartbeat, не отдельной строкой в отчёте SC4.
#
# WP-554 (15.12.2026): из дампа исключены ДАННЫЕ трёх таблиц индекса личной базы знаний
# (knowledge.documents с векторами, knowledge.file_index_status, knowledge.reindex_jobs);
# структура таблиц в дампе остаётся. Причина: это производные данные, источник — GitHub
# человека, индекс строится заново (reindex). Человек вправе удалить свои данные сразу и
# везде, а из цельной выгрузки точечно строки не убрать; пока такие таблицы лежали в
# выгрузках, удалённое хранилось в копиях до 12 месяцев (правила restic-prune ниже).
# Цена: после восстановления из копии индекс пуст, нужна переиндексация источников.
# Таблица user_sources (имена подключённых репозиториев, без содержимого) остаётся в
# дампе: по ней при восстановлении понятно, что переиндексировать.
# Паттерн без совпадений в других базах pg_dump не считает ошибкой.
#
# Связь: WP-138 Ф2, WP-7 Ф-Backup-Resilience-Audit, WP-554.

{ config, lib, pkgs, ... }:

let
  cfg = config.tsekh.backup;

  # Скрипт дампа всех БД из файла с URL
  pgDumpScript = pkgs.writeShellScript "restic-neon-dump" ''
    set -uo pipefail
    mkdir -p /tmp/restic-neon
    echo "Начало дампа Neon БД $(date -Is)"
    fail_count=0
    ok_count=0

    # WP-602 F18 (26.12.2026): on 25-26.12 three runs in a row each lost one random DB
    # (persona, learning, metabase) within a second of connecting. The full error, "invalid
    # server parameter", comes from PgBouncer, see the pooler host below.
    # Without a retry such a DB stays without a fresh copy until the next night.
    max_attempts=3

    # For a malformed URL libpq quotes the password or a piece of it in its error, in the
    # credentials as well as in ?password=. So the error is shown only for this shape:
    # percent-encoded credentials (no %00), a single "@", a DB path, known parameters without secrets.
    credentials='([A-Za-z0-9._~!$&*+,;=:-]|%(0[1-9A-Fa-f]|[1-9A-Fa-f][0-9A-Fa-f]))*'
    parameters='((sslmode|channel_binding|options|connect_timeout|application_name)=[^&@]*(&|$))*'
    safe_url="^postgres(ql)?://$credentials@[^@?/]*/[^@?]*(\\?$parameters)?\$"

    dump_db() {
      ${pkgs.postgresql_17}/bin/pg_dump \
        --format=custom \
        --compress=0 \
        --no-password \
        --exclude-table-data='knowledge.documents' \
        --exclude-table-data='knowledge.file_index_status' \
        --exclude-table-data='knowledge.reindex_jobs' \
        "$1" \
        > /tmp/restic-neon/"$2".dump 2>/tmp/restic-neon/"$2".err
    }

    print_dump_error() {
      if [[ "$1" =~ $safe_url ]]; then
        sed -E 's#://[^[:space:]]*@#://***@#g; s/^/    /' /tmp/restic-neon/"$2".err
      else
        echo "    строка подключения необычного вида, текст ошибки скрыт: в нём может быть пароль"
      fi
    }

    line_number=0
    while IFS= read -r url; do
      line_number=$((line_number+1))
      # пропускаем пустые строки и комментарии
      [[ -z "$url" || "$url" =~ ^[[:space:]]*# ]] && continue

      # имя БД — последний сегмент пути до символа '?'
      dbname=$(echo "$url" | sed 's/.*\///' | sed 's/?.*//')
      # Cut out of a malformed URL, the name can be a piece of the password.
      label="$dbname"
      [[ "$url" =~ $safe_url ]] || label="строка $line_number списка баз"
      echo "  Дамп: $label"
      # Neon's "-pooler" host is PgBouncer; the same host without the suffix is the database itself.
      direct_url=$(printf '%s\n' "$url" | sed -E 's#^([^@]*@[^/?@]*)-pooler\.#\1.#')
      [ "$direct_url" = "$url" ] || echo "  Адрес посредника заменён на прямой: $label"
      url="$direct_url"
      attempt=1
      until dump_db "$url" "$dbname"; do
        # The whole error goes to the journal: its last line alone ("Query was: ...")
        # does not name the cause.
        echo "  Сбой: $label, попытка $attempt из $max_attempts:" >&2
        print_dump_error "$url" "$dbname" >&2
        if [ "$attempt" -ge "$max_attempts" ]; then
          echo "  ОШИБКА: $label — копия не снята, попыток: $attempt" >&2
          # A truncated dump in the snapshot would pass for a valid copy.
          rm -f /tmp/restic-neon/"$dbname".dump
          fail_count=$((fail_count+1))
          continue 2
        fi
        sleep $((attempt * 20))
        attempt=$((attempt+1))
      done
      echo "  OK: $label (попытка $attempt)"
      ok_count=$((ok_count+1))
    done < /etc/restic/neon-connections

    echo "Дамп завершён $(date -Is): OK=$ok_count ОШИБКА=$fail_count"
    # Записываем статус для heartbeat-скрипта
    echo "$fail_count" > /tmp/restic-neon-fail-count
    # Всегда exit 0 — restic должен сохранить то, что успело задампиться
    exit 0
  '';
in
{
  options.tsekh.backup = {
    enable = lib.mkEnableOption "резервное копирование через restic → B2";

    b2Bucket = lib.mkOption {
      type = lib.types.str;
      description = "Имя B2 бакета (без префикса b2:)";
      example = "tsekh-backups";
    };

    onCalendarNeon = lib.mkOption {
      type = lib.types.str;
      default = "03:00";
      description = "Время запуска бэкапа Neon БД (systemd calendar, Helsinki UTC+3)";
    };

    onCalendarLocal = lib.mkOption {
      type = lib.types.str;
      default = "03:30";
      description = "Время запуска локального бэкапа";
    };

    backupHeartbeatUrlFile = lib.mkOption {
      type    = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        Путь к файлу с URL backup-heartbeat для Better Stack (одна строка).
        null = не пинговать. Пинг отправляется только после успешного бэкапа БД.
        Файл создать вручную: echo "https://uptime.betterstack.com/api/v1/heartbeat/XXX" > /etc/monitoring/backup-heartbeat-url
      '';
      example = "/etc/monitoring/backup-heartbeat-url";
    };
  };

  config = lib.mkIf cfg.enable {
    # postgresql_17 — Neon сервер v17, pg_dump требует версию >= сервера
    environment.systemPackages = with pkgs; [ restic postgresql_17 ];

    # ===== Neon БД → B2 =====
    #
    # pruneOpts НЕ задаём здесь: upstream-модуль services.restic.backups встраивает
    # "forget --prune" в тот же oneshot-юнит, что и "backup", без "-"-префикса на первой
    # команде — падение backup (например, исчерпан storage cap на B2) блокирует и prune,
    # а значит старые копии никогда не чистятся, даже когда сама причина сбоя устранена.
    # Найдено и задокументировано: DS-my-strategy/sessions/2026-07/2026-07-15-06-betterstack-ssh-tsekh1-hang/.
    # Очистка вынесена в независимый юнит restic-prune-<name> ниже — не зависит от исхода backup.
    services.restic.backups.neon-dbs = {
      initialize = true;
      repository = "b2:${cfg.b2Bucket}:neon-dbs";
      passwordFile = "/etc/restic/password";
      environmentFile = "/etc/restic/b2-env";

      backupPrepareCommand = "${pgDumpScript}";
      paths = [ "/tmp/restic-neon" ];
      backupCleanupCommand = "rm -rf /tmp/restic-neon";

      timerConfig = {
        OnCalendar = cfg.onCalendarNeon;
        Persistent = true;
      };
    };

    # ===== Локальные файлы → B2 =====
    services.restic.backups.local-files = {
      initialize = true;
      repository = "b2:${cfg.b2Bucket}:local";
      passwordFile = "/etc/restic/password";
      environmentFile = "/etc/restic/b2-env";

      paths = [
        "/home/tseren"
        "/etc/restic"  # секреты — чтобы не потерять при переустановке
      ];

      exclude = [
        "/home/tseren/.cache"
        "*.tmp"
        "*.log"
        "node_modules"
        ".git"
        "__pycache__"
        "*.pyc"
        ".venv"
        "venv"
        "dist"
        "build"
      ];

      timerConfig = {
        OnCalendar = cfg.onCalendarLocal;
        Persistent = true;
      };
    };

    # WP-7 Ф-Backup-Resilience-Audit (27.07): у local-files, в отличие от neon-dbs,
    # не было никакого сигнала о сбое — OnFailure пустой (systemctl show подтвердил).
    # iwe-failure-alert@ уже существует и используется всеми IWE-сервисами
    # (systemd-timers.nix, TG-алерт из /etc/iwe/env) — просто подключаем его сюда,
    # не изобретаем отдельный heartbeat-монитор.
    systemd.services."restic-backups-local-files".unitConfig.OnFailure = "iwe-failure-alert@%n.service";

    # ===== Независимая очистка старых копий (не зависит от успеха backup) =====
    systemd.services."restic-prune-neon-dbs" = {
      description = "restic forget --prune для neon-dbs (независимо от backup)";
      unitConfig.OnFailure = "iwe-failure-alert@%n.service";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      environment = {
        RESTIC_CACHE_DIR = "/var/cache/restic-backups-neon-dbs";
        RESTIC_PASSWORD_FILE = "/etc/restic/password";
        RESTIC_REPOSITORY = "b2:${cfg.b2Bucket}:neon-dbs";
      };
      serviceConfig = {
        Type = "oneshot";
        EnvironmentFile = "/etc/restic/b2-env";
        CacheDirectory = "restic-backups-neon-dbs";
        CacheDirectoryMode = "0700";
        PrivateTmp = true;
        ExecStart = "${pkgs.restic}/bin/restic forget --prune --keep-daily 7 --keep-weekly 4 --keep-monthly 12";
      };
    };

    systemd.services."restic-prune-local-files" = {
      description = "restic forget --prune для local-files (независимо от backup)";
      unitConfig.OnFailure = "iwe-failure-alert@%n.service";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      environment = {
        RESTIC_CACHE_DIR = "/var/cache/restic-backups-local-files";
        RESTIC_PASSWORD_FILE = "/etc/restic/password";
        RESTIC_REPOSITORY = "b2:${cfg.b2Bucket}:local";
      };
      serviceConfig = {
        Type = "oneshot";
        EnvironmentFile = "/etc/restic/b2-env";
        CacheDirectory = "restic-backups-local-files";
        CacheDirectoryMode = "0700";
        PrivateTmp = true;
        ExecStart = "${pkgs.restic}/bin/restic forget --prune --keep-daily 7 --keep-weekly 4 --keep-monthly 3";
      };
    };

    # WP-627 (pilot decision 14.12.2026): prunes run on UTC like their backups (01:00 / 01:30 UTC).
    # On machine-local time a summer prune started 15 min after the local-files backup, whose
    # longest run was 13.3 min; prune takes an exclusive repository lock and would fail.
    # Winter times are unchanged (02:30 UTC = 04:30 EET).
    systemd.timers."restic-prune-neon-dbs" = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "*-*-* 02:30:00 UTC";
        Persistent = true;
      };
    };

    systemd.timers."restic-prune-local-files" = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "*-*-* 02:45:00 UTC";
        Persistent = true;
      };
    };

    # Backup heartbeat — пинг после успешного бэкапа Neon БД.
    # ExecStartPost выполняется только если основной ExecStart (restic backup) завершился успешно.
    # Решает проблему: uptime-монитор (каждые 5 мин) ≠ backup-монитор (раз в сутки).
    systemd.services."restic-backups-neon-dbs" = lib.mkIf (cfg.backupHeartbeatUrlFile != null) {
      # WP-545 Ф29 (18.11): neon-dbs had no failure signal. A rotated Railway password
      # kept one DB out of the backup for 16 days (03.11-18.11) while the unit stayed
      # green; the check below now fails the unit on any DB error, which alerts here.
      unitConfig.OnFailure = "iwe-failure-alert@%n.service";
      serviceConfig.ExecStartPost = pkgs.writeShellScript "backup-heartbeat-ping" ''
        # Проверяем статус pg_dump: пинговать только если ВСЕ БД задампились успешно
        fail_count_file="/tmp/restic-neon-fail-count"
        if [ -f "$fail_count_file" ]; then
          fail_count=$(cat "$fail_count_file" | tr -d '[:space:]')
          if [ "$fail_count" != "0" ]; then
            # Snapshot of the DBs that did dump is already saved by ExecStart;
            # failing here only raises the alert (OnFailure) and skips the ping.
            echo "Backup heartbeat: пропускаю — ''${fail_count} БД с ошибками, помечаю задание как сбой" >&2
            exit 1
          fi
        else
          echo "Backup heartbeat: файл статуса не найден, помечаю задание как сбой" >&2
          exit 1
        fi

        # WP-545 F29 (19.11): a missing URL, an HTTP error or a network failure used to
        # print "OK"/"не критично" and exit 0, so a lost signal was invisible. Every
        # case below fails the unit; the snapshot is already saved by ExecStart.
        url_file="${cfg.backupHeartbeatUrlFile}"
        if [ ! -f "$url_file" ]; then
          echo "Backup heartbeat: снимок сохранён, но файл $url_file не найден — сигнал не отправлен" >&2
          exit 1
        fi
        url=$(tr -d '[:space:]' < "$url_file")
        if [ -z "$url" ]; then
          echo "Backup heartbeat: снимок сохранён, но адрес сигнала пуст — сигнал не отправлен" >&2
          exit 1
        fi
        # WP-545 F29 (20.11): `curl --fail` rejects only HTTP >= 400, so a 3xx answer
        # passed as "accepted" although Better Stack does not count a redirected
        # ping. Only an explicit 2xx status counts; the code is printed either way.
        # --retry still covers timeouts and 408/429/5xx without --fail.
        if ! http_code=$(${pkgs.curl}/bin/curl \
          --silent --show-error \
          --max-time 10 --retry 3 --retry-delay 5 \
          --output /dev/null --write-out '%{http_code}' \
          "$url"); then
          echo "Backup heartbeat: снимок сохранён, но сигнал не доставлен (сетевая ошибка, HTTP ''${http_code:-нет})" >&2
          exit 1
        fi
        case "$http_code" in
          2??) ;;
          *)
            echo "Backup heartbeat: снимок сохранён, но Better Stack ответил HTTP ''${http_code} вместо 2xx — сигнал не засчитан" >&2
            exit 1
            ;;
        esac
        echo "Backup heartbeat OK (все БД в норме, Better Stack принял сигнал, HTTP ''${http_code})"
      '';
    };

    # Директория для секретов (права только root)
    systemd.tmpfiles.rules = [
      "d /etc/restic 0700 root root -"
    ];
  };
}
