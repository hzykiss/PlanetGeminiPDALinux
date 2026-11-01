#!/usr/bin/env bash
# Repair the NetHunter rootfs after unpacking it.
#
# The Kali NetHunter tarball is a *chroot* rootfs: every file is owned by
# uid/gid 1000 and the setuid bits are stripped.  That breaks sudo ("/usr/bin/sudo
# must be owned by uid 0 and have the setuid bit set"), su, mount, ping, pkexec...
# and it leaves logrotate/plocate/man unable to write their caches.  It is also
# missing files that the package database still lists - notably
# /usr/lib/<triplet>/NetworkManager/<ver>/libnm-device-plugin-wifi.so, without
# which NetworkManager logs "'wifi' plugin not available; creating generic device"
# and wlan0 stays unmanaged (so the panel cannot connect to Wi-Fi at all).
#
# This script runs as root on the unpacked rootfs (no container needed for the
# ownership part):
#   1. chown -h 0:0 everything that is still uid 1000 outside /home
#   2. restore the setuid/setgid bits of the standard Debian helpers
#   3. reinstall the packages whose files are missing/damaged (needs the arm64
#      container + network), which puts the NM device plugins back
#
#   ./scripts/68-fix-kali-rootfs.sh
#   KALI_REINSTALL=0 ./scripts/68-fix-kali-rootfs.sh   # skip step 3
source "$(dirname "$0")/lib.sh"

KALI_DIR="${KALI_DIR:-$PROJECT_ROOT/out-kali}"
KALI_ROOT="${KALI_ROOT:-$KALI_DIR/rootfs}"
ROOT="$(realpath -m "$KALI_ROOT")"
IMAGE="${KALI_BAKE_IMAGE:-kalilinux/kali-rolling}"
REINSTALL="${KALI_REINSTALL:-1}"

[ -d "$ROOT/usr" ] || die "no Kali rootfs at $ROOT"
[ "$(id -u)" -eq 0 ] && SUDO= || SUDO="sudo"

# 1. reinstall the packages the NetHunter strip damages ----------------------
# The tarball drops files that the package database still lists; the most
# visible one is .../NetworkManager/<ver>/libnm-device-plugin-wifi.so, without
# which NetworkManager logs "'wifi' plugin not available; creating generic
# device" and wlan0 stays unmanaged (the panel cannot join a Wi-Fi network).
# A generic `dpkg -V` sweep flags every file because the tarball also strips
# modes, so reinstall a small curated list instead - it is deterministic and
# takes a minute.
PKGS_REINSTALL="${KALI_REINSTALL_PKGS:-network-manager sudo libpam-modules util-linux iputils-ping polkitd pkexec dbus}"
if [ "$REINSTALL" = 1 ] && command -v docker >/dev/null 2>&1; then
	log "reinstalling: $PKGS_REINSTALL"
	docker run --rm --privileged --platform linux/arm64 \
		-e DEBIAN_FRONTEND=noninteractive -e PKGS="$PKGS_REINSTALL" \
		-v "$ROOT:/kali" "$IMAGE" /bin/bash -c '
set -e
mount -t proc proc /kali/proc 2>/dev/null || true
mount --rbind /dev /kali/dev 2>/dev/null || true
cp /etc/resolv.conf /kali/etc/resolv.conf 2>/dev/null || true
trap "umount -R /kali/proc /kali/dev 2>/dev/null || true" EXIT
chroot /kali /bin/bash -c "
	export DEBIAN_FRONTEND=noninteractive LC_ALL=C.UTF-8
	missing=\$(dpkg -V 2>/dev/null | grep -o \"/[^ ]*\" | while read -r f; do
		[ -e \"\$f\" ] || echo \"\$f\"; done | wc -l)
	echo \"missing files reported by dpkg -V: \$missing\"
	has=\"\"
	for p in \$PKGS; do dpkg -s \"\$p\" >/dev/null 2>&1 && has=\"\$has \$p\"; done
	echo \"reinstalling:\$has\"
	apt-get update -qq
	apt-get install --reinstall -y --no-install-recommends \$has
	apt-get clean
	rm -rf /var/lib/apt/lists/* /var/cache/apt/archives/*.deb
"
'
else
	log "skipping the package reinstall (KALI_REINSTALL=$REINSTALL or no docker)"
fi

# 2. ownership ---------------------------------------------------------------
# 2. ownership ---------------------------------------------------------------
n=$($SUDO find "$ROOT" -xdev -uid 1000 -not -path "$ROOT/home/*" 2>/dev/null | wc -l)
log "files owned by uid 1000 outside /home: $n"
if [ "$n" -gt 0 ]; then
	$SUDO find "$ROOT" -xdev -uid 1000 -not -path "$ROOT/home/*" \
		-exec chown -h 0:0 {} + 2>/dev/null || true
	log "remaining: $($SUDO find "$ROOT" -xdev -uid 1000 -not -path "$ROOT/home/*" 2>/dev/null | wc -l)"
fi

# 3. setuid bits -------------------------------------------------------------
SETUID="
usr/bin/sudo usr/bin/su usr/bin/passwd usr/bin/chsh usr/bin/chfn usr/bin/newgrp
usr/bin/gpasswd usr/bin/expiry usr/bin/mount usr/bin/umount usr/bin/ping
usr/bin/pkexec usr/bin/fusermount3 usr/bin/fusermount
usr/lib/polkit-1/polkit-agent-helper-1 usr/sbin/unix_chkpwd
usr/lib/dbus-1.0/dbus-daemon-launch-helper
"
fixed=0
for f in $SETUID; do
	[ -e "$ROOT/$f" ] || continue
	$SUDO chown 0:0 "$ROOT/$f"
	case "$f" in
	*/dbus-daemon-launch-helper) $SUDO chmod 4754 "$ROOT/$f" ;;
	*)                          $SUDO chmod 4755 "$ROOT/$f" ;;
	esac
	fixed=$((fixed + 1))
done
log "setuid bits restored on $fixed helpers"

# the blanket chown above also hit the caches that belong to service users
for spec in "var/cache/man:man:man" "var/log/journal:root:systemd-journal" \
	"var/lib/postgresql:postgres:postgres" "var/spool/cron/crontabs:root:crontab"; do
	dir=${spec%%:*}; rest=${spec#*:}; owner=${rest%%:*}; group=${rest#*:}
	[ -d "$ROOT/$dir" ] || continue
	# resolve inside the rootfs: the build host has none of these users
	uid=$(awk -F: -v u="$owner" '$1==u{print $3}' "$ROOT/etc/passwd" 2>/dev/null | head -1)
	gid=$(awk -F: -v g="$group" '$1==g{print $3}' "$ROOT/etc/group" 2>/dev/null | head -1)
	[ -n "${uid:-}" ] && [ -n "${gid:-}" ] || continue
	$SUDO chown -R "$uid:$gid" "$ROOT/$dir" 2>/dev/null || true
done

log "rootfs repaired: $ROOT"
