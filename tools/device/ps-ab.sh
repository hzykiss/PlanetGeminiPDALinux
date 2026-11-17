#!/bin/bash
# Wi-Fi 802.11 省电 A/B/A 实测（要在**电池供电**下跑：拔掉 USB 线）。
#
#   /root/ps-ab.sh [每档秒数]     默认 240 s
#
# 依次测：PS off / PS on profile=2(fast) / PS on profile=1(max) / PS off，
# 每档先等 10 s 稳定，然后每 2 s 读一次电池电流，打印平均值与电压/容量变化。
# 同时 ping 网关统计 RTT（省电会拉高 RTT，尤其 profile=1）。
set -u
SECS=${1:-240}
GW=$(ip route | awk '/^default/{print $3; exit}')
P=/sys/class/power_supply

if [ "$(cat "$P"/bq25890-charger-0/online 2>/dev/null || echo 1)" != "0" ]; then
	echo "⚠️  充电器仍在线（online=1）：电流读数没有意义，先拔掉 USB 线再跑。" >&2
	echo "   （gadget 那条 ssh 会断，走 WiFi 192.168.88.137）" >&2
	exit 1
fi

sample() { # $1 = 标签
	local a b c n v0 v1 cap0 cap1 rtt
	c=0; n=0
	v0=$(cat "$P"/battery/voltage_now); cap0=$(cat "$P"/battery/capacity)
	a=$(awk '/wifi/{s+=$2} END{print s+0}' /proc/interrupts)
	for _ in $(seq 1 $((SECS / 2))); do
		v=$(cat "$P"/battery/current_now)
		c=$((c + v)); n=$((n + 1)); sleep 2
	done
	b=$(awk '/wifi/{s+=$2} END{print s+0}' /proc/interrupts)
	v1=$(cat "$P"/battery/voltage_now); cap1=$(cat "$P"/battery/capacity)
	rtt=$(ping -c 20 -i 0.2 -q "$GW" 2>/dev/null | tail -1 | sed 's/.*= //')
	printf '%-22s %6d uA  (%5d mA)  irq=%4d/%ds  dV=%6d uV  cap %s%%→%s%%  rtt %s\n' \
		"$1" $((c / n)) $((c / n / 1000)) $((b - a)) "$SECS" \
		$((v1 - v0)) "$cap0" "$cap1" "${rtt:-n/a}"
}

echo "档位切换用 iw（驱动日志里能核对 'WLAN power save profile=N sent'）"
echo "网关 $GW，每档 ${SECS}s"
sleep 10
iw dev wlan0 set power_save off; sleep 5; sample "off"
iw dev wlan0 set power_save on;  sleep 5; sample "on fast(2)"
echo 1 > /sys/module/mt6797_wifi/parameters/power_save
iw dev wlan0 set power_save off; sleep 2; iw dev wlan0 set power_save on; sleep 5
sample "on max(1)"
echo 2 > /sys/module/mt6797_wifi/parameters/power_save
iw dev wlan0 set power_save off; sleep 5; sample "off (again)"
echo "完成；下一次同样场景跑一遍可看重复性。"
