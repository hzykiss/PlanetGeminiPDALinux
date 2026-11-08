#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""gemini-radio —— Gemini（MT6797 + MT6631）FM 收音机的图形界面。

调台/音量/RDS 全走 V4L2 的 ioctl 与 read()；声音这一段交给 gemini-fm-audio
（FM 音频出 CONSYS 内部 I2S，进 AFE 的 Hostless_FM，再从编解码器出声，
通用播放路径到不了那里），所以启动时会拉起那个桥，退出时关掉。

用法：gemini-radio [--freq 91.4] [--no-audio]
"""
import ctypes
import fcntl
import json
import os
import re
import signal
import subprocess
import sys
import threading
import time

import colorsys
import math

import cairo
import gi

gi.require_version("Gdk", "3.0")
gi.require_version("Gtk", "3.0")
gi.require_version("PangoCairo", "1.0")
from gi.repository import Gdk, GLib, Gtk, Pango, PangoCairo  # noqa: E402

RADIO_DEV = "/dev/radio0"
FMIN, FMAX, STEP = 87500, 108000, 100
# 驱动里还没实现 64 MHz 公共 SPI 时钟切换，这九个频点会被拒绝。
BLOCKED = {90900, 91000, 91100, 91200, 103800, 103900, 104000, 104100, 104200}
PRESETS = os.path.expanduser("~/.config/gemini-radio/presets.json")
BRIDGE = "/usr/local/bin/gemini-fm-audio"

# ---- V4L2 ----
NRBITS, TYPEBITS, SIZEBITS, DIRBITS = 8, 8, 14, 2
NRSHIFT = 0
TYPESHIFT = NRSHIFT + NRBITS
SIZESHIFT = TYPESHIFT + TYPEBITS
DIRSHIFT = SIZESHIFT + SIZEBITS
IOC_READ, IOC_WRITE = 2, 1


def _ioc(direction, typ, nr, size):
    return ((direction << DIRSHIFT) | (typ << TYPESHIFT) |
            (nr << NRSHIFT) | (size << SIZESHIFT))


class Tuner(ctypes.Structure):
    _fields_ = [("index", ctypes.c_uint32), ("name", ctypes.c_char * 32),
                ("type", ctypes.c_uint32), ("capability", ctypes.c_uint32),
                ("rangelow", ctypes.c_uint32), ("rangehigh", ctypes.c_uint32),
                ("rxsubchans", ctypes.c_uint32), ("audmode", ctypes.c_uint32),
                ("signal", ctypes.c_int32), ("afc", ctypes.c_int32),
                ("reserved", ctypes.c_uint32 * 4)]


class Frequency(ctypes.Structure):
    _fields_ = [("tuner", ctypes.c_uint32), ("type", ctypes.c_uint32),
                ("frequency", ctypes.c_uint32), ("reserved", ctypes.c_uint32 * 8)]


class Control(ctypes.Structure):
    _fields_ = [("id", ctypes.c_uint32), ("value", ctypes.c_int32)]


VIDIOC_G_TUNER = _ioc(IOC_READ | IOC_WRITE, ord('V'), 29, ctypes.sizeof(Tuner))
VIDIOC_S_TUNER = _ioc(IOC_WRITE, ord('V'), 30, ctypes.sizeof(Tuner))
VIDIOC_G_FREQUENCY = _ioc(IOC_READ | IOC_WRITE, ord('V'), 56, ctypes.sizeof(Frequency))
VIDIOC_S_FREQUENCY = _ioc(IOC_WRITE, ord('V'), 57, ctypes.sizeof(Frequency))
VIDIOC_G_CTRL = _ioc(IOC_READ | IOC_WRITE, ord('V'), 27, ctypes.sizeof(Control))
VIDIOC_S_CTRL = _ioc(IOC_READ | IOC_WRITE, ord('V'), 28, ctypes.sizeof(Control))
V4L2_TUNER_RADIO = 1
# V4L2_CID_BASE = 0x00980900：AUDIO_VOLUME = BASE+5、AUDIO_MUTE = BASE+9。
# （以前写成 ...27/...00，设备上根本没有这两个控件，ioctl 一律 EINVAL ——
#  所以老界面的音量滑块其实从来没生效，调谐器一直是驱动默认的 15=最大。）
CID_AUDIO_VOLUME = 0x00980905
CID_AUDIO_MUTE = 0x00980909
TUNER_SUB_STEREO = 0x0002
TUNER_MODE_MONO, TUNER_MODE_STEREO = 1, 2
RDS_BLOCK_ERROR = 0x80


class Radio:
    def __init__(self):
        self.fd = os.open(RADIO_DEV, os.O_RDWR | os.O_NONBLOCK)
        self.freq = 91400
        self.ps, self.rt = "", ""
        self.pi, self.pty = 0, -1
        self._blocks = {}
        self._volume = 15      # 音量交给系统（PipeWire/ALSA），调谐器侧放到最大
        self.muted = False

    def close(self):
        if self.fd is not None:
            os.close(self.fd)
            self.fd = None

    def _tuner(self):
        t = Tuner()
        t.index, t.type = 0, V4L2_TUNER_RADIO
        fcntl.ioctl(self.fd, VIDIOC_G_TUNER, t)
        return t

    def signal(self):
        return self._tuner().signal

    def read_freq(self):
        """别的程序（比如命令行的 fm）改了频率也能读回来。"""
        f = Frequency()
        f.tuner, f.type = 0, V4L2_TUNER_RADIO
        fcntl.ioctl(self.fd, VIDIOC_G_FREQUENCY, f)
        return int(round(f.frequency / 16.0))

    def stereo(self):
        return bool(self._tuner().rxsubchans & TUNER_SUB_STEREO)

    def tune(self, khz):
        khz = max(FMIN, min(FMAX, int(khz)))
        f = Frequency()
        f.tuner, f.type = 0, V4L2_TUNER_RADIO
        f.frequency = khz * 16  # V4L2_TUNER_CAP_LOW：每 kHz 16 份
        fcntl.ioctl(self.fd, VIDIOC_S_FREQUENCY, f)
        self.freq = khz
        self.ps = self.rt = ""
        self.pi, self.pty = 0, -1
        self._blocks.clear()

    def volume(self):
        # 驱动的音量是 write-only（V4L2 control 框架没实现 g_ctrl，读会 EINVAL），
        # 所以自己记住这个值。
        return self._volume

    def set_volume(self, v):
        c = Control()
        c.id, c.value = CID_AUDIO_VOLUME, max(0, min(15, int(v)))
        try:
            fcntl.ioctl(self.fd, VIDIOC_S_CTRL, c)
        except OSError:
            return
        self._volume = c.value

    def set_mute(self, on):
        """暂停/继续：用 V4L2 静音位，调谐器和链路都保持运行。"""
        c = Control()
        c.id, c.value = CID_AUDIO_MUTE, 1 if on else 0
        fcntl.ioctl(self.fd, VIDIOC_S_CTRL, c)
        self.muted = bool(on)

    def audmode(self, mono):
        t = Tuner()
        t.index, t.type = 0, V4L2_TUNER_RADIO
        t.audmode = TUNER_MODE_MONO if mono else TUNER_MODE_STEREO
        fcntl.ioctl(self.fd, VIDIOC_S_TUNER, t)

    def poll_rds(self):
        """read() 每次给一个 3 字节块，凑齐一组解 PS/RT。"""
        try:
            data = os.read(self.fd, 3 * 32)
        except BlockingIOError:
            return
        if not data:
            return
        for i in range(0, len(data) - 2, 3):
            lsb, msb, blk = data[i], data[i + 1], data[i + 2]
            idx = blk & 0x7
            if blk & RDS_BLOCK_ERROR or idx > 4:
                continue
            self._blocks[idx] = (msb << 8) | lsb
            if idx != 4:
                continue
            b = self._blocks
            self.pi = b[0]
            self.pty = (b[1] >> 5) & 0x1F
            group = (b[1] >> 12) & 0xF
            if group == 0:
                seg = b[1] & 3
                ps = list(self.ps.ljust(8))
                ps[seg * 2], ps[seg * 2 + 1] = chr(b[3] >> 8), chr(b[3] & 0xFF)
                self.ps = "".join(ps)
            elif group == 2:
                seg = b[1] & 0xF
                rt = list(self.rt.ljust(64))
                rt[seg * 4:seg * 4 + 4] = [chr(b[2] >> 8), chr(b[2] & 0xFF),
                                           chr(b[3] >> 8), chr(b[3] & 0xFF)]
                self.rt = "".join(rt)


PTY_NAMES = ["未定义", "新闻", "时事", "信息", "体育", "教育", "戏剧", "文化",
             "科学", "综艺", "流行音乐", "摇滚", "轻音乐", "古典", "其他音乐", "天气",
             "财经", "儿童", "社会", "宗教", "热线", "旅行", "休闲", "爵士",
             "乡村", "民族", "老歌", "民谣", "怀旧", "语言", "纪录片", "测试"]

STATIONS = os.path.expanduser("~/.config/gemini-radio/stations.json")
SPECTRUM = os.path.expanduser("~/.config/gemini-radio/spectrum.json")
THEME = os.path.expanduser("~/.config/gemini-radio/theme.json")
# 两块"屏幕"的默认底色（黑白界面里唯一的彩色区域，用户可改）
DEFAULT_THEME = {"lcd": "#b9e34d", "meter": "#deddd6", "ui": "dark",
                "squelch": -92.0, "gain": 24.0, "spec": "line"}
# 射频频谱的画法：曲线 = SDR++ 那种趋势线（填充 + 峰值保持），柱状 = 频谱仪
SPEC_STYLES = (("line", "曲线"), ("bars", "柱状"))
FINE = 10            # 微调步进：10 kHz = 0.01 MHz（驱动的最小可信步长）
SETTLE = 0.13        # 搜台每一步的驻留时间（秒）
SCAN_THR_MIN = 14000  # 信号下限（65535 满格），低于它的频点一律不算可用台

# 驱动 radio-mt6797 的 g_tuner 把 dBm 线性映射到 0..65535：
#   signal = clamp(dbm + 111, 0, 60) * 65535 / 60
# 所以这两个互换算才能把频谱画成真正的 dB 刻度（SDR++ 那种）。
DBM_MIN, DBM_MAX = -111.0, -51.0


def sig_dbm(sig):
    return sig / 65535.0 * 60.0 - 111.0


def dbm_sig(dbm):
    return max(0.0, min(65535.0, (dbm + 111.0) / 60.0 * 65535.0))


def clean(text):
    return "".join(c if 0x20 <= ord(c) <= 0x7E else " " for c in text).strip()


def hex_rgb(value, fallback=(0.72, 0.89, 0.30)):
    """'#rrggbb' -> (r, g, b) 0..1。"""
    try:
        v = value.lstrip("#")
        if len(v) == 3:
            v = "".join(c * 2 for c in v)
        return tuple(int(v[i:i + 2], 16) / 255.0 for i in (0, 2, 4))
    except (ValueError, AttributeError, IndexError):
        return fallback


def rgb_hex(rgb):
    return "#%02x%02x%02x" % tuple(max(0, min(255, int(round(c * 255)))) for c in rgb)


def ink_for(rgb):
    """底色上该用深墨还是浅墨——决定屏幕里文字颜色，保证对比度。"""
    lum = 0.2126 * rgb[0] + 0.7152 * rgb[1] + 0.0722 * rgb[2]
    return (0.04, 0.04, 0.04) if lum > 0.5 else (0.96, 0.96, 0.96)


def mhz(khz):
    return "%.2f" % (khz / 1000.0)


def load_json(path, default):
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except Exception:
        return default


def save_json(path, data):
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        tmp = path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(data, f, ensure_ascii=False, indent=2)
        os.replace(tmp, path)
    except OSError:
        pass


# 界面（除两块屏之外）只有两套配色：普通=白底黑字，深色=黑底白字。
PALETTE = {
    "dark": dict(window="#0e0e0e", panel="#161616", ink="#ececec", dim="#8a8a8a",
                 line="#3a3a3a", btn="#1b1b1b", btn_ink="#ececec", btn_hover="#262626",
                 btn_fn="#171717", btn_on="#2f2f2f", btn_on_ink="#ffffff",
                 entry="#141414", grid=(0.45, 0.45, 0.45),
                 bar=(0.93, 0.93, 0.93), knob_face=(0.14, 0.14, 0.14),
                 knob_ring=(0.55, 0.55, 0.55), slot=(0.05, 0.05, 0.05)),
    "light": dict(window="#f4f4f2", panel="#ffffff", ink="#141414", dim="#5f5f5f",
                  line="#c8c8c4", btn="#ffffff", btn_ink="#141414", btn_hover="#eaeae6",
                  btn_fn="#f0f0ec", btn_on="#dcdcd6", btn_on_ink="#101010",
                  entry="#ffffff", grid=(0.62, 0.62, 0.62),
                  bar=(0.22, 0.22, 0.22), knob_face=(0.86, 0.86, 0.86),
                  knob_ring=(0.45, 0.45, 0.45), slot=(0.62, 0.62, 0.60)),
}


def build_css(ui):
    p = PALETTE.get(ui, PALETTE["dark"])
    return """
