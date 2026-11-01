#!/usr/bin/env bash
# Raise the libusb usbfs memory limit so long SP Flash Tool downloads survive.
#
#   tools/usbfs-memory.sh              # show the current value
#   sudo tools/usbfs-memory.sh 1000    # set it now (lost on reboot)
#   sudo tools/usbfs-memory.sh --install  # set it AND persist it at boot
#
# Why: libusb gets 16 MiB of usbfs buffer by default.  SPFT's DA protocol exceeds
# that on a multi-GiB transfer, and the download then dies at a random offset
# with  STATUS_DOWNLOAD_EXCEPTION (-1073414141).  With 1000 MiB a 9 GiB Kali
# image flashed to 100% after three failures at 20%/89% before.
# See docs/FLASHING-CN.md section 1.
set -eu
PARAM=/sys/module/usbcore/parameters/usbfs_memory_mb
UNIT=/etc/systemd/system/usbfs-memory.service
WANT=${1:-}

if [ -z "$WANT" ]; then
	printf 'usbfs_memory_mb = %s (need >= 32, recommended 1000)\n' "$(cat "$PARAM" 2>/dev/null || echo '?')"
	[ -f "$UNIT" ] && echo "persistent: $UNIT exists"
	exit 0
fi

[ -w "$PARAM" ] || { echo "need root (and a kernel with usbcore loaded)" >&2; exit 1; }

if [ "$WANT" = "--install" ]; then
	WANT=1000
	printf '[Unit]\nDescription=Raise the usbfs memory limit for libusb/SPFT\nAfter=sysinit.target\n\n[Service]\nType=oneshot\nRemainAfterExit=yes\nExecStart=/bin/sh -c "echo %s > %s"\n\n[Install]\nWantedBy=multi-user.target\n' \
		"$WANT" "$PARAM" >"$UNIT"
	systemctl daemon-reload
	systemctl enable --now usbfs-memory.service
	echo "installed $UNIT (value $WANT)"
fi

case "$WANT" in
''|*[!0-9]*) echo "usage: $0 [MB|--install]" >&2; exit 2 ;;
esac
echo "$WANT" >"$PARAM"
printf 'usbfs_memory_mb = %s\n' "$(cat "$PARAM")"
