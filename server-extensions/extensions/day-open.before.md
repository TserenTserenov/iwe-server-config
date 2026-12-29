# Day Open Extensions (before) — Авторские

> Выполняется в шаге 0 SKILL.md перед шагом 1.
> Автор: Tseren (author_mode). Слой 3 (extensions).

## 0a-fault. Agent Fault Reminder (WP-316, ОБЯЗАТЕЛЬНО первым)

> Выводит 2-3 горячих напоминания из SQLite базы косяков агента. Выполнять ДО scaffold — пока контекст чистый.

```bash
IWE_ROOT="${IWE_WORKSPACE:-${WORKSPACE_DIR:-$HOME/IWE}}"
IWE_PLATFORM_SCRIPTS="${IWE_SCRIPTS:-${IWE_TEMPLATE:-$IWE_ROOT/FMT-exocortex-template}/scripts}"
if [ -n "${IWE_FAULT_SUBJECT_KIND:-}" ] && [ -n "${IWE_FAULT_SUBJECT_ID:-}" ]; then
  python3 "$IWE_PLATFORM_SCRIPTS/agent-fault/iwe_checklist_memory.py" remind \
    --protocol open --limit 3 \
    --subject-kind "$IWE_FAULT_SUBJECT_KIND" \
    --subject-id "$IWE_FAULT_SUBJECT_ID" 2>/dev/null \
    || echo "⚠️ единый agent-fault interface недоступен — пропуск (non-blocking)"
else
  echo "⚠️ IWE_FAULT_SUBJECT_KIND/ID не заданы — приватное напоминание пропущено"
fi
```

**Что делать с выводом:** прочитать 2-3 🔴-напоминания → удержать в голове при формировании DayPlan. Если напоминание релевантно сегодняшней задаче — применить немедленно (не «учту позже»).

> **Почему не работало ранее:** скрипт существует с WP-316 (апр 2026), но не был встроен в extensions. Добавлено 2026-05-17 после 3 дней пропуска шага 5e.

## 0-ready. Готовый ночной план (БЛОКИРУЮЩЕЕ, РП-561 Ф122, решение пилота 29.12.2026)

> План дня собирает ночная программа (03:00 по Кипру). Если он уже опубликован, день открывают по нему: показать, спросить про изменения, внести поправки. С нуля план собирают, только если ночью он не вышел.

```bash
GOV="${IWE_WORKSPACE:-$HOME/IWE}/DS-my-strategy"
DATE=$(date +%Y-%m-%d)
if ! git -C "$GOV" fetch -q origin main; then
  echo "READY_PLAN=unknown"
elif git -C "$GOV" cat-file -e "origin/main:archive/day-plans/DayPlan $DATE.md" 2>/dev/null; then
  echo "READY_PLAN=closed"
elif git -C "$GOV" cat-file -e "origin/main:current/DayPlan $DATE.md" 2>/dev/null; then
  echo "READY_PLAN=yes"
  git -C "$GOV" show "origin/main:current/DayPlan $DATE.md"
  echo "=== обзор ==="
  python3 "$GOV/scripts/lib/morning_integration_review.py" "$GOV" "$DATE"
  echo "=== ответы пилота за сегодня ==="
  LEDGER="machine/ledger/day/$(date +%Y/%m)/day-$DATE.yaml"
  if git -C "$GOV" cat-file -e "origin/main:$LEDGER" 2>/dev/null; then
    git -C "$GOV" show "origin/main:$LEDGER" | python3 -c '
import sys, yaml
doc = yaml.safe_load(sys.stdin)
events = doc.get("events", []) if isinstance(doc, dict) else doc or []
answers = [e["data"] for e in events if e.get("kind") == "pilot_answer" and str(e["data"].get("wp")) == "561"]
for data in answers:
    if "state" in data:
        print("состояние:", data["state"])
    else:
        print("ответ:", data.get("answer_text"))
if not answers:
    print("ответов нет")
' || echo "⚠️ ответы не прочитаны: спросить пилота"
  else
    echo "ответов нет"
  fi
else
  echo "READY_PLAN=no"
fi
```

