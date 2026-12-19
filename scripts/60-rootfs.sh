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

# Windows 上检出仓库（core.symlinks=false，drvfs 无 metadata）会把 50 个符号链接
# 写成文本文件、把每个文件报成 0777。容器里 `cp -a /overlay/.` 照原样搬进镜像后：
# systemd 认为所有 gemini-* 单元是 disabled（触摸板模拟、USB gadget 全部不启动），
# sudo 又因为 /etc/sudoers.d/10-wheel 是 0777 而忽略它。构建前统一修一次。
bash "$PWD/tools/fix-overlay-fidelity.sh" --quiet \
	"$OVERLAY_DIR" rootfs/desktop-configs || die "overlay 权限/符号链接修复失败"

# 桌面相关的差异都在 scripts/rootfs/desktops/<DESKTOP>.sh 里；build.sh 只放
# "所有镜像共用"的流程。DESKTOP=none 时不装图形栈。
[ -f "scripts/rootfs/desktops/${DESKTOP:-none}.sh" ] || \
	die "没有桌面脚本 scripts/rootfs/desktops/${DESKTOP:-none}.sh（可用：$(ls scripts/rootfs/desktops | sed 's/\.sh$//' | grep -v common | tr '\n' ' ')）"

: "${ROOTFS_SIZE_MB:=6144}"   # 与 scripts/rootfs/lib.sh 保持一致

