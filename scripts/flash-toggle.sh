#!/bin/bash
# Start SP Flash Tool, then force the device to re-enumerate its preloader by
# toggling the host USB port's "authorized" flag (equivalent to replugging the
# cable).  Used when the device is parked in preloader/download mode after a
# failed download: SPFT only matches the ~2 s window in which the preloader
# announces itself on a fresh enumeration.
#
#   scripts/flash-toggle.sh <work-dir-with-flash.xml> [usb-device-path]
set -u
WORK=${1:?usage: flash-toggle.sh <work-dir> [usb-path]}
USB=${2:-1-1}
TOOL=/home/hzy/Applications/spflash-planet-2018/flash_tool.sh

[ -f "$WORK/flash.xml" ] || { echo "no $WORK/flash.xml" >&2; exit 1; }

pkill -x flash_tool 2>/dev/null
pkill -f 'flash_tool\.sh' 2>/dev/null
pkill -f 'spft-flash\.sh' 2>/dev/null
sleep 2
: > "$WORK/flash.log"

echo "== authorized=0 ($USB)"
echo 0 > "/sys/bus/usb/devices/$USB/authorized"

echo "== starting SPFT"
nohup "$TOOL" -i "$WORK/flash.xml" >"$WORK/spft.out" 2>&1 &
sleep 5

echo "== authorized=1 ($USB) -- device re-enumerates now"
echo 1 > "/sys/bus/usb/devices/$USB/authorized"
