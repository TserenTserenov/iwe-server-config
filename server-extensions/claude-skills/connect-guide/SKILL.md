---
name: connect-guide
description: Подключить персональное руководство пилота — установить GitHub App «Aisystant Personal Guide» на репо DS-personal-guide. Ссылку установки выдаёт бот по /connect_guide; скилл ведёт по шагам и проверяет успех через github_status MCP. Используй когда пилот говорит «подключи руководство», «установи app», «настрой репо», «connect personal guide» — или для ступени 3-4 (VS Code-primary канал).
argument-hint: "без аргументов: ссылку установки выдаёт только бот"
experimental: true
sunset: "после WP-303 (вынос OAuth Gateway в standalone сервис с прямой Ory-аутентификацией; W21+)"
related: [WP-149, WP-301, lesson, lesson-close, personal-guide-start]
version: 1.1.0
layer: L3
status: active
triggers:
  slash: [/connect-guide]
  phrases:
    - "подключи руководство"
    - "установи app персонального руководства"
    - "настрой репо руководства"
    - "скилл подключение персонального руководства"
routing:
  executor: sonnet
  deterministic: false
agents: single
interaction: multi-step
gates_required: []
gates_enforced: []
gates_rationale: "операционный скилл; WP Gate применим только при создании нового РП, не для операционных вызовов"
audience: user
runs_on: [claude, kimi, codex]
---

# /connect-guide — подключить персональное руководство (VS Code канал)

> ⚡ **Алгоритм, не диалог.** Шаги 1-5 последовательно.

> 🔒 **С 01.12.2026 (РП-262 Ф3б, шаг 0) ссылку установки выдаёт только бот** — подписанной, в чате самого человека, на 24 часа. Адрес `/auth/github_app/setup?telegram_user_id=N` больше не работает: по нему любой, кто знал номер Telegram, мог привязать свою установку к чужому человеку. Скилл не строит ссылку сам и не спрашивает номер Telegram.

> **Парный канал к боту:** `/connect_guide` в Telegram делает то же самое через бот-кнопку.
> Этот скилл — для пилотов, работающих primary в VS Code / Claude Code (ступени 3-4 по SC.020).

## When to use

Подключить персональное руководство пилота — установить GitHub App «Aisystant Personal Guide» на репо DS-personal-guide. Ссылку установки выдаёт бот по /connect_guide; скилл ведёт по шагам и проверяет успех через github_status MCP. Используй когда пилот говорит «подключи руководство», «установи app», «настрой репо», «connect personal guide» — или для ступени 3-4 (VS Code-primary канал).

## Контракт скилла

- **Вход:** аккаунт Aisystant с активной подпиской БР; пилот уже прошёл онбординг в Telegram-боте (хотя бы /start, чтобы создалась запись в dt_tokens). Доступ к `mcp__claude_ai_IWE__github_status`.
- **Выход:** GitHub App установлен на репо `<user>/DS-personal-guide`, mapping (chat_id, installation_id, repo) в Neon secrets DB. Пилот может запускать `/lesson` и `/lesson-close`.
- **Время:** 3-5 мин (включая выбор репо в GitHub UI).
- **Не делает:** не создаёт репо `DS-personal-guide` (это `/personal-guide-start`); не делает первый рендер (это `/personal-guide-render`); не запускает first lesson (это `/lesson`).

## Algorithm

## Шаг 1. Убедиться, что человек пользуется ботом

Ссылку установки выдаёт бот (`@aist_me_bot`, пилотный — `@aist_pilot_bot`). Если человек ещё не запускал бот — попроси открыть его и нажать /start. Номер Telegram не спрашивай: он не нужен.

## Шаг 2. Проверить пред-условия

Через Bash:
```bash
# проверить что репо личного руководства локально склонирован — канон DS-personal-guide,
# либо legacy personal-guide (пользователи, мигрировавшие до WP-559, не переименовываются)
test -d ~/DS-personal-guide || test -d ~/IWE/DS-personal-guide || \
test -d ~/personal-guide || test -d ~/IWE/personal-guide && echo "repo OK" || echo "no local clone"
```

Если репо нет локально:
- Запусти `/personal-guide-start` сначала (создаст репо `DS-personal-guide`)
- Если репо уже создан на GitHub, но не локально — сначала проверь через `github_status`/`personal_list_sources` фактическое имя (может быть legacy `personal-guide`), потом клонируй под этим именем: `git clone https://github.com/<github_username>/<фактическое-имя>.git ~/<фактическое-имя>`

Не блокируй на этом — пилот может склонить позже. Просто проинформируй.

## Шаг 3. Попросить ссылку у бота

