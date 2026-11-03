#!/usr/bin/env bash
# Build a Gemini LK (the MediaTek "little kernel" bootloader) with the boot menu.
#
#   ./scripts/90-build-gemini-lk.sh              # build -> out-gemini/lk.bin
#   ./scripts/90-build-gemini-lk.sh --vanilla    # vendor behaviour, no menu
#   ./scripts/90-build-gemini-lk.sh --flash      # build, then flash the lk partition
#
# Where this comes from: https://github.com/dguidipc/gemini-lk is a dump of the
# vendor LK for the Gemini (branches Gemini_x25 / Gemini_x27 / Gemini_WIFI).  It
# is missing two things needed for a standalone build, both handled here:
#   * lk/dev/logo/ is 609 MB of vendor BMPs and is not needed, so the clone is
#     sparse and a stub rules.mk replaces the vendor one (we never flash logo);
#   * scripts/dct/DrvGen.py is Python 2 and generates the cust_*.h headers from
#     target/aeon6797_6m_n/dct/dct/codegen.dws, so it runs in a python:2.7
#     container.
#
# The resulting image is a complete MTK LK image (0x88168858 header + payload)
# and must fit the 512 KiB `lk` partition; anything larger is rejected here.
#
# Flashing updates the boot chain, i.e. a bad image means the device does not
# boot.  It is recoverable: `lk`/`lk2` were backed up with
#   ssh root@<ip> 'dd if=/dev/mmcblk0p20 bs=64k' > lk-p20.orig   (and p21)
# and the preloader still enumerates for ~2 s on every power-on, so
#   ./scripts/81-spft-flash.sh -p lk lk-p20.orig --reboot <ip>
# puts the vendor bootloader back.
source "$(dirname "$0")/lib.sh"

LK_REPO="${LK_REPO:-https://github.com/dguidipc/gemini-lk}"
LK_REF="${LK_REF:-Gemini_x27}"          # Gemini_x27 / Gemini_WIFI differ only in DCT SIM EITs
LK_DIR="${LK_DIR:-$PROJECT_ROOT/out-gemini/lk-src}"
LK_OUT="${LK_OUT:-}"
TOOLCHAIN_PREFIX="${TOOLCHAIN_PREFIX:-arm-none-eabi-}"
PART_SIZE=524288
PATCH_DIR="$PROJECT_ROOT/patches/lk"
DO_FLASH=0
VANILLA=0
BEACON=0
REBOOT_HOST=""

for arg in "$@"; do
	case "$arg" in
	--flash) DO_FLASH=1 ;;
	--vanilla) VANILLA=1 ;;
	--beacon) BEACON=1 ;;
	-h|--help) sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
	-*) die "unknown option $arg" ;;
	*) REBOOT_HOST="$arg" ;;
	esac
done

# a vanilla build keeps a distinct name so it cannot be flashed by accident
[ -n "$LK_OUT" ] || {
	if [ "$VANILLA" = 1 ]; then LK_OUT="$PROJECT_ROOT/out-gemini/lk-vanilla.bin"
	elif [ "$BEACON" = 1 ]; then LK_OUT="$PROJECT_ROOT/out-gemini/lk-beacon.bin"
	else LK_OUT="$PROJECT_ROOT/out-gemini/lk.bin"; fi
}

command -v "${TOOLCHAIN_PREFIX}gcc" >/dev/null ||
	die "${TOOLCHAIN_PREFIX}gcc not found (pacman -S arm-none-eabi-gcc arm-none-eabi-binutils)"
command -v docker >/dev/null || die "docker is needed to run the Python 2 DrvGen"

log "fetching $LK_REPO ($LK_REF) into $LK_DIR"
if [ -d "$LK_DIR/.git" ]; then
	git -C "$LK_DIR" fetch -q --filter=blob:none --depth=1 origin "$LK_REF" ||
		die "could not fetch $LK_REF"
	# -f: drop local modifications so the patch loop always starts from upstream
	git -C "$LK_DIR" checkout -q -f FETCH_HEAD || die "could not check out $LK_REF"
	# and drop files a previous patch run created (gemini_menu.c, gemini_kbd.*)
	git -C "$LK_DIR" clean -qfd lk || die "could not clean $LK_DIR/lk"