- `READY_PLAN=no` → обычный порядок: 0a-pre и дальше. Если шаг 0a сообщит, что файл плана уже лежит на этой машине, его не переписывать: сказать пилоту, что план не опубликован, и дописывать именно его. Файл пуст → предложить пилоту собрать план заново. В понедельник план дня не дописывать: порядок стратегического дня (шаг 4 SKILL.md).
- `READY_PLAN=closed` → этот день уже закрыт, план в архиве. Сказать пилоту и заново день не открывать.
- `READY_PLAN=unknown` (сервер недоступен) → сказать пилоту, что наличие готового плана не проверено, и не писать файл плана, пока проверка не пройдёт.
- `READY_PLAN=yes` → остальные разделы этого файла (0a-pre, 0a-stale, 0a, 0b-ke, 0b) и шаги 1–7d из SKILL.md **не выполнять**, файл плана заново не создавать. Из файлов «после» (6c) нужны только два куска: `extensions/day-open.after.health-owner.md` (ниже, в пункте 1) и раздел «8. Emit day_plan_opened» из `extensions/day-open.after.md` (в пункте 6). Порядок такой:

1. **Показать одним сообщением:** встречи и свободное время; дела на сегодня по порядку; раздел «Ждёт твоего решения»; раздел «Чек-лист дня»; из обзора — только раздел А (главное, риск, что нужно от пилота) со ссылкой на полный выпуск. Обзора нет или он не готов → одна строка с причиной. Вчерашнее здоровье сказать только в чате по `extensions/day-open.after.health-owner.md` (`YDAY` задать самому: вчерашняя дата), в план не писать (РП-469).
2. **Сверить план с обзором.** Дело, которое обзор требует от пилота сегодня, а в плане его нет, предложить добавить. Сам агент дел не добавляет: решает пилот. Исключение: в плане стоит «Обзор за сутки к сборке плана не вышел» или «прочитать не удалось», а теперь обзор есть → вместо этой строки внести в «Ждёт твоего решения» пункты «От тебя нужно» и ссылку на выпуск (правка по пункту 4).
3. **Спросить один раз.** Ответ на утреннее сообщение Камердинера уже есть (строка «ответ: …» в выводе блока) → не переспрашивать, показать его и предложить поправки по нему. Нажатая кнопка (строка «состояние: …») не ответ на вопрос «что изменилось». Ответа нет → «Что изменилось с вечера, какая мысль про день?».
4. **Внести поправки.** «Без изменений» → файлы не трогать. Есть изменения → правка идёт в отдельной копии: текущая сессия, если она уже держит копию DS-my-strategy, иначе сессия РП-577 (владелец планов) по `memory/protocol-open.md`. Правка списка дел дня меняет оба файла вместе:
   - `current/priorities.yaml`: список `today` в порядке пилота, не больше 5 РП; названо больше → спросить, что убрать;
   - `current/DayPlan <дата>.md`: таблица «План на сегодня», разделы «Ждёт твоего решения» и «☑️ Чек-лист дня». Остальные разделы не переписывать. Небольшое дело пилота (не РП) — строкой `- [ ] …` в «Чек-лист дня», вместо строки «Пока пусто»; сделанное отмечать `- [x]`. Раздела в плане нет → вставить сразу после «План на сегодня». Несделанные строки ночная программа сама перенесёт в следующий план. Правка только чек-листа `priorities.yaml` не меняет. Мысль пилота про день, которая не РП, — строкой «Сегодня важно: …» первой в разделе «План на сегодня».
5. **Проверить и опубликовать:** `python3 scripts/day-open-human-layout.py check "current/DayPlan <дата>.md"` в этой копии; отказ → исправить до публикации. Затем коммит изменённых файлов и `ds-publish.sh`.
6. **Закончить** (и при «Без изменений» тоже): выполнить раздел 8 «Emit day_plan_opened» из `extensions/day-open.after.md`, без него вечернее закрытие не запишет план дня; затем шаг 7e из SKILL.md (отметка дня); затем одной строкой: что изменено и с чего начать.

**Понедельник (`strategy_day`):** ночного плана дня нет, ответ будет `no`, дальше прежний порядок с планом недели.

## 0a-pre. Pull-on-Touch для индексных репо (WP-283 follow-up, 6 мая)

Перед scaffold — `git pull --rebase` для двух репо, чьи отчёты используются в светофоре. Иначе ложно-🟡 (локальная копия отстаёт, серверный отчёт уже в origin):

