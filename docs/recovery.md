# Восстановление «Цеха»

> **Аудитория:** Tseren при сбое, резервные администраторы, если владелец недоступен.
> **Цель:** поднять сервер до рабочего состояния за 2-3h с нуля.
> **Актуально на:** 2026-04-29 (после Ф5)

## Текущее состояние (что работает)

| Компонент | Состояние | Проверка |
|-----------|-----------|---------|
| NixOS 24.11 | ✅ | `ssh root@95.216.75.148 nixos-version` |
| ZFS mirror (rpool) | ✅ без шифрования | `zpool status` |
| 7 systemd-таймеров | ✅ | `systemctl list-timers \| grep iwe` |
| TG-алерты при сбое | ✅ | `systemctl status iwe-failure-alert@\*` |
| Health endpoint | ✅ | `curl http://95.216.75.148:8080/health` |
| Claude CLI | ✅ v2.1.123 | `ssh tseren@95.216.75.148 claude --version` |
| Restic → B2 | ✅ | `systemctl status iwe-restic-\*` |
| Better Stack heartbeat | ✅ | uptime.betterstack.com |
| GitHub Actions CD | ✅ | Push main → rebuild автоматически |

## Шифрование (статус и план)

**Текущий пул `rpool` создан без шифрования (28 апр 2026).** ZFS encryption задаётся при `zpool create` — на живом пуле не включить без переустановки.

**Чтобы включить при следующей переустановке:**
1. В `instances/tsekh-1/values.nix` изменить `encrypt = false` → `encrypt = true`
2. Сгенерировать ключ: `dd if=/dev/urandom of=/tmp/zfs.key bs=32 count=1; xxd -p /tmp/zfs.key | tr -d '\n'`
3. Сохранить hex-ключ в 1Password (сейф `tseren-knowledge`, запись «ZFS key tsekh-1»)
4. Передать ключ в `/boot/zfs.key` через nixos-anywhere `--extra-files`
5. Запустить переустановку через nixos-anywhere

Пока шифрование выключено, **резервные копии в B2 зашифрованы** (restic client-side), данные Neon защищены.

## Доступ к серверу

| Кто | Доступ | SSH-ключ |
|-----|--------|----------|
| Tseren Tserenov | root + tseren | `основная почта владельца` — в 1Password `tseren-knowledge` |
| Первый резервный администратор | root (добавить ключ) | **Запросить в TG** → добавить в `values.nix → teamSshKeys.root` → deploy |

**Как добавить ключ первого резервного администратора:**
```bash
# В instances/tsekh-1/values.nix раскомментировать строку:
# "ssh-ed25519 AAAA...  backup-admin-1"
# Вставить реальный публичный ключ, затем:
cd ~/IWE/iwe-server-config
git add instances/tsekh-1/values.nix
git commit -m "feat: add Andrey SSH key for bus factor"
git push
# GitHub Actions CD задеплоит автоматически
```

## Сценарии восстановления

### Сценарий 1: Сломался NixOS, нужен откат

```bash
# Вариант A: rebuild --rollback
nixos-rebuild --rollback --target-host root@95.216.75.148

# Вариант B: загрузить предыдущую generation вручную
# 1. Hetzner Robot → Console → Reboot
# 2. В bootloader выбрать предыдущую generation
```

Восстановление: 30 секунд – 5 минут.

### Сценарий 2: ZFS pool не загружается после rebuild

```
1. Hetzner Robot → Activate Rescue mode (Ubuntu rescue)
2. Tseren жмёт «Reboot» в Robot
3. SSH в rescue: ssh root@95.216.75.148 (Robot покажет временный пароль)
4. Импортировать ZFS pool вручную:
   zpool import -f rpool
5. Если есть вопросы про hostid — пересобрать конфиг с новым hostid
6. Выйти из rescue, перезагрузиться нормально
```

Восстановление: 30-60 минут.

### Сценарий 3: Полная переустановка с нуля (диск утрачен, замена железа)

