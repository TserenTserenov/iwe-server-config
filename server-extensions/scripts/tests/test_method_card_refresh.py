#!/usr/bin/env python3
"""Tests for scripts/lib/method_card_refresh.py (WP-620 F7). Run: python3 scripts/tests/test_method_card_refresh.py"""

import http.server
import json
import os
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from types import SimpleNamespace

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts" / "lib"))
import method_card_refresh as mcr  # noqa: E402

REAL_CHECKER = Path.home() / "IWE" / "FMT-exocortex-template" / "scripts" / "check-card-terms.py"
STAND_LIBRARY = Path.home() / "IWE" / ".iwe-runtime" / "stand" / "method-library-card264"
TABLE_HEADER = "| Термин (RU) | Term (EN) | Не использовать / альтернативы | Где употребляется | Утвердил |"
TABLE_RULE = "|---|---|---|---|---|"
TODAY = "2026-12-08"
NO_SCRIPTS = mcr.Scripts(Path("-"), Path("-"), Path("-"))

SOURCE_V1 = "---\nid: M.1\nname_ru: Метод один\n---\n# Метод\n\nШаг один: сделать **первое**.\n\nШаг два: проверить.\n"
SOURCE_V2 = "---\nid: M.1\nname_ru: Метод первый\n---\n# Метод\n\nШаг один: сделать **первое** и **Новое понятие**.\n\nШаг два: проверить.\n"
EDITOR_TEXT = " ".join(["Editor rule: keep the conversation short and ask one question at a time."] * 6)
CARD_BODY = f"# Method One\n\n## Steps\n\n1. Do the first thing.\n2. Check the result.\n\n## Rules for the guide\n\n{EDITOR_TEXT}\n"


def row(term_ru="Первое", term_en="First", forbidden=(), approved_by="pilot"):
    return SimpleNamespace(term_ru=term_ru, term_en=term_en, forbidden=forbidden, approved_by=approved_by)


class FakeChecker:
    """Same interface as scripts/check-card-terms.py; forbids the word 'Concern'."""

    @staticmethod
    def parse_tables(text):
        return [row()] if "Термин (RU)" in text else []

    @staticmethod
    def check_card(text, rows):
        return [
            SimpleNamespace(line=n, found="Concern", kind="forbidden", term_ru="Беспокойство", use_instead="Worry")
            for n, line in enumerate(text.splitlines(), 1) if "Concern" in line
        ]


def run_git(repo, *args):
    subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True, text=True)


def init_repo(path: Path, remote: str = "") -> Path:
    path.mkdir(parents=True)
    run_git(path, "init", "-q", "-b", "main")
    run_git(path, "config", "user.email", "t@example.com")
    run_git(path, "config", "user.name", "t")
    run_git(path, "config", "core.hooksPath", "/dev/null")  # the machine-wide hooks are not under test
    if remote:
        run_git(path, "remote", "add", "origin", remote)
    return path


def commit_file(repo: Path, rel: str, text: str, newline: str = "\n") -> str:
    target = repo / rel
    target.parent.mkdir(parents=True, exist_ok=True)
    with open(target, "w", encoding="utf-8", newline=newline) as handle:
        handle.write(text)
    run_git(repo, "add", rel)
    run_git(repo, "commit", "-q", "-m", f"update {rel}")
    return subprocess.run(["git", "-C", str(repo), "rev-parse", "HEAD"], capture_output=True, text=True, check=True).stdout.strip()


def make_card_text(commit: str, body: str = CARD_BODY, **overrides) -> str:
    header = {
        "card_version": "0.1.0",
        "edition": {"kind": "translation", "notes": ["Added: Rules for the guide."]},
        "method_id": "t:M.1",
        "origin": {
            "commit": commit, "path": "methods/M.md", "repository": "https://github.com/Org/PACK-test",
            "source_method_id": "M.1", "url": f"https://github.com/Org/PACK-test/blob/{commit}/methods/M.md",
        },
        "title": {"en": "Method One", "ru": "Метод один"},
        **overrides,
    }
    return mcr.render_card(header, body)


def edit(**kw):
    return {"section": "## Steps", "old": "Do the first thing.", "new": "Do the first thing well.", "reason": "r", **kw}


class Fixture:
    """A pack with two versions of one source and a library card pinned to the first."""

    def __init__(self, base: Path):
        self.base = base
        self.pack = init_repo(base / "packs" / "PACK-test", "https://github.com/Org/PACK-test.git")
        self.v1 = commit_file(self.pack, "methods/M.md", SOURCE_V1)
        commit_file(self.pack, "terms/T.md", f"{TABLE_HEADER}\n{TABLE_RULE}\n| Первое | First | — | M.1 | pilot |\n")
        self.v2 = commit_file(self.pack, "methods/M.md", SOURCE_V2)
        self.library = init_repo(base / "library")
        commit_file(self.library, "sources/t/cards/M.1/METHOD.md", make_card_text(self.v1))
        self.strategy = init_repo(base / "strategy")
        commit_file(self.strategy, "inbox/WP-608/INBOX.md", "# inbox\n")
        checker = base / "checker.py"
        checker.write_text(
            "from types import SimpleNamespace as S\n"
            "def parse_tables(text):\n    return [S(term_ru='Первое', term_en='First', forbidden=(), approved_by='pilot')] if 'Термин (RU)' in text else []\n"
            "def check_card(text, rows):\n    return []\n", encoding="utf-8")
        self.config = mcr.Config(
            library=self.library, library_ref="HEAD", packs_root=base / "packs", pack_ref="HEAD",
            strategy=self.strategy, strategy_ref="main", terms_checker=checker, fetch=False,
        )

    def card(self) -> mcr.Card:
        return mcr.parse_card((self.library / "sources/t/cards/M.1/METHOD.md").read_text(encoding="utf-8"), "card")

    def allow_phrase(self):
        commit_file(self.strategy, mcr.NOT_TERMS_FILE, "# phrases that are not terms\nНовое понятие\n")

    def record_reported(self, outcome: mcr.Outcome):
        commit_file(self.strategy, f"{outcome.folder}/report.md", mcr.render_report(outcome, "lib", TODAY))