window { background-color: %(window)s; }
.lcd { background-color: %(panel)s; border-radius: 10px; }
panel, .body { background-color: %(panel)s; border-radius: 12px; }
button {
    background-image: none; background-color: %(btn)s; color: %(btn_ink)s;
    border: 1px solid %(line)s; border-radius: 7px;
    font-family: monospace; font-size: 21px; font-weight: bold;
    min-height: 62px; padding: 2px 4px;
}
button:hover { background-color: %(btn_hover)s; border-color: %(dim)s; }
button.fn { font-size: 17px; min-height: 52px; color: %(dim)s;
            background-color: %(btn_fn)s; }
button.fn:checked, button.fn:checked label, togglebutton.fn:checked,
togglebutton.fn:checked label {
    background-image: none; background-color: %(btn_on)s; color: %(btn_on_ink)s;
    border-color: %(ink)s; }
button.fn:checked { border-width: 2px; }
entry { background-color: %(entry)s; color: %(ink)s; border: 1px solid %(line)s;
        border-radius: 6px; font-family: monospace; font-size: 20px; min-height: 44px; }
label.tag { color: %(dim)s; font-family: monospace; font-size: 13px; }
scale trough { background-color: %(entry)s; border: 1px solid %(line)s;
               border-radius: 6px; min-height: 14px; }
scale trough highlight, scale highlight { background-color: %(dim)s;
               background-image: none; border-radius: 6px; }
scale slider { background-color: %(ink)s; background-image: none; border: none;
               border-radius: 9px; min-width: 18px; min-height: 18px; }
window.dialog, window.dialog.background, dialog, dialog.background {
    background-color: %(panel)s; color: %(ink)s; }
window.dialog label, dialog label { color: %(ink)s; }
window.dialog button, dialog button {
    background-image: none; background-color: %(btn)s; color: %(btn_ink)s;
    border: 1px solid %(line)s; border-radius: 6px; }
window.dialog button:hover, dialog button:hover { background-color: %(btn_hover)s; }
combobox button { font-size: 16px; min-height: 44px; color: %(dim)s; }
list, listbox, row { background-color: %(panel)s; color: %(ink)s; }
listbox row { border-bottom: 1px solid %(line)s; }
listbox row:hover { background-color: %(btn_hover)s; }
listbox row:selected { background-color: %(btn_on)s; color: %(btn_on_ink)s; }
.stfreq { font-family: monospace; font-size: 21px; font-weight: bold; color: %(ink)s; }
.gval { font-family: monospace; font-size: 20px; font-weight: bold; color: %(ink)s; }
button.tiny { min-height: 30px; font-size: 15px; padding: 0 4px; }
button.tiny:checked, button.tiny:checked label { min-height: 30px; }
.stname { font-family: monospace; font-size: 15px; color: %(dim)s; }
.stalias { font-family: monospace; font-size: 15px; min-height: 30px; padding: 0 6px;
           background-color: %(entry)s; color: %(ink)s; border: 1px solid %(line)s;
           border-radius: 5px; }
