#!/usr/bin/env bash
# Flash one partition of a Gemini PDA with the Planet SP Flash Tool in console
# mode -- no GUI, no key presses, no Windows.
#
#   ./scripts/81-spft-flash.sh                       # boot <- out-gemini/gemini-boot.img
#   ./scripts/81-spft-flash.sh --reboot 10.15.19.82  # ... and reboot that device first
#   ./scripts/81-spft-flash.sh -p recovery path/to/gemini-boot.img
#   ./scripts/81-spft-flash.sh -n                    # A on 10.15.19.82, then B on 10.15.20.83
#   ./scripts/81-spft-flash.sh --write boot=out-gemini/gemini-boot.img \
#       --write linux=out-gemini/gemini-rootfs-kde.img --reboot 10.15.20.83
#       # 一次会话写多个分区（内核与 rootfs 必须成对刷：中间那次开机模块对不上、
#       # 没有网络，没法再触发第二次刷机）
#
# How it works: SP Flash Tool's console mode ("flash_tool -i config.xml")
# validates the config, loads the DA and the scatter, and then waits up to
# 120 s for the MTK preloader (USB 0e8d:2000).  The preloader enumerates for
# ~2 s on *every* boot, so rebooting the running device (over ssh) is all it
# takes: SPFT grabs it, writes the partition and the device boots normally.
#
# The boot chain partitions (lk, lk2, boot, logo, tee1/2, keystore) are write
# protected by the preloader/DA at runtime, so `dd` to /dev/mmcblk0p22 from the
# running kernel is silently discarded.  Going through the preloader is the
# only way to update `boot`; `recovery` (p1), `para` (p2) and the data
# partitions are writable from Linux as well.
source "$(dirname "$0")/lib.sh"

: "${OUT_DIR:=out-gemini}"
SPFT_HOME="${SPFT_HOME:-$HOME/Applications/spflash-planet-2018}"
SCATTER="${SCATTER:-$PROJECT_ROOT/patches/scatter/MT6797_Android_scatter_x25_x27_LinuxOnly.txt}"
DA="${DA:-$PROJECT_ROOT/MTK_AllInOne_DA.bin}"
CHIP="${CHIP:-MT6797}"
# Do NOT retry by default.  A failed download leaves the device with its
# download agent loaded (USB 0e8d:2001 = DA_HIGHSPEED_VCOM) and SPFT can only
# start a new session from BROM/preloader (0e8d:0003 / 0e8d:2000), so a retry
# without a power cycle always times out - and each killed session makes the
# state harder to recover from.  Retry explicitly with --attempts N, after the
# device has been power-cycled.
ATTEMPTS="${ATTEMPTS:-1}"
# How long to wait without *progress* before giving up.  A 6-9 GiB image takes
# minutes at 35 MB/s, so a fixed short timeout used to kill healthy transfers;
# the loop below resets this timer whenever the percentage advances.
WAIT_SECONDS="${WAIT_SECONDS:-180}"
DEVICES="${DEVICES:-10.15.19.82:10.15.20.83}"

# libusb is only allowed to buffer 16 MiB of usbfs memory by default, and SPFT's
# DA protocol blows through that on a long download: the transfer then dies at a
# random offset with STATUS_DOWNLOAD_EXCEPTION (-1073414141).  Check it early.
USBUFS_MIN="${USBUFS_MIN:-32}"
check_usbfs() {
	local f=/sys/module/usbcore/parameters/usbfs_memory_mb cur
	[ -r "$f" ] || return 0
	cur=$(cat "$f" 2>/dev/null || echo 0)
	if [ "${cur:-0}" -lt "$USBUFS_MIN" ]; then
		warn "usbfs_memory_mb=$cur is too small for a long download; run:"
		warn "  echo 1000 | sudo tee $f     (docs/FLASHING-CN.md \u00a71)"
	fi
}

usage() {
	sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
	exit 1
}

part="boot"
img=""
writes=()
reboot_hosts=()
do_reboot=0
while [ $# -gt 0 ]; do
	case "$1" in
	-p|--partition) part="$2"; shift 2 ;;
	# 一次会话写多个分区（内核 + rootfs 必须成对更新，分两次刷必然出现
	# "新内核配旧模块" 或反之，中间那一次开机是坏的、没有网络，没法再触发
	# 第二次刷机）。可重复：--write boot=a.img --write linux=b.img
	-w|--write) writes+=("$2"); shift 2 ;;
	-s|--scatter)   SCATTER="$2"; shift 2 ;;
	-a|--da)        DA="$2"; shift 2 ;;
	--attempts)     ATTEMPTS="${2:-1}"; shift 2 ;;
	--reboot)       do_reboot=1; shift; [ -n "${1:-}" ] && [ "${1#-}" = "$1" ] && { reboot_hosts+=("$1"); shift; } ;;
	-n|--all)       do_reboot=1; IFS=: read -r -a reboot_hosts <<< "$DEVICES" ;;
	-h|--help)      usage ;;
	-*)             die "unknown option $1" ;;
	*)              img="$1"; shift ;;
	esac
