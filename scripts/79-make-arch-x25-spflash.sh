#!/usr/bin/env bash
# Build an x25/x27 LinuxOnly SP Flash ZIP for the Arch Linux ARM image.
# Writes p22 boot, p29 linux and p32 userdata (NixOS-style host-key reference).
source "$(dirname "$0")/lib.sh"
ensure_dirs

BOOT="$OUT_DIR/gemini-boot.img"
ROOTFS="$OUT_DIR/gemini-rootfs.img"
SMALL="$OUT_DIR/gemini-rootfs-3g.img"
P32="$OUT_DIR/gemini-archlinux-p32-hostkey.img"
P32ROOT="$OUT_DIR/p32root"
SCATTER="$PROJECT_ROOT/patches/scatter/MT6797_Android_scatter_x25_x27_LinuxOnly.txt"
PKG="$OUT_DIR/archlinux-x25-spflash-package"
# 按桌面口味给 zip 加后缀，免得 nextkde/niri/... 互相覆盖（kde/无桌面沿用原名）
case "${DESKTOP:-none}" in
nextkde | niri | hyprland | xfce) ZIP_SUFFIX="-$DESKTOP" ;;
*) ZIP_SUFFIX="" ;;
esac
ZIP="$PROJECT_ROOT/$OUT_DIR/gemini-archlinux-x25-wifi-spflash$ZIP_SUFFIX.zip"

[ -f "$BOOT" ]   || die "missing $BOOT (run 'make bootimg')"
[ -f "$ROOTFS" ] || die "missing $ROOTFS (run 'make rootfs')"
[ -f "$SCATTER" ] || die "missing x25 scatter: $SCATTER"

# p29 的尺寸：默认**沿用镜像本身**（6 GiB）。
# 以前写死 3G 想省 zip 体积，但 resize2fs 不能移动已有的数据块，只要镜像里有数据
# 落在 3G 之后就会直接拒绝（2026-11-19 实测：这张 6 GiB 镜像的"最小可缩尺寸"是
# 6096 MiB —— 等于缩不动，因为 ext4 把文件分散到了所有块组）。于是整个 zip
# 一个字节都打不出来。想省体积用 P29_SIZE=5G 之类的显式值，缩不动会明确报错；
# 首启 gemini-firstboot-resize 本来就会把 p29 扩到 57G。
if [ -z "${P29_SIZE:-}" ]; then
	P29_MB=$(( ( $(stat -c %s "$ROOTFS") + 1048575 ) / 1048576 ))
	P29_SIZE="${P29_MB}M"
	P29_SECTORS=$(( P29_MB * 2048 ))
	log "p29 尺寸：沿用镜像本身的 ${P29_SIZE}（P29_SIZE=8G 可覆盖）"
else
	case "$P29_SIZE" in
	*[Gg]) P29_MB=$(( ${P29_SIZE%[Gg]} * 1024 )) ;;
	*[Mm]) P29_MB=${P29_SIZE%[Mm]} ;;
	*) P29_MB=$(( P29_SIZE / 1048576 )) ;;	# 纯字节
	esac
	P29_SECTORS=$(( P29_MB * 2048 ))
	log "preparing $P29_SIZE rootfs image（显式指定）"
fi
# Staging artefacts are removed when the package is done; drop leftovers from
# interrupted runs and the obsolete hand-made "bootfix" package so only the
# canonical zip + package directory ever exist.
rm -f "$SMALL" "$P32"
rm -rf "$P32ROOT"
rm -rf "$PROJECT_ROOT/out/gemini-archlinux-p22-bootfix" \
       "$PROJECT_ROOT/out/gemini-archlinux-p22-bootfix.zip" \
       "$PROJECT_ROOT/out/gemini-archlinux-p22.img"
rm -f "$PROJECT_ROOT/out/"gemini-archlinux-x25-wifi-spflash.zip \
      "$PROJECT_ROOT/out/"gemini-archlinux-x25-wifi-spflash.zip.sha256
