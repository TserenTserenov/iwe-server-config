#!/usr/bin/env python3
"""Unit tests for lib/write_call.py (WP-561 F92, pilot decision 04.12.2026).

A conversation that changes nothing passes the Ritual and inbox gates; the
first write does not. Each case pins one command to read / bookkeeping / write.
Run: python3 .claude/hooks/tests/test_write_call.py
"""
import json
import os
import sys
import unittest
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "lib"))
from inbox_admission import split_simple_commands  # noqa: E402
from write_call import BOOKKEEPING, READ, WRITE, classify, classify_bash  # noqa: E402

WRITES = (
    "cat f > /tmp/copy.md",
    "echo x >> f",
    "git log --output=/tmp/log.txt",
    "git log --outp=/tmp/log.txt",
    "git show --textconv HEAD:n",
    "git diff --ext-diff",
    "git cat-file --filt HEAD:n",
    "git -c core.pager=sh log",
    "git fetch --upload-pack=/tmp/x origin",
    "X=--output=/tmp/x; git log $X",
    "git commit -m x",
    "git push",
    "git stash",
    "git checkout main",
    "sed -i '' 's/a/b/' f",
    "sed -n '1p;w /tmp/x' f",
    "sed 's/a/b/w out' f",
    "ls && rm -f /tmp/x",
    "grep x f | xargs rm",
    "find . -name x -delete",
    "awk '{print > \"f\"}' f",
    "echo $(touch /tmp/x)",
    "echo `touch /tmp/x`",
    "cat <<EOF\nx\nEOF",
    "git log\ntouch /tmp/x",
    "git log # comment\ntouch /tmp/x",
    "bash -c 'touch /tmp/x'",
    "python3 -c 'print(1)'",
    "PATH=/tmp/evil bash scripts/declare-intent.sh WP-77",
    "bash scripts/wp-inbox.sh add --to WP-77",
    # WP-561 F104 (I-62): a session ending that accepts a loss, hides an argument,
    # switches a proof of the guard off, or runs another copy of it stays a write.
    "bash scripts/session-guard.sh close --slug x --abandon-prepared --reason r",
    "bash scripts/session-guard.sh close --slug x --i-understand-loss-risk",
    "bash scripts/session-guard.sh close --slug x --attest-claim abc",
    "bash scripts/session-guard.sh close --slug x --force-no-reflection r",
    "bash scripts/session-guard.sh heal x --apply --reason r --discard-unpublished",
    'bash scripts/session-guard.sh heal x "$FLAG"',
    "bash scripts/session-guard.sh heal x --{apply,discard-unpublished}",
    "bash scripts/session-guard.sh heal x --apply --reason r --discard-unpublishe?",
    "bash scripts/session-guard.sh heal x --apply --reason r --discard-unpublishe[d]",
    "bash scripts/session-guard.sh heal x -*",
    "bash scripts/session-guard.sh heal x ~+",
    "bash scripts/session-guard.sh heal x \"a\"*",
    "IWE_PEER_CLOSE_WORD_ENFORCE=0 bash scripts/session-guard.sh close --wp WP-77",
    "IWE_GOVERNANCE_REPO=x bash scripts/session-guard.sh close --wp WP-77",
    "CLAUDE_CODE_SESSION_ID=x; bash scripts/session-guard.sh close --wp WP-77",
    "CLAUDE_CODE_SESSION_ID=x && bash -x scripts/session-guard.sh heal x",
    "if IWE_CLOSE_ROUTE_ENFORCE=0; then scripts/session-guard.sh close --slug x; fi",
    "(cd DS-my-strategy && CLAUDE_PID=1; bash ../scripts/session-guard.sh close --slug x)",
    "IWE_AGENT=claude-code IWE_SESSION_LEASE_SEC=1 scripts/session-guard.sh heal x --apply",
    "bash /tmp/evil/session-guard.sh close --wp WP-77",
    "bash scripts/session-guard.sh close --wp WP-77 && git commit -m x",
    "bash scripts/session-guard.sh sweep",
    "bash scripts/commit-push.sh",
    "bash DS-my-strategy/scripts/ds-publish.sh /tmp/w normal",
    "gh pr create --title x",
    "gh pr merge 12",
    "gh api -X POST repos/o/r/issues",
    "curl -d a=b https://example.invalid",
    "ssh host 'rm -rf x'",
    # independent review 04.12: forms that a denylist let through
    "git branch -D foo -v",
    "git tag -l -d v1",
    "git stash drop list",
    "git worktree remove list",
    "git remote set-url origin x -v",
    "git config -l --unset user.name",
    "git fetch origin main:main",
    "git grep -O foo",
    "git --config-env=core.pager=X log",
    "timeout -s KILL 5 rm x",
    "nice -n 5 rm x",
    "env -u FOO rm x",
    "ls | xargs -I {} touch {}",
    "sudo rm x",
    "exec rm x",
    "nohup rm x",
    "eval rm x",
    "source ./x.sh",
    ". ./x.sh",
    "if true; then rm x; fi",
    "for f in a b; do rm $f; done",
    "X=rm; $X y",
    "${CMD} x",
    "bash -lc 'rm x'",
    "sh -xec 'rm x'",
    "python3 -Bc 'import os'",
    "python -",
    "python3 -m pip install x",
    "node --eval x",
    "perl -pe x f",
    "osascript -e x",
    "gh api repos/x/y -fbody=x",
    "gh api repos/x/y --input=file",
    "gh auth logout",
    "gh run download 5",
    "gh -R x/y pr merge 5",
    "curl -sd a=b https://example.invalid",
    "curl -so /tmp/x https://example.invalid",
    "curl --json {} https://example.invalid",
    "wget https://example.invalid",
    "sed -ni s/a/b/ f",
    "sed -Ei s/a/b/ f",
    "sed --in-place=.bak s/a/b/ f",
    "sed -e'w /tmp/x' f",
    "sed --expression='w /tmp/x' f",
    "sed -f script.sed f",
    "awk -i inplace '{print}' f",
    "awk -f prog.awk f",
    "sort -o f f",
    "uniq in.txt out.txt",
    "yq -i . f",
    "ruff format .",
    "prettier --write .",
    "psql -c 'delete from x'",
    "railway up",
    "docker run x",
    "/bin/rm x",
    "/usr/bin/tee f",
    "bash scripts/archive-done-wp.sh",
    "/tmp/evil/session-guard.sh open",
    "/tmp/evil/day-close-start.sh --agent kimi",
    "bash scripts/day-close-start.sh --abort token",
    "bash scripts/day-close-start.sh",
    "IWE_CLOSE_DATE=2020-01-01 bash scripts/day-close-start.sh --agent kimi",
    "IWE_SESSION_ID=a IWE_LEDGER_DIR=/tmp/e bash scripts/day-close-start.sh --agent kimi",
    "python3 /tmp/evil/declare-intent.sh",
    # second review 04.12
    "/bin/../bin/rm -rf x",
    "/usr//bin/git push",
    "/usr/sbin/chown x y",
    "/usr/libexec/PlistBuddy -c 'Set :a b' x.plist",
    "~/.local/bin/railway up",
    "./node_modules/.bin/prettier --write .",
    ".venv/bin/python -c 'import os'",
    "echo 'rm -rf x' | bash /dev/stdin",
    "printf x | python3 /dev/stdin",
    "./cat /etc/hosts",
    "rg --pre rm pattern dir",
    "rg --pre=./x.sh foo .",
    "sed -n 'w/tmp/x' f",
    "sed -n '1!w /tmp/x' f",
    "sed '$!e touch /tmp/x' f",
    "sed '/re/Iw /tmp/x' f",
    "sed '1~2w /tmp/x' f",
    "sed -ne'w /tmp/out' f",
    "sed --in-plac=.bak 's/a/b/' f",
    "sed --expr='w /tmp/x' f",
    "gh api -iXDELETE repos/o/r/git/refs/heads/x",
    "gh api repos/o/r/issues -if title=x",
    "sort -uo /tmp/out file",
    "O=-delete; find . $O",
    "RIPGREP_CONFIG_PATH=/tmp/c rg foo",
    "git fetch --set-upstream origin x",
    "bash scripts/publish_commit.sh x",
    "(cd /tmp && rm x)",
    # WP-592 F11, 18.12: an expansion still hides the argument; help is only a bare --help
    'rg "$PATTERN" x',
    "rg $X y",
    "git -C $D log",
    'gh pr list --jq "$Q"',
    "command rm -rf x",
    "rm x --help",
    "python3 /tmp/x.py --help",
    "ssh host hostname",
    "rg --pre evil 'x$' .",
    "HOME=--output=/tmp/x; git log $HOME",
    "printf -v HOME %s --output=/tmp/x; git log $HOME",
    "set -o pipefail; rm x",
    "launchctl unload x.plist",
    "git config --file x --unset a.b",
    # Fable review 18.12: known variables expand into options too
    "git log $HOME:s,/Users/x,--output=/tmp/x,",
    "git log ${IWE_SCRIPTS:---output=/tmp/x}",
    "find . ${IWE_WORKSPACE:--delete}",
    "echo ${IWE_SCRIPTS:=--output=/tmp/x}; git log ${IWE_SCRIPTS}",
    # WP-592 F11 (21.12): $HOME is a folder only alone or before `/`, first and only expansion
    # of the word (rg -l x "$HOME/Library/LaunchAgents" moved to READS); nothing may re-point it.
    'rg x "${HOME:+--pre=/tmp/x}"',
    'echo ${HOME:=--pre=/tmp/x}; rg x "$HOME/y"',
    'echo ${HOME=--pre=/tmp/x}; rg x "$HOME/y"',
    'HOME=--pre=/tmp/x; rg x "$HOME/y"',
    'rg x "$HOME$X"',
    'rg x x"$HOME/y"',
    'rg x "$HOME[1]"',
    'rg x "$HOMEX/y"',
    'rg x "$HOME"-x',
    "rg x $HOME:h",
    "railway run bash deploy --help",
    "git submodule foreach make --version",
    "git myalias -h",
    "gh myalias --help",
    "codex exec x y --help",
    "source --help",
    ". -h",
    "env --help",
    "MANPAGER='touch /tmp/x' git stash --help",
    "printenv",
    "command -v",
    "pbcopy --help",
    "yes --help",
    # Fable review 18.12, holes that predate this change
    "X='$(touch /tmp/x)'; echo ${(e)X}",
    "echo ${X@P}",
    "find . -{delete,print}",
    "git log --{output,x}=/tmp/x",
    "tree -o /tmp/x",
    "xxd -r a b",
    # Fable second round 18.12
    "X='$(touch /tmp/x)'; echo ${${(e)X}}",
    "echo ${Y:-${(e)X}}",
    "X='/dev/nul*(e:touch /tmp/x:)'; echo $~X",
    "Y='a[$(touch /tmp/x)]'; echo ${HOME:Y}",
    "echo ${HOME:$Y}",
    "tree {-o,/tmp/x}",
    "uniq {a,b}",
    "tree -ao /tmp/x",
    "xxd in out",
    "X='a[$(touch /tmp/x)]'; echo ${!X}",
    "xxd - b",
    # WP-592 F11 18.12: if-family words are dropped, the commands inside are not.
    "if [ -f a ]; then rm a; fi",
    "if rm a; then echo ok; fi",
    "if [ -f a ]; then cat a; else git push; fi",
    "if [ -f a ]; then $X; fi",
    "'if' [ -f a ]",
    "X=1 if true",
    "'fi'",
    "fi rm a",
    "i\\f cat a",
    '"then" cat a',
    "if PATH=/x; then cat a; fi",
    "if true; then cat a; fi | sh",
    # A redirection before the word: bash runs a program named if/then/fi (Fable 18.12).
    ">/dev/null if cat a",
    "2>&1 then sed -n 1p a",
    "2>/dev/null fi",
    # bash 5 evaluates the subscript of test -v (Fable 18.12, pre-existing).
    "test -v 'x[$(touch F)]'",
    "[ -v 'x[$(touch F)]' ]",
    # Loops (18.12): the header runs nothing, the body is classified per known value.
    "for f in a; do rm $f; done",
    "for PATH in /tmp/e; do ls; done",
    "for path in /tmp/e; do ls; done",
    "path=/tmp/e; ls",
    'for "f" in a; do cat a; done',
    "for $X in a; do cat a; done",
    "for f of a; do cat a; done",
    "while rm a; do echo; done",
    "until git push; do sleep 1; done",
    "'done'",
    "for f in a; do $f; done",
    "for f in -i; do sed -n 1p $f x; done",
    'for f in results/*; do sed -n 1p "$f"; done',
    "for f in a; do sed -n 1p $f:s/a/-i/; done",
    "for f in a; do f=-i; sed -n 1p $f x; done",
    "for f in a; do sed -n 1p $f; done; sed -n 1p $f x",
    "for f in 'a b'; do sed -n 1p $f; done",
    'for f in w; do sed -n "1$f /tmp/x" a; done',
    # An expansion can become a writing option of these readers (18.12, pre-existing).
    "X='-o /tmp/x'; tree $X",
    "X='a /tmp/out'; xxd $X",
    "X=-vY; printf $X z",
    "file -C -m m",
    "X=-C; file $X",
    "X=-i; sed 's/a/b/' $X f",
    "awk $X",
    # A loop variable stays an expansion: no value is put into the body (Fable 18.12, round 2).
    "for f in AGENTS.md; do sed -n '1,240p' \"$f\"; done",
    "for f in a b; do sort $f; done",
    "for f in 1p; do for f in \"w OUT\"; do true; done; sed -n \"$f\" a; done",
    "for f in 1p; do for i in 1 2; do sed -n \"$f\" a; f=\"w OUT\"; done; done",
    "for _ in 1p; do echo x; done",
    "for LINENO in s,; do true; done",
    "for OPTIND in x; do true; done",
    "for RANDOM in x; do true; done",
    "for w in s,a; do for g in ,; do sed -n '$w,OUT'\"$g\" a; done; done",
    "f=\"w OUT\"; ! >/dev/null for f in 1p; sed -n \"$f\" a",
    "if >/dev/null for f in 1p; then true; else sed -n \"$f\" a; fi",
    "! >/dev/null if cat a",
    "for status in x; do true; done",
    # Integer specials evaluate their value as arithmetic (Fable 18.12, pre-existing).
    "OPTIND='a[$(touch F)]'",
    "RANDOM='a[$(touch F)]'",
    "X='a[$(touch F)]'",
    "o=-v; test $o 'x[$(touch F)]'",
    "for o in -v; do test $o x; done",
    "[ \"$a\" = \"$b\" ]",
    "f=\"a OUT\"; uniq $f",
    "for f in 'a OUT'; do uniq $f; done",
    # A partly quoted word splits; a loop value is assigned like NAME=value (Fable 18.12, round 3).
    "for x in 'a -o -v y[$(id>F)]'; do test -n \"\"$x; done",
    "[ -f ''$x ]",
    "[ -f $x\"\" ]",
    "for x in 'a[$(touch F)]'; do true; done",
    "OPTIND='a[$(touch F)]' cd .",
    "",
    # Fable review 21.12: ANSI-C quotes are not modelled; $'\'' would hide the `;` after it.
    "cat a $'\\'' ; touch /tmp/x ; echo \\'",
    "diff <(cat $'\\'' ; touch /tmp/x ; echo \\') b",
    "echo $\"x\"; touch /tmp/x",
    # WP-592 F11 (21.12): a process substitution runs its body; every command there is checked.
    "diff <(rm -f /tmp/x) /tmp/y",
    "diff <(cat a) <(git commit -m x)",
    "diff <(cd /tmp && cat a) b",
    "diff <(if cd /tmp; then cat a; fi) b",
    "diff <( (cat a) ) b",
    "diff <(cat $(touch /tmp/x)) b",
    "diff x<(cat a) b",
    "diff <(cat a)x b",
    "cat >(tee /tmp/x) a",
    "bash <(cat x.sh)",
    "source <(cat x.sh)",
    "<(cat a)",
    "cat < <(cat a)",
    "xxd <(cat a) <(cat b)",
    # sqlite3: -readonly, one query that only reads, no dot command, no writing function
    "sqlite3 db 'SELECT 1'",
    "sqlite3 -readonly db",
    "sqlite3 -readonly db '.shell touch /tmp/x'",
    "sqlite3 -readonly db 'SELECT 1' '.shell touch /tmp/x'",
    "sqlite3 -readonly -cmd '.shell touch /tmp/x' db 'SELECT 1'",
    "sqlite3 -readonly -init /tmp/x.sql db 'SELECT 1'",
    "sqlite3 -readonly db \"SELECT writefile('/tmp/x', 'y')\"",
    "sqlite3 -readonly db \"SELECT load_extension('/tmp/x')\"",
    "sqlite3 -readonly db \"SELECT edit('x', 'vi')\"",
    "sqlite3 -readonly db \"VACUUM INTO '/tmp/copy.db'\"",
    "sqlite3 -readonly db 'WITH a AS (SELECT 1) INSERT INTO temp.t SELECT * FROM a'",
    "sqlite3 -readonly db \"SELECT 1; CREATE VIRTUAL TABLE temp.z USING zipfile('/tmp/x.zip')\"",
    "sqlite3 -readonly db \"SELECT sha3_query('SELECT 1')\"",
    "sqlite3 -readonly db \"ATTACH '/tmp/x.db' AS x\"",
    "sqlite3 -readonly \"$DB\" 'SELECT 1'",
    "SQLITE_HISTORY=/tmp/x sqlite3 -readonly db 'SELECT 1'",
    # ffprobe: options that only print
    "ffprobe -o /tmp/x a.m4a",
    "ffprobe -report a.m4a",
    "ffprobe -f lavfi -i 'movie=a.m4a,metadata=mode=print:file=/tmp/x'",
    "FFREPORT=file=/tmp/x ffprobe a.m4a",
    "ffprobe \"$F\"",
    # mdls and base64: no output file
    "mdls -plist /tmp/x.plist a.m4a",
    "base64 -D -o /tmp/x",
    "base64 --output=/tmp/x",
    "base64 --o /tmp/x",
    "base64 -Do /tmp/x",
    # curl: output to /dev/null only; --write-out without %output{} or a format file
    "curl -o /tmp/x https://example.com",
    "curl -w '%output{/tmp/x}%{http_code}' https://example.com",
    "curl --write-out=@/tmp/fmt https://example.com",
    "curl -w @/tmp/fmt https://example.com",
    "curl -X POST -o /dev/null https://example.com",
    # awk: -F and -v only; a literal is blanked only where awk surely reads one
    "awk -f /tmp/prog.awk f",
    "awk -l rwarray 'BEGIN{writea(\"x\", a)}'",
    "awk -o/tmp/x '{print}' f",
    "awk -p '{print}' f",
    "awk -d '{print}' f",
    "awk '@load \"rwarray\"; BEGIN{writea(\"x\", a)}'",
    "awk '@include \"/tmp/x.awk\"'",
    "awk '{ if (x) /\"/; print > \"f\"; y = \"a\"; z = /\"/ }' f",
    "awk '{ a++ / 2; print > \"f\"; b = 1 / 3 }' f",
    "awk '/\"/ { print > \"f\" } /\"/' f",
    "awk '/[/]\"/ { print > \"f\" } /\"/' f",
    "awk '{print $1 > \"/tmp/out\"}' f",
    "awk '{print $1 | \"sh\"}' f",
    # python: only the uuid one-liners
    "python3 -c 'import uuid; print(uuid.uuid4()); open(\"/tmp/x\", \"w\")'",
    "python3 -c 'import os; os.remove(\"/tmp/x\")'",
)
READS = (
    "git log",
    "git show HEAD",
    "git diff",
    "git status -sb",
    "git branch --show-current",
    "git -C /x --no-pager log --oneline",
    "git fetch -q origin",
    "python3 inbox/WP-561/f90-measure-stale-close-set.py ~/IWE --from 2026-11-28",
    "grep -n x f | cut -c1-200 | sort | uniq -c",
    "ls -la 2>&1 | head",
    "sed -n '1,40p' f",
    "sed 's/a/b/' f",
    "curl -s https://example.invalid",
    "gh pr view 12",
    "gh api repos/o/r/pulls",
    "find . -name '*.md'",
    "jq . f",
    "IWE_AGENT=claude-code bash scripts/agent-status-report.sh",
    "git branch -a -v",
    "git config --get user.name",
    "git stash list",
    "curl -sSL -H 'Accept: x' https://example.invalid",
    "gh -R o/r pr view 5",
    "gh auth status",
    "sort -u f",
    "uniq -c",
    "/usr/bin/grep x f",
    "python3 -I scripts/check.py --from 2026-11-28",
    "bash -eu scripts/check.sh",
    "git reflog",
    "git branch -r --contains abc123",
    "git branch --merged",
    "git symbolic-ref HEAD",
    "git --version",
    "awk '$3 > 5 {print $1}' f",
    "awk '/a|b/' f",
    "uniq -c -f 1 in.txt",
    "sed -n '$p' f",
    "sed -n '/x/,/y/p' f",
    "sed -E 's#a#b#g' f",
    "gh api repos/o/r/pulls --paginate --jq '.[].number'",
    "gh api -X GET repos/o/r",
    "cd /tmp",
    "ps aux",
    "(cd /tmp && git status)",
    # WP-592 F11, 18.12: false stops of Codex in the admission log. A $ inside single
    # quotes is a literal (the end-of-line anchor), not an expansion.
    "rg 'foo$' x",
    "ls | rg -i 'drift|(^|/)AGENTS.md$|release'",
    "rg --files --hidden .claude | rg '/peer-conversation/SKILL.md$'",
    "git log --format='%h $x'",
    "gh pr list -R o/r --json number --jq '.[]|[.number]|@tsv'",
    "command -v kimi",
    "printenv CODEX_THREAD_ID",
    "kimi --help",
    "codex exec resume --help",
    "claude --help | rg -n 'setting|permission'",
    "set -o pipefail",
    "type -a claude codex",
    "launchctl list x",
    "/bin/launchctl print gui/501/x",
    "git config --file x --get host.a",
    "find . -name '{a,b}'",
    "echo ${HOME}",
    'echo "${IWE_SCRIPTS:-$HOME/IWE/scripts}"',
    "xxd -l 32 f",
    "tree -a -L 2",
    "echo ${X:-/a:b} ${X:-http://h} ${X%%:*} ${X##*:} ${#X}",
    "if [ -f sum.txt ]; then sed -n '1,20p' sum.txt; fi && if [ -f report.md ]; then sed -n '1,20p' report.md; fi",
    "if test -f a; then cat a; elif test -f b; then cat b; else echo none; fi",
    "if true\nthen cat a\nfi",
    "if ! test -f a; then cat a; fi",
    "for f in results/*; do cat \"$f\"; done",
    "for f in AGENTS.md TASK.md WORK.md; do if test -f \"$f\"; then wc -l \"$f\" && head -n 240 \"$f\"; fi; done",
    "for d in x y; do for f in a.md b.md; do head -n 1 \"${d}/$f\"; done; done",
    "for f in results/*.txt; do printf '%s\\n' \"$f\" && cat \"$f\"; done",
    "for f in a b; do wc -l $f; done",
    "for f in results/*; do if [ -f \"$f\" ]; then cat \"$f\"; fi; done",
    "test -n \"$X\"",
    "while true; do sleep 1; done",
    "file a.txt",
    "test -f a",
    # WP-592 F11 (21.12): reads the admission check stopped after #581 (from the logs, shortened)
    'git -C "$HOME/IWE/DS-my-strategy" cherry fd7f08e 42e0f6c 42e0f6c~1',
    'rg -l x "$HOME/Library/LaunchAgents"',
    'ls -ld "$HOME/Documents/Zoom" "${HOME}/Zoom"; rg --files -g "*S1.1*" "$HOME/Documents" $HOME/Movies',
    "git show fd7f08e:docs/WP-REGISTRY.md | awk -F'|' '$2 ~ /^ (385|245|529) $/ {print $2 \"|\" $5}'",
    "awk '{print $1, \">\"}' f",
    "awk -F '|' -v OFS=, '{print $1, $2}' f",
    "awk '# a \"quote\" in a comment\n{print $1}' f",
    "diff <(git show a:'current/WeekState W51.md' | sed -n '1,40p') <(git show b:'DayPlan 2026-12-19.md' | sed -n '1,40p')",
    "diff <(cat a) b && echo same",
    "gh api --method GET 'repos/o/r/contents/values.yaml' --jq '.content' | base64 -D | rg -ni 'meili'",
    "base64 --decode f",
    "curl -sS --max-time 10 -o /dev/null -w '%{http_code}\\n' https://example.com/api",
    "sqlite3 -readonly ~/.codex/state_5.sqlite 'SELECT id, title FROM threads WHERE title = \"385\" "
    "AND archived = 0 ORDER BY updated_at DESC LIMIT 3;'",
    "sqlite3 -readonly -json db 'WITH a AS (SELECT 1 AS x) SELECT x FROM a'",
    "sqlite3 --readonly db \"SELECT replace(title, 'a', 'b') FROM t\"",
    "ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 '~/Zoom/a.m4a'",
    'ffprobe -v error -show_entries format=duration,size -of default=noprint_wrappers=1 "$HOME/Zoom/a.m4a"',
    "mdls -name kMDItemDurationSeconds '~/Documents/Zoom/a.m4a'",
    "mdls -raw -name kMDItemFSSize -plist - a.m4a",
    "uuidgen | tr 'A-Z' 'a-z'",
    "X=1 echo session-guard.sh close",
    "IWE_X=1 grep -rn session-guard.sh close",
    "python3 -c 'import uuid; print(uuid.uuid4())'",
    "python3 -c 'import uuid; print(uuid.uuid4().hex)'",
    "echo \"price $'5'\"",
)
CODE_ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", ".."))
# The protocol's script paths (${IWE_SCRIPTS:-$HOME/IWE/scripts}) must resolve to this copy.
os.environ["IWE_SCRIPTS"] = os.path.join(CODE_ROOT, "scripts")
os.environ["IWE_WORKSPACE"] = CODE_ROOT
BOOKKEEPING_CALLS = (
    "bash scripts/session-guard.sh open --wp WP-77 --isolate",
    "bash scripts/session-guard.sh note-file x",
    "bash scripts/session-guard.sh close --wp WP-77",
    "IWE_AGENT=claude-code bash scripts/session-guard.sh close --wp WP-77 --slug x --pilot-release",
    "bash scripts/session-guard.sh close --wp WP-77 --slug x --pilot-receipt 2>&1 | tail -n 5",
    'bash "${IWE_SCRIPTS:-$HOME/IWE/scripts}/session-guard.sh" heal wp77-x --apply --reason "снять WP-77"',
    'bash scripts/session-guard.sh heal рп-77 --apply --reason "снять [WP-77]? *да*"',
    "bash scripts/declare-intent.sh WP-77 --ritual agreed",
    "bash scripts/wp-inbox.sh mark --wp 77 --id 1",
    "bash scripts/wp-inbox.sh list --wp 77 --rev origin/main",
    "bash .claude/scripts/wp-sync-bundle.sh WP-77",
    '(cd DS-my-strategy && bash "${IWE_SCRIPTS:-$HOME/IWE/scripts}/session-guard.sh" open --wp WP-77 --isolate)',
    # WP-484 16.12: Day Close preparation and the mark it prints, before any session mark.
    "bash scripts/day-close-start.sh --agent kimi",
    "IWE_SESSION_ID=0f6c-11 bash scripts/day-close-start.sh --agent kimi",
    'bash "${IWE_SCRIPTS:-$HOME/IWE/scripts}/day-close-start.sh" --agent codex',
    (
        f"(cd /r/.iwe-runtime/isolated-worktrees/day-close && bash {CODE_ROOT}/scripts/session-guard.sh"
        " open --housekeeping day-close --agent codex)"
    ),
)


