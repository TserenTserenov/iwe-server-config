#!/usr/bin/env bash
# Smoke test for scripts/lesson-close.sh: real git repository with a local bare remote.
set -euo pipefail

SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lesson-close.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/lesson-close-smoke.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

export GIT_CONFIG_GLOBAL=/dev/null GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com \
  GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com

fail() { echo "FAIL: $1" >&2; exit 1; }
has() { grep -qE -- "$2" "$1" || { cat "$1" >&2; fail "$1 has no '$2'"; }; }
commits() { git rev-list --count HEAD; }

write_lesson() { # <date> <started_at as written in YAML>
  printf -- '---\ndate: %s\ntheme: "Тема: проба"\nstarted_at: %s\nstatus: in_progress\n---\n\n# Занятие\n\n## Ответ на вопрос\nмой ответ\n---\nхвост\n' \
    "$1" "$2" > "lesson/$1.md"
}

git init -q --bare -b main "$TMP/remote.git"
git clone -q "$TMP/remote.git" "$TMP/guide" 2>/dev/null
cd "$TMP/guide"
git checkout -q -b main 2>/dev/null || true
mkdir lesson
echo guide > README.md
git add README.md
git commit -qm init
git push -q -u origin main

started="$(python3 -c 'from datetime import datetime, timedelta, timezone; print((datetime.now(timezone.utc) - timedelta(minutes=20)).strftime("%Y-%m-%dT%H:%M:%SZ"))')"

# An unquoted timestamp is parsed by YAML itself; the duration must still be counted.
write_lesson 2027-01-02 "$started"
cp lesson/2027-01-02.md "$TMP/original.md"
bash "$SCRIPT" 2027-01-02 > /dev/null
has lesson/2027-01-02.md '^status: done$'
has lesson/2027-01-02.md '^duration_min: 20$'
# Everything but the three closing fields stays byte for byte.
fields='^(status|finished_at|duration_min):'
diff <(grep -vE "$fields" "$TMP/original.md") <(grep -vE "$fields" lesson/2027-01-02.md) || fail "other lines changed"
[[ "$(git diff-tree --no-commit-id --name-only -r origin/main)" == "lesson/2027-01-02.md" ]] || fail "pushed commit must hold only the lesson"

before="$(sha256sum lesson/2027-01-02.md)"; count="$(commits)"
bash "$SCRIPT" 2027-01-02 --skipped > "$TMP/out"
has "$TMP/out" 'already closed'
[[ "$(sha256sum lesson/2027-01-02.md)" == "$before" && "$(commits)" == "$count" ]] || fail "repeated close changed the lesson"

# Flags before the date, quoted timestamp, local commit only.
write_lesson 2027-01-03 "\"$started\""
bash "$SCRIPT" --no-push --status partial 2027-01-03 > /dev/null
has lesson/2027-01-03.md '^status: partial$'
has lesson/2027-01-03.md '^duration_min: 20$'
[[ "$(git rev-list --count origin/main..HEAD)" == 1 ]] || fail "--no-push must keep the commit local"

write_lesson 2027-01-04 "позавчера"
bash "$SCRIPT" 2027-01-04 --skipped --no-push > /dev/null 2> "$TMP/err"
has lesson/2027-01-04.md '^status: skipped$'
has "$TMP/err" 'duration_min not computed'
count="$(commits)"
bash "$SCRIPT" 2027-01-04 > /dev/null
[[ "$(commits)" == "$count" ]] || fail "a skipped lesson must never be committed"
rm lesson/2027-01-04.md

printf -- '---\nstatus: >\n  in\n  progress\n---\ntext\n' > lesson/2027-01-08.md
cp lesson/2027-01-08.md "$TMP/original.md"
if bash "$SCRIPT" 2027-01-08 --no-push 2> "$TMP/err"; then fail "a header broken by closing must fail"; fi
cmp lesson/2027-01-08.md "$TMP/original.md" || fail "a refused close must not touch the file"

if bash "$SCRIPT" 2027-01-05 2> "$TMP/err"; then fail "missing lesson must fail"; fi
has "$TMP/err" 'lesson/2027-01-05.md'
if bash "$SCRIPT" --status finished 2> "$TMP/err"; then fail "unknown status must fail"; fi
if bash "$SCRIPT" --skipped --status done 2> "$TMP/err"; then fail "conflicting statuses must fail"; fi
has "$TMP/err" 'conflicting statuses'
if bash "$SCRIPT" --puhs 2> "$TMP/err"; then fail "unknown flag must fail"; fi

git remote set-url origin "$TMP/gone.git"
write_lesson 2027-01-06 "$started"
if bash "$SCRIPT" 2027-01-06 > /dev/null 2> "$TMP/err"; then fail "failed push must be reported"; fi
has "$TMP/err" 'committed locally but not pushed'
git remote set-url origin "$TMP/remote.git"
bash "$SCRIPT" 2027-01-06 > /dev/null 2>&1
git cat-file -e origin/main:lesson/2027-01-06.md || fail "the next call must deliver the lesson that was not pushed"

echo 'no header' > lesson/2027-01-07.md
if bash "$SCRIPT" 2027-01-07 2> "$TMP/err"; then fail "a file without a header must fail"; fi
has "$TMP/err" 'invalid frontmatter in lesson/2027-01-07.md'

echo "PASS lesson-close-smoke"
