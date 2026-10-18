#!/usr/bin/env bash
# Inspect a Gemini MTK scatter file and suggest where the images can be
# flashed.  Usage: scripts/75-plan-internal.sh /path/to/scatter.txt
ORIG_PWD="$PWD"
SCATTER_ARG="${1:-}"
source "$(dirname "$0")/lib.sh"

[ -n "$SCATTER_ARG" ] || die "usage: $0 /path/to/MT6797_Android_scatter.txt"
case "$SCATTER_ARG" in
	/*) SCATTER="$SCATTER_ARG" ;;
	*)  SCATTER="$ORIG_PWD/$SCATTER_ARG" ;;
esac
[ -f "$SCATTER" ] || die "no such file: $SCATTER"

BOOT="$(dirname "$SCATTER")/gemini-boot.img"
[ -f "$BOOT" ] || BOOT="$OUT_DIR/gemini-boot.img"
ROOT="$(dirname "$SCATTER")/gemini-rootfs.img"
[ -f "$ROOT" ] || ROOT="$OUT_DIR/gemini-rootfs.img"
boot_size=$(stat -c %s "$BOOT" 2>/dev/null || echo 0)
root_size=$(stat -c %s "$ROOT" 2>/dev/null || echo 0)

python3 - "$SCATTER" "$boot_size" "$root_size" <<'PY'
import re
import sys

path, boot_size, root_size = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
txt = open(path, errors="ignore").read()

parts = []
for blk in re.split(r"-\s*partition_index", txt):
    n = re.search(r"partition_name:\s*(\S+)", blk)
    s = re.search(r"partition_size:\s*(0x[0-9a-fA-F]+)", blk)
    a = re.search(r"physical_start_addr:\s*(0x[0-9a-fA-F]+)", blk)
    if n and s:
        size = int(s.group(1), 16)
        addr = int(a.group(1), 16) if a else 0
        parts.append((n.group(1), addr, size))

print(f"scatter: {path}\n")
print(f"{'partition':22s} {'start':>14s} {'size':>14s} {'GiB':>8s}")
print("-" * 64)
for name, addr, size in parts:
    print(f"{name:22s} {addr:#14x} {size:#14x} {size/1024**3:8.2f}")

by_name = {p[0]: p for p in parts}

def check(name, need):
    if name not in by_name:
        return None
    size = by_name[name][2]
    ok = need <= size
    print(f"  {name:12s} {size/1024**3:8.2f} GiB  {'OK' if ok else 'TOO SMALL'}"
          f"  (need {need/1024**3:.2f} GiB)")
    return ok

print("\nimage sizes:")
print(f"  gemini-boot.img   {boot_size} bytes ({boot_size/1024**2:.2f} MiB)")
print(f"  gemini-rootfs.img {root_size} bytes ({root_size/1024**3:.2f} GiB)")
print("\nfit checks:")
if boot_size:
    for name in ("recovery", "boot"):
        if name in by_name:
            check(name, boot_size)
if root_size:
    for name in ("linux", "userdata", "system"):
        if name in by_name:
            check(name, root_size)

print("\n建议:")
if boot_size and "recovery" in by_name and by_name["recovery"][2] >= boot_size:
    print("  * gemini-boot.img -> recovery  (按住 ESC 启动)")
elif boot_size:
    print("  ! recovery 分区放不下 boot.img（>16 MiB？）")

for name in ("linux", "userdata", "system"):
    if root_size and name in by_name and by_name[name][2] >= root_size:
        note = {
            "linux": "推荐：不影响 Android",
            "userdata": "会清空 Android 数据，Android 之后无法启动",
            "system": "会破坏 Android 系统",
        }[name]
        print(f"  * gemini-rootfs.img -> {name}  ({note})")
        break
else:
    if root_size:
        print("  ! 没有 >= rootfs 的分区：")
        print("    - 用 make ROOTFS_SIZE_MB=... rootfs 生成更小的镜像，或")
        print("    - 用 Planet Partition Tool / 官方 Linux 固件重新分区")
PY
