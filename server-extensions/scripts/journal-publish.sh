#!/usr/bin/env bash
# journal-publish.sh -- publish a conversation journal to the sessions repository
# without a session mark, a Ritual or a close (WP-561 F92, pilot decision 04.12.2026:
# «публикацию журнала освободим от закрытия, если только он заливается в гит»).
#
# A conversation that changed nothing still leaves its record in git: a short
# journal (question, what was checked, conclusion, next step) or a peer-session
# folder. This script publishes ONLY such files and refuses anything else, so it
# cannot carry work past the Ritual.
#
# Usage: journal-publish.sh <path> [<path>...]
#   A journal is an allowlist, not "anything in the repository":
#   - a regular file (not a symlink) with extension .md .txt .json .jsonl .yaml .yml,
#   - under a dated folder: YYYY-MM/<file> or YYYY-MM/DD/<session folder>/...,
#   - no path component starting with "." and no "." / ".." components;
#   - a folder is accepted only at session level (YYYY-MM/DD/<name>, never a
#     month or day folder shared by all sessions) and only if it holds no
#     nested repository; its files are published one by one.
#   Only the listed files are committed (`git commit --only`); on any failure
#   they are unstaged again, so nothing is left for another agent's commit.
#   The commit goes through the shared gate (ds-publish.sh --from-commit
#   --exact-commit), like session closes. A journal commit that was made but not
#   delivered (gate failed) is delivered by the next run for the same paths.
#   Deleting a journal file is not supported (that is a change of work).
# The repository is ${IWE_SESSIONS_ROOT:-$IWE_ROOT/MC-sessions} and must be its
# own git top level on its default branch.
# Exit codes: 0 published or nothing new, 1 refused or failed, 2 usage.
# Test knob: IWE_DS_PUBLISH (path to ds-publish.sh); the Claude Code gates treat a
# command-line override of it, or of the IWE_* path variables, as a write.

set -uo pipefail
export PATH="/run/current-system/sw/bin:/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:${PATH:-}"

IWE_ROOT="${IWE_ROOT:-${HOME}/IWE}"
SESSIONS_ROOT="${IWE_SESSIONS_ROOT:-${IWE_ROOT}/MC-sessions}"
DS_PUBLISH="${IWE_DS_PUBLISH:-${IWE_WORKSPACE:-${IWE_ROOT}}/${IWE_GOVERNANCE_REPO:-DS-my-strategy}/scripts/ds-publish.sh}"
EXT_RE='\.(md|txt|json|jsonl|yaml|yml)$'
FILE_RE='^[0-9]{4}-[0-9]{2}/'
SESSION_DIR_RE='^[0-9]{4}-[0-9]{2}/[0-9]{2}/[^/]+$'

fail() {  # <message> [code]
  echo "journal-publish: $1" >&2
  exit "${2:-1}"
}

[ "$#" -ge 1 ] || fail "укажите файлы журнала или папку сессии внутри ${SESSIONS_ROOT}" 2
REPO_REAL=$(cd "${SESSIONS_ROOT}" 2>/dev/null && pwd -P) || fail "хранилище журналов не найдено: ${SESSIONS_ROOT}"
TOP=$(git -C "${REPO_REAL}" rev-parse --show-toplevel 2>/dev/null) || fail "${SESSIONS_ROOT}: не git-хранилище"
[ "$(cd "${TOP}" && pwd -P)" = "${REPO_REAL}" ] || fail "${SESSIONS_ROOT}: не корень хранилища журналов"
BRANCH=$(git -C "${REPO_REAL}" symbolic-ref --quiet --short HEAD) || fail "в хранилище журналов не выбрана ветка"
DEFAULT=$(git -C "${REPO_REAL}" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null)
DEFAULT="${DEFAULT#origin/}"
[ "${BRANCH}" = "${DEFAULT:-main}" ] || fail "в хранилище журналов выбрана ветка ${BRANCH}, а не ${DEFAULT:-main}: публикация отсюда не делается"

relative_of() {  # <path> -> path relative to the repository, or fail
  local path="$1" dir rel
  case "/${path}/" in
    */./* | */../*) fail "${path}: «.» и «..» в пути не допускаются" ;;
  esac
  dir=$(cd "$(dirname "${path}")" 2>/dev/null && pwd -P) || fail "нет такой папки: $(dirname "${path}")"
  case "${dir}/" in
    "${REPO_REAL}"/*) ;;
    *) fail "${path}: вне хранилища журналов (${REPO_REAL}) — это изменение работы, нужна обычная сессия" ;;
  esac
  rel="${dir#"${REPO_REAL}"}/$(basename "${path}")"
  printf '%s' "${rel#/}"
}

check_file() {  # <relative path>
  local rel="$1"
  [ -f "${REPO_REAL}/${rel}" ] && [ ! -L "${REPO_REAL}/${rel}" ] || fail "${rel}: не обычный файл"
  case "/${rel}" in
    */.*) fail "${rel}: служебные файлы и папки (с точкой) журналом не являются" ;;
  esac
  printf '%s' "${rel}" | grep -Eq "${FILE_RE}" || fail "${rel}: журнал лежит в папке месяца ГГГГ-ММ/"
  printf '%s' "${rel}" | grep -Eq "${EXT_RE}" || fail "${rel}: журнал — текстовый файл (.md .txt .json .jsonl .yaml .yml)"
}

