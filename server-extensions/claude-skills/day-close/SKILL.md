---
name: day-close
description: "Протокол закрытия дня (Day Close). Алиас для /run-protocol close day — симметрия с /day-open."
argument-hint: ""
version: 1.3.0
layer: L1
status: active
triggers:
  slash: [/day-close]
  phrases:
    - "закрывай день"
    - "закрой день"
    - "день закончен"
    - "скилл закрытие дня"
routing:
  executor: haiku
  deterministic: false
agents: single
interaction: multi-step
gates_required: []
gates_enforced: []
gates_rationale: "операционный скилл; WP Gate применим только при создании нового РП, не для операционных вызовов"
audience: user
runs_on: [claude, kimi, codex]
---

# Day Close (протокол закрытия дня)

> **Роль:** R1 Стратег. **Бюджет с пилотом: ~3 мин** (ретро + приоритеты) + **полное закрытие агент доводит один** (~10 мин, без пилота).
> **Принцип (DP.D.288, WP-484 30.07 — быстрое закрытие ≠ полное закрытие):** быстрое закрытие происходит быстро ДЛЯ ПИЛОТА — короткий свод + рефлексия, не механика. Полное закрытие агент делает сам сразу после, архивирует, пилот видит на следующий день/по запросу.
> **Принцип:** SKILL.md = L1 платформенный файл. Пользователь не редактирует напрямую — только через `extensions/`.

## When to use

Протокол закрытия дня (Day Close). Алиас для /run-protocol close day — симметрия с /day-open.

## БЛОКИРУЮЩЕЕ: пошаговое исполнение

Day Close = протокол. Исполнять ТОЛЬКО пошагово, со списком задач клиента (TaskCreate/TaskUpdate; в старых версиях клиента — TodoWrite).
**Шаг 0 — ПЕРВОЕ действие:** создать список задач ТОЛЬКО для Части А (все шаги до «Ты свободен» включительно) — пилот не должен видеть механику Части Б раньше хендоффа (принцип DP.D.288 выше).
**Сразу после «Ты свободен»:** одним пакетом завести в списке задач все шаги Части Б — теперь можно, пилот уже свободен.
Каждый шаг алгоритма → отдельная задача (pending → in_progress → completed).
Переход к следующему — ТОЛЬКО после отметки текущего. Шаг невозможен → blocked (не пропускать молча).

## Algorithm

### 0. Extensions (before) [[narrative]]
Загрузить: `bash .claude/scripts/load-extensions.sh day-close before`. Exit 0 → `Read` каждый файл из вывода (alphabetic) → выполнить как первые шаги. Exit 1 → пропустить. Поддерживает `extensions/day-close.before.md` И `extensions/day-close.before.<suffix>.md`.

### 0.5. Изолированная копия и housekeeping-сессия Day Close [[gate]]
Day Close — кросс-РП инфраструктурная операция. С 03.10.2026 (WP-530, решение пилота) шаги 1-15 идут **в изолированной копии, нарезанной от origin/main**, а не в общем каноническом чекауте: канон под freeze (WP-520) отстаёт от origin и несёт чужую работу, а правки закрытия дня (`git mv` DayPlan, WeekPlan, WeekState, priorities) раньше оставляли в нём расходящееся дерево, из-за чего сторож синка падал каждые 20 минут (02-03.10: 129 сбоев подряд).

**Правило корня.** Все изменения планов, карточек и итогов выполняются в `$GOV_REPO_ROOT`. Относительные пути `DS-my-strategy/…` ниже означают этот корень. Переход к каноническим правкам при ошибке подготовки запрещён.

**Правило путей записи (РП-561 Ф32, 27.10, пир-сессия `2026-10-27-22-wp561-f32-day-close-paths`).** Инструмент Edit/Write не раскрывает переменные оболочки и не знает, куда ведёт путь. Поэтому ПЕРЕД КАЖДОЙ записью файла репозитория планов (Edit, Write, перенос) выполнить в том же шаге, после префикса `--context`, проверку реального каталога и подставлять в Edit/Write только выведенный ею абсолютный путь; значение не пересчитывать и не подменять после проверки:
```bash
GOV_REAL=$(realpath "${GOV_REPO_ROOT:?}") && ISO_REAL=$(realpath "$HOME/IWE/.iwe-runtime/isolated-worktrees") && CANON_REAL=$(realpath "$HOME/IWE/DS-my-strategy") && case "$GOV_REAL/" in "$ISO_REAL"/*) [ "$GOV_REAL" != "$CANON_REAL" ] ;; *) false ;; esac || { echo "STOP: корень копии не проверен"; exit 1; }
printf '%s\n' "$GOV_REAL"
# целевой файл не выходит за копию (символические ссылки и «..» разрешаются):
TARGET_REAL=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$GOV_REAL/<относительный путь файла>") && case "$TARGET_REAL/" in "$GOV_REAL"/*) ;; *) echo "STOP: цель вне копии"; exit 1 ;; esac
printf '%s\n' "$TARGET_REAL"
```
Писать ровно в выведенный `TARGET_REAL` (не в исходный путь). Проверка не прошла (пусто, канон, символическая ссылка на канон, цель вне копии) → СТОП, ничего не писать, сообщить пилоту. Граница правила: оно защищает от ошибки агента (пустая переменная, путь от канона, ссылка), а не от замены каталога другим процессом между проверкой и записью и не от жёсткой ссылки на файл канона; такую гарантию даст только записывающий механизм с проверкой при открытии файла (по образцу `wp-context-guarded-edit` для карточек РП) — отдельная работа, не часть этого правила. Дальше в шагах «`$GOV_REPO_ROOT/...`» значит этот проверенный абсолютный путь; путь вида `DS-my-strategy/...` без корня копии в общий каталог не использовать.

**Граница мостика (РП-561 Ф32).** Записи своего запуска закрытия дня идут через `IWE_LEDGER_WRITE_DIR` во внешнюю очередь, а чтение старой истории пока использует `IWE_LEDGER_DIR`. Закреплённый помощник связывает родной идентификатор с очередью; перед завершением `--finish` требует подтверждение публикации её стабильного снимка. Поздние хуки той же сессии сохраняют привязку и отдельно публикуют свои записи. Маршрут только для своего запуска; остальные производители и читатели не объявлены перенесёнными. `$IWE_OPEN_SESSIONS_LOG` указывает на снимок открытых сессий в изолированной копии; `day-close.sh` пишет `exocortex/` и `current/sessions-today.md` туда же. Успешный `--finish` сохраняет эти выходы в `.iwe-runtime/day-close-backups/` вне удаляемых рабочих копий и обновляет указатель последнего завершённого снимка. Штатное восстановление без явного пути читает этот снимок; после отказа или отмены можно проверить сохранённую копию: `bash ~/IWE/FMT-exocortex-template/scripts/restore-from-exocortex.sh "$DAY_CLOSE_WORKTREE" --dry-run`.

**Владение запуском.** После успешного `--prepare` сохранить токен из вывода как неизменяемое значение этой сессии. Во всех командах ниже вместо `<токен из шага 0.5>` подставлять именно его, не перечитывать новый токен из общего файла. `--context` проверяет владельца, ветку и принадлежность копии репозиторию; только затем возвращает окружение. В новом Bash-вызове сначала выполнить этот префикс, в том числе перед одиночными командами из текста. При отказе остановить затронутый шаг. Для Edit/Write использовать корень из последней успешной проверки и проверить владение непосредственно перед записью. Дата `$IWE_CLOSE_DATE` фиксируется при подготовке и не меняется после полуночи.

**Кто закрывает день (WP-484 Ф325, решение пилота 20.11: закрытие дня может вести любой агент).** Агент подставляет своё имя вместо `<имя агента>`: `claude-code`, `codex`, `kimi`, `hermes` или `grok`. Claude Code и Codex берут номер беседы из своего окружения. У Кими, Гермеса и Грока его нет: агент передаёт номер своей открытой сессии (`IWE_SESSION_ID`, тот же порядок, что при закрытии сессии в `memory/protocol-close.md`), а без открытой сессии команда создаёт номер сама. Номер нужен только при подготовке; дальше владение подтверждает токен. Дальнейшие шаги берут имя агента из подготовленного окружения (`$DAY_CLOSE_NATIVE_RUNTIME`), заново его не подставлять.

```bash
bash ~/IWE/scripts/day-close-step-log.sh start 0.5
DC_AGENT='<имя агента>'
case "$DC_AGENT" in
  claude-code) [ -n "${CLAUDE_CODE_SESSION_ID:-}" ] || { echo 'STOP: номер беседы Claude Code не передан в shell'; exit 1; } ;;
  codex) [ -n "${CODEX_THREAD_ID:-}" ] || { echo 'STOP: номер беседы Codex не передан в shell'; exit 1; } ;;
  kimi|hermes|grok) export IWE_SESSION_ID="${IWE_SESSION_ID:-$(python3 -c 'import uuid; print(uuid.uuid4())')}" || exit 1 ;;
  *) echo "STOP: неизвестный агент закрытия дня: ${DC_AGENT}"; exit 1 ;;
esac
export IWE_AGENT="$DC_AGENT"
DCI=$(mktemp) || exit 1
if ! git -C "$HOME/IWE/DS-my-strategy" fetch -q origin main ||
   ! git -C "$HOME/IWE/DS-my-strategy" show origin/main:scripts/day-close-isolated.sh > "$DCI" ||
   ! grep -q 'MODE=context' "$DCI"; then
  rm -f "$DCI"
  echo 'STOP: не удалось получить обёртку с проверкой владельца'
  exit 1
fi
bash "$DCI" --prepare
RC_PREP=$?
rm -f "$DCI"
[ "$RC_PREP" -eq 0 ] || exit "$RC_PREP"
# Здесь агент сохраняет токен из вывода --prepare и подставляет его ниже.
DC_CONTEXT=$(bash "$HOME/IWE/.iwe-runtime/day-close-interactive.sh" --context '<токен из шага 0.5>') || exit 1; eval "$DC_CONTEXT"
```

Для Кими открой служебную отметку отдельным вызовом, как указано в разделе «Служебная отметка в Кими» после шага 15в. Для остальных агентов выполни следующий блок. Затем выполни `bash ~/IWE/scripts/day-close-step-log.sh end 0.5`.

```bash
(cd "$GOV_REPO_ROOT" && IWE_AGENT="$DAY_CLOSE_NATIVE_RUNTIME" bash "${IWE_SCRIPTS:-$HOME/IWE/scripts}/session-guard.sh" open --housekeeping day-close --agent "$DAY_CLOSE_NATIVE_RUNTIME") || exit 1
```

Незавершённый запуск продолжать через `--context` с исходным токеном, не вызывать повторный `--prepare`. Возраст замка не прекращает владение. Осознанная отмена: `bash "$DAY_CLOSE_WRAPPER" --abort "$DAY_CLOSE_LOCK_TOKEN"` после проверки контекста. Она сохраняет **всю** копию и ветку на прежнем месте, включая исключённые Git файлы и неопубликованные коммиты; освобождаются только состояние интерактивного запуска и замок. При утерянном токене или замке — восстановление по сохранённым данным, без удаления ветки.

**Существующий запуск старой версии:** завершить или отменить той версией обёртки, которая его подготовила; новый `--context` не считается подтверждением старого контекста. Не удалять vars/ветку для обхода отказа.

