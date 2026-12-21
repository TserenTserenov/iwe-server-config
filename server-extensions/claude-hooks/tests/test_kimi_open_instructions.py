#!/usr/bin/env python3
"""The opening commands that the Kimi instructions give must pass the real checks (WP-592 F18).

Found 21.12.2026 (the pilot's live case, WP-170): the Kimi skills told Kimi to open its
session with commands that the admission check refuses before any session exists (a
command that starts with an assignment) or that the conversation receipt rejects
(`bash .../session-guard.sh open ...` started from the IWE folder). Kimi stopped and
handed the command to the pilot. Each case runs the real classifier and the real receipt
code on the exact command shape that the documents and the printed hints give, so a text
that drifts back to a refused shape fails here.
The pilot's own Kimi skill (~/.kimi-code/skills/session-open/SKILL.md) is outside the
repository, so reading it makes the result depend on the machine: it is checked only when
IWE_CHECK_LOCAL_KIMI_SKILL=1 is set.
Run: python3 .claude/hooks/tests/test_kimi_open_instructions.py
"""
import datetime as dt
import itertools
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / ".claude" / "hooks" / "lib"))
sys.path.insert(0, str(ROOT / ".codex" / "hooks"))
import agent_admission as aa  # noqa: E402
import kimi_housekeeping as kh  # noqa: E402

KIMI_ID = "e73b3c04-d686-4b0c-ac5a-dfbad5e28fe7"
OTHER_SESSION = "fedcba9876543210fedcba9876543210"
AUTHOR_ROOT = "/Users/tserentserenov/IWE"
# Documents with the whole opening procedure, and the short hot instructions read in every conversation.
SKILLS = {
    "peer-writer skill": ROOT / ".claude" / "skills" / "kimi-peer-writer" / "SKILL.md",
}
HOT = {
    "Kimi block of the instructions": ROOT / "AGENTS-agent-blocks.md",
    "generated AGENTS.md": ROOT / "AGENTS.md",
}
LOCAL_SKILL = Path.home() / ".kimi-code" / "skills" / "session-open" / "SKILL.md"
# A command of the opening stage, however it starts: the open call (the path may be quoted), the check
# before the first change, the record of the agreed Ritual (each with its flags), the request number.
SCRIPT_MARK = re.compile(r'session-guard\.sh"?\s+open\b|kimi-standalone-preflight\.sh|declare-intent\.sh')
NUMBER_MARK = re.compile(r"uuid\.uuid4\(\)\.hex")
FLAG = re.compile(r"\s--[a-z]")
# A reference such as "declare-intent.sh … --kimi-call <number>" abbreviates a full command given elsewhere.
ABBREVIATED = re.compile(r'\.sh"?\s+…')
OPEN_CALL = re.compile(r'session-guard\.sh"?\s+open\b')
# The shared core text of every agent gives one generic open command ("--agent <агент>"); the Kimi
# paragraph next to it says that it does not work for Kimi, so it is not a command Kimi is told to run.
GENERIC_CORE_AGENT = "--agent <агент>"
FENCE = re.compile(r"^\s*```[\w-]*\s*$")
TEXT_ARGUMENT = re.compile(r'--(task|ritual) "([^"]*)"')
# Words of the old instructions that sent Kimi to the pilot or to a refused command shape.
OLD_TEXT = ("(код ≠0 → стоп)", "PREFLIGHT_OUT", "bash ~/IWE/scripts/kimi-standalone-preflight.sh",
            "open --agent kimi --wp")
OLD_TEXT_RE = re.compile(r"(?i)пока(?:жи|зать) пилоту команду")
BRACKETS_RULE = "круглых скобок"
# The refusal for Codex is not part of this change and stays as it was, byte for byte.
CODEX_REFUSAL = ('Перед первым изменением открой сессию РП одной командой: bash "{root}/scripts/session-guard.sh" '
                 'open --wp WP-N --agent codex --task "<задача>". Охранник напечатает, нужен ли Ритуал и есть ли '
                 'новые письма. Закрытие дня начинается без сессии РП: bash "{root}/scripts/day-close-start.sh" '
                 '--agent codex, затем служебная отметка по её выводу.')


