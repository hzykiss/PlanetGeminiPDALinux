#!/usr/bin/env python3
"""Create a raw SD-card image (MBR + one ext4 partition) from a filesystem
image, without requiring root or losetup."""

import argparse
import os
import struct

SECTOR = 512
START_LBA = 2048          # 1 MiB alignment


def chs(lba: int):
    heads, sectors = 255, 63
    c = lba // (heads * sectors)
    h = (lba // sectors) % heads
    s = lba % sectors + 1
    if c > 1023:
        return bytes((0xFE, 0xFF, 0xFF))
    return bytes((h & 0xFF, ((s & 0x3F) | ((c >> 2) & 0xC0)), c & 0xFF))


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("rootfs")
    ap.add_argument("output")
    args = ap.parse_args()

    size = os.path.getsize(args.rootfs)
    sectors = (size + SECTOR - 1) // SECTOR
    total = START_LBA + sectors

    mbr = bytearray(SECTOR)
    entry = struct.pack(
        "<B3sB3sII",
        0x00, chs(START_LBA), 0x83, chs(START_LBA + sectors - 1),
        START_LBA, sectors,
    )
    mbr[446:446 + 16] = entry
    mbr[510:512] = b"\x55\xAA"

    with open(args.output, "wb") as out:
        out.write(mbr)
        out.truncate(total * SECTOR)
        out.seek(START_LBA * SECTOR)
        with open(args.rootfs, "rb") as src:
            while True:
                chunk = src.read(4 * 1024 * 1024)
                if not chunk:
                    break
                if chunk == b"\x00" * len(chunk):
                    # Keep the image sparse: skip holes instead of writing them.
                    out.seek(len(chunk), os.SEEK_CUR)
                else:
                    out.write(chunk)

    print(f"{args.output}: {total * SECTOR} bytes, "
          f"partition 1 starts at LBA {START_LBA} ({START_LBA*SECTOR} B), "
          f"{sectors} sectors")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
