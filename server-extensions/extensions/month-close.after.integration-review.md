---
name: month-close.after.integration-review
description: WP-637 Ф11 — месячный интеграционный обзор как вход закрытия месяца и сохранение счётчиков токенов
hook: after
protocol: month-close
valid_from: 2026-12-30
owner: user
---

# Month Close — после основного алгоритма

## Шаг C1. Обзор месяца

**Зачем:** обзор показывает, что за месяц дошло до людей, что построено и не дошло, какие помехи повторялись. Закрытие месяца эти списки само не собирает.

1. Обзор выходит утром 1-го числа. Месяц закрывают раньше — записать в `MonthClose` «обзор выйдет 1-го, прочитать на сессии стратегирования» и перейти к шагу C2. 2-го числа обзора всё ещё нет — сообщить пилоту о сбое, причина в журнале `iwe-integration-review-period.service` на tsekh-1.
2. Прочитать `DS-my-strategy/archive/integration-reviews/IntegrationReview {YYYY-MM}.md`.
3. Сверить с ним `MonthClose {YYYY-MM}.md`. Расхождения с обоими свидетельствами и раздел «Б. Решения» перенести в «Предложения для сессии стратегирования». Молча ничего не исправлять.

## Шаг C2. Счётчики токенов

**Зачем:** журналы Claude хранятся около месяца. Не сохранить счётчики — и в годовом обзоре будет дыра, как в 2026 году.

Работать в отдельной копии хранилища стратегии, которую открыла эта сессия (`session-guard.sh open --isolate`), не в общей папке: туда писать нельзя, а обзор читает только опубликованное.

```bash
cd "<отдельная копия DS-my-strategy>" && mkdir -p machine/token-usage
save() {  # save <файл> <команда…>: сбой или повтор не затирает сохранённое
  local target="machine/token-usage/$1" draft
  shift
  draft=$(mktemp)
  [ ! -e "$target" ] || target="${target%.csv}-$(date +%d%H%M).csv"
  if "$@" > "$draft" && [ "$(wc -l < "$draft")" -gt 1 ]; then
    mv "$draft" "$target" && echo "сохранено: $target"
  else
    rm -f "$draft"; echo "счётчики не собраны: $target" >&2; return 1
  fi
}
save "{YYYY-MM}-mac.csv" python3 scripts/collect-token-usage.py mac
save "{YYYY-MM}-tsekh-1.csv" ssh tsekh-1 'cd ~/IWE/DS-my-strategy && python3 scripts/collect-token-usage.py tsekh-1'
```

Новые файлы закоммитить отдельным коммитом в той же копии и опубликовать: `bash scripts/ds-publish.sh "$PWD" normal --from-commit <коммит> --reason "счётчики токенов за {YYYY-MM}"`. Одна машина не ответила — сохранить другую и сказать об этом пилоту.

В файлах только счётчики по дням и моделям, без текста бесед. Файлы соседних месяцев перекрываются по дням: при подсчёте за год на каждый день брать большее число.
