#!/bin/bash
# Drive the device's gemini-remote-exec channel (fallback shell that works even
# when sshd/plasmashell are broken).
#
# Usage:
#   tools/gemini-remote.sh <device-ip> 'command' [more commands...]
#   echo 'command' | tools/gemini-remote.sh <device-ip>      # stdin mode
#
# The channel is bound to the device's USB-gadget address only, so the device has
# to be on the cable (A 10.15.19.82, B 10.15.20.83).  Handy one-liners:
#   tools/gemini-remote.sh 10.15.20.83 'systemctl reboot'
#   tools/gemini-remote.sh 10.15.20.83 'journalctl -b -u sshd --no-pager | tail -30'
set -u
ip=${1:-}
[ -n "$ip" ] || { echo "用法: $0 <device-ip> [命令...]" >&2; exit 2; }
shift || true
port=${GEMINI_REMOTE_PORT:-2222}

if [ "$#" -gt 0 ]; then
	printf '%s\n' "$@" | socat - TCP:"$ip":"$port",connect-timeout=5
else
	socat - TCP:"$ip":"$port",connect-timeout=5
fi
