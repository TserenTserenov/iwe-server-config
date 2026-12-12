#!/usr/bin/env python3
"""Provenance rule for shared memory notes, schema v2 (WP-616 F23 option B, WP-589 F29 D17).

Pure functions, no I/O: the computer write path (migration, sync, loader) and the platform write
path (before the queue, written by the platform team) apply the same rules. The contract between
the two is the case file provenance-cases.json next to this module: input -> expected codes and
expected projections. Peer session 2026-12-11-20 (Claude, Kimi, Codex).

The `source` header line stays one inline map. Field order is fixed (`channel`, `ref` first, so
older readers that look for `ref: "…"` on the line keep finding it); every string value is double
quoted with `"` and `\\` escaped, so `{ } , :` inside a value are plain text.

Until the five acceptance trials pass in both write paths (format v2, «Приёмка реализации»), the
rule only warns: callers report the codes and change neither the note nor any projection.
"""
import re

SOURCE_ORDER = ("channel", "ref", "kind", "session", "wp", "observation", "context_gaps")
CONTEXT_KEYS = ("session", "wp")
GAP_STATUSES = ("not_applicable", "unknown")
OBSERVATION_KEYS = ("executor", "role", "method")
KINDS = ("note", "derived")
PROFILES = {
    # Agents on the owner's machine that already read the PD-memory copy: the path lets them open the body.
    "local_core": ("name", "description", "path"),
    # Platform windows without file access (Claude app, ChatGPT; WP-630).
    "external": ("name", "description"),
}

SESSION_RE = re.compile(r"^(?:[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"
                        r"|\d{4}-\d{2}-\d{2}-\d{2,}-[a-z0-9]+(?:-[a-z0-9]+)*)$")
WP_RE = re.compile(r"^WP-\d+$")
LEAKS = {
    "uuid": re.compile(r"\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b"),
    "session_slug": re.compile(r"\b\d{4}-\d{2}-\d{2}-\d{2,}-[a-z0-9]"),
    "memory_id": re.compile(r"\bmem_[0-9A-Z]{26}\b"),
    "host_file": re.compile(r"\b[\w.-]+:(?:[\w.-]+/)*[\w.-]+\.md\b"),
    "internal_path": re.compile(r"(?:~/|/home/|/Users/|/root/|\.iwe-runtime/|\bnotes/[^\s)]+\.md)"),
    "wp_number": re.compile(r"(?<![\w-])(?:WP|РП)[- ]?№?\s?\d+", re.IGNORECASE),
}
KEY_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
TOKEN = re.compile(r'\s*(?:(?P<punct>[{}:,])|"(?P<quoted>(?:[^"\\]|\\.)*)"|(?P<bare>[^\s{}:,"]+))')


class SourceError(ValueError):
    """The source line cannot be read as an inline map."""


def _tokens(text: str) -> list[tuple[str, str]]:
    out, pos = [], 0
    text = text.rstrip()
    while pos < len(text):
        m = TOKEN.match(text, pos)
        if not m or m.end() == pos:
            raise SourceError(f"unexpected text at {pos}")
        pos = m.end()
        if m.group("punct"):
            out.append(("punct", m.group("punct")))
        elif m.group("quoted") is not None:
            out.append(("str", re.sub(r'\\(.)', r"\1", m.group("quoted"))))
        elif m.group("bare"):
            out.append(("str", m.group("bare")))
    return out


def _map(tokens: list, i: int) -> tuple[dict, int]:
    if i >= len(tokens) or tokens[i] != ("punct", "{"):
        raise SourceError("a map must start with {")
    result, i = {}, i + 1
    if i < len(tokens) and tokens[i] == ("punct", "}"):
        return result, i + 1
    while True:
        if i + 2 >= len(tokens) or tokens[i][0] != "str" or tokens[i + 1] != ("punct", ":"):
            raise SourceError("expected key: value")
        key, i = tokens[i][1], i + 2
        if not KEY_RE.match(key):
            # Keys are written without quotes, so a key that needs them would not read back.
            raise SourceError(f"key {key!r} is not a plain name")
        if tokens[i] == ("punct", "{"):
            value, i = _map(tokens, i)
        elif tokens[i][0] == "str":
            value, i = tokens[i][1], i + 1
        else:
            raise SourceError(f"no value for {key}")
        if key in result:
            raise SourceError(f"key {key} twice")
        result[key] = value
        if i < len(tokens) and tokens[i] == ("punct", ","):
            i += 1
            continue
        if i < len(tokens) and tokens[i] == ("punct", "}"):
            return result, i + 1
        raise SourceError("expected , or }")


def parse_source(value: str) -> dict:
    """The value of the `source:` header line (without the key) as a dict; nested maps stay dicts."""
    tokens = _tokens(value)
    result, end = _map(tokens, 0)
    if end != len(tokens):
        raise SourceError("text after the closing }")
    return result


def _quote(value: str) -> str:
    # The header is one line per key: a line break inside a value would split it.
    value = re.sub(r"[\r\n]+", " ", value)
    return '"' + value.replace("\\", "\\\\").replace('"', '\\"') + '"'


def _format(value) -> str:
    if isinstance(value, dict):
        return "{ " + ", ".join(f"{k}: {_format(v)}" for k, v in value.items()) + " }"
    return _quote(str(value))