# 默认走增量：只要"上次全量构建的基线缓存"与本次构建输入完全一致，就复用
# （跳过 pacman -Syu / 装包 / TouchpadEmulator / yay+pi，全量 26-51 min → 4-12 min）。
# 判据与 scripts/rootfs/build.sh 的 build_inputs_hash() 完全一致：
#   kver + desktop + 所有 desktops/*.sh + build.sh + lib.sh 的内容哈希。
# 任何一项变了（包列表、桌面脚本、构建脚本、内核版本）就自动全量，不会拿旧树凑。
#   make rootfs-kde FULL=1   # 强制全量（要最新软件包时用）
#   make rootfs-kde REUSE=0  # 同上（显式关掉增量）
if [ -z "${REUSE:-}" ] && [ "${FULL:-0}" != 1 ]; then
	_base="$OUT_DIR/cache/rootfs-base-${DESKTOP:-none}.tar.zst"
	_meta="$OUT_DIR/cache/rootfs-base-${DESKTOP:-none}.meta"
	if [ -s "$_base" ] && [ -s "$_meta" ]; then
		_want="$( { echo "kver $KVER"; echo "desktop ${DESKTOP:-none}"
		            cat scripts/rootfs/desktops/*.sh
		            cat scripts/rootfs/build.sh scripts/rootfs/lib.sh; } |
		          sha256sum | cut -d' ' -f1 )"
		if [ "$_want" = "$(cat "$_meta")" ]; then
			REUSE=1
			log "默认增量构建：复用基线 $(du -h "$_base" | cut -f1)（$(date -r "$_meta" '+%m-%d %H:%M') 的全量产物）；要全量请 FULL=1"
			log "注意：增量构建不会 pacman -Syu，软件包停在那次全量的版本"
		else
			log "基线缓存与当前构建输入不一致（包列表/桌面脚本/构建脚本/内核版本变了）→ 自动全量构建"
		fi
	fi
fi
if [ "${ROOTFS_REUSE:-${REUSE:-0}}" = 1 ]; then
	log "增量构建：复用 $OUT_DIR/cache/rootfs-base-${DESKTOP:-none}.tar.zst（跳过 pacman 装包 / TouchpadEmulator / yay+pi）"
fi

# yay 的 pacman 包在宿主上预制（tools/build-yay-pkg.sh，0.5 s；从 GitHub release 下
# 预编译二进制，不走 AUR clone、不用 qemu）。镜像里的 stage 8 直接 pacman -U，
# 这样"宿主连不上 AUR → 镜像悄悄少装 yay+pi"就不再见。
# powerlevel10k 在容器里 `git clone` 要十几分钟（qemu 里 git 很慢，2026-11-18 实测
# shell extras 阶段 1242 s，几乎全在这里）。宿主上克隆一次（钉提交），容器只做
# 文件拷贝（emu 下几千个文件约十几秒）。
P10K_MOUNT=""
P10K_SHA="d05a1b00f9a61f9578bf9dc19b8451942dde8734"
if [ "${GEMINI_SHELL_EXTRAS:-1}" = 1 ]; then
	p10k="$PWD/$OUT_DIR/cache/p10k"
	if [ ! -d "$p10k/.git" ]; then
		log "powerlevel10k：宿主克隆（一次即可，$P10K_SHA）"
		rm -rf "$p10k"
		git clone -q --filter=blob:none https://github.com/romkatv/powerlevel10k "$p10k" 2>/dev/null || true
	fi
	if [ -d "$p10k/.git" ]; then
		git -C "$p10k" cat-file -e "$P10K_SHA^{commit}" 2>/dev/null || \
			git -C "$p10k" fetch -q origin 2>/dev/null || true
		if git -C "$p10k" checkout -q "$P10K_SHA" 2>/dev/null; then
			P10K_MOUNT="-v $p10k:/p10k-src:ro"
		else
			warn "powerlevel10k 检出 $P10K_SHA 失败，容器里会走老路 clone"
		fi
	else
		warn "powerlevel10k 宿主克隆失败（没网？），容器里会走老路 clone"
	fi
fi

PKGCACHE_MOUNT=""
if [ "${SKIP_YAY:-0}" != 1 ]; then
	# 占位包（裁剪掉的大包，provides 同一个名字，见 tools/build-stub-pkg.sh）
	bash "$PWD/tools/build-stub-pkg.sh" qt6-webengine-stub qt6-webengine \
		'qt6-webengine 占位（只有 fcitx5 词库管理 GUI 需要，构建时已裁掉）' \
		>/dev/null 2>&1 || true
	if bash "$PWD/tools/build-yay-pkg.sh" >/dev/null 2>&1; then
		PKGCACHE_MOUNT="-v $PWD/$OUT_DIR/cache/pkgs:/pkgcache:ro"
	else
		log "yay 包预制失败（GitHub 也不通？）——stage 8 会退回 AUR 老路"
	fi
fi
log "building rootfs in arm64 container (DESKTOP=${DESKTOP:-none})"
stage "arm64 容器：装包 + overlay + 配置 + 打包（qemu，慢）"
beat_start "rootfs 构建中（arm64 容器）" \
	'echo "$(ls "$ROOTFS_DIR/var/lib/pacman/local" 2>/dev/null | wc -l) 个包"' 5
# 厂商 DSP 固件随仓库维护（vendor-blobs/），兼容旧的宿主家目录；没有就跳过。
WIFI_MOUNT=""
if compgen -G "$HOME/.pi/agent/.secrets/wifi/*.nmconnection" >/dev/null 2>&1; then
	WIFI_MOUNT="-v $HOME/.pi/agent/.secrets/wifi:/secrets/wifi:ro"
	log "WiFi：把 ~/.pi/agent/.secrets/wifi 里的 $(ls "$HOME/.pi/agent/.secrets/wifi"/*.nmconnection | wc -l) 个档案烤进镜像"
else
	log "WiFi：没有 ~/.pi/agent/.secrets/wifi 档案，镜像不含 WiFi 密码"
fi

# 厂商私有件（FM / GNSS / SPM 共 6 个文件）随仓库维护：二进制放在 vendor-blobs/，
# 同目录 README.md 是清单（文件名 + 字节数 + sha256）。
#
# 查找顺序（第一个存在的赢）：
#   1. $VENDOR_BLOBS（显式指定，可指向任何地方，包括另一个仓库）
#   2. $PROJECT_ROOT/vendor-blobs（约定位置，.gitignore 里排除）
#   3. 旧的 ~/gemini-fm、~/gemini-gnss、~/gemini-spm（兼容老构建机）
#
# 2026-11-22 的教训：这些文件原来只放在构建机家目录，目录一没了，
# 连续几次重建就悄悄少掉 FM / GNSS 数据面 / SPM 挂起三样功能，直到用户发现
# FM 不能用才暴露。所以现在有约定位置 + 清单校验 + make status 报缺。
VENDOR_BLOBS="${VENDOR_BLOBS:-}"
if [ -z "$VENDOR_BLOBS" ]; then
	for _vb in "$PROJECT_ROOT/vendor-blobs" "$PWD/vendor-blobs"; do
		if [ -d "$_vb" ]; then
			VENDOR_BLOBS="$_vb"
			break
		fi
	done
fi
vb_fm=""; vb_gnss=""; vb_spm=""
if [ -n "$VENDOR_BLOBS" ]; then
	vb_fm="$VENDOR_BLOBS/fm"
	vb_gnss="$VENDOR_BLOBS/gnss"
	vb_spm="$VENDOR_BLOBS/spm"
	[ -f "$vb_gnss/dsp-image.bin" ] || vb_gnss="$HOME/gemini-gnss"
	compgen -G "$vb_fm/mt6631_fm_v1_*.bin" >/dev/null 2>&1 || vb_fm="$HOME/gemini-fm"
	[ -f "$vb_spm/pcm_suspend.bin" ] || vb_spm="$HOME/gemini-spm"
	log "厂商私有件：$VENDOR_BLOBS（缺失则各自回落到 ~/gemini-*）"
else
	vb_fm="$HOME/gemini-fm"
	vb_gnss="$HOME/gemini-gnss"
	vb_spm="$HOME/gemini-spm"
	log "厂商私有件：没有 vendor-blobs/，回落到 ~/gemini-{fm,gnss,spm}"
fi

GNSS_MOUNT="" GNSS_ENV=""
if [ -f "$vb_gnss/dsp-image.bin" ]; then
	GNSS_MOUNT="-v $vb_gnss:/gnss:ro"
	GNSS_ENV="-e GNSS_IMAGE=/gnss/dsp-image.bin"
	log "GNSS：把 $vb_gnss/dsp-image.bin 一起烤进镜像"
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
if [ -f "$vb_fm/mt6631_fm_v1_patch.bin" ] && \
   [ -f "$vb_fm/mt6631_fm_v1_coeff.bin" ]; then
	FM_MOUNT="-v $vb_fm:/fm:ro"
	FM_ENV="-e FM_FIRMWARE_DIR=/fm"
	log "FM：把 $vb_fm 里的 MT6631 补丁/系数固件烤进镜像"
else
	log "FM：没有找到 MT6631 固件（$vb_fm），镜像不带 FM 数据面（驱动器会报 -ENOENT）"
fi

# SPM PCM 程序（厂商固件，vendor-blobs/spm/）：mem 挂起要跑 pcm_suspend.bin，另外两张
# 只给 mt6797-spm 的只读诊断用。容器里没有这些文件，先在宿主拷到 /out。
SPM_PCM_DIR="${SPM_PCM_DIR:-$vb_spm}"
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

# ---------------------------------------------------------------------------
# x86 原生装包（PACMAN_NATIVE=1，默认开）
#
# 851 个包 = 4.8 GB 要写进镜像。同样的 `bsdtar` 解包在 arm64/qemu 里比原生慢 5.8 倍
# （实测 275 MB 的 qt6-webengine：qemu 39 s，原生 6.7 s），整棵树光解包在 qemu 里
# 就要 ~11 分钟 —— 这是全量构建里最大的一块。
#
# 所以解包/pacman 放进一个 **x86_64 容器**，用宿主 pacman 的
#   pacman --root <镜像> --arch aarch64 --config <aarch64 配置>
# 直接装 aarch64 包；安装脚本/hook 里的 aarch64 二进制靠内核 binfmt
# （qemu-aarch64-static，flags F）在 chroot 里跑，跟 arm64 容器的行为一样，只是
# 不经过 JIT。装完再由 arm64 容器接 SKIP_BOOTSTRAP=1 做 overlay/配置/编译。
#
# PACMAN_NATIVE=0 可退回"全部在 arm64 容器里"的老路（对照/兜底）。
NATIVE_BOOTSTRAP=0
if [ "${PACMAN_NATIVE:-1}" = 1 ] && [ "${ROOTFS_REUSE:-${REUSE:-0}}" != 1 ]; then
	X86_IMAGE="gemini-native-pacman:latest"
	if ! docker image inspect "$X86_IMAGE" >/dev/null 2>&1; then
		log "准备 x86 装包容器（archlinux + gnupg/gzip/zstd，一次即可）"
		docker build -q --platform linux/amd64 -t "$X86_IMAGE" - >/dev/null <<'DOCKERFILE'
FROM archlinux:latest
RUN pacman -Sy --noconfirm --needed gnupg gzip zstd >/dev/null
DOCKERFILE
	fi
	# binfmt 的解释器：宿主 /usr/bin/qemu-aarch64-static 在本机是**目录**
	# （multiarch 注册时用 flags F 把二进制读进内核了），所以从 multiarch 镜像里
	# 取一份真的静态二进制缓存起来。
	QEMU_STATIC="$PWD/$OUT_DIR/cache/qemu-aarch64-static"
	if [ ! -s "$QEMU_STATIC" ]; then
		log "取 qemu-aarch64-static（binfmt 解释器，给 pacman 的安装脚本/hook 用）"
		docker run --rm --platform linux/amd64 --entrypoint /bin/cat \
			multiarch/qemu-user-static:latest /usr/bin/qemu-aarch64-static \
			> "$QEMU_STATIC" 2>/dev/null || rm -f "$QEMU_STATIC"
	fi
	if [ ! -s "$QEMU_STATIC" ]; then
		warn "拿不到 qemu-aarch64-static，跳过原生装包"
		QEMU_STATIC=/dev/null
	fi
	log "x86 原生装包：解包 + pacman --arch aarch64（脚本走 binfmt）"
	stage "x86 原生装包（解包/pacman 跑在原生 CPU 上）"
	beat_start "原生装包阶段" \
		'echo "$(ls "$ROOTFS_DIR/var/lib/pacman/local" 2>/dev/null | wc -l) 个包"' 5
	if docker run --rm --privileged --platform linux/amd64 \
		-e PACMAN_NATIVE=1 \
		-e KVER="$KVER" \
		-e DESKTOP="${DESKTOP:-none}" \
		-e ROOTFS_SIZE_MB="$ROOTFS_SIZE_MB" \
		-e ROOTFS_LABEL="$ROOTFS_LABEL" \
		-e ALARM_MIRROR="${ALARM_MIRROR:-}" \
		-e TARBALL_NAME="$(basename "$TARBALL")" \
		-e ROOTFS_REUSE=0 \
		-v "$PWD/$OUT_DIR:/out" \
		-v "$PWD/scripts/rootfs:/scripts/rootfs:ro" \
		-v "$PWD/scripts/lib-progress.sh:/lib-progress.sh:ro" \
		-v "$PWD/$OUT_DIR/cache/pkgs:/pkgcache:ro" \
		-v "$QEMU_STATIC:/qemu-aarch64-static:ro" \
		"$X86_IMAGE" /bin/bash /scripts/rootfs/build.sh; then
		NATIVE_BOOTSTRAP=1
		log "原生装包完成（arm64 容器接着做 overlay/配置/编译）"
	else
		warn "x86 原生装包失败，退回全部在 arm64 容器里构建"
	fi
	beat_stop
fi

docker run --rm --privileged --platform linux/arm64 \
	-e KVER="$KVER" \
	-e SKIP_BOOTSTRAP="$NATIVE_BOOTSTRAP" \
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
	-e HOST_INSTALL_PI="${HOST_INSTALL_PI:-1}" \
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
	${PKGCACHE_MOUNT} ${P10K_MOUNT} \
	"$DOCKER_ARM_IMAGE" /bin/bash /inner.sh
_rc=$?
beat_stop
[ "$_rc" = 0 ] || die "rootfs 构建失败（退出码 $_rc）"

# pi 由宿主 npm 装：qemu 里 `npm install -g` 要 200 s 以上，宿主上十几秒（node 是
# 原生的）。pi 的预编译原生模块对不同平台都随包发（linux-arm64 那份就在里面），
# 所以 x86 宿主装出来的树在 arm64 设备上能用。
if [ "${HOST_INSTALL_PI:-1}" = 1 ] && [ ! -x "$ROOTFS_DIR/usr/bin/pi" ]; then
	stage "宿主安装 pi（npm，原生 node，比 qemu 里快一个数量级）"
	beat_start "npm install pi"
	mkdir -p "$OUT_DIR/cache/npm"
	if npm install -g --prefix "$ROOTFS_DIR/usr" \
		--no-audit --no-fund --loglevel=error \
		--cache "$PWD/$OUT_DIR/cache/npm" \
		@earendil-works/pi-coding-agent >>"$OUT_DIR/pi-npm.log" 2>&1; then
		log "pi: $(readlink -f "$ROOTFS_DIR/usr/bin/pi" 2>/dev/null | sed "s|$ROOTFS_DIR||") 已装入镜像"
	else
		warn "宿主 npm 装 pi 失败（日志 $OUT_DIR/pi-npm.log）；镜像里没有 pi"
	fi
	beat_stop
elif [ "${HOST_INSTALL_PI:-1}" = 1 ]; then
	log "pi 已在树里（增量构建的基线自带），跳过宿主 npm"
fi

# niri/DMS 镜像带本地优化补丁：niri 不在 qemu 里从源码编，而是容器结束后在宿主
# 交叉编译并覆盖 /usr/bin/niri，必须赶在 pack 之前；脚本按补丁/提交哈希缓存二进制，
# 重复构建只做安装（约 0.1 s）。SKIP_NIRI_BAKE=1 是调试/应急开关。
if [ "${DESKTOP:-none}" = niri ] && [ "${SKIP_NIRI_BAKE:-0}" != 1 ]; then
	stage "niri 优化版（宿主交叉编译，装进 rootfs）"
	beat_start "niri 交叉编译" 'echo "$(du -sh "$OUT_DIR/cache/niri-target" 2>/dev/null | cut -f1)"'
	if ! OUT_DIR="$OUT_DIR" ROOT="$ROOTFS_DIR" bash "$PWD/scripts/61-niri-bake.sh"; then
		beat_stop
		die "niri 交叉编译/安装失败"
	fi
	beat_stop
fi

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
	# 用硬链接而不是 cp：两张 6 GiB 的镜像内容完全一样，拷一份就白扔 6 GiB
	# （ext4 没有 reflink）。安全前提与 81-spft-flash.sh 里同一条：72-pack-rootfs.sh
	# 打镜像是先 rm -f 再 mke2fs，inode 会变，旧链接永远指向当年那份内容。
	if ln -f "$OUT_DIR/gemini-rootfs.img" "$OUT_DIR/gemini-rootfs-$DESKTOP.img" 2>/dev/null; then
		log "archived $OUT_DIR/gemini-rootfs-$DESKTOP.img (hardlink)"
	else
		cp -f "$OUT_DIR/gemini-rootfs.img" "$OUT_DIR/gemini-rootfs-$DESKTOP.img"
		log "archived $OUT_DIR/gemini-rootfs-$DESKTOP.img (copy)"
	fi
	progress_summary
fi

# 只留「当前桌面」的产物：换桌面后，别的 flavour 的旧镜像当天就删，不攒历史。
# （同一 flavour 每次构建是原地覆盖，所以正常情况下 out-gemini 里永远是
#  gemini-rootfs.img + gemini-rootfs-<当前桌面>.img 两份，共 12 GiB。）
if [ "${DESKTOP:-none}" != none ]; then
	for f in "$OUT_DIR"/gemini-rootfs-*.img; do
		[ -e "$f" ] || continue
		case "$f" in
		*"-${DESKTOP}.img") continue ;;
		esac
		rm -f "$f" && log "pruned stale flavour image $(basename "$f")"
	done
fi

# 镜像一份 6 GiB：只保留最近 IMAGE_KEEP 份（默认 2），每构建一次删最老的，
# 免得 out-gemini 涨到几百 G（2026-11-19 实际堆到 876 G，其中 700 G 是镜像拷贝）。
prune_files "${IMAGE_KEEP:-2}" "$OUT_DIR" 'gemini-rootfs*.img'
log "rootfs built: $ROOTFS_DIR"
du -sh "$ROOTFS_DIR" 2>/dev/null || true
