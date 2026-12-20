#!/bin/bash
# 设备适配回归检查（新内核/新镜像刷完后跑一次）
#
#   scp tools/device-acceptance-check.sh root@<设备>:/tmp/ && \
#     ssh root@<设备> 'bash /tmp/device-acceptance-check.sh'
#
# 逐项确认历史适配还在：显示/键盘/触摸/音频/FM/摄像头/JPEG/VDEC/GNSS/WiFi 参数/
# 电量计/充电/CPU 三簇/GPU 上限/合盖休眠/内存/关键内核配置/命令在位。
# 输出每项 [OK]/[WARN]/[FAIL]，最后汇总；FAIL 必须为 0。

KREL=$(uname -r)
ok=0; warn=0; fail=0
say()  { local tag="$1"; shift; printf '[%-4s] %s\n' "$tag" "$*"; }
pass() { ok=$((ok+1));   say OK   "$*"; }
warnf(){ warn=$((warn+1)); say WARN "$*"; }
bad()  { fail=$((fail+1)); say FAIL "$*"; }
chk()  { # chk 描述 命令...
	local desc="$1"; shift
	if "$@" >/dev/null 2>&1; then pass "$desc"; else bad "$desc"; fi
}
val() { cat "$1" 2>/dev/null; }
pval() { cat "/sys/module/$1/parameters/$2" 2>/dev/null; }
cfg() {
	local pat="$2"
	if [ -r /proc/config.gz ]; then
		zcat /proc/config.gz | grep -E "^($pat)" | head -1
	elif [ -r "/boot/config-$KREL" ]; then
		grep -E "^($pat)" "/boot/config-$KREL" | head -1
	fi
}

echo "======== 0. 内核与整体 ========"
say INFO "内核: $KREL"
[ -d "/lib/modules/$KREL" ] && pass "模块目录存在 /lib/modules/$KREL" || bad "模块目录缺失"
S=$(systemctl is-system-running 2>/dev/null)
[ "$S" = running ] && pass "systemd 状态 running" || warnf "systemd 状态 $S"
N=$(systemctl --failed --no-legend 2>/dev/null | wc -l)
[ "$N" = 0 ] && pass "无 failed 单元" || { warnf "failed 单元 $N 个"; systemctl --failed --no-legend | head -5; }
ERRN=$(journalctl -k -b -p err -o cat 2>/dev/null | grep -vc "11240000.mmc' already exists")
[ "$ERRN" = 0 ] && pass "内核 err 级日志干净" || { warnf "内核 err 级 $ERRN 条"; journalctl -k -b -p err -o cat | head -5; }
CT=$(journalctl -k -b -o cat 2>/dev/null | grep -cE "Call trace|BUG:|Unable to handle|kernel panic")
[ "$CT" = 0 ] && pass "无 oops/BUG/panic" || bad "oops/BUG/panic $CT 条"

echo
echo "======== 1. 显示面板与合成器 ========"
[ -e /sys/class/graphics/fb0 ] && pass "fb0 存在" || warnf "无 fb0"
BL=$(val /sys/class/backlight/backlight/brightness)
[ -n "$BL" ] && pass "背光可读（$BL）" || bad "背光不可读"
journalctl -k -b -o cat | grep -q "Gemini SSD2092" && pass "面板识别为 Gemini SSD2092" || warnf "未见 SSD2092 面板日志"
DTROT=
for p in /proc/device-tree/soc/*/*panel*/rotation /proc/device-tree/*/panel*/rotation \
	 /proc/device-tree/soc/dsi*/panel*/rotation; do
	[ -e "$p" ] || continue
	DTROT=$(od -An -tu4 --endian=big -N4 < "$p" 2>/dev/null | tr -d ' ')
done
[ -n "$DTROT" ] && pass "DT 面板 rotation=$DTROT" || warnf "DT 里没找到 panel rotation"
DSIT=$(journalctl -k -b -o cat | grep -c "DSI timeout")
[ "$DSIT" = 0 ] && pass "无 DSI 超时" || warnf "DSI 超时 $DSIT 条"
# 桌面合成器：niri+DMS 镜像不再有 KWin/plasmashell（2026-12-20 起 B/默认 niri 镜像）
if pgrep -x niri >/dev/null || pgrep -x dms >/dev/null; then
	chk "niri 合成器在跑" pgrep -x niri
	chk "DMS (dms) 在跑" pgrep -x dms
	chk "quickshell (qs) 在跑" pgrep -x qs