def make_scripts(base: Path, inbox: Path, publish: Path, test) -> mcr.Scripts:
    """A fake session guard that keeps a real mark file and logs its calls."""
    guard = base / "scripts" / "fake-guard.sh"
    guard.parent.mkdir(exist_ok=True)
    sessions = base / ".iwe-runtime" / "sessions"
    sessions.mkdir(parents=True, exist_ok=True)
    test.guard_log = base / "guard.log"
    mark = sessions / "claude-code-housekeeping-method-card-refresh.open"
    guard.write_text(
        f'#!/bin/bash\necho "$*" >> "{test.guard_log}"\n'
        f'case "$1" in open) touch "{mark}" ;; close) [ -n "$FAKE_GUARD_KEEP" ] && exit 7; rm -f "{mark}" ;; esac\n',
        encoding="utf-8")
    return mcr.Scripts(inbox, publish, guard)


def reply_json(**kw):
    base = {"no_semantic_change": False, "summary": "s", "edits": [], "new_terms": [],
            "out_of_scope": [], "conflicts": [], "header_followups": []}
    return json.dumps({**base, **kw})


class CardFormatTests(unittest.TestCase):
    def test_roundtrip_keeps_unk(self):
        text = make_card_text("a" * 40, extra_field={"kept": True})
        card = mcr.parse_card(text, "x")
        self.assertEqual(mcr.render_card(card.header, card.body), text)
        self.assertEqual(card.header["extra_field"], {"kept": True})

    def test_bad_header_refused(self):
        for text in (make_card_text("a" * 40).replace("\n", "\r\n"), "no header at all", "---\n{not json}\n---\nbody"):
            with self.subTest(text=text[:20]), self.assertRaises(mcr.RefreshError):
                mcr.parse_card(text, "x")

    def test_folder_name_is_safe(self):
        self.assertEqual(mcr.folder_name("iwe:DP.METHOD.263"), "iwe-DP.METHOD.263")
        self.assertEqual(mcr.folder_name(".."), "unnamed-card")

    @unittest.skipUnless(STAND_LIBRARY.is_dir(), "no library clone on this machine")
    def test_real_cards_roundtrip(self):
        paths = mcr.list_card_paths(STAND_LIBRARY, "origin/HEAD")
        self.assertGreaterEqual(len(paths), 7)
        for path in paths:
            mcr.parse_card(mcr.git_show(STAND_LIBRARY, "origin/HEAD", path), path)


class CompareTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.fx = Fixture(Path(self.tmp.name))

    def tearDown(self):
        self.tmp.cleanup()

    def compare(self, card=None):
        return mcr.compare_card(card or self.fx.card(), self.fx.config.packs_root, "HEAD")

    def test_changed(self):
        result = self.compare()
        self.assertEqual((result.status, result.head_commit), (mcr.CHANGED, self.fx.v2))
        self.assertIn("Новое понятие", result.head)

    def test_current(self):
        self.assertEqual(self.compare(mcr.parse_card(make_card_text(self.fx.v2), "x")).status, mcr.CURRENT)

    def test_missing_unreachable(self):
        run_git(self.fx.pack, "mv", "methods/M.md", "methods/renamed.md")
        run_git(self.fx.pack, "commit", "-q", "-m", "rename")
        self.assertEqual(self.compare().status, mcr.ORIGINAL_MISSING)
        run_git(self.fx.pack, "mv", "methods/renamed.md", "methods/M.md")
        run_git(self.fx.pack, "commit", "-q", "-m", "back")
        self.assertEqual(self.compare(mcr.parse_card(make_card_text("b" * 40), "x")).status, mcr.BASE_UNREACHABLE)
        card = self.fx.card()
        card.header["origin"]["source_method_id"] = "OTHER"
        self.assertEqual(self.compare(card).status, mcr.SOURCE_MISMATCH)

    def test_pack_unavailable(self):
        card = self.fx.card()
        card.header["origin"]["repository"] = "https://github.com/Org/PACK-absent"
        self.assertEqual(self.compare(card).status, mcr.SOURCE_UNAVAILABLE)
        run_git(self.fx.pack, "remote", "set-url", "origin", "https://github.com/Org/OTHER.git")
        self.assertEqual(self.compare().status, mcr.SOURCE_UNAVAILABLE)

    def test_no_origin(self):
        card = self.fx.card()
        del card.header["origin"]
        self.assertEqual(self.compare(card).status, mcr.CARD_UNREADABLE)

    def test_bad_pack_ref_is_loud(self):
        with self.assertRaises(mcr.EnvironmentFailure):
            mcr.compare_card(self.fx.card(), self.fx.config.packs_root, "origin/HEAD")


