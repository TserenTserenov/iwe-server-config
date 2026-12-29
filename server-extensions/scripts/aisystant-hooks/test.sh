#!/usr/bin/env bash
# Tests of the English-only hooks in temporary repositories. Usage: test.sh [folder with the hooks]
set -u
H=$(cd "${1:-$(dirname "$0")}" && pwd -P); D=$(mktemp -d); mkdir "$D/tmp"; trap 'rm -rf "$D"' EXIT; fail=0; n=0
export IWE_ROOT="$D/no-iwe" XDG_STATE_HOME="$D/state"  # no hint and no real logs until the block about the hint
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$D/global" GIT_EDITOR=true
printf '[core]\n\thooksPath = %s\n' "$H" > "$D/inc"
printf '[user]\n\tname = t\n\temail = t@example.org\n[init]\n\tdefaultBranch = main\n[advice]\n\tdetachedHead = false\n' > "$D/global"
for p in 'https://github.com/aisystant/**' 'https://*@github.com/aisystant/**' 'git@github.com:aisystant/**' 'ssh://git@github.com/aisystant/**' 'https://github.com/Aisystant/**' 'git@github.com:Aisystant/**'; do
  printf '[includeIf "hasconfig:remote.*.url:%s"]\n\tpath = %s\n' "$p" "$D/inc" >> "$D/global"; done
t() { local want=$1 label=$2 got=ok; shift 2; "$@" > "$D/out" 2>&1 < /dev/null || got=stop; n=$((n+1))
  # A refusal of gh must come from the check, not from a failure of the wrapper.
  case "$want $label" in "stop gh: exit code"*) ;; "stop gh"*) grep -q '^Not sent' "$D/out" || got="failed without the check"; ! grep -q SENT "$D/out" || got="sent after a stop" ;; esac
  if [ "$got" != "$want" ]; then echo "FAIL: $label: $got"; sed 's/^/    /' "$D/out"; fail=1; fi; }
mk() { R="$D/$1"; git init -q "$R"; git -C "$R" remote add origin "$2"; raw commit -q --allow-empty -m base; }
raw() { git -C "$R" -c core.hooksPath=/dev/null "$@"; }
put() { mkdir -p "$(dirname "$R/$1")"; printf '%s\n' "$2" >> "$R/$1"; git -C "$R" add -- "$1"; }
ci() { git -C "$R" commit -m "${1:-Change}"; }
undo() { raw reset -q --hard; }

