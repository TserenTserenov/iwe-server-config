#!/usr/bin/env python3
# claude-hook: false — Kimi Stop hook wired in ~/.kimi/config.toml and
# ~/.kimi-code/config.toml, not in settings.json; see check-orphan-hooks.sh.
"""Kimi Stop hook: route the just-finished reply through the shared style check
(РП-388 Ф21).

The reply text is read from the session journal, the text blocks of the last
assistant message: the terminal Kimi sends no text in its Stop payload (only
hook_event_name, session_id, cwd, stop_hook_active). Kimi Code does send response_text,
but one source serves both. Two homes, one hook (WP-592 F6, 25.11):
  - Kimi CLI from a terminal: ~/.kimi/sessions/<workspace>/<session_id>/context.jsonl,
    one message per row;
  - Kimi Code in VS Code: $KIMI_CODE_HOME (default ~/.kimi-code)/sessions/
    <wd_...>/<session_id>/agents/main/wire.jsonl, the message wrapped in an
    "agent.message.appended" event; session_id equals the folder name.
Kimi Code also runs Stop when a helper agent finishes, with the session_id of the
main conversation and the helper's own agent_id; those calls are skipped (WP-592 F20).
The check itself is the shared core behind
style-check-text.sh -- this file is the Kimi-side thin entry, not a third
reimplementation (same shape as .codex/hooks/style_check_stop.py).

The checks are log-only and the hook exits 0, with one exception (WP-592 F9, pilot's
choice 11.12): a «Дальше:» line that misleads about the state of the work is sent back
once (exit 2, the request on stderr; Kimi Code continues the turn). Fail-open: any error here must not block the turn.
"""

from __future__ import annotations

import glob
import json
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

HOOKS_DIR = Path(__file__).resolve().parent
WRAPPER = HOOKS_DIR / "style-check-text.sh"
ORTHO = HOOKS_DIR / "ortho-check.py"
CLI_SESSIONS = os.path.expanduser("~/.kimi/sessions")
# WP-592 F9: one return per turn. Kimi's Stop payload may not say that a rewrite is already
# running, so the entry keeps its own marker. Consume it at the next Stop even when
# Kimi explicitly identifies the rewrite, so the following independent turn is checked.
STATE_DIR = os.path.join(os.environ.get("CLAUDE_PROJECT_DIR") or os.path.expanduser("~/IWE"), ".claude", "state")
CODE_SESSIONS = os.path.join(os.environ.get("KIMI_CODE_HOME") or os.path.expanduser("~/.kimi-code"), "sessions")
# Kimi Code journal events that carry a whole chat message under row["message"]["message"].
CODE_MESSAGE_EVENTS = ("agent.message.appended", "context.append_message")


def find_journal(session_id: str) -> str:
    """Journal of this session in either Kimi home, or "" if there is none."""
    for pattern in (
        os.path.join(CLI_SESSIONS, "*", session_id, "context.jsonl"),
        os.path.join(CODE_SESSIONS, "*", session_id, "agents", "main", "wire.jsonl"),
    ):
        found = glob.glob(pattern)
        if found:
            return found[0]
    return ""


MAIN_AGENT = "main"
LOOP_EVENT = "context.append_loop_event"


def _part_text(part) -> str:
    """Visible text of one content part; thinking parts are not the reply."""
    if isinstance(part, str):
        return part
    if not isinstance(part, dict):
        return ""
    kind = str(part.get("type") or "")
    if "think" in kind or "reason" in kind:
        return ""
    text = part.get("text")
    return text if isinstance(text, str) else ""


def _message(row: dict) -> dict:
    """The chat message of a journal row: the row itself (CLI) or the wrapped one (Kimi Code)."""
    if row.get("type") in CODE_MESSAGE_EVENTS:
        outer = row.get("message")
        inner = outer.get("message") if isinstance(outer, dict) else None
        if isinstance(inner, dict):
            return inner
        return outer if isinstance(outer, dict) else {}
    return row


