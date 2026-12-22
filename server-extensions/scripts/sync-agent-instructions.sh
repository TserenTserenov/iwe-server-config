#!/usr/bin/env bash
# routing: utility  deterministic=true
# see WP-394 Ф4.2, DP.SC.159
# sync-agent-instructions.sh — генерация AGENTS.md из единого ядра CLAUDE.md + agent-blocks
#
# Single-source инструкций агентов (WP-394 Ф4.2). Устраняет молчаливую дивергенцию
# между CLAUDE.md (Claude), AGENTS.md (Kimi) и инструкциями Hermes.
#
# Сборка (полная регенерация, НЕ маркерная вставка):
#   AGENTS.md = [header] + [KIMI-BOOTSTRAP] + [SYNC-CORE из CLAUDE.md]
#               + <!-- AGENT-BLOCKS-START --> + [остальные AGENTS-agent-blocks.md] + <!-- AGENT-BLOCKS-END -->
#
# Kimi CLI 1.43 reads only the first 32 KiB of AGENTS.md (WP-589 F29, probe 15.12.2026:
# everything past byte 32768 never reached the model). The section between
# KIMI-BOOTSTRAP-START/END in AGENTS-agent-blocks.md is therefore moved to the top;
# it tells Kimi to load the InfoCore and to read the cut tail from the
# AGENT-BLOCKS-START marker on. The build fails (exit 4, AGENTS.md untouched) when
# the bootstrap or that marker would end past the 32 KiB budget, less the source note
# Kimi puts before the file and counts against it and a reserve for the longer notes
# of other hosts and worktrees (PATH_RESERVE below); a larger file only
# warns on stderr and names the sections Kimi does not see.
#
# Источники (в $IWE_ROOT, default $HOME/IWE):
#   CLAUDE.md             — секция между <!-- SYNC-CORE-START --> и <!-- SYNC-CORE-END -->
#   AGENTS-agent-blocks.md — агент-специфика (commit attribution, MCP, instructions level)
#
# Использование:
#   ./sync-agent-instructions.sh            # dry-run: unified diff, без записи (DEFAULT)
#   ./sync-agent-instructions.sh --force    # записать AGENTS.md (с бэкапом .bak)
#   ./sync-agent-instructions.sh --check    # exit 1 если drift (для CI / Day Open), без записи
#   ./sync-agent-instructions.sh --with-hermes  # дополнительно сгенерить persona.md Гермеса
#   ./sync-agent-instructions.sh --with-grok    # выжимка блокирующих правил в ~/.grok/AGENTS.md (окно Grok 10 000 символов)
#   ./sync-agent-instructions.sh --help
#
# Переменные окружения:
#   IWE_ROOT            — корень рабочего пространства (default $HOME/IWE)
#   HERMES_RUNTIME_DIR  — каталог рантайма Hermes для --with-hermes (default $HOME/.hermes)
#
# Инвариант: CLAUDE.md SYNC-CORE — source-of-truth общего ядра. AGENTS.md derived, не править руками.

set -euo pipefail
# Load unified environment: WORKSPACE_DIR, IWE_ROOT, IWE_SCRIPTS, etc.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The bootstrap reassigns SCRIPT_DIR to its own folder (.claude/lib); keep ours.
GENERATOR_DIR="$SCRIPT_DIR"
source "$SCRIPT_DIR/../.claude/lib/iwe-env-bootstrap.sh" || exit 1
CLAUDE_MD="$IWE_ROOT/CLAUDE.md"
BLOCKS_MD="$IWE_ROOT/AGENTS-agent-blocks.md"
OUT_MD="$IWE_ROOT/AGENTS.md"
HERMES_DIR="${HERMES_RUNTIME_DIR:-$HOME/.hermes}"
GROK_DIR="${GROK_RUNTIME_DIR:-$HOME/.grok}"

MODE="dry-run"
WITH_HERMES=0
WITH_GROK=0
for arg in "$@"; do
  case "$arg" in
    --force)       MODE="force" ;;
    --check)       MODE="check" ;;
    --with-hermes) WITH_HERMES=1 ;;
    --with-grok)   WITH_GROK=1 ;;
    --help|-h)
      grep '^#' "$0" | sed 's/^# \{0,1\}//' | head -32
      exit 0 ;;
    *) echo "Неизвестный аргумент: $arg (см. --help)" >&2; exit 2 ;;
  esac
