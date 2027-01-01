# SPDX-License-Identifier: Apache-2.0
#
# instances/tsekh-1/user-timers.nix — hand-made user timers of tseren, now declared here.
#
# WP-627 Ф4 (pilot decision 14.12.2026): timers that lived as hand-placed files in
# ~/.config/systemd/user on tsekh-1 are copied here verbatim, as user units under the same
# names. Five of them also had a byte-identical copy in DS-my-strategy that nothing
# installed automatically (iwe-stash-reaper, iwe-visionary-night, iwe-grafana-info-batch,
# iwe-supervisor-tsekh1, iwe-conn-sampler); this file is their source now (pilot, 14.12).
# They stay user units on purpose: the process catalog (DS-my-strategy/calendar/process-catalog.yaml, systemd_scope: user),
# the date watchdog and the supervisor query them with `systemctl --user`, and the unit
# texts use %h. The only change to each text is ConditionUser=tseren: NixOS installs
# user units for every user manager on the host.
#
# Cut-over. ~/.config/systemd/user outranks /etc/systemd/user, so deploying this file
# changes nothing while the old files are in the home directory. The switch is moving
# the old copies (unit, drop-in directory, timers.target.wants link) to
# ~/.config/systemd/user.pre-nix-wp627/ and running `systemctl --user daemon-reload`;
# rollback is moving them back. Drop-ins are appended to their unit text below.
# Any file with one of these names in ~/.config/systemd/user silently overrides this
# copy again; check with `systemctl --user show -p FragmentPath <unit>`.
#
# Changing a timer here does not restart it: after the deploy run
# `systemctl --user restart <name>.timer` (a new timer: `start`).
#
# Second pass (pilot, 14.12): iwe-fpf-sync, iwe-secretary*, notify-admission-janitor,
# notification-center-monitor (DS-my-strategy scripts/systemd), iwe-gate-sweep-watchdog,
# iwe-maintenance-cycle (DS-my-strategy deploy/systemd) and rhetoric-miner (PACK-rhetoric)
# had only a hand-copied unit file and no installer; they are declared here too, and this
# file is their source (pilot, 14.12: the repository copies give way to a pointer here).
# New user timers for tsekh-1 go into this file, not into a repository folder to copy by hand.
#
# Not here (pilot, 14.12):
# - installed by a script that would put its home copy back: ledger-publish and wp-*
#   (DS-autonomous-agents systemd/install-systemd.sh), extractor-git-diff-feed
#   (FMT-exocortex-template update.sh, setup-extractor-feeders.sh);
# - dispatcher-drift-test and iwe-session-dispatcher: no installer, but every dispatcher
#   release rewrites their drop-in to point at ~/.iwe/dispatcher-releases/<commit>; in Nix
#   each release would need a deploy. They move once the release has a stable path.
# Long-running user services (code-tunnel, image-*, telegram-poller and others) are not
# timers and are out of scope.
#
# iwe-calendar-night-walk runs DS-my-strategy/scripts/overnight-auditor.sh. Until 14.12.2026
# it was a user unit named iwe-overnight-auditor, the same name as the system unit in
# modules/systemd-timers.nix that runs a different program (DS-autonomous-agents security
# audit); renamed on the pilot's decision (WP-627 Ф4).
#
# Fixed on the move (pilot, 14.12): iwe-stash-reaper ran OnBootSec=10min + OnUnitActiveSec=1d
# and stopped after 19.08.2026 (no reboot, next elapse "infinity"); now a calendar time. The
# activity collector's PYTHONPATH pointed at a fixed /nix/store path; now taken from pkgs.

{ pkgs, ... }:

