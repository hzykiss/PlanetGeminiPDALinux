#!/bin/sh
# 给两台 Gemini 的 USB gadget 网卡在 NetworkManager 里建**按 MAC 绑定**的静态档案，
# 这样 10.15.19.82 / 10.15.20.83 在设备重启、USB 重新枚举、换口之后都能自动恢复。
#
#   sudo tools/nm-gadget-addresses.sh
#
# 2026-11-17 起 gadget 的身份不再共用：内核里 CONFIG_USB_ETH=m，设备的
# gemini-usb-mac 按 eMMC 序列号派生
#   dev_addr  = 02:0a:<serial>   （设备 usb0 的 MAC）
#   host_addr = 02:0b:<serial>   （宿主机那侧网卡的 MAC，NM 按它认人）
# 所以这里按宿主侧 MAC 建两个档案，各只带自己的 /24：
#   A（0x22da8f3a）host 02:0b:22:da:8f:3a → 10.15.19.1/24
#   B（0x5b3ff93b）host 02:0b:5b:3f:f9:3b → 10.15.20.1/24
# 以前两个口都挂两个 /24 且按接口名（enp0s20f0u5）匹配，一旦两个口同时在线，
# 到 10.15.20.83 的路由就会走错口（2026-11-17 又白等十几分钟），别再回退那种做法。
#
# 老档案（接口名匹配、双 /24）保留但 autoconnect=no：万一有设备还是旧镜像，
# 可以手工 `nmcli connection up "有线连接 1"`。
set -eu

[ "$(id -u)" -eq 0 ] || { echo "run as root: sudo $0" >&2; exit 1; }
command -v nmcli >/dev/null || { echo "NetworkManager (nmcli) not found" >&2; exit 1; }

# 名字 | 宿主侧 MAC | 地址 | 备注
set -- \
	"gemini-gadget-a|02:0B:22:DA:8F:3A|10.15.19.1/24|A 0x22da8f3a" \
	"gemini-gadget-b|02:0B:5B:3F:F9:3B|10.15.20.1/24|B 0x5b3ff93b"

for spec in "$@"; do
	name=${spec%%|*}; rest=${spec#*|}
	mac=${rest%%|*}; rest=${rest#*|}
	addr=${rest%%|*}; note=${rest#*|}
	if nmcli -t -f NAME connection show | grep -Fxq "$name"; then
		printf '更新 %s（%s）-> %s\n' "$name" "$note" "$addr"
		nmcli connection modify "$name" \
			connection.type 802-3-ethernet \
			connection.autoconnect yes \
			connection.autoconnect-priority 100 \
			802-3-ethernet.mac-address "$mac" \
			ipv4.method manual \
			ipv4.addresses "$addr" \
			ipv4.gateway "" \
			ipv4.never-default yes \
			ipv4.may-fail no \
			ipv4.route-metric 90 \
			ipv6.method disabled
	else
		printf '新建 %s（%s）-> %s\n' "$name" "$note" "$addr"
		nmcli connection add type ethernet con-name "$name" \
			802-3-ethernet.mac-address "$mac" \
			ipv4.method manual \
			ipv4.addresses "$addr" \
			ipv4.gateway "" \
			ipv4.never-default yes \
			ipv4.may-fail no \
			ipv4.route-metric 90 \
			ipv6.method disabled \
			connection.autoconnect yes \
			connection.autoconnect-priority 100 >/dev/null
	fi
done

# 老的"按接口名 + 双 /24"档案退出竞争（不删，留着当旧镜像的兜底）
nmcli -t -f NAME,DEVICE connection show | while IFS=: read -r name dev; do
	case "$dev" in
	enp0s20f0u*) ;;
	*) continue ;;
	esac
	case "$name" in
	gemini-gadget-*) continue ;;
	esac
	printf '停用旧档案 %s（%s，按接口名匹配）\n' "$name" "$dev"
	nmcli connection modify "$name" connection.autoconnect no
done

echo "done; 当前 gadget 地址："
ip -br addr show | grep -E '^enp0s20f0u' || true
