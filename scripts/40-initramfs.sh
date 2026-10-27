#!/usr/bin/env bash
# Build the initramfs: static busybox + gemini_simplefb + /init.
source "$(dirname "$0")/lib.sh"
ensure_dirs
require_docker
KVER="$(kernel_version)"

BB="$CACHE_DIR/busybox-static"
if [ ! -x "$BB" ]; then
	log "fetching a static aarch64 busybox (Alpine busybox-static)"
	docker run --rm --platform linux/arm64 \
		-e HOST_UID="$(id -u)" -e HOST_GID="$(id -g)" \
		-v "$PWD/$CACHE_DIR:/cache" "$BUSYBOX_IMAGE" sh -c '
			set -e
			apk add --no-cache busybox-static >/dev/null
			cp /bin/busybox.static /cache/busybox-static
			chmod 755 /cache/busybox-static
			chown "$HOST_UID:$HOST_GID" /cache/busybox-static
		'
fi

log "assembling initramfs"
rm -rf "$INITRAMFS_DIR"
mkdir -p "$INITRAMFS_DIR"/{bin,sbin,dev,proc,sys,tmp,mnt,newroot,etc}
mkdir -p "$INITRAMFS_DIR/lib/modules/$KVER/extra"

install -m 755 "$BB" "$INITRAMFS_DIR/bin/busybox"
install -m 755 "$PROJECT_ROOT/initramfs/init" "$INITRAMFS_DIR/init"

# Prefer busybox' own --install; fall back to an explicit list of applets.
if ! "$INITRAMFS_DIR/bin/busybox" --install -s "$INITRAMFS_DIR/bin" 2>/dev/null; then
	for applet in sh mount umount switch_root mknod cat echo sleep blkid ls \
		      insmod rmmod modprobe dmesg reboot poweroff mkdir rmdir \
		      test [ grep sed awk cut tr head tail dd losetup find \
		      chroot vi less ps kill sync date uname free df ip ifconfig \
		      udhcpc nc telnet ln mv cp rm chmod chown tar gzip; do
		ln -sf busybox "$INITRAMFS_DIR/bin/$applet"
	done
fi
for applet in mount umount switch_root mknod insmod modprobe blkid losetup; do
	[ -e "$INITRAMFS_DIR/sbin/$applet" ] || ln -sf ../bin/busybox "$INITRAMFS_DIR/sbin/$applet"
done

# Only the out-of-tree module is needed in the initramfs: storage, ext4,
# loop and the console drivers are built into the kernel.
SRC_KO="$MODULES_DIR/lib/modules/$KVER/extra/gemini_simplefb.ko"
if [ -f "$SRC_KO" ]; then
	install -m 644 "$SRC_KO" "$INITRAMFS_DIR/lib/modules/$KVER/extra/"
fi
for f in modules.dep modules.alias modules.builtin modules.order modules.devname; do
	[ -f "$MODULES_DIR/lib/modules/$KVER/$f" ] && \
		install -m 644 "$MODULES_DIR/lib/modules/$KVER/$f" \
			"$INITRAMFS_DIR/lib/modules/$KVER/$f"
done

# cfg80211 is built in, so it requests regulatory.db during kernel initcalls -
# long before the rootfs is mounted - and falls back to the world regulatory
# domain when the file is missing, which leaves every 5 GHz channel "no IR".
# Shipping the database inside the initramfs lets that first request succeed.
for f in regulatory.db regulatory.db.p7s; do
	src="$PROJECT_ROOT/$ROOTFS_DIR/usr/lib/firmware/$f"
	[ -f "$src" ] || src="$PROJECT_ROOT/rootfs/overlay-linux-gemini/usr/lib/firmware/$f"
	if [ -f "$src" ]; then
		install -Dm 644 "$src" "$INITRAMFS_DIR/lib/firmware/$f"
	else
		log "warning: $f not found; cfg80211 will use the world regulatory domain"
	fi
done

OUT="$BOOT_DIR/initramfs.cpio.gz"
( cd "$INITRAMFS_DIR" && find . -print0 | cpio --null -o -H newc 2>/dev/null | gzip -9 ) > "$OUT"
log "initramfs: $OUT ($(du -h "$OUT" | cut -f1))"
