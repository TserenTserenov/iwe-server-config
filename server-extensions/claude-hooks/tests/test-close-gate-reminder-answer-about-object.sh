#!/usr/bin/env bash
# WP-484 (26.12, И-123): the agent asked whether to close a repository to outsiders, the
# pilot answered «да, закрывай» with new tasks below, and the hook armed the close of the
# session and blocked their commits. The answer to a question about another object must not
# arm the close; every other «закрывай» must arm it as before.
# Usage: bash test-close-gate-reminder-answer-about-object.sh [hook] [close_obligation.py]
set -euo pipefail
HOOK="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/close-gate-reminder.sh}"
CLOSE_CLI="${2:-$HOME/IWE/DS-my-strategy/scripts/close_obligation.py}"
PYTHONDONTWRITEBYTECODE=1 python3 - "$HOOK" "$CLOSE_CLI" <<'PY'
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import uuid

HOOK, CLOSE_CLI = map(lambda value: str(Path(value).resolve(strict=True)), sys.argv[1:])
del sys.argv[1:]
QUESTION = "Проверил настройки.\nЗакрыть ли репозиторий для посторонних: «закрываем» или «оставляем открытым»?"
ANSWER = "да, закрывай\n\nи ещё обнови таблицу программы"


class AnswerAboutObjectTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="wp484-answer-")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.sid = "ao-" + uuid.uuid4().hex
        self.env = {key: value for key, value in os.environ.items()
                    if not key.startswith(("IWE_", "CLAUDE_", "GIT_"))}
        self.env.update(IWE_ROOT=str(self.root), CLAUDE_PROJECT_DIR=str(self.root),
                        IWE_RUNTIME_DIR=str(self.root / ".iwe-runtime"),
                        IWE_LEDGER_DIR=str(self.root / "ledger"),
                        IWE_PROCESS_CARDS_DIR=str(self.root / "cards"),
                        PYTHONDONTWRITEBYTECODE="1")
        cli = self.root / "DS-my-strategy/scripts/close_obligation.py"
        cli.parent.mkdir(parents=True)
        cli.symlink_to(CLOSE_CLI)
        self.sentinel = Path("/tmp/iwe-close-intent") / (self.sid + ".flag")
        self.addCleanup(self.sentinel.unlink, missing_ok=True)

    def send(self, prompt, agent_said=QUESTION, transcript=True):
        payload = {"prompt": prompt, "session_id": self.sid}
        if transcript:
            path = self.root / "transcript.jsonl"
            rows = [("user", "настрой доступ"), ("assistant", agent_said), ("user", prompt)]
            path.write_text("".join(json.dumps(
                {"type": role, "message": {"content": [{"type": "text", "text": text}]}},
                ensure_ascii=False) + "\n" for role, text in rows))
            payload["transcript_path"] = str(path)
        result = subprocess.run(["/bin/bash", HOOK], input=json.dumps(payload), text=True,
                                capture_output=True, env=self.env, cwd=self.root, timeout=15)
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout)

    def test_answer_about_a_repository_does_not_arm_the_close(self):
        out = self.send(ANSWER)
        self.assertFalse(self.sentinel.exists())
        self.assertIn("Закрыть ли репозиторий", out["hookSpecificOutput"]["additionalContext"])

    def test_next_step_line_about_a_request_counts_as_a_question(self):
        for said in ("Готово.\nДальше: вы: решить, закрыть ли запрос №15", "Проверил. Закрыть запрос №15?"):
            with self.subTest(said=said):
                self.send("закрывай", said)
                self.assertFalse(self.sentinel.exists())

    def test_every_other_close_word_still_arms_the_close(self):
        for prompt, said in (
            ("да, закрывай", "Работа готова, проверки прошли."),
            ("да, закрывай", "Закрыть запрос №15? Или закрываем сессию?"),
            ("закрывай сессию", QUESTION),
            ("закрывай без рефлексии", QUESTION),
            ("закрывай", "Запрос №15 закрыт. Что дальше?"),
            ("всё сделал, спасибо, закрывай", QUESTION),
            ("закрывай", "Все задачи закрыты, что-нибудь ещё?"),
            ("закрывай", "Запрос №15 закрыт, нужно что-то ещё?"),
            ("закрывай", "Все задачи выполнены, можно закрыть?"),
            ("закрывай", "Готово.\nДальше: вы: решить, что дальше: запрос №15 закрыт; я предлагаю проверить сайт"),
            ("закрывай", "Фаза Ф341 закрыта? нет вопросов по РП."),
            ("закрывай", "Удалось закрыть задачи, что-нибудь ещё?"),
            ("закрывай", "Получилось закрыть пункт 3, что дальше?"),
            ("закрывай", "Всё готово. Нужно что-то ещё, чтобы закрыть вопрос?"),
        ):
            with self.subTest(prompt=prompt, said=said):
                self.sentinel.unlink(missing_ok=True)
                self.send(prompt, said)
                self.assertTrue(self.sentinel.exists())

    def test_without_a_transcript_the_word_arms_the_close(self):
        self.send(ANSWER, transcript=False)
        self.assertTrue(self.sentinel.exists())


unittest.main(verbosity=1)
PY
