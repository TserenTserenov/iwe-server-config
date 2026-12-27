#!/usr/bin/env bash
# journal-publish-smoke.sh -- scripts/journal-publish.sh (WP-561 F92, 04.12.2026):
# publishes only journal files of the sessions repository through the shared
# gate, refuses everything else, commits only the named paths.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="${ROOT}/scripts/journal-publish.sh"
TMP=$(mktemp -d)
trap 'rm -rf "${TMP}"' EXIT
PASS=0
FAIL=0
check() {  # <desc> <expected> <actual>
  if [ "$2" = "$3" ]; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); echo "FAIL: $1 (ожидалось '$2', получено '$3')"; fi
}
gitq() { git -c user.email=t@example.invalid -c user.name=fixture -c commit.gpgsign=false "$@"; }

ORIGIN="${TMP}/origin.git"
SESSIONS="${TMP}/iwe/MC-sessions"
git init -q --bare -b main "${ORIGIN}"
git clone -q "${ORIGIN}" "${SESSIONS}" 2>/dev/null
git -C "${SESSIONS}" config core.hooksPath /dev/null
echo index > "${SESSIONS}/00-index.md"
gitq -C "${SESSIONS}" add 00-index.md && gitq -C "${SESSIONS}" commit -qm init && git -C "${SESSIONS}" push -q origin main

