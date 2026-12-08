#!/usr/bin/env bash
# WP-484 F323 (inbox I-27): on 19.11 one general pilot phrase released 15 marks of several
# agents through `close --pilot-release`, four of them live sessions. A pilot word now
# releases by itself only what the guard proves on its own: a mark of this very conversation
# or one whose owner is proven dead. A live or unprovable foreign mark is refused with code 3
# and a one-time code bound to that mark; it is released only when the pilot typed
# "снять <slug> <code>" in the calling conversation, read from that conversation's
# pilot-witness log (as for `heal`), never from a CLI argument. Every outcome is written to
# pilot-release-audit.jsonl.

set -euo pipefail
# The pilot close word of peer sessions is covered by test_pilot_close_word.py.
export IWE_PEER_CLOSE_WORD_ENFORCE=0

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
GUARD="${SESSION_GUARD_UNDER_TEST:-$ROOT_DIR/scripts/session-guard.sh}"
TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/session-guard-pilot-release-owner.XXXXXX")
TEST_ROOT=$(cd "$TEST_ROOT" && pwd -P)
LIVE_PID=""
trap '[ -z "$LIVE_PID" ] || kill "$LIVE_PID" 2>/dev/null || true; rm -rf "$TEST_ROOT"' EXIT

REPO="$TEST_ROOT/DS-strategy"
ORIGIN="$TEST_ROOT/origin.git"
mkdir -p "$REPO/sessions" "$REPO/inbox/agent/tasks" "$REPO/scripts"
git init --bare -q "$ORIGIN"
git -C "$REPO" init -q
git -C "$REPO" config user.email test@example.com
git -C "$REPO" config user.name "Test"
git -C "$REPO" remote add origin "$ORIGIN"
printf '#!/usr/bin/env python3\nprint("{}")\n' > "$REPO/scripts/process-runner.py"
chmod +x "$REPO/scripts/process-runner.py"
git -C "$REPO" add scripts/process-runner.py
git -C "$REPO" commit -qm init
git -C "$REPO" push -q origin HEAD:main

export IWE_ROOT="$TEST_ROOT" IWE_GOVERNANCE_REPO="DS-strategy" IWE_AGENT="fixture" IWE_FROZEN_CANONICAL_PATH=""
unset CLAUDE_PID OWNER_PID CODEX_THREAD_ID
SESSIONS="$TEST_ROOT/.iwe-runtime/sessions"
AUDIT="$TEST_ROOT/.iwe-runtime/pilot-release-audit.jsonl"
CHALLENGES="$TEST_ROOT/.iwe-runtime/pilot-release-challenges"
WITNESS_DIR="$TEST_ROOT/.iwe-runtime/pilot-witness"
WORD="разберись со всеми семафорами"

PASS=0
FAIL=0
check() {  # <name> <got> <expected>
  if [ "$2" = "$3" ]; then
    PASS=$((PASS + 1)); echo "  ok: $1"
  else
    FAIL=$((FAIL + 1)); echo "  ПРОВАЛ: $1 (ожидал '$3', получил '$2')"
  fi
}

write_orz() {
  mkdir -p "$(dirname "$1")"
  printf -- '---\ndate: 2026-11-20\ntype: work\nwp: WP-484\nduration_h: 0.1\nartifacts: []\nagent: fixture\n---\n\n# Fixture\n\n## Главный инсайт\nf\n\n## Контекст\nf\n\n## Достигнуто\nf\n\n## Ключевые решения\nf\n' > "$1"
}

# A line of the pilot-witness log of one conversation, as the Claude hook writes it.
write_witness() {  # <conversation> <epoch offset seconds> <text>; WITNESS_TS=<ts> pins the stamp
  mkdir -p "$WITNESS_DIR"
  python3 - "$WITNESS_DIR/$1.jsonl" "$2" "$3" "${WITNESS_TS:-}" <<'PY'
import datetime as dt
import json
import sys

path, offset, text, pinned = sys.argv[1:]
stamp = pinned or (dt.datetime.now(dt.timezone.utc) + dt.timedelta(seconds=int(offset))).strftime("%Y-%m-%dT%H:%M:%SZ")
with open(path, "a", encoding="utf-8") as stream:
    stream.write(json.dumps({"ts": stamp, "session_id": "x", "text": text}, ensure_ascii=False) + "\n")
PY
}

sem_of() { grep -l "^slug: $1\$" "$SESSIONS"/fixture-*.open 2>/dev/null || true; }

# open_sem <conversation> <slug> [extra open args...]: opens and publishes the ORZ file, so that
# delivery never decides these closes, only the owner check does.
open_sem() {
  local conversation="$1" slug="$2" semaphore orz
  shift 2
  CLAUDE_CODE_SESSION_ID="$conversation" bash "$GUARD" open --wp WP-484 --task "fixture $slug" \
    --slug "$slug" --agent fixture "$@" >/dev/null 2>&1
  semaphore=$(sem_of "$slug")
  orz=$(grep '^orz_file: ' "$semaphore" | cut -d' ' -f2-)
  write_orz "$REPO/sessions/$orz"
  git -C "$REPO" add "sessions/$orz"
  git -C "$REPO" commit -qm "orz $slug"
  git -C "$REPO" push -q origin HEAD:main
}

CLOSE_ERR="$TEST_ROOT/close.err"
close_sem() {  # <conversation> <slug> [extra close args...]; prints the exit code
  local conversation="$1" slug="$2" rc=0
  shift 2
  CLAUDE_CODE_SESSION_ID="$conversation" bash "$GUARD" close --wp WP-484 --slug "$slug" \
    --agent fixture "$@" >/dev/null 2>"$CLOSE_ERR" || rc=$?
  echo "$rc"
}

state_of() { [ -n "$(sem_of "$1")" ] && echo open || echo closed; }
last_owner() { tail -1 "$AUDIT" | python3 -c 'import json,sys; r=json.loads(sys.stdin.read()); print(r.get("owner",""), r.get("applied", True))'; }
last_caller() { tail -1 "$AUDIT" | python3 -c 'import json,sys; r=json.loads(sys.stdin.read()); print(r.get("caller_conversation", ""), r.get("caller_kind", "-"))'; }
code_in_refusal() { sed -n 's/^снять [^ ]* \([0-9]\{6\}\)$/\1/p' "$CLOSE_ERR" | head -1; }
seen() { grep -q -- "$1" "$CLOSE_ERR" && echo yes || echo no; }
sid_of() { sed -n 's/^session_id: //p' "$(sem_of "$1")" | head -1; }
challenge_of() { echo "$CHALLENGES/fixture-$(sid_of "$1").json"; }

sleep 600 &
LIVE_PID=$!

