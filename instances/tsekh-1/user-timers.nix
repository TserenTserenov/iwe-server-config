# SPDX-License-Identifier: Apache-2.0
#
# instances/tsekh-1/user-timers.nix — hand-made user timers of tseren, now declared here.
#
# WP-627 Ф4 (pilot decision 14.12.2026): timers that lived as hand-placed files in
# ~/.config/systemd/user on tsekh-1 are copied here verbatim, as user units under the same
# names. Five of them also have a byte-identical copy in DS-my-strategy, which nothing
# installs automatically (scripts/systemd/iwe-stash-reaper.*, iwe-visionary-night.*,
# iwe-grafana-info-batch.*, deploy/systemd/iwe-supervisor-tsekh1.*,
# inbox/WP-544/iwe-conn-sampler.*); which copy is the source is an open pilot decision. They stay user units on purpose: the
# process catalog (DS-my-strategy/calendar/process-catalog.yaml, systemd_scope: user),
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
# Not here yet (14.12, decision on each group is the pilot's):
# - installed by a script that would put its home copy back: ledger-publish and wp-*
#   (DS-autonomous-agents systemd/install-systemd.sh), extractor-git-diff-feed
#   (FMT-exocortex-template update.sh, setup-extractor-feeders.sh);
# - only a unit file in a repository, copied by hand, no installer: iwe-fpf-sync,
#   iwe-secretary*, notify-admission-janitor (DS-my-strategy scripts/systemd),
#   iwe-gate-sweep-watchdog, iwe-maintenance-cycle (DS-my-strategy deploy/systemd),
#   rhetoric-miner (PACK-rhetoric);
# - installer not found: dispatcher-drift-test and iwe-session-dispatcher (drop-in pinned
#   to a release in ~/.iwe/dispatcher-releases), notification-center-monitor (link into
#   ~/.local/lib).
# Long-running user services (code-tunnel, image-*, telegram-poller and others) are not
# timers and are out of scope.
#
# iwe-overnight-auditor here is the calendar night walk (DS-my-strategy); the system unit
# of the same name in modules/systemd-timers.nix is a different program. Renaming is a
# separate step of WP-627 Ф4.

{ ... }:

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
        Environment=PYTHONPATH=/nix/store/fqkyx446awzhkmglm2l32013dzdn27y8-python3.12-psycopg2-2.9.10/lib/python3.12/site-packages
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
        Description=WP-484 day close watchdog 23:30
        [Timer]
        OnCalendar=*-*-* 23:30:00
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
        Description=WP-625 informational alerts batch at 07:00 and 20:00 Cyprus time, retries at :10 and :20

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
        Description=WP-625 batch of informational Grafana alerts (07:00 and 20:00 Cyprus time)

        [Service]
        Type=oneshot
        WorkingDirectory=%h/IWE/DS-my-strategy
        Environment=PATH=/run/current-system/sw/bin:/usr/bin:/bin
        ExecStart=/run/current-system/sw/bin/python3 scripts/grafana-info-batch.py
        TimeoutStartSec=300
        UMask=0077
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
    "iwe-overnight-auditor.timer" = {
      wantedBy = [ "timers.target" ];
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE Overnight Auditor Timer (01:30 UTC)

        [Timer]
        OnCalendar=*-*-* 01:30:00
        Persistent=true

        [Install]
        WantedBy=timers.target
      '';
    };
    "iwe-overnight-auditor.service" = {
      text = ''
        [Unit]
        ConditionUser=tseren
        Description=IWE Overnight Auditor (WP-357)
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
        OnBootSec=10min
        OnUnitActiveSec=1d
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
        Description=IWE Supervisor Tsekh1 Timer (every 6 hours)

        [Timer]
        OnCalendar=*-*-* 03,09,15,21:00:00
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
  };
}
