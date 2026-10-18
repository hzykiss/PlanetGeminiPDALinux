#!/usr/bin/env bash
# Apply the Gemini device tree and kernel patches, then generate .config.
source "$(dirname "$0")/lib.sh"
ensure_dirs
require_kernel_source
install_bc_if_needed

DTS_SRC="patches/dts/${KERNEL_DTB_NAME}.dts"
DTS_DST="$PROJECT_ROOT/$LINUX_DIR/arch/arm64/boot/dts/mediatek/${KERNEL_DTB_NAME}.dts"
PATCH_DIR="patches/kernel"
SERIES=(
	"0001-clk-mediatek-mt6797-infracfg-reset.patch"
)

cd "$LINUX_DIR"
log "applying Gemini kernel patches to mainline"
for p in "${SERIES[@]}"; do
	patch="$PROJECT_ROOT/$PATCH_DIR/$p"
	[ -f "$patch" ] || die "missing patch: $patch"
	if git apply --reverse --check "$patch" >/dev/null 2>&1; then
		log "  already applied: $p"
	elif git apply --check "$patch"; then
		git apply "$patch"
		log "  applied: $p"
	else
		die "patch does not apply cleanly: $p (rebase it onto $KERNEL_REF)"
	fi
done

log "installing Gemini device tree"
install -m 644 "$PROJECT_ROOT/$DTS_SRC" "$DTS_DST"
if ! grep -q "${KERNEL_DTB_NAME}.dtb" arch/arm64/boot/dts/mediatek/Makefile; then
	printf 'dtb-$(CONFIG_ARCH_MEDIATEK) += %s.dtb\n' "$KERNEL_DTB_NAME" \
		>> arch/arm64/boot/dts/mediatek/Makefile
fi
cd "$PROJECT_ROOT"

log "generating kernel configuration"
mkdir -p "$KERNEL_OUT"
make -s -C "$LINUX_DIR" ARCH=arm64 LLVM=1 O="$PWD/$KERNEL_OUT" defconfig </dev/null
"$LINUX_DIR/scripts/kconfig/merge_config.sh" -m -O "$PWD/$KERNEL_OUT" \
	"$PWD/$KERNEL_OUT/.config" "$PROJECT_ROOT/$KERNEL_CONFIG_FRAGMENT" >/dev/null
make -s -C "$LINUX_DIR" ARCH=arm64 LLVM=1 O="$PWD/$KERNEL_OUT" olddefconfig </dev/null

# Sanity checks: these options are required for the image to be useful.
f="$KERNEL_OUT/.config"
for opt in CONFIG_ARCH_MEDIATEK=y CONFIG_MMC_MTK=y CONFIG_MTK_PMIC_WRAP=y \
	   CONFIG_PINCTRL_MT6797=y CONFIG_SERIAL_8250_MT6577=y CONFIG_FB_SIMPLE=y; do
	if ! grep -qx "$opt" "$f"; then
		warn "expected $opt in $f (check the Kconfig symbol name on this kernel)"
	fi
done

log "kernel configuration ready: $f"
