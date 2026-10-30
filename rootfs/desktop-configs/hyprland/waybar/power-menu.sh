#!/bin/bash
# waybar 右上角电源按钮菜单
set -euo pipefail

choice=$(printf '%s\n' \
    "锁屏" \
    "睡眠" \
    "退出 niri" \
    "重启" \
    "关机" \
    "取消" \
    | fuzzel --dmenu --prompt='电源  ' --width=22 --lines=6) || exit 0

case "$choice" in
    "锁屏")     gtklock -d ;;
    "睡眠")     systemctl suspend ;;
    "退出 niri") niri msg action quit --skip-confirmation ;;
    "重启")     systemctl reboot ;;
    "关机")     systemctl poweroff ;;
    *)          exit 0 ;;
esac
