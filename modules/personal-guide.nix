# Private origin for the pilot's cloud-chat guide. Only the tunnel can reach
# the loopback listener. The material reader and HTTP service have separate users.
{ config, inputs, lib, pkgs, ... }:
let
  cfg = config.tsekh.personalGuide;
  connector = (import inputs.nixpkgs-unstable { inherit (pkgs) system; }).cloudflared;
  python = pkgs.python3.withPackages (ps: [ ps.pyjwt ps.cryptography ps.pyyaml ]);
  materials = "/var/lib/personal-guide-material";
  receipts = "/var/lib/personal-guide-receipts";
  serviceConfig = pkgs.writeText "personal-guide-service.json" (builtins.toJSON {
    inherit (cfg) port;
    owner_account = cfg.ownerAccount;
    registry_person = cfg.registryPerson;
    scope_config = cfg.scopeConfig;
    trial_journal = cfg.trialJournal;
    catalog = "${cfg.registryDir}/catalog.json";
    registry = "${cfg.registryDir}/registry.db";
    daily_dir = materials;
    delivery_db = "${receipts}/delivery.db";
    jwks_url = cfg.jwksUrl;
    timezone = config.time.timeZone;
  });
  tunnelConfig = pkgs.writeText "personal-guide-tunnel.yml" ''
    tunnel: ${cfg.tunnelId}
    warp-routing:
      enabled: true
    ingress:
      - service: http_status:404
  '';
  readDaily = pkgs.writeShellScript "personal-guide-read-daily" ''
    set -euo pipefail
    day=$(${pkgs.coreutils}/bin/date +%F)
    export GIT_TERMINAL_PROMPT=0
    export GIT_SSH_COMMAND='${pkgs.openssh}/bin/ssh -o BatchMode=yes -o StrictHostKeyChecking=yes'
    remote=$(cat "$CREDENTIALS_DIRECTORY/guide-remote")
    git init --quiet --bare "$RUNTIME_DIRECTORY/repo"
    git -C "$RUNTIME_DIRECTORY/repo" remote add origin "$remote"
    git -C "$RUNTIME_DIRECTORY/repo" config remote.origin.promisor true
    git -C "$RUNTIME_DIRECTORY/repo" config remote.origin.partialclonefilter blob:none
    git -C "$RUNTIME_DIRECTORY/repo" fetch --quiet --no-tags --depth=1 --filter=blob:none origin HEAD
    # Trees arrive with the commit, so listing the path needs no blob download.
    entry=$(git -C "$RUNTIME_DIRECTORY/repo" ls-tree FETCH_HEAD -- "guide/$day.md")
    if [ -z "$entry" ]; then
      # Not published yet is the normal state before the nightly build; it must not fail activation.
      echo "guide/$day.md is not published yet; next timer run will retry"
      if [ -z "$(find "${materials}" -maxdepth 1 -name '*.md' -type f -mmin -2880 -print -quit)" ]; then
        printf '<4>%s\n' "no guide material newer than 48 hours: publication may have stopped"
      fi
      find "${materials}" -maxdepth 1 -name '*.md' -type f -mtime +2 -delete
      exit 0
    fi
    meta=''${entry%%$'\t'*}
    case "$meta" in
      "100644 blob "*|"100755 blob "*) ;;
      *) echo "guide/$day.md is not a regular file: $meta" >&2; exit 1 ;;
    esac
    out=$(mktemp "${materials}/.current.XXXXXX")
    trap 'rm -f "$out"' EXIT
    git -C "$RUNTIME_DIRECTORY/repo" show "FETCH_HEAD:guide/$day.md" > "$out"
    test -s "$out" || { echo "guide/$day.md is empty" >&2; exit 1; }
    chmod 0640 "$out"
    mv -f "$out" "${materials}/$day.md"
    find "${materials}" -maxdepth 1 -name '*.md' -type f -mtime +2 -delete
  '';