def opening_commands(text):
    """Opening-stage commands of a document: lines of fenced code blocks and inline code spans.

    A fence is a line that holds nothing but the three backticks (and a language); the same three
    backticks in the middle of a sentence do not open a block. A bare file name or an abbreviation
    is not a command."""
    fenced, prose, inside = [], [], False
    for line in text.splitlines():
        if FENCE.match(line):
            inside = not inside
        elif inside:
            fenced.append(line.strip())
        else:
            prose.append(line)
    inline = re.findall(r"`([^`\n]+)`", "\n".join(prose))
    return [c for c in fenced + inline if is_command(c)]


def is_command(candidate):
    if NUMBER_MARK.search(candidate):
        return True
    return bool(SCRIPT_MARK.search(candidate) and FLAG.search(candidate) and not ABBREVIATED.search(candidate)
                and GENERIC_CORE_AGENT not in candidate)


def concrete(command, root, request):
    """A template of a document turned into a command of the temporary installation."""
    for placeholder in ("/Users/<имя>/IWE", AUTHOR_ROOT):
        command = command.replace(placeholder, str(root))
    for placeholder in ("<номер сессии>", "<новый номер запроса>", "<номер>"):
        command = command.replace(placeholder, request)
    return TEXT_ARGUMENT.sub(r'--\1 "t"', command.replace("WP-N", "WP-170"))


def is_open_template(command):
    return (command.startswith("(cd ") and "IWE_SESSION_ID=<номер>" in command
            and "--kimi-call <номер>" in command)


class Installation(unittest.TestCase):
    """A temporary installation with the folders the real checks look at; no tests of its own."""
    governance = "DS-my-strategy"

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(os.path.realpath(self.tmp.name))
        for folder in (".iwe-runtime/sessions", self.governance, "scripts"):
            os.makedirs(self.root / folder)
        # The classifier trusts scripts of the workspace named by these variables.
        env = mock.patch.dict(os.environ, {"IWE_WORKSPACE": str(self.root), "IWE_ROOT": str(self.root),
                                           "IWE_GOVERNANCE_REPO": self.governance})
        env.start()
        self.addCleanup(env.stop)
        self.requests = itertools.count(1)
        # The only shape that opens a Kimi session: cd into the strategy repository, the session number
        # inline, --isolate, the proven request number; nothing after the closing bracket.
        self.working_shape = re.compile(
            rf"^\(cd \S+/{re.escape(self.governance)} && IWE_SESSION_ID=\S+ bash \S+/scripts/session-guard\.sh "
            r"open --isolate .*--agent kimi .*--kimi-call \S+\)$")

    def new_request(self):
        """A distinct 32-hex request number: a receipt is single-use and created once per number."""
        return f"{next(self.requests):032x}"

    def open_command(self, task="t", session=None, request=None):
        request = request or self.new_request()
        return (f"(cd {self.root}/{self.governance} && IWE_SESSION_ID={session or request} bash "
                f"{self.root}/scripts/session-guard.sh open --isolate --wp WP-170 --task \"{task}\" "
                f"--agent kimi --kimi-call {request})")

    def decide(self, command):
        call = {"session_id": KIMI_ID, "cwd": str(self.root), "tool_name": "Bash",
                "tool_input": {"command": command}}
        return aa.decide(call, "kimi", str(self.root), dt.datetime.now(dt.timezone.utc))

    def reserve_and_consume(self, command, request):
        """The hook records a receipt in the folder of the call; the guard consumes it standing where it
        stands when it checks the number: in the strategy repository for the open call (it moves there
        first), where the call was made for the record of the Ritual."""
        kh.reserve(self.root, command, str(self.root), KIMI_ID)
        ritual = "declare-intent.sh" in command
        before = os.getcwd()
        os.chdir(self.root if ritual else self.root / self.governance)
        try:
            return kh.consume(self.root, request, "declare-intent" if ritual else "open", "")
        finally:
            os.chdir(before)

    def accepted_end_to_end(self, command, request):
        """The command passes the admission check and its receipt survives the guard's move."""
        self.assertEqual(self.decide(command)["outcome"], "allow", command)
        self.assertEqual(self.reserve_and_consume(command, request), KIMI_ID, command)

    def hint_command(self, request):
        """The open command of the admission refusal: the template and the same with placeholders filled in."""
        template = aa.OPEN_COMMAND["kimi"].format(root=str(self.root), governance=aa.governance_dir(str(self.root)))
        command = (template.replace("<номер запроса>", request).replace("<тот же номер>", request)
                   .replace("WP-N", "WP-170").replace("<задача>", "t"))
        return template, command

    def hook_refusal(self, hook, payload, **env):
        """The text of a guard (a bash hook of the checkout) that blocks Kimi's call."""
        run = subprocess.run(["bash", str(ROOT / ".claude" / "hooks" / hook)], input=json.dumps(payload),
                             env=dict(os.environ, IWE_AGENT="kimi", CLAUDE_CODE_SESSION_ID="", **env),
                             capture_output=True, text=True)
        self.assertEqual(run.returncode, 2, run.stderr)
        return run.stderr

    def accept_printed_command(self, text):
        """The open command a guard prints works: placeholders filled, the checkout turned into the temporary
        installation, then the real admission check and the receipt."""
        found = re.findall(r"\(cd [^\n]*?--kimi-call <тот же номер>\)", text)
        self.assertTrue(found, f"the refusal prints no open command: {text}")
        request = self.new_request()
        command = (found[-1].replace(str(ROOT), str(self.root)).replace("<номер запроса>", request)
                   .replace("<тот же номер>", request).replace("WP-N", "WP-170").replace("<задача>", "t"))
        self.assertRegex(command, self.working_shape)
        self.accepted_end_to_end(command, request)
        # nothing is glued to the command: a copy with a full stop or a word after it is refused
        tail = text[text.rindex(found[-1]) + len(found[-1]):]
        self.assertTrue(tail == "" or tail.startswith("\n"), f"text glued to the command: {tail!r}")

    def preflight_refusal(self):
        env = dict(os.environ, IWE_SCRIPTS=str(self.root / "scripts"))
        run = subprocess.run(["bash", str(ROOT / "scripts" / "kimi-standalone-preflight.sh"), "--wp", "WP-170"],
                             env=env, capture_output=True, text=True)
        self.assertEqual(run.returncode, 1, run.stderr)
        return run.stderr


