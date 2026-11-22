#!/bin/bash
# scripts/rootfs/desktops/niri.sh -- niri（scrollable tiling Wayland 合成器）镜像
#
# niri 自己读 DRM 的 panel-orientation 属性并转屏，所以触摸/显示都不需要额外
# 矩阵；屏幕方向写在 ~/.config/niri/config.kdl（output DSI-1, transform 90）。
. /scripts/rootfs/desktops/common.sh

desktop_packages() {
	cat <<'EOF'
niri
xwayland-satellite
foot
kitty
fuzzel
waybar
mako
swaybg
swaylock
swayidle
wl-clipboard
cliphist
brightnessctl
playerctl
# grim: /usr/local/bin/gemini-screenshot（Fn+R，keyd 调）在非 KDE 桌面用 grim 回退；
# 没有它 Fn+R 在 niri 下静默失败
grim
pavucontrol
polkit-gnome
gnome-keyring
xdg-desktop-portal-gtk
adw-gtk-theme
papirus-icon-theme
gsettings-desktop-schemas
dconf
# 主题字体：config.kdl / waybar / kitty 全部按 JetBrainsMono Nerd Font 排版
# （以前只有 ttf-nerd-fonts-symbols，正文会回退成 DejaVu，字重和图标对不齐）
ttf-jetbrains-mono-nerd
btop
# images are expected to carry these two (KDE pulls them transitively; niri does
# not) — tools/check-image-ownership.sh treats them as required
cifs-utils
libutempter
yazi
fcitx5
fcitx5-qt
fcitx5-gtk
fcitx5-chinese-addons
fcitx5-configtool
EOF
}

desktop_system_units() {
	# 中文界面。niri 走 GTK（waybar/mako/fuzzel），没有 zh_CN.UTF-8 时后果很具体：
	#   * waybar 直接禁用 clock 模块 —— "locale::facet::_S_create_c_locale name not
	#     valid"，顶栏上的时钟整块消失；
	#   * 所有 GTK 应用打印 "Locale not supported by C library, using fallback 'C'"，
	#     日期/月份/排序全变英文，CJK 字体回退也退化。
	# 只有 kde.sh / nextkde.sh 调过这个函数，niri 之前漏了（2026-11-22 实测发现）。
	common_zh_cn_locale
}

desktop_profile() {
	cat <<'PROF'

# Start niri on the panel console (no display manager).  The rotation is part
# of ~/.config/niri/config.kdl (output DSI-1, transform 90).
# environment.d/*.conf is normally consumed by the systemd *user manager*,
# but this session is started straight from the login shell, so those files
# would never reach the compositor (KWIN_DRM_DEVICES, LIBGL_ALWAYS_SOFTWARE, ...).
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
}
