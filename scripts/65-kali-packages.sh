#!/usr/bin/env bash
# Install the Kali desktop packages *inside* the rootfs at build time.
#
# The NetHunter rootfs is a chroot rootfs: it has XFCE and PipeWire but no
# compositor (labwc), no Wayland tools (wlr-randr, grim, xwayland) and no
# alsa-utils.  Without those a freshly flashed image boots to a console with no
# desktop and PipeWire only offers "Dummy Output".
#
# They cannot be installed with the host's package manager (x86), but docker +
# qemu-user binfmt can run an arm64 Kali container, chroot into the rootfs and
# let its own apt do the work - so the image is complete out of the box and no
# first-boot network is needed.
#
#   ./scripts/65-kali-packages.sh            # install into out-kali/rootfs
#   KALI_PKGS="labwc alsa-utils" ./scripts/65-kali-packages.sh   # override
#
# If docker/qemu is unavailable the script leaves the rootfs untouched and the
# image falls back to gemini-kali-desktop-setup (first boot with network).
source "$(dirname "$0")/lib.sh"

KALI_DIR="${KALI_DIR:-$PROJECT_ROOT/out-kali}"
KALI_ROOT="${KALI_ROOT:-$KALI_DIR/rootfs}"
IMAGE="${KALI_BAKE_IMAGE:-kalilinux/kali-rolling}"
PKGS="${KALI_PKGS:-labwc wlr-randr grim alsa-utils xwayland libdbus-glib-1-2 xinput}"
MARKER="$KALI_ROOT/var/lib/gemini/kali-desktop.done"

[ -x "$KALI_ROOT/usr/bin/apt-get" ] || die "no Kali rootfs at $KALI_ROOT"

# The marker records *which* packages were baked, so adding one to the list
# above re-runs the install automatically (KALI_BAKE_FORCE=1 forces it anyway).
if [ -f "$MARKER" ] && [ "$(cat "$MARKER" 2>/dev/null)" = "$PKGS" ] &&
	[ "${KALI_BAKE_FORCE:-0}" != 1 ]; then
	log "desktop packages already baked in ($PKGS); nothing to do"
	exit 0
fi
command -v docker >/dev/null 2>&1 || die "docker is required to install packages at build time"

log "installing into $KALI_ROOT: $PKGS (arm64 container, this takes a while)"

docker run --rm --privileged --platform linux/arm64 \
	-e PKGS="$PKGS" \
	-v "$KALI_ROOT:/kali" \
	"$IMAGE" /bin/bash -c '
set -e
mount -t proc proc /kali/proc
mount --rbind /dev /kali/dev
mount --rbind /sys /kali/sys
cp /etc/resolv.conf /kali/etc/resolv.conf
trap "umount -R /kali/proc /kali/dev /kali/sys 2>/dev/null || true" EXIT
# shellcheck disable=SC2086
chroot /kali /bin/bash -c "
	export DEBIAN_FRONTEND=noninteractive LC_ALL=C.UTF-8
	apt-get update -qq
	apt-get install -y --no-install-recommends $PKGS
	apt-get clean
	rm -rf /var/lib/apt/lists/* /var/cache/apt/archives/*.deb
	ldconfig 2>/dev/null || true
"
'

# the packages are in, so the first-boot installer has nothing to do; the file
# also records the package list so a changed list re-runs this script
if [ "$(id -u)" -eq 0 ]; then
	mkdir -p "$(dirname "$MARKER")"
	printf '%s\n' "$PKGS" >"$MARKER"
else
	sudo sh -c "mkdir -p '$(dirname "$MARKER")' && printf '%s\n' '$PKGS' >'$MARKER'"
fi

log "done: $(du -sh "$KALI_ROOT" 2>/dev/null | cut -f1) rootfs"
