#!/usr/bin/env bash
# Runs *inside* the arm64 container (see scripts/60-rootfs.sh).
set -euo pipefail

# Ensure the container itself has e2fsprogs for mke2fs -d.
if ! command -v mke2fs >/dev/null 2>&1; then
	pacman -Sy --noconfirm --needed --disable-sandbox e2fsprogs libarchive >/dev/null
fi

ROOT=/out/rootfs
TARBALL="/out/cache/$TARBALL_NAME"
[ -s "$TARBALL" ] || { echo "missing tarball $TARBALL" >&2; exit 1; }

# --- progress output -------------------------------------------------------
# /lib-progress.sh is mounted by scripts/60-rootfs.sh; the fallbacks keep the
# script usable when it is run by hand.
if [ -r /lib-progress.sh ]; then
	. /lib-progress.sh
else
	stage() { printf '\n[ %s ] %s\n' "${2:-stage}" "$1" >&2; }
	stage_total() { :; }
	beat_start() { :; }
	beat_stop() { :; }
	with_beat() { shift; "$@"; }
	progress_summary() { :; }
fi
stage_total 11

stage "解包 rootfs 骨架" 1
echo "[rootfs] extracting $TARBALL_NAME"
rm -rf "$ROOT"
mkdir -p "$ROOT"
bsdtar -xpf "$TARBALL" -C "$ROOT"

# pacman needs some pseudo filesystems while running post-install scripts.
# Binding $ROOT onto itself makes it a mount point, which pacman needs for
# its free-space check when running inside a plain chroot.
mount --bind "$ROOT" "$ROOT"
mkdir -p "$ROOT/var/cache/pacman/pkg"
mkdir -p /out/cache/pacman-pkg
mount --bind /out/cache/pacman-pkg "$ROOT/var/cache/pacman/pkg"
mount -t proc proc "$ROOT/proc" 2>/dev/null || true
mount -t sysfs sysfs "$ROOT/sys" 2>/dev/null || true
mount --bind /dev "$ROOT/dev" 2>/dev/null || true
# The ALARM tarball ships /etc/resolv.conf as a symlink to systemd-resolved's
# runtime file, which does not exist yet; replace it with a real file.
mkdir -p "$ROOT/run/systemd/resolve"
rm -f "$ROOT/etc/resolv.conf"
if ! cp -L /etc/resolv.conf "$ROOT/etc/resolv.conf" 2>/dev/null; then
	printf 'nameserver 1.1.1.1\nnameserver 223.5.5.5\n' > "$ROOT/etc/resolv.conf"
fi
cp "$ROOT/etc/resolv.conf" "$ROOT/etc/resolv.conf.gemini"

# The ALARM redirector (mirror.archlinuxarm.org) is load-balanced and some of
# its backends answer with an empty reply, which aborts the whole build with
# "failed retrieving file 'extra.db' ... Empty reply from server".  Pin one
# working mirror first, keep the redirector as a fallback.  Override with
# ALARM_MIRROR=http://<mirror> on the make command line.
ALARM_MIRROR="${ALARM_MIRROR:-http://ca.us.mirror.archlinuxarm.org}"
echo "[rootfs] pacman mirror: $ALARM_MIRROR"
cat > "$ROOT/etc/pacman.d/mirrorlist" <<EOF
# written by scripts/60-rootfs-inner.sh (override with ALARM_MIRROR=...)
Server = ${ALARM_MIRROR}/\$arch/\$repo
Server = http://mirror.archlinuxarm.org/\$arch/\$repo
EOF

if [ ! -f "$ROOT/etc/pacman.d/gnupg/pubring.gpg" ]; then
	if [ -d /out/cache/gnupg ]; then
		echo "[rootfs] restoring cached pacman keyring"
		cp -a /out/cache/gnupg "$ROOT/etc/pacman.d/"
	else
		echo "[rootfs] initialising pacman keyring"
		chroot "$ROOT" pacman-key --init
		chroot "$ROOT" pacman-key --populate archlinuxarm
		rm -rf /out/cache/gnupg
		cp -a "$ROOT/etc/pacman.d/gnupg" /out/cache/gnupg
	fi
fi

stage "pacman：基础系统 + 图形栈 + 桌面（qemu，最慢的一段）" 2
beat_start "装包阶段"