```
1. Hetzner Robot → Activate Rescue mode на сервере
2. Локально на машине администратора:
   git clone https://github.com/TserenTserenov/iwe-server-config.git
   cd iwe-server-config
3. Получить sops-nix PGP key из 1Password сейфа `tseren-knowledge`
4. Запустить установку:
   nix run github:nix-community/nixos-anywhere -- \
       --flake .#tsekh-1 root@<новый-IP>
5. После reboot — проверить что сервисы поднялись:
   ssh root@<IP> "systemctl --failed"
6. Восстановить секреты:
   ssh root@<IP> "mkdir -p /etc/iwe && cat > /etc/iwe/env"
   # ввести содержимое из 1Password → tseren-knowledge → «Цех /etc/iwe/env»
   # Обязательные ключи (для всех IWE timers):
   #   ANTHROPIC_API_KEY, TELEGRAM_BOT_TOKEN, TELEGRAM_CHAT_ID
   # Для iwe-activity-hub-sync (sync-iwe):
   #   LEARNING_URL, PERSONA_URL, GITHUB_TOKEN_ENCRYPTION_KEY
   # Для iwe-profiler (recalculate_derived):
   #   NEON_URL, NEON_LEARNING_URL, NEON_INDICATORS_URL, INDICATORS_URL, DT_USER_ID
7. Клонировать IWE-репозитории под /home/tseren/IWE/ (как пользователь tseren):
   sudo -u tseren bash -c "mkdir -p /home/tseren/IWE/DS-IT-systems && cd /home/tseren/IWE/DS-IT-systems && \
     git clone git@github.com:aisystant/activity-hub.git && \
     git clone git@github.com:TserenTserenov/DS-ai-systems.git"
   # Полный список зависимостей таймеров — см. iwe-server-config/CLAUDE.md
8. Восстановить из B2 содержательные данные (если применимо).
   Базы Neon — только по разделу «Восстановление базы Neon из резервной копии» ниже:
   индекс документов из копии не поднимается.
```

Восстановление: 2-3h.

### Восстановление базы Neon из резервной копии

**Копия возвращает и то, что удалили после её даты** — не только индекс: данные удалившихся людей, их учебные записи, списки источников. Готового журнала удалений для повтора пока нет (открытый вопрос РП-554). Поэтому до открытия доступа пользователям найти обращения на удаление, поступившие после даты копии, и повторить эти удаления.

**Правило (РП-554, решение пилота 16.12.2026): индекс документов из копии не поднимать.** Копии, сделанные до 16.12.2026, содержат индекс документов пользователей, в том числе удалённое позже. Структуру и остальные данные восстанавливаем, а данные таблиц `knowledge.documents`, `knowledge.file_index_status`, `knowledge.reindex_jobs` пропускаем. Индекс строится заново из GitHub. Копии с 16.12.2026 этих данных уже не содержат, порядок действий для них тот же.

1. Достать выгрузку нужной базы (ключи хранилища — `/etc/restic/b2-env` и `/etc/restic/password`, запасные в 1Password):
   ```bash
   set -a; . /etc/restic/b2-env; set +a
   export RESTIC_PASSWORD_FILE=/etc/restic/password
   restic -r b2:aisystant-neon-backup:neon-dbs restore latest --include /tmp/restic-neon/<база>.dump --target /restored
   # вместо latest можно указать номер снимка из `restic snapshots`
   # файл: /restored/tmp/restic-neon/<база>.dump
   ```
2. Восстановить по списку объектов без данных индекса. Только в новую пустую базу, не поверх рабочей; `pg_restore` версии 17 или новее. Если в выводе есть ошибки, восстановление неполное — разобрать их.
   ```bash
   pg_restore -l <база>.dump | grep -vE 'TABLE DATA knowledge (documents|file_index_status|reindex_jobs) ' > restore.list
   pg_restore -L restore.list --no-owner -d "$TARGET_URL" <база>.dump
   ```
3. Переиндексировать только источники, которые есть в самой свежей доступной копии (или в уцелевшей рабочей базе) и к которым у приложения GitHub есть доступ. Одного доступа мало: пользователь мог удалить источник, не отзывая доступ. Остальные не индексировать: удалённые пользователем удалить повторно, отключённые оставить неактивными.
4. Удалить `/restored`: там незашифрованные выгрузки.

### Сценарий 4: GitHub Actions CD сломался (не деплоится при push)

```
1. Проверить последний run: https://github.com/TserenTserenov/iwe-server-config/actions
2. Если ошибка SSH: проверить Secrets → SSH_PRIVATE_KEY, SSH_KNOWN_HOSTS
   (Settings → Secrets and variables → Actions)
3. Задеплоить вручную:
   ssh root@95.216.75.148 "cd /root/iwe-server-config && git pull && nixos-rebuild switch --flake .#tsekh-1 2>&1"
4. Smoke test: curl http://95.216.75.148:8080/health
```

Восстановление: 5-15 минут.

### Сценарий 5: Утрачен PGP-ключ для sops-nix

Худший случай — если потерян основной ключ и нет копии в 1Password.