cp --sparse=always "$ROOTFS" "$SMALL"
e2fsck -f -y "$SMALL" >/dev/null 2>&1 || true
resize2fs "$SMALL" "$P29_SIZE" >/dev/null ||
	die "缩不到 $P29_SIZE：镜像里有数据块落在该位置之后（resize2fs 不搬数据）。去掉 P29_SIZE 用镜像原大小"
truncate -s "$P29_SIZE" "$SMALL"
e2fsck -f -y "$SMALL" >/dev/null 2>&1 || true

log "creating p32 host-key image (NixOS-style reference; Arch rootfs does not depend on it)"
rm -rf "$P32ROOT"; mkdir -p "$P32ROOT/etc/ssh"
ssh-keygen -q -t ed25519 -N '' -C 'gemini-archlinux-p32-hostkey' \
	-f "$P32ROOT/etc/ssh/ssh_host_ed25519_key"
chmod 600 "$P32ROOT/etc/ssh/ssh_host_ed25519_key"
chmod 644 "$P32ROOT/etc/ssh/ssh_host_ed25519_key.pub"
chmod 755 "$P32ROOT/etc" "$P32ROOT/etc/ssh"
rm -f "$P32"
mke2fs -q -t ext4 -L linux -E root_owner=0:0 -d "$P32ROOT" -F "$P32" 16M
# The staging key is owned by the build user; make the in-image key root:root
# to match the NixOS p32 host-key image.
for f in /etc/ssh/ssh_host_ed25519_key /etc/ssh/ssh_host_ed25519_key.pub; do
	debugfs -w -R "set_inode_field $f uid 0" "$P32" >/dev/null 2>&1 || true
	debugfs -w -R "set_inode_field $f gid 0" "$P32" >/dev/null 2>&1 || true
done
chmod 0644 "$P32"

log "building Arch x25/x27 SP Flash package"
rm -rf "$PKG"; mkdir -p "$PKG"
python3 - "$SCATTER" "$PKG/MT6797_Android_scatter_x25_x27_LinuxOnly_ARCH.txt" <<'PY'
import re, sys
src, dst = sys.argv[1], sys.argv[2]
text = open(src, errors='ignore').read()
parts = re.split(r'(?=-\s*partition_index)', text)
header, blocks = parts[0], parts[1:]

def get(b, n):
    m = re.search(rf'(?m)^\s*{n}:\s*(\S+)\s*$', b)
    return m.group(1) if m else None

def setf(b, n, v):
    b2, count = re.subn(rf'(?m)^(\s*{n}:\s*).*$', rf'\g<1>{v}', b, count=1)
    if count != 1:
        raise SystemExit(f'cannot set {n}')
    return b2

files = {'boot': 'gemini-archlinux-p22.img', 'linux': 'gemini-archlinux-p29-rootfs.img', 'userdata': 'gemini-archlinux-p32-hostkey.img'}
out = [header.rstrip() + '\n']
out.append('#\n')
out.append('# Arch Linux ARM on Gemini x25/x27 LinuxOnly layout.\n')
out.append('# boot (p22), linux (p29) and userdata/p32 are written.\n')
out.append('# Boot: gemini-archlinux-p22.img (linux-gemini + initramfs)\n')
out.append('# Root: gemini-archlinux-p29-rootfs.img (Arch Linux ARM, label GEMINIROOT)\n')
out.append('#\n')
for b in blocks:
    name = get(b, 'partition_name')
    if name in files:
        b = setf(b, 'file_name', files[name])
        b = setf(b, 'is_download', 'true')
    else:
        b = setf(b, 'file_name', 'NONE')
        b = setf(b, 'is_download', 'false')
    out.append(b.strip() + '\n\n')
open(dst, 'w').write(''.join(out))
print(dst)
# Boot-only variant: useful for updating p22 (kernel/initramfs/watchdog fix)
# without rewriting p29/p32.
boot_only = []
for b in blocks:
    name = get(b, 'partition_name')
    if name == 'boot':
        b = setf(b, 'file_name', files['boot'])
        b = setf(b, 'is_download', 'true')
    else:
        b = setf(b, 'file_name', 'NONE')
        b = setf(b, 'is_download', 'false')
    boot_only.append(b.strip() + '\n\n')
