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
# DMS = Dux Modular Shell（原 DankMaterialShell）。ALARM 的 extra 里就有 aarch64 原生包，
# 不用编译也不用 AUR：dux-shell 依赖 quickshell（QtQuick 场景图，走 panfrost）。
# 顶栏 / 通知 / 锁屏 / 启动器 / 壁纸取色全部由它接管，waybar+mako+swaylock+fuzzel+swayidle
# 这一整套（以及各自的配色配置）在 2026-11-22 全部删除。
quickshell
dux-shell
# DMS 的默认字体：Inter（界面）、Material Symbols（图标）、Fira Code（等宽）
inter-font
ttf-material-symbols-variable
# 按壁纸生成 Material You 配色（DMS 的 optdep，缺了只能选内置调色板）
matugen
# 壁纸兜底：DMS 首帧要 30-40 s，这期间由 swaybg 先把图铺上（配置里 spawn）
swaybg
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
# 主题字体：config.kdl / kitty 按 JetBrainsMono Nerd Font 排版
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
	# 中文界面。DMS 的日期/星期、GTK 应用、输入法都需要 zh_CN.UTF-8：
	#   * 缺了它 DMS 的时钟只会退化成英文日期，GTK 应用打印
	#     "Locale not supported by C library, using fallback 'C'"；
	#   * （换 DMS 之前这条更致命：waybar 会直接禁用 clock 模块。）
	# 只有 kde.sh / nextkde.sh 调过这个函数，niri 之前漏了（2026-11-22 实测发现）。
	common_zh_cn_locale
}

desktop_profile() {
	cat <<'PROF'

# Start niri on the panel console (no display manager).  The rotation is part
# of ~/.config/niri/config.kdl (output DSI-1, transform normal -- the panel
# orientation in the device tree already accounts for the 90 deg).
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
