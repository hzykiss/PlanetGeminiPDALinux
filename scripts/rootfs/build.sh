#!/bin/bash
# scripts/rootfs/build.sh -- Arch Linux ARM 镜像的公共构建流程（在 arm64 容器里跑）。
#
#   scripts/60-rootfs-inner.sh  ->  source 本文件（容器内入口）
#   scripts/60-rootfs.sh        ->  启动容器、传环境变量、挂载（宿主机驱动）
#
# 分层：
#   scripts/rootfs/lib.sh              公共函数（stage/日志/in_root/pacman/单元/文件）
#   scripts/rootfs/build.sh            公共阶段 1..11（本文件）：所有桌面都一样
#   scripts/rootfs/desktops/<flavour>.sh  各桌面/系统的差异：包、会话启动、配置、单元
#
# 因此：改 KDE 只动 desktops/kde.sh，改 NextKDE 只动 desktops/nextkde.sh，
# 只有"所有镜像都受影响"的改动才动 build.sh / lib.sh。
# Kali 是另一套东西，走 scripts/64-build-kali-image.sh。
set -euo pipefail

# 容器自己需要有 e2fsprogs（mke2fs -d）和 libarchive（bsdtar）。
# 原生装包阶段（x86_64 容器）只解包与跑 pacman，不需要 mke2fs。
if [ "${PACMAN_NATIVE:-0}" = 1 ]; then
	command -v bsdtar >/dev/null 2>&1 || \
		pacman -Sy --noconfirm --needed --disable-sandbox libarchive >/dev/null
elif ! command -v mke2fs >/dev/null 2>&1; then
	pacman -Sy --noconfirm --needed --disable-sandbox e2fsprogs libarchive >/dev/null
fi

. /scripts/rootfs/lib.sh

TARBALL="/out/cache/${TARBALL_NAME:?TARBALL_NAME 未设置}"

