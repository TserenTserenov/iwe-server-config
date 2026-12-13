#!/usr/bin/env python3
"""Find PII passed into a logging call (AR.011, WP-592 F12).

Reads code on stdin and prints the first hit by severity: telegram_id,
payment_method_id, email; prints nothing when there is none.

A hit needs a real logging call and the term used as a value in its
arguments. Plain string text is dropped (a message that only mentions
"telegram_id" is not a leak); placeholders are kept: {x}, #{x}, ${x}, $x,
and a string that is a bare identifier ("telegram_id" as a dict key).

Calls covered: print(), console.*(), any <x>.logger/log/logging.<level>()
(self.logger, app.logger, _logger, LOGGER, Rails.logger), Go fmt.Print*/
log.Print*/Fatal*/Panic*, Ruby puts/p, shell echo/printf. A call may span
lines; its arguments run to the matching parenthesis, or to the end of the
line for the forms written without one.
"""
import re
import sys

TERMS = ("telegram_id", "payment_method_id", "email")
LEVELS = r"(?:debug|info|warning|warn|error|exception|critical|fatal|log|trace|notice)"
PAREN_CALL = re.compile(
    r"(?<![\w.])print\s*\("
    r"|(?<![\w.])console\.(?:log|info|warn|error|debug|trace)\s*\("
    # No word character before: "blog.info(" is not a logger, "self.logger.info(" is.
    # A name may carry a prefix joined by "_" (audit_logger, my_log) or be camelCase
    # (requestLogger); getLogger(...) returns one.
    r"|(?<!\w)(?:[A-Za-z_]\w*\.)*(?:\w+_|_)?(?i:(?:logger|logging|log)\." + LEVELS + r"f?)\s*\("
    r"|(?<!\w)(?:[A-Za-z_]\w*\.)*[a-z]\w*Logger\.(?i:" + LEVELS + r"f?)\s*\("
    r"|getLogger\([^()]*\)\.(?i:" + LEVELS + r")\s*\("
    r"|(?<![\w.])fmt\.(?:Print|Println|Printf|Fprint|Fprintln|Fprintf)\s*\("
    r"|(?<![\w.])log\.(?:Print|Println|Printf|Fatal|Fatalf|Fatalln|Panic|Panicf|Panicln)\s*\("
    r"|(?<![\w.])slog\.(?:Debug|Info|Warn|Error)\s*\("
    # Java/Kotlin, Rust, PHP: the extensions are judged, so their forms are known too.
    r"|(?<![\w.])System\.(?:out|err)\.print(?:ln|f)?\s*\("
    r"|(?<![\w.])println\s*\("
    r"|(?<![\w.])e?println!\s*\(|(?<![\w.])(?:info|warn|error|debug|trace)!\s*\("
    r"|(?<![\w.])error_log\s*\("
)
# A bare call starts a line or follows a shell separator (; && || then do else).
BARE_CALL = re.compile(r"(?m)(?:^|;|&&|\|\||\bthen\b|\bdo\b|\belse\b)\s*(?:puts|p|echo|printf)\s+(?!=)")
# Shell output that goes into the next command or overwrites a file is data, not a log
# line. Still logging: stderr (>&2, 1>&2), appending to a file (>> log) and "||".
REDIRECTED = re.compile(r"(?<!\|)\|(?!\|)|(?<![>&\d])>(?![>&])")
SEPARATOR = re.compile(r";|&&|\|\|")
STRING = re.compile(r"(\"\"\"|'''|\"|'|`)(.*?)(?<!\\)\1", re.S)
PLACEHOLDER = re.compile(r"\$\{([^{}]*)\}|#\{([^{}]*)\}|\{([^{}]*)\}|\$([A-Za-z_]\w*)")
ARGS_LIMIT = 4000


def keep_values(match):
    body = match.group(2)
    if re.fullmatch(r"\w+", body):
        return " " + body + " "
    found = [next(g for g in m.groups() if g is not None) for m in PLACEHOLDER.finditer(body)]
    return " " + " ".join(found) + " "


def paren_args(text, start):
    """Text from start to the parenthesis that closes the call, strings skipped."""
    depth, i, quote = 1, start, None
    end = min(len(text), start + ARGS_LIMIT)
    while i < end:
        ch = text[i]
        if quote:
            if ch == "\\":
                i += 1
            elif text.startswith(quote, i):
                i += len(quote) - 1
                quote = None
        elif text.startswith(('"""', "'''"), i):
            quote = text[i:i + 3]
            i += 2
        elif ch in "\"'`":
            quote = ch
        elif ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
            if depth == 0:
                return text[start:i]
        i += 1
    return text[start:end]


def scan(text):
    found = set()
    spans = [paren_args(text, m.end()) for m in PAREN_CALL.finditer(text)]
    for m in BARE_CALL.finditer(text):
        end = text.find("\n", m.end())
        rest = text[m.end():end if end != -1 else len(text)]
        # The command ends at the next separator outside strings.
        bare = STRING.sub(lambda s: "\0" * len(s.group(0)), rest)
        cut = SEPARATOR.search(bare)
        if cut:
            rest, bare = rest[:cut.start()], bare[:cut.start()]
        if not REDIRECTED.search(bare):
            spans.append(rest)
    for args in spans:
        values = STRING.sub(keep_values, args)
        for term in TERMS:
            if re.search(r"\b" + term + r"\b", values, re.I):
                found.add(term)
    return next((t for t in TERMS if t in found), "")


if __name__ == "__main__":
    print(scan(sys.stdin.read()))
