#!/usr/bin/env python3
"""Tests for the shared memory tools in scripts/pd-memory (WP-589 F29).

Each case builds a throwaway git repository shaped like PD-memory.
Run: python3 scripts/tests/test-pd-memory-tools.py
"""
import csv
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
TOOLS = ROOT / "scripts" / "pd-memory"
PY = sys.executable
OWNER = "owner" + "@example.net"
STRANGER = "someone" + "@mail.example.net"

NOTE = """---
schema_version: 2
id: mem_01M9FE5E8T5V7S4YBSFSJPHZV5
name: "{name}"
description: "{description}"
type: lesson
horizon: warm
domains: [{domains}]
status: {status}
valid_from: 2026-06-26
version: 1
---
{body}
"""


def git(repo, *args, check=True, env=None):
    return subprocess.run(["git", "-C", str(repo), *args], capture_output=True, text=True, check=check, env=env)


def run(*args, env=None):
    return subprocess.run([PY, *map(str, args)], capture_output=True, text=True, env=env)


def read_ids(id_map):
    with id_map.open(newline="") as fh:
        return [row["id"] for row in csv.DictReader(fh)]


class Repo:
    def __init__(self, tmp):
        self.path = Path(tmp) / "PD-memory"
        (self.path / "notes").mkdir(parents=True)
        git(self.path, "init", "-q", "-b", "main")
        git(self.path, "config", "user.email", "test" + "@example.com")
        git(self.path, "config", "user.name", "test")

    def note(self, fname, name="урок", description="один факт", domains="git", status="active", body="Тело."):
        p = self.path / "notes" / fname
        p.write_text(NOTE.format(name=name, description=description, domains=domains, status=status, body=body),
                     encoding="utf-8")
        git(self.path, "add", f"notes/{fname}")
        return p


class IndexBuilder(unittest.TestCase):
    def test_index_lists_active_notes_and_bundles_separately(self):
        with tempfile.TemporaryDirectory() as tmp:
            r = Repo(tmp)
            r.note("a--x.md", name="урок А", description="факт А")
            r.note("b--x.md", name="пакет Б", description="набор", domains="style, legacy-bundle", status="dormant")
            r.note("c--x.md", name="старое В", description="заменено", status="superseded")
            self.assertEqual(run(TOOLS / "build_memory_index.py", r.path).returncode, 0)
            text = (r.path / "MEMORY.md").read_text(encoding="utf-8")
            self.assertIn("## Уроки\n\n- [урок А](notes/a--x.md) — факт А", text)
            self.assertIn("## Старые пакеты — ждут разбиения", text)
            self.assertIn("[пакет Б](notes/b--x.md)", text)
            self.assertNotIn("старое В", text)
            self.assertEqual(run(TOOLS / "build_memory_index.py", r.path, "--check").returncode, 0)

    def test_staged_check_fails_when_index_was_not_rebuilt(self):
        with tempfile.TemporaryDirectory() as tmp:
            r = Repo(tmp)
            r.note("a--x.md")
            run(TOOLS / "build_memory_index.py", r.path)
            git(r.path, "add", "MEMORY.md")
            self.assertEqual(run(TOOLS / "build_memory_index.py", r.path, "--check", "--staged").returncode, 0)
            r.note("b--x.md", name="новый урок")
            self.assertEqual(run(TOOLS / "build_memory_index.py", r.path, "--check", "--staged").returncode, 1)


