#!/usr/bin/env python3
"""Minimal Android boot image (v0) creator.

The Gemini PDA bootloader (a MediaTek LK fork) expects a classic Android
boot image.  The MT6797 kernel is an arm64 Image.gz with the device tree
concatenated to it, so the DTB is *not* passed via --dtb but must be
appended to the kernel before calling this tool (see scripts/50-bootimg.sh).

Layout written:
    header (padded to page_size)
    kernel
    ramdisk
    second stage (optional)
    recovery_dtbo (optional)

The v0 header layout is defined in AOSP system/tools/mkbootimg/bootimg.h.
"""

import argparse
import hashlib
import os
import struct
import sys

BOOT_MAGIC = b"ANDROID!"
HEADER_V0_SIZE = 1632


def pad(data: bytes, page: int) -> bytes:
    rem = len(data) % page
    return data if rem == 0 else data + b"\x00" * (page - rem)


def parse_int(value: str) -> int:
    return int(value, 0)


def main() -> int:
    p = argparse.ArgumentParser(description=__doc__,
                                formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--kernel", required=True)
    p.add_argument("--ramdisk", required=True)
    p.add_argument("--second")
    p.add_argument("--recovery_dtbo", "--dtb", dest="recovery_dtbo")
    p.add_argument("--cmdline", default="")
    p.add_argument("--board", default="")
    p.add_argument("--base", type=parse_int, default=0x10000000)
    p.add_argument("--kernel_offset", type=parse_int, default=0x00008000)
    p.add_argument("--ramdisk_offset", type=parse_int, default=0x01000000)
    p.add_argument("--second_offset", type=parse_int, default=0x00f00000)
    p.add_argument("--tags_offset", type=parse_int, default=0x00000100)
    p.add_argument("--dtb_offset", type=parse_int, default=0x01f00000)
    p.add_argument("--pagesize", type=parse_int, default=2048)
    p.add_argument("--header_version", type=parse_int, default=0)
    p.add_argument("--os_version", default=None,
                   help="A.B.C (ignored for header_version 0)")
    p.add_argument("--os_patch_level", default=None)
    p.add_argument("--id", action="store_true", help="compute the id field")
    p.add_argument("-o", "--output", required=True)
    args = p.parse_args()

    if args.header_version != 0:
        sys.exit("only Android boot image header version 0 is supported")

    def read(path):
        with open(path, "rb") as f:
            return f.read()

    kernel = read(args.kernel)
    ramdisk = read(args.ramdisk)
    second = read(args.second) if args.second else b""
    dtb = read(args.recovery_dtbo) if args.recovery_dtbo else b""

    kernel_addr = args.base + args.kernel_offset
    ramdisk_addr = args.base + args.ramdisk_offset
    second_addr = args.base + args.second_offset
    tags_addr = args.base + args.tags_offset

    cmdline = args.cmdline.encode()
    if len(cmdline) > 512 + 1024 - 1:
        sys.exit("command line too long")

    boot_id = b"\x00" * 32
    if args.id:
        h = hashlib.sha1()
        h.update(kernel)
        h.update(ramdisk)
        h.update(second)
        boot_id = h.digest().ljust(32, b"\x00")

    # struct boot_img_hdr_v0
    header = struct.pack(
        "<8s10I16s512s32s1024s",
        BOOT_MAGIC,
        len(kernel), kernel_addr,
        len(ramdisk), ramdisk_addr,
        len(second), second_addr,
        tags_addr,
        args.pagesize,
        0,               # header_version
        0,               # os_version
        args.board.encode()[:16].ljust(16, b"\x00"),
        cmdline[:512].ljust(512, b"\x00"),
        boot_id,
        cmdline[512:].ljust(1024, b"\x00"),
    )
    assert len(header) == HEADER_V0_SIZE, len(header)

    with open(args.output, "wb") as f:
        f.write(pad(header, args.pagesize))
        f.write(pad(kernel, args.pagesize))
        f.write(pad(ramdisk, args.pagesize))
        if second:
            f.write(pad(second, args.pagesize))
        if dtb:
            f.write(pad(dtb, args.pagesize))

    print(f"wrote {args.output}: kernel {len(kernel)} B @ {kernel_addr:#x}, "
          f"ramdisk {len(ramdisk)} B @ {ramdisk_addr:#x}, "
          f"tags {tags_addr:#x}, pagesize {args.pagesize}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
