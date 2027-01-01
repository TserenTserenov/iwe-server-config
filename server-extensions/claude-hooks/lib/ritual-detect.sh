#!/usr/bin/env bash
# ritual-detect.sh -- shared detection of Ritual согласования block presence
# in a session transcript (TACT-01). Factored out of ritual-shown-detector.sh
# (РП-484 Ф182, 13.10.2026). The signature itself is in ritual_signature.py,
# shared with opening_gate.py.
#
# RITUAL_LIB_DIR must point at this file's own directory -- callers source
# it via an absolute path, so $PWD cannot be assumed.
RITUAL_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ritual_detect_status TRANSCRIPT_PATH -> JSON on stdout:
#   {"applies": false}                                   -- session too small to judge yet
#   {"applies": true, "ritual_status": "absent", ...}     -- no Ritual block found
#   {"applies": true, "ritual_status": "text_only", ...}
#   {"applies": true, "ritual_status": "text_and_pause", ...}
# Used by the Stop-hook observer: nontrivial-session threshold (>20 records
# AND a prior tool_use) protects it from flagging sessions long after they
# ended on trivial exchanges. Empty stdout on parse failure -- fail-open.
ritual_detect_status() {
  local transcript_path="$1"
  RITUAL_LIB_DIR="$RITUAL_LIB_DIR" TRANSCRIPT_PATH="$transcript_path" python3 <<'PY' 2>/dev/null || echo ""
import json, os, sys

sys.path.insert(0, os.environ["RITUAL_LIB_DIR"])
import ritual_signature as rs

rows = rs.read_transcript(os.environ["TRANSCRIPT_PATH"])
total_records = len(rows)
tool_use_present = any(rs.role_of(r) == "assistant" and rs.has_tool_use(r) for r in rows)

if not (total_records > 20 and tool_use_present):
    print(json.dumps({"applies": False}))
    raise SystemExit

ritual_row_idx = None
for i, r in enumerate(rows):
    if rs.role_of(r) != "assistant":
        continue
    text = rs.message_text(r)
    if text and rs.ritual_block_present(text):
        ritual_row_idx = i
        break

if ritual_row_idx is None:
    print(json.dumps({"applies": True, "ritual_status": "absent", "total_records": total_records}))
    raise SystemExit

next_tool_use_idx = None
for i in range(ritual_row_idx, total_records):
    if rs.role_of(rows[i]) == "assistant" and rs.has_tool_use(rows[i]):
        next_tool_use_idx = i
        break

pause_found = False
if next_tool_use_idx is not None:
    for i in range(ritual_row_idx + 1, next_tool_use_idx):
        if rs.role_of(rows[i]) == "user":
            pause_found = True
            break
else:
    pause_found = True

status = "text_and_pause" if pause_found else "text_only"
print(json.dumps({"applies": True, "ritual_status": status, "total_records": total_records}))
PY
}
