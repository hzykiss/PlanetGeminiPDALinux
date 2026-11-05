#!/usr/bin/env bash
# flash-package.sh — 用 SP Flash Tool 控制台刷「一整包」（多分区，含 pgpt）
#
# 用途：把原厂 Android 整包（或本项目自己的 Linux 整包）一次性写进 eMMC。
#       scripts/81-spft-flash.sh 只刷单个分区；整包需要重写 pgpt，
#       所以这里生成一份「所有能对上镜像的分区都 is_download:true」的 scatter。
#
# 用法：
#   tools/android-capture/flash-package.sh <scatter> <image-dir> [--reboot <ip>]
#        <scatter>    散列文件（如原厂 Gemini_Android.txt、本项目 out-gemini 里的 scatter）
#        <image-dir>  放所有镜像的目录（文件名必须与 scatter 的 file_name 一致）
#        --reboot    先起 SPFT、再 ssh 重启该 IP，让 preloader 出现（约 2 s 窗口）
#
# 注意（血泪）：
#   * scatter 的 file_name 必须是**相对路径**（相对 scatter 所在目录）。本脚本把
#     scatter 和镜像都复制到同一个工作目录，所以天然满足。
#   * 一次只能有一个 flash_tool 进程；中途 pkill 会把设备留在 DA 模式（0e8d:2001），
#     只能长按电源 10 s 冷启动。
#   * 刷 pgpt 会重写分区表 —— 目标身上原有分区（例如 57.5G 的 linux 根分区）会被
#     抹掉。这是不可逆操作，请先跑 backup-all.sh。
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SPFT_HOME="${SPFT_HOME:-$HOME/Applications/spflash-planet-2018}"
DA="${DA:-$PROJECT_ROOT/MTK_AllInOne_DA.bin}"
CHIP="${CHIP:-MT6797}"
WAIT_SECONDS="${WAIT_SECONDS:-180}"

die() { echo "错误: $*" >&2; exit 1; }
log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }

SCATTER=""; IMGDIR=""; REBOOT_HOST=""
while [ $# -gt 0 ]; do
	case "$1" in
		--reboot) REBOOT_HOST="$2"; shift 2 ;;
		-h|--help) sed -n '2,20p' "$0"; exit 0 ;;
		*) [ -z "$SCATTER" ] && SCATTER="$1" || IMGDIR="$1"; shift ;;
	esac
done
[ -f "${SCATTER:-}" ] || die "缺少 scatter 文件"
[ -d "${IMGDIR:-}" ] || die "缺少镜像目录"
[ -x "$SPFT_HOME/flash_tool.sh" ] || die "找不到 $SPFT_HOME/flash_tool.sh"

command -v python3 >/dev/null || die "需要 python3"

WORK="$PROJECT_ROOT/out-gemini/spft-flash/$(date +%Y%m%d-%H%M%S)-package"
mkdir -p "$WORK"
LOG="$WORK/flash.log"

log "准备工作目录 $WORK"
python3 - "$SCATTER" "$IMGDIR" "$WORK" "$DA" "$CHIP" <<'PY' | tee "$WORK/plan.txt"
import os, re, shutil, sys
scatter, imgdir, work, da, chip = sys.argv[1:6]
text = open(scatter, encoding='utf-8', errors='replace').read()
blocks = re.split(r'(?m)^(?=- partition_index:)', text)
if len(blocks) < 2:
    sys.exit(f"{scatter}: 没有解析到分区块")
out, enabled, missing = [blocks[0]], [], []
for blk in blocks[1:]:
    name = re.search(r'^\s*partition_name:\s*(\S+)', blk, re.M)
    name = name.group(1) if name else ''
    fn = re.search(r'^\s*file_name:\s*(\S+)', blk, re.M)
    fn = fn.group(1) if fn else 'NONE'
    if fn and fn != 'NONE' and os.path.isfile(os.path.join(imgdir, fn)):
        # 镜像在对的地方就是「要刷」，否则明确关掉（避免 Enable(0) + 空路径）
        shutil.copy2(os.path.join(imgdir, fn), os.path.join(work, fn))
        blk = re.sub(r'(?m)^(\s*is_download:\s*).*$', r'\1true', blk)
        enabled.append(name)
    else:
        blk = re.sub(r'(?m)^(\s*is_download:\s*).*$', r'\1false', blk)
        if fn not in ('NONE', ''):
            missing.append(f"{name}({fn})")
    out.append(blk)
