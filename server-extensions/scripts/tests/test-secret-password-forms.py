#!/usr/bin/env python3
"""Tests for the password forms added to secret_patterns.py (WP-589 F29).

The pattern library is a command (detect-text mode), so each case runs it on
a text and checks the reported pattern ids. Fake values are assembled at run
time so this file itself carries no literal that the secret scan would flag.
Run: python3 scripts/tests/test-secret-password-forms.py
"""
import json
import os
import subprocess
import sys
import unittest

LIB = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", ".claude", "hooks", "secret_patterns.py")
FAKE = "Zx9" + "pQ7wLm2Kd"  # letters and digits, 12 chars


def found_ids(text):
    out = subprocess.run([sys.executable, LIB, "detect-text"], input=text, capture_output=True,
                         text=True, check=True).stdout
    return json.loads(out)["pattern_ids"]


class PasswordForms(unittest.TestCase):
    def test_quoted_password_assignment_is_found(self):
        for text in (f'password = "{FAKE}"', f"DB_PASSWORD: '{FAKE}'", f'"password": "{FAKE}"'):
            with self.subTest(text=text):
                self.assertIn("password-literal-assignment", found_ids(text))

    def test_references_and_prose_are_not_flagged(self):
        for text in ('password = "$DB_PASSWORD"', 'password = "<your-password>"',
                     "password = os.environ['DB_PASSWORD']", 'password = "changeme"',
                     "Пароль хранится в каталоге секретов, password: см. файл"):
            with self.subTest(text=text):
                self.assertNotIn("password-literal-assignment", found_ids(text))

    def test_sql_password_literal(self):
        self.assertIn("sql-password-literal", found_ids(f"ALTER ROLE app WITH PASSWORD '{FAKE}';"))
        self.assertNotIn("sql-password-literal", found_ids("ALTER ROLE app WITH PASSWORD 'secret';"))

    def test_service_url_credentials(self):
        url = "mysql" + "://app:" + FAKE + "@db.example.com/x"
        self.assertIn("service-url-credentials", found_ids(url))
        self.assertNotIn("service-url-credentials", found_ids("redis" + "://cache.example.com:6379/0"))


if __name__ == "__main__":
    unittest.main()
