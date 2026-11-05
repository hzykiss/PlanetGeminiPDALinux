#!/usr/bin/env bash
# capture-android.sh — 在跑着原厂 Android 的 Gemini 上抓 GPS 启动日志
#
# 用法：tools/android-capture/capture-android.sh [标签]
#
# 前置：主机装了 android-tools（adb），设备已授权 USB 调试（屏幕上点过"允许"）。
# 产物：$OUT_DIR/android-capture-<标签>/ 下 logcat-before/after.txt、dmesg.txt、props.txt
#
# 为什么抓 logcat 就够：原厂 libmnl 把每种消息都记了日志（MNLMsgS/MNLMsgR/
# MNLMsgA/MNLMsgF、MNLop、MNLVer），帧内容很可能直接落在 logcat 里；
# 另外 /app/YGPS 是 MTK 工程模式，能直接把 GPS 拉起来并显示星况。
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
OUT_DIR="${OUT_DIR:-$PROJECT_ROOT/out-gemini}"
TAG="${1:-$(date +%Y%m%d-%H%M%S)}"
DEST="$OUT_DIR/android-capture-$TAG"

die() { echo "错误: $*" >&2; exit 1; }
log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }

command -v adb >/dev/null || die "没装 android-tools（pacman -S android-tools）"
adb start-server >/dev/null 2>&1 || true
state=$(adb get-state 2>/dev/null || true)
[ "$state" = "device" ] || {
	adb devices
	die "adb 没连上：若显示 unauthorized，去设备屏幕点『允许 USB 调试』；若列表为空，检查 USB 线和驱动"
}

mkdir -p "$DEST"
log "输出目录 $DEST"

adb shell getprop > "$DEST/props.txt" 2>/dev/null || true
adb shell 'ls /dev/stpgps /dev/gps_emi /dev/ttygserial 2>&1' > "$DEST/gps-devnodes.txt" || true

log "抓启动前 logcat 基线（清缓冲）"
adb logcat -b all -c >/dev/null 2>&1 || true

log "启动 YGPS（MTK 工程模式）"
adb shell 'am start -n com.mediatek.ygps/.YgpsActivity' > "$DEST/am-start.txt" 2>&1 || \
adb shell 'monkey -p com.mediatek.ygps 1' >> "$DEST/am-start.txt" 2>&1 || \
log "  YGPS 没起来，看看 /app/YGPS 的包名再试"

log "抓 60 s logcat（含 GPS/MNL/NMEA 关键字）"
timeout 60 adb logcat -b all -v threadtime > "$DEST/logcat.txt" 2>&1 || true

log "抓 dmesg（user 版通常没权限，失败就跳过）"
adb shell dmesg > "$DEST/dmesg.txt" 2>&1 || true

log "抓一次完整 dumpstate 里的位置部分"
adb shell 'dumpsys location' > "$DEST/dumpsys-location.txt" 2>&1 || true

log "关键字统计"
for k in MNL MNLMsgS MNLMsgR GPS gps stpgps NMEA; do
	printf '%-10s %s\n' "$k" "$(grep -ac "$k" "$DEST/logcat.txt" || true)"
done | tee "$DEST/keyword-counts.txt"

log "完成：$DEST"
log "若 logcat 里没有帧内容，下一步是在设备上 strace/ltrace mnld（需要 root，user 版没有）"
