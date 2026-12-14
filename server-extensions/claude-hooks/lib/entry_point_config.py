#!/usr/bin/env python3
"""AR.105 entry-point check for rule-engine.sh::check_entry_point (WP-592 F12 step 3).

Reads the rule context from the environment variable _AR105_CTX ({"target_path": ...}) and
prints {"verdict": "ok"|"warn", "reason": ...}. A separate file, not a heredoc inside
$(...): bash 3.2 (macOS /bin/bash) cannot parse that form.

What it decides (plan of 14.12, peer session 2026-12-14-11, review of 14.12):
  - judged: a file named index|main|app.(ts|js|py|html) inside a git repository, not under
    tests, fixtures or examples of that repository;
  - configs are looked for from the file's real folder up to the repository root, never
    above it; the nearest folder holding any known config is the file's own project;
  - read: wrangler.toml (top-level main), wrangler.json/.jsonc (main), package.json (main,
    bin as a string or every string value of a dict); a declared path is taken relative to
    its config's folder and must match exactly (no Node-style resolution);
  - any config at any level that names the file -> ok;
  - these configs name JavaScript/TypeScript entries, so only such a file can be
    condemned, and only by its own project, only when it sits in the project folder or its
    src/ (deeper index files are module barrels), and only by a declared file that exists,
    is JavaScript/TypeScript and is not build output (dist, build, out, lib);
  - everything else (unread configs, a config that fails to parse, a folder, a missing or
    built target) is "not checked": it never condemns and is listed in a warn;
  - text taken from a config is cut to one short line before it reaches the agent.
"""
import json
import os
import re
import subprocess
import sys

ENTRY_NAME = re.compile(r"(index|main|app)\.(ts|js|py|html)")
NOT_JUDGED = re.compile(r"(^|/)(tests|__tests__|fixtures|examples|e2e)/|(^|/)test_[^/]*\.py$|_test\.py$"
                        r"|\.(test|spec)\.[jt]sx?$")
READ = ("wrangler.toml", "wrangler.json", "wrangler.jsonc", "package.json")
UNREAD_NAMES = ("Dockerfile", "pyproject.toml", "Procfile")
UNREAD_PATTERN = re.compile(r"vite\.config\.[cm]?[jt]s|.+\.service")
JS_EXT = (".ts", ".js", ".mjs", ".cjs", ".tsx", ".jsx")
BUILT = re.compile(r"(^|/)(dist|build|out|lib)/")
ENTRY_FOLDERS = (".", "src")
SHOWN_CHARS = 200
GIT_SECONDS = 5


def flat(text):
    """One line: every non-printable character (newlines, U+2028 and the like) becomes a space."""
    return " ".join("".join(c if c.isprintable() else " " for c in str(text)).split())


def say(verdict, reason):
    # The whole reason is flattened: file and config names in it come from the repository.
    print(json.dumps({"verdict": verdict, "reason": flat(reason)}, ensure_ascii=False))
    sys.exit(0)


def shown(text):
    """One line of at most SHOWN_CHARS characters, for a single value taken from a config."""
    line = flat(text)
    return line if len(line) <= SHOWN_CHARS else line[:SHOWN_CHARS - 1] + "…"


def real(path):
    """Resolve links through the nearest existing ancestor; the rest is appended as written.

    abspath has already folded "." and "..", so the appended tail cannot climb out."""
    head, tail = os.path.abspath(path), []
    while not os.path.lexists(head):
        head, name = os.path.split(head)
        if not name:
            break
        tail.append(name)
    return os.path.join(os.path.realpath(head), *reversed(tail))


def same(a, b):
    if os.path.exists(a) and os.path.exists(b):
        return os.path.samefile(a, b)
    ra, rb = real(a), real(b)
    return ra.casefold() == rb.casefold() if sys.platform == "darwin" else ra == rb


def strip_jsonc(text):
    """Drop // and /* */ comments outside strings; an unclosed comment is a ValueError."""
    out, i, n, in_str = [], 0, len(text), False
    while i < n:
        c = text[i]
        if in_str:
            out.append(c)
            if c == "\\" and i + 1 < n:
                out.append(text[i + 1])
                i += 1
            elif c == '"':
                in_str = False
        elif c == '"':
            in_str = True
            out.append(c)
        elif text.startswith("//", i):
            end = text.find("\n", i)
            i = n if end < 0 else end
            continue
        elif text.startswith("/*", i):
            end = text.find("*/", i + 2)
            if end < 0:
                raise ValueError("unclosed /* comment")
            i = end + 2
            continue
        else:
            out.append(c)
        i += 1
    return "".join(out)


def wrangler_toml_main(text):
    try:
        import tomllib  # Python 3.11+; the hosts run 3.12 and 3.15
    except ImportError:  # an older python3 first on PATH: top-level main by pattern
        top = re.split(r"(?m)^\s*\[", text, maxsplit=1)[0]
        found = re.findall(r"""(?m)^\s*main\s*=\s*(?:"([^"]*)"|'([^']*)')\s*(?:#.*)?$""", top)
        return [a or b for a, b in found]
    try:
        data = tomllib.loads(text)
    except tomllib.TOMLDecodeError as exc:
        raise ValueError(str(exc))
    return [data["main"]] if isinstance(data.get("main"), str) else []


