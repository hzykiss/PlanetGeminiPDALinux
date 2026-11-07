#!/usr/bin/env bash
# 71-repack-rootfs.sh — 把现有的 $ROOTFS_DIR 重新打成 ext4 镜像和 tar.zst。
#
# 为什么需要它：`make rootfs-*` 会重建整套 rootfs（全量 30 分钟、增量也要几分钟），
# 而有些改动只是往已经建好的树里装东西（比如 scripts/61-nextkde-bake.sh 交叉编译
# NextKDE 直接装进去）。这时候只需要把树重新打包。
#
# 2026-11-08 起打包搬到 scripts/72-pack-rootfs.sh，在**原生 x86_64** 的一次性 alpine
# 容器里做（mke2fs + tar|zstd 与体系结构无关，qemu 里 371 s、原生 ~70 s），
# 因此**不再需要 sudo**，宿主也不必装 e2fsprogs。
#
# 用法：
#   make rootfs-repack
#   DESKTOP=nextkde ./scripts/71-repack-rootfs.sh
source "$(dirname "$0")/lib.sh"
[ -d "$ROOTFS_DIR/etc" ] || die "$ROOTFS_DIR 不存在；先跑 make rootfs-*"
exec bash "$(dirname "$0")/72-pack-rootfs.sh" "$@"
