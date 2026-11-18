#!/usr/bin/env bash
# build-stub-pkg.sh — 造一个"只有元数据、没有文件"的 pacman 包（占位包）。
#
# 用途：镜像里删掉了某个大包（例如 qt6-webengine 273 MB，只有输入法的词库管理
# GUI 需要它），但**别的包还依赖它**。直接 -Rdd 会让 `pacman -Dk` 报
# "missing dependency"，而且设备上 `pacman -Syu` 升级那个依赖者时会把它**装回来**。
# 装一个 provides = <被删的包> 的空包就能两头都干净：
#   * `pacman -Dk` 数据库正常；
#   * 以后升级 fcitx5-chinese-addons 之类，pacman 认为依赖已满足，不会拉回 273 MB。
#
# 产物：out-gemini/cache/pkgs/<name>-1-any.pkg.tar.zst
#   scripts/rootfs/build.sh 在 pac_trim 之后看到就 `pacman -U` 进去。
#
# 用法：
#   tools/build-stub-pkg.sh <name> [<provides>] [<desc>]
#   tools/build-stub-pkg.sh qt6-webengine-stub qt6-webengine=6.140.0 'qt6-webengine 占位'
#
# 注意：provides 带版本（=1.2.3）才能满足 `>=` 形式的依赖；不带版本只能满足
# 无版本约束的依赖。文档里建议照当前装着的版本写。
set -euo pipefail
cd "$(dirname "$0")/.."

: "${OUT_DIR:=out-gemini}"
: "${CACHE_DIR:=$OUT_DIR/cache}"

name=${1:-}
provide=${2:-}
desc=${3:-"stub package (文件已被 gemini 构建裁掉，仅用于满足依赖)"}
[ -n "$name" ] || { echo "用法: $0 <name> [provides] [desc]" >&2; exit 2; }
[ -n "$provide" ] || provide=$name

pkgs="$CACHE_DIR/pkgs"
pkg="$pkgs/$name-1-any.pkg.tar.zst"
mkdir -p "$pkgs"
if [ -s "$pkg" ] && [ "${FORCE:-0}" != 1 ]; then
	echo "已有 $pkg，跳过（FORCE=1 重建）"
	exit 0
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/pkg"

cat > "$work/pkg/.PKGINFO" <<PKGINFO
pkgname = $name
pkgbase = $name
pkgver = 1-1
pkgdesc = $desc
url = https://github.com/hzykiss/PlanetGeminiPDALinux
builddate = $(date +%s)
packager = gemini build <gemini@local>
size = 0
arch = any
license = custom
provides = $provide
PKGINFO

# 空包也必须有 .MTREE，否则 pacman 会告警（这里只有 .PKGINFO 一个成员）。
if ! ( cd "$work/pkg" && bsdtar -czf .MTREE --format=mtree \
	--options '!all,use-set,type,uid,gid,mode,time,size,md5,sha256,link' \
	.PKGINFO 2>/dev/null ); then
	echo "warning: .MTREE 生成失败" >&2
	rm -f "$work/pkg/.MTREE"
fi

( cd "$work/pkg" && bsdtar -cf - .PKGINFO .MTREE 2>/dev/null || bsdtar -cf - .PKGINFO ) \
	| zstd -q -6 -T0 -o "$pkg.tmp" -
mv -f "$pkg.tmp" "$pkg"
echo "生成 $pkg（provides $provide）"
