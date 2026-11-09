#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""FM 收音机界面 10 种风格的效果图生成器（纯 cairo + Pango 离屏渲染，不需要 GTK 窗口）。

用法（在设备上跑，因为那里有 pycairo/pango）：
    python3 mockups.py [输出目录]
生成 mock-01.png … mock-10.png，每张 1600x900，左上角标了编号和名字。

内容全部是示意用的假数据（100.80 MHz、9 个台、信号 78%），只用来比风格。
"""
import math
import os
import sys

import cairo
import gi

gi.require_version("Pango", "1.0")
gi.require_version("PangoCairo", "1.0")
from gi.repository import Pango, PangoCairo  # noqa: E402

W, H = 1600, 900
FREQ = "100.80"
BAND = "FM 87.5 – 108.0 MHz"
PS = "MUSIC FM"
RT = "正在播放：City Lights  -  The Midnight"
SIG = 0.78
STATIONS = [("89.80", 44), ("90.40", 43), ("92.00", 43), ("92.60", 44),
            ("93.60", 43), ("97.80", 43), ("100.80", 78), ("105.20", 51),
            ("107.50", 55)]
SANS = "Sans"
MONO = "MesloLGS NF"


# ----------------------------------------------------------------- 基础工具
def surface():
    s = cairo.ImageSurface(cairo.FORMAT_ARGB32, W, H)
    return s, cairo.Context(s)


def rr(cr, x, y, w, h, r, fill=None, stroke=None, lw=1.0, dash=None):
    cr.new_sub_path()
    cr.arc(x + w - r, y + r, r, -math.pi / 2, 0)
    cr.arc(x + w - r, y + h - r, r, 0, math.pi / 2)
    cr.arc(x + r, y + h - r, r, math.pi / 2, math.pi)
    cr.arc(x + r, y + r, r, math.pi, 1.5 * math.pi)
    cr.close_path()
    if fill:
        cr.set_source_rgba(*fill)
        cr.fill_preserve()
    if stroke:
        cr.set_source_rgba(*stroke)
        cr.set_line_width(lw)
        if dash:
            cr.set_dash(dash)
        cr.stroke()
        cr.set_dash([])
    if fill and not stroke:
        cr.new_path()


def txt(cr, s, x, y, size, color, font=SANS, weight="Normal", anchor="left",
        spacing=0, alpha=1.0, italic=False):
    d = Pango.FontDescription()
    d.set_family(font)
    d.set_absolute_size(size * Pango.SCALE)
    d.set_weight(getattr(Pango.Weight, weight.upper(), Pango.Weight.NORMAL))
    d.set_style(Pango.Style.ITALIC if italic else Pango.Style.NORMAL)
    layout = PangoCairo.create_layout(cr)
    layout.set_font_description(d)
    layout.set_text(s, -1)
    if spacing:
        layout.set_spacing(spacing * Pango.SCALE)
    tw, th = layout.get_pixel_size()
    if anchor == "right":
        x -= tw
    elif anchor == "center":
        x -= tw / 2
    cr.move_to(x, y)
    cr.set_source_rgba(color[0], color[1], color[2], alpha)
    PangoCairo.show_layout(cr, layout)
    return tw, th


def glow_text(cr, s, x, y, size, color, font=SANS, weight="Bold", anchor="left",
              spread=8, alpha=0.16):
    txt(cr, s, x, y, size, color, font, weight, anchor, alpha=alpha)
    txt(cr, s, x, y, size, color, font, weight, anchor, alpha=alpha * 1.6)
    txt(cr, s, x, y, size, color, font, weight, anchor)


def sig_curve(i, lo=0.0):
    """固定形状的"频谱"：几个台 + 起伏底噪。"""
    f = i / 199.0
    base = 0.12 + 0.05 * math.sin(f * 40) + 0.03 * math.sin(f * 97)
    for pos, amp, wid in ((0.30, 0.86, 0.010), (0.42, 0.34, 0.008),
                          (0.55, 0.52, 0.009), (0.72, 0.62, 0.012),
                          (0.88, 0.46, 0.010), (0.10, 0.22, 0.008)):
        base += amp * math.exp(-((f - pos) ** 2) / (2 * wid ** 2))
    noise = 0.02 * math.sin(f * 233 + 1.7)
    return max(lo, min(1.0, base + noise))


def spectrum(cr, x, y, w, h, fg, fill=None, lw=2.0, n=200, glow=False,
             baseline=None, dash_zone=None):
    pts = []
    for i in range(n):
        fx = x + w * i / (n - 1)
        fy = y + h * (1.0 - sig_curve(i))
        pts.append((fx, fy))
    if fill:
        cr.move_to(pts[0][0], y + h)
        for p in pts:
            cr.line_to(*p)
        cr.line_to(pts[-1][0], y + h)
        cr.close_path()
        g = cairo.LinearGradient(0, y, 0, y + h)
        g.add_color_stop_rgba(0, fill[0], fill[1], fill[2], fill[3] if len(fill) > 3 else 0.35)
        g.add_color_stop_rgba(1, fill[0], fill[1], fill[2], 0.0)
        cr.set_source(g)
        cr.fill()
    if glow:
        for ww, a in ((lw * 4, 0.10), (lw * 2, 0.22), (lw, 1.0)):
            cr.set_source_rgba(fg[0], fg[1], fg[2], a)
            cr.set_line_width(ww)
            cr.move_to(*pts[0])
            for p in pts[1:]:
                cr.line_to(*p)
            cr.stroke()
    else:
        cr.set_source_rgba(*fg[:3], fg[3] if len(fg) > 3 else 1.0)
        cr.set_line_width(lw)
        cr.move_to(*pts[0])
        for p in pts[1:]:
            cr.line_to(*p)
        cr.stroke()
    if baseline:
        cr.set_source_rgba(*baseline[:3], 0.9)
        cr.set_line_width(1.4)
        cr.set_dash([7, 6])
        yy = y + h * (1.0 - baseline[3] if len(baseline) > 3 else 0.5)
        cr.move_to(x, yy)
        cr.line_to(x + w, yy)
        cr.stroke()
        cr.set_dash([])
    return pts


def gauge(cr, cx, cy, r, frac, ink, dark=None, lw=13, ticks=11, labels=True):
    a0, a1 = -math.pi * 0.82, -math.pi * 0.18

    def ang(t):
        return a0 + (a1 - a0) * t

    if dark:
        cr.set_source_rgba(*dark)
        cr.arc(cx, cy, r + 10, a0, a1)
        cr.set_line_width(lw + 16)
        cr.stroke()
    for ww, a in ((lw + 8, 0.16), (lw, 1.0)):
        cr.set_source_rgba(ink[0], ink[1], ink[2], a)
        cr.arc(cx, cy, r, a0, a1)
        cr.set_line_width(ww)
        cr.stroke()
    for i in range(ticks):
        t = i / (ticks - 1.0)
        aa = ang(t)
        cr.set_source_rgba(ink[0], ink[1], ink[2], 0.55)
        cr.set_line_width(1.6)
        cr.move_to(cx + (r - 16) * math.cos(aa), cy + (r - 16) * math.sin(aa))
        cr.line_to(cx + (r - 6) * math.cos(aa), cy + (r - 6) * math.sin(aa))
        cr.stroke()
        if labels:
            txt(cr, str(int(t * 100)), cx + (r + 16) * math.cos(aa) - 8,
                cy + (r + 16) * math.sin(aa) - 8, 12, ink, MONO, alpha=0.6)
    t = ang(frac)
    for ww, a in ((9, 0.16), (3.4, 1.0)):
        cr.set_source_rgba(ink[0], ink[1], ink[2], a)
        cr.set_line_width(ww)
        cr.move_to(cx, cy)
        cr.line_to(cx + (r - 26) * math.cos(t), cy + (r - 26) * math.sin(t))
        cr.stroke()


def station_rows(cr, x, y, w, row_h, ink, dim, panel=None, active=None,
                 selector="bar", font_size=17, show_alias=True, gap=0):
    for i, (f, s) in enumerate(STATIONS):
        yy = y + i * (row_h + gap)
        cur = f == FREQ
        if panel and cur:
            rr(cr, x, yy, w, row_h, 4, fill=panel)
        if selector == "bar" and cur:
            rr(cr, x, yy, 3, row_h, 1.5, fill=active)
        txt(cr, f, x + 14, yy + row_h / 2 - font_size * 0.72, font_size,
            active if cur else ink, MONO, "Bold")
        if show_alias:
            txt(cr, "别名", x + 14 + w * 0.34, yy + row_h / 2 - font_size * 0.62,
                font_size * 0.8, dim, MONO)
        txt(cr, "%d%%" % s, x + w - 14, yy + row_h / 2 - font_size * 0.66, font_size * 0.8,
            dim, MONO, anchor="right")
        if gap:
            cr.set_source_rgba(*dim[:3], 0.25)
            cr.set_line_width(1)
            cr.move_to(x, yy + row_h)
            cr.line_to(x + w, yy + row_h)
            cr.stroke()


def label(cr, num, name):
    txt(cr, "%02d  %s" % (num, name), 26, 20, 15, (1, 1, 1), MONO, "Bold", alpha=0.55)


# ----------------------------------------------------------------- 01 军规 HUD
def m01():
    s, cr = surface()
    bg, ink, dim = (0.02, 0.05, 0.07), (0.28, 0.96, 1.0), (0.16, 0.55, 0.63)
    cr.set_source_rgb(*bg)
    cr.paint()
    # 背景细网格
    cr.set_source_rgba(*ink, 0.05)
    cr.set_line_width(1)
    for x in range(0, W, 40):
        cr.move_to(x, 0)
        cr.line_to(x, H)
    for y in range(0, H, 40):
        cr.move_to(0, y)
        cr.line_to(W, y)
    cr.stroke()
    # 外框
    rr(cr, 20, 46, W - 40, H - 86, 6, stroke=(*ink, 0.45), lw=1.6)
    rr(cr, 20, 46, W - 40, H - 86, 6, stroke=(*ink, 0.10), lw=7)
    txt(cr, "FM", 52, 62, 17, ink, MONO, "Bold")
    txt(cr, "STEREO", 100, 62, 17, ink, MONO, "Bold")
    txt(cr, "STEP 10kHz", W / 2, 62, 14, dim, MONO, anchor="center")
    txt(cr, "CH 7/9", W - 52, 62, 17, ink, MONO, "Bold", anchor="right")
    # LCD
    rr(cr, 46, 96, 960, 300, 6, fill=(0.03, 0.08, 0.11))
    rr(cr, 46, 96, 960, 300, 6, stroke=(*ink, 0.5), lw=1.4)
    cr.set_source_rgba(*ink, 0.05)
    for yy in range(104, 392, 4):
        cr.rectangle(52, yy, 948, 1)
    cr.fill()
    glow_text(cr, FREQ, 900, 138, 150, ink, MONO, "Bold", anchor="right")
    txt(cr, "MHz", 916, 236, 34, ink, MONO)
    cr.set_source_rgba(*ink, 0.7)
    cr.set_line_width(2.5)
    cr.move_to(74, 300)
    cr.line_to(978, 300)
    cr.stroke()
    txt(cr, PS, 74, 316, 42, ink, MONO, "Bold")
    txt(cr, RT, 74, 364, 19, dim, MONO)
    for i in range(12):
        on = i < 9
        cr.set_source_rgba(*(ink if on else dim), 0.95 if on else 0.3)
        rr(cr, 640 + i * 24, 344, 18, 13, 2, fill=(ink if on else dim))
    txt(cr, "SIG 78%", 640, 372, 15, dim, MONO)
    # S 表
    rr(cr, 1030, 96, 524, 300, 6, fill=(0.03, 0.08, 0.11), stroke=(*ink, 0.35), lw=1.2)
    gauge(cr, 1292, 320, 170, SIG, ink, dark=(0.01, 0.03, 0.05))
    txt(cr, "信号", 1058, 118, 15, dim, MONO)
    txt(cr, "61166", 1058, 140, 28, ink, MONO, "Bold")
    txt(cr, "立体声", 1528, 118, 15, dim, MONO, anchor="right")
    # 频谱
    spectrum(cr, 46, 420, 1508, 250, (0.15, 0.98, 1.0), fill=(0.15, 0.98, 1.0, 0.30),
             glow=True, baseline=(1.0, 0.17, 0.84, 0.42))
    rr(cr, 46, 420, 1508, 250, 6, stroke=(*ink, 0.25), lw=1.2)
    for x, f in ((46, "87.5"), (400, "93"), (760, "98"), (1120, "103"), (1554, "108")):
        txt(cr, f, x, 684, 13, dim, MONO)
    # 按钮
    names = ["单声道", "暂停", "扫描存台", "扫窗口", "录音", "输出", "设置"]
    bw = (1508 - 6 * 12) / 7
    for i, n in enumerate(names):
        x = 46 + i * (bw + 12)
        rr(cr, x, 710, bw, 62, 4, fill=(0.03, 0.09, 0.13), stroke=(*ink, 0.4), lw=1.2)
        txt(cr, n, x + bw / 2, 728, 17, ink, MONO, "Bold", anchor="center")
    rr(cr, 46, 786, 960, 62, 4, fill=(0.03, 0.08, 0.11), stroke=(*ink, 0.2), lw=1)
    txt(cr, "PS %s   PTY 流行音乐   PI 5A21   噪声底 −98 dBm / 当前 −56 dBm" % PS,
        66, 806, 16, dim, MONO)
    return s


# ----------------------------------------------------------------- 02 合成波
def m02():
    s, cr = surface()
    ink, pink, cyan = (1.0, 0.85, 0.95), (1.0, 0.29, 0.68), (0.35, 0.94, 1.0)
    g = cairo.LinearGradient(0, 0, 0, H)
    g.add_color_stop_rgb(0.0, 0.07, 0.02, 0.16)
    g.add_color_stop_rgb(0.45, 0.22, 0.04, 0.34)
    g.add_color_stop_rgb(1.0, 0.05, 0.01, 0.12)
    cr.set_source(g)
    cr.paint()
    # 落日
    sun = cairo.RadialGradient(W / 2, 300, 20, W / 2, 300, 320)
    sun.add_color_stop_rgba(0, 1.0, 0.55, 0.35, 0.95)
    sun.add_color_stop_rgba(0.55, 0.95, 0.22, 0.55, 0.55)
    sun.add_color_stop_rgba(1, 0.6, 0.05, 0.4, 0.0)
    cr.set_source(sun)
    cr.arc(W / 2, 300, 330, 0, 2 * math.pi)
    cr.fill()
    # 网格地平线
    hor = 560
    cr.set_source_rgba(*pink, 0.45)
    cr.set_line_width(1.2)
    for i in range(-14, 15):
        cr.move_to(W / 2 + i * 40, hor)
        cr.line_to(W / 2 + i * 320, H)
    for i in range(1, 13):
        y = hor + (H - hor) * (i / 12.0) ** 2.1
        cr.move_to(0, y)
        cr.line_to(W, y)
    cr.stroke()
    # 频率
    txt(cr, "FM 100.8", W / 2, 96, 26, cyan, MONO, "Bold", anchor="center")
    glow_text(cr, FREQ, W / 2 + 6, 176, 210, (1, 1, 1), SANS, "Bold", anchor="center",
              alpha=0.12)
    txt(cr, "M H z", W / 2, 400, 30, pink, MONO, "Bold", anchor="center", spacing=8)
    txt(cr, "%s · %s" % (PS, RT[:34]), W / 2, 452, 20, ink, MONO, anchor="center")
    # 半透明卡片
    rr(cr, 60, 520, 700, 300, 10, fill=(0.03, 0.01, 0.08, 0.72),
       stroke=(*cyan, 0.5), lw=1.4)
    txt(cr, "可用频道", 84, 542, 16, cyan, MONO, "Bold")
    for i, (f, sg) in enumerate(STATIONS[:7]):
        yy = 574 + i * 34
        cur = f == FREQ
        txt(cr, f, 90, yy, 18, pink if cur else ink, MONO, "Bold")
        txt(cr, "%d%%" % sg, 560, yy + 2, 14, cyan, MONO, anchor="right")
        cr.set_source_rgba(*cyan, 0.35)
        cr.set_line_width(3)
        cr.move_to(600, yy + 8)
        cr.line_to(600 + (740 - 600) * sg / 100.0, yy + 8)
        cr.stroke()
    rr(cr, 800, 520, 740, 300, 10, fill=(0.03, 0.01, 0.08, 0.72),
       stroke=(*pink, 0.5), lw=1.4)
    txt(cr, "射频频谱", 824, 542, 16, pink, MONO, "Bold")
    spectrum(cr, 824, 580, 692, 210, (1.0, 0.45, 0.78), fill=(1.0, 0.3, 0.65, 0.4),
             glow=True, baseline=(0.35, 0.94, 1.0, 0.36))
    # 底部控件
    for i, n in enumerate(["◀ 上一台", "下一台 ▶", "微调 −", "微调 +", "扫描", "设置"]):
        x = 60 + i * 252
        rr(cr, x, 840, 236, 46, 23, fill=(0.1, 0.02, 0.18), stroke=(*cyan, 0.55), lw=1.2)
        txt(cr, n, x + 118, 852, 16, cyan, MONO, "Bold", anchor="center")
    return s


# ----------------------------------------------------------------- 03 绿色荧光终端
def m03():
    s, cr = surface()
    g0 = (0.16, 1.0, 0.45)
    cr.set_source_rgb(0.02, 0.06, 0.03)
    cr.paint()
    cr.set_source_rgba(*g0, 0.035)
    for yy in range(0, H, 3):
        cr.rectangle(0, yy, W, 1)
    cr.fill()
    # ASCII 边框
    txt(cr, "+" + "-" * 96 + "+", 44, 60, 15, g0, MONO)
    txt(cr, "| fm-radio  ::  /dev/radio0  ::  tuner MT6631", 52, 86, 17, g0, MONO)
    txt(cr, "| " + BAND, 52, 112, 15, g0, MONO, alpha=0.75)
    txt(cr, "|" + " " * 96 + "|", 44, 138, 15, g0, MONO)
    txt(cr, "> %s MHz" % FREQ, 60, 152, 96, g0, MONO, "Bold")
    txt(cr, "stereo=yes  rssi=78%%  ps=%s" % PS.replace(" ", "_"), 60, 258, 20, g0, MONO)
    txt(cr, "rt: " + RT, 60, 288, 17, g0, MONO, alpha=0.8)
    # ASCII 频谱
    txt(cr, "spectrum  87.5" + " " * 62 + "108.0", 60, 330, 15, g0, MONO, alpha=0.7)
    rows = 11
    for i in range(100):
        v = sig_curve(int(i * 2))
        hgt = int(v * rows)
        ch = " .:-=+*#%@"[min(9, hgt)]
        txt(cr, ch, 60 + i * 14.6, 350, 16, g0, MONO, alpha=0.85)
    # 台表
    txt(cr, "stations (9)", 60, 500, 16, g0, MONO, "Bold")
    for i, (f, sg) in enumerate(STATIONS):
        col = 0 if i < 5 else 1
        x = 60 + col * 420
        y = 528 + (i % 5) * 26
        cur = f == FREQ
        txt(cr, "%s %s  %3d%%%s" % (">" if cur else " ", f, sg, "  <-- now" if cur else ""),
            x, y, 17, g0 if not cur else (0.6, 1.0, 0.7), MONO, "Bold")
    # 命令区
    txt(cr, "+" + "-" * 96 + "+", 44, 690, 15, g0, MONO)
    txt(cr, "| [s]can  [w]in  [r]ec  [m]ono  [p]ause  [o]utput  [q]uit", 52, 716, 16, g0, MONO)
    txt(cr, "| ready. key> _", 52, 744, 16, g0, MONO)
    txt(cr, "+" + "-" * 96 + "+", 44, 770, 15, g0, MONO)
    cr.set_source_rgba(*g0, 0.35)
    cr.set_line_width(1)
    for i in range(24):
        cr.move_to(60 + i * 62, 800)
        cr.line_to(60 + i * 62 + 40, 800)
    cr.stroke()
    txt(cr, "volume 70%%   muted=no   rec=off", 60, 812, 15, g0, MONO, alpha=0.7)
    return s


# ----------------------------------------------------------------- 04 极简白纸
def m04():
    s, cr = surface()
    bg, ink, dim = (0.98, 0.98, 0.96), (0.08, 0.08, 0.09), (0.52, 0.52, 0.54)
    cr.set_source_rgb(*bg)
    cr.paint()
    txt(cr, "FM", 90, 84, 18, ink, SANS, "Bold")
    txt(cr, BAND, W - 90, 88, 15, dim, SANS, anchor="right")
    cr.set_source_rgba(*ink, 0.9)
    cr.set_line_width(2)
    cr.move_to(90, 118)
    cr.line_to(W - 90, 118)
    cr.stroke()
    # 大字号频率
    txt(cr, FREQ, 86, 140, 250, ink, SANS, "Bold")
    txt(cr, "MHz", 700, 350, 30, dim, SANS)
    txt(cr, "立体声 · 信号 78%% · %s" % PS, 92, 400, 20, dim, SANS)
    # 细线频谱
    spectrum(cr, 90, 440, W - 180, 210, (0.1, 0.1, 0.11, 0.9), lw=1.6,
             baseline=(0.85, 0.2, 0.2, 0.35))
    for x, f in ((90, "87.5"), (430, "93"), (770, "98"), (1110, "103"), (1410, "108")):
        txt(cr, f, x, 660, 13, dim, SANS)
        cr.set_source_rgba(*dim, 0.45)
        cr.set_line_width(1)
        cr.move_to(x, 440)
        cr.line_to(x, 650)
        cr.stroke()
    # 台表
    txt(cr, "可 用 频 道", 90, 700, 14, dim, SANS, spacing=3)
    for i, (f, sg) in enumerate(STATIONS[:5]):
        x = 90 + i * 250
        cur = f == FREQ
        txt(cr, f, x, 726, 26, ink if not cur else (0.85, 0.2, 0.2), SANS, "Bold")
        txt(cr, "%d%%" % sg, x, 760, 13, dim, SANS)
        cr.set_source_rgba(*(ink if cur else dim), 0.75 if cur else 0.3)
        cr.set_line_width(2)
        cr.move_to(x, 786)
        cr.line_to(x + 200 * sg / 100.0, 786)
        cr.stroke()
    # 底部操作
    for i, n in enumerate(["上一台", "下一台", "微调 −", "微调 +", "扫描", "录音", "设置"]):
        x = 90 + i * 200
        txt(cr, n, x, 848, 16, ink, SANS)
        cr.set_source_rgba(*ink, 0.18)
        cr.set_line_width(1)
        cr.move_to(x, 876)
        cr.line_to(x + 160, 876)
        cr.stroke()
    return s


# ----------------------------------------------------------------- 05 玻璃拟态
def m05():
    s, cr = surface()
    g = cairo.LinearGradient(0, 0, W, H)
    g.add_color_stop_rgb(0.0, 0.06, 0.12, 0.30)
    g.add_color_stop_rgb(0.5, 0.20, 0.09, 0.36)
    g.add_color_stop_rgb(1.0, 0.02, 0.24, 0.32)
    cr.set_source(g)
    cr.paint()
    for cx, cy, r, col in ((280, 200, 300, (0.2, 0.9, 1.0)), (1350, 720, 340, (1.0, 0.3, 0.8)),
                           (900, 120, 260, (0.55, 0.4, 1.0))):
        rad = cairo.RadialGradient(cx, cy, 10, cx, cy, r)
        rad.add_color_stop_rgba(0, col[0], col[1], col[2], 0.55)
        rad.add_color_stop_rgba(1, col[0], col[1], col[2], 0.0)
        cr.set_source(rad)
        cr.arc(cx, cy, r, 0, 2 * math.pi)
        cr.fill()
    ink, dim = (0.96, 0.98, 1.0), (0.72, 0.80, 0.92)

    def glass(x, y, w, h, r=20):
        rr(cr, x, y, w, h, r, fill=(1, 1, 1, 0.10), stroke=(1, 1, 1, 0.35), lw=1.4)

    glass(40, 40, 700, 380)
    txt(cr, "正在收听", 76, 74, 16, dim, SANS, spacing=2)
    txt(cr, FREQ, 72, 104, 170, ink, SANS, "Bold")
    txt(cr, "MHz", 520, 244, 26, dim, SANS)
    txt(cr, PS, 76, 300, 34, ink, SANS, "Bold")
    txt(cr, RT, 76, 348, 17, dim, SANS)
    for i in range(10):
        on = i < 8
        rr(cr, 76 + i * 26, 382, 18, 10, 5,
           fill=(1, 1, 1, 0.85) if on else (1, 1, 1, 0.22))
    glass(770, 40, 790, 380)
    txt(cr, "信号", 806, 74, 16, dim, SANS, spacing=2)
    gauge(cr, 1165, 280, 150, SIG, (0.85, 0.95, 1.0), dark=(1, 1, 1, 0.06))
    txt(cr, "61166", 806, 108, 30, ink, SANS, "Bold")
    glass(40, 450, 620, 410)
    txt(cr, "可用频道", 74, 484, 16, dim, SANS, spacing=2)
    for i, (f, sg) in enumerate(STATIONS[:7]):
        yy = 520 + i * 44
        cur = f == FREQ
        if cur:
            rr(cr, 66, yy - 8, 568, 40, 10, fill=(1, 1, 1, 0.18))
        txt(cr, f, 78, yy, 22, ink, SANS, "Bold")
        txt(cr, "%d%%" % sg, 590, yy + 4, 14, dim, SANS, anchor="right")
    glass(690, 450, 870, 410)
    txt(cr, "射频频谱", 724, 484, 16, dim, SANS, spacing=2)
    spectrum(cr, 724, 520, 802, 300, (0.92, 0.98, 1.0), fill=(0.7, 0.95, 1.0, 0.35),
             glow=True, baseline=(1.0, 0.45, 0.8, 0.42))
    for i, n in enumerate(["上一台", "下一台", "微调 −", "微调 +", "扫描", "录音", "设置"]):
        x = 40 + i * 222
        rr(cr, x, 876, 200, 0.1, 8)  # 占位，保持宽度一致
        txt(cr, n, x + 4, 872, 16, dim, SANS)
    return s


# ----------------------------------------------------------------- 06 霓虹线框
def m06():
    s, cr = surface()
    ink, acc = (0.35, 1.0, 0.85), (1.0, 0.25, 0.5)
    cr.set_source_rgb(0.015, 0.02, 0.03)
    cr.paint()
    # 等距网格背景
    cr.set_source_rgba(*ink, 0.10)
    cr.set_line_width(1)
    for i in range(-10, 30):
        cr.move_to(i * 70, H)
        cr.line_to(W / 2 + (i - 10) * 20, 380)
    for i in range(10):
        y = 380 + (H - 380) * (i / 9.0) ** 2
        cr.move_to(0, y)
        cr.line_to(W, y)
    cr.stroke()
    # 线框文字：只描边
    cr.save()
    cr.new_path()
    d = Pango.FontDescription()
    d.set_family(MONO)
    d.set_absolute_size(210 * Pango.SCALE)
    d.set_weight(Pango.Weight.BOLD)
    lay = PangoCairo.create_layout(cr)
    lay.set_font_description(d)
    lay.set_text(FREQ, -1)
    cr.move_to(W / 2 - lay.get_pixel_size()[0] / 2, 120)
    PangoCairo.layout_path(cr, lay)
    cr.set_line_width(2)
    cr.set_source_rgba(*acc, 0.95)
    cr.stroke_preserve()
    cr.set_source_rgba(*ink, 0.10)
    cr.set_line_width(12)
    cr.stroke()
    cr.restore()
    txt(cr, "MHz", W / 2 + 330, 320, 26, ink, MONO)
    txt(cr, "%s  ·  STEREO  ·  SIG 78%%" % PS, W / 2, 370, 18, ink, MONO, anchor="center")
    # 线框卡片
    for (x, y, w, h, t) in ((60, 430, 660, 380, "可用频道"),
                            (760, 430, 780, 380, "射频频谱")):
        rr(cr, x, y, w, h, 2, stroke=(*ink, 0.8), lw=1.4)
        rr(cr, x + 12, y + 16, 130, 24, 2, fill=(0.02, 0.05, 0.06), stroke=(*ink, 0.8), lw=1)
        txt(cr, t, x + 22, y + 20, 15, ink, MONO)
    for i, (f, sg) in enumerate(STATIONS[:8]):
        yy = 486 + i * 40
        cur = f == FREQ
        if cur:
            rr(cr, 72, yy - 8, 636, 34, 1, stroke=(*acc, 0.9), lw=1.4)
        txt(cr, f, 84, yy, 20, ink if not cur else acc, MONO, "Bold")
        txt(cr, "%d%%" % sg, 690, yy + 3, 13, ink, MONO, anchor="right", alpha=0.7)
    spectrum(cr, 780, 470, 740, 300, (0.35, 1.0, 0.85, 0.9), lw=1.4,
             baseline=(1.0, 0.25, 0.5, 0.45))
    for i, n in enumerate(["上一台", "下一台", "微调 −", "微调 +", "扫描", "设置"]):
        x = 60 + i * 250
        rr(cr, x, 838, 230, 44, 2, stroke=(*ink, 0.7), lw=1.2)
        txt(cr, n, x + 115, 849, 15, ink, MONO, anchor="center")
    return s


# ----------------------------------------------------------------- 07 磁贴仪表
def m07():
    s, cr = surface()
    bg, card = (0.05, 0.06, 0.08), (0.10, 0.12, 0.15)
    cyan, amber, ink, dim = (0.30, 0.90, 1.0), (1.0, 0.74, 0.24), (0.94, 0.96, 0.98), (0.55, 0.60, 0.66)
    cr.set_source_rgb(*bg)
    cr.paint()

    def tile(x, y, w, h, r=16):
        rr(cr, x, y, w, h, r, fill=card)

    tile(40, 40, 620, 300)
    txt(cr, "频率", 72, 74, 15, dim, SANS, spacing=2)
    txt(cr, FREQ, 66, 110, 130, ink, SANS, "Bold")
    txt(cr, "MHz", 490, 214, 24, dim, SANS)
    txt(cr, "%s · 立体声" % PS, 72, 292, 18, cyan, SANS, "Bold")
    tile(680, 40, 420, 300)
    txt(cr, "信号", 712, 74, 15, dim, SANS, spacing=2)
    txt(cr, "78%", 706, 122, 96, amber, SANS, "Bold")
    txt(cr, "61166 · −56 dBm", 712, 250, 17, dim, SANS)
    rr(cr, 712, 290, 356, 16, 8, fill=(1, 1, 1, 0.10))
    rr(cr, 712, 290, 356 * SIG, 16, 8, fill=amber)
    tile(1120, 40, 440, 300)
    txt(cr, "状态", 1152, 74, 15, dim, SANS, spacing=2)
    for i, (k, v, c) in enumerate((("调谐器", "MT6631", cyan), ("音量", "70%", ink),
                                   ("录音", "关闭", dim), ("采样", "48 kHz", ink))):
        txt(cr, k, 1152, 120 + i * 46, 17, dim, SANS)
        txt(cr, v, 1528, 118 + i * 46, 19, c, SANS, "Bold", anchor="right")
    tile(40, 360, 620, 460)
    txt(cr, "可用频道", 72, 394, 15, dim, SANS, spacing=2)
    for i, (f, sg) in enumerate(STATIONS[:8]):
        yy = 430 + i * 48
        cur = f == FREQ
        if cur:
            rr(cr, 60, yy - 10, 580, 44, 10, fill=(0.16, 0.22, 0.28))
        txt(cr, f, 76, yy, 24, ink, SANS, "Bold")
        txt(cr, "%d%%" % sg, 616, yy + 6, 15, dim, SANS, anchor="right")
    tile(680, 360, 880, 460)
    txt(cr, "频谱", 712, 394, 15, dim, SANS, spacing=2)
    spectrum(cr, 712, 430, 816, 330, amber, fill=(1.0, 0.74, 0.24, 0.35),
             baseline=(0.30, 0.90, 1.0, 0.45))
    for i, n in enumerate(["上一台", "下一台", "微调 −", "微调 +", "扫描", "录音", "设置"]):
        x = 40 + i * 222
        rr(cr, x, 840, 200, 44, 10, fill=card)
        txt(cr, n, x + 100, 851, 16, ink, SANS, anchor="center")
    return s


# ----------------------------------------------------------------- 08 掌机 LCD
def m08():
    s, cr = surface()
    cr.set_source_rgb(0.10, 0.10, 0.11)
    cr.paint()
    body = cairo.LinearGradient(0, 0, 0, H)
    body.add_color_stop_rgb(0, 0.30, 0.31, 0.33)
    body.add_color_stop_rgb(0.5, 0.20, 0.21, 0.22)
    body.add_color_stop_rgb(1, 0.12, 0.12, 0.13)
    cr.set_source(body)
    rr(cr, 30, 30, W - 60, H - 60, 28)
    cr.fill()
    cr.set_source_rgba(1, 1, 1, 0.10)
    cr.set_line_width(2)
    rr(cr, 34, 34, W - 68, H - 68, 26)
    cr.stroke()
    lcd = (0.62, 0.82, 0.45)          # 军绿 LCD
    dk = (0.10, 0.16, 0.09)
    rr(cr, 70, 70, 900, 470, 10, fill=(0.05, 0.07, 0.05), stroke=(0.06, 0.09, 0.06), lw=4)
    rr(cr, 84, 84, 872, 442, 6, fill=lcd)
    txt(cr, "FM", 104, 96, 16, dk, MONO, "Bold")
    txt(cr, "STEREO", 152, 96, 16, dk, MONO, "Bold")
    txt(cr, "STEP", W - 260, 96, 14, dk, MONO)
    txt(cr, "BW 100k", W - 180, 96, 14, dk, MONO)
    txt(cr, FREQ, 104, 124, 150, dk, MONO, "Bold")
    txt(cr, "MHz", 700, 226, 28, dk, MONO, "Bold")
    txt(cr, "VOL", 104, 300, 15, dk, MONO)
    rr(cr, 156, 300, 200, 14, 3, stroke=(*dk, 0.8), lw=2)
    for i in range(8):
        rr(cr, 160 + i * 24, 303, 18, 8, 2, fill=dk)
    txt(cr, "SIG 78%", 104, 336, 17, dk, MONO, "Bold")
    for i in range(14):
        on = i < 11
        rr(cr, 104 + i * 22, 360, 18, 12, 2, fill=dk if on else (dk[0], dk[1], dk[2]), )
        if not on:
            cr.set_source_rgba(*lcd, 1)
            rr(cr, 106 + i * 22, 362, 14, 8, 2, fill=lcd)
    # 频谱（LCD 上）
    spectrum(cr, 104, 390, 700, 110, (0.10, 0.16, 0.09, 0.9), lw=2.2)
    txt(cr, "PS %s" % PS, 104, 440, 22, dk, MONO, "Bold")
    txt(cr, RT[:34], 104, 474, 15, dk, MONO)
    # 右侧 S 表
    rr(cr, 996, 70, 260, 470, 10, fill=(0.06, 0.07, 0.06))
    txt(cr, "S", 1006, 86, 14, lcd, MONO)
    for i in range(9):
        on = i < 6
        rr(cr, 1010, 110 + i * 46, 22, 34, 3,
           fill=(0.62, 0.82, 0.45) if on else (0.10, 0.14, 0.10))
    for i in range(9):
        txt(cr, str(9 - i), 1044, 116 + i * 46, 22, lcd, MONO, "Bold")
    txt(cr, "78", 1140, 130, 60, lcd, MONO, "Bold")
    txt(cr, "dB", 1210, 160, 18, lcd, MONO)
    txt(cr, "MODE", 1140, 220, 14, lcd, MONO)
    txt(cr, "FM ", 1140, 244, 30, lcd, MONO, "Bold")
    # 数字键
    for i in range(10):
        r, c = divmod(i, 3)
        x = 70 + c * 128
        y = 580 + r * 78
        if i == 9:
            x = 70 + 128
        rr(cr, x, y, 108, 60, 8, fill=(0.26, 0.27, 0.29), stroke=(0.1, 0.1, 0.11), lw=2)
        txt(cr, str((i + 1) % 10), x + 54, y + 14, 28, (0.9, 0.92, 0.9), SANS, "Bold",
            anchor="center")
    # 功能键
    fns = ["TUNE −", "TUNE +", "NEXT", "PREV", "SCAN", "BW", "FREQ", "VOL+", "VOL−"]
    for i, n in enumerate(fns):
        r, c = divmod(i, 3)
        x = 560 + c * 200
        y = 580 + r * 78
        rr(cr, x, y, 180, 60, 8, fill=(0.24, 0.25, 0.27), stroke=(0.09, 0.09, 0.10), lw=2)
        txt(cr, n, x + 90, y + 18, 17, (0.88, 0.9, 0.88), MONO, "Bold", anchor="center")
    # 旋钮
    cx, cy = 1330, 640
    cr.set_source_rgb(0.16, 0.17, 0.18)
    cr.arc(cx, cy, 120, 0, 2 * math.pi)
    cr.fill()
    cr.set_source_rgb(0.26, 0.28, 0.30)
    cr.arc(cx, cy, 104, 0, 2 * math.pi)
    cr.fill()
    for i in range(36):
        a = i * 2 * math.pi / 36
        cr.set_source_rgba(1, 1, 1, 0.10)
        cr.set_line_width(3)
        cr.move_to(cx + 60 * math.cos(a), cy + 60 * math.sin(a))
        cr.line_to(cx + 100 * math.cos(a), cy + 100 * math.sin(a))
        cr.stroke()
    cr.set_source_rgba(0.62, 0.82, 0.45, 0.95)
    cr.set_line_width(5)
    cr.move_to(cx, cy)
    cr.line_to(cx + 84 * math.cos(-1.2), cy + 84 * math.sin(-1.2))
    cr.stroke()
    txt(cr, "VOL 70%", cx, cy + 140, 18, (0.75, 0.8, 0.75), MONO, "Bold", anchor="center")
    return s


# ----------------------------------------------------------------- 09 杂志排版
def m09():
    s, cr = surface()
    bg, ink, dim, acc = (0.96, 0.95, 0.92), (0.07, 0.07, 0.08), (0.45, 0.44, 0.42), (0.90, 0.62, 0.05)
    cr.set_source_rgb(*bg)
    cr.paint()
    cr.set_source_rgba(*ink, 0.85)
    cr.set_line_width(3)
    cr.move_to(70, 70)
    cr.line_to(W - 70, 70)
    cr.stroke()
    txt(cr, "FM", 70, 30, 26, ink, SANS, "Bold")
    txt(cr, "射  频  收  音  机", 150, 34, 15, dim, SANS, spacing=4)
    txt(cr, "100.80 / 87.5–108.0", W - 70, 36, 13, dim, SANS, anchor="right")
    # 标题频率
    txt(cr, FREQ, 60, 96, 230, ink, SANS, "Bold")
    txt(cr, "MHz", 720, 300, 34, acc, SANS, "Bold")
    # 右栏文字块
    col = W - 480
    txt(cr, "现 在 播 放", col, 110, 13, dim, SANS, spacing=3)
    txt(cr, PS, col, 136, 40, ink, SANS, "Bold")
    txt(cr, RT[:40], col, 196, 17, dim, SANS)
    txt(cr, "再一行 · 立体声 · 信号 78%", col, 226, 15, dim, SANS)
    cr.set_source_rgba(*acc, 0.95)
    cr.rectangle(col, 262, 120, 6)
    cr.fill()
    txt(cr, "DEAD AIR / 噪声底 −98 dBm", col, 268, 14, ink, SANS, spacing=1)
    # 频谱条带
    cr.set_source_rgba(*ink, 0.9)
    cr.set_line_width(1)
    cr.move_to(70, 380)
    cr.line_to(W - 70, 380)
    cr.stroke()
    spectrum(cr, 70, 400, W - 140, 210, (0.1, 0.1, 0.11, 0.95), lw=1.4,
             baseline=(0.9, 0.62, 0.05, 0.55))
    txt(cr, "87.5", 70, 626, 12, dim, SANS)
    txt(cr, "108.0", W - 70, 626, 12, dim, SANS, anchor="right")
    cr.set_source_rgba(*ink, 0.9)
    cr.set_line_width(1)
    cr.move_to(70, 650)
    cr.line_to(W - 70, 650)
    cr.stroke()
    # 台表：多栏
    txt(cr, "可 用 频 道（9）", 70, 668, 14, dim, SANS, spacing=3)
    for i, (f, sg) in enumerate(STATIONS):
        c, r = divmod(i, 5)
        x = 70 + c * 300
        y = 700 + r * 40
        cur = f == FREQ
        txt(cr, f, x, y, 24, acc if cur else ink, SANS, "Bold")
        txt(cr, "%d%%" % sg, x + 150, y + 8, 13, dim, SANS)
        if cur:
            cr.set_source_rgba(*acc, 0.9)
            cr.set_line_width(3)
            cr.move_to(x, y + 30)
            cr.line_to(x + 130, y + 30)
            cr.stroke()
    for i, n in enumerate(["上 一 台", "下 一 台", "微 调 −", "微 调 +", "扫 描", "录 音", "设 置"]):
        txt(cr, n, 70 + i * 200, 866, 14, ink, SANS)
    return s


# ----------------------------------------------------------------- 10 SDR 工作台
def m10():
    s, cr = surface()
    bg, panel, ink, dim = (0.07, 0.08, 0.09), (0.10, 0.11, 0.12), (0.85, 0.88, 0.90), (0.50, 0.55, 0.58)
    green = (0.45, 0.95, 0.55)
    cr.set_source_rgb(*bg)
    cr.paint()
    # 顶部工具栏
    rr(cr, 0, 0, W, 52, 0, fill=(0.12, 0.13, 0.14))
    txt(cr, "MT6631 · V4L2 · /dev/radio0", 16, 16, 15, ink, MONO)
    for i, n in enumerate(["Play", "Scan", "Record", "Mute", "Settings"]):
        rr(cr, W - 620 + i * 122, 10, 112, 32, 3, fill=(0.18, 0.19, 0.21), stroke=(0.28, 0.3, 0.32))
        txt(cr, n, W - 620 + i * 122 + 56, 17, 13, ink, MONO, anchor="center")
    # 左：频率 + 台表
    rr(cr, 12, 64, 330, 210, 4, fill=panel)
    txt(cr, "FREQUENCY", 28, 74, 12, dim, MONO)
    txt(cr, FREQ, 24, 96, 74, ink, MONO, "Bold")
    txt(cr, "MHz", 240, 150, 16, dim, MONO)
    txt(cr, "78%  −56 dBm   stereo", 28, 186, 13, green, MONO)
    rr(cr, 12, 286, 330, 520, 4, fill=panel)
    txt(cr, "STATIONS", 28, 296, 12, dim, MONO)
    for i, (f, sg) in enumerate(STATIONS):
        yy = 324 + i * 34
        cur = f == FREQ
        if cur:
            rr(cr, 20, yy - 6, 314, 26, 2, fill=(0.16, 0.20, 0.18))
        txt(cr, f, 28, yy, 15, green if cur else ink, MONO)
        txt(cr, "%d%%" % sg, 328, yy + 2, 11, dim, MONO, anchor="right")
        cr.set_source_rgba(*green, 0.6 if cur else 0.25)
        cr.set_line_width(2)
        cr.move_to(120, yy + 8)
        cr.line_to(120 + 180 * sg / 100.0, yy + 8)
        cr.stroke()
    # 中：频谱 + 瀑布
    rr(cr, 354, 64, W - 366, 330, 4, fill=panel)
    txt(cr, "SPECTRUM   87.5 – 108.0 MHz   RBW 25 kHz", 370, 74, 12, dim, MONO)
    for i in range(1, 11):
        x = 366 + i * (W - 390) / 10.0
        cr.set_source_rgba(*dim, 0.18)
        cr.set_line_width(1)
        cr.move_to(x, 92)
        cr.line_to(x, 384)
        cr.stroke()
        txt(cr, "%.1f" % (87.5 + i * 2.05), x, 388, 11, dim, MONO, anchor="center")
    spectrum(cr, 366, 96, W - 390, 280, (0.55, 0.95, 1.0, 0.95), fill=(0.3, 0.8, 1.0, 0.28),
             lw=1.6, baseline=(1.0, 0.35, 0.35, 0.40))
    rr(cr, 354, 404, W - 366, 200, 4, fill=(0.05, 0.06, 0.07))
    txt(cr, "WATERFALL", 370, 412, 12, dim, MONO)
    for r in range(40):
        for c in range(120):
            v = sig_curve((c * 3 + r * 7) % 200) * (1.0 - r / 55.0)
            if v < 0.18:
                continue
            cr.set_source_rgba(0.2 + 0.8 * v, 0.5 * v, 0.4 + 0.2 * v, 0.85)
            cr.rectangle(366 + c * (W - 400) / 120.0, 428 + r * 4.2,
                         (W - 400) / 120.0 + 0.6, 4.0)
            cr.fill()
    # 右下：电平表 + 控件
    rr(cr, 354, 614, W - 366, 192, 4, fill=panel)
    txt(cr, "SIGNAL / AUDIO", 370, 622, 12, dim, MONO)
    for i in range(30):
        on = i < 23
        col = green if i < 20 else (0.95, 0.8, 0.3)
        cr.set_source_rgba(*col, 0.95 if on else 0.18)
        rr(cr, 370 + i * 26, 646, 20, 18, 2, fill=col if on else (0.2, 0.22, 0.22))
    txt(cr, "RSSI 78%   SNR 21 dB   L  −12.4 dB   R  −12.9 dB", 370, 680, 13, ink, MONO)
    for i, n in enumerate(["◀ prev", "next ▶", "− 10 kHz", "+ 10 kHz", "zoom −", "zoom +",
                           "squelch", "sweep"]):
        rr(cr, 370 + i * 152, 704, 142, 30, 3, fill=(0.18, 0.19, 0.21), stroke=(0.3, 0.32, 0.34))
        txt(cr, n, 370 + i * 152 + 71, 712, 12, ink, MONO, anchor="center")
    rr(cr, 370, 748, 700, 30, 3, fill=(0.05, 0.06, 0.07), stroke=(0.2, 0.22, 0.24))
    txt(cr, "volume  70%", 380, 755, 12, dim, MONO)
    rr(cr, 560, 754, 480, 14, 7, fill=(0.16, 0.17, 0.18))
    rr(cr, 560, 754, 480 * 0.7, 14, 7, fill=green)
    # 底部状态栏
    rr(cr, 0, H - 30, W, 30, 0, fill=(0.12, 0.13, 0.14))
    txt(cr, "PS %s   RT %s   rec off   cpu 18%%" % (PS, RT[:38]), 16, H - 24, 12, dim, MONO)
    return s


RENDERERS = [("军规 HUD（青霓虹）", m01), ("合成波（紫粉网格）", m02),
             ("绿色荧光终端", m03), ("极简白纸", m04),
             ("玻璃拟态", m05), ("霓虹线框", m06),
             ("磁贴仪表盘", m07), ("复古掌机 LCD", m08),
             ("杂志排版", m09), ("SDR 工作台（专业密集）", m10)]


def main():
    out = sys.argv[1] if len(sys.argv) > 1 else "."
    os.makedirs(out, exist_ok=True)
    for i, (name, fn) in enumerate(RENDERERS, 1):
        s, cr = (None, None)
        s = fn()
        cr = cairo.Context(s)
        # 左上角编号 + 名字
        cr.select_font_face("Sans", cairo.FONT_SLANT_NORMAL, cairo.FONT_WEIGHT_BOLD)
        cr.set_font_size(15)
        cr.set_source_rgba(0.0, 0.0, 0.0, 0.55)
        cr.move_to(14, 30)
        cr.show_text("%02d  %s" % (i, name))
        cr.set_source_rgba(1, 1, 1, 0.85)
        cr.move_to(12, 28)
        cr.show_text("%02d  %s" % (i, name))
        path = os.path.join(out, "mock-%02d.png" % i)
        s.write_to_png(path)
        print("生成", path, name)


if __name__ == "__main__":
    main()
