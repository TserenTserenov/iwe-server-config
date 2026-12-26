#!/usr/bin/env bash
# scripts/sync-extensions.sh — синхронизация L3 файлов с Mac в server-extensions/
#
# Использование (на Mac):
#   bash scripts/sync-extensions.sh
#   git add server-extensions/ && git commit -m "sync: extensions" && git push
#
# Что делает:
#   ~/IWE/CLAUDE.md                                           → server-extensions/CLAUDE.md
#   ~/IWE/AGENTS.md + AGENTS-agent-blocks.md                  → server-extensions/ (инструкции Codex/Kimi и источник сборки)
#   ~/IWE/scripts/                                            → server-extensions/scripts/
#   ~/IWE/extensions/                                         → server-extensions/extensions/
#   ~/IWE/.claude/skills/                                     → server-extensions/claude-skills/        (все скиллы)
#   ~/IWE/.claude/hooks/                                      → server-extensions/claude-hooks/
#   ~/IWE/.claude/scripts/                                    → server-extensions/claude-scripts/
#   ~/IWE/.claude/lib/                                        → server-extensions/claude-lib/
#   ~/IWE/.claude/rules/                                      → server-extensions/claude-rules/
#   ~/IWE/.claude/rules-lazy/                                 → server-extensions/claude-rules-lazy/
#   ~/IWE/.claude/agents/                                     → server-extensions/claude-agents/
#   ~/IWE/.claude/detectors/                                  → server-extensions/claude-detectors/
#   ~/IWE/.claude/bin/                                        → server-extensions/claude-bin/
#   ~/IWE/.claude/config/                                     → server-extensions/claude-config/
#   memory/*.md с explicit delivery: managed + delivery_authority: root-repository
#                                                              → server-extensions/memory/ (см. classify-memory.py)
#
# После push → CD деплоит → activation script на сервере распаковывает в правильные пути.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DST="$REPO_ROOT/server-extensions"
SOURCE_ROOT="${IWE_EXTENSIONS_SOURCE_ROOT:-$HOME/IWE}"

if [ ! -d "$SOURCE_ROOT/scripts" ]; then
    echo "ERROR: $SOURCE_ROOT/scripts не найден — источник расширений неполон" >&2
    exit 1
fi

echo "Синхронизация в $DST/..."

mkdir -p "$DST"/{scripts,extensions,claude-skills,claude-scripts,claude-hooks,claude-lib,claude-rules,claude-rules-lazy,claude-agents,claude-detectors,claude-bin,claude-config,memory}

# ROOT_COMMIT_SHA — читается iwe-extensions-sync.nix activation script для
# iwe-release.json (version-handshake, WP-484). Пишется здесь, не в Nix,
# потому что git доступен на Mac в момент staging, не на сервере в момент
# сборки (nix build sandbox не имеет сетевого доступа к .git).
git -C "$SOURCE_ROOT" rev-parse HEAD > "$DST/ROOT_COMMIT_SHA"

# Deliver the generated instructions together with their source blocks.
# Missing input must stop the snapshot, not leave a stale staged projection.
for instruction in CLAUDE.md AGENTS.md AGENTS-agent-blocks.md; do
    cp "$SOURCE_ROOT/$instruction" "$DST/$instruction"
done

# WP-538 Ф8 (11.09, пир-сессия Codex+Kimi): регресс-гейт для источников,
# шлющих Telegram напрямую через curl (git-dirty-guard.sh/semaphore-watchdog.sh/
# day-open-preflight.sh) — они физически не видны рантайм-гейту допуска
# scripts/lib/telegram.sh, потому что сознательно от него не зависят (Nix-
# деплой из этого репозитория, не из DS-my-strategy). Это единственная точка,
# через которую гарантированно проходит любая правка перед попаданием на
# сервер, независимо от того, где она сделана — в ~/IWE/scripts (обычный путь)
# или руками в server-extensions/scripts (нештатный).
LINT="${SYNC_EXTENSIONS_LINT:-$HOME/IWE/DS-my-strategy/scripts/tests/telegram-raw-text-lint-smoke.sh}"
if [ ! -x "$LINT" ]; then
    echo "ERROR: $LINT не найден или не исполняем — это единственный гейт для 3 raw-curl watchdog-скриптов, синк остановлен" >&2
    exit 1
fi
echo "Проверка читаемости Telegram-текста (raw-curl источники)..."
bash "$LINT" || { echo "ERROR: сырой Telegram-текст найден — синк остановлен, см. вывод выше" >&2; exit 1; }