FILES=()
SKIPPED=()
for path in "$@"; do
  [ -e "${path}" ] || [ -L "${path}" ] || fail "нет такого файла или папки: ${path}"
  rel=$(relative_of "${path}") || exit 1
  if [ -d "${REPO_REAL}/${rel}" ] && [ ! -L "${REPO_REAL}/${rel}" ]; then
    printf '%s' "${rel}" | grep -Eq "${SESSION_DIR_RE}" \
      || fail "${rel}: публикуется только папка одной сессии (ГГГГ-ММ/ДД/<папка>), не общая папка месяца или дня"
    [ -z "$(find "${REPO_REAL}/${rel}" -name .git -print -quit)" ] || fail "${rel}: внутри вложенное хранилище git"
    while IFS= read -r -d '' file; do
      sub="${file#"${REPO_REAL}"/}"
      case "/${sub}" in */.*) continue ;; esac  # dot files, e.g. adapter .err logs
      if ! printf '%s' "${sub}" | grep -Eq "${EXT_RE}"; then
        SKIPPED+=("${sub}")
        continue
      fi
      check_file "${sub}"
      FILES+=("${sub}")
    done < <(find "${REPO_REAL}/${rel}" -type f -print0 | sort -z)
  else
    check_file "${rel}"
    FILES+=("${rel}")
  fi
done
if [ "${#SKIPPED[@]}" -gt 0 ]; then
  echo "journal-publish: не публикуются (не текстовый журнал .md .txt .json .jsonl .yaml .yml): ${#SKIPPED[@]}"
  printf '  %s\n' "${SKIPPED[@]}"
fi
[ "${#FILES[@]}" -gt 0 ] || fail "в указанных путях нет файлов журнала"

publish() {  # <sha>
  [ -f "${DS_PUBLISH}" ] || fail "шлюз публикации не найден: ${DS_PUBLISH}; коммит $1 остался в ${REPO_REAL}, повторите команду"
  bash "${DS_PUBLISH}" "${REPO_REAL}" normal --reason "journal ${FILES[0]}" \
    --from-commit "$1" --exact-commit "$1" --quiet-ok \
    || fail "публикация не удалась; коммит $1 остался в ${REPO_REAL}, повторите ту же команду"
  echo "journal-publish: опубликован коммит $1"
}

# A journal commit of an earlier run that the gate did not deliver: deliver it now.
git -C "${REPO_REAL}" fetch -q origin 2>/dev/null || fail "сервер хранилища журналов недоступен (git fetch)"
PENDING=()
while read -r mark sha; do
  [ "${mark}" = "+" ] || continue
  git -C "${REPO_REAL}" log -1 --format=%s "${sha}" | grep -q '^journal: ' || continue
  [ -n "$(git -C "${REPO_REAL}" diff-tree --no-commit-id --name-only -r "${sha}" -- "${FILES[@]}")" ] && PENDING+=("${sha}")
done < <(git -C "${REPO_REAL}" cherry "origin/${BRANCH}" HEAD 2>/dev/null)
for sha in ${PENDING[@]+"${PENDING[@]}"}; do
  publish "${sha}"
done

if ! git -C "${REPO_REAL}" add -- "${FILES[@]}"; then
  git -C "${REPO_REAL}" restore --staged -- "${FILES[@]}" 2>/dev/null
  fail "git add не удался (файл под .gitignore?); свои файлы сняты из индекса"
fi
if git -C "${REPO_REAL}" diff --cached --quiet -- "${FILES[@]}"; then
  [ "${#PENDING[@]}" -gt 0 ] || echo "journal-publish: нового в журнале нет, публиковать нечего"
  exit 0
fi
if ! git -C "${REPO_REAL}" commit --only -q -m "journal: ${FILES[0]}" -- "${FILES[@]}"; then
  git -C "${REPO_REAL}" restore --staged -- "${FILES[@]}" 2>/dev/null
  fail "коммит журнала не удался; свои файлы сняты из индекса"
fi
publish "$(git -C "${REPO_REAL}" rev-parse HEAD)"
