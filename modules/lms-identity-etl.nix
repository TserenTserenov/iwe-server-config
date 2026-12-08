# SPDX-License-Identifier: Apache-2.0
#
# modules/lms-identity-etl.nix — LMS accounts -> persona.ory_identity on Tsekh (WP-542 F11).
#
# The job ran on the pilot's Mac, which cannot reach the LMS database since 02.11. It fills
# email and telegram_id of platform accounts; the contract sync matches subscriptions by
# that email, so a stopped job means new subscribers get no access.
#
# Same rules as the events poller: a pinned, reviewed, clean checkout; settings in a
# mode-600 file on the server; /etc/iwe/env is not loaded. The Mac job must be unloaded
# before this one is enabled: the retry queue assumes a single writer.

{ config, lib, pkgs, ... }:

let
  cfg = config.tsekh.lmsIdentityEtl;
  python = pkgs.python3.withPackages (ps: [ ps.psycopg2 ]);
  start = pkgs.writeShellScript "lms-identity-etl-start" ''
    set -euo pipefail
    : "''${AISYSTANT_PG_URL:?tunnel LMS address missing}"
    head=$(${pkgs.git}/bin/git -C ${cfg.repoPath} rev-parse HEAD)
    if [ "$head" != "${cfg.commit}" ]; then
      echo "checkout is at $head, pinned ${cfg.commit}: refusing to start" >&2
      exit 1
    fi
    if [ -n "$(${pkgs.git}/bin/git -C ${cfg.repoPath} status --porcelain --untracked-files=no)" ]; then
      echo "checkout has local changes: refusing to start" >&2
      exit 1
    fi
    export LMS_DATABASE_URL="$AISYSTANT_PG_URL"
    unset AISYSTANT_PG_URL
    exec ${python}/bin/python ${cfg.repoPath}/scripts/etl-persona-incremental.py --backfill
  '';
in
{
  options.tsekh.lmsIdentityEtl = {
    enable = lib.mkEnableOption "the LMS identity ETL through the wg-lms tunnel";
    user = lib.mkOption { type = lib.types.str; };
    iweHome = lib.mkOption { type = lib.types.str; description = "IWE root: iwe-notify and the supervisor ledger"; };
    repoPath = lib.mkOption { type = lib.types.str; description = "checkout of neon-migrations"; };
    commit = lib.mkOption { type = lib.types.str; description = "reviewed commit the checkout must be at"; };
    settingsFile = lib.mkOption { type = lib.types.str; description = "mode-600 env file: persona role URL, Kratos admin"; };
    tunnelEnvFile = lib.mkOption { type = lib.types.str; description = "env file with AISYSTANT_PG_URL over the tunnel"; };
  };

  config = lib.mkIf cfg.enable {
    systemd.services.lms-identity-etl = {
      description = "LMS accounts -> persona.ory_identity (through wg-lms)";
      wants = [ "network-online.target" "wireguard-wg-lms.service" ];
      after = [ "network-online.target" "wireguard-wg-lms.service" ];
      # iwe-notify checks the sender with awk; without it every message is quarantined.
      path = [ pkgs.bash pkgs.coreutils pkgs.gawk pkgs.git pkgs.curl pkgs.jq pkgs.python3 ];
      environment = {
        PYTHONUNBUFFERED = "1";
        PYTHONDONTWRITEBYTECODE = "1";
        IWE = cfg.iweHome;
        ETL_DRY_RUN = "0";
        ETL_STATE_FILE = "/var/lib/lms-identity-etl/state.json";
      };
      unitConfig.OnFailure = "iwe-failure-alert@%n.service";
      serviceConfig = {
        Type = "oneshot";
        User = cfg.user;
        StateDirectory = "lms-identity-etl";
        EnvironmentFile = [ cfg.settingsFile cfg.tunnelEnvFile ];
        ExecStart = start;
        # Longer than the Kratos retry budget of one address, so a failing address
        # cannot starve the accounts after it. A running tick absorbs the next ones.
        TimeoutStartSec = "1h";
        NoNewPrivileges = true;
        PrivateTmp = true;
      };
    };

    systemd.timers.lms-identity-etl = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        # A new subscriber waits for this tick to get access. A quiet run takes seconds.
        OnCalendar = "*:*:00";
        # The default accuracy of one minute would let the tick slip by a whole period.
        AccuracySec = "5s";
        Persistent = true;
      };
    };
  };
}
