#!/bin/bash
# 61-nextkde-bake.sh — 在主机上把 NextKDE 编译好，直接装进 rootfs。
#
# 为什么在这里编：镜像构建/打包都在 x86_64 主机上，用
# `docker --platform linux/arm64`（qemu 用户态模拟）跑 arm64 容器。内核走的是
# clang 原生交叉编译，但 NextKDE 是 Qt6/KF6 的 C++ 工程，交叉编译需要一整套
# aarch64 的 Qt/KF6 sysroot，所以只能在 arm64 环境里编——也就是这个 qemu
# 容器。一次约 30–60 分钟，一次性成本，换来：
#   * 设备首次开机不用编译（不用等、不用联网、不用在设备上装 gcc/go/cmake）；
#   * 镜像里可以完全不带工具链（省下约 1.5 GB，p29 只有 6 GB）。
#
# 用法（先做好 DESKTOP=nextkde 的 rootfs）：
#   make rootfs-nextkde
#   ./scripts/61-nextkde-bake.sh            # 编译并装进 out-gemini/rootfs
#   make arch-x25-spflash-nextkde           # 打包成刷机 zip
#
# 环境变量：NEXTKDE_REF（默认 main）、NEXTKDE_REPO、NEXTKDE_CACHE、
#           OUT_DIR、ROOT、NEXTKDE_BUILD_TYPE（默认 Release）
set -euo pipefail

