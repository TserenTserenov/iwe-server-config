"""Phase claims at session open and close (WP-561 F119) with a stub of the claim command."""
import datetime
import json
import os
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parents[1]
SCRIPT = SCRIPTS / "session-phase-claims.py"

# Answers `show` from table.json and `submit` from published.json.
STUB = '''
import json, pathlib, sys, time

def is_shared(path, home, wp):
    return path == f"{home}:inbox/WP-{wp}/WP-{wp}.md"

if __name__ == "__main__":
    gov = pathlib.Path(sys.argv[sys.argv.index("--repo") + 1])
    table = json.loads((gov / "table.json").read_text())
    if table == "down":
        sys.exit("нет связи\\nповтори позже")
    if table == "slow" or (table.get("slow_submit") and sys.argv[1] == "submit"):
        time.sleep(90)
    if sys.argv[1] == "submit":
        (gov / "submit.args").write_text(" ".join(sys.argv[1:]))
        table = {"claim": {"published": json.loads((gov / "published.json").read_text()), **table.get("answer", {})}}
    print(json.dumps(table))
'''


def ago(hours):
    then = datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(hours=hours)
    return then.strftime("%Y-%m-%dT%H:%M:%SZ")


def claim(state="в работе", session="sess-a", hours=3, **kw):
    return {"id": "c1", "phase": "Ф1", "state": state, "session": session, "host": "mac",
            "claimed_at": ago(hours), "submission": None, "published": None, **kw}


