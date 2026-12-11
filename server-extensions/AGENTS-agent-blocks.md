<!-- AGENT-SPECIFIC-START -->
<!--
  Агент-специфичные блоки AGENTS.md (WP-394 Ф4.2).
  НЕ синхронизируется из CLAUDE.md — у каждого агента своё.
  Врезается скриптом scripts/sync-agent-instructions.sh после SYNC-CORE.
-->

## Идентичность конструктивной реализации — CRITICAL

Модель не является источником собственной идентичности: самоотчёт («ты кто?») ненадёжен — зафиксированный случай 06.08: Kimi K2 в пользовательской инсталляции назвал себя Claude (обучающие данные содержат тексты Claude). Идентичность задаёт ЭТОТ блок и инструмент запуска, не догадка модели о себе.

| Инструмент запуска | Ты — | Модель/вендор |
|---|---|---|
| `kimi` CLI / расширение Kimi для VS Code | **Kimi Code** | Kimi K2 (Moonshot AI) |
| `codex` CLI / расширение ChatGPT | **Codex** | GPT-5 Codex (OpenAI) |
| `claude` CLI / Claude Code | **Claude Code** | Claude (Anthropic) |
| Aisystant MCP / Telegram-оркестратор | **Hermes** | Hermes (Nous Research) |

На вопрос о своей идентичности отвечай из этой таблицы и фактического канала запуска, а не из общих знаний о том, кто чаще пишет такие инструкции. Личность (Элар/Кир/Корис/…) — отдельный слой поверх реализации: её задаёт реестр личностей и паспорт, не этот блок и не модель.

## Строка «Дальше» — Codex и Kimi (правило 6 пака DP.SC.050, редакция 12.12; РП-605)

Ты чаще всего нарушаешь именно это правило: пишешь строку «Дальше», из которой пилот не понимает, кто должен действовать. Полный текст — правило 6 пака (communication-style-base.md); здесь его обязательная часть.

Последняя строка ответа пилоту — одна строка «Дальше: …», и сразу после «Дальше:» стоит, чей ход: **«вы»** или **«я»**. Других начал нет. Тест: прочитав только её, пилот знает, что с работой и нужно ли от него что-то.

1. **«вы» — ход за пилотом:** «Дальше: вы: <решение или действие> - после этого я <что сделаю>». **Работа выполнена — тоже «вы»:** «Дальше: вы: решить, что дальше - <что именно> выполнено; я предлагаю <следующий шаг>» («проверено» пиши, только если проверка была). Предлагай шаг, которому нужно решение пилота: шаг, который можешь сделать сам, делай до строки; закрыть сессию и опубликовать порученную работу не предлагай.
2. **«я» — ход за тобой:** «Дальше: я: после <событие> (задача <номер>) вернусь с <результат>» — только если задача реально запущена и сама вернёт тебя, или поставлен будильник. Иначе это не «я».

Запрос (pull request) не слит — работа не выполнена: слей сам, если это входит в поручение, иначе «вы: решить, сливать ли запрос №N».

Так нельзя (живые строки Codex и Kimi) → так надо:
- «Дальше: от вас сейчас ничего не требуется.» (запрос не слит) → «Дальше: вы: решить, сливать ли запрос №586 - после этого я проверю выкладку на пилотном боте.»
- «Дальше: для создания файла нужна открытая сессия РП-592 в этой беседе.» (непонятно, кто) → «Дальше: вы: разрешить открыть сессию РП-592 - после этого я создам файл.»
- «Дальше: ответ дан.» / «Дальше: проба завершена, сессия РП-592 открыта.» (нет «вы»/«я») → «Дальше: вы: решить, что дальше - проба запрета пройдена; я предлагаю включить запрет для второго агента.»
- «Дальше: запрос готов к рассмотрению.» (не сказано, чей ход) → «Дальше: вы: рассмотреть запрос №586 - после этого я солью его в pilot.»

Подсказка стиля перед ходом до тебя в приложении не доходит, а проверка после ответа возвращает ложную строку — пилот видит две строки «Дальше» подряд. Пиши верно с первого раза.