class DocumentsTest(Installation):
    """What the documents tell Kimi to run."""

    def skills(self):
        found = dict(SKILLS)
        if os.environ.get("IWE_CHECK_LOCAL_KIMI_SKILL") == "1":
            self.assertTrue(LOCAL_SKILL.exists(), f"IWE_CHECK_LOCAL_KIMI_SKILL=1, but {LOCAL_SKILL} is missing")
            found["local session-open skill"] = LOCAL_SKILL
        return found

    def documents(self):
        return {**self.skills(), **HOT}

    def commands(self, path):
        return opening_commands(path.read_text(encoding="utf-8"))

    def test_opening_commands_allowed(self):
        for name, path in self.documents().items():
            commands = self.commands(path)
            self.assertTrue(commands, f"{name}: no opening command found")
            for command in commands:
                result = self.decide(concrete(command, self.root, self.new_request()))
                self.assertEqual(result["outcome"], "allow", f"{name}: {command} -> {result}")

    def test_open_commands_working_shape_and_receipt(self):
        for name, path in self.documents().items():
            opens = [c for c in self.commands(path) if OPEN_CALL.search(c)]
            self.assertTrue(opens, f"{name}: no open command found")
            for command in opens:
                request = self.new_request()
                ready = concrete(command, self.root, request)
                self.assertRegex(ready, self.working_shape, f"{name}: {command}")
                self.assertEqual(self.reserve_and_consume(ready, request), KIMI_ID, f"{name}: {command}")

    def test_skills_give_the_number_the_open_command_and_the_check(self):
        for name, path in self.skills().items():
            found = self.commands(path)
            self.assertIn(aa.REQUEST_ID_COMMAND, found, f"{name}: the number command is missing")
            self.assertTrue([c for c in found if is_open_template(c)], f"{name}: the open command is missing")
            self.assertTrue([c for c in found if "kimi-standalone-preflight.sh --wp WP-N --session-id <номер" in c],
                            f"{name}: the check with the number of the own session is missing")

    def test_skills_give_the_record_of_the_ritual_and_it_keeps_its_receipt(self):
        for name, path in self.skills().items():
            records = [c for c in self.commands(path) if "declare-intent.sh" in c]
            self.assertTrue([c for c in records if "--kimi-call" in c], f"{name}: the record of the Ritual is missing")
            for command in records:
                request = self.new_request()
                self.accepted_end_to_end(concrete(command, self.root, request), request)

    def test_peer_writer_opens_the_session_in_the_peer_close_path(self):
        opens = [c for c in self.commands(SKILLS["peer-writer skill"]) if is_open_template(c)]
        self.assertTrue(opens and all("--close-path peer-session" in c for c in opens),
                        "a peer session opened without its close path needs the step that the checks refuse for Kimi")

    def test_hot_instructions_give_the_number_and_the_open_command(self):
        for name, path in HOT.items():
            found = self.commands(path)
            self.assertIn(aa.REQUEST_ID_COMMAND, found, f"{name}: the number command is missing")
            self.assertTrue([c for c in found if is_open_template(c)], f"{name}: the open command is missing")

    def test_delivered_skill_has_no_foreign_hard_coded_path(self):
        # template-sync turns the author's own path into a placeholder and the template validation
        # refuses every other /Users/ path; the template guard has no --kimi-call, hence the fallback.
        text = SKILLS["peer-writer skill"].read_text(encoding="utf-8")
        self.assertNotRegex(text, r"/Users/(?!tserentserenov/IWE)", "a path the delivery cannot turn into a placeholder")
        self.assertIn("неизвестный флаг: --kimi-call", text.lower())

    def test_documents_drop_the_old_text(self):
        for name, path in self.documents().items():
            text = path.read_text(encoding="utf-8")
            for phrase in OLD_TEXT:
                self.assertNotIn(phrase, text, f"{name}: still has {phrase!r}")
            self.assertIsNone(OLD_TEXT_RE.search(text), f"{name}: sends Kimi to the pilot for the command")

    def test_task_texts_have_no_brackets_and_documents_say_so(self):
        # The admission check cannot parse "(cd ... && ...)" with round brackets or backticks inside,
        # even inside quotes: the example must not have them, before the text is replaced in the tests.
        for name, path in self.documents().items():
            for command in self.commands(path):
                for _, text in TEXT_ARGUMENT.findall(command):
                    self.assertFalse(set("()`") & set(text) or "$(" in text, f"{name}: brackets in {text!r}")
        for name, path in {**SKILLS, **HOT}.items():
            self.assertIn(BRACKETS_RULE, path.read_text(encoding="utf-8"), f"{name} does not forbid brackets in --task")