boot_dst = dst.replace('.txt', '_BOOT-ONLY.txt')
open(boot_dst, 'w').write(header.rstrip() + '\n#\n# Boot-only: updates p22 only (kernel/initramfs/watchdog).\n#\n' + ''.join(boot_only))
print(boot_dst)
PY
cp "$BOOT" "$PKG/gemini-archlinux-p22.img"
cp --sparse=always "$SMALL" "$PKG/gemini-archlinux-p29-rootfs.img"
cp "$P32" "$PKG/gemini-archlinux-p32-hostkey.img"
cat > "$PKG/README-FLASH-CN.txt" <<'TXT'
===========================================================================
 Gemini PDA x25 / x27 - Arch Linux ARM + WiFi + 键盘
 基于 Gemini_x25_x27_LinuxOnly 分区布局
 Windows + MTK SP Flash Tool 刷机说明
===========================================================================

生成日期: @PACKAGE_DATE@
适用设备: Gemini PDA x25 / x27，LinuxOnly 分区布局
内核:     linux-gemini @KVER@
系统:     Arch Linux ARM (aarch64)
          NetworkManager / wpa_supplicant / MT6797 WiFi
          Gemini 控制台键盘 (gemini-gb / gemini-us)

===========================================================================
 1. 这个包写什么
===========================================================================

写三个分区（与 NixOS 包结构一致）：

  p22 "boot"   <- gemini-archlinux-p22.img
                  16 MiB Android v0 boot image
                  kernel + DTB + initramfs

  p29 "linux"  <- gemini-archlinux-p29-rootfs.img
                  @P29_SIZE@ ext4，文件系统标签 GEMINIROOT
                  完整 Arch Linux ARM rootfs

  p32 "userdata" <- gemini-archlinux-p32-hostkey.img
                  16 MiB ext4，标签 linux
                  NixOS 风格的 SSH host key 参考镜像。
                  Arch rootfs 当前不依赖它；scatter 默认写入它，以保持与
                  NixOS 包相同的三分区结构。如果不想覆盖 p32，把 scatter
                  里 userdata 的 is_download 改成 false。

p22 里的内核 cmdline 使用 CONFIG_CMDLINE_FORCE，沿用 NixOS 已验证的
硬件参数（clk_ignore_unused、regulator_ignore_unused、fbcon=rotate:3、
GEMINI_A72_CI9_M39 等），并把 root 改成 Arch 的标签：

  console=tty0 console=ttyS0,921600n8 earlycon maxcpus=8 nokaslr \
  loglevel=7 log_buf_len=1M clk_ignore_unused fbcon=rotate:3 \
  regulator_ignore_unused ... GEMINI_A72_CI9_M39 \
  root=LABEL=GEMINIROOT rootwait rw

所以 p29 的 ext4 标签必须是 GEMINIROOT（本包已经设好）。

【高危】本包会覆盖：
  - p22 boot 分区
  - p29 linux 分区（LinuxOnly 布局里通常是原 Linux rootfs，约 57.5 GiB）
  - p32 userdata 分区（16 MiB，可用 is_download:false 跳过）

不会碰 preloader、lk、nvram、nvdata、protect1/2、persist、GPT。
刷机前务必备份！

绝对不要：
  - 直接把 Downloads/Gemini_x25_x27_LinuxOnly.txt 原始文件加载进 SPFT
    后配本包镜像刷。那个文件里很多条目 is_download: true。
  - 选择 "Format All + Download"
  - 选择 "Firmware Upgrade"
  - 勾选/刷写 preloader、lk、nvram、nvdata、protect1、protect2、persist
  - 在布局不匹配时强行刷 p29

本包自带已经改好的 scatter：

  MT6797_Android_scatter_x25_x27_LinuxOnly_ARCH.txt

只保留 boot/linux/userdata 三个 is_download: true（userdata 即 p32 可选），
其余全部 NONE/false。

===========================================================================
 2. 包内文件