chroot "$ROOT" /bin/bash -euo pipefail -c '
	# Drop the stock kernel and the (currently useless) firmware blobs
	# before upgrading: this avoids mkinitcpio running under qemu and
	# keeps the image small.  Install linux-firmware later if you enable
	# Wi-Fi/Bluetooth/USB.
	pacman -Rdd --noconfirm --disable-sandbox linux-aarch64 || true
	pacman -Qq | grep ^linux-firmware | \
		xargs -r pacman -Rdd --noconfirm --disable-sandbox || true

	retry() {
		local n=0
		until "$@"; do
			n=$((n + 1))
			[ "$n" -ge 6 ] && return 1
			echo "retrying ($n/6): $*" >&2
			sleep 5
		done
	}
	retry pacman -Syu --noconfirm --needed --disable-download-timeout --disable-sandbox
	# The filesystem upgrade may replace /etc/resolv.conf with a dangling
	# systemd-resolved symlink; restore it before downloading more.
	cp /etc/resolv.conf.gemini /etc/resolv.conf 2>/dev/null || true
	echo "[rootfs]   · 基础包（sudo/ssh/网络/蓝牙/alsa…）"
	retry pacman -S --noconfirm --needed --disable-download-timeout --disable-sandbox \
		sudo openssh vim nano htop less kbd terminus-font which \
		i2c-tools usbutils pciutils evtest \
		networkmanager dhcpcd zram-generator bash-completion \
		wpa_supplicant iw iproute2 wireless-regdb dialog libnewt \
		bluez bluez-utils alsa-utils
	# Shared graphical stack for every desktop.
	if [ "${DESKTOP:-none}" != none ]; then
		echo "[rootfs]   · 图形栈（mesa/pipewire/字体/portal…）"
		retry pacman -S --noconfirm --needed --disable-download-timeout --disable-sandbox \
			mesa mesa-utils libglvnd fontconfig noto-fonts noto-fonts-cjk \
			noto-fonts-emoji ttf-dejavu \
			ttf-nerd-fonts-symbols ttf-nerd-fonts-symbols-mono \
			pipewire pipewire-pulse wireplumber wlr-randr \
			xdg-desktop-portal xdg-user-dirs polkit udisks2 upower \
			rtkit keyd git sassc
	fi
	# noto-fonts-cjk 装 7 个 Sans 字重 + 7 个 Serif（每个 TTC 16-27 MB），而 Qt 会把用到的
	# 整份 TTC 都读进内存：实测 A 机上 quickshell 的 /usr/share/fonts/noto-cjk 占 215 MB RSS
	# （Bold 97 + Medium 77 + Regular 40）。界面只用 Sans 的 Regular + Bold，其余删掉，
	# 并用 pacman 的 NoExtract 防止升级时又装回来 —— 实测 RSS 掉 110-150 MB，外观无变化。
	if [ -d /usr/share/fonts/noto-cjk ]; then
		find /usr/share/fonts/noto-cjk -name "NotoSansCJK-*.ttc" \
			! -name "NotoSansCJK-Regular.ttc" ! -name "NotoSansCJK-Bold.ttc" -delete
		rm -f /usr/share/fonts/noto-cjk/NotoSerifCJK-*.ttc
		fc-cache -f >/dev/null 2>&1 || true
		if ! grep -q "noto-cjk" /etc/pacman.conf; then
			# NoExtract is an [options] directive; appending to the end of the
			# file lands it in the last repository section ([aur]), where pacman
			# warns "directive 'NoExtract' in section 'aur' not recognized" on
			# every single call.  Insert it right after [options] instead.
			{
				echo "NoExtract = usr/share/fonts/noto-cjk/NotoSerifCJK-*.ttc"
				for w in Black DemiLight Light Medium Thin; do
					echo "NoExtract = usr/share/fonts/noto-cjk/NotoSansCJK-$w.ttc"
				done
			} > /tmp/noextract.conf
			sed -i "/^\[options\]/r /tmp/noextract.conf" /etc/pacman.conf
			rm -f /tmp/noextract.conf
		fi
	fi
	case "${DESKTOP:-none}" in
	kde)
		echo "[rootfs]   · 桌面包：kde（plasma-meta + fcitx5）"
		retry pacman -S --noconfirm --needed --disable-download-timeout --disable-sandbox \
			plasma-meta konsole dolphin \
			xdg-desktop-portal-kde polkit-kde-agent \
			fcitx5 fcitx5-qt fcitx5-gtk fcitx5-chinese-addons fcitx5-configtool
		;;
	nextkde)
		# NextKDE (KOS Desktop Shell) 是 Quickshell 写的"接管 Plasma 桌面"的 shell：
		# KWin 仍然当合成器，plasmashell 被它替代。quickshell 在 ALARM extra 里有，
		# 但 NextKDE 的 kos-platform（C++/Qt/KWin）和 kos-data-service（Go）没有包，
		# 而本仓库的镜像构建跑在 qemu 里（--platform linux/arm64），编译这种工程要好
		# 几个小时——所以镜像里只装运行环境：源码由 scripts/61-nextkde-bake.sh 在主机上
		# （qemu arm64 容器里）编译好直接塞进 rootfs，镜像里不带 gcc/go/cmake
		# 这些构建工具（省 ~1.5 GB，p29 只有 6 GB）。
		# spectacle：gemini-screenshot（Fn+R）和真机自测都要它；KOS 的剪贴板历史
		# 需要 wl-clipboard（wl-paste）+ cliphist，否则 kos-platform 每次启动都警告
		# "Clipboard history disabled; optional tools missing"。
		retry pacman -S --noconfirm --needed --disable-download-timeout --disable-sandbox \
			kwin plasma-workspace plasma-desktop konsole dolphin \
			quickshell xdg-desktop-portal-kde polkit-kde-agent \
			spectacle wl-clipboard cliphist \
			fcitx5 fcitx5-qt fcitx5-gtk fcitx5-chinese-addons fcitx5-configtool
		;;
	niri)
		retry pacman -S --noconfirm --needed --disable-download-timeout --disable-sandbox \
			niri xwayland-satellite \
			foot kitty fuzzel waybar mako swaybg swaylock swayidle \
			wl-clipboard cliphist brightnessctl playerctl pavucontrol \
			polkit-gnome gnome-keyring xdg-desktop-portal-gtk \
			adw-gtk-theme papirus-icon-theme ttf-nerd-fonts-symbols \
			gsettings-desktop-schemas dconf yazi \
			fcitx5 fcitx5-qt fcitx5-gtk fcitx5-chinese-addons fcitx5-configtool
		;;
	hyprland)
		retry pacman -S --noconfirm --needed --disable-download-timeout --disable-sandbox \
			hyprland hyprlock hypridle hyprpaper grim slurp \
			xwayland-satellite \
			foot kitty fuzzel waybar mako swaybg swaylock swayidle \
			wl-clipboard cliphist brightnessctl playerctl pavucontrol \
			polkit-gnome gnome-keyring xdg-desktop-portal-gtk \
			adw-gtk-theme papirus-icon-theme ttf-nerd-fonts-symbols \
			gsettings-desktop-schemas dconf yazi \
			fcitx5 fcitx5-qt fcitx5-gtk fcitx5-chinese-addons fcitx5-configtool
		;;
	xfce)
		retry pacman -S --noconfirm --needed --disable-download-timeout --disable-sandbox \
			xfce4-session xfwm4 xfce4-panel xfce4-settings xfce4-terminal \
			thunar thunar-volman tumbler xfce4-appfinder xfce4-whiskermenu-plugin \
			xfdesktop xfce4-notifyd xfce4-power-manager xfconf \
			xfce4-pulseaudio-plugin xfce4-clipman-plugin \
			xfce4-screenshooter gtk-update-icon-cache \
			labwc wlr-randr grim \
			xorg-xwayland xorg-xrandr xorg-xset \
			adw-gtk-theme papirus-icon-theme ttf-nerd-fonts-symbols \
			gsettings-desktop-schemas dconf \
			fcitx5 fcitx5-gtk fcitx5-chinese-addons
		;;
	esac

	# The stock kernel is not used: the Gemini kernel is built by this
	# project and installed below.
	if pacman -Q linux-aarch64 >/dev/null 2>&1; then
		pacman -Rdd --noconfirm --disable-sandbox linux-aarch64 || true
	fi
'

rm -f "$ROOT/etc/resolv.conf.gemini"
# The build container replaces resolv.conf with its own (docker) copy; put a
# static one in the image.  NetworkManager overwrites it once a link is up.
rm -f "$ROOT/etc/resolv.conf"
printf 'nameserver 223.5.5.5\nnameserver 1.1.1.1\n' > "$ROOT/etc/resolv.conf"
chmod 0644 "$ROOT/etc/resolv.conf"

beat_stop
stage "overlay / 文档 / 内核模块" 3

cp -a /overlay/. "$ROOT/"
mkdir -p "$ROOT/usr/share/doc/gemini"
cp -a /docs/. "$ROOT/usr/share/doc/gemini/"
install -d "$ROOT/usr/lib/modules"
rm -rf "$ROOT/usr/lib/modules/$KVER"
cp -a "/out/modules/lib/modules/$KVER" "$ROOT/usr/lib/modules/"
# `make modules_install` leaves build/source pointing at the *build host's*
# kernel tree, which dangles inside the image (the flashed 2026-11-04 KDE image
# shipped a link to /home/hzy/plant-gemini-pda-linux/out-gemini/kernel).  Drop
# them here and re-create them below, after the real headers tree is installed.
rm -f "$ROOT/usr/lib/modules/$KVER/build" "$ROOT/usr/lib/modules/$KVER/source"
# Regenerate modules.dep for the actual rootfs path (/usr/lib/modules).
chroot "$ROOT" depmod -a "$KVER" >/dev/null 2>&1 || true

