# Day Close Extensions (after) — Авторские

<!-- AUTHOR-ONLY -->

### Записать уточнённый мультипликатор в ledger (bug-2026-09-06)

> **Источник:** ретроспективная сверка 06.09 нашла, что `facts_digest.multiplier_estimated` (пишется автоматическим шагом 10/11, формула WakaTime/session-hours) и «Мультипликатор дня» из шага 12 (формула Бюджет/WakaTime, после ручного sanity check) — две разные метрики под одним словом, и ledger никогда не получал второе число. Из-за этого Day Open на следующий день показывал грубую авто-оценку, а не уточнённое число из вчерашнего DayPlan. `render-open.py` уже умеет отдавать приоритет полю `multiplier_final` (правка того же дня) — не хватало только записи.

**Когда выполнять:** сразу после шага 12 (Мультипликатор IWE), как только «Мультипликатор дня» посчитан и прошёл sanity check.

```bash
DC_CONTEXT=$(bash "$HOME/IWE/.iwe-runtime/day-close-interactive.sh" --context '<токен из шага 0.5>') || exit 1; eval "$DC_CONTEXT"
TODAY="$IWE_CLOSE_DATE"
MULT_FINAL="<число из шага 12, например 2.9>"
DATA_JSON=$(python3 -c "
import json,sys,datetime
print(json.dumps({
  'for_date': sys.argv[1],
  'multiplier_final': float(sys.argv[2]),
  'multiplier_final_source': 'day-close-manual-recalc (уточнённый по содержанию сессий)',
  'multiplier_final_written_at': datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
}))
" "$TODAY" "$MULT_FINAL")
bash "${GOV_REPO_ROOT:?}/scripts/ledger-append.sh" day "$TODAY" facts_digest "$DATA_JSON" "day-close-multiplier-final"
```

Идемпотентно по построению (append-only, `render-open.py` берёт последнее значение поля) — повторный запуск с тем же числом просто добавит ещё одну согласованную запись, без вреда.

### Emit day_plan_closed (WP-151 Блок B)

> Выполнить **после** `day-close.sh` (основных шагов Close) и commit DayPlan.
> `executed_slots_count` — взять из DayPlan: число РП со статусом done/✅ за день.
> Тип события — `day_plan_closed` (решение пилота 29.11.2026): его поля читает проекция плана дня (`learning.daily_plan`, миграция neon-migrations 107). Событие `day_close` (баллы за день) этот шаг НЕ шлёт — его отмечает ночная сборка активности (решение пилота 19.11.2026).
> Проекция только обновляет строку, созданную `day_plan_opened` на открытии дня; без него закрытие плана не запишется.
> Отправка — общим отправителем (`.claude/lib/iwe_event_emit.sh`): он ставит обязательное время события (`occurred_at`) и печатает отказ шлюза с кодом и текстом. Номер аккаунта берётся через `scripts/with-aist-env.sh`, файл настроек напрямую не читается. Повтор безопасен: 200 = уже принято.

Перед запуском: определить `EXECUTED_SLOTS` из DayPlan (число закрытых за день), `SELF_RATING` и `GOLDEN_HOUR` (true/false).

```bash
DATE="${IWE_CLOSE_DATE:-$(date +%Y-%m-%d)}"

# Заполнить по контексту DayPlan:
EXECUTED_SLOTS=<число done-РП из DayPlan>
SELF_RATING=<самооценка результата 1-5>
GOLDEN_HOUR=<true или false>

PAYLOAD=$(jq -n --arg date "$DATE" --argjson slots "$EXECUTED_SLOTS" \
  --argjson rating "$SELF_RATING" --argjson golden "$GOLDEN_HOUR" \
  '{plan_date: $date, executed_slots_count: $slots, self_rating_outcome: $rating, golden_hour_used: $golden}')
EVENT_TYPE=day_plan_closed ID_PREFIX="$DATE" PAYLOAD="$PAYLOAD" IWE_EMIT_SYNC=1 \
  bash "$HOME/IWE/scripts/with-aist-env.sh" bash -c '
    if [ -z "${DT_USER_ID:-}" ]; then echo "⚠️ DT_USER_ID не задан — ${EVENT_TYPE} не отправлено" >&2; exit 1; fi
    IWE_OWNER_ORY_UUID="$DT_USER_ID" bash "$HOME/IWE/.claude/lib/iwe_event_emit.sh" "$EVENT_TYPE" "${ID_PREFIX}-${DT_USER_ID:0:8}" "$PAYLOAD"' \
  || echo "⚠️ day_plan_closed не принят — строка выше называет причину (non-blocking)"
```

### Заметка дня — сырьё дневника созидателя (WP-442 Ф14)

> Выполнить **перед** финальным commit Day Close (та же секция, что пишет DayPlan). Не публикуется сама по себе — только копится, пока пилот не попросит собрать выпуск дневника.
> Пропустить молча, если день не содержал ничего похожего на фокус/поток/стоп-момент (короткий технический день) — не тянуть 4 строки из воздуха.

