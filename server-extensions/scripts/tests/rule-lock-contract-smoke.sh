#!/bin/bash
# rule-lock-contract-smoke.sh -- WP-7 F294: lock contract v1 between the rules-pack
# generator and the rule engine. A rule has a lock (executable) only when its hook is
# "<file>::<function>"; rules without one stay in the registry as unsupported/unknown
# and the engine never executes them. Covers the derivation table, malformed input,
# external references, the legacy registry (no `lock` key), and the engine filter.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
GEN="$ROOT/.claude/scripts/generate-rules-registry.py"
ENGINE="$ROOT/.claude/hooks/rule-engine.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
H="$TMP/home"
PACK="$H/IWE/PACK-agent-rules/rules"
REG="$H/IWE/.claude/rules-registry.yaml"

fail() { echo "FAIL: $*" >&2; exit 1; }
# HOME is swapped for the generator, which hides per-user site-packages (where PyYAML
# often lives); keep them importable.
USER_SITE=$(python3 -c 'import site; print(site.getusersitepackages())')
export PYTHONPATH="$USER_SITE${PYTHONPATH:+:$PYTHONPATH}"
HOME="$H" python3 -c 'import yaml' 2>/dev/null || fail "PyYAML is not importable: the test cannot reach the code under test"
# The synthetic pack is a plain folder, so the rules are read from its files (section 9 covers the default).
gen() { HOME="$H" python3 "$GEN" --rules-ref WORKTREE "$@" >"$TMP/out" 2>"$TMP/err"; }
reset_pack() { rm -rf "$H/IWE"; mkdir -p "$PACK" "$H/IWE/.claude"; }
# An old rule is told by its file name, so a bare old number gets the name it had in the pack.
python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import check_rule_agents as c; print("\n".join(c.OLD_RULES))' \
    "$(dirname "$GEN")" > "$TMP/old-rules" || fail "the list of old rules is not importable"
rule_file() {  # AR.001 -> AR.001-wp-gate.md; a new number and a full name stay as they are
    local old
    old=$(grep "^$1-" "$TMP/old-rules")
    printf '%s.md' "${old:-$1}"
}
# rule ID TYPE PRIORITY [extra frontmatter lines...]: a valid rule plus the extras.
# ID may be a full file name, AR.001-other: another rule under an old number.
rule() {
    local file id="${1%%-*}" type="$2" prio="$3"
    file=$(rule_file "$1"); shift 3
    {
        printf -- '---\nid: %s\nname: rule %s\ntype: %s\npriority: %s\nstatus: active\n' "$id" "$id" "$type" "$prio"
        printf 'triggers: [evt]\ntests: {positive: [violation], negative: [compliant]}\n'
        for line in "$@"; do printf '%s\n' "$line"; done
        printf -- '---\nbody\n'
    } > "$PACK/$file"
}
reg_field() { python3 -c 'import sys,yaml; r=yaml.safe_load(open(sys.argv[1])); x=[q for q in r["rules"] if q["id"]==sys.argv[2]][0]; print(x.get(sys.argv[3]))' "$REG" "$1" "$2"; }

# 1. Derivation table -------------------------------------------------------------
reset_pack
rule AR.001 structural 1 'hook: rule-engine.sh::check_wp_gate'
rule AR.002 behavioural 6 'enforcement: [{mechanism: null, class: unsupported}]'
rule AR.003 behavioural 7
rule AR.004 behavioural 8 'enforcement: [{mechanism: null, class: unsupported}, {mechanism: x.sh, class: unknown}]'
rule AR.005 behavioural 9 'hook: "ArchGate review, не вшит, E3"'
rule AR.006 behavioural 10 'hook: null'
rule AR.007 behavioural 10 'enforcement: []'
rule AR.008 behavioural 10 'hook: code-style-hook.sh'
gen; rc=$?
[ "$rc" -eq 0 ] || fail "derivation: rc=$rc $(cat "$TMP/err")"
for pair in AR.001:executable AR.002:unsupported AR.003:unknown AR.004:unknown AR.005:unknown AR.006:unknown AR.007:unknown AR.008:unknown; do
    got=$(reg_field "${pair%%:*}" lock)
    [ "$got" = "${pair##*:}" ] || fail "derivation: ${pair%%:*} lock=$got, expected ${pair##*:}"
