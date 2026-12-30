#!/usr/bin/env python3
"""Exercise the local registration and the real Codex Stop entry point."""

import fcntl
import importlib.util
import json
import os
import select
import subprocess
import sys
import tempfile
import time
import unittest
from contextlib import nullcontext, redirect_stdout
from io import StringIO
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

ROOT = Path(__file__).resolve().parents[2]
STOP = ROOT / ".codex/hooks/style_check_stop.py"
KIMI_STOP = ROOT / ".claude/hooks/kimi-style-stop.py"
SESSION = "2e1d3466-7540-424c-a5c5-c7b2c7af2f8c"
OTHER = "609f03c0-7cdd-4387-8244-071a3b5c976a"
TASK = "WAKE-1234567890ABCDEF"
REPLY = f"Дальше: я: после завершения задачи {TASK} сообщу результат."

spec = importlib.util.spec_from_file_location("dispatcher", ROOT / "scripts/background-wake.py")
dispatcher = importlib.util.module_from_spec(spec)
spec.loader.exec_module(dispatcher)
from background_wake import Registration, pending, state_directory
from kimi_background import pending_kimi_task


def loop_event(kind, turn="2", **fields):
    return {"type": "context.append_loop_event", "agentId": "main",
            "event": {"type": kind, "turnId": turn, "step": 1, **fields}}