===========================================================================

  gemini-archlinux-p22.img
      Android v0 boot image，约 9 MiB。
      内核 + Gemini DTB + Arch initramfs。
      sha256 见 SHA256SUMS.txt

  gemini-archlinux-p29-rootfs.img
      @P29_SIZE@ ext4，标签 GEMINIROOT。
      完整 Arch Linux ARM rootfs，包含：
        - NetworkManager / wpa_supplicant / iw
        - MT6797 WiFi 固件和 gemini-wifi.service
        - gemini-gb / gemini-us 控制台 keymap
        - OpenSSH（已启用 root 密码登录）
      sha256 见 SHA256SUMS.txt

  gemini-archlinux-p32-hostkey.img
      16 MiB ext4，标签 linux。NixOS 风格的 host key 参考镜像。
      Arch rootfs 当前不依赖它；scatter 默认写入它，用于保持与 NixOS 包
      相同的三分区结构。如果不想覆盖 p32，把 scatter 里 userdata 的
      is_download 改成 false。

  MT6797_Android_scatter_x25_x27_LinuxOnly_ARCH.txt
      完整三分区 scatter。

  MT6797_Android_scatter_x25_x27_LinuxOnly_ARCH_BOOT-ONLY.txt
      只写 p22 boot。用于只更新内核/initramfs（例如 watchdog 修复），
      不覆盖 p29 rootfs 和 p32。

  x25/x27 LinuxOnly 地址：
        p22 boot     0xB100000,   size 0x1000000
        p29 linux    0x2A000000,  size 0xE617FBE00
        p32 userdata 0xE8D7FBE00, size 0x1000000

  CHECK-LAYOUT.txt
      刷机前核对命令和期望值。

  BUILD-INFO.txt
      内核版本、cmdline、WiFi/键盘/SSH 配置和镜像说明。

  authorized_keys.txt
      项目 SSH 公钥（参考；本 rootfs 默认允许 root 密码登录）。

  SHA256SUMS.txt
      全部文件校验和。

p29 分区约 57.5 GiB，本包 rootfs 只有 @P29_SIZE@。启动后可在线扩展：

  sudo resize2fs /dev/mmcblk0p29

===========================================================================
 3. 刷机前：确认布局
===========================================================================

  p22 start 362496     size 32768      (0xB100000, 16 MiB)
  p29 start 1376256    size 120635359  (0x2A000000, LinuxOnly linux)
  p32 start 122077151  size 32768      (0xE8D7FBE00, userdata, 16 MiB host key)

在已有 Linux / root adb 上：

  adb shell 'for p in 22 29 32; do \
    echo p$p start=$(cat /sys/class/block/mmcblk0p$p/start) \
           size=$(cat /sys/class/block/mmcblk0p$p/size); done'
  adb shell cat /sys/class/block/mmcblk0p29/uevent

必须看到：
  p29 uevent: PARTNAME=linux
  p32 uevent: PARTNAME=userdata
  p22 size == 32768 sectors
  p29 size >= @P29_SECTORS@ sectors (@P29_SIZE@)
  p32 size >= 32768 sectors (16 MiB)

如果 p22/p29 start 不是上面的值，**不要刷**。

===========================================================================
 4. 刷机
===========================================================================

1. 安装 MTK USB VCOM 驱动。
2. 打开 SP Flash Tool，选择：
     MT6797_Android_scatter_x25_x27_LinuxOnly_ARCH.txt
3. 表格中应勾选：
     boot      gemini-archlinux-p22.img
     linux     gemini-archlinux-p29-rootfs.img
     userdata  gemini-archlinux-p32-hostkey.img
   如果不想覆盖 p32，把 userdata 的 is_download 改成 false。
4. 选择 "Download Only"。
5. 点 Download，然后立刻连接完全关机的 Gemini。
6. 等待绿色 "Download OK"，拔线，开机。

首次启动会生成 SSH host key、启动 NetworkManager 和 gemini-wifi。

如果只是修复 watchdog 重启，不需要重刷 rootfs：用
MT6797_Android_scatter_x25_x27_LinuxOnly_ARCH_BOOT-ONLY.txt，只勾选 boot，
把新的 gemini-archlinux-p22.img 写入 p22 即可。