class EditTests(unittest.TestCase):
    def test_apply_anchored(self):
        result = mcr.apply_edits(CARD_BODY, [edit()])
        self.assertIn("Do the first thing well.", result)
        self.assertIn(EDITOR_TEXT, result)

    def test_apply_rejections(self):
        body = "## Steps\n\nrepeat repeat\n\n## Other\n\nrepeat\n" + "x" * 400 + "\n"
        bad = [
            {"section": "## Steps", "old": "repeat", "new": "x"},
            {"section": "## Absent", "old": "repeat", "new": "x"},
            {"section": "## Other", "old": "repeat", "new": "повтор"},
            {"section": "## Other", "old": "repeat", "new": "repeat"},
            {"section": "## Other", "old": "repeat", "new": "  "},
            {"section": "## Steps", "old": "## Steps\n\nrepeat repeat", "new": "replaced"},
        ]
        for one in bad:
            with self.subTest(edit=one), self.assertRaises(mcr.RefreshError):
                mcr.apply_edits(body, [{"reason": "r", **one}])
        with self.assertRaises(mcr.RefreshError):
            mcr.apply_edits(CARD_BODY, [edit(old="the first thing"), edit(old="first thing.")])

    def test_large_rewrite_refused(self):
        with self.assertRaises(mcr.RefreshError):
            mcr.apply_edits(CARD_BODY, [{"section": "## Rules for the guide", "old": EDITOR_TEXT, "new": "Short.", "reason": "r"}])

    def test_growth_and_shrink_r(self):
        inflated = {"section": "## Steps", "old": "Do the first thing.", "new": "Do it. " * 200, "reason": "r"}
        shrunk = {"section": "## Rules for the guide", "old": EDITOR_TEXT[:60], "new": ".", "reason": "r"}
        new_heading = edit(new="Do the first thing.\n\n## Extra section")
        for one in (inflated, shrunk, new_heading):
            with self.subTest(edit=one["new"][:20]), self.assertRaises(mcr.RefreshError):
                mcr.apply_edits(CARD_BODY, [one])

    def test_code_fence(self):
        body = "## Steps\n\n~~~\n## Fake\n~~~\n\ntext " + "y" * 100 + "\n"
        with self.assertRaises(mcr.RefreshError):
            mcr.apply_edits(body, [{"section": "## Fake", "old": "text", "new": "x", "reason": "r"}])

    def test_header_update(self):
        card = mcr.parse_card(make_card_text("a" * 40), "x")
        sha = "c" * 40
        header = mcr.update_header(card.header, commit=sha, name_ru="Метод первый", summary="Source changed.", today=TODAY)
        self.assertEqual(header["card_version"], "0.1.1")
        self.assertEqual(header["origin"]["commit"], sha)
        self.assertTrue(header["origin"]["url"].endswith(f"/blob/{sha}/methods/M.md"))
        self.assertEqual(header["title"]["ru"], "Метод первый")
        self.assertIn("realigned with source commit cccccc", header["edition"]["notes"][-1])
        self.assertEqual(list(header), list(card.header))
        self.assertEqual(card.header["card_version"], "0.1.0")
        kept = mcr.update_header(card.header, commit=sha, name_ru="", summary="s", today=TODAY)
        self.assertEqual(kept["title"]["ru"], "Метод один")

    def test_header_refusals(self):
        card = mcr.parse_card(make_card_text("a" * 40), "x")
        card.header["origin"]["url"] = "https://example.com/somewhere"
        with self.assertRaises(mcr.RefreshError):
            mcr.update_header(card.header, commit="c" * 40, name_ru="", summary="s", today=TODAY)
        card = mcr.parse_card(make_card_text("a" * 40), "x")
        card.header["edition"] = {"kind": "translation"}
        with self.assertRaises(mcr.RefreshError):
            mcr.update_header(card.header, commit="c" * 40, name_ru="", summary="s", today=TODAY)

    def test_header_update_without_origin_url(self):
        card = mcr.parse_card(make_card_text("a" * 40), "x")
        del card.header["origin"]["url"]
        sha = "c" * 40
        header = mcr.update_header(card.header, commit=sha, name_ru="", summary="s", today=TODAY)
        self.assertEqual(header["origin"]["commit"], sha)
        self.assertNotIn("url", header["origin"])
        self.assertEqual(header["card_version"], "0.1.1")

    def test_name_ru_only_when_r(self):
        self.assertEqual(mcr.changed_name_ru(SOURCE_V1, SOURCE_V2), "Метод первый")
        self.assertEqual(mcr.changed_name_ru(SOURCE_V1, SOURCE_V1.replace("проверить", "проверить дважды")), "")


