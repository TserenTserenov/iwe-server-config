#!/usr/bin/env python3
"""Does a tool call name the files that only the hooks may write?

Shared by witness-write-guard.sh and .codex/hooks/quick_close_gate.py. Those guards
match the literal path; this module adds what a literal match cannot see: a relative
name after `cd`/`pushd`/`git -C`, and another spelling of the same path (`//`, `/./`,
`x/..`, split quotes, letter case on macOS).

Not covered, as in the literal check: a variable or a glob in place of the name, a
symlink, a path built inside an interpreter. Not covered either: a folder given by a
long option (`tar --directory=x`, `env --chdir=x`) or by zsh `chdir`, and a folder with
a space inside a quoted command (`bash -c "cd 'my folder/x' && ..."`).

Usage: witness_paths.py --file|--command <cwd>   (path or command on stdin)
Prints "protected" or "clear"; no output means the check itself failed.
"""
import posixpath
import re
import sys

PROTECTED_RE = re.compile(
    r"/\.iwe-runtime/(?:pilot-witness|quick-close-harness-session|autonomous-run\.marker)(?:/|$)",
    re.IGNORECASE,
)
NAME_RE = re.compile(r"pilot-witness|quick-close-harness-session|autonomous-run\.marker", re.IGNORECASE)
# The folder after `cd`/`pushd` (behind any flags and redirections) and after every `-C`,
# whichever program takes it: git, make, tar.
CHANGE_DIR_RE = re.compile(
    r"(?:(?<![\w./-])(?:cd|pushd)(?:[ \t]+-[-A-Za-z@]*|[ \t]*[\d&]*[<>]+&?[ \t]*[^\s;&|()<>`]+){0,8}[ \t]+"
    r"|(?<![\w-])-C[ \t]*)([^\s;&|()<>`]+)"
)
QUOTED_RE = re.compile(r"'[^']*'|\"[^\"]*\"")
WORD_RE = re.compile(r"[^\s;&|()<>`=,{}]+")
# Each new folder is combined with all earlier ones; a longer chain is refused, not followed.
MAX_FOLDERS = 500


def _resolve(base, path):
    # The value of a leading "~" or "$HOME" does not matter here: it starts a full path.
    is_full = path.startswith(("/", "~", "$"))
    return posixpath.normpath("/" + (path if is_full else f"{base}/{path}").lstrip("/"))


def file_is_protected(path, cwd):
    return bool(PROTECTED_RE.search(_resolve(cwd, path)))


def command_names_protected(command, cwd):
    # Quoted text is either a command (bash -c "cd x && ...") or one word with spaces
    # ("my folder/x"): both readings are checked. A space after a backslash is in the word too.
    joined = command.replace("\\\n", "")
    one_word = QUOTED_RE.sub(lambda quoted: re.sub(r"[\s;&|()<>`]", "_", quoted.group()), joined)
    one_word = re.sub(r"\\[\s;&|()<>`]", "_", one_word)
    return any(_text_names_protected(text, cwd) for text in {joined, one_word})


def _text_names_protected(text, cwd):
    # As the shell reads it: $'...' and "..." lose their quotes.
    text = re.sub(r"\$(?=[\"'])|[\"'\\]", "", text)
    if not NAME_RE.search(text):
        return False
    folders = {_resolve("", cwd)}
    for step in CHANGE_DIR_RE.findall(text):
        # A row of cd can be broken and resumed, so a step is taken from every folder seen.
        folders |= {_resolve(folder, step) for folder in folders}
        if len(folders) > MAX_FOLDERS:
            return True
    words = {word for word in WORD_RE.findall(text) if NAME_RE.search(word)}
    return any(file_is_protected(word, folder) for word in words for folder in folders)


if __name__ == "__main__":
    if len(sys.argv) != 3 or sys.argv[1] not in ("--file", "--command"):
        sys.exit("usage: witness_paths.py --file|--command <cwd>")
    check = file_is_protected if sys.argv[1] == "--file" else command_names_protected
    subject = sys.stdin.buffer.read().decode("utf-8", errors="replace")
    print("protected" if check(subject, sys.argv[2]) else "clear")