===========================================================================
 5. 登录 / SSH / WiFi / 键盘
===========================================================================

5.1 控制台：
  串口 ttyS0 921600n8，或 p22/内核控制台。
  用户：
    root / gemini
    gemini / gemini
  建议首次登录后修改密码：
    passwd
    passwd gemini

5.2 SSH：
  sshd.service 已启用，且已配置：
    PermitRootLogin yes
    PasswordAuthentication yes
  所以可以直接：
    ssh root@<gemini-ip>
  密码：gemini
  也支持项目公钥（如果 rootfs 中安装了 authorized_keys）。

5.3 WiFi：
  systemctl status gemini-wifi.service
  nmcli device status
  nmcli device wifi list
  nmcli device wifi connect "<SSID>" password "<PASSWORD>"
  ip addr show wlan0
  日志：
    journalctl -u gemini-wifi.service -b
    dmesg | grep -iE 'mt6797|wifi|wmt|consys'

5.4 键盘：
  默认 UK 布局：
    cat /etc/vconsole.conf      # KEYMAP=gemini-gb
  切 US：
    gemini-keymap us
  切回 UK：
    gemini-keymap gb

===========================================================================
 6. 常见问题
===========================================================================

* SSH 连不上
  - 确认设备已连上 WiFi：nmcli device status
  - 确认 sshd：systemctl status sshd
  - 确认 root 密码已设置：passwd
  - 确认没有防火墙规则（本 rootfs 默认不安防火墙）

* 没有串口，怎么拿日志
  - 设备 left USB 口是 g_ether gadget；A=10.15.19.82/24，B=10.15.20.83/24
    （initramfs 按 eMMC serial 选，宿主机分别配 10.15.19.1/10.15.20.1）。
  - 宿主机把对应的 USB 网卡设为 10.15.19.1/24（或 10.15.19.81/24）。

  方式 A：netconsole（推荐，内核日志实时 UDP）
    宿主机监听：
        nc -u -l -p 6666
      或：
        socat -u UDP-RECV:6666 -
      或 Python：
        python3 -c 'import socket;s=socket.socket(2,2);s.bind(("0.0.0.0",6666));\
        [print(s.recvfrom(65535)[0].decode(errors="replace"),end="",flush=True) for _ in iter(int,1)]'
    设备侧（本 p22 已配置）：
        usb0 <A:10.15.19.82 | B:10.15.20.83>:6666 -> <host .1>:6666
        loglevel=8 ignore_loglevel
    initramfs 启动后就会持续发送内核日志。
    如果没有包，先确认 USB 网卡 MAC 是 42:00:15:19:82:00；也可以在
    nc 2323 shell 里把 target 的 remote_mac 改成 ff:ff:ff:ff:ff:ff。
    项目仓库里有更好用的监听端（自动剥扩展头 / 时间戳 / 丢包统计）：
        python3 tools/netconsole-listen.py        # 或 make netconsole
    完整排查手册：docs/NETCONSOLE-DEBUG-CN.md

  方式 B：nc raw shell
        nc 10.15.19.82 2323      # A
        nc 10.15.20.83 2323      # B
  - 这是 initramfs 里启动的 raw shell，switch_root 后仍然可用；
    即使 rootfs/systemd 卡住也能进。
  - 进去后运行：
        dmesg | tail -100
        cat /proc/cmdline
        ps aux
        systemctl status --no-pager
        journalctl -b --no-pager | tail -100
  - Windows：把 USB 网卡 IPv4 设为 10.15.19.1/24，用 PuTTY 的 Raw
    连接 10.15.19.82:2323（A）或 10.15.20.83:2323（B），或启用 telnet 客户端后
        telnet 10.15.19.82 2323   # A（B 用 10.15.20.83）
  - 如果 2323 没有响应，说明内核已经 hard hang；这时需要 netconsole、
    pstore 或串口。