### 0.6. Git-lock против гонки двух закрытий (WP-484 Ф2) [[gate]]

> Инцидент 17.07: сервер (tsekh-1) и пилот вручную закрыли один день независимо, разъезд обнаружился только на commit+push. Применяется одинаково к обоим путям закрытия — серверный `run_claude day-close` (диспетчер `scheduler.sh`) заходит в этот же SKILL.md, отдельно патчить `scheduler.sh` не нужно.

```bash
DC_CONTEXT=$(bash "$HOME/IWE/.iwe-runtime/day-close-interactive.sh" --context '<токен из шага 0.5>') || exit 1; eval "$DC_CONTEXT"
bash ~/IWE/scripts/day-close-step-log.sh start 0.6
bash {{HOME_DIR}}/IWE/scripts/day-close-lock.sh acquire || exit $?
bash ~/IWE/scripts/day-close-step-log.sh end 0.6
```

- Exit 0 → лок взят (закоммичен и запушен маркер `day-close-start: YYYY-MM-DD`), продолжать к шагу 1.
- Exit 1 → день уже закрыт сегодня (найден финальный коммит `day-close:`) — **остановиться немедленно**, сохранить подготовленную копию и housekeeping-сессию до разбора (продолжение через `--context`, отмена через `--abort` после учёта результатов), сообщить пилоту «день уже закрыт», не выполнять шаги 1-16 повторно.
- Exit 3 → кто-то закрывает день прямо сейчас (свежий, <30 мин, маркер `day-close-start:` от другого агента/хоста) — **остановиться**, сохранить подготовленную копию и housekeeping-сессию до разбора (продолжение через `--context`, отмена через `--abort` после учёта результатов), сообщить пилоту кем и когда, предложить подождать или проверить вручную.
- Exit 2 → git-операция не удалась (сеть/конфликт) — не считать день закрытым, сообщить пилоту причину, предложить повтор. Housekeeping-семафор не закрывать — повторный `acquire` пойдёт в рамках той же сессии.

> **Замок рабочее дерево не трогает (WP-484, 05.09).** Метка собирается пустым коммитом поверх свежего `origin/<branch>` и пушится прямо туда; ни stash, ни rebase, ни checkout не выполняются. Прежняя версия ради того же результата прятала в stash всё дерево и трижды за вечер стёрла незакоммиченную работу параллельных сессий. Побочный эффект «замок заодно подтягивает канон» снят сознательно: под freeze канон отстаёт по замыслу, публикация идёт через `ds-publish.sh`.

---

## ЧАСТЬ А. Быстрое закрытие (с пилотом, ~3 мин)

> **DP.D.288.** Единственная цель этой части — короткий свод + рефлексия пилота. Никакой механики здесь не считается и не пишется (кроме самого свода из уже готовых данных) — механика вся в Части Б, без пилота.

### 1. Предварительный свод дня [[narrative]]

```bash
for repo in $(ls {{HOME_DIR}}/IWE/); do
  if [ -d {{HOME_DIR}}/IWE/$repo/.git ]; then
    commits=$(git -C {{HOME_DIR}}/IWE/$repo log --since="today 00:00" --oneline --no-merges 2>/dev/null \
      | grep -vE "^(docs|chore|ci|style|perf|test)(\\(|:| )" \
      | grep -vE "memory/|\.claude/rules/|template-sync|backup|reindex" \
      || true)
    [ -n "$commits" ] && echo "=== $repo ===" && echo "$commits"
  fi
done
```

Показать пилоту 3-5 строк: что сделано сегодня (не таблицу статусов РП — та собирается в Части Б без него). Начать с подписи: **«Предварительный свод дня — снимок для рефлексии, не итоговые цифры»**. Это ранний снимок накопленного, который стимулирует рефлексию (DP.D.288); окончательные цифры и проверки появятся только после Части Б.

**Свод по направлениям недели (РП-561 Ф15, 16.09 — живая находка 15.09: итоги были перечислены вперемешку, а не по направлениям, потому что состояние недели собиралось только в Части Б, когда пилот уже ушёл).** Генератор — reflex-скрипт без LLM, <1 с, свод из уже готовых данных (DP.D.288 не нарушается; канонический перегон остаётся шагом 5g):
```bash
DC_CONTEXT=$(bash "$HOME/IWE/.iwe-runtime/day-close-interactive.sh" --context '<токен из шага 0.5>') || exit 1; eval "$DC_CONTEXT"
WS="${GOV_REPO_ROOT:?}/current/WeekState W$IWE_CLOSE_WEEK.md"
if python3 ${GOV_REPO_ROOT:?}/scripts/day-close-weekstate-fill.py \
     --governance-repo ${GOV_REPO_ROOT:?} --for-date "$IWE_CLOSE_DATE" >/dev/null 2>/tmp/weekstate-fill.err; then
  grep -E '^(📅|📊|⚠️|🗓️)' "$WS"
else
  echo "состояние недели не пересчиталось: $(tail -1 /tmp/weekstate-fill.err)"
fi
```
Показать пилоту эти строки **дословно** сразу после свода коммитов (по направлениям, вне направлений, отношение к ограничению недели, даты) — рефлексия идёт по направлениям. Генератор упал → показать строку «не пересчиталось…», НЕ цитировать вчерашний файл как сегодняшний; пустой grep при успешном прогоне → «направления недели в плане не заданы».

### 2. Единый блок вопросов (WP-484 Ф36, 01.08 — было 2 отдельных хода пилота, слито в один) [[gate]]

> Раньше ретро (шаг 2) и приоритеты+часы (шаг 3) были двумя отдельными ожиданиями ответа пилота подряд — два раунд-трипа вместо одного. Объединение не меняет, ЧТО спрашивается и куда пишется — только сколько раз пилот отвечает.

Подсказка активных РП, чтобы пилот не вспоминал номера вручную:
```bash
DC_CONTEXT=$(bash "$HOME/IWE/.iwe-runtime/day-close-interactive.sh" --context '<токен из шага 0.5>') || exit 1; eval "$DC_CONTEXT"
grep -oE "WP-[0-9]+" "${GOV_REPO_ROOT:?}/current/DayPlan $IWE_CLOSE_DATE.md" 2>/dev/null | sort -u | head -10
```

**Список объявленных бесед дня (РП-561 Ф78, протокол слотов РП-151 Ф27; окно сбора 17.11–01.12.2026).** Беседы дня по журналу объявлений ритуала — показать пилоту перед вопросами. Это неполный источник: отрезков времени, бесед без ритуала и ответов на ритуал в нём нет, полную таблицу протокола собирает РП-151:
```bash
DC_CONTEXT=$(bash "$HOME/IWE/.iwe-runtime/day-close-interactive.sh" --context '<токен из шага 0.5>') || exit 1; eval "$DC_CONTEXT"
python3 - "$HOME/IWE/.iwe-runtime/intent-declarations" "$IWE_CLOSE_DATE" <<'PY'
import datetime, json, pathlib, sys
source = pathlib.Path(sys.argv[1])
if not source.is_dir():
    print(f"журнал объявлений недоступен ({source}) — список бесед неизвестен")
    sys.exit(0)
rows = []
for path in source.glob("*.json"):
    try:
        rec = json.loads(path.read_text(encoding="utf-8"))
        at = datetime.datetime.fromisoformat(str(rec["declared_at"]).replace("Z", "+00:00")).astimezone()
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as exc:
        print(f"пропущена запись {path.name}: {exc}", file=sys.stderr)
        continue
    if at.date().isoformat() == sys.argv[2]:
        ritual = rec.get("ritual")
        text = ritual.get("text") if isinstance(ritual, dict) else None
        rows.append((at.strftime("%H:%M"), str(rec.get("intent", "?")), str(rec.get("agent", "?")), str(text or "")[:70]))
for row in sorted(rows):
    print(" | ".join(row))
print(f"бесед с объявленным ритуалом: {len(rows)}")
PY
```
Ноль бесед или недоступный журнал не доказывают, что бесед не было: показать вывод как есть и задать вопросы всё равно. Список — подсказка для ответа, не итог: пилот подтверждает его или поправляет.

**Выбор на завтра — предложение агента.** Предложить 1–3 пункта (РП или потребность) по таблице дня, плану дня и переносу; первый = важнее всего. **Если завтра понедельник** — пунктов не предлагать, спросить открыто «что завтра в выборе?» (решение пилота 20.11, РП-151 Ф28). Вид выбора (`offered`/`open`) запомнить для записи.

Задать ОДНИМ сообщением (не отдельными ходами), рефлексия по-прежнему обязательна (решение пилота 30.07, CONCEPT-night-cycle.md §22), остальное — можно пропустить по отдельности:
- «Что сегодня сработало хорошо? Что не сработало, какой был затык?»
- «Список бесед выше верен? Было ли, что внимание уходило, и вы возвращались сами?»
- «Был ли сегодня серьёзный сбой — работа остановилась или день пришлось перепланировать? Если да: примерно когда и когда вернулись к работе»
- «Продуктивное состояние сейчас по шкале 0–5»
- (только если вчера на закрытии названа цель на сегодня) «Вчера вы назвали цель: уровень N для задачи X — вышли на него?»
- «Выбор на завтра: предлагаю <1–3 пункта> — подтвердить, поправить или назвать своё» (в воскресенье — «что завтра в выборе?»). Слово «фокус» пилоту не писать: «фокус дня» — блок Визионера (РП-622), это другое (РП-561 И-19)
- «Нужен ли завтра для какой-то задачи определённый уровень состояния? Если да: "уровень N для задачи X"»
- «Часы саморазвития сегодня (0/0.5/1/2/3/4 или свой ответ) — или "пропустить"»

Дождаться ОДНОГО ответа пилота на всё сразу (по пунктам или общей фразой — разобрать по смыслу, не требовать строгого формата). Пустой ответ на рефлексию — записать «нет ответа», не пропускать вопрос молча.

Разнести ответы по получателям (объединение сообщения не объединяет хранилище):

**1. Ретро → ledger:**
```bash
python3 -c "import json,sys; print(json.dumps(sys.argv[1]))" "<ответ на вопрос 1>" # экранирование
```
```bash
DC_CONTEXT=$(bash "$HOME/IWE/.iwe-runtime/day-close-interactive.sh" --context '<токен из шага 0.5>') || exit 1; eval "$DC_CONTEXT"
RETRO_JSON="{\"subtype\": \"preclose_retro\", \"retro_worked\": <экранированный ответ 1>, \"retro_failed\": <экранированный ответ 2>}"
bash ${GOV_REPO_ROOT:?}/scripts/ledger-append.sh day "$IWE_CLOSE_DATE" pilot_answer "$RETRO_JSON" day-close
```
Формулировка и поля идентичны `scripts/day-preclose.sh` — тот же скрипт остаётся терминальным запасным путём.

**2. Приоритеты → `$GOV_REPO_ROOT/current/priorities.yaml`** (пропущено пилотом → файл не трогать; Day Open покажет stale-предупреждение при устаревании ≥3 дня):
```yaml
# Утренние приоритеты на сегодня — обновлять вечером или утром
# Порядок = убывающий приоритет (первый = самый важный)
# Пустой список = fallback на вчерашний перенос в Day Open
last_updated: "YYYY-MM-DD"
today:
  - WP-NNN
  - WP-MMM
```
**В `today` не больше 5 РП** (решение пилота 23.11, РП-561 Ф62; табло дня читает именно этот файл и отдельной строкой сообщает о превышении). Пилот назвал больше пяти → не записывать шестой и далее, а спросить, что убрать или оставить, и записать ровно выбранные пять.

