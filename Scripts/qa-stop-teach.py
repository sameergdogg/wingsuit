#!/usr/bin/env python3 -I
"""Stop halfway through typing, then a guided walk-through. APP_PID = a browser showing the test form."""
import importlib.util
import os
import sys
import time

spec = importlib.util.spec_from_file_location("qa", os.path.join(os.path.dirname(os.path.abspath(__file__)), "qa.py"))
q = importlib.util.module_from_spec(spec)
spec.loader.exec_module(q)


def field(pid):
    t = q.call("debug_raw", {"tool": "look", "args": {"find": "message"}, "pid": pid})["text"]
    return next((l for l in t.splitlines() if "text area" in l), t)


def until(test, limit):
    t = time.time()
    while time.time() - t < limit:
        if test(q.state()):
            return round(time.time() - t, 2)
        time.sleep(0.04)
    return None


pid = int(os.environ["APP_PID"])
only = sys.argv[1] if len(sys.argv) > 1 else ""
ok = True
if only != "teach":
    q.call("debug_ask", {"text": "Replace the message with a 300 word story about a lighthouse, typed into the Message box.", "pid": pid})
    print("typing began after", until(lambda s: "Typing" in s["status"], 25), "s")
    time.sleep(0.6)
    q.call("debug_stop")
    print("Claude idle", until(lambda s: not s["busy"], 10), "s after Stop")
    a = field(pid)
    time.sleep(1.2)
    b = field(pid)
    ok = a == b and 0 < len(b) < 1150
    print("STOP", "ok" if ok else "FAILED", len(b), "characters on the line:", b[:110])

q.call("debug_new")
time.sleep(0.6)
q.call("debug_ask", {"text": "Show me how to make this text bold.", "app": "TextEdit"})
until(lambda s: s["busy"], 5)
rings, t = [], time.time()
while time.time() - t < 25:
    s = q.state()
    if s["waiting"]:
        rings.append(s["ring"])
        q.call("debug_next")
        time.sleep(0.5)
    elif not s["busy"]:
        break
    time.sleep(0.1)
print("TEACH", "ok" if rings and all(rings) else "FAILED", rings, [m["text"] for m in q.state()["messages"] if m["role"] == "assistant"])
sys.exit(0 if ok and rings and all(rings) else 1)