def declared(config):
    """[(key, declared path)] the config names; ValueError when it cannot be read."""
    if not os.path.isfile(config):  # a FIFO or a device under a config name would block the read
        raise ValueError("not a regular file")
    name = os.path.basename(config)
    with open(config, encoding="utf-8") as f:
        text = f.read()
    if name == "wrangler.toml":
        return [("main", v) for v in wrangler_toml_main(text)]
    try:
        data = json.loads(strip_jsonc(text) if name.endswith(".jsonc") else text)
    except json.JSONDecodeError as exc:
        raise ValueError(str(exc))
    if not isinstance(data, dict):
        raise ValueError("not an object")
    out = []
    if isinstance(data.get("main"), str):
        out.append(("main", data["main"]))
    if name == "package.json":
        b = data.get("bin")
        if isinstance(b, str):
            out.append(("bin", b))
        elif isinstance(b, dict):
            out.extend(("bin", v) for v in b.values() if isinstance(v, str))
    return out


def git_top(folder):
    try:
        done = subprocess.run(["git", "-C", folder, "rev-parse", "--show-toplevel"],
                              capture_output=True, text=True, timeout=GIT_SECONDS)
    except (OSError, subprocess.TimeoutExpired):
        return ""
    return done.stdout.strip()


def config_levels(folder, top):
    """[(folder, readable configs, unread configs)] from folder up to top, nearest first;
    None when the walk reaches the file system root without meeting top."""
    levels, d = [], folder
    while True:
        if os.path.isdir(d):
            names = sorted(os.listdir(d))
            read = [os.path.join(d, x) for x in READ if x in names]
            unread = [os.path.join(d, x) for x in names if x in UNREAD_NAMES or UNREAD_PATTERN.fullmatch(x)]
            if read or unread:
                levels.append((d, read, unread))
            if os.path.samefile(d, top):
                return levels
        if os.path.dirname(d) == d:
            return None
        d = os.path.dirname(d)


def can_condemn(target, config_dir, path):
    """Only a JS/TS file in its project folder or src/, by an existing JS/TS declared file
    that is not build output and not the same name next to it (TypeScript compiled in place)."""
    same_stem = (os.path.dirname(path) == os.path.dirname(target)
                 and os.path.splitext(path)[0] == os.path.splitext(target)[0])
    return (not same_stem and target.endswith(JS_EXT) and path.endswith(JS_EXT)
            and os.path.relpath(os.path.dirname(target), config_dir) in ENTRY_FOLDERS
            and not BUILT.search(os.path.relpath(path, config_dir)))


def main():
    ctx = json.loads(os.environ.get("_AR105_CTX") or "{}")
    target = ctx.get("target_path") or ""
    if not target:
        say("ok", "no target_path in context")
    if not ENTRY_NAME.fullmatch(os.path.basename(target)):
        say("ok", "not an entry-point filename pattern")
    target = real(target)
    folder = os.path.dirname(target)
    existing = folder
    while not os.path.isdir(existing):
        existing = os.path.dirname(existing)
    top = git_top(existing)
    if not top:
        say("ok", "not in a git repo (or git did not answer), gate N/A")
    levels = config_levels(folder, top)
    if levels is None:
        say("ok", "the file is not under its repository root as seen through its real path")
    base = folder
    while not (os.path.isdir(base) and os.path.samefile(base, top)):
        base = os.path.dirname(base)

    def rel(path):
        return os.path.relpath(path, base)

    if NOT_JUDGED.search(rel(target)):
        say("ok", "test, fixture or example file: not judged")
    if not levels:
        say("ok", "no config files found")

    unchecked, condemning = [], []
    for depth, (d, read, unread) in enumerate(levels):
        unchecked.extend(rel(u) for u in unread)
        for config in read:
            try:
                entries = declared(config)
            except (OSError, UnicodeDecodeError, ValueError):
                unchecked.append(rel(config) + " (не разобран)")
                continue
            for key, value in entries:
                path = os.path.normpath(os.path.join(d, value))
                if same(path, target):
                    say("ok", "entry point per %s:%s" % (rel(config), key))
                if depth == 0 and os.path.isfile(path) and can_condemn(target, d, path):
                    condemning.append("%s:%s → %s" % (rel(config), key, shown(rel(path))))
                else:
                    unchecked.append("%s:%s → %s" % (rel(config), key, shown(value)))
    note = ("; не проверены: " + ", ".join(unchecked[:5]) + (" и др." if len(unchecked) > 5 else "")) if unchecked else ""
    if condemning:
        say("warn", "%s не назван точкой входа в настройках своего проекта: %s%s. Проверь, что правишь "
            "файл, который реально запускается." % (shown(rel(target)), "; ".join(condemning), note))
    say("ok", "own project configs do not name a comparable entry" + note)


main()