`last_updated` = завтрашняя дата (`python3 -c 'import datetime, os; print(datetime.date.fromisoformat(os.environ["IWE_CLOSE_DATE"]) + datetime.timedelta(days=1))'`). Добавить файл в список изменений для коммита на шаге 15 (если перезаписывался).

**3. Часы саморазвития (WP-310 Ф13c) → подсказка боту, не файл.** Пропущено пилотом → пометить «не записано», не блокировать. Иначе — подсказать команду `/slot N` в @aist_pilot_me или @aist_me_bot (handler пишет slot_logged event с source='self_report_daily').

**4. Сверка дня, состояние, сбой и выбор на завтра → ledger (РП-561 Ф77/Ф78, потребитель РП-151).** Одно событие `pilot_answer` с `subtype: slot_day_check`. Пропущенный ответ — `null` («нет данных»), не 0 и не «нет»; ответы пилота — дословно. Фокус на завтра из этого же ответа идёт и в `priorities.yaml` (п. 2), если в нём есть номера РП. JSON записать инструментом записи файлов (не через оболочку: в ответах кавычки и `$`) в `${TMPDIR:-/tmp}/day-close-slot-check-<дата>.json`:
```json
{"subtype": "slot_day_check", "for_date": "<IWE_CLOSE_DATE>",
 "conversation_list": "confirmed|corrected|no_answer", "conversation_list_correction": null,
 "attention_return": "<ответ дословно>",
 "failure": {"occurred": "yes|no", "at": "HH:MM", "returned_at": "HH:MM", "note": "<дословно>"},
 "state_evening": 3, "state_goal_result": null,
 "focus_next": {"for_date": "<завтра>", "stage": "evening_preliminary", "choice": "offered|open", "offered": ["WP-N"],
                "answer": "confirmed|corrected|own|no_answer", "items": ["WP-N"]},
 "state_goal_next": {"level": 4, "task": "<X>"}}
```
Пропуск вопроса целиком — `null` у всего поля (`failure: null`, `attention_return: null`, `state_evening: null`): молчание не превращать в «нет». `focus_next` при пропуске остаётся объектом с `answer: no_answer` (предложенное сохраняется). `conversation_list: confirmed` — пилот подтвердил список объявленных бесед, не полную таблицу протокола. Выбор на завтра — вечерний, предварительный (`stage: evening_preliminary`): утреннее подтверждение он не заменяет. `answer`: `confirmed` — принял предложенное без изменений; `corrected` — поправил; `own` — назвал своё (при открытом вопросе — всегда `own`); голое «да» на открытый вопрос невозможно. Цель на завтра, предложенная агентом и принятая без изменений, — `null`: шкала управления засчитывает только цель человека (РП-151, паспорт 10.5).
```bash
DC_CONTEXT=$(bash "$HOME/IWE/.iwe-runtime/day-close-interactive.sh" --context '<токен из шага 0.5>') || exit 1; eval "$DC_CONTEXT"
SLOT_FILE="${TMPDIR:-/tmp}/day-close-slot-check-$IWE_CLOSE_DATE.json"
SLOT_JSON=$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1], encoding="utf-8")), ensure_ascii=False))' "$SLOT_FILE") || exit 1
bash ${GOV_REPO_ROOT:?}/scripts/ledger-append.sh day "$IWE_CLOSE_DATE" pilot_answer "$SLOT_JSON" day-close
```
Цель на сегодня для вопроса «вышли на него?» — поле `state_goal_next` вчерашнего события `slot_day_check` (журнал дня за вчера); не нашлось — вопрос не задавать, `state_goal_result: null`. Утренней отметки состояния в этом шаге нет: открытие дня идёт без разговора с пилотом (решение о месте утреннего вопроса — РП-561 Ф78).

### 3. «Ты свободен» [[gate]]

Сказать пилоту: **«Ты свободен, дальше довожу закрытие дня сам»** — и продолжить Часть Б (governance-batch, архивация, метрики, верификация, коммит) без дальнейшего участия пилота. Записать факт передачи в ledger:

```bash
DC_CONTEXT=$(bash "$HOME/IWE/.iwe-runtime/day-close-interactive.sh" --context '<токен из шага 0.5>') || exit 1; eval "$DC_CONTEXT"
bash ${GOV_REPO_ROOT:?}/scripts/ledger-append.sh day "$IWE_CLOSE_DATE" conversational_close_done '{"source":"interactive-skill","handoff":"pilot_free"}' day-close --dedup-by-kind
```
`--dedup-by-kind` (РП-561 Ф91): в воскресенье ту же отметку может раньше записать закрытие недели — одна отметка на день, повтора нет.

---

## ЧАСТЬ Б. Полное закрытие (агент один, без пилота)

> Всё, что ниже, — существующий состав Day Close без единого удалённого шага (WP-484, исправление 30.07 — night-cycle-day.sh/day-close-mechanical.sh покрывают ТОЛЬКО архивацию DayPlan + чистку open-sessions.log + index-health, не весь governance-batch; удалять остальное значило бы тихо терять WP-REGISTRY-синк, Linear-синк, бэкапы, мультипликатор). Разница с прежним порядком — только в том, что пилот уже свободен и не ждёт.
> Нумерация ниже намеренно продолжает старую (5, 6, 7...) — «шаг 4» не существует (Ф36, 01.08 — старые шаги 2+3 слиты в один «2», Часть Б не перенумерована во избежание рассинхрона перекрёстных ссылок между файлами).

### 5. Governance batch

**5a.** `bash ~/IWE/scripts/day-close-step-log.sh start 2a` — Обновить WeekPlan (`$GOV_REPO_ROOT/current/Plan W{N}...`): статусы РП. **Grep по номеру РП** — обновить ВСЕ упоминания. `bash ~/IWE/scripts/day-close-step-log.sh end 2a` [[gate]]

**5b.** `bash ~/IWE/scripts/day-close-step-log.sh start 2b` — Обновить DayPlan `$GOV_REPO_ROOT/current/DayPlan YYYY-MM-DD.md`: статусы ВСЕХ строк (РП + ad-hoc). Done → зачеркнуть. Для строк с номером РП — сформировать список «РП → новый статус», затем по возрастанию номера вызывать `DC_CONTEXT=$(bash "$HOME/IWE/.iwe-runtime/day-close-interactive.sh" --context '<токен из шага 0.5>') || exit 1; eval "$DC_CONTEXT"; bash "${GOV_REPO_ROOT:?}/scripts/wp-status-patch.sh" <N> --dayplan-path "$GOV_REPO_ROOT/current/DayPlan $IWE_CLOSE_DATE.md" --dayplan-status <статус>` (WP-484 Ф14) вместо ручного Edit; ad-hoc строки без номера РП — по-прежнему Edit. Любой ненулевой exit — остановиться на этом РП, НЕ вызывать `end 2b`, зафиксировать номер и код ошибки, доисправить Edit-ом вручную; скрипт идемпотентен — после исправления безопасно повторить весь список с начала. `bash ~/IWE/scripts/day-close-step-log.sh end 2b` [[gate]]

**5c.** `bash ~/IWE/scripts/day-close-step-log.sh start 2c` — Обновить `$GOV_REPO_ROOT/docs/WP-REGISTRY.md`: статусы + даты + **done-форматирование**. Для того же списка «РП → новый статус» — вызывать `DC_CONTEXT=$(bash "$HOME/IWE/.iwe-runtime/day-close-interactive.sh" --context '<токен из шага 0.5>') || exit 1; eval "$DC_CONTEXT"; bash "${GOV_REPO_ROOT:?}/scripts/wp-status-patch.sh" <N> --dayplan-path "$GOV_REPO_ROOT/current/DayPlan $IWE_CLOSE_DATE.md" --registry-status <emoji>` (или `--done`, закрывая сразу оба файла одним вызовом, если РП завершён) вместо ручного Edit статуса; та же обработка сбоя, что в 5b (стоп без `end 2c`, фиксация, ручной фикс, безопасный повтор всего списка). Скрипт не создаёт зачёркивание — done-РП по-прежнему требует отдельного Edit: зачеркнуть номер, приоритет, название, репо, бюджет (`~~...~~`); снять bold с названия; эмодзи ✅ НЕ зачёркивать (см. `.claude/rules/formatting.md §Таблицы с РП`). Тильду внутри ячеек заменить (`~6.5h` → `6.5h`). `bash ~/IWE/scripts/day-close-step-log.sh end 2c` [[gate]]

**5d.** `bash ~/IWE/scripts/day-close-step-log.sh start 2d` — Обновить снимок открытых сессий в проверенной копии: `bash "$DAY_CLOSE_WRAPPER" --refresh-sessions "<токен из шага 0.5>"`. Обёртка повторно проверяет владельца, рабочую копию и каталог назначения. При ошибке остановиться и сохранить копию для повтора. Не удалять строки из общего журнала по дате: открытые сессии определяются по действующим семафорам. `bash ~/IWE/scripts/day-close-step-log.sh end 2d` [[gate]]

**5d.1 Зависшие семафоры (WP-484 Ф207, 17.10).** `bash ~/IWE/scripts/stale-sessions-report.sh` — таблица открытых сессий старше 30 мин с причиной (`expired`/`invalid-timestamp`/`long-running-valid`). Непустой вывод → показать пилоту, решение close/renew по каждой строке — его, не авто-закрывать (возраст не доказывает смерть сессии, WP-484 Ф49). [[narrative]]

**5e.** Governance-синхронизация: новые репо/сервисы за день? → REPOSITORY-REGISTRY, navigation.md, MAP.002. Файл в репозитории планов — править в `$GOV_REPO_ROOT` и добавить в `DC_FILES`; файл в другом репозитории или в личной памяти — не править посреди закрытия в общем каталоге, записать в «Требует внимания». [[narrative]]

**5f. WeekReport — ФАКТЫ ДНЯ (новый шаг, ОПТ-5):** [[narrative]] Если Week Open завершена (есть WeekReport W{N}.md):
  - Открыть `$GOV_REPO_ROOT/current/WeekReport W{N} YYYY-MM-DD.md`
  - Добавить новый раздел `<details><summary><b>Итоги {День} {Дата}</b></summary>` **перед** `Итоги Пн-Вс` (в обратном порядке дат: сегодня → старше)
  - Содержимое: коммиты по репо, РП-статусы за день, carry-over блокеры
  - Формат: смотреть существующие разделы в WeekReport (таблицы, метрики, мультипликатор)
  - **Правило ОПТ-5:** WeekPlan содержит ТОЛЬКО намерения (план, carry-over на завтра), WeekReport содержит ТОЛЬКО факты (что было, коммиты, результаты)
  - **strategy_day (Пн без DayPlan):** Итоги пишутся в WeekReport как обычный день — только факты (РП-результаты, коммиты, мультипликатор). Плановые строки (`strategy_day → план живёт в WeekPlan`) в WeekReport НЕ копировать. Позиция в обратной хронологии: если Пн — ставить в конец (самый старый день недели).

