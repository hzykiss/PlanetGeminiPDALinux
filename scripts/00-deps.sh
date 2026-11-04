#!/usr/bin/env bash
# Check (and where possible prepare) the host dependencies.
source "$(dirname "$0")/lib.sh"
ensure_dirs

rc=0
check() {
	if command -v "$1" >/dev/null 2>&1; then
		printf '  \033[1;32mok\033[0m   %-24s %s\n' "$1" "$(command -v "$1")"
	else
		printf '  \033[1;31mMISS\033[0m %-24s %s\n' "$1" "${2:-}"
		rc=1
	fi
}

log "host toolchain"
for t in git curl bsdtar cpio make gcc python3 xz zstd file; do check "$t"; done
for t in clang ld.lld llvm-ar llvm-nm llvm-objcopy llvm-objdump llvm-readelf llvm-strip; do
	check "$t" "required for LLVM=1 kernel builds"
done

log "optional / image tools"
for t in docker mke2fs e2fsck resize2fs depmod sha256sum; do
	check "$t" "needed for rootfs and module staging"
done
if command -v dtc >/dev/null 2>&1; then
	printf '  \033[1;32mok\033[0m   %-24s %s\n' dtc "$(command -v dtc)"
else
	printf '  \033[1;33mopt\033[0m  %-24s %s\n' dtc "kernel builds its own dtc"
fi

log "kernel build prerequisites"
install_bc_if_needed
check bc "automatically fetched into .toolchain/bin"

# make nextkde-bake 把 NextKDE 交叉编译进 rootfs（见 docs/NEXTKDE-CN.md）。
# 只有做 NextKDE 镜像时才需要，所以缺了只提示、不算失败。
log "nextkde cross build (make nextkde-bake)"
for t in cmake ninja go patchelf sha256sum; do
	if command -v "$t" >/dev/null 2>&1; then
		printf '  \033[1;32mok\033[0m   %-24s %s\n' "$t" "$(command -v "$t")"
	else
		printf '  \033[1;33mopt\033[0m  %-24s %s\n' "$t" "needed for make nextkde-bake"
	fi
done
# 交叉编译 Qt 应用要宿主的 Qt6 工具（moc/uic/qmlcachegen…），版本必须和 rootfs 里的
# qt6-base 一致，否则 moc 生成的代码和目标库对不上。
if [ -x /usr/lib/qt6/moc ]; then
	host_qt=$(pacman -Q qt6-base 2>/dev/null | awk '{print $2}')
	rfs_qt=""
	if [ -d "$ROOTFS_DIR/usr" ]; then
		rfs_qt=$(sed -n '/^%VERSION%$/{n;p;q}' \
			"$ROOTFS_DIR"/var/lib/pacman/local/qt6-base-*/desc 2>/dev/null)
	fi
	case "$rfs_qt" in
	"") printf '  \033[1;32mok\033[0m   %-24s %s\n' "host qt6" "$host_qt（rootfs 还没建，跳过版本比对）" ;;
	"$host_qt") printf '  \033[1;32mok\033[0m   %-24s %s\n' "host qt6" "$host_qt（和 rootfs 一致）" ;;
	*) printf '  \033[1;33mWARN\033[0m %-24s %s\n' "host qt6" "宿主 $host_qt ≠ rootfs $rfs_qt，交叉编译会出怪问题" ;;
	esac
else
	printf '  \033[1;33mopt\033[0m  %-24s %s\n' "qt6-base/declarative/tools" "needed for make nextkde-bake (host tools)"
fi

if [ "$rc" -ne 0 ]; then
	warn "some tools are missing."
	cat >&2 <<'EOF'

On Arch Linux install the missing pieces with:

  sudo pacman -S --needed git curl libarchive cpio make clang lld llvm \
                   python bc openssl e2fsprogs kmod docker \
                   cmake ninja go patchelf qt6-base qt6-declarative qt6-tools

(There is no aarch64 GNU cross compiler requirement: the kernel is built
 with clang/LLVM targeting aarch64.)
EOF
	exit 1
fi

log "all required dependencies are present"
