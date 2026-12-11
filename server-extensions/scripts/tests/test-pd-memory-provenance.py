#!/usr/bin/env python3
"""Tests for the provenance rule of shared memory notes (WP-589 F29 D17, WP-616 F23 option B).

The contract cases live in scripts/pd-memory/provenance-cases.json; the platform runs its own
check before the queue on the same cases.
Run: python3 scripts/tests/test-pd-memory-provenance.py
"""
import json
import re
import sys
import unittest
from pathlib import Path

TOOLS = Path(__file__).resolve().parents[2] / "scripts" / "pd-memory"
sys.path.insert(0, str(TOOLS))
import provenance  # noqa: E402

CASES = json.loads((TOOLS / "provenance-cases.json").read_text(encoding="utf-8"))
# The reader of sync_agent_memory.py before this change; copies not yet updated still use it.
OLD_SOURCE_REF = re.compile(r'^source:.*\bref: "((?:[^"\\]|\\.)*)"', re.M)


class ContractCases(unittest.TestCase):
    def test_source_cases_give_the_expected_codes(self):
        for case in CASES["source_cases"]:
            with self.subTest(case["name"]):
                source = provenance.parse_source(case["source"])
                self.assertEqual(provenance.is_legacy(source), case["legacy"])
                self.assertEqual(sorted(provenance.check(source)), sorted(case["codes"]))
                self.assertEqual(sorted(provenance.review(source)), sorted(case.get("review_codes", case["codes"])))

    def test_unreadable_sources_are_refused(self):
        for text in CASES["unreadable_sources"]:
            with self.subTest(text), self.assertRaises(provenance.SourceError):
                provenance.parse_source(text)

    def test_projections_keep_only_allowed_fields_and_report_leaks(self):
        for case in CASES["projection_cases"]:
            with self.subTest(case["name"]):
                self.assertEqual(provenance.project(case["note"], case["profile"]), case["projection"])
                self.assertEqual(provenance.projection_findings(case["note"], case["profile"]), case["leaks"])

    def test_leak_kinds(self):
        for case in CASES["leak_cases"]:
            with self.subTest(case["text"]):
                self.assertEqual(provenance.leak_findings(case["text"]), case["leaks"])

    def test_local_core_refuses_a_path_outside_the_notes_folder(self):
        for path in CASES["bad_paths"]:
            with self.subTest(path), self.assertRaises(ValueError):
                provenance.project({"name": "x", "description": "y", "path": path}, "local_core")


class SourceLine(unittest.TestCase):
    def test_every_case_survives_format_and_parse(self):
        for case in CASES["source_cases"]:
            with self.subTest(case["name"]):
                source = provenance.parse_source(case["source"])
                self.assertEqual(provenance.parse_source(provenance.format_source(source)), source)

    def test_field_order_is_fixed_and_ref_stays_visible_to_the_old_reader(self):
        source = {"context_gaps": {"wp": {"status": "unknown", "why": 'a, b: {c} "d" \\ e'}},
                  "session": "8cdf1929-b470-481e-91b5-8c3afec10141", "kind": "note",
                  "ref": 'mac:a "quoted".md', "channel": "import"}
        line = "source: " + provenance.format_source(source)
        self.assertEqual(list(provenance.parse_source(line[len("source: "):])),
                         ["channel", "ref", "kind", "session", "context_gaps"])
        old = OLD_SOURCE_REF.search(line).group(1)
        self.assertEqual(old.replace('\\"', '"').replace("\\\\", "\\"), 'mac:a "quoted".md')
        why = provenance.parse_source(line[len("source: "):])["context_gaps"]["wp"]["why"]
        self.assertEqual(why, 'a, b: {c} "d" \\ e')

    def test_a_line_break_in_a_value_does_not_split_the_header_line(self):
        line = provenance.format_source({"channel": "import", "ref": "a\nb\r\nc"})
        self.assertNotIn("\n", line)
        self.assertEqual(provenance.parse_source(line)["ref"], "a b c")

    def test_old_notes_without_new_fields_still_read(self):
        source = provenance.parse_source('{ channel: "import", ref: "tsekh-1:x.md" }')
        self.assertEqual(source, {"channel": "import", "ref": "tsekh-1:x.md"})
        self.assertTrue(provenance.is_legacy(source))


class InputCodes(unittest.TestCase):
    def test_given_but_untrusted_context_is_reported(self):
        self.assertEqual(provenance.input_codes("WP-272", "217"), ["PROV_SESSION_FORMAT", "PROV_WP_FORMAT"])
        self.assertEqual(provenance.input_codes("", ""), [])
        self.assertEqual(provenance.input_codes("8cdf1929-b470-481e-91b5-8c3afec10141", "WP-589"), [])


class BuildSource(unittest.TestCase):
    def test_known_context_has_no_gaps(self):
        source = provenance.build_source("import", "mac:a.md", session="8cdf1929-b470-481e-91b5-8c3afec10141",
                                         wp="WP-589")
        self.assertNotIn("context_gaps", source)
        self.assertEqual(provenance.check(source), [])

    def test_missing_context_becomes_unknown_with_the_given_reason(self):
        source = provenance.build_source("import", "mac:a.md", gaps={
            "wp": {"status": "unknown", "why": "черновик не указывает РП"}})
        self.assertEqual(source["context_gaps"]["wp"], {"status": "unknown", "why": "черновик не указывает РП"})
        self.assertEqual(source["context_gaps"]["session"]["status"], "unknown")
        self.assertEqual(provenance.check(source), [])

    def test_writer_states_not_applicable(self):
        source = provenance.build_source("editor", "mac:a.md", session="2026-12-11-20-wp589-provenance-v2",
                                         gaps={"wp": {"status": "not_applicable", "why": "разговор вне РП"}})
        self.assertEqual(source["context_gaps"], {"wp": {"status": "not_applicable", "why": "разговор вне РП"}})

    def test_malformed_values_are_not_trusted(self):
        source = provenance.build_source("import", "mac:a.md", session="вчера", wp="589")
        self.assertNotIn("session", source)
        self.assertNotIn("wp", source)
        self.assertEqual({k: v["status"] for k, v in source["context_gaps"].items()},
                         {"session": "unknown", "wp": "unknown"})

    def test_old_ref_is_not_promoted_to_a_session(self):
        # A ref that happens to be a session id stays a ref: the session comes only from the caller.
        source = provenance.build_source("editor", "8cdf1929-b470-481e-91b5-8c3afec10141", kind="derived",
                                         observation={"executor": "a", "role": "b", "method": "c"})
        self.assertNotIn("session", source)
        self.assertIn("PROV_DERIVED_UNKNOWN_CONTEXT", provenance.check(source))


if __name__ == "__main__":
    unittest.main()