**Алгоритм:**
1. Прочитать DayPlan дня (закрытые РП, разговоры сессии) — не придумывать, а извлекать.
2. Сформировать 3-5 строк:
   - **Фокус:** одна-две вещи, куда реально уходило внимание сегодня (не список задач).
   - **Потоки** (что применимо, не натягивать все три): творческий-рабочий / познавательный-исследовательский / опытный-личный.
   - **Стоп-момент** (если был): где неудовлетворённость отвела от автоматической реакции.
   - **Нерешённое:** что осталось открытым.
3. Дописать блок в конец `DS-Tseren-Brand/content/diary-notes.md` (создать файл при первом запуске, см. шаблон записи ниже) под сегодняшней датой.

**Шаблон записи:**
```markdown
## YYYY-MM-DD

**Фокус:** ...
**Потоки:** творческий-рабочий: ... / познавательный: ... / личное: ...
**Стоп-момент:** ...
**Нерешённое:** ...
```

**Сборка выпуска:** по команде пилота «собери дневник» — агент читает все записи `diary-notes.md` без пометки `<!-- used: post_number -->`, собирает пост-рефлексию (club + telegram, `new-post.py`, audience: wide), после публикации помечает использованные записи `<!-- used: NNN -->` (не удаляет — история).

### Обновить priorities.yaml на завтра

> Выполнить в самом конце Day Close, после commit DayPlan.
> Цель: автогенератор завтрашнего дня прочитает файл и подставит корректные «Утренние приоритеты» вместо заглушки `(не задано)`.

**Алгоритм:**
1. Взять секцию «Carry-over» из сегодняшнего DayPlan + незакрытые пункты «Требует внимания» (🔴 first).
2. Отобрать top-5 по срочности/приоритету. Формат записи: `WP-NNN   # <одна строка контекста>`.
3. Если есть явный дедлайн завтра — поставить первым.
4. Записать в `current/priorities.yaml` (поля `last_updated` + `today`).
5. Опционально: если завтра известен конкретный физический бюджет (например, только 3h из-за встречи) — добавить поле `phys_hours: N` — автогенератор подхватит его при расчёте мультипликатора.

```yaml
# Пример обновлённого файла:
last_updated: "YYYY-MM-DD"          # завтрашняя дата
phys_hours: 5                       # опционально; если не задано — бюджет = сумма h из плана
today:
  - WP-NNN   # контекст — почему первый
  - WP-NNN   # ...
```

Коммитить вместе с архивированным DayPlan в том же commit Day Close.

### Пересобрать сегодняшний DayPlan свежими данными (bug-2026-07-01)

> **Источник:** 2026-07-01 launchd открыл день в 01:04, а Day Close за 30 июня прошёл в 05:29.
> Day Open прочитал stale-данные → галлюцинация «10 РП закрыто», выпавший РП, выдуманный черновик.
> Day Open теперь откладывается, если Day Close за вчера не закоммичен (guard в day-open-pipeline.sh).
> Значит после закрытия дня плановый файл надо пересобрать явно — это авторитетный сигнал «вчера финализировано».

> Выполнить **в самом конце** Day Close, после commit+push (priorities.yaml обновлён выше).

```bash
# Regenerate today's DayPlan with fresh data now that yesterday's close is committed.
# --force bypasses the race guard; deterministic sections (closed-WP count, self-dev,
# strategy priorities) now come from real data, not LLM guesses.
bash "$HOME/IWE/DS-my-strategy/scripts/day-open-pipeline.sh" --force >> \
  "$HOME/IWE/DS-my-strategy/logs/day-open-pipeline.log" 2>&1 &
echo "🔄 DayPlan пересобирается свежими данными (фоново, --force)"
```

### Heartbeat для Day Open guard (WP-5 Ubuntu-audit П1, 2026-07-22)

> **Источник:** внешний Ubuntu-аудит шаблона нашёл, что гард «вчера закрыт» в `day-open-pipeline.sh` ловил текст commit message (только НАЧАЛО закрытия, не завершение) — ровно та гонка со stale-данными, от которой гард должен защищать. Новый гард (уже задеплоен, `10376452f`) читает присутствие архивного DayPlan в git — этот шаг просто дополняет диагностику heartbeat-файлом (не обязателен для самой гарантии, но упрощает разбор при сбое).

> Выполнить **после** `git push` шага 10 (Закоммитить DS-my-strategy) — DayPlan уже реально закоммичен на этом этапе.

```bash
mkdir -p ~/.claude/state
jq -n \
  --arg date "$(date +%Y-%m-%d)" \
  --arg commit "$(git -C "$HOME/IWE/DS-my-strategy" rev-parse HEAD)" \
  --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  '{date: $date, commit_hash: $commit, timestamp: $ts, status: "success"}' \
  > ~/.claude/state/day-close-last-success.json
```

<!-- /AUTHOR-ONLY -->