class PhaseClaims(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.gov = Path(tmp.name) / "gov"
        (self.gov / "scripts").mkdir(parents=True)
        self.git("init", "-q", "-b", "main")
        # The command is taken from origin/main; the working copy stays without it.
        path = self.gov / "scripts/wp-phase-claim.py"
        path.write_text(STUB, encoding="utf-8")
        self.git("add", "scripts/wp-phase-claim.py")
        self.commit()
        path.unlink()
        self.log = Path(tmp.name) / "runtime" / "close.jsonl"

    def git(self, *args):
        env = {**{k: v for k, v in os.environ.items() if not k.startswith("GIT_")}, "GIT_CONFIG_GLOBAL": "/dev/null"}
        subprocess.run(["git", "-C", str(self.gov), "-c", "user.name=t", "-c", "user.email=t@example.invalid", *args],
                       check=True, capture_output=True, env=env)

    def commit(self):
        self.git("commit", "-q", "-m", "x")
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")

    def table(self, *claims, sessions=()):
        (self.gov / "table.json").write_text(json.dumps({"claims": claims, "sessions": list(sessions)}), encoding="utf-8")

    def run_script(self, script, *args):
        return subprocess.run([sys.executable, str(script), *args], capture_output=True, text=True, check=True)

    def open(self):
        return self.run_script(SCRIPT, "open", "--gov", str(self.gov), "--wp", "WP-7").stdout.strip()

    def close(self, *files, wp="WP-7", root="/x", session="sess-a", extra=""):
        sem = self.gov / "session.open"
        body = "".join("file_v2: " + json.dumps({"path": path, "repo": f"{root}/{repo}/.git"}) + "\n" for repo, path in files)
        sem.write_text(f"---\nwp: {wp}\nsession_id: {session}\nagent: claude-code\n---\n{body}{extra}", encoding="utf-8")
        done = self.run_script(SCRIPT, "close", "--gov", str(self.gov), "--sem", str(sem), "--log", str(self.log))
        record = json.loads(self.log.read_text(encoding="utf-8").splitlines()[-1]) if self.log.exists() else None
        return record, done.stderr

    def test_open_list(self):
        self.table(claim(), claim("сдана", "sess-b", 50, phase="Ф2", id="c2", published={"gov": "a" * 40}),
                   claim("сдана", "sess-c", 1.2, phase="Ф3"))
        text = self.open()
        self.assertIn("Ф1 в работе: сессия sess-a на mac, взята 3 ч назад\n", text)
        self.assertIn("Ф2 сдана: сессия sess-b на mac, взята 2 дн. назад, опубликовано gov aaaaaaaaaa — старше суток, "
                      "предложи пилоту снять (заявка c2)", text)
        self.assertIn("Ф3 сдана: сессия sess-c на mac, взята 1 ч назад, опубликованного номера нет", text)

    def test_open_quiet(self):
        self.table()
        self.assertEqual(self.open(), "")
        (self.gov / "table.json").write_text('"down"')
        self.assertIn("не прочитаны (нет связи повтори позже)", self.open())

    def test_no_command(self):
        self.git("rm", "-q", "--cached", "scripts/wp-phase-claim.py")
        self.git("commit", "-q", "--allow-empty", "-m", "gone")
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        self.assertEqual(self.open(), "")
        self.assertEqual(self.close(), (None, ""))

    def test_message(self):
        self.table(claim())
        done = self.run_script(SCRIPTS / "session-open-message.py", "render", "--gov", str(self.gov), "--wp", "WP-7",
                               "--session-id", "sess-z", "--journal", "j.md", "--verdict", "none", "--inbox-new", "0")
        self.assertIn("Занятые фазы РП:\n- Ф1 в работе: сессия sess-a", done.stdout)
        self.assertIn("--- конец сообщения ---", done.stdout)

    def test_close_own(self):
        self.table(claim(session="sess-b"), claim(phase="Ф2", id="c2"), sessions=["sess-a", "sess-b"])
        record, text = self.close(("gov", "a.py"))
        self.assertEqual((record["outcome"], record["claims"]), ("reminded", ["c2"]))
        self.assertIn(f"python3 - release --wp 7 --repo {self.gov} --session sess-a --claim c2", text)
        self.assertNotIn("c1", text)

    def test_close_number(self):
        self.table(claim("сдана", submission={"gov": "b" * 40}), sessions=["sess-a"])
        (self.gov / "published.json").write_text(json.dumps({"gov": "c" * 40}))
        record, text = self.close()
        self.assertEqual((record["outcome"], text), ("ok", ""))
        self.assertIn(f"--session sess-a --claim c1 --commit {'b' * 40}", (self.gov / "submit.args").read_text())
        (self.gov / "published.json").write_text("null")
        self.assertIn("опубликованного номера нет", self.close()[1])

    def test_close_unseen(self):
        sent = {"gov": "b" * 40, "pack": "d" * 40}
        done = {"submission": sent, "published": {"gov": "c" * 40, "pack": "e" * 40}}
        self.table(claim("сдана", seen=None, **done), sessions=["sess-a"])
        record, text = self.close()
        self.assertEqual(record["outcome"], "reminded")
        self.assertIn(f"--commit {'b' * 40} <папка pack>@{'d' * 40} --seen", text)
        self.table(claim("сдана", seen="о прежней сдаче", seen_for={"gov": "0" * 40}, **done), sessions=["sess-a"])
        self.assertIn("--seen", self.close()[1])
        empty = {"submission": None, "seen": None}
        for kw in ({"seen": "пилот открыл", "seen_for": sent}, {}, empty):  # {} — written without the field
            self.table(claim("сдана", **{**done, **kw}), sessions=["sess-a"])
            self.assertEqual(self.close()[1], "")

    def test_close_unseen_after_number(self):  # the number is written here, the warning must survive
        one = claim("сдана", submission={"gov": "b" * 40}, seen=None)
        (self.gov / "table.json").write_text(json.dumps({"claims": [one], "sessions": ["sess-a"], "answer": {"seen": None}}))
        (self.gov / "published.json").write_text(json.dumps({"gov": "c" * 40}))
        self.assertIn("--seen", self.close()[1])

    def test_close_two_repos(self):
        self.table(claim("сдана", submission={"gov": "b" * 40, "pack": "d" * 40}), sessions=["sess-a"])
        self.assertIn(f"<папка pack>@{'d' * 40}", self.close()[1])
        self.assertFalse((self.gov / "submit.args").exists())

    def test_close_unclaimed(self):
        files = (("gov", "a.py"), ("gov", "inbox/WP-7/WP-7.md"), ("MC-sessions", "2026/x.md"), ("pack", "b.md"))
        self.table()
        record, _ = self.close(*files)
        self.assertEqual((record["outcome"], record["unclaimed"]), ("no_claim", ["gov:a.py", "pack:b.md"]))
        self.assertEqual(self.close(("gov", "inbox/WP-7/WP-7.md"))[0]["outcome"], "ok")
        self.table(sessions=["sess-a"])  # accepted earlier: the claim itself is gone
        self.assertEqual(self.close(*files)[0]["outcome"], "ok")

    def test_close_no_fail(self):
        (self.gov / "table.json").write_text('"down"')
        record, text = self.close(("gov", "a.py"))
        self.assertEqual(record["outcome"], "error")
        self.assertIn("не проверена (нет связи повтори позже)", text)

    def test_close_no_wp(self):
        self.assertEqual(self.close(("gov", "a.py"), wp="none"), (None, ""))

    def test_close_old_table(self):  # claimed by the command version without the list of sessions
        (self.gov / "table.json").write_text(json.dumps({"claims": [claim("сдана", published={"gov": "a" * 40})]}))
        self.assertEqual(self.close(("gov", "a.py"))[0]["outcome"], "ok")

    def test_close_service(self):
        self.table()
        service = ("current/active-wp.md", "inbox/WP-9/WP-9-archive.md", "decisions/decision-log-2026-12.md")
        self.assertEqual(self.close(*(("gov", path) for path in service))[0]["outcome"], "ok")
        self.assertEqual(self.close(("probe", "a.py"), root="/tmp/x")[0]["outcome"], "ok")
        self.assertEqual(self.close(("pack", "current/a.md"))[0]["outcome"], "no_claim")

    def test_count(self):
        self.table()
        self.close(("gov", "a.py"))
        self.close(("gov", "a.py"))
        text = self.run_script(SCRIPT, "count", "--log", str(self.log)).stdout
        self.assertIn("Закрытых сессий с РП: 1\n- no_claim: 1\n", text)
        self.assertIn("WP-7 claude-code sess-a: gov:a.py", text)

    def test_slow_storage(self):
        (self.gov / "table.json").write_text('"slow"')
        self.assertIn("нет ответа за 10 с", self.timed(self.open, 11.5))
        self.assertEqual(self.timed(self.close, 11.5)[0]["outcome"], "error")

    def test_slow_submit(self):  # the limit covers all submissions of one close together
        claims = [claim("сдана", submission={"gov": "b" * 40}, id=f"c{n}") for n in range(3)]
        (self.gov / "table.json").write_text(json.dumps({"claims": claims, "sessions": [], "slow_submit": True}))
        record, text = self.timed(self.close, 47)
        self.assertEqual(len(record["reminders"]), 3)
        self.assertIn("не хватило времени", text)

    def timed(self, call, limit):
        start = time.monotonic()
        result = call()
        self.assertLess(time.monotonic() - start, limit)
        return result

    def test_bad_file_name(self):  # the guard writes a name that is not valid UTF-8 as a lone surrogate
        self.table()
        record, _ = self.close(("gov", "a\ud800.py"))
        self.assertEqual((record["outcome"], record["unclaimed"]), ("no_claim", ["gov:a\ud800.py"]))
        self.assertIn("a\\ud800.py", self.run_script(SCRIPT, "count", "--log", str(self.log)).stdout)

    def test_bad_mark(self):
        self.table()
        record, text = self.close(extra="file_v2: {torn\n")
        self.assertEqual((record["outcome"], record["session"]), ("error", "sess-a"))
        self.assertIn("не проверена", text)
        self.run_script(SCRIPT, "close", "--gov", str(self.gov), "--sem", str(self.gov / "none.open"), "--log", str(self.log))
        counted = self.run_script(SCRIPT, "count", "--log", str(self.log)).stdout
        self.assertIn("Закрытых сессий с РП: 1\n- error: 1\nСтрок журнала без сессии, в счёт не вошли: 1\n", counted)

    def test_count_retry(self):  # a failed close and its repeat are one session, dashes in the id included
        (self.gov / "table.json").write_text('"down"')
        self.close(("gov", "a.py"), session="355ac83a-052a-4a01")
        self.table()
        self.close(("gov", "a.py"), session="355ac83a-052a-4a01")
        text = self.run_script(SCRIPT, "count", "--log", str(self.log)).stdout
        self.assertIn("Закрытых сессий с РП: 1\n- no_claim: 1\n", text)

    def test_no_repo(self):
        done = self.run_script(SCRIPT, "open", "--gov", str(self.gov / "absent"), "--wp", "WP-7")
        self.assertIn("репозиторий стратегии не открывается", done.stdout)


if __name__ == "__main__":
    unittest.main()