else
	chk "kwin_wayland 在跑" pgrep -x kwin_wayland
	chk "plasmashell 在跑" pgrep -x plasmashell
fi

echo
echo "======== 2. 键盘 / 触摸 / 输入 ========"
journalctl -k -b -o cat | grep -q "row interrupt mode" && pass "matrix-keypad 行中断模式（2026-11-16 起默认）" || {
	journalctl -k -b -o cat | grep -q "polling mode, interval" && pass "matrix-keypad 轮询模式（自适应；已回退到轮询）" || warnf "未见矩阵键盘模式日志"
}
# 2026-11-16：行中断修好之后，空闲时 i2c-6 应该几乎不动（轮询模式是 ~940 次/秒）
I2C1=$(grep -m1 "1101c000.i2c" /proc/interrupts | awk '{print $2}')
sleep 5
I2C2=$(grep -m1 "1101c000.i2c" /proc/interrupts | awk '{print $2}')
if [ -n "$I2C1" ] && [ -n "$I2C2" ]; then
	D=$((I2C2 - I2C1))
	if [ "$D" -lt 20 ]; then pass "空闲 i2c-6 中断 5 s 内 +$D（行中断）"; else warnf "空闲 i2c-6 中断 5 s 内 +$D（轮询？）"; fi
fi
[ -e /sys/module/matrix_keypad/parameters/poll_override ] && pass "poll_override 参数可用（$(pval matrix_keypad poll_override)）" || bad "poll_override 参数缺失"
journalctl -k -b -o cat | grep -q "keyboard-matrix" && pass "键盘设备已注册" || bad "键盘设备未注册"
chk "keyd 运行" systemctl is-active keyd
[ -e /dev/uinput ] && pass "/dev/uinput 存在" || bad "/dev/uinput 缺失"
grep -q "BKSL" /usr/share/X11/xkb/symbols/us && pass "xkb symbols/us 已打补丁（BKSL 等）" || bad "xkb us 补丁丢失"
grep -q "gemini" /etc/vconsole.conf 2>/dev/null && pass "控制台键盘 $(grep KEYMAP /etc/vconsole.conf)" || warnf "vconsole 非 gemini keymap"
for f in /etc/keyd/default.conf /etc/keyd/pmic.conf; do
	[ -s "$f" ] && pass "keyd 配置存在 $f" || bad "keyd 配置缺失 $f"
done
journalctl -k -b -o cat | grep -q "SSD20xx touchscreen detected" && pass "触摸屏 SSD20xx 已识别" || warnf "触摸屏未见识别日志"
[ -x /usr/bin/TouchpadEmulator ] && pass "TouchpadEmulator 存在" || bad "TouchpadEmulator 缺失"
chk "gemini-touchpad 单元 active" systemctl is-active gemini-touchpad

echo
echo "======== 3. 音频 / FM / 蓝牙语音 ========"
[ -e /proc/asound/card0 ] && pass "声卡 card0 已注册（$(cat /proc/asound/card0/id 2>/dev/null)）" || bad "声卡 card0 缺失"
[ -e /proc/asound/card1 ] && pass "btcvsd 声卡 card1（$(cat /proc/asound/card1/id 2>/dev/null)）" || warnf "无 btcvsd 声卡"
for c in "Antenna Mode" "Speaker Override" "Headphone Volume" "Speaker Switch"; do
	amixer -c 0 cget name="$c" >/dev/null 2>&1 && pass "混音控件存在：$c" || bad "混音控件缺失：$c"
done
HP=$(amixer -c 0 cget name="Headphone Volume" 2>/dev/null | grep -o ': values=[0-9,]*')
[ "$HP" = ": values=18,18" ] && pass "耳机音量 18,18" || warnf "耳机音量 $HP"
/usr/local/bin/gemini-audio verify >/dev/null 2>&1 && pass "gemini-audio verify 全通过" || warnf "gemini-audio verify 未通过"
[ -e /dev/radio0 ] && pass "FM 调谐器 /dev/radio0" || bad "缺 /dev/radio0"
for b in fm fmscan gemini-fm-audio gemini-radio; do
	command -v "$b" >/dev/null && pass "命令存在 $b" || bad "命令缺失 $b"
