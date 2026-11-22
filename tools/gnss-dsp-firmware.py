#!/usr/bin/env python3
"""把厂商 DSP 镜像拼成内核固件文件（header + image）。

来源：
  - 106 字节 boot header：tools/gnss-capture/harness/capture-gemian-frames.txt 的 HDR 行
    （真机 mnld 发出来的原样字节，仓库里只存头部）
  - 镜像本体：厂商固件，随仓库维护，默认 vendor-blobs/gnss/dsp-image.bin，
    可用 GEMINI_DSP_IMAGE 覆盖；sha256 必须等于下面这个已知值。

产物：mediatek/mt6797/gnss_dsp_6797.bin（内核 drivers/gnss/mtk-consys.c 打开
/dev/gnss0 时用它引导 DSP）。header 的 byte14 是镜像的 16 位字数、byte22 是分片数，
内核会校验这两项与镜像长度、分片数一致。
"""
import hashlib
import os
import struct
import sys

HEADER_HEX = (
    "1a0000000000c301a502000000000078008004807b002c000000000005009d006f3c8889a2"
    "040000dc00c10028005c4a1e00c53728005c4a8f65070000002800ff008000470064005000"
    "d8005000bb0003003c006f00890088000200fb000100000048494a4b4c4d4e4f")
IMAGE_SHA = "898a5cca5aa3011d119a7c92a1c74720753a2b1c03e253cfd88bad4f8966f603"
_repo = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def _find_image():
    """镜像查找顺序：GEMINI_DSP_IMAGE → GNSS_IMAGE → vendor-blobs/gnss → ~/gemini-gnss。"""
    for cand in (os.environ.get("GEMINI_DSP_IMAGE"),
                 os.environ.get("GNSS_IMAGE"),
                 os.path.join(_repo, "vendor-blobs", "gnss", "dsp-image.bin"),
                 os.path.expanduser("~/gemini-gnss/dsp-image.bin")):
        if cand and os.path.exists(cand):
            return cand
    return (os.environ.get("GEMINI_DSP_IMAGE") or os.environ.get("GNSS_IMAGE")
            or os.path.join(_repo, "vendor-blobs", "gnss", "dsp-image.bin"))


IMAGE = _find_image()


def main(path):
    header = bytes.fromhex(HEADER_HEX)
    if len(header) != 106:
        sys.exit("header 不是 106 字节")
    if not os.path.exists(IMAGE):
        sys.exit("缺少镜像 %s（见 vendor-blobs/README.md）" % IMAGE)
    image = open(IMAGE, "rb").read()
    got = hashlib.sha256(image).hexdigest()
    if got != IMAGE_SHA:
        sys.exit("镜像 sha256 不符：%s" % got)
    words = struct.unpack_from("<H", header, 14)[0]
    frags = struct.unpack_from("<H", header, 22)[0]
    if 2 * words != len(image):
        sys.exit("header 说 %d 字节，镜像是 %d" % (2 * words, len(image)))
    if frags != -(-len(image) // 1400):
        sys.exit("header 说 %d 片，实际要 %d 片" % (frags, -(-len(image) // 1400)))
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(header)
        f.write(image)
    print("%s：%d 字节（header 106 + 镜像 %d，%d 片）" %
          (path, len(header) + len(image), len(image), frags))


if __name__ == "__main__":
    if len(sys.argv) < 2:
        sys.exit("用法：gnss-dsp-firmware.py <输出路径>")
    main(sys.argv[1])