**5g. Состояние недели по направлениям (WP-561 Ф14, 2026-09-15)** [[narrative]] — best-effort, не блокирует Close:
```bash
DC_CONTEXT=$(bash "$HOME/IWE/.iwe-runtime/day-close-interactive.sh" --context '<токен из шага 0.5>') || exit 1; eval "$DC_CONTEXT"
python3 ${GOV_REPO_ROOT:?}/scripts/day-close-weekstate-fill.py \
  --governance-repo ${GOV_REPO_ROOT:?} --for-date "$IWE_CLOSE_DATE" || \
  echo "WARN: WeekState не пересчитан — старая версия (если была) остаётся на диске, открытие дня покажет её устаревшей"
```
Перезаписывает `current/WeekState W{N}.md` (PIPE-17) — ноль LLM-вызовов, каждое поле копируется дословно из плана недели, дневного журнала и карточек РП («Осталось»). Плана недели без секции «Направления недели» → честный `generated_status: no-directions`, не ошибка. Читает и использует этот файл открытие следующего дня (`day-open-weekstate-render.py`, шаг 1e `day-open/SKILL.md`) — этим потребление файла не ограничивается.

**Обязательно и сегодня (РП-561 Ф15, 2026-09-16 — живая находка: 15.09 файл перегенерировался со строкой `⚠️` про 16 непривязанных РП, но пилот эту строку так и не увидел).** Строки `⚠️`/`🗓️` (и `📅`/`📊`) из только что перезаписанного `WeekState W{N}.md` цитируются ДОСЛОВНО (не пересказ, не «см. файл») в двух местах, куда пилот реально смотрит: (1) в Части А, шаг 1 — пилот ещё на связи; (2) в DayPlan «Итоги дня» (шаг 13з → 14a) — утром их подхватит Day Open («Направления сегодня» + «Требует внимания»). Сам шаг генерации остаётся `[[narrative]]`, но цитата проверяется машинно: `--verify-dayplan` (14a) сверяет каждую `⚠️`/`🗓️`-строку WeekState с `generated_for` = сегодня с архивным DayPlan, R23 (шаг 17, п.7) получает эти строки как вход.

**5h. WP Context Freshness (БЛОКИРУЮЩЕЕ).** [[gate]] `bash ~/IWE/scripts/day-close-step-log.sh start 2g`. 5a-5c обновляют трекеры (WeekPlan/DayPlan/REGISTRY) — статус-строку, не сам контекст-файл РП. Для каждого РП, тронутого хотя бы одной сессией сегодня (`grep "$IWE_CLOSE_DATE" ~/IWE/MC-sessions/00-index.md` (WP-526 Ф2) + одиночные Quick Close сессии за день): открыть `inbox/WP-N/WP-N.md` **точечно** (grep по номеру/дате сегодняшней сессии → Read с `offset` вокруг найденной строки, не весь файл целиком — для зонтичных РП полное перечитывание дорого, WP-484 peer-session 2026-07-18-13 находка), свериться с §4/§6 отчётов всех сегодняшних сессий по этому РП — суб-пункты, которые сессия закрыла или нашла уже закрытыми, должны быть отмечены done в контекст-файле, а не только в статус-строке трекера. Несколько сессий трогали один зонтичный РП за день → одно согласованное состояние на конец дня, не разрозненные пере-перезаписи. Source: [2026-07-09-17-close-actualization-gap](../../../MC-sessions/2026-07/2026-07-09-17-close-actualization-gap/report.md).

  **Guarded write (WP-530 Ф5 п.1, 17.08 peer-session с Kimi).** Отметку суб-пунктов done делать НЕ через Edit tool напрямую — через `day-close-5g-apply.sh`, иначе параллельная сессия, тронувшая тот же контекст-файл между Read и записью, теряет свою правку молча (живой прецедент — Ф2 самой карточки WP-530, 15.08):
  1. Сразу после Read (до формулирования правки) посчитать hash прочитанного файла: `DC_CONTEXT=$(bash "$HOME/IWE/.iwe-runtime/day-close-interactive.sh" --context '<токен из шага 0.5>') || exit 1; eval "$DC_CONTEXT"; shasum -a 256 "${GOV_REPO_ROOT:?}/inbox/WP-N/WP-N.md" | cut -d' ' -f1`.
  2. Собрать пары `{text, target_status}` по найденным суб-пунктам (текст — точная строка подпункта без чекбокса, ровно как она есть в файле; `target_status` — `"x"`).
  3. Один вызов на файл (все пары этого файла — одним batch, не по отдельности): `DC_CONTEXT=$(bash "$HOME/IWE/.iwe-runtime/day-close-interactive.sh" --context '<токен из шага 0.5>') || exit 1; eval "$DC_CONTEXT"; echo '{"pairs":[...]}' | bash ~/IWE/scripts/day-close-5g-apply.sh "${GOV_REPO_ROOT:?}/inbox/WP-N/WP-N.md" --expected-hash <hash из шага 1>`.
  4. Разобрать построчный JSON-вывод: `ok` — записано; `no-op`/`already_done` — суб-пункт уже был done (не твоя правка, но цель достигнута — не ошибка); `LINE_NOT_FOUND`/`LINE_AMBIGUOUS` — текст подпункта не нашёлся однозначно, перечитать файл заново и свериться с текстом вручную. Exit ≠ 0 у скрипта означает CONFLICT (файл изменился с момента Read — stderr содержит `expected_hash`/`actual_hash`/`file`) **или** хотя бы одну `error`-пару.
  5. При CONFLICT/error — НЕ повторять автоматически (LLM, перечитавший файл, не гарантированно воспроизводит ту же трансформацию — согласовано с Kimi явно, не retry). Зафиксировать через `capture_trace` (`wp_context_write_conflict`) и сообщить пилоту: какой файл, ожидался ли hash X, фактический Y, что именно не применилось — с выбором «продолжить Close без этого шага / перечитать вручную и повторить / прервать Close». Не импровизировать обход.

  `bash ~/IWE/scripts/day-close-step-log.sh end 2g`

### 6. Архивация [[gate]]

`bash ~/IWE/scripts/day-close-step-log.sh start 3`

- **DayPlan сегодняшнего дня** → `DC_CONTEXT=$(bash "$HOME/IWE/.iwe-runtime/day-close-interactive.sh" --context '<токен из шага 0.5>') || exit 1; eval "$DC_CONTEXT"; git -C "${GOV_REPO_ROOT:?}" mv "current/DayPlan $IWE_CLOSE_DATE.md" archive/day-plans/`. Если есть DayPlan'ы прошлых дней в `current/` (накопленный мусор) — заархивировать их тоже одной командой.

- **Done WP context files (WP-530 "Осталось после Ф9", 19.08 peer-session с Codex).** Голый `mv` обходил `wp-context-guarded-edit` (защиту от гонки, поставленную 17.08) — параллельная сессия, тронувшая тот же файл между чтением статуса и переносом, теряла свою правку молча. Для каждой реально существующей папки `inbox/WP-{N}/WP-{N}.md`, у которой `status: done` находится именно в первом YAML frontmatter-блоке файла (не в тексте карточки — иначе ложные совпадения на цитаты статуса), вызвать:
  ```bash
  DC_CONTEXT=$(bash "$HOME/IWE/.iwe-runtime/day-close-interactive.sh" --context '<токен из шага 0.5>') || exit 1; eval "$DC_CONTEXT"
  bash "$HOME/IWE/scripts/archive-done-wp.sh" --day-close {N}
  ```
  `archive-done-wp.sh` сам находит `inbox/WP-{N}/WP-{N}.md`, обновляет frontmatter, делает `git mv` через `wp-context-guarded-edit`. Уже заархивированные РП автоматически не подхватятся повторно — их папки физически отсутствуют в `inbox/` после переноса.
- Done РП → удалить строку из раздела «Текущая работа» MEMORY.md, **только пока этот раздел есть** (они уже в WP-REGISTRY и WeekPlan). Раздела нет (WP-589 Ф29 шаг 4) — ничего не делать и раздел не создавать заново: состояние РП живёт в реестре и карточках.

> Пока раздел «Текущая работа» есть, он хранит ТОЛЬКО активные РП (in_progress + pending). Done = удалить.
> Архивация DayPlan ОБЯЗАТЕЛЬНА: следующий Day Open читает carry-over из `archive/day-plans/DayPlan {вчера}.md` и предполагает, что `current/` чистый.

`bash ~/IWE/scripts/day-close-step-log.sh end 3`

### 7. Memory Drift Scan [[gate]]

`bash ~/IWE/scripts/day-close-step-log.sh start 4b`

> Страховочная сетка — ловит то, что не обновили в Quick Close сессий за день.
> Скан — только память этого рабочего места (`~/IWE/memory` — ссылка на неё): копии памяти другой машины в `~/.claude/projects/` (например, с Мака на Цехе) отсюда не исправить, они давали ежедневный шум (РП-484 И-22).

```bash
grep -nE "→ ждёт|ждёт|dep:|блокер|blocked:|остановлен|ждёт согласования" \
  {{HOME_DIR}}/IWE/memory/MEMORY.md 2>/dev/null
```

Для каждого найденного паттерна:
1. Определить номер РП (WP-NNN) из контекста строки
2. Найти WP-context: `ls DS-my-strategy/inbox/WP-{N}-*.md` (если заархивирован — `archive/wp-contexts/`)
3. Прочитать секцию «Что узнали» / «Осталось» / финальный статус
4. Если там есть признак закрытия (`DONE`, `РЕШЕНО`, `✅`, `починил`, `закрыт`, `снят`) рядом с тем же именем/системой → обновить MEMORY.md, анонс: *«Memory drift: [факт] устарел → обновлён»*
5. Если WP-context не найден → отметить в итогах: *«Memory drift: WP-N — context не найден, проверить вручную»*

Анонс при 0 изменениях: *«Drift-scan: проверено N паттернов, устаревших фактов не найдено»*

`bash ~/IWE/scripts/day-close-step-log.sh end 4b`

### 8. Index Health Check [[gate]]

`bash ~/IWE/scripts/day-close-step-log.sh start 4v`

> Ловит раздутие индекс-файлов (MEMORY.md, WP-REGISTRY.md, MAPSTRATEGIC.md, *-registry.md, *-index.md, *-catalog.md). Правило: [feedback_memory_index_discipline.md](../../../memory/feedback_memory_index_discipline.md) — шапки и колонки индексов = hook-строки, не дамп контекста.

```bash
DC_CONTEXT=$(bash "$HOME/IWE/.iwe-runtime/day-close-interactive.sh" --context '<токен из шага 0.5>') || exit 1; eval "$DC_CONTEXT"
python3 ${GOV_REPO_ROOT:?}/scripts/check-index-health.py
# Проверка сканирует ~/IWE целиком: пути DS-my-strategy в отчёте — это канон, находки по нему править ТОЛЬКО в копии ($GOV_REPO_ROOT/…), канон не править.
```

Для каждого FAIL/WARN в отчёте:
1. Открыть файл, посмотреть конкретные строки/ячейки из отчёта.
2. Диагностика: это дамп контекста (болезнь) или методологическая таблица (жанр)?
   - Дамп → перенести контекст в source-of-truth (inbox/WP-NNN-*.md, WeekPlan, отдельный `*-changelog.md`); в индексе — hook + ссылка.
   - Жанр (таблица-матрица, каталог доменных сущностей) → пометить в начале файла: `<!-- index-health: skip-cells -->` или `<!-- index-health: skip -->` с обоснованием в комментарии.
