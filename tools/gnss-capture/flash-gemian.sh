#!/usr/bin/env bash
# Flash stock Gemian (boot + linux) to one Gemini in a *single* SP Flash Tool
# session, so the device only has to reboot once and never sits in a state that
# can only boot the wrong kernel for the wrong rootfs.
#
#   tools/gnss-capture/flash-gemian.sh --reboot 10.15.20.83
#
# The two images are the official Gemian ones (support.planetcom.co.uk
# LinuxFirmware8/debian.zip) with two local changes:
#   * boot cmdline gets `root=/dev/mmcblk0p29 rootfstype=ext4 rootwait rw`,
#     because the stock image only says `root=/dev/ram` and would drop to an
#     initramfs shell;
#   * the rootfs has root's authorized_keys, a root password, connman Wi-Fi
#     profiles, and the capture tools in /root (see README-CN.md).
source "$(dirname "$0")/../../scripts/lib.sh"

: "${OUT_DIR:=out-gemini}"
: "${SUDO_PASS_FILE:=$HOME/.pi/agent/.secrets/sudo-pass}"
SPFT_HOME="${SPFT_HOME:-$HOME/Applications/spflash-planet-2018}"
SCATTER="${SCATTER:-$PROJECT_ROOT/patches/scatter/MT6797_Android_scatter_x25_x27_LinuxOnly.txt}"
DA="${DA:-$PROJECT_ROOT/MTK_AllInOne_DA.bin}"
CHIP="${CHIP:-MT6797}"
BOOT_IMG="${BOOT_IMG:-$HOME/debian-inspect/debian_boot_gnss.img}"
ROOT_IMG="${ROOT_IMG:-$HOME/debian-inspect/linux-gnss.img}"
WAIT_SECONDS="${WAIT_SECONDS:-300}"

reboot_host=""
expect_serial="${EXPECT_SERIAL:-}"
expect_port="${EXPECT_PORT:-}"
while [ $# -gt 0 ]; do
	case "$1" in
	--reboot) reboot_host="$2"; shift 2 ;;
	# Refuse to write to a board whose eMMC serial is not the one we mean.  Both
	# Geminis report the same preloader id (0e8d:2000) and the same gadget MAC,
	# so mistaking A for B is a real risk: on 2026-11-06 a manual cold boot of B
	# was raced by A and the "wrong" board got the image.
	# A = 0x22da8f3a, B = 0x5b3ff93b; read it with
	#   ssh root@<ip> cat /sys/block/mmcblk0/device/serial
	# 冷启动时 preloader 落在哪个 USB 口才是可靠的区分手段（序列号阶段读不到）
	--expect-port) expect_port="$2"; shift 2 ;;
	--expect-serial) expect_serial="$2"; shift 2 ;;
	*) die "unknown option $1" ;;
	esac
done

[ -f "$BOOT_IMG" ] || die "missing $BOOT_IMG"
[ -f "$ROOT_IMG" ] || die "missing $ROOT_IMG"
[ -f "$SCATTER" ] || die "missing $SCATTER"
[ -f "$DA" ] || die "missing $DA"
[ -x "$SPFT_HOME/flash_tool.sh" ] || die "SP Flash Tool not found in $SPFT_HOME"

work="$HOME/debian-inspect/spft-gemian"
rm -rf "$work"
mkdir -p "$work"
cp -f "$BOOT_IMG" "$work/boot.img"
cp -f "$ROOT_IMG" "$work/root.img"
logf="$work/flash.log"

python3 - "$SCATTER" "$work" "$DA" "$CHIP" <<'PY'
import re, sys
src, outdir, da, chip = sys.argv[1:5]
want = {'boot': 'boot.img', 'linux': 'root.img'}
text = open(src, encoding='utf-8', errors='replace').read()
blocks = re.split(r'(?m)^(?=- partition_index:)', text)
out = [blocks[0]]
for blk in blocks[1:]:
    m = re.search(r'^\s*partition_name:\s*(\S+)', blk, re.M)
    name = m.group(1) if m else ''
    blk = re.sub(r'(?m)^(\s*is_download:\s*).*$', r'\1false', blk)
    blk = re.sub(r'(?m)^(\s*file_name:\s*).*$', r'\1NONE', blk)
    if name in want:
        blk = re.sub(r'(?m)^(\s*is_download:\s*).*$', r'\1true', blk)
        blk = re.sub(r'(?m)^(\s*file_name:\s*).*$', r'\1' + want[name], blk)
    out.append(blk)
