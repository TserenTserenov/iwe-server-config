#!/usr/bin/env python3
"""Tests of scripts/agent-parity-wiring.py: python3 scripts/tests/test_agent_parity_wiring.py"""
import copy
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

SCRIPT = Path(__file__).resolve().parents[1] / "agent-parity-wiring.py"
RECORDS = ".claude/agent-parity-exceptions.yaml"
CLAUDE = "$CLAUDE_PROJECT_DIR/.claude/hooks/"
ADAPTER = 'python3 -I "$r/.codex/hooks/guard_adapter.py" '
NO_RECORDS = {"analogs": {"codex": [], "kimi": []}, "exceptions": {"codex": [], "kimi": []},
              "debt": {"codex": {}, "kimi": {}}}
EXCEPTION = {"event": "PreToolUse", "program": "new.sh", "tools": ["Write"], "reason": "no such event",
             "date": "2026-12-25", "agent_version": "0.147", "mode": "exec", "retry_when": "next version"}


def hooks(*entries):
    grouped = {}
    for event, matcher, command in entries:
        grouped.setdefault(event, []).append({"matcher": matcher, "hooks": [{"type": "command", "command": command}]})
    return json.dumps({"hooks": grouped})


class ParityCase(unittest.TestCase):
    """Base state: a.sh on Bash is wired for all three agents."""

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        (self.root / ".claude").mkdir()
        (self.root / ".codex/hooks").mkdir(parents=True)
        self.claude = [("PreToolUse", "Bash", CLAUDE + "a.sh")]
        self.codex = [("PreToolUse", "Bash", f"o=$({ADAPTER}a.sh --agent codex); printf 'x'")]
        self.guards = '{"Bash": ("a.sh",)}'
        self.records = copy.deepcopy(NO_RECORDS)

    def write(self):
        (self.root / ".claude/settings.json").write_text(hooks(*self.claude))
        (self.root / ".codex/hooks.json").write_text(hooks(*self.codex))
        (self.root / ".codex/hooks/kimi_guard_adapter.py").write_text(f"# GUARDS = {{}}\nGUARDS = {self.guards}\n")
        text = yaml.safe_dump(self.records).replace("'2026-12-25'", "2026-12-25")
        (self.root / RECORDS).write_text(text)

    def run_check(self, *args):
        self.write()
        return self.run_as_is(*args)

    def run_as_is(self, *args):
        if "--base-ref" in args and "--snapshot" not in args:
            args += ("--snapshot", "HEAD")
        return subprocess.run([sys.executable, str(SCRIPT), "--root", str(self.root), *args],
                              capture_output=True, text=True)

    def assert_fails(self, text, *args, code=1):
        result = self.run_check(*args)
        self.assertEqual(result.returncode, code, result.stdout + result.stderr)
        self.assertIn(text, result.stderr)

    def assert_passes(self, *args):
        result = self.run_check(*args)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout

    def git(self, *args):
        subprocess.run(["git", "-C", str(self.root), "-c", "user.name=t", "-c", "user.email=t@t", *args], check=True)

    def commit_base(self):
        self.write()
        self.git("init", "-q")
        self.git("add", ".")
        self.git("commit", "-qm", "base")


