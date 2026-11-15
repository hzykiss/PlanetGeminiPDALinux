#!/usr/bin/env bash
# Build a minimal but usable Arch Linux ARM rootfs for the Gemini PDA.
#
# The heavy lifting happens inside an arm64 container so that pacman and
# package scripts run natively (Docker + qemu-user binfmt on x86_64 hosts).
source "$(dirname "$0")/lib.sh"
ensure_dirs
require_docker

# Make sure the host can execute arm64 containers.
if ! docker run --rm --platform linux/arm64 alpine:latest true >/dev/null 2>&1; then
	log "registering qemu-user binfmt handlers for arm64"
	docker run --rm --privileged multiarch/qemu-user-static --reset -p yes >/dev/null
fi

TARBALL="$CACHE_DIR/$(basename "$ROOTFS_TARBALL_URL")"
if [ ! -s "$TARBALL" ]; then
	log "downloading Arch Linux ARM rootfs tarball"
	curl -fL --retry 3 -o "$TARBALL.part" "$ROOTFS_TARBALL_URL"
	mv "$TARBALL.part" "$TARBALL"
fi

KVER="$(cat "$OUT_DIR/kernel-release.txt" 2>/dev/null || kernel_version)"
[ -n "$KVER" ] || die "kernel release unknown; run 'make kernel' first"
[ -d "$MODULES_DIR/lib/modules/$KVER" ] || die "kernel modules missing; run 'make modules' first"

mkdir -p "$ROOTFS_DIR"
OVERLAY_DIR="${OVERLAY_DIR:-rootfs/overlay}"

# 桌面相关的差异都在 scripts/rootfs/desktops/<DESKTOP>.sh 里；build.sh 只放
# "所有镜像共用"的流程。DESKTOP=none 时不装图形栈。
[ -f "scripts/rootfs/desktops/${DESKTOP:-none}.sh" ] || \
	die "没有桌面脚本 scripts/rootfs/desktops/${DESKTOP:-none}.sh（可用：$(ls scripts/rootfs/desktops | sed 's/\.sh$//' | grep -v common | tr '\n' ' ')）"

: "${ROOTFS_SIZE_MB:=6144}"   # 与 scripts/rootfs/lib.sh 保持一致
if [ "${ROOTFS_REUSE:-${REUSE:-0}}" = 1 ]; then
	log "增量构建：复用 $OUT_DIR/cache/rootfs-base-${DESKTOP:-none}.tar.zst（跳过 pacman 装包 / TouchpadEmulator / yay+pi）"
fi
log "building rootfs in arm64 container (DESKTOP=${DESKTOP:-none})"
stage "arm64 容器：装包 + overlay + 配置 + 打包（qemu，慢）"
beat_start "rootfs 构建中（arm64 容器）" \
	'echo "$(ls "$ROOTFS_DIR/var/lib/pacman/local" 2>/dev/null | wc -l) 个包"' 5
# 厂商 DSP 固件不进仓库（授权问题），构建时从宿主家目录挂进去；没有就跳过。
WIFI_MOUNT=""
if compgen -G "$HOME/.pi/agent/.secrets/wifi/*.nmconnection" >/dev/null 2>&1; then
	WIFI_MOUNT="-v $HOME/.pi/agent/.secrets/wifi:/secrets/wifi:ro"
	log "WiFi：把 ~/.pi/agent/.secrets/wifi 里的 $(ls "$HOME/.pi/agent/.secrets/wifi"/*.nmconnection | wc -l) 个档案烤进镜像"
else
	log "WiFi：没有 ~/.pi/agent/.secrets/wifi 档案，镜像不含 WiFi 密码"
fi

GNSS_MOUNT="" GNSS_ENV=""
if [ -f "$HOME/gemini-gnss/dsp-image.bin" ]; then
	GNSS_MOUNT="-v $HOME/gemini-gnss:/gnss:ro"
	GNSS_ENV="-e GNSS_IMAGE=/gnss/dsp-image.bin"
	log "GNSS：把 $HOME/gemini-gnss/dsp-image.bin 一起烤进镜像"
	# 内核固件（header + 镜像）在宿主拼，容器里没有 python3。
	mkdir -p "$PWD/$OUT_DIR"
	if python3 "$PWD/tools/gnss-dsp-firmware.py" \
	     "$PWD/$OUT_DIR/gnss_dsp_6797.bin" >/dev/null 2>&1; then
		log "GNSS：内核固件 gnss_dsp_6797.bin 已生成（$(stat -c %s \
			"$PWD/$OUT_DIR/gnss_dsp_6797.bin") 字节）"
	else
		log "GNSS：内核固件拼装失败（tools/gnss-dsp-firmware.py）"
	fi
else
	log "GNSS：宿主没有 ~/gemini-gnss/dsp-image.bin，镜像不带数据面（gemini-gnss provision 可补）"
fi

FM_MOUNT="" FM_ENV=""
if [ -f "$HOME/gemini-fm/mt6631_fm_v1_patch.bin" ] && \
   [ -f "$HOME/gemini-fm/mt6631_fm_v1_coeff.bin" ]; then
	FM_MOUNT="-v $HOME/gemini-fm:/fm:ro"
	FM_ENV="-e FM_FIRMWARE_DIR=/fm"
	log "FM：把 $HOME/gemini-fm 里的 MT6631 补丁/系数固件烤进镜像"
else
	log "FM：宿主没有 ~/gemini-fm 固件，镜像不带 FM 数据面（驱动器会报 -ENOENT）"
fi