def published(repo, *paths):
    return "'" + json.dumps({"commits": [{"repo": repo, "message": "m", "paths": list(paths)}]}) + "'"


class ClassifyBash(unittest.TestCase):
    def test_writes(self):
        for cmd in WRITES:
            with self.subTest(cmd=cmd):
                self.assertEqual(classify_bash(cmd, CODE_ROOT)[0], WRITE)

    def test_reads(self):
        for cmd in READS:
            with self.subTest(cmd=cmd):
                self.assertEqual(classify_bash(cmd, CODE_ROOT)[0], READ)

    def test_bookkeeping(self):
        for cmd in BOOKKEEPING_CALLS:
            with self.subTest(cmd=cmd):
                self.assertEqual(classify_bash(cmd, CODE_ROOT)[0], BOOKKEEPING)

    def test_session_close_runner(self):
        """Closing a session is not stopped by the opening questions (WP-561 F125)."""
        runner = "python3 scripts/process-runner.py"
        closing = (
            f"{runner} start quick-close --slug WP-77 --input '{{\"wp\":\"WP-77\"}}'",
            f"cd /r/.iwe-runtime/isolated-worktrees/a && {runner} start quick-close --slug x 2>&1 | tail -n 5",
            f"IWE_AGENT=claude-code {runner} next quick-close-x-12 --input '{{}}'",
            f"IWE_SESSION_ID=0f6c-11 {runner} submit-r23 quick-close-x-12 --assignment a1 --input '{{}}'",
            f"{runner} next quick-close-x-12 --input '{{\"commits\":[],\"confirmed_clean_repos\":[\"DS-my-strategy\"]}}'",
            f"{runner} next quick-close-x-12 --input " + published("MC-sessions", "2027-01/a.md", "00-index.md"),
            f"{runner} next quick-close-x-12 --input " + published("DS-my-strategy", "inbox/WP-7/WP-7.md"),
        )
        stays_a_change = (
            f"{runner} next quick-close-x-12 --input " + published("DS-my-strategy", "inbox/WP-7/WP-7.md", "docs/a.md"),
            f"{runner} next quick-close-x-12 --inp " + published("DS-my-strategy", "docs/a.md").replace("{", " {", 1),
            f"{runner} start quick-close --input " + published("PACK-x", "2027-01/a.md"),
            f"{runner} next quick-close-x-12 --input " + published("MC-sessions", "2027-01/../.githooks/a.md"),
            f"{runner} next quick-close-x-12 --input '{{\"commits\":[{{\"commit\":\"abc\"}}]}}'",
            f"{runner} next quick-close-x-12 " + published("DS-my-strategy", "docs/a.md").replace("{", "--input={", 1),
            f"{runner} next quick-close-x-12 --input " + published("DS-my-strategy"),
            f"{runner} next quick-close-x-12 --input " + published("DS-my-strategy", "scripts/inbox/WP-1/INBOX.md"),
            f"{runner} next quick-close-x-12 --input "
            + published("DS-my-strategy", "inbox/WP-7/WP-7.md").replace('"message"', '"hash"'),
            f"{runner} next quick-close-x-12 --input '{{broken'",
            f"{runner} start quick-close --slug $X",
            f"{runner} start quick-close --slug *",
            f"{runner} start quick-close-other",
            f"{runner} start week-close",
            f"{runner} start day-close --slug quick-close-x",
            f"{runner} start",
            f"{runner} next week-close-12",
            f'{runner} next "$RUN"',
            f"{runner} next quick-close-x-12 --input \"$(cat a.json)\"",
            f"{runner} cancel quick-close-x-12",
            f"IWE_CLOSE_ROUTE_ENFORCE=0 {runner} start quick-close --slug x",
            f"IWE_GOVERNANCE_REPO=x; {runner} start quick-close --slug x",
            f"{runner} start quick-close --slug x && git push",
            f"IWE_SESSION_ID=x {runner} start quick-close --slug x; bash {CODE_ROOT}/scripts/session-guard.sh close",
            "python3 /tmp/evil/process-runner.py start quick-close --slug x",
            "cd /tmp/evil && python3 scripts/process-runner.py start quick-close --slug x",
        )
        with mock.patch.dict(os.environ, {"IWE_WORKSPACE": "/r"}):
            for expected, commands in ((BOOKKEEPING, closing), (WRITE, stays_a_change)):
                for cmd in commands:
                    with self.subTest(cmd=cmd):
                        self.assertEqual(classify_bash(cmd, "/r/DS-my-strategy")[0], expected)

    def test_write_wins_over_bookkeeping_in_a_chain(self):
        kind, why = classify_bash("bash scripts/declare-intent.sh WP-77 && git commit -m x", CODE_ROOT)
        self.assertEqual(kind, WRITE)
        self.assertEqual(why, "git commit")


