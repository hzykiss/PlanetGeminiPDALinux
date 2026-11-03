#!/bin/sh
# Raw evtest capture of the keyboard matrix with an idle watchdog.
#   keymap-raw.sh <out.log> [max_seconds] [idle_seconds]
OUT=${1:-/tmp/raw.log}
MAXS=${2:-900}
IDLE=${3:-50}
rm -f "$OUT"
timeout "$MAXS" evtest --grab /dev/input/event2 >"$OUT" 2>&1 &
P=$!
t=$(date +%s); last=-1
while kill -0 "$P" 2>/dev/null; do
	s=$(stat -c %s "$OUT" 2>/dev/null || echo 0)
	if [ "$s" != "$last" ]; then last=$s; t=$(date +%s); fi
	[ $(( $(date +%s) - t )) -gt "$IDLE" ] && kill "$P" 2>/dev/null && break
	sleep 2
done
