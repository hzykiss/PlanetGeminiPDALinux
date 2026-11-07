#!/usr/bin/env bash
# 71-repack-rootfs.sh — 把现有的 $ROOTFS_DIR 重新打成 ext4 镜像和 tar.zst。
#
# 为什么需要它：`make rootfs-*` 会在 qemu 容器里花 30–40 分钟重建整套 rootfs，
# 而有些改动只是往已经建好的树里装东西（比如 scripts/61-nextkde-bake.sh 交叉
# 编译 NextKDE 直接装进去）。这时候只需要把树重新打包。
#
# 打包方式和 scripts/60-rootfs-inner.sh 的收尾完全一致（同样的标签、同样的
# mke2fs 选项、同样的 tar/zstd），所以产物可以直接交给 scripts/79 做刷机包。
#
# 需要 sudo：树里的 /usr 是 root 属主，只有 root 才能让镜像保留正确的属主和
# setuid 位。脚本不会改动树的属主。
#
# 用法：
#   make rootfs-repack
#   DESKTOP=nextkde ./scripts/71-repack-rootfs.sh
source "$(dirname "$0")/lib.sh"
ensure_dirs

[ -d "$ROOTFS_DIR/etc" ] || die "$ROOTFS_DIR 不存在；先跑 make rootfs-*"
need_cmd mke2fs zstd

# chroot 进去装过东西之后 /proc /dev /sys 可能还挂着；那样 mke2fs -d 会把
# auxv 之类的假文件也拷进去（或者干脆失败），必须要求先卸掉。
for d in proc dev sys; do
	if mountpoint -q "$ROOTFS_DIR/$d"; then
		die "$ROOTFS_DIR/$d 还挂着：先 sudo umount -l -R $ROOTFS_DIR/dev $ROOTFS_DIR/sys $ROOTFS_DIR/proc"
	fi
done

: "${ROOTFS_SIZE_MB:=6144}"   # 与 scripts/rootfs/lib.sh 保持一致
IMG="$OUT_DIR/gemini-rootfs.img"
TAR="$OUT_DIR/gemini-rootfs.tar.zst"

# sudo 的三种情形：口令在环境里（由 61-nextkde-bake.sh 传进来）→ askpass；
# 有终端 → 让 sudo 自己问；都没有 → 从 stdin 读。
if [ -n "${KOS_SUDO_PASSWORD:-}" ]; then
	askpass=$(mktemp)
	printf '#!/bin/sh\nprintf "%%s\\n" "$KOS_SUDO_PASSWORD"\n' > "$askpass"
	chmod +x "$askpass"
	export SUDO_ASKPASS="$askpass"
	SUDO=(sudo -A)
	trap 'rm -f "$askpass"' EXIT
elif [ -t 0 ]; then
	SUDO=(sudo)
else
	SUDO=(sudo -S -p '')
fi

log "需要 sudo：保留 $ROOTFS_DIR 里的属主和 setuid 位"
"${SUDO[@]}" -v || die "拿不到 sudo 权限"

# A tree that came out of 60-rootfs-inner.sh is owned by the build user and has
# no setuid bits (its last step chowns the whole tree so the artifacts stay
# deletable).  Packing that tree as-is produced an image whose sshd refused to
# start ("/usr/share/empty.sshd must be owned by root") and whose sudo was not
# setuid -- i.e. a board that boots to a black screen with a cursor and cannot be
# reached at all.  Restore ownership and the special bits first, then verify the
# image before anybody can flash it.
log "校正 $ROOTFS_DIR 的属主与 setuid/setgid 位"
"${SUDO[@]}" "$PROJECT_ROOT/tools/fix-rootfs-ownership.sh" "$ROOTFS_DIR" ||
	die "属主/setuid 校正失败：不要用这棵树打镜像"

log "打包 $ROOTFS_DIR → $IMG（${ROOTFS_SIZE_MB} MiB，label $ROOTFS_LABEL）"
"${SUDO[@]}" rm -f "$IMG"
"${SUDO[@]}" mke2fs -q -t ext4 -F -L "$ROOTFS_LABEL" \
	-E root_owner=0:0,lazy_itable_init=0,lazy_journal_init=0 \
	-d "$ROOTFS_DIR" "$IMG" "${ROOTFS_SIZE_MB}M"
"${SUDO[@]}" e2fsck -f -y "$IMG" >/dev/null 2>&1 || true

# Fail loudly instead of shipping an image that cannot be logged into.
"$PROJECT_ROOT/tools/check-image-ownership.sh" "$IMG" || die "镜像属主/setuid 校验失败"

log "打包 $ROOTFS_DIR → $TAR"
"${SUDO[@]}" tar -C "$ROOTFS_DIR" --numeric-owner -cf - . | zstd -f -T0 -6 -q -o "$TAR" -

# 还回给当前用户，方便删除/覆盖
"${SUDO[@]}" chown "$(id -u):$(id -g)" "$IMG" "$TAR"

# 每种桌面留一份归档，切桌面时不用重编（60-rootfs.sh 里同样的逻辑）
if [ "${DESKTOP:-none}" != none ]; then
	cp -f "$IMG" "$OUT_DIR/gemini-rootfs-$DESKTOP.img"
	log "归档：$OUT_DIR/gemini-rootfs-$DESKTOP.img"
fi

log "完成"
ls -lh "$IMG" "$TAR"
