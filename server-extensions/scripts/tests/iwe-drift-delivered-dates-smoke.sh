#!/usr/bin/env bash
# WP-545 F41: files delivered from the nix store are dated 1970, so iwe-drift.sh
# reported a lag of 20 000+ days. The lag must come from git, or be "unavailable".
set -euo pipefail

SCRIPT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/iwe-drift.sh}"
BOX=$(mktemp -d)
trap 'rm -rf "$BOX"' EXIT
CONFIG="$BOX/iwe-local-config"
mkdir -p "$BOX/memory" "$BOX/.claude/skills/x" "$BOX/scripts" "$BOX/.claude/lib" \
    "$CONFIG/.claude/memory-canon" "$CONFIG/.claude/skills/x"
cp "$SCRIPT" "$BOX/scripts/iwe-drift.sh"
echo ':' > "$BOX/.claude/lib/iwe-env-bootstrap.sh"

cat > "$BOX/manifest.yaml" <<'YAML'
pairs:
  - id: pair-under-test
    source: memory/p.md
    derived: .claude/skills/x/
    relation: reference
    check: mtime-lag
    threshold_days: 3
    critical_days: 10
    owner_role: agent
    symptom: "s"
YAML

commit_at() { # path days_ago [extra_seconds]
    local when
    when="$(( $(date +%s) - $2 * 86400 - ${3:-0} )) +0000"
    echo "$RANDOM$RANDOM" > "$CONFIG/$1"
    git -C "$CONFIG" add "$1"
    GIT_AUTHOR_DATE="$when" GIT_COMMITTER_DATE="$when" git -C "$CONFIG" \
        -c user.name=t -c user.email=t@example.invalid commit -qm "$1"
}
row() { IWE_ROOT="$BOX" bash "$BOX/scripts/iwe-drift.sh" --manifest "$BOX/manifest.yaml" | grep pair-under-test; }
expect() { # label pattern
    local got
    got=$(row)
    case "$got" in
        "$2"*) echo "ok: $1" ;;
        *) echo "FAIL: $1 — expected '$2', got '$got'"; exit 1 ;;
    esac
}

echo a > "$BOX/memory/p.md"
echo a > "$BOX/.claude/skills/x/SKILL.md"
touch -t 197001020000 "$BOX/.claude/skills/x/SKILL.md"

expect "no git history: unknown, not critical" "| ? | pair-under-test | reference | unavailable |"

git -C "$CONFIG" init -q
commit_at .claude/skills/x/SKILL.md 20
commit_at .claude/memory-canon/p.md 19
expect "delivered file, close commits" "| 1 | pair-under-test | reference | ok |"

commit_at .claude/memory-canon/p.md 2
expect "delivered file, protocol really ahead" "| 18 | pair-under-test | reference | critical |"

commit_at .claude/skills/x/SKILL.md 10 600
commit_at .claude/memory-canon/p.md 0 85800
expect "gap of 9 days and 20 minutes is not rounded up to 10" "| 9 | pair-under-test | reference | warn |"

mv "$BOX/.claude/skills/x" "$BOX/undelivered"
touch -t 197001020000 "$BOX/memory/p.md"
expect "undelivered derived stays missing" "| ? | pair-under-test | reference | missing |"
mv "$BOX/undelivered" "$BOX/.claude/skills/x"
touch "$BOX/memory/p.md"

touch "$BOX/.claude/skills/x/SKILL.md"
expect "a real file date is used as before" "| 0 | pair-under-test | reference | ok |"
