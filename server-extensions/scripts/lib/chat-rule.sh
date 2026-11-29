#!/usr/bin/env bash
# Shared delivery adapter for the governance gateway and iwe-notify (WP-625).
IWE_CHAT_ADAPTER_VERSION=2
# Sourcing has no side effects. No network calls; Python bounds every rule invocation.

iwe_chat_workspace() { printf '%s' "${IWE_WORKSPACE:-${IWE_ROOT:-$HOME/IWE}}"; }
iwe_chat_admission() { printf '%s' "${DS_PUBLISH_ADMISSION_DIR:-$(iwe_chat_workspace)/.claude/state/notify-admission}"; }
iwe_chat_budget() { printf '%s' "${IWE_CHAT_RULE_BUDGET:-$(iwe_chat_workspace)/${IWE_GOVERNANCE_REPO:-DS-my-strategy}/scripts/telegram-live-budget.conf}"; }
iwe_chat_enforcing() { [ "${IWE_CHAT_RULE_ENFORCE:-0}" = 1 ] || [ -f "$(iwe_chat_admission)/chat-rule-enforce" ]; }
iwe_chat_urgent() {
    awk -F'\t' -v src="$1" '$1 == src && $5 ~ /^срочное:/ {found=1} END {exit !found}' "$(iwe_chat_budget)" 2>/dev/null
}
iwe_chat_standard_action() {
    printf '%s' 'Что делать: открыть беседу с агентом и передать это сообщение для разбора срочного сбоя.'
}

# Output/state: IWE_CHAT_VERDICT, MODE, TOKEN, REASON, TEXT. Exactly one decision.
iwe_chat_prepare() {
    local source="$1" channel="$2" kind="$3" text="$4" result standard
    IWE_CHAT_TEXT="$text"
    IWE_CHAT_TOKEN=-
    IWE_CHAT_MODE=observe
    IWE_CHAT_VERDICT=send
    IWE_CHAT_REASON=adapter-error
    result="$(iwe_chat_call prepare "$source" "$channel" "$kind" "$text")" || {
        # Even a failed interpreter must not turn an enabled rule into an unrestricted send.
        if iwe_chat_enforcing; then
            IWE_CHAT_MODE=enforce
            IWE_CHAT_VERDICT=digest
            if iwe_chat_urgent "$source"; then
                IWE_CHAT_VERDICT=send
                IWE_CHAT_TEXT="${text}"$'\n'"$(iwe_chat_standard_action)"
            fi
        fi
        echo "[chat-rule] adapter failed for $source" >&2
        return 0
    }
    IFS=$'\t' read -r IWE_CHAT_VERDICT IWE_CHAT_MODE IWE_CHAT_TOKEN standard IWE_CHAT_REASON <<< "$result"
    if [ "$standard" = 1 ]; then
        IWE_CHAT_TEXT="${text}"$'\n'"$(iwe_chat_standard_action)"
    elif [ "$IWE_CHAT_MODE" = enforce ] && [ "$IWE_CHAT_VERDICT" = send ] && [ -n "${TELEGRAM_ACTION:-}" ]; then
        case "$text" in *"Что делать:"*|*"Что сделать:"*|*"что сделать:"*|*"Действие:"*) ;;
            *) IWE_CHAT_TEXT="${text}"$'\n'"Что делать: ${TELEGRAM_ACTION#Что делать: }" ;;
        esac
    fi
}

# sent -> confirm; rejected -> release; ambiguous -> retain until TTL. Never retry a send here.
iwe_chat_finish() {
    [ "${IWE_CHAT_MODE:-observe}" = enforce ] || return 0
    [ -n "${IWE_CHAT_TOKEN:-}" ] && [ "$IWE_CHAT_TOKEN" != - ] || return 0
    iwe_chat_call finish "$1" "$IWE_CHAT_TOKEN" || echo '[chat-rule] could not settle reservation' >&2
    IWE_CHAT_TOKEN=-
}