* 启动卡在 Bluetooth "waiting for a configured address"
  - 本包已通过内核 cmdline 的 `module_blacklist=hci_mt6797,btmtk`
    禁用 MT6797 Bluetooth HCI 驱动；只保留 WiFi。
  - 如果仍卡住，接串口确认最后一条打印，并检查
    `module_blacklist` 是否在 `/proc/cmdline` 中。
  - 需要蓝牙时，去掉 `hci_mt6797,btmtk` 的 blacklist，并安装/配置 BlueZ。

* 启动到 Bluetooth "waiting for a configured address" 后自动重启
  - 这是 MT6797 硬件 watchdog，不是 Bluetooth 本身崩溃。
    bootloader 可能已经启动 watchdog，内核又是 CONFIG_WATCHDOG_NOWAYOUT=y，
    用户态 90 秒内没有打开 /dev/watchdog 就会复位。
  - 本包 initramfs 已在最早期打开 /dev/watchdog 并每 2 秒喂狗，且先于
    display gate，不会再触发这个复位循环。
  - 如果仍然重启，接串口确认日志里是否有 watchdog/reset 字样，并检查
    /dev/watchdog 是否存在。

* WiFi 没起来
  - systemctl status gemini-wifi.service
  - journalctl -u gemini-wifi.service -b
  - 确认 /usr/lib/firmware 下有 WMT_SOC.cfg、WIFI_RAM_CODE_6797、
    ROMv3_patch_1_0_hdr.bin、ROMv3_patch_1_1_hdr.bin
  - 确认 /usr/lib/modules/@KVER@ 存在
  - dmesg | grep -iE 'mt6797|wifi|wmt|consys'

* 启动不了 / root 找不到
  - 确认 p29 写入的是 gemini-rootfs.img
  - 确认 p29 ext4 标签是 GEMINIROOT
  - 接串口看内核日志

* 键盘不对
  - gemini-keymap us / gemini-keymap gb
  - 图形环境可设置 XKB layout gemini / variant gb

===========================================================================
 7. 校验和
===========================================================================

见 SHA256SUMS.txt。
TXT
cat > "$PKG/CHECK-LAYOUT.txt" <<'TXT'
Gemini PDA x25/x27 LinuxOnly - Arch Linux ARM layout check
==========================================================

All values are 512-byte sectors.

Expected:
  p22 boot      start 362496      size 32768      offset 0xB100000
  p29 linux     start 1376256     size 120635359  offset 0x2A000000
  p32 userdata  start 122077151   size 32768      offset 0xE8D7FBE00

Check:
  for p in 22 29 32; do
    echo p$p start=$(cat /sys/class/block/mmcblk0p$p/start) \
           size=$(cat /sys/class/block/mmcblk0p$p/size)
  done
  cat /sys/class/block/mmcblk0p29/uevent

Must see:
  p29 uevent: PARTNAME=linux
  p32 uevent: PARTNAME=userdata
  p22 size == 32768 sectors
  p29 size >= @P29_SECTORS@ sectors
  p32 size >= 32768 sectors

STOP if:
  p22 start != 362496
  p29 start != 1376256
  p29 uevent PARTNAME != linux
  p29 size < @P29_SECTORS@ sectors

boot/linux/userdata are is_download:true in the generated scatter.
Set userdata is_download:false if you do not want to overwrite p32.
Do not load the original Gemini_x25_x27_LinuxOnly.txt.
TXT
cat > "$PKG/BUILD-INFO.txt" <<'INFO'
Gemini PDA x25/x27 - Arch Linux ARM + WiFi + keyboard
SP Flash Tool package
====================================================

Built: @BUILT@

Kernel: @KVER@ (linux-gemini 本地移植树 = mainline stable + Gemini 支持, gemini_defconfig)
Kernel cmdline (CONFIG_CMDLINE_FORCE):
  console=tty0 console=ttyS0,921600n8 earlycon maxcpus=8 nokaslr
  loglevel=7 log_buf_len=1M clk_ignore_unused fbcon=rotate:3
  regulator_ignore_unused ... GEMINI_A72_CI9_M39
  root=LABEL=GEMINIROOT rootwait rw
