#!/usr/bin/env python3
"""One admission check before the first change of a Claude Code conversation.

WP-561 F125 (pilot decision 01.01.2027) joins three checks that fired on the same
first change and hid each other's refusals: the open session and its Ritual (F103),
the WP mailbox (F94) and the opening message (F110). The refusal lists everything
that is missing at once.

What a change needs, in order:
  1. an open session on the WP this conversation is bound to (inbox_admission.binding:
     the conversation's own session marks; before a session exists, the WP the pilot
     named in his latest message). A mark the sweep set aside is to be reclaimed.
     Before a session, a Ritual already shown or recorded still counts;
  2. the Ritual, when the guard decided at the opening that one is due
     (ritual_verdict reminder/full): shown in the conversation for this very WP or
     recorded by declare-intent.sh within 72 h;
  3. a triaged WP mailbox (inbox_admission.cmd_admit: all entries at the opening,
     only urgent ones in a running session; a read error stops work before the
     admission, not inside a clear session). Skipped for headless runs (sdk-*) and
     by the kill switch: IWE_INBOX_ADMISSION_GATE=off or the file
     .iwe-runtime/inbox-admission-gate-off, both for a broken check only;
  4. the opening message shown to the pilot (scripts/session-open-message.py check).
     Skipped for subagents: their text never reaches the parent's transcript.

Reads, the opening steps, the mailbox triage and the conversation journal always
pass (write_call.classify). A conversation bound to no WP passes; the commit is
stopped by session-open-gate.sh.

Failure policy: a failed part allows its own question, writes a line to
.iwe-runtime/opening-gate.log and leaves the other parts in force. A call that could
not be classified counts as a change, but does not ask about the mailbox.

CLI: reads the PreToolUse JSON on stdin, prints the hook answer or nothing.
"""
import glob
import hashlib
import importlib.util
import json
import os
import re
import sys
import time
import types
from datetime import datetime, timezone

LIB_DIR = os.path.dirname(os.path.abspath(__file__))
CODE_ROOT = os.path.dirname(os.path.dirname(os.path.dirname(LIB_DIR)))
sys.path.insert(0, LIB_DIR)
import agent_admission  # noqa: E402
import inbox_admission as ia  # noqa: E402
import ritual_signature as rs  # noqa: E402
import write_call  # noqa: E402

SAFE_ID_RE = re.compile(r"[A-Za-z0-9._-]+")
# Calls sent together follow each other within this time. None of them has seen the
# refusal yet, so none counts as the retry after it (75 openings went unshown, F125).
# Counted from the latest refusal, so a long batch does not outlast it.
SAME_BATCH_SEC = 5
CLOSE_RUN_RE = re.compile(r"process-runner\.py['\"]?\s+(?:start|next)\s+quick-close")
RITUAL_WANTED = {
    "full": "полный Ритуал (новый РП): роль, работа, РП, ставка, класс, метод, оценка, модель — "
            "и согласие пилота",
    "reminder": "короткое напоминание записанного в карточке (пауза больше 3 дней или дата прошлой "
                "сессии неизвестна): роль, РП, класс, метод, ставка, оценка — и подтверждение пилота",
}