done

# --- Валидация источников ---
for f in "$CLAUDE_MD" "$BLOCKS_MD"; do
  if [ ! -f "$f" ]; then
    echo "[ERROR] Источник не найден: $f" >&2
    exit 1
  fi
done

# --- Guard: маркеры SYNC-CORE обязаны присутствовать (pre-миграция завершена?) ---
if ! grep -q '<!-- SYNC-CORE-START -->' "$CLAUDE_MD" || ! grep -q '<!-- SYNC-CORE-END -->' "$CLAUDE_MD"; then
  echo "[ABORT] В $CLAUDE_MD нет маркеров <!-- SYNC-CORE-START/END -->." >&2
  echo "        Pre-миграция не завершена — разметь ядро ДО генерации (WP-394 Ф4.2)." >&2
  exit 3
fi

# --- Извлечь SYNC-CORE ядро (между маркерами, не включая сами маркеры) ---
extract_core() {
  # Маркеры якорятся ^...$ — строка-маркер внутри тела ядра не закроет блок преждевременно.
  awk '
    /^[[:space:]]*<!-- SYNC-CORE-START -->[[:space:]]*$/ { grab=1; next }
    /^[[:space:]]*<!-- SYNC-CORE-END -->[[:space:]]*$/   { grab=0 }
    grab { print }
  ' "$CLAUDE_MD"
}

# --- Kimi bootstrap section: exactly one START/END pair, in order, with content ---
BOOT_START='<!-- KIMI-BOOTSTRAP-START -->'
BOOT_END='<!-- KIMI-BOOTSTRAP-END -->'
KIMI_BUDGET_BYTES=32768
if ! awk -v s="$BOOT_START" -v e="$BOOT_END" '
    $0 == s { starts++; if (ends) bad=1; inside=1; next }
    $0 == e { ends++; inside=0; next }
    inside && /[^[:space:]]/ { body++ }
    END { exit !(starts == 1 && ends == 1 && !bad && body > 0) }
  ' "$BLOCKS_MD"; then
  echo "[ABORT] В $BLOCKS_MD нужна ровно одна непустая секция $BOOT_START … $BOOT_END (в этом порядке)." >&2
  exit 4
fi

# The bootstrap with its markers, moved to the top of AGENTS.md.
extract_bootstrap() {
  awk -v s="$BOOT_START" -v e="$BOOT_END" '
    $0 == s { grab=1 }
    grab { print }
    $0 == e { grab=0 }
  ' "$BLOCKS_MD"
}

# --- Извлечь агент-блоки (убрать внешние маркер-комментарии, HTML-комментарий-инструкцию и секцию Kimi) ---
extract_blocks() {
  awk -v s="$BOOT_START" -v e="$BOOT_END" '
    /^[[:space:]]*<!-- AGENT-SPECIFIC-START -->[[:space:]]*$/ { grab=1; next }
    /^[[:space:]]*<!-- AGENT-SPECIFIC-END -->[[:space:]]*$/   { grab=0; next }
    $0 == s { skip=1; next }
    $0 == e { skip=0; skipblank=1; next }
    skip { next }
    skipblank && /^[[:space:]]*$/ { next }
    { skipblank=0 }
    grab {
      # пропустить вводный HTML-комментарий (<!-- ... -->) в начале блока
      if ($0 ~ /^<!--/) { incomment=1 }
      if (incomment) { if ($0 ~ /-->/) { incomment=0 }; next }
      print
    }
  ' "$BLOCKS_MD"
}

# --- Собрать целевой AGENTS.md ---
build_agents() {
  cat <<'HEADER'
# AGENTS.md

> **Сгенерировано `scripts/sync-agent-instructions.sh` (WP-394 Ф4.2). НЕ РЕДАКТИРОВАТЬ ВРУЧНУЮ.**
> Общее ядро → блок `<!-- SYNC-CORE -->` в `CLAUDE.md`. Агент-специфика → `AGENTS-agent-blocks.md`.

HEADER
  extract_bootstrap
  echo
  extract_core
  echo
  echo '<!-- AGENT-BLOCKS-START -->'
  extract_blocks
  echo '<!-- AGENT-BLOCKS-END -->'
}

