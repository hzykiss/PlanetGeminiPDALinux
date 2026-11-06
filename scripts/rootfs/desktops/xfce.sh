#!/bin/bash
# scripts/rootfs/desktops/xfce.sh -- XFCE 4.20 的 Wayland 会话镜像（labwc + xfce4-session）
#
# X11 在这块板上不可用：Xorg 的 fbdev 驱动一接管 /dev/fb0 就硬挂整机（SSH 秒断、
# 内核连 oops 都没有）。所以 XFCE 走 Wayland：labwc 当合成器。
# labwc 不读 DRM 的 panel-orientation，转屏靠 ~/.config/xfce4/labwc/autostart 里的
# wlr-randr；触摸同样需要 libinput 校准矩阵（否则差 90°）。
. /scripts/rootfs/desktops/common.sh

desktop_packages() {
	cat <<'EOF'
xfce4-session
xfwm4
xfce4-panel
xfce4-settings
xfce4-terminal
thunar
thunar-volman
tumbler
xfce4-appfinder
xfce4-whiskermenu-plugin
xfdesktop
xfce4-notifyd
xfce4-power-manager
xfconf
xfce4-pulseaudio-plugin
xfce4-clipman-plugin
xfce4-screenshooter
gtk-update-icon-cache
labwc
wlr-randr
grim
xorg-xwayland
xorg-xrandr
xorg-xset
adw-gtk-theme
papirus-icon-theme
gsettings-desktop-schemas
dconf
fcitx5
fcitx5-gtk
fcitx5-chinese-addons
EOF
}

desktop_profile() {
	cat <<'PROF'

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
}

desktop_config() {
	# 不属于 ~/.config 的东西：autostart、xinitrc、macOS 风格辅助脚本、udev 规则
	install -d "$ROOT/home/gemini/.config/autostart"
	cp -a /desktop-configs/xfce/autostart/. "$ROOT/home/gemini/.config/autostart/"
	install -m 755 /desktop-configs/xfce/bin/gemini-xfce-mac \
		"$ROOT/usr/local/bin/gemini-xfce-mac"
	install -m 755 /desktop-configs/xfce/xinitrc "$ROOT/home/gemini/.xinitrc"

	# labwc/wlroots 对绝对设备（触摸）不看 output->transform：它把面板原生的
	# 1080x2160 触摸范围直接线性缩放到转过的 2160x1080 输出盒子上，触摸就整体差 90°。
	# libinput 校准矩阵补的正是这个旋转（显示 x = 2160 - 原始 y，显示 y = 原始 x）。
	# 会自己按 DRM panel-orientation 转屏的合成器（KWin/niri/mutter）不需要，规则
	# 只能进 labwc（XFCE）镜像，进 KDE/niri 会转两次。
	install -d "$ROOT/etc/udev/rules.d"
	install -m 644 /desktop-configs/xfce/udev/70-gemini-touch-labwc.rules \
		"$ROOT/etc/udev/rules.d/"

	desktop_config_whitesur
}

# WhiteSur（macOS 外观）：钉上游 tag，用 sassc 编译。
#
# 上游 install.sh 是给交互式登录 shell 写的：
#  * 它会调 setterm/clear，没有 TERM 时 `set -e` 会让它半路退出（错误只落在
#    /tmp/WhiteSur.lock/error_log.txt: "setterm: $TERM is not defined"），主题一个都没装；
#  * 它用 USER/HOME 解析主题/应用目录（构建容器里 logname 没有登录项，两个都会是空）；
#  * 它用 which。
# 另外它必须在 chroot *里面* 跑，否则编译出来的主题落进构建容器而不是镜像；
# 构建容器里也没有 git，所以 clone 也在 chroot 里做（镜像有 git + which + sassc）。
desktop_config_whitesur() {
	if [ "${WS_THEME:-1}" != 1 ] || ! chroot "$ROOT" sh -c 'command -v sassc' >/dev/null 2>&1; then
		say "WS_THEME=0: XFCE falls back to adw-gtk-theme + Papirus"
		return 0
	fi
	say "building WhiteSur GTK/icon themes (macOS look)"
	WS_TAG=2026-09-10
	in_root <<EOS || true
WS_TAG=$WS_TAG
rm -rf /tmp/ws-gtk /tmp/ws-icon
git clone --depth 1 --branch "\$WS_TAG" \
	https://github.com/vinceliuice/WhiteSur-gtk-theme /tmp/ws-gtk
cd /tmp/ws-gtk && USER=root HOME=/root TERM=xterm-256color ./install.sh \
	-d /usr/share/themes -c dark -c light -t default -o solid
cd / && rm -rf /tmp/ws-gtk
git clone --depth 1 --branch "\$WS_TAG" \
	https://github.com/vinceliuice/WhiteSur-icon-theme /tmp/ws-icon
cd /tmp/ws-icon && USER=root HOME=/root TERM=xterm-256color ./install.sh \
	-d /usr/share/icons -a
cd / && rm -rf /tmp/ws-icon
EOS
	# 上游 GTK 安装器还会塞一个 GNOME 专用的主题切换器。
	rm -f "$ROOT/usr/bin/gnome-theme-switcher" \
		"$ROOT/usr/share/applications/org.gnome.GTK4ThemeSwitcher.desktop"
	for theme_dir in "$ROOT"/usr/share/icons/WhiteSur*; do
		[ -f "$theme_dir/index.theme" ] || continue
		chroot "$ROOT" gtk-update-icon-cache -q \
			"/usr/share/icons/${theme_dir##*/}" 2>/dev/null || true
	done
	if [ -d "$ROOT/usr/share/themes/WhiteSur-Dark-solid" ]; then
		say "WhiteSur themes installed: $(ls "$ROOT/usr/share/themes" | tr '\n' ' ')"
	else
		warn "WhiteSur build produced no themes; XFCE falls back to adw-gtk-theme + Papirus"
	fi
}
