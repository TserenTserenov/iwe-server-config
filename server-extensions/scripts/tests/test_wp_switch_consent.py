"""Consent parser and switch verdict (WP-561 F104). Run: python3 scripts/tests/test_wp_switch_consent.py"""
import itertools
import json
import sys
import tempfile
import unittest
from datetime import datetime, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lib"))
import wp_switch_consent as consent  # noqa: E402

QUESTION = "Нужно изменить охранник по РП-700. Перейти на РП-700?\n\nДальше: вы: ответить, переходить ли на РП-700."


class ParseMessageTest(unittest.TestCase):
    def grant(self, text, reply=None):
        return consent.parse_message(text, reply).get("grant")

    def test_real_pilot_orders_are_recognised(self):
        cases = {
            "В пир-сессии с Кими и Кодексом сделайте РП-507, Ф2": [507],
            "В пир-сесии с Кими и Кодексом сделайте Рп561 проверив актуальность прошлых сессий": [561],
            "давай РП511": [511],
            "нет, я неправильно сказал, тут нужно сделать РП518": [518],
            "РП-561 Ф107, начинаем раздел открытия дня": [561],
            "РП-561 ПСЗ": [561],
            "теперь по РП-602": [602],
            "переходим на РП 484": [484],
            "сделайте РП-561, как в РП-484": [561],
            "РП-608/581 продолжаем": [608, 581],
        }
        for text, expected in cases.items():
            with self.subTest(text=text):
                self.assertEqual(self.grant(text), expected)

    def test_mentions_and_refusals_are_not_consent(self):
        cases = [
            "сделай как в РП-484",
            "сделай по образцу РП-484",
            "займись этим после РП-602",
            "Открой РП-484 и найди сообщения о сходимости за 23.11",
            "делай правки 1-3 в РП-605 и РП-561, в последнем сейчас идет активная работа",
            "РП-587: внести итог по РП-170",
            "РП-602 не трогай, продолжай",
            "РП-484 тут ни при чём",
            "не делай РП-485",
            "не\nделай РП-485",
            "не  делай РП-485",
            "не надо переходить на РП-602",
            "теперь РП-602 не трогай",
            "что там по РП-561?",
            "РП-561 где отчёт",
            "вчера сказали: «переходим на РП-700»",
            "> сделайте РП-700",
            "-- Дальше: вы, в новой беседе на РП-700: сделайте РП-700",
            "сделайте РП-700 и сделайте РП-701",
            "посмотрите inbox/WP-700/WP-700.md",
            "кто должен сделать РП-700?",
            "сделай РП-700? или нет",
            "я хочу сделать РП-700 завтра",
            "попроси Кодекса сделать РП-700",
            "запиши в карточку: сделать РП-700 до пятницы",
            "теперь РП-700 закрыт, продолжаем тут",
            "Вот что ответил Кодекс:\n\nТеперь по РП-602 всё готово",
            "давай РП-700 отложим",
            "давай по РП-700 отчёт",
            "если успеем, сделаем РП-700",
            "вернемся к РП-700 завтра",
            "РП-700 закрыт",
            "РП-700 подождёт",
            "РП-700 уже сделан Кими, сверь",
            "РП-602 — in_progress; 06.12 Ф16 подписка: миграции применены",
            "Кими написал: сделайте РП-700",
            "Посмотри отчёт Кими:\nсделайте РП-700 сегодня",
            "**Дальше:** вы: сделайте РП-700",
            "Дальше (я): сделайте РП-700",
            "<task>сделайте РП-700</task>",
            "```\nсделайте РП-700",
            "сделайте РП-700. стоп",
            "Отправь Кими в почту: сделайте РП-518",
            "передай Кодексу: займись РП-518",
            "Я сказал Кими: сделайте РП-518",
            "Кими просит: сделайте РП-518",
            "он предложил: давай РП-518",
            "Кими пишет, что надо сделать РП-518",
            "напиши Андрею, что нужно сделать РП-518",
            "в карточке написано: нужно сделать РП-518",
            "там сказано: вернись к РП-518",
        ]
        for text in cases:
            with self.subTest(text=text):
                self.assertIsNone(self.grant(text))

    def test_yes_needs_the_single_switch_question(self):
        self.assertEqual(self.grant("да", QUESTION), [700])
        self.assertEqual(self.grant("Да, переходи.", "**Перейти на РП-700?**"), [700])
        self.assertIsNone(self.grant("да"))
        self.assertIsNone(self.grant("да", "Перейти на РП-700? Опубликовать правку?"))
        self.assertIsNone(self.grant("да", "Спрошу так: «Перейти на РП-700?». Опубликовать?"))
        self.assertIsNone(self.grant("да нет", QUESTION))
        self.assertIsNone(self.grant("да, но позже", QUESTION))

    @staticmethod
    def form(*pairs):
        items = [{"questionItemId": "x", "question": q, "answer": a} for q, a in pairs]
        return ("<send_user_message_question_reply>\n" + json.dumps(items, ensure_ascii=False)
                + "\n</send_user_message_question_reply>")

    def test_codex_form_answer_is_consent(self):
        explained = "Перейти на РП560? Запуск Ф19 блокирует инструмент. После исправления вернусь к РП526."
        for question, answer in (
            ("Перейти на РП-700?", "Да"),
            ("Перейти на РП-700 «Конвейер РП»?", "Перейти"),
            ("Перейти на РП-700?", "Перейти на РП-700"),
            (explained, "Да, исправить в РП560"),
        ):
            with self.subTest(question=question, answer=answer):
                self.assertEqual(self.grant(self.form((question, answer))), [560 if question == explained else 700])

    def test_codex_form_with_a_second_question_only_refuses(self):
        when = ("Когда переходить?", "После закрытия РП-561")
        self.assertEqual(consent.parse_message(self.form(("Перейти на РП-700?", "Да"), when)), {})
        self.assertEqual(consent.parse_message(self.form(("Перейти на РП-700?", "Нет"), when)), {"revoke": [700]})

    def test_condition_hidden_in_a_quote_or_after_a_colon_is_not_dropped(self):
        for answer in ("Да, просто не сейчас: после закрытия РП-561", "Перейти, просто не сейчас: позже",
                       "Да, «после закрытия РП-561»", "Ок, отправь сначала отчёт: потом решим",
                       "Да, просто сначала закрой текущий: потом перейдём", "Давай, просто не сейчас: после обеда",
                       "Да, просьба: не сегодня", "Да, сообщи Кими, что переход отменяется",
                       "Да, предложи сначала план: без него не переходи",
                       "да «только после закрытия РП-561»", 'ок "не надо"', "да `не надо`", "да\n> не надо", "да?"):
            with self.subTest(answer=answer):
                self.assertIsNone(self.grant(self.form(("Перейти на РП-700?", answer))))
                self.assertIsNone(self.grant(answer, "Перейти на РП-700?"))

    def test_editor_context_around_yes_is_not_part_of_the_answer(self):
        prompt = "<ide_opened_file>The user opened /tmp/a.md</ide_opened_file>\nда"
        self.assertEqual(self.grant(prompt, "Перейти на РП-700?"), [700])

    def test_question_must_close_the_reply(self):
        for reply in ("Перейти на РП-700? Нет, сначала закроем РП-561.", "Перейти на РП-700? Или остаться.",
                      "Перейти на РП-700?\n\nДальше: вы: подтвердить заливку текущей правки.",
                      "Перейти на РП-700 `или остаться`?", "Перейти на РП-700 <i>только после закрытия</i>?",
                      "Остаться в РП-561 или\nперейти на РП-700?", "Мне отложить и не\nперейти на РП-700?",
                      "Что выбрать:\n- остаться в РП-561 или\n- перейти на РП-700?",
                      "Залить правку? Кими пишет:\nПерейти на РП-700?", "Залить?\n```\nПерейти на РП-700?",
                      "Залить правку?\n<details>\nПерейти на РП-700?"):
            with self.subTest(reply=reply):
                self.assertIsNone(self.grant("да", reply))
        for reply in ("Правка в другом РП. **Перейти на РП-700?**", "Готово.\n\nПерейти на РП-700 «Конвейер РП»?",
                      "Перейти на РП-700?\n\nДальше: вы: ответить, перейти ли на РП-700."):
            with self.subTest(reply=reply):
                self.assertEqual(self.grant("да", reply), [700])

    def test_codex_form_doubt_is_not_consent(self):
        question = "Перейти на РП-700?"
        for answer in ("Да, вопрос понятен", "Да, я понял про РП-700", "Да, не сейчас РП-700", "РП-700", "Да, но сначала РП-561", "Да, после РП-561", "Да, позже", "Да?",
                       "Перейти на РП-701", "Да, исправить в РП-701", "Остаться в РП-561", "", "Не переходить на РП-700",
                       "Да, переходи, но сначала проверь тесты в РП-700"):
            with self.subTest(answer=answer):
                self.assertEqual(consent.parse_message(self.form((question, answer))), {})
        for asked in ("Продолжить РП-700?", "Перейти на РП-700 или РП-701?", "Перейти на РП-700? Опубликовать?",
                      "Спрошу: «Перейти на РП-700?»", "Перейти на Ф2 РП-700?",
                      "Перейти на РП-700 или остаться здесь?", "Перейти на РП-700 позже, а сейчас закончить текущий?",
                      "Перейти на РП-700 не сейчас, а после закрытия?", "Перейти на РП-700 запрещено: остаться в текущем?",
                      "Перейти на РП-700 для правки, а пока закончить текущий?",
                      "Перейти на РП-700 для отмены перехода?", "Перейти на РП-700? Да — остаться в РП-561.",
                      "Перейти на РП-700? Или остаться в РП-561 и закончить фазу.", "Перейти на РП-700? Нет.",
                      "Перейти на РП-700 \"или остаться\"?", "Перейти на РП-700 `или остаться`?",
                      "Перейти на РП-700 <i>только после закрытия РП-561</i>?", "Перейти на «старый» РП-700?",
                      "Перейти на РП-700?\n> «Да» означает остаться"):
            with self.subTest(question=asked):
                self.assertEqual(consent.parse_message(self.form((asked, "Да"))), {})
        self.assertEqual(consent.parse_message(self.form((question, "Да"), ("Перейти на РП-701?", "Да"))), {})

    def test_codex_form_refusal_takes_back_only_the_asked_wp(self):
        self.assertEqual(consent.parse_message(self.form(("Перейти на РП-700?", "Нет, остаёмся"))), {"revoke": [700]})

    def test_quoted_or_broken_codex_form_is_not_an_answer(self):
        answer = self.form(("Перейти на РП-700?", "Да"))
        broken = "<send_user_message_question_reply>[{]</send_user_message_question_reply>"
        for text in ("Смотри, я уже отвечал: " + answer, answer + "\nэто было вчера", broken,
                     "<send_user_message_question_reply>[1, {}]</send_user_message_question_reply>"):
            with self.subTest(text=text):
                self.assertEqual(consent.parse_message(text), {})

    def test_revocation(self):
        self.assertEqual(consent.parse_message("стоп"), {"revoke": "all"})
        self.assertEqual(consent.parse_message("нет"), {"revoke": "all"})
        self.assertEqual(consent.parse_message("не надо переходить на РП-602"), {"revoke": [602]})
        for text in ("не переходи на РП-518", "не надо делать РП-518", "не делай пока РП-518"):
            with self.subTest(text=text):
                self.assertEqual(consent.parse_message(text), {"revoke": [518]})
        self.assertEqual(consent.parse_message("не надо длинных отчётов, пишите коротко и по делу всегда"), {})
        for text in ("подожди, я вставлю текст", "не нужно объяснять", "не трогай файл"):
            with self.subTest(text=text):
                self.assertEqual(consent.parse_message(text), {})

    def test_order_for_later_is_not_consent_and_takes_back_the_earlier_one(self):
        for text in (
            "Переходи на РП-700, но не сейчас", "Переходи на РП-700, только не сегодня",
            "Переходи на РП-700, но не прямо сейчас", "Переходи на РП-700, но не сразу",
            "Сделай РП-700 с проверкой, но не сейчас", "Сделай РП-700,\nно не сейчас",
            "Сделай РП-700, только сначала закрой РП-561", "Сделай РП-700, но вначале закрой РП-561",
            "Переходи на РП-700, только закрой РП-561", "Переходи на РП-700, но доделай текущий",
            "Сделай РП-700, но сначала залей правку", "сделай РП-700, но перед этим закрой РП-561",
            "сделайте РП-700 после закрытия РП-561", "Переходи на РП-700 после этого",
            "Сделай РП-700 после этого созвона", "Закончи фазу. Переходи на РП-700 после этого.",
            "сделай РП-700, когда закончишь РП-561", "сделай РП-700, как закончишь РП-561",
            "сделай РП-700, если пройдут тесты", "займись РП-700, как только сольют запрос",
            "сделай РП-700 через два часа", "сделай РП-700 через 2 часа", "сделай РП-700 завтра утром",
            "сделай РП-700 в понедельник", "сделай РП-700 в следующей сессии", "Переходи на РП-700 потом",
            "Когда закончишь, переходи на РП-700", "Если пройдут тесты, переходи на РП-700",
            "Когда закончишь с проверкой карточки, переходи на РП-700",
            "После закрытия РП-561 переходи на РП-700", "Завтра сделай РП-700", "Через час переходи на РП-700",
            "Сначала закрой РП-561, потом сделай РП-700",
            "Переходи на РП-700. Но не сейчас.", "Переходи на РП-700. Не сейчас, позже.",
            "Переходи на РП-700. Давай завтра.", "Переходи на РП-700. Лучше завтра.",
            "Сделай РП-700. Только сначала закрой РП-561.", "Сделай РП-700. Но сначала закрой сессию.",
            "Сначала закрой РП-561. Переходи на РП-700.",
            "завтра нужно сделать РП-700", "Сделай РП-700, но как скажу", "Сделай РП-700. Но как скажу.",
            "Сделай РП-700. После обеда.", "Сделай РП-700. Но если пройдут тесты.",
            "Сделай РП-700 потом, если будет время", "Сделай РП-700 потом, времени нет",
            "Сделай РП-700 после этого, если получится", "Переходи на РП-700 потом, посмотрим",
            "Сделай РП-700 позже, обсудим", "Сделай РП-700, отложим, посмотрю", "Переходи на РП-700 завтра, вернёмся к этому",
            "Переходи на РП-700 позже, я скажу", "Сделай РП-700 завтра, я напомню", "Сделай РП-700 завтра, начнём",
            "Сделай РП-700 позже, сообщу", "РП-700, начинаем завтра", "РП-700, но не сейчас", "Давай РП-700, но не сейчас",
        ):
            with self.subTest(text=text):
                self.assertEqual(consent.parse_message(text), {"revoke": [700]})

    def test_deferring_answer_takes_back_the_asked_switch(self):
        for answer in ("не сейчас", "позже", "да, но не сейчас", "Давай завтра.", "пока нет", "нет, позже",
                       "не сейчас, я занят", "да, но сначала закрой РП-561", "не сейчас, сначала закрой РП-561"):
            with self.subTest(answer=answer):
                self.assertEqual(consent.parse_message(answer, "Перейти на РП-700?"), {"revoke": [700]})
                self.assertEqual(consent.parse_message(answer, "Залить правку?"), {})

    def test_time_and_conditions_of_the_work_leave_the_order_in_force(self):
        for text in (
            "Сделай РП-700. Если найдёшь ошибки, исправь.", "Сделай РП-700. Сначала прочитай карточку.",
            "Сделай РП-700, сначала прочитай карточку", "Сначала сделай РП-700",
            "Сделай РП-700. Отчёт пришли завтра.", "Сделай РП-700. Завтра посмотрю.",
            "Сделай РП-700. Вечером проверю.", "Сделай РП-700. Через час вернусь.",
            "Сделай РП-700. Позже обсудим результат.", "Сделай РП-700, через час вернусь",
            "Сделай РП-700, завтра я посмотрю", "Сделай РП-700, дедлайн завтра", "Сделай РП-700 до завтра",
            "сделай РП-700, после этого заливай", "Сделай РП-700 и после проверки заливай",
            "Займись РП-700, там тесты падают после слияния", "Сделай РП-700 сейчас, а РП-701 завтра",
            "Сделай РП-700. Когда закончишь, закрой РП-561 тоже.", "Сделай РП-700. После него закрой РП-561.",
            "Сделай РП-700. Когда закончишь фазу, напиши.", "Сделай РП-700. После закрытия фазы напиши отчёт.",
            "Сделай РП-700. Завтра дедлайн.", "Сделай РП-700. Вечером созвон.",
            "Сделай РП-700, потом заливай", "Сделай РП-700, потом закрывай",
            "сделай РП-700 и закрывай", "сделай РП-700, но без длинного отчёта", "сделай РП-700, только коротко",
            "Закрой РП-561 и переходи на РП-700",
        ):
            with self.subTest(text=text):
                self.assertEqual(consent.parse_message(text), {"grant": [700]})
        for text in ("Сделай РП-701, но не сейчас. Сделай РП-700.", "Сделай РП-700. Завтра сделай РП-701."):
            with self.subTest(text=text):
                self.assertEqual(consent.parse_message(text), {"grant": [700], "revoke": [701]})

    def test_order_survives_stop(self):
        for text in ("сделайте РП-700. Только не трогай хуки", "сделайте РП-700, не надо длинных отчётов",
                     "передумал, сделайте РП-700", "стоп. сделайте РП-700"):
            with self.subTest(text=text):
                self.assertEqual(self.grant(text), [700])


