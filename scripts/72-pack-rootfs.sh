#!/usr/bin/env bash
# 72-pack-rootfs.sh — 把 $ROOTFS_DIR 打成 ext4 镜像 + tar.zst，**在原生 x86_64 容器里**。
#
# 为什么不再在 arm64 容器里打包（2026-11-08 实测）：
#   同样一棵 5.0 GB / ~90 万文件的树，
#     arm64 容器（qemu-user，每个文件多几次 syscall）：mke2fs + tar|zstd = 371 s
#     原生 x86_64：                                   mke2fs 35 s + tar|zstd 34 s ≈ 70 s
#   打包本身跟体系结构毫无关系（都只是往镜像文件里写 inode 和数据），所以搬到一个
#   一次性的 alpine 容器里跑：不需要 sudo（容器里就是 root），宿主也不用装 e2fsprogs。
#
# 需要做的三件事，和以前完全一样：
#   1. 校正属主与 setuid 位（tools/fix-rootfs-ownership.sh）—— 树是上一次构建收尾
#      chown 成宿主 uid 的，直接打包会得到 sshd 起不来的镜像；
#   2. mke2fs -d + e2fsck；
#   3. tar | zstd -6 -T0（scripts/70-assemble.sh 和 rootfs.base 缓存要用）。
#
# 用法：
#   scripts/72-pack-rootfs.sh                       # 打包 out-gemini/rootfs
#   ROOTFS_UPDATE_BASE=1 scripts/72-pack-rootfs.sh  # 顺便刷新增量构建的起点缓存
#   SKIP_TAR=1 ...                                  # 只出 img（调试）
#   ROOTFS_PACK=container                           # 回退到旧的容器内打包（见 60-rootfs.sh）
set -euo pipefail
source "$(dirname "$0")/lib.sh"
ensure_dirs

: "${ROOTFS_SIZE_MB:=6144}"
# tar.zst 只有两个用途：打包成刷机 zip（scripts/70/79）和"增量构建的起点缓存"。
# 默认不再每次都压（1.5 GB，34 s 纯浪费）：
#   * 全量构建（ROOTFS_UPDATE_BASE=1）要刷新缓存 → 压；
#   * MAKE_TARBALL=1 显式要 → 压；
#   * 其它情况（REUSE 构建）→ 跳过，需要时 make tar 或 MAKE_TARBALL=1。
: "${MAKE_TARBALL:=0}"
if [ -z "${SKIP_TAR:-}" ]; then
	if [ "$MAKE_TARBALL" = 1 ] || [ "${ROOTFS_UPDATE_BASE:-0}" = 1 ]; then
		SKIP_TAR=0
	else
		SKIP_TAR=1
	fi
fi
: "${ROOTFS_PACKER_IMAGE:=gemini-packer:latest}"
[ -d "$ROOTFS_DIR/etc" ] || die "$ROOTFS_DIR 不存在；先跑 make rootfs-*"

# chroot 进去装过东西之后 /proc /dev /sys 可能还挂着；那样 mke2fs -d 会把
# auxv 之类的假文件也拷进去（或者干脆失败），必须要求先卸掉。
for d in proc dev sys; do
	if mountpoint -q "$ROOTFS_DIR/$d"; then
		die "$ROOTFS_DIR/$d 还挂着：先 sudo umount -l -R $ROOTFS_DIR/dev $ROOTFS_DIR/sys $ROOTFS_DIR/proc"
	fi
done

# 打包容器（一次性镜像，23 MB）：alpine + e2fsprogs + zstd + GNU tar/find。
if ! docker image inspect "$ROOTFS_PACKER_IMAGE" >/dev/null 2>&1; then
	log "构建打包容器 $ROOTFS_PACKER_IMAGE（只需一次）"
	# 必须显式 --platform linux/amd64：本机同时装着 arm64v8/alpine，
	# `alpine:latest` 这个标签曾经被 arm64 变体占住（那样打包会悄悄跑 qemu，白慢 5 倍）。
	docker build --platform linux/amd64 -q -t "$ROOTFS_PACKER_IMAGE" - <<'DOCKERFILE' >/dev/null ||
