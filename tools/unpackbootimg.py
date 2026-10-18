#!/usr/bin/env python3
"""Print and extract the contents of an Android boot image (v0)."""

import argparse
import struct
import sys

HEADER_V0_FMT = "<8s10I16s512s32s1024s"
HEADER_V0_SIZE = struct.calcsize(HEADER_V0_FMT)


def main() -> int:
    p = argparse.ArgumentParser()
    p.add_argument("image")
    p.add_argument("--extract", metavar="DIR",
                   help="extract kernel/ramdisk/second into DIR")
    args = p.parse_args()

    data = open(args.image, "rb").read()
    if len(data) < HEADER_V0_SIZE:
        sys.exit("file too short for a boot image header")

    (magic, kernel_size, kernel_addr, ramdisk_size, ramdisk_addr,
     second_size, second_addr, tags_addr, page_size, header_version,
     os_version, name, cmdline, boot_id, extra_cmdline) = \
        struct.unpack_from(HEADER_V0_FMT, data, 0)

    if magic != b"ANDROID!":
        sys.exit(f"bad magic: {magic!r}")

    cmd = (cmdline.split(b"\x00")[0] + extra_cmdline.split(b"\x00")[0]).decode(errors="replace")

    print(f"magic            {magic.decode()}")
    print(f"header_version   {header_version}")
    print(f"page_size        {page_size}")
    print(f"kernel           {kernel_size} bytes @ {kernel_addr:#x}")
    print(f"ramdisk          {ramdisk_size} bytes @ {ramdisk_addr:#x}")
    print(f"second           {second_size} bytes @ {second_addr:#x}")
    print(f"tags             @ {tags_addr:#x}")
    print(f"board            {name.split(b'\\x00')[0].decode(errors='replace').rstrip()}")
    print(f"cmdline          {cmd}")
    print(f"id               {boot_id.hex()}")

    if args.extract:
        import os
        os.makedirs(args.extract, exist_ok=True)
        off = page_size
        for fname, size in (("kernel", kernel_size),
                            ("ramdisk", ramdisk_size),
                            ("second", second_size)):
            if not size:
                continue
            blob = data[off:off + size]
            path = os.path.join(args.extract, fname)
            with open(path, "wb") as f:
                f.write(blob)
            print(f"extracted {path}")
            off += (size + page_size - 1) // page_size * page_size

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