done

[ -n "$img" ] || img="$OUT_DIR/gemini-boot.img"
if [ "${#writes[@]}" -eq 0 ]; then
	writes=("$part=$img")
fi
for w in "${writes[@]}"; do
	[ "${w#*=}" != "$w" ] || die "--write 需要 part=path 形式：$w"
	[ -f "${w#*=}" ] || die "missing image ${w#*=}"
done
[ -x "$SPFT_HOME/flash_tool.sh" ] || die "SP Flash Tool not found in $SPFT_HOME"
[ -f "$SCATTER" ] || die "missing scatter $SCATTER"
[ -f "$DA" ] || die "missing download agent $DA"
img=$(realpath "$img")

flash_one() {
	local host="$1" work logf
	mkdir -p "$OUT_DIR/spft-flash"
	# Absolute: the tool is started from $SPFT_HOME, so relative paths break.
	work="$(realpath "$OUT_DIR/spft-flash")/$(date +%Y%m%d-%H%M%S)-${host:-local}"
	mkdir -p "$work"
	logf="$work/flash.log"

	local spec="$work/writes.txt" names=() w
	: > "$spec"
	# SPFT only accepts a *relative* file_name (an absolute path silently ends up
	# as Enable(0) with an empty path), so the images are copied next to the scatter.
	for w in "${writes[@]}"; do
		printf '%s\t%s\n' "${w%%=*}" "$(basename "${w#*=}")" >> "$spec"
		# 大文件（rootfs 镜像，6 GiB）用硬链接：拷一份就多 6 GiB，历史上堆到过 610 G。
		# 安全前提：scripts/72-pack-rootfs.sh 打镜像是先 `rm -f` 再 mke2fs（inode 会变），
		# 所以旧链接永远指向当年刷进去的那份内容。小文件（boot/Image）是原地 `cat >`
		# 覆盖，硬链接会被一起改，所以只对小文件用拷贝。
		if [ "$(stat -c %s "${w#*=}" 2>/dev/null || echo 0)" -gt 67108864 ] \
		   && ln -f "${w#*=}" "$work/$(basename "${w#*=}")" 2>/dev/null; then
			:
		else
			cp -f "${w#*=}" "$work/$(basename "${w#*=}")"
		fi
		names+=("${w%%=*}")
	done
	log "preparing a scatter for: ${names[*]} in $work"
	python3 - "$SCATTER" "$work" "$spec" "$DA" "$CHIP" <<'PY'
import re, sys
src, outdir, specf, da, chip = sys.argv[1:6]
parts = {}
for line in open(specf, encoding='utf-8'):
    if line.strip():
        name, img = line.rstrip('\n').split('\t', 1)
        parts[name] = img
text = open(src, encoding='utf-8', errors='replace').read()
blocks = re.split(r'(?m)^(?=- partition_index:)', text)
if len(blocks) < 2:
    sys.exit(f"{src}: no partition blocks found")
found = set()
out = [blocks[0]]
for blk in blocks[1:]:
    m = re.search(r'^\s*partition_name:\s*(\S+)', blk, re.M)
    name = m.group(1) if m else ''
    blk = re.sub(r'(?m)^(\s*is_download:\s*).*$', r'\1false', blk)
    if name in parts:
        found.add(name)
        blk = re.sub(r'(?m)^(\s*is_download:\s*).*$', r'\1true', blk)
        blk = re.sub(r'(?m)^(\s*file_name:\s*).*$',
                     r'\1' + parts[name], blk)
    elif name:
        blk = re.sub(r'(?m)^(\s*file_name:\s*).*$', r'\1NONE', blk)
    out.append(blk)
missing = sorted(set(parts) - found)
if missing:
    sys.exit(f"partition(s) {missing} not found in {src}")
scatter_out = f"{outdir}/{'-'.join(sorted(parts))}-only-scatter.txt"
with open(scatter_out, 'w', encoding='utf-8') as f:
    f.write(''.join(out))
with open(f"{outdir}/flash.xml", 'w', encoding='utf-8') as f:
    f.write(f"""<?xml version="1.0" encoding="UTF-8"?>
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
PY

	local attempt rc=1
	for attempt in $(seq 1 "$ATTEMPTS"); do
		: > "$logf"
		log "attempt $attempt: starting SP Flash Tool, waiting for the preloader"
		(
			cd "$SPFT_HOME" || exit 1
			setsid env DISPLAY="${DISPLAY:-:1}" HOME="$HOME" \
				"$SPFT_HOME/flash_tool.sh" -i "$work/flash.xml" \
				> "$logf" 2>&1 < /dev/null &
		)
		# Wait until the tool is actually scanning for the preloader; rebooting
		# earlier makes it miss the ~2 s window.
		local w=0
		while [ "$w" -lt 30 ] && ! grep -qa "Search usb" "$logf"; do
			sleep 1
			w=$((w + 1))
		done
		if grep -qa "Search usb" "$logf"; then
			log "SPFT 已开始扫描 preloader（窗口约 ${WAIT_SECONDS}s）"
		fi
		if [ -n "$host" ]; then
			log "rebooting $host so its preloader shows up"
			# UserKnownHostsFile=/dev/null is not optional: every fresh rootfs
			# image gets new sshd host keys, and a stale entry in ~/.ssh/known_hosts
			# makes ssh refuse password auth ("Offending ED25519 key"), so the
			# reboot silently fails and SPFT sits out its 120 s scan doing nothing.
			# StrictHostKeyChecking=no alone does NOT bypass a conflicting key.
			if sshpass -p "${DEVICE_PASSWORD:-gemini}" ssh -o StrictHostKeyChecking=no \
				-o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
				-o ConnectTimeout=5 "root@$host" \
				'sync; nohup sh -c "sleep 1; reboot" >/dev/null 2>&1 &' \
				>>"$work/reboot.log" 2>&1; then
				log "reboot command accepted by $host"
			else
				warn "could not reboot $host (reboot it by hand now)"
			fi
		else
			warn "no --reboot given: reboot the device now (${WAIT_SECONDS}s)"
		fi
		# wait for the transfer: reset the stall timer whenever the percentage
		# advances, so a long but healthy download is never killed
		local waited=0 stall=0 last_pct=""
		while :; do
			sleep 2
			waited=$((waited + 2))
			pct=$(grep -ao '[0-9][0-9]*% of image data' "$logf" 2>/dev/null | tail -1 | tr -dc '0-9')
			if [ -n "$pct" ] && [ "$pct" != "$last_pct" ]; then
				last_pct=$pct
				stall=0
				# 每 5% 报一次进度。没有这行输出的时候，用户会以为刷机卡死
				# 而把数据线拔掉（2026-11-05 真机就这么废了一次传输）。
				if [ $((pct % 5)) -eq 0 ] || [ "$pct" -ge 100 ]; then
					detail=$(grep -a '% of image data' "$logf" | tail -1 | sed -n 's/.*(\(.*\))/\1/p')
					log "下载中 ${pct}%  ${detail}  已用 ${waited}s"
				fi
			else
				stall=$((stall + 2))
				# 卡在同一个百分比超过 30 s 也给个提示，别让人干等
				if [ $((stall % 30)) -eq 0 ] && [ -n "$last_pct" ]; then
					log "仍停在 ${last_pct}% 已 $((stall))s 无变化（等待中）"
				fi
			fi
			if grep -qa "Download Succeeded" "$logf"; then
				rc=0
				break
			fi
			if grep -qaE "ERROR|Download Failed|failed to|BROM exception" "$logf"; then
				warn "SPFT reported an error (see $logf)"
				break
			fi
			if [ "$stall" -ge "$WAIT_SECONDS" ]; then
				warn "no progress for ${WAIT_SECONDS}s (see $logf)"
				break
			fi
			if [ "$waited" -ge 7200 ]; then
				warn "gave up after 2 h"
				break
			fi
		done
		pkill -x flash_tool 2>/dev/null || true
		if [ "$rc" -eq 0 ]; then
			log "flashed '${names[*]}' OK in ${waited}s ($host)"
			break
		fi
	done
	if [ "$rc" -ne 0 ]; then
		warn "flash failed; log: $logf"
		tail -20 "$logf" >&2 || true
		warn "设备此时停在下载代理(DA)模式（USB 0e8d:2001），SPFT/ mtkclient 都无法"
		warn "重新握手。必须冷启动（长按电源 10 秒再开机）后重新刷，重跑本脚本即可。"
		warn "不要再启动第二个 SPFT，也不要 pkill 正在跑的 flash_tool。"
		return 1
	fi
	return 0
}

check_usbfs

rc=0
if [ "${#reboot_hosts[@]}" -eq 0 ]; then
	flash_one "" || rc=1
else
	for h in "${reboot_hosts[@]}"; do
		flash_one "$h" || rc=1
	done
fi

# 闪存临时目录（每个里面都有一份镜像）只留最近 IMAGE_KEEP 份
prune_dirs "${IMAGE_KEEP:-2}" "$OUT_DIR/spft-flash"
# 老脚本曾经默认 OUT_DIR=out，那里也可能攒了一堆
[ "$OUT_DIR" != out ] && prune_dirs "${IMAGE_KEEP:-2}" out/spft-flash
exit "$rc"
