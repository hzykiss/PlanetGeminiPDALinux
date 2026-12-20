#!/usr/bin/env bash
# 61-niri-bake.sh — 在主机上交叉编译带本地优化的 niri（aarch64），把二进制装进 rootfs。
#
# 为什么在主机编：
#   rootfs 本身就是完整的 aarch64 用户态（libwayland/libinput/pango/pipewire 头文件与
#   库都在里面），所以用 rustup 的 aarch64-unknown-linux-gnu target + 宿主
#   aarch64-linux-gnu-gcc 交叉链接即可；在 qemu arm64 容器里从头编 niri 要 20 分钟以上，
#   本机原生交叉编约 3–4 分钟，增量更快。
#
# 产物：<rootfs>/usr/bin/niri。补丁来自 patches/niri/*.patch，上游固定 tag v26.04。
# 脚本默认由 scripts/60-rootfs.sh 在 DESKTOP=niri 的 rootfs 容器完成后、打包之前调用；
# 也可以手工 `make niri-bake`（重编 + 装进 out-gemini/rootfs + repack）。
#
# 环境变量：
#   NIRI_SRC           niri 源码树（默认 $OUT_DIR/cache/niri-src；不存在会 clone）
#   NIRI_REPO          源码仓库（默认 https://github.com/YaLTeR/niri.git）
#   NIRI_REF           上游 tag/commit（默认 v26.04，固定到已验证的版本）
#   NIRI_NO_FETCH=1    离线/调试：跳过 git fetch，使用本地已有 ref
#   NIRI_TARGET_DIR    cargo 目标目录（默认 $OUT_DIR/cache/niri-target，保留增量编译）
#   NIRI_BUILD_CACHE   构建产物缓存目录（默认 $OUT_DIR/cache/niri-build）
#   NIRI_FORCE=1       忽略二进制缓存，强制重编
#   NIRI_STRIP=0       安装未 strip 的二进制（默认 strip，137 MB → 23 MB）
#   NIRI_SMITHY_SRC    Smithay 源码树（默认 $OUT_DIR/cache/smithay-src；不存在会 clone）
#   NIRI_SMITHY_REPO   Smithay 仓库（默认 https://github.com/Smithay/smithay.git）
#   NIRI_SMITHY_REF    上游提交（默认 ff5fa7df392cecfba049ffed55cdaa4e98a8e7ef，niri v26.04 钉住）
#   NIRI_SMITHY_NO_FETCH=1  离线/调试：跳过 Smithay fetch
set -euo pipefail