```bash
for repo in DS-agent-workspace; do
  dir="$IWE_WORKSPACE/$repo"
  if [ -d "$dir/.git" ]; then
    (cd "$dir" && git diff --quiet && git pull --rebase --quiet 2>/dev/null) || \
      echo "  ⚠ $repo: dirty или pull failed — данные potentially stale"
  fi
done
```

DS-my-strategy уже покрыт §2 п.4 платформенным правилом. DS-agent-workspace — отдельно потому что scaffold читает scheduler/feedback-triage отчёты ДО первого касания репо в сессии.

## 0a-stale. Архивация зависших DayPlan (WP-356, defense-in-depth)

> Выполнять ДО scaffold. Если Day Close не заархивировал вчерашний DayPlan — сделать это сейчас + записать флаг для alarm в after.md.
> Источник: peer-сессия 2026-05-29-04-day-open-two-defects.

```bash
TODAY=$(date +%Y-%m-%d)
cd "$HOME/IWE/DS-my-strategy"
# git ls-files: только файлы под git-контролем (идемпотентно при повторном запуске)
STALE=$(git ls-files current/ 2>/dev/null | grep -E "^current/DayPlan [0-9]{4}-[0-9]{2}-[0-9]{2}\.md$" | grep -v "current/DayPlan $TODAY\.md" || true)
if [ -n "$STALE" ]; then
  # while IFS= read -r: корректно обрабатывает пробелы в именах файлов
  while IFS= read -r f; do
    [ -n "$f" ] && git mv "$f" "archive/day-plans/"
  done <<< "$STALE"
  # Ограничить коммит только archive/day-plans/ — не захватывать чужой staged index
  git commit -- "archive/day-plans/" -m "archive(day-open): stale DayPlan before new open — Day Close incomplete"
  # Флаг для after.md: только базовые имена файлов
  echo "$STALE" | xargs -I{} basename {} > "/tmp/iwe-stale-dayplan-$TODAY.flag"
  echo "⚠️ Заархивированы зависшие DayPlan (Day Close был неполным)"
else
  echo "✅ current/: нет зависших DayPlan"
fi
```

## 0a. Scaffold (детерминированный каркас, БЛОКИРУЮЩЕЕ — WP-264 Ф2)

Сгенерировать болванку DayPlan со всеми 11 обязательными секциями + PENDING-маркерами:

```bash
DATE=$(date +%Y-%m-%d)
WEEK_NUM=$(date +%V)
DAYPLAN_FILE="$IWE_WORKSPACE/DS-my-strategy/current/DayPlan $DATE.md"
SCAFFOLD_TMP=$(mktemp)
if [ -e "$DAYPLAN_FILE" ]; then
  echo "План дня уже есть, каркас поверх него не пишу: $DAYPLAN_FILE"
  SCAFFOLD_EXIT=0
else
  bash "$IWE_WORKSPACE/scripts/day-open-scaffold.sh" "$DATE" > "$SCAFFOLD_TMP"
  SCAFFOLD_EXIT=$?
  if [ "$SCAFFOLD_EXIT" -eq 0 ]; then
    chmod 644 "$SCAFFOLD_TMP"
    mv -n "$SCAFFOLD_TMP" "$DAYPLAN_FILE" || echo "⚠️ План дня не записан: $DAYPLAN_FILE"
  elif [ "$SCAFFOLD_EXIT" -ne 2 ]; then
    echo "Каркас плана не собран (код $SCAFFOLD_EXIT), файл плана не создан"
  fi
fi
rm -f "$SCAFFOLD_TMP"
if [ "$SCAFFOLD_EXIT" -eq 2 ]; then
  echo "STRATEGY_DAY=true"
  echo "Сегодня strategy_day, DayPlan не создаётся (SKILL.md шаг 4). План в WeekPlan W${WEEK_NUM}. Пропустить шаги 1-7, перейти к compact dashboard на основе WeekPlan."
fi
```

**Если `STRATEGY_DAY=true`:** сразу вывести compact dashboard из WeekPlan без ожидания полного прогона SKILL.md шагов 1-7:

```bash
# compact dashboard для strategy_day (не зависит от полного Day Open)
WEEKPLAN="$IWE_WORKSPACE/DS-my-strategy/current/WeekPlan W${WEEK_NUM} $(date +%Y)-*.md"
KE_STATS=$(bash "$IWE_WORKSPACE/DS-my-strategy/scripts/ke-queue-stats.sh" --human 2>/dev/null || echo "| KE-очередь | ⚠️ | ke-queue-stats.sh недоступен |")
echo "--- Compact Dashboard (strategy_day) ---"
echo "$KE_STATS"
```