Display: initramfs writes /sys/devices/platform/14000000.syscon/activate_drm
WiFi: WMT/WIFI firmware + gemini-wifi.service + NetworkManager
Keyboard: gemini-gb / gemini-us console maps; gemini-keymap switch
Watchdog: initramfs opens /dev/watchdog and pets every 2s
          (kernel CONFIG_WATCHDOG_NOWAYOUT=y; bootloader may leave it running)
Bluetooth: HCI MT6797 disabled via module_blacklist=hci_mt6797,btmtk
          (only WiFi is enabled; fixes boot hang after hci_mt6797 probe)
Debug: USB gadget usb0 A=10.15.19.82/24 B=10.15.20.83/24; initramfs nc shell on 2323
       (survives switch_root; use `nc 10.15.19.82 2323` for A, `nc 10.15.20.83 2323` for B)
Netconsole: usb0 <A:10.15.19.82 | B:10.15.20.83>:6666 -> <host 10.15.19.1 | 10.15.20.1>:6666
       loglevel=8 ignore_loglevel (all kernel messages)
SSH: sshd.service enabled; PermitRootLogin yes; PasswordAuthentication yes
     default root password: gemini (change after first login)

Images:
  gemini-archlinux-p22.img           boot (16 MiB partition)
  gemini-archlinux-p29-rootfs.img    Arch rootfs, @P29_SIZE@ ext4 label GEMINIROOT
  gemini-archlinux-p32-hostkey.img   16 MiB ext4 label linux (optional reference)

Scatter: MT6797_Android_scatter_x25_x27_LinuxOnly_ARCH.txt
  boot/linux/userdata enabled; set userdata is_download:false to keep p32.
INFO
KVER="$(cat "$OUT_DIR/kernel-release.txt" 2>/dev/null || echo unknown)"
sed -i "s|@KVER@|$KVER|g" "$PKG/BUILD-INFO.txt" "$PKG/README-FLASH-CN.txt"
sed -i "s/@BUILT@/$(date -u +%Y-%m-%dT%H:%M:%SZ)/" "$PKG/BUILD-INFO.txt"
sed -i "s/@PACKAGE_DATE@/$(date -u +%Y-%m-%d)/" "$PKG/README-FLASH-CN.txt"
# 尺寸是算出来的（见文件开头），heredoc 是单引号不展开，这里统一替换。
sed -i -e "s|@P29_SIZE@|$P29_SIZE|g" -e "s|@P29_SECTORS@|$P29_SECTORS|g" \
	"$PKG/README-FLASH-CN.txt" "$PKG/CHECK-LAYOUT.txt" "$PKG/BUILD-INFO.txt"
cp "$PROJECT_ROOT/patches/authorized_keys" "$PKG/authorized_keys.txt"
chmod 0644 "$PKG/BUILD-INFO.txt" "$PKG/authorized_keys.txt"

( cd "$PKG" && sha256sum gemini-archlinux-p22.img gemini-archlinux-p29-rootfs.img \
  gemini-archlinux-p32-hostkey.img \
  MT6797_Android_scatter_x25_x27_LinuxOnly_ARCH.txt \
  MT6797_Android_scatter_x25_x27_LinuxOnly_ARCH_BOOT-ONLY.txt \
  README-FLASH-CN.txt CHECK-LAYOUT.txt \
  BUILD-INFO.txt authorized_keys.txt \
  > SHA256SUMS.txt )

rm -f "$ZIP"
python3 - "$PKG" "$ZIP" <<'PY'
import os, sys, zipfile
pkg, out = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(out, 'w', compression=zipfile.ZIP_DEFLATED,
                     compresslevel=1, allowZip64=True) as z:
    for name in sorted(os.listdir(pkg)):
        z.write(os.path.join(pkg, name), arcname=name)
PY
log "package: $ZIP"
unzip -l "$ZIP"

# Keep a single copy of every artefact: the images live in $PKG and inside the
# zip, so the shrunken staging image and the p32 staging tree are dropped here.
rm -f "$SMALL" "$P32"
rm -rf "$P32ROOT"