iwe_chat_defer() { iwe_chat_call defer "$1" "$2" "${IWE_CHAT_REASON:-rule}"; }
iwe_chat_defer_document() { iwe_chat_call defer "$1" "$2" "${IWE_CHAT_REASON:-rule}" "$3"; }

iwe_chat_call() {
    IWE_CHAT_ADAPTER_BUDGET="$(iwe_chat_budget)" \
    IWE_CHAT_ADAPTER_DIR="$(iwe_chat_admission)" \
    IWE_CHAT_ADAPTER_ROOT="$(iwe_chat_workspace)" \
    python3 - "$@" <<'PY'
import datetime as dt
import html
import hashlib
import json
import os
from pathlib import Path
import re
import signal
import socket
import subprocess
import sys
import tempfile

adm = Path(os.environ['IWE_CHAT_ADAPTER_DIR'])
root = Path(os.environ['IWE_CHAT_ADAPTER_ROOT'])
budget = Path(os.environ['IWE_CHAT_ADAPTER_BUDGET'])
binary = os.environ.get('IWE_CHAT_RULE_BIN') or str(root / 'scripts/iwe-chat-rule')
enforce = os.environ.get('IWE_CHAT_RULE_ENFORCE') == '1' or (adm / 'chat-rule-enforce').is_file()
mode = 'enforce' if enforce else 'observe'
stamp = dt.datetime.now(dt.timezone.utc).isoformat(timespec='seconds').replace('+00:00', 'Z')

def log(name, *fields):
    try:
        adm.mkdir(parents=True, exist_ok=True)
        with (adm / name).open('a', encoding='utf-8') as stream:
            stream.write('\t'.join(re.sub(r'[\r\n\t]', ' ', str(x)) for x in (stamp, *fields)) + '\n')
    except OSError as exc:
        print(f'[chat-rule] log failed: {exc}', file=sys.stderr)

def invoke(*args):
    proc = subprocess.Popen([binary, *args], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            text=True, start_new_session=True)
    try:
        stdout, stderr = proc.communicate(timeout=5)
    except subprocess.TimeoutExpired:
        os.killpg(proc.pid, signal.SIGKILL)
        proc.communicate()
        raise
    if proc.returncode:
        raise subprocess.CalledProcessError(proc.returncode, binary, stdout, stderr)
    return stdout

def classification(source, channel, kind):
    planned = channel == 'sink' or (channel == 'kind' and kind in {'plan', 'question'})
    urgent = False
    try:
        for line in budget.read_text(encoding='utf-8').splitlines():
            row = line.split('\t')
            if row[0] == source:
                planned = planned or row[1].strip() == 'planned'
                urgent = len(row) >= 5 and row[4].strip().startswith('срочное:')
    except (OSError, UnicodeError, IndexError) as exc:
        log('chat-rule-failures.log', source, 'budget', type(exc).__name__)
    return planned, urgent

def action_state(text):
    text = html.unescape(re.sub(r'<[^>]*>', '', text))
    exact = {'нет', 'ok', 'ок', 'не нужно', 'не требуется', 'действий не требуется'}
    prefix = re.compile(r'^(?:пока\s+)?ничего(?!\w)|^срочного\s+нет|^действи\w*\s+не\s+(?:нужн|требу)', re.I)
    def empty(value):
        return value.lower().rstrip('.') in exact or bool(prefix.match(value))
    explicit = os.environ.get('TELEGRAM_ACTION', '').strip()
    if explicit:
        return 'empty' if empty(explicit) else 'present'
    marker = re.compile(r'(?:[Чч]то делать|[Чч]то сделать|Нужен разбор|Нужно сделать|Действие):')
    saw_empty = False
    for line in text.splitlines():
        parts = marker.split(line)
        if len(parts) < 2:
            continue
        value = parts[-1].strip()
        if empty(value):
            saw_empty = True
        elif len(value) >= 10:
            return 'present'
    return 'empty' if saw_empty else 'missing'

def prepare(source, channel, kind, text):
    planned, urgent = classification(source, channel, kind)
    state = action_state(text)
    token = '-'
    try:
        # Version is part of the reply, avoiding two processes per send and a check/use race.
        result = json.loads(invoke('decide', '--source', source, '--channel', channel,
                                   '--kind', kind, '--action', state))
        if not isinstance(result, dict):
            raise ValueError("invalid rule reply shape")
        if result.get('version') != 2 or result.get('mode') not in {mode, 'error'}:
            raise ValueError('rule version or mode mismatch')
        if result.get('mode') == 'error':
            raise ValueError('rule reported error')
        if result.get('verdict') not in {'send', 'digest'} or not isinstance(result.get('token'), str):
            raise ValueError('invalid rule reply')
        verdict, reason = result['verdict'], result.get('reason', 'rule')
        token = result['token'] or '-'
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        log('chat-rule-failures.log', source, 'adapter', type(exc).__name__)
        verdict = 'send' if not enforce or planned or urgent else 'digest'
        # Explicit "nothing to do" remains non-actionable even for urgent sources.
        if enforce and not planned and state == 'empty':
            verdict = 'digest'
        reason = 'rule-error'
    if not enforce:
        verdict, token = 'send', '-'
    standard = enforce and urgent and not planned and state == 'missing' and verdict == 'send'
    if standard:
        log('chat-rule-missing-action.tsv', source, 'standard-action')
    print('\t'.join((verdict, mode, token, str(int(standard)), re.sub(r'[\t\r\n]', ' ', reason))))

def defer(source, text, reason, attachment=""):
    directory = Path(os.environ.get('DS_PUBLISH_DIGEST_DIR') or root / '.claude/state/notify-digest')
    directory.mkdir(parents=True, exist_ok=True)
    row = {'ts': stamp, 'status': 'deferred', 'label': source,
           'detail': text, 'chat_rule_reason': reason}
    if attachment:
        original = Path(attachment)
        data = original.read_bytes()
        digest = hashlib.sha256(data).hexdigest()
        archive = adm.parent / 'notify-attachments'
        archive.mkdir(mode=0o700, parents=True, exist_ok=True)
        target = archive / digest
        fd, temporary = tempfile.mkstemp(dir=archive)
        try:
            with os.fdopen(fd, 'wb') as saved:
                saved.write(data)
                saved.flush()
                os.fsync(saved.fileno())
            os.replace(temporary, target)
        finally:
            Path(temporary).unlink(missing_ok=True)
        host = os.environ.get('IWE_CHAT_RULE_HOST') or socket.gethostname().split('.')[0]
        row.update(attachment_path=str(target), attachment_sha256=digest, attachment_host=host)
        row['detail'] = (f'Документ «{original.name}» сохранён на {host}. '
                         f'Что делать: попросить агента показать сохранённую копию {digest[:12]}.')
    # Same day-file protocol as notify_digest_append. One append write, then fsync;
    # the drain's rename/settle contract applies to this writer as well.
    data = (json.dumps(row, ensure_ascii=False) + '\n').encode('utf-8')
    fd = os.open(directory / (stamp[:10] + '.jsonl'), os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
    try:
        if os.write(fd, data) != len(data):
            raise OSError('short digest write')
        os.fsync(fd)
    finally:
        os.close(fd)
    log('deferred-log.tsv', source)

command, *args = sys.argv[1:]
try:
    if command == 'prepare':
        prepare(*args)
    elif command == 'defer':
        defer(*args)
    elif command == 'finish':
        outcome, token = args
        if outcome in {'sent', 'rejected'}:
            invoke('confirm' if outcome == 'sent' else 'release', '--token', token)
        else:
            log('chat-rule-failures.log', 'ambiguous-delivery', token)
    else:
        raise ValueError('unknown adapter operation')
except (OSError, ValueError, subprocess.SubprocessError) as exc:
    log('chat-rule-failures.log', command, type(exc).__name__)
    print(f'[chat-rule] {command} failed: {type(exc).__name__}', file=sys.stderr)
    sys.exit(1)
PY
}
