#!/usr/bin/env bash
# Build the Gemini LK from the **Android 8** LK code line (this is the line the
# device's vendor bootloader actually came from, and the only one that has been
# proven to boot Linux when self-compiled).
#
#   ./scripts/91-build-gemini-lk-a8.sh            # build the current probe tree
#   ./scripts/91-build-gemini-lk-a8.sh --exp37    # build the known-bootable variant
#   ./scripts/91-build-gemini-lk-a8.sh --flash    # build, then write the lk partition
#
# Why this script exists (see docs/LK-A8-PORT-CN.md for the whole story):
#   * scripts/90-build-gemini-lk.sh builds dguidipc/gemini-lk (Android 7 dump,
#     mblock v1).  Those images never booted: the preloader on this hardware is
#     an Android 8 BSP with mblock v2 and a 64-bit dram_rank_size[] BOOT_ARGUMENT.
#   * dguidipc/gemini-lk-android8 carries the same board under the Android 8 name
#     **k97v1_64_bsp**; the vendor image even contains the string K97V1_64_BSP.
#     Built from that target it *does* boot (prebuilt/lk-a8/BOOT-WORKING-lk.img).
#
# Two things make the standalone tree buildable, both handled here:
#   * lk/dev/logo/ is 609 MB of vendor BMPs (never used) -> sparse checkout, and
#     patches/lk-a8/0001 replaces its rules.mk with a stub;
#   * scripts/dct/DrvGen.py is Python 2 and reads a dws file from a hardcoded
#     Android source-tree path -> patches/lk-a8/0001 points it at
#     target/$(TARGET)/dct/dct/codegen.dws and we run it in python:2.7-slim.
#
# The artefact is build-k97v1_64_bsp/lk.img (MTK header 0x88168858 + payload);
# the tree never emits lk.bin.  It must fit the 512 KiB `lk` partition.
#
# Flashing writes the bootloader.  Back up first and keep the rollback image:
#   ssh root@<ip> 'dd if=/dev/mmcblk0p20 bs=64k' > lk-p20.orig
#   ./scripts/81-spft-flash.sh -p lk lk-p20.orig            # rollback
source "$(dirname "$0")/lib.sh"

LK_REPO="${LK_REPO:-https://github.com/dguidipc/gemini-lk-android8}"
LK_REF="${LK_REF:-master}"
LK_DIR="${LK_DIR:-$PROJECT_ROOT/out-gemini/lk-a8-src}"
LK_OUT="${LK_OUT:-}"
TARGET_NAME="${TARGET_NAME:-k97v1_64_bsp}"
TOOLCHAIN_PREFIX="${TOOLCHAIN_PREFIX:-arm-none-eabi-}"
PART_SIZE=524288
PATCH_DIR="$PROJECT_ROOT/patches/lk-a8"
DO_FLASH=0
EXP37=0
REBOOT_HOST=""

for arg in "$@"; do
	case "$arg" in
	--flash) DO_FLASH=1 ;;
	--exp37) EXP37=1 ;;
	-h|--help) sed -n '2,32p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
	-*) die "unknown option $arg" ;;
	*) REBOOT_HOST="$arg" ;;
	esac
done

[ -n "$LK_OUT" ] || {
	if [ "$EXP37" = 1 ]; then LK_OUT="$PROJECT_ROOT/out-gemini/lk-a8-exp37.img"
	else LK_OUT="$PROJECT_ROOT/out-gemini/lk-a8.img"; fi
}

command -v "${TOOLCHAIN_PREFIX}gcc" >/dev/null ||
	die "${TOOLCHAIN_PREFIX}gcc not found (pacman -S arm-none-eabi-gcc arm-none-eabi-binutils)"
command -v docker >/dev/null || die "docker is needed to run the Python 2 DrvGen"

log "fetching $LK_REPO ($LK_REF) into $LK_DIR"
if [ -d "$LK_DIR/.git" ]; then
	git -C "$LK_DIR" fetch -q --filter=blob:none --depth=1 origin "$LK_REF" ||
		die "could not fetch $LK_REF"
	git -C "$LK_DIR" checkout -q -f FETCH_HEAD || die "could not check out $LK_REF"
	git -C "$LK_DIR" clean -qfd lk || die "could not clean $LK_DIR/lk"
else
	mkdir -p "$(dirname "$LK_DIR")"
	git clone -q --filter=blob:none --no-checkout --depth=1 --branch "$LK_REF" \
		"$LK_REPO" "$LK_DIR" || die "clone failed"
	# 609 MB of vendor boot logos we never use
	git -C "$LK_DIR" sparse-checkout init --no-cone
	git -C "$LK_DIR" sparse-checkout set '/*' '!/lk/dev/logo'
	git -C "$LK_DIR" checkout -q || die "checkout failed"
fi

