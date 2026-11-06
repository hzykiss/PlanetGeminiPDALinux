#!/bin/bash
# Receive the boot diagnostics that a Gemini device pushes over the USB gadget.
#
# On the device: `sudo touch /etc/gemini/bootlog-push` (or ship it in the image,
# which this repo does while debugging a broken boot) makes
# gemini-bootlog-push.service dump `systemctl --failed`, sshd's status, the
# listening sockets and the full boot journal to <host>:6667, where this script
# listens.  Useful exactly when sshd does not come up: the payload explains why.
#
# Usage: tools/gemini-bootlog-listen.sh [port] [outfile]
set -u
port=${1:-6667}
out=${2:-/tmp/gemini-bootlog-$(date +%H%M%S).log}
echo "listening on TCP $port, writing to $out"
# -u: one-way receive; fork lets a retrying device reconnect
exec socat -u "TCP-LISTEN:$port,reuseaddr,fork" "CREATE:$out"
