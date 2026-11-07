#!/bin/bash
# nm-export-wifi.sh —— 把主机的 NetworkManager WiFi 档案导到构建用的私密目录
#
# 目的：让刷完的镜像开机就能自己连上家里的 WiFi（不用再手动 nmcli），
#       同时又**不把 PSK 放进仓库**——档案只留在 ~/.pi/agent/.secrets/wifi/。
#
# 用法（需要 root：NM 档案是 600）：
#   sudo tools/nm-export-wifi.sh                       # 导出所有带 psk 的 WiFi 档案
#   sudo tools/nm-export-wifi.sh BM_WIFI_5G BM_WIFI_2.4G
#
# 之后 make rootfs-* 会自动把它们烤进 /etc/NetworkManager/system-connections/。
set -euo pipefail
DIR="$HOME/.pi/agent/.secrets/wifi"
SRC=/etc/NetworkManager/system-connections

if [ "$(id -u)" -ne 0 ]; then
	echo "需要 root：sudo $0 $*" >&2
	exit 2
fi

# $HOME 在 sudo 下是 /root，这里用调用者的家目录
USER_HOME="$(getent passwd "${SUDO_USER:-$USER}" | cut -d: -f6)"
DIR="$USER_HOME/.pi/agent/.secrets/wifi"
mkdir -p "$DIR"
chmod 700 "$DIR"

want=("$@")
n=0
for f in "$SRC"/*.nmconnection; do
	[ -f "$f" ] || continue
	grep -q '^type=wifi' "$f" || continue
	[ -n "$(awk -F= '/^psk=/{print $2; exit}' "$f")" ] || continue
	name="$(basename "$f")"
	if [ ${#want[@]} -gt 0 ]; then
		keep=no
		for w in "${want[@]}"; do
			[ "$name" = "$w.nmconnection" ] && keep=yes
		done
		[ "$keep" = yes ] || continue
	fi
	install -m 600 "$f" "$DIR/$name"
	echo "  导出 $name"
	n=$((n + 1))
done
chown -R "${SUDO_UID:-0}:${SUDO_GID:-0}" "$DIR" 2>/dev/null || true
echo "共 $n 个档案 → $DIR （权限 700/600，只在宿主上，不进仓库）"
[ "$n" -gt 0 ] || { echo "没找到符合条件的 WiFi 档案" >&2; exit 1; }
