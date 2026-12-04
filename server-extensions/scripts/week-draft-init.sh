#!/usr/bin/env bash
# routing: helper  skill=week-close  called-by=sonnet  deterministic=true
# see DP.SC.159, DP.ROLE.059
# week-draft-init.sh — создать пустой черновик недельного поста для новой недели.
#
# Использование:
#   week-draft-init.sh              # текущая неделя, Пн-Вс по ISO
#   week-draft-init.sh --week 17    # явная неделя
#
# Запускается на Пн Day Close (первая запись дня недели).
# Если черновик уже существует — выходит без изменений.

set -euo pipefail

IWE="${HOME}/IWE"
KNOWLEDGE="${IWE}/DS-Knowledge-Index-Tseren"

WEEK_ARG=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --week) WEEK_ARG="$2"; shift 2 ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

YEAR=$(date +%Y)
MONTH_NUM=$(date +%m)
WEEK=${WEEK_ARG:-$(date +%V)}

MONTH_REVERSE=$((13 - 10#$MONTH_NUM))
MONTH_REVERSE_PADDED=$(printf "%02d" "$MONTH_REVERSE")
MONTH_NAME_RU=("январь" "февраль" "март" "апрель" "май" "июнь" "июль" "август" "сентябрь" "октябрь" "ноябрь" "декабрь")
MONTH_NAME="${MONTH_NAME_RU[$((10#$MONTH_NUM-1))]}"

DRAFT_DIR="${KNOWLEDGE}/docs/${YEAR}/${MONTH_REVERSE_PADDED}-${MONTH_NAME}"
DRAFT_FILE="${DRAFT_DIR}/week-draft-w${WEEK}.md"

if [[ -f "$DRAFT_FILE" ]]; then
  echo "Черновик уже существует: $DRAFT_FILE"
  exit 0
fi

mkdir -p "$DRAFT_DIR"

# Вычисляем даты Пн-Вс текущей ISO-недели
# GNU fallback uses explicit day offsets: GNU "monday this week" resolves to the
# NEXT Monday on Tue-Sun, which shifted the whole draft one week ahead on Linux.
DOW_NUM=$(date +%u)
MON_DATE=$(date -v-$((DOW_NUM-1))d +%Y-%m-%d 2>/dev/null || date -d "-$((DOW_NUM-1)) days" +%Y-%m-%d)
SUN_DATE=$(date -v+$((7-DOW_NUM))d +%Y-%m-%d 2>/dev/null || date -d "+$((7-DOW_NUM)) days" +%Y-%m-%d)

# issue #155: || fallback на GNU date (Linux) — иначе date -j падает, 2>/dev/null глушит, день пустой
MON_DAY=$(date -j -f %Y-%m-%d "$MON_DATE" +%d 2>/dev/null || date -d "$MON_DATE" +%d 2>/dev/null); MON_DAY=${MON_DAY#0}
SUN_DAY=$(date -j -f %Y-%m-%d "$SUN_DATE" +%d 2>/dev/null || date -d "$SUN_DATE" +%d 2>/dev/null); SUN_DAY=${SUN_DAY#0}
MONTH_FOR_DATES="${MONTH_NAME:0:3}"

# Генерируем строки таблицы метрик с датами Пн-Вс (WD1 fix: совместимость с week-draft-append.sh)
DOW_RU=("Пн" "Вт" "Ср" "Чт" "Пт" "Сб" "Вс")
TABLE_ROWS=""
for i in 0 1 2 3 4 5 6; do
  day_date=$(date -v+${i}d -j -f %Y-%m-%d "$MON_DATE" +%Y-%m-%d 2>/dev/null || date -d "$MON_DATE + $i days" +%Y-%m-%d)
  day_num=$(date -j -f %Y-%m-%d "$day_date" +%d 2>/dev/null | sed 's/^0//' || date -d "$day_date" +%d | sed 's/^0//')
  TABLE_ROWS="${TABLE_ROWS}| ${DOW_RU[$i]} ${day_num} | | | | | |"$'\n'
done

cat > "$DRAFT_FILE" <<EOF
---
type: week-draft
week: W${WEEK}
dates: ${MON_DAY}-${SUN_DAY} ${MONTH_FOR_DATES} ${YEAR}
status: draft-internal
created: $(date +%Y-%m-%d)
---

# Черновик недельного поста W${WEEK} (${MON_DAY}-${SUN_DAY} ${MONTH_FOR_DATES} ${YEAR})

> **Назначение:** накопительный черновик для недельного поста. Заполняется каждый день на Day Close (шаг «Запись в черновик недели»).
> **Не публикуется.** На Week Close автор пишет финальный пост на основе этого черновика.
> **Структура:** 4 уровня влияния (мир → сообщество → человек → личное) + метрики + carry-over.

---

## Мир (идеи/принципы универсальные)

> Что из сделанного за день — универсальный подход/принцип, применимый за пределами проекта?

- [Пн] —
- [Вт] —
- [Ср] —
- [Чт] —
- [Пт] —
- [Сб] —
- [Вс] —

## Сообщество (что поможет участникам клуба)

> Что из сделанного может помочь участникам клуба в их обучении/проектах?

- [Пн] —
- [Вт] —
- [Ср] —
- [Чт] —
- [Пт] —
- [Сб] —
- [Вс] —

## Человек (что один читатель может попробовать прямо сейчас)

> Какой один совет/инструмент/метод из дня читатель может попробовать сегодня?

- [Пн] —
- [Вт] —
- [Ср] —
- [Чт] —
- [Пт] —
- [Сб] —
- [Вс] —

## Личное (что я сам понял / что изменилось)

> Что я сам понял за день? Что у меня изменилось? Честно, без приукрашивания.

- [Пн] —
- [Вт] —
- [Ср] —
- [Чт] —
- [Пт] —
- [Сб] —
- [Вс] —

## Инсайты / находки / цитаты (разное)

> Свободная корзина: фразы, ссылки, сквозные темы недели. ⭐ — пометка кандидата в главный инсайт (мысль повторилась в 3+ днях).

-

## Опубликованные посты недели

> Заполняется по ходу недели — посты, опубликованные в клубе/каналах.

-

## Идеи для W$((WEEK + 1)) (carry-over)

> Что будет дальше. Заполняется по мере недели, финализируется на Week Close.

-

---

## Метрики недели

> Заполняются скриптом \`week-draft-append.sh\` на Day Close (текущая строка) и вручную на Week Close (итог).

| День | WakaTime | Коммиты | Закрыто РП | Бюджет закрыт | Прогресс месяца |
|------|----------|---------|------------|---------------|-----------------|
${TABLE_ROWS}| **Итого W${WEEK}** | | | | | |

### Интегральный показатель — Индекс движения к месяцу

**Формула:** \`(закрытые R-результаты месяца / всего R в месяце) × 100%\`

- **Всего R в месяце:** R1-R10
- **Закрыто на начало W${WEEK}:** — / 10 = —%
- **Закрыто на конец W${WEEK}:** — / 10 = —%

### Мультипликатор недели

**Формула:** \`Бюджет закрыт / WakaTime\` (формат \`N.Nx\`)

- W${WEEK} цель: —
- W${WEEK} факт: —

---

## Что войдёт в финальный пост (заполняется на Week Close)

### Заголовок (3-5 вариантов)

> Формат: \`{Цепляющая фраза из главного инсайта}: W${WEEK}, {даты}\`

1.
2.
3.

### Главный инсайт недели

>

### Финал (что дальше, 2-3 предложения)

>

### Итоговая строка-метрики

> Пример: «669 коммитов. 13+ репо. 7/7 дней. 7 задач закрыты. 25+ продвинуты.»

>
EOF

echo "Создан черновик: $DRAFT_FILE"
