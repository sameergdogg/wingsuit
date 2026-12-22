#!/bin/bash
# Rebuild and restart the debug app that qa.py talks to. Only stops the one this script started.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build 2>&1 | grep -E "error:|warning: var|Compiling|Build" | tail -5
PID=.build/debug-app.pid
if [[ -f $PID ]] && ps -p "$(cat $PID)" -o command= 2>/dev/null | grep -q "debug/Wingsuit"; then kill "$(cat $PID)"; sleep 0.5; fi
nohup .build/debug/Wingsuit > .build/debug-app.out 2>&1 &
echo $! > $PID
sleep 2