scatter_out = os.path.join(work, 'package-scatter.txt')
open(scatter_out, 'w', encoding='utf-8').write(''.join(out))
open(os.path.join(work, 'flash.xml'), 'w', encoding='utf-8').write(f"""<?xml version="1.0" encoding="UTF-8"?>
<flashtool-config version="1.0">
  <general>
    <chip-name>{chip}</chip-name>
    <storage-type>EMMC</storage-type>
    <download-agent>{da}</download-agent>
    <scatter>{scatter_out}</scatter>
    <connection type="BromUSB" high-speed="true"/>
  </general>
  <commands>
    <download-only/>
  </commands>
</flashtool-config>
""")
print("要刷的分区: " + ", ".join(enabled))
if missing:
    print("跳过(镜像缺失): " + ", ".join(missing))
PY

if grep -qa "跳过" "$WORK/plan.txt" && [ "${FORCE:-0}" != 1 ]; then
	echo "警告: 有分区镜像缺失（见上）。注意 pgpt 仍会按 scatter 重写，" >&2
	echo "      缺失镜像的分区会被留空/擦除，设备很可能起不来。" >&2
	die "确认要这样刷就设 FORCE=1 重跑"
fi

usbfs=$(cat /sys/module/usbcore/parameters/usbfs_memory_mb 2>/dev/null || echo 0)
[ "${usbfs:-0}" -lt 32 ] && echo "警告: usbfs_memory_mb=$usbfs < 32，长传输会随机 STATUS_DOWNLOAD_EXCEPTION" >&2

log "启动 SP Flash Tool（控制台模式）"
: > "$LOG"
( cd "$SPFT_HOME" && setsid env DISPLAY="${DISPLAY:-:1}" HOME="$HOME" \
	"$SPFT_HOME/flash_tool.sh" -i "$WORK/flash.xml" > "$LOG" 2>&1 < /dev/null & )

w=0; while [ $w -lt 40 ] && ! grep -qa "Search usb" "$LOG"; do sleep 1; w=$((w+1)); done
grep -qa "Search usb" "$LOG" && log "已开始扫描 preloader（窗口 ${WAIT_SECONDS}s）"

if [ -n "$REBOOT_HOST" ]; then
	log "重启 $REBOOT_HOST 让 preloader 出现"
	sshpass -p "${DEVICE_PASSWORD:-gemini}" ssh -o StrictHostKeyChecking=no \
		-o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=5 \
		"root@$REBOOT_HOST" 'sync; nohup sh -c "sleep 1; reboot" >/dev/null 2>&1 &' \
		|| echo "警告: 无法 ssh 重启，请手动重启设备" >&2
else
	echo "没有 --reboot：现在手动重启设备（${WAIT_SECONDS}s 内）" >&2
fi

waited=0; last=""
while [ $waited -lt $((WAIT_SECONDS + 1800)) ]; do
	sleep 2; waited=$((waited+2))
	grep -qa "Download Succeeded" "$LOG" && { log "刷写成功"; break; }
	if grep -qaE "S_TIMEOUT|STATUS_DOWNLOAD_EXCEPTION|failed" "$LOG"; then
		echo "--- 日志尾部 ---" >&2; tail -20 "$LOG" >&2
		die "刷写失败：设备多半停在 DA 模式，只能长按电源 10 s 冷启动，再重来"
	fi
	pct=$(grep -ao '[0-9][0-9]*% of image data' "$LOG" 2>/dev/null | tail -1)
	if [ -n "$pct" ] && [ "$pct" != "$last" ]; then last="$pct"; log "进度 $pct"; fi
done
grep -qa "Download Succeeded" "$LOG" || die "超时，见 $LOG"
log "完成后设备会停在刷机模式；用 authorized 0→1（见 README）让它开机"
log "日志: $LOG"