class Gate:
    def __init__(self, call):
        home_iwe = os.path.join(os.environ.get("HOME") or "/nonexistent", "IWE")
        iwe_root = os.environ.get("IWE_ROOT") or home_iwe
        tool_input = call.get("tool_input")
        self.session = str(call.get("session_id") or "")
        self.transcript = str(call.get("transcript_path") or "")
        self.tool = str(call.get("tool_name") or "")
        self.tool_input = tool_input if isinstance(tool_input, dict) else {}
        self.cwd = str(call.get("cwd") or "")
        self.is_subagent = bool(call.get("agent_id"))
        self.runtime = os.environ.get("IWE_RUNTIME_DIR") or os.path.join(iwe_root, ".iwe-runtime")
        self.sessions_dir = os.path.join(iwe_root, ".iwe-runtime", "sessions")
        self.gov_repo = os.path.join(
            os.environ.get("IWE_WORKSPACE") or home_iwe,
            os.environ.get("IWE_GOVERNANCE_REPO") or "DS-my-strategy",
        )
        self.scripts = os.path.join(CODE_ROOT, "scripts")
        self.binding = {}
        self.unclassified = False
        self.write_reason = ""

    @property
    def wp(self):
        return self.binding.get("wp") or ""

    def log(self, event, detail=""):
        stamp = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        line = f"{stamp} event={event} session={self.session or '?'} tool={self.tool or '?'} {detail}".rstrip()
        path = os.path.join(self.runtime, "opening-gate.log")
        try:
            os.makedirs(self.runtime, exist_ok=True)
            with open(path, "a", encoding="utf-8") as f:
                f.write(line + "\n")
        except OSError as error:
            print(f"[opening-gate] журнал {path} не записан ({error}): {line}", file=sys.stderr)

    def part_failed(self, part, error):
        detail = f"{part}: {type(error).__name__}: {error}".replace("\n", " ")[:300]
        self.log("internal_error", "allowed: " + detail)
        print(f"[opening-gate] ВНИМАНИЕ: сбой самой проверки, вопрос пропущен: {detail}", file=sys.stderr)

    def is_change(self, wp):
        """wp: edits of this WP's card and mailbox are triage, not a change."""
        try:
            kind, self.write_reason = write_call.classify(self.tool, self.tool_input, self.cwd, wp)
        except Exception as error:
            self.unclassified = True
            self.log("unclassified", f"taken for a change: {type(error).__name__}")
            return True
        return kind == write_call.WRITE

    def write_note(self):
        """Why the call was taken for a change, so the agent can rewrite a read (I-70)."""
        if not self.write_reason:
            return ""
        note = f" Вызов сочтён изменением: {self.write_reason[:200]}."
        if "подстановк" in self.write_reason:
            note += " Если это чтение, напиши путь прямо, без переменных."
        return note

    # --- 1. session -------------------------------------------------------------

    def missing_session(self):
        source = self.binding.get("source")
        guard = os.path.join(self.scripts, "session-guard.sh")
        if source == "lost_session":
            # The slug is new on purpose: the guard derives the copy from conversation,
            # WP and slug and refuses to re-enter a copy that has no mark.
            old_copy = self.binding.get("worktree") or ""
            return (
                f"Отметка сессии этой беседы по {self.wp} потеряна: уборка сняла её как брошенную. Номер РП "
                "из сообщения пилота переходом не считается. Верни отметку командой "
                f"«bash \"{guard}\" reclaim --agent claude-code»; если охранник откажет, открой сессию "
                f"заново: bash \"{guard}\" open --wp {self.wp} --agent claude-code "
                f"--slug {self.wp}-reopen-{int(time.time())}-{os.getpid()} --task \"<задача>\"."
                + (f" В прежней копии могли остаться несохранённые правки: {old_copy}." if old_copy else "")
                + self.write_note()
            )
        if source != "pilot_message" or self.ritual_recorded() or self.any_ritual_shown():
            return ""
        return (
            f"Перед первым изменением по {self.wp} открой сессию одной командой из любой папки: "
            f"bash \"{guard}\" open --wp {self.wp} --agent claude-code --task \"<задача>\". Охранник "
            "напечатает итог открытия: новые письма почты, дату прошлой сессии и нужен ли Ритуал. Затем "
            "разбери почту, сверь карточку и покажи пилоту одним сообщением." + self.write_note()
        )

    def ritual_recorded(self):
        return agent_admission.stored_ritual(self.runtime, self.session, self.wp, datetime.now(timezone.utc))

    def any_ritual_shown(self):
        """A Ritual shown before the session exists counts whatever WP it names."""
        return any(
            rs.role_of(record) == "assistant" and rs.ritual_block_present(rs.message_text(record))
            for record in rs.read_transcript(self.transcript)
        )

    # --- 2. Ritual --------------------------------------------------------------

    def missing_ritual(self):
        if self.binding.get("source") != "session":
            return ""
        verdict = self.binding.get("verdict") or ""
        if verdict == "none":
            return ""
        if verdict not in RITUAL_WANTED:  # a mark of a guard older than the verdict field
            self.log("no_verdict", f"wp={self.wp} allowed")
            return ""
        if ia.ritual_shown_for(self.transcript, self.wp) or self.ritual_recorded():
            return ""
        declare = os.path.join(self.scripts, "declare-intent.sh")
        return (
            f"Ритуал по {self.wp}: при открытии сессии охранник решил, что нужен {RITUAL_WANTED[verdict]}. "
            f"Покажи его текстом сейчас (строки «> **Роль Claude:**», «> **РП:** {self.wp} …», «> **Целевой "
            "переход состояния:**» и строка «Сессия» из вывода охранника), вместе с разбором почты и "
            f"сверкой карточки, до вызова инструмента {self.tool}. После согласия пилота запиши его: "
            f"bash \"{declare}\" {self.wp} --ritual \"<что согласовано>\" (действует 72 часа)."
            + self.write_note()
        )

    # --- 3. mailbox -------------------------------------------------------------

    def mailbox_off(self):
        if os.environ.get("CLAUDE_CODE_ENTRYPOINT", "").startswith("sdk-"):
            return True
        switch = os.path.join(self.runtime, "inbox-admission-gate-off")
        if os.environ.get("IWE_INBOX_ADMISSION_GATE") == "off":
            switch = "IWE_INBOX_ADMISSION_GATE=off"
        elif not os.path.exists(switch):
            return False
        self.log("kill_switch", "allowed: " + switch)
        return True

    def blocked_call(self):
        if self.tool == "Bash":
            command = ia._short(self.tool_input.get("command") or "")
            return f"Bash `{command}` (вне списка: {self.write_reason})"
        path = self.tool_input.get("file_path") or self.tool_input.get("notebook_path") or "(путь не указан)"
        return f"{self.tool} {path}"

    def mailbox(self):
        """(refusal, basis, notice for the agent)"""
        # The list for the triage itself is wider than write_call's: it also takes forms
        # like `git -C "$W" fetch`, which count as a change for the other questions.
        for_triage = self.tool == "Bash" and ia.bash_allowed(self.tool_input.get("command"), self.cwd)[0]
        if for_triage or self.unclassified or self.mailbox_off():
            return "", "", ""
        result = ia.cmd_admit(types.SimpleNamespace(
            wp=self.wp, session=self.session, transcript=self.transcript, gov_repo=self.gov_repo,
            root=CODE_ROOT, runtime_dir=self.runtime, sessions_dir=self.sessions_dir,
            blocked=self.blocked_call(), inbox_script=os.path.join(self.scripts, "wp-inbox.sh"),
        ))
        refusal = result["message"] if result["decision"] == "deny" else ""
        return refusal, result.get("basis") or "", result.get("notice") or ""

    def fresh_notice(self, basis, notice):
        """The notice, unless this conversation already got the same text."""
        kind = "outage" if basis == "read_error_in_session" else "arrival"
        mark = os.path.join(self.runtime, "inbox-admission", f"notified-{self.session}-{self.wp}-{kind}")
        digest = hashlib.sha256(notice.encode("utf-8")).hexdigest()[:16]
        try:
            with open(mark, encoding="utf-8") as f:
                if f.read() == digest:
                    return ""
        except OSError:
            pass  # not reported yet, or the mark is unreadable: a repeat is better than silence
        self.log("notice", f"wp={self.wp} basis={basis}")
        try:
            os.makedirs(os.path.dirname(mark), exist_ok=True)
            with open(mark, "w", encoding="utf-8") as f:
                f.write(digest)
        except OSError as error:
            self.log("internal_error", f"notice mark not written: {mark}: {error}")
        return notice

    # --- 4. opening message -------------------------------------------------------

    def missing_message(self, alone):
        """alone: nothing else stops the call. Then one refusal is enough: text written right
        before a tool call may reach the transcript late (seen 09.12), and a second stop would
        hold an agent that did show the message."""
        state_dir = os.path.join(self.runtime, "open-message")
        try:
            with open(os.path.join(state_dir, self.session + ".json"), encoding="utf-8") as f:
                state = json.load(f)
        except FileNotFoundError:
            return ""
        guard_session, wp = str(state.get("guard_session_id") or ""), str(state.get("wp") or "")
        if self.is_subagent or not SAFE_ID_RE.fullmatch(guard_session):
            return ""
        done = os.path.join(state_dir, guard_session + ".done")
        denied = os.path.join(state_dir, guard_session + ".denied")
        if os.path.exists(done):
            return ""
        # The stop belongs to an open session: the close runner's own writes pass.
        open_marks = os.path.join(glob.escape(self.sessions_dir), f"*-{guard_session}.open")
        if glob.glob(open_marks):
            if not self.is_change(wp):
                return ""
            result = self.check_message(state_dir)
            if result.get("applies") and not result.get("shown"):
                if not (alone and self.refused_before(denied)):
                    self.touch(denied)
                    return (
                        f"Сначала покажи пилоту сообщение об открытии сессии {guard_session} по {wp} "
                        "(РП-561 Ф110): к какому РП привязано изменение. Покажи текстом блок ниже как есть, "
                        f"затем повтори вызов {self.tool}; если блок уже показан, повтори через 10 секунд. Ответ пилота ждать, только если в блоке написано "
                        f"«Ответ пилота: нужен».\n\n{result.get('message') or ''}"
                    )
                self.log("message_unconfirmed", f"wp={wp} missing={','.join(result.get('missing') or [])}")
        self.touch(done)
        return ""

    def check_message(self, state_dir):
        """A failed check settles the session, so later writes do not repeat it."""
        try:
            path = os.path.join(self.scripts, "session-open-message.py")
            spec = importlib.util.spec_from_file_location("session_open_message", path)
            module = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(module)
            return module.check(types.SimpleNamespace(
                state_dir=state_dir, conversation=self.session, transcript=self.transcript))
        except Exception as error:
            self.part_failed("message", error)
            return {"applies": False}

    @staticmethod
    def refused_before(denied):
        try:
            return time.time() - os.stat(denied).st_mtime >= SAME_BATCH_SEC
        except FileNotFoundError:
            return False

    @staticmethod
    def touch(path):
        with open(path, "a", encoding="utf-8"):
            os.utime(path)

    # --- all together -------------------------------------------------------------

    def ask(self, part, question, *args, default=""):
        try:
            return question(*args)
        except Exception as error:
            self.part_failed(part, error)
            return default

    def run(self):
        """The hook answer (a dict) or None to let the call through."""
        if not self.is_change(""):
            return None
        self.binding = self.ask(
            "binding", ia.binding, self.sessions_dir, self.session, self.transcript, default={})
        missing = []
        notice = basis = ""
        if self.wp and self.is_change(self.wp):
            session = self.ask("session", self.missing_session)
            if session:
                # The guard prints the mail, the Ritual and the message at the opening.
                return self.refusal([("session_" + self.binding["source"], session)])
            ritual = self.ask("ritual", self.missing_ritual)
            if ritual:
                missing.append(("ritual_" + self.binding["verdict"], ritual))
            mail, basis, notice = self.ask("mailbox", self.mailbox, default=("", "", ""))
            if mail:
                missing.append((basis, mail))
        message = self.ask("message", self.missing_message, not missing)
        if message:
            missing.append(("message", message))
        if missing:
            return self.refusal(missing)
        notice = self.fresh_notice(basis, notice) if notice else ""
        return {"additionalContext": notice} if notice else None

    def refusal(self, missing):
        self.log("deny", f"wp={self.wp} basis={','.join(basis for basis, _ in missing)}")
        texts = [text for _, text in missing]
        if len(texts) > 1:
            steps = "\n\n".join(f"{n}. {text}" for n, text in enumerate(texts, 1))
            texts = [f"Перед этим изменением не хватает шагов: {len(missing)}. Выполни все, затем повтори "
                     f"вызов.\n\n{steps}"]
        return {"permissionDecision": "deny", "permissionDecisionReason": texts[0] + self.close_note()}

    def close_note(self):
        """The close runner passes, but only in a form the classifier can read."""
        command = str(self.tool_input.get("command") or "")
        if self.tool != "Bash" or not CLOSE_RUN_RE.search(command):
            return ""
        return ("\n\nЗакрытию сессии, которое публикует только журнал и карточку РП, эти шаги не нужны: "
                "запусти его отдельной командой «cd <копия сессии> && python3 scripts/process-runner.py …» "
                "без скобок вокруг и без timeout, номер прогона и значения впиши прямо.")


def main():
    call = json.load(sys.stdin)
    gate = Gate(call)
    if not gate.session or not os.path.isfile(gate.transcript):
        return
    if not SAFE_ID_RE.fullmatch(gate.session):  # the id becomes a file name
        gate.session = "?"
        gate.log("internal_error", "allowed: session_id вне допустимых символов")
        return
    answer = gate.run()
    if answer:
        print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", **answer}}, ensure_ascii=False))


if __name__ == "__main__":
    main()
