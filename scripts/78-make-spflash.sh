#!/usr/bin/env bash
# Build a ready-to-flash SP Flash Tool ZIP with a 3 GiB rootfs image.
#
# The 6 GiB rootfs image is shrunk to 3 GiB first: it still contains the
# same system (~1.1 GiB used) and can be grown to the full linux partition
# with resize2fs after the first boot.  This keeps the ZIP and the USB
# flashing time reasonable.
source "$(dirname "$0")/lib.sh"
ensure_dirs

BOOT="$OUT_DIR/gemini-boot.img"
ROOTFS="$OUT_DIR/gemini-rootfs.img"
SMALL="$OUT_DIR/gemini-rootfs-3g.img"
SCATTER="$PROJECT_ROOT/patches/scatter/MT6797_Android_scatter_gemian_30_25_base.txt"
README="$PROJECT_ROOT/docs/SPFLASH-ZIP-README.txt"
PKG="$OUT_DIR/spflash-package"
ZIP="$OUT_DIR/gemini-archlinux-spflash.zip"

[ -f "$BOOT" ]   || die "missing $BOOT (run 'make bootimg')"
[ -f "$ROOTFS" ] || die "missing $ROOTFS (run 'make rootfs')"
[ -f "$SCATTER" ] || die "missing base scatter: $SCATTER"

log "preparing 3 GiB rootfs image"
cp --sparse=always "$ROOTFS" "$SMALL"
e2fsck -f -y "$SMALL" >/dev/null 2>&1 || true
resize2fs "$SMALL" 3G >/dev/null
truncate -s 3G "$SMALL"
e2fsck -f -y "$SMALL" >/dev/null 2>&1 || true

log "building SP Flash Tool package"
python3 "$PROJECT_ROOT/tools/make-spflash-package.py" \
	--scatter "$SCATTER" \
	--boot "$BOOT" \
	--rootfs "$SMALL" \
	--readme "$README" \
	--outdir "$PKG" \
	--zip "$ZIP"

log "package contents:"
unzip -l "$ZIP"
log "ready: $ZIP"
