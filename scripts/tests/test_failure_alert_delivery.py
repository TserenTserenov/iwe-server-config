"""Exercise the actual Nix alert shell body without building or activating NixOS."""

import os
import re
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

MODULE = Path(__file__).resolve().parents[2] / "modules/systemd-timers.nix"


class AlertTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        (self.root / "bin").mkdir()
        notify = self.root / "bin/notify"
        notify.write_text("""#!/bin/bash
printf '%s|%s|%s\\n' "${TELEGRAM_NEEDS_DECISION:-}" "${TELEGRAM_ACTION:-}" "$*" >> "$CALLS"
echo "iwe-notify: outcome=${OUTCOME:-deferred}"
exit "${NOTIFY_RC:-0}"
""")
        notify.chmod(0o755)
        payment = self.root / "bin/payment"
        payment.write_text('#!/bin/bash\necho payment >> "$CALLS"\nexit 1\n')
        payment.chmod(0o755)
        curl = self.root / "bin/curl"
        curl.write_text('#!/bin/bash\necho raw-curl >> "$CALLS"\nexit 0\n')
        curl.chmod(0o755)
        text = MODULE.read_text()
        body = text.split("alertScript = pkgs.writeShellScript \"iwe-alert\" ''", 1)[
            1
        ].split("\n  '';", 1)[0]
        body = re.sub(r"\$\{pkgs\.[\w-]+\}/bin/", "", body)
        body = body.replace("${serverNotify}", str(notify)).replace(
            "${paymentRegistryAlert}", str(payment)
        )
        body = body.replace("''${", "${")
        self.assertNotIn("${pkgs.", body)
        self.script = self.root / "alert"
        self.script.write_text(body)
        self.env = {
            **os.environ,
            "HOME": str(self.root),
            "CALLS": str(self.root / "calls"),
            "PATH": str(self.root / "bin") + ":" + os.environ["PATH"],
            "TELEGRAM_TEAM_CHAT_ID": "",
            "TELEGRAM_BOT_TOKEN": "test",
            "TELEGRAM_CHAT_ID": "test",
        }
        self.state = self.root / "IWE/.claude/state/failure-alert"
        self.unit = "iwe-test.service"

    def run_alert(self, unit=None, **extra):
        return subprocess.run(
            ["bash", str(self.script), unit or self.unit],
            env={**self.env, **extra},
            text=True,
            capture_output=True,
            check=False,
        )

    def calls(self):
        return (self.root / "calls").read_text()

    def seed_urgent(self):
        self.state.mkdir(parents=True, exist_ok=True)
        now = int(time.time())
        (self.state / (self.unit + ".log")).write_text(f"{now - 1000}\n{now - 500}\n")

    def test_routine_failure_is_explicitly_non_actionable_and_has_no_raw_retry(self):
        result = self.run_alert()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("0|пока ничего|iwe-failure-alert", self.calls())
        self.assertNotIn("raw-curl", self.calls())

    def test_urgent_has_action_and_acceptance_advances_cooldown(self):
        self.seed_urgent()
        result = self.run_alert(OUTCOME="sent")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("1|Что делать: открыть новую беседу", self.calls())
        self.assertTrue((self.state / (self.unit + ".urgent")).is_file())
        self.assertNotIn("raw-curl", self.calls())

    def test_failed_or_ambiguous_delivery_does_not_advance_or_send_again(self):
        self.seed_urgent()
        result = self.run_alert(OUTCOME="skipped", NOTIFY_RC="2")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.state / (self.unit + ".urgent")).exists())
        self.assertEqual(self.calls().count("iwe-failure-alert"), 1)
        self.assertNotIn("raw-curl", self.calls())

    def test_minute_job_writes_one_accepted_digest_line_per_failure_chain(self):
        unit = "lms-identity-etl.service"
        self.assertNotEqual(self.run_alert(unit, OUTCOME="skipped", NOTIFY_RC="2").returncode, 0)
        self.assertEqual(self.run_alert(unit).returncode, 0)
        self.assertEqual(self.run_alert(unit).returncode, 0)
        self.assertEqual(self.calls().count("iwe-failure-alert"), 2)
        # A pause longer than the chain window starts a new chain with its own line.
        (self.state / (unit + ".log")).write_text(f"{int(time.time()) - 5000}\n")
        self.assertEqual(self.run_alert(unit).returncode, 0)
        self.assertEqual(self.calls().count("iwe-failure-alert"), 3)

    def test_other_jobs_keep_a_digest_line_per_failure(self):
        self.run_alert()
        self.run_alert()
        self.assertEqual(self.calls().count("iwe-failure-alert"), 2)

    def test_payment_handler_failure_has_no_second_personal_attempt(self):
        result = self.run_alert("payment-registry-sync-payment.service")
        self.assertEqual(result.returncode, 1)
        self.assertEqual(self.calls(), "payment\n")


if __name__ == "__main__":
    unittest.main()
