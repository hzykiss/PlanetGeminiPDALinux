#!/bin/bash
# scripts/60-rootfs-inner.sh -- 容器内入口（由 scripts/60-rootfs.sh 以 /inner.sh 挂载执行）。
#
# 真正的构建逻辑已经按层拆开：
#   scripts/rootfs/lib.sh                 公共函数（stage/日志/in_root/pacman/单元/文件）
#   scripts/rootfs/build.sh               公共阶段 1..11（所有桌面共享）
#   scripts/rootfs/desktops/<flavour>.sh  单个桌面的差异（包、会话、配置、单元）
#
# 这个文件保持很薄：mount 进来之后只负责 source。这样"改 NextKDE 只动
# desktops/nextkde.sh"成立，不会再出现一处改动顺带影响所有桌面的事故
# （2026-11-06 的 kactivitymanagerd 掩码就是这样把 KDE 镜像搞黑的）。
set -euo pipefail

[ -r /scripts/rootfs/build.sh ] || {
	echo "缺少 /scripts/rootfs/build.sh（检查 scripts/60-rootfs.sh 的 -v 挂载）" >&2
	exit 1
}
exec /bin/bash /scripts/rootfs/build.sh
