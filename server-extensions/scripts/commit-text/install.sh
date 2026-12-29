#!/usr/bin/env bash
# Connects the hint about commit messages for all repositories of this computer.
# Usage: install.sh          connect (safe to run again)
#        install.sh --remove disconnect
# Writes only to the global settings of git. Git 2.54 and newer runs such a hook next to
# the hooks of a repository. An older git ignores the setting: there only the repositories
# of aisystant are covered, through scripts/aisystant-hooks/dispatch.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)

if [ "${1:-}" = "--remove" ]; then
  git config --global --remove-section hook.commit-text 2>/dev/null || true
  echo "Disconnected."
  exit 0
fi

case "$here" in
  *"'"*)
    echo "The path has an apostrophe, git could not run the hint from it: $here" >&2
    exit 1
    ;;
  */isolated-worktrees/* | */.worktrees/*)
    echo "This is a temporary copy, it will be deleted. Run the file from the main folder." >&2
    exit 1
    ;;
esac

python3 -c 'import sys; sys.exit(sys.version_info < (3, 9))' || { echo "Python 3.9 or newer is needed" >&2; exit 1; }
# The command always succeeds: a missing file or a missing python3 must not stop commits.
git config --global --replace-all hook.commit-text.command \
  "commit_text() { [ -f '$here/commit_text.py' ] && command -v python3 >/dev/null && python3 -I '$here/commit_text.py' hint \"\$1\"; return 0; }; commit_text"
git config --global --replace-all hook.commit-text.event commit-msg

if git hook list commit-msg 2>/dev/null | grep -x commit-text >/dev/null; then
  echo "Ready: the hint works in all repositories."
else
  echo "Saved, but $(git --version) does not run such hooks (2.54 is needed): only the repositories of aisystant are covered."
fi