class Wiring(ParityCase):
    def test_same_program_everywhere(self):
        self.assertIn("codex: wired 1, analog 0, exception 0, debt 0", self.assert_passes())

    def test_new_claude_check_is_refused(self):
        self.claude.append(("Stop", "", CLAUDE + "new.sh"))
        self.assert_fails("codex: no record for Stop|new.sh|*")
        self.assert_fails("kimi: no record for Stop|new.sh|*")

    def test_partly_covered_matcher(self):
        self.claude[0] = ("PreToolUse", "Bash|Write", CLAUDE + "a.sh")
        self.assert_fails("codex: no record for PreToolUse|a.sh|Write")

    def test_adapter_matcher_limits_cover(self):
        self.claude[0] = ("PreToolUse", "Write|Edit", CLAUDE + "a.sh")
        self.guards = '{"Write": ("a.sh",), "Edit": ("a.sh",)}'
        self.codex[0] = ("PreToolUse", "apply_patch", ADAPTER + "a.sh --matcher 'Write|Edit'")
        self.assert_passes()
        self.codex[0] = ("PreToolUse", "apply_patch", ADAPTER + "a.sh --matcher 'Write'")
        self.assert_fails("codex: no record for PreToolUse|a.sh|Edit")

    def test_two_modes_of_one_program(self):
        self.claude = [("PreToolUse", "Bash", CLAUDE + "a.sh --mode=write"),
                       ("PreToolUse", "Bash", CLAUDE + "a.sh --mode=exec")]
        self.codex[0] = ("PreToolUse", "Bash", 'bash "$HOME/IWE/.claude/hooks/a.sh" --mode=write')
        result = self.run_check()
        self.assertIn("codex: no record for PreToolUse|a.sh --mode=exec|Bash", result.stderr)
        self.assertNotIn("codex: no record for PreToolUse|a.sh --mode=write", result.stderr)

    def test_adapters_take_no_arguments_of_a_guard(self):
        """The real adapters refuse such a call, so it must not count as wired."""
        self.codex[0] = ("PreToolUse", "Bash", ADAPTER + "a.sh --mode=write")
        self.assert_fails("guard_adapter.py takes no arguments of the guard", code=2)
        self.codex[0] = ("PreToolUse", "Bash", ADAPTER + "a.sh")
        self.guards = '{"Bash": ("a.sh --mode=write",)}'
        self.assert_fails("GUARDS takes file names only", code=2)

    def test_mentioned_program_is_not_wired(self):
        self.claude.append(("Stop", "", CLAUDE + "new.sh"))
        for mention in ('test -f "$HOME/IWE/.claude/hooks/new.sh" || true', "cat new.sh", "cat > new.sh",
                        "cat < new.sh", "X=/p/new.sh python3 b.py", "echo new.sh; bash b.sh"):
            self.codex[1:] = [("Stop", "", f"bash other.sh; {mention}")]
            self.assert_fails("codex: no record for Stop|new.sh|*")

    def test_quoted_operator_or_assignment_is_not_read(self):
        for command in ("echo ';' new.sh", 'echo "|" new.sh', "echo \\; new.sh", '"A=1" new.sh', "A\\=1 new.sh"):
            self.codex[1:] = [("Stop", "", command)]
            self.assert_fails("quoted shell operator or assignment", code=2)

    def test_mentioned_adapter_is_not_wired(self):
        self.claude.append(("PreToolUse", "Bash", CLAUDE + "new.sh"))
        self.guards = '{"Bash": ("a.sh", "new.sh")}'
        for mention in ("echo ", "echo python3 ", "test -f ", "python3 helper.py ", "python3 -c pass helper.py ",
                        "-c pass ",
                        "-I ", "true "):
            self.codex[1:] = [("PreToolUse", "Bash", "bash other.sh; " + mention + ADAPTER.split(" ", 1)[1] + "new.sh")]
            self.assert_fails("codex: no record for PreToolUse|new.sh|Bash")
        for assignment in ("G=", "G+=", "G[0]="):
            command = f"bash other.sh; {assignment}/p/guard_adapter.py test -f new.sh"
            self.codex[1:] = [("PreToolUse", "Bash", command)]
            self.assert_fails("codex: no record for PreToolUse|new.sh|Bash")

    def test_live_form_of_a_codex_command(self):
        """The command of the first guard in .codex/hooks.json of this repository."""
        live = json.loads((SCRIPT.parents[1] / ".codex/hooks.json").read_text(encoding="utf-8"))
        command = next(hook["command"] for group in live["hooks"]["PreToolUse"] for hook in group["hooks"]
                       if "guard_adapter.py" in hook["command"])
        self.assertIn("destructive-guard.sh", command)
        self.codex[0] = ("PreToolUse", "Bash", command.replace("destructive-guard.sh", "a.sh"))
        self.assert_passes()

    def test_guards_assigned_twice(self):
        self.guards = '{"Bash": ("a.sh",)}\nGUARDS = {"Bash": ("b.sh",)}'
        self.assert_fails("GUARDS may be assigned once", code=2)

    def test_guards_changed_in_place(self):
        for change in ('GUARDS["Bash"] = ()', 'del GUARDS["Bash"]', "GUARDS.clear()", "G = GUARDS",
                       "dict.clear(GUARDS)", "GUARDS |= {}", "import os as GUARDS", "from os import GUARDS"):
            self.guards = '{"Bash": ("a.sh",)}\n' + change
            self.assert_fails("GUARDS may be assigned once", code=2)
        self.guards = '{}\nif False:\n    GUARDS = {"Bash": ("a.sh",)}'
        self.assert_fails("GUARDS may be assigned once", code=2)
        self.guards = '{"Bash": ["a.sh"]}'
        self.assert_fails("GUARDS is not a literal dict of tuples", code=2)
        self.guards = '{"Bash": ("a.sh",)}\nprint(GUARDS["Bash"])'
        self.assertNotIn("GUARDS", self.run_check().stderr)

    def test_unreadable_wiring(self):
        for guards in ("dict(Bash=('a.sh',))", "{}"):
            self.guards = guards
            self.assert_fails("GUARDS", code=2)
        self.guards = '{"Bash": ("a.sh",)}'
        self.claude.append(("Stop", "", "echo nothing"))
        self.assert_fails("unknown program 'echo'", code=2)

    def test_second_program_of_a_command_is_seen(self):
        for joint in ("; ", " && ", " || ", " | ", " & ", ";", " > /dev/null; ", " 2>&1; ", " >x;", "; nohup python3 "):
            self.claude[0] = ("PreToolUse", "Bash", f"{CLAUDE}a.sh{joint}{CLAUDE}new.sh")
            self.assert_fails("codex: no record for PreToolUse|new.sh|Bash")

    def test_command_outside_the_grammar(self):
        for tail in ("; node new.mjs", "; bash -c 'new.sh'", "; python3 -m new", "; new", "; echo $(new.sh)",
                     "; echo `new.sh`", "\nnew.sh", " < <(new.sh)", "; if x; then y; fi", "; MODE=new"):
            self.claude[0] = ("PreToolUse", "Bash", f"{CLAUDE}a.sh{tail}")
            self.assert_fails("CANNOT CHECK", code=2)

    def test_shell_helpers_and_launchers(self):
        self.claude[0] = ("PreToolUse", "Bash", f'[ "$(uname)" = Darwin ] && mkdir -p x && nohup bash "{CLAUDE}a.sh" '
                                                "> x/log 2>&1 & exit 0")
        self.assert_passes()

    def test_setting_and_folder_make_another_program(self):
        self.claude[0] = ("PreToolUse", "Bash", f"MODE=new {CLAUDE}a.sh")
        self.assert_fails("codex: no record for PreToolUse|MODE=new a.sh|Bash")
        self.claude[0] = ("PreToolUse", "Bash", "$CLAUDE_PROJECT_DIR/other/a.sh")
        self.assert_fails("codex: no record for PreToolUse|other/a.sh|Bash")

        self.claude[0] = ("PreToolUse", "Bash", "$CLAUDE_PROJECT_DIR/a.sh")
        self.assert_fails("codex: no record for PreToolUse|<root>/a.sh|Bash")

    def test_separate_args_field(self):
        self.write()
        settings = self.root / ".claude/settings.json"
        settings.write_text(settings.read_text().replace('"type"', '"args": ["x"], "type"'))
        result = self.run_as_is()
        self.assertEqual(result.returncode, 2)
        self.assertIn("'args' of a hook", result.stderr)

    def test_same_program_by_two_spellings_of_the_root(self):
        self.claude[0] = ("Stop", "", "python3 ${CLAUDE_PROJECT_DIR}/scripts/b.py --root $CLAUDE_PROJECT_DIR")
        self.codex[0] = ("Stop", "", 'python3 "$HOME/IWE/scripts/b.py" --root "$HOME/IWE"')
        result = self.run_check()
        self.assertNotIn("codex", result.stderr)
        self.assertIn("kimi: no record for Stop|scripts/b.py --root <root>|*", result.stderr)

    def test_codex_shell_guard_is_not_a_read_guard(self):
        self.claude[0] = ("PreToolUse", "Read", CLAUDE + "a.sh")
        self.guards = '{"Read": ("a.sh",)}'
        self.codex[0] = ("PreToolUse", "Bash", ADAPTER + "a.sh --matcher 'Read|Grep'")
        self.assert_fails("codex: no record for PreToolUse|a.sh|Read")

    def test_matchers_of_two_groups_add_up(self):
        self.claude[0] = ("PreToolUse", "Write|Edit", CLAUDE + "a.sh")
        self.guards = '{"Write": ("a.sh",), "Edit": ("a.sh",)}'
        self.codex = [("PreToolUse", "apply_patch", ADAPTER + f"a.sh --matcher {tool}") for tool in ("Write", "Edit")]
        self.assert_passes()

    def test_missing_guards(self):
        self.write()
        (self.root / ".codex/hooks/kimi_guard_adapter.py").write_text("OTHER = 1\n")
        result = self.run_as_is()
        self.assertEqual(result.returncode, 2)
        self.assertIn("GUARDS not found", result.stderr)