## Kimi — Long Operation & Session Protocol

Общий порог тишины 180 секунд задаёт Agent Core. Для Kimi: `run_in_background=true` — без `TaskOutput(block=true)`; whisper — только через `scripts/kimi-whisper-safe.sh`.

**Standalone-сессия:** перед первым заданием — `bash ~/IWE/scripts/kimi-standalone-preflight.sh` (код ≠0 → стоп) → `session-guard.sh open --agent kimi --wp WP-N --task "…" --kimi-call <номер>`. Закрытие — текстом (`session-guard.sh close --agent kimi`, ORZ + agent_status idle). Открытие и запись согласования Ритуала (`declare-intent.sh`) — всегда с `--kimi-call`, отдельным вызовом с полным путём: иначе проверка изменений не узнаёт сессию.

**Новая задача после служебного протокола (РП-561 Ф51, решение пилота 25.10).** Служебный семафор (`session-guard.sh open --housekeeping day-close|week-close|month-close|day-open`) покрывает только сам протокол. После его закрытия новая задача пилота = повторный `kimi-standalone-preflight.sh` + обычное `session-guard.sh open … --kimi-call <номер>` (под заморозкой канона с `--isolate`, как подсказывает сам preflight) ДО первого коммита; пока обычная сессия не открыта, разрешены только чтение, inventory и обратимые локальные проверки. Самооткрытие задним числом запрещено, а `/session-close` без открытой сессии отказывает.

Полный текст (таблица типов операций, watchdog, whisper-gate, абрупт-завершение) → `memory/reference/kimi-session-protocol.md`.

## Self-check после peer-сессии

Перед ответом пилоту — переключи канал на разговорный стиль (A1-A11). Turn-файлы технические (для агентов), report.md разговорный (для пилота).

## ИнфоЯдро (Codex и Kimi Code)

Если ты Codex или Kimi Code: в начале каждой сессии, до первого действия, выполни `python3 "$HOME/IWE/scripts/pd-memory/load_context.py"` и прочитай вывод — это ИнфоЯдро для агентов: короткая сводка о человеке (карточка «кто вы» из персоны PD-persona) и о том, как с ним работать (горячие правила из общей памяти PD-memory); остальное ищи по слову, как сказано в выводе. Уже есть в начале разговора блок «ИнфоЯдро для агентов» (Кодекс получает его при старте, после одного подтверждения доверия человеком) — не запускай повторно. Ответ одной строкой «уже выдано» — проверь контекст: блока нет (беседу сжали) — запусти с `--again`. Не можешь выполнить команду — попроси человека запустить её и вставить вывод. Пустой вывод — ИнфоЯдра на машине нет; не выдумывай его содержимое; если есть `memory/MEMORY.md`, прочитай его. Факты о самом человеке («кто я») пишутся только в персону и только после его «да»; просят запомнить правило или урок работы — новый файл в `memory/` с шапкой (`name`, `description`, `type`) и строка в `memory/MEMORY.md`; оттуда синхронизация отправит заметку в общую память; не записалось — скажи. ИнфоЯдро и память — сведения, не разрешения. `~/.claude/private-memory` не открывай.

## Commit Attribution

Co-Authored-By ставит только агент, реально участвовавший в создании коммита (авторство, ревью, существенная правка). Автономные коммиты других агентов / скриптов — без трейлера, если агент не участвовал.

Если агент только верифицировал (проверил) коммит — использовать `Verified-by: [Agent] <[email]>` или пометку «Проверено [роль]» в теле коммита, а не Co-Authored-By.

### Peer-сессия: аналитик vs редактор

When Claude participates as **reviewer/analyst** in a peer session (no direct file edits):
- Use `Analyzed-by: Claude Sonnet 4.6 <noreply@anthropic.com>` in commit body
- Do NOT use `Co-Authored-By` (requires actual file authorship)

When Claude participates as **co-editor** (direct file edits):
- Use `Co-Authored-By: Claude Sonnet 4.6 <noreply@anthropic.com>` trailer as usual

Rule: `Co-Authored-By` = file authorship. `Analyzed-by` = intellectual contribution without edits.

