#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# payment-registry-alert.sh — one incident per outage of the payment registry
# exchange (WP-568, 02.11): the night of 01-02.11 sent about 75 identical chat
# messages, one per failed tick of three services, for a single cause: the LMS
# database did not answer.
#
# Usage: payment-registry-alert.sh failure|success <unit>
#
# failure: announces the incident in the chat at once; while it lasts, repeats
#          at most once per PR_ALERT_REPEAT_SEC, whichever of the three services
#          fails — as a line in the morning digest, not the chat (WP-568 Ф12 П5,
#          06.11: an LMS outage of four days gave 4 chat messages a day). With no
#          digest on the host the repeat goes to the chat as before.
# success: forgets this service's failure; once none is failing, sends a single
#          recovery message (only if the incident was announced).
set -uo pipefail

mode="${1:?failure|success}"
unit="${2:?unit name}"
state_dir="${HOME:-/home/tseren}/IWE/.claude/state/failure-alert/payment-registry"
repeat_sec="${PR_ALERT_REPEAT_SEC:-21600}"
now=$(date +%s)

case "$unit" in
  payment-registry-sync-payment.service)      what="платежи" ;;
  payment-registry-sync-subscription.service) what="подписки" ;;
  payment-registry-sync-subscription-full.service) what="полная сверка подписок" ;;
  payment-registry-sync-contract.service)     what="договоры" ;;
  *) echo "неизвестная служба: $unit" >&2; exit 2 ;;
esac

# The personal delivery goes through the shared rule once. A team copy does not
# decide whether the personal incident was accepted, and never retries it.
notify_personal() {
  local text="$1" needs="$2" action="$3" route="${4:-gateway}" notify out rc=0
  local flags=()
  [ "$route" != direct ] || flags+=(--direct)
  notify="${IWE_NOTIFY_BIN:-${HOME:-/home/tseren}/IWE/scripts/iwe-notify}"
  [ -x "$notify" ] || { echo "iwe-notify unavailable" >&2; return 1; }
  out=$(TELEGRAM_NEEDS_DECISION="$needs" TELEGRAM_ACTION="$action" \
    "$notify" ${flags[@]+"${flags[@]}"} --source iwe-failure-alert -- "$text") || rc=$?
  echo "$out"
  [ "$rc" = 0 ] || return 1
  case "$out" in
    "iwe-notify: outcome=sent"|"iwe-notify: outcome=direct-sent"|"iwe-notify: outcome=deferred") return 0 ;;
  esac
  return 1
}

send_team() {
  [ -n "${TELEGRAM_TEAM_CHAT_ID:-}" ] || return 0
  curl -s --fail --max-time 10 -X POST \
    "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
    -d "chat_id=${TELEGRAM_TEAM_CHAT_ID}" --data-urlencode "text=$1" > /dev/null \
    || echo "не доставлено в командный чат" >&2
}

# Duration in Russian without declension traps: "2 ч 15 мин", "40 мин".
human_duration() {
  local minutes=$(( $1 / 60 ))
  if [ "$minutes" -ge 60 ]; then
    echo "$((minutes / 60)) ч $((minutes % 60)) мин"
  else
    echo "$minutes мин"
  fi
}

# Only fixed phrases leave this function: the journal itself may hold payment
# data and must not reach the chat. The window keeps earlier runs out: the alert
# starts right after the failure, whose final line is the one matched here.
cause_of() {
  local tail_log
  tail_log=$(journalctl -u "$1" --since "-1min" --no-pager -o cat 2>/dev/null) || tail_log=""
  case "$tail_log" in
    *"Cannot read Aisystant"*|*"Failed to fetch subscriptions from Aisystant"*)
      echo "не читается база Aisystant (сервер LMS не отвечает или отказал в доступе)|проверить сервер LMS и сообщить его администратору; сам реестр чинить не нужно" ;;
    *)
      echo "по журналу не определена|открыть новую беседу с Claude и сказать «разбери сбой платёжного реестра»" ;;
  esac
}

failing_list() {
  local f names=""
  for f in "$state_dir"/failing/*; do
    [ -e "$f" ] || continue
    names="${names:+$names, }$(basename "$f")"
  done
  echo "$names"
}

mkdir -p "$state_dir/failing" || exit 1
exec 9>"$state_dir/lock"
flock 9 || exit 1

announced_at=$(cat "$state_dir/announced-at" 2>/dev/null) || announced_at=""
case "$announced_at" in ""|*[!0-9]*) announced_at=0 ;; esac
since=$(cat "$state_dir/since" 2>/dev/null) || since=""
case "$since" in ""|*[!0-9]*) since=$now ;; esac

if [ "$mode" = "failure" ]; then
  : > "$state_dir/failing/$what"
  [ -f "$state_dir/since" ] || echo "$now" > "$state_dir/since"
  if [ "$announced_at" -gt 0 ] && [ $((now - announced_at)) -lt "$repeat_sec" ]; then
    echo "инцидент уже объявлен, повтор подавлен: $what"
    exit 0
  fi
  cause=$(cause_of "$unit")
  if [ "$announced_at" -gt 0 ]; then
    head="🚨 Платёжный реестр: обмена нет уже $(human_duration $((now - since))) ($(failing_list))."
  else
    head="🚨 Платёжный реестр: нет обмена данными ($(failing_list))."
  fi
  text="$head
Причина: ${cause%%|*}.
Данные, как правило, не теряются: после восстановления обмен догонит их сам.
Что делать: ${cause#*|}.
Сообщу, когда обмен восстановится. Пока простой длится, раз в $((repeat_sec / 3600)) ч — строка в утренней сводке."
  if [ "$announced_at" -gt 0 ]; then
    notify_personal "$text" 0 "пока ничего" || exit 1
  else
    notify_personal "$text" 1 "${cause#*|}" direct || exit 1
    send_team "$text"
  fi
  # Failed/ambiguous delivery leaves the incident eligible for the next run.
  echo "$now" > "$state_dir/announced-at"
  exit 0
fi

rm -f "$state_dir/failing/$what"
[ -z "$(failing_list)" ] || exit 0
if [ "$announced_at" -gt 0 ]; then
  text="✅ Платёжный реестр: обмен восстановлен, простой $(human_duration $((now - since))). Отставшие данные подтягиваются штатно."
  notify_personal "$text" 0 "пока ничего" direct || exit 1
  send_team "$text"
fi
rm -f "$state_dir/announced-at" "$state_dir/since"