class PersonalScan(unittest.TestCase):
    def test_third_party_email_found_owner_classified_allowlist_respected(self):
        with tempfile.TemporaryDirectory() as tmp:
            f = Path(tmp) / "n.md"
            f.write_text(f"Письмо от {STRANGER}\nМой адрес {OWNER}\n", encoding="utf-8")
            owners = Path(tmp) / "owners"
            owners.write_text(OWNER + "\n", encoding="utf-8")
            res = run(TOOLS / "personal_scan.py", "--owner-emails", owners, f)
            self.assertEqual(res.returncode, 1)
            self.assertIn(":1\temail-third-party\t", res.stdout)
            self.assertIn(":2\temail-owner\t", res.stdout)
            self.assertNotIn(STRANGER, res.stdout)
            allow = Path(tmp) / "allow"
            allow.write_text("\n".join(l.split("\t")[2] for l in res.stdout.splitlines()) + "\n", encoding="utf-8")
            res2 = run(TOOLS / "personal_scan.py", "--owner-emails", owners, "--allowlist", allow, f)
            self.assertEqual((res2.returncode, res2.stdout), (0, ""))

    def test_note_ids_and_hashes_are_not_random_strings(self):
        with tempfile.TemporaryDirectory() as tmp:
            f = Path(tmp) / "n.md"
            f.write_text("[x](notes/lessons-gitignore--mem_01M9FE5E8T5V7S4YBSFSJPHZV5.md) "
                         "коммит 0123456789abcdef0123456789abcdef01234567\n", encoding="utf-8")
            self.assertEqual(run(TOOLS / "personal_scan.py", f).returncode, 0)

    def test_ordinary_link_is_clean_but_a_key_in_its_path_or_query_is_found(self):
        token = "Zx9" + "Qw7Lm3Np5Rt8Vb2Kd6Hf4Js1Gy0Tc5Ue"  # random-looking, 35 characters
        with tempfile.TemporaryDirectory() as tmp:
            link = Path(tmp) / "link.md"
            link.write_text("[#1712](https://github.com/aisystant/FMT-exocortex-template/pull/1712)\n", encoding="utf-8")
            self.assertEqual(run(TOOLS / "personal_scan.py", link).returncode, 0)
            for name, text in (("path.md", f"https://hooks.example.org/services/T01/{token}\n"),
                               ("query.md", f"https://example.org/api?key={token}\n")):
                f = Path(tmp) / name
                f.write_text(text, encoding="utf-8")
                res = run(TOOLS / "personal_scan.py", f)
                self.assertEqual(res.returncode, 1, name)
                self.assertIn("high-entropy-string", res.stdout)

    def test_unreadable_path_is_not_clean(self):
        res = run(TOOLS / "personal_scan.py", "/nonexistent/note.md")
        self.assertEqual(res.returncode, 1)
        self.assertIn("unreadable", res.stdout)


class Migration(unittest.TestCase):
    def test_v1_note_converted_ids_stable_and_missing_description_refused(self):
        with tempfile.TemporaryDirectory() as tmp:
            src = Path(tmp) / "src"
            src.mkdir()
            (src / "lessons_one.md").write_text(
                "---\nname: one\ndescription: факт\nvalid_from: 2026-06-01\nstatus: warm\n---\nТело урока\n",
                encoding="utf-8")
            (src / "lessons_two.md").write_text("# Без шапки\nТело\n", encoding="utf-8")
            out = Path(tmp) / "notes"
            out.mkdir()
            id_map = Path(tmp) / "id-map.csv"
            args = [TOOLS / "migrate_v1_to_v2.py", "--src", src, "--out", out, "--id-map", id_map,
                    "--host", "test", "--source-label", "src"]
            res = run(*args, "lessons_one.md", "lessons_two.md")
            self.assertEqual(res.returncode, 1)
            self.assertIn("lessons_two.md\trefused\tno description", res.stdout)
            [note] = list(out.glob("one--mem_*.md"))
            text = note.read_text(encoding="utf-8")
            self.assertIn("schema_version: 2", text)
            self.assertIn("type: lesson", text)
            self.assertIn("horizon: warm", text)
            self.assertIn("status: active", text)
            self.assertTrue(text.endswith("Тело урока\n"))
            first_id = read_ids(id_map)[0]
            self.assertEqual(run(*args, "lessons_one.md").returncode, 0)
            self.assertEqual(read_ids(id_map), [first_id])


class Hook(unittest.TestCase):
    def test_hook_blocks_third_party_email_and_passes_clean_commit(self):
        with tempfile.TemporaryDirectory() as tmp:
            r = Repo(tmp)
            git(r.path, "config", "core.hooksPath", str(TOOLS / "hooks"))
            env = dict(os.environ, IWE_ROOT=str(ROOT), IWE_MEMORY_OWNER_EMAILS=str(Path(tmp) / "none"))
            r.note("a--x.md", body=f"Пишите на {STRANGER}")
            run(TOOLS / "build_memory_index.py", r.path)
            git(r.path, "add", "MEMORY.md")
            blocked = git(r.path, "commit", "-q", "-m", "t", check=False, env=env)
            self.assertNotEqual(blocked.returncode, 0)
            self.assertIn("email-third-party", blocked.stderr)
            r.note("a--x.md", body="Чистый факт")
            ok = git(r.path, "commit", "-q", "-m", "t", check=False, env=env)
            self.assertEqual(ok.returncode, 0, ok.stderr)