# --- kernel headers -------------------------------------------------------
# Every image carries a usable /usr/lib/modules/$KVER/build so out-of-tree
# modules (dkms, vendor drivers, the TouchpadEmulator of the world) can be
# built on the device itself.  The object files are pruned: kbuild only needs
# the sources, Kbuild scripts, the arm64 arch tree and Module.symvers.
if [ -d /out/kernel/include ] && [ -f /out/kernel/Module.symvers ]; then
	stage "安装内核头（$KVER）" 4
	echo "[rootfs] installing kernel headers ($KVER)"
	# The kernel is built out-of-tree (O=out-gemini/kernel): that directory has
	# only generated files plus a Makefile stub, so a headers tree needs BOTH
	# halves -- source files (Makefile/Kbuild/include/scripts/arch) from /src and
	# the generated configuration from /out/kernel.  Copying /out/kernel alone
	# gives a tree kbuild cannot use ("No rule to make target arch/arm64/Makefile").
	HDR="$ROOT/usr/src/linux-gemini-headers-$KVER"
	rm -rf "$HDR"
	install -d "$HDR"
	for item in Makefile Kbuild include scripts arch/arm64; do
		[ -e "/src/$item" ] || continue
		install -d "$HDR/$(dirname "$item")"
		cp -a "/src/$item" "$HDR/$item" ||
			echo "[rootfs] WARNING: copying /src/$item into the headers tree failed"
	done
	cp -a /out/kernel/.config /out/kernel/Module.symvers "$HDR/" 2>/dev/null || true
	for sub in include/generated include/config arch/arm64/include/generated; do
		[ -d "/out/kernel/$sub" ] || continue
		install -d "$HDR/$sub"
		cp -a "/out/kernel/$sub/." "$HDR/$sub/" 2>/dev/null || true
	done
	# No host tools: scripts/* built on the build host are x86-64 and cannot run
	# on the device.  kbuild rebuilds them (needs clang/lld/llvm + flex/bison).
	if [ -d "$HDR/arch" ]; then
		find "$HDR" \( -name '*.o' -o -name '*.ko' -o -name '.*.cmd' \
			-o -name '.tmp_*' \) -delete 2>/dev/null || true
	fi
	[ -f "$HDR/arch/arm64/Makefile" ] ||
		echo "[rootfs] WARNING: headers tree lacks arch/arm64/Makefile"
	# kbuild looks for the tree through build/source under /usr/lib/modules.
	ln -sfn "/usr/src/linux-gemini-headers-$KVER" "$ROOT/usr/lib/modules/$KVER/build"
	ln -sfn "/usr/src/linux-gemini-headers-$KVER" "$ROOT/usr/lib/modules/$KVER/source"
	echo "[rootfs] kernel headers: $(du -sh "$HDR" | cut -f1) at /usr/src/linux-gemini-headers-$KVER"
else
	echo "[rootfs] WARNING: /out/kernel has no include/ or Module.symvers; headers not installed"
fi

# Keep a copy of the current boot image and kernel inside the rootfs so the
# kernel can be updated from the device with gemini-flash-boot.
install -d "$ROOT/boot"
if [ -f /out/gemini-boot.img ]; then
	install -m 644 /out/gemini-boot.img "$ROOT/boot/gemini-boot.img"
fi
[ -f /out/boot/Image.gz ] && install -m 644 /out/boot/Image.gz "$ROOT/boot/Image.gz"
[ -f "/out/boot/mt6797-gemini-pda.dtb" ] && \
	install -m 644 /out/boot/mt6797-gemini-pda.dtb "$ROOT/boot/mt6797-gemini-pda.dtb"

# --- ssh host keys ---------------------------------------------------------
# openssh 10 dropped the implicit "ssh-keygen -A" that sshd.service used to run,
# so an image without /etc/ssh/ssh_host_* boots with sshd refusing to start
# ("no hostkeys available") -- which makes the freshly flashed device completely
# unreachable over USB/Wi-Fi.  Bake a set now and enable sshdgenkeys.service so
# a future key rotation still happens on the device itself.
if [ -x "$ROOT/usr/bin/ssh-keygen" ]; then
	chroot "$ROOT" /usr/bin/ssh-keygen -A >/dev/null 2>&1 ||
		echo "[rootfs] WARNING: ssh-keygen -A failed"
	install -d "$ROOT/etc/systemd/system/sshd.service.wants"
	[ -f "$ROOT/usr/lib/systemd/system/sshdgenkeys.service" ] &&
		ln -sf /usr/lib/systemd/system/sshdgenkeys.service \
			"$ROOT/etc/systemd/system/sshd.service.wants/sshdgenkeys.service"
	echo "[rootfs] ssh host keys: $(ls "$ROOT/etc/ssh/" 2>/dev/null | grep -c ssh_host)"
fi

stage "系统配置（用户、getty、policy、时区…）" 5

# NOTE: this block is a single-quoted shell string.  Never put an apostrophe in
# it (not even in a comment): the quote closes the string and the remaining
# lines silently run in the *container* instead of the target rootfs.  That is
# how a chown of /home/gemini once failed with "invalid user".
chroot "$ROOT" /bin/bash -euo pipefail -c '
	set -e
	# 时区：overlay 里给了 Asia/Shanghai（设备在国内用），没有才退回 UTC。
	[ -e /etc/localtime ] || ln -sf /usr/share/zoneinfo/Asia/Shanghai /etc/localtime
	echo "gemini" > /etc/hostname
	printf "127.0.0.1 localhost\n::1 localhost\n127.0.1.1 gemini.localdomain gemini\n" > /etc/hosts
	echo "LANG=C.UTF-8" > /etc/locale.conf
	[ -f /etc/vconsole.conf ] || echo "KEYMAP=us" > /etc/vconsole.conf

	if ! id gemini >/dev/null 2>&1; then
		useradd -m -G wheel,video,input,audio -s /bin/bash gemini
	fi
	# The image must carry the uid/gid of the target user, not whatever the
	# build container assigned.  Resolve numerically: useradd inside the
	# container may not leave a matching group name behind.
	# (Keep this block free of apostrophes.)
	chown -R "$(id -u gemini):$(id -g gemini)" /home/gemini
	echo "gemini:gemini" | chpasswd
	echo "root:gemini" | chpasswd

	# SSH: allow root password login for the bring-up image.
	# The drop-in is also installed by the overlay; append to the main
	# config so a missing Include cannot disable these settings.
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
	# 网卡由 NetworkManager 管，systemd-networkd-wait-online 只会白等 120 s 再 failed，
	# 把整机标成 degraded（NextKDE 真机 2026-11-05 复现）。
	ln -sf /dev/null /etc/systemd/system/systemd-networkd-wait-online.service
	systemctl set-default multi-user.target >/dev/null
	# alsa-utils: restore the AFE/DAPM routing from /var/lib/alsa/asound.state
	# at boot.  Without this the Speaker switch stays off and every playback
	# opens with EINVAL.
	systemctl enable alsa-restore.service >/dev/null 2>&1 || true
	alsactl restore >/dev/null 2>&1 || true

	# The panel is the primary console (there is no display manager), so the
	# login prompt must come up on tty1.  The drop-in from the overlay
	# drop-in keeps the VT allocated so agetty does not clear the boot logo.
	systemctl enable getty@tty1.service >/dev/null 2>&1 || true