Далее — вывести compact dashboard по шаблону `memory/templates-dayplan.md` с данными из WeekPlan:
- **Вчера:** коммиты за вчера из всех репо (`git log --oneline --since=yesterday`)
- **Бюджет:** из WeekPlan frontmatter
- **ТОС:** из WeekPlan секция «Фокус»
- **План дня:** топ-3 РП из WeekPlan с `in_progress` или `pending`
- **Требует внимания:** KE SLA + любые 🔴 из IWE-светофора

**Что заполняет детерминированно (без LLM):**
- Помидорки (из `day-rhythm-config.yaml`)
- Видео (`find` за сегодня в директориях из конфига)
- Бот QA (выдержка из `DS-agent-workspace/scheduler/feedback-triage/$DATE.md`)
- IWE-светофор: Scheduler / template-sync / Scout / gate_log / Update IWE / Base repos (FPF/SPF/ZP behind count)
- Scout (находки + capture-кандидаты из `scout/results/YYYY/MM/DD/`)
- Итоги вчера: коммитов в N репо

**Остальные секции — `<!-- PENDING: X -->` маркеры** (заполнить в шагах 1-6 ниже):
- План на сегодня (синтез из WeekPlan + carry-over + budget_spread)
- Календарь (MCP `mcp__ext-google-calendar__list-events`)
- Здоровье бота smoke-tests (если запущены)
- Контент-план (из drafts/)
- Разбор заметок (категоризация fleeting-notes.md)
- Мир (RSS curl / WebSearch)
- Контекст недели (из WeekPlan)
- Итоги вчера: РП закрыто + ключевое (синтез из коммитов)
- Требует внимания (агрегация всех 🟡/🔴 из шагов 1-6)

**Архитектурный принцип** (Ф5 ADR будет): «Enforcement требует наблюдателя вне субъекта». Bash-скрипт — наблюдатель: гарантирует наличие 11 секций ДО того, как Claude начнёт синтез. Claude не может «сократить» структуру, может только заполнять PENDING.

## 0b-ke. Override для шага 5e: KE-очередь (БЛОКИРУЮЩЕЕ)

**Единственный источник данных KE SLA — `ke-queue-stats.sh`.** Не считать вручную через grep/find никогда.

Fallback при недоступности скрипта (exit != 0 или команда не найдена):
```bash
KE_STATS=$(bash "$IWE_WORKSPACE/DS-my-strategy/scripts/ke-queue-stats.sh" --human 2>/dev/null)
if [ -z "$KE_STATS" ]; then
  echo "| KE-очередь | ⚠️ | ke-queue-stats.sh недоступен — данные KE отсутствуют |"
fi
```

**При недоступности скрипта:**
- Записать в DayPlan: «KE-очередь: данные недоступны (ke-queue-stats.sh не запустился)»
- НЕ считать файлы через grep/find самостоятельно
- НЕ использовать цифры из предыдущего DayPlan как «приблизительные»

**Почему запрет ручного подсчёта:** ручной grep захватывает файлы с `defer_until`, которые скрипт корректно исключает. Результат — завышенный count и завышенный oldest_age_days.

## 0b. Работа с PENDING-маркерами (шаги 1-6)

Шаги 1-6 SKILL.md → дополнение PENDING-маркеров через Edit. Не переписывать файл целиком.

**Паттерн:** каждый шаг 1-6 SKILL.md → Edit(old=`<!-- PENDING: X -->`, new=реальное содержимое).

**Финальная проверка перед commit (шаг 7c):** `grep -c '<!-- PENDING:' DayPlan*.md` должно быть `0`. Если >0 — заполнить оставшиеся PENDING (либо явно «нет данных», но не оставлять PENDING-маркер).

## Связь

- Скрипт: [scripts/day-open-scaffold.sh](../scripts/day-open-scaffold.sh)
- WP-264: [DS-my-strategy/inbox/WP-264-day-open-enforcement.md](../DS-my-strategy/inbox/WP-264-day-open-enforcement.md)
- Hook валидации: [.claude/hooks/protocol-artifact-validate.sh](../.claude/hooks/protocol-artifact-validate.sh)
- SKILL: [.claude/skills/day-open/SKILL.md](../.claude/skills/day-open/SKILL.md) шаг 0