class TermAndReplyTests(unittest.TestCase):
    def test_a_changed_date_inside_a_bold_line_is_not_a_new_term(self):
        # Found in the 08.12.2026 acceptance run: DP.METHOD.053, "ЗАКРЫТ 2026-06-05" corrected to "2026-06-06".
        old = "**Онтологический долг (Ф1) — ЗАКРЫТ 2026-06-05 (РП378 Ф1).**\n"
        new = "**Онтологический долг (Ф1) — ЗАКРЫТ 2026-06-06 (РП378 Ф1).**\n"
        self.assertEqual(mcr.new_russian_phrases(old, new, [row()], set()), [])

    def test_digits_do_not_hide_a_really_new_term(self):
        old = "**Онтологический долг (Ф1) — ЗАКРЫТ 2026-06-05.**\n"
        new = old + "**Прожектор внимания 2**\n"
        self.assertEqual(mcr.new_russian_phrases(old, new, [row()], set()), ["прожектор внимания 2"])

    def test_new_phrases(self):
        self.assertEqual(mcr.new_russian_phrases(SOURCE_V1, SOURCE_V2, [row()], set()), ["новое понятие"])
        self.assertEqual(mcr.new_russian_phrases(SOURCE_V1, SOURCE_V2, [row()], {"Новое понятие"}), [])

    def test_unapproved_row_is_n(self):
        rows = [row(), row("Новое понятие", "", approved_by="—"), row("Новое понятие", "New", approved_by="")]
        approved = [r for r in rows if mcr.is_approved(r)]
        self.assertEqual(len(approved), 1)
        self.assertEqual(mcr.new_russian_phrases(SOURCE_V1, SOURCE_V2, approved, set()), ["новое понятие"])

    def test_approved_table_comm(self):
        with_table = SOURCE_V1 + "| Первое | First | не «требование к системе» | M.1 | пилот |\n"
        self.assertEqual(mcr.new_russian_phrases(SOURCE_V1, with_table, [row()], set()), [])
        stray = SOURCE_V1 + "| Иное | Other | не «требование к системе» | M.1 | пилот |\n"
        self.assertEqual(mcr.new_russian_phrases(SOURCE_V1, stray, [row()], set()), ["требование к системе"])

    def test_relevant_rows_follo(self):
        rows = [row(), row("Другое", "Other")]
        self.assertEqual([r.term_en for r in mcr.relevant_rows(rows, SOURCE_V2)], ["First"])

    def test_inflected_terms_match(self):
        rows = [row("Рабочий продукт", "Work Product"), row("Конфликтное облако", "Evaporating Cloud")]
        source = "Для каждого рабочего продукта назвать результат."
        self.assertEqual([r.term_en for r in mcr.relevant_rows(rows, source)], ["Work Product"])
        self.assertTrue(mcr.same_term("Новое понятие", "новым понятием"))
        self.assertFalse(mcr.same_term("Новое понятие", "новое правило"))
        inflected = SOURCE_V1.replace("**первое**", "**первое** с **новым понятием**")
        self.assertEqual(mcr.new_russian_phrases(SOURCE_V1, inflected, [row()], {"Новое понятие"}), [])

    def test_model_json(self):
        parsed = mcr.parse_model_json("```json\n" + reply_json() + "\n```")
        self.assertEqual((parsed["edits"], parsed["header_followups"]), ([], []))
        bad = ["not json", "[]", json.dumps({"edits": [{"section": "x"}]}), json.dumps({"new_terms": [{"ru": 1}]}),
               json.dumps({"conflicts": None}), json.dumps({"out_of_scope": "text"}), json.dumps({"no_semantic_change": "yes"})]
        for text in bad:
            with self.subTest(text=text), self.assertRaises(mcr.RefreshError):
                mcr.parse_model_json(text)

    def test_tags_carry_a_suffix(self):
        card = mcr.parse_card(make_card_text("a" * 40), "x")
        message = mcr.build_user_message(card, SOURCE_V1, "diff", [row()], "abc123")
        self.assertIn("<card_abc123>", message)
        self.assertIn("</source_old_abc123>", message)
        with self.assertRaises(mcr.RefreshError):
            mcr.build_user_message(card, "text with abc123 inside", "diff", [], "abc123")


class ProcessingTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.fx = Fixture(Path(self.tmp.name))
        self.card = self.fx.card()
        self.comparison = mcr.compare_card(self.card, self.fx.config.packs_root, "HEAD")

    def tearDown(self):
        self.tmp.cleanup()

    def process(self, reply, not_terms=("Новое понятие",), comparison=None, card=None):
        def ask(system, user):
            return mcr.ModelReply(reply, 100, 20, "fake-model")

        inputs = mcr.CardInputs(card or self.card, comparison or self.comparison, [row()], [row()], set(not_terms), "k" * 64)
        return mcr.process_changed(inputs, FakeChecker, ask, TODAY)

    def edit_reply(self, **kw):
        return reply_json(summary="Source added a concept.", edits=[edit(new="Do the first thing and the new one.")], **kw)

    def test_draft_ready(self):
        outcome = self.process(self.edit_reply())
        self.assertEqual(outcome.status, mcr.DRAFT_READY)
        draft = mcr.parse_card(outcome.draft, "draft")
        self.assertIn("Do the first thing and the new one.", draft.body)
        self.assertIn(EDITOR_TEXT, draft.body)
        self.assertEqual((draft.header["origin"]["commit"], draft.header["card_version"]), (self.fx.v2, "0.1.1"))
        self.assertEqual(draft.header["title"]["ru"], "Метод первый")
        self.assertIn("+1. Do the first thing and the new one.", outcome.changes)
        self.assertEqual((outcome.input_tokens, outcome.output_tokens, outcome.model), (100, 20, "fake-model"))

    def test_title_kept_without(self):
        head = SOURCE_V1.replace("проверить", "проверить дважды")
        comparison = mcr.Comparison(mcr.CHANGED, "", SOURCE_V1, head, self.fx.v2, "blob")
        outcome = self.process(self.edit_reply(), comparison=comparison)
        self.assertEqual(mcr.parse_card(outcome.draft, "d").header["title"]["ru"], "Метод один")

    def test_pointer_only(self):
        outcome = self.process(reply_json(no_semantic_change=True, summary="Bookkeeping only."))
        self.assertEqual(outcome.status, mcr.POINTER_ONLY)
        self.assertEqual(mcr.parse_card(outcome.draft, "d").body, CARD_BODY)

    def test_no_edits_failure(self):
        outcome = self.process(reply_json())
        self.assertEqual((outcome.status, outcome.draft), (mcr.EDIT_FAILED, ""))

    def test_conflict_or_header(self):
        for extra in ({"conflicts": ["the source drops step 2"]}, {"header_followups": ["use_when must name the new input"]}):
            with self.subTest(extra=extra):
                outcome = self.process(self.edit_reply(**extra))
                self.assertEqual((outcome.status, outcome.draft), (mcr.NEEDS_EDITOR, ""))
                self.assertIn("+1. Do the first thing and the new one.", outcome.changes)
        outcome = self.process(reply_json(no_semantic_change=True, conflicts=["x"]))
        self.assertEqual((outcome.status, outcome.draft), (mcr.NEEDS_EDITOR, ""))

    def test_program_field_followup_dropped(self):
        # Night run 10.12 (DP.METHOD.263): the model asked for origin.commit/url, which update_header sets.
        followup = "Once the card is aligned, update origin.commit and the commit-specific origin.url."
        outcome = self.process(self.edit_reply(header_followups=[followup]))
        self.assertEqual(outcome.status, mcr.DRAFT_READY)
        self.assertEqual((outcome.header_followups, outcome.dropped_followups), ([], [followup]))
        self.assertEqual(mcr.parse_card(outcome.draft, "d").header["origin"]["commit"], self.fx.v2)
        report = mcr.render_report(outcome, "lib", TODAY)
        self.assertIn("## Отброшено: просьбы модели о полях, которые программа обновляет сама", report)
        self.assertIn("origin.commit and the commit-specific origin.url", report)

    def test_mixed_or_unnamed_followup_kept(self):
        for followup in ("Update edition.notes and origin.commit to the new source.",
                         "card_version and title.en must change",
                         "use_when must name the new input"):
            with self.subTest(followup=followup):
                outcome = self.process(self.edit_reply(header_followups=[followup]))
                self.assertEqual((outcome.status, outcome.draft), (mcr.NEEDS_EDITOR, ""))
                self.assertEqual((outcome.header_followups, outcome.dropped_followups), ([followup], []))

    def test_split_header_followups(self):
        header = mcr.parse_card(make_card_text("a" * 40, summary="s", use_when=["x"]), "x").header
        program_only = ["bump card_version, e.g. to the next patch", "origin.url is stale.", "Update `origin.commit` and origin.url to the new revision"]
        editorial = [
            "origin must point elsewhere",                                  # names a non-program key
            "edition.notes is stale",                                       # nested non-program key
            "Summary no longer matches; bump card_version.",                # key at sentence start
            "Use_when must change and card_version too",                    # key with odd case
            "Add a new field `prerequisites_list`; bump card_version.",     # field the header lacks
            "The source file was renamed, so origin.url path is stale.",    # sha swap does not cover it
            "origin.url: point it to the upstream repo, not the fork",
            "The source was relocated; origin.url must follow",
            "the steps changed",                                            # names no field at all
        ]
        kept, dropped = mcr.split_header_followups(program_only + editorial, header)
        self.assertEqual((dropped, kept), (program_only, editorial))

    def test_model_term_holds(self):
        reply = self.edit_reply(new_terms=[{"ru": "Свежее понятие", "en": "Fresh concept", "where": "step 1"}])
        self.assertEqual((self.process(reply).status, self.process(reply).draft), (mcr.AWAITS_TERM, ""))

    def test_not_terms_filter_mo(self):
        reply = self.edit_reply(new_terms=[{"ru": "Новое понятие", "en": "New concept", "where": "step 1"}])
        self.assertEqual(self.process(reply).status, mcr.DRAFT_READY)

    def test_phrase_holds(self):
        outcome = self.process(self.edit_reply(), not_terms=())
        self.assertEqual((outcome.status, outcome.phrases), (mcr.AWAITS_TERM, ["новое понятие"]))

    def test_forbidden_holds_onl(self):
        changed = reply_json(edits=[edit(new="Name the Concern first.")])
        self.assertEqual(self.process(changed).status, mcr.AWAITS_TERM)
        card = mcr.parse_card(make_card_text(self.fx.v1, CARD_BODY.replace("Check the result.", "Check the Concern.")), "c")
        self.assertEqual(self.process(self.edit_reply(), card=card).status, mcr.DRAFT_READY)

    def test_unsafe_no_draft(self):
        self.assertEqual(self.process(reply_json(edits=[edit(old="the ")])).status, mcr.EDIT_FAILED)
        self.assertEqual(self.process("not json").status, mcr.MODEL_FAILED)

        def failing(system, user):
            raise mcr.RefreshError("boom")

        inputs = mcr.CardInputs(self.card, self.comparison, [], [], set(), "k" * 64)
        outcome = mcr.process_changed(inputs, FakeChecker, failing, TODAY)
        self.assertEqual((outcome.status, outcome.detail), (mcr.MODEL_FAILED, "boom"))


class RunTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.fx = Fixture(Path(self.tmp.name))
        self.reply = reply_json(no_semantic_change=True, summary="Bookkeeping.")
        self.calls = 0
        self.fail_with = None

    def tearDown(self):
        self.tmp.cleanup()

    def ask(self, system, user):
        self.calls += 1
        if self.fail_with:
            raise self.fail_with
        self.assertIn("<source_diff_", user)
        return mcr.ModelReply(self.reply, 1, 1, "fake")

    def run_refresh(self):
        return mcr.run_refresh(self.fx.config, self.ask, TODAY)

    def test_e2e_dedup(self):
        self.fx.allow_phrase()
        result = self.run_refresh()
        self.assertEqual([o.status for o in result.outcomes], [mcr.POINTER_ONLY])
        out = Path(self.tmp.name) / "out"
        mcr.publish_outcomes(self.fx.config, result.outcomes, result.library_commit, TODAY, NO_SCRIPTS, out)
        folder = out / result.outcomes[0].folder
        self.assertIn(f"key: {result.outcomes[0].key}", (folder / "report.md").read_text(encoding="utf-8"))
        self.assertTrue((folder / "METHOD.md").is_file())
        self.fx.record_reported(result.outcomes[0])
        self.assertEqual(self.run_refresh().outcomes, [])
        self.assertEqual(self.calls, 1)

    def test_only_gives_the_same(self):
        self.fx.allow_phrase()
        whole = self.run_refresh().outcomes[0].key
        self.fx.config.only = "t:M.1"
        self.assertEqual(self.run_refresh().outcomes[0].key, whole)

    def test_not_terms_reopen_a(self):
        held = self.run_refresh().outcomes
        self.assertEqual([o.status for o in held], [mcr.AWAITS_TERM])
        self.fx.record_reported(held[0])
        self.assertEqual(self.run_refresh().outcomes, [])
        self.fx.allow_phrase()
        self.assertEqual([o.status for o in self.run_refresh().outcomes], [mcr.POINTER_ONLY])

    def test_model_failure_is_re(self):
        self.fx.allow_phrase()
        self.fail_with = mcr.RefreshError("HTTP 529")
        result = self.run_refresh()
        self.assertEqual((result.outcomes, [o.status for o in result.failed]), ([], [mcr.MODEL_FAILED]))
        self.fail_with = None
        self.assertEqual([o.status for o in self.run_refresh().outcomes], [mcr.POINTER_ONLY])
        self.assertEqual(self.calls, 2)

    def test_rejected_key_stops(self):
        self.fx.allow_phrase()
        self.fail_with = mcr.EnvironmentFailure("HTTP 401")
        with self.assertRaises(mcr.EnvironmentFailure):
            self.run_refresh()

    def test_again_ignores_the_r(self):
        self.fx.allow_phrase()
        first = self.run_refresh().outcomes[0]
        self.fx.record_reported(first)
        self.fx.config.only, self.fx.config.again = "t:M.1", True
        self.assertEqual([o.key for o in self.run_refresh().outcomes], [first.key])

    def test_current_free(self):
        commit_file(self.fx.library, "sources/t/cards/M.1/METHOD.md", make_card_text(self.fx.v2))
        result = self.run_refresh()
        self.assertEqual((result.outcomes, result.failed, self.calls), ([], [], 0))

    def test_anomaly(self):
        run_git(self.fx.pack, "rm", "-q", "methods/M.md")
        run_git(self.fx.pack, "commit", "-q", "-m", "delete")
        self.assertEqual([o.status for o in self.run_refresh().outcomes], [mcr.ORIGINAL_MISSING])
        self.assertEqual(self.calls, 0)

    def test_crlf_card_via_git(self):
        commit_file(self.fx.library, "sources/t/cards/M.1/METHOD.md", make_card_text(self.fx.v1), newline="\r\n")
        self.assertEqual([o.status for o in self.run_refresh().outcomes], [mcr.CARD_UNREADABLE])

    def test_bad_strategy_ref(self):
        self.fx.config.strategy_ref = "origin/main"
        with self.assertRaises(mcr.EnvironmentFailure):
            self.run_refresh()

    def scripts(self, publish_body: str):
        inbox = Path(self.tmp.name) / "fake-inbox.sh"
        inbox.write_text(  # like wp-inbox.sh: a delivery id already in the box is not written again
            '#!/bin/bash\nrepo="$3"; id="${@: -1}"; box="$repo/inbox/WP-608/INBOX.md"\n'
            'grep -qF -- "$id" "$box" || echo "entry $id" >> "$box"\n', encoding="utf-8")
        publish = Path(self.tmp.name) / "fake-publish.sh"
        publish.write_text("#!/bin/bash\n" + publish_body, encoding="utf-8")
        return make_scripts(Path(self.tmp.name), inbox, publish, self)

    def test_publish_commit(self):
        self.fx.allow_phrase()
        result = self.run_refresh()
        remote = init_repo(Path(self.tmp.name) / "remote")
        scripts = self.scripts('[ "$3" = --from-commit ] && [ "$5" = --exact-commit ] || exit 9\n'
                                      'git -C "$1" push -q "$FAKE_REMOTE" "$4":refs/heads/published\n')
        os.environ["FAKE_REMOTE"] = str(remote)
        self.addCleanup(os.environ.pop, "FAKE_REMOTE", None)
        message = mcr.publish_outcomes(self.fx.config, result.outcomes, result.library_commit, TODAY, scripts, None)
        self.assertTrue(message.message.startswith("published 1 result(s)"))
        listing = subprocess.run(["git", "-C", str(remote), "ls-tree", "-r", "--name-only", "published"], capture_output=True, text=True, check=True).stdout
        for name in ("report.md", "METHOD.md", "changes.diff", "INBOX.md"):
            self.assertIn(name, listing)
        self.assertEqual(self.worktrees(), 1)
        calls = self.guard_log.read_text(encoding="utf-8").splitlines()
        self.assertTrue(calls[0].startswith("open --housekeeping method-card-refresh "))
        self.assertEqual(sum(c.startswith("note-file ") for c in calls), 4)  # three result files and the inbox
        self.assertTrue(calls[-1].startswith("close --housekeeping method-card-refresh "))

    def test_session_closes_when(self):
        self.fx.allow_phrase()
        result = self.run_refresh()
        run_git(self.fx.strategy, "config", "core.hooksPath", str(Path(self.tmp.name) / "hooks"))
        hooks = Path(self.tmp.name) / "hooks"
        hooks.mkdir()
        (hooks / "pre-commit").write_text("#!/bin/bash\necho 'scope gate refused' >&2; exit 4\n", encoding="utf-8")
        (hooks / "pre-commit").chmod(0o755)
        scripts = self.scripts("exit 0\n")
        with self.assertRaises(mcr.RefreshError) as caught:
            mcr.publish_outcomes(self.fx.config, result.outcomes, result.library_commit, TODAY, scripts, None)
        self.assertIn("scope gate refused", str(caught.exception))
        self.assertTrue(self.guard_log.read_text(encoding="utf-8").splitlines()[-1].startswith("close --housekeeping"))
        self.assertEqual(self.worktrees(), 1)

    def test_republish_is_a_noop(self):
        self.fx.allow_phrase()
        result = self.run_refresh()
        out = Path(self.tmp.name) / "out"
        mcr.publish_outcomes(self.fx.config, result.outcomes, result.library_commit, TODAY, NO_SCRIPTS, out)
        folder = result.outcomes[0].folder
        for name in ("report.md", "METHOD.md", "changes.diff"):
            commit_file(self.fx.strategy, f"{folder}/{name}", (out / folder / name).read_text(encoding="utf-8"))
        delivered = mcr.delivery_id(result.outcomes[0], False, TODAY)
        commit_file(self.fx.strategy, "inbox/WP-608/INBOX.md", f"# inbox\nentry {delivered}\n")
        scripts = self.scripts("exit 9\n")
        message = mcr.publish_outcomes(self.fx.config, result.outcomes, result.library_commit, TODAY, scripts, None)
        self.assertTrue(message.message.startswith("nothing new to publish"))
        self.assertNotEqual(mcr.delivery_id(result.outcomes[0], True, TODAY), delivered)

    def test_two_breakages_two_r(self):
        commit_file(self.fx.library, "sources/t/cards/M.1/METHOD.md", make_card_text(self.fx.v1), newline="\r\n")
        first = self.run_refresh().outcomes
        self.fx.record_reported(first[0])
        commit_file(self.fx.library, "sources/t/cards/M.1/METHOD.md", make_card_text(self.fx.v2), newline="\r\n")
        second = self.run_refresh().outcomes
        self.assertEqual([o.status for o in second], [mcr.CARD_UNREADABLE])
        self.assertNotEqual(second[0].key, first[0].key)

    def test_publish_failure_is(self):
        self.fx.allow_phrase()
        result = self.run_refresh()
        scripts = self.scripts('echo "push rejected by remote" >&2; exit 21\n')
        with self.assertRaises(mcr.RefreshError) as caught:
            mcr.publish_outcomes(self.fx.config, result.outcomes, result.library_commit, TODAY, scripts, None)
        self.assertIn("push rejected by remote", str(caught.exception))
        self.assertEqual(self.worktrees(), 1)

    def worktrees(self) -> int:
        return subprocess.run(["git", "-C", str(self.fx.strategy), "worktree", "list"], capture_output=True, text=True).stdout.count("\n")


