#!/usr/bin/env bash
# Build the U-Boot boot-menu payload for the Gemini PDA.
#
# U-Boot is chainloaded by Planet's stock LK as an Android boot image in the
# "boot" partition (p22). The tree is used as-is from the upstream fork
# (miromraz/u-boot, branch gemini-disp-quiesce, pinned by commit): no board
# file, defconfig or source overlay is applied here. Gemini support — control
# DT, boot menu, fastboot, boot_android, display quiesce, eMMC cache flush and
# the RTC fastboot request — all comes from that fork.
#
# The only source change is patches/uboot/*.patch: minimal fixes for defects in
# the upstream fork, currently replaying LK's /chosen (atag,devinfo and the
# other calibration properties) on the extlinux/booti path. See
# docs/UBOOT-GEMINI-CN.md.
#
#   UBOOT_SHA=...        override the pinned commit (must be a full sha)
#   UBOOT_PROXY=         mirror prefix used for the tarball (codeload from
#                        this host is ~43 KB/s and has no byte ranges)
#   CROSS_COMPILE=       default aarch64-linux-gnu-
#   JOBS=                default $(nproc)
#
# Artifacts (out-gemini/uboot/):
#   u-boot-gemini-boot.img   flashable Android boot image (<= 512 KiB + DTB)
#   u-boot.bin               raw ELF payload (debugging with nm/objdump)
#   uboot-control.dtb        control device tree (LK's FDT is adopted at boot)
#   uboot.config             the .config it was built with
#   uboot-version.txt        pinned commit + tarball sha256 + build time
source "$(dirname "$0")/lib.sh"

UBOOT_REPO="https://github.com/miromraz/u-boot"
UBOOT_SHA="${UBOOT_SHA:-32c7ef6abca4aab102ce9714c5b414ff27096925}"
UBOOT_TARBALL_SHA256="${UBOOT_TARBALL_SHA256:-a4973e902b8c758d32aaf8fc4a3f179cb4876992497e436bceffcaee0ad80d89}"
UBOOT_PROXY="${UBOOT_PROXY:-https://gh-proxy.com/}"
CROSS_COMPILE="${CROSS_COMPILE:-aarch64-linux-gnu-}"
JOBS="${JOBS:-$(nproc)}"

OUT="$PROJECT_ROOT/out-gemini/uboot"
CACHE="$PROJECT_ROOT/out-gemini/cache/uboot"
SRC="$OUT/src"
BUILD="$OUT/build"
TARBALL="$CACHE/u-boot-${UBOOT_SHA:0:8}.tar.gz"

ensure_dirs
mkdir -p "$OUT" "$CACHE"

command -v "${CROSS_COMPILE}gcc" >/dev/null 2>&1 || die \
	"missing ${CROSS_COMPILE}gcc (pacman -S --needed aarch64-linux-gnu-gcc)"

stage "U-Boot 源码（$UBOOT_SHA）" 1
if [ ! -f "$TARBALL" ]; then
	log "下载 $UBOOT_PROXY$UBOOT_REPO/archive/$UBOOT_SHA.tar.gz"
	curl -fL --retry 5 --connect-timeout 20 \
		-o "$TARBALL.part" \
		"$UBOOT_PROXY$UBOOT_REPO/archive/$UBOOT_SHA.tar.gz" ||
		die "U-Boot 源码下载失败（可用 UBOOT_PROXY=... 换镜像）"
	mv -f "$TARBALL.part" "$TARBALL"
fi
echo "$UBOOT_TARBALL_SHA256  $TARBALL" | sha256sum -c - >/dev/null ||
	die "U-Boot 源码 sha256 不匹配（删除 $TARBALL 重下）"

rm -rf "$SRC"
mkdir -p "$SRC"
tar xzf "$TARBALL" -C "$SRC" --strip-components=1
[ -f "$SRC/tools/zynqmpimage.h" ] || die "U-Boot 源码解包不完整"

stage "应用 patches/uboot" 2
PATCH_DIR="$PROJECT_ROOT/patches/uboot"
if [ -d "$PATCH_DIR" ]; then
	applied=0
	for p in "$PATCH_DIR"/*.patch; do
		[ -e "$p" ] || continue
		log "应用 $(basename "$p")"
		patch -d "$SRC" -p1 --forward --fuzz=3 < "$p"
		rc=$?
		# --forward: rc 0 = applied, rc 1 = already applied (skip)
		[ "$rc" -ge 2 ] && die "补丁应用失败：$(basename "$p")"
		applied=$((applied + 1))
	done
	[ "$applied" -gt 0 ] || log "patches/uboot 为空"
else
	log "没有 patches/uboot，按上游原样编译"
fi

stage "编译 U-Boot（$CROSS_COMPILE）" 3
rm -rf "$BUILD"
make -C "$SRC" O="$BUILD" CROSS_COMPILE="$CROSS_COMPILE" \
	gemini-pda_defconfig >/dev/null
make -C "$SRC" O="$BUILD" CROSS_COMPILE="$CROSS_COMPILE" -j"$JOBS"

stage "打包 Android boot image" 4
MKBOOTIMG="${MKBOOTIMG:-mkbootimg}" \
	sh "$SRC/board/planet/gemini-pda/mkbootimg.sh" "$BUILD"

install -m 644 "$BUILD/u-boot-gemini-boot.img" "$OUT/u-boot-gemini-boot.img"
install -m 755 "$BUILD/u-boot.bin" "$OUT/u-boot.bin"
install -m 644 "$BUILD/arch/arm/dts/mt6797-gemini-pda.dtb" "$OUT/uboot-control.dtb"
install -m 644 "$BUILD/.config" "$OUT/uboot.config"
{
	echo "commit $UBOOT_SHA"
	echo "tarball-sha256 $UBOOT_TARBALL_SHA256"
	echo "built $(date -u +%Y-%m-%dT%H:%M:%SZ)"
} > "$OUT/uboot-version.txt"

size=$(stat -c %s "$OUT/u-boot-gemini-boot.img")
sha=$(sha256sum "$OUT/u-boot-gemini-boot.img" | cut -d' ' -f1)
log "u-boot-gemini-boot.img: $size B sha256 $sha"
log "刷入：DEVICE_PASSWORD=gemini ./scripts/81-spft-flash.sh -p boot $OUT/u-boot-gemini-boot.img"
