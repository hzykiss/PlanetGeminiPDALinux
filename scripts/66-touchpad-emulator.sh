#!/usr/bin/env bash
# Build CalcProgrammer1/TouchpadEmulator for arm64 and install it into the Kali
# rootfs.
#
# The Gemini's touchscreen can either behave like a touchscreen (absolute: touch
# where the pointer should go) or like a laptop touchpad (relative: drag to move
# the pointer, tap to click, two fingers to scroll).  gemini-config's "touchpad"
# switch picks the mode; the portable implementation of the relative mode is
# upstream's TouchpadEmulator, which grabs the panel with EVIOCGRAB and emits a
# virtual mouse through /dev/uinput (needs CONFIG_INPUT_UINPUT, which the kernel
# fragment enables).
#
# Building happens in an arm64 Kali container (docker + qemu-user binfmt), so the
# binary matches the rootfs' libc and pulls libdbus-glib at build time.
#
#   ./scripts/66-touchpad-emulator.sh
#   TOUCHPAD_EMULATOR_COMMIT=<sha> ./scripts/66-touchpad-emulator.sh
source "$(dirname "$0")/lib.sh"

KALI_DIR="${KALI_DIR:-$PROJECT_ROOT/out-kali}"
KALI_ROOT="${KALI_ROOT:-$KALI_DIR/rootfs}"
SRC="${TOUCHPAD_EMULATOR_SRC:-$CACHE_DIR/TouchpadEmulator}"
REPO="${TOUCHPAD_EMULATOR_REPO:-https://github.com/CalcProgrammer1/TouchpadEmulator}"
# pinned: the touch handling below was reviewed at this revision
COMMIT="${TOUCHPAD_EMULATOR_COMMIT:-aa6a4871658177880dcb7f140d15563546c1a2d6}"
IMAGE="${KALI_BAKE_IMAGE:-kalilinux/kali-rolling}"

# docker wants absolute bind-mount sources
SRC="$(realpath -m "$SRC")"
KALI_ROOT="$(realpath -m "$KALI_ROOT")"

[ -d "$KALI_ROOT/usr" ] || die "no Kali rootfs at $KALI_ROOT"
command -v docker >/dev/null 2>&1 || die "docker is required"

if [ ! -d "$SRC/.git" ]; then
	log "cloning $REPO"
	mkdir -p "$(dirname "$SRC")"
	git clone -q "$REPO" "$SRC" || die "clone failed"
fi
git -C "$SRC" fetch -q origin || die "fetch failed"
git -C "$SRC" checkout -q "$COMMIT" 2>/dev/null || die "cannot check out $COMMIT"
log "source: $SRC @ $(git -C "$SRC" rev-parse --short HEAD)"

log "building the arm64 binary in a Kali container (about a minute)"
docker run --rm --privileged --platform linux/arm64 \
	-e DEBIAN_FRONTEND=noninteractive \
	-v "$SRC:/src" -v "$KALI_ROOT:/kali" "$IMAGE" /bin/bash -c '
set -e
# the container is thrown away each time, so the toolchain usually has to be
# installed; keep it quiet and non-interactive (debconf in a tty-less container
# otherwise falls back and some postinst can fail)
if ! command -v gcc >/dev/null 2>&1; then
	apt-get update -qq
	apt-get install -y --no-install-recommends -o Dpkg::Options::=--force-confdef \
		-o Dpkg::Options::=--force-confold build-essential pkg-config libdbus-glib-1-dev >/dev/null
fi
cd /src
make >/dev/null
install -Dm755 TouchpadEmulator /kali/usr/bin/TouchpadEmulator
install -Dm755 LaunchTouchpadEmulator.sh /kali/usr/bin/LaunchTouchpadEmulator.sh
# uinput must exist before TouchpadEmulator starts
install -Dm644 uinput.conf /kali/etc/modules-load.d/uinput.conf
install -Dm644 10-uinput.rules /kali/etc/udev/rules.d/10-uinput.rules
'
log "installed /usr/bin/TouchpadEmulator ($(du -h "$SRC/TouchpadEmulator" | cut -f1))"