FROM alpine:latest
RUN apk add --no-cache e2fsprogs zstd tar findutils coreutils gawk bash gzip python3
DOCKERFILE
		docker image inspect "$ROOTFS_PACKER_IMAGE" >/dev/null 2>&1 ||
			die "打包容器构建失败（离线？）。可以 ROOTFS_PACK=container 回退到容器内打包"
fi

# 镜像存在不代表它跟得上 Dockerfile：改过 apk 列表（2026-11-09 加了 python3 才能跑
# 权限体检）后，老镜像会让打包在最后一步突然 "python3: command not found" 而失败。
# 所以每次核对一下工具齐不齐，缺了就 --no-cache 重建一次（约 15 s）。
packer_missing=$(docker run --rm --platform linux/amd64 "$ROOTFS_PACKER_IMAGE" sh -c '
	for t in mke2fs e2fsck zstd tar python3; do
		command -v "$t" >/dev/null 2>&1 || echo -n "$t "
	done' 2>/dev/null || echo "docker")
if [ -n "${packer_missing// /}" ]; then
	log "打包容器缺工具（${packer_missing:-docker}），重建 $ROOTFS_PACKER_IMAGE"
	docker build --no-cache --platform linux/amd64 -q -t "$ROOTFS_PACKER_IMAGE" - <<'DOCKERFILE' >/dev/null ||
FROM alpine:latest
RUN apk add --no-cache e2fsprogs zstd tar findutils coreutils gawk bash gzip python3
DOCKERFILE
		die "打包容器重建失败（离线？）。可以 ROOTFS_PACK=container 回退到容器内打包"
fi

log "打包 $ROOTFS_DIR → $(basename "$OUT_DIR")/gemini-rootfs.img（${ROOTFS_SIZE_MB} MiB，label $ROOTFS_LABEL）"
docker run --rm --privileged --platform linux/amd64 -i \
	-e ROOTFS_SIZE_MB="$ROOTFS_SIZE_MB" \
	-e ROOTFS_LABEL="$ROOTFS_LABEL" \
	-e ROOTFS_SUBDIR="$(basename "$ROOTFS_DIR")" \
	-e HOST_UID="${SUDO_UID:-$(id -u)}" -e HOST_GID="${SUDO_GID:-$(id -g)}" \
	-e SKIP_TAR="${SKIP_TAR:-0}" \
	-e SKIP_TRIM="${SKIP_TRIM:-0}" \
	-v "$PWD/$OUT_DIR:/out" \
	-v "$PWD/tools:/tools:ro" \
	"$ROOTFS_PACKER_IMAGE" bash -s <<'EOS'
set -e
cd /out
tree="/out/${ROOTFS_SUBDIR}"

# 1. 属主 + setuid（这一步以前要宿主的 sudo，现在容器里就是 root）
/tools/fix-rootfs-ownership.sh "$tree" --quiet

# 1b. 全量对比 pacman mtree：任何"该带 setuid 却没了"或"该是 root 属主却不是"的
#     文件都必须在这里拦住。2026-11-09 的教训是 unix_chkpwd(6755) 掉了 setuid，
#     系统照样开机，只是**锁屏输正确密码永远失败**——这种问题只有在打包时用
#     mtree 逐条核对才能发现（fix-rootfs-ownership.sh 里的硬编码断言覆盖不到）。
if [ -x /tools/audit-package-permissions.py ] && command -v python3 >/dev/null 2>&1; then
	python3 /tools/audit-package-permissions.py --root "$tree" --only-setid ||
		{ echo "[pack] ERROR: 权限体检发现致命问题（见上），拒绝打包" >&2; exit 1; }
else
	echo "[pack] 警告：没有 python3 或 tools/audit-package-permissions.py，跳过权限体检" >&2
	# 退一步也要挡住最要命的一类：setuid 位丢了
	bad=$(find "$tree/usr/bin" -maxdepth 1 -name unix_chkpwd -printf '%m\n' 2>/dev/null)
	case "$bad" in 6755) : ;; *) echo "[pack] ERROR: unix_chkpwd 不是 6755（实际 ${bad:-缺}）" >&2; exit 1 ;; esac