# SPM PCM 程序（厂商固件，不进仓库）：mem 挂起要跑 pcm_suspend.bin，另外两张
# 只给 mt6797-spm 的只读诊断用。容器里没有这些文件，先在宿主拷到 /out。
SPM_PCM_DIR="${SPM_PCM_DIR:-$HOME/gemini-spm}"
mkdir -p "$PWD/$OUT_DIR"
spm_pcm=0
for f in pcm_suspend.bin pcm_sodi.bin pcm_deepidle.bin; do
	if [ -f "$SPM_PCM_DIR/$f" ]; then
		install -m644 "$SPM_PCM_DIR/$f" "$PWD/$OUT_DIR/$f"
		spm_pcm=$((spm_pcm + 1))
	fi
done
if [ "$spm_pcm" -gt 0 ]; then
	log "SPM：把 $SPM_PCM_DIR 里的 $spm_pcm 张 PCM 程序烤进镜像"
else
	log "SPM：宿主没有 $SPM_PCM_DIR/pcm_suspend.bin，mem 挂起模块会报 -ENOENT"
fi

VAPKG_MOUNT=""
mkdir -p "$PWD/out-gemini/libva"
if [ -f "$PWD/tools/build-libva-v4l2-request.sh" ]; then
	if [ ! -x "$PWD/out-gemini/libva/v4l2_request_drv_video.so" ] && \
	   [ ! -f "$PWD/out-gemini/libva/v4l2_request_drv_video.so" ]; then
		log "libva：宿主交叉编译 v4l2_request_drv_video.so（VA-API 后端）"
		bash "$PWD/tools/build-libva-v4l2-request.sh" --stage >/dev/null 2>&1 || \
			log "libva：编译失败，镜像里不带 VA-API 后端"
	fi
	if [ -f "$PWD/out-gemini/libva/v4l2_request_drv_video.so" ]; then
		VAPKG_MOUNT="-v $PWD/out-gemini/libva:/vapkg:ro"
	fi
fi

docker run --rm --privileged --platform linux/arm64 \
	-e KVER="$KVER" \
	-e HOST_UID="$(id -u)" \
	-e HOST_GID="$(id -g)" \
	-e ROOTFS_SIZE_MB="$ROOTFS_SIZE_MB" \
	-e DESKTOP="${DESKTOP:-none}" \
	-e KDE="${KDE:-0}" \
	-e ROOTFS_LABEL="$ROOTFS_LABEL" \
	-e ALARM_MIRROR="${ALARM_MIRROR:-}" \
	-e WS_THEME="${WS_THEME:-1}" \
	-e GEMINI_SHELL_EXTRAS="${GEMINI_SHELL_EXTRAS:-1}" \
	-e ROOTFS_REUSE="${ROOTFS_REUSE:-${REUSE:-0}}" \
	-e PACK_ON_HOST="$([ "${ROOTFS_PACK:-host}" = container ] && echo 0 || echo 1)" \
	-e ROOTFS_REUSE_FORCE="${ROOTFS_REUSE_FORCE:-0}" \
	-e PI_API_KEY_ENV="${PI_API_KEY_ENV:-DEEPSEEK_API_KEY}" \
	-e TARBALL_NAME="$(basename "$TARBALL")" \
	-v "$PWD/$OUT_DIR:/out" \
	-v "$PWD/$OVERLAY_DIR:/overlay:ro" \
	-v "$PWD/sources/linux-gemini:/src:ro" \
	-v "$PWD/tools:/tools:ro" \
	-v "$PWD/rootfs/desktop-configs:/desktop-configs:ro" \
	-v "$PWD/docs:/docs:ro" \
	-v "$PWD/scripts/60-rootfs-inner.sh:/inner.sh:ro" \
	-v "$PWD/scripts/rootfs:/scripts/rootfs:ro" \
	-v "$PWD/scripts/lib-progress.sh:/lib-progress.sh:ro" \
	-v "$HOME/.pi/agent/.secrets/pi:/secrets/pi:ro" \
	${GNSS_MOUNT} ${GNSS_ENV} ${FM_MOUNT} ${FM_ENV} ${WIFI_MOUNT} ${VAPKG_MOUNT} \
	"$DOCKER_ARM_IMAGE" /bin/bash /inner.sh
_rc=$?
beat_stop
[ "$_rc" = 0 ] || die "rootfs 构建失败（退出码 $_rc）"

# 打包（mke2fs + tar.zst）默认在原生 x86_64 容器里做：同样一棵树，qemu 里 371 s，
# 宿主原生 ~70 s。ROOTFS_PACK=container 时容器内已经打好了，这里跳过。
if [ "${ROOTFS_PACK:-host}" != container ]; then
	stage "宿主打原生打包（mke2fs + tar.zst）"
	beat_start "原生打包" 'echo "rootfs $(du -sm "$ROOTFS_DIR" 2>/dev/null | cut -f1) MB"'
	DESKTOP="${DESKTOP:-none}" \
		ROOTFS_UPDATE_BASE="$([ "${ROOTFS_REUSE:-${REUSE:-0}}" = 1 ] && echo 0 || echo 1)" \
		bash scripts/72-pack-rootfs.sh
	beat_stop
fi

# Keep one image per desktop flavour: every build overwrites the generic
# gemini-rootfs.img, and rebuilding a flavour takes ~30 min (qemu + mke2fs), so
# switching desktops is much cheaper if the images are archived.
if [ "${DESKTOP:-none}" != none ] && [ -f "$OUT_DIR/gemini-rootfs.img" ]; then
	cp -f "$OUT_DIR/gemini-rootfs.img" "$OUT_DIR/gemini-rootfs-$DESKTOP.img"
	log "archived $OUT_DIR/gemini-rootfs-$DESKTOP.img"
	progress_summary
fi

log "rootfs built: $ROOTFS_DIR"
du -sh "$ROOTFS_DIR" 2>/dev/null || true