```
1. Сгенерировать новый PGP-ключ
2. Расшифровать существующие секреты на старом ключе НЕВОЗМОЖНО — нужно перерегистрировать
   в каждом провайдере (Backblaze B2, Better Stack, Anthropic API, Telegram bot)
3. Обновить .sops.yaml на новый key fingerprint
4. Пересоздать `instances/tsekh-1/secrets.yaml` с новыми секретами
5. nixos-rebuild switch
```

Восстановление: 4-6h.

### Служба Image (РП-614): генерация картинок и видео для Zulip и @aist_me_bot

Работает пользовательскими службами `tseren` (не в `.nix` — долг: перенести в модуль), автозапуск через linger.

| Служба | Что делает |
|--------|-----------|
| `image-service` | API заданий на 127.0.0.1:8790, лимиты, допуск по окнам |
| `image-bot` | окно Zulip (бот image-bot@chat.aisystant.ai) |
| `image-tunnel` | Cloudflare-туннель `image-bot` → https://image.aisystant.ai (только пути `/v1/`) |

Код и юниты — `~/image-bot` (локальная git-история). Секреты (не в git): `~/.config/image-bot/zuliprc` (ключ бота Zulip), `~/.config/image-bot/windows.json` (токены окон и список допуска Telegram), `~/.config/higgsfield/credentials.json` (вход в Higgsfield под учёткой Tseren), `~/.cloudflared/` (сертификат зоны aisystant.ai и учётка туннеля).

Восстановление на чистом сервере:
1. Вернуть `~/image-bot`, `npm ci` в нём, затем `node node_modules/@higgsfield/cli/install.js`.
2. Higgsfield: `higgsfield auth login --port 8765` с пробросом `ssh -L 8765:127.0.0.1:8765`, ссылку открыть на машине с браузером; затем `higgsfield workspace set <id>`.
3. Zulip: новый ключ бота в настройках Zulip → `zuliprc`. Токены окон: при перевыпуске обновить `IMAGE_SERVICE_TOKEN` у пилотного бота на Railway.
4. Туннель: `cloudflared tunnel login` (выбрать aisystant.ai), учётка туннеля — `cloudflared tunnel token`/пересоздание `image-bot` и `route dns`.
5. `cp ~/image-bot/*.service ~/.config/systemd/user/ && systemctl --user enable --now image-service image-bot image-tunnel`.

Проверка: `curl https://image.aisystant.ai/v1/health` → `{"ok": true}`.

### Приёмник запросов плана (WP-561 Ф55): служба и ключ