mk a https://github.com/aisystant/method-library.git
put f.md hello; t ok "English" ci
put f.md привет; t stop "Russian line" ci; raw commit -qm seed
put f.md more; t ok "old Russian text stays" ci
git -C "$R" mv f.md g.md; t ok "rename of a file with old Russian text" ci
put файл x; t stop "Russian file name" ci; undo
printf 'x\0\320\237' > "$R/bin"; git -C "$R" add bin; t ok "binary file" ci
printf '\317\360\350\342\345\362\n' > "$R/cp1251"; git -C "$R" add cp1251; t ok "file not in UTF-8 does not break the check" ci
put d.md '++ привет'; t stop "line that looks like a header" ci; undo
put e.md x; t stop "Russian message" ci "Правка"; t stop "work number in method-library" ci "Fix (WP-560)"; t stop "work number with a space" ci "Fix WP 560"; t stop "Russian after #" ci "#привет"; t ok "commit after a fix of the message" ci "Merge branch feat/wp560-x, see https://example.org/wp-2024/a"
t stop "amend with a Russian message" git -C "$R" commit --amend -m "Правка"
raw checkout -q -b side; put s.md привет; raw commit -qm "side"; raw checkout -q main; put m.md x; raw commit -qm m
t ok "merge without conflict" git -C "$R" merge --no-edit side
raw checkout -q -b s2 HEAD~1; put m2.md 'другое'; raw commit -qm s2; raw checkout -q main; put m2.md y; raw commit -qm m2
git -C "$R" merge s2 >/dev/null 2>&1; printf 'y\nдругое\n' > "$R/m2.md"; git -C "$R" add m2.md; t ok "merge with a conflict" git -C "$R" commit --no-edit
raw checkout -q -b s3 HEAD~1; put z.md привет; raw commit -qm "старое"; t ok "rebase of an old Russian commit" git -C "$R" rebase main
raw worktree add -q "$D/wt" HEAD; R="$D/wt"; put w.md привет; t stop "additional working copy" ci
i=0; for u in https://github.com/Aisystant/x.git git@github.com:Aisystant/x.git git@github.com:aisystant/x.git ssh://git@github.com/aisystant/x.git https://tok@github.com/aisystant/x https://github.com/aisystant/x; do i=$((i+1)); mk u$i "$u"; put a.md привет; t stop "address $u" ci; done
mk own https://github.com/TserenTserenov/x.git; put a.md привет; t ok "Russian repository" ci "Правка WP-1"
git -C "$R" remote add up https://github.com/aisystant/x.git; put a.md ещё; t ok "Russian repository with a second aisystant address" ci "Правка"
mk gw https://github.com/aisystant/gateway-mcp.git
put src/a.ts 'const m = "Запрос открыт";'; t ok "text for users" ci "WP-1: text"
put src/a.ts '// запрос открыт'; t stop "Russian comment" ci; undo
put src/a.ts '// shown as «Запрос открыт»'; t ok "Russian quote in an English comment" ci
put src/a.ts '// запрос «открыт»'; t stop "Russian comment with a quote" ci; undo
put src/p.py '## Цель'; t ok "heading inside a prompt" ci; put src/p.py '# цель'; t stop "Russian comment in Python" ci; undo
put README.md 'Запрос'; t stop "Russian documentation" ci; undo
put src/b.ts 'const n = "Запрос";'; t stop "Russian message with allowed text" ci "Правка"; undo
mk dc https://github.com/aisystant/docs.git; put docs/ru/a.md привет; t ok "excepted folder" ci; put docs/en/a.md привет; t stop "folder next to it" ci
mk eco https://github.com/aisystant/DS-ecosystem-development.git; put a.md привет; t ok "excepted repository" ci; put a.md x; t stop "its message" ci "Правка"
mk st https://github.com/aisystant/method-library-stand.git; put a.md x; t stop "work number in method-library-stand" ci "Fix (WP-608)"; undo
mk ch https://github.com/aisystant/aist_bot.git; put docs/a.md привет; t ok "Russian documents of the bot" ci; put README.md привет; t stop "other document of the bot" ci; undo; mkdir "$R/.githooks"
printf '#!/bin/bash\nexit 1\n' > "$R/.githooks/pre-commit"; printf '#!/bin/bash\nread -r a b c d; [ "$c" != refs/heads/prod ]\n' > "$R/.githooks/pre-push"; chmod +x "$R/.githooks/"*
put a.txt x; t ok "own hooks folder is not run unless it was switched on" ci
git -C "$R" config aisystant.repoHooksPath .githooks; git -C "$R" config core.hooksPath "$H"
put a.txt y; t stop "own hook still stops the commit" ci; undo
git init -q --bare "$D/bare"; t ok "own push hook passes" git -C "$R" push "$D/bare" HEAD:refs/heads/pilot
t stop "own push hook still stops" git -C "$R" push "$D/bare" HEAD:refs/heads/prod
mk plain https://github.com/aisystant/x2.git; printf '#!/bin/bash\nexit 1\n' > "$R/.git/hooks/pre-commit"; chmod +x "$R/.git/hooks/pre-commit"; put a.txt x; t stop "hook in .git/hooks still works" ci
mk sp https://github.com/aisystant/x3.git; put a.md привет; t stop "short PATH" env PATH="$(dirname "$(command -v bash)")" "$(command -v git)" -C "$R" commit -m x

mk ml https://github.com/aisystant/method-library.git
put a.md x; t stop "message about the rule" ci "Add a Cyrillic check"; t ok "neutral message" ci "Add a text check"
put a.yml 'name: English only'; t stop "file about the rule" ci; undo
put a.md 'Translated from Russian into English.'; t ok "attribution of a translation" ci
mk gw2 https://github.com/aisystant/gateway-mcp.git; put a.ts '// Cyrillic letters are transliterated'; t ok "code that works with Russian text" ci "Fix slugs"
put CLAUDE.md 'All comments must be written in English.'; t stop "rule in a repository with Russian strings" ci; undo; put c.md 'The guide is written in English and Russian.'; t ok "languages of a guide" ci