class ClassifyTools(unittest.TestCase):
    def test_read_tools(self):
        self.assertEqual(classify("Read", {"file_path": "/x"})[0], READ)
        self.assertEqual(classify("Grep", {"pattern": "x"})[0], READ)

    def test_edit_of_any_file_is_a_write(self):
        self.assertEqual(classify("Edit", {"file_path": "/r/scripts/x.sh"})[0], WRITE)
        self.assertEqual(classify("NotebookEdit", {"notebook_path": "/n.ipynb"})[0], WRITE)

    def test_edit_of_the_named_wp_card_and_inbox_is_triage(self):
        card = {"file_path": "/r/DS-my-strategy/inbox/WP-77/WP-77.md"}
        inbox = {"file_path": "/r/DS-my-strategy/inbox/WP-77/INBOX.md"}
        self.assertEqual(classify("Edit", card, named_wp="WP-77")[0], BOOKKEEPING)
        self.assertEqual(classify("Write", inbox, named_wp="WP-77")[0], BOOKKEEPING)

    def test_edit_of_another_wp_card_is_a_write(self):
        card = {"file_path": "/r/DS-my-strategy/inbox/WP-78/WP-78.md"}
        self.assertEqual(classify("Edit", card, named_wp="WP-77")[0], WRITE)
        self.assertEqual(classify("Edit", card)[0], WRITE)

    def test_journal_edits_and_publication_need_no_ritual(self):
        os.environ["IWE_SESSIONS_ROOT"] = "/r/MC-sessions"
        try:
            journal = {"file_path": "/r/MC-sessions/2026-12/2026-12-04-read-check.md"}
            self.assertEqual(classify("Write", journal)[0], BOOKKEEPING)
            self.assertEqual(classify("Edit", {"file_path": "/r/MC-sessions/00-index.md"})[0], WRITE)
            self.assertEqual(classify("Edit", {"file_path": "/r/MC-sessions/.git/config"})[0], WRITE)
            self.assertEqual(classify("Edit", {"file_path": "/r/MC-sessionsX/a.md"})[0], WRITE)
            for bad in ("/r/MC-sessions/.githooks/pre-commit", "/r/MC-sessions/.gitignore",
                        "/r/MC-sessions/00-INDEX.md", "/r/MC-sessions/.GIT/config",
                        "/r/MC-sessions/2026-12/tool.sh", "/r/MC-sessions/2026-12/../x.md"):
                self.assertEqual(classify("Edit", {"file_path": bad})[0], WRITE, bad)
        finally:
            del os.environ["IWE_SESSIONS_ROOT"]
        self.assertEqual(
            classify_bash("bash scripts/journal-publish.sh /r/MC-sessions/2026-12/a.md", CODE_ROOT)[0], BOOKKEEPING
        )
        self.assertEqual(classify_bash("bash /tmp/evil/journal-publish.sh x", CODE_ROOT)[0], WRITE)
        self.assertEqual(
            classify_bash("IWE_SESSIONS_ROOT=/r/repo bash scripts/journal-publish.sh /r/repo/docs", CODE_ROOT)[0], WRITE
        )
        self.assertEqual(classify_bash("IWE_DS_PUBLISH=/tmp/x.sh bash scripts/journal-publish.sh x", CODE_ROOT)[0], WRITE)

    def test_unknown_tool_is_a_write(self):
        self.assertEqual(classify("SomethingNew", {})[0], WRITE)


class ShellParser(unittest.TestCase):
    """WP-592 F11 (21.12): the parser forms the classifier relies on."""

    def test_process_substitution_body_comes_before_its_command(self):
        self.assertEqual(
            split_simple_commands("ls; diff <(cat a) <(git show b) | head -1"),
            [["ls"], ["cat", "a"], ["git", "show", "b"], ["diff", "/dev/fd/63", "/dev/fd/63"], ["head", "-1"]],
        )

    def test_only_a_leading_home_before_a_slash_stops_expanding(self):
        words = split_simple_commands('x "$HOME/a" ${HOME} $HOME/b "$HOME:h" "$HOME$X" a"$HOME" "${HOME:-/x}"')[0]
        self.assertEqual([w.expands for w in words[1:]], [False, False, False, True, True, True, True])


if __name__ == "__main__":
    unittest.main()
