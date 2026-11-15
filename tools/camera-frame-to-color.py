#!/usr/bin/env python3
"""把 mt6797-seninf 抓到的 RAW10 Bayer 帧转成**彩色** PNG（去马赛克 + 白平衡）。

用法：tools/camera-frame-to-color.py FRAME.bin OUT.ppm [宽 高] [--half]

帧格式同 camera-frame-to-png.py：V4L2_PIX_FMT_MTISP_SGRBG10（'MBgA'）或
MTISP_SRGGB10（'MBRA'），10 bit/像素，4 个像素打包进 5 字节，LSB 优先。

'MBgA' = SGRBG：偶数行 G R G R…，奇数行 B G B G…（默认按这个解）。
'MBRA' = SRGGB：用 --rggb 切换（偶数行 R G R G…，奇数行 G B G B…）。

去马赛克是**双线性 + 灰世界白平衡**：器件里没有 ISP，硬解前的 RAW 就长这样，
彩色完全可以在用户态算。输出的 PPM 用 magick 转 PNG：
    magick OUT.ppm OUT.png
"""
import sys
import numpy as np

args = [a for a in sys.argv[1:] if not a.startswith('--')]
half = '--half' in sys.argv
rggb = '--rggb' in sys.argv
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

# ---- 解包 RAW10 ----
g = raw[:need]
# MTK packed RAW10：5 字节装 4 个 10-bit 像素，**连续位流、LSB 优先**。
# 不是"4 个高位字节 + 1 个低位字节"（按那种错位解包会满屏条纹 + 彩虹假色）。
x = np.arange(w)
off = (x * 10) // 8
shift = (x % 4) * 2
line = g.reshape(h, bpl)
word = line[:, off].astype(np.uint16) | (line[:, off + 1].astype(np.uint16) << 8)
px = ((word >> shift) & 0x3ff).astype(np.float32)
print(f"{w}x{h} min={px.min():.0f} max={px.max():.0f} mean={px.mean():.1f}", file=sys.stderr)

# ---- Bayer 相位 ----
rr, cc = np.mgrid[0:h, 0:w]
even_r = (rr % 2) == 0
even_c = (cc % 2) == 0
if rggb:
    r_mask = even_r & even_c
    b_mask = ~even_r & ~even_c
else:                       # SGRBG：偶数行 G R、奇数行 B G
    r_mask = even_r & ~even_c
    b_mask = ~even_r & even_c
g_mask = ~(r_mask | b_mask)

def shift(a, dy, dx):
    out = np.full_like(a, np.nan)
    ys = slice(max(dy, 0), a.shape[0] + min(dy, 0))
    yd = slice(max(-dy, 0), a.shape[0] + min(-dy, 0))
    xs = slice(max(dx, 0), a.shape[1] + min(dx, 0))
    xd = slice(max(-dx, 0), a.shape[1] + min(-dx, 0))
    out[yd, xd] = a[ys, xs]
    return out

def demosaic(mask):
    """该颜色通道：已知点取原值，未知点取周围 8 个同色点的平均。"""
    plane = np.full((h, w), np.nan, np.float32)
    plane[mask] = px[mask]
    need_fill = ~mask
    acc = np.zeros((h, w), np.float32)
    cnt = np.zeros((h, w), np.float32)
    for dy, dx in ((-1, -1), (-1, 1), (1, -1), (1, 1), (-1, 0), (1, 0), (0, -1), (0, 1)):
        s = shift(plane, dy, dx)
        ok = ~np.isnan(s)
        acc[ok] += s[ok]
        cnt[ok] += 1
    out = plane.copy()
    fill = need_fill & (cnt > 0)
    out[fill] = acc[fill] / cnt[fill]
    return out

R = demosaic(r_mask)
G = demosaic(g_mask)
B = demosaic(b_mask)

# ---- 白平衡：灰世界，用**未过曝**像素的中位数（过曝区会把增益拉偏）----
flat = np.stack([R.ravel(), G.ravel(), B.ravel()], axis=1)
keep = flat.max(axis=1) < 1000
if keep.sum() < keep.size // 5:
    keep = np.ones(flat.shape[0], bool)
mr, mg, mb = [max(float(np.median(flat[keep, i])), 1.0) for i in range(3)]
R *= mg / mr
B *= mg / mb
print(f"白平衡增益 R×{mg/mr:.2f} B×{mg/mb:.2f}", file=sys.stderr)

# ---- 色度降噪：Y 不动，Cb/Cr 做 5x5 盒式模糊（低光下色噪比亮度噪明显得多）----
def box5(a):
    for _ in range(2):
        a = (shift_nan(a, 0, -1) + 2 * a + shift_nan(a, 0, 1)) / 4
        a = (shift_nan(a, -1, 0) + 2 * a + shift_nan(a, 1, 0)) / 4
    return a

def shift_nan(a, dy, dx):
    out = np.empty_like(a)
    ys = slice(max(dy, 0), a.shape[0] + min(dy, 0))
    yd = slice(max(-dy, 0), a.shape[0] + min(-dy, 0))
    xs = slice(max(dx, 0), a.shape[1] + min(dx, 0))
    xd = slice(max(-dx, 0), a.shape[1] + min(-dx, 0))
    out[yd, xd] = a[ys, xs]
    # 边缘用最近值补齐
    if dy > 0:  out[:dy, :] = out[dy:dy + 1, :]
    if dy < 0:  out[dy:, :] = out[dy - 1:dy, :]
    if dx > 0:  out[:, :dx] = out[:, dx:dx + 1]
    if dx < 0:  out[:, dx:] = out[:, dx - 1:dx]
    return out

Y = 0.299 * R + 0.587 * G + 0.114 * B
Cb = box5(B - Y)
Cr = box5(R - Y)
R = np.clip(Y + Cr, 0, 1023)
B = np.clip(Y + Cb, 0, 1023)

rgb = np.stack([R, G, B], axis=-1)
# 百分位拉伸 + sRGB 伽马
lo, hi = np.percentile(rgb, 0.5), np.percentile(rgb, 99.7)
rgb = np.clip((rgb - lo) / max(hi - lo, 1.0), 0, 1) ** (1 / 2.2)
out = (rgb * 255 + 0.5).astype(np.uint8)
if half:
    out = out[::2, ::2]
with open(dst, 'wb') as f:
    f.write(b'P6\n%d %d\n255\n' % (out.shape[1], out.shape[0]))
    f.write(out.tobytes())
print(f"写了 {dst}（{out.shape[1]}x{out.shape[0]}）；magick {dst} out.png", file=sys.stderr)
