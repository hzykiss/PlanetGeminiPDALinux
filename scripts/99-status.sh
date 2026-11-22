#!/usr/bin/env bash
# Print a summary of the build environment and produced artifacts.
source "$(dirname "$0")/lib.sh"

echo "plant-gemini-pda-linux"
echo "======================"
echo "date            : $(date -u +%Y-%m-%dT%H:%M:%SZ)"
echo "host            : $(uname -srm)"
echo "host clang      : $(clang --version 2>/dev/null | head -1 || echo missing)"
echo "jobs            : $JOBS"
echo

echo "kernel source"
if [ -d "$LINUX_DIR/.git" ]; then
	echo "  path          : $LINUX_DIR"
	echo "  revision      : $(git -C "$LINUX_DIR" rev-parse HEAD)"
	echo "  version       : $(make -s -C "$LINUX_DIR" kernelversion 2>/dev/null || echo unknown)"
else
	echo "  not cloned (run 'make sources')"
fi
echo "  config        : $KERNEL_OUT/.config $([ -f "$KERNEL_OUT/.config" ] && echo '(present)' || echo '(missing)')"
if [ -f "$KERNEL_OUT/.config" ]; then
	for opt in CONFIG_MMC_MTK CONFIG_MTK_PMIC_WRAP CONFIG_PINCTRL_MT6797 \
		   CONFIG_SERIAL_8250_MT6577 CONFIG_FB_SIMPLE CONFIG_CMDLINE; do
		printf '  %-28s %s\n' "$opt" "$(grep -m1 -E "^$opt=" "$KERNEL_OUT/.config" | cut -d= -f2- || true)"
	done
fi
echo

echo "artifacts"
for f in gemini-boot.img gemini-rootfs.img gemini-rootfs.tar.zst gemini-sdcard.img SHA256SUMS BUILD-INFO.txt; do
	if [ -f "$OUT_DIR/$f" ]; then
		printf '  %-24s %8s  %s\n' "$f" "$(du -h "$OUT_DIR/$f" | cut -f1)" "$(stat -c %y "$OUT_DIR/$f" | cut -d. -f1)"
	else
		printf '  %-24s %s\n' "$f" "(not built)"
	fi
done
if [ -f "$OUT_DIR/gemini-rootfs.img" ] && command -v blkid >/dev/null 2>&1; then
	echo
	echo "rootfs label    : $(blkid -s LABEL -o value "$OUT_DIR/gemini-rootfs.img" 2>/dev/null || echo unknown)"
fi
echo
echo "vendor blobs（厂商私有件，不入库；缺失 → 对应功能退化）"
_vb="${VENDOR_BLOBS:-}"
[ -n "$_vb" ] || { [ -d "$PROJECT_ROOT/vendor-blobs" ] && _vb="$PROJECT_ROOT/vendor-blobs"; }
_vb_fm="$_vb/fm";   [ -f "$_vb_fm/mt6631_fm_v1_patch.bin" ] || _vb_fm="$HOME/gemini-fm"
_vb_gnss="$_vb/gnss"; [ -f "$_vb_gnss/dsp-image.bin" ] || _vb_gnss="$HOME/gemini-gnss"
_vb_spm="$_vb/spm"; [ -f "$_vb_spm/pcm_suspend.bin" ] || _vb_spm="$HOME/gemini-spm"
vb_line() {
	if [ -f "$2" ]; then
		printf '  %-22s %-8s %s\n' "$1" "$(du -h "$2" | cut -f1)" "$2"
	else
		printf '  %-22s %-8s %s\n' "$1" MISSING "$2"
	fi
}
vb_line fm-patch      "$_vb_fm/mt6631_fm_v1_patch.bin"
vb_line fm-coeff      "$_vb_fm/mt6631_fm_v1_coeff.bin"
vb_line gnss-dsp-image "$_vb_gnss/dsp-image.bin"
vb_line spm-suspend   "$_vb_spm/pcm_suspend.bin"
vb_line spm-sodi      "$_vb_spm/pcm_sodi.bin"
vb_line spm-deepidle  "$_vb_spm/pcm_deepidle.bin"
echo "  （清单与 sha256 见 vendor-blobs/README.md）"
echo

echo "read docs/KERNEL-STATUS.md before expecting a working display/keyboard."