class CheckerLoadTests(unittest.TestCase):
    def test_checker_dataclass(self):
        # The real checker declares dataclasses under postponed annotations; on Python 3.12
        # (tsekh-1, CI) that fails unless the module is registered before its body runs.
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "checker.py"
            path.write_text(
                "from __future__ import annotations\n"
                "from dataclasses import dataclass\n"
                "@dataclass(frozen=True)\n"
                "class Row:\n    term_ru: str\n"
                "def parse_tables(text):\n    return [Row(text)]\n", encoding="utf-8")
            checker = mcr.load_terms_checker(path)
            self.assertEqual(checker.parse_tables("x")[0].term_ru, "x")


@unittest.skipUnless(REAL_CHECKER.is_file(), "real term checker not available")
class RealCheckerTests(unittest.TestCase):
    def test_real_checker(self):
        checker = mcr.load_terms_checker(REAL_CHECKER)
        table = f"{TABLE_HEADER}\n{TABLE_RULE}\n| Беспокойство | Worry | Concern — не основное | MIM | пилот, 2026-11-09 |\n"
        rows = checker.parse_tables(table)
        current = make_card_text("a" * 40)
        draft = current.replace("Do the first thing.", "Name the Concern.")
        format_problems, term_problems = mcr.check_draft(current, draft, rows, checker)
        self.assertEqual(format_problems, [])
        self.assertEqual(len(term_problems), 1)
        self.assertIn("Concern", term_problems[0])