class Records(ParityCase):
    def setUp(self):
        super().setUp()
        self.claude.append(("PreToolUse", "Write", CLAUDE + "new.sh"))
        self.guards = '{"Bash": ("a.sh",), "Write": ("new.sh",)}'

    def test_full_exception(self):
        self.records["exceptions"]["codex"] = [EXCEPTION]
        self.assert_passes()

    def test_exception_without_a_field(self):
        for field in ("reason", "date", "agent_version", "mode", "retry_when", "tools"):
            self.records["exceptions"]["codex"] = [{k: v for k, v in EXCEPTION.items() if k != field}]
            self.assert_fails(f"empty or missing {field}")

    def analog(self, **changes):
        entry = {"event": "PreToolUse", "program": "new.sh", "tools": {"Write": "apply_patch"},
                 "by": ".codex/hooks/own.py", "coverage": "full", "note": "own twin", "date": "2026-12-25", **changes}
        self.records["analogs"]["codex"] = [{k: v for k, v in entry.items() if v is not None}]

    def wire_own(self, tool):
        self.codex[1:] = [("PreToolUse", tool, 'python3 "$HOME/IWE/.codex/hooks/own.py"')]

    def test_analog_must_be_wired_on_its_tool(self):
        self.analog()
        self.assert_fails("own.py is not wired for the agent on PreToolUse, apply_patch")
        self.wire_own("Bash")
        self.assert_fails("own.py is not wired for the agent on PreToolUse, apply_patch")
        self.wire_own("apply_patch")
        self.assert_passes()
        self.codex.pop()
        self.analog(host_only=True)
        self.assert_fails("host_only is for kimi")

    def test_analog_on_the_machine_only(self):
        self.guards = '{"Bash": ("a.sh",)}'
        self.codex.append(("PreToolUse", "apply_patch", ADAPTER + "new.sh"))
        self.analog(by="own.py", tools={"Write": "Write"}, host_only=True)
        self.records["analogs"]["kimi"] = self.records["analogs"].pop("codex")
        self.records["analogs"]["codex"] = []
        self.assert_fails("own.py is not in the repository")
        for outside in ("/bin/sh", "../own.py", "CLAUDE.md", " "):
            self.records["analogs"]["kimi"][0]["by"] = outside
            self.assert_fails(f"{outside.strip()} is not a .sh or .py path inside the repository")
        self.records["analogs"]["kimi"][0]["by"] = "own.py"
        (self.root / ".codex/hooks/own.py").touch()
        self.assertIn("kimi: on the machine only, not verified here: new.sh", self.assert_passes())

    def test_analog_covers_only_named_tools(self):
        self.claude[-1] = ("PreToolUse", "Write|Read", CLAUDE + "new.sh")
        self.guards = '{"Bash": ("a.sh",), "Write": ("new.sh",), "Read": ("new.sh",)}'
        self.wire_own("apply_patch")
        self.analog()
        self.assert_fails("codex: no record for PreToolUse|new.sh|Read")

    def test_analog_mode(self):
        self.claude[-1:] = [("PreToolUse", "Write", CLAUDE + f"new.sh --mode={mode}") for mode in ("write", "exec")]
        self.wire_own("apply_patch")
        self.analog(program="new.sh --mode=write")
        result = self.run_check()
        self.assertIn("codex: no record for PreToolUse|new.sh --mode=exec|Write", result.stderr)
        self.assertNotIn("codex: no record for PreToolUse|new.sh --mode=write", result.stderr)

    def test_analog_fields(self):
        self.wire_own("apply_patch")
        for field in ("tools", "by", "coverage", "note", "date"):
            self.analog(**{field: None})
            self.assert_fails(f"empty or missing {field}")
        self.analog(coverage="most")
        self.assert_fails("coverage is full or partial")
        self.analog(tools=["Write"])
        self.assert_fails("tools must map")
        self.analog(tools={"Write": "apply_patch", "Grep": "Bash"})
        self.assert_fails("Claude has no such connection: PreToolUse|new.sh|Grep")

    def test_stale_records(self):
        self.records["debt"]["codex"] = {"PreToolUse|new.sh": ["Write"], "Stop|gone.sh": ["*"]}
        self.assert_fails("stale debt, Claude has no such connection: Stop|gone.sh|*")
        self.records["debt"]["codex"] = {"PreToolUse|new.sh": ["Write"], "PreToolUse|a.sh": ["Bash"]}
        self.assert_fails("PreToolUse|a.sh|Bash is recorded twice: wired, debt")