# gh: a stand-in for the real one repeats its arguments and input.
# It also answers the questions of pr-check: changed files, the page of rules, the list of meetings.
mkdir "$D/bin" "$D/real"; ln -s "$H/gh" "$D/bin/gh"; export XDG_STATE_HOME="$D/state" FILES="$D/files" PAGE="$D/page" MEETINGS="$D/meetings"
files() { local f c=""; : > "$FILES"; for f in "$@"; do printf '%s["%s","%s",null]' "$c" "${f#-}" "$(case "$f" in (-*) echo removed ;; (*) echo modified ;; esac)" >> "$FILES"; c=,; done; printf '[%s]\n' "$(cat "$FILES")" > "$FILES"; }
files README.md; echo 'checked_against_meeting: 2026-12-27' > "$PAGE"; printf '2026-12-24 08.03.12 a\n2026-12-27 13.32.16 b\n' > "$MEETINGS"
printf '#!/bin/bash\ncase "$*" in\n  *"/compare/"*) echo "$2" > "$FILES.asked"; exec cat "$FILES" ;;\n  *"/contents/rules/AR.353"*) exec cat "$PAGE" ;;\n  *"/contents/transcripts"*) exec cat "$MEETINGS" ;;\nesac\necho SENT\nfor a in "$@"; do printf "<%%s>" "$a"; case "$a" in *=@/*) cat "${a#*=@}";; */*) [ ! -r "$a" ] || cat "$a";; esac; done\n[ -t 0 ] || cat\nexit "${GH_CODE:-0}"\n' > "$D/real/gh"; chmod +x "$D/real/gh"
g() { (cd "$R" && TMPDIR="$D/tmp" PATH="$D/bin:$D/real:$PATH" gh "$@" < "${IN:-/dev/null}"); }
sent() { t ok "$1" "${@:2}"; grep -q SENT "$D/out" || { echo "FAIL: $1: not sent"; fail=1; }; }
printf 'Описание\n' > "$D/ru"; printf '# Why\nText\n' > "$D/en"; printf '# Зачем\n' > "$D/head"
L=aisystant/method-library; O=TserenTserenov/x
sent "gh: English request" g pr create -R $L -t Fix -b Text; sent "gh: English file" g pr create -R $L -t Fix -F "$D/en"
t stop "gh: Russian title" g pr create -R $L -t Правка -b x
t stop "gh: Russian body" g pr create -R $L --title Fix --body "Описание"; t stop "gh: --title=" g pr edit 5 --repo=$L --title=Правка
t stop "gh: Russian file" g pr create -R $L -t Fix --body-file "$D/ru"; t stop "gh: Russian markdown heading" g pr create -R $L -t Fix -F "$D/head"
t stop "gh: work number" g pr create -R $L -t "Fix (WP-560)" -b x; t stop "gh: text about the rule" g pr create -R $L -t "Check that pull requests are written in English" -b x
sent "gh: work number in a branch and a file name" g pr create -R $L -H wp608-x -t Fix -F "$D/en"
t stop "gh: comment" g pr comment 5 -R $L -b Готово; t stop "gh: issue" g issue create -R $L -t Ошибка -b x; t stop "gh: closing comment" g pr close 5 -R $L -c Закрыто
t stop "gh: review" g pr review 5 -R $L -c -b Хорошо; t stop "gh: address of the request" g pr comment https://github.com/$L/pull/5 -b Готово
t stop "gh: repository of the folder" g pr create -t Правка -b x; t stop "gh: GH_REPO" env GH_REPO=$L bash -c "PATH='$D/bin:$D/real':\$PATH gh pr comment 5 -b Готово"
IN="$D/ru" t stop "gh: Russian standard input" g pr create -R $L -t Fix -F -
IN="$D/en" t ok "gh: English standard input" g pr create -R $L -t Fix -F -; grep -q '^Text' "$D/out" || { echo "FAIL: standard input lost"; fail=1; }
t stop "gh api: field" g api -X PATCH repos/$L/pulls/5 -f title=Правка; t stop "gh api: file field" g api repos/$L/issues -F body=@"$D/ru"; t stop "gh api: --input" g api repos/$L/issues --input "$D/ru"
sent "gh api: reading" g api "repos/$L/pulls" --jq '.[]|select(.title|test("Правка"))'; sent "gh api: GET with a field" g api -X GET repos/$L/issues -f q=Правка
sent "gh: search text" g pr list -R $L --search Правка; sent "gh: other repository" g pr create -R $O -t Правка -b WP-1; sent "gh: other command" g auth status
has() { grep -qF -- "$1" "$D/out" || { echo "FAIL: $2"; sed 's/^/    /' "$D/out"; fail=1; }; }
for r in $L $O; do
  sent "gh: words and lines in arguments ($r)" g pr create -R $r -t "two  words" -b $'a\nb' -l ""; has '<two  words><-b><a' "arguments changed"; has '<-l><>' "empty argument lost"
  sent "gh: text from a command ($r)" g pr create -R $r -t Fix --body-file <(echo from-command); has from-command "text from a command lost"
  IN="$D/en" t ok "gh: /dev/stdin ($r)" g pr comment 5 -R $r --body-file /dev/stdin; has Text "/dev/stdin lost"
  mkfifo "$D/pipe"; (echo from-pipe > "$D/pipe" &); sent "gh: named pipe ($r)" timeout 10 env PATH="$D/bin:$D/real:$PATH" gh api repos/$r/issues --input "$D/pipe"; has from-pipe "named pipe lost"; rm "$D/pipe"
  t ok "gh: exit code ($r)" bash -c "GH_CODE=3 PATH='$D/bin:$D/real':\$PATH gh pr comment 5 -R $r -b x; [ \$? = 3 ]"