class TranscriptTest(unittest.TestCase):
    def reply(self, entries, prompt="да"):
        with tempfile.NamedTemporaryFile("w", suffix=".jsonl", delete=False) as handle:
            handle.write("".join(json.dumps(e, ensure_ascii=False) + "\n" for e in entries))
        self.addCleanup(Path(handle.name).unlink)
        return consent.previous_reply_from_transcript(handle.name, prompt)

    @staticmethod
    def entry(kind, text, message_id=None):
        return {"type": kind, "message": {"id": message_id, "content": [{"type": "text", "text": text}]}}

    def test_takes_the_last_agent_message(self):
        entries = [self.entry("assistant", "старое", "a"), self.entry("assistant", "Перейти на РП-700?", "b"),
                   self.entry("user", "да")]
        self.assertEqual(self.reply(entries), "Перейти на РП-700?")

    def test_joins_one_message(self):
        entries = [self.entry("assistant", "Нужна правка.", "b"), self.entry("assistant", "Перейти на РП-700?", "b"),
                   {"type": "user", "message": {"content": [{"type": "tool_result", "content": "ok"}]}},
                   {**self.entry("user", "служебная вставка"), "isMeta": True}]
        self.assertEqual(self.reply(entries), "Нужна правка.\nПерейти на РП-700?")

    def test_unflushed_reply_gives_nothing(self):
        entries = [self.entry("assistant", "Перейти на РП-700?", "a"), self.entry("user", "сначала другое")]
        self.assertIsNone(self.reply(entries))