def last_assistant_text(journal_path: str) -> str:
    """Text blocks of the last assistant message that has any (tool-call-only
    messages and the thinking blocks are skipped)."""
    last = ""
    # Kimi Code (seen 11.12 on the pilot's Mac) no longer appends the assistant message whole:
    # its text arrives as "content.part" loop events tagged with the turn. Collected per turn.
    turn_parts: dict = {}
    last_turn = None
    with open(journal_path, encoding="utf-8") as fh:
        for line in fh:
            try:
                row = json.loads(line)
            except ValueError:
                continue
            if not isinstance(row, dict):
                continue
            if row.get("type") == LOOP_EVENT:
                event = row.get("event")
                if isinstance(event, dict) and event.get("type") == "content.part":
                    piece = _part_text(event.get("part"))
                    if piece:
                        turn = str(event.get("turnId"))
                        turn_parts.setdefault(turn, []).append(piece)
                        last_turn = turn
                continue
            row = _message(row)
            if row.get("role") != "assistant":
                continue
            content = row.get("content")
            if isinstance(content, str):
                text = content
            else:
                text = "".join(
                    block.get("text", "")
                    for block in content or []
                    if isinstance(block, dict) and block.get("type") == "text"
                )
            if text.strip():
                last = text
    if last_turn is not None:
        # Parts of one turn are separate steps (text before a tool call, the final answer);
        # joined with a blank line, the reply's last lines stay the final answer's.
        return "\n\n".join(turn_parts[last_turn])
    return last


def main() -> int:
    try:
        payload = json.load(sys.stdin)
    except ValueError:
        return 0
    if not isinstance(payload, dict):
        return 0
    # Before the marker below: a helper's end must not consume the main agent's rewrite marker.
    if (payload.get("agent_id") or MAIN_AGENT) != MAIN_AGENT:
        return 0

    session_id = str(payload.get("session_id") or "")
    if not session_id or "/" in session_id or not os.access(WRAPPER, os.X_OK):
        return 0
    safe_id = re.sub(r"[^A-Za-z0-9._-]", "", session_id)
    returned_marker = os.path.join(STATE_DIR, f"kimi-a12-returned-{safe_id}")
    may_return = True
    if os.path.exists(returned_marker):
        may_return = False  # this is the rewritten reply: check and log it, never send it back
        try:
            os.unlink(returned_marker)
        except OSError as exc:
            print(f"[kimi-style-stop] marker not removed: {exc}", file=sys.stderr)
    if payload.get("stop_hook_active"):
        return 0  # Kimi has already corrected this reply.
    journal = find_journal(session_id)
    if not journal:
        return 0
    text = last_assistant_text(journal)
    if not text:
        return 0

    # Проверки стиля только журналируют находки: готовый ответ на переписывание не
    # возвращается (решение пилота 27.11.2026 — повторная генерация дублировала текст).
    # Исключение (выбор пилота «А», 11.12, WP-592 Ф9): строка «Дальше», вводящая в
    # заблуждение о состоянии работы, возвращается один раз — дописать одну строку.
    if os.path.isfile(ORTHO):
        ortho_tmp = None
        try:
            with tempfile.NamedTemporaryFile(
                mode="w", encoding="utf-8", suffix=".txt", delete=False
            ) as of:
                of.write(text)
                ortho_tmp = of.name
            subprocess.run(
                ["python3", ORTHO, "kimi", ortho_tmp],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                text=True,
                timeout=8,
                check=False,
            )
        except Exception:
            pass
        finally:
            if ortho_tmp:
                try:
                    os.unlink(ortho_tmp)
                except OSError:
                    pass

    tmp_path = None
    return_path = None
    reason = ""
    try:
        with tempfile.NamedTemporaryFile(
            mode="w", encoding="utf-8", suffix=".txt", delete=False
        ) as fh:
            fh.write(text)
            tmp_path = fh.name
        env = {**os.environ, "STYLE_WRAPPER_EMIT": "0", "STYLE_SESSION_ID": safe_id,
               "STYLE_KIMI_JOURNAL": journal}
        if may_return:
            fd, return_path = tempfile.mkstemp(suffix=".return")
            os.close(fd)
            env["STYLE_A12_RETURN_OUT"] = return_path
        subprocess.run(
            ["bash", WRAPPER, "kimi", tmp_path],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            text=True,
            timeout=10,
            check=False,
            # WP-592 F6: the real id lets the core store next-turn remarks for this conversation.
            env=env,
        )
        if return_path:
            with open(return_path, encoding="utf-8") as rf:
                reason = rf.read().strip()
    except Exception as exc:
        print(f"[kimi-style-stop] style check failed: {exc}", file=sys.stderr)
        return 0
    finally:
        for path in (tmp_path, return_path):
            if path:
                try:
                    os.unlink(path)
                except OSError:
                    pass

    if reason:
        try:
            os.makedirs(STATE_DIR, exist_ok=True)
            with open(returned_marker, "w", encoding="utf-8"):
                pass
        except OSError as exc:
            # Without the marker a second return could follow: better not to return at all.
            print(f"[kimi-style-stop] marker not written, no return: {exc}", file=sys.stderr)
            return 0
        print(reason, file=sys.stderr)
        return 2  # Kimi continues the turn with this text (probe 11.12)
    return 0


if __name__ == "__main__":
    sys.exit(main())