{
  # tseren's user manager must run without a login for these timers to fire. Until now
  # this was a manual `loginctl enable-linger tseren`; declared here so a rebuilt host
  # keeps it.
  users.users.tseren.linger = true;

  systemd.user.units = {
    "club-publisher-poll.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=WP-568 Ф13: опрос фактов публикатора каждые 2 минуты

        [Timer]
        OnBootSec=3min
        OnUnitActiveSec=2min

        [Install]
        WantedBy=timers.target
      '';
    };
    "club-publisher-poll.service" = {
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=WP-568 Ф13: факты публикатора клуба -> Центр уведомлений

        [Service]
        Type=oneshot
        ExecStart=/run/current-system/sw/bin/python3 %h/IWE/DS-my-strategy/scripts/club-publisher-center-poll.py --config %h/.config/iwe/club-publisher-poll.conf --psql /run/current-system/sw/bin/psql
      '';
    };
    "code-tunnel-watchdog.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=VS Code tunnel watchdog timer (every 5 min)

        [Timer]
        OnBootSec=10min
        OnUnitActiveSec=5min
        Persistent=true

        [Install]
        WantedBy=timers.target
      '';
    };
    "code-tunnel-watchdog.service" = {
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=VS Code tunnel watchdog: restart code-tunnel.service when the relay is lost (2026-11-20)
        After=network.target

        [Service]
        Type=oneshot
        ExecStart=/run/current-system/sw/bin/bash /home/tseren/.local/bin/code-tunnel-watchdog.sh
        Environment=HOME=/home/tseren
        Environment=PATH=/run/current-system/sw/bin:/usr/bin:/bin
      '';
    };
    "iwe-agent-activity-collector.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=Timer — WP-417 Agent Activity Collector (раз в час, :05)
        Requires=iwe-agent-activity-collector.service

        [Timer]
        OnCalendar=*-*-* *:05:00
        Persistent=true

        [Install]
        WantedBy=timers.target
      '';
    };
    "iwe-agent-activity-collector.service" = {
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE WP-417 Agent Activity Collector — межхостовый сборщик активности (Ф-parallelism-2)
        After=network.target

        [Service]
        Type=oneshot
        ExecStart=/bin/bash /home/tseren/IWE/DS-my-strategy/scripts/wp417-agent-activity-collector.sh
        Environment=HOME=/home/tseren
        Environment=PYTHONPATH=${pkgs.python3Packages.psycopg2}/${pkgs.python3.sitePackages}
        Environment=PATH=/run/current-system/sw/bin:/usr/bin:/bin
        Environment=AGENT_ACTIVITY_HOST=tsekh-1
        EnvironmentFile=-%h/.iwe/panel.env
        StandardOutput=append:/home/tseren/IWE/DS-my-strategy/logs/agent-activity-collector.log
        StandardError=append:/home/tseren/IWE/DS-my-strategy/logs/agent-activity-collector.err.log

        [Install]
        WantedBy=default.target
      '';
    };
    "iwe-canon-dirty-early-warning.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=WP-538 canon dirty early warning, hourly
        [Timer]
        OnCalendar=*-*-* *:07:00
        Persistent=true
        [Install]
        WantedBy=timers.target
      '';
    };
    "iwe-canon-dirty-early-warning.service" = {
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=WP-538 early warning for a chronically dirty DS-my-strategy canon
        [Service]
        Type=oneshot
        Environment=PATH=/run/current-system/sw/bin:/usr/bin:/bin
        ExecStart=/bin/bash /home/tseren/IWE/DS-my-strategy/scripts/canon-dirty-early-warning.sh
      '';
    };
    "iwe-conn-sampler.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        # WP-544 Ф16: every five minutes (timers and daily CI runs are caught only at this cadence).
        [Unit]
        ConditionUser=tseren
        Description=WP-544 F16: Neon connection sample every five minutes

        [Timer]
        OnBootSec=2min
        OnUnitActiveSec=5min
        AccuracySec=30s

        [Install]
        WantedBy=timers.target
      '';
    };
    "iwe-conn-sampler.service" = {
      text = ''
        # WP-544 Ф16: user unit for Tsekh (~/.config/systemd/user/), installed by the pilot or with the pilot's permission.
        [Unit]
        ConditionUser=tseren
        Description=WP-544 F16: sample Neon aisystant connections per role (no secrets in journal)

        [Service]
        Type=oneshot
        UMask=0077
        Environment=IWE_SAMPLER_HOST=ep-dark-hall-ag8bo8lf.c-2.eu-central-1.aws.neon.tech
        Environment=IWE_SAMPLER_DB=learning
        Environment=IWE_SAMPLER_USER=iwe_conn_sampler
        Environment=IWE_SAMPLER_PWFILE=%h/.secrets/neon-conn-sampler.pw
        Environment=IWE_SAMPLER_BRANCH=aisystant/production
        Environment=IWE_SAMPLER_JOURNAL=%h/.local/state/iwe/neon-conn-sampler.jsonl
        Environment=PATH=/run/current-system/sw/bin
        ExecStartPre=/run/current-system/sw/bin/mkdir -p %h/.local/state/iwe
        ExecStart=/run/current-system/sw/bin/python3 -I %h/IWE/DS-my-strategy/scripts/neon-conn-sampler.py
      '';
    };
    "iwe-date-watchdog.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE Date Watchdog Timer (hourly)

        [Timer]
        OnCalendar=hourly
        Persistent=true

        [Install]
        WantedBy=timers.target
      '';
    };
    "iwe-date-watchdog.service" = {
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE Date Watchdog (WP-357)
        After=network.target

        [Service]
        Type=oneshot
        ExecStart=/bin/bash /home/tseren/IWE/DS-my-strategy/scripts/date-watchdog.sh --mode out-of-band
        Environment=HOME=/home/tseren
        Environment=PATH=/run/current-system/sw/bin:/usr/bin:/bin
        StandardOutput=append:/home/tseren/IWE/DS-my-strategy/logs/date-watchdog.log
        StandardError=append:/home/tseren/IWE/DS-my-strategy/logs/date-watchdog.err.log
      '';
    };
    "iwe-day-close-watchdog.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=WP-484 day close watchdog 23:30, re-check of yesterday at 06:50 before the 07:00 digest
        [Timer]
        OnCalendar=*-*-* 23:30:00
        OnCalendar=*-*-* 06:50:00 Asia/Nicosia
        Persistent=true
        [Install]
        WantedBy=timers.target
      '';
    };
    "iwe-day-close-watchdog.service" = {
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=WP-484 day close pipeline watchdog (dead man switch, alert-only)
        [Service]
        Type=oneshot
        Environment=PATH=/run/current-system/sw/bin:/usr/bin:/bin
        ExecStart=/bin/bash /home/tseren/IWE/DS-my-strategy/scripts/day-close-pipeline-watchdog.sh
      '';
    };
    "iwe-day-open.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=WP-484 day open pipeline 01:00 UTC (WP-627 F3: UTC, local 03:00 is skipped on the spring DST night)

        [Timer]
        OnCalendar=*-*-* 01:00:00 UTC
        Persistent=true

        [Install]
        WantedBy=timers.target
      '';
    };
    "iwe-day-open.service" = {
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=WP-484 day open pipeline
        OnFailure=iwe-day-open-alert.service

        [Service]
        Type=oneshot
        WorkingDirectory=/home/tseren/IWE/DS-my-strategy
        Environment=HOME=/home/tseren
        Environment=PATH=/run/current-system/sw/bin:/usr/bin:/bin
        Environment=IWE_PROCESS_HANDLER_TIMEOUT=900
        ExecStart=/bin/bash scripts/night-cycle-runner.sh

        # was drop-in iwe-day-open.service.d/governance.conf
        [Service]
        EnvironmentFile=%h/.config/iwe-governance.env
      '';
    };
    "iwe-day-open-watchdog.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=WP-484 day open watchdog 06:30
        [Timer]
        OnCalendar=*-*-* 06:30:00
        Persistent=true
        [Install]
        WantedBy=timers.target
      '';
    };
    "iwe-day-open-watchdog.service" = {
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=WP-484 day open pipeline watchdog (heartbeat check, alert-only)
        [Service]
        Type=oneshot
        Environment=HOME=/home/tseren
        Environment=PATH=/run/current-system/sw/bin:/usr/bin:/bin
        ExecStart=/bin/bash /home/tseren/IWE/DS-my-strategy/scripts/day-open-pipeline-watchdog.sh

        # was drop-in iwe-day-open-watchdog.service.d/governance.conf
        [Service]
        EnvironmentFile=%h/.config/iwe-governance.env
      '';
    };
    "iwe-grafana-info-batch.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=WP-625 informational alerts batch at 07:00 Cyprus time, retries at :10 and :20; the 20:00 run sends a missed batch and the heartbeat

        [Timer]
        OnCalendar=*-*-* 07,20:00,10,20:00 Asia/Nicosia
        Persistent=true

        [Install]
        WantedBy=timers.target
      '';
    };
    "iwe-grafana-info-batch.service" = {
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=WP-625 daily batch of informational Grafana alerts (07:00 Cyprus time)

        [Service]
        Type=oneshot
        WorkingDirectory=%h/IWE/DS-my-strategy
        Environment=PATH=/run/current-system/sw/bin:/usr/bin:/bin
        ExecStart=/run/current-system/sw/bin/python3 scripts/grafana-info-batch.py
        TimeoutStartSec=300
        UMask=0077
      '';
    };
    "iwe-knowledge-filter.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=WP-170 F22 — pre-sort of Extractor captures after the 09:00 and 21:00 feeds

        [Timer]
        OnCalendar=*-*-* 09:30:00 Europe/Nicosia
        OnCalendar=*-*-* 21:30:00 Europe/Nicosia
        Persistent=true

        [Install]
        WantedBy=timers.target
      '';
    };
    "iwe-knowledge-filter.service" = {
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=WP-170 F22 — two models judge new Extractor captures, marks are published

        [Service]
        Type=oneshot
        WorkingDirectory=/home/tseren/IWE/DS-my-strategy
        Environment=HOME=/home/tseren
        Environment=PATH=/home/tseren/.local/bin:/run/current-system/sw/bin:/usr/bin:/bin
        Environment=IWE_WORKSPACE=/home/tseren/IWE
        Environment=IWE_GOVERNANCE_REPO=DS-my-strategy
        ExecStart=/run/current-system/sw/bin/bash /home/tseren/IWE/DS-my-strategy/scripts/knowledge-filter-daily.sh
        # 150 records: 38 model calls, 4 at a time, up to 600 s each
        TimeoutStartSec=7200
        StandardOutput=journal
        StandardError=journal
      '';
    };
    "iwe-mcp-healthcheck.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE MCP Healthcheck Timer (Mon 05:00 UTC)

        [Timer]
        OnCalendar=Mon *-*-* 05:00:00
        Persistent=true

        [Install]
        WantedBy=timers.target
      '';
    };
    "iwe-mcp-healthcheck.service" = {
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE MCP Healthcheck (WP-357)
        After=network.target

        [Service]
        Type=oneshot
        ExecStart=/bin/bash /home/tseren/IWE/DS-my-strategy/scripts/mcp-healthcheck.sh
        Environment=HOME=/home/tseren
        Environment=PATH=/run/current-system/sw/bin:/usr/bin:/bin
        StandardOutput=append:/home/tseren/IWE/DS-my-strategy/logs/mcp-healthcheck.log
        StandardError=append:/home/tseren/IWE/DS-my-strategy/logs/mcp-healthcheck.err.log
      '';
    };
    "iwe-monthly-maintenance.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE Monthly Maintenance Timer (1st 03:00 UTC)

        [Timer]
        OnCalendar=*-*-01 03:00:00
        Persistent=true

        [Install]
        WantedBy=timers.target
      '';
    };
    "iwe-monthly-maintenance.service" = {
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE Monthly Maintenance (WP-357)
        After=network.target

        [Service]
        Type=oneshot
        ExecStart=/bin/bash /home/tseren/IWE/DS-my-strategy/scripts/monthly-maintenance.sh
        Environment=HOME=/home/tseren
        Environment=PATH=/run/current-system/sw/bin:/usr/bin:/bin
        StandardOutput=append:/home/tseren/IWE/DS-my-strategy/logs/monthly-maintenance.log
        StandardError=append:/home/tseren/IWE/DS-my-strategy/logs/monthly-maintenance.err.log
      '';
    };
    "iwe-notify-digest-drain.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=WP-568 notify digest drain at 07, 14, 21 + retries at :10, :20 (pilot 03.11, 04.11)

        [Timer]
        OnCalendar=*-*-* 07,14,21:00,10,20:00
        Persistent=true

        [Install]
        WantedBy=timers.target
      '';
    };
    "iwe-notify-digest-drain.service" = {
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=WP-568 notify digest drain (one Telegram digest, quiet 23:00-07:00)

        [Service]
        Type=oneshot
        WorkingDirectory=/home/tseren/IWE/DS-my-strategy
        Environment=HOME=/home/tseren
        Environment=PATH=/run/current-system/sw/bin:/usr/bin:/bin
        Environment=NOTIFY_DIGEST_ALIVE_H=14
        TimeoutStartSec=300
        ExecStart=/bin/bash scripts/notify-digest-drain.sh
      '';
    };
    "iwe-calendar-night-walk.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE calendar night walk timer (01:30 machine time; until 14.12.2026 iwe-overnight-auditor)

        [Timer]
        OnCalendar=*-*-* 01:30:00
        Persistent=true

        [Install]
        WantedBy=timers.target
      '';
    };
    "iwe-calendar-night-walk.service" = {
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE calendar night walk: DS-my-strategy overnight-auditor.sh (WP-357)
        After=network.target

        [Service]
        Type=oneshot
        ExecStart=/bin/bash /home/tseren/IWE/DS-my-strategy/scripts/overnight-auditor.sh
        Environment=HOME=/home/tseren
        Environment=PATH=/run/current-system/sw/bin:/usr/bin:/bin
        StandardOutput=append:/home/tseren/IWE/DS-my-strategy/logs/overnight-auditor.log
        StandardError=append:/home/tseren/IWE/DS-my-strategy/logs/overnight-auditor.err.log
      '';
    };
    "iwe-reminder-day-open.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE Reminder: Day Open Timer (08:00 MSK / 05:00 UTC)

        [Timer]
        OnCalendar=*-*-* 07:00:00
        Persistent=true

        [Install]
        WantedBy=timers.target
      '';
    };
    "iwe-reminder-day-open.service" = {
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE Reminder: Day Open (WP-357)
        After=network.target

        [Service]
        Type=oneshot
        ExecStart=/bin/bash /home/tseren/IWE/DS-my-strategy/scripts/remind-day-open.sh
        Environment=HOME=/home/tseren
        Environment=PATH=/run/current-system/sw/bin:/usr/bin:/bin
        StandardOutput=append:/home/tseren/IWE/DS-my-strategy/logs/remind-day-open.log
        StandardError=append:/home/tseren/IWE/DS-my-strategy/logs/remind-day-open.err.log
      '';
    };
    "iwe-reminder-deps-check.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE Reminder: Deps Check Timer (15th 10:00 MSK / 07:00 UTC)

        [Timer]
        OnCalendar=*-15 07:00:00
        Persistent=true

        [Install]
        WantedBy=timers.target
      '';
    };
    "iwe-reminder-deps-check.service" = {
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE Reminder: Deps Check (WP-357)
        After=network.target

        [Service]
        Type=oneshot
        ExecStart=/bin/bash /home/tseren/IWE/DS-my-strategy/scripts/remind-deps-check.sh
        Environment=HOME=/home/tseren
        Environment=PATH=/run/current-system/sw/bin:/usr/bin:/bin
        StandardOutput=append:/home/tseren/IWE/DS-my-strategy/logs/remind-deps-check.log
        StandardError=append:/home/tseren/IWE/DS-my-strategy/logs/remind-deps-check.err.log
      '';
    };
    "iwe-reminder-month-close.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE month-close reminder 07:00
        [Timer]
        OnCalendar=*-*-* 07:00:00
        Persistent=true
        [Install]
        WantedBy=timers.target
      '';
    };
    "iwe-reminder-month-close.service" = {
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE month-close reminder (script self-gates on first Monday)
        [Service]
        Type=oneshot
        ExecStart=/bin/bash /home/tseren/IWE/DS-my-strategy/scripts/remind-month-close.sh
      '';
    };
    "iwe-reminder-strategy-session.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE Reminder: Strategy Session Timer (Mon 09:00 MSK / 06:00 UTC)

        [Timer]
        OnCalendar=Mon *-*-* 06:00:00
        Persistent=true

        [Install]
        WantedBy=timers.target
      '';
    };
    "iwe-reminder-strategy-session.service" = {
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE Reminder: Strategy Session (WP-357)
        After=network.target

        [Service]
        Type=oneshot
        ExecStart=/bin/bash /home/tseren/IWE/DS-my-strategy/scripts/remind-strategy-session.sh
        Environment=HOME=/home/tseren
        Environment=PATH=/run/current-system/sw/bin:/usr/bin:/bin
        StandardOutput=append:/home/tseren/IWE/DS-my-strategy/logs/remind-strategy-session.log
        StandardError=append:/home/tseren/IWE/DS-my-strategy/logs/remind-strategy-session.err.log
      '';
    };
    "iwe-reminder-week-close.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE Reminder: Week Close Timer (Sun 20:00 MSK / 17:00 UTC)

        [Timer]
        OnCalendar=Sun *-*-* 17:00:00
        Persistent=true

        [Install]
        WantedBy=timers.target
      '';
    };
    "iwe-reminder-week-close.service" = {
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE Reminder: Week Close (WP-357)
        After=network.target

        [Service]
        Type=oneshot
        ExecStart=/bin/bash /home/tseren/IWE/DS-my-strategy/scripts/remind-week-close.sh
        Environment=HOME=/home/tseren
        Environment=PATH=/run/current-system/sw/bin:/usr/bin:/bin
        StandardOutput=append:/home/tseren/IWE/DS-my-strategy/logs/remind-week-close.log
        StandardError=append:/home/tseren/IWE/DS-my-strategy/logs/remind-week-close.err.log
      '';
    };
    "iwe-session-index-snapshot.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=WP-537 Ф7 — periodic sessions/00-index.md snapshot (every 10 min + jitter)

        [Timer]
        OnBootSec=2min
        OnUnitActiveSec=10min
        RandomizedDelaySec=90
        Persistent=true

        [Install]
        WantedBy=timers.target
      '';
    };
    "iwe-session-index-snapshot.service" = {
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=WP-537 Ф7 — session-index-snapshot.sh (fold session-index drafts into sessions/00-index.md)
        After=network.target

        [Service]
        Type=oneshot
        WorkingDirectory=/home/tseren/IWE/DS-my-strategy
        Environment=HOME=/home/tseren
        Environment=PATH=/run/current-system/sw/bin:/usr/bin:/bin
        ExecStart=/bin/bash /home/tseren/IWE/DS-my-strategy/scripts/session-index-snapshot.sh

        TimeoutStartSec=120
        StandardOutput=journal
        StandardError=journal

        # was drop-in iwe-session-index-snapshot.service.d/governance.conf
        [Service]
        EnvironmentFile=%h/.config/iwe-governance.env
      '';
    };
    "iwe-stash-reaper.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=WP-539 Ф2 — daily stash reaper run, independent of iwe-tsekh1-sync.timer

        [Timer]
        OnCalendar=*-*-* 04:20:00 UTC
        Persistent=true

        [Install]
        WantedBy=timers.target
      '';
    };
    "iwe-stash-reaper.service" = {
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=WP-539 Ф2 — quarantine-only stash reaper for DS-my-strategy (peer-session 2026-08-18-14-wp539-f2-implementation)
        After=network.target

        [Service]
        Type=oneshot
        WorkingDirectory=/home/tseren/IWE/DS-my-strategy
        Environment=HOME=/home/tseren
        Environment=PATH=/run/current-system/sw/bin:/usr/bin:/bin
        ExecStart=/bin/bash /home/tseren/IWE/DS-my-strategy/scripts/stash-reaper.sh

        TimeoutStartSec=120
        StandardOutput=journal
        StandardError=journal
      '';
    };
    "iwe-supervisor-tsekh1.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE Supervisor Tsekh1 Timer (every 6 hours, :45 UTC)

        # WP-627 (pilot, 15.12.2026): UTC instead of machine time, so the 03:00 local slot
        # does not vanish in the spring DST night (28.03.2027), and :45 so the night check
        # runs after the restic neon-dbs dump (01:00 UTC, ExecStartPre up to ~20 min): while
        # the dump runs ExecMainStartTimestamp is empty and the supervisor reports the backup
        # overdue. The supervisor defect itself is WP-545's. Period stays 6 h (catalog 21600).
        [Timer]
        OnCalendar=*-*-* 01,07,13,19:45:00 UTC
        Persistent=true

        [Install]
        WantedBy=timers.target
      '';
    };
    "iwe-supervisor-tsekh1.service" = {
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE Supervisor Tsekh1 — dead man's switch for the process catalog (WP-545)
        After=network.target

        [Service]
        Type=oneshot
        ExecStart=/bin/bash /home/tseren/IWE/DS-my-strategy/scripts/supervisor-tsekh1.sh
        Environment=HOME=/home/tseren
        Environment=PATH=/run/current-system/sw/bin:/usr/bin:/bin
        StandardOutput=append:/home/tseren/IWE/DS-my-strategy/logs/supervisor-tsekh1.log
        StandardError=append:/home/tseren/IWE/DS-my-strategy/logs/supervisor-tsekh1.err.log
      '';
    };
    "iwe-token-rotation-check.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE Token Rotation Check Timer (1st 04:00 UTC)

        [Timer]
        OnCalendar=*-*-01 04:00:00
        Persistent=true

        [Install]
        WantedBy=timers.target
      '';
    };
    "iwe-token-rotation-check.service" = {
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE Token Rotation Check (WP-357)
        After=network.target

        [Service]
        Type=oneshot
        ExecStart=/bin/bash /home/tseren/IWE/DS-my-strategy/scripts/token-rotation-check.sh
        Environment=HOME=/home/tseren
        Environment=PATH=/run/current-system/sw/bin:/usr/bin:/bin
        StandardOutput=append:/home/tseren/IWE/DS-my-strategy/logs/token-rotation-check.log
        StandardError=append:/home/tseren/IWE/DS-my-strategy/logs/token-rotation-check.err.log
      '';
    };
    "iwe-visionary-night.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=WP-622 F2 P6 — Visionary night completion 04:05 and 04:35 Europe/Nicosia (guide 02:45, issue deadline 05:00, Kamerdiner 07:00)

        [Timer]
        OnCalendar=*-*-* 04:05:00 Europe/Nicosia
        # second try after a one-off failure (network, gateway queue); after success it does nothing
        OnCalendar=*-*-* 04:35:00 Europe/Nicosia
        # A run missed at night is not repeated in the day: past 05:00 the evening issue stays.
        Persistent=false

        [Install]
        WantedBy=timers.target
      '';
    };
    "iwe-visionary-night.service" = {
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=WP-622 F2 P6 — night completion of the Visionary issue (guide quote, deadline 05:00)

        [Service]
        Type=oneshot
        WorkingDirectory=/home/tseren/IWE/DS-my-strategy
        Environment=HOME=/home/tseren
        Environment=PATH=/home/tseren/.local/bin:/run/current-system/sw/bin:/usr/bin:/bin
        # the strategy repo's commit hooks refuse to guess the governance repo
        Environment=IWE_WORKSPACE=/home/tseren/IWE
        Environment=IWE_GOVERNANCE_REPO=DS-my-strategy
        ExecStart=/run/current-system/sw/bin/python3 /home/tseren/IWE/DS-my-strategy/scripts/visionary-night.py
        TimeoutStartSec=1800
        StandardOutput=journal
        StandardError=journal
      '';
    };
    "vscode-remote-watchdog.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=VS Code remote access watchdog timer — every 3 minutes

        [Timer]
        OnBootSec=2min
        OnUnitActiveSec=3min
        AccuracySec=30
        Persistent=true

        [Install]
        WantedBy=timers.target
      '';
    };
    "vscode-remote-watchdog.service" = {
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=VS Code remote access watchdog (code-tunnel + code-server) on tsekh-1

        [Service]
        Type=oneshot
        WorkingDirectory=/home/tseren/IWE/DS-my-strategy/scripts
        Environment=HOME=/home/tseren
        Environment=PATH=/run/current-system/sw/bin:/usr/bin:/bin
        ExecStart=/bin/bash /home/tseren/IWE/DS-my-strategy/scripts/vscode-remote-watchdog.sh
        StandardOutput=journal
        StandardError=journal
        SyslogIdentifier=vscode-remote-watchdog
      '';
    };
    "iwe-day-open-alert.service" = {
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=WP-484 F64 day open OnFailure chain (alert -> bounded retry -> fallback delivery)

        [Service]
        Type=oneshot
        WorkingDirectory=/home/tseren/IWE/DS-my-strategy
        Environment=HOME=/home/tseren
        Environment=PATH=/run/current-system/sw/bin:/usr/bin:/bin
        ExecStart=/bin/bash /home/tseren/IWE/DS-my-strategy/scripts/day-open-alert.sh
      '';
    };
    "iwe-fpf-sync.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE FPF Sync Check Timer (daily 05:00, after night-cycle tsekh1-sync)

        [Timer]
        OnCalendar=*-*-* 05:00:00
        Persistent=true

        [Install]
        WantedBy=timers.target
      '';
    };
    "iwe-fpf-sync.service" = {
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE FPF Sync Check (weekly launchd on Mac ported to daily on tsekh-1)
        ConditionPathExists=%h/IWE/DS-my-strategy/scripts/fpf-sync-check.sh
        ConditionPathExists=%h/IWE/FPF/.git

        [Service]
        Type=oneshot
        WorkingDirectory=%h/IWE/DS-my-strategy
        Environment=HOME=%h
        Environment=PATH=/run/current-system/sw/bin:/usr/bin:/bin
        ExecStart=/run/current-system/sw/bin/flock -n /tmp/iwe-fpf-sync.lock /bin/bash scripts/fpf-sync-check.sh
        StandardOutput=append:%h/IWE/DS-my-strategy/logs/fpf-sync.log
        StandardError=append:%h/IWE/DS-my-strategy/logs/fpf-sync.err.log
      '';
    };
    "iwe-gate-sweep-watchdog.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE gate-bypass-guard sweep watchdog, every 2 hours (WP-7)

        [Timer]
        OnCalendar=*-*-* 00/2:11:00 UTC
        Unit=iwe-gate-sweep-watchdog.service
        Persistent=false
        AccuracySec=1min

        [Install]
        WantedBy=timers.target
      '';
    };
    "iwe-gate-sweep-watchdog.service" = {
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE watchdog for the gate-bypass-guard scheduled sweep (WP-7, no messages of its own)

        [Service]
        Type=oneshot
        WorkingDirectory=%h/IWE/DS-my-strategy
        ExecStart=/run/current-system/sw/bin/bash %h/IWE/DS-my-strategy/scripts/gate-sweep-watchdog.sh
        Environment=PATH=/run/current-system/sw/bin:/usr/bin:/bin
        TimeoutStartSec=120
        KillMode=control-group
        StandardOutput=journal
        StandardError=journal
      '';
    };
    "iwe-integration-review-facts.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE integration review fact collector, 00:05 UTC (WP-561 F117)

        [Timer]
        OnCalendar=*-*-* 00:05:00 UTC
        Unit=iwe-integration-review-facts.service
        Persistent=false
        AccuracySec=30s

        [Install]
        WantedBy=timers.target
      '';
    };
    "iwe-integration-review-facts.service" = {
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE integration review fact collector (WP-561 F117, no AI, no commits)
        After=network.target

        [Service]
        Type=oneshot
        WorkingDirectory=%h/IWE/DS-my-strategy
        ExecStart=/run/current-system/sw/bin/python3 %h/IWE/DS-my-strategy/scripts/integration-review-facts.py --sessions-root %h/IWE/MC-sessions
        Environment=PATH=/run/current-system/sw/bin:/usr/bin:/bin
        Environment=PYTHONDONTWRITEBYTECODE=1
        TimeoutStartSec=290
        KillMode=control-group
        StandardOutput=journal
        StandardError=journal
      '';
    };
    "iwe-integration-review-night.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE nightly integration review, 00:12 and 01:20 UTC, 06:08 local (WP-561 F117)

        [Timer]
        # after the fact collector (00:05), before day open (01:00)
        OnCalendar=*-*-* 00:12:00 UTC
        # second try after a one-off failure; after success it does nothing
        OnCalendar=*-*-* 01:20:00 UTC
        # third try after the weekly Claude limit resets (Sunday 06:00 local time; both
        # night tries failed on it 27.12). Local time like the 07:00 morning message, so
        # summer time does not put it after the message; the program stops at 06:40 local
        OnCalendar=*-*-* 06:08:00 Europe/Helsinki
        Unit=iwe-integration-review-night.service
        # a night missed is not repeated in the day: the morning message says so
        Persistent=false
        AccuracySec=30s

        [Install]
        WantedBy=timers.target
      '';
    };
    "iwe-integration-review-night.service" = {
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE nightly integration review by Claude with read-only file tools (WP-561 F117)
        After=network.target

        [Service]
        Type=oneshot
        WorkingDirectory=%h/IWE/DS-my-strategy
        ExecStart=/run/current-system/sw/bin/python3 %h/IWE/DS-my-strategy/scripts/integration-review-night.py
        Environment=HOME=%h
        Environment=PATH=%h/.local/bin:/run/current-system/sw/bin:/usr/bin:/bin
        # the strategy repo's commit hooks refuse to guess the governance repo
        Environment=IWE_WORKSPACE=%h/IWE
        Environment=IWE_GOVERNANCE_REPO=DS-my-strategy
        # two model answers of up to 25 minutes, inputs and publication
        TimeoutStartSec=3900
        KillMode=control-group
        StandardOutput=journal
        StandardError=journal
      '';
    };
    "iwe-integration-review-period.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE monthly and yearly integration review (WP-637 F11)

        [Timer]
        # the month that has ended, after the last try of the nightly review (06:08 local);
        # the 2nd is a second try, after success it does nothing
        OnCalendar=*-*-01,02 05:10:00 UTC
        # the year, before the yearly strategy session of 31 December
        OnCalendar=*-12-30,31 05:10:00 UTC
        Unit=iwe-integration-review-period.service
        Persistent=true
        AccuracySec=1min

        [Install]
        WantedBy=timers.target
      '';
    };
    "iwe-integration-review-period.service" = {
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE monthly and yearly integration review by Claude with read-only file tools (WP-637 F11)
        After=network.target

        [Service]
        Type=oneshot
        WorkingDirectory=%h/IWE/DS-my-strategy
        ExecStart=/run/current-system/sw/bin/python3 %h/IWE/DS-my-strategy/scripts/integration-review-period.py
        # AISYSTANT_PG_URL for read-only totals; without it the review says that there are none
        EnvironmentFile=-%h/.secrets/lms-wg.env
        Environment=HOME=%h
        Environment=PATH=%h/.local/bin:/run/current-system/sw/bin:/usr/bin:/bin
        # the strategy repo's commit hooks refuse to guess the governance repo
        Environment=IWE_WORKSPACE=%h/IWE
        Environment=IWE_GOVERNANCE_REPO=DS-my-strategy
        # two model answers of up to 25 minutes, inputs and publication
        TimeoutStartSec=3900
        KillMode=control-group
        StandardOutput=journal
        StandardError=journal
      '';
    };
    "iwe-maintenance-cycle.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE maintenance observation before Day Open (WP-545)

        [Timer]
        OnCalendar=*-*-* 02:40:00 Europe/Nicosia
        Unit=iwe-maintenance-cycle.service
        Persistent=false
        AccuracySec=1min

        [Install]
        WantedBy=timers.target
      '';
    };
    "iwe-maintenance-cycle.service" = {
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE maintenance observation (WP-545, no repair execution)
        After=network.target

        [Service]
        Type=oneshot
        WorkingDirectory=%h/IWE/DS-my-strategy
        ExecStart=/run/current-system/sw/bin/python3 %h/IWE/DS-my-strategy/scripts/maintenance-cycle.py run --invocation service
        Environment=IWE_ROOT=%h/IWE
        Environment=IWE_GOVERNANCE_REPO=DS-my-strategy
        Environment=PATH=/run/current-system/sw/bin:/usr/bin:/bin
        Environment=PYTHONDONTWRITEBYTECODE=1
        TimeoutStartSec=180
        KillMode=control-group
        StandardOutput=journal
        StandardError=journal

        [Install]
        WantedBy=default.target
      '';
    };
    "iwe-repositories-registry-check.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE daily check of the repositories registry against GitHub (WP-604)

        [Timer]
        OnCalendar=*-*-* 02:20:00 Europe/Nicosia
        Unit=iwe-repositories-registry-check.service
        Persistent=true
        AccuracySec=1min

        [Install]
        WantedBy=timers.target
      '';
    };
    "iwe-repositories-registry-check.service" = {
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE repositories registry check (WP-604, no messages of its own)

        [Service]
        Type=oneshot
        WorkingDirectory=%h/IWE/DS-my-strategy
        ExecStart=/run/current-system/sw/bin/python3 %h/IWE/DS-my-strategy/scripts/repositories-registry.py watch
        Environment=PATH=/run/current-system/sw/bin:/usr/bin:/bin
        Environment=PYTHONDONTWRITEBYTECODE=1
        TimeoutStartSec=300
        KillMode=control-group
        StandardOutput=journal
        StandardError=journal
      '';
    };
    "iwe-secretary.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=Check IWE Secretary context every five minutes

        [Timer]
        OnStartupSec=1min
        OnUnitActiveSec=5min
        AccuracySec=5s
        Unit=iwe-secretary.service

        [Install]
        WantedBy=timers.target
      '';
    };
    "iwe-secretary.service" = {
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE Secretary current-context advice

        [Service]
        Type=oneshot
        ExecStart=%h/.local/bin/iwe-secretary tick
        UMask=0077
        TimeoutStartSec=60
        NoNewPrivileges=true
      '';
    };
    "iwe-secretary-apple.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE Secretary apple collection schedule

        [Timer]
        OnBootSec=1min
        OnUnitInactiveSec=15min
        AccuracySec=15s
        Persistent=true

        [Install]
        WantedBy=timers.target
      '';
    };
    "iwe-secretary-apple.service" = {
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE Secretary apple collection
        After=network-online.target
        Wants=network-online.target

        [Service]
        Type=oneshot
        ExecStart=%h/.local/lib/iwe-secretary/current/scripts/secretary-health-run.sh apple
        UMask=0077
        TimeoutStartSec=15min
        Nice=5
        NoNewPrivileges=true
      '';
    };
    "iwe-secretary-history.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE Secretary history collection schedule

        [Timer]
        OnBootSec=2min
        OnUnitInactiveSec=1min
        AccuracySec=15s
        Persistent=true

        [Install]
        WantedBy=timers.target
      '';
    };
    "iwe-secretary-history.service" = {
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE Secretary history collection
        After=network-online.target
        Wants=network-online.target

        [Service]
        Type=oneshot
        ExecStart=%h/.local/lib/iwe-secretary/current/scripts/secretary-health-run.sh oura backfill --max-windows 128 --window-days 31
        UMask=0077
        TimeoutStartSec=30min
        Nice=10
        NoNewPrivileges=true
      '';
    };
    "iwe-secretary-oura.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE Secretary oura collection schedule

        [Timer]
        OnBootSec=1min
        OnUnitInactiveSec=15min
        AccuracySec=15s
        Persistent=true

        [Install]
        WantedBy=timers.target
      '';
    };
    "iwe-secretary-oura.service" = {
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE Secretary oura collection
        After=network-online.target
        Wants=network-online.target

        [Service]
        Type=oneshot
        ExecStart=%h/.local/lib/iwe-secretary/current/scripts/secretary-health-run.sh oura current
        UMask=0077
        TimeoutStartSec=15min
        Nice=5
        NoNewPrivileges=true
      '';
    };
    "notification-center-monitor.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=Check Notification Center's scheduled delivery summary

        [Timer]
        OnCalendar=*-*-* *:10,40:00 UTC
        Persistent=true

        [Install]
        WantedBy=timers.target
      '';
    };
    "notification-center-monitor.service" = {
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=WP-568 Notification Center delivery-cap alert
        After=network-online.target

        [Service]
        Type=oneshot
        Environment=PATH=/run/current-system/sw/bin:/usr/bin:/bin
        ExecStart=/run/current-system/sw/bin/python3 %h/.local/lib/notification-center-monitor/notification-center-monitor.py
        TimeoutStartSec=70
        UMask=0077
      '';
    };
    "notify-admission-janitor.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=WP-538 Ф3 — periodic admission-queue sweep, independent of any producer's own admission calls

        [Timer]
        OnBootSec=5min
        OnUnitActiveSec=10min
        Persistent=true

        [Install]
        WantedBy=timers.target
      '';
    };
    "notify-admission-janitor.service" = {
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=WP-538 Ф3 — notify-admission-janitor run (peer-session 2026-09-02-09-wp538-admission-gate-coverage-design)
        After=network.target

        [Service]
        Type=oneshot
        WorkingDirectory=/home/tseren/IWE/DS-my-strategy
        Environment=HOME=/home/tseren
        Environment=PATH=/run/current-system/sw/bin:/usr/bin:/bin
        ExecStart=/bin/bash /home/tseren/IWE/DS-my-strategy/scripts/notify-admission-janitor.sh

        TimeoutStartSec=60
        StandardOutput=journal
        StandardError=journal
      '';
    };
    "rhetoric-miner.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        # rhetoric-miner.timer — systemd timer для tsekh-1
        # Запуск в 02:00 МСК (23:00 UTC)
        #
        # Install: см. rhetoric-miner.service

        [Unit]
        ConditionUser=tseren
        Description=Timer for PACK-rhetoric M-RM night miner
        Requires=rhetoric-miner.service

        [Timer]
        OnCalendar=*-*-* 23:00:00 UTC
        RandomizedDelaySec=300
        Persistent=true

        [Install]
        WantedBy=timers.target
      '';
    };
    "rhetoric-miner.service" = {
      text = ''
        # rhetoric-miner.service — user systemd unit для tsekh-1
        # see DP.SC.149, DP.AISYS.013 §4.9 (M-RM)
        # WP-200 Ф7: user-unit (как overnight-auditor/scout), не system-unit. peer-session 2026-05-29-29.
        #
        # Install on tsekh-1 (как пользователь tseren, linger=yes):
        #   mkdir -p ~/.config/systemd/user
        #   cp rhetoric-miner.service ~/.config/systemd/user/
        #   cp rhetoric-miner.timer ~/.config/systemd/user/
        #   systemctl --user daemon-reload
        #   systemctl --user enable --now rhetoric-miner.timer
        #
        # Manual trigger:
        #   systemctl --user start rhetoric-miner.service
        #
        # Logs:
        #   journalctl --user -u rhetoric-miner.service -n 100

        [Unit]
        ConditionUser=tseren
        Description=PACK-rhetoric M-RM night miner (DP.SC.149)
        After=network.target

        [Service]
        Type=oneshot
        WorkingDirectory=%h/IWE/PACK-rhetoric
        ExecStart=/bin/bash %h/IWE/PACK-rhetoric/scripts/rhetoric-miner.sh
        StandardOutput=append:%h/IWE/PACK-rhetoric/scripts/logs/systemd-stdout.log
        StandardError=append:%h/IWE/PACK-rhetoric/scripts/logs/systemd-stderr.log
        Environment="PATH=%h/.local/bin:/run/current-system/sw/bin:/usr/local/bin:/usr/bin:/bin"
        Environment="RHETORIC_SINCE=2026-01-01"
        Environment="ANTHROPIC_BASE_URL=https://iwe-llm-proxy-production.up.railway.app"
        EnvironmentFile=-%h/.iwe/.proxy-env

        [Install]
        WantedBy=default.target
      '';
    };
    # WP-627 Ф7 (peer-session 2026-12-14-06): daily reconciliation of tsekh-1 with the clock
    # registry (DS-my-strategy calendar/process-catalog.yaml, entry clock-reconcile-tsekh1).
    # Hand-placed on 14.12, moved here on 15.12 (pilot); the DS-my-strategy deploy/systemd copy
    # is gone. 06:00 machine time is outside the 03:00-03:59 DST window.
    "iwe-clock-reconcile.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE clock reconciliation timer (daily 06:00 machine time, WP-627 Ф7)

        [Timer]
        OnCalendar=*-*-* 06:00:00
        Persistent=true

        [Install]
        WantedBy=timers.target
      '';
    };
    "iwe-clock-reconcile.service" = {
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE clock reconciliation of tsekh-1 with the clock registry (WP-627 Ф7)
        After=network-online.target

        [Service]
        Type=oneshot
        ExecStart=/bin/bash /home/tseren/IWE/DS-my-strategy/scripts/clock-reconcile.sh
        Environment=HOME=/home/tseren
        Environment=PATH=/run/current-system/sw/bin:/usr/bin:/bin
        StandardOutput=append:/home/tseren/IWE/DS-my-strategy/logs/clock-reconcile.log
        StandardError=append:/home/tseren/IWE/DS-my-strategy/logs/clock-reconcile.err.log
      '';
    };
  };
}
