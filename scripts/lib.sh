#!/usr/bin/env bash
# Common helpers for the plant-gemini-pda-linux build scripts.
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$PROJECT_ROOT"

# shellcheck disable=SC1091
source "$PROJECT_ROOT/config.env"

export PATH="$TOOLCHAIN_DIR/bin:$PATH"

# 进度输出（stage/beat_*/with_beat）：所有构建脚本共用
if [ -r "$(dirname "${BASH_SOURCE[0]}")/lib-progress.sh" ]; then
	. "$(dirname "${BASH_SOURCE[0]}")/lib-progress.sh"
fi
# log 带累计耗时，方便事后看"哪一步慢"
log()  { printf '\033[1;34m==> [%ss]\033[0m %s\n' "${PROGRESS_T0:+$((SECONDS - PROGRESS_T0))}" "$*" >&2; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# 构建产物保留策略：镜像一份 6 GiB，闪存盘很容易被吃满。
#   IMAGE_KEEP  保留几份（默认 2；0 = 不删）
#   IMAGE_PRUNE 0 = 完全关掉自动清理
# 只按 mtime 倒序保留，超出的删掉并打日志（不碰符号链接、不碰目录）。
prune_files() {
	local keep="${1:-${IMAGE_KEEP:-2}}" dir="$2" glob="$3" f n=0
	[ "${IMAGE_PRUNE:-1}" = 0 ] && return 0
	[ "$keep" -gt 0 ] 2>/dev/null || return 0
	[ -d "$dir" ] || return 0
	# shellcheck disable=SC2044
	for f in $(find "$dir" -maxdepth 1 -type f -name "$glob" -printf '%T@ %p\n' 2>/dev/null \
			| sort -rn | awk '{ $1=""; sub(/^ /, ""); print }'); do
		n=$((n + 1))
		[ "$n" -le "$keep" ] && continue
		rm -f "$f" && log "清理旧构建产物（保留最近 ${keep} 份）：${f#$PWD/}"
	done
}

# 保留最近 N 个子目录（闪存临时目录 out*/spft-flash/<时间戳>-<ip> 里各有一份镜像拷贝）
prune_dirs() {
	local keep="${1:-${IMAGE_KEEP:-2}}" dir="$2" d n=0
	[ "${IMAGE_PRUNE:-1}" = 0 ] && return 0
	[ "$keep" -gt 0 ] 2>/dev/null || return 0
	[ -d "$dir" ] || return 0
	# shellcheck disable=SC2044
	for d in $(find "$dir" -mindepth 1 -maxdepth 1 -type d -printf '%T@ %p\n' 2>/dev/null \
			| sort -rn | awk '{ $1=""; sub(/^ /, ""); print }'); do
		n=$((n + 1))
		[ "$n" -le "$keep" ] && continue
		rm -rf "$d" && log "清理旧的闪存临时目录（保留最近 ${keep} 份）：${d#$PWD/}"
	done
}

need_cmd() {
	local c
	for c in "$@"; do
		command -v "$c" >/dev/null 2>&1 || die "missing host command: $c"
	done
}

ensure_dirs() {
	mkdir -p "$OUT_DIR" "$BOOT_DIR" "$CACHE_DIR" "$KERNEL_OUT" \
		 "$MODULES_DIR" "$INITRAMFS_DIR" "$TOOLCHAIN_DIR/bin"
}

# 内核源码树对应的 git 提交号（12 位）：有 .git 就用 HEAD，否则用 config.env 里钉的
# GEMINI_KERNEL_SHA。内核版本名里带它，多个构建之间才能一眼区分（见 20-prepare）。
kernel_scm_rev() {
	local rev
	rev="$(git -C "$LINUX_DIR" rev-parse HEAD 2>/dev/null || true)"
	[ -n "$rev" ] || rev="${GEMINI_KERNEL_SHA:-}"
	printf '%s' "${rev:0:12}"
}

kernel_version() {
	# Resolve the version of the built kernel (uses the kernel Makefile).
	# LOCALVERSION= 显式给空值：setlocalversion 在源码树是 git 仓库且带改动时会追加
	# 一个 "+"，而版本名里已经有提交号了，不需要它。
	make -s -C "$LINUX_DIR" ARCH=arm64 O="$PWD/$KERNEL_OUT" LOCALVERSION= kernelrelease 2>/dev/null \
		|| make -s -C "$LINUX_DIR" ARCH=arm64 LOCALVERSION= kernelrelease
}

require_kernel_source() {
	[ -d "$LINUX_DIR" ] || die "kernel source missing; run 'make sources' first"
	[ -f "$LINUX_DIR/Makefile" ] || die "$LINUX_DIR does not look like a kernel tree"
}

require_docker() {
	command -v docker >/dev/null 2>&1 || die "docker is required for the rootfs build"
	docker info >/dev/null 2>&1 || die "cannot talk to the docker daemon"
}

# Fetch a small static tool (bc) from an Arch Linux mirror if the host does
# not have it.  We deliberately do not touch the host package manager.
install_bc_if_needed() {
	command -v bc >/dev/null 2>&1 && return 0
	[ -x "$TOOLCHAIN_DIR/bin/bc" ] && return 0

	log "bc not found on host - fetching the Arch Linux package into $TOOLCHAIN_DIR"
	local mirror="https://geo.mirror.pkgbuild.com/extra/os/x86_64"
	local listing ver
	listing="$(curl -fsSL "$mirror/" || true)"
	ver="$(printf '%s' "$listing" | grep -m1 -oE 'bc-[0-9][^"]*-x86_64\.pkg\.tar\.zst')"
	[ -n "$ver" ] || die "cannot find the bc package; install bc manually (pacman -S bc)"
	curl -fsSL -o "$CACHE_DIR/bc.pkg.tar.zst" "$mirror/$ver"
	bsdtar -xf "$CACHE_DIR/bc.pkg.tar.zst" -C "$TOOLCHAIN_DIR"
	ln -sf ../usr/bin/bc "$TOOLCHAIN_DIR/bin/bc"
	"$TOOLCHAIN_DIR/bin/bc" --version | head -1
}

sha256sums() {
	( cd "$1" && find . -maxdepth 1 -type f -print0 | sort -z | xargs -0 sha256sum )
}
