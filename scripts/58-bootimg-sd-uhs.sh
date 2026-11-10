#!/usr/bin/env bash
# 58-bootimg-sd-uhs.sh — 出"microSD 走 UHS-I"的 boot 镜像变体（默认镜像仍用 HS50）。
#
# 为什么要有两个 boot 镜像（2026-11-10 实测）：
#   * 设备 B 的卡（EC1S5 59.7 GiB，12/2023）：UHS SDR104 @96 MHz 稳定
#     37-41 MB/s（4 GiB 压测、0 msdc 告警、0 dd 失败），HS50 只有 20.2 MB/s。
#     192 MHz 也能协商上、起手 57 MB/s，但几百 MB 之后掉到 22 MB/s 且刷
#     msdc_track_cmd_data 告警，所以这里把 max-frequency 定 150000000
#     （MSDCPLL_D2 192 MHz ÷ 2 = 96 MHz 实际时钟）。
#   * 设备 A 的卡（SDU1 58.2 GiB）：UHS 起手 57 MB/s，之后掉到 11 MB/s；
#     96 MHz 更糟（dd 直接超时、75 条 msdc 告警）。A 只能用 HS50。
# 两块板共用同一个 DTS（patches/dts/...），所以 UHS 不做成默认，而是这个脚本
# 在临时副本上改 &mmc1 再打包，产物是 out-gemini/gemini-boot-uhs.img，
# 只给"卡够好"的机器刷：./scripts/81-spft-flash.sh --reboot <ip> out-gemini/gemini-boot-uhs.img
#
# 用法：
#   bash scripts/58-bootimg-sd-uhs.sh            # 产物 out-gemini/gemini-boot-uhs.img
#   SD_UHS_MAX_HZ=200000000 bash scripts/58-bootimg-sd-uhs.sh   # 想试 192 MHz 时
set -euo pipefail
source "$(dirname "$0")/lib.sh"
ensure_dirs

# lib.sh/config.env 的默认 LINUX_DIR 是 sources/linux（上游树，没有我们的板级
# DTS）。直接跑本脚本时补一次：Makefile 那条路径会把 LINUX_DIR/KERNEL_OUT/
# OUT_DIR 通过 GEMINI_KERNEL_ENV 传进来，两个都能用。
# Makefile 的 bootimg-uhs 目标会传 LINUX_DIR/KERNEL_OUT/OUT_DIR；直接跑时用下面这套
# （config.env 的默认值是 sources/linux，那是上游树，板级 DTS 不是我们要的）。
if [ "$(basename "${LINUX_DIR:-}")" != "linux-gemini" ]; then
	LINUX_DIR="sources/linux-gemini"
	KERNEL_OUT="out-gemini/kernel"
	OUT_DIR="${OUT_DIR:-out-gemini}"
	BOOT_DIR="$OUT_DIR/boot"
fi

DTS_SRC="$PROJECT_ROOT/patches/dts/mt6797-gemini-pda-linux-gemini.dts"
DTS_DST="$LINUX_DIR/arch/arm64/boot/dts/mediatek/${KERNEL_DTB_NAME}.dts"
DTB="$KERNEL_OUT/arch/arm64/boot/dts/mediatek/${KERNEL_DTB_NAME}.dtb"
OUT_IMG="$OUT_DIR/gemini-boot-uhs.img"
MAX_HZ="${SD_UHS_MAX_HZ:-150000000}"

[ -f "$DTS_SRC" ] || die "缺少 $DTS_SRC"
[ -f "$BOOT_DIR/Image.gz" ] || die "缺少 $BOOT_DIR/Image.gz（先 make bootimg-gemini）"
[ -f "$BOOT_DIR/initramfs.cpio.gz" ] || die "缺少 $BOOT_DIR/initramfs.cpio.gz"

# 1. 备份树里那份 DTS（构建完要还原，不能把 UHS 留在共享的内核树里）
BACKUP=$(mktemp)
cp -f "$DTS_DST" "$BACKUP"
restore() { cp -f "$BACKUP" "$DTS_DST"; rm -f "$BACKUP"; }
trap restore EXIT

