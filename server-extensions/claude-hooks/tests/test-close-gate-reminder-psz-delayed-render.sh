#!/usr/bin/env bash
# WP-561 F110, И-65 (live case 18.12, Tsekh): the pilot wrote «Андрею отправил, давай
# тут ПСЗ», the agent ran the subagent check and only then started the close; the
# reflection question was asked anyway. Cause: the hook did not recognise the form, so
# no skip was recorded. The record has no time window: once written, a render started
# much later must still skip the question.
# Chain under test: close-gate-reminder.sh (UserPromptSubmit) -> close_obligation.py
# record-intent -> other messages and a long pause -> session-reflection-render.sh.
# Also (review 21.12): every message of the hook comes in the UserPromptSubmit envelope
# Claude Code delivers; the option В warning is silent once a skip is recorded and is
# added next to a close word; a filter without the verdict mode still finds a whole «ПСЗ».
# Everything runs in a temporary IWE_ROOT / IWE_RUNTIME_DIR; the only path outside it is
# the hook's /tmp/iwe-close-intent sentinel of a random test session id, removed after.
# Usage: bash test-close-gate-reminder-psz-delayed-render.sh [hook] [governance scripts dir]
set -euo pipefail
HOOK="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/close-gate-reminder.sh}"
GOV_SCRIPTS="${2:-$HOME/IWE/DS-my-strategy/scripts}"
PYTHONDONTWRITEBYTECODE=1 python3 - "$HOOK" "$GOV_SCRIPTS" <<'PY'
import datetime
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
import uuid
from pathlib import Path

HOOK, GOV_SCRIPTS = (Path(value).resolve(strict=True) for value in sys.argv[1:])
# close_obligation.py and its siblings, the render handler and what it sources.
GOV_FILES = ("close_obligation.py", "session_local_release.py", "close_expect.py",
             "lib/ledger_path.py", "lib/ledger-event-diff.py", "session_hours.py",
             "processes/handlers/session-reflection-render.sh", "lib/governance-repo-path.sh",
             "lib/harness-session-resolver.sh", "lib/session-reflection-diagnostics.sh")
PSZ_CONTEXT = "«ПСЗ» (CLAUDE.md §9)"
MISS_CONTEXT = "не распознано как команда"
# A filter from before the verdict mode: it reads an unknown flag as a transcript path
# and prints nothing; every other mode is the real filter.
OLD_FILTER = """import runpy, sys
if sys.argv[1:] == ["--shorthand-verdict"]:
    sys.exit(0)
sys.argv[0] = {real!r}
runpy.run_path({real!r}, run_name="__main__")
"""