done
[ "$(reg_field AR.001 hook)" = "rule-engine.sh::check_wp_gate" ] || fail "derivation: binding lost"
[ "$(reg_field AR.002 hook)" = "None" ] || fail "derivation: hook of unbound rule must be null"
[ "$(reg_field AR.005 hook)" = "None" ] || fail "prose hook: must not stay in the hook field"
[ "$(reg_field AR.005 hook_note)" = "ArchGate review, не вшит, E3" ] || fail "prose hook: text must move to hook_note"
[ "$(reg_field AR.008 hook_note)" = "code-style-hook.sh" ] || fail "bare script name is a note, not a binding"
grep -q "^schema_version: '1.2'$" "$REG" || fail "schema_version must be 1.2"
grep -q 'lock: executable 1, unsupported 1, unknown 6' "$TMP/out" || fail "lock counts line wrong: $(cat "$TMP/out")"
# Order: priority ascending, rules without a lock are in the list too.
order=$(python3 -c 'import yaml,sys; print(" ".join(r["id"] for r in yaml.safe_load(open(sys.argv[1]))["rules"]))' "$REG")
[ "$order" = "AR.001 AR.002 AR.003 AR.004 AR.005 AR.006 AR.007 AR.008" ] || fail "order changed: $order"
gen --validate; [ "$?" -eq 0 ] || fail "strict validate must pass for rules without a lock"

# 2. Malformed input is an error, never "unknown" --------------------------------
expect_invalid() {  # description, then the extra lines of the single rule
    local what="$1"; shift
    reset_pack; rule AR.001 structural 1 "$@"
    gen --validate; rc=$?
    [ "$rc" -eq 2 ] || fail "$what: expected exit 2, got $rc"
    gen || fail "$what: generate mode must still succeed"
    grep -q 'rule_count: 0' "$REG" || fail "$what: broken rule must be skipped in generate mode"
}
expect_invalid "empty hook" 'hook: ""'
expect_invalid "blank hook" 'hook: "   "'
expect_invalid "hook of wrong type" 'hook: 123'
expect_invalid "enforcement not a list" 'enforcement: unsupported'
expect_invalid "enforcement entry not a mapping" 'enforcement: [unsupported]'
expect_invalid "unknown enforcement class" 'enforcement: [{mechanism: null, class: maybe}]'
expect_invalid "lock written in the rule file" 'lock: executable'
expect_invalid "enforcement class of the wrong type" 'enforcement: [{mechanism: null, class: []}]'
expect_invalid "enforcement entry without class" 'enforcement: [{mechanism: null}]'

# 3. References between rules ------------------------------------------------------
reset_pack
rule AR.001 structural 1 'related: {depends_on: [DP.M.020]}'
gen --validate; rc=$?
[ "$rc" -eq 0 ] || fail "external reference: rc=$rc $(cat "$TMP/err")"
grep -q 'external references to other packs.*: 1' "$TMP/err" || fail "external reference must be counted on stderr"
grep -q 'AR.001: depends_on -> DP.M.020' "$TMP/err" || fail "external reference must be listed on stderr"
if grep -q 'DP.M.020' "$TMP/out"; then fail "external reference must not go to stdout"; fi
reset_pack; rule AR.001 structural 1 'related: {depends_on: [AR.999]}'
gen --validate; [ "$?" -eq 2 ] || fail "dangling AR id must stay an error"
reset_pack; rule AR.001 structural 1 'related: {depends_on: ["DP.M.020\n"]}'
gen --validate; [ "$?" -eq 2 ] || fail "external id with a trailing newline must be an error"
reset_pack; rule AR.001 structural 1 'related: {depends_on: [DP.M.02O]}'
gen --validate; [ "$?" -eq 2 ] || fail "typo in an external id must be an error"

