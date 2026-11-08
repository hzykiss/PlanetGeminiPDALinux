#!/usr/bin/env python3
"""把 mt6797-seninf 抓到的 RAW10（MTK packed Bayer）帧转成能看的 PNG。

用法：tools/camera-frame-to-png.py FRAME.bin OUT.png [宽 高] [--half]

格式：V4L2_PIX_FMT_MTISP_SGRBG10（'MBgA'）或 MTISP_SRGGB10（'MBRA'），
每个像素 10 bit，4 个像素打包进 5 字节，LSB 优先：
  b0=p0[7:0] b1=p1[7:0] b2=p2[7:0] b3=p3[7:0] b4=p0[9:8]|p1[9:8]<<2|...
默认 2592x1944。输出灰度 PGM 再用 magick 转 PNG（Bayer 未去马赛克，
所以是"绿色通道为主"的灰度图，看内容够用）。
"""
import sys
import numpy as np

args = [a for a in sys.argv[1:] if not a.startswith('--')]
half = '--half' in sys.argv
if len(args) < 2:
    sys.exit(__doc__)
src, dst = args[0], args[1]
w = int(args[2]) if len(args) > 2 else 2592
h = int(args[3]) if len(args) > 3 else 1944

raw = np.fromfile(src, dtype=np.uint8)
bpl = w * 10 // 8
need = bpl * h
if raw.size < need:
    sys.exit(f"{src}: 只有 {raw.size} 字节，{w}x{h} 需要 {need}")

g = raw[:need].reshape(h, bpl // 5, 5).astype(np.uint16)
px = np.empty((h, bpl // 5 * 4), np.uint16)
for i in range(4):
    px[:, i::4] = g[:, :, i] | (((g[:, :, 4] >> (2 * i)) & 0x3) << 8)
px = px[:, :w]
print(f"{px.shape[1]}x{px.shape[0]} min={px.min()} max={px.max()} "
      f"mean={px.mean():.1f} std={px.std():.1f}", file=sys.stderr)

if half:
    px = px.reshape(h // 2, 2, w // 2, 2).mean(axis=(1, 3))
out = np.clip((px - px.min()) / max(px.max() - px.min(), 1) * 255, 0, 255).astype(np.uint8)
with open(dst, 'wb') as f:
    f.write(b'P5\n%d %d\n255\n' % (out.shape[1], out.shape[0]))
    f.write(out.tobytes())
print(f"写了 {dst}（{out.shape[1]}x{out.shape[0]}）；转 PNG：magick {dst} out.png",
      file=sys.stderr)