class GatewayStub:
    """A local HTTP server that answers like the Messages API with a given status and body."""

    def __init__(self, test: unittest.TestCase, status: int, body: dict):
        seen = self.seen = {}

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                seen["path"], seen["key"] = self.path, self.headers.get("x-api-key")
                seen["body"] = json.loads(self.rfile.read(int(self.headers["content-length"])))
                payload = json.dumps(body).encode()
                self.send_response(status)
                self.send_header("content-length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)

            def log_message(self, *args):
                pass

        server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        test.addCleanup(server.server_close)
        test.addCleanup(server.shutdown)
        self.url = f"http://127.0.0.1:{server.server_port}"


class AskerTests(unittest.TestCase):
    def test_empty_key_refused(self):
        with self.assertRaises(mcr.EnvironmentFailure):
            mcr.make_asker("m", "http://x", "")

    def test_request_shape(self):
        stub = GatewayStub(self, 200, {"content": [{"type": "text", "text": "ok"}], "usage": {"input_tokens": 7, "output_tokens": 3}})
        reply = mcr.make_asker("model-x", stub.url, "k1")("SYS", "USER")
        self.assertEqual((reply.text, reply.input_tokens, reply.output_tokens), ("ok", 7, 3))
        self.assertEqual((stub.seen["path"], stub.seen["key"]), ("/v1/messages", "k1"))
        self.assertEqual((stub.seen["body"]["model"], stub.seen["body"]["system"], stub.seen["body"]["temperature"]), ("model-x", "SYS", 0))

    def test_rejected_key_is_env(self):
        stub = GatewayStub(self, 401, {"error": "bad key"})
        with self.assertRaises(mcr.EnvironmentFailure):
            mcr.make_asker("m", stub.url, "k1")("S", "U")

    def test_cut_off_reply_fails(self):
        stub = GatewayStub(self, 200, {"content": [{"type": "text", "text": "{"}], "stop_reason": "max_tokens"})
        with self.assertRaises(mcr.RefreshError):
            mcr.make_asker("m", stub.url, "k1")("S", "U")


class OddCardTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.fx = Fixture(Path(self.tmp.name))
        self.fx.allow_phrase()

    def tearDown(self):
        self.tmp.cleanup()

    def ask(self, system, user):
        return mcr.ModelReply(reply_json(no_semantic_change=True, summary="s"), 1, 1, "fake")

    def test_origin_not_an_object(self):
        commit_file(self.fx.library, "sources/t/cards/X.1/METHOD.md", make_card_text("a" * 40, method_id="t:X.1", origin="text"))
        result = mcr.run_refresh(self.fx.config, self.ask, TODAY)
        statuses = {o.method_id: o.status for o in result.outcomes}
        self.assertEqual(statuses, {"t:X.1": mcr.CARD_UNREADABLE, "t:M.1": mcr.POINTER_ONLY})

    def test_edition_not_an_object(self):
        commit_file(self.fx.library, "sources/t/cards/M.1/METHOD.md", make_card_text(self.fx.v1, edition="text"))
        result = mcr.run_refresh(self.fx.config, self.ask, TODAY)
        self.assertEqual([o.status for o in result.outcomes], [mcr.EDIT_FAILED])
        self.assertIn("unexpected shape", result.outcomes[0].detail)


class WordAndSessionTests(unittest.TestCase):
    def test_word_forms(self):
        same = [("рабочий", "рабочего"), ("продукт", "продукта"), ("цель", "цели"), ("новое", "новым"), ("понятие", "понятием")]
        apart = [("план", "планка"), ("тема", "темп"), ("роль", "ролик"), ("планирование", "планка"), ("рабочий", "работа")]
        for a, b in same:
            with self.subTest(pair=(a, b)):
                self.assertTrue(mcr.same_word(a, b))
        for a, b in apart:
            with self.subTest(pair=(a, b)):
                self.assertFalse(mcr.same_word(a, b))
        self.assertTrue(mcr.same_term("Рабочий продукт", "рабочего продукта"))
        self.assertEqual(mcr.new_russian_phrases("", "**Планка**", [row("План", "Plan")], set()), ["планка"])

    def test_again_ids_differ(self):
        outcome = mcr.Outcome("t:M.1", "p", mcr.POINTER_ONLY, "k" * 64)
        ids = {mcr.delivery_id(outcome, True, TODAY) for _ in range(5)}
        self.assertEqual(len(ids), 5)

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.base = Path(self.tmp.name)
        self.scripts = make_scripts(self.base, Path("-"), Path("-"), self)
        self.mark = self.scripts.sessions_dir / "claude-code-housekeeping-method-card-refresh.open"

    def tearDown(self):
        self.tmp.cleanup()
        os.environ.pop("FAKE_GUARD_KEEP", None)

    def test_leftover_is_cleared(self):
        self.assertEqual(mcr.clear_leftover_session(self.scripts), "")
        self.mark.touch()
        self.assertIn("leftover", mcr.clear_leftover_session(self.scripts))
        self.assertFalse(self.mark.exists())
        self.assertIn("--prove-owner-dead", self.guard_log.read_text(encoding="utf-8"))

    def test_leftover_that_stays_is_loud(self):
        self.mark.touch()
        os.environ["FAKE_GUARD_KEEP"] = "1"
        with self.assertRaises(mcr.EnvironmentFailure):
            mcr.clear_leftover_session(self.scripts)

    def work_repo(self) -> Path:
        work = init_repo(self.base / "work")
        (work / "a.md").write_text("a\n", encoding="utf-8")
        run_git(work, "add", "a.md")
        return work

    def test_unclosed_session_is_reported(self):
        work = self.work_repo()
        os.environ["FAKE_GUARD_KEEP"] = "1"
        problems: list[str] = []
        sha = mcr.commit_in_housekeeping_session(work, ["a.md"], 1, self.scripts, problems)
        self.assertEqual(len(sha), 40)
        self.assertEqual(len(problems), 1)
        self.assertIn("still open", problems[0])

    def test_foreign_mark_is_not_closed(self):
        work = self.work_repo()
        self.mark.touch()
        with self.assertRaises(mcr.RefreshError):
            mcr.commit_in_housekeeping_session(work, ["a.md"], 1, self.scripts, [])
        self.assertTrue(self.mark.exists())
        self.assertFalse(self.guard_log.exists())  # no open, no close

    def test_stop_signal_still_closes(self):
        work = self.work_repo()
        real_git = mcr.git

        def stopped(repo, *args, **kw):
            if args and args[0] == "commit":
                raise SystemExit(143)  # what the CLI's SIGTERM handler raises
            return real_git(repo, *args, **kw)

        mcr.git = stopped
        self.addCleanup(setattr, mcr, "git", real_git)
        with self.assertRaises(SystemExit):
            mcr.commit_in_housekeeping_session(work, ["a.md"], 1, self.scripts, [])
        self.assertFalse(self.mark.exists())
        calls = self.guard_log.read_text(encoding="utf-8").splitlines()
        self.assertIn("--owner-pid", calls[0])
        self.assertTrue(calls[-1].startswith("close --housekeeping method-card-refresh "))


if __name__ == "__main__":
    unittest.main(verbosity=1)