# 4. Engine: only executable rules run ---------------------------------------------
JOURNAL="$TMP/journal"; mkdir -p "$JOURNAL"
engine() {  # registry-file event context-json
    RULE_REGISTRY="$1" RULE_EVENT="$2" RULE_CONTEXT="$3" RULE_JOURNAL_DIR="$JOURNAL" \
        bash "$ENGINE" dispatch >"$TMP/eout" 2>"$TMP/eerr"
}
cat > "$TMP/engine-registry.yaml" <<'YAML'
schema_version: '1.1'
rule_count: 8
rules:
- {id: AR.T0, type: structural, priority: 0, status: active, triggers: [evt1], hook: null, lock: unsupported}
- {id: AR.T1, type: structural, priority: 1, status: active, triggers: [evt1], hook: 'rule-engine.sh::check_wp_gate', lock: executable}
- {id: AR.T2, type: structural, priority: 2, status: active, triggers: [evt1], hook: null, hook_note: 'not wired', lock: unknown}
- {id: AR.T3, type: structural, priority: 1, status: active, triggers: [evt2], hook: 'rule-engine.sh::check_wp_gate'}
- {id: AR.T4, type: structural, priority: 1, status: active, triggers: [evt3], hook: 'not wired, E3'}
- {id: AR.T5, type: structural, priority: 1, status: active, triggers: [evt4], hook: 'rule-engine.sh::check_function_that_does_not_exist', lock: executable}
- {id: AR.T6, type: structural, priority: 1, status: active, triggers: [evt5], hook: null, lock: executable}
- {id: AR.T7, type: structural, priority: 1, status: active, triggers: [evt6], hook: 'rule-engine.sh::check_wp_gate ', lock: executable}
YAML
engine "$TMP/engine-registry.yaml" evt1 '{"user_consent": false}'
grep -q '"verdict":"block"' "$TMP/eout" && grep -q '"rule_id":"AR.T1"' "$TMP/eout" || fail "engine: executable rule must run: $(cat "$TMP/eout")"
if grep -q 'AR.T0\|AR.T2' "$TMP/eout"; then fail "engine: rules without a lock must not appear among applied rules: $(cat "$TMP/eout")"; fi
engine "$TMP/engine-registry.yaml" evt1 '{"user_consent": true}'
grep -q '"verdict":"ok"' "$TMP/eout" || fail "engine: consent given must pass: $(cat "$TMP/eout")"
engine "$TMP/engine-registry.yaml" evt2 '{"user_consent": false}'
grep -q '"rule_id":"AR.T3"' "$TMP/eout" && grep -q '"verdict":"block"' "$TMP/eout" || fail "engine: legacy record with a valid binding must run: $(cat "$TMP/eout")"
engine "$TMP/engine-registry.yaml" evt3 '{}'
grep -q '"verdict":"ok"' "$TMP/eout" && grep -q 'no rules match' "$TMP/eout" || fail "engine: legacy record with prose hook must be skipped: $(cat "$TMP/eout")"
engine "$TMP/engine-registry.yaml" evt4 '{}'
grep -q '"verdict":"ok"' "$TMP/eout" || fail "engine: unresolvable function must not change the verdict: $(cat "$TMP/eout")"
grep -q 'not implemented' "$JOURNAL"/*.jsonl || fail "engine: unresolvable function must be journaled"
engine "$TMP/engine-registry.yaml" evt5 '{}'
grep -q '"verdict":"block"' "$TMP/eout" || fail "engine: executable without a binding must fail loudly: $(cat "$TMP/eout")"
grep -q 'executable but has no valid hook binding' "$TMP/eerr" || fail "engine: contract error must name the rule on stderr"
engine "$TMP/engine-registry.yaml" evt6 '{}'
grep -q '"verdict":"block"' "$TMP/eout" || fail "engine: hook padded with spaces is not a binding, must fail loudly: $(cat "$TMP/eout")"
sed -i.bak "s/lock: unknown/lock: bogus/" "$TMP/engine-registry.yaml"
engine "$TMP/engine-registry.yaml" evt1 '{"user_consent": true}'
grep -q '"verdict":"block"' "$TMP/eout" || fail "engine: unknown lock value must fail loudly: $(cat "$TMP/eout")"
grep -q "unknown lock value 'bogus'" "$TMP/eerr" || fail "engine: unknown lock value must be named on stderr"

# 5. Agents block (WP-592 F12): a status per agent, a left-out agent is `unknown` -------
agent_field() {  # rule agent key
    python3 -c 'import sys,yaml; r=yaml.safe_load(open(sys.argv[1])); x=[q for q in r["rules"] if q["id"]==sys.argv[2]][0]; print(x["agents"][sys.argv[3]].get(sys.argv[4]))' "$REG" "$1" "$2" "$3"
}
reset_pack
rule AR.001 structural 1 'agents: {claude: {status: enforced, via: wp-gate-check.sh}, codex: {status: partial, via: session-open-gate.sh, note: opens session only}, kimi: {status: not_needed, reason: no such client feature}}'
rule AR.002 behavioural 6 'agents: {claude: {status: not_enforced}}'
rule AR.003 behavioural 7
gen; rc=$?
[ "$rc" -eq 0 ] || fail "agents: rc=$rc $(cat "$TMP/err")"
[ "$(agent_field AR.001 claude status)" = "enforced" ] || fail "agents: stated status lost"
[ "$(agent_field AR.001 claude via)" = "wp-gate-check.sh" ] || fail "agents: via lost"
[ "$(agent_field AR.001 codex note)" = "opens session only" ] || fail "agents: note lost"
[ "$(agent_field AR.001 kimi reason)" = "no such client feature" ] || fail "agents: reason lost"
[ "$(agent_field AR.002 codex status)" = "unknown" ] || fail "agents: left-out agent must be unknown"
[ "$(agent_field AR.003 kimi status)" = "unknown" ] || fail "agents: rule without the block must give unknown for every agent"
[ "$(agent_field AR.002 claude via)" = "None" ] || fail "agents: absent via must not be invented"
grep -q 'claude: enforced 1, partial 0, not_enforced 1, not_needed 0, unknown 1' "$TMP/out" || fail "agents: claude counts line wrong: $(cat "$TMP/out")"
grep -q 'kimi: enforced 0, partial 0, not_enforced 0, not_needed 1, unknown 2' "$TMP/out" || fail "agents: kimi counts line wrong: $(cat "$TMP/out")"
gen --validate; [ "$?" -eq 0 ] || fail "agents: strict validate must pass for a well-formed block"
# A broken agents block fails strict validation, but generate mode keeps the rule and
# its lock (dropping it would switch off its check) and resets every agent to unknown.
expect_agents_invalid() {  # description, then the agents line
    local what="$1"; shift
    reset_pack; rule AR.001 structural 1 'hook: rule-engine.sh::check_wp_gate' "$@"
    gen --validate; rc=$?
    [ "$rc" -eq 2 ] || fail "$what: expected exit 2, got $rc"
    gen || fail "$what: generate mode must still succeed"
    grep -q 'rule_count: 1' "$REG" || fail "$what: rule must stay in the registry"
    [ "$(reg_field AR.001 lock)" = "executable" ] || fail "$what: lock must survive a broken agents block"
    for agent in claude codex kimi; do
        [ "$(agent_field AR.001 "$agent" status)" = "unknown" ] || fail "$what: $agent must be reset to unknown"
    done
    grep -q '(agents reset) AR.001-wp-gate.md: agents' "$TMP/err" || fail "$what: reset must be reported on stderr: $(cat "$TMP/err")"
}
expect_agents_invalid "agents not a mapping" 'agents: [claude]'
expect_agents_invalid "unknown agent name" 'agents: {hermes: {status: enforced}}'
expect_agents_invalid "agent entry not a mapping" 'agents: {claude: enforced}'
expect_agents_invalid "agent entry null" 'agents: {claude: null}'
expect_agents_invalid "unknown agent status" 'agents: {claude: {status: maybe}}'
expect_agents_invalid "boolean status" 'agents: {claude: {status: true}}'
expect_agents_invalid "unknown written explicitly" 'agents: {claude: {status: unknown}}'
expect_agents_invalid "not_needed without reason" 'agents: {kimi: {status: not_needed}}'
expect_agents_invalid "not_needed with blank reason" 'agents: {kimi: {status: not_needed, reason: "   "}}'
expect_agents_invalid "empty via" 'agents: {claude: {status: enforced, via: ""}}'
expect_agents_invalid "unknown key in agent entry" 'agents: {claude: {status: enforced, by: x}}'

# A new rule (file name not in the pack on 2026-12-13, or `created` from 2026-12-14) without proper marks
# for every agent stops both modes before the registry is written (WP-592 F13): the previous
# registry and its locks stay. Old, undated and garbage-dated rules are not checked.
FULL='claude: {status: enforced, via: x.sh}, codex: {status: not_enforced, reason: no hook}, kimi: {status: not_needed, reason: no hooks}'
expect_new_rule_refused() {  # description, expected stderr text, rule id, frontmatter lines
    local what="$1" expected="$2" id="$3"; shift 3
    reset_pack
    rule AR.001 structural 1 'hook: rule-engine.sh::check_wp_gate'
    gen; [ "$?" -eq 0 ] || fail "$what: the base registry must build: $(cat "$TMP/err")"
    cp "$REG" "$TMP/before.yaml"
    rule "$id" behavioural 6 "$@"
    for mode in generate --validate; do
        if [ "$mode" = generate ]; then gen; else gen --validate; fi
        rc=$?
        [ "$rc" -eq 2 ] || fail "$what ($mode): must refuse with 2, got $rc"
        grep -qF -- "(refused) $(rule_file "$id"): $expected" "$TMP/err" || fail "$what ($mode): reason not printed: $(cat "$TMP/err")"
        cmp -s "$REG" "$TMP/before.yaml" || fail "$what ($mode): the previous registry must stay untouched"
    done
}
expect_new_rule_refused "new by number" 'new rule, agents not stated: claude, codex, kimi' AR.345
expect_new_rule_refused "new by date" 'new rule, agents not stated: claude, codex, kimi' AR.010 'created: 2026-12-14'
expect_new_rule_refused "new by quoted date" 'new rule, agents not stated: claude, codex, kimi' AR.011 'created: "2026-12-20"'
expect_new_rule_refused "free old number" 'new rule, agents not stated: claude, codex, kimi' AR.015
expect_new_rule_refused "other rule under an old number" 'new rule, agents not stated: claude, codex, kimi' AR.010-other
expect_new_rule_refused "same with an old date" 'new rule, agents not stated' AR.010-other 'created: 2026-05-01'
expect_new_rule_refused "number as a date" 'new rule, agents not stated' AR.012 'created: 20261214'
expect_new_rule_refused "id differs from the name" "id 'AR.101' differs from the file name" AR.348 'id: AR.101'
expect_new_rule_refused "unreadable" 'new rule, its frontmatter cannot be read' AR.348 'agents: [claude'
expect_new_rule_refused "empty block" 'new rule, agents not stated: claude, codex, kimi' AR.346 'agents: {}'
expect_new_rule_refused "only claude" 'new rule, agents not stated: codex, kimi' AR.347 'agents: {claude: {status: enforced, via: x.sh}}'
for left_out in claude codex kimi; do
    marks=$(python3 -c 'import re,sys; print(re.sub(sys.argv[2] + r": \{[^}]*\}(, )?", "", sys.argv[1]).rstrip(", "))' "$FULL" "$left_out")
    expect_new_rule_refused "without $left_out" "new rule, agents not stated: $left_out" AR.347 "agents: {$marks}"
done
expect_new_rule_refused "enforced without via" "new rule, agents.claude: enforced requires 'via'" AR.348 "agents: {${FULL/, via: x.sh/}}"
expect_new_rule_refused "not_enforced without reason" "new rule, agents.codex: not_enforced requires 'reason'" AR.348 "agents: {${FULL/, reason: no hook\}/\}}}"
expect_new_rule_refused "broken block" 'agents must be a mapping' AR.349 'agents: [claude]'
expect_new_rule_refused "also invalid otherwise" 'new rule, agents not stated' AR.350 'tests: []'
reset_pack
rule AR.012 behavioural 6 'created: 2026-12-13'
rule AR.013 behavioural 6
rule AR.014 behavioural 6 'created: TBD'
rule AR.011 behavioural 6 'created: 20261213'
rule AR.348 behavioural 6 "agents: {$FULL}"
gen; [ "$?" -eq 0 ] || fail "old and marked rules must build: $(cat "$TMP/err")"
grep -q 'rule_count: 5' "$REG" || fail "old and marked rules must all be in the registry"
gen --validate; [ "$?" -eq 0 ] || fail "old and marked rules must pass strict validation: $(cat "$TMP/err")"

# 9. A write from the shared pack reads origin/main, not the files on disk (WP-592 F15) ---
bare() { HOME="$H" python3 "$GEN" "$@" >"$TMP/out" 2>"$TMP/err"; }
pack_git() { git -C "$H/IWE/PACK-agent-rules" -c user.name=t -c user.email=t@t "$@" >/dev/null; }
ids() { python3 -c 'import yaml,sys; print(" ".join(r["id"] for r in yaml.safe_load(open(sys.argv[1]))["rules"]))' "$REG"; }
reset_pack
rule AR.001 structural 1
bare; rc=$?
[ "$rc" -eq 1 ] && grep -q 'rules-ref WORKTREE' "$TMP/err" || fail "no origin/main: rc=$rc, expected a refusal that names the way out"
[ ! -e "$REG" ] || fail "no origin/main: the list was written from the files"
pack_git init -q -b main; pack_git add rules; pack_git commit -q -m one
pack_git update-ref refs/remotes/origin/main HEAD
rule AR.002 behavioural 6
bare; [ "$?" -eq 0 ] || fail "default write: $(cat "$TMP/err")"
[ "$(ids)" = "AR.001" ] || fail "default write must read origin/main, got: $(ids)"
grep -q 'from refs/remotes/origin/main [0-9a-f]\{10\}' "$TMP/out" || fail "default write must name the commit: $(cat "$TMP/out")"
gen; [ "$?" -eq 0 ] || fail "WORKTREE write: $(cat "$TMP/err")"
[ "$(ids)" = "AR.001 AR.002" ] || fail "WORKTREE must read the files, got: $(ids)"
# The shared pack under another spelling is still the shared pack.
ln -s "$H/IWE/PACK-agent-rules" "$TMP/pack-link"
for spelling in "$H/IWE/.claude/../PACK-agent-rules" "$TMP/pack-link"; do
    bare --pack "$spelling"; [ "$?" -eq 0 ] || fail "$spelling: $(cat "$TMP/err")"
    [ "$(ids)" = "AR.001" ] || fail "$spelling must read origin/main, got: $(ids)"
done
bare --check; [ "$?" -eq 4 ] || fail "--check without a ref must still compare with the files of the pack"
printf -- '---\nid: AR.003\n---\nbody\n' > "$PACK/AR.003.md"
bare --validate; [ "$?" -eq 2 ] || fail "--validate must still read the files of the shared pack"
rm "$PACK/AR.003.md"
cp -R "$H/IWE/PACK-agent-rules" "$TMP/other-pack"
bare --pack "$TMP/other-pack"; [ "$?" -eq 0 ] || fail "another --pack: $(cat "$TMP/err")"
[ "$(ids)" = "AR.001 AR.002" ] || fail "another --pack must read its files, got: $(ids)"

echo "PASS: rule lock contract (generator + engine)"