class DelayedRenderAfterShorthand(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="f110-delayed-")
        self.addCleanup(temporary.cleanup)
        # Resolved: close_obligation.py refuses semaphore paths with a symlink in them.
        self.root = Path(temporary.name).resolve()
        scripts = self.root / "DS-my-strategy/scripts"
        for name in GOV_FILES:
            (scripts / name).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(GOV_SCRIPTS / name, scripts / name)
        stub = scripts / "ledger-append.sh"
        stub.write_text("#!/bin/bash\nexit 0\n")
        stub.chmod(0o755)
        self.render = scripts / "processes/handlers/session-reflection-render.sh"
        (self.root / ".iwe-runtime").mkdir()
        self.env = {key: value for key, value in os.environ.items()
                    if not key.startswith(("IWE_", "CLAUDE_", "GIT_"))}
        self.env.update(IWE_ROOT=str(self.root), CLAUDE_PROJECT_DIR=str(self.root),
                        IWE_RUNTIME_DIR=str(self.root / ".iwe-runtime"),
                        IWE_LEDGER_DIR=str(self.root / "ledger"),
                        IWE_PROCESS_CARDS_DIR=str(self.root / "cards"),
                        PYTHONDONTWRITEBYTECODE="1")
        self.hook = HOOK
        self.new_conversation()

    def new_conversation(self):
        self.sid = "f110-" + uuid.uuid4().hex
        digest = hashlib.sha256(self.sid.encode()).hexdigest()[:32]
        self.intent = self.root / ".iwe-runtime/close-intent-records" / (digest + ".json")
        self.obligation = self.root / ".iwe-runtime/close-obligation" / (digest + ".json")
        sentinel_dir = Path("/tmp/iwe-close-intent")
        self.sentinel = sentinel_dir / (self.sid + ".flag")
        for leftover in (self.sentinel, sentinel_dir / (self.sid + ".pending-reflection")):
            self.addCleanup(leftover.unlink, missing_ok=True)

    def run_hook(self, prompt):
        """The hook's one JSON object ({} when it prints nothing)."""
        result = subprocess.run(["/bin/bash", str(self.hook)],
                                input=json.dumps({"prompt": prompt, "session_id": self.sid}),
                                text=True, capture_output=True, env=self.env, cwd=self.root, timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout) if result.stdout.strip() else {}

    def outputs(self, prompt):
        """(delivered, undelivered): the envelope text Claude Code gives the agent, and the
        top-level text it ignores (review 21.12: the texts not fit for delivery stay there)."""
        output = self.run_hook(prompt)
        envelope = output.get("hookSpecificOutput") or {}
        if envelope:
            self.assertEqual(envelope.get("hookEventName"), "UserPromptSubmit")
        return envelope.get("additionalContext", ""), output.get("additionalContext", "")

    def context(self, prompt):
        """The delivered text of a shorthand message, which has nothing undelivered."""
        delivered, undelivered = self.outputs(prompt)
        self.assertEqual(undelivered, "")
        return delivered

    def run_render(self, *, direct):
        payload = {"run_id": "quick-close-WP-561-" + uuid.uuid4().hex[:8], "owner_session_id": self.sid,
                   "retry_of_run_id": None, "input": {"wp": "WP-561"},
                   "results": {"gather-session-facts": {"wp": "WP-561", "reflection_due": True,
                                                        "hours_due": False, "duration_known": False}}}
        env = dict(self.env)
        if direct:
            env["CLAUDE_CODE_SESSION_ID"] = self.sid  # the conversation that typed the phrase
        result = subprocess.run(["/bin/bash", str(self.render)], input=json.dumps(payload),
                                text=True, capture_output=True, env=env, cwd=self.root, timeout=60)
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout)

    def record(self):
        return json.loads(self.intent.read_text())

    def test_skip_said_long_before_the_close_still_skips_the_question(self):
        self.assertIn(PSZ_CONTEXT, self.context("Андрею отправил, давай тут ПСЗ"))
        self.assertEqual({k: self.record()[k] for k in ("skip_reflection", "raw_text", "tail_present", "consumed")},
                         {"skip_reflection": True, "raw_text": "", "tail_present": False, "consumed": False})
        self.assertFalse(self.obligation.exists(), "«ПСЗ» must not arm the close before the check")
        self.assertFalse(self.sentinel.exists())

        # The subagent check and fixes: other messages, a hand-back, then the close word.
        self.assertEqual(self.run_hook("поправь ссылку в карточке и проверь ещё раз"), {})
        self.run_hook('<agent-message from="a1">[Subagent hand-back] проверка прошла</agent-message>')
        self.run_hook("закрывай")
        self.assertTrue(self.record()["skip_reflection"], "a bare close word erased the recorded skip")
        # Hours of work between the word and the runner start.
        record = self.record()
        hours_ago = datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(hours=3)
        record["sentinel_ts"] = hours_ago.strftime("%Y-%m-%dT%H:%M:%SZ")
        self.intent.write_text(json.dumps(record))

        first = self.run_render(direct=True)
        self.assertEqual((first.get("reflection_skipped"), first["question_mode"], first["digest_text"]),
                         (True, "none", ""))
        # A retried run reads the same conversation through the run card's owner.
        again = self.run_render(direct=False)
        self.assertEqual((again.get("reflection_skipped"), again["question_mode"]), (True, "none"))

    def test_shorthand_texts_come_in_the_user_prompt_submit_envelope(self):
        for prompt, words in (("ПСЗ", PSZ_CONTEXT), ("доделай. СЗ", "«СЗ» в конце поручения"),
                              ("объясни тут ПСЗ", MISS_CONTEXT)):
            with self.subTest(prompt=prompt):
                self.new_conversation()
                self.assertIn(words, self.context(prompt))

    def test_other_texts_keep_mains_undelivered_form(self):
        # Review 21.12: not fit for delivery yet (the push warning misled in 19 of 19 live
        # cases), so they stay top-level, as on main.
        for prompt, words in (("закрывай", "Session Close"), ("заливай", "ПРЕДУПРЕЖДЕНИЕ"),
                              ("не закрывай", "снято пилотом"),
                              ("закрывай в обход раннера", "В ОБХОД раннера"), ("итоги дня", "run-protocol")):
            with self.subTest(prompt=prompt):
                self.new_conversation()
                delivered, undelivered = self.outputs(prompt)
                self.assertEqual(delivered, "")
                self.assertIn(words, undelivered)

    def test_mention_only_warns_and_the_question_is_still_asked(self):
        self.assertIn(MISS_CONTEXT, self.context("объясни тут ПСЗ"))
        self.assertFalse(self.intent.exists(), "a mention recorded a reflection skip")
        self.assertFalse(self.obligation.exists())
        rendered = self.run_render(direct=True)
        self.assertEqual((rendered.get("reflection_skipped"), rendered["question_mode"]), (None, "reflection"))

    def test_no_warning_once_this_conversation_has_a_recorded_skip(self):
        self.context("Андрею отправил, давай тут ПСЗ")
        self.assertEqual(self.context("ну так что с ПСЗ, доделывай"), "")
        self.assertEqual(self.outputs("закрывай ПСЗ")[0], "")
        self.assertTrue(self.record()["skip_reflection"])

    def test_close_word_with_an_unknown_shorthand_form_arms_and_warns(self):
        # The close text stays undelivered as on main; only the warning is delivered.
        delivered, undelivered = self.outputs("закрывай ПСЗ")
        self.assertIn(MISS_CONTEXT, delivered)
        self.assertIn("Session Close", undelivered)
        self.assertTrue(self.obligation.exists())

    def test_unrecognised_form_with_an_explicit_skip_phrase_does_not_warn(self):
        # «без рефлексии» records the skip on its own; telling the agent it was not
        # recorded would be false.
        self.assertEqual(self.run_hook("ПСЗ и скажи, что дальше, без рефлексии"), {})
        self.assertTrue(self.record()["skip_reflection"])

    def test_filter_without_the_verdict_mode_still_finds_a_whole_psz(self):
        hooks = self.root / "old/.claude/hooks"
        shutil.copytree(HOOK.parent / "lib", hooks / "lib")
        shutil.copytree(HOOK.parent.parent / "lib", hooks.parent / "lib")
        shutil.copy(HOOK, hooks / HOOK.name)
        real = str(HOOK.parent / "a12-unsolicited-close.py")
        (hooks / "a12-unsolicited-close.py").write_text(OLD_FILTER.format(real=real))
        self.hook = hooks / HOOK.name
        self.assertIn(PSZ_CONTEXT, self.context("ПСЗ"))
        self.assertTrue(self.record()["skip_reflection"])

    def test_recognition_log_has_one_line_per_message(self):
        self.run_hook("Андрею отправил, давай тут ПСЗ")
        self.run_hook("объясни тут ПСЗ")
        lines = (self.root / ".iwe-runtime/shorthand-recognition.log").read_text().splitlines()
        self.assertEqual([line.split(" | ")[1] for line in lines],
                         ["recognised psz trailing", "rejected: no command form"])


unittest.main(argv=["psz-delayed-render"], verbosity=1)
PY