done
mkdir "$D/copy"; cp "$H/gh" "$D/copy/gh"; t ok "gh: a copy in PATH" timeout 10 env PATH="$D/bin:$D/copy:$D/real:$PATH" gh pr view 5; has SENT "the copy hid the real gh"
sent "gh: without arguments" g
sent "gh: reading keeps its arguments" g pr list -R $L --search "two  words"; has "<two  words>" "arguments of a reading changed"
IN="$D/en" t ok "gh api: a field from standard input" g api repos/$L/issues -F body=@-; has Text "field from standard input lost"
t stop "gh: address inside a text" g pr comment 5 -R $L --body="Привет, см. github.com/cli/cli/issues/1"; t stop "gh: address inside a text, repository of the folder" g pr comment 5 --body="Привет github.com/a/b/c"
t stop "gh: text that looks like a flag" g pr comment 5 -R $L -b "-Fix Привет"; t stop "gh: text that is an address" g pr edit 5 -b https://github.com/cli/cli -t Правка
sent "gh: a value that looks like a command" g issue list -R $L --label new --search Правка
R="$D/own"; t stop "gh: address after a switch" g pr comment --edit-last https://github.com/$L/pull/5 -b Готово; R="$D/ml"
t stop "gh: --fill and a title" g pr create -R $L -f -t Правка; t stop "gh: glued flags" g pr create -R $L -dt Правка; t stop "gh: glued text" g issue close 5 -R $L -cЗакрыто
t stop "gh: capital letters" g pr create -R AISYSTANT/method-library -t Правка; t stop "gh: label" g label create Ошибка -R $L; t stop "gh: repository description" g repo edit $L -d Описание; t stop "gh: project" g project item-create 1 --owner aisystant --title Задача
t stop "gh api: placeholders" g api 'repos/{owner}/{repo}/issues' -f title=Правка; t stop "gh api: full address" g api https://api.github.com/repos/$L/issues -f title=Правка; t stop "gh api: organisation" g api orgs/aisystant/repos -f description=Описание
t stop "gh api: mutation" g api graphql -f query='mutation{x(title:"Правка")}'; sent "gh api: query" g api graphql -f query='{x(title:"Правка")}'
printf '{"title":"\\u041f\\u0440"}\n' > "$D/json"; t stop "gh api: escaped letters" g api repos/$L/issues --input "$D/json"
sent "gh: jq" g api -X PATCH repos/$L/pulls/5 -f state=closed --jq 'select(.title=="Правка")'; sent "gh: branch as an argument" g pr close wp608-x -R $L
t stop "gh: exit code of the real gh" env GH_CODE=3 bash -c "PATH='$D/bin:$D/real':\$PATH gh pr view 5 -R $L"