3. Если FAIL в Pack-файле — не чистить автоматически, это вопрос к владельцу домена (только пометить skip с обоснованием).

Анонс при 0 WARN/FAIL: *«Index-health: N файлов OK, M skip»*. При наличии — перечислить FAIL/WARN с кратким действием.

`bash ~/IWE/scripts/day-close-step-log.sh end 4v`

### 9. Lesson Hygiene [[gate]]

`bash ~/IWE/scripts/day-close-step-log.sh start 4-lessons`

- Новый урок за день? → сначала тематический файл `memory/lessons_*.md` (подробно), потом краткая строка-указатель в раздел «## Индекс» MEMORY.md, под подзаголовком без слов «HOT» и «Активные РП», ссылкой с голым именем файла (`[x.md](x.md)`) (подзаголовок со словом «HOT» не создавать: такой раздел программа очистки не трогает)
- Указатели в «Индексе» временны: синхронизация общей памяти убирает строку сама, когда заметка подтверждена в PD-memory; руками строки уроков не ротировать (WP-589 Ф29, решение пилота 14.12; прежний предел «≤8 уроков» и раздел «Уроки» отменены)
- В «Индексе» появился подзаголовок со словом «HOT»? → переименовать его в тёплый (например «Указатели»), чтобы очистка его снова видела

`bash ~/IWE/scripts/day-close-step-log.sh end 4-lessons`

### 10. Автоматические шаги [[gate]]

```bash
DC_CONTEXT=$(bash "$HOME/IWE/.iwe-runtime/day-close-interactive.sh" --context '<токен из шага 0.5>') || exit 1; eval "$DC_CONTEXT"
bash ~/IWE/scripts/day-close-step-log.sh start 5
(cd "${GOV_REPO_ROOT:?}" && python3 scripts/process-runner.py start day-close)
bash ~/IWE/scripts/day-close-step-log.sh end 5
```

Раннер проходит `scripts/processes/day-close.yaml` целиком за один вызов (оба шага — reflex, без паузы на пилота, WP-482 Ф4): `run-automated-steps` вызывает тот же `day-close.sh` (Linear sync, downstream sync, backup memory/+CLAUDE.md+AGENTS.md), но проверяет реальный результат по строке статуса в выводе, а не по exit-коду (`day-close.sh` его не выставляет) — `handlers/day-close-run.sh` ловит то, что раньше при голом вызове проходило молча как успех; затем `facts-digest-append` пишет `facts_digest` в леджер (дублирует шаг 11 ниже — безопасно, тот идемпотентен, не создаёт дубль записи).

Прочитать JSON-вывод раннера: `"status": "completed"` → всё прошло, продолжать. Другой статус (`waiting_input`/`blocked`, шаг `run-automated-steps` вернул `passed: false`) → пилота уже нет, ждать некого — записать деталь из карточки (`.results."run-automated-steps".detail`) в DayPlan «Требует внимания» и продолжить к шагу 11, не останавливая Часть Б.

> **Смена поведения (2026-07-31):** до этой правки шаг вызывал `day-close.sh` напрямую и не проверял результат вообще — сбой синка проходил молча. Решение о переносе на раннер согласовано 24.07 (WP-484.md, «Закрытие дня — НЕ переключать» — единственный тогда одобренный вариант: раннер только ВНУТРИ этого шага, остальные 19 шагов не трогать), отложено до снятия блокера (read-only копия файла) и с тех пор не доведено. Блокер снят (файл перестал быть read-only), правка внесена сейчас.

### 11. Facts Digest (ledger) — WP-484 Ф16.3 [[narrative]]

```bash
DC_CONTEXT=$(bash "$HOME/IWE/.iwe-runtime/day-close-interactive.sh" --context '<токен из шага 0.5>') || exit 1; eval "$DC_CONTEXT"
bash ~/IWE/scripts/day-close-step-log.sh start 5b
bash "${GOV_REPO_ROOT:?}/scripts/day-close-prepare.sh" --for-date "$IWE_CLOSE_DATE" || true
bash ~/IWE/scripts/day-close-step-log.sh end 5b
```

Записывает одно событие `facts_digest` в дневной ledger (`DS-my-strategy/machine/ledger/day-YYYY-MM-DD.yaml`) — источник данных для завтрашнего Day Open (шаг «4.3. Ledger render», `day-open-ledger-render-patch.py`, WP-484 Ф16.2). Место шага: сразу после автоматических шагов (10), потому что `day-close-prepare.sh` читает `linear=...` из свежего лога `day-close.sh` (шаг 10) и требует, чтобы данные по коммитам/сессиям за день уже устоялись. Идемпотентно (проверяет по факту в ledger, не по exit-коду) — повторный запуск в тот же день не создаёт дубль.

**Некритичный шаг (как и `14b. Rule Classifier` ниже):** `|| true` — сбой `day-close-prepare.sh` или недоступность `ledger-append.sh` НЕ блокирует остальной прогон Day Close. При сбое Day Open просто покажет честный PENDING вместо реальных данных вместо того, чтобы прогон остановился (CONCEPT-night-cycle.md §5: «сбой шага → Telegram + честный PENDING, не блокирует остальной прогон»).

### 12. Мультипликатор IWE [[gate]]

```bash
DC_CONTEXT=$(bash "$HOME/IWE/.iwe-runtime/day-close-interactive.sh" --context '<токен из шага 0.5>') || exit 1; eval "$DC_CONTEXT"
bash ~/IWE/scripts/day-close-step-log.sh start 6
# Сначала история дня через общий читатель (опубликованное + архив + буфер хоста,
# WP-530 Ф158), затем собственная очередь шага 11 поверх.
DAY_LEDGER_REL="day/${IWE_CLOSE_DATE:0:4}/${IWE_CLOSE_DATE:5:2}/day-$IWE_CLOSE_DATE.yaml"
DIGEST_JSON=$(python3 - "$IWE_LEDGER_WRITE_DIR/$DAY_LEDGER_REL" "$GOV_REPO_ROOT" "$IWE_CLOSE_DATE" <<'PY'
import json, pathlib, sys, yaml
gov = pathlib.Path(sys.argv[2])
sys.path.insert(0, str(gov / "scripts" / "lib"))
from ledger_path import read_ledger_document
try:
    documents = [read_ledger_document("day", sys.argv[3], str(gov / "machine" / "ledger"),
                                      str(gov / "archive" / "ledger"))]
except (OSError, ValueError, RuntimeError, yaml.YAMLError):
    raise SystemExit("STOP: журнал шага 11 не читается")
queue = pathlib.Path(sys.argv[1])
if queue.exists():
    try:
        documents.append(yaml.safe_load(queue.read_text(encoding="utf-8")))
    except (OSError, yaml.YAMLError):
        raise SystemExit("STOP: журнал шага 11 не читается")
digest = {}
# History first; this run's queue overlays only the fields it wrote.
for doc in documents:
    if not isinstance(doc, dict) or doc.get("schema") != "ledger/v1" or not isinstance(doc.get("events"), list):
        raise SystemExit("STOP: журнал шага 11 не читается")
    for event in doc["events"]:
        if not isinstance(event, dict):
            raise SystemExit("STOP: событие журнала повреждено")
        data = event.get("data")
        if event.get("kind") == "facts_digest" and isinstance(data, dict) and data.get("for_date") == sys.argv[3]:
            digest.update(data)
print(json.dumps(digest, ensure_ascii=False) if digest else "")
PY
) || exit 1
printf '%s\n' "${DIGEST_JSON:-digest не записан}"
```

> Условный шаг: если `params.yaml → multiplier_enabled: false` → пропустить.

**Шаг 0 (перед расчётом): прочитать, что уже посчитал шаг 11.** Взять `facts_digest` из вывода команды выше: история дня из опубликованного журнала, архива и буфера хоста (общий читатель), поверх неё собственная очередь шага 11. Повреждённый файл не заменять старым числом. `wakatime_h` — физическое время (скрипт сам берёт его из клиента или по API). `multiplier_estimated` — НЕ мультипликатор протокола, а приблизительная метрика покрытия: WakaTime / минуты событий `session_closed` с известной длительностью (события без длительности и ещё не закрытые сессии в знаменатель не входят). Показать пилоту оба числа с названиями и пометкой «покрытие N из M сессий». Digest не записан (шаг 11 не отработал) — написать это одной строкой и продолжить с пунктом 1 ниже.
**Правило «недоступно»:** писать «WakaTime недоступен» разрешено только после проверки по порядку: `facts_digest` → клиент → API (ключ не печатать, читать через `scripts/with-aist-env.sh`; само число часов показывать). Инцидент 01.10.2026: агент проверил один клиент и записал «не рассчитан», хотя шаг 11 уже записал `wakatime_h`.
**Часы сессии для бюджета** брать из карточки/ОРЗ-файла по содержанию, не из разницы времён семафора: сессия, открытая весь день при нескольких ходах, не равна долгой работе (РП-170, 01.10: 9 ч по семафору при 5 ходах).

**Алгоритм:**

1. **WakaTime** — физическое время за день:
   - Сначала CLI: `~/.wakatime/wakatime-cli --today` (CLI не в PATH, бинарник в `~/.wakatime/`)
   - Если CLI недоступен → **fallback Neon**: `SELECT payload->>'human_readable', payload->>'total_seconds' FROM learning.public.domain_event WHERE event_type='coding_time' AND account_id='{DT_USER_ID}' AND external_id='wakatime:{DT_USER_ID}:{YYYY-MM-DD}'`
   - Если Neon тоже пуст (данные синхронизируются ночью) → пометить «pending Neon» и пересчитать при следующей сессии
   - Поле: `payload->>'human_readable'` (напр. «9 hrs»); `total_seconds` для мультипликатора
2. **Бюджет закрыт — считать ПО ФАКТУ, не по букве плана** (БЛОКИРУЮЩЕЕ, урок 27 мая):
   - **Шаг 2.0 (обязательный prerequisite, WP-526 Ф2 — MC-sessions, не `<governance-repo>/sessions/`):** открыть `${IWE_SESSIONS_ROOT:-$HOME/IWE/MC-sessions}/00-index.md`, отфильтровать строки за сегодня (`grep "$IWE_CLOSE_DATE"`), составить полный список peer-сессий с числом ходов. Без этого расчёт занижен ×2. **Число ходов — не пересчитывать вручную**: `turns_count` уже посчитан в `meta.yaml` каждой сессии (`grep turns_count ~/IWE/MC-sessions/2026-MM/DD/2026-MM-DD-*/meta.yaml`) — брать оттуда (WP-484 peer-session 2026-07-18-13).
   - **Индекс неполон или отстаёт (найдено 25.08 — системная причина хронических повторных запросов «доделай мультипликатор»):** это НЕ повод занизить расчёт или отложить его. Обойти папки сессий напрямую: `find ~/IWE/MC-sessions/YYYY-MM/DD -maxdepth 1 -type d` (и то же на второй машине, если он есть) — индекс лишь удобный кэш, не единственный источник. Число ходов из `meta.yaml`, если он не финализирован (`turns_count: 0`, `end_time: ""`) — считать по факту файлов в папке сессии (`ls <session_dir>/*.md | wc -l`), не пропускать сессию.
   - done → полный бюджет (или пропорционально фазам для зонтичных)
   - partial → % выполнения × бюджет; **если сверхплановая работа в плановом РП** (например, план Ф1, реализовано Ф1+Ф7) — засчитывать ФАКТ, не плановый бюджет
   - not started → 0h
   - **ad-hoc peer-сессии (без РП-метки в DayPlan): оценка по числу ходов**, НЕ заглушка 0.25h:
     - 2-4 хода → 0.25-0.5h
     - 5-7 ходов → 0.75-1h
     - 8+ ходов → 1-1.5h
   - **Мелкие правки/чистки без peer-сессии** (бюджет «—» / merged) → 0.25h