listbox row.cur .stfreq { color: %(btn_on_ink)s; }
""" % p


# ---------------------------------------------------------------- 绘图小工具
def rounded(cr, x, y, w, h, r):
    cr.new_sub_path()
    cr.arc(x + w - r, y + r, r, -3.1415926535 / 2, 0)
    cr.arc(x + w - r, y + h - r, r, 0, 3.1415926535 / 2)
    cr.arc(x + r, y + h - r, r, 3.1415926535 / 2, 3.1415926535)
    cr.arc(x + r, y + r, r, 3.1415926535, 3 * 3.1415926535 / 2)
    cr.close_path()


def text(cr, s, x, y, size, color, weight=2, family="monospace", anchor="left"):
    """weight: 1=normal 2=bold；anchor: left/center/right。返回宽度。"""
    layout = PangoCairo.create_layout(cr)
    desc = Pango.FontDescription()
    desc.set_family(family)
    desc.set_absolute_size(size * Pango.SCALE)
    desc.set_weight(Pango.Weight.BOLD if weight == 2 else Pango.Weight.NORMAL)
    layout.set_font_description(desc)
    layout.set_text(s, -1)
    w, _h = layout.get_pixel_size()
    if anchor == "center":
        x -= w / 2
    elif anchor == "right":
        x -= w
    cr.set_source_rgb(*color)
    cr.move_to(x, y)
    PangoCairo.show_layout(cr, layout)
    return w


# ---------------------------------------------------------------- LCD 面板
class LCD(Gtk.DrawingArea):
    """主显示屏（参考手持机的 LCD）：底色可在设置里换，文字自动取对比色。"""

    def __init__(self, app):
        super().__init__()
        self.app = app
        self.set_size_request(-1, 240)
        self.connect("draw", self.on_draw)

    def on_draw(self, _w, cr):
        a = self.app
        W = self.get_allocated_width()
        H = self.get_allocated_height()
        k = H / 300.0                      # 面板高度按比例缩放（不同窗口高度都能看）
        bg = a.lcd_rgb()
        ink = ink_for(bg)
        dim = tuple(c * 0.55 + b * 0.45 for c, b in zip(ink, bg))

        cr.set_source_rgb(0.06, 0.06, 0.06)
        rounded(cr, 0, 0, W, H, 12)
        cr.fill()
        cr.set_source_rgb(*bg)
        rounded(cr, 6, 6, W - 12, H - 12, 9)
        cr.fill()
        cr.set_source_rgba(*ink, 0.045)
        for yy in range(10, H - 10, 4):
            cr.rectangle(8, yy, W - 16, 1)
        cr.fill()

        x0, y0 = 26, 20 * k
        mode = "STEREO" if getattr(a, "stereo", False) else "MONO"
        text(cr, "FM", x0, y0, 20 * k, ink)
        text(cr, mode, x0 + 52 * k, y0, 20 * k, ink)
        text(cr, "STEP 10kHz", W / 2, y0, 17 * k, ink, anchor="center")
        n = len(a.stations)
        idx = a.station_index() + 1 if n else 0
        text(cr, "CH %d/%d" % (idx, n), W - x0, y0, 20 * k, ink, anchor="right")

        f = a.radio.freq / 1000.0
        text(cr, "%.2f" % f, W / 2 - 40 * k, y0 + 34 * k, 132 * k, ink, anchor="right")
        text(cr, "MHz", W / 2 - 30 * k, y0 + 118 * k, 30 * k, ink)

        cr.set_source_rgba(*ink, 0.75)
        cr.set_line_width(max(2, 3 * k))
        cr.move_to(x0, y0 + 190 * k)
        cr.line_to(W - x0, y0 + 190 * k)
        cr.stroke()

        ps = clean(a.radio.ps) or (a.station_name() or "")
        text(cr, ps or "----", x0, y0 + 202 * k, 40 * k, ink)
        rt = clean(a.radio.rt)
        if rt:
            text(cr, rt[:56], x0, y0 + 246 * k, 19 * k, dim, weight=1)

        hint = a.hint or ""
        if a.scanning:
            pct = int(100 * a.scan_pos[0] / max(1, a.scan_pos[1]))
            text(cr, "扫描中 %d%%  %.1fMHz" % (pct, a.scan_pos[2] / 1000.0),
                 W - x0, y0 + 246 * k, 19 * k, ink, anchor="right")
            cr.set_source_rgb(*ink)
            rounded(cr, x0, H - 34 * k, (W - 2 * x0) * pct / 100.0, 10 * k, 5 * k)
            cr.fill()
        elif hint:
            text(cr, hint[:46], W - x0, y0 + 246 * k, 18 * k, dim, anchor="right", weight=1)
        text(cr, "SIG %d%%" % int(100 * a.signal / 65535.0), x0 + 210 * k, y0 + 202 * k,
             22 * k, dim, weight=1)


# ---------------------------------------------------------------- 指针 S 表
class SMeter(Gtk.DrawingArea):
    """参考图上那圈绿/黄/红刻度和指针。"""

    def __init__(self, app):
        super().__init__()
        self.app = app
        self.set_size_request(-1, 186)
        self.connect("draw", self.on_draw)

    def on_draw(self, _w, cr):
        W = self.get_allocated_width()
        H = self.get_allocated_height()
        bg = self.app.meter_rgb()
        ink = ink_for(bg)

        cr.set_source_rgb(0.06, 0.06, 0.06)
        rounded(cr, 0, 0, W, H, 12)
        cr.fill()
        cr.set_source_rgb(*bg)
        rounded(cr, 5, 5, W - 10, H - 10, 9)
        cr.fill()

        cx, cy = W / 2, H * 0.92
        r = min(W * 0.42, H * 0.72)
        # cairo 的 y 轴朝下，所以"向上开口"要用负角（-0.82π → -0.18π，递增）
        a0, a1 = -math.pi * 0.82, -math.pi * 0.18

        def ang(frac):
            return a0 + (a1 - a0) * frac

        # 刻度带：三段不同透明度，信号越强越实（保持黑白）
        cr.set_line_cap(cairo.LINE_CAP_ROUND)
        for lo, hi, alpha in ((0.00, 0.55, 0.28), (0.55, 0.80, 0.55), (0.80, 1.00, 0.95)):
            cr.set_source_rgba(*ink, alpha)
            cr.set_line_width(14)
            cr.arc(cx, cy, r, ang(lo), ang(hi))
            cr.stroke()

        cr.set_source_rgba(*ink, 0.55)
        for i in range(11):
            t = ang(i / 10.0)
            r1 = r - 14
            r2 = r - (24 if i % 5 == 0 else 19)
            cr.set_line_width(2 if i % 5 else 3)
            cr.move_to(cx + r1 * math.cos(t), cy + r1 * math.sin(t))
            cr.line_to(cx + r2 * math.cos(t), cy + r2 * math.sin(t))
            cr.stroke()

        frac = max(0.0, min(1.0, self.app.signal / 65535.0))
        t = ang(frac)
        cr.set_source_rgb(*ink)
        cr.set_line_width(4)
        cr.move_to(cx, cy)
        cr.line_to(cx + (r - 30) * math.cos(t), cy + (r - 30) * math.sin(t))
        cr.stroke()
        cr.arc(cx, cy, 8, 0, 2 * math.pi)
        cr.fill()

        text(cr, "信号", 16, 12, 15, ink, weight=2)
        text(cr, "%d" % int(self.app.signal), 16, 30, 24, ink)
        text(cr, "立体声" if getattr(self.app, "stereo", False) else "单声道",
             W - 16, 12, 15, ink, weight=2, anchor="right")
        text(cr, "RSSI", W - 16, 32, 17,
             tuple(c * 0.6 + b * 0.4 for c, b in zip(ink, bg)), anchor="right")


# ---------------------------------------------------------------- 调谐旋钮
class Knob(Gtk.DrawingArea):
    """音量旋钮（原来是微调旋钮，功能改成"独立音量"）。

    点左半边 -5%、右半边 +5%，滚轮 ±2%；音量走系统混音器（wpctl），
    和调谐器的音量是两条独立通路。
    """

    def __init__(self, app):
        super().__init__()
        self.app = app
        self.set_size_request(-1, 168)
        self.add_events(Gdk.EventMask.BUTTON_PRESS_MASK |
                        Gdk.EventMask.SCROLL_MASK)
        self.connect("draw", self.on_draw)
        self.connect("button-press-event", self.on_click)
        self.connect("scroll-event", self.on_scroll)

    def on_scroll(self, _w, ev):
        if ev.direction == 0:
            self.app.adjust_volume(+2)
        elif ev.direction == 1:
            self.app.adjust_volume(-2)
        return True

    def on_click(self, _w, ev):
        W = self.get_allocated_width()
        self.app.adjust_volume(-5 if ev.x < W / 2 else +5)
        return True

    def on_draw(self, _w, cr):
        W = self.get_allocated_width()
        H = self.get_allocated_height()
        cx, cy = W / 2, H / 2 + 6
        r = min(W, H) * 0.40
        app = self.app
        cr.set_source_rgb(*app.pal_hex("panel"))
        cr.arc(cx, cy, r + 12, 0, 2 * math.pi)
        cr.fill()
        cr.set_source_rgb(*app.pal_hex("knob_ring"))
        cr.set_line_width(2)
        cr.arc(cx, cy, r + 6, 0, 2 * math.pi)
        cr.stroke()
        # 滚花
        cr.set_source_rgb(*app.pal_hex("grid"))
        cr.set_line_width(3)
        for i in range(64):
            a = 2 * math.pi * i / 64
            cr.move_to(cx + (r - 2) * math.cos(a), cy + (r - 2) * math.sin(a))
            cr.line_to(cx + (r + 5) * math.cos(a), cy + (r + 5) * math.sin(a))
        cr.stroke()
        face = app.pal_hex("knob_face")
        cr.set_source_rgb(*face)
        cr.arc(cx, cy, r - 4, 0, 2 * math.pi)
        cr.fill()
        cr.set_source_rgb(*[min(1.0, c * 1.35) for c in face])
        cr.arc(cx, cy, r - 16, 0, 2 * math.pi)
        cr.fill()

        # 音量弧：从左下到右下，指针指向当前音量
        vol = max(0.0, min(1.0, app.volume / 100.0))
        a0, a1 = -math.pi * 0.82, -math.pi * 0.18
        ink = app.pal_hex("ink")
        cr.set_line_cap(cairo.LINE_CAP_ROUND)
        cr.set_source_rgba(*ink, 0.22)
        cr.set_line_width(8)
        cr.arc(cx, cy, r - 6, a0, a1)
        cr.stroke()
        cr.set_source_rgba(*ink, 0.95)
        cr.arc(cx, cy, r - 6, a0, a0 + (a1 - a0) * vol)
        cr.stroke()
        ang = a0 + (a1 - a0) * vol
        cr.set_source_rgb(*ink)
        cr.set_line_width(4)
        cr.move_to(cx, cy)
        cr.line_to(cx + (r - 24) * math.cos(ang), cy + (r - 24) * math.sin(ang))
        cr.stroke()
        cr.arc(cx, cy, 7, 0, 2 * math.pi)
        cr.fill()
        text(cr, "%d%%" % app.volume, cx, cy - r - 2, 16, ink, weight=2, anchor="center")
        dim = app.pal_hex("dim")
        text(cr, "◀ 音量", cx - r - 2, cy + 40, 15, dim, weight=1)
        text(cr, "音量 ▶", cx + r + 2, cy + 40, 15, dim, weight=1, anchor="right")
        text(cr, "点左右半边 / 滚轮", cx, cy + r + 30, 13, dim, weight=1, anchor="center")


# ---------------------------------------------------------------- 频谱坐标轴
class Spectrum(Gtk.DrawingArea):
    """横向频谱：显示每个频点的信号强度，点一下跳到那个频率。

    底部另有缩放条（拖动）和 − / + 按钮；直接在图上左右拖动可以平移，
    滚轮围绕光标缩放。默认显示全段 87.5–108.0 MHz。
    """

    MIN_SPAN = 400       # 最小窗口 0.4 MHz
    H = 220

    def __init__(self, app):
        super().__init__()
        self.app = app
        self.set_size_request(-1, self.H)
        self.set_can_focus(False)
        self.add_events(Gdk.EventMask.BUTTON_PRESS_MASK |
                        Gdk.EventMask.BUTTON_RELEASE_MASK |
                        Gdk.EventMask.POINTER_MOTION_MASK |
                        Gdk.EventMask.SCROLL_MASK)
        self._drag_x = None
        self._drag_moved = False
        self.connect("draw", self.on_draw)
        self.connect("button-press-event", self.on_press)
        self.connect("motion-notify-event", self.on_motion)
        self.connect("button-release-event", self.on_release)
        self.connect("scroll-event", self.on_scroll)

    # ---- 坐标换算
    def x_of(self, khz, w=None):
        w = w or self.get_allocated_width()
        lo, hi = self.app.span
        return (khz - lo) / max(1, hi - lo) * (w - 2 * self.pad())

    def khz_of(self, x, w=None):
        w = w or self.get_allocated_width()
        lo, hi = self.app.span
        frac = (x - self.pad()) / max(1.0, w - 2 * self.pad())
        return lo + frac * (hi - lo)

    @staticmethod
    def pad():
        return 46

    # ---- 交互
    def on_scroll(self, _w, ev):
        w = self.get_allocated_width()
        center = self.khz_of(ev.x, w)
        step = 1.15 if ev.direction == 1 else 1 / 1.15   # DOWN 缩小窗口=放大
        self.app.zoom_to(center, (self.app.span[1] - self.app.span[0]) * step)
        return True

    def on_press(self, _w, ev):
        if ev.type == Gdk.EventType._2BUTTON_PRESS:
            self.app.zoom_reset()
            self.app.sync_zoom_scale()
            self._drag_x = None
            return True
        self._drag_x = ev.x
        self._drag_moved = False
        return True

    def on_motion(self, _w, ev):
        if self._drag_x is None:
            return False
        dx = ev.x - self._drag_x
        if abs(dx) > 6:
            self._drag_moved = True
        if self._drag_moved:
            w = self.get_allocated_width()
            lo, hi = self.app.span
            shift = -dx / max(1.0, w - 2 * self.pad()) * (hi - lo)
            self.app.set_span(lo + shift, hi + shift)
            self._drag_x = ev.x
        return True

    def on_release(self, _w, ev):
        moved = self._drag_moved
        self._drag_x = None
        self._drag_moved = False
        if not moved:
            khz = int(round(self.khz_of(ev.x) / 10.0)) * 10
            self.app.tune(max(FMIN, min(FMAX, khz)))
        return True

    @staticmethod
    def _trace_path(cr, seg):
        """用二次贝塞尔把折线抹平，像 SDR++ 的频谱轨迹。"""
        n = len(seg)
        cr.move_to(seg[0][0], seg[0][1])
        if n == 2:
            cr.line_to(seg[1][0], seg[1][1])
            return
        for i in range(1, n - 1):
            cx, cy = seg[i]
            nx, ny = seg[i + 1]
            cr.curve_to(cx, cy, cx, cy, (cx + nx) / 2, (cy + ny) / 2)
        cr.line_to(seg[-1][0], seg[-1][1])

    def _draw_trace(self, cr, seg, bot, strong, a):
        """一段趋势线：先填到底部，再描线。strong=False 时用很淡的颜色。"""
        if strong:
            col = a.pal_hex("ink")
            fill_a = 0.16
            line_a = 0.92
        else:
            col = a.pal_hex("dim")
            fill_a = 0.05
            line_a = 0.28
        cr.set_source_rgba(col[0], col[1], col[2], fill_a)
        cr.move_to(seg[0][0], bot)
        cr.line_to(seg[0][0], seg[0][1])
        self._trace_path(cr, seg)
        cr.line_to(seg[-1][0], bot)
        cr.close_path()
        cr.fill()
        cr.set_source_rgba(col[0], col[1], col[2], line_a)
        cr.set_line_width(2.0 if strong else 1.2)
        self._trace_path(cr, seg)
        cr.stroke()

    # ---- 绘制
    def on_draw(self, _w, cr):
        a = self.app
        W = self.get_allocated_width()
        H = self.get_allocated_height()
        pad = self.pad()
        top, bot = 10, H - 26
        lo, hi = a.span
        cr.set_source_rgb(*a.pal_hex("panel"))
        rounded(cr, 0, 0, W, H, 10)
        cr.fill()
        cr.set_source_rgb(*a.pal_hex("line"))
        rounded(cr, 0.5, 0.5, W - 1, H - 1, 10)
        cr.set_line_width(1)
        cr.stroke()

        # 网格与刻度：窗口越窄刻度越细
        span = hi - lo
        if span > 12000:
            tick = 1000
        elif span > 4000:
            tick = 500
        elif span > 1500:
            tick = 200
        else:
            tick = 100
        f = (lo // tick) * tick
        cr.set_line_width(1)
        while f <= hi:
            if f >= lo:
                x = self.x_of(f, W) + pad
                g = a.pal("grid")
                cr.set_source_rgba(g[0], g[1], g[2], 0.30)
                cr.move_to(x, top)
                cr.line_to(x, bot)
                if tick >= 200 or (f % 500) == 0:
                    text(cr, "%.1f" % (f / 1000.0), x, bot + 4, 12,
                         a.pal_hex("dim"), weight=1, anchor="center")
            f += tick

        # 频谱柱状图（dB 刻度：底 = 显示下限，顶 = -51 dBm）
        pts = sorted((fr, sig) for fr, sig in a.spectrum.items()
                     if lo - 200 <= fr <= hi + 200)
        fl = a.display_floor()          # 显示下限 dBm（由"增益"决定）
        sq = a.squelch_db()             # 门限 dBm
        vspan = max(1.0, DBM_MAX - fl)

        def y_of(dbm):
            frac = (dbm - fl) / vspan
            return bot - max(0.0, min(1.0, frac)) * (bot - top)

        if pts:
            style = a.theme.get("spec", "line")
            if style == "bars":
                bw = max(1.5, (W - 2 * pad) / max(1, len(pts)) * 0.86)
                b = a.pal("bar")
                for strong in (False, True):
                    for fr, sig in pts:
                        dbm = sig_dbm(sig)
                        if (dbm >= sq) != strong:
                            continue
                        cr.set_source_rgba(b[0], b[1], b[2], 0.88 if strong else 0.10)
                        x = self.x_of(fr, W) + pad
                        y = y_of(dbm)
                        cr.rectangle(x - bw / 2, y, bw, bot - y)
                    cr.fill()
            else:
                # SDR++ 风格：趋势线 + 底部渐变填充 + 峰值保持
                xy = [(self.x_of(fr, W) + pad, y_of(sig_dbm(sig))) for fr, sig in pts]
                # 门限以下先整段淡画一遍，让噪声底有形状但不抢眼
                cr.set_source_rgba(*a.pal_hex("dim"), 0.30)
                cr.set_line_width(1.4)
                self._trace_path(cr, xy)
                cr.stroke()
                # 门限以上：填充 + 亮线
                for strong in (False, True):
                    seg = []
                    for (fr, sig), (x, y) in zip(pts, xy):
                        if (sig_dbm(sig) >= sq) == strong:
                            seg.append((x, y))
                        else:
                            if len(seg) > 1:
                                self._draw_trace(cr, seg, bot, strong, a)
                            seg = []
                    if len(seg) > 1:
                        self._draw_trace(cr, seg, bot, strong, a)
                # 峰值保持（慢慢衰减的细线）
                peak = getattr(a, "peak", None)
                if peak:
                    pk = [(self.x_of(fr, W) + pad, y_of(sig_dbm(peak[fr])))
                          for fr, _sig in pts if fr in peak]
                    if len(pk) > 1:
                        cr.set_source_rgba(*a.pal_hex("ink"), 0.45)
                        cr.set_line_width(1.2)
                        cr.set_dash([4, 4])
                        cr.move_to(pk[0][0], pk[0][1])
                        for x, y in pk[1:]:
                            cr.line_to(x, y)
                        cr.stroke()
                        cr.set_dash([])

        # 门限线（SDR++ 的 squelch 线）
        sy = y_of(sq)
        cr.set_source_rgba(1.0, 0.85, 0.25, 0.75)
        cr.set_line_width(1.5)
        cr.set_dash([6, 5])
        cr.move_to(pad, sy)
        cr.line_to(W - pad, sy)
        cr.stroke()
        cr.set_dash([])
        text(cr, "门限 %.0f" % sq, W - pad - 4, sy - 6, 12,
             (1.0, 0.85, 0.25), weight=1, anchor="right")
        text(cr, "窗口 %d kHz · 拖动平移 / 滚轮缩放 / 双击复位" % (hi - lo),
             W - pad - 4, top + 12, 12, a.pal_hex("dim"), weight=1, anchor="right")

        # 可用频道的小旗标
        for st in a.stations:
            if lo <= st["freq"] <= hi:
                x = self.x_of(st["freq"], W) + pad
                k = a.pal_hex("ink")
                cr.set_source_rgba(k[0], k[1], k[2], 0.85)
                cr.rectangle(x - 2, top - 2, 4, 8)
                cr.fill()

        # 当前频率指针
        if lo <= a.radio.freq <= hi:
            x = self.x_of(a.radio.freq, W) + pad
            cr.set_source_rgb(*a.pal_hex("ink"))
            cr.set_line_width(2)
            cr.move_to(x, top)
            cr.line_to(x, bot)
            cr.stroke()
            cr.move_to(x - 6, top)
            cr.line_to(x + 6, top)
            cr.line_to(x, top + 9)
            cr.close_path()
            cr.fill()

        # 左侧单位与范围
        text(cr, "MHz", 8, top - 2, 13, a.pal_hex("dim"), weight=1)
        text(cr, "%.1f–%.1f" % (lo / 1000.0, hi / 1000.0), 8, bot - 14, 12,
             a.pal_hex("dim"), weight=1)
        text(cr, "-51", 8, top + 12, 11, a.pal_hex("dim"), weight=1)
        text(cr, "%.0f" % a.display_floor(), 8, bot - 30, 11, a.pal_hex("dim"), weight=1)
        if not pts:
            text(cr, "还没有频谱数据，点“扫描存台”", W / 2, (top + bot) / 2 - 8, 16,
                 a.pal_hex("dim"), weight=1, anchor="center")


# ---------------------------------------------------------------- 瀑布图
class Waterfall(Gtk.DrawingArea):
    """SDR++ 那种瀑布图：把每一遍频谱扫描压成一行，越新越靠下。

    数据源就是 app.spectrum（扫描/实时扫描写进来的 dBm 采样）。颜色用
    SDR++ 常见的黑→蓝→青→绿→黄→红的映射，门限以下压成黑，看起来干净。
    """

    H = 92
    ROWS = 90                  # 保留多少行历史
    COLS = 256                 # 每行重采样到多少列（画起来快）

    def __init__(self, app):
        super().__init__()
        self.app = app
        self.set_size_request(-1, self.H)
        self.rows = []               # 每行 = bytes(COLS*4) ARGB
        self.hist_span = None
        self.connect("draw", self.on_draw)

    def push_row(self, lo, hi):
        """按当前窗口把 app.spectrum 采样成一行，压进历史。"""
        pts = sorted((f, v) for f, v in self.app.spectrum.items() if lo <= f <= hi)
        if not pts:
            return
        sq = self.app.squelch_db()
        fl = self.app.display_floor()
        span = max(1.0, DBM_MAX - fl)
        row = bytearray(self.COLS * 4)
        # 频率 -> 列：用采样点插值，保证不同缩放都能画满
        n = len(pts)
        step = max(1, (hi - lo) / float(self.COLS))
        for c in range(self.COLS):
            f = lo + c * step
            # 二分找最近的采样点
            k = min(n - 1, max(0, int((f - pts[0][0]) / max(1.0, (pts[-1][0] - pts[0][0]) or 1) * (n - 1))))
            dbm = sig_dbm(pts[k][1])
            if dbm < sq:
                col = (0, 0, 0)
            else:
                t = max(0.0, min(1.0, (dbm - fl) / span))
                col = WATERFALL_COLORS[min(len(WATERFALL_COLORS) - 1,
                                           int(t * (len(WATERFALL_COLORS) - 1)))]
            o = c * 4
            row[o] = col[2]
            row[o + 1] = col[1]
            row[o + 2] = col[0]
            row[o + 3] = 0xFF
        self.hist_span = (lo, hi)
        self.rows.append(bytes(row))
        if len(self.rows) > self.ROWS:
            del self.rows[0]

    def on_draw(self, _w, cr):
        a = self.app
        W = self.get_allocated_width()
        H = self.get_allocated_height()
        cr.set_source_rgb(*a.pal_hex("panel"))
        rounded(cr, 0, 0, W, H, 10)
        cr.fill()
        pad = 46
        if not self.rows:
            text(cr, "瀑布：点「扫描存台」或开「实时瀑布」开始积累", W / 2,
                 H / 2 - 6, 15, a.pal_hex("dim"), weight=1, anchor="center")
            return
        n = len(self.rows)
        rh = (H - 12) / float(self.ROWS)
        for i, row in enumerate(reversed(self.rows)):
            surf = cairo.ImageSurface.create_for_data(
                bytearray(row), cairo.FORMAT_ARGB32, self.COLS, 1, self.COLS * 4)
            cr.save()
            cr.translate(pad, 6 + i * rh)
            cr.scale((W - 2 * pad) / float(self.COLS), rh)
            cr.set_source_surface(surf, 0, 0)
            cr.paint()
            cr.restore()
        text(cr, "瀑布 · 窗口 %.1f–%.1f MHz" % (self.hist_span[0] / 1000.0,
                                              self.hist_span[1] / 1000.0),
             pad, H - 4, 12, a.pal_hex("dim"), weight=1)


WATERFALL_COLORS = [
    (0, 0, 24), (0, 0, 90), (0, 40, 170), (0, 120, 210), (0, 190, 190),
    (40, 220, 90), (170, 230, 40), (250, 210, 40), (250, 140, 30), (240, 40, 30),
]


# ---------------------------------------------------------------- 主窗口
class App(Gtk.Window):
    def __init__(self, freq_khz, audio=True):
        super().__init__(title="FM 收音机")
        self.set_default_size(1600, 820)
        self.set_position(Gtk.WindowPosition.CENTER)
        self.audio = audio
        self.bridge = None
        self.output = "auto"
        self.scanning = False
        self.scan_pos = (0, 1, 0)
        self.signal = 0
        self.stereo = False
        self.hint = ""
        self.stations = self.load_stations()
        self.spectrum = self.load_spectrum()
        self.peak = dict(self.spectrum)      # 峰值保持（慢慢衰减）
        self.theme = dict(DEFAULT_THEME)
        self.theme.update(load_json(THEME, {}))
        self.span = [FMIN, FMAX]
        self.mono = False
        self.volume = 70            # 独立音量（系统混音器 0-100）
        self.rec_proc = None
        self.rec_path = ""

        try:
            self.radio = Radio()
        except OSError as e:
            self.fatal("打不开 %s：%s\n先确认 radio-mt6797 模块已加载。" % (RADIO_DEV, e))
            return
        if self.audio:
            self.start_bridge(freq_khz)
        try:
            self.radio.tune(freq_khz)
        except OSError as e:
            self.fatal("调台失败：%s" % e)

        self.apply_css()
        root = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=16)
        root.set_border_width(14)
        self.add(root)

        left = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12)
        right = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12)
        right.set_size_request(440, -1)
        root.pack_start(left, True, True, 0)
        root.pack_end(right, False, False, 0)

        self.lcd = LCD(self)
        left.pack_start(self.lcd, False, False, 0)

        spec_row = Gtk.Box(spacing=10)
        self.spectrum_view = Spectrum(self)
        spec_row.pack_start(self.spectrum_view, True, True, 0)
        spec_row.pack_start(self.build_gainbox(), False, False, 0)
        left.pack_start(spec_row, False, False, 0)

        self.waterfall = Waterfall(self)
        left.pack_start(self.waterfall, False, False, 0)

        fn = Gtk.Box(spacing=8)
        fn.set_homogeneous(True)
        self.mono_btn = Gtk.ToggleButton(label="单声道")
        self.mono_btn.get_style_context().add_class("fn")
        self.mono_btn.connect("clicked", self.on_mono)
        self.pause_btn = Gtk.Button(label="暂停")
        self.pause_btn.get_style_context().add_class("fn")
        self.pause_btn.connect("clicked", self.on_pause)
        scan_btn = Gtk.Button(label="扫描存台")
        scan_btn.get_style_context().add_class("fn")
        scan_btn.connect("clicked", lambda *_: self.scan())
        out_btn = Gtk.Button(label="输出")
        out_btn.get_style_context().add_class("fn")
        out_btn.connect("clicked", self.on_output)
        color_btn = Gtk.Button(label="设置")
        color_btn.get_style_context().add_class("fn")
        color_btn.connect("clicked", self.open_settings)
        live_btn = Gtk.ToggleButton(label="实时瀑布")
        live_btn.get_style_context().add_class("fn")
        live_btn.set_tooltip_text("不停扫过当前窗口刷新瀑布（扫描期间会静音）")
        live_btn.connect("toggled", self.on_live_toggled)
        self.live_btn = live_btn
        rec_btn = Gtk.ToggleButton(label="录音")
        rec_btn.get_style_context().add_class("fn")
        rec_btn.set_tooltip_text("把当前 FM 声音录成 WAV（存到 ~/音乐）")
        rec_btn.connect("toggled", self.on_record)
        self.rec_btn = rec_btn
        for w in (self.mono_btn, self.pause_btn, scan_btn, live_btn, rec_btn,
                  out_btn, color_btn):
            fn.pack_start(w, True, True, 0)
        left.pack_start(fn, False, False, 0)

        entry_row = Gtk.Box(spacing=10)
        lbl = Gtk.Label(label="直接输入 MHz")
        lbl.get_style_context().add_class("tag")
        entry_row.pack_start(lbl, False, False, 0)
        self.entry = Gtk.Entry()
        self.entry.set_width_chars(7)
        self.entry.set_placeholder_text("91.40")
        self.entry.connect("activate", self.on_entry)
        entry_row.pack_start(self.entry, False, False, 0)
        self.out_label = Gtk.Label(label="")
        self.out_label.get_style_context().add_class("tag")
        entry_row.pack_end(self.out_label, False, False, 0)
        left.pack_start(entry_row, False, False, 0)

        self.meter = SMeter(self)
        right.pack_start(self.meter, False, False, 0)
        self.knob = Knob(self)
        right.pack_start(self.knob, False, False, 0)
        right.pack_start(self.build_stationlist(), True, True, 0)

        self.update_output_label()
        vol = self.read_volume()
        if vol is not None:
            self.volume = vol
        self.add_events(Gdk.EventMask.KEY_PRESS_MASK)
        self.connect("key-press-event", self.on_key)
        self.connect("destroy", self.on_destroy)
        self.install_signals()
        GLib.timeout_add(400, self.tick)

    # ------------------------------------------------------------ 键盘快捷键
    def on_key(self, _w, ev):
        """SDR++ 那套操作：←/→ 平移频段，+/- 缩放，0 复位。"""
        if getattr(self, "entry", None) is not None and self.entry.has_focus():
            return False
        lo, hi = self.span
        span = hi - lo
        if ev.keyval in (Gdk.KEY_Left, Gdk.KEY_Right):
            d = -0.25 if ev.keyval == Gdk.KEY_Left else 0.25
            self.set_span(lo + span * d, hi + span * d)
            return True
        if ev.keyval in (Gdk.KEY_plus, Gdk.KEY_equal, Gdk.KEY_KP_Add, Gdk.KEY_Up):
            self.zoom_step(1 / 1.6)
            return True
        if ev.keyval in (Gdk.KEY_minus, Gdk.KEY_KP_Subtract, Gdk.KEY_Down):
            self.zoom_step(1.6)
            return True
        if ev.keyval == Gdk.KEY_0:
            self.zoom_reset()
            self.sync_zoom_scale()
            return True
        return False

    # ------------------------------------------------------------ 实时瀑布（连续扫当前窗口）
    def on_live_toggled(self, btn):
        if btn.get_active():
            self.start_sweep()
        else:
            self.stop_sweep()

    def start_sweep(self):
        if getattr(self, "_sweeping", False):
            return
        self._sweeping = True
        self._sweep_orig = self.radio.freq
        try:
            self.radio.set_mute(True)         # 扫描时静音，避免一路"嘟嘟"声
        except OSError:
            pass
        self.hint = "实时瀑布：正在扫 %.1f–%.1f MHz" % (self.span[0] / 1000.0,
                                                     self.span[1] / 1000.0)
        threading.Thread(target=self._sweep_loop, daemon=True).start()

    def stop_sweep(self):
        if not getattr(self, "_sweeping", False):
            return
        self._sweeping = False
        try:
            self.radio.set_mute(False)
        except OSError:
            pass
        if getattr(self, "_sweep_orig", None):
            GLib.idle_add(self.tune, self._sweep_orig)
        self.hint = ""
        if hasattr(self, "live_btn") and self.live_btn.get_active():
            GLib.idle_add(self.live_btn.set_active, False)

    def _sweep_loop(self):
        while getattr(self, "_sweeping", False):
            lo, hi = self.span
            step = max(25, int((hi - lo) / 64))
            f = lo
            while f <= hi and getattr(self, "_sweeping", False):
                if f not in BLOCKED:
                    try:
                        self.radio.tune(f)
                        time.sleep(0.02)
                        sig = self.radio.signal()
                        self.spectrum[f] = sig
                        self.peak[f] = max(sig, self.peak.get(f, 0))
                    except OSError:
                        break
                f += step
            GLib.idle_add(self._sweep_row, lo, hi)

    def _sweep_row(self, lo, hi):
        try:
            self.waterfall.push_row(lo, hi)
        except Exception:
            pass
        self.spectrum_view.queue_draw()
        self.waterfall.queue_draw()
        return False

    # ------------------------------------------------------------ 录音
    def on_record(self, btn):
        if self.rec_proc is not None:
            self.stop_record()
            btn.set_active(False)
            return
        for ctl in ("UL2_CH1 I2S0_CH1", "UL2_CH2 I2S0_CH2"):
            subprocess.run(["amixer", "-c", "0", "cset", "name=" + ctl, "1"],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                           check=False)
        home = os.path.expanduser("~")
        outdir = os.path.join(home, "音乐")
        try:
            os.makedirs(outdir, exist_ok=True)
        except OSError:
            outdir = home
        name = "收音机-%s-%.2fMHz.wav" % (time.strftime("%Y%m%d-%H%M%S"),
                                          self.radio.freq / 1000.0)
        path = os.path.join(outdir, name)
        try:
            self.rec_proc = subprocess.Popen(
                ["arecord", "-D", "hw:0,4", "-f", "S16_LE", "-r", "48000", "-c", "2",
                 "-t", "wav", path],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        except OSError as e:
            self.rec_proc = None
            self.hint = "录音打不开 hw:0,4：%s" % e
            self.queue_draws()
            return
        self.rec_path = path
        self.hint = "录音中 → %s" % os.path.basename(path)
        self.queue_draws()

    def stop_record(self):
        proc, self.rec_proc = self.rec_proc, None
        if proc is not None:
            try:
                proc.terminate()
                proc.wait(timeout=5)
            except (OSError, subprocess.SubprocessError):
                pass
            self.hint = "已停止录音，保存在 %s" % os.path.basename(getattr(self, "rec_path", ""))
            self.queue_draws()

    # ------------------------------------------------------------ 音量（独立于调谐器）
    def read_volume(self):
        """从 wpctl 读默认输出的音量（0-100）。"""
        try:
            out = subprocess.run(["wpctl", "get-volume", "@DEFAULT_AUDIO_SINK@"],
                                 capture_output=True, text=True, timeout=4).stdout
            part = out.split()
            if len(part) >= 2 and part[0].rstrip(":") == "Volume":
                return max(0, min(100, int(round(float(part[1]) * 100))))
        except (OSError, ValueError, subprocess.SubprocessError):
            pass
        return None

    def set_volume(self, value):
        self.volume = max(0, min(100, int(value)))
        try:
            subprocess.run(["wpctl", "set-volume", "@DEFAULT_AUDIO_SINK@",
                            "%d%%" % self.volume],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                           timeout=4, check=False)
        except (OSError, subprocess.SubprocessError):
            pass
        self.knob.queue_draw()
        self.hint = "音量 %d%%" % self.volume
        self.queue_draws()

    def adjust_volume(self, delta):
        self.set_volume(self.volume + delta)

    # ------------------------------------------------------------ 门限 / 增益
    def squelch_db(self):
        """门限（dBm）：低于它的信号在频谱上变淡、搜台时直接丢掉。"""
        try:
            return float(self.theme.get("squelch", DEFAULT_THEME["squelch"]))
        except (TypeError, ValueError):
            return float(DEFAULT_THEME["squelch"])

    def display_floor(self):
        """频谱显示下限 dBm：由"增益"决定，增益越大看到越弱的信号。"""
        try:
            gain = float(self.theme.get("gain", DEFAULT_THEME["gain"]))
        except (TypeError, ValueError):
            gain = float(DEFAULT_THEME["gain"])
        gain = max(0.0, min(36.0, gain))
        return DBM_MIN + (36.0 - gain)

    def set_squelch(self, dbm):
        self.theme["squelch"] = max(DBM_MIN, min(DBM_MAX - 1.0, float(dbm)))
        self.save_theme()
        self.sync_gainbox()
        self.queue_draws()

    def set_gain(self, db):
        self.theme["gain"] = max(0.0, min(36.0, float(db)))
        self.save_theme()
        self.sync_gainbox()
        self.queue_draws()

    def build_gainbox(self):
        """频谱右侧的紧凑控制框：门限、增益、缩放、重筛。"""
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=4)
        box.set_size_request(146, -1)
        box.set_valign(Gtk.Align.FILL)

        def knobrow(title, tooltip, on_minus, on_plus):
            head = Gtk.Box(spacing=6)
            lbl = Gtk.Label(label=title)
            lbl.get_style_context().add_class("tag")
            lbl.set_xalign(0)
            lbl.set_tooltip_text(tooltip)
            val = Gtk.Label(label="")
            val.get_style_context().add_class("gval")
            head.pack_start(lbl, False, False, 0)
            head.pack_end(val, False, False, 0)
            box.pack_start(head, False, False, 0)
            ctl = Gtk.Box(spacing=4)
            ctl.set_homogeneous(True)
            for text, cb in (("−", on_minus), ("+", on_plus)):
                b = Gtk.Button(label=text)
                b.get_style_context().add_class("tiny")
                b.set_size_request(56, 32)
                b.connect("clicked", lambda _b, f=cb: f())
                ctl.pack_start(b, True, True, 0)
            box.pack_start(ctl, False, False, 0)
            return val

        self.sq_label = knobrow("门限", "低于门限的信号不算台：滤掉干扰/弱信号",
                                lambda: self.set_squelch(self.squelch_db() - 2),
                                lambda: self.set_squelch(self.squelch_db() + 2))
        self.gn_label = knobrow("增益", "调大 = 显示更弱的信号；调小 = 只看强台",
                                lambda: self.set_gain(self.theme.get("gain", 24.0) - 4),
                                lambda: self.set_gain(self.theme.get("gain", 24.0) + 4))

        zlbl = Gtk.Label(label="缩放")
        zlbl.get_style_context().add_class("tag")
        zlbl.set_xalign(0)
        box.pack_start(zlbl, False, False, 0)
        zrow = Gtk.Box(spacing=4)
        zrow.set_homogeneous(True)
        for text, cb in (("−", lambda: self.zoom_step(1.6)),
                         ("+", lambda: self.zoom_step(1 / 1.6)),
                         ("全段", lambda: (self.zoom_reset(), self.sync_zoom_scale()))):
            b = Gtk.Button(label=text)
            b.get_style_context().add_class("tiny")
            b.set_size_request(44, 32)
            b.connect("clicked", lambda _b, f=cb: f())
            zrow.pack_start(b, True, True, 0)
        box.pack_start(zrow, False, False, 0)

        rescan = Gtk.Button(label="按门限重筛")
        rescan.get_style_context().add_class("tiny")
        rescan.set_size_request(-1, 32)
        rescan.set_tooltip_text("用当前门限把已存的频道重新过滤一遍")
        rescan.connect("clicked", lambda *_: self.refilter_stations())
        box.pack_start(rescan, False, False, 0)

        self.sync_gainbox()
        return box

    def sync_gainbox(self):
        if not hasattr(self, "sq_label"):
            return
        self.sq_label.set_markup("<b>%.0f</b>" % self.squelch_db())
        self.gn_label.set_markup("<b>%.0f</b>" % float(self.theme.get("gain", 24.0)))
        self.spectrum_view.queue_draw()

    # ------------------------------------------------------------ 频道列表
    def build_stationlist(self):
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        head = Gtk.Box(spacing=8)
        lbl = Gtk.Label(label="可用频道")
        lbl.get_style_context().add_class("tag")
        lbl.set_xalign(0)
        head.pack_start(lbl, True, True, 0)
        self.count_label = Gtk.Label(label="")
        self.count_label.get_style_context().add_class("tag")
        head.pack_end(self.count_label, False, False, 0)
        box.pack_start(head, False, False, 0)

        sw = Gtk.ScrolledWindow()
        sw.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
        sw.set_shadow_type(Gtk.ShadowType.NONE)
        sw.set_min_content_height(140)
        self.station_list = Gtk.ListBox()
        self.station_list.set_selection_mode(Gtk.SelectionMode.SINGLE)
        self.station_list.set_activate_on_single_click(True)
        self.station_list.connect("row-activated", self.on_station_activated)
        sw.add(self.station_list)
        box.pack_start(sw, True, True, 0)

        r1 = Gtk.Box(spacing=8)
        r1.set_homogeneous(True)
        prev_b = Gtk.Button(label="◀◀ 上一台")
        prev_b.get_style_context().add_class("fn")
        prev_b.connect("clicked", lambda *_: self.jump(-1))
        nxt_b = Gtk.Button(label="下一台 ▶▶")
        nxt_b.get_style_context().add_class("fn")
        nxt_b.connect("clicked", lambda *_: self.jump(+1))
        r1.pack_start(prev_b, True, True, 0)
        r1.pack_start(nxt_b, True, True, 0)
        box.pack_start(r1, False, False, 0)

        r2 = Gtk.Box(spacing=8)
        r2.set_homogeneous(True)
        minus = Gtk.Button(label="微调 −")
        minus.get_style_context().add_class("fn")
        minus.connect("clicked", lambda *_: self.fine(-1))
        plus = Gtk.Button(label="微调 +")
        plus.get_style_context().add_class("fn")
        plus.connect("clicked", lambda *_: self.fine(+1))
        store = Gtk.Button(label="存台")
        store.get_style_context().add_class("fn")
        store.set_tooltip_text("把当前频率存进列表")
        store.connect("clicked", lambda *_: self.store_current())
        r2.pack_start(minus, True, True, 0)
        r2.pack_start(store, True, True, 0)
        r2.pack_start(plus, True, True, 0)
        box.pack_start(r2, False, False, 0)

        r3 = Gtk.Box(spacing=8)
        r3.set_homogeneous(True)
        ren = Gtk.Button(label="改别名")
        ren.get_style_context().add_class("fn")
        ren.set_tooltip_text("给选中的频道起个名字（也可以双击频道）")
        ren.connect("clicked", lambda *_: self.rename_selected())
        dele = Gtk.Button(label="删除")
        dele.get_style_context().add_class("fn")
        dele.connect("clicked", lambda *_: self.delete_selected())
        r3.pack_start(ren, True, True, 0)
        r3.pack_start(dele, True, True, 0)
        box.pack_start(r3, False, False, 0)

        self._list_freq = None
        self.refresh_station_list()
        return box

    def station_title(self, st):
        name = (st.get("name") or "").strip()
        if name:
            return name
        ps = clean(st.get("ps", "") or "")
        return ps

    def refresh_station_list(self):
        if not hasattr(self, "station_list"):
            return
        for child in self.station_list.get_children():
            for w in (child.get_child().get_children() if child.get_child() else []):
                if isinstance(w, Gtk.Entry) and w.has_focus():
                    return          # 正在改别名，别把它重建掉
        for child in self.station_list.get_children():
            self.station_list.remove(child)
        cur = self.radio.freq if hasattr(self, "radio") else 0
        for st in self.stations:
            row = Gtk.ListBoxRow()
            row.freq = st["freq"]
            hb = Gtk.Box(spacing=10)
            hb.set_border_width(6)
            fl = Gtk.Label(label=mhz(st["freq"]))
            fl.get_style_context().add_class("stfreq")
            fl.set_xalign(0)
            hb.pack_start(fl, False, False, 0)
            ent = Gtk.Entry()
            ent.set_text(st.get("name", "") or "")
            ent.set_placeholder_text("别名")
            ent.set_width_chars(7)
            ent.get_style_context().add_class("stalias")
            ent.set_tooltip_text("直接在这里输入别名，回车或点别处即保存")
            ent.connect("activate", self.on_alias_commit, st)
            ent.connect("focus-out-event", self.on_alias_commit, st)
            hb.pack_start(ent, True, True, 0)
            sl = Gtk.Label(label="%d%%" % int(st.get("signal", 0) * 100 / 65535))
            sl.get_style_context().add_class("tag")
            hb.pack_end(sl, False, False, 0)
            if abs(st["freq"] - cur) < 40:
                hb.get_style_context().add_class("cur")
            row.add(hb)
            self.station_list.add(row)
        self.station_list.show_all()
        self.count_label.set_text("%d 台" % len(self.stations))
        self._list_freq = cur

    def on_alias_commit(self, entry, _ev, st):
        name = entry.get_text().strip()
        if name != (st.get("name", "") or ""):
            st["name"] = name
            self.save_stations()
            self.hint = "别名：%s" % (name or "（空）")
            self.queue_draws()
        return False

    def on_station_activated(self, _lb, row):
        if getattr(row, "freq", None):
            self.tune(row.freq)

    def selected_station(self):
        row = self.station_list.get_selected_row()
        if row is None or not getattr(row, "freq", None):
            return None
        for st in self.stations:
            if st["freq"] == row.freq:
                return st
        return None

    def rename_selected(self):
        st = self.selected_station()
        if st is None:
            self.hint = "先在列表里选一个频道"
            self.queue_draws()
            return
        dlg = Gtk.Dialog(title="改别名 · " + mhz(st["freq"]), transient_for=self, modal=True)
        dlg.add_button("取消", Gtk.ResponseType.CANCEL)
        dlg.add_button("保存", Gtk.ResponseType.OK)
        area = dlg.get_content_area()
        area.set_border_width(16)
        area.set_spacing(10)
        lbl = Gtk.Label(label="给 %s MHz 起个名字（留空则显示电台 PS）" % mhz(st["freq"]))
        lbl.set_xalign(0)
        area.pack_start(lbl, False, False, 0)
        ent = Gtk.Entry()
        ent.set_text(st.get("name", "") or "")
        ent.connect("activate", lambda *_: dlg.response(Gtk.ResponseType.OK))
        area.pack_start(ent, False, False, 0)
        dlg.show_all()
        ent.grab_focus()
        resp = dlg.run()
        name = ent.get_text().strip()
        dlg.destroy()
        if resp == Gtk.ResponseType.OK:
            st["name"] = name
            self.save_stations()
            self.refresh_station_list()
            self.hint = "已改名：%s" % (name or mhz(st["freq"]))
            self.queue_draws()

    def delete_selected(self):
        st = self.selected_station()
        if st is None:
            self.hint = "先在列表里选一个频道"
            self.queue_draws()
            return
        self.stations = [x for x in self.stations if x is not st]
        self.save_stations()
        self.refresh_station_list()
        self.hint = "已删除 %s" % mhz(st["freq"])
        self.queue_draws()

    def refilter_stations(self):
        keep = [st for st in self.stations if sig_dbm(st.get("signal", 0)) >= self.squelch_db()]
        gone = len(self.stations) - len(keep)
        self.stations = keep
        self.save_stations()
        self.refresh_station_list()
        self.hint = "按门限 %.0f dBm 滤掉 %d 台，剩 %d 台" % (
            self.squelch_db(), gone, len(self.stations))
        self.queue_draws()

    # ------------------------------------------------------------ 频道模型
    def load_stations(self):
        data = load_json(STATIONS, [])
        out = []
        if isinstance(data, list):
            for it in data:
                try:
                    f = int(it["freq"]) if isinstance(it, dict) else int(it)
                except Exception:
                    continue
                if FMIN <= f <= FMAX and f not in BLOCKED:
                    out.append({"freq": f,
                                "signal": int(it.get("signal", 0)) if isinstance(it, dict) else 0,
                                "ps": it.get("ps", "") if isinstance(it, dict) else "",
                                "name": (it.get("name", "") if isinstance(it, dict) else "")})
        return sorted(out, key=lambda s: s["freq"])

    def save_stations(self):
        save_json(STATIONS, self.stations)

    def load_spectrum(self):
        data = load_json(SPECTRUM, {})
        out = {}
        if isinstance(data, dict):
            for k, v in data.items():
                try:
                    f = int(k)
                    if FMIN <= f <= FMAX:
                        out[f] = int(v)
                except (TypeError, ValueError):
                    pass
        return out

    def ui_mode(self):
        ui = self.theme.get("ui", "dark")
        return ui if ui in PALETTE else "dark"

    def pal(self, key):
        return PALETTE[self.ui_mode()][key]

    def pal_hex(self, key):
        val = self.pal(key)
        if isinstance(val, str):
            return hex_rgb(val)
        return val

    def apply_css(self):
        css = build_css(self.ui_mode())
        provider = Gtk.CssProvider()
        provider.load_from_data(css.encode())
        screen = Gdk.Screen.get_default()
        if getattr(self, "_css_provider", None) is not None:
            Gtk.StyleContext.remove_provider_for_screen(screen, self._css_provider)
        Gtk.StyleContext.add_provider_for_screen(
            screen, provider, Gtk.STYLE_PROVIDER_PRIORITY_USER)
        self._css_provider = provider

    def set_ui_mode(self, ui):
        self.theme["ui"] = ui
        self.save_theme()
        self.apply_css()
        self.queue_draws()

    def lcd_rgb(self):
        return hex_rgb(self.theme.get("lcd", DEFAULT_THEME["lcd"]))

    def meter_rgb(self):
        return hex_rgb(self.theme.get("meter", DEFAULT_THEME["meter"]), (0.87, 0.87, 0.84))

    def save_theme(self):
        save_json(THEME, self.theme)

    def set_screen_color(self, which, rgb):
        self.theme[which] = rgb_hex(rgb)
        self.save_theme()
        self.queue_draws()

    def open_settings(self, _b=None):
        dlg = Gtk.Dialog(title="设置 · 显示颜色 / 界面主题 / 频谱样式", transient_for=self, modal=True)
        dlg.set_default_size(560, -1)
        dlg.add_button("关闭", Gtk.ResponseType.CLOSE)
        area = dlg.get_content_area()
        area.set_border_width(18)
        area.set_spacing(12)

        note = Gtk.Label()
        note.set_markup("<b>界面是黑白的</b>，可以选普通（白底）或深色（黑底）；"
                        "两块屏的底色单独可调，屏里的文字会自动选深/浅色保证对比度。")
        note.set_line_wrap(True)
        note.set_xalign(0)
        area.pack_start(note, False, False, 0)

        grid = Gtk.Grid(row_spacing=12, column_spacing=14)
        for row, (key, label) in enumerate((("lcd", "主显示屏（频率）"),
                                            ("meter", "信号表盘"))):
            lbl = Gtk.Label(label=label)
            lbl.set_xalign(0)
            btn = Gtk.ColorButton()
            btn.set_use_alpha(False)
            btn.set_rgba(Gdk.RGBA(*hex_rgb(self.theme.get(key, "#808080")), 1.0))
            btn.connect("color-set", lambda b, k=key: self.set_screen_color(k, (
                b.get_rgba().red, b.get_rgba().green, b.get_rgba().blue)))
            grid.attach(lbl, 0, row, 1, 1)
            grid.attach(btn, 1, row, 1, 1)
        area.pack_start(grid, False, False, 0)

        uibox = Gtk.Box(spacing=10)
        uilbl = Gtk.Label(label="界面主题")
        uilbl.set_xalign(0)
        uibox.pack_start(uilbl, False, False, 0)
        for key, name in (("light", "普通（白底黑字）"), ("dark", "深色（黑底白字）")):
            b = Gtk.ToggleButton(label=name)
            b.get_style_context().add_class("fn")
            b.set_active(self.ui_mode() == key)
            b.connect("toggled", self.on_ui_toggled, key)
            uibox.pack_start(b, True, True, 0)
        area.pack_start(uibox, False, False, 0)

        pbox = Gtk.Box(spacing=10)
        plbl2 = Gtk.Label(label="频谱样式")
        plbl2.set_xalign(0)
        pbox.pack_start(plbl2, False, False, 0)
        for key, name in SPEC_STYLES:
            b = Gtk.ToggleButton(label=name)
            b.get_style_context().add_class("fn")
            b.set_active(self.theme.get("spec", "line") == key)
            b.connect("toggled", self.on_spec_toggled, key)
            pbox.pack_start(b, True, True, 0)
        area.pack_start(pbox, False, False, 0)

        presets = Gtk.Box(spacing=8)
        plbl = Gtk.Label(label="预设")
        plbl.get_style_context().add_class("tag")
        presets.pack_start(plbl, False, False, 0)
        for name, lcd, meter in (("军绿", "#b9e34d", "#deddd6"),
                                 ("琥珀", "#ffb000", "#f2e6cf"),
                                 ("冰蓝", "#8fd6ff", "#e2eef4"),
                                 ("纸白", "#f2f2f2", "#e8e8e5"),
                                 ("夜间", "#2b2b2b", "#242424")):
            b = Gtk.Button(label=name)
            b.get_style_context().add_class("fn")
            b.connect("clicked", lambda _x, l=lcd, m=meter: (
                self.theme.update({"lcd": l, "meter": m}),
                self.save_theme(), self.queue_draws()))
            presets.pack_start(b, True, True, 0)
        area.pack_start(presets, False, False, 0)

        reset = Gtk.Button(label="恢复默认")
        reset.get_style_context().add_class("fn")
        reset.connect("clicked", lambda *_: (
            self.theme.update(DEFAULT_THEME), self.save_theme(), self.queue_draws()))
        area.pack_start(reset, False, False, 0)

        dlg.show_all()
        dlg.run()
        dlg.destroy()

    def on_spec_toggled(self, btn, key):
        if btn.get_active():
            self.theme["spec"] = key
            self.save_theme()
            self.spectrum_view.queue_draw()

    def on_ui_toggled(self, btn, key):
        if btn.get_active():
            self.set_ui_mode(key)

    def save_spectrum(self):
        save_json(SPECTRUM, {str(f): s for f, s in self.spectrum.items()})

    # ---------------- 频谱窗口（缩放/平移）
    def set_span(self, lo, hi):
        span = max(Spectrum.MIN_SPAN, min(FMAX - FMIN, int(hi - lo)))
        lo = int(max(FMIN, min(FMAX - span, lo)))
        self.span = [lo, lo + span]
        self.sync_zoom_scale()
        self.spectrum_view.queue_draw()

    def zoom_to(self, center, span):
        span = int(max(Spectrum.MIN_SPAN, min(FMAX - FMIN, span)))
        lo = int(center - span / 2)
        self.set_span(lo, lo + span)

    def on_zoom_scale(self, scale):
        if getattr(self, "_zoom_busy", False):
            return
        span = int(scale.get_value())
        lo, hi = self.span
        self.zoom_to((lo + hi) / 2, span)

    def sync_zoom_scale(self):
        if not hasattr(self, "zoom_scale"):
            return
        self._zoom_busy = True
        lo, hi = self.span
        self.zoom_scale.set_value(hi - lo)
        self._zoom_busy = False

    def zoom_step(self, factor):
        lo, hi = self.span
        self.zoom_to((lo + hi) / 2, (hi - lo) * factor)

    def zoom_reset(self):
        self.span = [FMIN, FMAX]
        self.spectrum_view.queue_draw()

    def station_index(self):
        freqs = [s["freq"] for s in self.stations]
        try:
            return freqs.index(self.radio.freq)
        except ValueError:
            return -1

    def station_name(self):
        i = self.station_index()
        if i >= 0:
            return clean(self.stations[i].get("ps", "")) or ("CH%d" % (i + 1))
        return ""

    def tune(self, khz, hint=None):
        khz = int(khz)
        if khz in BLOCKED:
            self.hint = "%.2f MHz 驱动不支持，已忽略" % (khz / 1000.0)
            return
        try:
            self.radio.tune(khz)
        except OSError as e:
            self.hint = "调台失败：%s" % e
            self.queue_draws()
            return
        self.hint = hint or ""
        self.queue_draws()

    def fine(self, steps):
        """微调：每格 10 kHz（= 0.01 MHz），跳过驱动不支持的频点。

        每次都先向驱动读回真实频率，避免缓存值和硬件不一致时"按了没反应"。
        """
        try:
            cur = self.radio.read_freq()
            if cur:
                self.radio.freq = cur
        except (OSError, TypeError, AttributeError):
            cur = self.radio.freq
        f = cur + steps * FINE
        guard = 0
        while f in BLOCKED and guard < 20:
            f += FINE if steps > 0 else -FINE
            guard += 1
        self.tune(max(FMIN, min(FMAX, f)), "微调 %.2f MHz" % (max(FMIN, min(FMAX, f)) / 1000.0))

    def jump(self, direction):
        """频道切换：只在可用频道之间跳（首尾循环）。"""
        freqs = [s["freq"] for s in self.stations]
        cur = self.radio.freq
        if not freqs:
            self.tune(cur + direction * STEP)
            self.hint = "还没有可用频道，先扫描"
            return
        if direction > 0:
            later = [f for f in freqs if f > cur]
            target = later[0] if later else freqs[0]
        else:
            earlier = [f for f in freqs if f < cur]
            target = earlier[-1] if earlier else freqs[-1]
        self.tune(target)

    def recall(self, n):
        if n <= len(self.stations):
            self.tune(self.stations[n - 1]["freq"])
        else:
            self.hint = "只有 %d 个可用频道" % len(self.stations)

    def store_current(self):
        f = self.radio.freq
        if f in BLOCKED:
            self.hint = "这个频点驱动不支持"
            return
        ent = {"freq": f, "signal": self.signal, "ps": clean(self.radio.ps)}
        for s in self.stations:
            if abs(s["freq"] - f) < 40:
                s.update(ent)
                break
        else:
            ent["name"] = ""
            self.stations.append(ent)
        self.stations.sort(key=lambda s: s["freq"])
        self.save_stations()
        self.refresh_station_list()
        self.hint = "已存入可用频道（共 %d 台）" % len(self.stations)
        self.queue_draws()

    # ------------------------------------------------------------ 搜台
    def scan(self):
        if self.scanning:
            return
        self.scanning = True
        self.scan_before = self.radio.freq
        self.hint = ""
        threading.Thread(target=self.scan_thread, daemon=True).start()

    def scan_thread(self):
        """扫全段 → 只留"真台"。

        天线就是耳机线，底噪很高（实测中位数 ~24000/65535），所以不能用一个
        绝对阈值了事。这里的判据是：
          1. 高于底噪抬到最强台的 12% 线上（floor）；
          2. 是 ±100 kHz 内的局部最大值（去掉主瓣的肩）；
          3. 比 ±300 kHz 处高出至少 max(1200, 6% 动态范围)（突出度）；
          4. 相邻 200 kHz 内的峰只留最强的那个（同一个台的主瓣/肩）。
        """
        total = (FMAX - FMIN) // STEP + 1
        samples = {}
        n = 0
        f = FMIN
        while f <= FMAX:
            if f not in BLOCKED:
                try:
                    self.radio.tune(f)
                    time.sleep(SETTLE)
                    samples[f] = self.radio.signal()
                    self.spectrum[f] = samples[f]
                    self.peak[f] = max(samples[f], self.peak.get(f, 0))
                except OSError:
                    samples[f] = 0
            n += 1
            if n % 4 == 0:
                GLib.idle_add(self._scan_progress, n, total, f)
            f += STEP

        vals = sorted(samples.values())
        best = vals[-1] if vals else 0
        noise = vals[len(vals) // 2] if vals else 0
        span = max(1, best - noise)
        floor = noise + span * 0.12
        prom_min = max(1200, span * 0.06)

        sq_sig = dbm_sig(self.squelch_db())      # 门限换算成 0..65535
        cands = []
        for f in sorted(samples):
            sig = samples[f]
            if sig < floor or sig < sq_sig:       # 门限以下直接丢掉（滤干扰）
                continue
            left = samples.get(f - STEP, sig)
            right = samples.get(f + STEP, sig)
            if sig < left or sig < right:      # 不是局部最大
                continue
            base = max(samples.get(f - 3 * STEP, sig),
                       samples.get(f + 3 * STEP, sig), noise)
            prom = sig - base
            if prom < prom_min:
                continue
            cands.append({"freq": f, "signal": sig, "prom": prom})

        stations = []
        for c in cands:
            if stations and c["freq"] - stations[-1]["freq"] <= 2 * STEP:
                cur = stations[-1]
                if (c["prom"], c["signal"]) > (cur["prom"], cur["signal"]):
                    stations[-1] = c
            else:
                stations.append(c)
        for st in stations:
            st.pop("prom", None)
        GLib.idle_add(self._scan_done, stations, floor, best, noise)

    def _scan_progress(self, n, total, f):
        self.scan_pos = (n, total, f)
        self.lcd.queue_draw()
        self.spectrum_view.queue_draw()
        return False

    def _scan_done(self, stations, floor, best, noise):
        self.scanning = False
        old = {s["freq"]: s.get("ps", "") for s in self.stations}
        for s in stations:
            s["ps"] = old.get(s["freq"], "")
        self.stations = stations
        try:
            self.waterfall.push_row(self.span[0], self.span[1])
        except Exception:
            pass
        self.save_stations()
        self.refresh_station_list()
        self.save_spectrum()
        self.sync_zoom_scale()
        self.hint = "可用 %d 台（底噪 %d / 最强 %d）" % (len(stations), noise, best)
        if stations:
            freqs = [s["freq"] for s in stations]
            before = getattr(self, "scan_before", self.radio.freq)
            if before in freqs:
                self.tune(before)          # 原来那个台还在，别把用户甩走
            else:
                self.tune(min(freqs, key=lambda x: abs(x - before)))
        self.queue_draws()
        return False

    # ------------------------------------------------------------ 音频桥
    def start_bridge(self, khz):
        try:
            subprocess.run([BRIDGE, "on", mhz(khz), "--" + self.output],
                           check=False, timeout=15,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            self.bridge = True
        except (OSError, subprocess.SubprocessError):
            self.bridge = None

    def stop_bridge(self):
        try:
            subprocess.run([BRIDGE, "off"], check=False, timeout=10,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        except (OSError, subprocess.SubprocessError):
            pass
        self.bridge = None

    def on_output(self, _b):
        order = ("auto", "headphone", "speaker")
        self.output = order[(order.index(self.output) + 1) % 3]
        self.update_output_label()
        if self.bridge is not None:
            try:
                subprocess.run([BRIDGE, "route", self.output], check=False,
                               timeout=10, stdout=subprocess.DEVNULL,
                               stderr=subprocess.DEVNULL)
            except (OSError, subprocess.SubprocessError):
                pass

    def update_output_label(self):
        names = {"auto": "输出：自动", "headphone": "输出：耳机", "speaker": "输出：外放"}
        self.out_label.set_text(names.get(self.output, ""))

    # ------------------------------------------------------------ 交互
    def on_mono(self, btn):
        self.mono = btn.get_active()
        try:
            self.radio.audmode(self.mono)
        except OSError as e:
            self.hint = "切单声道失败：%s" % e

    def on_pause(self, btn):
        want = not self.radio.muted
        try:
            self.radio.set_mute(want)
        except OSError:
            self.radio.muted = want
            if want:
                self.stop_bridge()
            else:
                self.start_bridge(self.radio.freq)
        btn.set_label("继续" if want else "暂停")
        self.hint = "已暂停（调谐器仍在接收）" if want else ""

    def on_entry(self, entry):
        txt = entry.get_text().strip().replace("，", ".")
        try:
            val = float(txt)
        except ValueError:
            self.hint = "请输入数字，比如 91.4"
            return
        khz = int(round(val * 1000))
        if not (FMIN <= khz <= FMAX):
            self.hint = "频率要在 87.5 – 108.0 MHz 之间"
            return
        if khz in BLOCKED:
            self.hint = "%.2f MHz 驱动不支持（缺 64 MHz SPI 时钟切换）" % val
            return
        self.tune(khz)

    # ------------------------------------------------------------ 周期刷新
    def queue_draws(self):
        for w in (self.lcd, self.meter, self.knob):
            w.queue_draw()

    def tick(self):
        try:
            f = self.radio.read_freq()
            if f != self.radio.freq:      # 别的程序（比如命令行 fm）改了频率
                self.radio.freq = f
            self.signal = self.radio.signal()
            self.stereo = self.radio.stereo()
            self.radio.poll_rds()
        except (OSError, TypeError, AttributeError):
            pass        # 关闭过程中 fd 已释放，忽略这一拍
        if not self.entry.has_focus():
            self.entry.set_text("")
        # 频率变了（外部调台/换台）就刷新列表里的"当前台"高亮
        if int(time.time()) % 5 == 0:                  # 每 5 秒跟一次系统音量
            v = self.read_volume()
            if v is not None and v != self.volume:
                self.volume = v
                self.knob.queue_draw()
        if getattr(self, "_list_freq", None) != self.radio.freq:
            self.refresh_station_list()
        if self.audio and not self.bridge:             # 桥掉了就自动重拉一次
            now = time.time()
            if now - getattr(self, "_bridge_try", 0) > 10:
                self._bridge_try = now
                self.start_bridge(self.radio.freq)
        for fr, sig in self.spectrum.items():          # 峰值保持：上升立即、下降缓慢
            self.peak[fr] = max(sig, int(self.peak.get(fr, 0) * 0.985))
        self.queue_draws()
        self.spectrum_view.queue_draw()
        return True

    def fatal(self, msg):
        dlg = Gtk.MessageDialog(transient_for=self, modal=True,
                                message_type=Gtk.MessageType.ERROR,
                                buttons=Gtk.ButtonsType.CLOSE, text=msg)
        dlg.present()

    def on_destroy(self, *_a):
        if getattr(self, "_closing", False):
            return
        self._closing = True
        try:
            self.stop_sweep()
        except Exception:
            pass
        try:
            self.stop_record()
        except Exception:
            pass
        self.stop_bridge()
        try:
            self.radio.close()
        except Exception:
            pass
        Gtk.main_quit()

    def install_signals(self):
        """SIGTERM/SIGINT 也要走正常关闭：直接死掉会把 CONSYS 的 FM 会话留在
        半开状态，之后打开 /dev/radio0 会一直 ENOTCONN（只能重启恢复）。"""
        try:
            from gi.repository import GLibUnix
            add = GLibUnix.signal_add
        except ImportError:
            add = GLib.unix_signal_add
        for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
            try:
                add(GLib.PRIORITY_HIGH, sig, lambda: (self.on_destroy(), False)[1])
            except Exception:
                pass


def main():
    import argparse

    parser = argparse.ArgumentParser(description="Gemini FM 收音机")
    parser.add_argument("--freq", type=float, default=91.4, help="起始频率 MHz")
    parser.add_argument("--no-audio", action="store_true", help="不启动音频桥")
    args = parser.parse_args()

    win = App(int(args.freq * 1000), audio=not args.no_audio)
    win.show_all()
    Gtk.main()


if __name__ == "__main__":
    main()
