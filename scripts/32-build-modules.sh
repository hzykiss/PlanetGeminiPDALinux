#!/usr/bin/env bash
# Build and install the out-of-tree gemini_simplefb module.
source "$(dirname "$0")/lib.sh"
ensure_dirs
require_kernel_source

SRC="$PROJECT_ROOT/src/gemini-simplefb"
KVER="$(kernel_version)"

log "building gemini_simplefb.ko for $KVER"
make -C "$LINUX_DIR" O="$PWD/$KERNEL_OUT" ARCH=arm64 LLVM=1 \
	M="$SRC" modules

KO="$SRC/gemini_simplefb.ko"
[ -f "$KO" ] || die "gemini_simplefb.ko was not produced"

DEST="$MODULES_DIR/lib/modules/$KVER/extra"
mkdir -p "$DEST"
install -m 644 "$KO" "$DEST/gemini_simplefb.ko"

# Regenerate modules.dep so modprobe/insmod users have complete metadata.
if command -v depmod >/dev/null 2>&1; then
	depmod -b "$MODULES_DIR" "$KVER" 2>/dev/null || true
fi

log "installed $DEST/gemini_simplefb.ko"