3. **Мультипликатор дня** = Бюджет закрыт / WakaTime. Формат: `N.Nx`
4. **Sanity check (БЛОКИРУЮЩЕЕ — реально пересчитать в ЭТОМ ЖЕ проходе, не отложить).** Если получившийся мультипликатор <1.5x при дне с ≥10 peer-сессий, ИЛИ бюджет посчитан только по одному приблизительному методу (например голый `turns_count` без сверки с содержанием сессий) — это не готовый результат, это сигнал недосчёта. Пройтись по каждой крупной сессии (много ходов, несколько коммитов/деплоев, cold-review) и оценить бюджет по факту содержания её карточки/report.md, не только по числу ходов диалога — turns_count систематически занижает сессии с большим объёмом работы внутри одного хода (правки нескольких файлов, деплой на несколько машин, живые прогоны). Записать в DayPlan оба метода (быстрый по числу ходов + уточнённый по содержанию) для сравнения, но основной итог — уточнённый. «Пилота уже нет на связи» не освобождает от пересчёта: это доводится агентом в одиночку в Части Б, ровно как остальные шаги Дня Б. Урок: `lessons_multiplier_peer_sessions_uncounted.md`.

5. **Записать итог в журнал дня (БЛОКИРУЮЩЕЕ).** Без этого утреннее открытие дня показывает не итог, а авто-снимок скрипта (`multiplier_estimated`, «≈, снимок сессий»); `render-open.py` берёт «Мультипликатор (уточнённый)» только из поля `multiplier_final` (инцидент 01.10: шаг пропущен, исправлен задним числом). Команда (подставить дату и итоговое число пункта 3):
   ```bash
   bash ${GOV_REPO_ROOT:?}/scripts/ledger-append.sh day YYYY-MM-DD facts_digest '{"for_date":"YYYY-MM-DD","multiplier_final":N.N,"multiplier_final_source":"day-close-manual-recalc (бюджет по содержанию Xч / WakaTime Yч)","multiplier_final_written_at":"<UTC ISO>"}' day-close-multiplier-final
   ```
   Повторная запись безопасна: `render-open.py` склеивает события `facts_digest` поле за полем, позднее значение перекрывает раннее.

`bash ~/IWE/scripts/day-close-step-log.sh end 6`

### 13. Черновик итогов (записать в DayPlan) [[narrative]]

> Пилот уже свободен (Часть А завершена) — этот шаг больше не ждёт согласования (см. п.14 ниже), это фиксация фактов агентом в одиночку.

**а) Обзор:** таблица «что сделано» (РП × статус)

**б) Что нового узнал:** captures в Pack, различения, инсайты.

**в) Похвала:** что получилось, что было непросто но сделано.

