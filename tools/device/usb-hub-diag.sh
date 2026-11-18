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
#   usb-hub-diag.sh fs 120     # 全速专项：开 musb 动态调试 + usbmon，等人插全速设备，
#                              # 抓 "寄存器到底写了什么 / URB 有没有上总线"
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


# ---- 全速设备经 hub 的专项抓取 -------------------------------------------
# 2026-11-19 实测：hub(214b:7250, Single TT) + 高速 TF 读卡器(14cd:1212) 经 hub
# 完全正常（exFAT 写 256 MB + md5 校验 + 冷缓存读 7 MB/s，0 个 SCSI 错），
# 所以"经 hub"本身没问题，缺的只是**全速设备**这个变量。
regdump() {
	local d=/sys/kernel/debug/usb/musb-hdrc.*/regdump
	for f in $d; do
		[ -r "$f" ] || continue
		say "--- $f ---"
		grep -E "Register Dump|Power|DevCtl|HWVers|ConfigData|Index|TxCSRp|RxCSR" "$f" | head -10
		# hub 寄存器按端点索引，dump 里不一定有；直接把当前 Index 的 TXHUB 读出来
	done
	[ -r /sys/kernel/debug/usb/musb-hdrc.4.auto/regdump ] || say "(没有 musb regdump，debugfs 未挂？)"
}

fs_mode() {
	say "=== 全速专项：先把 (M)HDRC 认出来 ==="
	regdump
	say "--- hcd 能力位 ---"
	say "· regdump 头里的 '(M)HDRC' = musb->is_multipoint=1（hub 地址/端口寄存器会被写）"
	say "· 驱动里 hcd->has_tt=1 是**无条件**设的（musb_host_alloc），控制传输 uses_pio_for_control=1"
	say ""
	say "=== 打开 musb 动态调试（musb_ep_program 的寄存器写入会进内核日志）==="
	if [ -w /sys/kernel/debug/dynamic_debug/control ]; then
		echo 'file musb_host.c +p' > /sys/kernel/debug/dynamic_debug/control 2>/dev/null
		echo 'file musb_core.c +p' > /sys/kernel/debug/dynamic_debug/control 2>/dev/null
		say "已开启 musb_host.c / musb_core.c 动态调试"
	else
		say "⚠️ dynamic_debug 不可写，跳过（结论只能靠 usbmon + dmesg）"
	fi
	local mon=/sys/kernel/debug/usb/usbmon/1u
	local before
	before=$(journalctl -k -b 2>/dev/null | wc -l)
	say ""
	say "=== 现在请把【全速】设备（如 1ea7:0064 的 2.4G 接收器 / 老鼠标 / USB 键盘）插到 hub 上 ==="
	say "    监听 ${SECS}s ..."
	local t=0 seen=0
	if [ -r "$mon" ]; then
		( timeout "$SECS" cat "$mon" > /tmp/usbmon-fs.txt 2>/dev/null ) &
	fi
	# 轮询用纯内建读 sysfs（journalctl 一次 100-300 ms，插了 60 次就白烧 CPU）
	local dev sp
	while [ "$t" -lt "$SECS" ]; do
		for sp in /sys/bus/usb/devices/*/speed; do
			[ -r "$sp" ] || continue
			dev=$(cat "$sp" 2>/dev/null)
			case "$dev" in
			1.5) seen=1; say ">>> 出现全速设备（$(dirname "$sp" | sed 's|.*/||')，1.5 Mbps 档），再等 6 s 收尾"; break ;;
			esac
		done
		[ "$seen" = 1 ] && { sleep 6; break; }
		sleep 2
		t=$((t + 2))
	done
	wait 2>/dev/null
	[ "$seen" = 0 ] && say "（${SECS}s 内没看到全速设备或错误）"
	say ""
	say "--- 这期间的内核日志（枚举 + musb 寄存器写入）---"
	journalctl -k -b 2>/dev/null | tail -n +$((before + 1)) | grep -iE "usb|musb|hub" | tail -40
	say ""
	say "--- usbmon：split 事务与地址 0 的 URB ---"
	if [ -s /tmp/usbmon-fs.txt ]; then
		say "采样 $(wc -l < /tmp/usbmon-fs.txt) 行（S=提交 $(awk '$3=="S"{c++} END{print c+0}' /tmp/usbmon-fs.txt)，C=完成 $(awk '$3=="C"{c++} END{print c+0}' /tmp/usbmon-fs.txt)）"
		say "（usbmon 不区分 split：同一地址/端点的 S→C 若耗时 ~50-100 µs 且无数据，就是 split 没成）"
		grep -E " 0:[0-9a-f]{3}:" /tmp/usbmon-fs.txt | head -10
	else
		say "usbmon 无数据（可能没挂 debugfs 或 usbmon 模块）"
	fi
	say ""
	say "--- 收尾：拓扑 + 寄存器 ---"
	lsusb -t 2>/dev/null
	regdump
	say ""
	say "=== 判据 ==="
	say "· musb 动态调试里看 '--> hw0 urb ... spd1 dev0 ep0out h_addr01 h_port04' 这类行"
	say "  （spd1 = 全速，dev0 = 地址 0，h_addr/h_port = 写进 TXHUBADDR/TXHUBPORT 的 hub 地址与端口）"
	say "· usbmon 里看不到那次 SETUP/GET_DESCRIPTOR → 控制器没发出去（PIO+split 或 has_tt 假声明）"
	say "· usbmon 有 URB 但设备无回应 → hub TT/供电/线材（要换 hub 或直插对比）"
	say "· 直插能认、经 hub 认不到 且上面第一条成立 → 下一步试 has_tt=0 的诚实降级，或改 PIO→DMA（cfg 需要刷 boot.img）"
	# 关掉动态调试，别让它一直刷日志（读卡器每 2 s 一次 SCSI 探测都会被打印）
	if [ -w /sys/kernel/debug/dynamic_debug/control ]; then
		echo 'file musb_host.c -p' > /sys/kernel/debug/dynamic_debug/control 2>/dev/null
		echo 'file musb_core.c -p' > /sys/kernel/debug/dynamic_debug/control 2>/dev/null
		say "（已关闭 musb 动态调试）"
	fi
}

case "$MODE" in
static) static ;;
watch) static; watch ;;
fs)
	fs_mode
	;;
*) say "用法: $0 [static|watch|fs] [秒]"; exit 2 ;;
esac
