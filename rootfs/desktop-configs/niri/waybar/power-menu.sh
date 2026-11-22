#!/bin/bash
# waybar 右上角电源按钮菜单（fuzzel dmenu，配色见 ~/.config/fuzzel/fuzzel.ini）
set -euo pipefail

choice=$(printf '%s\n' \
    "锁屏" \
    "睡眠 (s2idle)" \
    "截屏" \
    "退出 niri" \
    "重启" \
    "关机" \
    "取消" \
    | fuzzel --dmenu --prompt='电源  ' --width=24 --lines=7) || exit 0

case "$choice" in
    # gtklock 不在镜像里；锁屏统一走 swaylock（配色在 ~/.config/swaylock/config）
    "锁屏")         swaylock -f ;;
    # systemd 的 suspend 目标在这台机器上是 mask 的，只能走 gemini-suspend（要 root，
    # 用 polkit 弹密码框；0 = 不设 RTC 唤醒保险，一直睡到开盖）
    "睡眠 (s2idle)") pkexec gemini-suspend enter 0 ;;
    "截屏")         niri msg action screenshot-screen ;;
    "退出 niri")    niri msg action quit --skip-confirmation ;;
    "重启")         systemctl reboot ;;
    "关机")         systemctl poweroff ;;
    *)              exit 0 ;;
esac
