#!/usr/bin/env bash
# build-yay-pkg.sh — 在**宿主**上做 yay-bin 的 pacman 包（给镜像装用）。
#
# 为什么需要它：yay-bin 是"预编译二进制 + 一个 PKGBUILD"，本来要 `makepkg`；
# 而构建镜像的 arm64 容器是 qemu 模拟的，`git clone aur.archlinux.org` 又常常
# 被本机代理掐断（`TLS connect error: unexpected eof`），于是镜像经常悄悄少装
# yay+pi（`make manifest-check-rootfs` 会报 5 处不一致）。这里绕开这两件事：
#
#   * 二进制从 GitHub release 下（宿主网络正常，AUR 不通时也能下），
#     sha256 必须与 AUR yay-bin 的 PKGBUILD 一致；
#   * 打包只是"把二进制放进 usr/bin + 写 .PKGINFO/.MTREE 再用 zstd 压"，
#     不需要 makepkg、不需要 arm64、不需要 qemu（几秒）。
#
# 产物：out-gemini/cache/pkgs/yay-bin-<ver>-1-aarch64.pkg.tar.zst
#   scripts/rootfs/build.sh 的 stage 8 见到它就直接 `pacman -U`，AUR 挂掉也不影响。
#
# 用法：
#   tools/build-yay-pkg.sh                # 有就跳过（--force 重建）
#   YAY_VER=13.1.0 tools/build-yay-pkg.sh
#   tools/build-yay-pkg.sh --force
#
# AUR 的 yay-bin 升级了怎么办：改下面的 YAY_VER / YAY_SHA（PKGBUILD 的
# sha256sums），或者在 AUR 能连上时 `git -C /tmp/yay-bin pull` 后抄这里的两个值。
set -euo pipefail
cd "$(dirname "$0")/.."

: "${YAY_VER:=13.1.0}"
: "${YAY_SHA:=be9bde82b0ae601365bf38515a4bfe60840a0b9945994cc8631a974c0492aa2c}"
: "${OUT_DIR:=out-gemini}"
: "${CACHE_DIR:=$OUT_DIR/cache}"

force=0
case "${1:-}" in
	--force|-f) force=1 ;;
	"") ;;
	*) echo "用法: $0 [--force]" >&2; exit 2 ;;
esac

pkgs="$CACHE_DIR/pkgs"
pkg="$pkgs/yay-bin-$YAY_VER-1-aarch64.pkg.tar.zst"
mkdir -p "$pkgs" "$CACHE_DIR/src"

if [ "$force" = 0 ] && [ -s "$pkg" ]; then
	echo "已有 $pkg（$(du -h "$pkg" | cut -f1)），跳过（--force 重建）"
	exit 0
fi

tarball="$CACHE_DIR/src/yay_${YAY_VER}_aarch64.tar.gz"
if [ ! -s "$tarball" ] || [ "$(sha256sum "$tarball" | cut -d' ' -f1)" != "$YAY_SHA" ]; then
	url="https://github.com/Jguer/yay/releases/download/v$YAY_VER/yay_${YAY_VER}_aarch64.tar.gz"
	echo "下载 $url"
	rm -f "$tarball"
	curl -fL --retry 3 --connect-timeout 15 -o "$tarball.part" "$url"
	got="$(sha256sum "$tarball.part" | cut -d' ' -f1)"
	if [ "$got" != "$YAY_SHA" ]; then
		rm -f "$tarball.part"
		echo "sha256 不符：期望 $YAY_SHA 实际 $got（AUR 的 PKGBUILD 变了？改 YAY_SHA）" >&2
		exit 1
	fi
	mv -f "$tarball.part" "$tarball"
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/pkg/usr/bin" "$work/stage"
bsdtar -xpf "$tarball" -C "$work/stage"
src="$(find "$work/stage" -maxdepth 2 -type f -name yay | head -1)"
[ -n "$src" ] || { echo "tarball 里没有 yay 二进制" >&2; exit 1; }
install -m755 "$src" "$work/pkg/usr/bin/yay"
size="$(du -sb "$work/pkg/usr" | cut -f1)"

cat > "$work/pkg/.PKGINFO" <<PKGINFO
pkgname = yay-bin
pkgbase = yay-bin
pkgver = $YAY_VER-1
pkgdesc = Yet another yogurt. Pacman wrapper and AUR helper, prebuilt binary
url = https://github.com/Jguer/yay
builddate = $(date +%s)
packager = gemini build <gemini@local>
size = $size
arch = aarch64
license = GPL-3.0-or-later
provides = yay
conflict = yay
conflict = yay-git
PKGINFO

# .MTREE 让 `pacman -Qkk` 能校验这个包（没有它 pacman 只会告警，但校验就没了）。
# 写法照 makepkg：bsdtar -czf .MTREE --format=mtree --options=...
if ! ( cd "$work/pkg" && bsdtar -czf .MTREE --format=mtree \
	--options '!all,use-set,type,uid,gid,mode,time,size,md5,sha256,link' \
	.PKGINFO usr 2>/dev/null ); then
	echo "warning: .MTREE 生成失败（包仍可用，只是 pacman -Qkk 不校验它）" >&2
	rm -f "$work/pkg/.MTREE"
fi

( cd "$work/pkg" && bsdtar -cf - .PKGINFO .MTREE usr 2>/dev/null || bsdtar -cf - .PKGINFO usr ) \
	| zstd -q -6 -T0 -o "$pkg.tmp" -
mv -f "$pkg.tmp" "$pkg"
echo "生成 $pkg（$(du -h "$pkg" | cut -f1)）"