fi

# 1c. "装机包自带但用不到"的裁剪（locale/man/info/doc/Oxygen 图标/AppStream，
#     2026-11-07 实测清掉 780 MiB）。以前在 arm64/qemu 容器里删这几十万个文件，
#     光 rm 就要一两分钟；这里挪到**原生** x86 容器，几秒（2026-11-18）。
#     cleanup 侧的 build.sh 保留同名函数与调用注释，改动时两边一起改。
trim_junk() {
	tree="${1:?}"
	[ -d "$tree/usr/share/locale" ] && find "$tree/usr/share/locale" -mindepth 1 -maxdepth 1 \
		-type d ! -name 'zh*' ! -name 'en*' -exec rm -rf {} + 2>/dev/null || true
	for d in man info doc; do
		[ -d "$tree/usr/share/$d" ] && find "$tree/usr/share/$d" -mindepth 1 -maxdepth 1 \
			-exec rm -rf {} + 2>/dev/null || true
	done
	rm -rf "$tree/usr/share/icons/oxygen" "$tree"/usr/share/icons/Oxygen_* \
	       "$tree/usr/share/swcatalog" 2>/dev/null || true
	echo "[pack] trimmed: locales(除 zh/en)/man/info/doc/Oxygen 图标/AppStream"
}
if [ "${SKIP_TRIM:-0}" != 1 ]; then
	trim_junk "$tree"
fi

# 2. ext4
rm -f gemini-rootfs.img
mke2fs -q -t ext4 -F -L "$ROOTFS_LABEL" \
	-E root_owner=0:0,lazy_itable_init=0,lazy_journal_init=0 \
	-d "$tree" gemini-rootfs.img "${ROOTFS_SIZE_MB}M"
e2fsck -f -y gemini-rootfs.img >/dev/null 2>&1 || true

# 3. tar.zst（scripts/70-assemble.sh 与 rootfs.base 缓存用）
if [ "${SKIP_TAR}" != 1 ]; then
	tar -C "$tree" --numeric-owner -cf - . | zstd -f -T0 -6 -q -o gemini-rootfs.tar.zst -
fi

# 树与产物交回宿主用户，产物照样可删
chown -R "$HOST_UID:$HOST_GID" "$tree" 2>/dev/null || true
chown "$HOST_UID:$HOST_GID" gemini-rootfs.img gemini-rootfs.tar.zst 2>/dev/null || true
EOS

# Fail loudly instead of shipping an image that cannot be logged into.
"$PROJECT_ROOT/tools/check-image-ownership.sh" "$OUT_DIR/gemini-rootfs.img" ||
	die "镜像属主/setuid 校验失败"

# 增量构建的起点缓存：一次全量构建的成品树（带正确属主与 setuid），下次
# `make rootfs-<flavour> REUSE=1` 直接解它。hash 覆盖"决定镜像里装了什么"的输入，
# 对不上就强制全量（改包列表却复用会得到少装了包的镜像）。
if [ "${ROOTFS_UPDATE_BASE:-0}" = 1 ]; then
	flavour="${DESKTOP:-none}"
	base="$OUT_DIR/cache/rootfs-base-$flavour.tar.zst"
	kver="$(cat "$OUT_DIR/kernel-release.txt" 2>/dev/null || kernel_version)"
	mkdir -p "$OUT_DIR/cache"
	cp -f "$OUT_DIR/gemini-rootfs.tar.zst" "$base"
	{ echo "kver $kver"; echo "desktop $flavour"
	  cat scripts/rootfs/desktops/*.sh
	  cat scripts/rootfs/build.sh scripts/rootfs/lib.sh
	} | sha256sum | cut -d' ' -f1 > "$OUT_DIR/cache/rootfs-base-$flavour.meta"
	log "增量构建缓存：$base（$(du -h "$base" | cut -f1)）"
fi

ls -lh "$OUT_DIR/gemini-rootfs.img" "$OUT_DIR/gemini-rootfs.tar.zst" 2>/dev/null || true