done
lsmod | grep -q btcvsd && pass "btcvsd 模块已加载" || warnf "btcvsd 模块未加载"

echo
echo "======== 4. 摄像头 / JPEG / VDEC ========"
[ -e /dev/media0 ] && pass "/dev/media0 存在" || bad "/dev/media0 缺失"
V4L=$(for d in /sys/class/video4linux/*; do cat "$d/name" 2>/dev/null; done | tr '\n' ' ')
say INFO "video4linux: $V4L"
echo "$V4L" | grep -q "mt6797-camsv" && pass "camsv 采集节点已注册" || bad "camsv 节点缺失"
echo "$V4L" | grep -q "mtk-jpeg-enc" && pass "JPEG 硬编节点" || bad "JPEG 硬编节点缺失"
echo "$V4L" | grep -q "mtk-jpeg-dec" && pass "JPEG 硬解节点" || bad "JPEG 硬解节点缺失"
echo "$V4L" | grep -q "mt6797-vdec" && pass "VDEC 硬解节点" || bad "VDEC 节点缺失"
journalctl -k -b -o cat | grep -q "Hi-556 chip id" && pass "前摄 Hi-556 识别" || warnf "Hi-556 未见识别日志"
journalctl -k -b -o cat | grep -q "bound hi556" && pass "seninf 绑定 hi556" || warnf "seninf 未绑定 hi556"
journalctl -k -b -o cat | grep -o "vdec clock [0-9]* Hz" | head -1 | grep -q . && pass "VDEC 时钟 $(journalctl -k -b -o cat | grep -o 'vdec clock [0-9]* Hz' | head -1)" || warnf "未见 VDEC 时钟日志"
[ -e /dev/dma_heap/system ] && pass "/dev/dma_heap/system 存在" || bad "dma_heap 缺失"
[ -e /usr/lib/dri/v4l2_request_drv_video.so ] && pass "VA-API v4l2_request 驱动已装" || warnf "VA-API 驱动缺失"
lsmod | grep -q mt6797_vdec && pass "vdec 模块已加载" || warnf "vdec 模块未加载（gemini-vdec off？）"

echo
echo "======== 5. GNSS / FM 射频（CONSYS）======== "
[ -e /dev/gnss0 ] && pass "/dev/gnss0 存在" || bad "缺 /dev/gnss0"
DSP=$(cat /sys/bus/platform/devices/*gnss*/dsp_ready 2>/dev/null | head -1)
[ -n "$DSP" ] && pass "GNSS dsp_ready=$DSP" || warnf "dsp_ready 不可读（GNSS 未开？）"
[ -s /lib/firmware/mediatek/mt6797/gnss_dsp_6797.bin ] && pass "GNSS DSP 固件已装（$(stat -c%s /lib/firmware/mediatek/mt6797/gnss_dsp_6797.bin) B）" || warnf "GNSS DSP 固件缺失"
for f in mt6631_fm_v1_patch.bin mt6631_fm_v1_coeff.bin; do
	[ -s /lib/firmware/mediatek/mt6797/$f ] && pass "FM 固件 $f" || warnf "FM 固件缺 $f"
done
[ -e /sys/module/mt6797_wifi/parameters/mac_override ] && pass "WiFi mac_override=$(pval mt6797_wifi mac_override)" || bad "WiFi mac_override 参数缺失"
[ -e /sys/module/mt6797_wifi/parameters/scan_guard_ms ] && pass "WiFi scan_guard_ms=$(pval mt6797_wifi scan_guard_ms)" || bad "WiFi scan_guard_ms 参数缺失"
[ -e /sys/module/mt6797_consys/parameters/gps_afe ] && pass "consys gps_afe=$(pval mt6797_consys gps_afe)" || warnf "consys gps_afe 参数缺失"
[ -e /sys/module/mt6797_consys/parameters/gps_emi_mpu ] && pass "consys gps_emi_mpu=$(pval mt6797_consys gps_emi_mpu)" || warnf "consys gps_emi_mpu 参数缺失"

