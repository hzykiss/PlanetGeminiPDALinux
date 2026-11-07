#!/bin/bash
# flash-watch.sh —— 守着一个 USB 口，等目标板子出现 MTK preloader 就自动刷机
#
# 为什么需要它：两台 Gemini 的 preloader 都是 0e8d:2000、序列号字符串也相同，
# preloader 阶段读不到 eMMC 序列号，所以“冷启动抓到哪台”只能靠 USB 口来区分。
# 本脚本只盯一个口（默认 1-1，即 B 现在插的口），别的口出现 preloader 一律不碰。
#
# 用法:
#   tools/gnss-capture/flash-watch.sh [--port 1-1] [--timeout 10800]
#                                     [--boot IMG] [--root IMG]
#
# 退出码: 0 刷成功；2 卡在 DA 模式（0e8d:2001，只能长按电源 10 s）；3 超时；4 参数错误
set -u
cd "$(dirname "$0")/../.." || exit 4

PORT=1-1
TIMEOUT=10800
BOOT_IMG=${BOOT_IMG:-out-gemini/gemini-boot.img}
ROOT_IMG=${ROOT_IMG:-out-gemini/gemini-rootfs-kde.img}
LOG=${LOG:-/tmp/flash-watch.log}

while [ $# -gt 0 ]; do
	case "$1" in
	--port) PORT="$2"; shift 2 ;;
	--timeout) TIMEOUT="$2"; shift 2 ;;
	--boot) BOOT_IMG="$2"; shift 2 ;;
	--root) ROOT_IMG="$2"; shift 2 ;;
	*) echo "unknown option $1" >&2; exit 4 ;;
	esac
done

log() { printf '%s %s\n' "$(date +%H:%M:%S)" "$*"; }

usb_dev() {   # 打印指定 VID 的设备所在口；$1 = VID
	local d
	for d in /sys/bus/usb/devices/*; do
		[ -f "$d/idVendor" ] || continue
		[ "$(cat "$d/idVendor" 2>/dev/null)" = "$1" ] || continue
		basename "$d"
	done
}

log "看守口 $PORT，最多 $((TIMEOUT / 60)) 分钟；镜像 $(basename "$BOOT_IMG") + $(basename "$ROOT_IMG")"
start=$(date +%s)
while :; do
	now=$(date +%s)
	if [ $((now - start)) -ge "$TIMEOUT" ]; then
		log "超时，退出（板子一直没在这个口上出现）"
		exit 3
	fi
	ports=$(usb_dev 0e8d)
	if [ -n "$ports" ]; then
		# 两个口同时有 MTK 设备 = 可能两台都在 preloader，SPFT 会抓错：这一轮什么都不做
		others=$(printf '%s\n' $ports | grep -vx "$PORT" | tr '\n' ' ')
		if [ -n "${others// /}" ]; then
			[ "$others" != "$last_other" ] && log "另外的口也有 MTK 设备（$others）：为免刷错，等它消失"
			last_other="$others"
			sleep 1
			continue
		fi
		last_other=""
		if printf '%s\n' $ports | grep -qx "$PORT"; then
			pid=$(cat "/sys/bus/usb/devices/$PORT/idProduct" 2>/dev/null)
			if [ "$pid" = "2001" ]; then
				if [ "${last_state:-}" != "da" ]; then
					log "$PORT 上是 DA 模式 (0e8d:2001)：软件救不回来，需要长按电源 10 s 再开机（本脚本会一直等）"
				fi
				last_state=da
			else
				last_state=preloader
				log "$PORT 上出现 preloader (0e8d:${pid:-?})，开始刷机"
				BOOT_IMG="$BOOT_IMG" ROOT_IMG="$ROOT_IMG" \
					./tools/gnss-capture/flash-gemian.sh --expect-port "$PORT" 2>&1 | sed 's/^/    /'
				if grep -qa "Download Succeeded" "$HOME/debian-inspect/spft-gemian/flash.log" 2>/dev/null; then
					log "刷机成功：$(ls -l "$HOME/debian-inspect/spft-gemian/flash.log" | awk '{print $6, $7, $8}')"
					exit 0
				fi
				if [ "$(cat "/sys/bus/usb/devices/$PORT/idProduct" 2>/dev/null)" = "2001" ]; then
					log "这次失败后板子停在 DA 模式 (0e8d:2001)：只能断电重来"
					exit 2
				fi
				log "这次没成功，继续盯着 $PORT"
			fi
		fi
	fi
	sleep 0.3
done
