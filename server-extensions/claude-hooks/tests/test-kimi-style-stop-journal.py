#!/usr/bin/env python3
"""kimi-style-stop.py reads the reply from both Kimi journal shapes (WP-592 F9).

The old shape appends the whole assistant message; Kimi Code as seen on the
pilot's Mac on 11.12 writes the reply as "content.part" loop events per turn.
"""
import importlib.util
import json
import os
import sys
import tempfile

HOOK = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "kimi-style-stop.py")
spec = importlib.util.spec_from_file_location("kimi_style_stop", HOOK)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

failures = 0
checks = 0


def check(name, got, want):
    global failures, checks
    checks += 1
    if got == want:
        print(f"PASS {name}")
    else:
        failures += 1
        print(f"FAIL {name}: got {got!r}, want {want!r}")


def journal(rows):
    fh = tempfile.NamedTemporaryFile("w", encoding="utf-8", suffix=".jsonl", delete=False)
    for row in rows:
        fh.write(json.dumps(row, ensure_ascii=False) + "\n")
    fh.close()
    return fh.name


def part(turn, step, part_body):
    return {"type": "context.append_loop_event", "agentId": "main",
            "event": {"type": "content.part", "turnId": turn, "step": step, "part": part_body}}


new_shape = journal([
    {"type": "context.append_message", "message": {"role": "user", "content": "первый вопрос"}},
    part("1", 1, {"type": "text", "text": "Старый ответ.\n\nДальше: выполнено."}),
    {"type": "context.append_message", "message": {"role": "user", "content": "второй вопрос"}},
    part("2", 1, {"type": "think", "think": "рассуждаю про запрос"}),
    part("2", 1, {"type": "text", "text": "Проверю запрос."}),
    {"type": "context.append_loop_event", "event": {"type": "tool.call", "turnId": "2", "step": 1}},
    part("2", 2, {"type": "text", "text": "Черновой запрос №999 открыт.\n\nДальше: от вас ничего не требуется."}),
    {"type": "turn.ended", "turnId": 2},
])
text = mod.last_assistant_text(new_shape)
check("new shape: the last turn only", "Старый ответ" in text, False)
check("new shape: thinking parts are skipped", "рассуждаю" in text, False)
check("new shape: the reply ends with the final answer's «Дальше:» line",
      text.strip().splitlines()[-1], "Дальше: от вас ничего не требуется.")
check("new shape: text before a tool call is kept", text.startswith("Проверю запрос."), True)

old_shape = journal([
    {"role": "user", "content": "вопрос"},
    {"role": "assistant", "content": [{"type": "text", "text": "Ответ.\n\nДальше: выполнено."}]},
])
check("old shape still read", mod.last_assistant_text(old_shape).strip().splitlines()[-1], "Дальше: выполнено.")

for path in (new_shape, old_shape):
    os.unlink(path)
print(f"passed={checks - failures} failed={failures}")
sys.exit(1 if failures else 0)