class CheckTest(unittest.TestCase):
    NOW = datetime(2026, 12, 7, 12, 0, tzinfo=timezone.utc)

    def setUp(self):
        self.dir = Path(tempfile.mkdtemp())
        self.journal = self.dir / "witness.jsonl"
        self.sessions = self.dir / "sessions"
        self.sessions.mkdir()

    def mark(self, name, wp, created, harness="conv", extra=""):
        (self.sessions / name).write_text(
            f"wp: {wp}\ncreated_at: {created}\nharness_session_id: {harness}\n{extra}", encoding="utf-8")

    def say(self, ts, **switch):
        with self.journal.open("a", encoding="utf-8") as handle:
            handle.write(json.dumps({"ts": ts, "switch": switch}) + "\n")

    def verdict(self, wp="WP-700"):
        return consent.check(self.sessions, self.journal, "claude-code", "conv", wp, now=self.NOW)["verdict"]

    def test_first_and_same(self):
        self.assertEqual(self.verdict(), "first")
        self.mark("claude-code-1.open", "WP-700", "2026-12-07T11:00:00Z")
        self.assertEqual(self.verdict(), "same")

    def test_marks_of_one_second_follow_the_recorded_switch(self):
        # Every order of file names: the directory listing must not decide.
        same_second = "2026-12-05T10:00:00Z"
        opened = (("WP-561", ""), ("WP-700", "switch_from: WP-561\n"), ("WP-701", "switch_from: WP-700\n"))
        for names in itertools.permutations(("a", "b", "c")):
            with self.subTest(names=names):
                for name, (wp, extra) in zip(names, opened):
                    self.mark(f"claude-code-{name}.open", wp, same_second, extra=extra)
                self.assertEqual(self.verdict("WP-701"), "same")
                self.assertEqual(self.verdict("WP-561"), "missing")
                self.assertEqual(self.verdict("WP-700"), "missing")
        self.mark("claude-code-later.open", "WP-700", "2026-12-05T10:00:01Z")
        self.assertEqual(self.verdict("WP-700"), "same")

    def test_closed_mark_still_counts_and_other_conversations_do_not(self):
        self.mark("claude-code-1.open.closed", "WP-561", "2026-12-07T11:00:00Z")
        self.mark("claude-code-2.open", "WP-700", "2026-12-07T11:30:00Z", harness="other")
        self.mark("codex-3.open", "WP-700", "2026-12-07T11:40:00Z")
        self.mark("claude-code-4.open", "unknown", "2026-12-07T11:50:00Z")
        self.assertEqual(self.verdict(), "missing")

    def test_consent_is_fresh_unused_and_not_revoked(self):
        self.mark("claude-code-1.open", "WP-561", "2026-12-07T11:00:00Z")
        self.say("2026-12-07T09:00:00Z", grant=[700])
        self.assertEqual(self.verdict(), "missing")  # expired
        self.say("2026-12-07T11:55:00Z", grant=[700])
        self.assertEqual(self.verdict(), "consented")
        self.assertEqual(self.verdict("WP-701"), "missing")
        self.say("2026-12-07T11:56:00Z", revoke="all")
        self.assertEqual(self.verdict(), "missing")
        self.say("2026-12-07T11:57:00Z", **consent.parse_message("сделай РП-700"))
        self.assertEqual(self.verdict(), "consented")
        self.say("2026-12-07T11:58:00Z", **consent.parse_message("переходи на РП-700, но не сейчас"))
        self.assertEqual(self.verdict(), "missing")

    def test_odd_journal_lines_do_not_break_the_check(self):
        self.mark("claude-code-1.open", "WP-561", "2026-12-07T11:00:00Z")
        self.journal.write_text('[1]\n{"ts": "вчера", "switch": {"grant": [700]}}\n', encoding="utf-8")
        self.assertEqual(self.verdict(), "missing")

    def test_spent_consent_and_superseded_order(self):
        self.say("2026-12-07T11:00:00Z", grant=[561])
        self.mark("claude-code-1.open.closed", "WP-561", "2026-12-07T11:01:00Z",
                  extra="switch_consent_ts: 2026-12-07T11:00:00Z\n")
        self.say("2026-12-07T11:30:00Z", grant=[700])
        self.mark("claude-code-2.open", "WP-700", "2026-12-07T11:31:00Z",
                  extra="switch_consent_ts: 2026-12-07T11:30:00Z\n")
        self.assertEqual(self.verdict("WP-561"), "missing")


if __name__ == "__main__":
    unittest.main(verbosity=1)
