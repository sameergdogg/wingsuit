#!/usr/bin/env python3 -I
"""Drive a debug build of Wingsuit (`swift build && .build/debug/Wingsuit`) over its test socket.
Release builds have no test hooks and refuse any caller they didn't start.

  qa.py raw look '{"app":"Calculator"}'       call one tool without Claude (screenshots go to $SHOT)
  qa.py ask "open Calculator and work out 48 x 17" [--app Finder] [--approve | --decline]
  qa.py state | new | stop | next | close
"""
import base64
import json
import os
import socket
import sys
import time

SOCK = os.path.expanduser("~/Library/Application Support/Wingsuit/debug.sock")


def call(tool, args=None, timeout=330):
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(timeout)
    s.connect(SOCK)
    f = s.makefile("rw")
    f.write(json.dumps({"id": 1, "tool": tool, "args": args or {}}) + "\n")
    f.flush()
    return json.loads(f.readline())


def state():
    return json.loads(call("debug_state")["text"])


def ask(text, app=None, answer=None, limit=40, pid=None):
    """One request from start to finish. `answer` presses Allow (True) or Don't (False) on every card."""
    before = state()
    t0 = time.time()
    call("debug_ask", {"text": text, **({"app": app} if app else {}), **({"pid": pid} if pid else {})})
    cards = []
    time.sleep(0.4)
    while time.time() - t0 < limit:
        s = state()
        if s["approval"]:
            cards.append(s["approval"])
            if answer is None:
                break
            call("debug_answer", {"yes": answer})
        elif not s["busy"] and not s["status"].startswith("working"):
            break
        time.sleep(0.15)
    s = state()
    said = "".join(m["text"] for m in s["messages"][len(before["messages"]):] if m["role"] == "assistant").strip()
    return {"seconds": round(time.time() - t0, 1), "cost": round(s["cost"] - before["cost"], 5), "said": said, "cards": cards, "status": s["status"],
            "notes": [m["text"] for m in s["messages"][len(before["messages"]):] if m["role"] == "note"]}


if __name__ == "__main__":
    a = sys.argv[1:]
    PID = int(os.environ.get("APP_PID") or 0)  # a specific process, when two copies of an app run
    if not a:
        sys.exit(__doc__)
    if a[0] == "raw":
        t = time.time()
        r = call("debug_raw", {"tool": a[1], "args": json.loads(a[2]) if len(a) > 2 else {}, **({"pid": PID} if PID else {})})
        if r.get("image") and os.environ.get("SHOT"):
            open(os.environ["SHOT"], "wb").write(base64.b64decode(r["image"]))
        print(r.get("text") or r.get("error"), f"\n({time.time() - t:.2f} s)")
    elif a[0] == "ask":
        app = a[a.index("--app") + 1] if "--app" in a else None
        answer = True if "--approve" in a else False if "--decline" in a else None
        print(json.dumps(ask(a[1], app, answer, pid=PID or None), indent=1, ensure_ascii=False))
    elif a[0] == "state":
        print(json.dumps(state(), indent=1, ensure_ascii=False))
    else:
        print(call("debug_" + a[0]))
