#!/usr/bin/env python3
"""md1-fs-register —— 把一块只读 ext4 目录"献"给 MT6797 的 MD1 文件系统权威。

内核侧 `drivers/soc/mediatek/mt6797-md1-fs-provider.c` 是 MD1 冷启动的第一道闸门：
`modem-cold-owner@10001000` 的 probe 第一件事就是
`mt6797_md1_fs_provider_require()`，没有通过注册的根目录就
-EPROBE_DEFER（日志：`waiting for scoped read-only MD1 filesystem authority`）。
上游没有提供用户态工具，所以这里补一个最小实现。

用法（必须 root，目录必须是**只读挂载的 ext4**）：
    mount -o ro /dev/mmcblk0p6 /run/md1-z
    md1-fs-register.py /run/md1-z          # 注册 Z（legacy，只读）
    md1-fs-register.py --status            # 只看注册状态
    md1-fs-register.py --cancel            # 撤销注册（MT6797_MD1_FS_CANCEL）

注册成功后内核会立刻 `device_attach()` 冷启动候选，也就是说**注册这个动作就是扣扳机**：
它会开始写 EMI-MPU、MT6351 电源、SPM、看门狗钥匙，最后写一次 boot vector。
失败会置 fatal latch（`reset/reboot required`），页面挂死只能长按电源 10 秒。
因为是用户态触发，**重启一次就回到安全状态**（DT 里没有注册就不会跑）。
"""

import argparse
import fcntl
import os
import struct
import sys

DEV = "/dev/mt6797-md1-fs-provider"

# struct mt6797_md1_fs_registration { __u32 version; __s32 directory_fd;
#                                    __u32 flags; __u32 reserved; }
REG = struct.Struct("=IiiI")
# struct mt6797_md1_fs_ram_roots / mt6797_md1_fs_nv_roots:
#   { __u32 version; __s32 directory_fd[3]; __u32 flags; __u32 reserved; }
ROOTS = struct.Struct("=IiiiII")
VERSION = 1


def _iow(nr, size):
    # _IOW('M', nr, type): dir=1(write), type='M'(0x4d), size=sizeof(type)
    return (1 << 30) | (size << 16) | (ord("M") << 8) | nr


IOCTL_REGISTER = _iow(0xF0, REG.size)
IOCTL_REGISTER_RAM = _iow(0xF2, REG.size)
IOCTL_REGISTER_RAM_ROOTS = _iow(0xF3, ROOTS.size)
IOCTL_REGISTER_NV_ROOTS = _iow(0xF5, ROOTS.size)
IOCTL_CANCEL = (0 << 30) | (0 << 16) | (ord("M") << 8) | 0xF1   # _IO('M', 0xf1)


def open_dir(path):
    return os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)


def register(path):
    dfd = open_dir(path)
    try:
        dev = os.open(DEV, os.O_RDONLY | os.O_CLOEXEC)
        try:
            arg = REG.pack(VERSION, dfd, 0, 0)
            fcntl.ioctl(dev, IOCTL_REGISTER, arg)
        finally:
            os.close(dev)
    finally:
        os.close(dfd)


def register_roots(ioctl, dirs):
    """三个根一次注册（Z, X, Y）。全部 fds 一起过，避免半发布。"""
    fds = [open_dir(d) for d in dirs]
    try:
        dev = os.open(DEV, os.O_RDONLY | os.O_CLOEXEC)
        try:
            arg = ROOTS.pack(VERSION, fds[0], fds[1], fds[2], 0, 0)
            fcntl.ioctl(dev, ioctl, arg)
        finally:
            os.close(dev)
    finally:
        for fd in fds:
            os.close(fd)


def register_ram(path):
    dfd = open_dir(path)
    try:
        dev = os.open(DEV, os.O_RDONLY | os.O_CLOEXEC)
        try:
            fcntl.ioctl(dev, IOCTL_REGISTER_RAM, REG.pack(VERSION, dfd, 0, 0))
        finally:
            os.close(dev)
    finally:
        os.close(dfd)


def cancel():
    dev = os.open(DEV, os.O_RDONLY | os.O_CLOEXEC)
    try:
        fcntl.ioctl(dev, IOCTL_CANCEL)
    finally:
        os.close(dev)


