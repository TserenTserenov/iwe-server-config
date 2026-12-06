# SPDX-License-Identifier: Apache-2.0
#
# modules/bridge-2-lms-poller.nix — LMS events poller on Tsekh (WP-542 F11, WP-602 F16).
#
# The LMS database moved after the 01.11 outage and is reachable only through the wg-lms
# tunnel, which runs here. The poller (bridge-2-events-poller, python -m src.main) reads
# lessons, task and table answers, comments and qualifications from the LMS and sends them
# to event-gateway; its cursors live in the learning database.
#
# The service runs a pinned, reviewed commit of a checkout on the server: it refuses to start
# when HEAD differs or the tree is dirty. Settings come from a mode-600 file on the server;
# the LMS address comes from the tunnel file. /etc/iwe/env is deliberately not loaded, so the
# poller does not see the bot and API keys. Exit code 75 means another copy holds the
# single-copy lock: the service then stops instead of fighting it.

{ config, lib, pkgs, ... }:

let
  cfg = config.tsekh.bridge2LmsPoller;
  python = pkgs.python3.withPackages (ps: [ ps.psycopg ps.httpx ps.pydantic ps.pydantic-settings ps.cachetools ]);
  start = pkgs.writeShellScript "bridge-2-lms-poller-start" ''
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
    cd ${cfg.repoPath}
    exec ${python}/bin/python -m src.main
  '';
in
{
  options.tsekh.bridge2LmsPoller = {
    enable = lib.mkEnableOption "the LMS events poller through the wg-lms tunnel";
    user = lib.mkOption { type = lib.types.str; };
    repoPath = lib.mkOption { type = lib.types.str; description = "checkout of bridge-2-events-poller"; };
    commit = lib.mkOption { type = lib.types.str; description = "reviewed commit the checkout must be at"; };
    settingsFile = lib.mkOption { type = lib.types.str; description = "mode-600 env file: learning, persona, gateway"; };
    tunnelEnvFile = lib.mkOption { type = lib.types.str; description = "env file with AISYSTANT_PG_URL over the tunnel"; };
  };

  config = lib.mkIf cfg.enable {
    systemd.services.bridge-2-lms-poller = {
      description = "LMS events poller (LMS through wg-lms -> event-gateway)";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" "wireguard-wg-lms.service" ];
      after = [ "network-online.target" "wireguard-wg-lms.service" ];
      environment = {
        PYTHONUNBUFFERED = "1";
        PYTHONDONTWRITEBYTECODE = "1";
      };
      unitConfig.OnFailure = "iwe-failure-alert@%n.service";
      serviceConfig = {
        Type = "simple";
        User = cfg.user;
        EnvironmentFile = [ cfg.settingsFile cfg.tunnelEnvFile ];
        ExecStart = start;
        Restart = "on-failure";
        RestartSec = 60;
        RestartPreventExitStatus = 75;
        NoNewPrivileges = true;
        PrivateTmp = true;
      };
    };
  };
}
