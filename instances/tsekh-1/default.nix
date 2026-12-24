# SPDX-License-Identifier: Apache-2.0
#
# instances/tsekh-1/default.nix — конкретный инстанс «Цех».
#
# Импортирует все модули и values.nix. При наполнении в Ф1-Ф5
# сюда добавляются ссылки на новые модули (бэкапы, systemd-таймеры,
# Claude Agent SDK).

{ config, lib, pkgs, ... }:

let
  values = import ./values.nix;
in
{
  imports = [
    ../../modules/disko-zfs-mirror.nix
    ../../modules/nixos-base.nix
    ../../modules/networking-hetzner.nix
    ../../modules/users.nix
    ../../modules/backup.nix
    ../../modules/monitoring.nix
    ../../modules/caddy.nix
    ../../modules/tailscale.nix
    ../../modules/wg-lms.nix  # WP-542 Ф11 — туннель к базе LMS
    ../../modules/bridge-2-lms-poller.nix  # WP-542 Ф11 — события LMS через туннель (вместо Railway)
    ../../modules/lms-identity-etl.nix  # WP-542 Ф11 — учётные записи LMS → persona (вместо Мака)
    ../../modules/mentorship-lms-sync.nix  # WP-578 — назначения наставников и участники из LMS (вместо Railway)
    # ../../modules/postgres-preprod.nix  # Ф3
    ../../modules/systemd-timers.nix
    ../../modules/claude-agents.nix
    ../../modules/code-server.nix
    ../../modules/iwe-extensions-sync.nix
    ../../modules/iwe-calendar-secrets.nix  # DOC3 — Google Calendar read-only creds
    ../../modules/claude-subscription-secret.nix  # WP-7 21.07 — OAuth-токен подписки для iwe-scheduler
    ../../modules/bitcoind-ots-verify.nix  # WP-455 Ф11 hardening 27.07 — независимая верификация OTS-якорей
    ../../modules/personal-guide.nix
    ../../modules/plan-bridge.nix  # WP-561 Ф55 — приёмник запросов плана (включён в блоке tsekh.planBridge)
    ../../modules/github-app-agents.nix  # WP-544 Ф28 — GitHub для агентов через приложение

    ./user-timers.nix  # WP-627 Ф4 — ручные таймеры пользователя tseren, перенесённые из ~/.config/systemd/user
    ./hardware-configuration.nix # генерируется при первой установке
  ];

  # Передача параметров в модули
  tsekh.disko = {
    diskA      = values.disks.a;
    diskB      = values.disks.b;
    swapSizeGB = values.swapSizeGB;
    encrypt    = values.encrypt;
  };

  tsekh.base = {
    hostName = values.hostName;
    hostId = values.hostId;
    timeZone = "Europe/Helsinki";
  };

  tsekh.network = {
    interface = values.interface;
    ipv4 = values.ipv4;
    ipv6 = values.ipv6;
  };

  # WP-561 Ф55: приёмник запросов плана (К12, решение пилота 30.10: защита от
  # ошибок и подмены имени между своими агентами, умысел агента вне модели).
  # Включены пользователь, каталоги, конфиг хоста, ключ и служба приёмника.
  # Включение доставки утверждено пилотом 03.11: «Да, утвердить и включить».
  # Подготовка, готовность и соответствие свежей базе проверены.
  # Копия кода — vendor/plan-bridge/code, происхождение — vendor/plan-bridge/SOURCE.
  tsekh.planBridge = let
    # Только код моста (8 модулей и 2 команды): публикует он сам, общий
    # конвейер публикации в версию правил больше не входит (DR-06, вариант Д).
    codePaths = [
      "scripts/lib/plan_allocation.py"
      "scripts/lib/plan_bridge_allocation.py"
      "scripts/lib/plan_bridge_decisions.py"
      "scripts/lib/plan_bridge_host.py"
      "scripts/lib/plan_bridge_receiver.py"
      "scripts/lib/plan_event_bridge.py"
      "scripts/lib/plan_event_intake.py"
      "scripts/lib/plan_event_wal.py"
      "scripts/plan-event-bridge.py"
      "scripts/plan-event-receiver.py"
    ];
    producersPath = "machine/plan-bridge/producers.json";
    limitsPath = "machine/plan-bridge/limits.json";
  in {
    enable = true;
    receiver.enable = true;
    github = {
      enable = true;
      # Пилот разрешил 03.11.2026 отдельный ключ с чтением/записью только
      # TserenTserenov/DS-my-strategy. В Git хранится только SOPS-шифротекст.
      secretsFile = ../../secrets/plan-bridge-github.yaml;
      # https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/githubs-ssh-key-fingerprints
      hostKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl";
    };
    delivery = {
      prepare = true;
      enable = true;
      repositoryUrl = "git@github.com:TserenTserenov/DS-my-strategy.git";
    };
    hostId = values.hostName;
    codeSrc = ../../vendor/plan-bridge/code;
    inherit codePaths producersPath limitsPath;
    rulesPaths = codePaths ++ [ producersPath limitsPath ];
    admit = [ "tsekh-agent-channel" ];
    # Срез правил Ф58 (06.11) + генератор расписания РП-530 Ф85 (08.11):
    # утверждение пилотом — слияние этого запроса. Версия — 10 файлов кода
    # моста, реестр и лимиты (DS-my-strategy b403370b9f, plan-event-bridge.py
    # из 91e7cbe643). 09.11: чтение журнала одним пакетом (РП-530 Ф85, К13),
    # plan_event_bridge.py и plan_bridge_host.py из a3701a9e3f. 09.11 вечер:
    # испытание двух машин (РП-530 Ф85) — приём, доставка и приёмник из
    # DS-my-strategy 054fa202aa (5 файлов кода моста + клиент брони). 10.11:
    # пакет Б (РП-530 Ф85) — проход без повторной работы, 4 файла кода моста
    # из DS-my-strategy 06670c4695 и ca175a1e8f; стенд с настоящей политикой:
    # около 10 с у почти полной очереди крупных записей вместо 60–69 с.
    # 11.11: показатели табло (РП-530 Ф85) — 2 файла кода моста из
    # DS-my-strategy fd9eb0e612 (слияние #226), файл здоровья моста.
    # Бюджет: постоянный, 1800 минут каждый день — брони параллельных сессий
    # складываются, 600 × 3 (решение пилота 11.11; до этого 600 от 04.11).
    # Проверка бюджета допускает до 3 × 1440 (DS-my-strategy #227).
    approvedRulesVersion = "plan-rules/1:cfa8ba1378bca2f03e7127fe71e17710cb60d60133054f91564526625e38f925";
    # Канал Мака через «Цех» (решение пилота 04.11). Закрытый ключ — только на
    # Маке (~/.ssh/iwe-plan-mac); ключ умеет лишь подать заявку и ответ.
    macChannel = {
      enable = true;
      publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIwr5Pq5YN8nhJNT/+R5pVXey4x+cXslZl3jp+aSGwec";
    };
    # П6: писатель пробы снят в Git и в действующих копиях Мака/Цеха; перенос принят.
    intraCommitOrderTrusted = true;
  };

  # uid агентов закреплён явно: на сервере он уже 1000 (проверено 30.10, uid-map
  # NixOS держит то же значение), поэтому закрепление ничего не меняет, но даёт
  # модулю plan-bridge вычислимое значение agentUid.
  users.users.tseren.uid = 1000;

  tsekh.users = {
    rootSshKeys   = values.sshKeys.root;
    tserenSshKeys = values.sshKeys.tseren;
    teamRootKeys  = values.teamSshKeys.root;
  };

  tsekh.backup = {
    enable = true;
    b2Bucket = values.backup.b2Bucket;
    backupHeartbeatUrlFile = "/etc/monitoring/backup-heartbeat-url";
    # WP-627 F3: pinned to UTC. Local 03:00-03:59 does not exist on the spring DST
    # night (28.03.2027) and systemd skips that day's run entirely; UTC has no gap.
    # Winter: same local time as before (03:00 / 03:30); summer: one hour later.
    onCalendarNeon  = "*-*-* 01:00:00 UTC";
    onCalendarLocal = "*-*-* 01:30:00 UTC";
  };

  tsekh.monitoring = {
    enable = true;
  };

  tsekh.personalGuide = {
    enable = true;
    code = pkgs.fetchFromGitHub {
      owner = "iwesys";
      repo = "guide-kit";
      # WP-521: recommendation_context keeps the last delivered method after a refusal (guide-kit #22).
      rev = "c1d6ebd2502034de31a378ad8cccd4b10243db7f";
      hash = "sha256-JJWa3X7BrnOCi9elyFUIX62AzkoOPV0WcYoHPAx1+/0=";
    };
    port = 18851;
    ownerAccount = values.panelAccountId;
    registryPerson = "pilot-1";
    scopeConfig = "${values.iweHome}/DS-autonomous-agents/config/pilot-guides.yaml";
    trialJournal = "${values.iweHome}/DS-my-strategy/journal/visionary-trials.jsonl";
    registryDir = "/home/tseren/.local/share/iwe/recommendation-registry";
    cacheUser = "tseren";
    jwksUrl = "https://mcp.aisystant.com/gateway/.well-known/jwks.json";
    tunnelId = "e6170715-a2e1-4d90-92ae-244384fd7f02";
    encryptedConfig = ../../secrets/guide-tunnel.yaml;
  };

  tsekh.timers = {
    enable         = true;
    iweHome        = values.iweHome;
    panelAccountId = values.panelAccountId;
  };

  # Health endpoint: GET http://95.216.75.148:8080/health → JSON статус таймеров
  # Для HTTPS добавить: tsekh.caddy.domain = "tsekh.example.com" (нужна A-запись)
  tsekh.caddy = {
    enable = true;
    port   = 8080;
    # domain = null;  # добавить домен когда будет A-запись
  };

  tsekh.claudeAgents = {
    enable = true;
  };

  # Браузерный VS Code (WP-488 Ф1 spike). Без домена пока — доступ по
  # https://95.216.75.148:8443 с самоподписанным сертификатом (см. code-server.nix).
  tsekh.codeServer = {
    enable        = true;
    workspacePath = values.iweHome;
    publicHost    = values.ipv4.address;
  };

  # Приватная сеть для доступа с телефона (WP-389) — первый вход интерактивный,
  # см. комментарий в modules/tailscale.nix.
  tsekh.tailscale = {
    enable = true;
  };

  # Туннель к базе LMS (WP-542 Ф11): конец LMS 146.185.208.231:51820, наш адрес
  # в туннеле 10.201.0.2, база 10.0.0.147:5432 (БД systemschool, пользователь tseren-wg).
  tsekh.wgLms = {
    enable         = true;
    privateKeyFile = "/home/tseren/.config/wg-lms/private.key";
    address        = "10.201.0.2/30";
    peerPublicKey  = "url+NMas9zk2G40On4toLIaa1Mj7X9qxrfezHi8IiW0=";
    endpoint       = "146.185.208.231:51820";
    allowedIPs     = [ "10.201.0.1/32" "10.0.0.147/32" ];
  };

  # События LMS через туннель (WP-542 Ф11, WP-602 Ф16): копия на Railway не достаёт до
  # базы LMS с 01.11. Код — проверенный коммит рабочей копии на Цехе; настройки — файл
  # с правами 600 вне репозитория, адрес LMS — из файла туннеля.
  tsekh.bridge2LmsPoller = {
    enable        = true;
    user          = "tseren";
    repoPath      = "${values.iweHome}/DS-IT-systems/bridge-2-events-poller";
    commit        = "55a7a461c209c4e19a49194c32467bedf920f810";
    settingsFile  = "/home/tseren/.secrets/bridge-2-lms-poller.env";
    tunnelEnvFile = "/home/tseren/.secrets/lms-wg.env";
  };

  # Учётные записи LMS → persona (WP-542 Ф11), включено 07.12. Роль в базе — миграция 329
  # neon-migrations; файл настроек с правами 600: DATABASE_URL_PERSONA_POOLED,
  # KRATOS_ADMIN_URL, KRATOS_ADMIN_USER, KRATOS_ADMIN_PASS. Копия отдельная: общая в
  # DS-IT-systems обновляется сама. Новая версия: проверить, взять в этой копии
  # (git fetch, checkout --detach), вписать в commit. Задача на Маке выгружена.
  # С 09.12 (WP-554 Ф17) файл настроек несёт и ERASURE_HMAC_KEYS: без него загрузка не стартует.
  tsekh.lmsIdentityEtl = {
    enable        = true;
    user          = "tseren";
    iweHome       = values.iweHome;
    repoPath      = "/home/tseren/pinned/neon-migrations-lms-etl";
    commit        = "d5a4f40da2fa05ed049c540f471feb6f3cce56e0";
    settingsFile  = "/home/tseren/.secrets/lms-identity-etl.env";
    tunnelEnvFile = "/home/tseren/.secrets/lms-wg.env";
  };
  # Назначения наставников и участники потоков из LMS → база наставничества (WP-578, решение пилота
  # 09.12, АрхГейт вариант А): в Railway синхронизация падала по тайм-ауту с 02.11; с 24.12 ещё даты
  # окончания и статусы потоков (Ф31). Копия отдельная, собранная. Новая версия: проверить, собрать в
  # НОВОЙ папке с номером коммита в имени (git clone, checkout --detach, npm ci, npm run build), вписать
  # repoPath и commit вместе: прежняя версия работает до самого переключения, откат возвращает её же.
  # Файл настроек с правами 600:
  # DATABASE_URL роли mentorship_lms_sync (neon-migrations scripts/apply-wp578-lms-sync-role.sh),
  # MENTORSHIP_PILOT_ACCOUNT_IDS. В Railway у mentorship-service снят LMS_DATABASE_URL.
  tsekh.mentorshipLmsSync = {
    enable        = true;
    user          = "tseren";
    repoPath      = "/home/tseren/pinned/mentorship-service-lms-sync-72df214";
    commit        = "72df214a9d0ad5e2d2fa7a6604ce4083ace20097";
    settingsFile  = "/home/tseren/.secrets/mentorship-lms-sync.env";
    iweHome       = values.iweHome;
    tunnelEnvFile = "/home/tseren/.secrets/lms-wg.env";
  };

  # Договоры переносятся сразу после загрузки, не дожидаясь своего 15-минутного таймера,
  # и при её сбое тоже: одна ошибочная строка загрузки не должна задерживать всех (WP-542 F11).
  systemd.services.lms-identity-etl.unitConfig.OnSuccess = "payment-registry-sync-contract.service";
  systemd.services.lms-identity-etl.unitConfig.OnFailure =
    lib.mkForce "iwe-failure-alert@%n.service payment-registry-sync-contract.service";

  tsekh.calendarSecrets = {
    enable = true;
  };

  # WP-544 Ф28: agents reach GitHub through the App «tsekh-agents-tseren», not the owner's login.
  tsekh.githubAppAgents = {
    enable = true;
    appId = 6169734;
    keyFile = "/home/tseren/.secrets/github-app-tsekh-agents.pem";
  };

  tsekh.claudeSubscriptionSecret = {
    enable = true;
  };

  sops.age.sshKeyPaths = [ "/etc/ssh/ssh_host_ed25519_key" ];
}