# ---------------------------------------------------------------------------
# 增量构建：ROOTFS_REUSE=1（= `make rootfs-kde REUSE=1`）
#
# 上一次**全量**构建除了出镜像，还会把成品 tar.zst 存档成
#   /out/cache/rootfs-base-<DESKTOP>.tar.zst   （带正确的属主与 setuid 位）
#   /out/cache/rootfs-base-<DESKTOP>.meta      （下面这个 hash）
# 增量构建直接解这份存档当起点，于是跳过"解官方 tarball + pacman -Syu + 装 844 个包"
# （实测 955 s，占整次构建 1791 s 的一半）以及 TouchpadEmulator 编译、yay/npm 安装
# （321 s）。overlay / 内核模块 / 内核头 / 系统配置 / 桌面配置 / 清理 / mke2fs 仍然
# 完整重跑，所以"改 overlay、单元、桌面配置、内核模块"用这一条就够了。
#
# 安全阀：把决定"镜像里装了什么"的输入（KVER + desktops/*.sh + build.sh + lib.sh）
# 做 hash 写进 .meta，对不上就 die —— 改了包列表却复用，会得到一个"少装了包"的镜像，
# 那是最难查的一类错。确实只是注释改动时用 ROOTFS_REUSE_FORCE=1 强行复用。
REUSE="${ROOTFS_REUSE:-0}"
BASE_TAR="/out/cache/rootfs-base-${DESKTOP}.tar.zst"
BASE_META="/out/cache/rootfs-base-${DESKTOP}.meta"
build_inputs_hash() {
	{
		echo "kver $KVER"
		echo "desktop $DESKTOP"
		cat /scripts/rootfs/desktops/*.sh
		cat /scripts/rootfs/build.sh /scripts/rootfs/lib.sh
	} | sha256sum | cut -d' ' -f1
}
if [ "$REUSE" != 1 ]; then
	[ -s "$TARBALL" ] || die "missing tarball $TARBALL"
fi

FLAVOUR_SCRIPT="/scripts/rootfs/desktops/${DESKTOP}.sh"
[ -f "$FLAVOUR_SCRIPT" ] || die "没有桌面脚本 $FLAVOUR_SCRIPT"
# shellcheck source=/dev/null
. "$FLAVOUR_SCRIPT"

# 两段式构建（2026-11-18）：解包 + pacman 装包可以在 **x86_64 容器**里原生做
# （PACMAN_NATIVE=1），其余阶段仍在 arm64/qemu 容器里做（SKIP_BOOTSTRAP=1 跳过
# 前两阶段）。这样 4.8 GB 的包解包不再走 qemu（实测快 5.8 倍）。
: "${PACMAN_NATIVE:=0}"
: "${SKIP_BOOTSTRAP:=0}"

stage_total 11

# ===========================================================================
stage "解包 rootfs 骨架" 1
if [ "$SKIP_BOOTSTRAP" = 1 ]; then
	say "解包/pacman 已由 x86 原生容器做完（SKIP_BOOTSTRAP=1）"
	stage "pacman：由 x86 原生容器完成" 2
	[ -d "$ROOT/usr/lib" ] || die "SKIP_BOOTSTRAP=1 但 $ROOT 不像一个 rootfs"
	# 伪文件系统是 per-container 的，原生容器退出后就没了，这里必须重新挂
	mount --bind "$ROOT" "$ROOT" 2>/dev/null || true
	mkdir -p "$ROOT/var/cache/pacman/pkg" /out/cache/pacman-pkg
	mount --bind /out/cache/pacman-pkg "$ROOT/var/cache/pacman/pkg" 2>/dev/null || true
	mount -t proc proc "$ROOT/proc" 2>/dev/null || true
	mount -t sysfs sysfs "$ROOT/sys" 2>/dev/null || true
	mount --bind /dev "$ROOT/dev" 2>/dev/null || true
else
PACMAN_STAGE_ACTIVE=1
rm -rf "$ROOT"
mkdir -p "$ROOT"
if [ "$REUSE" = 1 ]; then
	[ -s "$BASE_TAR" ] || die "REUSE=1 但没有 $BASE_TAR：先跑一次全量 make rootfs-$DESKTOP"
	want="$(build_inputs_hash)"
	got="$(cat "$BASE_META" 2>/dev/null || true)"
	if [ "$got" != "$want" ] && [ "${ROOTFS_REUSE_FORCE:-0}" != 1 ]; then
		die "缓存基础镜像与当前构建输入不一致（${got:-<无 meta>} != $want）：改过 desktops/*.sh 或 build.sh 必须全量构建（只是注释/文档改动可 ROOTFS_REUSE_FORCE=1）"
	fi
	say "复用 $BASE_TAR（$(du -h "$BASE_TAR" | cut -f1)）：跳过官方 tarball 与 pacman 装包"
	zstd -dc "$BASE_TAR" | tar -C "$ROOT" --numeric-owner -xpf -
	# 给 chroot 里的脚本看的标记：装了的东西都在，别重编/重装
	: > "$ROOT/.gemini-reuse"
	stage "pacman：复用上次的包树（跳过 -Syu 与装包）" 2
else
	say "extracting $TARBALL_NAME (desktop=${DESKTOP})"
	bsdtar -xpf "$TARBALL" -C "$ROOT"
fi

# pacman 装包时的 post-install 脚本需要伪文件系统；把 $ROOT 绑到自身是为了让
# pacman 认得出这是挂载点（否则 chroot 里会报"无法确定根分区挂载点"）。
#
# ⚠️ 这是**每个容器各自**的挂载：原生装包阶段结束后容器销毁、挂载随之消失，
# 所以 arm64 容器即使 SKIP_BOOTSTRAP=1 也必须重新挂一遍，否则后面 stage 7/8 里
# chroot 跑 pacman 会因为 /etc/mtab -> ../proc/self/mounts 读不到而报
# "could not determine filesystem mount points"（2026-11-18 踩到，工具全部没装进镜像）。
mount_root_fs() {
	mount --bind "$ROOT" "$ROOT"
	mkdir -p "$ROOT/var/cache/pacman/pkg" /out/cache/pacman-pkg
	mount --bind /out/cache/pacman-pkg "$ROOT/var/cache/pacman/pkg"
	mount -t proc proc "$ROOT/proc" 2>/dev/null || true
	mount -t sysfs sysfs "$ROOT/sys" 2>/dev/null || true
	mount --bind /dev "$ROOT/dev" 2>/dev/null || true
}
mount_root_fs

# ALARM 的 tarball 把 /etc/resolv.conf 做成指向 systemd-resolved 运行时文件的符号链接，
# 那个文件还不存在 —— 先换成真文件，否则 pacman 连不上网。
mkdir -p "$ROOT/run/systemd/resolve"
rm -f "$ROOT/etc/resolv.conf"
if ! cp -L /etc/resolv.conf "$ROOT/etc/resolv.conf" 2>/dev/null; then
	printf 'nameserver 1.1.1.1\nnameserver 223.5.5.5\n' > "$ROOT/etc/resolv.conf"
fi
cp "$ROOT/etc/resolv.conf" "$ROOT/etc/resolv.conf.gemini"

# ALARM 的镜像重定向器是负载均衡的，个别后端会回空响应，导致
# "failed retrieving file 'extra.db' ... Empty reply from server" 中断整个构建。
# 先钉一个可用镜像，redirector 作为兜底；ALARM_MIRROR=http://... 可覆盖。
ALARM_MIRROR="${ALARM_MIRROR:-http://ca.us.mirror.archlinuxarm.org}"
say "pacman mirror: $ALARM_MIRROR"
cat > "$ROOT/etc/pacman.d/mirrorlist" <<EOF
# written by scripts/rootfs/build.sh (override with ALARM_MIRROR=...)
Server = ${ALARM_MIRROR}/\$arch/\$repo
Server = http://mirror.archlinuxarm.org/\$arch/\$repo
EOF

if [ ! -f "$ROOT/etc/pacman.d/gnupg/pubring.gpg" ]; then
	if [ -d /out/cache/gnupg ]; then
		say "restoring cached pacman keyring"
		cp -a /out/cache/gnupg "$ROOT/etc/pacman.d/"
	else
		say "initialising pacman keyring"
		chroot "$ROOT" pacman-key --init
		chroot "$ROOT" pacman-key --populate archlinuxarm
		rm -rf /out/cache/gnupg
		cp -a "$ROOT/etc/pacman.d/gnupg" /out/cache/gnupg
	fi
fi

# 原生装包模式的两个前置：
#   1) 安装脚本/hook 是 aarch64 二进制，pacman 会 chroot 进 $ROOT 执行它们，
#      所以 chroot 里必须有 binfmt 的解释器（内核 flags F 表示 chroot 之后再解析路径）。
#   2) pacman 配置要钉 aarch64、GPGDir 指向镜像自己的 keyring。
if [ "$PACMAN_NATIVE" = 1 ]; then
	# 用 -s（存在且非空）而不是 -x：宿主拷出来那份是 644
	if [ -s /qemu-aarch64-static ]; then
		install -m755 /qemu-aarch64-static "$ROOT/usr/bin/qemu-aarch64-static"
	elif [ -s /usr/bin/qemu-aarch64-static ]; then
		install -m755 /usr/bin/qemu-aarch64-static "$ROOT/usr/bin/qemu-aarch64-static"
	else
		die "原生装包模式需要 binfmt 解释器（宿主 /usr/bin/qemu-aarch64-static 或 /qemu-aarch64-static）"
	fi
	write_native_pac_conf
fi

fi

# ===========================================================================
stage "pacman：基础系统 + 图形栈 + 桌面（原生解包 / qemu 装脚本）" 2
beat_start "装包阶段" 'echo "$(ls "$ROOT/var/lib/pacman/local" 2>/dev/null | wc -l) 个包"'

if [ "$SKIP_BOOTSTRAP" = 1 ]; then
	:
elif [ "$REUSE" = 1 ]; then
	say "复用：不跑 pacman -Syu、不装基础/图形/桌面包、不跑 desktop_in_root_setup"
else
# 先卸掉官方内核与 firmware：免得 mkinitcpio 在 qemu 里跑，也让镜像小一点。
pac_run -Rdd --noconfirm linux-aarch64 >/dev/null 2>&1 || true
fw=()
while IFS= read -r x; do [ -n "$x" ] && fw+=("$x"); done < <(pac_run -Qq 2>/dev/null | grep '^linux-firmware' || true)
[ "${#fw[@]}" -gt 0 ] && pac_run -Rdd --noconfirm "${fw[@]}" >/dev/null 2>&1 || true

retry6 pac_run -Syu --noconfirm --needed --disable-download-timeout
# 升级后 /etc/resolv.conf 可能被换成指向 systemd-resolved 的悬空链接，先恢复。
cp "$ROOT/etc/resolv.conf.gemini" "$ROOT/etc/resolv.conf" 2>/dev/null || true

pacman_install "基础包（sudo/ssh/网络/蓝牙/alsa…）" \
	sudo openssh vim nano htop less kbd terminus-font which \
	i2c-tools usbutils pciutils evtest v4l-utils \
	networkmanager dhcpcd zram-generator bash-completion \
	wpa_supplicant iw iproute2 wireless-regdb dialog libnewt \
	bluez bluez-utils alsa-utils \
	ffmpeg \
	exfatprogs dosfstools ntfs-3g ntfsprogs \
	python3 python-gobject python-cairo python-numpy gtk3 audit \
	perf

if [ "${DESKTOP}" != none ]; then
	pacman_install "图形栈（mesa/pipewire/字体/portal…）" \
		mesa mesa-utils libglvnd fontconfig noto-fonts noto-fonts-cjk \
		noto-fonts-emoji ttf-dejavu \
		ttf-nerd-fonts-symbols ttf-nerd-fonts-symbols-mono \
		pipewire pipewire-pulse wireplumber wlr-randr \
		xdg-desktop-portal xdg-user-dirs polkit udisks2 upower \
		rtkit keyd git sassc \
		gst-plugins-good gst-plugins-bad gst-libav 		geoclue
fi

# 桌面包：完全由 desktops/<flavour>.sh 的 desktop_packages 决定。
if [ "${DESKTOP}" != none ]; then
	hook desktop_packages | pacman_install_list "桌面包：$DESKTOP"
fi

# 镜像里不需要官方内核。
if pac_run -Q linux-aarch64 >/dev/null 2>&1; then
	pac_run -Rdd --noconfirm linux-aarch64 >/dev/null 2>&1 || true
fi

# 这块板子用不到的包：由 flavour 自己声明（见 desktops/kde.sh 的 desktop_trim_packages）
hook desktop_trim_packages

# 裁剪之后做一次依赖体检：-Dk 会列出"缺依赖"，说明删多了（或者占位包没装上）。
# 只告警不中断 —— 但这些行必须为 0，否则设备上 pacman -Syu 会把删掉的包装回来。
if ! pac_run -Dk > /tmp/depcheck.txt 2>&1; then
	warn "裁剪后依赖不完整（见下），请补占位包或把这几个包移出裁剪列表："
	grep -v '^$' /tmp/depcheck.txt | sed 's/^/    /' >&2 || true
else
	say "裁剪后依赖体检：数据库正常"
fi

# 装完包后桌面自己的收尾（NextKDE 标记、XFCE 主题编译…）。
hook desktop_in_root_setup
fi

# REUSE 构建跳过上面整个 pacman 阶段，所以"新增依赖"不会自动进镜像（2026-11-09 踩过：
# python-cairo 加进基础包列表后，reuse 打出来的镜像仍然没有它，FM 界面直接起不来）。
# 注意必须在 else 分支的 fi **之后**——放在 else 里面就跟着全量分支一起被跳过。
if [ "${REUSE}" = 1 ]; then
	pacman_install "复用基线补齐（reuse 跳过 pacman 阶段）" \
		python-cairo python-numpy gtk3 ffmpeg audit dosfstools ntfsprogs perf v4l-utils
fi

beat_stop
rm -f "$ROOT/etc/resolv.conf.gemini"
# 构建容器会用自己的 resolv.conf 覆盖；镜像里放静态的，NetworkManager 起来后会覆盖。
rm -f "$ROOT/etc/resolv.conf"
printf 'nameserver 223.5.5.5\nnameserver 1.1.1.1\n' > "$ROOT/etc/resolv.conf"

if [ "$PACMAN_NATIVE" = 1 ]; then
	say "原生装包阶段结束：overlay/配置/工具编译交给随后的 arm64 容器（SKIP_BOOTSTRAP=1）"
	rm -f "$ROOT/usr/bin/qemu-aarch64-static" "$ROOT/tmp/pac-native.conf"
	# 这个 qemu 只是给 pacman 的脚本/hook 用的，不能留在镜像里
	[ -e "$ROOT/usr/share/fakechroot" ] && rm -rf "$ROOT/usr/share/fakechroot"
	progress_summary
	exit 0
fi

# ===========================================================================
stage "overlay / 文档 / 内核模块" 3

# --- 字体瘦身（必须在 arm64 容器里做：fc-cache 是 arm64 二进制）-----------------
# noto-fonts-cjk 会装 7 个 Sans 字重 + 7 个 Serif（每个 TTC 16-27 MB），Qt 会把
# 用到的整份 TTC 读进内存（实测 NextKDE 的 quickshell 因此占 215 MB RSS）。
# 界面只用 Sans 的 Regular + Bold，其余删掉，并用 pacman 的 NoExtract 防止升级装回。
# ⚠️ ttf-meslo-nerd **不裁**（2026-11-18 用户决定，保留全部 72 个 face）。
in_root <<'EOS'
if [ -d /usr/share/fonts/noto-cjk ]; then
	find /usr/share/fonts/noto-cjk -name "NotoSansCJK-*.ttc" \
		! -name "NotoSansCJK-Regular.ttc" ! -name "NotoSansCJK-Bold.ttc" -delete
	rm -f /usr/share/fonts/noto-cjk/NotoSerifCJK-*.ttc
fi
fc-cache -f >/dev/null 2>&1 || true
# NoExtract 防止 pacman 升级时把删掉的字重装回来（REUSE 树上可能已有）
if ! grep -q "noto-cjk" /etc/pacman.conf; then
	{
		echo "NoExtract = usr/share/fonts/noto-cjk/NotoSerifCJK-*.ttc"
		for w in Black DemiLight Light Medium Thin; do
			echo "NoExtract = usr/share/fonts/noto-cjk/NotoSansCJK-$w.ttc"
		done
	} > /tmp/ne1.conf
	sed -i "/^\[options\]/r /tmp/ne1.conf" /etc/pacman.conf
	rm -f /tmp/ne1.conf
fi
EOS

cp -a /overlay/. "$ROOT/"
# 老版本用"用户级同名 D-Bus 服务文件"顶掉 plasma-workspace 的 plasma_waitforname，
# 现在改成由 gemini-image-patches 直接改写包内那份（见该脚本第 4 条）。overlay 里的
# 文件已删，但 REUSE 构建是从 cache/rootfs-base-*.tar.zst 解包的，cp -a 不会删除文件，
# 所以这里显式清掉，否则 dbus-broker 还是会打一条 error 级的 duplicate name。
rm -f "$ROOT/home/gemini/.local/share/dbus-1/services/org.kde.KSplash.service"
rmdir "$ROOT/home/gemini/.local/share/dbus-1/services" \
      "$ROOT/home/gemini/.local/share/dbus-1" 2>/dev/null || true
mkdir -p "$ROOT/usr/share/doc/gemini"
cp -a /docs/. "$ROOT/usr/share/doc/gemini/"
install -d "$ROOT/usr/lib/modules"

# release 变体（make bootimg-gemini-release）：版本名带 -rel 后缀，与 debug 版
# **共存**，设备上回滚只换 boot 分区。以前镜像只带 debug 那一套，给 A 刷 release
# 就会"摄像头/JPEG/VDEC 节点全没、keyd 起不来"（2026-11-19）。
KVER_REL=""
if [ -s /out/kernel-version-release.txt ]; then
	KVER_REL="$(cat /out/kernel-version-release.txt)"
	[ -d "/out/modules-release/lib/modules/$KVER_REL" ] || KVER_REL=""
fi

rm -rf "$ROOT/usr/lib/modules/$KVER"
[ -n "$KVER_REL" ] && rm -rf "$ROOT/usr/lib/modules/$KVER_REL"
# 换内核版本时旧目录必须清掉：REUSE 构建是在旧树/baseline 上做增量，
# 留着 7.2.9 之类的目录会让 depmod/udev 抓到两套模块（版本名带提交号，
# 每次改内核都会产生新目录），镜像白胖而且容易误导排障。
# 只保留本次要用的两套（debug + 可选 release）。
for d in "$ROOT"/usr/lib/modules/*; do
	[ -d "$d" ] || continue
	case "$(basename "$d")" in
	"$KVER" | "$KVER_REL") continue ;;
	esac
	if [ -f "$d/modules.dep" ] || [ -d "$d/kernel" ] || ls "$d"/*.ko >/dev/null 2>&1; then
		say "removing stale module tree $(basename "$d")"
		rm -rf "$d"
	fi
done
cp -a "/out/modules/lib/modules/$KVER" "$ROOT/usr/lib/modules/"
# modules_install 留下的 build/source 指向构建机的源码树（镜像里是悬空链接）。
# 先删掉，等真正的 headers 树装好后再重建。
rm -f "$ROOT/usr/lib/modules/$KVER/build" "$ROOT/usr/lib/modules/$KVER/source"
chroot "$ROOT" depmod -a "$KVER" >/dev/null 2>&1 || true
if [ -n "$KVER_REL" ]; then
	cp -a "/out/modules-release/lib/modules/$KVER_REL" "$ROOT/usr/lib/modules/"
	# build/source 指向构建机源码树（镜像里是悬空链接），先删；release 的
	# headers 树在下面的 install_kernel_headers 里单独生成并重建这两个链接。
	rm -f "$ROOT/usr/lib/modules/$KVER_REL/build" "$ROOT/usr/lib/modules/$KVER_REL/source"
	chroot "$ROOT" depmod -a "$KVER_REL" >/dev/null 2>&1 || true
	say "release 模块树：$KVER_REL（$(du -sh "$ROOT/usr/lib/modules/$KVER_REL" | cut -f1)）"
fi

# --- 内核头文件 ------------------------------------------------------------
# 每个镜像都带可用的 /usr/lib/modules/<kver>/build，这样设备上能编外部模块。
# 树由两半合并：
#   * 源码半边（sources/linux-gemini 只读挂载在 /src）：Makefile、Kbuild、include、
#     scripts、arch/arm64；
#   * 生成半边（O= 构建目录：debug 用 /out/kernel，release 用 /out/kernel-release）：
#     .config、Module.symvers、include/generated、include/config、
#     arch/arm64/include/generated。
# 两套内核各有自己的 .config/Module.symvers，所以 headers 也必须各一份
# （2026-11-19 之前 release 那套没有 headers，`uname -r` 是 -rel 时
#  `make -C /lib/modules/$(uname -r)/build` 直接找不到目录）。
# 注意 /out/kernel* 顶层没有 Kbuild（它们是 O= 构建目录），早年只拷它会让
# find "$HDR/arch" 返回 1，被 set -e 静默杀掉整个阶段。
install_kernel_headers() { # $1=版本名  $2=构建目录  $3=标签（debug/release，只用于日志）
	local kver="$1" bdir="$2" tag="${3:-$1}"
	local HDR="$ROOT/usr/src/linux-gemini-headers-$kver"
	if [ ! -d "$bdir/include" ] || [ ! -f "$bdir/Module.symvers" ]; then
		warn "$tag 缺少构建目录（$bdir），跳过内核头"
		return 0
	fi
	rm -rf "$HDR"
	install -d "$HDR"
	# 注意：`cp -a /src/arch/arm64 "$HDR/"` 会拍平成 $HDR/arm64（然后
	# find "$HDR/arch" 返回 1，被 set -e 静默杀掉整个阶段）。必须先
	# install -d "$HDR/$(dirname "$item")"，再拷到 "$HDR/$item"。
	for item in Makefile Kbuild include scripts arch/arm64; do
		if [ -e "/src/$item" ]; then
			install -d "$HDR/$(dirname "$item")"
			cp -a "/src/$item" "$HDR/$item" ||
				warn "复制 /src/$item 进 headers 树失败"
		else
			warn "/src/$item 不存在（headers 树会缺东西）"
		fi
	done
	cp -a "$bdir/.config" "$bdir/Module.symvers" "$HDR/" 2>/dev/null || true
	for sub in include/generated include/config arch/arm64/include/generated; do
		[ -d "$bdir/$sub" ] || continue
		install -d "$HDR/$sub"
		cp -a "$bdir/$sub/." "$HDR/$sub/" 2>/dev/null || true
	done
	# 构建机上编好的 kbuild 辅助程序是 x86-64 的，设备上不能执行（存在就删掉，
	# 让设备 make modules_prepare 自己重建）。只清理 arch 下的对象文件。
	rm -f "$HDR/scripts/basic/fixdep" "$HDR/scripts/mod/modpost" \
		"$HDR/scripts/kconfig/conf" 2>/dev/null || true
	if [ -d "$HDR/arch" ]; then
		find "$HDR/arch" \( -name '*.o' -o -name '*.ko' -o -name '.*.cmd' \
			-o -name '.tmp_*' \) -delete 2>/dev/null || true
	fi
	# include/config/auto.conf 碰一下时间戳，避免设备上误触发 kconfig 重生成。
	install -d "$HDR/include/config"
	touch "$HDR/include/config/auto.conf" 2>/dev/null || true
	if [ -f "$HDR/Makefile" ] && [ -f "$HDR/arch/arm64/Makefile" ]; then
		install -d "$ROOT/usr/lib/modules/$kver"
		ln -sfn "/usr/src/linux-gemini-headers-$kver" "$ROOT/usr/lib/modules/$kver/build"
		ln -sfn "/usr/src/linux-gemini-headers-$kver" "$ROOT/usr/lib/modules/$kver/source"
		say "kernel headers[$tag]: $(du -sh "$HDR" | cut -f1) at /usr/src/linux-gemini-headers-$kver"
	else
		warn "headers 树不完整（缺 Makefile 或 arch/arm64/Makefile）"
	fi
}

# 换版本名会留下上一版的内核头目录（每个 ~114 MB），不清就会一路带到镜像里。
# 只保留本次的两套（debug + 可选 release）。
for old in "$ROOT"/usr/src/linux-gemini-headers-*; do
	[ -d "$old" ] || continue
	case "$(basename "$old")" in
	"linux-gemini-headers-$KVER") continue ;;
	"linux-gemini-headers-$KVER_REL") [ -n "$KVER_REL" ] && continue ;;
	esac
	say "清理旧内核头：$(basename "$old")"
	rm -rf "$old"
done

stage "安装内核头（$KVER）" 4
install_kernel_headers "$KVER" /out/kernel debug
if [ -n "$KVER_REL" ]; then
	install_kernel_headers "$KVER_REL" /out/kernel-release release
fi

# 镜像里也留一份 boot 镜像，方便设备上 gemini-flash-boot 自己更新内核。
install -d "$ROOT/boot"
[ -f /out/gemini-boot.img ] && install -m 644 /out/gemini-boot.img "$ROOT/boot/gemini-boot.img"
[ -f /out/boot/Image.gz ] && install -m 644 /out/boot/Image.gz "$ROOT/boot/Image.gz"
# release 变体的 boot 镜像也带上（设备上 gemini-flash-boot 可以直接切）
[ -f /out/gemini-boot-release.img ] && \
	install -m 644 /out/gemini-boot-release.img "$ROOT/boot/gemini-boot-release.img"
[ -f "/out/boot/mt6797-gemini-pda.dtb" ] && \
	install -m 644 /out/boot/mt6797-gemini-pda.dtb "$ROOT/boot/mt6797-gemini-pda.dtb"

# --- U-Boot extlinux 菜单（linux/p29 的 /boot）-------------------------------
# U-Boot 用上游 miromraz/u-boot 钉住的提交（仅加 patches/uboot/ 里的最小缺陷修复），
# 它的默认菜单第 0 项是 `bootflow scan -b mmc0:29`，从这里的
# /boot/extlinux/extlinux.conf 启动。bootflow 用未压缩 Image（booti 不吃 gzip）+
# 板级 DTB；U-Boot 的 ft_board_setup() 会把 LK 的 /memory、预留区和 /chosen
# （efuse 校准）拷进这个 DTB，所以这里放的是纯净的构建产物。
# 详见 docs/UBOOT-GEMINI-CN.md。
if [ -f /out/kernel/arch/arm64/boot/Image ]; then
	install -m 644 /out/kernel/arch/arm64/boot/Image "$ROOT/boot/Image"
fi
# The initramfs is NOT optional: the kernel only resolves GPT partition labels by
# itself, and root=LABEL=GEMINIROOT is a *filesystem* label, so initramfs/init
# mounts it and switch_roots.  Without it booti panics with
# "VFS: Unable to mount root fs on unknown-block(0,0)" and the RGU watchdog
# turns that into an endless reset loop (2026-12-04).
if [ -f /out/boot/initramfs.cpio.gz ]; then
	install -m 644 /out/boot/initramfs.cpio.gz "$ROOT/boot/initramfs.cpio.gz"
fi
install -d "$ROOT/boot/extlinux"
cat > "$ROOT/boot/extlinux/extlinux.conf" <<'EOF'
# U-Boot bootflow entry (upstream menu item 0). See docs/UBOOT-GEMINI-CN.md.
# NOTE: the kernel is built with CONFIG_CMDLINE_FORCE=y, so APPEND is ignored;
# the real command line is compiled in (root=LABEL=GEMINIROOT lives there).
DEFAULT arch
TIMEOUT 30
LABEL arch
  KERNEL /boot/Image
  FDT /boot/mt6797-gemini-pda.dtb
  INITRD /boot/initramfs.cpio.gz
  APPEND console=tty0 root=LABEL=GEMINIROOT rootwait rw
EOF

# --- ssh 主机密钥 ----------------------------------------------------------
# openssh 10 不再隐式 ssh-keygen -A，没有 /etc/ssh/ssh_host_* 时 sshd 直接拒启动
# （"no hostkeys available"），新刷的机器就完全不可达。现在生成一套，并 enable
# sshdgenkeys.service 让设备上仍可轮换。
if [ -x "$ROOT/usr/bin/ssh-keygen" ]; then
	chroot "$ROOT" /usr/bin/ssh-keygen -A >/dev/null 2>&1 ||
		echo "[rootfs] WARNING: ssh-keygen -A failed"
	install -d "$ROOT/etc/systemd/system/sshd.service.wants"
	[ -f "$ROOT/usr/lib/systemd/system/sshdgenkeys.service" ] &&
		ln -sf /usr/lib/systemd/system/sshdgenkeys.service \
			"$ROOT/etc/systemd/system/sshd.service.wants/sshdgenkeys.service"
	say "ssh host keys: $(ls "$ROOT/etc/ssh/" 2>/dev/null | grep -c ssh_host)"
fi

# ===========================================================================
# GNSS 的 DSP 镜像（厂商固件）：vendor-blobs/gnss/ 里有就烤进镜像，
# 这样 gemini-gnss 开箱即用。来源：$GNSS_IMAGE 或 ~/gemini-gnss/dsp-image.bin。
# 校验长度与 sha256，不符就不装（宁可缺，也不要装错图）。
_gnss_img="${GNSS_IMAGE:-$HOME/gemini-gnss/dsp-image.bin}"
if [ -f "$_gnss_img" ]; then
	install -d -m 755 "$ROOT/etc/gemini/gnss"
	install -m 644 "$_gnss_img" "$ROOT/etc/gemini/gnss/dsp-image.bin"
	if [ "$(sha256sum "$ROOT/etc/gemini/gnss/dsp-image.bin" | cut -d" " -f1)" = \
	     "898a5cca5aa3011d119a7c92a1c74720753a2b1c03e253cfd88bad4f8966f603" ]; then
		say "GNSS：已烤入 DSP 镜像（$(stat -c %s "$ROOT/etc/gemini/gnss/dsp-image.bin") 字节）"
	else
		warn "GNSS：$_gnss_img 不是那份镜像，已从镜像里删除"
		rm -f "$ROOT/etc/gemini/gnss/dsp-image.bin"
	fi
else
	warn "GNSS：构建机上没有 DSP 镜像（$HOME/gemini-gnss/dsp-image.bin），本次镜像不带数据面"
fi
# VA-API 后端（libva-v4l2_request）：宿主的 tools/build-libva-v4l2-request.sh
# 交叉编译好挂在 /vapkg，这里只负责装到 /usr/lib/dri。
if [ -f /vapkg/v4l2_request_drv_video.so ]; then
	install -d -m 755 "$ROOT/usr/lib/dri"
	install -m 755 /vapkg/v4l2_request_drv_video.so "$ROOT/usr/lib/dri/"
	say "VA-API：v4l2_request_drv_video.so 已装（$(stat -c %s /vapkg/v4l2_request_drv_video.so) 字节）"
else
	warn "VA-API：没有 /vapkg/v4l2_request_drv_video.so（硬解缺用户态后端）"
fi

# 同一份镜像再拼成内核固件（header + 镜像）：打开 /dev/gnss0 时由
# drivers/gnss/mtk-consys.c 引导 DSP，用户态就不必自己灌镜像。
# 文件由宿主的 scripts/60-rootfs.sh 用 tools/gnss-dsp-firmware.py 生成（容器里没有
# python3），经 /out 挂进来，这里只负责装到位。
# SPM PCM 程序（厂商文件）：pcm_suspend.bin 供 mt6797-spm-sleep 的 mem 挂起，
# pcm_sodi/deepidle 供 mt6797-spm 的只读诊断；构建机上没有就跳过。
for f in pcm_suspend.bin pcm_sodi.bin pcm_deepidle.bin; do
	[ -f "/out/$f" ] || continue
	case "$f" in
	pcm_suspend.bin)  want=d6e8a0b8851e78e95891c995605ffbf210eade56583b14cf6b4a67e7d770f4e0 ;;
	pcm_sodi.bin)     want=dda8cca1e110d57137afb8ef4957da758c19d38db45ea2bb30bc7133cc122ae4 ;;
	pcm_deepidle.bin) want=e9066110b607379cd73560804bf195f2cd9ea1e799f130f5638c09c446eedcd8 ;;
	esac
	got=$(sha256sum "/out/$f" | cut -d" " -f1)
	if [ "$got" != "$want" ]; then
		warn "SPM：$f 的 sha256 不符（$got），跳过"
		continue
	fi
	install -d -m 755 "$ROOT/lib/firmware/mediatek/mt6797"
	install -m 644 "/out/$f" "$ROOT/lib/firmware/mediatek/mt6797/$f"
	say "SPM：$f 已装（$(stat -c %s "$ROOT/lib/firmware/mediatek/mt6797/$f") 字节）"
done

if [ -f /out/gnss_dsp_6797.bin ]; then
	install -d -m 755 "$ROOT/lib/firmware/mediatek/mt6797"
	install -m 644 /out/gnss_dsp_6797.bin \
		"$ROOT/lib/firmware/mediatek/mt6797/gnss_dsp_6797.bin"
	say "GNSS：内核固件 gnss_dsp_6797.bin 已装（$(stat -c %s \
		"$ROOT/lib/firmware/mediatek/mt6797/gnss_dsp_6797.bin") 字节）"
else
	warn "GNSS：没有 /out/gnss_dsp_6797.bin，内核不会自己引导 DSP（仍然可用户态灌镜像）"
fi

# ===========================================================================
# FM 收音机的 MT6631 DSP 补丁与系数（厂商文件，随仓库维护）。linux-firmware 也
# 不带它们，所以构建机上有就烤进镜像，radio-mt6797 打开 /dev/radio0 时才加载得到。
# 来源：$FM_FIRMWARE_DIR、vendor-blobs/fm 或 ~/gemini-fm。两个文件都按 sha256
# 校验，不符就不装。
_fm_dir="${FM_FIRMWARE_DIR:-$HOME/gemini-fm}"
_fm_ok=0
if [ -f "$_fm_dir/mt6631_fm_v1_patch.bin" ] && \
   [ -f "$_fm_dir/mt6631_fm_v1_coeff.bin" ]; then
	install -d -m 755 "$ROOT/lib/firmware/mediatek/mt6797"
	install -m 644 "$_fm_dir/mt6631_fm_v1_patch.bin" \
		"$_fm_dir/mt6631_fm_v1_coeff.bin" "$ROOT/lib/firmware/mediatek/mt6797/"
	_fm_patch=$(sha256sum "$ROOT/lib/firmware/mediatek/mt6797/mt6631_fm_v1_patch.bin" | cut -d" " -f1)
	_fm_coeff=$(sha256sum "$ROOT/lib/firmware/mediatek/mt6797/mt6631_fm_v1_coeff.bin" | cut -d" " -f1)
	if [ "$_fm_patch" = "ba35c74d26660729caf83b41a567e700f633b6c99384dfa6cbb3c17ceb767e26" ] && \
	   [ "$_fm_coeff" = "d32f4a16b35f950ed1a57f2ae88f77ac4b5674d5c4210b65f6fe7912901fd8db" ]; then
		_fm_ok=1
		say "FM：已烤入 MT6631 补丁/系数固件（$(( $(stat -c %s "$_fm_dir/mt6631_fm_v1_patch.bin") + $(stat -c %s "$_fm_dir/mt6631_fm_v1_coeff.bin") )) 字节）"
	else
		warn "FM：$_fm_dir 里的固件不是那两份（sha256 不符），已从镜像里删除"
		rm -rf "$ROOT/lib/firmware/mediatek/mt6797"
	fi
else
	warn "FM：构建机上没有 MT6631 固件（$HOME/gemini-fm），本次镜像不带 FM 数据面"
fi

# GeoClue2 2.8 没有"本地串口 GPS"源，只有 network-nmea（avahi 或 unix socket）。
# 我们的 gemini-gnss-nmea 把解算结果写成 $GPRMC/$GPGGA 送到 unix socket，所以这里把
# geoclue 的 nmea-socket 指过去（默认是被注释掉的 /var/run/gps-share.sock）。
in_root <<'EOS'
if [ -f /etc/geoclue/geoclue.conf ]; then
	cfg=/etc/geoclue/geoclue.conf
	if grep -q '^# nmea-socket=' "$cfg"; then
		sed -i 's|^# nmea-socket=.*|nmea-socket=/run/gemini-gnss/nmea.sock|' "$cfg"
	elif ! grep -q '^nmea-socket=' "$cfg"; then
		sed -i '/^\[network-nmea\]/a nmea-socket=/run/gemini-gnss/nmea.sock' "$cfg"
	fi
	echo "[rootfs] geoclue nmea-socket: $(grep -m1 '^nmea-socket=' "$cfg")"
else
	echo "[rootfs] WARNING: 没装 geoclue，跳过 nmea-socket 配置"
fi
EOS

# --- 家里的 WiFi 档案（可选，从宿主私密目录挂进来，仓库里没有 PSK）------------
# 目标：刷完开机就自己连上 WiFi，不用再手动 nmcli。档案来自
#   sudo tools/nm-export-wifi.sh        →  ~/.pi/agent/.secrets/wifi/*.nmconnection
# 60-rootfs.sh 把它挂到 /secrets/wifi（只读）。这里做三件事：
#   1) 去掉 interface-name / bssid / timestamp（前者是宿主网卡名，后者会把设备钉死在某个 AP 上）
#   2) 强制 autoconnect=true，5G 给更高优先级
#   3) 强制 802-11-wireless.powersave=3：驱动支持固件 802.11 省电（fast 档，
#      A 机实测静止链路省约 60 mA、吞吐不变、ping 只多 0.5 ms），但默认值 0 时
#      wpa_supplicant 首次关联会把省电关掉，靠 NM 在激活后重新打开。
#   4) 600 root:root —— NM 看权限不对会直接忽略档案
NM_DIR=/etc/NetworkManager/system-connections
if compgen -G "/secrets/wifi/*.nmconnection" >/dev/null 2>&1; then
	install -d -m 755 "$ROOT$NM_DIR"
	_n=0
	for f in /secrets/wifi/*.nmconnection; do
		base="$(basename "$f")"
		prio=0
		case "$base" in *5G*|*5g*) prio=10 ;; esac
		awk -v prio="$prio" '
			/^\[connection\]/ { print; print "autoconnect=true"; print "autoconnect-priority=" prio; next }
			# keyfile 格式里这一段叫 [wifi]（[802-11-wireless] 是 D-Bus 属性名）
			/^\[(wifi|802-11-wireless)\]/ { print; print "powersave=3"; next }
			/^(interface-name|bssid|timestamp|permissions|autoconnect|autoconnect-priority|powersave)=/ { next }
			{ print }
		' "$f" > "$ROOT$NM_DIR/$base"
		chmod 600 "$ROOT$NM_DIR/$base"
		_n=$((_n + 1))
	done
	say "WiFi：已烤入 $_n 个 NetworkManager 档案（600 root:root，开机自动连）"
else
	say "WiFi：宿主 ~/.pi/agent/.secrets/wifi 里没有档案，镜像不含 WiFi 密码"
fi

stage "系统配置（用户、getty、policy、时区…）" 5

in_root <<'EOS'
# 时区：overlay 里给了 Asia/Shanghai，没有才退回 UTC。
[ -e /etc/localtime ] || ln -sf /usr/share/zoneinfo/Asia/Shanghai /etc/localtime
echo "gemini" > /etc/hostname
printf "127.0.0.1 localhost\n::1 localhost\n127.0.1.1 gemini.localdomain gemini\n" > /etc/hosts
echo "LANG=C.UTF-8" > /etc/locale.conf
[ -f /etc/vconsole.conf ] || echo "KEYMAP=us" > /etc/vconsole.conf

if ! id gemini >/dev/null 2>&1; then
	useradd -m -G wheel,video,input,audio -s /bin/bash gemini
fi
# 镜像必须带目标用户的 uid/gid，而不是构建容器分配的那个。
chown -R "$(id -u gemini):$(id -g gemini)" /home/gemini
echo "gemini:gemini" | chpasswd
echo "root:gemini" | chpasswd

# SSH：bring-up 镜像允许 root 密码登录（overlay 里也有 drop-in，这里再写进主配置，
# 免得某天 Include 没了就失效）。
cat >> /etc/ssh/sshd_config <<SSHEOF

# Gemini bring-up: root password login
PermitRootLogin yes
PasswordAuthentication yes
KbdInteractiveAuthentication yes
SSHEOF
mkdir -p /etc/systemd/system/multi-user.target.wants
ln -sf /usr/lib/systemd/system/sshd.service /etc/systemd/system/multi-user.target.wants/sshd.service

systemctl enable serial-getty@ttyS0.service >/dev/null
systemctl enable NetworkManager.service >/dev/null
if [ -f /etc/systemd/system/gemini-wifi.service ]; then
	systemctl enable gemini-wifi.service >/dev/null
fi
systemctl enable systemd-timesyncd.service >/dev/null
systemctl enable fstrim.timer >/dev/null
# 网卡由 NetworkManager 管；systemd-networkd-wait-online 只会白等 120 s 再 failed，
# 把整机标成 degraded。
ln -sf /dev/null /etc/systemd/system/systemd-networkd-wait-online.service
systemctl set-default multi-user.target >/dev/null
# alsa-utils：开机恢复 AFE/DAPM 路由，否则 Speaker 开关是关的、每次播放都 EINVAL。
systemctl enable alsa-restore.service >/dev/null 2>&1 || true
alsactl restore >/dev/null 2>&1 || true

# 面板是主控制台（没有 display manager），登录提示必须在 tty1 上。
systemctl enable getty@tty1.service >/dev/null 2>&1 || true

# --- 本地编译的内存护栏 ---------------------------------------------------
# Gemini 是 10 核 + 3.6 GB 内存：makepkg/cmake 默认按核心数并行，yay 装 C++
# 包（wiliwili / qt 系）在链接阶段直接 OOM，表现为"编译卡死"。
# 并发数由 gemini-config 统一管理（默认 4，可 1-10），它同时写
#   /etc/makepkg.conf 的 MAKEFLAGS、/etc/environment.d 和 /etc/profile.d；
# 开机由 gemini-config-apply.service 按 state.conf 再写一遍（幂等）。
if [ -x /usr/local/bin/gemini-config ]; then
	/usr/local/bin/gemini-config nonint do_jobs default >/dev/null 2>&1 ||
		echo "[rootfs] WARNING: gemini-config do_jobs 8 失败（镜像不带宽带编译护栏）"
else
	echo "[rootfs] WARNING: 没有 gemini-config，跳过编译并发数设置" >&2
fi
EOS

# --- 图形会话：tty1 自动登录后在登录 shell 里启动 ---------------------------
if [ "${DESKTOP}" != none ]; then
	say "configuring $DESKTOP autologin on tty1"
	install -d "$ROOT/etc/systemd/system/getty@tty1.service.d"
	# StartLimitIntervalSec=0：自动登录的 shell 直接 exec 会话，会话一崩就退出；
	# 没有这行 getty 5 次重启后 start-limit-hit，tty1 变成没有登录提示的死屏。
	write_file /etc/systemd/system/getty@tty1.service.d/autologin.conf 644 <<'CONF'
[Unit]
StartLimitIntervalSec=0

[Service]
ExecStart=
ExecStart=-/usr/bin/agetty --noreset --noclear --autologin gemini %I $TERM
CONF
	: > "$ROOT/home/gemini/.bash_profile"
	hook desktop_profile >> "$ROOT/home/gemini/.bash_profile"
	chown_gemini .bash_profile
	# 登录 shell 换成 zsh 后读的是 ~/.zprofile（stage 9 会复制一份）；但 REUSE 构建在
	# zsh/p10k 已就位时会在 stage 9 开头 exit 0，那一份就永远不刷新（2026-12-15 实测：
	# 改了 niri-session 递归守卫，REUSE 出的镜像里 .zprofile 还是旧的）。这里补一次。
	if [ -f "$ROOT/home/gemini/.zprofile" ] || grep -q '^gemini:.*:/usr/bin/zsh$' "$ROOT/etc/passwd" 2>/dev/null; then
		cp -f "$ROOT/home/gemini/.bash_profile" "$ROOT/home/gemini/.zprofile"
		chown_gemini .zprofile
	fi
fi

# --- 键盘：Fn 层在 keyd，普通/Shift 修正在 XKB ------------------------------
# Fn 键上报 KEY_LEFTMETA，XKB 的 level3 会把 Fn+X 变成 Super+X 被合成器吃掉，
# 所以 Fn 层放在合成器下面的 keyd。XKB 只改三个与键帽不符的键。
if [ -f /desktop-configs/keyd/default.conf ]; then
	install -d "$ROOT/etc/keyd"
	install -m644 /desktop-configs/keyd/*.conf "$ROOT/etc/keyd/"
	ln_wants multi-user.target keyd.service
fi

# rtkit 给 PipeWire 实时优先级；不装的话每次开机都报 RTKit error: ServiceUnknown。
ln_wants multi-user.target rtkit-daemon.service

# mt6797 的 wifi 驱动在老内核里没有 CQM/roam 支持，靠这个 timer 主动换 AP。
ln_wants_local timers.target gemini-wifi-bestap.timer

# xkeyboard-config 的 /usr/share/X11/xkb 是符号链接，install -D 会失败（而且相对
# 解析会写进构建主机），先解析成镜像里的真实目录。
XKBROOT="$ROOT/usr/share/X11/xkb"
if [ -L "$XKBROOT" ]; then
	XKBROOT="$ROOT$(readlink "$XKBROOT")"
fi
if [ -f /desktop-configs/gemini-xkb-symbols ]; then
	mkdir -p "$XKBROOT/symbols"
	install -m644 /desktop-configs/gemini-xkb-symbols "$XKBROOT/symbols/gemini"

	# Plasma 6 会话坚持用 stock "us" 布局（不管 kxkbrc 写什么都会改回 us），
	# 所以四个键的覆盖直接打进 symbols/us 的 basic 段；symbols/gemini 仍安装，
	# 终端里 / 系统设置里还能按名字选。
	#
	# 打补丁的实现只在 /usr/local/bin/gemini-image-patches 里（overlay 已经拷进
	# $ROOT，见本文件前面的 cp -a /overlay/）。这样"镜像里打的那一次"和"设备
	# 升级后 pacman 钩子重打的那一次"永远是同一份逻辑，不会各写一套慢慢跑偏。
	if [ -x "$ROOT/usr/local/bin/gemini-image-patches" ]; then
		# 在 chroot 里跑：构建容器自己没装 python3，而镜像里有（系统监视器页面
		# 那段处理要用它）。--root / 是因为已经在镜像根里了。
		in_root <<'EOS' || say "警告：gemini-image-patches 返回非 0（包内补丁可能没打全）"
bash /usr/local/bin/gemini-image-patches --root / --quiet || exit 1
EOS
	else
		say "警告：$ROOT/usr/local/bin/gemini-image-patches 不存在，symbols/us 四个键没有覆盖"
	fi

	mkdir -p "$ROOT/home/gemini/.config"
	write_file /home/gemini/.config/kxkbrc 644 <<'KX'
[Layout]
LayoutList=us
Model=pc105
Options=
ResetOldOptions=true
Use=true
KX
	chown_gemini .config/kxkbrc
fi

# 桌面自己的系统级配置（locale、单元、掩码…）
hook desktop_system_units

# --- 桌面配置文件（rootfs/desktop-configs/<flavour>） ----------------------
if [ "${DESKTOP}" != none ]; then
	stage "$DESKTOP 桌面配置" 6
	install -d "$ROOT/home/gemini/.config" "$ROOT/home/gemini/Pictures/wallpapers"
	if [ -d /desktop-configs/wallpapers ]; then
		cp -a /desktop-configs/wallpapers/. "$ROOT/home/gemini/Pictures/wallpapers/"
	fi
	if [ -d "/desktop-configs/$DESKTOP" ]; then
		cp -a "/desktop-configs/$DESKTOP/." "$ROOT/home/gemini/.config/"
		# 不属于 ~/.config 的东西
		rm -rf "$ROOT/home/gemini/.config/bin" \
		       "$ROOT/home/gemini/.config/udev" \
		       "$ROOT/home/gemini/.config/autostart.tmp" 2>/dev/null || true
		# 托盘两个进程合并成 gemini-tray 之后，旧的自启条目不能留在树里：
		# REUSE 构建只覆盖不删除，留着就会再起两个独立的 python 托盘。
		rm -f "$ROOT/home/gemini/.config/autostart/gemini-fm-tray.desktop" \
		      "$ROOT/home/gemini/.config/autostart/gemini-gnss-tray.desktop" 2>/dev/null || true
	fi
	hook desktop_config
	chown_gemini .config
	chown_gemini Pictures
fi

# gpg-agent 的 socket 是运行期产物，不要进镜像。
rm -f "$ROOT"/etc/pacman.d/gnupg/S.* 2>/dev/null || true

# ===========================================================================
# --- TouchpadEmulator：每个镜像都带（gemini-config 的 touchpad 开关要用）---
# 相对触摸板模式用上游 CalcProgrammer1/TouchpadEmulator（C/GPL-2，钉提交），
# 抓触摸屏、通过 /dev/uinput 喂虚拟鼠标（内核 CONFIG_INPUT_UINPUT=m）。
stage "编译并安装 TouchpadEmulator" 7
beat_start "TouchpadEmulator（chroot 里 make）"

# FM 源码：in_root 是 chroot 到 $ROOT，看不到容器的 /tools，先拷进去
rm -rf "$ROOT/tmp/fm-src"
if [ -d /tools/fm ]; then
	install -d "$ROOT/tmp/fm-src"
	cp -a /tools/fm/. "$ROOT/tmp/fm-src/"
	chmod -R a+rX "$ROOT/tmp/fm-src"
else
	warn "找不到 /tools/fm（tools 没挂进容器？），镜像里不会有收音机工具"
fi

# 设备侧 C 小工具（gemini-lid-state / gemini-input-activity，原来都是 python3）：
# 它们被合盖守护和 idle-dim 的判定路径同步调用，python 的 103 ms 解释器启动
# 在这条路上纯属浪费（见 docs/OPTIMIZE-TODO-CN.md §41）。
rm -rf "$ROOT/tmp/device-src"
if [ -d /tools/device ]; then
	install -d "$ROOT/tmp/device-src"
	cp -a /tools/device/. "$ROOT/tmp/device-src/"
	chmod -R a+rX "$ROOT/tmp/device-src"
	# 纯 python 的设备工具（不需要编译器）：MD1 冷启动的文件系统权威注册器。
	# 放在 chroot 块之外——REUSE 构建会整体跳过那个块，但文件安装必须每次都跑。
	install -Dm755 "$ROOT/tmp/device-src/md1-fs-register.py" \
		"$ROOT/usr/local/bin/md1-fs-register.py" 2>/dev/null || \
		warn "md1-fs-register.py 没装进镜像（/tools/device 里没有？）"
else
	warn "找不到 /tools/device（tools 没挂进容器？），镜像里不会有 C 版设备工具"
fi

# 旧的 Python FM/GNSS 托盘模块已并入 C 版 gemini-tray：REUSE 基线里还带着这两个
# 文件（overlay 只覆盖不删除），每次构建显式删掉，别留在镜像里误导排查。
rm -f "$ROOT/usr/local/bin/gemini-fm-tray" "$ROOT/usr/local/bin/gemini-gnss-tray"


# GUI/皮肤是纯文件拷贝，任何构建（含 REUSE）都必须刷新一次：
# 否则 REUSE 时会走进下面的"已装好就跳过"分支，改了 gemini-radio.py 也进不了镜像。
if in_root <<'EOS'
[ -d /tmp/fm-src ] || exit 0
install -Dm755 /tmp/fm-src/gemini-radio.py /usr/local/bin/gemini-radio
install -Dm644 /tmp/fm-src/gemini-radio-skins.py /usr/local/bin/gemini-radio-skins.py
install -Dm644 /tmp/fm-src/gemini-radio.desktop /usr/share/applications/gemini-radio.desktop
python3 -m py_compile /usr/local/bin/gemini-radio >/dev/null 2>&1 || true
rm -rf /usr/local/bin/__pycache__
echo "GUI/皮肤文件已刷新"
EOS
then
	say "GUI/皮肤文件已刷新（每次构建都会做）"
fi

if in_root <<'EOS'
# 增量构建：上次已经编译装好了就跳过（gcc 装/卸 + clone + make，qemu 下 38 s）
# 但源文件比装好的二进制新时必须重编 —— 否则改了 gemini-fm-audio.c 的 REUSE
# 构建会把旧二进制继续装进镜像（2026-11-13 踩到：直通模式改了 C 代码，镜像里还是旧的）。
stale=0
for pair in "gemini-fm-audio.c:/usr/local/bin/gemini-fm-audio" \
            "fmtools/fm.c:/usr/local/bin/fm" \
            "fmtools/fmscan.c:/usr/local/bin/fmscan"; do
	src=${pair%%:*}; dst=${pair##*:}
	[ -f "/tmp/fm-src/$src" ] || continue
	[ -x "$dst" ] && [ "$dst" -nt "/tmp/fm-src/$src" ] || stale=1
done
# 设备侧 C 小工具：同样"源文件比装好的二进制新就重编"；另外只要装好的不是
# ELF（还是旧 python 脚本 / 编译失败留下的残缺）也必须重编。
for t in gemini-lid-state gemini-input-activity gemini-power-guard \
         gemini-lid-watch gemini-gnss-nmea gemini-scale-guard gemini-tray; do
	src=/tmp/device-src/$t.c
	dst=/usr/local/bin/$t
	if [ -f "$src" ]; then
		[ -x "$dst" ] && [ "$dst" -nt "$src" ] || stale=1
	fi
	head -c4 "$dst" 2>/dev/null | grep -q ELF || stale=1
done
[ -e /.gemini-reuse ] && [ -x /usr/bin/TouchpadEmulator ] && [ "$stale" = 0 ] && \
	[ -x /usr/local/bin/gemini-fm-audio ] && [ -x /usr/local/bin/fm ] && \
	[ -x /usr/local/bin/gemini-lid-state ] && [ -x /usr/local/bin/gemini-input-activity ] && \
	[ -x /usr/local/bin/gemini-power-guard ] && [ -x /usr/local/bin/gemini-lid-watch ] && \
	[ -x /usr/local/bin/gemini-gnss-nmea ] && [ -x /usr/local/bin/gemini-scale-guard ] && \
	[ -x /usr/local/bin/gemini-tray ] && \
	[ -x /usr/local/bin/gemini-radio ] && [ -f /usr/local/bin/gemini-radio-skins.py ] && exit 0
pacman -S --noconfirm --needed --disable-download-timeout --disable-sandbox \
	gcc make pkgconf git dbus-glib >/dev/null
rm -rf /tmp/TouchpadEmulator
git clone -q https://github.com/CalcProgrammer1/TouchpadEmulator /tmp/TouchpadEmulator
cd /tmp/TouchpadEmulator
git checkout -q aa6a4871658177880dcb7f140d15563546c1a2d6
# 指令集：两簇 A53/A72 都是 ARMv8.0-A + CRC + Crypto，所以这三个扩展可以直接用；
# 不要上 armv8.2/sve/sve2（A72 不支持）。上游 Makefile 用 `CC ?= gcc`、没有 CFLAGS
# 变量，所以从 CC 里带优化参数最稳（不会覆盖它自己的 pkg-config 标志）。
make CC="gcc -O2 -march=armv8-a+crc+crypto" >/dev/null
install -Dm755 TouchpadEmulator /usr/bin/TouchpadEmulator
cd /
rm -rf /tmp/TouchpadEmulator

# --- FM：现成的 fmtools（fm/fmscan）＋ 自己的音频桥 ---
# FM 的音频不走 ALSA 普通播放路径（CONSYS 内部 I2S → AFE Hostless_FM），任何
# 通用收音机程序都不会去开它，所以调台用现成的 fmtools，出声靠 gemini-fm-audio。
# 源码来自 /tmp/fm-src（宿主机拷进来的，chroot 里没有容器的 /tools）。
# 这里失败只告警：不能把上面已装好的 TouchpadEmulator 一起拖垮。
if [ -d /tmp/fm-src ]; then
	# qemu-user 下 collect2（链接驱动）会偶发 "internal compiler error:
	# Segmentation fault"，重试即可（同一份源码上一次构建能编过）。
	fm_gcc() {
		local i=1
		while [ "$i" -le 3 ]; do
			"$@" && return 0
			echo "warning: 编译失败（第 $i 次），重试：$*" >&2
			i=$((i + 1))
			sleep 2
		done
		return 1
	}
	fm_ok=1
	for f in fm fmscan; do
		if fm_gcc gcc -O2 -march=armv8-a+crc+crypto -o "/usr/local/bin/$f" "/tmp/fm-src/fmtools/$f.c" \
			/tmp/fm-src/fmtools/fmlib.c -lm -DVERSION='"2.0.8"'; then
			chmod 755 "/usr/local/bin/$f"
		else
			fm_ok=0
		fi
	done
	if [ "$fm_ok" = 1 ] && fm_gcc gcc -O2 -march=armv8-a+crc+crypto -o /usr/local/bin/gemini-fm-audio /tmp/fm-src/gemini-fm-audio.c; then
		chmod 755 /usr/local/bin/gemini-fm-audio
		install -Dm755 /tmp/fm-src/gemini-radio.py /usr/local/bin/gemini-radio
		# 皮肤定义（界面显示与功能分离）：脚本按同目录找它
		install -Dm644 /tmp/fm-src/gemini-radio-skins.py /usr/local/bin/gemini-radio-skins.py
		[ -f /usr/local/bin/gemini-radio-skins.py ] && echo "皮肤文件 OK" >&2
		install -Dm644 /tmp/fm-src/gemini-radio.desktop /usr/share/applications/gemini-radio.desktop
		python3 -m py_compile /usr/local/bin/gemini-radio || echo "warning: gemini-radio 语法检查失败" >&2
		rm -rf /usr/local/bin/__pycache__
	else
		echo "warning: FM 工具编译失败，镜像里不会有 fm/fmscan/gemini-fm-audio" >&2
	fi
else
	echo "warning: /tmp/fm-src 不存在，跳过 FM 工具" >&2
fi

# --- 设备侧 C 小工具 ---------------------------------------------------------
# 源码在 tools/device/（宿主机拷进 /tmp/device-src）。必须在 gcc 装好之后编，
# 所以放在这一段（stage 7 的 chroot 里）；不能按"二进制比源码新"就跳过 ——
# REUSE 从 base tar 解出来的旧文件也可能是 python（2026-11-19 踩过），
# 所以 reuse 守卫里用的是"不是 ELF 就重编"。
for t in gemini-lid-state gemini-input-activity gemini-power-guard \
         gemini-lid-watch gemini-gnss-nmea gemini-scale-guard gemini-tray; do
	src="/tmp/device-src/$t.c"
	dst="/usr/local/bin/$t"
	[ -f "$src" ] || { echo "warning: 缺源码 $src" >&2; continue; }
	cflags=""
	libs=""
	case "$t" in
		gemini-gnss-nmea) libs="-lm" ;;
		gemini-tray)
			cflags="$(pkg-config --cflags gio-2.0)"
			libs="$(pkg-config --libs gio-2.0)"
			;;
	esac
	i=1
	while [ "$i" -le 3 ]; do
		if gcc -O2 -s -march=armv8-a+crc+crypto $cflags -o "$dst" "$src" $libs; then
			chmod 755 "$dst"
			echo "编译 $t" >&2
			break
		fi
		echo "warning: $t 编译失败（第 $i 次），重试" >&2
		i=$((i + 1))
		sleep 2
	done
	head -c4 "$dst" 2>/dev/null | grep -q ELF || \
		echo "warning: $t 编出来不是 ELF（还是旧脚本？）" >&2
done

# 保持镜像精简：工具链只为上面这一次编译存在
pacman -Rns --noconfirm gcc make pkgconf >/dev/null 2>&1 || true
EOS
then
	say "TouchpadEmulator installed"
else
	warn "TouchpadEmulator build failed (touchpad switch will be hidden)"
fi
rm -rf "$ROOT/tmp/fm-src"
rm -rf "$ROOT/tmp/device-src"

# ===========================================================================
# --- yay + pi coding agent（每个 Arch 镜像默认都带） -----------------------
# yay 让设备上不用先手工 bootstrap base-devel 就能用 AUR（yay-bin 是预编译包，
# 构建时不需要 go）。pi 是本项目开发用的 agent，设备开箱即用；API key 从构建机
# 的 secrets 目录（只读挂载在 /secrets）注入，绝不进仓库。
beat_stop
stage "安装 yay-bin + pi（npm，qemu 下较慢）" 8
beat_start "yay + pi"

# in_root 会 chroot 进 $ROOT，看不到容器的 /pkgcache，先把预制的 yay 包拷进去。
rm -rf "$ROOT/tmp/pkgcache"
if compgen -G "/pkgcache/yay-bin-*.pkg.tar.zst" >/dev/null 2>&1; then
	install -d "$ROOT/tmp/pkgcache"
	cp -f /pkgcache/yay-bin-*.pkg.tar.zst "$ROOT/tmp/pkgcache/"
fi

if in_root <<'EOS'
# 增量构建：yay 与 pi 都在就跳过（makepkg + npm，qemu 下 283 s）；
# 下面的 ~/.pi 配置和 API key 仍然会刷新。
# HOST_INSTALL_PI=1 时 pi 由宿主 npm 装（qemu 里 npm 要 200 s 以上），
# 这时只看 yay 在不在。
if [ "${HOST_INSTALL_PI:-0}" = 1 ]; then
	[ -e /.gemini-reuse ] && [ -x /usr/bin/yay ] && exit 0
else
	[ -e /.gemini-reuse ] && [ -x /usr/bin/yay ] && [ -x /usr/bin/pi ] && exit 0
fi
# pi 是 node 程序，设备上要有 node（npm 一起留着，用户自己装东西方便）。
pacman -S --noconfirm --needed --disable-download-timeout --disable-sandbox \
	nodejs npm >/dev/null
# yay：优先装宿主预制的包（tools/build-yay-pkg.sh 打的 yay-bin，AUR 通不通都无所谓）。
# 没有那个包时退回老路（git clone AUR + makepkg），失败只告警。
yay_pkg=$(ls /tmp/pkgcache/yay-bin-*.pkg.tar.zst 2>/dev/null | head -1)
if [ -n "$yay_pkg" ]; then
	pacman -U --noconfirm --disable-sandbox "$yay_pkg" >/dev/null || true
else
	# makepkg 不允许 root，而且镜像里 stock 的 nobody 账号是过期的
	# （su: 用户帐户已失效），所以用真正的用户 gemini 编译。
	pacman -S --noconfirm --needed --disable-download-timeout --disable-sandbox \
		git base-devel >/dev/null 2>&1 || true
	rm -rf /tmp/yay-bin
	if git clone -q https://aur.archlinux.org/yay-bin.git /tmp/yay-bin 2>/dev/null; then
		chown -R gemini:gemini /tmp/yay-bin
		su gemini -c "cd /tmp/yay-bin && makepkg -f --noconfirm --nodeps" >/dev/null 2>&1 || true
		pacman -U --noconfirm --disable-sandbox /tmp/yay-bin/*.pkg.tar.* >/dev/null 2>&1 || true
		rm -rf /tmp/yay-bin
	fi
fi
# npm 11+/12 去掉了 --unsafe-perm，直接装即可。宿主装（HOST_INSTALL_PI=1）时跳过。
if [ "${HOST_INSTALL_PI:-0}" != 1 ]; then
	npm install -g --no-audit --no-fund @earendil-works/pi-coding-agent >/dev/null
fi
EOS
then
	install -d "$ROOT/home/gemini/.pi/agent"
	for f in settings.json models.json models-store.json; do
		[ -f "/secrets/pi/$f" ] && install -m600 "/secrets/pi/$f" \
			"$ROOT/home/gemini/.pi/agent/$f"
	done
	if [ -n "${PI_API_KEY_ENV:-}" ] && [ -f "/secrets/pi/${PI_API_KEY_ENV}.key" ]; then
		KEY="$(cat "/secrets/pi/${PI_API_KEY_ENV}.key")"
		install -d "$ROOT/home/gemini/.config/environment.d"
		# environment.d 只认 KEY=value：带 "export " 前缀会被 systemd 判成
		# invalid variable name 并整行丢掉（2026-11-06 在 A 机上实测过）。
		printf '%s=%s\n' "$PI_API_KEY_ENV" "$KEY" \
			> "$ROOT/home/gemini/.config/environment.d/50-pi.conf"
		chmod 0600 "$ROOT/home/gemini/.config/environment.d/50-pi.conf"
		say "pi API key installed as $PI_API_KEY_ENV"
	else
		say "NOTE: no pi API key found; pi will ask on first run"
	fi
	chown_gemini .pi
	chown_gemini .config/environment.d
	say "yay + pi installed"
else
	warn "yay/pi install failed (image ships without them)"
fi

# ===========================================================================
# --- shell extras：zsh + powerlevel10k + 补全/高亮 + fastfetch + Nerd 字体 --
# 两个坑：p10k 没打包（钉提交 clone）；zsh 成为 *登录* shell 之后桌面会话在
# ~/.bash_profile 里的启动段就读不到了，必须复制成 ~/.zprofile，否则开机只有裸控制台
# （2026-11-01 真机踩过）。
if [ "${GEMINI_SHELL_EXTRAS:-1}" = 1 ]; then
	beat_stop
	stage "shell extras：zsh + p10k + 补全/高亮 + fastfetch + Nerd 字体" 9

	# chroot 看不到容器里的 /p10k-src，先拷进树里（4.3 MB，几秒）
	rm -rf "$ROOT/tmp/p10k-src"
	if [ -d /p10k-src ]; then
		install -d "$ROOT/tmp"
		cp -a /p10k-src "$ROOT/tmp/p10k-src"
	fi

	if in_root <<'EOS'
# 增量构建：zsh/p10k/fastfetch 都在就跳过 pacman 与 clone（模板仍在下面重写）
[ -e /.gemini-reuse ] && [ -x /usr/bin/zsh ] && [ -d /usr/share/zsh-theme-powerlevel10k ] && exit 0
pacman -S --noconfirm --needed --disable-download-timeout --disable-sandbox \
	zsh git fastfetch ttf-meslo-nerd \
	zsh-completions zsh-autosuggestions zsh-syntax-highlighting \
	bash-completion >/dev/null
fc-cache -f >/dev/null 2>&1 || true
# 宿主已经把 powerlevel10k 克隆好挂在 /p10k-src（qemu 里 git clone 要十几分钟）；
# 没有就退回容器里 clone（钉提交）。
rm -rf /tmp/p10k
if [ -d /tmp/p10k-src ]; then
	cp -a /tmp/p10k-src /tmp/p10k
else
	git clone -q https://github.com/romkatv/powerlevel10k /tmp/p10k
	git -C /tmp/p10k checkout -q d05a1b00f9a61f9578bf9dc19b8451942dde8734
fi
rm -rf /usr/share/zsh-theme-powerlevel10k
install -d /usr/share/zsh-theme-powerlevel10k
cp -a /tmp/p10k/. /usr/share/zsh-theme-powerlevel10k/
rm -rf /usr/share/zsh-theme-powerlevel10k/.git /tmp/p10k
install -m644 /usr/share/zsh-theme-powerlevel10k/config/p10k-lean.zsh \
	/home/gemini/.p10k.zsh
# p10k 的 gitstatus 加速器是运行时从 GitHub 下载的二进制：设备开机常常还没网，
# 于是每次开终端都卡在 "fetching gitstatusd"。关掉它，走 p10k 自己的慢速 git 路径。
cat >> /home/gemini/.p10k.zsh <<'P10K'

# --- Gemini: 不下载 gitstatusd（开机没网时终端会一直刷 "fetching gitstatusd"）---
typeset -g POWERLEVEL9K_DISABLE_GITSTATUS=true
P10K
install -d /etc/fonts/conf.d
cat > /etc/fonts/conf.d/60-gemini-nerd-fonts.conf <<'FONTCONF'
<?xml version="1.0"?>
<!DOCTYPE fontconfig SYSTEM "urn:fontconfig:fonts.dtd">
<fontconfig>
  <!-- powerlevel10k 要的是 "MesloLGS NF"；Arch 包把同一族叫 "MesloLGS Nerd Font"。 -->
  <alias binding="same">
    <family>MesloLGS NF</family>
    <prefer><family>MesloLGS Nerd Font</family></prefer>
  </alias>
  <!-- Meslo 缺的图标（devicons/font-awesome/天气…）由完整的 Nerd Font 符号集兜底。 -->
  <match target="pattern">
    <test name="family"><string>monospace</string></test>
    <edit name="family" mode="append" binding="weak">
      <string>Symbols Nerd Font</string>
    </edit>
  </match>
  <match target="pattern">
    <test name="family"><string>sans-serif</string></test>
    <edit name="family" mode="append" binding="weak">
      <string>Symbols Nerd Font</string>
    </edit>
  </match>
</fontconfig>
FONTCONF
usermod -s /usr/bin/zsh gemini
if [ -f /home/gemini/.bash_profile ]; then
	cp -f /home/gemini/.bash_profile /home/gemini/.zprofile
fi
EOS
	then
		install -m644 /desktop-configs/shell/zshrc "$ROOT/home/gemini/.zshrc"
		chown_gemini .zshrc
		chown_gemini .p10k.zsh
		chown_gemini .zprofile
		say "shell extras installed (login shell: zsh)"
	else
		warn "shell extras failed; the image keeps bash"
	fi
fi

# 桌面收尾钩子（可选）
hook desktop_post

# ===========================================================================
beat_stop
stage "清理 setuid / 伪文件系统" 10

# 增量构建用的标记文件绝不能进镜像
rm -f "$ROOT/.gemini-reuse"

# 2026-11-25：这棵 REUSE 基线里混进了 10-27 留下的手工 mask ——
# /etc/systemd/system/{suspend,sleep}.target → /dev/null。后果是 KDE 电源管理的
# 「挂起会话」和 `systemctl suspend` 都被 logind 直接拒绝：
#   systemd-logind: Unit suspend.target is masked, refusing operation
#   systemd-logind: Unit sleep.target is masked.   ← 解掉 suspend 之后还有这一层
# 我们自己的 systemd-suspend.service drop-in（→ gemini-suspend）因此永远轮不到。
# hibernate.target 继续屏蔽：这颗 SoC 只有 PSCI s2idle，没有真休眠（mem 会挂死）。
for t in suspend.target sleep.target suspend-then-hibernate.target; do
	if [ -L "$ROOT/etc/systemd/system/$t" ] || [ -f "$ROOT/etc/systemd/system/$t" ]; then
		rm -f "$ROOT/etc/systemd/system/$t"
		say "解除 mask：$t（KDE 电源管理 与 systemctl suspend 要能用）"
	fi
done

# 2026-11-25：mask systemd-rfkill（上游 ixoo gemini-base 70 的同一个结论）。
# gemini-wifi-recover 重载 mt6797-wifi 时会换掉 phy，systemd-rfkill 却把上次保存的
# rfkill 状态套到新 phy 上；而且它跨重启保留 —— 一旦某次存了 "blocked"，
# 重载后 WiFi 就再也开不回来（2026-11-12 那次 wlan0 消失后又撞上它），
# 也会和我们自己的 wifi 开关（state.conf）打架。
# 代价（已接受）：rfkill block 不再跨重启保留；开关语义由 gemini-config 负责。
for u in systemd-rfkill.service systemd-rfkill.socket; do
	[ -e "$ROOT/usr/lib/systemd/system/$u" ] || continue
	ln -sfn /dev/null "$ROOT/etc/systemd/system/$u"
	say "mask $u（rfkill 状态不再跨重启/跨 phy 保留）"
done

# gemini-fg-keep-save 只在关机/重启时跑（WantedBy=shutdown.target）。
# REUSE 构建只覆盖不删除，上一版留下的 multi-user 链接会把它变成"开机也跑"，
# 于是刚恢复的计数电量被当成"关机前的值"再存一遍（时间戳不再是真正的关机时刻）。
rm -f "$ROOT/etc/systemd/system/multi-user.target.wants/gemini-fg-keep-save.service"

# 2026-12-15：hicolor 的 icon-theme.cache 必须在 overlay 图标落盘之后再刷一次。
# 构建时 pacman/包内 hook 生成的那份是 overlay 之前做的（4776 B，里面一个 gemini-*
# 都没有，`strings … | grep -c gemini` = 0），而 Qt 的 QIconLoader 优先读 cache。
# KDE 的 KIconLoader 直接扫目录所以看不出来；niri/DMS（Quickshell）按 IconName 查
# 托盘图标，查不到就画成品红方块（2026-12-15 上机：FM/GNSS 两个托盘图标都是彩色块）。
if [ -x "$ROOT/usr/bin/gtk-update-icon-cache" ] && [ -d "$ROOT/usr/share/icons/hicolor" ]; then
	in_root <<'EOS' && say "刷新 hicolor 图标缓存（Qt/QIconLoader 依赖它，否则 gemini-* 托盘图标找不到）"
for d in /usr/share/icons/hicolor; do gtk-update-icon-cache -f -t "$d" >/dev/null 2>&1 || true; done
EOS
fi

umount "$ROOT/proc" 2>/dev/null || true
umount "$ROOT/sys" 2>/dev/null || true
umount "$ROOT/dev" 2>/dev/null || true
umount "$ROOT/var/cache/pacman/pkg" 2>/dev/null || true
umount "$ROOT" 2>/dev/null || true

# 从 overlay/host 拷进来的文件属主是构建用户；装好的系统必须是 root 所有
# （sudoers、模块、docs…）。/home/gemini 由 useradd 建，不要动。
#
# chown 会清掉 setuid/setgid 位（曾导致 su/passwd/pkexec/mount 静默坏掉），
# 所以先记下特殊位，改完属主再补回来。
SETID_LIST=/tmp/gemini-setid.list
( cd "$ROOT" && find etc usr boot var -xdev -type f \( -perm -4000 -o -perm -2000 \) -printf '%m %p\n' 2>/dev/null ) > "$SETID_LIST" || true
chown -R 0:0 "$ROOT/etc" "$ROOT/usr" "$ROOT/boot" "$ROOT/var" 2>/dev/null || true
# 光靠 SETID_LIST 不够：它记录的是"chown 前树上还在的位"，而 6xxx（setuid+setgid
# 同时置位，如 /usr/bin/unix_chkpwd 6755、/usr/bin/mount.cifs 6755）一旦丢过就再也
# 拿不回来——2026-11-09 实机就是因此"锁屏输正确密码永远失败"（pam_unix 靠
# unix_chkpwd 这个 setuid 助手校验密码）。所以再从 pacman 的 mtree 里把所有带
# setuid/setgid/sticky 的模式套一遍，两个来源互补。
if [ -d "$ROOT/var/lib/pacman/local" ]; then
	find "$ROOT/var/lib/pacman/local" -name mtree -type f 2>/dev/null | while IFS= read -r m; do
		gzip -dc "$m" 2>/dev/null \
			| awk '{mode="";for(i=2;i<=NF;i++) if($i ~ /^mode=/) mode=substr($i,6); if (mode ~ /^[1-7][0-7][0-7][0-7]$/) print mode, $1}' \
			| while read -r m_mode m_path; do
				[ -n "$m_mode" ] && [ -e "$ROOT/${m_path#./}" ] && \
					chmod "$m_mode" "$ROOT/${m_path#./}" 2>/dev/null || true
			done
	done
	say "re-applied setuid/setgid modes from pacman mtree"

	# 校验交给打包侧：tools/fix-rootfs-ownership.sh 在原生 x86 容器里从 mtree 恢复并
	# 逐条核对 setid，tools/check-image-ownership.sh 再验镜像里的 inode。这里以前
	# 又做一遍，等于在 qemu 里把 851 个 mtree 解压两遍 + 逐个 stat（实测一两分钟），
	# 纯重复（2026-11-18 去掉；上面那次"套一遍 mode"只花几秒，留着保底）。
fi
if [ -s "$SETID_LIST" ]; then
	while read -r mode path; do
		[ -n "$mode" ] && [ -n "$path" ] && chmod "$mode" "$ROOT/$path" 2>/dev/null || true
	done < "$SETID_LIST"
	say "restored $(wc -l < "$SETID_LIST") setuid/setgid files"
fi

# 无害但占地方的"垃圾"：装机包里带着、这块板子永远用不到的东西。2026-11-07 实测
# 清掉约 780 MiB（6.06G → 5.28G），所以要留的余量小得多。
#
#  * /usr/share/locale 493 MiB：KDE/Qt 的 80 多种翻译，只留中文和英文（zh_CN 10 MiB）；
#  * /usr/share/man 115 MiB + /usr/share/info 13 MiB：机器上没人 man（也没有 man 命令）；
#  * /usr/share/doc 168 MiB：KDE 帮助文档、ffmpeg/ImageMagick 的 HTML 手册；
#    /usr/share/licenses 里才是许可证正本，必须留着；
#  （2026-11-18 起**不删** Oxygen 图标与 AppStream：用户要求包和数据都保留）
#  * 旧记录：/usr/share/icons/oxygen + Oxygen_* 157 MiB：Plasma 6 默认 Breeze，这套没人选；
#  * 旧记录：/usr/share/swcatalog 29 MiB：AppStream 元数据，只有 Discover 软件中心用。
trim_junk() {
	local base="${1:?trim_junk 需要一个镜像根的路径}"
	local loc="$base/usr/share/locale"
	[ -d "$loc" ] && find "$loc" -mindepth 1 -maxdepth 1 -type d \
		! -name 'zh*' ! -name 'en*' -exec rm -rf {} + 2>/dev/null || true
	for d in man info doc; do
		[ -d "$base/usr/share/$d" ] &&
			find "$base/usr/share/$d" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true
	done
	# Oxygen 图标与 AppStream 数据保留（2026-11-18 用户决定）
	say "trimmed: locales(除 zh/en)/man/info/doc"
}

# 构建卫生：下面全是构建容器留下的状态，不该进镜像。/run 开机是 tmpfs，但里面的
# faillock 计数会在首次登录前就被 pam_faillock 认账。
rm -rf "$ROOT"/run/* "$ROOT"/run/.[!.]* 2>/dev/null || true
rm -rf "$ROOT"/tmp/* "$ROOT"/tmp/.[!.]* 2>/dev/null || true
chmod 1777 "$ROOT/tmp" 2>/dev/null || true
rm -rf "$ROOT/root/.npm" "$ROOT/root/.cache" "$ROOT/root/.zsh_history" "$ROOT/root/.bash_history" 2>/dev/null || true
rm -rf "$ROOT"/var/cache/pacman/pkg/* 2>/dev/null || true
say "hygiene: /run, /tmp, npm cache and pacman cache emptied"

# 上面那段是构建容器卫生；"装机包自带但用不到的东西"（locale/man/info/doc/Oxygen 图标/
# AppStream，约 780 MiB）改到**打包侧**删除：scripts/72-pack-rootfs.sh 里的 trim_junk()
# 在原生 x86 容器里几秒就完事，而在 qemu 里删这几十万个文件要一两分钟（2026-11-18）。
# 这里的 trim_junk() 留着给 ROOTFS_PACK=container 的回退路径用。
if [ "${PACK_ON_HOST:-0}" != 1 ]; then
	trim_junk "$ROOT"
fi

stage "生成 ext4 镜像 + tar.zst（mke2fs，${ROOTFS_SIZE_MB} MiB）" 11

# 打包跟体系结构无关（只是往镜像文件里写 inode + 数据），放在 qemu 容器里跑白白
# 慢 4-5 倍（371 s vs 宿主原生 70 s，2026-11-08 实测）。默认交给
# scripts/72-pack-rootfs.sh 在一次性的原生 alpine 容器里做；ROOTFS_PACK=container
# 可回退到老行为（容器内打包，不需要 docker 里再起容器）。
# 1) 把树交还给宿主用户（root->HOST_UID）。必须在 PACK_ON_HOST 的 exit 0 之前：
#    宿主侧的后续步骤（宿主 npm 装 pi、scripts/72 打包）要以普通用户身份写这棵树，
#    以前这里漏了，`npm install --prefix .../usr` 直接 EACCES（2026-11-18 踩到）。
#    这次 chown 同样会清 setuid/setgid，立刻补回；真正的 root:root 与 setid 由
#    tools/fix-rootfs-ownership.sh 在打包时统一校正。
# 结果要让非特权宿主用户能用（也能删）。这次 chown 同样会清 setuid/setgid，立刻补回；
# 属主由 tools/fix-rootfs-ownership.sh 在打包（scripts/71）前统一校正成 root:root。
chown -R "${HOST_UID:-0}:${HOST_GID:-0}" "$ROOT" 2>/dev/null || true
if [ -s "$SETID_LIST" ]; then
	while read -r mode path; do
		[ -n "$mode" ] && [ -n "$path" ] && chmod "$mode" "$ROOT/$path" 2>/dev/null || true
	done < "$SETID_LIST"
	say "re-applied $(wc -l < "$SETID_LIST") setuid/setgid modes after the host chown"
fi
if [ "${PACK_ON_HOST:-0}" = 1 ]; then
	say "打包交给宿主：scripts/72-pack-rootfs.sh（原生 x86_64 容器，mke2fs + zstd）"
	beat_stop
	progress_summary
	exit 0
fi
beat_start "mke2fs / zstd" 'echo "$(du -sm "$ROOT" 2>/dev/null | cut -f1) MB 树"'

ROOTFS_IMG="/out/gemini-rootfs.img"
rm -f "$ROOTFS_IMG"
mke2fs -q -t ext4 -F -L "$ROOTFS_LABEL" \
	-E root_owner=0:0,lazy_itable_init=0,lazy_journal_init=0 \
	-d "$ROOT" "$ROOTFS_IMG" "$((ROOTFS_SIZE_MB))M"

e2fsck -f -y "$ROOTFS_IMG" >/dev/null 2>&1 || true

tar -C "$ROOT" --numeric-owner -cf - . | zstd -f -T0 -6 -q -o /out/gemini-rootfs.tar.zst -

# 全量构建才更新"增量构建的起点"（tar 里带正确属主与 setuid 位，解出来就能直接用）。
if [ "$REUSE" != 1 ]; then
	cp -f /out/gemini-rootfs.tar.zst "$BASE_TAR"
	build_inputs_hash > "$BASE_META"
	say "增量构建缓存：$BASE_TAR（$(du -h "$BASE_TAR" | cut -f1)）"
elif [ "${ROOTFS_REUSE_FORCE:-0}" = 1 ]; then
	# 强行复用（只改了 build.sh 的注释/跳过逻辑）时把哈希记下来，否则以后
	# 每次 REUSE 都还要再加一次 FORCE。注意**不**替换 base tar：那是"装完包、
	# 还没打 overlay"的树，不能拿成品树去覆盖。
	build_inputs_hash > "$BASE_META"
	say "增量构建缓存哈希已更新（复用模式，base tar 不变）"
fi

chown "${HOST_UID:-0}:${HOST_GID:-0}" "$ROOTFS_IMG" /out/gemini-rootfs.tar.zst 2>/dev/null || true
chown -R "${HOST_UID:-0}:${HOST_GID:-0}" /out/cache/pacman-pkg /out/cache/gnupg 2>/dev/null || true
chown "${HOST_UID:-0}:${HOST_GID:-0}" "$BASE_TAR" "$BASE_META" 2>/dev/null || true

beat_stop
progress_summary

ls -lh "$ROOTFS_IMG" /out/gemini-rootfs.tar.zst