echo
echo "======== 6. 电源 / 电量计 / 充电 ========"
for f in capacity voltage_now status temp; do
	printf '       battery.%s = %s\n' "$f" "$(val /sys/class/power_supply/battery/$f)"
done
FGERR=$(journalctl -k -b -o cat | grep -c "driver failed to report")
[ "$FGERR" = 0 ] && pass "电量计无 -110 报错" || bad "电量计报错 $FGERR 条"
C=$(val /sys/class/power_supply/battery/capacity)
[ -n "$C" ] && [ "$C" -gt 0 ] 2>/dev/null && pass "容量可读（$C%）" || bad "容量读不出（$C）"
VG=$(val /sys/class/power_supply/battery/voltage_now)
case "$VG" in 5399835) bad "电压停在满量程 5.4 V（FGADC latch 没起来）";; *) pass "电压正常（$((VG/1000)) mV）";; esac
[ -e /sys/class/power_supply/mt6351-usb ] && pass "mt6351-usb 充电类型检测在（$(val /sys/class/power_supply/mt6351-usb/usb_type)）" || warnf "mt6351-usb 不在"
[ -e /sys/class/power_supply/bq25890-charger-0 ] && pass "bq25890 充电器在" || warnf "bq25890 不在"
[ -e /sys/module/bq25890_charger/parameters/iinlim_sdp_ua ] && pass "iinlim_sdp_ua=$(pval bq25890_charger iinlim_sdp_ua)" || warnf "iinlim_sdp_ua 参数缺失"
chk "gemini-charge-guard active" systemctl is-active gemini-charge-guard
[ -x /usr/local/bin/gemini-battery-profile ] && pass "gemini-battery-profile 在位" || bad "gemini-battery-profile 缺失"
chk "soc-thermal 在" test -d /sys/class/thermal/thermal_zone1
journalctl -k -b -o cat | grep -q "HARDWARE PROTECTION" && bad "出现过温关机" || pass "无过温关机记录"

echo
echo "======== 7. CPU / GPU / 内存 ========"
for p in /sys/devices/system/cpu/cpufreq/policy*; do
	printf '       %s: %s..%s %s\n' "$(basename $p)" "$(val $p/scaling_min_freq)" "$(val $p/scaling_max_freq)" "$(val $p/scaling_governor)"
done
[ -x /usr/local/bin/gemini-cpufreq ] && pass "gemini-cpufreq 在位" || bad "gemini-cpufreq 缺失"
[ -x /usr/local/bin/gemini-gpu-freq ] && pass "gemini-gpu-freq 在位（$(gemini-gpu-freq status 2>/dev/null | head -1)）" || warnf "gemini-gpu-freq 缺失"
GF=$(val /sys/class/devfreq/13040000.gpu/max_freq)
[ -n "$GF" ] && pass "GPU max_freq=$((GF/1000000)) MHz" || warnf "GPU devfreq 不可读"
CNT=$(journalctl -k -b -o cat | grep -c "mt6797_gate_unused: gated")
[ "$CNT" -ge 20 ] && pass "mt6797-gate-unused 关了 $CNT 个门控" || warnf "gate-unused 只关了 $CNT 个"
[ -e /sys/module/mtk_sd/parameters/sd_speed_mode ] && pass "SD 档位参数=$(pval mtk_sd sd_speed_mode)" || bad "sd_speed_mode 参数缺失"
[ -e /sys/module/mtk_sd/parameters/card_off_ms ] && pass "SD card_off_ms=$(pval mtk_sd card_off_ms)" || warnf "card_off_ms 参数缺失"
[ -e /sys/block/zram0 ] && pass "zram 在（$(val /sys/block/zram0/disksize) B）" || warnf "无 zram"
swapon --show=NAME,SIZE --noheadings 2>/dev/null | head -3 | sed 's/^/       swap: /'
[ -x /usr/local/bin/gemini-mem-tune ] && pass "gemini-mem-tune 在位" || warnf "gemini-mem-tune 缺失"

