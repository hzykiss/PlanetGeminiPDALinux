#!/usr/bin/env bash
# Package Image.gz + padded DTB + initramfs into a Gemini LK boot image.
source "$(dirname "$0")/lib.sh"
ensure_dirs
KVER="$(kernel_version)"

IMG="$BOOT_DIR/Image.gz"
DTB="$BOOT_DIR/${KERNEL_DTB_NAME}.dtb"
INITRD="$BOOT_DIR/initramfs.cpio.gz"
[ -f "$IMG" ]    || die "missing $IMG (run 'make kernel')"
[ -f "$DTB" ]    || die "missing $DTB (run 'make kernel')"
[ -f "$INITRD" ] || die "missing $INITRD (run 'make initramfs')"

DTC="$KERNEL_OUT/scripts/dtc/dtc"
[ -x "$DTC" ] || DTC="$(command -v dtc || true)"
[ -n "$DTC" ] || die "no dtc available"

log "padding device tree to leave room for LK's own properties"
PADDED="$BOOT_DIR/${KERNEL_DTB_NAME}.padded.dtb"
"$DTC" -I dtb -O dtb -p "$DTB_PAD_BYTES" -o "$PADDED" "$DTB"

log "appending DTB to the kernel image (arm64 has no appended-DTB support)"
cat "$IMG" "$PADDED" > "$BOOT_DIR/Image.gz-dtb"

log "creating Android boot image (Gemini LK layout)"
BOOT_IMG="${BOOT_IMG_NAME:-gemini-boot.img}"
python3 "$PROJECT_ROOT/tools/mkbootimg.py" \
	--kernel "$BOOT_DIR/Image.gz-dtb" \
	--ramdisk "$INITRD" \
	--base "$BOOT_BASE" \
	--kernel_offset "$BOOT_KERNEL_OFFSET" \
	--ramdisk_offset "$BOOT_RAMDISK_OFFSET" \
	--second_offset "$BOOT_SECOND_OFFSET" \
	--tags_offset "$BOOT_TAGS_OFFSET" \
	--pagesize "$BOOT_PAGESIZE" \
	--cmdline "$BOOT_CMDLINE" \
	--board "gemini" \
	--id \
	-o "$OUT_DIR/$BOOT_IMG"

cp -f "$OUT_DIR/$BOOT_IMG" "$BOOT_DIR/$BOOT_IMG"

log "verifying boot image"
python3 "$PROJECT_ROOT/tools/unpackbootimg.py" "$OUT_DIR/$BOOT_IMG"

size=$(stat -c %s "$OUT_DIR/$BOOT_IMG")
log "$BOOT_IMG: $((size / 1024 / 1024)) MiB ($size bytes)"
if [ "$size" -gt $((16 * 1024 * 1024)) ]; then
	warn "image is larger than 16 MiB - the Gemini boot/recovery partitions may be too small"
	warn "reduce the initramfs or built-in drivers before flashing to 'boot'/'recovery'"
fi