# Fake gate: records its arguments and pushes the exact commit, like the real one.
FAKE="${TMP}/ds-publish.sh"
cat > "${FAKE}" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FAKE_LOG}"
repo="$1"; sha=""
while [ $# -gt 0 ]; do [ "$1" = "--exact-commit" ] && sha="$2"; shift; done
git -C "${repo}" push -q origin "${sha}:refs/heads/main"
EOF
export FAKE_LOG="${TMP}/gate.log"
run() { IWE_ROOT="${TMP}/iwe" IWE_SESSIONS_ROOT="${SESSIONS}" IWE_DS_PUBLISH="${FAKE}" bash "${SCRIPT}" "$@" 2>&1; }

mkdir -p "${SESSIONS}/2026-12"
echo "вопрос, вывод" > "${SESSIONS}/2026-12/2026-12-04-read-check.md"
echo "чужая правка" > "${SESSIONS}/2026-12/other.md"
gitq -C "${SESSIONS}" add 2026-12/other.md   # someone else's staged file in the shared checkout
OUT=$(run "${SESSIONS}/2026-12/2026-12-04-read-check.md"); RC=$?
check "журнал опубликован: код 0" 0 "${RC}"
check "файл журнала на сервере" "вопрос, вывод" "$(git -C "${ORIGIN}" show main:2026-12/2026-12-04-read-check.md 2>/dev/null)"
check "чужой staged-файл не попал в коммит" "" "$(git -C "${ORIGIN}" show main:2026-12/other.md 2>/dev/null)"
check "чужой файл остался в индексе" "2026-12/other.md" "$(git -C "${SESSIONS}" diff --cached --name-only)"
check "коммит идёт через общий шлюз с точным номером" yes \
  "$(grep -q -- "--exact-commit $(git -C "${SESSIONS}" rev-parse HEAD)" "${FAKE_LOG}" && echo yes || echo no)"

OUT=$(run "${SESSIONS}/2026-12/2026-12-04-read-check.md"); RC=$?
check "повтор без изменений: код 0" 0 "${RC}"
check "повтор без изменений: сказано, что нечего" yes "$(printf '%s' "${OUT}" | grep -q 'публиковать нечего' && echo yes || echo no)"

echo x > "${TMP}/outside.md"
OUT=$(run "${TMP}/outside.md"); RC=$?
check "файл вне хранилища журналов отклонён" 1 "${RC}"
check "отказ объясняет, что это изменение работы" yes "$(printf '%s' "${OUT}" | grep -q 'нужна обычная сессия' && echo yes || echo no)"
OUT=$(run "${SESSIONS}/00-index.md"); RC=$?
check "00-index.md отклонён" 1 "${RC}"
OUT=$(run "${SESSIONS}/../MC-sessions/2026-12/missing.md"); RC=$?
check "несуществующий путь отклонён" 1 "${RC}"
OUT=$(run); RC=$?
check "без аргументов: код 2" 2 "${RC}"

mkdir -p "${SESSIONS}/2026-12/04/peer"
echo t1 > "${SESSIONS}/2026-12/04/peer/01-writer.md"
echo t2 > "${SESSIONS}/2026-12/04/peer/report.md"
echo x > "${SESSIONS}/2026-12/04/peer/table.csv"
echo x > "${SESSIONS}/2026-12/04/peer/.02-peer.err"
OUT=$(run "${SESSIONS}/2026-12/04/peer"); RC=$?
check "папка пир-сессии опубликована целиком" "t1 t2" \
  "$(git -C "${ORIGIN}" show main:2026-12/04/peer/01-writer.md 2>/dev/null) $(git -C "${ORIGIN}" show main:2026-12/04/peer/report.md 2>/dev/null)"
check "непринятый файл назван, служебный с точкой нет" "  2026-12/04/peer/table.csv" "$(printf '%s\n' "${OUT}" | grep '^  ')"
check "число непринятых файлов названо" yes "$(printf '%s' "${OUT}" | grep -q 'не публикуются.*: 1$' && echo yes || echo no)"

# Third review 04.12: everything that is not a journal is refused.
refused() {  # <desc> <path...>
  local rc
  run "${@:2}" >/dev/null; rc=$?
  check "отклонено: $1" 1 "${rc}"
}
mkdir -p "${SESSIONS}/.githooks" "${SESSIONS}/2026-12/04/nested/.git"
echo hook > "${SESSIONS}/.githooks/pre-commit"
echo ign > "${SESSIONS}/.gitignore"
echo x > "${SESSIONS}/2026-12/04/nested/a.md"
ln -s /etc/hosts "${SESSIONS}/2026-12/link.md"
echo bin > "${SESSIONS}/2026-12/tool.sh"
echo mine > "${SESSIONS}/2026-12/mine.md"
refused "весь репозиторий через «..»" "${SESSIONS}/2026-12/.."
refused "корень через «.»" "${SESSIONS}/."
refused "проверка хранилища в .githooks" "${SESSIONS}/.githooks/pre-commit"
refused ".gitignore" "${SESSIONS}/.gitignore"
refused "00-INDEX.md в другом регистре" "${SESSIONS}/00-INDEX.md"
refused "общая папка месяца" "${SESSIONS}/2026-12"
refused "общая папка дня" "${SESSIONS}/2026-12/04"
refused "папка с вложенным хранилищем" "${SESSIONS}/2026-12/04/nested"
refused "символическая ссылка" "${SESSIONS}/2026-12/link.md"
refused "не текстовый файл" "${SESSIONS}/2026-12/tool.sh"
refused "файл вне папки месяца" "${SESSIONS}/00-index.md"
check "после отказов в индексе нет своих файлов" "2026-12/other.md" "$(git -C "${SESSIONS}" diff --cached --name-only)"

git -C "${SESSIONS}" checkout -q -b peer/x
refused "ветка не основная" "${SESSIONS}/2026-12/mine.md"
git -C "${SESSIONS}" checkout -q main

# The gate fails once: the next run of the same command delivers the commit.
BROKEN="${TMP}/broken.sh"
printf '#!/usr/bin/env bash\nexit 7\n' > "${BROKEN}"
OUT=$(IWE_ROOT="${TMP}/iwe" IWE_SESSIONS_ROOT="${SESSIONS}" IWE_DS_PUBLISH="${BROKEN}" bash "${SCRIPT}" "${SESSIONS}/2026-12/mine.md" 2>&1); RC=$?
check "шлюз упал: код 1" 1 "${RC}"
check "шлюз упал: файла на сервере нет" "" "$(git -C "${ORIGIN}" show main:2026-12/mine.md 2>/dev/null)"
OUT=$(run "${SESSIONS}/2026-12/mine.md"); RC=$?
check "повтор доставил прежний коммит: код 0" 0 "${RC}"
check "повтор доставил прежний коммит: файл на сервере" "mine" "$(git -C "${ORIGIN}" show main:2026-12/mine.md 2>/dev/null)"

echo "PASS=${PASS} FAIL=${FAIL}"
[ "${FAIL}" -eq 0 ]
