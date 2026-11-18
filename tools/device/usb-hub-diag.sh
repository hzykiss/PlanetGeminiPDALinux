#!/bin/bash
# usb-hub-diag.sh —— 诊断"MUSB 主机口经 hub 认不到全速设备"（-71 EPROTO）
#
# 背景（2026-11-18 定位）：右侧 USB-C = MUSB/`usb1`（host）。高速设备（U 盘、
# TF 读卡器、hub 本身）经 hub 正常；**全速（12 Mbps）设备经 hub 在地址 0 的
# GET_DESCRIPTOR 就 -71**，而同一只设备直插右侧口完全正常 —— 说明 split 事务
# 没被正确发出。musb_host.c 里 TX/RX 的 hub 地址/端口寄存器只在
# `musb->is_multipoint` 时写入，且 TX 处留着一句
# `/* FIXME if !epnum, do the same for RX ... */`（ep0 的 RX hub 寄存器可能不新鲜），
# 另外 `musb->hcd->self.uses_pio_for_control = 1`（控制传输全走 PIO、不走 DMA），
# 而 PIO + split 正是这类问题的经典弱区。
#
# 用法（设备上，root）：
#   usb-hub-diag.sh            # 只静态收集当前状态
#   usb-hub-diag.sh watch 30   # 监听 30 s（这期间请人把全速设备插到 hub 上）
#
# 硬件要求：hub 插在右侧 USB-C、全速设备插在 hub 上（或用 usb 重枚举触发）。
# 判据：`-71`/`EPROTO`/`device descriptor read` 出现在 dmesg；
#       usbmon 里该 URB 是否真的上了总线（有 split 时 S 字段为 1）。
set -u
MODE=${1:-static}
SECS=${2:-30}

say() { printf '%s\n' "$*"; }

static() {
	say "=== 内核 / HCD ==="
	uname -r
	say "--- USB 树 ---"
	lsusb -t 2>/dev/null || cat /sys/kernel/debug/usb/devices 2>/dev/null | head -40
	say "--- MUSB 参数 ---"
	for f in /sys/module/musb_hdrc/parameters/*; do
		[ -f "$f" ] && say "$(basename "$f") = $(cat "$f")"
	done
	say "--- 根 hub 速度与 TT 能力 ---"
	for d in /sys/bus/usb/devices/usb*; do
		[ -d "$d" ] || continue
		say "$(basename "$d"): speed=$(cat "$d/speed" 2>/dev/null) tt=$(ls "$d"/tt* 2>/dev/null | wc -l) 厂商=$(cat "$d/manufacturer" 2>/dev/null)"
	done
	say "--- 已枚举设备（含 tt 标记）---"
	for d in /sys/bus/usb/devices/*; do
		[ -f "$d/idVendor" ] || continue
		say "$(basename "$d") $(cat "$d/idVendor"):$(cat "$d/idProduct") speed=$(cat "$d/speed" 2>/dev/null) devnum=$(cat "$d/devnum" 2>/dev/null)"
	done
	say "--- 上一次的错误痕迹 ---"
	journalctl -k -b 2>/dev/null | grep -iE "musb|usb 1-|descriptor read|-71|EPROTO|unable to enumerate" | tail -20
}

watch() {
	say "=== 监听 ${SECS}s：现在把全速设备插到 hub 上（或拔插 hub 本身）==="
	local mon=/sys/kernel/debug/usb/usbmon/1u
	if [ ! -r "$mon" ]; then
		say "usbmon 不可用（需要 debugfs 挂载 + usbmon 模块）；只用 dmesg 观察"
	fi
	# dmesg 侧：只看这期间的增量
	local before
	before=$(journalctl -k -b 2>/dev/null | wc -l)
	if [ -r "$mon" ]; then
		timeout "$SECS" cat "$mon" > /tmp/usbmon-1u.txt 2>/dev/null
		say "--- usbmon 采样行数 $(wc -l < /tmp/usbmon-1u.txt)，其中 split 事务（S 列=1）$(awk '$0 ~ / S / {c++} END {print c+0}' /tmp/usbmon-1u.txt) 行"
		say "--- 地址 0 的 URB（枚举阶段）---"
		grep -E " 0:[0-9a-f]{3}:" /tmp/usbmon-1u.txt | head -12
	else
		sleep "$SECS"
	fi
	say "--- 这期间的内核新日志 ---"
	journalctl -k -b 2>/dev/null | tail -n +$((before + 1)) | grep -iE "usb|musb" | tail -25
	say "--- 结论提示 ---"
	say "· 有 'device descriptor read/64, error -71' 且 usbmon 里看不到该 URB → 控制器没发出去（软件侧）"
	say "· usbmon 里有 URB 但无回应 → 真·split 事务失败（hub TT / 线材 / 供电）"
}

case "$MODE" in
static) static ;;
watch) static; watch ;;
*) say "用法: $0 [static|watch] [秒]"; exit 2 ;;
esac
