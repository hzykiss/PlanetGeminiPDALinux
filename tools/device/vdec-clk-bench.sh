#!/bin/bash
# VDEC 频率 / 帧率对照（A 机现场用）
#
#   /tmp/vdec-clk-bench.sh            # 442（当前）基准 + 500 MHz 对照 + 恢复
#
# 判据：/sys/kernel/debug/clk/vdec_sel/clk_rate 的变化、ffmpeg 解码 300 帧的墙钟。
# 每次跑两次（第一次冷页缓存）。
set -u
MP4=${MP4:-/tmp/t1080.mp4}
NFRAMES=${NFRAMES:-300}
CLKDIR=/sys/kernel/debug/clk/vdec_sel/clk_rate

rate() { cat "$CLKDIR" 2>/dev/null | awk '{printf "%.0f MHz", $1/1e6}'; }

run_once() { # $1 = 标签
	local s e
	s=$(date +%s%N)
	LIBVA_DRIVER_NAME=v4l2_request ffmpeg -hide_banner -loglevel error \
		-hwaccel vaapi -vaapi_device /dev/dri/renderD128 \
		-i "$MP4" -f null - 2>/tmp/ff.err
	e=$(date +%s%N)
	awk -v a="$s" -v b="$e" -v t="$1" -v n="$NFRAMES" \
		'BEGIN{d=(b-a)/1e9; printf "  %-10s %6.2f s  %6.1f fps\n", t, d, n/d}'
	[ -s /tmp/ff.err ] && sed -n '1,3p' /tmp/ff.err
}

bench() { # $1 = 标签
	run_once "$1-冷"
	run_once "$1-热"
}

echo "== 当前 (设备树) =="
echo "  时钟: $(rate)"
bench dt

for mhz in 500 600; do
	echo "== 试 ${mhz} MHz =="
	modprobe -r mt6797-vdec 2>/dev/null
	if ! modprobe mt6797-vdec clk_mhz=$mhz max_clk_mhz=700 2>/tmp/mp.err; then
		echo "  modprobe 失败: $(cat /tmp/mp.err)"
		continue
	fi
	sleep 1
	echo "  时钟: $(rate)"
	journalctl -k --since "-30s" --no-pager 2>/dev/null |
		grep -iE "mt6797-vdec|vdec clock" | tail -3
	bench "$mhz"
done

echo "== 恢复默认 =="
modprobe -r mt6797-vdec 2>/dev/null
modprobe mt6797-vdec
sleep 1
echo "  时钟: $(rate)"
grep -ciE "vdec|fault|Unable to handle" /tmp/ff.err 2>/dev/null || true