'

# Graphical sessions: there is no usable display manager on this GPU, so every
# desktop logs in on tty1 and starts itself from the login shell.
if [ "${DESKTOP:-none}" != none ]; then
	echo "[rootfs] configuring $DESKTOP autologin on tty1"
	install -d "$ROOT/etc/systemd/system/getty@tty1.service.d"
	# StartLimitIntervalSec=0: the autologin shell exec's the desktop session and
	# exits as soon as it dies; without this a session that crashes on start
	# (e.g. a broken compositor config) makes getty hit its 5-restart limit and
	# tty1 is left dead with no login prompt until someone runs
	# "systemctl reset-failed getty@tty1".
	cat > "$ROOT/etc/systemd/system/getty@tty1.service.d/autologin.conf" <<'CONF'
[Unit]
StartLimitIntervalSec=0

[Service]
ExecStart=
ExecStart=-/usr/bin/agetty --noreset --noclear --autologin gemini %I $TERM
CONF
	: > "$ROOT/home/gemini/.bash_profile"

	case "${DESKTOP}" in
	niri)
		cat >> "$ROOT/home/gemini/.bash_profile" <<'PROF'
# Start niri on the panel console (no display manager).  The rotation is part
# of ~/.config/niri/config.kdl (output DSI-1, transform 90).
# environment.d/*.conf is normally consumed by the systemd *user manager*,
# but this session is started straight from the login shell, so those files
# would never reach the compositor (AQ_DRM_DEVICES, LIBGL_ALWAYS_SOFTWARE, ...).
# Emulate what systemd does and export them here.
if [ -d "$HOME/.config/environment.d" ]; then
    set -a
    for f in "$HOME"/.config/environment.d/*.conf; do
        [ -r "$f" ] && . "$f"
    done
    set +a
fi
if [ -z "${WAYLAND_DISPLAY}" ] && [ -z "${DISPLAY}" ] && [ "$(tty)" = "/dev/tty1" ]; then
    exec niri
fi
PROF
		;;
	hyprland)
		cat >> "$ROOT/home/gemini/.bash_profile" <<'PROF'
# Start Hyprland on the panel console (no display manager).  The monitor
# transform lives in ~/.config/hypr/hyprland.conf (DSI-1, transform 1).
# environment.d/*.conf is normally consumed by the systemd *user manager*,
# but this session is started straight from the login shell, so those files
# would never reach the compositor (AQ_DRM_DEVICES, LIBGL_ALWAYS_SOFTWARE, ...).
# Emulate what systemd does and export them here.
if [ -d "$HOME/.config/environment.d" ]; then
    set -a
    for f in "$HOME"/.config/environment.d/*.conf; do
        [ -r "$f" ] && . "$f"
    done
    set +a
fi
if [ -z "${WAYLAND_DISPLAY}" ] && [ -z "${DISPLAY}" ] && [ "$(tty)" = "/dev/tty1" ]; then
    exec Hyprland
fi
PROF
		;;
	xfce)
		cat >> "$ROOT/home/gemini/.bash_profile" <<'PROF'
# Start the XFCE 4.20 Wayland session on the panel console: labwc is the
# compositor, xfce4-session the session manager (see ~/.config/xfce4/labwc/).
#
# X11 is *not* an option on this board: Xorg's fbdev driver hangs the whole
# SoC as soon as it takes over /dev/fb0 (no crash log, SSH dies instantly).
# labwc does not read the DRM panel-orientation property either, so the 90
# degree rotation is applied by wlr-randr from ~/.config/xfce4/labwc/autostart.
if [ -z "${WAYLAND_DISPLAY}" ] && [ -z "${DISPLAY}" ] && [ "$(tty)" = "/dev/tty1" ]; then
    exec startxfce4 --wayland
fi
PROF
		;;
	kde|nextkde)
		cat >> "$ROOT/home/gemini/.bash_profile" <<'PROF'

# Start the Plasma Wayland session on the panel console (no display manager).
# The display is driven by the mediatek DRM device (card0, no GL), the Mali
# T880 is panfrost (card1): render there, scan out on card0.
#
# The panel's native mode is portrait and KWin starts it portrait even when a
# landscape transform is saved in kwinoutputconfig.json, so apply the rotation
# here, as soon as KWin's Wayland socket answers: that happens before the login
# splash is drawn and keeps the whole start-up landscape.  The autostart helper
# (gemini-kde-rotation) stays as a fallback.
if [ -z "${WAYLAND_DISPLAY}" ] && [ -z "${DISPLAY}" ] && [ "$(tty)" = "/dev/tty1" ]; then
    # Fractional display scales once killed panfrost's shader compiler; it
    # works again with Mesa 26.2, but a bad value is persisted in
    # kwinoutputconfig.json and would freeze every following boot, so a guard
    # falls back to the last scale that survived a session and reverts live if
    # the fault ever comes back.
    command -v gemini-scale-guard >/dev/null 2>&1 && gemini-scale-guard --start
    export KWIN_DRM_DEVICES=/dev/dri/card1:/dev/dri/card0
    : "${XDG_RUNTIME_DIR:=/run/user/$(id -u)}"
    export XDG_RUNTIME_DIR
    startplasma-wayland &
    plasma_pid=$!
    command -v gemini-scale-guard >/dev/null 2>&1 && gemini-scale-guard --watch &
    # No globbing here: the login shell is zsh, and zsh aborts an unmatched glob
    # with "no matches found" - the wayland socket does not exist yet when this
    # loop starts, so a "$XDG_RUNTIME_DIR"/wayland-? pattern printed that error
    # on tty1 once per retry until the compositor came up.
    n=0
    while [ "$n" -lt 400 ]; do
        for i in 0 1 2 3 4 5 6 7 8 9; do
            sock="$XDG_RUNTIME_DIR/wayland-$i"
            [ -S "$sock" ] || continue
            if WAYLAND_DISPLAY="wayland-$i" kscreen-doctor \
                    output.DSI-1.rotation.left >/dev/null 2>&1; then
                echo "$(date +%T) rotated via wayland-$i after $((n / 10)).$((n % 10))s" \
                    >> /tmp/kde-rotation.log
                n=999
                break
            fi
        done
        [ "$n" = 999 ] && break
        n=$((n + 1))
        sleep 0.1
    done
    [ "$n" != 999 ] && echo "$(date +%T) rotation loop gave up" >> /tmp/kde-rotation.log
    wait "$plasma_pid"
fi
PROF
		;;
	esac
	chroot "$ROOT" /bin/sh -c 'chown gemini:gemini /home/gemini/.bash_profile' 2>/dev/null || true

	# --- KDE / NextKDE image: Chinese locale ----------------------------------
	# The KDE image is handed out in Chinese.  This has to be done from outside
	# the chroot block above (it is a single-quoted string, so a shell test in
	# there would evaluate in the build container, not in the image).
	# nextkde 也要：它是 Plasma 内核 + KOS 外壳，界面同样以中文交付（KOS 的
	# desktop-configs/nextkde/plasma-localerc 里 LANGUAGE=zh_CN，但没有
	# zh_CN.UTF-8 locale 时什么都翻译不了，bar 会退回英文）。
	case "${DESKTOP}" in
	kde|nextkde)
		sed -i 's/^#zh_CN.UTF-8 UTF-8/zh_CN.UTF-8 UTF-8/' "$ROOT/etc/locale.gen"
		grep -q '^zh_CN.UTF-8 UTF-8' "$ROOT/etc/locale.gen" || \
			echo "zh_CN.UTF-8 UTF-8" >> "$ROOT/etc/locale.gen"
		echo "LANG=zh_CN.UTF-8" > "$ROOT/etc/locale.conf"
		chroot "$ROOT" locale-gen >/dev/null 2>&1 || true
		;;
	esac

	# --- Gemini keyboard: Fn layer in keyd, plain/shift fixes in XKB -----------
	# The Fn key reports KEY_LEFTMETA, so an XKB level-3 layout would hand Fn+X to
	# the application as Super+X and the compositor eats it.  The Fn layer is
	# therefore implemented in keyd (below the compositor, works in a VT as
	# well).  XKB keeps the stock US layout and only overrides the three keys
	# whose matrix keycode does not match the legend printed on the key.
	if [ -f /desktop-configs/keyd/default.conf ]; then
		# default.conf carries the matrix mappings; pmic.conf carries the
		# top-left "Esc" key, which is the PMIC power key and is NOT matched by
		# keyd's wildcard [ids] * (it needs an explicit vendor:product entry).
		install -d "$ROOT/etc/keyd"
		install -m644 /desktop-configs/keyd/*.conf "$ROOT/etc/keyd/"
		mkdir -p "$ROOT/etc/systemd/system/multi-user.target.wants"
		ln -sf /usr/lib/systemd/system/keyd.service \
			"$ROOT/etc/systemd/system/multi-user.target.wants/keyd.service"
	fi
	# NextKDE 镜像：放一个标记文件让首次开机的安装单元跑起来（其他桌面不装）
	if [ "${DESKTOP:-}" = nextkde ]; then
		mkdir -p "$ROOT/etc/gemini"
		: > "$ROOT/etc/gemini/nextkde.enabled"
	fi
	# rtkit gives PipeWire/CONFIG_RT realtime priority; without the package every
	# boot logs "mod.rt: RTKit error: ServiceUnknown".
	ln -sf /usr/lib/systemd/system/rtkit-daemon.service \
		"$ROOT/etc/systemd/system/multi-user.target.wants/rtkit-daemon.service"
	# 首次开机原生编译并部署 NextKDE（镜像里只有运行环境和构建依赖）
	if [ "${DESKTOP:-}" = nextkde ]; then
		ln -sf /etc/systemd/system/gemini-nextkde-install.service \
			"$ROOT/etc/systemd/system/multi-user.target.wants/gemini-nextkde-install.service"
		# 壁纸由 KOS shell 画（scripts/61 写 wallpaper.ini），plasmashell 在 NextKDE 镜像里既画
		# 不出桌面（ShellPackage 指向 LookAndFeel 包，它连 appletsrc 都不建）又白占 188 MB，
		# 直接跳过。用 ConditionPathExists 而不是 mask：KDE 镜像没有 /etc/gemini/nextkde.enabled，
		# 完全不受影响。
		install -Dm644 /dev/stdin \
			"$ROOT/usr/lib/systemd/user/plasma-plasmashell.service.d/gemini-nextkde.conf" <<'CONF'
[Unit]
ConditionPathExists=!/etc/gemini/nextkde.enabled
CONF
	fi
	# Plasma's session helper daemons are pulled in by plasma-core.target and none of
	# them does anything on a KOS desktop: kaccess is the accessibility keyboard
	# helper, kactivitymanagerd tracks KDE Activities (KOS keeps its own usage
	# counters), xembedsniproxy/gmenudbusmenuproxy only serve X11 tray icons and GTK
	# global menus, and baloo indexes files on a slow eMMC.  Masking them keeps the
	# units from being started at all, which measured ~240 MB of RSS on the NextKDE
	# image.
	#
	# NEXTKDE ONLY.  Masking plasma-kactivitymanagerd in a stock Plasma image makes
	# plasmashell abort its whole shell load ("Aborting shell load: The activity
	# manager daemon (kactivitymanagerd) is not running") - which shows up as a black
	# screen with nothing but a mouse cursor, while Konsole and other windows still
	# draw fine because KWin is healthy.  That regression was shipped to device A on
	# 2026-11-06 and cost an afternoon; keep this list inside the nextkde branch.
	if [ "${DESKTOP:-}" = nextkde ]; then
		mkdir -p "$ROOT/etc/systemd/user"
		for _u in plasma-kaccess plasma-kactivitymanagerd plasma-xembedsniproxy \
			plasma-gmenudbusmenuproxy kde-baloo at-spi-dbus-bus xdg-document-portal; do
			ln -sf /dev/null "$ROOT/etc/systemd/user/$_u.service"
		done
	fi
	# The mt6797 wifi driver has no CQM/roam support in older kernels, so nothing
	# made the station leave a weak AP it associated with at boot.
	mkdir -p "$ROOT/etc/systemd/system/timers.target.wants"
	ln -sf /etc/systemd/system/gemini-wifi-bestap.timer \
		"$ROOT/etc/systemd/system/timers.target.wants/gemini-wifi-bestap.timer"
	# xkeyboard-config ships /usr/share/X11/xkb as a SYMLINK to
	# /usr/share/xkeyboard-config-2, and `install -D` then dies with
	# "cannot create directory ...: File exists" (and, worse, a relative
	# resolution would write onto the build host).  Resolve the link inside
	# the image and create the real directory there.
	XKBROOT="$ROOT/usr/share/X11/xkb"
	if [ -L "$XKBROOT" ]; then
		XKBROOT="$ROOT$(readlink "$XKBROOT")"
	fi
	if [ -f /desktop-configs/gemini-xkb-symbols ]; then
		mkdir -p "$XKBROOT/symbols"
		install -m644 /desktop-configs/gemini-xkb-symbols \
			"$XKBROOT/symbols/gemini"

		# The Plasma 6 session on this image insists on the stock "us" layout:
		# whichever name kxkbrc carries, the session comes up with LayoutList=us
		# (and rewrites kxkbrc to it), so a separate layout name never becomes
		# live.  The key overrides are therefore applied to symbols/us itself -
		# same four keys as symbols/gemini, which stays installed so the layout
		# can still be picked by name in a terminal or in System Settings.
		US_KEYS="$XKBROOT/symbols/us"
		if [ -f "$US_KEYS" ]; then
			# 只用 awk：构建容器 menci/archlinuxarm 里没有 python3（而且早先
			# `install -D` 因为 xkb 是符号链接而失败时，这段其实一次都没执行过）。
			# 规则与 symbols/gemini 相同，只改 basic 段里的第一次出现：
			#   <BKSL> "\ | :" 键 -> [bar, backslash]（keyd 送 KEY_BACKSLASH）
			#   <AB08> Sym 键    -> [slash, comma]
			#   <AB09> ?/. 键    -> [period, question]
			#   <LSGT> 102nd     -> [less, greater]（Fn+5/Fn+6），缺了插在 <AB09> 后
			# <AC11> 故意保持原样：keyd 已把物理 "\ | :" 键改成 KEY_BACKSLASH，
			# 再改 <AC11> 会把 Fn+M 的 ' 和 Fn+L 的 " 打断。
			awk '
BEGIN {
	want["BKSL"] = "key <BKSL> { [ bar, backslash ] };"
	want["AB08"] = "key <AB08> { [ slash, comma ] };"
	want["AB09"] = "key <AB09> { [ period, question ] };"
	want["LSGT"] = "key <LSGT> { [ less, greater ] };"
}
{
	line = $0
	if (!done["BKSL"] && line ~ /^[ \t]*key <BKSL>/) { line = want["BKSL"]; done["BKSL"] = 1 }
	if (!done["AB08"] && line ~ /^[ \t]*key <AB08>/) { line = want["AB08"]; done["AB08"] = 1 }
	if (!done["AB09"] && line ~ /^[ \t]*key <AB09>/) { line = want["AB09"]; done["AB09"] = 1 }
	if (!done["AB09"] && !done["LSGT"] && line ~ /^[ \t]*key <LSGT>/) {
		line = want["LSGT"]; done["LSGT"] = 1
	}
	print line
	if (done["AB09"] && !lsgt_added && !done["LSGT"]) {
		print want["LSGT"]; done["LSGT"] = 1; lsgt_added = 1
	}
}
END {
	n = 0
	for (k in done) n++
	if (n < 4) printf("[rootfs] WARNING: symbols/us patched only %d of 4 keys\n", n) > "/dev/stderr"
}
' "$US_KEYS" > "$US_KEYS.new" && mv "$US_KEYS.new" "$US_KEYS"
		fi

		mkdir -p "$ROOT/home/gemini/.config"
		cat > "$ROOT/home/gemini/.config/kxkbrc" <<'KX'
[Layout]
LayoutList=us
Model=pc105
Options=
ResetOldOptions=true
Use=true
KX
		chown gemini:gemini "$ROOT/home/gemini/.config/kxkbrc" 2>/dev/null || true
	fi

	# --- desktop configuration (from rootfs/desktop-configs/<desktop>) ---
	stage "$DESKTOP 桌面配置" 6

	install -d "$ROOT/home/gemini/.config" "$ROOT/home/gemini/Pictures/wallpapers"
	if [ -d /desktop-configs/wallpapers ]; then
		cp -a /desktop-configs/wallpapers/. "$ROOT/home/gemini/Pictures/wallpapers/"
	fi
	if [ -d "/desktop-configs/$DESKTOP" ]; then
		cp -a "/desktop-configs/$DESKTOP/." "$ROOT/home/gemini/.config/"
		# paths that do not belong under ~/.config
		rm -rf "$ROOT/home/gemini/.config/bin" \
		       "$ROOT/home/gemini/.config/udev" \
		       "$ROOT/home/gemini/.config/autostart.tmp" 2>/dev/null || true
	fi
	if [ "${DESKTOP}" = xfce ]; then
		install -d "$ROOT/home/gemini/.config/autostart"
		cp -a /desktop-configs/xfce/autostart/. "$ROOT/home/gemini/.config/autostart/"
		install -m 755 /desktop-configs/xfce/bin/gemini-xfce-mac \
			"$ROOT/usr/local/bin/gemini-xfce-mac"
		install -m 755 /desktop-configs/xfce/xinitrc "$ROOT/home/gemini/.xinitrc"
		# labwc/wlroots ignore output->transform for absolute (touch) devices:
		# it scales the native 1080x2160 touch range straight onto the rotated
		# 2160x1080 output, i.e. touch ends up 90 degrees off.  The libinput
		# calibration matrix adds exactly the missing rotation
		# (display = 2160 - raw_y, raw_x).  Compositors that honour the DRM
		# panel-orientation property already do this themselves, so the rule
		# must only go into the labwc (XFCE) image - KDE/niri would rotate twice.
		install -d "$ROOT/etc/udev/rules.d"
		install -m 644 /desktop-configs/xfce/udev/70-gemini-touch-labwc.rules \
			"$ROOT/etc/udev/rules.d/"
		# WhiteSur (macOS look): pinned upstream tag, compiled with sassc.
		#
		# The upstream installer is written for an interactive login shell:
		#  - it calls setterm/clear, so without TERM `set -e` aborts it half way
		#    (the error ends up in /tmp/WhiteSur.lock/error_log.txt:
		#    "setterm: $TERM is not defined"), leaving no themes at all;
		#  - it resolves the theme/app dirs via USER and HOME (logname has no
		#    login entry inside the build container, so both would be empty);
		#  - it uses `which`.
		# It must also run *inside* the chroot, otherwise the compiled themes
		# land in the build container's /usr/share/themes instead of the image.
		# `git` is not installed in the build container either, so the clone
		# happens in the chroot as well (the rootfs has git + which + sassc).
		if [ "${WS_THEME:-1}" = 1 ] && chroot "$ROOT" sh -c 'command -v sassc' >/dev/null 2>&1; then
			echo "[rootfs] building WhiteSur GTK/icon themes (macOS look)"
			WS_TAG=2026-09-10
			rm -rf "$ROOT/tmp/ws-gtk" "$ROOT/tmp/ws-icon"
			mkdir -p "$ROOT/tmp"
			chroot "$ROOT" /bin/bash -c "rm -rf /tmp/ws-gtk && \
				git clone --depth 1 --branch $WS_TAG \
					https://github.com/vinceliuice/WhiteSur-gtk-theme /tmp/ws-gtk && \
				cd /tmp/ws-gtk && USER=root HOME=/root TERM=xterm-256color ./install.sh \
					-d /usr/share/themes -c dark -c light -t default -o solid" || true
			chroot "$ROOT" /bin/bash -c "rm -rf /tmp/ws-icon && \
				git clone --depth 1 --branch $WS_TAG \
					https://github.com/vinceliuice/WhiteSur-icon-theme /tmp/ws-icon && \
				cd /tmp/ws-icon && USER=root HOME=/root TERM=xterm-256color ./install.sh \
					-d /usr/share/icons -a" || true
			rm -rf "$ROOT/tmp/ws-gtk" "$ROOT/tmp/ws-icon"
			# The GTK installer also drops a GNOME-only theme switcher.
			rm -f "$ROOT/usr/bin/gnome-theme-switcher" \
				"$ROOT/usr/share/applications/org.gnome.GTK4ThemeSwitcher.desktop"
			for theme_dir in "$ROOT"/usr/share/icons/WhiteSur*; do
				[ -f "$theme_dir/index.theme" ] || continue
				chroot "$ROOT" gtk-update-icon-cache -q \
					"/usr/share/icons/${theme_dir##*/}" 2>/dev/null || true
			done
			if [ -d "$ROOT/usr/share/themes/WhiteSur-Dark-solid" ]; then
				echo "[rootfs] WhiteSur themes installed: $(ls "$ROOT/usr/share/themes" | tr '\n' ' ')"
			else
				echo "[rootfs] WARNING: WhiteSur build produced no themes; XFCE falls back to adw-gtk-theme + Papirus"
			fi
		else
			echo "[rootfs] WS_THEME=0: XFCE falls back to adw-gtk-theme + Papirus"
		fi
	fi
	chroot "$ROOT" /bin/sh -c 'chown -R gemini:gemini /home/gemini/.config /home/gemini/Pictures 2>/dev/null || true'
