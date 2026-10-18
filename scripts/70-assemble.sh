#!/usr/bin/env bash
# Assemble the final flashable artifacts and checksums.
source "$(dirname "$0")/lib.sh"
ensure_dirs

BOOT_IMG="$OUT_DIR/gemini-boot.img"
ROOT_IMG="$OUT_DIR/gemini-rootfs.img"
ROOT_TAR="$OUT_DIR/gemini-rootfs.tar.zst"
SD_IMG="$OUT_DIR/gemini-sdcard.img"

[ -f "$BOOT_IMG" ] || die "missing $BOOT_IMG (run 'make bootimg')"
[ -f "$ROOT_IMG" ] || die "missing $ROOT_IMG (run 'make rootfs')"

log "creating bootable SD-card image (MBR + ext4)"
python3 "$PROJECT_ROOT/tools/mksdcard.py" "$ROOT_IMG" "$SD_IMG"

{
	echo "plant-gemini-pda-linux build"
	echo "date      : $(date -u +%Y-%m-%dT%H:%M:%SZ)"
	echo "kernel    : $(cat "$OUT_DIR/kernel-release.txt" 2>/dev/null || echo unknown)"
	echo "revision  : $(cat "$OUT_DIR/kernel-revision.txt" 2>/dev/null || echo unknown)"
	echo "rootfs    : Arch Linux ARM $ROOTFS_ARCH, label $ROOTFS_LABEL"
	echo "boot base : $BOOT_BASE (kernel offset $BOOT_KERNEL_OFFSET)"
	echo
	echo "files:"
	ls -lh "$BOOT_IMG" "$ROOT_IMG" "$ROOT_TAR" "$SD_IMG" 2>/dev/null | sed 's/^/  /'
} > "$OUT_DIR/BUILD-INFO.txt"

log "writing checksums"
( cd "$OUT_DIR" && sha256sum gemini-boot.img gemini-rootfs.img gemini-rootfs.tar.zst \
	gemini-sdcard.img > SHA256SUMS )

log "artifacts in $OUT_DIR:"
ls -lh "$OUT_DIR"/gemini-* "$OUT_DIR/SHA256SUMS"
cat "$OUT_DIR/BUILD-INFO.txt"