PROJECT_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
OUT_DIR=${OUT_DIR:-$PROJECT_ROOT/out-gemini}
ROOT=${ROOT:-$OUT_DIR/rootfs}
REF=${NEXTKDE_REF:-main}
REPO=${NEXTKDE_REPO:-https://github.com/NextKde/NextKde.git}
CACHE=${NEXTKDE_CACHE:-$OUT_DIR/cache/NextKde}
BUILD_TYPE=${NEXTKDE_BUILD_TYPE:-Release}
IMAGE=${NEXTKDE_BAKE_IMAGE:-menci/archlinuxarm:latest}

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m!!!\033[0m %s\n' "$*" >&2; exit 1; }

[ -d "$ROOT/etc" ] || die "$ROOT 不存在；先跑 make rootfs-nextkde"
[ -x "$ROOT/usr/bin/quickshell" ] || die "rootfs 里没有 quickshell；DESKTOP 是不是没设成 nextkde？"

# --- 1. 在主机上取源码（主机有网，clone 比在 chroot 里做更可控）---------------
mkdir -p "$(dirname "$CACHE")"
if [ ! -d "$CACHE/.git" ]; then
	log "克隆 $REPO ($REF) 到 $CACHE"
	for i in 1 2 3; do
		rm -rf "$CACHE"
		git clone --depth 1 --branch "$REF" "$REPO" "$CACHE" && break
		log "clone 失败（第 $i 次），重试…"
		sleep 5
	done
	[ -d "$CACHE/.git" ] || die "克隆 NextKDE 源码失败"
else
	log "更新 $CACHE 到 $REF"
	git -C "$CACHE" fetch --depth 1 -q origin "$REF" && git -C "$CACHE" checkout -q FETCH_HEAD \
		|| log "更新失败，沿用现有工作区"
fi
log "源码版本：$(git -C "$CACHE" describe --always --dirty 2>/dev/null || echo unknown)"

# --- 2. 在 arm64 容器里 chroot 进 rootfs 编译并安装 ----------------------------
log "在 qemu arm64 容器里编译（Qt/KF6 工程，预计 30–60 分钟）"
cat > "$OUT_DIR/nextkde-bake-inner.sh" <<'INNER'
set -euo pipefail

# 构建期依赖：装进镜像临时用，最后会被撤掉
DEPS=(cmake ninja gcc go patchelf extra-cmake-modules gettext qt6-tools)

echo "[bake] 安装构建依赖"
pacman -Sy --noconfirm --needed --disable-download-timeout \
	--disable-sandbox "${DEPS[@]}" >/dev/null

echo "[bake] 拷贝源码"
install -d -o gemini -g gemini /home/gemini/.local/src
rm -rf /home/gemini/.local/src/NextKde
cp -a /nk /home/gemini/.local/src/NextKde
rm -rf /home/gemini/.local/src/NextKde/.git
chown -R gemini:gemini /home/gemini/.local/src

echo "[bake] kosctl install（KOS_SKIP_SYSTEMD=1，单元稍后由镜像启用）"
su -s /bin/bash gemini -c "cd \$HOME/.local/src/NextKde && \
	KOS_SKIP_SYSTEMD=1 KOS_BUILD_TYPE=${NEXTKDE_BUILD_TYPE:-Release} \
	./tools/kosctl install" 2>&1 | tail -40

echo "[bake] 校验产物"
test -x /home/gemini/.local/libexec/kos-platform || { echo "[bake] 缺 kos-platform"; exit 1; }
ls -1 /home/gemini/.local/share/ 2>/dev/null | head
test -f /home/gemini/.config/systemd/user/kos-shell.service || { echo "[bake] 缺 kos-shell.service"; exit 1; }

echo "[bake] 启用用户单元（会话起来就自动跑 shell）"
install -d -o gemini -g gemini /home/gemini/.config/systemd/user/default.target.wants
for u in kos-platform kos-data kos-shell; do
	ln -sf "../$u.service" "/home/gemini/.config/systemd/user/default.target.wants/$u.service"
done

echo "[bake] 撤掉构建依赖、清理缓存"
pacman -Rns --noconfirm --noprogressbar "${DEPS[@]}" >/dev/null 2>&1 || \
	echo "[bake] 有些包被其他依赖占用，保留"
rm -rf /home/gemini/.local/src/NextKde \
	/home/gemini/.cache/go-build /home/gemini/.cache/pip \
	/root/.cache/go-build /tmp/go-build* 2>/dev/null || true
pacman -Scc --noconfirm >/dev/null 2>&1 || true

echo "[bake] 完成"
INNER

docker run --rm --privileged --platform linux/arm64 \
	-v "$OUT_DIR:/out" \
	-v "$CACHE:/nk:ro" \
	-v "$OUT_DIR/nextkde-bake-inner.sh:/bake-inner.sh:ro" \
	-e NEXTKDE_BUILD_TYPE="$BUILD_TYPE" \
	"$IMAGE" /bin/bash -c '
		set -euo pipefail
		ROOT=/out/rootfs
		# chroot 里要能联网（pacman / Go 模块），沿用容器的 resolv.conf
		cp /etc/resolv.conf "$ROOT/etc/resolv.conf" 2>/dev/null || true
		mount -t proc proc "$ROOT/proc" 2>/dev/null || true
		mount --rbind /dev "$ROOT/dev" 2>/dev/null || true
		mount --rbind /sys "$ROOT/sys" 2>/dev/null || true
		mkdir -p "$ROOT/out"
		cp /bake-inner.sh "$ROOT/bake-inner.sh"
		chroot "$ROOT" /bin/bash /bake-inner.sh
		rc=$?
		umount -Rf "$ROOT/dev" 2>/dev/null || true
		umount -Rf "$ROOT/sys" 2>/dev/null || true
		umount -f "$ROOT/proc" 2>/dev/null || true
		rm -f "$ROOT/bake-inner.sh"
		exit $rc
	'

# --- 3. 标记 + 收尾 -----------------------------------------------------------
install -d "$ROOT/var/lib/gemini"
date -u +%FT%TZ > "$ROOT/var/lib/gemini/nextkde.prebaked"
chmod 644 "$ROOT/var/lib/gemini/nextkde.prebaked"
rm -f "$OUT_DIR/nextkde-bake-inner.sh"
log "NextKDE 已预编译进 $ROOT（标记 var/lib/gemini/nextkde.prebaked）"
log "下一步：make arch-x25-spflash-nextkde"
