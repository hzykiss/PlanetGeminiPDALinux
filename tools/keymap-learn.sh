#!/bin/sh
# Record what the Gemini keyboard actually sends, key by key.
#
# Run this on the device (root), press the keys it asks for, then feed the log to
# tools/keymap-to-xkb.py together with a filled-in legend file.
#
#   sudo tools/keymap-learn.sh /tmp/keys.log 300      # 300 s window
#
# We need this because the vendor console keymap
# (/usr/share/kbd/keymaps/gemini/gemini-*.map) does not line up with what the
# mainline keyboard-matrix driver reports: pressing Delete produced "~" with a
# layout generated from that map, so the scancode -> physical-key mapping has to
# be measured instead of assumed.
set -u
OUT=${1:-/tmp/keys.log}
SECS=${2:-300}
DEV=${KEYBOARD_DEV:-/dev/input/event2}

[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 1; }
[ -e "$DEV" ] || DEV=$(grep -B5 -A5 'Name="keyboard-matrix"' /proc/bus/input/devices |
	awk '/Handlers=/{for(i=1;i<=NF;i++) if($i ~ /^event/) print "/dev/input/" $i}' | head -1)
[ -e "$DEV" ] || { echo "keyboard device not found" >&2; exit 1; }

echo "recording $DEV for ${SECS}s -> $OUT"
echo "press the keys in the order described in docs/DESKTOPS-CN.md," >&2
echo "one key at a time, ~1 s apart" >&2

rm -f "$OUT"
# --grab keeps the presses out of the desktop; drop it if you want to see what
# the current layout produces at the same time
timeout "$SECS" evtest --grab "$DEV" > "$OUT" 2>&1 || true

# compress to one line per key press: scancode keycode name
awk '
	/^Event:/ {
		if ($0 ~ /MSC_SCAN/) { match($0, /value [0-9]+/); sc=substr($0, RSTART+6, RLENGTH-6) }
		if ($0 ~ /EV_KEY/ && $0 ~ /value 1$/) {
			match($0, /code [0-9]+/); code=substr($0, RSTART+5, RLENGTH-5)
			match($0, /\(KEY_[A-Z0-9_]+\)/); name=substr($0, RSTART+1, RLENGTH-2)
			printf "scan=%s code=%s %s\n", sc, code, name
		}
	}
' "$OUT" | tee "$OUT.summary"
echo
echo "summary: $OUT.summary  ($(wc -l < "$OUT.summary") key presses)"
echo "next: fill tools/keymap-legend.txt and run tools/keymap-to-xkb.py"
