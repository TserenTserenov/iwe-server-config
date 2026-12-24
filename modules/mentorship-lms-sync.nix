# SPDX-License-Identifier: Apache-2.0
#
# modules/mentorship-lms-sync.nix — mentor and participant sync from LMS on Tsekh (WP-578, 09.12).
#
# Since 02.11 the LMS database is reachable only through the wg-lms tunnel, which runs here; the
# copy of the sync inside mentorship-service on Railway timed out every 15 minutes. The same code
# now runs here as a one-shot (mentorship-service src/sync-once.ts: mentor assignments,
# then end dates and statuses of streams, then stream participants) and the Railway service has
# LMS_DATABASE_URL unset, which switches its own timers off. Pilot decision 09.12, ArchGate option A.
#
# Same rules as the other LMS jobs here: a pinned, reviewed, clean checkout (built with
# `npm ci && npm run build` once per commit), settings from a mode-600 file (DATABASE_URL of the
# mentorship_lms_sync role, MENTORSHIP_PILOT_ACCOUNT_IDS), the LMS address from the tunnel file.
# A oneshot unit is never started again while it runs, so a timer tick and a manual
# `systemctl start mentorship-lms-sync` cannot overlap.
#
# Alerts: a failing run alone does not alert (iwe-failure-alert has no repeat suppression, a
# 15-minute timer would send four messages an hour). An hourly check alerts when the last
# successful run is older than an hour; it also catches a timer that stopped silently.
#
# mentor-retention-report (WP-578 F31, step 4) lives here because it reads the same database under
# the same role: once a month it counts mentor notes whose 12-month term is over and sends the
# numbers to the admin digest. It deletes nothing.

{ config, lib, pkgs, ... }:

let
  cfg = config.tsekh.mentorshipLmsSync;
  stateDir = "/var/lib/mentorship-lms-sync";
  successFile = "${stateDir}/last-success";
  # Written by the first staleness check that finds no success yet: the clock for "never
  # succeeded" starts there, so a fresh enable or a wiped state does not alert before the first run.
  firstSeenFile = "${stateDir}/first-check";
  start = pkgs.writeShellScript "mentorship-lms-sync-start" ''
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
    if [ ! -f ${cfg.repoPath}/dist/sync-once.js ]; then
      echo "dist/sync-once.js missing: run npm ci && npm run build in the checkout" >&2
      exit 1
    fi
    export LMS_DATABASE_URL="$AISYSTANT_PG_URL"
    unset AISYSTANT_PG_URL
    cd ${cfg.repoPath}
    ${pkgs.nodejs_22}/bin/node dist/sync-once.js
    date -u +%s > ${successFile}
  '';
  staleCheck = pkgs.writeShellScript "mentorship-lms-sync-stale-check" ''
    set -euo pipefail
    now=$(date -u +%s)
    if [ ! -f ${successFile} ]; then
      [ -f ${firstSeenFile} ] || echo "$now" > ${firstSeenFile}
      waited=$(( now - $(cat ${firstSeenFile}) ))
      if [ "$waited" -gt ${toString cfg.staleAfterSeconds} ]; then
        echo "no successful mentorship LMS sync in $waited seconds since the first check" >&2
        exit 1
      fi
      echo "no successful mentorship LMS sync yet, first check $waited seconds ago"
      exit 0
    fi
    age=$(( now - $(cat ${successFile}) ))
    if [ "$age" -gt ${toString cfg.staleAfterSeconds} ]; then
      echo "last successful mentorship LMS sync was $age seconds ago" >&2
      exit 1
    fi
    echo "last successful mentorship LMS sync $age seconds ago"
  '';
in
{
  options.tsekh.mentorshipLmsSync = {
    enable = lib.mkEnableOption "the mentorship sync from LMS through the wg-lms tunnel";
    user = lib.mkOption { type = lib.types.str; };
    repoPath = lib.mkOption { type = lib.types.str; description = "built checkout of mentorship-service"; };
    commit = lib.mkOption { type = lib.types.str; description = "reviewed commit the checkout must be at"; };
    settingsFile = lib.mkOption { type = lib.types.str; description = "mode-600 env file: DATABASE_URL, MENTORSHIP_PILOT_ACCOUNT_IDS"; };
    tunnelEnvFile = lib.mkOption { type = lib.types.str; description = "env file with AISYSTANT_PG_URL over the tunnel"; };
    iweHome = lib.mkOption { type = lib.types.str; description = "IWE root with DS-my-strategy/scripts/mentor-retention-report.sh"; };
    staleAfterSeconds = lib.mkOption { type = lib.types.int; default = 3600; description = "alert when no successful run for this long"; };
  };

  config = lib.mkIf cfg.enable {
    systemd.services.mentorship-lms-sync = {
      description = "Mentor and participant sync from LMS (through wg-lms) into the mentorship database";
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      serviceConfig = {
        Type = "oneshot";
        User = cfg.user;
        StateDirectory = "mentorship-lms-sync";
        EnvironmentFile = [ cfg.settingsFile cfg.tunnelEnvFile ];
        ExecStart = start;
        TimeoutStartSec = "10min";
        NoNewPrivileges = true;
        PrivateTmp = true;
      };
    };

    systemd.timers.mentorship-lms-sync = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "*:0/15";
        Persistent = true;
      };
    };

    systemd.services.mentorship-lms-sync-stale = {
      description = "Alert when the mentorship LMS sync has not succeeded for an hour";
      unitConfig.OnFailure = "iwe-failure-alert@%n.service";
      serviceConfig = {
        Type = "oneshot";
        User = cfg.user;
        StateDirectory = "mentorship-lms-sync";
        ExecStart = staleCheck;
      };
    };

    systemd.timers.mentorship-lms-sync-stale = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        # Seven minutes past the hour: after the :00 sync run has had time to finish.
        OnCalendar = "*-*-* *:07:00";
      };
    };

    systemd.services.mentor-retention-report = {
      description = "Monthly count of mentor notes whose retention term is over (deletes nothing)";
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      # The sender check of telegram.sh needs awk; without it the message is quarantined.
      path = [ pkgs.bash pkgs.coreutils pkgs.gawk pkgs.git pkgs.curl pkgs.jq pkgs.hostname pkgs.python3 pkgs.postgresql_17 ];
      unitConfig.OnFailure = "iwe-failure-alert@%n.service";
      serviceConfig = {
        Type = "oneshot";
        User = cfg.user;
        EnvironmentFile = cfg.settingsFile;
        ExecStart = "${pkgs.bash}/bin/bash ${cfg.iweHome}/DS-my-strategy/scripts/mentor-retention-report.sh";
        TimeoutStartSec = "10min";
        NoNewPrivileges = true;
        PrivateTmp = true;
      };
    };

    systemd.timers.mentor-retention-report = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        # Before the first digest of the day.
        OnCalendar = "*-*-01 06:00:00 Europe/Moscow";
        Persistent = true;
      };
    };
  };
}