# WP-568 Ф12 С4 (ArchGate 06.11.2026): a root script that sends through
# `iwe-notify --source <id>` needs a trusted row in the gateway allowlist,
# otherwise its alert is quarantined and reaches only a digest line.
# Only warns, never stops: the allowlist lives in a governance checkout that
# may lag behind this source, and a stop here would halt delivery of every
# extension, not just one alert. The quarantined alert still reaches the
# day-close digest. Scans only the tree this sync delivers.
SOURCES_CHECK="${SYNC_EXTENSIONS_SOURCES_CHECK:-$HOME/IWE/DS-my-strategy/scripts/tests/iwe-notify-sources-smoke.sh}"
if [ ! -f "$SOURCES_CHECK" ]; then
    echo "WARN: $SOURCES_CHECK не найден — источники iwe-notify в этот раз не сверены" >&2
elif ! IWE_NOTIFY_SOURCES_DIRS="$SOURCE_ROOT/scripts" bash "$SOURCES_CHECK" >&2; then
    echo "WARN: вызов iwe-notify без доверенной строки отправителя — его тревога уйдёт в карантин (строка в сводке); синк продолжен, см. вывод выше" >&2
fi

rsync -a --delete "$SOURCE_ROOT/scripts/"                 "$DST/scripts/"
rsync -a --delete "$SOURCE_ROOT/extensions/"              "$DST/extensions/"
# Все скиллы целиком — раньше копировался только day-open, из-за этого audit-installation
# и др. отсутствовали на сервере (SchedulerReport 6 мая «Source not found»).
rsync -a --delete "$SOURCE_ROOT/.claude/skills/"          "$DST/claude-skills/"
rsync -a --delete "$SOURCE_ROOT/.claude/hooks/"           "$DST/claude-hooks/"
rsync -a --delete "$SOURCE_ROOT/.claude/scripts/"         "$DST/claude-scripts/"
# WP-484 (24.09.2026, пир-сессия 2026-09-24-08): эта пара отсутствовала —
# server-extensions/claude-lib отставал от источника (1 файл вместо 8),
# скрипты в server-extensions/scripts ссылались на несуществующие
# .claude/lib/frontmatter.sh, iwe_event_emit.sh, behaviour-report.sh.
rsync -a --delete "$SOURCE_ROOT/.claude/lib/"              "$DST/claude-lib/"
# WP-7 F130 (15.10.2026, пир-сессия 2026-10-15-39-wp7-open-phases): эта пара
# отсутствовала с самого начала пайплайна — на tsekh-1 не было ~/IWE/.claude/rules/
# и .claude/rules-lazy/, хотя корневой CLAUDE.md безусловно ссылается на
# .claude/rules/{formatting,distinctions}.md и .claude/rules-lazy/*.md.
rsync -a --delete "$SOURCE_ROOT/.claude/rules/"            "$DST/claude-rules/"
rsync -a --delete "$SOURCE_ROOT/.claude/rules-lazy/"       "$DST/claude-rules-lazy/"
# WP-5 Ф69 (03.11.2026): subagent definitions were never delivered -- tsekh-1
# kept wp-sync-actualizer.md from 17.09, so the inbox step added to it on
# 02.11 (commit 26343a0 in iwe-local-config) never reached the server.
rsync -a --delete "$SOURCE_ROOT/.claude/agents/"           "$DST/claude-agents/"
# WP-592 F12 (13.12.2026): the Stop hooks (p5-stop-reminder.sh and others) call
# .claude/detectors/*.sh, which were never delivered -- tsekh-1 kept a 17.09 copy
# without detector_permission_request.sh, so AR.002 never fired there.
rsync -a --delete "$SOURCE_ROOT/.claude/detectors/"        "$DST/claude-detectors/"
# WP-545 (26.12.2026): .claude/bin (guarded-rm) was never delivered -- tsekh-1 kept
# a 22.10 copy without the NixOS rm path, so every guarded deletion was refused.
rsync -a --delete "$SOURCE_ROOT/.claude/bin/"              "$DST/claude-bin/"

# WP-545 (26.12.2026): .claude/config (detector list, guarded-rm roots) was never
# delivered, so changes made in the source did not reach tsekh-1.
rsync -a --delete "$SOURCE_ROOT/.claude/config/"           "$DST/claude-config/"

# Memory: classify-memory.py решает, что managed (см. модуль для критерия
# и обоснования — hardcoded-список из 9 имён был тем же классом дыры, что
# 03.08 нашла для root<->FMT-шаблона: файл появился в memory/, никто не
# вспомнил добавить его в список, дальше он просто не доставлялся).
CLASSIFIER="${SYNC_EXTENSIONS_CLASSIFIER:-$REPO_ROOT/scripts/classify-memory.py}"
python3 "$CLASSIFIER"

echo ""
echo "Изменения:"
cd "$REPO_ROOT"
git -C "$REPO_ROOT" status --short server-extensions/ || true

echo ""
echo "Готово. Дальше:"
echo "  cd $REPO_ROOT"
echo "  git add server-extensions/"
echo "  git commit -m 'sync: extensions'"
echo "  git push                 # CD автоматически задеплоит на tsekh-1"
