#!/usr/bin/env bash
# Connects the English-only check on this computer. Usage: install.sh [folder with the repositories, ~/IWE by default]
# Copies this folder to ~/.config/git/aisystant-hooks and writes only to the settings of
# git on this computer, never to files of the repositories. Safe to run again.
set -euo pipefail
self=$0
while [ -L "$self" ]; do
  link=$(readlink "$self")
  case "$link" in /*) self=$link ;; *) self=$(dirname "$self")/$link ;; esac
done
from=$(cd "$(dirname "$self")" && pwd -P)
root=${1:-$HOME/IWE}
hooks=$HOME/.config/git/aisystant-hooks
include=$HOME/.config/git/aisystant.gitconfig

mkdir -p "$hooks" "$HOME/.local/bin"
if [ "$from" != "$(cd "$hooks" && pwd -P)" ]; then
  # Exceptions added on this computer survive an update.
  if [ -e "$hooks/exceptions" ]; then cp "$hooks/exceptions" "$hooks/exceptions.kept"; fi
  cp -RP "$from/." "$hooks/"
  if [ -e "$hooks/exceptions.kept" ]; then
    mv "$hooks/exceptions.kept" "$hooks/exceptions"
    cmp -s "$from/exceptions" "$hooks/exceptions" || echo "exceptions of this computer are kept, they differ from the new ones: $hooks/exceptions"
  fi
fi

git config --file "$include" core.hooksPath "$hooks"
# Hooks common for all repositories of this computer keep running after ours.
common=$(git config --global --type=path --get core.hooksPath || true)
if [ -n "$common" ]; then git config --file "$include" aisystant.repoHooksPath "$common"; fi
for address in 'https://github.com/aisystant/**' 'https://*@github.com/aisystant/**' 'git@github.com:aisystant/**' \
  'ssh://git@github.com/aisystant/**' 'https://github.com/Aisystant/**' 'git@github.com:Aisystant/**'; do
  git config --global --replace-all "includeIf.hasconfig:remote.*.url:$address.path" "$include"
done

# A repository with its own hooks folder overrides the common one: connect ours and keep its hooks running.
missed=0
while IFS= read -r entry; do
  [ -n "$entry" ] || continue
  repo=${entry%/.git}
  case "$(git -C "$repo" config --get remote.origin.url || true)" in *github.com[/:][Aa]isystant/*) ;; *) continue ;; esac
  own=$(git -C "$repo" config --local --get core.hooksPath || true)
  if [ -n "$own" ] && [ "$own" != "$hooks" ]; then
    git -C "$repo" config --local aisystant.repoHooksPath "$own"
    git -C "$repo" config --local core.hooksPath "$hooks"
    echo "connected, its own hooks are kept: $repo"
  fi
  if [ "$(git -C "$repo" config --type=path --get core.hooksPath || true)" != "$hooks" ]; then
    echo "NOT connected, core.hooksPath below the includeIf lines of ~/.gitconfig wins: $repo" >&2
    missed=1
  fi
done <<< "$(find "$root" -maxdepth 4 -name .git -not -path '*/node_modules/*' 2>/dev/null)"

[ "$missed" = 0 ] || exit 1

link=$HOME/.local/bin/gh
if [ -e "$link" ] && ! [ "$link" -ef "$hooks/gh" ]; then
  echo "NOT connected for gh: $link already exists and is another program" >&2
  exit 1
fi
ln -sf "$hooks/gh" "$link"
hash -r
if [ "$(command -v gh || true)" -ef "$link" ]; then
  echo "Ready: commits and gh are checked."
else
  echo "Commits are checked. For gh add to the end of ~/.zshrc or ~/.bashrc and open a new terminal:"
  echo "  export PATH=\"\$HOME/.local/bin:\$PATH\""
fi