echo
echo "======== 8. 合盖 / 休眠 / 空闲 ========"
[ -x /usr/local/bin/gemini-lid-state ] && pass "gemini-lid-state（C 版：$(file -b /usr/local/bin/gemini-lid-state 2>/dev/null | cut -c1-40)）" || bad "缺 gemini-lid-state"
[ -x /usr/local/bin/gemini-input-activity ] && pass "gemini-input-activity（C 版）" || bad "缺 gemini-input-activity"
echo "       lid: $(/usr/local/bin/gemini-lid-state -q 2>/dev/null)"
chk "gemini-lid-power active" systemctl is-active gemini-lid-power
[ -e /sys/power/state ] && pass "suspend states: $(val /sys/power/state)" || bad "无 /sys/power/state"
say INFO "mem_sleep: $(val /sys/power/mem_sleep)"
chk "gemini-idle-dim active" systemctl is-active gemini-idle-dim
[ -e /sys/module/mtk_wdt/parameters/suspend_keep_running ] && pass "mtk_wdt suspend_keep_running=$(pval mtk_wdt suspend_keep_running)" || warnf "mtk_wdt 参数缺失"

echo
echo "======== 9. USB / 网络 ========"
[ -e /sys/class/net/usb0 ] && pass "RNDIS usb0 在（$(ip -4 -br addr show usb0 2>/dev/null | awk '{print $3}')）" || warnf "usb0 不在"
[ -e /sys/class/net/wlan0 ] && pass "wlan0 在（$(ip -4 -br addr show wlan0 2>/dev/null | awk '{print $3}')）" || bad "wlan0 不在"
[ -e /sys/class/net/wlan0 ] && [ -n "$(ip -4 -br addr show wlan0 | awk '{print $3}')" ] && pass "wlan0 有 IPv4" || warnf "wlan0 无 IPv4"
[ -e /sys/class/bluetooth/hci0 ] && pass "蓝牙 hci0 在" || warnf "无 hci0"
grep -q "set_cqm_rssi_config" /proc/kallsyms 2>/dev/null && pass "WiFi CQM（漫游）符号在" || warnf "未见 CQM 符号"
[ -x /usr/local/bin/gemini-wifi-recover ] && pass "gemini-wifi-recover 在位" || bad "缺 gemini-wifi-recover"
[ -e /sys/class/udc/*/state ] 2>/dev/null || true
for u in /sys/class/udc/*/state; do [ -e "$u" ] && say INFO "udc state: $(val $u)"; done
for port in /sys/class/typec/port0/port_type /sys/class/typec/port1/port_type; do
	[ -e "$port" ] && say INFO "$port = $(val $port)"
done

echo
echo "======== 10. 关键内核配置 ========"
for c in CONFIG_PERF_EVENTS CONFIG_HW_PERF_EVENTS CONFIG_CMA_SIZE_MBYTES CONFIG_SECURITY_LANDLOCK \
	CONFIG_INPUT_UINPUT CONFIG_UHID CONFIG_BT_RFCOMM CONFIG_CRYPTO_USER CONFIG_DMABUF_HEAPS \
	CONFIG_VIDEO_MT6797_VDEC CONFIG_VIDEO_MT6797_SENINF CONFIG_VIDEO_HI556 CONFIG_RADIO_MT6797 \
	CONFIG_USB_ETH_RNDIS CONFIG_SCSI CONFIG_USB_STORAGE CONFIG_EXFAT_FS CONFIG_NTFS3_FS \
	CONFIG_NLS_UTF8 CONFIG_MTK_MT6797_WIFI CONFIG_SND_SOC_MTK_BTCVSD; do
	v=$(cfg "$KREL" "$c=")
	[ -n "$v" ] && pass "config $v" || warnf "config $c 未见（/boot/config-$KREL 是否存在？）"
done

echo
echo "======== 11. 用户态 gemini-* 命令抽查 ========"
for c in gemini-audio gemini-config gemini-gnss gemini-radio gemini-camera gemini-suspend \
	gemini-tfcard gemini-sd-speed gemini-rdp gemini-screenshot gemini-keymap gemini-health \
	gemini-vdec gemini-idle-dim gemini-wifi-mac gemini-usb-addr gemini-time-sync gemini-fstrim \
	gemini-scale-guard gemini-display-wake; do
	if [ -x "/usr/local/bin/$c" ]; then pass "命令 $c"; else bad "命令缺失 $c"; fi
done

echo
echo "======== 汇总 ========"
printf 'OK=%d  WARN=%d  FAIL=%d\n' "$ok" "$warn" "$fail"