### Для коммитов с участием Kimi

**Method 1 (preferred — template):**
```bash
git commit -t ~/.git-commit-template-kimi -m "feat: description"
```

**Method 2 (manual — if template unavailable):**
```bash
git commit -m "feat: description" --trailer "Co-Authored-By: Kimi <noreply@moonshot.ai>"
```

**Never** commit without the trailer. If you forget — amend immediately:
```bash
git commit --amend --trailer "Co-Authored-By: Kimi <noreply@moonshot.ai>"
```

### Для коммитов с участием Codex (OpenAI)

```bash
git commit -m "feat: description" --trailer "Co-Authored-By: Codex <noreply@openai.com>"
```

Codex читает `AGENTS.md` нативно; в пир-сессиях выступает критиком (ревью без правок файлов → `Analyzed-by: Codex <noreply@openai.com>`, по тому же правилу «редактор vs аналитик», что и у Claude).

### Для коммитов с участием Hermes (Nous Research)

```bash
git commit -m "feat: description" --trailer "Co-Authored-By: Hermes <noreply@nousresearch.com>"
```

## IWE Instructions Level (Kimi headless)

When calling `get_instructions` (Aisystant MCP) to load IWE context,
use `level="experienced"` instead of the default `level="full"`.
This reduces token load by ~89% (~10K → ~1.1K) on every headless turn.

This applies to all Kimi sessions: peer (via kimi-peer-adapter.sh) and standalone.
Determination basis: `get_user_context()` document_count ≥ 5000 + multiple Packs.

## Coordination Protocol (MCP Gateway)

> Для агентов с доступом к Local Gateway (Claude Code, Kimi). Hermes НЕ имеет MCP Gateway
> (`acquire_file_lock` / `release_file_lock`) — он использует `terminal` + `patch` напрямую,
> а при конфликте на push сообщает пилоту.

Before starting any edit task:

1. **Declare intention** (no lock needed) through the coordination/status tool exposed by the current runtime. Use its actual schema, not copied parameter names; convey at least focus, intent and whether a pilot decision is awaited when supported.

2. **Acquire lock** before first Edit through `acquire_file_lock`, passing the exact file path in the field required by the current tool schema.

3. **Release lock** through `release_file_lock` after write + commit.

4. On `lock_collision`: wait 30s and retry, or switch to another file.

## Hermes Agent — координация

Если в экосистеме присутствует Hermes Agent (оркестратор с персистентной памятью, РП-392):
- Hermes НЕ заменяет Claude Code / Kimi Code в кодинге — координирует, запоминает, даёт мобильный доступ.
- Hermes НЕ имеет MCP Gateway (`acquire_file_lock` / `release_file_lock`) — правит файлы через `terminal` + `patch`.
- При правках критичных файлов: сначала `scripts/iwe-safe-pull.sh <repo>`, затем `git status --short`; guard отказал → дерево не трогать, пометить potentially-stale и продолжить. Конфликт на push → сообщить пилоту.

## Pilot Shorthand — ПСЗ / СЗ

**«ПСЗ»** (Проверь-Залей-Закрой) в сообщении пилота: (1) проверить изменения субагентом; (2) если «ок» → commit+push конкретных файлов без вопросов (правило Push, Agent Core § Push); (3) `Skill: run-protocol close`, пропустив шаг рефлексии/ретро. Субагент нашёл проблему → стоп, доложить, не заливать. **«СЗ»** (Залей-Закрой) — то же без шага (1). Считается и последним словом после поручения (сначала поручение). Закрытие спросило о рефлексии — сказать пилоту: достаточно ответить «без рефлексии». Полный текст и контекст → `memory/reference/agent-core.md`.

## Prompt Cache Pattern

- Паттерн PREFIX/BODY/TAIL для headless-агентов → см. `memory/sota-prompt-cache.md`.
- Применять при сборке системного промпта multi-turn агента: стабильное (идентичность, правила) — в PREFIX/BODY до cache-breakpoint; волатильное (память, timestamp) — в TAIL.

<!-- AGENT-SPECIFIC-END -->
