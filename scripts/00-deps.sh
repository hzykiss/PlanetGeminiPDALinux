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

if [ "$rc" -ne 0 ]; then
	warn "some tools are missing."
	cat >&2 <<'EOF'

On Arch Linux install the missing pieces with:

  sudo pacman -S --needed git curl libarchive cpio make clang lld llvm \
                   python bc openssl e2fsprogs kmod docker

(There is no aarch64 GNU cross compiler requirement: the kernel is built
 with clang/LLVM targeting aarch64.)
EOF
	exit 1
fi

log "all required dependencies are present"