class Loader(unittest.TestCase):
    def test_no_clone_prints_nothing(self):
        with tempfile.TemporaryDirectory() as tmp:
            res = run(TOOLS / "load_context.py", "--repo", Path(tmp) / "absent")
            self.assertEqual((res.returncode, res.stdout), (0, ""))

    @staticmethod
    def hot(r, fname, name, body, description="факт"):
        note = r.note(fname, name=name, description=description, body=body)
        note.write_text(note.read_text(encoding="utf-8").replace("horizon: warm", "horizon: hot"), encoding="utf-8")

    def test_prints_hot_note_and_search_hint_not_index_and_warns_when_pull_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            r = Repo(tmp)
            self.hot(r, "a--x.md", "горячее правило", "Тело горячего правила", description="суть правила")
            r.note("b--x.md", name="тёплый урок", description="другое", body="Тело тёплого")
            run(TOOLS / "build_memory_index.py", r.path)
            res = run(TOOLS / "load_context.py", "--repo", r.path)
            self.assertEqual(res.returncode, 0)
            self.assertIn("- **горячее правило** — суть правила (notes/a--x.md)", res.stdout)
            self.assertNotIn("Тело горячего правила", res.stdout)  # the body is opened on demand
            self.assertNotIn("тёплый урок", res.stdout)
            self.assertNotIn("](notes/", res.stdout)  # the index is not printed
            self.assertIn("Остальные из 2 не загружены", res.stdout)
            self.assertIn("не разрешения", res.stdout)
            self.assertIn("Память могла устареть", res.stdout)  # no remote: pull fails
            quiet = run(TOOLS / "load_context.py", "--repo", r.path, "--no-pull")
            self.assertNotIn("Память могла устареть", quiet.stdout)

    def test_does_not_touch_the_clone_while_the_sync_holds_its_lock(self):
        import fcntl
        with tempfile.TemporaryDirectory() as tmp:
            r = Repo(tmp)
            self.hot(r, "a--x.md", "горячее правило", "Тело")
            run(TOOLS / "build_memory_index.py", r.path)
            with open(r.path / ".git" / "pd-memory-sync.lock", "w") as fh:
                fcntl.flock(fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
                res = run(TOOLS / "load_context.py", "--repo", r.path)  # no remote: a pull would fail
            self.assertEqual(res.returncode, 0)
            self.assertIn("**горячее правило**", res.stdout)
            self.assertNotIn("Память могла устареть", res.stdout)

    def test_output_stays_under_the_cap_and_names_hot_notes_that_did_not_fit(self):
        with tempfile.TemporaryDirectory() as tmp:
            r = Repo(tmp)
            for i in range(40):
                self.hot(r, f"n{i:02d}--x.md", f"горячая {i:02d}", "Тело.", description="Длинная суть. " * 15)
            run(TOOLS / "build_memory_index.py", r.path)
            res = run(TOOLS / "load_context.py", "--repo", r.path, "--no-pull")
            self.assertEqual(res.returncode, 0)
            self.assertLessEqual(len(res.stdout), 7000)
            self.assertIn("**горячая 00**", res.stdout)
            # The tail names the notes when it fits and gives only their number otherwise (depends on path length).
            self.assertRegex(res.stdout, r"\(не поместились горячие заметки(, 15: n25--x\.md|: 15\))")
            self.assertNotIn("**горячая 39**", res.stdout)


V1 = "---\nname: {name}\ndescription: {description}\ntype: feedback\nvalid_from: 2026-11-01\n---\n{body}\n"


class Sync(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        base = Path(self.tmp.name)
        self.remote = base / "remote.git"
        subprocess.run(["git", "init", "-q", "--bare", "-b", "main", str(self.remote)], check=True)
        self.r = Repo(self.tmp.name)
        run(TOOLS / "build_memory_index.py", self.r.path)
        git(self.r.path, "add", "MEMORY.md")
        git(self.r.path, "commit", "-q", "-m", "init")
        git(self.r.path, "remote", "add", "origin", str(self.remote))
        git(self.r.path, "push", "-q", "-u", "origin", "main")
        git(self.r.path, "config", "core.hooksPath", str(TOOLS / "hooks"))
        self.src = base / "agent-memory"
        self.src.mkdir()
        self.canon = base / "canon"
        self.canon.mkdir()
        (self.canon / "protocol-open.md").write_text("x", encoding="utf-8")
        self.state = base / "state"
        self.env = dict(os.environ, IWE_ROOT=str(ROOT), IWE_MEMORY_OWNER_EMAILS=str(base / "none"))

    def tearDown(self):
        self.tmp.cleanup()

    def write(self, fname, name="правило", description="одно правило", body="Тело"):
        (self.src / fname).write_text(V1.format(name=name, description=description, body=body), encoding="utf-8")

    def sync(self):
        return run(TOOLS / "sync_agent_memory.py", "--src", self.src, "--repo", self.r.path, "--host", "test",
                   "--state", self.state, "--canon-dir", self.canon, env=self.env)

    def remote_notes(self):
        out = subprocess.run(["git", "-C", str(self.remote), "ls-tree", "-r", "--name-only", "main", "notes/"],
                             capture_output=True, text=True, check=True).stdout
        return [n for n in out.split() if n.endswith(".md")]

    def test_sends_clean_personal_note_and_skips_the_rest(self):
        self.write("feedback_ok.md", name="хорошее правило")
        self.write("protocol-open.md", name="протокол")
        (self.src / "MEMORY.md").write_text("# index", encoding="utf-8")
        (self.src / "no_desc.md").write_text("---\nname: x\ntype: feedback\n---\nтело\n", encoding="utf-8")
        self.write("feedback_mail.md", name="с адресом", body=f"Пишите {STRANGER}")
        (self.src / "style-personal.md").write_text("---\nname: стиль\ndescription: стиль\ntype: reference\n"
                                                   "valid_from: {{DATE}}\n---\nшаблон\n", encoding="utf-8")
        self.write("feedback_placeholders.md", name="урок про подстановки", body="Пиши {{HOME_DIR}} вместо пути")
        res = self.sync()
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        notes = self.remote_notes()
        self.assertEqual(len(notes), 2)
        self.assertTrue(any(n.startswith("notes/khoroshee-pravilo--mem_") for n in notes))
        self.assertTrue(any(n.startswith("notes/urok-pro-podstanovki--mem_") for n in notes))
        report = (self.state / "last-run.md").read_text(encoding="utf-8")
        self.assertIn("feedback_mail.md: email-third-party", report)
        self.assertIn("no_desc.md: no description", report)
        self.assertIn("style-personal.md: template with unfilled placeholders", report)
        self.assertNotIn(STRANGER, report)
        self.assertNotIn("protocol-open.md", "".join(notes))

    def test_rerun_is_idempotent_change_bumps_version_foreign_edit_is_conflict(self):
        self.write("feedback_ok.md", body="Первая версия")
        self.assertEqual(self.sync().returncode, 0)
        self.assertEqual(self.sync().returncode, 0)
        [note] = self.remote_notes()
        self.write("feedback_ok.md", body="Вторая версия")
        self.assertEqual(self.sync().returncode, 0)
        text = (self.r.path / note).read_text(encoding="utf-8")
        self.assertIn("version: 2", text)
        self.assertIn("Вторая версия", text)
        self.assertEqual(self.remote_notes(), [note])
        (self.r.path / note).write_text(text.replace("Вторая версия", "Правка другого агента"), encoding="utf-8")
        git(self.r.path, "add", note)
        git(self.r.path, "commit", "-q", "-m", "other agent", env=self.env)
        git(self.r.path, "push", "-q", "origin", "HEAD")
        self.write("feedback_ok.md", body="Третья версия")
        self.assertEqual(self.sync().returncode, 0)
        self.assertIn("Правка другого агента", (self.r.path / note).read_text(encoding="utf-8"))
        self.assertIn("changed in PD-memory since last sync", (self.state / "last-run.md").read_text(encoding="utf-8"))

    def test_amended_sync_commit_is_not_discarded(self):
        self.write("feedback_ok.md")
        git(self.r.path, "remote", "set-url", "--push", "origin", "/nonexistent/remote.git")
        self.assertEqual(self.sync().returncode, 1)
        git(self.r.path, "remote", "set-url", "--push", "origin", str(self.remote))
        git(self.r.path, "commit", "-q", "--amend", "--no-verify", "-m", "human fixed it", env=self.env)
        amended = git(self.r.path, "rev-parse", "HEAD").stdout
        self.assertEqual(self.sync().returncode, 1)
        self.assertEqual(git(self.r.path, "rev-parse", "HEAD").stdout, amended)

    def test_unpushed_commit_of_someone_else_stops_the_run(self):
        (self.r.path / "notes" / "manual.md").write_text("ручная заметка", encoding="utf-8")
        git(self.r.path, "add", "notes/manual.md")
        git(self.r.path, "commit", "-q", "--no-verify", "-m", "manual", env=self.env)
        self.write("feedback_ok.md")
        self.assertEqual(self.sync().returncode, 1)
        self.assertIn("unpushed commits not made by this host's sync", self.report())
        self.assertEqual(self.remote_notes(), [])

    def test_hot_mark_in_the_draft_does_not_reach_the_core(self):
        (self.src / "feedback_hot.md").write_text(
            "---\nname: правило\ndescription: одно правило\ntype: feedback\nhorizon: hot\n"
            "valid_from: 2026-11-01\n---\nТело\n", encoding="utf-8")
        self.assertEqual(self.sync().returncode, 0)
        [note] = self.remote_notes()
        text = (self.r.path / note).read_text(encoding="utf-8")
        self.assertIn("horizon: warm", text)
        self.assertNotIn("horizon: hot", text)

    def test_foreign_commit_between_read_and_write_stops_without_writing(self):
        import importlib.util
        from unittest import mock
        spec = importlib.util.spec_from_file_location("sync_under_test", TOOLS / "sync_agent_memory.py")
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        original = mod.existing_notes

        def read_then_other_writer(repo):
            found = original(repo)
            (repo / "other.md").write_text("правка другого агента", encoding="utf-8")
            git(repo, "add", "other.md")
            git(repo, "commit", "-q", "--no-verify", "-m", "other writer", env=self.env)
            return found

        self.write("feedback_ok.md")
        argv = ["sync", "--src", str(self.src), "--repo", str(self.r.path), "--host", "test",
                "--state", str(self.state), "--canon-dir", str(self.canon)]
        with mock.patch.object(mod, "existing_notes", read_then_other_writer), mock.patch.object(sys, "argv", argv), \
                mock.patch.dict(os.environ, self.env, clear=True):
            self.assertEqual(mod.main(), 1)
        self.assertIn("changed after it was read", self.report())
        self.assertEqual(self.remote_notes(), [])
        self.assertFalse(list((self.r.path / "notes").glob("pravilo--*.md")))

    def test_dirty_clone_stops_without_writing(self):
        self.write("feedback_ok.md")
        (self.r.path / "stray.txt").write_text("x", encoding="utf-8")
        res = self.sync()
        self.assertEqual(res.returncode, 1)
        self.assertEqual(self.remote_notes(), [])

    def other_host_note(self, fname, body):
        """Send fname from a second memory folder as host "other", then forget that folder."""
        other_src = Path(self.tmp.name) / "other-memory"
        other_src.mkdir(exist_ok=True)
        (other_src / fname).write_text(V1.format(name="правило", description="одно правило", body=body),
                                       encoding="utf-8")
        res = run(TOOLS / "sync_agent_memory.py", "--src", other_src, "--repo", self.r.path, "--host", "other",
                  "--state", Path(self.tmp.name) / "other-state", "--canon-dir", self.canon, env=self.env)
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        [note] = self.remote_notes()
        return note

    def report(self):
        return (self.state / "last-run.md").read_text(encoding="utf-8")

    def test_same_note_of_another_host_is_linked_and_stays_read_only(self):
        note = self.other_host_note("feedback_ok.md", "Общее тело")
        before = (self.r.path / note).read_text(encoding="utf-8")
        self.write("feedback_ok.md", body="Общее тело")
        self.assertEqual(self.sync().returncode, 0)
        self.assertEqual(self.remote_notes(), [note])
        self.assertIn(f"feedback_ok.md -> {note}", self.report())
        self.write("feedback_ok.md", body="Правка на этой машине")
        self.assertEqual(self.sync().returncode, 0)
        self.assertEqual((self.r.path / note).read_text(encoding="utf-8"), before)
        self.assertIn("note of another host, edit it there", self.report())

    def test_different_note_of_another_host_is_a_conflict_not_a_duplicate(self):
        note = self.other_host_note("feedback_ok.md", "Тело Цеха")
        self.write("feedback_ok.md", body="Тело Мака")
        self.assertEqual(self.sync().returncode, 0)
        self.assertEqual(self.remote_notes(), [note])
        self.assertIn("differs from the note of other:feedback_ok.md", self.report())

    def test_lost_state_of_own_note_links_instead_of_duplicating(self):
        self.write("feedback_ok.md", body="Тело")
        self.assertEqual(self.sync().returncode, 0)
        [note] = self.remote_notes()
        (self.state / "state.csv").unlink()
        (self.state / "last-success").unlink()
        self.assertEqual(self.sync().returncode, 0)
        self.assertEqual(self.remote_notes(), [note])
        self.write("feedback_ok.md", body="Новое тело")
        self.assertEqual(self.sync().returncode, 0)
        self.assertEqual(self.remote_notes(), [note])
        self.assertIn("version: 2", (self.r.path / note).read_text(encoding="utf-8"))

    def test_lost_state_and_different_text_is_a_conflict_not_an_overwrite(self):
        self.write("feedback_ok.md", body="Тело")
        self.assertEqual(self.sync().returncode, 0)
        [note] = self.remote_notes()
        before = (self.r.path / note).read_text(encoding="utf-8")
        (self.state / "state.csv").unlink()
        self.write("feedback_ok.md", body="Другое тело")
        self.assertEqual(self.sync().returncode, 0)
        self.assertEqual((self.r.path / note).read_text(encoding="utf-8"), before)
        self.assertIn("differs from the note of test:feedback_ok.md", self.report())

    def test_update_pushed_before_state_was_saved_is_not_a_conflict(self):
        self.write("feedback_ok.md", body="Первая")
        self.assertEqual(self.sync().returncode, 0)
        [note] = self.remote_notes()
        old_state = (self.state / "state.csv").read_text(encoding="utf-8")
        self.write("feedback_ok.md", body="Вторая")
        self.assertEqual(self.sync().returncode, 0)
        # The run died after its push: the state is the old one, its rows are left in the pending file.
        (self.state / "state.pending.csv").write_text((self.state / "state.csv").read_text(encoding="utf-8"),
                                                      encoding="utf-8")
        (self.state / "state.csv").write_text(old_state, encoding="utf-8")
        self.assertEqual(self.sync().returncode, 0)
        self.assertFalse((self.state / "state.pending.csv").exists())
        self.assertNotIn("changed in PD-memory", self.report())
        self.write("feedback_ok.md", body="Третья")
        self.assertEqual(self.sync().returncode, 0)
        text = (self.r.path / note).read_text(encoding="utf-8")
        self.assertIn("version: 3", text)
        self.assertIn("Третья", text)

    def test_push_rejected_by_another_host_retries_on_the_fresh_branch(self):
        other = Path(self.tmp.name) / "other-clone"
        subprocess.run(["git", "clone", "-q", str(self.remote), str(other)], check=True)
        hooks = Path(self.tmp.name) / "hooks"
        hooks.mkdir()
        (hooks / "pre-commit").write_text(f"#!/bin/sh\nexec '{TOOLS / 'hooks' / 'pre-commit'}' \"$@\"\n",
                                          encoding="utf-8")
        (hooks / "pre-commit").chmod(0o755)
        # The first push of the run is preceded by a push from another host, so it is rejected.
        (hooks / "pre-push").write_text(
            "#!/bin/sh\nflag=\"$(git rev-parse --git-dir)/raced\"\n[ -e \"$flag\" ] && exit 0\n: > \"$flag\"\n"
            f"cd '{other}' && echo x > other.txt && git add other.txt && "
            "git -c user.email=o@example.com -c user.name=o commit -q -m other && git push -q origin HEAD\n",
            encoding="utf-8")
        (hooks / "pre-push").chmod(0o755)
        git(self.r.path, "config", "core.hooksPath", str(hooks))
        self.write("feedback_ok.md", body="Тело")
        res = self.sync()
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertEqual(len(self.remote_notes()), 1)
        files = subprocess.run(["git", "-C", str(self.remote), "ls-tree", "--name-only", "main"],
                               capture_output=True, text=True, check=True).stdout.split()
        self.assertIn("other.txt", files)

    def test_unpushed_own_commits_of_a_failed_run_are_rebuilt_not_duplicated(self):
        self.write("feedback_ok.md", body="Тело")
        # A run that committed and then could not push leaves its commit locally without state.
        git(self.r.path, "remote", "set-url", "--push", "origin", "/nonexistent/remote.git")
        res = self.sync()
        self.assertEqual(res.returncode, 1)
        self.assertIn("push failed", self.report())
        self.assertFalse((self.state / "state.csv").exists())
        git(self.r.path, "remote", "set-url", "--push", "origin", str(self.remote))
        self.write("feedback_two.md", name="второе правило", body="Второе")
        self.assertEqual(self.sync().returncode, 0)
        self.assertEqual(len(self.remote_notes()), 2)
        self.assertEqual(git(self.r.path, "log", "--format=%s", "origin/main").stdout.count("sync(test)"), 1)

    def test_second_run_waits_for_the_lock_holder(self):
        import fcntl
        self.write("feedback_ok.md")
        with open(self.r.path / ".git" / "pd-memory-sync.lock", "w") as fh:
            fcntl.flock(fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
            res = run(TOOLS / "sync_agent_memory.py", "--src", self.src, "--repo", self.r.path, "--host", "test",
                      "--state", self.state, "--canon-dir", self.canon, "--lock-wait", "1", env=self.env)
        self.assertEqual(res.returncode, 0)
        self.assertIn("lock is still held", res.stdout)
        self.assertEqual(self.remote_notes(), [])

    def test_sync_waits_while_the_loader_holds_the_lock_briefly(self):
        self.write("feedback_ok.md")
        lock = self.r.path / ".git" / "pd-memory-sync.lock"
        holder = subprocess.Popen([PY, "-c", "import fcntl, sys, time; f = open(sys.argv[1], 'w'); "
                                   "fcntl.flock(f, fcntl.LOCK_EX); print('held', flush=True); time.sleep(2)", str(lock)],
                                  stdout=subprocess.PIPE, text=True)
        self.assertEqual(holder.stdout.readline().strip(), "held")
        res = self.sync()
        holder.wait()
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertEqual(len(self.remote_notes()), 1)

    def test_dry_run_reports_and_writes_nothing(self):
        other = Path(self.tmp.name) / "other-clone"
        subprocess.run(["git", "clone", "-q", str(self.remote), str(other)], check=True)
        (other / "other.txt").write_text("x", encoding="utf-8")
        git(other, "add", "other.txt")
        git(other, "-c", "user.email=o@example.com", "-c", "user.name=o", "commit", "-q", "-m", "other")
        git(other, "push", "-q", "origin", "HEAD")
        head = git(self.r.path, "rev-parse", "HEAD").stdout
        self.write("feedback_ok.md")
        res = run(TOOLS / "sync_agent_memory.py", "--src", self.src, "--repo", self.r.path, "--host", "test",
                  "--state", self.state, "--canon-dir", self.canon, "--dry-run", env=self.env)
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("sent 1", res.stdout)
        self.assertEqual(self.remote_notes(), [])
        self.assertEqual(git(self.r.path, "status", "--porcelain").stdout, "")
        self.assertEqual(git(self.r.path, "rev-parse", "HEAD").stdout, head)
        self.assertIn("1 commits behind upstream", (self.state / "dry-run.md").read_text(encoding="utf-8"))
        self.assertFalse((self.state / "state.csv").exists())
        self.assertFalse((self.state / "last-success").exists())


if __name__ == "__main__":
    unittest.main()