- **Что это.** Служба `iwe-plan-receiver` принимает запросы агентов в локальный сокет `/run/iwe-plan-bridge/receiver.sock` и пишет их в очередь `/var/lib/iwe-plan-bridge/stream`. При `delivery.enable = true` служба `plan-event-bridge` проверяет запросы и публикует решения через штатный издатель; приёмник пробуждает её после устойчивой записи, независимый таймер повторяет запуск не реже чем раз в 25 секунд.
- **Ключ службы.** `/var/lib/iwe-plan-bridge/producer.key` (32 случайных байта, владелец `iwe-plan-bridge`, режим 0600) создаёт служба `iwe-plan-bridge-key` один раз. При переустановке сервера ключ создастся заново, и накопленные в очереди записи станут непроверяемыми: доставка остановится на проверке доказательства. Очередь не очищать: сначала восстановить тот же ключ и проверить сохранность принятых записей. Резервная копия создана и прочитана обратно с побайтовым совпадением 03.11 по согласию пилота: 1Password, сейф `tseren-knowledge`, запись «Цех plan-bridge key» (item `qi7oldnnj5cisqx3475penn4iq`).
- **Архив испытаний 02.11, сохранён 03.11 по решению пилота.** Полная исходная очередь с двумя запросами `acceptance-test` и `acceptance-test-2` находится в `/var/lib/iwe-plan-bridge/stream-archive-100bb8dd-d8a2-4bb7-9bf3-5bffacfeeb05` (владелец `iwe-plan-bridge`, каталог 0700). SHA256 `wal.log`: `7ecfab8b31845f4c78a6fdce878f973346e9db7587214eae8e2fbdda6d8665bd`; `intake.json`: `bab29685ce710cdfbc3b804574ae113c0f351966b7b39d38b92eb6bf4d5abfe0`. Архив не возвращать автоматически поверх рабочей очереди: это исключённые испытания, а не ожидающие исполнения запросы. Рабочая очередь создана пустой с новым `delivery_id=a9676019-ca36-422d-83e3-f39c399a3871`, `wal_epoch=1`; приёмник возобновлён. Проверка от имени службы подтвердила архив, пустую очередь и сокет. Ключ службы не менялся.
- **Отдельный доступ к GitHub, разрешён пилотом 03.11.** Ключ «Цех plan-bridge (DS-my-strategy)» (GitHub deploy key `168622355`, отпечаток `SHA256:xx+D1mvsv5By7ZwSyrh1Z7FzkGZa/Dj4PQZj1tFm0k0`) имеет чтение/запись только `TserenTserenov/DS-my-strategy`. Закрытая часть хранится зашифрованной в `secrets/plan-bridge-github.yaml`; расшифрованная копия сравнена с серверным ключом в памяти. При активации SOPS устанавливает `/var/lib/iwe-plan-bridge/github_ed25519` как ссылку на секрет в `/run/secrets`, владелец цели `iwe-plan-bridge`, режим `0600`. Доступ SSH через `/etc/iwe-plan-bridge/git-ssh` использует только этот ключ, отключает SSH-agent и сверяет официальный Ed25519-ключ GitHub. Восстановление — штатное развёртывание с действующей SOPS-идентичностью сервера; после замены сервера потребуется добавить нового получателя и перешифровать секрет с существующей административной идентичностью. Ключ `producer.key` имеет другое назначение и не заменяет этот доступ. Настройка ключа сама по себе не включает доставку или таймер.
- **Конфиг.** `/etc/iwe-plan-bridge/host.json` и `approved_rules_version` формирует модуль `plan-bridge.nix`; руками не править.
- **Первоначальная подготовка доставки 03.11.** `delivery.prepare = true` устанавливает службу `plan-event-bridge` и запускает только подготовку собственных полных клонов: `/var/lib/iwe-plan-bridge/workspace/DS-my-strategy` для чтения и `/var/lib/iwe-plan-bridge/publisher/DS-my-strategy` для публикации. Ими владеет служебный пользователь. При подготовке `delivery.enable = false` оставляло автоматический запуск и таймер выключенными, а утверждённое значение версии правил прежним до решения пилота; последующее включение описано ниже. Код доставки и используемая цепочка публикации взяты из DS-my-strategy `4eb1d48a0635c72dc491eab78220787a8b911ebf`; все 30 файлов перечислены в `vendor/plan-bridge/SOURCE` и проверяются адаптером по Git.
- **Повтор подготовки.** `iwe-plan-bridge-provision` проверяет адреса fetch/push, ветку main, полную историю и чистоту обоих клонов; служебные имя и адрес автора Git задаются при каждом успешном проходе, в том числе после прерывания первого запуска. При грязном или частично созданном клоне подготовка отказывает: ничего не удалять и не сбрасывать автоматически, сначала сохранить и разобрать состояние. После обычного развёртывания проверять завершение подготовки и активность приёмника. Перед включением доставки отдельно получить отчёт готовности от имени службы с текущей базой origin/main и утвердить вычисленную версию правил.
- **Включение утверждено пилотом 03.11: «Да, утвердить и включить».** Проверка на установленной конфигурации `71329b19e92d9a7fd9f72a7fd0d7562456c5075a` прошла все технические пункты, кроме ещё не подтверждённой на момент той проверки новой версии правил `plan-rules/1:7c618e504c6cf430fd9f49ed03c4911af35bb1a890112039f4f1afb69d1a03d8` (600 минут на 03.11, другие даты не заданы). Утверждённый вариант включает немедленный вызов `plan-event-bridge.service` после устойчивого приёма и таймер в секунды 00,25,50 каждой минуты. **Изменение 08.11 (РП-530 Ф85, принято пилотом слиянием #21):** таймер считает 5 с от конца предыдущего прохода (`OnUnitInactiveSec=5s`, первый запуск `OnActiveSec=5s`/`OnBootSec=30s`, без `OnCalendar` и `Persistent`) — сетка 00,25,50 при проходе 17 с давала зазор около 35 с вместо допустимых 30. Генератор расписания в коде моста (`plan-event-bridge.py --render-schedulers`) выдаёт тот же таймер с выпуска версии правил `e1c089db…` (08.11). Правило polkit разрешает только `start` этого юнита пользователю `iwe-plan-bridge`; широких прав управления службами не выдаёт. Старый прямой писатель удалён и в действующих общих копиях обоих хостов, перенос двух записей подтверждён; можно доверять порядку внутри коммита. После применения повторить готовность и проверить фактическую авторизацию немедленного запуска, работу таймера и отсутствие потери запроса при сбое пробуждения. Для штатного отключения новых запусков задать `delivery.enable = false` и применить конфигурацию: приёмник продолжит накопление, данные и ключи сохранятся. Уже начатый проход при этом может завершиться. Если требуется прервать его немедленно, после отключения автозапусков выполнить `systemctl stop plan-event-bridge.service`; перед возобновлением проверить очередь, курсор и результат возможной начатой публикации, не сбрасывая их. Состояние клона/очереди не сбрасывать ради повторного старта.
- **Откат.** Сценарий 1 (откат на предыдущую generation) возвращает предыдущую конфигурацию служб, включая прежний режим доставки; очередь, курсор и ключи в `/var/lib/iwe-plan-bridge` остаются на диске и не откатываются. Пользователь `iwe-plan-bridge` и группы при откате удаляются (`mutableUsers = false`), но NixOS запоминает его uid в `/var/lib/nixos/uid-map` и при повторном включении выдаёт тот же номер, поэтому владелец ключа снова совпадёт. Автоматический откат (deploy-rs) срабатывает при сбое активации и при потере SSH, но не при падении самого приёмника: после применения проверять `systemctl status iwe-plan-receiver`.
- **Модель угроз.** Решение пилота 30.10: защита от ошибок и подмены имени между своими агентами; у агентов на Цехе есть беспарольный sudo и общий ключ root и `tseren`, поэтому умысел агента вне модели (DR-06 в DS-my-strategy, п.5а).

## Где что искать

| Что | Где |
|-----|-----|
| Конфигурация NixOS | https://github.com/TserenTserenov/iwe-server-config |
| PGP-ключ sops-nix | 1Password сейф `tseren-knowledge` (передан первому резервному администратору 1 апр 2026) |
| SSH-ключи доступа | 1Password сейф `tseren-knowledge` |
| Backblaze B2 ключи | 1Password сейф `tseren-knowledge` |
| Hetzner Robot login | 1Password сейф `tseren-knowledge` |
| Better Stack API | 1Password сейф `tseren-knowledge` |
| @aist_me_bot токен | 1Password сейф `tseren-knowledge` |
| ZFS key (для следующего reinstall) | 1Password сейф `tseren-knowledge` → «ZFS key tsekh-1» (добавить при генерации) |
| Содержимое /etc/iwe/env | 1Password сейф `tseren-knowledge` → «Цех /etc/iwe/env» |
| Резервные копии Neon | Backblaze B2 bucket `aisystant-neon-backup` (восстановление через restic) |
| Снимки ZFS | На самом сервере: `zfs list -t snapshot rpool` |

## Контакты

- **Tseren Tserenov** — основной владелец, `aisystant@gmail.com`
- **Первый резервный администратор** — collaborator (SSH ключ добавить в `values.nix → teamSshKeys.root`)
- **Второй резервный администратор** — в обучении к 1 июня 2026 (R2 свод в WeekPlan)

## Добавление командного TG-канала (алерты)

Сейчас алерты при сбое идут только в личный чат Tseren (`TELEGRAM_CHAT_ID`).

Чтобы добавить командный канал:
```bash
ssh root@95.216.75.148
# Добавить в /etc/iwe/env:
echo "TELEGRAM_TEAM_CHAT_ID=-1001234567890" >> /etc/iwe/env
# Перезапустить таймеры (активируются сами при следующем запуске)
# Проверить: systemctl status iwe-failure-alert@iwe-scheduler.service
```

Бот должен быть добавлен в командный канал как администратор (право «Публикация сообщений»).

## События LMS через туннель (bridge-2-lms-poller, WP-542 Ф11)

Служба `bridge-2-lms-poller` читает события LMS через туннель `wg-lms` и шлёт их в event-gateway. При восстановлении сервера нужны:
1. рабочая копия `~/IWE/DS-IT-systems/bridge-2-events-poller` на коммите из `instances/tsekh-1/default.nix` (`tsekh.bridge2LmsPoller.commit`), без локальных правок — иначе служба не стартует;
2. файл `~/.secrets/bridge-2-lms-poller.env` (права 600): `LEARNING_DATABASE_URL` (прямой адрес, не пул — служба держит блокировку единственной копии), `PERSONA_DATABASE_URL`, `EVENT_GATEWAY_URL`, `BATCH_SIZE`, `POLL_INTERVAL_SEC`, `SOURCE_NAME=bridge-2-lms-poller`; значения — из службы `bridge-2-lms-poller` на Railway;
3. файл туннеля `~/.secrets/lms-wg.env` (`AISYSTANT_PG_URL`).
Код выхода 75 — другая копия держит блокировку (служба не перезапускается). Обновление кода: перевести рабочую копию на новый коммит и поменять `commit` в инстансе одним изменением.
