#!/usr/bin/env bash
# Boot the built kernel/initramfs (and rootfs, if present) in QEMU.
#
# This does not test any MT6797 hardware, but it validates the kernel
# configuration, the initramfs, root filesystem discovery, switch_root and
# the Arch Linux ARM userspace end to end.
source "$(dirname "$0")/lib.sh"
ensure_dirs
require_docker

KERNEL="$BOOT_DIR/Image.gz"
INITRD="$BOOT_DIR/initramfs.cpio.gz"
SDIMG="$OUT_DIR/gemini-sdcard.img"
[ -f "$KERNEL" ] || die "missing $KERNEL (run 'make bootimg')"
[ -f "$INITRD" ] || die "missing $INITRD (run 'make initramfs')"

if ! docker image inspect gemini-qemu >/dev/null 2>&1; then
	log "building QEMU test image (qemu-system-aarch64)"
	docker build -t gemini-qemu "$PROJECT_ROOT/tools/qemu-test" >/dev/null
fi

qemu() {
	local t="$1"; shift
	timeout "$t" docker run --rm -i --platform linux/amd64 \
		-v "$PWD/$OUT_DIR:/out:ro" \
		gemini-qemu -M virt -cpu cortex-a53 -m 3G -smp 4 -nic none \
		-display none -serial stdio -monitor none -no-reboot "$@"
}

log "test 1/2: initramfs rescue shell"
out="$(qemu 90 -kernel "/out/boot/Image.gz" -initrd "/out/boot/initramfs.cpio.gz" 2>&1 || true)"
printf '%s\n' "$out" > "$OUT_DIR/qemu-test-initramfs.log"
if grep -q 'Gemini PDA initramfs' "$OUT_DIR/qemu-test-initramfs.log" &&
   grep -q 'Dropping to a rescue shell' "$OUT_DIR/qemu-test-initramfs.log"; then
	log "  PASS - kernel boots and initramfs falls back to a rescue shell"
else
	tail -40 "$OUT_DIR/qemu-test-initramfs.log"
	die "initramfs smoke test failed"
fi

if [ ! -f "$SDIMG" ]; then
	warn "no $SDIMG; skipping the root filesystem boot test (run 'make image')"
	exit 0
fi

log "test 2/2: boot Arch Linux ARM from the SD-card image"
out="$(qemu 240 -kernel "/out/boot/Image.gz" -initrd "/out/boot/initramfs.cpio.gz" \
	-drive "file=/out/gemini-sdcard.img,format=raw,if=virtio,snapshot=on" 2>&1 || true)"
printf '%s\n' "$out" > "$OUT_DIR/qemu-test-rootfs.log"
if grep -q 'switching to Arch Linux ARM' "$OUT_DIR/qemu-test-rootfs.log" &&
   grep -q 'Reached target.*Multi-User System' "$OUT_DIR/qemu-test-rootfs.log"; then
	log "  PASS - initramfs mounted the rootfs and systemd reached multi-user"
else
	tail -60 "$OUT_DIR/qemu-test-rootfs.log"
	die "rootfs boot test failed"
fi

log "all QEMU tests passed"
