# SPDX-License-Identifier: Apache-2.0
#
# modules/iwe-extensions-sync.nix — копирование IWE extensions/scripts/skills/memory
# на сервер при каждом nixos-rebuild.
#
# Контекст: ~/IWE/.claude/, ~/IWE/extensions/, ~/IWE/scripts/ на Mac хранятся
# как локальные файлы (не в git как отдельный repo). Чтобы tsekh-1 мог запускать
# полный Day Open / extractor / scout — эти файлы должны быть на сервере.
#
# Решение: положить файлы в `server-extensions/` этого репо, при nixos-rebuild
# они копируются в ~/IWE и ~/.claude. Источник истины — Mac пользователя,
# обновление через `bash scripts/sync-extensions.sh` + git push (см. README).
#
# Связь: WP-138 follow-up (29 апр), системное решение тех-долга после ручного rsync.

{ config, lib, pkgs, ... }:

let
  cfg = config.tsekh.extensions;
  src = ../server-extensions;
  # `or "unknown"` only fires when the attribute is ABSENT — this build's
  # flake evaluates configurationRevision to an explicit `null`, which `or`
  # doesn't catch (Nix coerces null to a string and fails at eval time, not
  # a runtime default). Found by nixos-rebuild eval failing outright before
  # any deploy happened (peer-session 2026-08-21-01-delivery-version-handshake).
  configRevision =
    if (config.system.configurationRevision or null) != null
    then config.system.configurationRevision
    else "unknown";
