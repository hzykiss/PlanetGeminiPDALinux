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
	# 版本名默认不带提交号（KERNEL_LOCALVERSION_SHA=1 才带），所以单独把构建用的
	# 提交号与内核版本串并排列出来，便于事后追溯。
	printf '  %-28s %s\n' "CONFIG_LOCALVERSION" \
		"$(grep -m1 -E '^CONFIG_LOCALVERSION=' "$KERNEL_OUT/.config" | cut -d= -f2- || true)"
	[ -f "$OUT_DIR/kernel-release.txt" ] && \
		printf '  %-28s %s\n' "built release" "$(cat "$OUT_DIR/kernel-release.txt")"
	[ -f "$OUT_DIR/kernel-source-sha.txt" ] && \
		printf '  %-28s %s\n' "built from commit" "$(cat "$OUT_DIR/kernel-source-sha.txt")"
	for opt in CONFIG_MMC_MTK CONFIG_MTK_PMIC_WRAP CONFIG_PINCTRL_MT6797 \
		   CONFIG_SERIAL_8250_MT6577 CONFIG_FB_SIMPLE CONFIG_CMDLINE; do
		printf '  %-28s %s\n' "$opt" "$(grep -m1 -E "^$opt=" "$KERNEL_OUT/.config" | cut -d= -f2- || true)"
	done
fi
echo "gemini build"
# 内核版本名默认不含提交号，所以这里把「版本串 / 构建用的提交号 / 模块目录」并排列出来。
# 默认 env 指向 out/，而 Gemini 产物在 out-gemini/，两个都看。
_seen=""
for _d in "$OUT_DIR" out-gemini; do
	[ -f "$_d/kernel-release.txt" ] || continue
	[ "$_d" = "$_seen" ] && continue
	_seen="$_d"
	printf '  %-20s %s\n' "dir" "$_d"
	printf '  %-20s %s\n' "kernel release" "$(cat "$_d/kernel-release.txt")"
	[ -f "$_d/kernel-source-sha.txt" ] && \
		printf '  %-20s %s\n' "source commit" "$(cat "$_d/kernel-source-sha.txt")"
	[ -s "$_d/kernel-version-release.txt" ] && \
		printf '  %-20s %s\n' "release kernel" "$(cat "$_d/kernel-version-release.txt")"
	[ -d "$_d/modules/lib/modules" ] && \
		printf '  %-20s %s\n' "modules" "$(ls "$_d/modules/lib/modules" | tr '\n' ' ')"
done
echo

echo "artifacts"
# 产物实际落在 out-gemini/（或 -e OUT_DIR 指定的目录），先找一个真正有产物的目录。
_adir="$_seen"
for _d in "$_seen" "$OUT_DIR" out-gemini; do
	[ -n "$_d" ] || continue
	[ -f "$_d/gemini-boot.img" ] && { _adir="$_d"; break; }
done
[ -n "$_adir" ] || _adir="$OUT_DIR"
for f in gemini-boot.img gemini-rootfs.img gemini-rootfs.tar.zst gemini-sdcard.img SHA256SUMS BUILD-INFO.txt; do
	if [ -f "$_adir/$f" ]; then
		printf '  %-24s %8s  %s\n' "$f" "$(du -h "$_adir/$f" | cut -f1)" "$(stat -c %y "$_adir/$f" | cut -d. -f1)"
	else
		printf '  %-24s %s\n' "$f" "(not built)"
	fi
done
if [ -f "$_adir/gemini-rootfs.img" ] && command -v blkid >/dev/null 2>&1; then
	echo
	echo "rootfs label    : $(blkid -s LABEL -o value "$_adir/gemini-rootfs.img" 2>/dev/null || echo unknown)"
fi
echo
echo "vendor blobs（厂商私有件，随仓库维护；缺失 → 对应功能退化）"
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