log "applying patches from $PATCH_DIR"
for p in "$PATCH_DIR"/*.patch; do
	[ -f "$p" ] || continue
	name=$(basename "$p")
	if patch -d "$LK_DIR" -p1 -N --forward --batch -s --dry-run -i "$p" 2>/dev/null; then
		patch -d "$LK_DIR" -p1 -N --forward --batch -s -i "$p" || die "$name failed to apply"
		log "  $name"
	elif patch -d "$LK_DIR" -p1 -R --dry-run -s -i "$p" 2>/dev/null; then
		log "  $name (already applied)"
	else
		die "$name does not apply to $LK_REF - upstream changed?"
	fi
done

# DrvGen.py needs Python 2; give the tree a wrapper that mounts *this* checkout
# (the patch only rewrites the dws path, not the container path).
cat > "$LK_DIR/lk/scripts/dct/py2.sh" <<EOF
#!/bin/sh
exec docker run --rm -u "\$(id -u):\$(id -g)" -w "\$PWD" \\
	-v "$LK_DIR:$LK_DIR" python:2.7-slim python "\$@"
EOF
chmod +x "$LK_DIR/lk/scripts/dct/py2.sh"

if [ "$EXP37" = 1 ]; then
	# The known-bootable variant: keep the LK display code out of the way (the
	# Linux kernel brings the panel up itself) and drop the probe hang marker.
	# This reproduces prebuilt/lk-a8/BOOT-WORKING-lk.img (md5 3d65bd624491...).
	log "--exp37: disabling LK display init (kernel does it) + probe markers"
	python3 - "$LK_DIR" <<'PY' || die "--exp37 rewrite failed (upstream layout changed?)"
import re, sys
root = sys.argv[1]
p = root + '/lk/platform/mt6797/platform.c'
s = open(p).read()

# 1) wrap the display init block in #if 0 (it is what kills the boot today)
start = s.index('\tgemini_beep(1);\t\t/* EXP-38 #30a')
end = s.index('#endif\n', s.index('gemini_hang_long();', start)) + len('#endif\n')
block = '#if 0\t/* --exp37: LK 显示初始化会让启动卡死；内核自己初始化面板 */\n' + s[start:end] + '#endif\n'
s = s[:start] + block + s[end:]

# 2) and the fbcon init next to it
s = s.replace('\t/* EXP-39: 恢复 fbcon 初始化（sw_env 的 video_printf 依赖它） */\n\tdrv_video_init();',
              '#if 0\t/* --exp37 */\n\tdrv_video_init();\n#endif', 1)

# 3) boot_linux_fdt(): skip target_atag_videolfb (needs the display globals)
mt = root + '/lk/app/mt_boot/mt_boot.c'
t = open(mt).read()
if 'target_atag_videolfb' in t:
    t = t.replace('\tgemini_beep(1);\t\t/* EXP-37 #20d2', '\t/* --exp37: videolfb 需要显示初始化 */\n#if 0\n\ttarget_atag_videolfb', 1)
    # close the #if 0 right after that call's statement
    i = t.index('#if 0\n\ttarget_atag_videolfb')
    j = t.index('\n', t.index('target_atag_videolfb(', i)) + 1
    # also drop the now-dangling marker comment line that followed
    t = t[:j] + '#endif\n' + t[j:]
open(mt, 'w').write(t)
open(p, 'w').write(s)
print('exp37 rewrite ok')
PY
fi

log "building with ${TOOLCHAIN_PREFIX}gcc"
make -C "$LK_DIR/lk" "$TARGET_NAME" -j"$(nproc)" \
	TOOLCHAIN_PREFIX="$TOOLCHAIN_PREFIX" \
	python="$LK_DIR/lk/scripts/dct/py2.sh" >"$LK_DIR/build.log" 2>&1 ||
	{ tail -30 "$LK_DIR/build.log"; die "LK build failed (full log: $LK_DIR/build.log)"; }

built="$LK_DIR/lk/build-$TARGET_NAME/lk.img"
[ -f "$built" ] || die "no lk.img produced (this tree emits lk.img, not lk.bin)"
size=$(stat -c %s "$built")
[ "$size" -le "$PART_SIZE" ] || die "lk.img is $size bytes, the lk partition is $PART_SIZE"
install -Dm644 "$built" "$LK_OUT"
log "wrote $LK_OUT ($size bytes, $((PART_SIZE - size)) bytes free in the lk partition)"
log "header: $(head -c 16 "$LK_OUT" | xxd -p)  (expect 88168858 <dsize little endian> 6c6b) "

if [ "$DO_FLASH" = 1 ]; then
	./scripts/81-spft-flash.sh -p lk "$LK_OUT" --reboot ${REBOOT_HOST:-}
else
	echo
	echo "not flashed.  To flash (writes the bootloader - recoverable, see the header):"
	echo "  ./scripts/81-spft-flash.sh -p lk $LK_OUT --reboot ${REBOOT_HOST:-<device-ip>}"
fi