in {
  options.tsekh.personalGuide = {
    enable = lib.mkEnableOption "the private pilot guide origin";
    code = lib.mkOption { type = lib.types.package; };
    port = lib.mkOption { type = lib.types.port; };
    ownerAccount = lib.mkOption { type = lib.types.str; };
    registryPerson = lib.mkOption { type = lib.types.str; };
    scopeConfig = lib.mkOption { type = lib.types.str; };
    trialJournal = lib.mkOption { type = lib.types.str; };
    registryDir = lib.mkOption { type = lib.types.str; };
    cacheUser = lib.mkOption { type = lib.types.str; };
    jwksUrl = lib.mkOption { type = lib.types.str; };
    tunnelId = lib.mkOption { type = lib.types.str; };
    encryptedConfig = lib.mkOption { type = lib.types.path; };
  };

  config = lib.mkIf cfg.enable {
    assertions = [{ assertion = lib.versionAtLeast connector.version "2025.7.0"; message = "Workers VPC requires cloudflared 2025.7.0 or newer"; }];
    users.groups.personal-guide = {};
    users.users.personal-guide = { isSystemUser = true; group = "personal-guide"; };
    sops.secrets.personal-guide-tunnel = {
      sopsFile = cfg.encryptedConfig;
      key = "credentials";
      restartUnits = [ "personal-guide-tunnel.service" ];
    };
    sops.secrets.personal-guide-repository = {
      sopsFile = cfg.encryptedConfig;
      key = "guide_remote";
    };

    systemd.services.personal-guide-material = {
      description = "Read today's published guide using the workshop's existing read access";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      path = [ pkgs.git pkgs.coreutils pkgs.findutils ];
      serviceConfig = {
        Type = "oneshot";
        User = cfg.cacheUser;
        Group = "personal-guide";
        LoadCredential = "guide-remote:${config.sops.secrets.personal-guide-repository.path}";
        StateDirectory = "personal-guide-material";
        StateDirectoryMode = "0750";
        RuntimeDirectory = "personal-guide-fetch";
        RuntimeDirectoryMode = "0700";
        UMask = "0077";
        ProtectHome = "read-only";
        ProtectSystem = "strict";
        PrivateTmp = true;
        NoNewPrivileges = true;
        TimeoutStartSec = 60;
        ExecStart = readDaily;
      };
    };
    systemd.timers.personal-guide-material = {
      wantedBy = [ "timers.target" ];
      timerConfig = { OnCalendar = "*:0/15"; Persistent = true; };
    };

    systemd.services.personal-guide = {
      description = "Pilot guide assembly and confirmed chat delivery";
      wantedBy = [ "multi-user.target" ];
      wants = [ "personal-guide-material.service" ];
      after = [ "personal-guide-material.service" ];
      environment.GUIDE_SERVICE_CONFIG = serviceConfig;
      serviceConfig = {
        User = "personal-guide";
        StateDirectory = "personal-guide-receipts";
        StateDirectoryMode = "0700";
        UMask = "0077";
        ProtectSystem = "strict";
        ProtectHome = "tmpfs";
        # Keep directory mounts so atomic source updates and pilot revocation are visible.
        BindReadOnlyPaths = [ (builtins.dirOf cfg.scopeConfig) (builtins.dirOf cfg.trialJournal) cfg.registryDir ];
        PrivateTmp = true;
        PrivateDevices = true;
        NoNewPrivileges = true;
        Restart = "on-failure";
        ExecStart = "${python}/bin/python ${cfg.code}/generator/guide_service.py";
      };
    };
    systemd.services.personal-guide-tunnel = {
      description = "Private Cloudflare connector for the pilot guide";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" "personal-guide.service" ];
      wants = [ "network-online.target" "personal-guide.service" ];
      serviceConfig = {
        DynamicUser = true;
        LoadCredential = "tunnel.json:${config.sops.secrets.personal-guide-tunnel.path}";
        ExecStart = "${connector}/bin/cloudflared --no-autoupdate tunnel --protocol quic --config ${tunnelConfig} --credentials-file %d/tunnel.json run ${cfg.tunnelId}";
        ProtectHome = true;
        ProtectSystem = "strict";
        NoNewPrivileges = true;
        PrivateTmp = true;
        Restart = "always";
        RestartSec = 5;
      };
    };
  };
}
