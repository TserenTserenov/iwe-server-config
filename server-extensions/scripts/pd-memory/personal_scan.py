#!/usr/bin/env python3
"""Check memory notes for personal data and random-looking strings (WP-589 F29).

Secrets are checked by the shared IWE secret scan (scripts/pre-commit-secret-scan.sh,
.claude/hooks/secret_patterns.py). This program covers what that scan does not:
e-mail addresses (owner's addresses are reported as a separate class), phone
numbers and long high-entropy strings. Values are never printed.

Usage:
  personal_scan.py [--owner-emails FILE] [--allowlist FILE] PATH...
  personal_scan.py [--owner-emails FILE] [--allowlist FILE] --git-staged REPO

Output: "path:line<TAB>class<TAB>fingerprint" per finding; the fingerprint is
a short sha256 prefix of the match. A human who reviewed a finding as harmless
adds its fingerprint to the allowlist. Exit 1 when anything was found (or a
path could not be read), 0 when clean, 2 on usage error.
"""
import argparse
import hashlib
import math
import re
import subprocess
import sys
from pathlib import Path

RULES_VERSION = "2026-12-10.1"

EMAIL = re.compile(r"\b[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}\b")
EMAIL_ALLOW = re.compile(r"(?i)^(?:noreply|no-reply|[^@]+@users\.noreply\.github\.com|[^@]+@example\.(?:com|org))")
PHONE = re.compile(r"(?<![\w.])\+?[78][\s\-(]*\d{3}[\s\-)]*\d{3}[\s\-]*\d{2}[\s\-]*\d{2}(?![\w.])")
HIGH_ENTROPY = re.compile(r"(?<![A-Za-z0-9+/=_\-])[A-Za-z0-9+/=_\-]{32,}(?![A-Za-z0-9+/=_\-])")
HEX_LIKE = re.compile(r"^[0-9a-f]+$")
NOTE_ID = re.compile(r"mem_[0-9A-HJKMNP-TV-Z]{26}")
# Scheme and host of a link are an address; every path segment and the query are still scanned on their own,
# so a key hidden in a path (webhook style) is found, while an ordinary path is not one long glued token.
URL = re.compile(r"https?://[^/\s?#)\]>\"']+([^\s)\]>\"']*)")


def link_segments(line: str) -> str:
    return URL.sub(lambda m: " " + m.group(1).replace("/", " "), line)
STAGED_SCOPE = ("notes/", "MEMORY.md")


def fingerprint(match: str) -> str:
    return hashlib.sha256(match.encode()).hexdigest()[:16]


def shannon(s: str) -> float:
    return -sum(s.count(c) / len(s) * math.log2(s.count(c) / len(s)) for c in set(s))


def is_random_looking(token: str) -> bool:
    """Long mixed-case token with digits and high entropy; ids and hashes excluded."""
    token = NOTE_ID.sub("", token)
    if len(token) < 32 or (HEX_LIKE.match(token.lower()) and len(token) in (40, 64)):
        return False
    mixed = any(c.isdigit() for c in token) and any(c.isupper() for c in token) and any(c.islower() for c in token)
    return mixed and shannon(token) >= 4.0


def scan_text(text: str, owner_emails: frozenset[str]):
    """Yield (line, class, fingerprint) for every suspicious match."""
    for lineno, line in enumerate(text.splitlines(), 1):
        for m in HIGH_ENTROPY.finditer(link_segments(line)):
            if is_random_looking(m.group(0)):
                yield lineno, "high-entropy-string", fingerprint(m.group(0))
        for m in EMAIL.finditer(line):
            addr = m.group(0).lower()
            if not EMAIL_ALLOW.match(addr):
                yield lineno, "email-owner" if addr in owner_emails else "email-third-party", fingerprint(addr)
        for m in PHONE.finditer(line):
            yield lineno, "phone", fingerprint(re.sub(r"\D", "", m.group(0)))


def read_words(path: Path | None) -> frozenset[str]:
    if path is None:
        return frozenset()
    lines = path.read_text(encoding="utf-8").splitlines()
    return frozenset(w.split("#", 1)[0].strip().lower() for w in lines if w.split("#", 1)[0].strip())


def staged_texts(repo: Path):
    """Yield (path, staged text) for staged notes and the index of a memory repository."""
    names = subprocess.run(["git", "-C", str(repo), "diff", "--cached", "--name-only", "--diff-filter=ACMR", "-z"],
                           capture_output=True, text=True, check=True).stdout.split("\0")
    for name in filter(None, names):
        if name.startswith(STAGED_SCOPE):
            blob = subprocess.run(["git", "-C", str(repo), "show", f":{name}"], capture_output=True, check=True).stdout
            yield name, blob.decode("utf-8", errors="replace")


def file_texts(paths: list[str]):
    for p in paths:
        try:
            yield p, Path(p).read_text(encoding="utf-8", errors="replace")
        except OSError as exc:
            yield p, exc


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--owner-emails", type=Path, help="file with the owner's addresses, one per line")
    ap.add_argument("--allowlist", type=Path, help="file with reviewed fingerprints, one per line")
    ap.add_argument("--git-staged", type=Path, metavar="REPO", help="scan staged notes/ and MEMORY.md of REPO")
    ap.add_argument("--version", action="version", version=RULES_VERSION)
    ap.add_argument("paths", nargs="*")
    args = ap.parse_args()
    if bool(args.git_staged) == bool(args.paths):
        ap.error("give either PATH... or --git-staged REPO")
    owner, allow = read_words(args.owner_emails), read_words(args.allowlist)
    found = False
    sources = staged_texts(args.git_staged) if args.git_staged else file_texts(args.paths)
    for path, text in sources:
        if isinstance(text, Exception):
            # An unreadable path must not pass silently as clean.
            print(f"{path}\tunreadable:{type(text).__name__}")
            found = True
            continue
        seen = set()
        for lineno, cls, fp in scan_text(text, owner):
            if fp in allow or (lineno, cls) in seen:
                continue
            seen.add((lineno, cls))
            found = True
            print(f"{path}:{lineno}\t{cls}\t{fp}")
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
