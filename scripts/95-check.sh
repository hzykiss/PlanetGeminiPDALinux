#!/usr/bin/env bash
# Sanity checks for the produced images.
source "$(dirname "$0")/lib.sh"

ok=0
bad=0
check() { # name command...
	local name="$1"; shift
	if "$@" >/dev/null 2>&1; then
		printf '  \033[1;32mok\033[0m   %s\n' "$name"
		ok=$((ok + 1))
	else
		printf '  \033[1;31mFAIL\033[0m %s\n' "$name"
		bad=$((bad + 1))
	fi
}

BOOT="$OUT_DIR/gemini-boot.img"
ROOT="$OUT_DIR/gemini-rootfs.img"
DTB="$BOOT_DIR/${KERNEL_DTB_NAME}.dtb"
DTC="$KERNEL_OUT/scripts/dtc/dtc"
[ -x "$DTC" ] || DTC="$(command -v dtc || true)"

echo "boot image"
if [ -f "$BOOT" ]; then
	python3 "$PROJECT_ROOT/tools/unpackbootimg.py" "$BOOT" | sed 's/^/  /'
	check "boot image parses" python3 "$PROJECT_ROOT/tools/unpackbootimg.py" "$BOOT"
else
	echo "  missing (run 'make bootimg')"
	bad=$((bad + 1))
fi

echo "device tree"
if [ -f "$DTB" ] && [ -n "$DTC" ]; then
	check "contains planet,gemini-pda" \
		sh -c "'$DTC' -I dtb -O dts '$DTB' 2>/dev/null | grep -q 'planet,gemini-pda'"
	lines="$( "$DTC" -I dtb -O dts "$DTB" 2>/dev/null | wc -l )"
	check "device tree is populated ($lines lines)" test "$lines" -gt 500
else
	echo "  missing $DTB or dtc"
	bad=$((bad + 1))
fi

echo "initramfs"
if [ -f "$BOOT_DIR/initramfs.cpio.gz" ]; then
	check "has /init" \
		sh -c "zcat '$BOOT_DIR/initramfs.cpio.gz' | cpio -t 2>/dev/null | grep -qx 'init'"
	check "has busybox" \
		sh -c "zcat '$BOOT_DIR/initramfs.cpio.gz' | cpio -t 2>/dev/null | grep -qx 'bin/busybox'"
else
	echo "  missing (run 'make initramfs')"
	bad=$((bad + 1))
fi

echo "root filesystem"
if [ -f "$ROOT" ]; then
	check "ext4 filesystem clean" e2fsck -fn "$ROOT"
	check "label is $ROOTFS_LABEL" \
		sh -c "[ \"\$(blkid -s LABEL -o value '$ROOT')\" = '$ROOTFS_LABEL' ]"
	check "contains /etc/os-release" debugfs -R 'stat /etc/os-release' "$ROOT"
else
	echo "  missing (run 'make rootfs')"
	bad=$((bad + 1))
fi

echo
echo "passed: $ok, failed: $bad"
[ "$bad" -eq 0 ]