in
{
  options.tsekh.extensions = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Включить синхронизацию IWE extensions/scripts/skills/memory.";
    };
    user = lib.mkOption {
      type = lib.types.str;
      default = "tseren";
      description = "Пользователь-владелец синхронизируемых файлов.";
    };
  };

  config = lib.mkIf cfg.enable {
    # systemd-tmpfiles создаёт нужные директории до activation
    systemd.tmpfiles.rules = [
      "d /home/${cfg.user}/IWE/.claude 0755 ${cfg.user} users -"
      "d /home/${cfg.user}/IWE/.claude/skills 0755 ${cfg.user} users -"
      "d /home/${cfg.user}/IWE/.claude/hooks 0755 ${cfg.user} users -"
      "d /home/${cfg.user}/IWE/.claude/scripts 0755 ${cfg.user} users -"
      "d /home/${cfg.user}/IWE/.claude/lib 0755 ${cfg.user} users -"
      "d /home/${cfg.user}/IWE/.claude/rules 0755 ${cfg.user} users -"
      "d /home/${cfg.user}/IWE/.claude/rules-lazy 0755 ${cfg.user} users -"
      "d /home/${cfg.user}/IWE/.claude/agents 0755 ${cfg.user} users -"
      "d /home/${cfg.user}/IWE/.claude/detectors 0755 ${cfg.user} users -"
      "d /home/${cfg.user}/IWE/.claude/bin 0755 ${cfg.user} users -"
      "d /home/${cfg.user}/IWE/.claude/config 0755 ${cfg.user} users -"
      "d /home/${cfg.user}/IWE/extensions 0755 ${cfg.user} users -"
      "d /home/${cfg.user}/IWE/scripts 0755 ${cfg.user} users -"
      "d /home/${cfg.user}/.claude/projects/-home-${cfg.user}-IWE/memory 0755 ${cfg.user} users -"
    ];

    # Activation script: копирование файлов из nix store в /home/tseren/IWE
    # rsync с --delete: removed-files тоже удаляются (декларативное состояние).
    system.activationScripts.iweExtensionsSync = {
      deps = [ "users" "groups" ];
      text = ''
        echo "[iwe-ext-sync] копирую IWE extensions из nix store..."

        # Root instructions and the source needed to verify the AGENTS projection.
        for instruction in CLAUDE.md AGENTS.md AGENTS-agent-blocks.md; do
          if [ -f ${src}/$instruction ]; then
            ${pkgs.coreutils}/bin/cp ${src}/$instruction /home/${cfg.user}/IWE/$instruction
            chown ${cfg.user}:users /home/${cfg.user}/IWE/$instruction
          fi
        done

        # --checksum (WP-530 Ф81, найдено холодной проверкой 02.10): файлы nix store имеют время 1970-01-01, а быстрая проверка rsync -a сравнивает
        # только размер и время, поэтому правка той же длины (например, 8 на 9 в одном знаке) до сервера молча НЕ доходила; сравнение по содержимому
        # читает файлы с обеих сторон (на этих каталогах это секунды) и доставляет любую правку.
        # --chown: the owner is set at delivery (rsync applies it to skipped files too),
        # so no recursive chown walks live directories afterwards (WP-7, 10.12.2026:
        # a temp file vanishing under `chown -R ~/IWE/.claude` rolled a deploy back).
        ${pkgs.rsync}/bin/rsync -a --checksum --delete --chown=${cfg.user}:users \
          ${src}/scripts/ \
          /home/${cfg.user}/IWE/scripts/

        ${pkgs.rsync}/bin/rsync -a --checksum --delete --chown=${cfg.user}:users \
          ${src}/extensions/ \
          /home/${cfg.user}/IWE/extensions/

        # Все скиллы целиком (был только day-open — audit-installation и др. отсутствовали)
        ${pkgs.rsync}/bin/rsync -a --checksum --delete --chown=${cfg.user}:users \
          ${src}/claude-skills/ \
          /home/${cfg.user}/IWE/.claude/skills/

        ${pkgs.rsync}/bin/rsync -a --checksum --delete --chown=${cfg.user}:users \
          ${src}/claude-hooks/ \
          /home/${cfg.user}/IWE/.claude/hooks/

        ${pkgs.rsync}/bin/rsync -a --checksum --delete --chown=${cfg.user}:users \
          ${src}/claude-scripts/ \
          /home/${cfg.user}/IWE/.claude/scripts/

        # WP-7 Ф-Backup-Resilience-Audit (27.07): check-dirty-repos.sh source'ит эту
        # библиотеку — раньше .claude/lib/ вообще не входил в синхронизацию.
        ${pkgs.rsync}/bin/rsync -a --checksum --delete --chown=${cfg.user}:users \
          ${src}/claude-lib/ \
          /home/${cfg.user}/IWE/.claude/lib/

        # WP-7 F130 (15.10.2026, пир-сессия 2026-10-15-39-wp7-open-phases): эта
        # пара отсутствовала с самого начала модуля — корневой CLAUDE.md
        # безусловно ссылается на .claude/rules/{formatting,distinctions}.md и
        # .claude/rules-lazy/*.md, но ни один из них сюда не доставлялся.
        ${pkgs.rsync}/bin/rsync -a --checksum --delete --chown=${cfg.user}:users \
          ${src}/claude-rules/ \
          /home/${cfg.user}/IWE/.claude/rules/

        ${pkgs.rsync}/bin/rsync -a --checksum --delete --chown=${cfg.user}:users \
          ${src}/claude-rules-lazy/ \
          /home/${cfg.user}/IWE/.claude/rules-lazy/

        # WP-5 Ф69 (03.11.2026): subagent definitions (.claude/agents) were never
        # delivered; the server kept a 17.09 copy of wp-sync-actualizer.md.
        # Guarded: older server-extensions snapshots have no claude-agents/ yet.
        if [ -d ${src}/claude-agents ]; then
          ${pkgs.rsync}/bin/rsync -a --checksum --delete --chown=${cfg.user}:users \
            ${src}/claude-agents/ \
            /home/${cfg.user}/IWE/.claude/agents/
        fi

        # WP-592 F12 (13.12.2026): detectors called by the Stop hooks were never
        # delivered; the server kept a 17.09 copy without the permission-request
        # detector, so AR.002 never fired on tsekh-1. Guarded like claude-agents.
        if [ -d ${src}/claude-detectors ]; then
          ${pkgs.rsync}/bin/rsync -a --checksum --delete --chown=${cfg.user}:users \
            ${src}/claude-detectors/ \
            /home/${cfg.user}/IWE/.claude/detectors/
        fi

        # WP-545 (26.12.2026): .claude/bin (guarded-rm) was never delivered; the
        # server kept a 22.10 copy that cannot find rm on NixOS, so every guarded
        # deletion was refused. Guarded like claude-agents.
        if [ -d ${src}/claude-bin ]; then
          ${pkgs.rsync}/bin/rsync -a --checksum --delete --chown=${cfg.user}:users \
            ${src}/claude-bin/ \
            /home/${cfg.user}/IWE/.claude/bin/
        fi

        # WP-545 (26.12.2026): .claude/config (detector list, guarded-rm roots) was
        # never delivered, so changes made in the source did not reach the server.
        if [ -d ${src}/claude-config ]; then
          ${pkgs.rsync}/bin/rsync -a --checksum --delete --chown=${cfg.user}:users \
            ${src}/claude-config/ \
            /home/${cfg.user}/IWE/.claude/config/
        fi

        # Claude project-key на сервере кодирует Linux-путь (-home-...), не
        # macOS-путь источника (-Users-...) — эти два префикса разные строки,
        # не взаимозаменяемые синонимы одного и того же каталога. rsync сюда
        # с macOS-стилем префикса молча создавал parallel-каталог, который
        # ни один процесс на сервере не читает (WP-484 delivery-version-handshake,
        # peer-session 2026-08-21-01, root cause: protocol-open.md/protocol-close.md
        # отставали на server 26-32 дня без единого сигнала ошибки).
        # --chmod: из nix store приходят каталоги 555 и файлы 444 (дата 1970).
        # `-a` переносит права, в том числе на сам каталог memory/ - после этого
        # в него нельзя создать новый файл (EACCES), рецидив 11.09, 21.09, 25.09,
        # 10.10, 30.10. Явные права вместо унаследованных.
        #
        # Охрана перезаписи (WP-529 Ф248, DRR-f248-sposob-kopirovaniya-kanona-v-memory,
        # условие 2): managed .md перезаписывается, только если живой файл не
        # менялся с прошлой доставки (его хэш = записи в memory-delivered.sha256).
        # Иначе это правка мимо канона: файл не трогаем, новая версия кладётся в
        # memory-canon-pending/, проверка ниже даёт статус diverged. Запись — через
        # временный файл и повторную сверку хэша перед mv (агент мог писать в файл
        # во время активации). Подшелл: голый exit оборвал бы остальные снипеты.
        (
          LIVE_MEMORY=/home/${cfg.user}/.claude/projects/-home-${cfg.user}-IWE/memory
          RUNTIME=/home/${cfg.user}/IWE/.iwe-runtime
          STATE=$RUNTIME/memory-delivered.sha256
          PENDING=$RUNTIME/memory-canon-pending
          ${pkgs.coreutils}/bin/mkdir -p "$LIVE_MEMORY" "$PENDING"
          ${pkgs.coreutils}/bin/chmod 755 "$LIVE_MEMORY"
          NEW_STATE=$(${pkgs.coreutils}/bin/mktemp)
          # Records of files absent from this delivery are kept: a generation that
          # ships fewer files must not erase what an earlier one recorded.
          if [ -f "$STATE" ]; then
            while read -r rec_sha rec_name; do
              [ -e "${src}/memory/$rec_name" ] || echo "$rec_sha  $rec_name" >> "$NEW_STATE"
            done < "$STATE"
          fi
          sha() { ${pkgs.coreutils}/bin/sha256sum "$1" | ${pkgs.coreutils}/bin/cut -d' ' -f1; }
          for src_file in ${src}/memory/*; do
            name=$(${pkgs.coreutils}/bin/basename "$src_file")
            live_file="$LIVE_MEMORY/$name"
            src_sha=$(sha "$src_file")
            live_sha=""
            [ -f "$live_file" ] && live_sha=$(sha "$live_file")
            if [ "$live_sha" = "$src_sha" ]; then
              echo "$src_sha  $name" >> "$NEW_STATE"
              ${pkgs.coreutils}/bin/rm -f "$PENDING/$name"
              continue
            fi
            delivered_sha=$(${pkgs.gawk}/bin/awk -v n="$name" '$2 == n {print $1}' "$STATE" 2>/dev/null)
            case "$name" in
              *.md)
                if [ -n "$live_sha" ] && [ "$live_sha" != "$delivered_sha" ]; then
                  echo "[iwe-ext-sync] WARN: правка мимо канона в $name — не перезаписываю, новая версия в $PENDING/$name" >&2
                  ${pkgs.coreutils}/bin/install -m 0644 "$src_file" "$PENDING/$name"
                  [ -n "$delivered_sha" ] && echo "$delivered_sha  $name" >> "$NEW_STATE"
                  continue
                fi
                ;;
            esac
            tmp_file="$LIVE_MEMORY/.$name.iwe-sync.$$"
            ${pkgs.coreutils}/bin/install -m 0644 -o ${cfg.user} -g users "$src_file" "$tmp_file"
            now_sha=""
            [ -f "$live_file" ] && now_sha=$(sha "$live_file")
            if [ "$now_sha" != "$live_sha" ]; then
              echo "[iwe-ext-sync] WARN: $name изменился во время доставки — не перезаписываю" >&2
              ${pkgs.coreutils}/bin/rm -f "$tmp_file"
              ${pkgs.coreutils}/bin/install -m 0644 "$src_file" "$PENDING/$name"
              [ -n "$delivered_sha" ] && echo "$delivered_sha  $name" >> "$NEW_STATE"
              continue
            fi
            ${pkgs.coreutils}/bin/mv -f "$tmp_file" "$live_file"
            ${pkgs.coreutils}/bin/rm -f "$PENDING/$name"
            echo "$src_sha  $name" >> "$NEW_STATE"
          done
          ${pkgs.coreutils}/bin/mv -f "$NEW_STATE" "$STATE"
          ${pkgs.coreutils}/bin/chmod 644 "$STATE"
          ${pkgs.coreutils}/bin/chown -R ${cfg.user}:users "$RUNTIME/memory-delivered.sha256" "$PENDING"
        )

        # Owners come from rsync --chown and install -o above; only the memory
        # directory itself may have been created by root (mkdir -p).
        chown ${cfg.user}:users /home/${cfg.user}/.claude/projects/-home-${cfg.user}-IWE/memory

        # Scripts must be executable. The list comes from the immutable source, so
        # files other processes create here are never touched. A failed chmod is
        # logged and does not roll the deploy back (same as the old find -exec).
        mark_exec() {  # $1 = source dir in the nix store, $2 = delivered copy
          (cd "$1" && find . -name "*.sh" -print0) \
            | while IFS= read -r -d "" rel; do
                chmod +x "$2/$rel" || echo "[iwe-ext-sync] WARN: chmod +x failed: $2/$rel" >&2
              done
        }
        mark_exec ${src}/scripts /home/${cfg.user}/IWE/scripts
        mark_exec ${src}/claude-scripts /home/${cfg.user}/IWE/.claude/scripts
        mark_exec ${src}/claude-hooks /home/${cfg.user}/IWE/.claude/hooks

        echo "[iwe-ext-sync] sync done"
      '';
    };

    # Post-copy verification: сверяет каждый managed-файл манифеста с копией
    # в живом пути по SHA-256, и удаляет из живого пути managed-файлы,
    # выпавшие из манифеста (rsync выше — БЕЗ --delete намеренно, чтобы не
    # трогать runtime-контент вроде MEMORY.md, лежащий в том же каталоге;
    # точечное удаление здесь ограничено СТАРЫМ manifest'ом, известным этой
    # generation, — новый manifest уже отфильтровал managed-набор).
    #
    # ВАЖНО (найдено cold-context review, peer-session 2026-08-21-01):
    # NixOS activation-скрипты НЕ изолированы через `set -e` — все
    # activationScripts.* конкатенируются в один shell-скрипт, и голый
    # `exit N` внутри снипета обрывает ВСЕ последующие снипеты того же
    # rebuild (secrets, code-server и т.д.), не только этот. Поэтому вся
    # verify-логика — внутри подшелла `( ... )`; наружу выходит только
    # статус в переменной, никогда не process-level exit.
    system.activationScripts.iweExtensionsVerify = {
      deps = [ "iweExtensionsSync" ];
      text = ''
        MANIFEST=${src}/memory/managed-memory-manifest.txt
        LIVE_MEMORY=/home/${cfg.user}/.claude/projects/-home-${cfg.user}-IWE/memory
        RELEASE_JSON=/home/${cfg.user}/IWE/.iwe-runtime/iwe-release.json

        VERIFY_STATUS=$(
          set +e
          if [ ! -f "$MANIFEST" ]; then
            echo "[iwe-ext-verify] WARN: manifest отсутствует ($MANIFEST) — classify-memory.py не запускался, пропускаю проверку" >&2
            echo "no-manifest"
            exit 0
          fi
          # sha256sum -c ищет имя файла из manifest.sha256 (относительное,
          # только "managed-memory-manifest.txt") относительно ТЕКУЩЕГО cwd
          # процесса, не относительно расположения самого .sha256-файла —
          # activation-скрипты NixOS запускаются из непредсказуемого cwd
          # (обычно /), поэтому нужен явный cd в подшелле. Найдено живым
          # тестом на синтетических фикстурах при верификации этого фикса
          # (peer-session 2026-08-21-01), не догадкой по чтению кода.
          if ! (cd ${src}/memory && ${pkgs.coreutils}/bin/sha256sum -c manifest.sha256 --status 2>/dev/null); then
            echo "[iwe-ext-verify] FATAL: manifest.sha256 не совпадает — manifest повреждён или оборван при доставке" >&2
            echo "fatal"
            exit 0
          fi
          FAILED=0
          DIVERGED=0
          while IFS= read -r rel_path; do
            [ -z "$rel_path" ] && continue
            SRC_FILE="${src}/memory/$rel_path"
            LIVE_FILE="$LIVE_MEMORY/$rel_path"
            if [ -f "/home/${cfg.user}/IWE/.iwe-runtime/memory-canon-pending/$rel_path" ]; then
              echo "[iwe-ext-verify] DIVERGED: $rel_path правлен мимо канона, доставка остановлена (новая версия в .iwe-runtime/memory-canon-pending/)" >&2
              DIVERGED=1
              continue
            fi
            if [ ! -f "$LIVE_FILE" ]; then
              echo "[iwe-ext-verify] FATAL: managed-файл отсутствует в живом пути: $LIVE_FILE" >&2
              FAILED=1
              continue
            fi
            SRC_SHA=$(${pkgs.coreutils}/bin/sha256sum "$SRC_FILE" | cut -d' ' -f1)
            LIVE_SHA=$(${pkgs.coreutils}/bin/sha256sum "$LIVE_FILE" | cut -d' ' -f1)
            if [ "$SRC_SHA" != "$LIVE_SHA" ]; then
              echo "[iwe-ext-verify] FATAL: hash mismatch $rel_path (src=$SRC_SHA live=$LIVE_SHA)" >&2
              FAILED=1
            fi
          done < "$MANIFEST"
          # Точечная уборка: managed-файл в живом пути, которого больше нет
          # в текущем манифесте — удалить (не трогаем ничего не из манифеста,
          # runtime-контент типа MEMORY.md в том же каталоге не задет).
          if [ -d "$LIVE_MEMORY" ]; then
            for live_file in "$LIVE_MEMORY"/*.md; do
              [ -e "$live_file" ] || continue
              rel_name=$(${pkgs.coreutils}/bin/basename "$live_file")
              ${pkgs.gnugrep}/bin/grep -qxF "$rel_name" "$MANIFEST" && continue
              ${pkgs.gnugrep}/bin/grep -qxF "$rel_name" /home/${cfg.user}/IWE/.iwe-runtime/last-managed-manifest.txt 2>/dev/null || continue
              echo "[iwe-ext-verify] удаляю managed-файл, выпавший из манифеста: $rel_name" >&2
              rm -f "$live_file"
            done
          fi
          ${pkgs.coreutils}/bin/cp "$MANIFEST" /home/${cfg.user}/IWE/.iwe-runtime/last-managed-manifest.txt 2>/dev/null || true
          if [ "$FAILED" -ne 0 ]; then
            echo "[iwe-ext-verify] доставка managed-memory провалена — см. FATAL выше" >&2
            echo "fatal"
            exit 0
          fi
          if [ "$DIVERGED" -ne 0 ]; then
            echo "diverged"
            exit 0
          fi
          echo "[iwe-ext-verify] managed-memory manifest verified: $(${pkgs.coreutils}/bin/wc -l < "$MANIFEST" | tr -d ' ') файлов OK"
          echo "ok"
        )
        VERIFY_STATUS=$(echo "$VERIFY_STATUS" | tail -1)

        # iwe-release.json — короткая квитанция доставки для version-handshake
        # (WP-484, Шаг 3 пилота): session-guard.sh/process-runner.py читают этот
        # файл при open/close, печатают release=<sha12> checkout=... runtime=...
        # memory=... — Day Open сверяет с origin/main. Один атомарный write
        # (mv поверх), не частично видимый файл при конкурентном чтении.
        # memory-статус здесь — единственная честная связь с VERIFY_STATUS выше
        # (см. Critical-находку review): rebuild НЕ падает на верификации, но
        # статус доезжает до Day Open через этот файл — тем же путём, каким
        # его и было решено доставлять (version-handshake, не process exit).
        ${pkgs.coreutils}/bin/mkdir -p /home/${cfg.user}/IWE/.iwe-runtime
        TMP_RELEASE=$(${pkgs.coreutils}/bin/mktemp)
        ${pkgs.coreutils}/bin/cat > "$TMP_RELEASE" <<EOF
        {
          "root_commit": "$(${pkgs.coreutils}/bin/cat ${src}/ROOT_COMMIT_SHA 2>/dev/null || echo unknown)",
          "root_commit_excluded": $([ -f ${src}/ROOT_COMMIT_EXCLUDED ] && ${pkgs.jq}/bin/jq -Rsc 'split("\n") | map(select(length > 0))' < ${src}/ROOT_COMMIT_EXCLUDED || echo '[]'),
          "config_revision": "${configRevision}",
          "deployed_at": "$(${pkgs.coreutils}/bin/date -u +%Y-%m-%dT%H:%M:%SZ)",
          "runtime_scripts_sha": "$(${pkgs.findutils}/bin/find /home/${cfg.user}/IWE/scripts -type f -exec ${pkgs.coreutils}/bin/sha256sum {} \; 2>/dev/null | ${pkgs.coreutils}/bin/sort | ${pkgs.coreutils}/bin/sha256sum | cut -d' ' -f1)",
          "managed_manifest_sha": "$([ -f ${src}/memory/manifest.sha256 ] && ${pkgs.coreutils}/bin/cut -d' ' -f1 ${src}/memory/manifest.sha256 || echo unknown)",
          "memory_verify_status": "$VERIFY_STATUS"
        }
        EOF
        ${pkgs.coreutils}/bin/mv "$TMP_RELEASE" "$RELEASE_JSON"
        ${pkgs.coreutils}/bin/chown ${cfg.user}:users "$RELEASE_JSON"
        echo "[iwe-ext-verify] iwe-release.json written (memory_verify_status=$VERIFY_STATUS)"
      '';
    };
  };
}
