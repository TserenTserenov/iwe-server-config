#!/usr/bin/env python3
"""Run a local job and return its outcome through Codex or Kimi.

For Codex, run the dispatcher with the ID of an existing idle thread. The
dispatcher sends the waiting and completion turns as tool output.

For Kimi, run this script with --client kimi from a native Shell/Bash call
with run_in_background=true. Report the task ID assigned by Kimi. Kimi sends
its own completion event when the script exits. Worker output stays in a
private local log in both cases.
"""

import argparse
import fcntl
import json
import os
import queue
import secrets
import signal
import subprocess
import sys
import threading
import time
import uuid
from contextlib import contextmanager, nullcontext
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / ".claude" / "hooks" / "lib"))
from background_wake import Registration, state_directory


RPC_TIMEOUT = 30
TURN_TIMEOUT = 120


class DispatchError(Exception):
    pass


class Codex:
    def __init__(self, cwd, process):
        self.cwd = cwd
        self.process = process
        self.sequence = 0
        self.incoming = queue.Queue()
        self.events = []
        self.reader = threading.Thread(target=self._read, daemon=True)
        self.reader.start()

    def _read(self):
        for line in self.process.stdout:
            try:
                message = json.loads(line)
                if isinstance(message, dict):
                    self.incoming.put(message)
            except json.JSONDecodeError:
                continue  # Non-protocol diagnostics cannot change the job state.
        self.incoming.put(None)

    def _send(self, message):
        print(json.dumps(message, ensure_ascii=False), file=self.process.stdin, flush=True)

    def _wait(self, matches, deadline):
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise DispatchError("Codex did not respond before the deadline")
            try:
                message = self.incoming.get(timeout=remaining)
            except queue.Empty as exc:
                raise DispatchError("Codex did not respond before the deadline") from exc
            if message is None:
                raise DispatchError("Codex app-server disconnected")
            if matches(message):
                return message
            if "method" in message and "id" in message:
                self._send({"id": message["id"], "error": {
                    "code": -32601, "message": "The dispatcher cannot authorize tool requests",
                }})
            elif message.get("method") in ("turn/completed", "item/completed"):
                self.events.append(message)

    def request(self, method, params):
        self.sequence += 1
        self._send({"method": method, "id": self.sequence, "params": params})
        response = self._wait(lambda message: message.get("id") == self.sequence,
                              time.monotonic() + RPC_TIMEOUT)
        if "error" in response:
            raise DispatchError(f"{method}: {response['error'].get('message', 'request failed')}")
        return response["result"]

    def resume(self, session_id, model):
        self.request("initialize", {"clientInfo": {"name": "iwe_background_wake", "version": "1"}})
        self._send({"method": "initialized"})
        params = {"threadId": session_id, "cwd": str(self.cwd), "approvalPolicy": "never",
                  "sandbox": "read-only", "excludeTurns": True}
        if model:
            params["model"] = model
        thread = self.request("thread/resume", params)["thread"]
        if thread["id"] != session_id or thread["status"]["type"] != "idle":
            raise DispatchError("Codex did not load the requested thread in an idle state")

    def deliver(self, session_id, output):
        self.events.clear()
        result = self.request("turn/start", {
            "threadId": session_id,
            "approvalPolicy": "never",
            "sandboxPolicy": {"type": "readOnly", "networkAccess": False},
            "input": [],
            "toolOutput": {"name": "iwe_background_wake", "output": output},
        })
        turn_id = result["turn"]["id"]

        def completed(message):
            params = message.get("params", {})
            return (message.get("method") == "turn/completed" and params.get("threadId") == session_id
                    and params.get("turn", {}).get("id") == turn_id)

        done = next((message for message in self.events if completed(message)), None)
        if done is None:
            done = self._wait(completed, time.monotonic() + TURN_TIMEOUT)
        if done["params"]["turn"]["status"] != "completed":
            raise DispatchError(f"Codex did not complete turn {turn_id}")
        answers = []
        for message in self.events:
            params = message.get("params", {})
            item = params.get("item", {})
            if params.get("threadId") == session_id and params.get("turnId") == turn_id:
                if message["method"] == "item/completed" and item.get("type") == "agentMessage":
                    answers.append(item.get("text", ""))
        return {"session": session_id, "turn": turn_id, "answers": answers}


def child_exited(process, *, block=False):
    # Keep the leader unreaped until its group has been cleaned. Its PID cannot
    # be reused while it is a zombie, even if the group still has descendants.
    flags = os.WEXITED | os.WNOWAIT | (0 if block else os.WNOHANG)
    return os.waitid(os.P_PID, process.pid, flags) is not None


def kill_group(process):
    try:
        os.killpg(process.pid, signal.SIGKILL)
    except ProcessLookupError:
        return
    except PermissionError:
        # Darwin reports EPERM when the protected group contains only zombies.
        # Any living group member would mean a genuine failure to stop it.
        if sys.platform != "darwin":
            raise
        statuses = subprocess.run(["ps", "-ax", "-o", "pgid=,stat="], text=True,
                                  capture_output=True, check=True, timeout=3).stdout
        for line in statuses.splitlines():
            group, status = line.split()
            if group == str(process.pid) and not status.startswith("Z"):
                raise


def close_server(process):
    try:
        try:
            process.stdin.close()
        except BrokenPipeError:
            pass  # The server disconnected before it could receive EOF.
        deadline = time.monotonic() + 2
        while time.monotonic() < deadline and not child_exited(process):
            time.sleep(0.05)
    finally:
        kill_group(process)
        process.wait()


