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
pavucontrol
polkit-gnome
gnome-keyring
xdg-desktop-portal-gtk
adw-gtk-theme
papirus-icon-theme
gsettings-desktop-schemas
dconf
yazi
fcitx5
fcitx5-qt
fcitx5-gtk
fcitx5-chinese-addons
fcitx5-configtool
EOF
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