class HintsTest(Installation):
    """What the checks print when Kimi has no session; the pilot's 21.12 case came from here."""

    def test_the_old_shapes_are_refused_before_a_session(self):
        request = self.new_request()
        old_shapes = (
            f"SID=$(uuidgen | tr 'A-Z' 'a-z'); (cd {self.root}/{self.governance} && IWE_SESSION_ID=\"$SID\" "
            f"bash {self.root}/scripts/session-guard.sh open --isolate --wp WP-170 --task \"t\" --agent kimi "
            f"--kimi-call {request})",
            'PREFLIGHT_OUT=$(bash "${IWE_SCRIPTS:-$HOME/IWE/scripts}/kimi-standalone-preflight.sh" '
            '--wp "WP-170"); PREFLIGHT_STATUS=$?; printf \'%s\\n\' "$PREFLIGHT_OUT"; exit "$PREFLIGHT_STATUS"',
        )
        for command in old_shapes:
            result = self.decide(command)
            self.assertEqual((result["outcome"], result["basis"]), ("refuse", "no_session"), command)

    def test_the_plain_open_command_loses_its_receipt(self):
        request = self.new_request()
        plain = (f"bash {self.root}/scripts/session-guard.sh open --wp WP-170 --agent kimi --task \"t\" "
                 f"--isolate --kimi-call {request}")
        with self.assertRaises(ValueError):
            # the guard moves into the strategy repository before it checks the number
            self.reserve_and_consume(plain, request)

    def test_the_admission_hint_is_the_working_form_and_comes_last(self):
        request = self.new_request()
        template, command = self.hint_command(request)
        self.assertRegex(command, self.working_shape)
        self.accepted_end_to_end(command, request)
        refusal = self.decide("git commit -m x")  # a write without a session: the message carries the hint
        self.assertEqual(refusal["basis"], "no_session")
        message = refusal["message"]
        self.assertTrue(message.endswith(template), "a full stop after the command makes it refused")
        self.assertIn("IWE_SESSION_ID=", message)
        # the number command is followed by a space, not by a stop or a semicolon: copied so, it is refused
        self.assertIn(aa.REQUEST_ID_COMMAND + " Шаг 2", message)
        self.assertEqual(self.decide(aa.REQUEST_ID_COMMAND)["outcome"], "allow")

    def test_the_codex_refusal_stays_as_it_was(self):
        self.assertEqual(aa.no_session_message("codex", str(self.root)), CODEX_REFUSAL.format(root=self.root))

    def test_the_preflight_hint_is_the_working_form_and_comes_last(self):
        stderr = self.preflight_refusal()
        hint = stderr.rstrip("\n").splitlines()[-1].strip()
        self.assertTrue(hint.startswith("(cd ") and hint.endswith(")"), f"the last line is not the command: {hint}")
        request = self.new_request()
        command = hint.replace("<request id>", request).replace('"..."', '"t"')
        self.assertRegex(command, self.working_shape)
        self.accepted_end_to_end(command, request)

    def test_the_commit_gate_hint_is_the_working_form(self):
        stderr = self.hook_refusal(
            "session-open-gate.sh",
            {"tool_name": "Shell", "tool_input": {"command": "git commit -m x"}, "session_id": KIMI_ID},
            IWE_ROOT=str(self.root))
        self.assertIn(aa.REQUEST_ID_COMMAND, stderr)
        self.accept_printed_command(stderr)

    def test_the_frozen_staging_hint_is_the_working_form(self):
        repo = self.root / self.governance
        subprocess.run(["git", "init", "-q", str(repo)], check=True)
        stderr = self.hook_refusal(
            "destructive-guard.sh",
            {"tool_name": "Bash", "cwd": str(repo), "tool_input": {"command": "git add a.md"}},
            IWE_FROZEN_CANONICAL_PATH=str(repo))
        self.assertIn(aa.REQUEST_ID_COMMAND, stderr)
        self.accept_printed_command(stderr)

    def test_round_brackets_in_the_task_are_refused_and_the_hints_say_so(self):
        refused = self.decide(self.open_command(task="Продолжение РП-245 (пир-сессия)"))
        self.assertEqual((refused["outcome"], refused["basis"]), ("refuse", "no_session"))
        self.assertEqual(self.decide(self.open_command(task="Продолжение РП-245, пир-сессия"))["outcome"], "allow")
        self.assertIn(BRACKETS_RULE, aa.OPEN_NOTE["kimi"])
        self.assertIn("round brackets", self.preflight_refusal())

    def test_the_hints_say_the_number_is_single_use(self):
        self.assertIn("одноразов", aa.OPEN_NOTE["kimi"])
        self.assertIn("single-use", self.preflight_refusal())

    def test_the_session_number_may_differ_from_the_request_number_on_a_retry(self):
        request = self.new_request()
        self.accepted_end_to_end(self.open_command(session=OTHER_SESSION, request=request), request)


class HintsOtherFolderTest(HintsTest):
    """The same checks with a strategy repository that is not named DS-my-strategy (a template install)."""
    governance = "DS-strategy"

    def test_the_hints_name_the_configured_strategy_folder(self):
        self.assertTrue(aa.governance_dir(str(self.root)).endswith("/DS-strategy"))
        self.assertIn(f"(cd {self.root}/DS-strategy && ", self.hint_command(self.new_request())[1])
        self.assertIn(f"(cd {self.root}/DS-strategy && ", self.preflight_refusal())


if __name__ == "__main__":
    unittest.main()