scatter_out = f"{outdir}/gemian-scatter.txt"
open(scatter_out, 'w', encoding='utf-8').write(''.join(out))
open(f"{outdir}/flash.xml", 'w', encoding='utf-8').write(f"""<?xml version="1.0" encoding="UTF-8"?>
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
print("scatter + flash.xml written")
PY

cur=$(cat /sys/module/usbcore/parameters/usbfs_memory_mb 2>/dev/null || echo 0)
if [ "${cur:-0}" -lt 32 ]; then
	warn "usbfs_memory_mb=$cur too small; run: echo 1000 | sudo tee /sys/module/usbcore/parameters/usbfs_memory_mb"
fi

# --- identity guards -------------------------------------------------------
# Two attached Geminis are indistinguishable by Preloader/gadget id, so a manual
# power cycle can be caught by the wrong board.
gems=$(lsusb 2>/dev/null | grep -cE '0525:a4a2|0fce:7169' || true)
if [ "${gems:-0}" -gt 1 ]; then
	warn "检测到 $gems 台 Gemini 同时在线：Preloader/VID:PID 完全相同，刷机可能落到另一台"
	warn "建议只插目标设备，或用 --expect-serial 指定 eMMC 序列号"
fi
if [ -n "$expect_serial" ]; then
	if [ -z "$reboot_host" ]; then
		warn "--expect-serial 需要配合 --reboot <ip> 才能提前校验（手动冷启动时读不到序列号）"
	else
		got=$(sshpass -p "${DEVICE_PASSWORD:-gemini}" ssh -o StrictHostKeyChecking=no \
			-o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 "root@$reboot_host" \
			'cat /sys/block/mmcblk0/device/serial' 2>/dev/null | tr -d '\r')
		if [ "$got" != "$expect_serial" ]; then
			die "$reboot_host 的 eMMC 序列号是 '${got:-读不到}'，期望 '$expect_serial'：拒绝刷机"
		fi
		log "目标确认：$reboot_host eMMC 序列号 $got"
	fi
fi

# --- preloader port guard -------------------------------------------------
# 两台板子的 preloader VID/PID、序列号字符串完全相同，而 preloader 阶段读不到
# eMMC 序列号 —— 冷启动时唯一可靠的区分手段是 USB 口。调用方点名 B 所在的口。
if [ -n "$expect_port" ]; then
	found=""
	for d in /sys/bus/usb/devices/*; do
		[ -f "$d/idVendor" ] || continue
		[ "$(cat "$d/idVendor" 2>/dev/null)" = "0e8d" ] || continue
		# 只看 SPFT 真能抓到的阶段：BROM(0003) / preloader(2000)。
		# 2001 是 DA 模式，SPFT 不会认领它，没必要因此拒绝别的板子。
		case "$(cat "$d/idProduct" 2>/dev/null)" in
		0003|2000) : ;;
		*) continue ;;
		esac
		name="$(basename "$d")"
		found="$found $name"
		if [ "$name" != "$expect_port" ]; then
			die "preloader 出现在 $name，但期望 $expect_port：可能是另一台板子，拒绝刷机"
		fi
	done
	if [ -n "$found" ]; then
		log "preloader 端口确认：$found（期望 $expect_port）"
	else
		log "还没看到 preloader；SPFT 会自己扫，等 $expect_port 那台开机"
	fi
fi

log "starting SP Flash Tool"
(
	cd "$SPFT_HOME" || exit 1
	setsid env DISPLAY="${DISPLAY:-:1}" HOME="$HOME" \
		"$SPFT_HOME/flash_tool.sh" -i "$work/flash.xml" >"$logf" 2>&1 </dev/null &
)
w=0
while [ "$w" -lt 40 ] && ! grep -qa "Search usb" "$logf"; do
	sleep 1
	w=$((w + 1))
done
grep -qa "Search usb" "$logf" || warn "SPFT never printed 'Search usb'; continuing anyway"

if [ -n "$reboot_host" ]; then
	log "rebooting $reboot_host"
	sshpass -p "${DEVICE_PASSWORD:-gemini}" ssh -o StrictHostKeyChecking=no \
		-o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=5 \
		"root@$reboot_host" \
		'sync; nohup sh -c "sleep 1; reboot" >/dev/null 2>&1 &' ||
		warn "could not reboot $reboot_host"
fi

# Progress: SPFT writes "N% of image data has been sent (X.XXG of Y.YY G)" into
# its own log.  Print a progress bar on every change (not only every 10 %), with
# the transferred amount, the rate and an ETA, and announce partition switches.
waited=0 stall=0 last_pct="" last_part="" rc=1 t_start=$SECONDS
while :; do
	sleep 2
	waited=$((waited + 2))
	# NOTE: every assignment from a pipeline needs "|| true": this script runs
	# with `set -e`, and a not-yet-matching grep would otherwise kill the whole
	# progress loop silently (that is exactly what happened on the first run --
	# the flash succeeded but no progress line was ever printed).
	line=$(grep -ao '[0-9][0-9]*% of image data has been sent ([0-9.]*[GM] of [0-9.]*[GM])' "$logf" 2>/dev/null | tail -1 || true)
	pct=$(printf '%s' "$line" | sed -n 's/^\([0-9][0-9]*\)%.*/\1/p' || true)
	part=$(grep -ao 'WRITE TO PARTITION \[ *[a-zA-Z0-9_]* *\]' "$logf" 2>/dev/null | tail -1 | sed 's/.*\[ *//; s/ *\]//' || true)
	if [ -n "$part" ] && [ "$part" != "$last_part" ]; then
		last_part="$part"
		log "写入分区: $part"
	fi
	if [ -n "$pct" ] && [ "$pct" != "$last_pct" ]; then
		last_pct="$pct"
		stall=0
		filled=$((pct / 5))
		bar=$(printf '%*s' "$filled" '' | tr ' ' '#')$(printf '%*s' $((20 - filled)) '' | tr ' ' '.')
		el=$((SECONDS - t_start))
		[ "$el" -gt 0 ] || el=1
		# rate in percent/second is usually <1, so do the arithmetic in seconds
		# of remaining work instead: (100-pct)/pct * elapsed.
		if [ "$pct" -gt 0 ]; then eta=$(((100 - pct) * el / pct)); else eta=0; fi
		log "[$bar] ${pct}%  ${line#*has been sent }  已用 ${waited}s  约剩 ${eta}s"
	else
		stall=$((stall + 2))
	fi
	if grep -qa "Download Succeeded" "$logf"; then
		rc=0
		break
	fi
	if grep -qaE "ERROR|Download Failed|BROM exception" "$logf"; then
		warn "SPFT reported an error"
		break
	fi
	if [ "$stall" -ge "$WAIT_SECONDS" ]; then
		warn "no progress for ${WAIT_SECONDS}s"
		break
	fi
done
pkill -x flash_tool 2>/dev/null || true

if [ "$rc" -eq 0 ]; then
	log "flashed boot + linux OK in ${waited}s"
	# A finished download leaves the device in DA mode; toggling USB
	# authorization is the software equivalent of unplugging it.
	for d in /sys/bus/usb/devices/*; do
		[ -f "$d/idVendor" ] || continue
		[ "$(cat "$d/idVendor")" = "0e8d" ] || continue
		# 只动我们自己刷的那台：另一台如果正好也卡在 DA 模式，别去碰它的端口
		if [ -n "$expect_port" ] && [ "$(basename "$d")" != "$expect_port" ]; then
			continue
		fi
		log "re-enumerating $(basename "$d") to leave DA mode"
		{ cat "$SUDO_PASS_FILE"; echo 0; } | sudo -S -p '' tee "$d/authorized" >/dev/null 2>&1
		sleep 2
		{ cat "$SUDO_PASS_FILE"; echo 1; } | sudo -S -p '' tee "$d/authorized" >/dev/null 2>&1
	done
	exit 0
fi

warn "flash failed; log: $logf"
tail -20 "$logf" >&2 || true
warn "device is probably in DA mode (0e8d:2001): cold-boot it (hold power 10 s) and rerun"
exit 1