**г) Не забыто?**
- Незакоммиченные изменения: `${IWE_SCRIPTS}/check-dirty-repos.sh` (сканирует ВСЕ репо, включая вложенные DS-IT-systems/*, DS-MCP/*). Грязные репозитории: закоммитить и опубликовать ДО продолжения только изменения, сделанные в этой сессии (конкретные файлы, не `git add -A`); чужие и внесессионные изменения не стейджить, назвать их в «Требует внимания». Публикация: репозитории планов (DS) — только через `ds-publish.sh` из изолированной копии; остальные репозитории — штатным маршрутом публикации этого репозитория, проверенным до отправки (обычную отправку ветки без проверки маршрута не использовать). [[gate]]
- **EXTENSION POINT (day-close checks):** `bash .claude/scripts/load-extensions.sh day-close checks` — exit 0 → `Read` каждый файл из вывода (alphabetic) → выполнить. Exit 1 → пропустить. Поддерживает `extensions/day-close.checks.md` И `extensions/day-close.checks.<suffix>.md`.
- Незаписанные мысли / обещания кому-то — если упоминались раньше в сессии, зафиксировать в «Требует внимания», не спрашивать (пилот свободен).

**д) Видео за день:** если `video.enabled: true` → проверить новые видео. [[narrative]]

**е) Draft-list:** Pack обогащён за день → записать кандидата в `$GOV_REPO_ROOT/drafts/draft-list.md` (файл лежит в репозитории планов; добавить его в `DC_FILES` шага 15) (пилот уже свободен — не спрашивать вживую, зафиксировать как candidate на следующий разбор). [[narrative]]

**ж) Задел на завтра:** [[narrative]]
- С чего начать утром
- Незавершённые РП: что именно осталось (конкретный next action по каждому)

**з) Направления недели (РП-561 Ф15):** строки `📅`/`📊`/`⚠️`/`🗓️` из `current/WeekState W{N}.md` — дословно (тот же `grep`, что в Части А, шаг 1, после перегона 5g). Строк `⚠️`/`🗓️` нет → «предупреждений по направлениям нет». Эти строки — единственная часть итогов, которую 14a проверяет побуквенно.

### 14. Запись итогов

`bash ~/IWE/scripts/day-close-step-log.sh start 9a`

**14a.** [[gate]] Дописать секцию «Итоги дня» в DayPlan (файл — от `$GOV_REPO_ROOT`, по правилу путей записи; шаблон — см. `memory/templates-dayplan.md § Шаблон итогов дня`), включая строку «Направления недели» из 13з.

**Валидация «Завтра начать с» (ADR-207):** поле не пустое + каждый pending РП упомянут + каждый содержит конкретный next action (не «продолжить работу»).

**Валидация «Направления недели» (РП-561 Ф15):** `--verify-dayplan` ниже отдаёт `14a FAIL: WeekState warning not quoted in DayPlan: …`, если хотя бы одна `⚠️`/`🗓️`-строка WeekState с `generated_for` = сегодня не встречается в архивном DayPlan дословно — вернуться к 13з и вставить строку как есть. `14a FAIL: WeekState not generated for …` — в плане недели есть «Направления недели», а генератор сегодня не запускался (шаг 1 Части А или 5g) — запустить его и повторить 13з.

**Postcondition 14a (машинная проверка — НЕ пропускать):**
```bash
DC_CONTEXT=$(bash "$HOME/IWE/.iwe-runtime/day-close-interactive.sh" --context '<токен из шага 0.5>') || exit 1; eval "$DC_CONTEXT"
TODAY="$IWE_CLOSE_DATE"
bash ${GOV_REPO_ROOT:?}/scripts/day-close-prepare.sh --verify-dayplan --for-date "$TODAY"
```
Результат `14a FAIL` → шаг НЕ помечать completed, вернуться к записи.

`bash ~/IWE/scripts/day-close-step-log.sh end 9a`
`bash ~/IWE/scripts/day-close-step-log.sh start 9b`

**14b.** [[gate]] Дописать сводку итогов в WeekReport (split, ОПТ-5 WP-297):
- Файл: `$GOV_REPO_ROOT/current/WeekReport W{N} YYYY-MM-DD.md` (дата = первый день недели)
- Если файла нет (старый цикл) — fallback в WeekPlan, пометить «требует split в session-prep следующей недели»
- Формат: `<details><summary><b>Итоги {день} {дата}</b></summary>...</details>`
- Порядок: свежие итоги СВЕРХУ (обратная хронология). Проверять: вставлять сразу ниже `</details>` последнего W18-summary, а не в конец файла.
- Содержание: таблица коммитов по репо, закрытые РП, продвинутые РП, мультипликатор

**Postcondition 14b (машинная проверка — НЕ пропускать):**
```bash
DC_CONTEXT=$(bash "$HOME/IWE/.iwe-runtime/day-close-interactive.sh" --context '<токен из шага 0.5>') || exit 1; eval "$DC_CONTEXT"
TODAY="$IWE_CLOSE_DATE"
# Сначала проверяет WeekReport (split ОПТ-5), затем WeekPlan; имена с пробелами безопасны.
bash ${GOV_REPO_ROOT:?}/scripts/day-close-prepare.sh --verify-week-summary --for-date "$TODAY"
```
Результат `14b FAIL` → шаг НЕ помечать completed, вернуться к записи.

`bash ~/IWE/scripts/day-close-step-log.sh end 9b`

### 14в. Extensions (after) и проверка заготовки Визионера [[narrative]]

(РП-622 П8, 26.11: при прямом входе `/day-close` расширения «после» не загружались вовсе, поэтому заготовка Визионера на завтра не появлялась сама — утром 26.11 Камердинер не получил выдачи. Через `/run-protocol` их грузит его шаг 1b.)

- **Вход через `/run-protocol day-close`:** расширения «после» уже взяты шагом 1b раннера. Второй раз не загружать и не выполнять (иначе Визионер соберёт вторую выдачу `PREP-…-2` и сделает второй запрос рекомендации), только проверка ниже.
- **Прямой вход `/day-close`:** загрузить `bash .claude/scripts/load-extensions.sh day-close after`. Exit 0 → `Read` каждый файл из вывода (alphabetic) → выполнить; exit 1 → пропустить. У каждого раздела соблюдать его собственное «когда выполнять»: разделы «после commit+push» — после шага 15, не здесь; здесь — только то, что не требует коммита (заготовка Визионера).
- Журнал проб (`journal/visionary-trials.jsonl`) расширение Визионера пишет в копию дня (`GOV_REPO_ROOT`); отдельно его не коммитить, он идёт в `DC_FILES` шага 15.

**Проверка заготовки (если расширение Визионера есть, не пропускать):**
```bash
DC_CONTEXT=$(bash "$HOME/IWE/.iwe-runtime/day-close-interactive.sh" --context '<токен из шага 0.5>') || exit 1; eval "$DC_CONTEXT"
G="${GOV_REPO_ROOT:?}"
TOMORROW=$(python3 -c 'import datetime, sys; print((datetime.date.fromisoformat(sys.argv[1]) + datetime.timedelta(days=1)).isoformat())' "$IWE_CLOSE_DATE") || exit 1
python3 "$G/scripts/visionary-journal.py" --repo "$G" issue --date "$TOMORROW"
```
В ответе должен быть номер выдачи (`PREP-…`) и строки либо причина нуля, без признака `unavailable`. Иначе — в отчёт закрытия одна строка «Заготовка Визионера на завтра не собрана: <причина>» (утро пройдёт без предложений Визионера, Камердинер это покажет честно).

### 15. Закоммитить DS-my-strategy [[gate:AR.005]]

Четыре отдельных вызова (WP-484 Ф298, И-10 п.4 и п.5). Защитная проверка разбирает каждую команду со словами `git` и `add`: путь из подключённого контекста (`eval`), цикл с подоболочкой и вызов с массивом окружения она разобрать не может и блокирует весь вызов. Поэтому добавление файлов — отдельный короткий вызов с буквальными путями, остальное — в вызовах без него. Переходов в каталог верхнего уровня нет: git — через `git -C`, вызовы охранника — в подоболочке (он берёт репозиторий из рабочего каталога).

**15а. Список и заявка файлов** (в выводе — путь копии дня `G=…` для 15б):

```bash
DC_CONTEXT=$(bash "$HOME/IWE/.iwe-runtime/day-close-interactive.sh" --context '<токен из шага 0.5>') || exit 1; eval "$DC_CONTEXT"
bash ~/IWE/scripts/day-close-step-log.sh start 10
G="${GOV_REPO_ROOT:?}"; echo "G=$G"
git -C "$G" status --short
# Перечислить только реально изменённые файлы своих шагов, включая результат раннера.
# WeekState и priorities — только если они изменены.
# journal/visionary-trials.jsonl — если шаг 14в записал заготовку Визионера.
# Игнорируемые runtime-файлы (exocortex, sessions-today, кэши) в Git не включать.
DC_FILES=(<каждый свой изменённый файл явным относительным путём>)
# WP-484 Ф298 (вход И-10 п.1): заявить файлы за housekeeping-сессией закрытия дня, иначе
# проверка границ сессии отклоняет коммит новых файлов («вне scope активных сессий»).
for DC_FILE in "${DC_FILES[@]}"; do
  (cd "$G" && IWE_AGENT="$DAY_CLOSE_NATIVE_RUNTIME" bash "${IWE_SCRIPTS:-$HOME/IWE/scripts}/session-guard.sh" note-file "$DC_FILE" \
    --agent "$DAY_CLOSE_NATIVE_RUNTIME" --slug day-close) || echo "WARN: note-file $DC_FILE не прошёл — коммит может упереться в проверку границ" >&2
done
```

**15б. Включить файлы в коммит** — только буквальные значения: путь `G` из вывода 15а и тот же список файлов, каждый путь в одинарных кавычках (в именах планов недели есть пробелы; переменные из прошлых вызовов проверка не видит):

```bash
git -C '<путь G из вывода 15а>' add -- '<файл 1>' '<файл 2>' && git -C '<путь G из вывода 15а>' diff --cached --name-only
```

**15в. Коммит и публикация** (тот же список файлов в `DC_FILES`):

```bash
DC_CONTEXT=$(bash "$HOME/IWE/.iwe-runtime/day-close-interactive.sh" --context '<токен из шага 0.5>') || exit 1; eval "$DC_CONTEXT"
G="${GOV_REPO_ROOT:?}"
DC_FILES=(<тот же список, что в 15а>)
# Сверить весь подготовленный список с DC_FILES до коммита.
if ! git -C "$G" diff --cached --quiet -- "${DC_FILES[@]}"; then
  git -C "$G" commit -m "day-close: $IWE_CLOSE_DATE" -- "${DC_FILES[@]}" || exit 1
fi
DC_SHA=$(git -C "$G" rev-parse HEAD) || exit 1
DC_STATUS=$(git -C "$G" status --porcelain) || exit 1
[ -z "$DC_STATUS" ] || { echo "STOP: неучтённые результаты в копии"; printf '%s\n' "$DC_STATUS"; exit 1; }
# Проверить владение непосредственно перед публикацией. Публикуется вся копия:
# process-runner мог создать отдельный коммит RUN, один DC_SHA его не покрывает.
bash "$DAY_CLOSE_WRAPPER" --context "$DAY_CLOSE_LOCK_TOKEN" >/dev/null || exit 1
# BEGIN-RECEIPT-ENV (WP-539 Ф21 Б5; извлекается scripts/tests/day-close-receipt-env-smoke.sh)
# Квитанция публикации (v2) пишется только при заданных агенте и номере сессии. Агент закрытия
# берётся из подготовленного окружения ($DAY_CLOSE_NATIVE_RUNTIME, шаг 0.5): интерактивный запуск
# IWE_AGENT не несёт, и без этого блока квитанция терялась («нет привязанного агента»). Номер
# сессии = суффикс файла housekeeping-семафора, открытого выше (<агент>-housekeeping-day-close.open
# → housekeeping-day-close). Квитанция отказывает,
# если у сессии нет заявленных коммитов для репозитория, поэтому сначала заявляем DC_SHA (по слагу).
DC_GUARD="${IWE_SCRIPTS:-$HOME/IWE/scripts}/session-guard.sh"
DC_AGENT="${DAY_CLOSE_NATIVE_RUNTIME:?}"
DC_SEM="${IWE_ROOT:-$HOME/IWE}/.iwe-runtime/sessions/${DC_AGENT}-housekeeping-day-close.open"
DC_RECEIPT_ENV=()
DC_COMMON=$(git -C "$G" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || DC_COMMON=""
DC_REPO_NAME=$(basename "$(dirname "$DC_COMMON")")
# Имя корневого репозитория считается так же, как в isolate-push.sh (record_publication_receipts).
[ "$(dirname "$DC_COMMON")" != "$(cd "${IWE_ROOT:-$HOME/IWE}" 2>/dev/null && pwd -P)" ] || DC_REPO_NAME=iwe-root
if [ -f "$DC_GUARD" ] && [ -f "$DC_SEM" ] && [ -n "$DC_COMMON" ] \
    && IWE_AGENT="$DC_AGENT" bash "$DC_GUARD" note-commit "$DC_SHA" --repo "$DC_REPO_NAME" \
         --agent "$DC_AGENT" --slug day-close; then
  DC_RECEIPT_ENV=("IWE_AGENT=$DC_AGENT" IWE_PUBLICATION_SESSION_ID=housekeeping-day-close)
else
  echo "WARN: коммит дня не заявлен (нет охранника сессий, housekeeping-семафора или заявка отклонена) — публикация пойдёт без квитанции v2" >&2
fi
# END-RECEIPT-ENV
env ${DC_RECEIPT_ENV[@]+"${DC_RECEIPT_ENV[@]}"} bash "$G/scripts/ds-publish.sh" "$G" high --reason "day-close: $IWE_CLOSE_DATE" || exit 1
git -C "$G" fetch -q origin main || exit 1
DC_PUBLISHED_REVISION=$(git -C "$G" rev-parse origin/main) || exit 1
# Доказательство всей ветки: достижимость или проверяемая patch-эквивалентность
# каждого обычного коммита. Неопубликованный merge требует отдельного разбора.
if ! git -C "$G" merge-base --is-ancestor "$DC_SHA" "$DC_PUBLISHED_REVISION"; then
  DC_MERGES=$(git -C "$G" rev-list --merges "$DC_PUBLISHED_REVISION..$DC_SHA") || exit 1
  [ -z "$DC_MERGES" ] || { echo 'STOP: доставка merge-коммита не доказана'; exit 1; }
  DC_CHERRY=$(git -C "$G" cherry "$DC_PUBLISHED_REVISION" "$DC_SHA") || exit 1
  if printf '%s\n' "$DC_CHERRY" | grep -q '^+'; then
    echo 'STOP: остались неопубликованные коммиты'; exit 1
  fi
fi
# Передать R23 сохранённые дату, номер недели, DC_SHA и точный входной срез
# DC_PUBLISHED_REVISION. Поиск коммита по заголовку доказательством не является.
echo "DC_SHA=$DC_SHA DC_PUBLISHED_REVISION=$DC_PUBLISHED_REVISION"
```

Для Кими сними отметку по процедуре ниже. Для остальных агентов:

```bash
(cd "$G" && bash "${IWE_SCRIPTS:-$HOME/IWE/scripts}/session-guard.sh" close --housekeeping day-close --agent "$DAY_CLOSE_NATIVE_RUNTIME") || exit 1
```

**Служебная отметка в Кими.** Для открытия в шаге 0.5 сгенерируй номер запроса (`python3 -c 'import uuid; print(uuid.uuid4().hex)'`) и отправь отдельный вызов Shell `(cd <абсолютный путь изолированной копии> && bash <абсолютный путь IWE>/scripts/session-guard.sh open --housekeeping day-close --agent kimi --kimi-call <номер запроса>)`. В шаге 15в повтори со свежим номером, командой `close` и флагом `--only-own-harness` после номера. Подставляй пути и номер буквальными значениями. При отказе открытия остановись до записи дня, при отказе снятия сообщи, что отметка осталась.

**15г. Завершение** — отдельный вызов с увеличенным лимитом времени (до 5 мин): `--finish` подтверждает стабильный срез внешней очереди журнала и при гонке с другой публикацией повторяет её до трёх раз (WP-484 Ф298, И-10 п.5), поэтому может идти дольше двух минут. Отказ оставляет замок и данные; повторять только этот вызов, не 15в:

```bash
DC_CONTEXT=$(bash "$HOME/IWE/.iwe-runtime/day-close-interactive.sh" --context '<токен из шага 0.5>') || exit 1; eval "$DC_CONTEXT"
(cd "$HOME/IWE" && bash "$DAY_CLOSE_WRAPPER" --finish "$DAY_CLOSE_LOCK_TOKEN") || exit 1
bash ~/IWE/scripts/day-close-step-log.sh end 10
```

### 16. Rule Classifier (WP-272 Ф5.2) [[narrative]]

```bash
python3 $HOME/IWE/.claude/scripts/rule-classifier.py
```

Запускается после коммита. Обогащает журнал `~/logs/rule-engine/YYYY-MM-DD.jsonl` → `YYYY-MM-DD-classified.jsonl`. Exit код игнорировать (launchd тоже запускает раз в час — идемпотентно). Не ждать завершения если >60 сек (kill).

### 17. Верификация (Haiku R23) [[gate:AR.007]]

`bash ~/IWE/scripts/day-close-step-log.sh start 11`

Перед запуском R23 — `DC_SHA=<DC_SHA из 15в> DC_PUBLISHED_REVISION=<DC_PUBLISHED_REVISION из 15в> bash .claude/hooks/rule-engine.sh check-trace-satisfaction --protocol .claude/skills/day-close/SKILL.md` (значения — из строки, которую напечатал шаг 15в; с ними гейт публикации AR.005 засчитывается по доставке коммита на origin, в том числе под другим номером после cherry-pick, а не по состоянию замороженной главной копии — РП-484 Ф309; без них проверка прежняя и под freeze блокирует; WP-481 Ф5.1: удовлетворённость набора gate протокола, не линейность; narrative-пропуски не блокируют). **Без `--protocol`** дефолт — `memory/protocol-close.md`, который содержит гейты Quick Close/Week Close/Exit Protocol, а не Day Close — блок гарантирован на посторонних гейтах. Шаги 0-16 выше размечены `[[gate]]`/`[[narrative]]` (WP-481 Ф5.1) — каждый `[[gate]]` выведен из соответствующей строки «Чеклист Day Close» ниже, не придуман заново. Verdict block → вернуться на незакрытый gate, потом R23.

**Проверка целостности тайминга шагов (WP-484 peer-session 2026-07-18-13).** `day-close-step-log.sh` пишет метки в `TZ=UTC` — дата в проверке ниже ОБЯЗАНА браться тем же поясом (иначе возле полуночи по местному времени пилота проверка ложно найдёт «0 аномалий», просто заглянув не в ту календарную дату — сама метрика тогда врёт молча, ровно то, против чего она построена): `grep "$(TZ=UTC date +%Y-%m-%d)" ~/logs/day-close-integrity.log` — есть ли аномалии за сегодня (неизвестный step_id, дубль start, end без start, немонотонность)? И `grep -c "$(TZ=UTC date +%Y-%m-%d).*start" ~/logs/day-close-steps.log` vs `grep -c "$(TZ=UTC date +%Y-%m-%d).*end" ~/logs/day-close-steps.log` — совпадает число start/end? Не блокирует закрытие дня — только доверие к метрике за сегодня (см. чеклист ниже).

Запусти независимого проверяющего с чистым контекстом. У терминального Кими для этого есть инструмент `Agent`. Передай полный раздел «Чеклист Day Close» ниже. **Проверяющий только читает** (FMT #1808, РП-484 И-90): в задании дословно передай условие «не создавай и не правь файлы, в том числе временные; сверку „было/стало“ делай чтением — `git diff`, `git show <ревизия>:<путь>`». Запись файла проверяющим в автоматическом режиме разрешений поднимает окно подтверждения посреди уже согласованного закрытия. Проверяющий сам оценивает применимость каждого пункта. Если дайджест не смог сверить статусы, укажи в черновике и итогах число непроверенных РП и причину.
Передать: (1) чеклист Day Close, (2) черновик итогов, (3) список обновлённых файлов, (4) результат шага 5h (по каждому РП: контекст-файл поправлен или расхождений не было), (5) JSON вердикта trace-satisfaction, (6) результат проверки целостности тайминга шагов (аномалии из `day-close-integrity.log` + баланс start/end), (7) вход, не вопрос: вывод `git -C "$HOME/IWE/DS-my-strategy" fetch -q origin main && git -C "$HOME/IWE/DS-my-strategy" show "$DC_PUBLISHED_REVISION:current/WeekState W$IWE_CLOSE_WEEK.md" | grep -E '^(⚠️|🗓️|generated_for:)'` (копия после шага 15 сохранена для восстановления; опубликованный результат проверять на origin) — верификатор сверяет, что каждая `⚠️`/`🗓️`-строка (если `generated_for` = сегодня) присутствует в черновике итогов (п.2) дословно; строк нет или файл не сегодняшний → пункт «н/п», (8) локальный `DC_SHA` и опубликованный срез `DC_PUBLISHED_REVISION` из шага 15; сначала проверить достижимость `git -C "$HOME/IWE/DS-my-strategy" merge-base --is-ancestor <DC_SHA> <DC_PUBLISHED_REVISION>`: код 0 подтверждает доставку; код 1 допускает следующую проверку; иной код означает ошибку, не отсутствие. При отсутствии достижимости для обычного коммита команда проверки patch-эквивалентности: `git -C ~/IWE/DS-my-strategy cherry <DC_PUBLISHED_REVISION> <DC_SHA> <DC_SHA>~1` — ожидается строка `- <DC_SHA>` (patch-эквивалент есть на origin/main); строка `+ <DC_SHA>` = доставка НЕ подтверждена; grep по заголовку в `git log origin/main` — только вспомогательно, он не доказывает доставку именно этого коммита; `git log HEAD`, `git status` канона и локальный SHA коммита под freeze показателями доставки не являются (WP-530 Ф67, 25.09: ложный ❌ «не запушено» при реально доставленном коммите — R23 смотрел локальный HEAD канона, а опубликованный эквивалент лежит на origin под другим SHA после cherry-pick).
По ❌ — исправить до показа пользователю. Исключения: (а) ❌ только по пункту «тайминг шагов» (последний чеклист-пункт ниже) — не исправлять постфактум (дописывать правдоподобный timestamp запрещено, это и есть тихая подмена данных), просто показать пилоту предупреждение «данные тайминга за сегодня не заслуживают доверия» и продолжить закрытие дня; (б) ❌ по п.7 при отсутствующем/нечитаемом `WeekState` (не сегодняшняя генерация, generated_status не ok) — не блокирует, это отдельная деградация шага 5g, не пропуск цитаты.

`bash ~/IWE/scripts/day-close-step-log.sh end 11`

### Recovery: `night_cycle_complete` за сегодня отсутствует (WP-484 Нить 4) [[narrative]]

Если интерактивное закрытие дня запускается ПОСЛЕ обычного времени ночного тика, и в `machine/ledger/day-YYYY-MM-DD.yaml` уже есть `night_cycle_complete` за сегодня — это означает, что часть работы Части Б могла уже выполниться автоматически. Проверить `data.steps` этого события: шаги со `status: ok` — пропустить (не переигрывать), шаги `missing`/`fail` — выполнить как обычно. Записи нет вообще → выполнять всю Часть Б как есть (честный худший случай).

---

## Чеклист Day Close

- [ ] **Единый блок вопросов задан одним ходом (шаг 2, Часть А, WP-484 Ф36):** ретро (оба вопроса, ответ записан в ledger через `pilot_answer/preclose_retro`, пустой ответ — «нет ответа», не пропуск), приоритеты (`current/priorities.yaml` обновлён или пилот явно пропустил), часы саморазвития (подсказка `/slot` дана или пилот пропустил) — всё за один раунд-трип, не три отдельных
- [ ] **Сверка дня записана (шаг 2 п.4, РП-561 Ф77/Ф78):** в журнале дня есть событие `pilot_answer` с `subtype: slot_day_check` за сегодня; пропущенные пилотом ответы — `null`, не 0. Пилоту показана таблица дня; фокус на завтра предложен (в воскресенье — открытый вопрос)
- [ ] **«Ты свободен» сказано и записано в ledger (шаг 3)** — Часть Б идёт без пилота
- [ ] **Git-lock взят перед началом работы (шаг 0.6, WP-484 Ф2):** `day-close-lock.sh acquire` вернул 0, день не был закрыт/не закрывался параллельно (финальный коммит `day-close: YYYY-MM-DD` на шаге 15 сам служит завершающей меткой — отдельного снятия лока не требуется)
- [ ] Все изменения закоммичены и запушены (по всем репо)
- [ ] MEMORY.md: пока раздел «Текущая работа» есть — done-РП из него удалены; drift-scan выполнен (шаг 7)
- [ ] Index Health Check (шаг 8): `check-index-health.py` — все FAIL/WARN разобраны или помечены skip
- [ ] **FPF sync decision-log (РП499 Ф15 Б3):** нет строк `pending` старше 7 дней в `DS-my-strategy/inbox/fpf-sync-decision-log.md` — `awk -F'|' -v cutoff="$(date -v-7d +%Y-%m-%d)" 'NR>2{gsub(/ /,"",$2);gsub(/ /,"",$5);if($5=="pending"&&$2<cutoff)print $2}' DS-my-strategy/inbox/fpf-sync-decision-log.md`; непустой вывод → сообщить пилоту список дат, не решать самостоятельно (решение задним числом — за пилотом)
- [ ] WP-REGISTRY.md обновлён: статусы + done-форматирование (done-строки зачёркнуты, ✅ не зачёркнут)
- [ ] WeekPlan обновлён (grep по номерам РП — ВСЕ упоминания)
- [ ] DayPlan обновлён (статусы ВСЕХ строк: РП + ad-hoc)
- [ ] **WP Context Freshness (шаг 5h):** для каждого РП с сессией сегодня — `inbox/WP-N/WP-N.md` сверен с §4/§6 сегодняшних отчётов, суб-пункты done отмечены в контекст-файле (не только в трекерах)
- [ ] Снимок открытых сессий обновлён в изолированной копии; общий журнал не менялся
- [ ] Captures за день применены (все Quick Close → KE пройден)
- [ ] Синхронизация downstream: `update.sh` выполнен
- [ ] **Трёхточечная синхронизация (поручение пилота 21.08):** Мак ↔ цех (tsekh-1) ↔ GitHub синхронизированы, за исключением работающих сейчас сессий. Проверка: `git -C ~/IWE/DS-my-strategy status -sb` (без ahead/behind) + `bash ~/IWE/DS-my-strategy/scripts/tsekh1-git-sync.sh --dry-run` (только читает: печатает последнее известное отставание и что синк сделал бы; ключа `--status` у скрипта нет — РП-484 И-21). На Цехе без Мака проверяются две точки (Цех ↔ GitHub); синхронность Мака отметить «не проверено с Цеха», это не провал пункта. «Deferred из-за живого семафора» — норма, если семафор свежий и сессия реально работает; протухший семафор при запушенном отчёте (отчёт есть, close не вызван) — аномалия: закрыть семафор до завершения Day Close. Молчащий сторож (machine/state/supervisor-*.json старше суток) — тоже аномалия, записать в «Требует внимания».
- [ ] Linear sync: статусы соответствуют git. Пост-sync чек: кол-во active РП в REGISTRY = кол-во active issues в Linear
- [ ] Repo CLAUDE.md: feat-коммиты → новые правила?
- [ ] DayPlan сегодня → `archive/day-plans/` (старые DayPlan'ы в `current/` тоже)
- [ ] WP context: done → `mv inbox/ → archive/wp-contexts/`
- [ ] Lesson Hygiene: новые уроки — файл + указатель в «Индексе», подзаголовка со словом «HOT» в «Индексе» нет
- [ ] Draft-list: Pack обогащён → кандидат записан в draft-list.md?
- [ ] Видео: обработанные помечены (если video.enabled)
- [ ] Governance: REPOSITORY-REGISTRY, navigation.md, MAP.002
- [ ] Backup: `day-close.sh` выполнен
- [ ] **Rule-engine FP-stats** (WP-272 Ф2.5): `python3 ~/IWE/.claude/scripts/fp-stats.py --date $IWE_CLOSE_DATE` → если есть `⚠️ REVISE` (FP > 20%) — записать в «Завтра начать с» правило + FP%. Флоу ревизии: `~/IWE/PACK-agent-rules/revision-flow.md`.
- [ ] Верификация compliance: /verify запускался сегодня?
- [ ] **Итоговый мультипликатор записан в журнал (шаг 12 п.5):** в `day-YYYY-MM-DD.yaml` есть событие `facts_digest` с `multiplier_final` за сегодня; без него Day Open покажет авто-снимок скрипта. Верификатор проверяет grep-ом
- [ ] WakaTime + Мультипликатор: часы / **бюджет ПО ФАКТУ** (MC-sessions/00-index.md перечислен ИЛИ, если он неполон, папки сессий обойдены напрямую; ad-hoc peer-сессии оценены по факту содержания карточки, не только по числу ходов; сверхплановая работа в плановом РП — по факту); остаток недели. Sanity check: мультипликатор <1.5x при ≥10 peer-сессий = ПЕРЕСЧИТАТЬ СЕЙЧАС ЖЕ (не отложить, не пометить и продолжить)
- [ ] **Заготовка Визионера на завтра (шаг 14в, РП-622 П8):** `visionary-journal.py issue --date <завтра>` вернул номер выдачи без `unavailable`, либо в отчёте закрытия записана причина «не собрана» (если расширения Визионера нет — пункт неприменим)
- [ ] Итоги дня записаны в DayPlan **(postcondition 14a: grep подтверждён)**
- [ ] Handoff-валидация: «Завтра начать с» содержит ВСЕ pending РП с конкретным next action
- [ ] Сводка итогов записана в WeekReport (`<details>`, обратная хронология) **(postcondition 14b: grep подтверждён)**
- [ ] Новое репо → MAPSTRATEGIC.md + Strategy.md
- [ ] **Тайминг шагов (WP-484, не блокирует закрытие):** `day-close-integrity.log` за сегодня пуст (нет аномалий) И число `start`/`end` в `day-close-steps.log` за сегодня совпадает — при расхождении просто пометить «данные тайминга за сегодня не заслуживают доверия», не чинить постфактум

Все ✅ (кроме тайминга шагов — этот пункт информативный, не блокирует) → «День закрыт.» Иначе — указать что осталось.