fi

# gpg-agent sockets are runtime artefacts; do not put them in the image.
rm -f "$ROOT"/etc/pacman.d/gnupg/S.* 2>/dev/null || true


# --- TouchpadEmulator: every image ships the relative-touchpad mode ---------
# gemini-config's "touchpad" switch needs /usr/bin/TouchpadEmulator; it is a
# small C program from https://github.com/CalcProgrammer1/TouchpadEmulator
# (pinned commit) that grabs the touchscreen and feeds a virtual mouse through
# /dev/uinput (kernel CONFIG_INPUT_UINPUT=m).
#
# The whole build runs *inside* the rootfs: this script already runs in an arm64
# container, but the compiler has to come from the image's own repositories and
# the binary has to land in the image rather than in the throw-away container.
# The commit is pinned here and again in scripts/66-touchpad-emulator.sh (Kali);
# keep the two in sync.
stage "编译并安装 TouchpadEmulator" 7
beat_start "TouchpadEmulator（chroot 里 make）"

if chroot "$ROOT" /bin/bash -c '
	set -e
	pacman -S --noconfirm --needed --disable-download-timeout --disable-sandbox \
		gcc make pkgconf git dbus-glib >/dev/null
	rm -rf /tmp/TouchpadEmulator
	git clone -q https://github.com/CalcProgrammer1/TouchpadEmulator /tmp/TouchpadEmulator
	cd /tmp/TouchpadEmulator
	git checkout -q aa6a4871658177880dcb7f140d15563546c1a2d6
	make >/dev/null
	install -Dm755 TouchpadEmulator /usr/bin/TouchpadEmulator
	cd /
	rm -rf /tmp/TouchpadEmulator
	# keep the image lean: the toolchain is only needed for the build above
	pacman -Rns --noconfirm gcc make pkgconf >/dev/null 2>&1 || true