# Kimi budget check of a built AGENTS.md (UTF-8 bytes); the second argument is the path
# Kimi will read it from. Exit 4 when the bootstrap or the
# tail marker would be cut: Kimi then misses the InfoCore or the read-the-tail step.
# Past the budget otherwise: a warning on stderr with the cut section and the hidden ones.
check_kimi_budget() {
  python3 - "$1" "$KIMI_BUDGET_BYTES" "$2" <<'PY'
import os, sys
data = open(sys.argv[1], "rb").read()
# Kimi CLI 1.43 puts "<!-- From: <path> -->" before the file and counts it against the
# budget (WP-592 F19); the note grows with the path, about 50 bytes for ~/IWE/AGENTS.md.
note = f"<!-- From: {os.path.abspath(sys.argv[3])} -->\n".encode()
visible = int(sys.argv[2]) - len(note)
# The note is measured for this build's path only; an isolated worktree path is about
# 60 bytes longer, so the coverage checks keep PATH_RESERVE bytes free for longer paths.
PATH_RESERVE = 128
budget = visible - PATH_RESERVE

# Whole lines with their end offsets: the bootstrap quotes the markers inside its
# awk command, so a substring search would find the quote, not the marker line.
lines, offset = [], 0
for line in data.splitlines(keepends=True):
    offset += len(line)
    lines.append((line.rstrip(b"\r\n"), offset))

def marker_ends(marker):
    return [end for text, end in lines if text == marker.encode()]

problems = []
for marker in ("<!-- KIMI-BOOTSTRAP-END -->", "<!-- AGENT-BLOCKS-START -->"):
    ends = marker_ends(marker)
    if len(ends) != 1:
        problems.append(f"строка-метка {marker} встречается {len(ends)} раз, нужна одна")
    elif ends[0] > budget:
        problems.append(f"метка {marker} кончается на байте {ends[0]}, допустимо до {budget} "
                        f"(Kimi здесь видит {visible}, {PATH_RESERVE} Б — запас под длинные пути)")
# The first agent section after the tail marker is the identity block; the bootstrap
# asks the agent whether it is Kimi, so that block must stay fully visible.
tail_start = marker_ends("<!-- AGENT-BLOCKS-START -->")
if len(tail_start) == 1:
    later = [(text, end) for text, end in lines if end > tail_start[0]]
    heads = [i for i, (text, _) in enumerate(later) if text.startswith(b"## ")]
    if len(heads) >= 2 and later[heads[1] - 1][1] > budget:
        name = later[heads[0]][0].decode()
        problems.append(f"первый агентский раздел «{name}» кончается за байтом {budget} "
                        f"(Kimi здесь видит {visible}, {PATH_RESERVE} Б — запас под длинные пути)")
if problems:
    for p in problems:
        print(f"[ERROR] разрыв покрытия Kimi: {p}", file=sys.stderr)
    sys.exit(4)
if len(data) > visible:
    headings, offset = [], 0
    for line in data.splitlines(keepends=True):
        if line.startswith(b"## "):
            headings.append((offset, line.decode().strip()))
        offset += len(line)
    cut = [h for o, h in headings if o <= visible][-1:]
    hidden = [h for o, h in headings if o > visible]
    print(f"[WARN] AGENTS.md {len(data)} Б больше бюджета Kimi {visible} Б; Kimi дочитывает хвост по разделу «Сначала для Kimi».",
          file=sys.stderr)
    print(f"       обрезан внутри: {cut[0] if cut else '-'}; не видны целиком: {len(hidden)} разделов", file=sys.stderr)
PY
}

# --force builds next to the target so the swap is one rename; the other modes never
# write into IWE_ROOT (the Day Open --check runs on a shared checkout).
if [ "$MODE" = force ]; then
  GENERATED_FILE="$(mktemp "${OUT_MD}.tmp.XXXXXX")"
else
  GENERATED_FILE="$(mktemp "${TMPDIR:-/tmp}/agents-md.XXXXXX")"
