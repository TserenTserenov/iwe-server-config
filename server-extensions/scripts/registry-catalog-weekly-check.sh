#!/usr/bin/env bash
# registry-catalog-weekly-check.sh — weekly checks of the registry catalog (WP-545, 16.12.2026).
# Called from extensions/week-close.after.registry-catalog-freshness.md.
#
# The catalog and its script are taken at origin/main: the DS-ecosystem-development checkout on a
# host is a working copy nobody fast-forwards (on tsekh-1 it lagged 7 commits), so they are stale
# there. The repo is fetched and checked out in a temporary detached worktree; the local checkout
# is never moved. Every other repo is read as it is on the host: DS-my-strategy is a canon copy
# the syncer fast-forwards, and catalog entries may point to its git-ignored local files
# (exocortex/sync-manifest.yaml), which no origin/main worktree would have.
#
#   report:   freshness of catalog entries (--report, informative)
#   blocking: no registry-like file in any workspace repo is missing from the catalog (--orphans)
#   blocking: entries point to existing targets, the readable copy matches the generator (--reverse)
#
# The workspace seen by the checks is a temporary folder of symlinks to every top-level entry of
# IWE_ROOT, with DS-ecosystem-development replaced by the fresh worktree.
#
# Exit: 0 all blocking checks passed, 1 a blocking check failed, 2 could not prepare origin/main.
# Env: IWE_ROOT (default $HOME/IWE).

set -uo pipefail

ROOT="${IWE_ROOT:-$HOME/IWE}"
ECO="$ROOT/DS-ecosystem-development"
FRESH_REPOS=("$ECO")

TMP=$(mktemp -d) || { echo "FAIL  не удалось создать временную папку" >&2; exit 2; }
ADDED=()
cleanup() {
  local wt
  for wt in "${ADDED[@]}"; do
    git -C "${wt%%|*}" worktree remove --force "${wt#*|}" >/dev/null 2>&1 \
      || echo "WARN: временная копия ${wt#*|} не удалена" >&2
  done
  rm -rf -- "$TMP"
}
trap cleanup EXIT

echo "## Проверки каталога реестров ($(date +%F), каталог от свежей основной ветки)"

WS="$TMP/ws"
mkdir -p "$WS"
for repo in "${FRESH_REPOS[@]}"; do
  name=$(basename "$repo")
  if ! git -C "$repo" fetch -q origin main; then
    echo "FAIL  не удалось получить свежую основную ветку $name"
    exit 2
  fi
  if ! git -C "$repo" worktree add -q --detach "$TMP/$name" origin/main; then
    echo "FAIL  не удалось создать временную копию $name от основной ветки"
    exit 2
  fi
  ADDED+=("$repo|$TMP/$name")
  echo "      $name: $(git -C "$TMP/$name" log -1 --format='%h %cs')"
done

shopt -s dotglob nullglob
for entry in "$ROOT"/*; do
  name=$(basename "$entry")
  case "$name" in
    DS-ecosystem-development) ln -s "$TMP/$name" "$WS/$name" ;;
    *) ln -s "$entry" "$WS/$name" ;;
  esac
done
shopt -u dotglob nullglob

CATALOG_SCRIPT="$TMP/DS-ecosystem-development/0.OPS/scripts/registry-catalog.py"
FAILED=0
check() {  # check <title> <command...>
  local title="$1"; shift
  local out
  if out=$("$@" 2>&1); then
    echo "ok    $title"
  else
    echo "FAIL  $title"
    printf '%s\n' "$out" | sed 's/^/      /' | head -30
    FAILED=$((FAILED + 1))
  fi
}

check "в каталоге реестров нет пропущенных реестров" \
  env IWE_ROOT="$WS" python3 "$CATALOG_SCRIPT" --orphans --strict
check "записи каталога указывают на существующие цели, копия совпадает с источником" \
  env IWE_ROOT="$WS" python3 "$CATALOG_SCRIPT" --reverse --strict

echo
echo "## Свежесть записей каталога (информативно)"
env IWE_ROOT="$WS" python3 "$CATALOG_SCRIPT" --report 2>&1 | sed 's/^/  /'

echo
if [ "$FAILED" -gt 0 ]; then
  echo "Блокирующих проверок не прошло: $FAILED"
  exit 1
fi
echo "Блокирующие проверки каталога прошли"