# Pull requests: who merges, the stand, cards apart from code, the page of rules.
W=aisystant/gateway-mcp; C_CARD=sources/pd/cards/X/METHOD.md; C=sources/programs/cards/personal-development/METHOD.md; U=https://example.org/run/1; TODAY=$(date +%F)
why() { grep -qF -- "$1" "$D/out" || { echo "FAIL: another reason, expected: $1"; sed 's/^/    /' "$D/out"; fail=1; }; }
new() { g pr create -R $L -t Fix -b "${1:-Text}" "${@:2}"; }
t stop "gh: merge in method-library" g pr merge 63 -R $L --squash; why "only the maintainer merges"
t stop "gh: merge by address" g pr merge https://github.com/$L/pull/63; t stop "gh: merge, flag first" g pr -R $L merge 63; t stop "gh: merge in the folder" g pr merge
t stop "gh: automatic merge" g pr merge 63 -R $L --auto; t stop "gh: merge, capital letters" g pr merge 63 -R Aisystant/Method-Library
t stop "gh api: merge" g api -X PUT repos/$L/pulls/63/merge; why "only the maintainer merges"
R="$D/own"; t stop "gh api: merge, glued method" g api -XPUT repos/$L/pulls/63/merge; t stop "gh api: merge, --method=" g api --method=PUT repos/$L/pulls/63/merge; t stop "gh api: merge after a switch" g api -i repos/$L/pulls/63/merge -X PUT
t stop "gh: merge after --repo=" g pr --repo=$L merge 63; t stop "gh: merge after a glued repository" g pr -R$L merge 63; R="$D/ml"
# The order and the spelling of flags do not matter; the folder belongs to another repository.
R="$D/own"; M="repos/$L/pulls/63/merge"; A=https://github.com/$L/pull/63
for a in "pr merge -s $A" "pr merge -d $A" "pr merge $A -s" "-R $L pr merge 63" "--repo=$L pr merge 63" "-R$L pr merge 63" "pr merge 63 -sR $L" "pr merge 63 -dR$L" "pr merge 63 --squash=true -R $L" "pr merge 63 --new-flag -R $L" "pr merge 63 -Z -R $L" "pr -R github.com/$L merge 63" \
  "api -iXPUT $M" "api -XPUT --verbose $M" "api -X put --slurp $M" "api $M -XPUT" "api -XPUT /$M" "api -XPUT https://api.github.com/$M" "api --input $D/en $M" "api -XPUT --new-flag $M" "-X PUT api $M"; do t stop "gh: $a" g $a; done