'; then
	echo "[rootfs] TouchpadEmulator installed"
else
	echo "[rootfs] WARNING: TouchpadEmulator build failed (touchpad switch will be hidden)"
fi

# --- yay + pi coding agent (default in every Arch image) --------------------
# yay is here so the AUR is usable without bootstrapping base-devel by hand on
# a 4x A72; yay-bin is the prebuilt package, so no go toolchain is needed at
# build time.  pi is the agent this project is developed with, and the device is
# expected to run it out of the box.  The API key is injected from the build
# host's secrets directory (mounted read-only at /secrets) and never lands in
# the repository.
beat_stop
stage "安装 yay-bin + pi（npm，qemu 下较慢）" 8
beat_start "yay + pi"

if chroot "$ROOT" /bin/bash -c '
	set -e
	pacman -S --noconfirm --needed --disable-download-timeout --disable-sandbox \
		nodejs npm git base-devel >/dev/null
	# makepkg refuses to run as root, and the stock "nobody" account in this
	# image is expired ("su: 用户帐户已失效"), so build as the real user gemini.
	rm -rf /tmp/yay-bin
	git clone -q https://aur.archlinux.org/yay-bin.git /tmp/yay-bin
	chown -R gemini:gemini /tmp/yay-bin
	su gemini -c "cd /tmp/yay-bin && makepkg -f --noconfirm --nodeps" >/dev/null
	pacman -U --noconfirm /tmp/yay-bin/*.pkg.tar.* >/dev/null
	rm -rf /tmp/yay-bin
	npm install -g @earendil-works/pi-coding-agent >/dev/null
'; then
	install -d "$ROOT/home/gemini/.pi/agent"
	for f in settings.json models.json models-store.json; do
		[ -f "/secrets/pi/$f" ] && install -m600 "/secrets/pi/$f" \
			"$ROOT/home/gemini/.pi/agent/$f"
	done
	if [ -n "${PI_API_KEY_ENV:-}" ] && [ -f "/secrets/pi/${PI_API_KEY_ENV}.key" ]; then
		KEY="$(cat "/secrets/pi/${PI_API_KEY_ENV}.key")"
		install -d "$ROOT/home/gemini/.config/environment.d"
		# environment.d parses plain KEY=value lines only: an "export " prefix makes
		# systemd reject the line ("invalid variable name") and the key never reaches
		# the session - observed on device A on 2026-11-06.
		printf '%s=%s\n' "$PI_API_KEY_ENV" "$KEY" \
			> "$ROOT/home/gemini/.config/environment.d/50-pi.conf"
		chmod 0600 "$ROOT/home/gemini/.config/environment.d/50-pi.conf"
		echo "[rootfs] pi API key installed as $PI_API_KEY_ENV"
	else
		echo "[rootfs] NOTE: no pi API key found; pi will ask on first run"
	fi
	chroot "$ROOT" /bin/sh -c 'chown -R gemini:gemini /home/gemini/.pi \
		/home/gemini/.config/environment.d 2>/dev/null || true'
	echo "[rootfs] yay + pi installed"
else
	echo "[rootfs] WARNING: yay/pi install failed (image ships without them)"
fi

# --- Optional: zsh + powerlevel10k + Nerd Font + fastfetch -------------------
# GEMINI_SHELL_EXTRAS=1 replaces the stock bash prompt with zsh + powerlevel10k
# and prints fastfetch at login.  Two things make this more than a package
# install:
#   * the themes/fonts are not packaged in a usable way, so p10k is cloned at a
#     pinned commit and ttf-meslo-nerd provides the Nerd Font glyphs;
#   * zsh becomes the LOGIN shell, and this image has no display manager - the
#     desktop is started by the login shell on tty1 (~/.bash_profile), which zsh
#     never reads.  The profile is therefore copied to ~/.zprofile, otherwise
#     the image boots to a bare console (that regression actually happened on
#     the device on 2026-11-01).
if [ "${GEMINI_SHELL_EXTRAS:-1}" = 1 ]; then
	beat_stop
	stage "shell extras：zsh + p10k + 补全/高亮 + fastfetch + Nerd 字体" 9

	if chroot "$ROOT" /bin/bash -c '
		set -e
		pacman -S --noconfirm --needed --disable-download-timeout --disable-sandbox \
			zsh git fastfetch ttf-meslo-nerd \
			zsh-completions zsh-autosuggestions zsh-syntax-highlighting \
			bash-completion >/dev/null
		# ttf-nerd-fonts-symbols(-mono) is the complete Nerd Font icon set
		# (2.5 MiB); Meslo ships the glyphs p10k actually asks for, Symbols is
		# the last-resort fallback for anything Meslo lacks.
		fc-cache -f >/dev/null 2>&1 || true
		rm -rf /tmp/p10k
		git clone -q https://github.com/romkatv/powerlevel10k /tmp/p10k
		git -C /tmp/p10k checkout -q d05a1b00f9a61f9578bf9dc19b8451942dde8734
		rm -rf /usr/share/zsh-theme-powerlevel10k
		install -d /usr/share/zsh-theme-powerlevel10k
		cp -a /tmp/p10k/. /usr/share/zsh-theme-powerlevel10k/
		rm -rf /usr/share/zsh-theme-powerlevel10k/.git /tmp/p10k
		install -m644 /usr/share/zsh-theme-powerlevel10k/config/p10k-lean.zsh \
			/home/gemini/.p10k.zsh
		install -d /etc/fonts/conf.d
		cat > /etc/fonts/conf.d/60-gemini-nerd-fonts.conf <<'FONTCONF'
<?xml version="1.0"?>
<!DOCTYPE fontconfig SYSTEM "urn:fontconfig:fonts.dtd">
<fontconfig>
  <!-- powerlevel10k asks for "MesloLGS NF"; the Arch package exposes the same
       family under the name "MesloLGS Nerd Font". -->
  <alias binding="same">
    <family>MesloLGS NF</family>
    <prefer><family>MesloLGS Nerd Font</family></prefer>
  </alias>
  <!-- Anything Meslo lacks (devicons, font-awesome, weather, ...) comes from
       the complete Nerd Fonts symbol set as a weak fallback. -->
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
	'; then
		install -m644 /desktop-configs/shell/zshrc "$ROOT/home/gemini/.zshrc"
		chroot "$ROOT" /bin/sh -c 'chown gemini:gemini /home/gemini/.zshrc \
			/home/gemini/.p10k.zsh /home/gemini/.zprofile 2>/dev/null || true'
		echo "[rootfs] shell extras installed (login shell: zsh)"
	else
		echo "[rootfs] WARNING: shell extras failed; the image keeps bash"
	fi
fi

beat_stop
stage "清理 setuid / 伪文件系统" 10

umount "$ROOT/proc" 2>/dev/null || true
umount "$ROOT/sys" 2>/dev/null || true
umount "$ROOT/dev" 2>/dev/null || true
umount "$ROOT/var/cache/pacman/pkg" 2>/dev/null || true
umount "$ROOT" 2>/dev/null || true

# Files copied from the host/overlay are owned by the build user; the
# installed system must be root-owned (sudoers, modules, docs, ...).
# Do not touch /home/gemini, which was created by useradd.
#
# chown clears the setuid/setgid bits of every file it touches, which silently
# broke su, passwd, pkexec, mount and - most visibly - unix_chkpwd, so the lock
# screen could not verify a password any more.  Remember the special bits,
# restore ownership, then put them back.
SETID_LIST=/tmp/gemini-setid.list
( cd "$ROOT" && find etc usr boot var -xdev -type f \( -perm -4000 -o -perm -2000 \) -printf '%m %p\n' 2>/dev/null ) > "$SETID_LIST" || true
chown -R 0:0 "$ROOT/etc" "$ROOT/usr" "$ROOT/boot" "$ROOT/var" 2>/dev/null || true
if [ -s "$SETID_LIST" ]; then
	while read -r mode path; do
		[ -n "$mode" ] && [ -n "$path" ] && chmod "$mode" "$ROOT/$path" 2>/dev/null || true
	done < "$SETID_LIST"
	echo "[rootfs] restored $(wc -l < "$SETID_LIST") setuid/setgid files"
fi

# Build hygiene: everything below is state the *build container* created and that
# has no business in a shipped image.  2026-11-06 audit of the KDE image found
# 82 MB of npm cache, a 5 MB node compile cache, /tmp/yay, pacman download dirs
# and a populated /run (sudo timestamps, faillock, plasmalogin).  /run is a
# tmpfs at boot so it only wastes space, but faillock tallies there would be
# honoured by pam_faillock before the first login.
rm -rf "$ROOT"/run/* "$ROOT"/run/.[!.]* 2>/dev/null || true
rm -rf "$ROOT"/tmp/* "$ROOT"/tmp/.[!.]* 2>/dev/null || true
chmod 1777 "$ROOT/tmp" 2>/dev/null || true
rm -rf "$ROOT/root/.npm" "$ROOT/root/.cache" "$ROOT/root/.zsh_history" "$ROOT/root/.bash_history" 2>/dev/null || true
rm -rf "$ROOT"/var/cache/pacman/pkg/* 2>/dev/null || true
echo "[rootfs] hygiene: /run, /tmp, npm cache and pacman cache emptied"

stage "生成 ext4 镜像 + tar.zst（mke2fs，6 GiB）" 11
beat_start "mke2fs / zstd"

ROOTFS_IMG="/out/gemini-rootfs.img"
rm -f "$ROOTFS_IMG"
mke2fs -q -t ext4 -F -L "$ROOTFS_LABEL" \
	-E root_owner=0:0,lazy_itable_init=0,lazy_journal_init=0 \
	-d "$ROOT" "$ROOTFS_IMG" "$((ROOTFS_SIZE_MB))M"

e2fsck -f -y "$ROOTFS_IMG" >/dev/null 2>&1 || true

tar -C "$ROOT" --numeric-owner -cf - . | zstd -f -T0 -6 -q -o /out/gemini-rootfs.tar.zst -

# Make the results usable (and deletable) by the unprivileged host user.
chown -R "${HOST_UID:-0}:${HOST_GID:-0}" "$ROOT" 2>/dev/null || true
# 上面那次 chown 会把 setuid/setgid 位一起清掉（内核在 chown 时丢弃 S_ISUID）。
# 这棵树后面还会被 scripts/71-repack-rootfs.sh 打包，也可能被人检查，所以立刻补回来；
# 属主则由 tools/fix-rootfs-ownership.sh 在打包前统一校正成 root:root。
if [ -s "$SETID_LIST" ]; then
	while read -r mode path; do
		[ -n "$mode" ] && [ -n "$path" ] && chmod "$mode" "$ROOT/$path" 2>/dev/null || true
	done < "$SETID_LIST"
	echo "[rootfs] re-applied $(wc -l < "$SETID_LIST") setuid/setgid modes after the host chown"
fi
chown "${HOST_UID:-0}:${HOST_GID:-0}" "$ROOTFS_IMG" /out/gemini-rootfs.tar.zst 2>/dev/null || true
chown -R "${HOST_UID:-0}:${HOST_GID:-0}" /out/cache/pacman-pkg /out/cache/gnupg 2>/dev/null || true

beat_stop
progress_summary

ls -lh "$ROOTFS_IMG" /out/gemini-rootfs.tar.zst