def show_stats():
    """读 debugfs 里的 provider 状态（如果驱动导出了的话）。"""
    for p in ("/sys/kernel/debug/mt6797_md1_fs_provider/state",
              "/sys/kernel/debug/mt6797-md1-fs-provider/state"):
        try:
            with open(p) as f:
                sys.stdout.write(f.read())
            return True
        except OSError:
            continue
    return False


def main():
    ap = argparse.ArgumentParser(description="注册/撤销 MD1 文件系统权威（扣扳机前请先读 --help）")
    ap.add_argument("directory", nargs="?", help="只读挂载的 ext4 目录（通常是 nvdata 分区）")
    ap.add_argument("--ram", metavar="DIR", help="只注册 Z（tmpfs，可写，上限 64 MiB/4096 inode）")
    ap.add_argument("--ram-roots", nargs=3, metavar=("Z", "X", "Y"),
                    help="三个 tmpfs 根一次注册（Z/X/Y，可写，不落盘）")
    ap.add_argument("--nv-roots", nargs=3, metavar=("Z", "X", "Y"),
                    help="三个 nvdata 根一次注册（mmcblk0p6/p8/p9，可写，会真正写分区）")
    ap.add_argument("--cancel", action="store_true", help="撤销注册")
    ap.add_argument("--status", action="store_true", help="只打印状态")
    ap.add_argument("--yes", action="store_true", help="跳过交互确认")
    args = ap.parse_args()

    if args.status:
        st = show_stats()
        for line in open("/proc/mounts"):
            pass
        print("设备节点:", "存在" if os.path.exists(DEV) else "缺失")
        print("延迟探测:")
        try:
            with open("/sys/kernel/debug/devices_deferred") as f:
                for line in f:
                    if "modem" in line or "md1" in line or "ccci" in line:
                        print("  " + line.strip())
        except OSError:
            print("  (读不到 /sys/kernel/debug/devices_deferred)")
        if not st:
            print("(驱动没有导出 debugfs 状态，这是正常的)")
        return 0

    if args.cancel:
        cancel()
        print("已撤销注册（MT6797_MD1_FS_CANCEL）。注意：已经开始的冷启动不会被撤销。")
        return 0

    if args.ram or args.ram_roots or args.nv_roots:
        if not args.yes:
            print("即将注册文件系统权威并**立即触发冷启动候选**（写 MPU/PMIC/SPM/WDT/boot vector）。")
            print("失败会置 fatal latch（要重启才能再试），SoC 挂死只能长按电源 10 秒。")
            if input("确认继续？输入 yes: ").strip() != "yes":
                print("已放弃")
                return 1
        try:
            if args.ram:
                register_ram(args.ram)
                print("已注册 RAM 单根 Z=%s" % args.ram)
            elif args.ram_roots:
                register_roots(IOCTL_REGISTER_RAM_ROOTS, args.ram_roots)
                print("已注册 RAM 三根 %s" % " ".join(args.ram_roots))
            else:
                register_roots(IOCTL_REGISTER_NV_ROOTS, args.nv_roots)
                print("已注册 NV 三根 %s" % " ".join(args.nv_roots))
        except OSError as e:
            print("注册失败: %s（errno %d）" % (e.strerror, e.errno), file=sys.stderr)
            return 1
        print("看内核日志: journalctl -k -b | grep -iE 'md1|cold-owner|ccci'")
        return 0

    if not args.directory:
        ap.error("需要目录参数，或者 --status / --cancel")

    if not args.yes:
        print("即将把 %s 注册为 MD1 的 Z 根，并**立即触发冷启动候选**：" % args.directory)
        print("  - 会写 EMI-MPU / MT6351 电源 / SPM / 看门狗钥匙，最后写一次 boot vector")
        print("  - 失败会置 fatal latch（要重启才能再试），SoC 挂死只能长按电源 10 秒")
        if input("确认继续？输入 yes: ").strip() != "yes":
            print("已放弃")
            return 1

    try:
        register(args.directory)
    except OSError as e:
        print("注册失败: %s（errno %d）" % (e.strerror, e.errno), file=sys.stderr)
        return 1
    print("已注册 %s。看内核日志：" % args.directory)
    print("  journalctl -k -b | grep -i 'md1\\|cold-owner\\|ccci'")
    return 0


if __name__ == "__main__":
    sys.exit(main())