else
	mkdir -p "$(dirname "$LK_DIR")"
	git clone -q --filter=blob:none --no-checkout --depth=1 --branch "$LK_REF" \
		"$LK_REPO" "$LK_DIR" || die "clone failed"
	# 609 MB of vendor boot logos we never use
	git -C "$LK_DIR" sparse-checkout init --no-cone
	git -C "$LK_DIR" sparse-checkout set '/*' '!/lk/dev/logo'
	git -C "$LK_DIR" checkout -q || die "checkout failed"
fi

# The vendor logo rules build logo.bin from those BMPs; we only need the
# dependency to exist so the rest of the build runs.
mkdir -p "$LK_DIR/lk/dev/logo"
cat > "$LK_DIR/lk/dev/logo/rules.mk" <<'EOF'
LOCAL_DIR := $(GET_LOCAL_DIR)
LOGO_IMAGE := $(BUILDDIR)/logo.bin

$(LOGO_IMAGE):
	@$(MKDIR)
	@printf 'gemini-lk' > $@

all:: $(LOGO_IMAGE)
EOF

# DrvGen.py (generates cust_kpd.h, cust_gpio_boot.h, ... from codegen.dws) is
# Python 2; run it in a container so the host only needs python3.
cat > "$LK_DIR/lk/scripts/dct/py2.sh" <<EOF
#!/bin/sh
exec docker run --rm -u "\$(id -u):\$(id -g)" -w "\$PWD" \\
	-v "$LK_DIR:$LK_DIR" python:2.7-slim python "\$@"
EOF
chmod +x "$LK_DIR/lk/scripts/dct/py2.sh"

log "applying patches from $PATCH_DIR"
for p in "$PATCH_DIR"/*.patch; do
	[ -f "$p" ] || continue
	name=$(basename "$p")
	if [ "$VANILLA" = 1 ]; then
		case "$name" in
		*boot-menu*) log "  $name (skipped: --vanilla)"; continue ;;
		esac
	fi
	{		if patch -d "$LK_DIR" -p1 -N --forward --batch -s --dry-run -i "$p" 2>/dev/null; then
			patch -d "$LK_DIR" -p1 -N --forward --batch -s -i "$p" ||
				die "$name failed to apply"
			log "  $name"
	elif patch -d "$LK_DIR" -p1 -R --dry-run -s -i "$p" 2>/dev/null; then
		log "  $name (already applied)"
	else
		die "$name does not apply to $LK_REF - upstream changed?"
	fi
	}
done

# --beacon: compile the stage markers in (project.mk is a scratch clone file)
proj="$LK_DIR/lk/project/aeon6797_6m_n.mk"
if ! grep -q GEMINI_LK_BEACON "$proj"; then
	cat >> "$proj" <<'EOF'

# added by scripts/90-build-gemini-lk.sh --beacon
ifeq ($(GEMINI_LK_BEACON),1)
DEFINES += GEMINI_LK_BEACON
endif
EOF
fi

log "building with ${TOOLCHAIN_PREFIX}gcc"
make -C "$LK_DIR/lk" aeon6797_6m_n -j"$(nproc)" \
	TOOLCHAIN_PREFIX="$TOOLCHAIN_PREFIX" \
	python="$LK_DIR/lk/scripts/dct/py2.sh" \
	GEMINI_LK_BEACON="$BEACON" >"$LK_DIR/build.log" 2>&1 ||
	{ tail -30 "$LK_DIR/build.log"; die "LK build failed (full log: $LK_DIR/build.log)"; }

built="$LK_DIR/lk/build-aeon6797_6m_n/lk.bin"
[ -f "$built" ] || die "no lk.bin produced"
size=$(stat -c %s "$built")
[ "$size" -le "$PART_SIZE" ] || die "lk.bin is $size bytes, the lk partition is $PART_SIZE"
install -Dm644 "$built" "$LK_OUT"
log "wrote $LK_OUT ($size bytes, $((PART_SIZE - size)) bytes free in the lk partition)"

if [ "$DO_FLASH" = 1 ]; then
	./scripts/81-spft-flash.sh -p lk "$LK_OUT" --reboot ${REBOOT_HOST:-}
else
	echo
	echo "not flashed.  To flash (writes the bootloader - recoverable, see the header):"
	echo "  ./scripts/81-spft-flash.sh -p lk $LK_OUT --reboot ${REBOOT_HOST:-<device-ip>}"
fi
