#!/bin/bash
# scripts/rootfs/desktops/hyprland.sh -- Hyprland 镜像
#
# 屏幕方向写在 ~/.config/hypr/hyprland.conf（monitor DSI-1, transform 1）。
. /scripts/rootfs/desktops/common.sh

desktop_packages() {
	cat <<'EOF'
hyprland
hyprlock
hypridle
hyprpaper
grim
slurp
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

# Start Hyprland on the panel console (no display manager).  The monitor
# transform lives in ~/.config/hypr/hyprland.conf (DSI-1, transform 1).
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
    exec Hyprland
fi
PROF
}
