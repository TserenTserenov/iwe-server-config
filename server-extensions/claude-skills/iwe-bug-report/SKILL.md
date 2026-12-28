---
name: iwe-bug-report
description: Сообщить об ошибке или проблеме платформы IWE. Создаёт GitHub issue в FMT-exocortex-template.
argument-hint: "[описание проблемы]"
version: 1.0.0
layer: L1
status: active
triggers:
  slash: [/iwe-bug-report]
  phrases:
    - "сообщи об ошибке IWE"
    - "заведи баг-репорт платформы"
    - "это похоже на баг IWE"
    - "скилл отчёт об ошибке платформы"
routing:
  executor: agent
  model: sonnet
  deterministic: false
agents: none
interaction: one-shot
gates_required: []
gates_enforced: []
gates_rationale: "операционный скилл; WP Gate применим только при создании нового РП, не для операционных вызовов"
audience: user
runs_on: [claude, kimi, codex]
---

# Отчёт об ошибке платформы IWE

Проблема: $ARGUMENTS

## When to use

Сообщить об ошибке или проблеме платформы IWE. Создаёт GitHub issue в FMT-exocortex-template.

## Algorithm

## Шаг 1. Категоризация

Определи категорию по содержанию $ARGUMENTS:

| Метка | Когда |
|-------|-------|
| `bug` | Скилл / протокол / скрипт работает не так, как задумано |
| `docs` | Неточность или пробел в документации / memory / SKILL.md |
| `enhancement` | Улучшение существующего поведения (не новый функционал) |
| `question` | Поведение непонятно, нужно уточнение |

## Шаг 2. Сбор деталей

Извлеки из $ARGUMENTS и контекста сессии:
- **Что произошло:** конкретное наблюдаемое поведение
- **Что ожидалось:** правильное поведение по протоколу
- **Шаги воспроизведения:** команда / скилл / триггер (если применимо)
- **Где:** путь к скиллу / протоколу / скрипту или имя файла

Если какой-либо элемент не указан — пропусти соответствующий блок в issue (не оставляй пустые заголовки).

## Шаг 3. Получить версию IWE

Автору шаблона нужен коммит основного репозитория шаблона (апстрима), а не последний коммит копии пользователя: коммит форка с историей апстрима не совпадает и версию не определяет (обращение #1692). Запусти:
```bash
FMT="${IWE_WORKSPACE:-$HOME/IWE}/FMT-exocortex-template"
if git -C "$FMT" rev-parse -q --verify upstream/main >/dev/null 2>&1; then
  git -C "$FMT" log -1 --format="%h %ad" --date=short upstream/main
elif git -C "$FMT" remote get-url origin 2>/dev/null | grep -qi 'TserenTserenov/FMT-exocortex-template'; then
  git -C "$FMT" log -1 --format="%h %ad" --date=short
elif git -C "$FMT" rev-parse -q --verify HEAD >/dev/null 2>&1; then
  echo "$(git -C "$FMT" log -1 --format="%h %ad" --date=short) (коммит локальной копии: upstream/main нет — remote upstream не настроен или не получен; коммит может не совпадать с историей апстрима)"
else
  echo "неизвестно"
fi
```
Порядок: `upstream/main`, если у копии есть такая ссылка; иначе коммит копии, если её `origin` и есть апстрим (`TserenTserenov/FMT-exocortex-template`); иначе коммит копии с пометкой в скобках; нет и его — «неизвестно». Результат (вместе с пометкой, если она есть) пиши в `IWE_VERSION` как есть.

## Шаг 4. Проверить gh CLI

Запусти:
```bash
gh auth status 2>&1 | head -3
```

Если `gh` не авторизован или не установлен — выведи сообщение:
> «`gh` CLI не найден или не авторизован. Установи через `brew install gh`, затем `gh auth login`. Issue не создан.»
> Прекрати выполнение.

## Шаг 5. Создать issue

Собери переменные:
- `TITLE`: до 80 символов, формат `[ТИП] Краткое описание`
- `CATEGORY`: метка из шага 1
- `DATE`: сегодняшняя дата (YYYY-MM-DD)
- `IWE_VERSION`: из шага 3

Запусти (подставив реальные значения):
```bash
gh issue create \
  --repo TserenTserenov/FMT-exocortex-template \
  --title "TITLE" \
  --label "CATEGORY" \
  --body "$(cat <<'BODY'
## Что произошло

[описание]

## Что ожидалось

[ожидаемое поведение]

## Шаги воспроизведения

[шаги или «не применимо»]

## Контекст

- Файл / скилл: [путь или название]
- Дата: DATE
- IWE commit: IWE_VERSION
BODY
)"
```

## Шаг 6. Отчёт

Выведи одну строку:
> *«Issue создан: [URL]»*

Если `gh` вернул ошибку — вывести текст ошибки полностью.