class WakeTest(unittest.TestCase):
    def setUp(self):
        # macOS Unix-domain socket paths are short. Its default TMPDIR is long.
        scratch = self.enterContext(tempfile.TemporaryDirectory(prefix="wake-", dir="/tmp"))
        self.home = Path(scratch)
        (self.home / "IWE").symlink_to(ROOT)
        self.enterContext(patch.dict(os.environ, {"HOME": scratch, "CLAUDE_PROJECT_DIR": scratch}))
        self.directory = state_directory(create=True)

    def registration(self, seconds=15):
        return Registration(TASK, "codex", SESSION, expires_at=time.monotonic() + seconds)

    def stop(self, session=SESSION, reply=REPLY):
        verdict = subprocess.run([sys.executable, str(STOP)], text=True, capture_output=True,
                                 input=json.dumps({"last_assistant_message": reply, "session_id": session}),
                                 check=True, timeout=15)
        return json.loads(verdict.stdout)

    def test_only_the_exact_session_and_task_are_accepted_by_stop(self):
        self.assertEqual(self.stop()["decision"], "block")
        with self.registration():
            self.assertEqual(self.stop(), {})
            self.assertEqual(self.stop(OTHER)["decision"], "block")
            wrong_task = REPLY.replace(TASK, "WAKE-1234567890ABCDE0")
            self.assertEqual(self.stop(reply=wrong_task)["decision"], "block")
            self.assertFalse(pending(TASK, "kimi", SESSION))
        self.assertEqual(self.stop()["decision"], "block")

    def test_a_file_and_an_expired_registration_cannot_confirm_a_job(self):
        path = self.directory / f"{TASK}.sock"
        path.write_text(json.dumps({"task": TASK, "session": SESSION, "client": "codex"}))
        self.assertFalse(pending(TASK, "codex", SESSION))
        path.unlink()
        with self.registration(seconds=-1):
            self.assertFalse(pending(TASK, "codex", SESSION))

    def test_worker_output_is_local_and_registration_ends_on_completion(self):
        worker_log = self.directory / f"{TASK}.log"
        self.captured = []

        def capture(session, output):
            self.assertEqual(session, SESSION)
            self.assertTrue(pending(TASK, "codex", SESSION))
            self.assertNotIn("test data", output)
            self.captured.append(output)
            return {"session": session, "turn": "test-turn", "answers": []}

        engine = SimpleNamespace(cwd=self.home, deliver=capture)
        with redirect_stdout(StringIO()):
            registration = dispatcher.codex_registration(engine, SESSION, TASK, 10, worker_log)
            result = dispatcher.run_worker(self.home, [sys.executable, "-c", "print('test data')"],
                                           10, worker_log, registration)
        self.assertEqual(result, "успех")
        self.assertEqual(worker_log.read_text().strip(), "test data")
        self.assertEqual(worker_log.stat().st_mode & 0o777, 0o600)
        self.assertEqual(len(self.captured), 1)
        self.assertFalse(pending(TASK, "codex", SESSION))

    def test_worker_timeout_withdraws_registration(self):
        result = dispatcher.run_worker(self.home, [sys.executable, "-c", "import time; time.sleep(20)"],
                                       1, self.directory / "timeout.log", self.registration())
        self.assertEqual(result, "истёк срок выполнения")
        self.assertFalse(pending(TASK, "codex", SESSION))

    def test_worker_descendant_cannot_outlive_a_successful_parent(self):
        delayed = self.home / "late-write"
        command = [sys.executable, "-c", """
import os, sys, time
from pathlib import Path
if os.fork() == 0:
    time.sleep(0.7)
    Path(sys.argv[1]).touch()
""", str(delayed)]

        result = dispatcher.run_worker(self.home, command, 10, self.directory / "fork.log", nullcontext())
        self.assertEqual(result, "успех")
        time.sleep(0.8)
        self.assertFalse(delayed.exists())

    def test_sigterm_withdraws_confirmation_and_reaps_children(self):
        bin_path = self.home / "bin"
        bin_path.mkdir()
        fake = bin_path / "codex"
        fake.write_text(f"#!{sys.executable}\n" + """
import json, os, sys
from pathlib import Path
Path('server.pid').write_text(str(os.getpid()))
for line in sys.stdin:
    message = json.loads(line)
    method = message['method']
    if method == 'initialize':
        result = {}
    elif method == 'thread/resume':
        result = {'thread': {'id': message['params']['threadId'], 'status': {'type': 'idle'}}}
    else:
        continue
    print(json.dumps({'id': message['id'], 'result': result}), flush=True)
""")
        fake.chmod(0o700)
        worker_code = """
from pathlib import Path
import os, time
Path('worker.pid').write_text(str(os.getpid()))
time.sleep(20)
"""
        argv = [sys.executable, str(ROOT / "scripts/background-wake.py"), "--session", SESSION, "--",
                sys.executable, "-c", worker_code]
        env = {**os.environ, "PATH": f"{bin_path}{os.pathsep}{os.environ['PATH']}"}
        with subprocess.Popen(argv, cwd=self.home, env=env, text=True, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE) as process:
            try:
                ready, _, _ = select.select([process.stdout], [], [], 5)
                self.assertTrue(ready)
                task = json.loads(process.stdout.readline())["task"]
                worker_pid = self.home / "worker.pid"
                deadline = time.monotonic() + 2
                while not worker_pid.exists() and time.monotonic() < deadline:
                    time.sleep(0.02)
                children = [int((self.home / "server.pid").read_text()), int(worker_pid.read_text())]
                self.assertTrue(pending(task, "codex", SESSION))
                process.terminate()
                _, error = process.communicate(timeout=6)
                self.assertIn("dispatcher interrupted by SIGTERM", error)
                self.assertFalse(pending(task, "codex", SESSION))
                for pid in children:
                    with self.assertRaises(ProcessLookupError):
                        os.kill(pid, 0)
            finally:
                if process.poll() is None:
                    process.terminate()
                    process.wait(timeout=6)

    def test_concurrent_launch_for_the_same_thread_is_refused(self):
        with (self.directory / f"{SESSION}.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            with self.assertRaisesRegex(dispatcher.DispatchError, "owns this Codex thread"):
                dispatcher.dispatch(SimpleNamespace(client="codex", session=SESSION))

    def test_completion_note_never_leaves_unfinished_work_silent(self):
        note = dispatcher.completion_note(TASK, "успех")
        waiting, unfinished, finished = note.split("1) ")[1].replace("3) ", "2) ").split("2) ")
        self.assertIn("только «Жду вашего ответа.», если ждёшь пилота, иначе только «Работаю.»", waiting)
        self.assertIn("ошибка в сказанном раньше или срочный риск", waiting)
        self.assertIn("Дальше: вы: написать «продолжай»", unfinished)
        self.assertNotIn("Принято", unfinished)
        self.assertIn(f"задача {TASK} завершена", finished)

    def test_completion_enters_the_thread_as_tool_output(self):
        def completed(session, turn):
            return {"method": "turn/completed", "params": {
                "threadId": session, "turn": {"id": turn, "status": "completed"},
            }}

        engine = object.__new__(dispatcher.Codex)
        engine.events = []
        engine.request = Mock(return_value={"turn": {"id": "requested-turn"}})

        def wait(matches, _deadline):
            self.assertFalse(matches(completed(OTHER, "requested-turn")))
            self.assertFalse(matches(completed(SESSION, "other-turn")))
            result = completed(SESSION, "requested-turn")
            self.assertTrue(matches(result))
            return result

        engine._wait = wait
        self.assertEqual(engine.deliver(SESSION, "job outcome")["session"], SESSION)
        method, payload = engine.request.call_args.args
        self.assertEqual(method, "turn/start")
        self.assertEqual(payload["threadId"], SESSION)
        self.assertEqual(payload["input"], [])
        self.assertEqual(payload["toolOutput"]["output"], "job outcome")
        self.assertEqual(payload["approvalPolicy"], "never")

    def test_kimi_worker_finishes_with_native_process_status(self):
        for code in (0, 7):
            output = StringIO()
            with redirect_stdout(output):
                result = dispatcher.main(["--client", "kimi", "--", sys.executable, "-c",
                                          f"print('worker text'); raise SystemExit({code})"])
            event = json.loads(output.getvalue())
            self.assertEqual(event["event"], "finished")
            self.assertEqual(result, int(code != 0))
            self.assertNotIn("worker text", output.getvalue())
            self.assertEqual(Path(event["log"]).read_text().strip(), "worker text")

    def test_kimi_stop_checks_the_current_sessions_live_task(self):
        job_id = "bash-ab12cdef"
        folder = self.home / ".kimi" / "sessions" / "workdir" / SESSION
        task = folder / "tasks" / job_id
        task.mkdir(parents=True)
        journal = folder / "context.jsonl"
        journal.write_text(json.dumps({"role": "assistant", "content":
                                     f"Дальше: я: после завершения задачи {job_id} сообщу итог."}))
        spec = {"version": 1, "id": job_id, "kind": "bash", "session_id": SESSION}
        (task / "spec.json").write_text(json.dumps(spec))
        (task / "control.json").write_text("{}")
        runtime = {"status": "running", "finished_at": None, "worker_pid": os.getpid(),
                   "heartbeat_at": time.time()}
        (task / "runtime.json").write_text(json.dumps(runtime))

        def stop():
            return subprocess.run([sys.executable, str(KIMI_STOP)], text=True, capture_output=True,
                                  input=json.dumps({"session_id": SESSION}), timeout=15)

        self.assertEqual(stop().returncode, 0)
        self.assertFalse(pending_kimi_task(journal, OTHER, job_id))
        self.assertFalse(pending_kimi_task(journal, SESSION, "bash-aaaaaaaa"))
        (task / "control.json").write_text(json.dumps({"kill_requested_at": time.time()}))
        self.assertFalse(pending_kimi_task(journal, SESSION, job_id))
        (task / "control.json").write_text("{}")
        (task / "runtime.json").write_text(json.dumps({**runtime, "heartbeat_at": time.time() - 60}))
        self.assertFalse(pending_kimi_task(journal, SESSION, job_id))
        (task / "runtime.json").write_text(json.dumps({**runtime, "status": "completed"}))
        stopped = stop()
        self.assertEqual(stopped.returncode, 2)
        self.assertIn("запуск", stopped.stderr)

    def code_journal(self, *rows, tail=""):
        journal = self.home / ".kimi-code/sessions/wd" / f"session_{SESSION}" / "agents/main/wire.jsonl"
        journal.parent.mkdir(parents=True, exist_ok=True)
        journal.write_text("".join(json.dumps(row, ensure_ascii=False) + "\n" for row in rows) + tail)
        return journal

    def kimi_code_stop(self, agent_id):
        call = {"hook_event_name": "Stop", "session_id": f"session_{SESSION}", "agent_id": agent_id,
                "stop_hook_active": False}
        with patch.dict(os.environ):
            os.environ.pop("KIMI_CODE_HOME", None)
            return subprocess.run([sys.executable, str(KIMI_STOP)], text=True, capture_output=True,
                                  input=json.dumps(call), timeout=15)

    def style_checks(self):
        log = self.home / ".claude/logs/style-checks-total.log"
        return len(log.read_text().splitlines()) if log.exists() else 0

    def test_end_of_a_kimi_helper_is_not_a_reply_of_kimi(self):
        self.code_journal(
            loop_event("content.part", part={"type": "text", "text": "Дальше: я: сообщу результат."}),
            loop_event("step.begin"))
        marker = self.home / ".claude/state" / f"kimi-a12-returned-session_{SESSION}"
        marker.parent.mkdir(parents=True, exist_ok=True)
        marker.touch()

        self.assertEqual(self.kimi_code_stop("agent-3").returncode, 0)
        self.assertEqual(self.style_checks(), 0)
        self.assertTrue(marker.exists(), "a helper consumed the marker of the main agent")

        marker.unlink()
        self.assertEqual(self.kimi_code_stop("main").returncode, 2)
        self.assertEqual(self.style_checks(), 1)

    def test_kimi_code_task_is_confirmed_by_the_journal_and_the_live_process(self):
        job_id = "bash-ab12cdef"
        worker = subprocess.Popen(["sleep", "60"])
        self.addCleanup(worker.wait)
        self.addCleanup(worker.kill)
        now_ms = time.time() * 1000

        def started(**changes):
            return {"type": "task.started", "agentId": "main", "info": {
                "taskId": job_id, "kind": "process", "status": "running", "detached": True,
                "pid": worker.pid, "startedAt": now_ms, **changes}}

        reply = loop_event("content.part", part={
            "type": "text", "text": f"Дальше: я: после завершения задачи {job_id} сообщу итог."})
        filler = [loop_event("content.part", turn="1", part={"type": "text", "text": "x" * 1000})] * 3000
        ended = {"type": "task.terminated", "info": {"taskId": job_id, "status": "completed"}}

        journal = self.code_journal(started(), *filler, reply)
        self.assertTrue(pending_kimi_task(journal, SESSION, job_id))
        self.assertFalse(pending_kimi_task(journal, OTHER, job_id))
        self.assertFalse(pending_kimi_task(journal, SESSION, "bash-aaaaaaaa"))
        self.assertEqual(self.kimi_code_stop("main").returncode, 0)

        gone = subprocess.Popen(["true"])
        gone.wait()
        zombie = subprocess.Popen(["true"], stdout=subprocess.PIPE)
        self.addCleanup(zombie.wait)
        self.addCleanup(zombie.stdout.close)
        zombie.stdout.read()  # returns when the process exits; it stays unreaped until wait()
        lost = {"type": "context.append_message", "message": {
            "role": "user", "content": [], "origin": {"kind": "task", "taskId": job_id, "status": "lost"}}}
        for name, rows, tail in (
            ("finished", [started(), ended, reply], ""),
            ("lost by Kimi while its process lives", [started(), lost, reply], ""),
            ("dead process", [started(pid=gone.pid), reply], ""),
            ("zombie", [started(pid=zombie.pid), reply], ""),
            ("row that is not an object", [started(), ended, [job_id]], ""),
            ("number taken by another process", [started(startedAt=now_ms - 3_600_000), reply], ""),
            ("torn last row", [started(), reply], '{"type": "task.termin'),
            ("question to the pilot", [started(kind="question", pid=None), reply], ""),
        ):
            with self.subTest(name):
                journal = self.code_journal(*rows, tail=tail)
                self.assertFalse(pending_kimi_task(journal, SESSION, job_id))
        self.code_journal(started(), ended, reply)
        self.assertEqual(self.kimi_code_stop("main").returncode, 2)


if __name__ == "__main__":
    unittest.main()