for a in "repos/aisystant/{repo}" "repos/{owner}/{repo}" "repos/:owner/:repo" "repos/{owner}/method-library"; do t stop "gh api: placeholders $a" env GH_REPO=$L bash -c "cd '$R'; PATH='$D/bin:$D/real':\$PATH gh api -XPUT '$a/pulls/63/merge'"; done
R="$D/gw"; t stop "gh api: the owner of the folder" g api -XPUT "repos/{owner}/method-library/pulls/63/merge"; sent "gh api: placeholders of another repository" g api -XPUT "repos/{owner}/{repo}/pulls/63/merge"; R="$D/own"
t stop "gh: a branch that looks like an address" g pr merge fix/pull/x -R $L
sed 's/command -v python3/command -v no-such-python/' "$H/gh" > "$D/nopython"; cp "$H/english-only.pl" "$H/exceptions" "$D/"; chmod +x "$D/nopython"
np() { (cd "$R" && TMPDIR="$D/tmp" PATH="$D/real:$PATH" "$D/nopython" "$@" < /dev/null); }
t stop "gh: no python3, method-library" np pr merge 63 -R $L; why "python3 is needed"; sent "gh: no python3, elsewhere" np pr merge 63 -R aisystant/gateway-mcp
t stop "gh api: merge with the word graphql" g api -XPUT $M -f "commit_message=Update graphql schema"
for a in "-R $L pr create" "pr create -dR $L" "pr create -dR$L" "pr new --draft=true -R $L" "pr create --fill=false -R $L" "pr create --new-flag -R $L"; do files "$C_CARD"; t stop "gh: $a, a card" g $a -H cards -t Fix -b x; why "at least 10 good"; grep -qx "repos/$L/compare/HEAD...cards" "$FILES.asked" || { echo "FAIL: another branch compared: $a"; fail=1; }; done; files README.md
t stop "gh: Russian comment, repository first" g -R $L pr comment 5 -b Готово
for a in "pr merge 63" "-R $O pr merge 63" "pr merge 63 -Z" "api -XPUT repos/$O/pulls/63/merge" "api $M" "pr view 63 -R $L" "pr merge --help -R $L" "pr list -R $L --search merge" "pr checks new -R $L"; do sent "gh passes: $a" g $a; done
sent "gh: a text about a merge" g pr comment 5 -R $O -b "gh pr merge 63 -R $L"; R="$D/ml"; t stop "gh: a request by the folder" g pr merge 63 -s
sent "gh: automatic merge is switched off" g pr merge 63 -R $L --disable-auto
t stop "gh api: merge mutation, full address" g api https://api.github.com/graphql -f query='mutation{mergePullRequest(input:{}){clientMutationId}}'; t stop "gh api: merge mutation" g api graphql -f query='mutation{mergePullRequest(input:{pullRequestId:"x"}){clientMutationId}}'
sent "gh api: other branch" g api -X PATCH repos/$L/git/refs/heads/feature -f sha=1; sent "gh api: edit of a request" g api -X PATCH repos/$L/pulls/5 -f title=Fix
t stop "gh api: creation" g api repos/$L/pulls -f title=Fix -f head=x -f base=master; why "gh pr create"; t stop "gh api: creation mutation" g api graphql -f query='mutation{createPullRequest(input:{}){clientMutationId}}'
sent "gh: merge elsewhere in the organisation" g pr merge 5 -R $W --squash; why "pilot's word"; sent "gh: merge outside the organisation" g pr merge 5 -R $O
t ok "gh: no reminder outside the organisation" bash -c "! grep -q 'AR.353' '$D/out'"; sent "gh: help of merge" g pr merge --help -R $L; sent "gh: comment is not a merge" g pr comment 5 -R $L -b "gh pr merge 5"
sent "gh: only code" new; why "do not ask the pilot"
files $C sources/programs/cards/personal-development-continuation/METHOD.md
t stop "gh: cards without a stand (request 63)" new; why "at least 10 good conversations of 12"
t stop "gh: stand 9 of 12" new "Stand: 9/12 $U"; t stop "gh: stand 10 of 13" new "Stand: 10/13 $U"; t stop "gh: stand 5 of 6" new "Stand: 5/6 $U"; t stop "gh: stand 12 of 10" new "Stand: 12/10 $U"; t stop "gh: stand without a link" new "Stand: 10/12"
t stop "gh: one stand of two failed" new "Stand: 10/12 $U"$'\n'"Stand: 3/12 $U"
sent "gh: stand 10 of 12" new "Why"$'\n'"- **Stand:** 10/12, record: $U"; printf 'Why\nStand: 20/24 %s\n' "$U" > "$D/en2"; sent "gh: stand in a file" g pr create -R $L -t Fix -F "$D/en2"
sent "gh: stand in a file after a glued flag" g pr create -R $L -t Fix -dF "$D/en2"
IN="$D/en2" t ok "gh: stand in standard input" g pr new -R $L -t Fix -F -; has "Stand: 20/24" "standard input lost after the check"
t stop "gh: waiver without a date" new "Stand waiver: the pilot decided"; t stop "gh: waiver with a wrong date" new "Stand waiver: 2026-13-40 six conversations"; t stop "gh: waiver from the future" new "Stand waiver: 2999-01-01 six conversations"; t stop "gh: old waiver" new "Stand waiver: 2020-01-01 six conversations"; t stop "gh: waiver without a reason" new "Stand waiver: $TODAY"$'\n\n'"## Why"; t stop "gh: stand on two lines" new "Stand:"$'\n'"10/12 $U"
sent "gh: waiver" new "Stand: 6/12 $U"$'\n'"Stand waiver: $TODAY six conversations, decided by the owner"; why "WITHOUT A FULL STAND"
files $C src/worker.ts; t stop "gh: cards and code" new "Stand: 12/12 $U"; why "separate requests"; files $C README.md sources/pd/source.json; sent "gh: cards with a description" new "Stand: 12/12 $U"
printf '[["notes/METHOD.md","renamed","%s"]]\n' "$C" > "$FILES"; t stop "gh: a renamed card is a card" g pr new -R $L -t Fix -b x; why "at least 10 good"
files -$C; sent "gh: removed card needs no stand" new; files sources/fpf/source.json src/worker.ts; sent "gh: sources without cards" new
files README.md; new Text -H wp608-x -B release > /dev/null 2>&1; t ok "gh: named branches are compared" grep -qx "repos/$L/compare/release...wp608-x" "$FILES.asked"
new Text -dHwp608-y > /dev/null 2>&1; t ok "gh: glued branch is compared" grep -qx "repos/$L/compare/HEAD...wp608-y" "$FILES.asked"; new > /dev/null 2>&1; t ok "gh: branch of the folder is compared" grep -qx "repos/$L/compare/HEAD...main" "$FILES.asked"
sent "gh: a flag of a newer gh" new Text --unheard-of; why "unknown flags"
sent "gh: names of meetings under an ASCII locale" env LC_ALL=en_US.US-ASCII bash -c "cd '$R'; echo '2026-12-20 Оперативка' >> '$MEETINGS'; PATH='$D/bin:$D/real':\$PATH gh pr create -R $L -t Fix -b x"
echo '[]' > "$FILES"; t stop "gh: no changes on GitHub" new; echo 'not json' > "$FILES"; t stop "gh: unreadable list of files" new; mv "$FILES" "$FILES.away"; t stop "gh: no list of files" new; why "Push the branch"
files $(seq 1 300); t stop "gh: too many files" new; why "split the request"; files README.md
echo '2026-12-29 09.00.00 c' >> "$MEETINGS"; t stop "gh: the page is older than the latest meeting" new; why "2026-12-29"; echo 'checked_against_meeting: 2026-12-29' > "$PAGE"; sent "gh: the page is up to date" new
mv "$PAGE" "$PAGE.away"; sent "gh: the page is unavailable" new; why "could not compare"; mv "$PAGE.away" "$PAGE"
t stop "gh: the language is still checked" g pr create -R $L -t Правка -b "Stand: 12/12 $U"; why "kept in English"
t ok "gh: exit code after the check" bash -c "cd '$R'; GH_CODE=3 PATH='$D/bin:$D/real':\$PATH gh pr create -R $L -t Fix -b x; [ \$? = 3 ]"
t ok "gh: decisions are logged" "$(command -v python3)" -I -c 'import json,sys; r=[json.loads(l) for l in open(sys.argv[1])]; a={(x["action"],x["result"].split(":")[0]) for x in r}; assert {("merge","stopped"),("merge","allowed"),("create","stopped"),("create","allowed"),("create-api","stopped")} <= a, a' "$D/state/aisystant-gh/pr-check.log"
XDG_STATE_HOME=/dev/null sent "gh: a log that cannot be written" new; why "log is not written"