fi
trap 'rm -f "$GENERATED_FILE"' EXIT
build_agents > "$GENERATED_FILE"
check_kimi_budget "$GENERATED_FILE" "$OUT_MD" || exit 4
GENERATED="$(cat "$GENERATED_FILE")"

# --- Режимы ---
case "$MODE" in
  check)
    if [ ! -f "$OUT_MD" ]; then
      echo "[DRIFT] $OUT_MD не существует — нужна генерация (--force)." >&2
      exit 1
    fi
    if diff -q <(printf '%s\n' "$GENERATED") "$OUT_MD" >/dev/null 2>&1; then
      echo "Синхронизация: OK (AGENTS.md соответствует ядру)"
      # check mode exits here, so the optional Grok digest is checked here too
      if [ "$WITH_GROK" -eq 1 ] && [ -d "$GROK_DIR" ]; then
        python3 "$GENERATOR_DIR/blocking-rules-digest.py" --agents "$OUT_MD" --check "$GROK_DIR/AGENTS.md" || exit 1
      fi
      exit 0
    else
      echo "[DRIFT] AGENTS.md расходится с ядром CLAUDE.md + agent-blocks. Запусти --force." >&2
      exit 1
    fi
    ;;
  dry-run)
    echo "=== sync-agent-instructions.sh: dry-run ==="
    echo "IWE_ROOT: $IWE_ROOT"
    if [ -f "$OUT_MD" ]; then
      if diff -q <(printf '%s\n' "$GENERATED") "$OUT_MD" >/dev/null 2>&1; then
        echo "AGENTS.md уже актуален — изменений нет."
      else
        echo "--- unified diff (текущий → сгенерированный) ---"
        diff -u "$OUT_MD" <(printf '%s\n' "$GENERATED") || true
        echo "--- для записи: --force ---"
      fi
    else
      echo "AGENTS.md не существует — будет создан при --force. Превью:"
      printf '%s\n' "$GENERATED" | head -20
    fi
    ;;
  force)
    if [ -f "$OUT_MD" ]; then
      cp "$OUT_MD" "$OUT_MD.bak"
      echo "Бэкап: $OUT_MD.bak"
    fi
    # Built and checked in a temp file next to the target, then swapped in whole.
    chmod 644 "$GENERATED_FILE"
    mv "$GENERATED_FILE" "$OUT_MD"
    echo "Записано: $OUT_MD ($(wc -l < "$OUT_MD" | tr -d ' ') строк)"
    ;;
esac

# --- Опционально: persona.md Hermes ---
if [ "$WITH_HERMES" -eq 1 ]; then
  if [ ! -d "$HERMES_DIR" ]; then
    echo "[WARN] --with-hermes: каталог $HERMES_DIR не найден — persona.md пропущен (рантайм Hermes отсутствует)." >&2
  elif [ "$MODE" = "force" ]; then
    PERSONA="$HERMES_DIR/persona.md"
    [ -f "$PERSONA" ] && cp "$PERSONA" "$PERSONA.bak"
    {
      echo "# Hermes Persona — IWE Core (generated by sync-agent-instructions.sh)"
      echo
      echo "> Общее ядро IWE. Hermes-специфика — в рантайме Hermes, не здесь."
      echo
      extract_core
    } > "$PERSONA"
    echo "Записано: $PERSONA"
  else
    echo "[INFO] --with-hermes активен, но persona.md пишется только в режиме --force."
  fi
fi

# --- Optional: Grok global digest (WP-7 F309) ---
# Grok reads each rules file only up to 10 000 characters; ~/.grok/AGENTS.md
# gets its own window, so it carries a generated digest of the blocking rules.
if [ "$WITH_GROK" -eq 1 ]; then
  if [ ! -d "$GROK_DIR" ]; then
    echo "[WARN] --with-grok: $GROK_DIR not found — Grok digest skipped (Grok not installed)." >&2
  elif [ "$MODE" = "force" ]; then
    python3 "$GENERATOR_DIR/blocking-rules-digest.py" --agents "$OUT_MD" --write "$GROK_DIR/AGENTS.md"
  else
    echo "[INFO] --with-grok: the digest is written only with --force."
  fi
fi
