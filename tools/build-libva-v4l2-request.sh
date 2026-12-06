#!/bin/bash
# 把 libva-v4l2_request（live-display 分支）交叉编译成 aarch64 的
# v4l2_request_drv_video.so，装进 out-gemini/rootfs/usr/lib/dri/。
#
#   tools/build-libva-v4l2-request.sh [--install]
#
# 它带 gemini-pda-mainline 的六个补丁（MM21 去瓦片、不报 HEVC Main10/VP9 P2、
# 两平面 QBUF、CPU 去瓦片要 cached buffer、可选零拷贝导出、真实最大尺寸）。
# 宿主需要：clang、lld、meson、ninja、pkg-config（libva/libdrm 从 sysroot 取）。
set -euo pipefail
cd "$(dirname "$0")/.."
REPO=$PWD
ROOT=${ROOTFS_DIR:-$REPO/out-gemini/rootfs}
WORK=${WORK:-/tmp/libva-v4l2_request}
COMMIT=cac6ece0e23ac1f944dd3af266680aff0c3184df
REF=${REFERENCE_REPO:-$REPO/sources/reference-ixoo-mainline}
PATCHDIR=experiments/2026-11-09-mt6797-video-codec/libva-v4l2-request

[ -d "$ROOT/usr/lib" ] || { echo "找不到 sysroot: $ROOT" >&2; exit 1; }
mkdir -p "$WORK"

if [ ! -d "$WORK/src" ]; then
	echo "==> 取 libva-v4l2_request $COMMIT"
	curl -sSL -o "$WORK/src.tar.gz" \
		"https://github.com/live-display/libva-v4l2_request/archive/$COMMIT.tar.gz"
	mkdir -p "$WORK/src"
	tar xzf "$WORK/src.tar.gz" -C "$WORK/src" --strip-components=1
fi

if [ ! -e "$WORK/src/.patched" ]; then
	echo "==> 打六个补丁"
	for p in 0001 0002 0003 0004 0005 0006; do
		f=$(git -C "$REF" ls-tree -r --name-only origin/main -- "$PATCHDIR" | grep "/$p-" | head -1)
		[ -n "$f" ] || { echo "上游取不到 $p" >&2; exit 1; }
		git -C "$REF" show "origin/main:$f" > "$WORK/$p.patch"
		patch -d "$WORK/src" -p1 --forward < "$WORK/$p.patch" >/dev/null
	done
	touch "$WORK/src/.patched"
fi

# 本地补丁（不在上游）：MM21 去瓦片放到后台线程，和下一帧的硬件解码重叠。
# 1080p 实测 51 → 77 fps（帧时间 18.5 → 13 ms），两路输出逐字节一致。
if [ ! -e "$WORK/src/.patched-gemini" ]; then
	echo "==> 打本地补丁 0007（后台去瓦片线程）"
	patch -d "$WORK/src" -p1 --forward \
		< "$REPO/tools/libva-patches/0007-mm21-detile-in-a-background-thread.patch" \
		>/dev/null
	touch "$WORK/src/.patched-gemini"
fi

# 本地补丁 0008（2026-12-06）：允许多帧同时在飞（默认 2，V4L2R_IN_FLIGHT 可调）。
# 1080p 60 帧 A53×4 实测 1677 → 1582 ms（-5.7%），300 帧 4022 → 3719 ms（-7.5%），
# 输出与软解 md5 完全一致。
if [ ! -e "$WORK/src/.patched-0008" ]; then
	echo "==> 打本地补丁 0008（多帧在飞）"
	patch -d "$WORK/src" -p1 --forward \
		< "$REPO/tools/libva-patches/0008-multiple-decodes-in-flight.patch" \
		>/dev/null
	touch "$WORK/src/.patched-0008"
fi

if [ ! -e "$WORK/build.done" ]; then
	echo "==> 交叉编译"
	cat > "$WORK/cross.txt" <<EOF
[binaries]
c = 'clang'
ar = 'llvm-ar'
strip = 'llvm-strip'
pkgconfig = '/usr/bin/pkg-config'
[host_machine]
system = 'linux'
cpu_family = 'aarch64'
cpu = 'aarch64'
endian = 'little'
[properties]
needs_exe_wrapper = true
[built-in options]
c_args = ['--target=aarch64-linux-gnu', '--sysroot=$ROOT', '-O2']
c_link_args = ['--target=aarch64-linux-gnu', '--sysroot=$ROOT', '-fuse-ld=lld', '-Wl,--dynamic-linker=$ROOT/usr/lib/ld-linux-aarch64.so.1', '-Wl,--sysroot=$ROOT', '-Wl,-L$ROOT/usr/lib', '-Wl,-L$ROOT/lib', '-nostdlib']
EOF
	rm -rf "$WORK/build"
	PKG_CONFIG_SYSROOT_DIR="$ROOT" \
	PKG_CONFIG_LIBDIR="$ROOT/usr/lib/pkgconfig:$ROOT/usr/share/pkgconfig" \
		meson setup "$WORK/build" "$WORK/src" --cross-file="$WORK/cross.txt" \
		-Ddriverdir=/usr/lib/dri >/dev/null
	ninja -C "$WORK/build" >/dev/null
	touch "$WORK/build.done"
fi

SO=$WORK/build/src/v4l2_request_drv_video.so
echo "==> 产物 $SO ($(stat -c %s "$SO") 字节)"

case "${1:-}" in
--install)
	install -d -m 755 "$ROOT/usr/lib/dri"
	install -m 755 "$SO" "$ROOT/usr/lib/dri/"
	echo "==> 已装进 $ROOT/usr/lib/dri/（下次 make rootfs-* 会带进镜像）"
	;;
--stage)
	# 给 scripts/60-rootfs.sh 用：产出到 out-gemini/libva，构建容器只读挂载后安装
	OUT=${2:-$REPO/out-gemini/libva}
	install -d -m 755 "$OUT"
	install -m 755 "$SO" "$OUT/v4l2_request_drv_video.so"
	echo "==> 已暂存到 $OUT"
	;;
esac