t ok "gh: temporary files are removed" test -z "$(ls -A "$D/tmp")"

# The installer, in an empty home folder with two repositories.
mkdir -p "$D/home/IWE"; printf '[user]\n\tname = t\n\temail = t@example.org\n' > "$D/home/.gitconfig"
mk home/IWE/a https://github.com/aisystant/a.git; A=$R; mkdir "$A/.githooks"; printf '#!/bin/bash\n[ ! -e "$(git rev-parse --show-toplevel)/block" ]\n' > "$A/.githooks/pre-commit"; chmod +x "$A/.githooks/pre-commit"
git -C "$A" config core.hooksPath .githooks; mk home/IWE/b https://github.com/aisystant/b.git; B=$R
atHome() { env -u GIT_CONFIG_GLOBAL HOME="$D/home" PATH="$D/home/.local/bin:$D/real:$PATH" "$@"; }
t ok "installer" atHome bash "$H/install.sh"; t ok "installer again" atHome bash "$H/install.sh"
for R in "$A" "$B"; do t stop "installed: Russian message" atHome git -C "$R" commit --allow-empty -m Правка; t ok "installed: English message" atHome git -C "$R" commit --allow-empty -m Change; done
touch "$A/block"; t stop "installed: own hook still runs after the second start" atHome git -C "$A" commit --allow-empty -m Change
t stop "gh installed" atHome gh pr create -R aisystant/a -t Правка -b x
t stop "gh installed: merge" atHome gh pr merge 5 -R $L; why "only the maintainer merges"
echo 'x strings' >> "$D/home/.config/git/aisystant-hooks/exceptions"; mkdir "$D/common"; printf '#!/bin/bash\n[ ! -e "$(git rev-parse --show-toplevel)/block" ]\n' > "$D/common/pre-commit"; chmod +x "$D/common/pre-commit"
cp "$D/home/.gitconfig" "$D/saved"; atHome git config --global core.hooksPath "$D/common"; t stop "installer reports common hooks that win" atHome bash "$H/install.sh"
{ printf '[core]\n\thooksPath = %s\n' "$D/common"; cat "$D/saved"; } > "$D/home/.gitconfig"; ln -s "$H/install.sh" "$D/link.sh"; t ok "installer through a link, with common hooks and no folder" atHome bash "$D/link.sh" "$D/absent"
t ok "own exceptions are kept" grep -q '^x strings' "$D/home/.config/git/aisystant-hooks/exceptions"
# The hint about the text (scripts/commit-text) goes through dispatch where git does not run hooks from its settings.
if [ -d "$H/../commit-text" ]; then
hints() { t ok "$1" test "$(grep -c 'Подсказка о тексте' "$D/hint.txt")" = "$2"; }
mk hint https://github.com/aisystant/x.git; mkdir -p "$D/iwe/scripts"; cp -R "$H/../commit-text" "$D/iwe/scripts/"; export IWE_ROOT="$D/iwe"
seq 20 > "$R/a.md"; raw add a.md; ci WP-1 > "$D/hint.txt" 2>&1; hints "hint through dispatch, once" 1; t ok "hint does not stop the commit" test "$(raw log -1 --format=%s)" = WP-1
seq 20 > "$R/b.md"; raw add b.md; t stop "Russian message is stopped with the hint on" ci Правка
git config --global hook.commit-text.command true; git config --global hook.commit-text.event commit-msg
if git hook list commit-msg 2>/dev/null | grep -x commit-text > /dev/null; then ci WP-2 > "$D/hint.txt" 2>&1; hints "no second hint when git runs it itself" 0; else echo "skipped: this git does not run hooks from its settings"; fi
git config --global --remove-section hook.commit-text; echo '{}' > "$IWE_ROOT/scripts/commit-text/settings.json"; seq 20 > "$R/c.md"; raw add c.md; t ok "broken settings of the hint do not stop the commit" ci WP-3
export IWE_ROOT="$D/no-iwe"
else echo "skipped: the hint, its program is not next to this folder"; fi
touch "$B/block"; t stop "common hooks still run" atHome git -C "$B" commit --allow-empty -m Change; rm "$B/block"; t stop "and ours run with them" atHome git -C "$B" commit --allow-empty -m Правка; t ok "English passes both" atHome git -C "$B" commit --allow-empty -m Change
t ok "one include for each address" test "$(grep -c includeIf "$D/home/.gitconfig")" = 6
echo "$n tests, failed: $fail"; exit $fail