Скажи пилоту:
```
Открой бот @aist_me_bot (пилотный — @aist_pilot_bot) и отправь команду /connect_guide.
Бот пришлёт кнопку «📥 Установить GitHub App» — нажми её (ссылка действует 24 часа).
```

Скажи пилоту:
```
Когда откроется страница установки на GitHub:
1. Выбери свой репо личного руководства — `DS-personal-guide` для новых пользователей, `personal-guide` если у тебя старое имя (если в списке нет — нажми «All repositories» или «Only select repositories» → найди его)
2. Нажми «Install»
3. GitHub отправит тебя на страницу «✅ App установлен»
4. Вернись сюда и скажи «готово»
```

## Шаг 4. Подождать подтверждение

Жди реплику пилота «готово» / «done» / «установил» / «установлено».

После реплики — верификация через `mcp__claude_ai_IWE__github_status`:
- Если tool возвращает данные с признаком App installed (или просто GitHub connected — это уже подтверждает успех flow) → шаг 5
- Если tool возвращает ошибку или connected=false — спроси: «Telegram пришло ли сообщение "✅ GitHub App установлен"? Если нет — возможно, проблема с identity-mapping или нужно выполнить /start в боте сначала».

Если `github_status` не отражает App-installation (это не стандартный signal MCP сейчас) — полагайся на **слово пилота + ссылка на TG-уведомление** как primary confirmation.

## Шаг 5. Подтвердить готовность

После подтверждения:

```
✅ Подключение завершено.

Готовы основные команды для занятий:
• /lesson [дата] — пройти занятие из guide/ и panel/
• /lesson-close — закрыть занятие, push в lesson/, обновить ЦД

Следующий шаг — запусти первый рендер руководства:
• /personal-guide-render — Портной создаст 6 файлов в репо + первое занятие

Контур замкнут:
  Портной → guide/ и panel/ → /lesson → /lesson-close → push lesson/ → webhook → ЦД → завтрашнее руководство
```

## Граничные случаи

| Ситуация | Действие |
|---|---|
| Пилот не пользуется ботом | Сказать: «Зайди в `@aist_me_bot`, нажми /start, затем /connect_guide». Другого пути выдать ссылку нет |
| `mcp__claude_ai_IWE__github_status` вернул `not connected` | Identity-mapping ещё не создан. Сначала `/github` в боте (OAuth) → потом /connect-guide |
| Страница «Ссылка устарела» | Ссылка старше 24 часов или старого вида — снова отправить /connect_guide в бот |
| После Install у пилота не пришло TG-сообщение | Возможные причины: (a) пилот не запускал бот, (b) callback не сработал, (c) установка уже привязана к другому аккаунту (страница «Эта установка уже привязана») — к администратору |
| Пилот пытается запустить /connect-guide ДО создания репо DS-personal-guide | Скажи: сначала `/personal-guide-start` (он создаст репо), потом /connect-guide |
| Уже установлен (повторный вызов) | После redirect на callback GitHub покажет «App already installed» — это нормально, mapping обновится |

## Связь с другими механизмами

- **Источник ссылки:** `/connect_guide` в боте (handlers/settings.py в aist_bot_newarchitecture) — подписанная ссылка `?link=` (clients/github_app.setup_link)
- **Backend:** `oauth_server.py:/auth/github_app/setup` (принимает только подписанную ссылку) + `/auth/github_app/callback` (save mapping; установку, привязанную к другому чату, не перепривязывает)
- **БД:** `github_connections.app_installation_id` (миграция 014)
- **Webhook:** `/webhook/github/workbook` — приём push events от установленного App, маршрутизация по installation_id

## Архитектурное замечание (для понимания)

Этот скилл — **MVP-canal B** из SC.020. По исходному дизайну канал B должен принимать identity напрямую через Ory SSO, без бота. Сейчас ссылку выдаёт бот в чате человека, потому что:

- Aisystant MCP не отдаёт `ory_user_id` напрямую в скиллы (требует расширения MCP gateway)
- Setup endpoint не имеет Ory-OAuth flow (вся OAuth-логика в боте, не вынесена)

Полное решение — **WP-303 (вынос OAuth Gateway)** + расширение setup endpoint для Ory-direct-flow. Текущий скилл работает для пилотов с Telegram identity (большинство case'ов для пилотного запуска).

## Антипаттерны

- ❌ Не строить ссылку установки самому (`?telegram_user_id=`) — бот её отвергнет, и это закрытая дыра безопасности
- ❌ Не пытаться установить App на чужой репо — App должен ставиться пилотом на его собственный DS-personal-guide
- ❌ Не обходить TG-уведомление как primary signal of success — это самый надёжный путь подтверждения
- ❌ Не делать polling БД из скилла — антипаттерн (skill ≠ persistent worker)