# 2. 在 DTS 里把 &mmc1 换成 UHS 版
python3 - "$DTS_SRC" "$DTS_DST" "$MAX_HZ" <<'PY'
import io, re, sys
src, dst, max_hz = sys.argv[1], sys.argv[2], sys.argv[3]
s = io.open(src, encoding="utf-8").read()
# 用整块正则替换：`&mmc1 {` 到行首的 `};`。不要用 s.index("};") 那种"第一个 };
# 就收尾"的写法——注释里出现 `};` 或紧跟着 `/*` 很容易把半个注释留下来，
# dtc 会报 "syntax error / Unable to parse input tree"（2026-11-10 踩过）。
m = re.search(r"(?ms)^&mmc1 \{.*?^\};", s)
if not m:
    raise SystemExit("找不到 &mmc1 块")
start, end = m.span()
new = f'''&mmc1 {{
	pinctrl-names = "default", "state_uhs";
	pinctrl-0 = <&microsd_mmc1_pins>;
	pinctrl-1 = <&microsd_mmc1_pins_uhs>;
	bus-width = <4>;
	/* 由 scripts/58-bootimg-sd-uhs.sh 生成：UHS-I，max-frequency={max_hz} */
	assigned-clocks = <&topckgen CLK_TOP_MUX_MSDC30_1>;
	assigned-clock-parents = <&topckgen CLK_TOP_MSDCPLL_D2>;
	max-frequency = <{max_hz}>;
	cap-sd-highspeed;
	sd-uhs-sdr12;
	sd-uhs-sdr25;
	sd-uhs-sdr50;
	sd-uhs-sdr104;
	disable-wp;
	broken-cd;
	vmmc-supply = <&mt6351_vmch_reg>;
	vqmmc-supply = <&mt6351_vmc_reg>;
	status = "okay";
}};'''
io.open(dst, "w", encoding="utf-8").write(s[:start] + new + s[end:])
print(f"  UHS DTS: max-frequency={max_hz}")
PY

# 3. 编译 dtb
chmod u+w "$DTS_DST" 2>/dev/null || true
log "编译 UHS 版 dtb（$KERNEL_DTB_NAME）"
make -s -C "$LINUX_DIR" ARCH=arm64 LLVM=1 O="$PROJECT_ROOT/$KERNEL_OUT" \
	"mediatek/${KERNEL_DTB_NAME}.dtb" 2>&1 | grep -viE "warning|^$" || true
[ -f "$DTB" ] || die "dtb 没编出来：$DTB"

# 4. 校验 dtb 里真的有 sd-uhs-sdr104，再把普通 boot 镜像的 dtb 换掉重打包
if ! command -v dtc >/dev/null 2>&1; then
	die "需要 dtc（pacman -S dtc）来校验 dtb"
fi
if ! dtc -I dtb -O dts "$DTB" 2>/dev/null | grep -q "sd-uhs-sdr104"; then
	die "dtb 里没有 sd-uhs-sdr104，UHS 没生效"
fi

STAGE=$(mktemp -d)
cp -f "$BOOT_DIR/Image.gz" "$BOOT_DIR/initramfs.cpio.gz" "$DTB" "$STAGE/"
mv -f "$STAGE/$(basename "$DTB")" "$STAGE/${KERNEL_DTB_NAME}.dtb"
log "打包 $OUT_IMG"
OUT_DIR="$STAGE/out" bash -c '
	mkdir -p "$OUT_DIR/boot"
	cp -f "'"$STAGE"'/Image.gz" "'"$STAGE"'/initramfs.cpio.gz" "'"$STAGE"'/${KERNEL_DTB_NAME}.dtb" "$OUT_DIR/boot/"
	OUT_DIR="$OUT_DIR" BOOT_DIR="$OUT_DIR/boot" bash "'"$PROJECT_ROOT"'/scripts/50-bootimg.sh" >/dev/null
'
cp -f "$STAGE/out/gemini-boot.img" "$OUT_IMG"
rm -rf "$STAGE"
chown "${SUDO_UID:-$(id -u)}:${SUDO_GID:-$(id -g)}" "$OUT_IMG" 2>/dev/null || true
log "UHS boot 镜像：$OUT_IMG（$(stat -c %s "$OUT_IMG") 字节，max-frequency=$MAX_HZ）"
log "刷它：./scripts/81-spft-flash.sh --reboot <设备IP> $OUT_IMG"
log "回滚：刷普通的 $OUT_DIR/gemini-boot.img（HS50，两块板都稳）"