PROJECT_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
OUT_DIR=${OUT_DIR:-$PROJECT_ROOT/out-gemini}
ROOT=${ROOT:-${ROOTFS_DIR:-$OUT_DIR/rootfs}}
SRC=${NIRI_SRC:-$OUT_DIR/cache/niri-src}
CACHE=${NIRI_BUILD_CACHE:-$OUT_DIR/cache/niri-build}
TARGET_DIR=${NIRI_TARGET_DIR:-$OUT_DIR/cache/niri-target}
REF=${NIRI_REF:-v26.04}
REPO=${NIRI_REPO:-https://github.com/YaLTeR/niri.git}
STRIP=${NIRI_STRIP:-1}
PATCH_DIR="$PROJECT_ROOT/patches/niri"
SMITHAY_PATCH_DIR="$PROJECT_ROOT/patches/smithay"
SMITHAY_SRC=${NIRI_SMITHY_SRC:-$OUT_DIR/cache/smithay-src}
SMITHAY_REF=${NIRI_SMITHY_REF:-ff5fa7df392cecfba049ffed55cdaa4e98a8e7ef}
SMITHAY_REPO=${NIRI_SMITHY_REPO:-https://github.com/Smithay/smithay.git}

abspath() {
	case "$1" in
	/*) printf '%s\n' "$1" ;;
	*) printf '%s/%s\n' "$(pwd)" "$1" ;;
	esac
}
OUT_DIR=$(abspath "$OUT_DIR")
ROOT=$(abspath "$ROOT")
SRC=$(abspath "$SRC")
CACHE=$(abspath "$CACHE")
TARGET_DIR=$(abspath "$TARGET_DIR")
SMITHAY_SRC=$(abspath "$SMITHAY_SRC")

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!!!\033[0m %s\n' "$*" >&2; }
die() { printf '\033[1;31m!!!\033[0m %s\n' "$*" >&2; exit 1; }

[ -d "$ROOT/etc" ] || die "$ROOT 不存在；先跑 make rootfs-niri"
[ -d "$PATCH_DIR" ] || die "缺少 $PATCH_DIR"
ls "$PATCH_DIR"/*.patch >/dev/null 2>&1 || die "$PATCH_DIR 里没有补丁"

# --- 1. 源码树 + 补丁 ---------------------------------------------------------
if [ ! -d "$SRC/.git" ]; then
	log "clone niri $REF（$REPO → $SRC）"
	mkdir -p "$(dirname "$SRC")"
	rm -rf "$SRC"
	git clone --depth 1 --branch "$REF" "$REPO" "$SRC" \
		|| die "clone niri 失败；可手动设 NIRI_SRC=/已有源码树"
fi

if [ "${NIRI_NO_FETCH:-0}" != 1 ]; then
	if ! git -C "$SRC" fetch -q --depth 1 origin "$REF" 2>/dev/null; then
		warn "git fetch $REF 失败，使用本地已有 ref"
	fi
fi
TARGET_SHA=$(git -C "$SRC" rev-parse --verify "${REF}^{commit}" 2>/dev/null) \
	|| die "源码树里找不到 $REF（可用 NIRI_NO_FETCH=1 或先 fetch）"
git -C "$SRC" checkout -q -f --detach "$TARGET_SHA" \
	|| die "checkout $REF ($TARGET_SHA) 失败"
git -C "$SRC" reset -q --hard "$TARGET_SHA"
git -C "$SRC" clean -q -fd
log "niri 源码：$REF ($TARGET_SHA)"

for p in "$PATCH_DIR"/*.patch; do
	git -C "$SRC" apply --check "$p" || die "补丁无法应用到 $TARGET_SHA: $(basename "$p")"
	git -C "$SRC" apply "$p"
	log "已应用补丁 $(basename "$p")"
done

# --- 1b. Smithay 本地补丁（DRM compositor cursor-only 快速路径） ---------------
# niri 依赖的 Smithay 钉在 ff5fa7d；我们改一处 drm compositor，让光标移动只更新
# cursor plane（硬件光标），不动其它 plane。补丁放 patches/smithay/，源码树在
# out-gemini/cache 下，用 [patch] 覆盖依赖里的 git 源。
SMITHAY_SHA=""
if ls "$SMITHAY_PATCH_DIR"/*.patch >/dev/null 2>&1; then
	if [ ! -d "$SMITHAY_SRC/.git" ]; then
		log "clone Smithay $SMITHAY_REF（$SMITHAY_REPO → $SMITHAY_SRC）"
		mkdir -p "$(dirname "$SMITHAY_SRC")"
		rm -rf "$SMITHAY_SRC"
		git clone --filter=blob:none --no-checkout "$SMITHAY_REPO" "$SMITHAY_SRC" \
			|| die "clone Smithay 失败；可手动设 NIRI_SMITHY_SRC=/已有源码树"
	fi
	if ! git -C "$SMITHAY_SRC" cat-file -e "${SMITHAY_REF}^{commit}" 2>/dev/null; then
		if [ "${NIRI_SMITHY_NO_FETCH:-0}" = 1 ]; then
			die "Smithay 源码树里没有 $SMITHAY_REF（NIRI_SMITHY_NO_FETCH=1）"
		fi
		git -C "$SMITHAY_SRC" fetch -q --filter=blob:none origin "$SMITHAY_REF" \
			|| warn "Smithay fetch $SMITHAY_REF 失败，使用本地已有提交"
	fi
	SMITHAY_SHA=$(git -C "$SMITHAY_SRC" rev-parse --verify "${SMITHAY_REF}^{commit}" 2>/dev/null) \
		|| die "Smithay 源码树里找不到 $SMITHAY_REF"
	git -C "$SMITHAY_SRC" checkout -q -f --detach "$SMITHAY_SHA" \
		|| die "Smithay checkout $SMITHAY_SHA 失败"
	git -C "$SMITHAY_SRC" reset -q --hard "$SMITHAY_SHA"
	git -C "$SMITHAY_SRC" clean -q -fd
	log "Smithay 源码：$SMITHAY_REF ($SMITHAY_SHA)"
	for p in "$SMITHAY_PATCH_DIR"/*.patch; do
		git -C "$SMITHAY_SRC" apply --check "$p" || die "Smithay 补丁无法应用: $(basename "$p")"
		git -C "$SMITHAY_SRC" apply "$p"
		log "已应用 Smithay 补丁 $(basename "$p")"
	done
	if ! grep -q '^\[patch."https://github.com/Smithay/smithay.git"\]' "$SRC/Cargo.toml"; then
		cat >>"$SRC/Cargo.toml" <<EOF

[patch."https://github.com/Smithay/smithay.git"]
smithay = { path = "$SMITHAY_SRC" }
EOF
	fi
else
	warn "$SMITHAY_PATCH_DIR 里没有补丁，跳过 Smithay 本地覆盖"
fi

# --- 2. 二进制缓存键：补丁 / 源码提交 / 是否 strip / 脚本本身 ------------------
HASH=$(
	{
		echo "ref=$REF"
		echo "commit=$TARGET_SHA"
		echo "strip=$STRIP"
		echo "smithay_ref=$SMITHAY_REF"
		echo "smithay_commit=$SMITHAY_SHA"
		cat "$PATCH_DIR"/*.patch
		if ls "$SMITHAY_PATCH_DIR"/*.patch >/dev/null 2>&1; then
			cat "$SMITHAY_PATCH_DIR"/*.patch
		fi
		sha256sum "$PROJECT_ROOT/scripts/61-niri-bake.sh"
	} | sha256sum | cut -d' ' -f1
)
mkdir -p "$CACHE"
BIN="$CACHE/niri-$HASH"
if [ -x "$BIN" ] && [ "${NIRI_FORCE:-0}" != 1 ]; then
	log "复用已编译 niri 二进制（$HASH）"
else
	# --- 3. 主机工具链检查 + aarch64 sysroot linker 适配 --------------------
	missing=()
	for t in git cargo rustup clang aarch64-linux-gnu-gcc aarch64-linux-gnu-strip file; do
		command -v "$t" >/dev/null 2>&1 || missing+=("$t")
	done
	[ ${#missing[@]} -eq 0 ] || die "缺主机工具：${missing[*]}
  sudo pacman -S --needed rustup clang gcc-aarch64-linux-gnu binutils-aarch64-linux-gnu file"

	if ! rustup target list --installed 2>/dev/null | grep -qx aarch64-unknown-linux-gnu; then
		log "安装 rust target aarch64-unknown-linux-gnu"
		rustup target add aarch64-unknown-linux-gnu || die "rustup target add 失败（检查网络）"
	fi

	# rootfs 的 libc.so / libm.so 是 GNU ld 脚本，里面的 /usr/lib/... 是设备上的
	# 绝对路径；若直接传给宿主 aarch64-linux-gnu-gcc，它会去打开宿主的 x86 libm.so.6。
	# 这层 armlibs 把链接名（libc.so/libm.so/...）指向 sysroot 里真正的 .so.6，
	# linker wrapper 把 -L 放在编译参数最前，并在末尾补上动态加载器符号。
	TOOLCHAIN="$CACHE/toolchain"
	ARM_LIBS="$TOOLCHAIN/armlibs"
	WRAPPER="$TOOLCHAIN/aarch64-link-wrapper"
	mkdir -p "$ARM_LIBS"
	rm -f "$ARM_LIBS"/lib*.so "$ARM_LIBS"/ld-linux-aarch64.so.1
	for pair in \
		libc.so:libc.so.6 \
		libm.so:libm.so.6 \
		libpthread.so:libpthread.so.0 \
		libdl.so:libdl.so.2 \
		librt.so:librt.so.1 \
		libutil.so:libutil.so.1 \
		libgcc_s.so:libgcc_s.so.1 \
		ld-linux-aarch64.so.1:ld-linux-aarch64.so.1; do
		link=${pair%%:*}
		target=${pair#*:}
		if [ -e "$ROOT/usr/lib/$target" ]; then
			ln -sfn "$ROOT/usr/lib/$target" "$ARM_LIBS/$link"
		fi
	done
	[ -e "$ARM_LIBS/libc.so" ] && [ -e "$ARM_LIBS/libm.so" ] \
		|| die "$ROOT/usr/lib 里缺 libc.so.6/libm.so.6（rootfs 不完整？）"
	cat >"$WRAPPER" <<EOF
#!/bin/sh
exec aarch64-linux-gnu-gcc -L"$ARM_LIBS" "\$@" -Wl,--no-as-needed -l:ld-linux-aarch64.so.1
EOF
	chmod +x "$WRAPPER"

	mkdir -p "$TARGET_DIR"
	log "交叉编译 niri（cargo release --target aarch64-unknown-linux-gnu）"
	(
		cd "$SRC"
		export CARGO_TARGET_DIR="$TARGET_DIR"
		export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_GNU_LINKER="$WRAPPER"
		export RUSTFLAGS="-C link-arg=-L$ARM_LIBS -C link-arg=-L$ROOT/usr/lib -C link-arg=-Wl,-rpath-link,$ROOT/usr/lib"
		export PKG_CONFIG_ALLOW_CROSS=1
		export PKG_CONFIG_SYSROOT_DIR="$ROOT"
		export PKG_CONFIG_LIBDIR="$ROOT/usr/lib/pkgconfig:$ROOT/usr/share/pkgconfig"
		export CC_aarch64_unknown_linux_gnu=clang
		export CFLAGS_aarch64_unknown_linux_gnu="--target=aarch64-linux-gnu --sysroot=$ROOT -I$ROOT/usr/include"
		cargo build --release --target aarch64-unknown-linux-gnu --bin niri
	)
	BUILT="$TARGET_DIR/aarch64-unknown-linux-gnu/release/niri"
	[ -s "$BUILT" ] || die "编译完成但产物不在：$BUILT"
	if command -v aarch64-linux-gnu-readelf >/dev/null 2>&1; then
		aarch64-linux-gnu-readelf -h "$BUILT" | grep -q 'AArch64' \
			|| die "产物不是 aarch64 ELF：$BUILT"
	fi
	cp -f "$BUILT" "$BIN.tmp"
	if [ "$STRIP" = 1 ]; then
		aarch64-linux-gnu-strip --strip-unneeded "$BIN.tmp"
	fi
	chmod 755 "$BIN.tmp"
	mv -f "$BIN.tmp" "$BIN"
	log "niri 编译完成：$(du -h "$BIN" | cut -f1)"
fi

# --- 4. 装进 rootfs ---------------------------------------------------------
[ -f "$ROOT/usr/bin/niri" ] || warn "$ROOT/usr/bin/niri 原来不存在（是否还没装 niri 包？）"
install -Dm755 "$BIN" "$ROOT/usr/bin/niri"
log "已安装 $ROOT/usr/bin/niri（$(stat -c %s "$ROOT/usr/bin/niri") 字节）"
# niri 的快捷键总览标题中文补丁是二进制等长替换（由 gemini-image-patches 维护）；
# 新编译覆盖后必须立刻重打，否则下次 manifest-check-rootfs / 升级会报英文标题。
if [ -x "$ROOT/usr/local/bin/gemini-image-patches" ]; then
	bash "$ROOT/usr/local/bin/gemini-image-patches" --root "$ROOT" --quiet \
		|| warn "gemini-image-patches 对 $ROOT 重打失败（检查 manifest-check-rootfs）"
fi
if command -v file >/dev/null 2>&1; then
	file "$ROOT/usr/bin/niri"
fi
