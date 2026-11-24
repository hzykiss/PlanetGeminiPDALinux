#!/usr/bin/env bash
# Build the mainline kernel, device trees and in-tree modules.
source "$(dirname "$0")/lib.sh"
ensure_dirs
require_kernel_source
install_bc_if_needed

log "building kernel ($(kernel_version)) with LLVM=1, -j$JOBS"
# KALLSYMS_EXTRA_PASS: the link occasionally reports "Inconsistent kallsyms
# data" (seen once the touch drivers were added); the documented extra pass
# makes kallsyms converge.
# LOCALVERSION= 为空是故意的：版本名（-gemini[-g<sha>][-rel]）来自
# CONFIG_LOCALVERSION（见 20-prepare）；留着未定义会让 setlocalversion 再追加
# 一个 "+"（源码树有改动时）。
make -C "$LINUX_DIR" O="$PWD/$KERNEL_OUT" ARCH=arm64 LLVM=1 -j"$JOBS" \
	LOCALVERSION= KALLSYMS_EXTRA_PASS=1 Image.gz modules dtbs

KVER="$(kernel_version)"
log "kernel release: $KVER"

install -m 644 "$KERNEL_OUT/arch/arm64/boot/Image.gz" "$BOOT_DIR/Image.gz"
install -m 644 "$KERNEL_OUT/arch/arm64/boot/dts/mediatek/${KERNEL_DTB_NAME}.dtb" "$BOOT_DIR/"
install -m 644 "$KERNEL_OUT/System.map" "$BOOT_DIR/System.map" 2>/dev/null || true
install -m 644 "$KERNEL_OUT/.config" "$BOOT_DIR/kernel.config"

# Verify the DTB really contains the Gemini machine compatible.
DTC="$KERNEL_OUT/scripts/dtc/dtc"
[ -x "$DTC" ] || DTC="$(command -v dtc || true)"
if [ -n "$DTC" ]; then
	"$DTC" -I dtb -O dts "$BOOT_DIR/${KERNEL_DTB_NAME}.dtb" \
		>"$OUT_DIR/gemini-decompiled.dts" 2>/dev/null || true
	if grep -q 'planet,gemini-pda' "$OUT_DIR/gemini-decompiled.dts"; then
		log "device tree check: OK"
	else
		warn "device tree does not contain the planet,gemini-pda compatible"
	fi
else
	warn "no dtc available, skipping device tree check"
fi

log "installing kernel modules into $MODULES_DIR"
rm -rf "$MODULES_DIR"
mkdir -p "$MODULES_DIR"
make -C "$LINUX_DIR" O="$PWD/$KERNEL_OUT" ARCH=arm64 LLVM=1 \
	INSTALL_MOD_PATH="$PWD/$MODULES_DIR" INSTALL_MOD_STRIP=1 \
	modules_install >/dev/null

printf '%s\n' "$KVER" > "${KERNEL_RELEASE_FILE:-$OUT_DIR/kernel-release.txt}"
log "kernel build artifacts:"
ls -lh "$BOOT_DIR/Image.gz" "$BOOT_DIR/${KERNEL_DTB_NAME}.dtb"