class DebtOnlyShrinks(ParityCase):
    def setUp(self):
        super().setUp()
        self.claude.append(("PreToolUse", "Write", CLAUDE + "old.sh"))
        self.guards = '{"Bash": ("a.sh",), "Write": ("old.sh", "new.sh")}'
        self.records["debt"]["codex"] = {"PreToolUse|old.sh": ["Write"]}

    def test_same_debt_and_no_records_at_the_ref(self):
        self.commit_base()
        self.assert_passes("--base-ref", "HEAD")
        self.git("rm", "-q", "--cached", RECORDS)
        self.git("commit", "-qm", "no records")
        self.assert_fails(f"HEAD has no {RECORDS}", "--base-ref", "HEAD", code=2)

    def test_snapshot_is_compared_by_default(self):
        self.commit_base()
        result = subprocess.run([sys.executable, str(SCRIPT), "--root", str(self.root), "--base-ref", "HEAD"],
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 2)
        self.assertIn("base ref '2cfa86a5e1e8c4e455decc3d1b74c071dba520b8' not found", result.stderr)

    def test_merged_growth_is_seen_from_the_snapshot(self):
        self.commit_base()
        self.git("tag", "snapshot")
        self.claude.append(("PreToolUse", "Write", CLAUDE + "new.sh"))
        self.records["debt"]["codex"]["PreToolUse|new.sh"] = ["Write"]
        self.write()
        self.git("commit", "-qam", "grown debt")
        self.assert_passes("--base-ref", "HEAD")
        self.assert_fails("new entry since snapshot: PreToolUse|new.sh|Write",
                          "--base-ref", "HEAD", "--snapshot", "snapshot")

    def test_swap_with_the_same_count(self):
        self.commit_base()
        self.claude[-1] = ("PreToolUse", "Write", CLAUDE + "new.sh")
        self.records["debt"]["codex"] = {"PreToolUse|new.sh": ["Write"]}
        self.assert_passes()
        self.assert_fails("debt may only shrink, new entry since HEAD: PreToolUse|new.sh|Write", "--base-ref", "HEAD")

    def test_smaller_debt(self):
        self.commit_base()
        self.codex.append(("PreToolUse", "apply_patch", ADAPTER + "old.sh"))
        self.records["debt"]["codex"] = {}
        self.assert_passes("--base-ref", "HEAD")

    def test_unknown_base_ref(self):
        self.commit_base()
        self.assert_fails("base ref 'nowhere' not found", "--base-ref", "nowhere", code=2)
        self.assert_fails("base ref '' not found", "--base-ref", "", code=2)
        self.assert_fails("base ref 'gone' not found", "--base-ref", "HEAD", "--snapshot", "gone", code=2)


if __name__ == "__main__":
    unittest.main()