def emit(event, **fields):
    print(json.dumps({"event": event, **fields}, ensure_ascii=False), flush=True)


def run_worker(cwd, command, timeout, log_path, registration):
    with log_path.open("xb") as output:
        os.fchmod(output.fileno(), 0o600)
        worker = subprocess.Popen(command, cwd=cwd, stdin=subprocess.DEVNULL,
                                  stdout=output, stderr=subprocess.STDOUT, start_new_session=True)
        expired = threading.Event()

        def expire():
            if not child_exited(worker):
                expired.set()
                kill_group(worker)

        timer = threading.Timer(timeout, expire)
        timer.start()
        try:
            with registration:
                child_exited(worker, block=True)
        finally:
            timer.cancel()
            timer.join()
            kill_group(worker)
            code = worker.wait()
        if expired.is_set():
            return "истёк срок выполнения"
        return "успех" if code == 0 else f"ошибка, код {code}"


@contextmanager
def codex_registration(codex, session_id, task_id, timeout, log_path):
    deadline = time.monotonic() + max(timeout, RPC_TIMEOUT + TURN_TIMEOUT)
    with Registration(task_id, "codex", session_id, expires_at=deadline):
        emit("started", task=task_id, session=session_id, log=str(log_path))
        waiting = codex.deliver(session_id, (
            f"Диспетчер IWE запустил задачу {task_id}. Он передаст её итог в эту же беседу. "
            "Сообщи об ожидании, укажи номер задачи в строке «Дальше: я: …». "
            "Инструменты не вызывай."
        ))
        emit("waiting", task=task_id, **waiting)
        yield


def completion_note(task_id, status):
    # This turn is read-only and nothing wakes Codex after it, so unfinished work that no
    # other task will continue must be handed to the pilot, not left silent.
    return (
        f"Диспетчер IWE завершил задачу {task_id}. Итог: {status}. "
        "Это служебное сообщение, пилот ничего не писал. Инструменты не вызывай. "
        "Выбери первый подходящий случай. "
        "1) Ты ждёшь ответа пилота или по поручению ещё идёт другая задача диспетчера: "
        "итог не пересказывай, ответь только «Жду вашего ответа.», если ждёшь пилота, иначе только «Работаю.»; исключение: ошибка в сказанном раньше или срочный риск, о них одна фраза. "
        "2) Работа не закончена, продолжить её можешь только ты: одна фраза об итоге и строка "
        "«Дальше: вы: написать «продолжай», после этого я <следующий шаг>.» "
        "3) Поручение закончено: один общий итог и строка "
        f"«Дальше: вы: решить, что дальше: задача {task_id} завершена.»"
    )


def dispatch_codex(args, task_id, log_path):
    with subprocess.Popen(["codex", "app-server", "--stdio"], cwd=args.cwd, stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, text=True, start_new_session=True) as process:
        try:
            codex = Codex(args.cwd, process)
            codex.resume(args.session, args.model)
            registration = codex_registration(codex, args.session, task_id, args.timeout, log_path)
            status = run_worker(args.cwd, args.command, args.timeout, log_path, registration)
            emit("finished", task=task_id, status=status, log=str(log_path))
            # Do not retry an uncertain RPC: Codex may have accepted it before disconnecting.
            try:
                done = codex.deliver(args.session, completion_note(task_id, status))
            except (DispatchError, OSError):
                emit("delivery_unconfirmed", task=task_id, session=args.session, log=str(log_path))
                raise
            emit("delivered", task=task_id, status=status, **done)
        finally:
            close_server(process)


def dispatch(args):
    directory = state_directory(create=True)
    task_id = "WAKE-" + secrets.token_hex(8).upper()
    log_path = directory / f"{task_id}.log"
    if args.client == "kimi":
        status = run_worker(args.cwd, args.command, args.timeout, log_path, nullcontext())
        emit("finished", task=task_id, status=status, log=str(log_path))
        return 0 if status == "успех" else 1
    with (directory / f"{args.session}.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as exc:
            raise DispatchError("another dispatcher owns this Codex thread") from exc
        dispatch_codex(args, task_id, log_path)
    return 0


def main(argv=None):
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--client", choices=("codex", "kimi"), default="codex")
    cli.add_argument("--session", type=lambda value: str(uuid.UUID(value)), help="idle Codex thread UUID")
    cli.add_argument("--cwd", type=Path, default=Path.cwd())
    cli.add_argument("--model")
    cli.add_argument("--timeout", type=int, default=300, help="maximum worker run time in seconds")
    cli.add_argument("command", nargs=argparse.REMAINDER, help="worker program and arguments, after --")
    args = cli.parse_args(argv)
    if args.command[:1] == ["--"]:
        args.command.pop(0)
    if not args.command or args.timeout < 1:
        cli.error("a worker command and a positive timeout are required")
    if args.client == "codex" and not args.session:
        cli.error("--session is required for Codex")
    if args.client == "kimi" and (args.session or args.model):
        cli.error("Kimi uses the session and model of the Shell call that starts the dispatcher")
    try:
        args.cwd = args.cwd.resolve(strict=True)
        return dispatch(args)
    except (DispatchError, OSError) as exc:
        print(f"background-wake: {exc}", file=sys.stderr)
        return 1


def interrupted(signum, _frame):
    raise DispatchError(f"dispatcher interrupted by {signal.Signals(signum).name}")


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, interrupted)
    signal.signal(signal.SIGHUP, interrupted)
    sys.exit(main())
