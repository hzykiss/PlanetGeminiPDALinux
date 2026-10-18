#!/usr/bin/env bash
# Flash helpers for the Gemini PDA.
#
#   ./scripts/80-flash.sh boot [recovery|boot|boot2|boot3]   (default: recovery)
#   ./scripts/80-flash.sh sd /dev/sdX --yes
#   ./scripts/80-flash.sh rootfs /dev/sdX1 --yes
#   ./scripts/80-flash.sh devices
#
# The safest way to try a new kernel is the recovery partition:
# flash it there and hold ESC while booting.  Booting 'recovery' skips the
# modem initialisation, which is exactly what we want for bring-up.
source "$(dirname "$0")/lib.sh"

usage() {
	sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'
	exit 1
}

confirm() {
	[ "${ASSUME_YES:-0}" = "1" ] && return 0
	printf 'This will overwrite %s.  Type "yes" to continue: ' "$1"
	read -r ans
	[ "$ans" = "yes" ] || die "aborted"
}

cmd="${1:-}"
case "$cmd" in
devices)
	command -v fastboot >/dev/null || die "fastboot not installed (pacman -S android-tools)"
	fastboot devices
	;;

boot)
	part="${2:-recovery}"
	case "$part" in
		boot|recovery|boot2|boot3) ;;
		*) die "refusing unknown partition '$part'" ;;
	esac
	img="$OUT_DIR/gemini-boot.img"
	[ -f "$img" ] || die "missing $img (run 'make bootimg')"
	command -v fastboot >/dev/null || {
		warn "fastboot is not installed."
		cat >&2 <<EOF

Install it with:  sudo pacman -S android-tools

Then put the Gemini into fastboot mode (hold ESC while connecting USB /
powering on; the exact key combination depends on the LK version) and run:

  fastboot devices
  fastboot flash $part $img
  fastboot reboot

If your bootloader does not expose fastboot, use SP Flash Tool in
"Download Only" mode and select only the '$part' partition, or from an
existing Gemian installation run:

  sudo dd if=$(realpath "$img") of=/dev/disk/by-partlabel/$part
  sync

EOF
		exit 1
	}
	log "flashing $part with $img"
	fastboot flash "$part" "$img"
	log "done. Hold ESC while booting to select the recovery partition."
	;;

sd)
	dev="${2:-}"
	[ -b "$dev" ] || die "usage: $0 sd /dev/sdX --yes"
	ASSUME_YES=0
	for a in "$@"; do if [ "$a" = "--yes" ]; then ASSUME_YES=1; fi; done
	img="$OUT_DIR/gemini-sdcard.img"
	[ -f "$img" ] || die "missing $img (run 'make image')"

	name="$(basename "$(readlink -f "$dev")")"
	[ -e "/sys/block/$name/removable" ] || die "$dev is not a removable block device"
	[ "$(cat "/sys/block/$name/removable")" = "1" ] || die "$dev is not removable"
	if mount | grep -q "^$dev"; then
		die "$dev has mounted partitions; unmount them first"
	fi
	confirm "$dev (ALL DATA ON THE CARD WILL BE LOST)"
	log "writing $img to $dev"
	dd if="$img" of="$dev" bs=4M conv=fsync status=progress
	sync
	log "SD card ready. Insert it into the Gemini, flash the boot image to"
	log "the recovery partition and boot with ESC held."
	;;

rootfs)
	dev="${2:-}"
	[ -b "$dev" ] || die "usage: $0 rootfs /dev/mmcblk0p29 --yes"
	ASSUME_YES=0
	for a in "$@"; do if [ "$a" = "--yes" ]; then ASSUME_YES=1; fi; done
	img="$OUT_DIR/gemini-rootfs.img"
	[ -f "$img" ] || die "missing $img (run 'make rootfs')"
	confirm "$dev"
	log "writing rootfs (label $ROOTFS_LABEL) to $dev"
	dd if="$img" of="$dev" bs=4M conv=fsync status=progress
	sync
	log "root filesystem written"
	;;

*)
	usage
	;;
esac