def format_source(source: dict) -> str:
    """One inline map in the fixed field order; unknown keys keep their order after the known ones."""
    keys = [k for k in SOURCE_ORDER if k in source] + [k for k in source if k not in SOURCE_ORDER]
    return _format({k: source[k] for k in keys})


def valid_session(value: str) -> bool:
    return bool(SESSION_RE.match(value or ""))


def build_source(channel: str, ref: str, *, kind: str = "note", session: str = "", wp: str = "",
                 gaps: dict | None = None, observation: dict | None = None) -> dict:
    """A source map for a note written now. A context value that is missing or malformed becomes a gap
    («unknown» with the reason from `gaps`, or a default reason); a confirmed «not_applicable» is passed
    by the writer in `gaps` and wins over the default."""
    source = {"channel": channel, "ref": ref, "kind": kind}
    gaps = dict(gaps or {})
    if valid_session(session):
        source["session"] = session
        gaps.pop("session", None)
    elif session:
        gaps["session"] = {"status": "unknown", "why": "идентификатор сессии в исходнике не в принятом формате"}
    if wp and WP_RE.match(wp):
        source["wp"] = wp
        gaps.pop("wp", None)
    elif wp:
        gaps["wp"] = {"status": "unknown", "why": "номер РП в исходнике не в принятом формате"}
    for key in CONTEXT_KEYS:
        if key not in source and key not in gaps:
            gaps[key] = {"status": "unknown", "why": "исходник не указывает"}
    if observation:
        source["observation"] = observation
    if gaps:
        source["context_gaps"] = {k: gaps[k] for k in CONTEXT_KEYS if k in gaps}
    return source


def input_codes(session: str, wp: str) -> list[str]:
    """Codes for context values a writer was given but could not trust (they became «unknown» gaps)."""
    codes = []
    if session and not valid_session(session):
        codes.append("PROV_SESSION_FORMAT")
    if wp and not WP_RE.match(wp):
        codes.append("PROV_WP_FORMAT")
    return codes


def is_legacy(source: dict) -> bool:
    """Written before the rule (no kind, no context): such versions keep the old order (option B)."""
    return not any(k in source for k in ("kind", "session", "wp", "context_gaps"))


def review(source: dict) -> list[str]:
    """Codes a write path reports: none for a version written before the rule (option B keeps the old order)."""
    return [] if is_legacy(source) else check(source)


def check(source: dict) -> list[str]:
    """Warning codes for one source map. An empty list means the rule is satisfied."""
    codes = []
    if not source.get("channel"):
        codes.append("PROV_CHANNEL_MISSING")
    if not source.get("ref"):
        codes.append("PROV_REF_MISSING")
    kind = source.get("kind", "")
    if kind not in KINDS:
        codes.append("PROV_KIND_INVALID")
    gaps = source.get("context_gaps", {})
    if not isinstance(gaps, dict):
        codes.append("PROV_GAPS_INVALID")
        gaps = {}
    unknown = []
    for key in CONTEXT_KEYS:
        tag = key.upper()
        value, gap = source.get(key), gaps.get(key)
        if value and gap:
            codes.append(f"PROV_{tag}_AND_GAP")
        if value:
            ok = isinstance(value, str) and (valid_session(value) if key == "session" else bool(WP_RE.match(value)))
            if not ok:
                codes.append(f"PROV_{tag}_FORMAT")
            continue
        if not isinstance(gap, dict):
            codes.append(f"PROV_{tag}_MISSING")
            continue
        if gap.get("status") not in GAP_STATUSES:
            codes.append(f"PROV_{tag}_GAP_STATUS")
        if not str(gap.get("why", "")).strip():
            codes.append(f"PROV_{tag}_GAP_REASON")
        if gap.get("status") == "unknown":
            unknown.append(key)
    for key in gaps:
        if key not in CONTEXT_KEYS:
            codes.append("PROV_GAP_KEY_UNKNOWN")
    observation = source.get("observation")
    if observation is not None:
        if not isinstance(observation, dict) or any(not str(observation.get(k, "")).strip()
                                                     for k in OBSERVATION_KEYS):
            codes.append("PROV_OBSERVATION_INCOMPLETE")
    if kind == "derived":
        if observation is None and not source.get("ref"):
            codes.append("PROV_DERIVED_NO_OBSERVATION")
        elif observation is None:
            # Executor, role and method must then be read in the record the ref points to: a reviewer confirms it.
            codes.append("PROV_DERIVED_OBSERVATION_BY_REF")
        if unknown:
            # A new conclusion with an unknown applicable context stays under review.
            codes.append("PROV_DERIVED_UNKNOWN_CONTEXT")
    return codes


def leak_findings(text: str) -> list[str]:
    """Kinds of internal identifiers found in text meant for an output; values are not returned."""
    return sorted(kind for kind, pattern in LEAKS.items() if pattern.search(text or ""))


def project(note: dict, profile: str) -> dict:
    """Only the allowed fields of a profile. `path` must be relative inside the repository (notes/…)."""
    allowed = PROFILES[profile]
    out = {k: note[k] for k in allowed if k in note}
    path = out.get("path")
    if path is not None and (not path.startswith("notes/") or ".." in path.split("/")):
        raise ValueError("path must be relative inside the repository: notes/<file>")
    return out


def projection_findings(note: dict, profile: str) -> list[str]:
    """Leak kinds in the projected text; the path of the local core is allowed by its profile."""
    projected = project(note, profile)
    text = " ".join(str(v) for k, v in projected.items() if k != "path")
    return leak_findings(text)