echo "1. отметку своего разговора общее слово снимает, как раньше, даже при живом владельце"
open_sem convo-own own-mark --owner-pid "$LIVE_PID"
check "своя отметка снята" "$(close_sem convo-own own-mark --pilot-release "$WORD")" "0"
check "журнал: owner=own" "$(last_owner)" "own True"
check "журнал называет точную отметку" "$(tail -1 "$AUDIT" | grep -c '"session_id":"[^"]')" "1"

echo "1а. напарник с унаследованным id беседы своим не считается"
open_sem convo-parent parent-mark --owner-pid "$LIVE_PID"
check "IWE_AGENT другого агента: отказ" "$(IWE_AGENT=kimi close_sem convo-parent parent-mark --pilot-release "$WORD")" "3"
check "CODEX_THREAD_ID при чужой отметке Claude: отказ" "$(CODEX_THREAD_ID=codex-thread-1 close_sem convo-parent parent-mark --pilot-release "$WORD")" "3"
check "отметка родителя осталась" "$(state_of parent-mark)" "open"

# The caller conversation is a registered session of its own with a live owner, and the
# pilot already wrote something ordinary in it (a lone release line looks like a headless child).
open_sem convo-other caller-mark --owner-pid "$LIVE_PID"
write_witness convo-other -60 "разберись со всеми отметками"

echo "2. живую отметку чужого разговора общее слово не снимает"
open_sem convo-live live-mark --owner-pid "$LIVE_PID"
check "отказ с кодом 3" "$(close_sem convo-other live-mark --pilot-release "$WORD")" "3"
check "отметка осталась" "$(state_of live-mark)" "open"
check "отказ называет живого владельца" "$(seen 'владелец жив')" "yes"
check "отказ описывает отметку (слаг, задача)" "$(seen 'слаг live-mark, задача «fixture live-mark»')" "yes"
check "журнал: refused_alive, не применено" "$(last_owner)" "refused_alive False"
LIVE_CODE=$(code_in_refusal)
check "в отказе отдельная строка «снять live-mark <код>»" "$([ -n "$LIVE_CODE" ] && echo yes || echo no)" "yes"
check "код записан под именем именно этой отметки" "$([ -f "$(challenge_of live-mark)" ] && echo yes || echo no)" "yes"
check "код аргументом команды больше не принимается" "$(close_sem convo-other live-mark --pilot-release "$WORD" --pilot-release-code "$LIVE_CODE")" "1"
check "отметка осталась" "$(state_of live-mark)" "open"

echo "3. отметку без номера процесса (адаптеры Кими и Кодекса) общее слово не снимает"
open_sem convo-kimi unproven-mark
check "в записи нет pid" "$(grep -c '^pid: ' "$(sem_of unproven-mark)" || true)" "0"
check "отказ с кодом 3" "$(close_sem convo-other unproven-mark --pilot-release "$WORD")" "3"
check "отказ говорит, что завершение не доказано" "$(seen 'завершение владельца не доказано')" "yes"
check "журнал: refused_unproven" "$(last_owner)" "refused_unproven False"
UNPROVEN_CODE=$(code_in_refusal)

echo "4. реплика-вопрос, чужой код, чужая беседа или старая строка не снимают"
write_witness convo-other -5 "снять live-mark $LIVE_CODE?"
write_witness convo-other -5 "снять unproven-mark $LIVE_CODE"
write_witness convo-live -5 "снять live-mark $LIVE_CODE"
write_witness convo-other -10800 "снять live-mark $LIVE_CODE"
check "вопрос, чужой код, чужая беседа, просроченная строка: отказ" "$(close_sem convo-other live-mark --pilot-release "$WORD")" "3"
check "отказ называет непринятую реплику" "$(seen 'не принята: это вопрос')" "yes"
check "отметка осталась" "$(state_of live-mark)" "open"
check "повторный отказ даёт тот же код (строка пилота остаётся годной)" "$(code_in_refusal)" "$LIVE_CODE"

# WP-561 Ф82: the helper conversation needs no mark of its own and opens none; the agent
# never retypes the word (its --pilot-release text is ignored), the guard finds the word in
# the pilot's own replies, inside a sentence, several pairs per message.
nomark_sems() { grep -l '^harness_session_id: convo-nomark$' "$SESSIONS"/*.open 2>/dev/null | wc -l | tr -d ' '; }
write_witness convo-nomark -60 "обычная реплика"

echo "4а. беседа без своей отметки снимает по слову пилота внутри фразы; текст агента не учитывается"
open_sem convo-live3 nomark-target --owner-pid "$LIVE_PID"
check "первый вызов без текста: отказ с кодом" "$(close_sem convo-nomark nomark-target --pilot-release)" "3"
check "отказ не требует своей отметки" "$(seen 'своя отметка у этой беседы не нужна')" "yes"
NOMARK_CODE=$(code_in_refusal)
write_witness convo-nomark -5 "закрой, пожалуйста, отметку nomark-target, код $NOMARK_CODE"
check "снята по реплике пилота при неверном тексте агента" "$(close_sem convo-nomark nomark-target --pilot-release "снять nomark-target 000000")" "0"
check "журнал: слово — реплика пилота" "$(tail -1 "$AUDIT" | python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["word"])')" "закрой, пожалуйста, отметку nomark-target, код $NOMARK_CODE"
check "журнал: текст агента отдельно, не доказательство" "$(tail -1 "$AUDIT" | python3 -c 'import json,sys; print(json.loads(sys.stdin.read()).get("agent_text_not_proof",""))')" "снять nomark-target 000000"
check "у помогающей беседы отметка не открыта" "$(nomark_sems)" "0"

echo "4б. две пары в одном сообщении снимают обе отметки"
open_sem convo-live4 pair-a --owner-pid "$LIVE_PID"
open_sem convo-live5 pair-b --owner-pid "$LIVE_PID"
close_sem convo-nomark pair-a --pilot-release >/dev/null; CODE_A=$(code_in_refusal)
close_sem convo-nomark pair-b --pilot-release >/dev/null; CODE_B=$(code_in_refusal)
write_witness convo-nomark -4 "закрой отметки pair-a и pair-b; коды $CODE_A и $CODE_B"
check "первая из двух снята" "$(close_sem convo-nomark pair-a --pilot-release)" "0"
check "вторая из двух снята" "$(close_sem convo-nomark pair-b --pilot-release)" "0"

echo "4в. неоднозначное сопоставление слагов и кодов — отказ с понятной причиной"
open_sem convo-live6 amb-a --owner-pid "$LIVE_PID"
open_sem convo-live7 amb-b --owner-pid "$LIVE_PID"
close_sem convo-nomark amb-a --pilot-release >/dev/null; CODE_AMB=$(code_in_refusal)
write_witness convo-nomark -3 "закрой amb-a и amb-b, код $CODE_AMB"
check "два слага и один код: отказ" "$(close_sem convo-nomark amb-a --pilot-release)" "3"
check "отказ называет неоднозначность" "$(seen 'не сопоставляются однозначно')" "yes"
check "отметка осталась" "$(state_of amb-a)" "open"

echo "4в1. пара слаг+код без явного глагола снятия или с просьбой подождать не снимает (WP-561 Ф82 ревью)"
open_sem convo-live8 verb-mark --owner-pid "$LIVE_PID"
close_sem convo-nomark verb-mark --pilot-release >/dev/null; VERB_CODE=$(code_in_refusal)
write_witness convo-nomark -1 "подожди с verb-mark $VERB_CODE"
check "«подожди с …»: отказ" "$(close_sem convo-nomark verb-mark --pilot-release)" "3"
check "отказ называет просьбу подождать" "$(seen 'не принята: в ней есть отрицание или просьба подождать')" "yes"
write_witness convo-nomark -1 "оставь verb-mark $VERB_CODE, позже"
check "«оставь …, позже»: отказ" "$(close_sem convo-nomark verb-mark --pilot-release)" "3"
write_witness convo-nomark -1 "verb-mark $VERB_CODE"
check "голая пара без глагола: отказ" "$(close_sem convo-nomark verb-mark --pilot-release)" "3"
check "отказ называет отсутствие глагола" "$(seen 'нет глагола снятия')" "yes"
write_witness convo-nomark -1 "Закрой. Про verb-mark $VERB_CODE потом поговорим"
check "глагол в другом предложении: отказ" "$(close_sem convo-nomark verb-mark --pilot-release)" "3"
write_witness convo-nomark -1 "сними потом verb-mark $VERB_CODE"
check "«сними потом …»: отказ" "$(close_sem convo-nomark verb-mark --pilot-release)" "3"
check "отметка осталась" "$(state_of verb-mark)" "open"
write_witness convo-nomark -1 "отпусти verb-mark $VERB_CODE"
check "«отпусти <слаг> <код>» снимает" "$(close_sem convo-nomark verb-mark --pilot-release)" "0"
open_sem convo-live8b verb-mark2 --owner-pid "$LIVE_PID"
close_sem convo-nomark verb-mark2 --pilot-release >/dev/null; VERB_CODE2=$(code_in_refusal)
write_witness convo-nomark -1 "закрывай verb-mark2 $VERB_CODE2"
check "«закрывай <слаг> <код>» снимает (привычное слово пилота)" "$(close_sem convo-nomark verb-mark2 --pilot-release)" "0"

echo "4г. без слова пилота беседа без отметки не снимает"
write_witness convo-fresh -60 "обычная реплика"
check "нет слова: отказ" "$(close_sem convo-fresh amb-b --pilot-release "снять amb-b 123456")" "3"
check "отметка осталась" "$(state_of amb-b)" "open"

echo "4д. дочерний разговор (слово — его единственная реплика) не снимает"
close_sem convo-fresh amb-b --pilot-release >/dev/null; CODE_AMB_B=$(code_in_refusal)
write_witness convo-child -2 "снять amb-b $CODE_AMB_B"
check "дочерний разговор: отказ" "$(close_sem convo-child amb-b --pilot-release)" "3"
check "отказ называет дочерний разговор" "$(seen 'так выглядит дочерний разговор')" "yes"
check "отметка осталась" "$(state_of amb-b)" "open"

echo "5. строка пилота в этой беседе снимает именно эту отметку, код удаляется вместе с ней"
write_witness convo-other -3 "снять live-mark $LIVE_CODE"
USED_CHALLENGES=("$(challenge_of live-mark)" "$(challenge_of unproven-mark)")
cat "$CLOSE_ERR" >&2; check "живая отметка снята по строке пилота" "$(close_sem convo-other live-mark --pilot-release "$WORD")" "0"
check "журнал: confirmed_alive" "$(last_owner)" "confirmed_alive True"
check "непроверяемая отметка не снимается строкой другой отметки" "$(close_sem convo-other unproven-mark --pilot-release "$WORD")" "3"
write_witness convo-other -2 "снять unproven-mark $UNPROVEN_CODE"
check "непроверяемая отметка снята своей строкой" "$(close_sem convo-other unproven-mark --pilot-release "$WORD")" "0"
check "журнал: confirmed_unproven" "$(last_owner)" "confirmed_unproven True"
check "использованные коды удалены вместе с отметками" "$(for f in "${USED_CHALLENGES[@]}"; do [ -e "$f" ] && echo kept; done | wc -l | tr -d ' ')" "0"

echo "6. процесс владельца завершён, но аренда действует (беседу могли возобновить): нужна строка пилота"
sleep 600 & DEAD_PID=$!
open_sem convo-dead dead-mark --owner-pid "$DEAD_PID"
kill "$DEAD_PID"; wait "$DEAD_PID" 2>/dev/null || true
check "отказ с кодом 3" "$(close_sem convo-other dead-mark --pilot-release "$WORD")" "3"
check "отказ называет действующую аренду" "$(seen 'аренда отметки ещё действует')" "yes"
check "журнал: refused_unproven" "$(last_owner)" "refused_unproven False"

echo "6а. процесс завершён и аренда истекла: общее слово снимает без строки пилота"
DEAD_CHALLENGE=$(challenge_of dead-mark)
check "код отказа шага 6 выдан" "$([ -f "$DEAD_CHALLENGE" ] && echo yes || echo no)" "yes"
check "отметка завершённого владельца снята" "$(IWE_SESSION_LEASE_SEC=0 close_sem convo-other dead-mark --pilot-release "$WORD")" "0"
check "журнал: owner=dead" "$(last_owner)" "dead True"
check "выданный ранее код удалён вместе с отметкой" "$([ -e "$DEAD_CHALLENGE" ] && echo kept || echo gone)" "gone"

echo "7. просроченный код заменяется новым, строка пилота со старым кодом не снимает"
open_sem convo-live2 expired-mark --owner-pid "$LIVE_PID"
close_sem convo-other expired-mark --pilot-release "$WORD" >/dev/null
EXPIRED_CODE=$(code_in_refusal)
python3 - "$(challenge_of expired-mark)" <<'PY'
import json, sys
path = sys.argv[1]
with open(path, encoding="utf-8") as handle:
    record = json.load(handle)
record["issued_at"] -= 3 * 3600
with open(path, "w", encoding="utf-8") as handle:
    json.dump(record, handle)
PY
# Both lines of steps 7 and 8 carry the same second: the later line of the log is the
# newer one (CI 22.11 failed when the older line with the expired code won the tie).
SAME_SECOND=$(date -u -v-1S +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d '-1 second' +%Y-%m-%dT%H:%M:%SZ)
WITNESS_TS="$SAME_SECOND" write_witness convo-other -1 "снять expired-mark $EXPIRED_CODE"
check "строка с просроченным кодом не снимает" "$(close_sem convo-other expired-mark --pilot-release "$WORD")" "3"
NEW_CODE=$(code_in_refusal)
check "выдан новый код" "$([ -n "$NEW_CODE" ] && [ "$NEW_CODE" != "$EXPIRED_CODE" ] && echo yes || echo no)" "yes"
check "отметка осталась" "$(state_of expired-mark)" "open"

echo "8. вызывающий без своей идентичности беседы не может снять чужую живую отметку"
WITNESS_TS="$SAME_SECOND" write_witness convo-other -1 "снять expired-mark $NEW_CODE"
RC_NOID=0
env -u CLAUDE_CODE_SESSION_ID bash "$GUARD" close --wp WP-484 --slug expired-mark --agent fixture \
  --pilot-release "$WORD" >/dev/null 2>"$CLOSE_ERR" || RC_NOID=$?
check "без CLAUDE_CODE_SESSION_ID: отказ с кодом 3" "$RC_NOID" "3"
check "отказ объясняет, где снимать" "$(seen 'открыть обычное окно Claude')" "yes"
check "с идентичностью беседы та же строка снимает" "$(close_sem convo-other expired-mark --pilot-release "$WORD")" "0"

echo "9. беседа, чью сессию сняли извне, получает при повторном открытии того же slug подсказку нового (РП-561 Ф75)"
REOPEN_RC=0
CLAUDE_CODE_SESSION_ID=convo-live bash "$GUARD" open --wp WP-484 --task "fixture again" \
  --slug live-mark --agent fixture >/dev/null 2>"$CLOSE_ERR" || REOPEN_RC=$?
check "повторное открытие того же slug отклонено" "$([ "$REOPEN_RC" -ne 0 ] && echo refused || echo opened)" "refused"
check "отказ называет внешнее снятие и реплику пилота" "$(seen "снята извне по слову пилота «снять live-mark ${LIVE_CODE}»")" "yes"
check "отказ называет вызвавшую беседу" "$(seen 'вызвала беседа convo-other')" "yes"
check "отказ подсказывает новый slug" "$(seen '--slug live-mark-r2')" "yes"
CLAUDE_CODE_SESSION_ID=convo-live bash "$GUARD" open --wp WP-484 --task "fixture again" \
  --slug live-mark-r2 --agent fixture >/dev/null 2>&1 || true
check "сессия с подсказанным slug открылась" "$(state_of live-mark-r2)" "open"

echo "10. вызов не из беседы Claude (Кими): сразу кнопки Telegram, без кода и без строки «снять …» (Ф323, 05.12)"
open_sem convo-kimi2 kimi-mark
KIMI_CHALLENGE=$(challenge_of kimi-mark)
RC_KIMI=0
env -u CLAUDE_CODE_SESSION_ID IWE_AGENT=kimi bash "$GUARD" close --wp WP-484 --slug kimi-mark --agent fixture \
  --pilot-release >/dev/null 2>"$CLOSE_ERR" || RC_KIMI=$?
check "первый же вызов: отказ с кодом 3" "$RC_KIMI" "3"
check "отказ называет --pilot-receipt" "$(seen 'повторить этот же вызов с --pilot-receipt')" "yes"
check "в отказе нет строки «снять <слаг> <код>»" "$(code_in_refusal)" ""
check "код подтверждения не выдан" "$([ -e "$KIMI_CHALLENGE" ] && echo issued || echo none)" "none"
check "отказ описывает отметку" "$(seen 'слаг kimi-mark, задача «fixture kimi-mark»')" "yes"
check "журнал: refused_unproven" "$(last_owner)" "refused_unproven False"
check "отметка осталась" "$(state_of kimi-mark)" "open"
# A fresh mark: on the old guard the first call would issue a code, so this check is red there.
open_sem convo-codex2 codex-mark
CODEX_RC=0
env -u CLAUDE_CODE_SESSION_ID CODEX_THREAD_ID=codex-thread-2 bash "$GUARD" close --wp WP-484 --slug codex-mark \
  --agent fixture --pilot-release >/dev/null 2>"$CLOSE_ERR" || CODEX_RC=$?
check "вызов из Кодекса: тот же отказ без кода" "$CODEX_RC/$(seen 'с --pilot-receipt')/$(code_in_refusal)" "3/yes/"
check "вызов из Кодекса: код не выдан" "$([ -e "$(challenge_of codex-mark)" ] && echo issued || echo none)" "none"

echo "11. отказ закрытия не называет отменённую карточку чужой или прежней сессии того же слага (Ф355, 05.12)"
TASKS="$REPO/inbox/agent/tasks"
write_card() {  # <file> <requested_slug> <owner> <created_at> <step>
  printf -- "---\nid: %s\nkind: process-run\nprocess_id: quick-close\nrequested_slug: %s\nowner_session_id: %s\nstatus: cancelled\ncurrent_step: %s\ncreated_at: '%s'\n---\n" \
    "$(basename "$1" .md)" "$2" "$3" "$5" "$4" > "$1"
}
# A Kimi-like mark: opened outside a Claude conversation, so harness_session_id is empty and
# the owner filter of the pass branches (V(b)) does not apply.
env -u CLAUDE_CODE_SESSION_ID IWE_SESSION_ID=kimi-stale-1 bash "$GUARD" open --wp WP-484 --task "fixture stale" \
  --slug stale --agent fixture >/dev/null 2>&1
STALE_ORZ=$(grep '^orz_file: ' "$(sem_of stale)" | cut -d' ' -f2-)
write_orz "$REPO/sessions/$STALE_ORZ"
git -C "$REPO" add "sessions/$STALE_ORZ"
git -C "$REPO" commit -qm "orz stale"
git -C "$REPO" push -q origin HEAD:main
check "у отметки нет номера беседы" "$(sed -n 's/^harness_session_id: //p' "$(sem_of stale)")" ""
stale_close() {
  local rc=0
  env -u CLAUDE_CODE_SESSION_ID IWE_SESSION_ID=kimi-stale-1 bash "$GUARD" close --wp WP-484 --slug stale \
    --agent fixture >/dev/null 2>"$CLOSE_ERR" || rc=$?
  echo "$rc"
}
write_card "$TASKS/RUN-quick-close-stale-1.md" stale other-session 2026-11-08T14:16:53Z session-guard-release
NOW_TS=$(date -u -v+1M +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d '+1 minute' +%Y-%m-%dT%H:%M:%SZ)
write_card "$TASKS/RUN-quick-close-stale0-1.md" stale0 null "$NOW_TS" session-guard-release
write_card "$TASKS/RUN-quick-close-stale-2.md" stale other-session "$NOW_TS" session-guard-release
check "закрытие без карточки этой отметки: отказ" "$(stale_close)" "7"
check "отказ ведёт к обычному закрытию" "$(seen 'Сначала запусти process-runner.py start quick-close')" "yes"
check "старая и чужие карточки не названы" "$(seen 'карточка отменена на шаге')" "no"
check "пропуск объяснён" "$(seen 'не этой отметки')" "yes"
names_own_card() {  # prints yes when the refusal names a cancelled card of this mark
  [ "$(stale_close)" = 7 ] || { echo "rc!=7"; return; }
  seen "карточка отменена на шаге 'session-guard-release'"
}
# Only the card under test stays among this mark's candidates.
rm -f "$TASKS"/RUN-quick-close-stale-[0-9]*.md
write_card "$TASKS/RUN-quick-close-stale-3.md" stale "$(sid_of stale)" "$NOW_TS" session-guard-release
check "карточка с номером этой отметки названа" "$(names_own_card)" "yes"
rm -f "$TASKS/RUN-quick-close-stale-3.md"
# The real Kimi card: owner null, requested_slug and created_at present.
write_card "$TASKS/RUN-quick-close-stale-4.md" stale null "$NOW_TS" session-guard-release
check "карточка без владельца, свежая, с полем слага — названа" "$(names_own_card)" "yes"
rm -f "$TASKS/RUN-quick-close-stale-4.md"
# No created_at: named only with a proven own owner.
printf -- "---\nprocess_id: quick-close\nrequested_slug: stale\nowner_session_id: null\nstatus: cancelled\ncurrent_step: session-guard-release\n---\n" > "$TASKS/RUN-quick-close-stale-5.md"
check "без времени создания и без владельца — не названа" "$(names_own_card)" "no"
printf -- "---\nprocess_id: quick-close\nrequested_slug: stale\nowner_session_id: %s\nstatus: cancelled\ncurrent_step: session-guard-release\n---\n" "$(sid_of stale)" > "$TASKS/RUN-quick-close-stale-5.md"
check "без времени создания, владелец — эта отметка — названа" "$(names_own_card)" "yes"
rm -f "$TASKS/RUN-quick-close-stale-5.md"
# No requested_slug: the exact file name decides; the prefix-matched stale0 card stays unnamed.
printf -- "---\nprocess_id: quick-close\nowner_session_id: null\nstatus: cancelled\ncurrent_step: session-guard-release\ncreated_at: '%s'\n---\n" "$NOW_TS" > "$TASKS/RUN-quick-close-stale0-2.md"
check "без поля слага, чужое имя файла (stale0) — не названа" "$(names_own_card)" "no"
cp "$TASKS/RUN-quick-close-stale0-2.md" "$TASKS/RUN-quick-close-stale-6.md"
check "без поля слага, точное имя файла — названа" "$(names_own_card)" "yes"
check "отметка осталась" "$(state_of stale)" "open"

echo "12. своя отметка Кими, доказанная номером разговора (--kimi-call), снимается без пилота (Ф323, решение пилота 05.12)"
mkdir -p "$TEST_ROOT/.codex/hooks"
cp "$ROOT_DIR/.codex/hooks/kimi_housekeeping.py" "$TEST_ROOT/.codex/hooks/"
# The hook accepts only the installed guard: under IWE_ROOT or the configured IWE_SCRIPTS.
KIMI_GUARD="$GUARD"
export IWE_SCRIPTS
IWE_SCRIPTS=$(cd "$(dirname "$GUARD")" && pwd -P)
# What Kimi's PreToolUse hook does for one Shell call: records the conversation id of the
# envelope under a fresh request number. Prints the request number.
kimi_reserve() {  # <conversation> <command words after the guard path...>
  local conversation="$1" request
  shift
  request=$(python3 -c 'import uuid; print(uuid.uuid4().hex)')
  python3 - "$TEST_ROOT" "$REPO" "$conversation" "$KIMI_GUARD" "$request" "$@" <<'PY'
import shlex, sys
from pathlib import Path
root, cwd, conversation, guard, request, *rest = sys.argv[1:]
sys.path.insert(0, str(Path(root) / ".codex" / "hooks"))
import kimi_housekeeping
command = shlex.join(["bash", guard, *rest, "--kimi-call", request])
kimi_housekeeping.reserve(Path(root), command, cwd, conversation)
PY
  echo "$request"
}
kimi_guard() {  # <request> <guard args...>; runs from the repo, as the reserved call did
  local request="$1" rc=0
  shift
  (cd "$REPO" && env -u CLAUDE_CODE_SESSION_ID IWE_AGENT=kimi bash "$KIMI_GUARD" "$@" --kimi-call "$request") \
    >/dev/null 2>"$CLOSE_ERR" || rc=$?
  echo "$rc"
}
kimi_sem() { grep -l "^slug: $1\$" "$SESSIONS"/kimi-*.open 2>/dev/null || true; }
publish_orz_of() {
  local orz
  orz=$(grep '^orz_file: ' "$1" | cut -d' ' -f2-)
  write_orz "$REPO/sessions/$orz"
  sed -i.bak 's/^agent: fixture$/agent: kimi/' "$REPO/sessions/$orz" && rm -f "$REPO/sessions/$orz.bak"
  git -C "$REPO" add "sessions/$orz"
  git -C "$REPO" commit -qm "orz $(basename "$1")"
  git -C "$REPO" push -q origin HEAD:main
}
OPEN_ARGS=(open --wp WP-484 --task "fixture kimi own" --slug kimi-own --agent kimi)
REQ=$(kimi_reserve kimi-convo-A "${OPEN_ARGS[@]}")
check "открытие Кими с --kimi-call" "$(kimi_guard "$REQ" "${OPEN_ARGS[@]}")" "0"
check "отметка хранит номер разговора Кими" "$(sed -n 's/^kimi_conversation_id: //p' "$(kimi_sem kimi-own)")" "kimi-convo-A"
check "номер запроса одноразовый" "$(kimi_guard "$REQ" close --wp WP-484 --slug kimi-own --agent kimi --pilot-release)" "3"
publish_orz_of "$(kimi_sem kimi-own)"
CLOSE_ARGS=(close --wp WP-484 --slug kimi-own --agent kimi --pilot-release)
REQ=$(kimi_reserve kimi-convo-B "${CLOSE_ARGS[@]}")
check "другой разговор Кими: отказ" "$(kimi_guard "$REQ" "${CLOSE_ARGS[@]}")" "3"
check "отказ подсказывает --kimi-call" "$(seen 'выполни session-guard.sh close --agent kimi --slug kimi-own --pilot-release --kimi-call')" "yes"
check "отметка осталась" "$([ -n "$(kimi_sem kimi-own)" ] && echo open || echo closed)" "open"
REQ=$(kimi_reserve kimi-convo-A "${CLOSE_ARGS[@]}")
check "тот же разговор Кими: своя отметка снята без пилота" "$(kimi_guard "$REQ" "${CLOSE_ARGS[@]}")" "0"
check "использованное подтверждение обнулено (повтор невозможен)" "$(cat "$TEST_ROOT/.iwe-runtime/kimi-housekeeping/$REQ")" "{}"
check "журнал: owner=own" "$(last_owner)" "own True"
check "журнал: вызывающий — разговор Кими" "$(last_caller)" "kimi-convo-A kimi"
check "отметка снята" "$([ -n "$(kimi_sem kimi-own)" ] && echo open || echo closed)" "closed"

echo "12в. Кими, запущенный из беседы Claude, пишется в журнал своим разговором (Ф323, проба 06.12)"
INH_OPEN=(open --wp WP-484 --task "fixture kimi inherited" --slug kimi-inh --agent kimi)
REQ=$(kimi_reserve kimi-convo-C "${INH_OPEN[@]}")
check "открытие Кими с --kimi-call" "$(kimi_guard "$REQ" "${INH_OPEN[@]}")" "0"
publish_orz_of "$(kimi_sem kimi-inh)"
INH_CLOSE=(close --wp WP-484 --slug kimi-inh --agent kimi --pilot-release)
REQ=$(kimi_reserve kimi-convo-C "${INH_CLOSE[@]}")
INH_RC=0
(cd "$REPO" && CLAUDE_CODE_SESSION_ID=claude-parent-convo IWE_AGENT=kimi bash "$KIMI_GUARD" "${INH_CLOSE[@]}" --kimi-call "$REQ") \
  >/dev/null 2>"$CLOSE_ERR" || INH_RC=$?
check "унаследованный номер беседы Claude не мешает снять свою отметку" "$INH_RC" "0"
check "журнал: owner=own" "$(last_owner)" "own True"
check "журнал: вызывающий — разговор Кими, не беседа Claude" "$(last_caller)" "kimi-convo-C kimi"

echo "12г. Кими с унаследованным номером беседы Claude: отметка без него, подсказка, чужое не снять (Ф323)"
inherited_kimi_guard() {  # <request> <guard args...>; Kimi launched from a Claude conversation
  local request="$1" rc=0
  shift
  (cd "$REPO" && CLAUDE_CODE_SESSION_ID=claude-parent-convo CLAUDE_PID="$$" IWE_AGENT=kimi bash "$KIMI_GUARD" "$@" --kimi-call "$request") \
    >/dev/null 2>"$CLOSE_ERR" || rc=$?
  echo "$rc"
}
INH2_OPEN=(open --wp WP-484 --task "fixture kimi inherited open" --slug kimi-inh2 --agent kimi)
REQ=$(kimi_reserve kimi-convo-D "${INH2_OPEN[@]}")
check "открытие из беседы Claude с --kimi-call" "$(inherited_kimi_guard "$REQ" "${INH2_OPEN[@]}")" "0"
check "в отметке нет номера беседы Claude" \
  "$(grep -c '^harness_session_id: ' "$(kimi_sem kimi-inh2)")" "0"
check "в отметке нет номера процесса Claude (CLAUDE_PID)" \
  "$(grep -c '^pid: ' "$(kimi_sem kimi-inh2)")" "0"
check "в отметке номер разговора Кими" \
  "$(sed -n 's/^kimi_conversation_id: //p' "$(kimi_sem kimi-inh2)")" "kimi-convo-D"
publish_orz_of "$(kimi_sem kimi-inh2)"
INH2_RC=0
(cd "$REPO" && CLAUDE_CODE_SESSION_ID=claude-parent-convo IWE_AGENT=kimi bash "$KIMI_GUARD" close --wp WP-484 --slug kimi-inh2 --agent kimi) \
  >/dev/null 2>"$CLOSE_ERR" || INH2_RC=$?
check "обычное закрытие без раннера отказывает" "$([ "$INH2_RC" -ne 0 ] && echo refused || echo closed)" "refused"
check "отказ не предлагает отмену с номером беседы Claude" "$(seen 'claude-parent-convo')" "no"
# The refusal names the whole command; run exactly it (Fable 06.12: "repeat this call" looped).
HINTED=$(grep -o 'session-guard.sh close --agent kimi --slug kimi-inh2 --pilot-release --kimi-call <номер>' "$CLOSE_ERR" | head -1)
check "отказ называет команду аварийного снятия целиком" \
  "$HINTED" "session-guard.sh close --agent kimi --slug kimi-inh2 --pilot-release --kimi-call <номер>"
read -r -a HINTED_ARGS <<< "${HINTED#session-guard.sh }"
HINTED_ARGS=("${HINTED_ARGS[@]:0:${#HINTED_ARGS[@]}-2}")  # drop "--kimi-call <номер>"
FOREIGN_CLOSE=(close --wp WP-484 --slug kimi-inh2 --agent kimi --pilot-release)
REQ=$(kimi_reserve kimi-convo-E "${FOREIGN_CLOSE[@]}")
check "чужой разговор Кими из беседы Claude: отказ" "$(inherited_kimi_guard "$REQ" "${FOREIGN_CLOSE[@]}")" "3"
check "отказ не выдаёт код для строки «снять»" "$(code_in_refusal)" ""
check "отказ ведёт к подтверждению пилота кнопкой" "$(seen 'pilot-receipt')" "yes"
NOCALL_RC=0
(cd "$REPO" && CLAUDE_CODE_SESSION_ID=claude-parent-convo IWE_AGENT=kimi bash "$KIMI_GUARD" "${FOREIGN_CLOSE[@]}") \
  >/dev/null 2>"$CLOSE_ERR" || NOCALL_RC=$?
check "Кими без --kimi-call из беседы Claude: отказ" "$NOCALL_RC" "3"
check "Кими без --kimi-call: код для строки «снять» не выдан" "$(code_in_refusal)" ""
check "отметка осталась" "$([ -n "$(kimi_sem kimi-inh2)" ] && echo open || echo closed)" "open"
REQ=$(kimi_reserve kimi-convo-D "${HINTED_ARGS[@]}")
check "команда из подсказки снимает свою отметку без пилота" "$(inherited_kimi_guard "$REQ" "${HINTED_ARGS[@]}")" "0"
check "отметка снята" "$([ -n "$(kimi_sem kimi-inh2)" ] && echo open || echo closed)" "closed"

echo "12д. повторное открытие своей отметки Кими по номеру разговора (Ф323, проверка Fable 06.12)"
RE_SID=$(python3 -c 'import uuid; print(uuid.uuid4())')
RE_OPEN=(open --wp WP-484 --task "fixture kimi reentry" --slug kimi-re --agent kimi)
reentry_open() {  # <conversation>; prints the exit code of open under the same mark id
  local request rc=0
  request=$(kimi_reserve "$1" "${RE_OPEN[@]}")
  (cd "$REPO" && env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID IWE_SESSION_ID="$RE_SID" IWE_AGENT=kimi \
    bash "$KIMI_GUARD" "${RE_OPEN[@]}" --kimi-call "$request") >/dev/null 2>"$CLOSE_ERR" || rc=$?
  echo "$rc"
}
check "первое открытие" "$(reentry_open kimi-convo-F)" "0"
check "повтор из того же разговора: принят" "$(reentry_open kimi-convo-F)" "0"
check "повтор из другого разговора: отказ" "$(reentry_open kimi-convo-G)" "1"
check "отметка одна" "$(grep -l "^slug: kimi-re\$" "$SESSIONS"/kimi-*.open | wc -l | tr -d ' ')" "1"
# Grok sets CLAUDE_CODE_SESSION_ID to its own conversation id; it stays its re-entry identity.
GROK_SID=$(python3 -c 'import uuid; print(uuid.uuid4())')
grok_open() {
  local rc=0
  (cd "$REPO" && env -u CLAUDE_PID CLAUDE_CODE_SESSION_ID="$GROK_SID" IWE_SESSION_ID="$GROK_SID" IWE_AGENT=grok \
    bash "$GUARD" open --wp WP-484 --task "fixture grok reentry" --slug grok-re --agent grok) >/dev/null 2>"$CLOSE_ERR" || rc=$?
  echo "$rc"
}
check "Grok: первое открытие" "$(grok_open)" "0"
check "Grok: в отметке его номер беседы" \
  "$(sed -n 's/^harness_session_id: //p' "$SESSIONS/grok-$GROK_SID.open")" "$GROK_SID"
check "Grok: повтор той же беседы принят" "$(grok_open)" "0"

echo "12а. отметка Кими, открытая без --kimi-call, своей не признаётся"
env -u CLAUDE_CODE_SESSION_ID IWE_AGENT=kimi bash "$GUARD" open --wp WP-484 --task "fixture kimi old" \
  --slug kimi-old --agent kimi >/dev/null 2>&1
publish_orz_of "$(kimi_sem kimi-old)"
OLD_ARGS=(close --wp WP-484 --slug kimi-old --agent kimi --pilot-release)
REQ=$(kimi_reserve kimi-convo-A "${OLD_ARGS[@]}")
check "без записи номера при открытии: отказ" "$(kimi_guard "$REQ" "${OLD_ARGS[@]}")" "3"
check "отметка осталась" "$([ -n "$(kimi_sem kimi-old)" ] && echo open || echo closed)" "open"

echo "12б. проверка Кими не записывает номер для составной команды или чужого агента"
reserve_refused() {  # <command> -> yes when reserve refuses
  python3 - "$TEST_ROOT" "$REPO" "$1" <<'PY' >/dev/null 2>&1 && echo no || echo yes
import sys
from pathlib import Path
root, cwd, command = sys.argv[1:]
sys.path.insert(0, str(Path(root) / ".codex" / "hooks"))
import kimi_housekeeping
kimi_housekeeping.reserve(Path(root), command, cwd, "kimi-convo-A")
PY
}
HEX=0123456789abcdef0123456789abcdef
check "составная команда (; после аргумента): отказ" "$(reserve_refused "bash $KIMI_GUARD close --agent kimi --kimi-call $HEX --slug x; rm -rf y")" "yes"
check "составная команда (&& без пробелов): отказ" "$(reserve_refused "bash $KIMI_GUARD close --agent kimi --kimi-call $HEX --slug x&&rm y")" "yes"
check "подстановка команды: отказ" "$(reserve_refused "bash $KIMI_GUARD close --agent kimi --kimi-call $HEX --slug \"\$(id)\"")" "yes"
check "перенаправление: отказ" "$(reserve_refused "bash $KIMI_GUARD close --agent kimi --kimi-call $HEX --slug x>/tmp/z")" "yes"
check "вторая строка: отказ" "$(reserve_refused "bash $KIMI_GUARD close --agent kimi --kimi-call $HEX --slug x
id")" "yes"
check "знаки внутри кавычек в --task не мешают" "$(reserve_refused "bash $KIMI_GUARD close --task 'пир (Ф21); a & b' --agent kimi --kimi-call ${HEX%?}2")" "no"
check "--agent не kimi: отказ" "$(reserve_refused "bash $KIMI_GUARD close --agent codex --kimi-call $HEX")" "yes"
check "чужой сценарий: отказ" "$(reserve_refused "bash /tmp/scripts/session-guard.sh close --agent kimi --kimi-call $HEX")" "yes"
check "переменная не из списка перед командой: отказ" "$(reserve_refused "PATH=/tmp bash $KIMI_GUARD close --agent kimi --kimi-call $HEX")" "yes"
check "форма открытия из навыка Кими (cd, IWE_SESSION_ID=…, --task с пробелами) принята" \
  "$(reserve_refused "(cd $REPO && IWE_SESSION_ID=abc-1 bash $KIMI_GUARD open --isolate --wp WP-484 --task 'пир-сессия: тест' --agent kimi --kimi-call ${HEX%?}1)")" "no"

echo "13. закрытие без рефлексии снимает только свою или завершённую отметку (Ф323 п.2)"
# The one card shape --force-no-reflection accepts: Quick Close stopped at the reflection
# witness after the work was pushed.
write_blocked_card() {  # <slug> <owner conversation>
  cat > "$REPO/inbox/agent/tasks/RUN-quick-close-$1.md" <<EOF
---
process_id: quick-close
run_id: quick-close-$1
requested_slug: $1
owner_session_id: $2
status: cancelled
current_step: blocked-witness-unavailable
all_pushed: true
results:
  gather-session-facts:
    wp: "484"
---
EOF
}
open_sem convo-nr-own nr-own --owner-pid "$LIVE_PID"
write_blocked_card nr-own convo-nr-own
check "своя отметка: проходит" "$(close_sem convo-nr-own nr-own --force-no-reflection "$WORD")" "0"
check "своя отметка снята" "$(state_of nr-own)" "closed"
open_sem convo-nr-live nr-live --owner-pid "$LIVE_PID"
write_blocked_card nr-live convo-nr-live
check "чужая живая: отказ с кодом 3" "$(close_sem convo-other nr-live --force-no-reflection "$WORD")" "3"
check "отметка осталась" "$(state_of nr-live)" "open"
check "отказ называет путь с подтверждением пилота" "$(seen 'pilot-receipt')" "yes"
check "вместе с --pilot-release решает подтверждение пилота: просит код" \
  "$(close_sem convo-other nr-live --force-no-reflection "$WORD" --pilot-release "$WORD")" "3"
check "  строка «снять nr-live <код>» выдана" "$([ -n "$(code_in_refusal)" ] && echo yes || echo no)" "yes"
check "отметка осталась" "$(state_of nr-live)" "open"
sleep 600 & NR_DEAD_PID=$!
open_sem convo-nr-dead nr-dead --owner-pid "$NR_DEAD_PID"
write_blocked_card nr-dead convo-nr-dead
kill "$NR_DEAD_PID"; wait "$NR_DEAD_PID" 2>/dev/null || true
check "завершённый владелец, аренда истекла: проходит" \
  "$(IWE_SESSION_LEASE_SEC=0 close_sem convo-other nr-dead --force-no-reflection "$WORD")" "0"
check "отметка завершённого владельца снята" "$(state_of nr-dead)" "closed"

echo "14. отменённое обязательство закрыть снимает только свою или завершённую отметку (Ф323 п.2)"
# Stub of the obligation CLI: cancel-status reports a cancel for the conversations listed.
CANCELLED_LIST="$TEST_ROOT/cancelled-sessions"
: > "$CANCELLED_LIST"
cat > "$REPO/scripts/close_obligation.py" <<EOF
#!/usr/bin/env python3
import json, sys
sid = sys.argv[sys.argv.index("--session-id") + 1]
listed = open("$CANCELLED_LIST", encoding="utf-8").read().split()
print(json.dumps({"cancelled": True, "action": "cancel-close", "actor": "pilot"} if sid in listed else {"cancelled": False}))
EOF
open_sem convo-ob-own ob-own --owner-pid "$LIVE_PID"
open_sem convo-ob-live ob-live --owner-pid "$LIVE_PID"
printf 'convo-ob-own\nconvo-ob-live\n' > "$CANCELLED_LIST"
check "своя отметка: проходит" "$(close_sem convo-ob-own ob-own)" "0"
check "своя отметка снята" "$(state_of ob-own)" "closed"
check "чужая живая: отмена не засчитана, обычный отказ" "$(close_sem convo-other ob-live)" "7"
check "отказ объясняет, что отметка чужая" "$(seen 'отметка чужого разговора')" "yes"
check "отметка осталась" "$(state_of ob-live)" "open"
check "с --pilot-release решает подтверждение пилота: просит код" "$(close_sem convo-other ob-live --pilot-release "$WORD")" "3"
check "  строка «снять ob-live <код>» выдана" "$([ -n "$(code_in_refusal)" ] && echo yes || echo no)" "yes"
sleep 600 & OB_DEAD_PID=$!
open_sem convo-ob-dead ob-dead --owner-pid "$OB_DEAD_PID"
printf 'convo-ob-dead\n' >> "$CANCELLED_LIST"
kill "$OB_DEAD_PID"; wait "$OB_DEAD_PID" 2>/dev/null || true
check "завершённый владелец, аренда истекла: проходит" "$(IWE_SESSION_LEASE_SEC=0 close_sem convo-other ob-dead)" "0"
check "отметка завершённого владельца снята" "$(state_of ob-dead)" "closed"
rm -f "$REPO/scripts/close_obligation.py"

echo "15. закрытие по объявлению пир-сессии снимает только свою или завершённую отметку (Ф323)"
# The sandbox has no close-route-enforce file, so the short peer-session exit is reachable here.
open_sem convo-ps-own ps-own --owner-pid "$LIVE_PID" --close-path peer-session
check "своя отметка: проходит" "$(close_sem convo-ps-own ps-own)" "0"
check "своя отметка снята" "$(state_of ps-own)" "closed"
open_sem convo-ps-live ps-live --owner-pid "$LIVE_PID" --close-path peer-session
check "чужая живая: отказ с кодом 3" "$(close_sem convo-other ps-live)" "3"
check "отказ называет этот выход" "$(seen 'закрытие по объявлению пир-сессии снимает только')" "yes"
check "отметка осталась" "$(state_of ps-live)" "open"
check "с --pilot-release решает подтверждение пилота: просит код" \
  "$(close_sem convo-other ps-live --pilot-release "$WORD")" "3"
check "  строка «снять ps-live <код>» выдана" "$([ -n "$(code_in_refusal)" ] && echo yes || echo no)" "yes"
check "отметка осталась" "$(state_of ps-live)" "open"
check "включённый порядок по фактам: по-прежнему нужен раннер" \
  "$(IWE_CLOSE_ROUTE_ENFORCE=1 close_sem convo-ps-live ps-live)" "7"
sleep 600 & PS_DEAD_PID=$!
open_sem convo-ps-dead ps-dead --owner-pid "$PS_DEAD_PID" --close-path peer-session
kill "$PS_DEAD_PID"; wait "$PS_DEAD_PID" 2>/dev/null || true
check "завершённый владелец, аренда истекла: проходит" "$(IWE_SESSION_LEASE_SEC=0 close_sem convo-other ps-dead)" "0"
check "отметка завершённого владельца снята" "$(state_of ps-dead)" "closed"

echo "16. прогон, отменённый на архивации, снимает только свою или завершённую отметку (Ф323)"
write_archive_card() {  # <slug> <owner conversation>
  write_blocked_card "$1" "$2"
  sed -i.bak 's/^current_step: .*/current_step: wp-archive-run/' "$REPO/inbox/agent/tasks/RUN-quick-close-$1.md"
  rm -f "$REPO/inbox/agent/tasks/RUN-quick-close-$1.md.bak"
}
open_sem convo-ar-own ar-own --owner-pid "$LIVE_PID"
write_archive_card ar-own convo-ar-own
check "своя отметка: проходит" "$(close_sem convo-ar-own ar-own)" "0"
check "своя отметка снята" "$(state_of ar-own)" "closed"
open_sem convo-ar-live ar-live --owner-pid "$LIVE_PID"
write_archive_card ar-live convo-ar-live
check "чужая живая: отказ с кодом 3" "$(close_sem convo-other ar-live)" "3"
check "отметка осталась" "$(state_of ar-live)" "open"
check "с --force-no-reflection тоже отказ с кодом 3" \
  "$(close_sem convo-other ar-live --force-no-reflection "$WORD")" "3"
check "  и он про чужую отметку, не про карточку" \
  "$(seen 'закрытие по отменённому на архивации прогону снимает только')" "yes"
check "с --pilot-release решает подтверждение пилота: просит код" \
  "$(close_sem convo-other ar-live --pilot-release "$WORD")" "3"
check "  строка «снять ar-live <код>» выдана" "$([ -n "$(code_in_refusal)" ] && echo yes || echo no)" "yes"
check "отметка осталась" "$(state_of ar-live)" "open"
sleep 600 & AR_DEAD_PID=$!
open_sem convo-ar-dead ar-dead --owner-pid "$AR_DEAD_PID"
write_archive_card ar-dead convo-ar-dead
kill "$AR_DEAD_PID"; wait "$AR_DEAD_PID" 2>/dev/null || true
check "завершённый владелец, аренда истекла: проходит" "$(IWE_SESSION_LEASE_SEC=0 close_sem convo-other ar-dead)" "0"
check "отметка завершённого владельца снята" "$(state_of ar-dead)" "closed"

echo
echo "session-guard-pilot-release-owner-smoke: прошло $PASS, провалено $FAIL"
[ "$FAIL" -eq 0 ]
