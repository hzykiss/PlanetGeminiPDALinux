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
# 曾经要屏蔽的九个频点（90.9–91.2、103.8–104.2 MHz）现在都支持了：它们需要的
# 64 MHz 公共 SPI 时钟切换写在内核里（radio-mt6797.c 的 mt6797_fm_spi_hop()，
# 2026-11-18 实测九个都能调、信号正常）。集合留空，结构留着以便将来再加屏蔽。
BLOCKED = set()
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
# ---- 皮肤（界面显示）与功能分离：皮肤只描述外观，逻辑都在本文件 ----
def _load_skins():
    import importlib.util
    here = os.path.dirname(os.path.abspath(__file__))
    for cand in (os.path.join(here, "gemini-radio-skins.py"),
                 "/usr/local/bin/gemini-radio-skins.py"):
        if os.path.exists(cand):
            spec = importlib.util.spec_from_file_location("radio_skins", cand)
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)
            return mod
    raise ImportError("找不到 gemini-radio-skins.py")


_SKIN_MOD = _load_skins()
SKIN_DEFS = _SKIN_MOD.SKINS          # dict: key -> 皮肤定义
SKIN_ORDER = _SKIN_MOD.order()       # 设置里的显示顺序
SKIN_DEFAULT = _SKIN_MOD.DEFAULT_SKIN
SKINS = _SKIN_MOD                   # 兼容其它地方按模块用的写法


THEME = os.path.expanduser("~/.config/gemini-radio/theme.json")
# 两块"屏幕"的默认底色（黑白界面里唯一的彩色区域，用户可改）
DEFAULT_AREAS = {
    # 每个功能区可以单独配色 + 调透明度（0-100），面板都是荧光描边
    "lcd":    {"color": "#22e6ff", "alpha": 100},
    "freq":   {"color": "#22e6ff", "alpha": 100},
    "spec":   {"color": "#a78bfa", "alpha": 100},
    "gauge":  {"color": "#c4a7ff", "alpha": 100},
    "panel":  {"color": "#22e6ff", "alpha": 100},
    "button": {"color": "#22e6ff", "alpha": 100},
    "list":   {"color": "#22e6ff", "alpha": 100},
    "info":   {"color": "#22e6ff", "alpha": 100},
}
DEFAULT_BG = {"mode": "space", "color": "#0a0b1e", "color2": "#2a0a44",
              "image": "", "dim": 55}

DEFAULT_THEME = {"skin": "hud", "lcd": "#04161d", "lcd_ink": "#00ffd5",
                "meter": "#12222f", "meter_ink": "#00e0ff",
                "areas": {}, "bgconf": {}, "ui": "dark",
                "squelch": -92.0, "gain": 24.0, "spec": "line"}
# 射频频谱的画法：曲线 = SDR++ 那种趋势线（填充 + 峰值保持），柱状 = 频谱仪
AREA_NAMES = [("lcd", "主显示屏底盘"), ("freq", "频率数字"), ("spec", "频谱轨迹"),
              ("gauge", "信号表盘"), ("panel", "面板边框"), ("button", "按钮"),
              ("list", "频道列表"), ("info", "信息条")]

BAND = "FM %.1f – %.1f MHz" % (FMIN / 1000.0, FMAX / 1000.0)

SPEC_STYLES = (("line", "曲线"), ("bars", "柱状"))
FINE = 10            # 微调步进：10 kHz = 0.01 MHz（驱动的最小可信步长）
SETTLE = 0.13        # 搜台每一步的驻留时间（秒）
SCAN_THR_MIN = 14000  # 信号下限（65535 满格），低于它的频点都不算可用台

# classic 布局右侧那一列的宽度（占窗口宽度的比例）。上行（信号表+门限）和下行
# （频道列表）共用它，所以左边的大屏频率和频谱右边缘必然对齐、等长。
# 0.21 在 1600 宽下是 336 px（左列 1236）；想更宽的频谱就调小、想更宽的列表就调大。
RCOL_FRAC = 0.21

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
def build_css(sk, areas=None):
    """按皮肤生成样式表：皮肤只给调色板/字体/圆角，排版由布局引擎负责。

    areas 里每个功能区的 {color, alpha} 会覆盖按钮/列表/信息条的颜色，
    alpha 用来做"荧光线框 + 半透明底"的观感。
    """
    p = dict(sk["pal"])
    areas = areas or {}

    def rgba(key, base_alpha):
        c = hex_rgb((areas.get(key) or {}).get("color", p["ink"]))
        a = (areas.get(key) or {}).get("alpha", 100) / 100.0
        return "rgba(%d,%d,%d,%.2f)" % (int(c[0] * 255), int(c[1] * 255),
                                        int(c[2] * 255), base_alpha * a)
    btn_line = rgba("button", 0.95)
    btn_text = ((areas.get("button") or {}).get("color", p["btn_ink"]))
    btn_fill = rgba("button", 0.12) if sk["panel_style"] == "outline" else p["btn"]
    list_line = rgba("list", 0.55)
    list_fill = rgba("list", 0.05) if sk["panel_style"] == "outline" else (
        p["panel"] if sk["panel"] else p["window"])
    fam = ("MesloLGS NF, monospace" if sk["mono"]
           else "Noto Sans CJK SC, Sans")
    r = sk["radius"]
    card_bg = p["panel"] if sk["panel"] else p["window"]
    border = p["line"] if sk["panel"] else p["line"]
    return """
window { background-color: %(window)s; color: %(ink)s; }
.lcd { background-color: %(card)s; border-radius: %(r)dpx; }
panel, .body { background-color: %(card)s; border-radius: %(r)dpx; }
label { color: %(ink)s; font-family: %(fam)s; }
button {
    background-image: none; background-color: %(btnfill)s; color: %(btntext)s;
    border: %(bw)dpx solid %(btnline)s; border-radius: %(br)dpx;
    font-family: %(fam)s; font-size: 19px; font-weight: bold;
    min-height: 56px; padding: 2px 6px;
}
button { transition: background-color 110ms ease, border-color 110ms ease, color 110ms ease; }
button:hover { background-color: %(btn_hover)s; border-color: %(ink)s; color: %(ink)s;
               box-shadow: 0 0 6px %(ink)s; }
button:active { background-color: %(btn_on)s; color: %(btn_on_ink)s; }
button.fn { font-size: 15px; min-height: 44px; color: %(dim)s;
            background-color: %(btn_fn)s; letter-spacing: 1px; }
button.fn:hover { color: %(ink)s; }
button.fn:checked, button.fn:checked label, togglebutton.fn:checked,
togglebutton.fn:checked label {
    background-image: none; background-color: %(btn_on)s; color: %(btn_on_ink)s;
    border-color: %(btn_on)s; }
button.tiny { min-height: 30px; font-size: 13px; padding: 0 4px; }
button.tiny:checked, button.tiny:checked label { min-height: 30px; }
scrollbar { background-color: transparent; border: none; }
scrollbar slider { background-color: %(scrollbar)s; min-width: 6px;
                   min-height: 24px; border-radius: 3px; border: none; }
scrollbar slider:hover { background-color: %(ink)s; }
entry { background-color: %(entry)s; color: %(ink)s; border: 1px solid %(border)s;
        border-radius: %(br)dpx; font-family: %(fam)s; font-size: 18px; min-height: 38px;
        caret-color: %(ink)s; }
entry:focus { border-color: %(ink)s; }
label.tag { color: %(dim)s; font-family: %(fam)s; font-size: 12px; letter-spacing: 1px; }
scale trough { background-color: %(entry)s; border: 1px solid %(border)s;
               border-radius: 2px; min-height: 10px; }
scale trough highlight, scale highlight { background-color: %(ink)s;
               background-image: none; border-radius: 2px; }
scale slider { background-color: %(ink)s; background-image: none; border: none;
               border-radius: 2px; min-width: 14px; min-height: 18px; }
window.dialog, window.dialog.background, dialog, dialog.background {
    background-color: %(panel)s; color: %(ink)s; }
window.dialog label, dialog label { color: %(ink)s; }
window.dialog button, dialog button {
    background-image: none; background-color: %(btn)s; color: %(btn_ink)s;
    border: 1px solid %(border)s; border-radius: 3px; }
window.dialog button:hover, dialog button:hover { background-color: %(btn_hover)s; }
combobox button { font-size: 15px; min-height: 40px; color: %(dim)s; }
list, listbox, row { background-color: %(listfill)s; color: %(ink)s; }
listbox row { border-bottom: 1px solid %(listline)s; }
listbox row:hover { background-color: %(btn_hover)s; }
listbox row:selected { background-color: %(btn_on)s; color: %(btn_on_ink)s; }
listbox row:selected label { color: %(btn_on_ink)s; }
listbox row:selected entry { background-color: %(btn_on)s; color: %(btn_on_ink)s;
                             border-color: %(btn_on_ink)s; }
label.colhead { color: %(dim)s; font-size: 13px; font-family: %(fam)s;
                letter-spacing: 1px; }
.stfreq { font-family: %(fam)s; font-size: 19px; font-weight: bold; color: %(ink)s; }
.stname { font-family: %(fam)s; font-size: 13px; color: %(dim)s; }
.gval { font-family: %(fam)s; font-size: 18px; font-weight: bold; color: %(ink)s; }
.stalias { font-family: %(fam)s; font-size: 13px; min-height: 26px; padding: 0 6px;
           background-color: %(entry)s; color: %(ink)s; border: 1px solid %(border)s;
           border-radius: 3px; }
button image, button label { color: %(btn_ink)s; }
button:hover image { color: %(ink)s; }
popover, popover.background, popover > box {
    background-color: %(panel)s; border: 1px solid %(ink)s; border-radius: %(br)dpx; }
""" % dict(p, card=card_bg, fam=fam, r=r, br=min(r, 6), border=border,
            btnfill=btn_fill, btnline=btn_line, btntext=btn_text,
            bw=2 if sk["panel_style"] == "outline" else 1,
            listfill=list_fill, listline=list_line,
            scrollbar=rgba("line", 0.85))


# ---------------------------------------------------------------- 背景（皮肤）
class BackgroundView(Gtk.DrawingArea):
    """只负责画皮肤背景：由 skin["bg"] 决定画法，跟功能无关。"""

    def __init__(self, app):
        super().__init__()
        self.app = app
        self.connect("draw", self.on_draw)
        self.t0 = time.time()
        self._timer = False
        # 一次性生成星点（确定性：同一星空，不闪）；漂移靠时间偏移，不重新随机
        import random as _rnd
        rnd = _rnd.Random(20261109)
        self._stars = [(rnd.uniform(0, 1), rnd.uniform(0, 1),
                        rnd.choice((0.8, 0.8, 1.1, 1.6, 2.2)),
                        rnd.uniform(0.18, 0.85),
                        rnd.uniform(0, 6.28),
                        rnd.choice((0.55, 0.85, 1.35))) for _ in range(280)]

    def _nebula_cache(self, W, H, bgc, pal, acc, acc2):
        """星云整层缓存成 ImageSurface（只画一次，之后 blit + 平移）。"""
        key = (W, H, bgc["color"], tuple(pal["accent"]), tuple(pal["accent2"]))
        if getattr(self, "_cbuf_key", None) == key and getattr(self, "_cbuf", None):
            return self._cbuf
        try:
            surf = cairo.ImageSurface(cairo.FORMAT_ARGB32, W + 48, H + 48)
        except Exception:
            return None
        c2 = cairo.Context(surf)
        c2.set_source_rgb(*hex_rgb(bgc["color"]))
        c2.paint()
        for cx0, cy0, rad, col, al in ((W * 0.12 + 24, H * 0.18 + 24, H * 0.75, acc, 0.30),
                                       (W * 0.92 + 24, H * 0.72 + 24, H * 0.8, acc2, 0.28),
                                       (W * 0.55 + 24, H * 0.95 + 24, H * 0.6,
                                        (0.35, 0.25, 0.9), 0.26)):
            g2 = cairo.RadialGradient(cx0, cy0, 8, cx0, cy0, rad)
            g2.add_color_stop_rgba(0, col[0], col[1], col[2], al)
            g2.add_color_stop_rgba(1, col[0], col[1], col[2], 0.0)
            c2.set_source(g2)
            c2.arc(cx0, cy0, rad, 0, 2 * math.pi)
            c2.fill()
        c2.set_source_rgba(*hex_rgb(pal["line"]), 0.5)
        c2.set_line_width(1)
        for i in range(1, 5):
            c2.move_to(W * 0.60 + i * 26 + 24, H * 0.62 + 24)
            c2.line_to(W * 0.60 + i * 26 + 24, H + 24)
        c2.stroke()
        self._cbuf, self._cbuf_key = surf, key
        return surf

    # ---- 背景动画：只有星空/星云背景才动，速度压到 ~1.4 fps，窗口不可见就停
    def sync_anim(self):
        if getattr(self.app, "_closing", False):
            return
        want = self.app.bg_conf()["mode"] == "space" or self.app.skin()["bg"] == "space"
        if want and not self._timer:
            self._timer = True
            GLib.timeout_add(700, self._anim_tick)
        elif not want:
            self._timer = False
        self.queue_draw()

    def _anim_tick(self):
        if getattr(self.app, "_closing", False):
            self._timer = False
            return False
        if self.app.bg_conf()["mode"] != "space" and self.app.skin()["bg"] != "space":
            self._timer = False
            return False
        if not self.get_mapped():          # 窗口不可见就别烧 CPU
            return True
        self.queue_draw()
        return True

    def on_draw(self, _w, cr):
        a = self.app
        sk = a.skin()
        pal = sk["pal"]
        W = self.get_allocated_width()
        H = self.get_allocated_height()
        bg = hex_rgb(pal["bg"])
        cr.set_source_rgb(*bg)
        cr.paint()
        kind = sk["bg"]
        acc = hex_rgb(pal["accent"])
        acc2 = hex_rgb(pal["accent2"])
        bgc = a.bg_conf()

        if kind == "space" or bgc["mode"] in ("space", "image", "gradient", "color") \
                and kind == "space":
            mode = bgc["mode"]
            if mode == "color":
                cr.set_source_rgb(*hex_rgb(bgc["color"]))
                cr.paint()
            elif mode == "gradient":
                g = cairo.LinearGradient(0, 0, W, H)
                g.add_color_stop_rgb(0, *hex_rgb(bgc["color"]))
                g.add_color_stop_rgb(1, *hex_rgb(bgc["color2"]))
                cr.set_source(g)
                cr.paint()
            elif mode == "image" and bgc.get("image"):
                try:
                    surf = cairo.ImageSurface.create_from_png(bgc["image"])
                    iw, ih = surf.get_width(), surf.get_height()
                    sc = max(W / iw, H / ih)
                    cr.save()
                    cr.translate((W - iw * sc) / 2, (H - ih * sc) / 2)
                    cr.scale(sc, sc)
                    cr.set_source_surface(surf, 0, 0)
                    cr.paint_with_alpha(1.0 - bgc["dim"] / 100.0)
                    cr.restore()
                    cr.set_source_rgba(0, 0, 0, bgc["dim"] / 100.0)
                    cr.paint()
                except Exception:
                    cr.set_source_rgb(*hex_rgb(bgc["color"]))
                    cr.paint()
            else:                          # space：星云（缓存）+ 星点（每帧画）
                t = time.time() - getattr(self, "t0", time.time())
                cr.set_source_rgb(*hex_rgb(bgc["color"]))
                cr.paint()
                cache = self._nebula_cache(W, H, bgc, pal, acc, acc2)
                if cache is not None:
                    # 缓存层比窗口大 48px，靠平移做"星云缓慢漂移"，几乎不花代价
                    dx = math.sin(t * 0.07) * 14.0
                    dy = math.cos(t * 0.055) * 10.0
                    cr.save()
                    cr.set_source_surface(cache, dx - 24, dy - 24)
                    cr.paint()
                    cr.restore()
                tw = 0.75 + 0.25 * math.sin(t * 0.9)
                for ux, uy, sz, al, ph, sp in getattr(self, "_stars", ()):
                    sx = (ux * W + t * 5.0 * sp) % W          # 极慢向右漂移
                    sy = uy * H
                    a2 = al * (0.72 + 0.28 * math.sin(t * 0.7 + ph)) * tw
                    cr.set_source_rgba(1, 1, 1, max(0.05, a2))
                    cr.arc(sx, sy, sz, 0, 2 * math.pi)
                    cr.fill()

        if kind in ("grid", "synth"):
            if kind == "synth":
                g = cairo.LinearGradient(0, 0, 0, H)
                g.add_color_stop_rgb(0.0, bg[0], bg[1], bg[2])
                g.add_color_stop_rgb(0.55, min(1, bg[0] + 0.12),
                                     bg[1] * 0.6, min(1, bg[2] + 0.10))
                g.add_color_stop_rgb(1.0, bg[0], bg[1], bg[2])
                cr.set_source(g)
                cr.paint()
                sun = cairo.RadialGradient(W / 2, H * 0.34, 20, W / 2, H * 0.34, H * 0.5)
                sun.add_color_stop_rgba(0, 1.0, 0.62, 0.38, 0.55)
                sun.add_color_stop_rgba(0.5, acc[0], acc[1] * 0.4, acc[2], 0.30)
                sun.add_color_stop_rgba(1, acc[0], acc[1], acc[2], 0.0)
                cr.set_source(sun)
                cr.arc(W / 2, H * 0.34, H * 0.5, 0, 2 * math.pi)
                cr.fill()
            hor = H * 0.62
            cr.set_source_rgba(*acc, 0.22 if kind == "synth" else 0.10)
            cr.set_line_width(1.2)
            for i in range(-16, 17):
                cr.move_to(W / 2 + i * 46, hor)
                cr.line_to(W / 2 + i * 380, H)
            for i in range(1, 13):
                y = hor + (H - hor) * (i / 12.0) ** 2.0
                cr.move_to(0, y)
                cr.line_to(W, y)
            cr.stroke()
            cr.set_source_rgba(*acc, 0.20 if kind == "synth" else 0.07)
            cr.set_line_width(1)
            for x in range(0, W, 48):
                cr.move_to(x, 0)
                cr.line_to(x, hor)
            for y in range(0, int(hor), 48):
                cr.move_to(0, y)
                cr.line_to(W, y)
            cr.stroke()
        elif kind == "blobs":
            for cx, cy, r, col in ((W * 0.18, H * 0.18, H * 0.55, acc2),
                                   (W * 0.86, H * 0.80, H * 0.6, acc),
                                   (W * 0.62, H * 0.10, H * 0.45, (0.55, 0.45, 1.0))):
                rad = cairo.RadialGradient(cx, cy, 10, cx, cy, r)
                rad.add_color_stop_rgba(0, col[0], col[1], col[2], 0.55)
                rad.add_color_stop_rgba(1, col[0], col[1], col[2], 0.0)
                cr.set_source(rad)
                cr.arc(cx, cy, r, 0, 2 * math.pi)
                cr.fill()
        elif kind == "paper":
            cr.set_source_rgba(*hex_rgb(pal["dim"]), 0.10)
            cr.set_line_width(1)
            for y in range(0, H, 28):
                cr.move_to(0, y + 0.5)
                cr.line_to(W, y + 0.5)
            cr.stroke()
        elif kind == "terminal":
            cr.set_source_rgba(*acc, 0.035)
            for yy in range(0, H, 3):
                cr.rectangle(0, yy, W, 1)
            cr.fill()
        elif kind == "steel":
            g = cairo.LinearGradient(0, 0, 0, H)
            g.add_color_stop_rgb(0, min(1, bg[0] * 1.5), min(1, bg[1] * 1.5), min(1, bg[2] * 1.5))
            g.add_color_stop_rgb(0.5, bg[0] * 1.05, bg[1] * 1.05, bg[2] * 1.05)
            g.add_color_stop_rgb(1, bg[0] * 0.7, bg[1] * 0.7, bg[2] * 0.7)
            cr.set_source(g)
            cr.paint()
            cr.set_source_rgba(1, 1, 1, 0.035)
            for y in range(0, H, 2):
                cr.rectangle(0, y, W, 1)
            cr.fill()
        # 皮肤要求的话叠 CRT 扫描线
        if sk["scan"]:
            cr.set_source_rgba(*hex_rgb(pal["ink"]), 0.030)
            for yy in range(0, H, 3):
                cr.rectangle(0, yy, W, 1)
            cr.fill()


# ---------------------------------------------------------------- 磁贴板（tiles 布局）
class TileBoard(Gtk.DrawingArea):
    """磁贴仪表盘：频率 / 信号 / 状态 三块卡片，全是皮肤色。"""

    def __init__(self, app):
        super().__init__()
        self.app = app
        self.set_size_request(-1, 250)
        self.connect("draw", self.on_draw)

    def on_draw(self, _w, cr):
        a = self.app
        W = self.get_allocated_width()
        H = self.get_allocated_height()
        pal = a.skin()["pal"]
        card = hex_rgb(pal["panel"])
        ink = hex_rgb(pal["ink"])
        dim = hex_rgb(pal["dim"])
        acc = hex_rgb(pal["accent"])
        r = a.skin()["radius"]
        w1 = W * 0.42
        w2 = W * 0.26
        gap = 14
        # 频率卡
        rounded(cr, 0, 0, w1, H, r)
        cr.set_source_rgb(*card)
        cr.fill()
        text(cr, "频率", 26, 22, 13, dim, weight=1)
        text(cr, "%.2f" % (a.radio.freq / 1000.0), 22, 46, 92, ink, weight=2)
        text(cr, "MHz", 22 + 26, H - 44, 20, dim, weight=1)
        text(cr, "%s · %s" % (clean(a.radio.ps) or "----",
                              "立体声" if a.stereo else "单声道"),
             22, H - 22, 16, acc, weight=1)
        # 信号卡
        x = w1 + gap
        rounded(cr, x, 0, w2, H, r)
        cr.set_source_rgb(*card)
        cr.fill()
        text(cr, "信号", x + 20, 22, 13, dim, weight=1)
        text(cr, "%d%%" % int(100 * a.signal / 65535.0), x + 16, 46, 62, acc, weight=2)
        text(cr, "%d · %.0f dBm" % (a.signal, sig_dbm(a.signal)), x + 18, 118, 14, dim)
        barw = w2 - 36
        rounded(cr, x + 18, H - 54, barw, 12, 6)
        cr.set_source_rgba(1, 1, 1, 0.12)
        cr.fill()
        rounded(cr, x + 18, H - 54, barw * min(1.0, a.signal / 65535.0), 12, 6)
        cr.set_source_rgb(*acc)
        cr.fill()
        text(cr, "%.0f dBm" % sig_dbm(a.signal), x + 18, H - 26, 13, dim)
        # 状态卡
        x2 = x + w2 + gap
        w3 = W - x2
        rounded(cr, x2, 0, w3, H, r)
        cr.set_source_rgb(*card)
        cr.fill()
        text(cr, "状态", x2 + 20, 22, 13, dim, weight=1)
        rows = [("调谐器", "MT6631", ink), ("音量", "%d%%" % a.volume, ink),
                ("录音", "开" if a.rec_proc else "关", acc if a.rec_proc else dim),
                ("输出", a.output, ink)]
        step = (H - 60) / len(rows)
        for i, (k, v, col) in enumerate(rows):
            y = 50 + i * step
            text(cr, k, x2 + 20, y, 14, dim)
            text(cr, v, x2 + w3 - 20, y, 15, col, weight=1, anchor="right")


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


def frame_panel(cr, w, h, r, col, aa=1.0, gap=5.0, wide=1.8, corners=True):
    """荧光线框的双线边框 + 四角加粗转角（所有面板统一用它）。"""
    for lw, al in ((wide * 3.2, 0.10 * aa), (wide, 0.90 * aa)):
        cr.set_source_rgba(col[0], col[1], col[2], al)
        cr.set_line_width(lw)
        rounded(cr, 0.9, 0.9, w - 1.8, h - 1.8, r)
        cr.stroke()
    cr.set_source_rgba(col[0], col[1], col[2], 0.42 * aa)
    cr.set_line_width(max(1.0, wide * 0.55))
    rounded(cr, gap, gap, w - 2 * gap, h - 2 * gap, max(2.0, r - gap))
    cr.stroke()
    if corners:
        L = max(14.0, min(w, h) * 0.055)
        cr.set_source_rgba(col[0], col[1], col[2], 0.95 * aa)
        cr.set_line_width(wide * 1.7)
        cr.set_line_cap(cairo.LINE_CAP_BUTT)
        for cx0, cy0, dx, dy in ((gap + 2, gap + 2, 1, 1),
                                 (w - gap - 2, gap + 2, -1, 1),
                                 (gap + 2, h - gap - 2, 1, -1),
                                 (w - gap - 2, h - gap - 2, -1, -1)):
            cr.move_to(cx0 + L * dx, cy0)
            cr.line_to(cx0, cy0)
            cr.line_to(cx0, cy0 + L * dy)
        cr.stroke()


# ---------------------------------------------------------------- LCD 面板
class LCD(Gtk.DrawingArea):
    """主显示屏（参考手持机的 LCD）：底色可在设置里换，文字自动取对比色。"""

    def __init__(self, app):
        super().__init__()
        self.app = app
        self.mode = "panel"               # panel / plain / bare（由皮肤布局决定）
        self.set_size_request(-1, 240)
        self.connect("draw", self.on_draw)
        self.t0 = time.time()
        self._anim_until = 0.0            # 只有这段时间内才跑 CRT 动画（待机不烧 CPU）
        self._timer = False

    def poke(self, secs=1.2):
        """刚调台/刚出提示时动一下 CRT 效果，之后静止。"""
        self._anim_until = time.time() + secs
        if not self._timer:
            self._timer = True
            GLib.timeout_add(100, self._tick)

    def _tick(self):
        if getattr(self.app, "_closing", False):
            self._timer = False
            return False
        self.queue_draw()
        if time.time() > self._anim_until:
            self._timer = False
            return False
        return True

    def on_draw(self, _w, cr):
        a = self.app
        W = self.get_allocated_width()
        H = self.get_allocated_height()
        mode = getattr(self, "mode", "panel")
        # 面板高度按比例缩放（不同窗口高度都能看）。classic 布局里这块屏幕跟右边
        # 的信号列同高，通常 280–320 px；按"内容刚好铺满"的比例取 k，
        # 数字才会跟着变大、底部也不会积一条空白。
        k = H / (225.0 if mode == "panel" else 300.0)
        pal = a.skin()["pal"]
        if mode == "panel":
            bg = a.lcd_rgb()
            ink = ink_for(bg)
            hint = a.theme.get("lcd_ink")
            if hint:
                c = hex_rgb(hint)
                lum = lambda rgb: 0.2126 * rgb[0] + 0.7152 * rgb[1] + 0.0722 * rgb[2]
                if abs(lum(c) - lum(bg)) > 0.35:      # 和底色对比够才用自定义墨色
                    ink = c
        else:
            bg = hex_rgb(pal["window"])
            ink = hex_rgb(pal["ink"])
        dim = tuple(c * 0.55 + b2 * 0.45 for c, b2 in zip(ink, bg))
        if mode == "bare":                 # 终端风：纯等宽文字块
            self._draw_bare(cr, W, H, pal, k)
            return
        if mode == "plain":
            self._draw_plain(cr, W, H, ink, dim, pal, k)
            return

        outline = a.skin()["panel_style"] == "outline"
        if outline:
            # 荧光线框：内部是带透明度的深底，四周霓虹描边（颜色/透明度可调）
            ar = a.area_rgb("lcd")
            aa = a.area_a("lcd")
            rr_ = a.skin()["radius"]
            cr.set_source_rgba(bg[0] * 0.30, bg[1] * 0.30, bg[2] * 0.35,
                               0.55 * max(0.15, aa))
            rounded(cr, 0, 0, W, H, rr_)
            cr.fill()
            frame_panel(cr, W, H, rr_, ar, aa, gap=6.0, wide=2.0)
            ink = hex_rgb(a.area("lcd")["color"])
            dim = tuple(c * 0.5 + b2 * 0.5 for c, b2 in zip(ink, bg))
        else:
            cr.set_source_rgb(0.02, 0.02, 0.04)
            rounded(cr, 0, 0, W, H, 8)
            cr.fill()
            cr.set_source_rgb(*bg)
            rounded(cr, 5, 5, W - 10, H - 10, 5)
            cr.fill()
            # 霓虹双线外框
            frame_panel(cr, W, H, 8, ink, 0.9, gap=5.0, wide=1.5)
        t = time.time() - self.t0
        # CRT 扫描线（慢速下移，看起来像在刷新）
        off = int(t * 9) % 4
        cr.set_source_rgba(*ink, 0.05)
        for yy in range(10 + off, H - 10, 4):
            cr.rectangle(8, yy, W - 16, 1)
        cr.fill()
        # 一条缓慢下扫的亮带 + 轻微随机微闪
        band = H * 0.18
        by = ((t * 55) % (H + band)) - band
        grad = cairo.LinearGradient(0, by, 0, by + band)
        grad.add_color_stop_rgba(0.0, ink[0], ink[1], ink[2], 0.0)
        grad.add_color_stop_rgba(0.5, ink[0], ink[1], ink[2], 0.055)
        grad.add_color_stop_rgba(1.0, ink[0], ink[1], ink[2], 0.0)
        cr.set_source(grad)
        cr.rectangle(6, max(6, by), W - 12, min(band, H - 12 - max(6, by)))
        cr.fill()
        # HUD 四角角标
        cr.set_source_rgba(*ink, 0.85)
        cr.set_line_width(2)
        for cx0, cy0, dx, dy in ((10, 10, 1, 1), (W - 10, 10, -1, 1),
                                 (10, H - 10, 1, -1), (W - 10, H - 10, -1, -1)):
            cr.move_to(cx0 + 16 * dx, cy0)
            cr.line_to(cx0, cy0)
            cr.line_to(cx0, cy0 + 12 * dy)
        cr.stroke()

        x0, y0 = 26, 20 * k
        mode = "STEREO" if getattr(a, "stereo", False) else "MONO"
        text(cr, "FM", x0, y0, 20 * k, ink)
        text(cr, mode, x0 + 52 * k, y0, 20 * k, ink)
        text(cr, "STEP 10kHz", W / 2, y0, 17 * k, ink, anchor="center")
        n = len(a.stations)
        idx = a.station_index() + 1 if n else 0
        text(cr, "CH %d/%d" % (idx, n), W - x0, y0, 20 * k, ink, anchor="right")

        f = a.radio.freq / 1000.0
        num_size = min(108 * k, (W - 60 * k) / 3.6)
        num_top = y0 + 26 * k
        num_w = 0.0
        # 调台时数字短促"滑入"并闪一下（220 ms）
        pr = getattr(a, "freq_anim", 0.0)
        num_ink = (hex_rgb(a.area("freq")["color"])
                   if a.skin()["panel_style"] == "outline" else ink)
        if pr > 0.02:
            # 调台瞬间：品红残影 + 亮一点 + 从右侧滑入（只在动画期间多画两遍）
            slide = (1.0 - pr) * 46 * k
            num_ink = tuple(min(1.0, c + (1.0 - c) * pr) for c in ink)
            cr.set_source_rgba(1.0, 0.17, 0.84, 0.30 * pr)
            text(cr, "%.2f" % f, W / 2 + slide * 1.8, num_top,
                 num_size, (1.0, 0.17, 0.84), anchor="center")
            cr.set_source_rgba(num_ink[0], num_ink[1], num_ink[2], 0.22)
            text(cr, "%.2f" % f, W / 2 + slide + 2, num_top,
                 num_size, num_ink, anchor="center")
            cr.set_source_rgb(*num_ink)
            num_w = text(cr, "%.2f" % f, W / 2 + slide, num_top,
                         num_size, num_ink, anchor="center")
        else:
            cr.set_source_rgb(*num_ink)
            num_w = text(cr, "%.2f" % f, W / 2, num_top,
                         num_size, num_ink, anchor="center")
        # MHz 单位紧跟在数字右侧（按实测宽度定位，窄窗口也不会压到数字上）
        text(cr, "MHz", W / 2 + num_w / 2 + 10 * k, num_top + num_size - 26 * k,
             24 * k, dim, anchor="left")

        rule_y = num_top + num_size + 14 * k
        cr.set_source_rgba(*ink, 0.55)
        cr.set_line_width(max(1.5, 2 * k))
        cr.move_to(x0, rule_y)
        cr.line_to(W - x0, rule_y)
        cr.stroke()

        info_y = rule_y + 14 * k
        ps = clean(a.radio.ps) or ""
        if not ps:                       # 没有 RDS 台名时用用户起的别名
            i = a.station_index()
            if i >= 0:
                ps = (a.stations[i].get("name") or "").strip()
        if ps:
            text(cr, ps, x0, info_y, 26 * k, ink, anchor="left")
        else:
            text(cr, "无 RDS 台名", x0, info_y, 22 * k, dim, anchor="left")

        # 右侧：SIG 段条 + 百分比（与台名同一行，不再挤在面板中间）
        segs, seg_h, seg_w = 12, 9 * k, 10 * k
        bar_w = segs * seg_w
        sig_w = 66 * k
        bx = W - x0 - sig_w - bar_w - 6 * k
        by = info_y + 4 * k
        lit = int(round(segs * min(1.0, a.signal / 65535.0)))
        for i in range(segs):
            on = i < lit
            cr.set_source_rgba(*(ink if on else dim), 0.95 if on else 0.26)
            rounded(cr, bx + i * seg_w, by, seg_w - 3 * k, seg_h, 1.5)
            cr.fill()
        text(cr, "SIG %d%%" % int(100 * a.signal / 65535.0), W - x0, info_y,
             16 * k, dim, anchor="right", weight=1)

        rt = clean(a.radio.rt)
        if rt and H - (info_y + 26 * k) > 18 * k:
            text(cr, rt[:60], x0, info_y + 26 * k, 15 * k, dim, weight=1)

        hint = a.hint or ""
        if a.scanning:
            pct = int(100 * a.scan_pos[0] / max(1, a.scan_pos[1]))
            text(cr, "扫描中 %d%%  %.1fMHz" % (pct, a.scan_pos[2] / 1000.0),
                 W - x0, info_y + 26 * k, 16 * k, ink, anchor="right")
            cr.set_source_rgb(*ink)
            rounded(cr, x0, H - 26 * k, (W - 2 * x0) * pct / 100.0, 9 * k, 4.5 * k)
            cr.fill()
        elif hint:
            text(cr, hint[:40], W - x0, info_y + 26 * k, 15 * k, dim,
                 anchor="right", weight=1)


    # ---- 无面板的排版（纸感 / 杂志 / 磁贴）：只有大字和细线 ----
    def _draw_plain(self, cr, W, H, ink, dim, pal, k):
        a = self.app
        acc = hex_rgb(pal["accent"])
        st = a.skin()
        big = 190 * k if H > 240 else 120 * k
        text(cr, "FM", 4, 6 * k, 13, dim, weight=1)
        text(cr, "%s · 立体声" % (clean(a.radio.ps) or "——"), W - 4, 6 * k, 13, dim,
             anchor="right")
        ps = clean(a.radio.ps) or ""
        if ps:
            text(cr, ps, 4, H * 0.16, 26 * k, dim, weight=1)
        y = H * 0.34
        num = "%.2f" % (a.radio.freq / 1000.0)
        nw = 0.0
        if st["freq"] == "outline":
            self._outline_freq(cr, num, 0, y, big, acc)
            nw = len(num) * big * 0.6
        else:
            nw = text(cr, num, 0, y, big, ink, weight=2)
        text(cr, "MHz", nw + 10 * k, y + big - 22 * k, 22 * k, acc, weight=1)
        rt = clean(a.radio.rt)[:52]
        if rt:
            text(cr, rt, 4, H - 18 * k, 16 * k, dim)
        text(cr, "SIG %d%%  ·  %.0f dBm" % (int(100 * a.signal / 65535.0),
                                            sig_dbm(a.signal)),
             W - 4, H - 18 * k, 14 * k, dim, anchor="right")

    # ---- 终端风：一行行等宽文字 ----
    def _draw_bare(self, cr, W, H, pal, k):
        a = self.app
        ink = hex_rgb(pal["ink"])
        dim = hex_rgb(pal["dim"])
        acc = hex_rgb(pal["accent"])
        y = 18 * k
        text(cr, "+" + "-" * 74 + "+", 4, y, 14, dim, weight=1)
        y += 22 * k
        text(cr, "| fm-radio :: %s :: tuner MT6631" % RADIO_DEV, 10, y, 15, ink)
        y += 20 * k
        text(cr, "| %s" % BAND, 10, y, 14, dim)
        y += 26 * k
        text(cr, "> %.2f MHz" % (a.radio.freq / 1000.0), 10, y, 76 * k, ink, weight=2)
        y += 86 * k
        text(cr, "stereo=%s  rssi=%d%%  ps=%s" % ("yes" if a.stereo else "no",
                                                  int(100 * a.signal / 65535.0),
                                                  (clean(a.radio.ps) or "--").replace(" ", "_")),
             10, y, 16, acc)
        y += 22 * k
        text(cr, "rt: %s" % (clean(a.radio.rt) or "…"), 10, y, 14, dim)
        y += 20 * k
        text(cr, "+" + "-" * 74 + "+", 4, y, 14, dim)

    def _outline_freq(self, cr, s, x, y, size, color):
        d = Pango.FontDescription()
        d.set_family(pal_mono(self.app))
        d.set_absolute_size(size * Pango.SCALE)
        d.set_weight(Pango.Weight.BOLD)
        lay = PangoCairo.create_layout(cr)
        lay.set_font_description(d)
        lay.set_text(s, -1)
        w, h = lay.get_pixel_size()
        cr.save()
        cr.move_to(x, y)
        PangoCairo.layout_path(cr, lay)
        cr.set_line_width(2.0)
        cr.set_source_rgba(color[0], color[1], color[2], 0.95)
        cr.stroke_preserve()
        cr.set_source_rgba(color[0], color[1], color[2], 0.10)
        cr.set_line_width(10)
        cr.stroke()
        cr.restore()
        return w, h


# ---------------------------------------------------------------- 指针 S 表
class SMeter(Gtk.DrawingArea):
    """参考图上那圈绿/黄/红刻度和指针。"""

    def __init__(self, app):
        super().__init__()
        self.app = app
        self.set_size_request(-1, 186)
        self.connect("draw", self.on_draw)
        self.peak = 0.0

    def on_draw(self, _w, cr):
        W = self.get_allocated_width()
        H = self.get_allocated_height()
        bg = self.app.meter_rgb()
        ink = ink_for(bg)
        if self.app.skin()["panel_style"] == "outline":
            ink = self.app.area_rgb("gauge")
        hint = self.app.theme.get("meter_ink")
        if hint:
            c = hex_rgb(hint)
            lum = lambda rgb: 0.2126 * rgb[0] + 0.7152 * rgb[1] + 0.0722 * rgb[2]
            if abs(lum(c) - lum(bg)) > 0.35:
                ink = c

        cr.set_source_rgb(0.06, 0.06, 0.06)
        rounded(cr, 0, 0, W, H, 12)
        cr.fill()
        cr.set_source_rgb(*bg)
        rounded(cr, 5, 5, W - 10, H - 10, 9)
        cr.fill()
        outline = self.app.skin()["panel_style"] == "outline"
        frame_panel(cr, W, H, 12,
                    (self.app.area_rgb("gauge") if outline else ink),
                    (self.app.area_a("gauge") if outline else 0.75),
                    gap=5.0, wide=1.7)

        cx, cy = W / 2, H * 0.92
        r = min(W * 0.42, H * 0.72)
        # cairo 的 y 轴朝下，所以"向上开口"要用负角（-0.82π → -0.18π，递增）
        a0, a1 = -math.pi * 0.82, -math.pi * 0.18

        def ang(frac):
            return a0 + (a1 - a0) * frac

        # 刻度带：三段不同透明度，信号越强越实（保持黑白）
        cr.set_line_cap(cairo.LINE_CAP_ROUND)
        for lo, hi, alpha in ((0.00, 0.55, 0.22), (0.55, 0.80, 0.55), (0.80, 1.00, 1.0)):
            for w, a2 in ((20, alpha * 0.20), (12, alpha)):
                cr.set_source_rgba(*ink, a2)
                cr.set_line_width(w)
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
        self.peak = max(frac, self.peak - 0.004)     # 峰值保持：快升慢降
        if self.peak > frac + 0.01:
            tp = ang(self.peak)
            cr.set_source_rgba(1.0, 0.17, 0.84, 0.9)
            cr.set_line_width(2.5)
            cr.move_to(cx + (r - 24) * math.cos(tp), cy + (r - 24) * math.sin(tp))
            cr.line_to(cx + (r - 6) * math.cos(tp), cy + (r - 6) * math.sin(tp))
            cr.stroke()
        t = ang(frac)
        for w, a2 in ((9.0, 0.16), (3.5, 1.0)):
            cr.set_source_rgba(*ink, a2)
            cr.set_line_width(w)
            cr.move_to(cx, cy)
            cr.line_to(cx + (r - 30) * math.cos(t), cy + (r - 30) * math.sin(t))
            cr.stroke()
        cr.set_source_rgb(*ink)
        cr.arc(cx, cy, 8, 0, 2 * math.pi)
        cr.fill()

        text(cr, "信号", 16, 12, 15, ink, weight=2)
        text(cr, "%d" % int(self.app.signal), 16, 30, 24, ink)
        text(cr, "立体声" if getattr(self.app, "stereo", False) else "单声道",
             W - 16, 12, 15, ink, weight=2, anchor="right")
        text(cr, "RSSI", W - 16, 32, 17,
             tuple(c * 0.6 + b * 0.4 for c, b in zip(ink, bg)), anchor="right")


# ---------------------------------------------------------------- 调谐旋钮
# ---------------------------------------------------------------- 频谱坐标轴
class Spectrum(Gtk.DrawingArea):
    """横向频谱：显示每个频点的信号强度，点一下跳到那个频率。

    底部另有缩放条（拖动）和 − / + 按钮；直接在图上左右拖动可以平移，
    滚轮围绕光标缩放。默认显示全段 87.5–108.0 MHz。
    """

    MIN_SPAN = 400       # 最小窗口 0.4 MHz
    H = 300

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
            col = (a.area_rgb("spec") if a.skin()["panel_style"] == "outline"
                   else a.pal_hex("ink"))
            fill_a = 0.16
            line_a = 0.92
        else:
            col = a.pal_hex("dim")
            fill_a = 0.05
            line_a = 0.28
        gtop = min(p[1] for p in seg)
        g = cairo.LinearGradient(0, gtop, 0, bot)
        g.add_color_stop_rgba(0.0, col[0], col[1], col[2], fill_a * 1.9)
        g.add_color_stop_rgba(1.0, col[0], col[1], col[2], 0.015)
        cr.set_source(g)
        cr.move_to(seg[0][0], bot)
        cr.line_to(seg[0][0], seg[0][1])
        self._trace_path(cr, seg)
        cr.line_to(seg[-1][0], bot)
        cr.close_path()
        cr.fill()
        if strong:
            # 霓虹辉光：粗而淡 + 中 + 细而亮，三次描同一路径
            for w, alpha in ((7.0, 0.10), (3.5, 0.22), (1.8, line_a)):
                cr.set_source_rgba(col[0], col[1], col[2], alpha)
                cr.set_line_width(w)
                self._trace_path(cr, seg)
                cr.stroke()
        else:
            cr.set_source_rgba(col[0], col[1], col[2], line_a)
            cr.set_line_width(1.1)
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
        outline = a.skin()["panel_style"] == "outline"
        inkc = a.area_rgb("spec") if outline else a.pal_hex("ink")
        aa = a.area_a("spec")
        if outline:
            _rr = a.skin()["radius"]
            cr.set_source_rgba(*a.pal_hex("panel"), 0.30)
            rounded(cr, 0, 0, W, H, _rr)
            cr.fill()
            frame_panel(cr, W, H, _rr, inkc, aa, gap=5.0, wide=1.8)
        else:
            cr.set_source_rgb(*a.pal_hex("panel"))
            rounded(cr, 0, 0, W, H, 10)
            cr.fill()
            frame_panel(cr, W, H, 8, inkc, 0.85, gap=5.0, wide=1.4)

        # 左侧刻度栏：给刻度文字留出 44 px，绘图区从 pad 开始
        gutter = pad - 8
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
                px_per_tick = (W - 2 * pad) * tick / max(1, span)
                if (tick >= 200 or (f % 500) == 0) and px_per_tick >= 52:
                    text(cr, "%.1f" % (f / 1000.0), x, bot + 5, 12,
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
        neon = (1.0, 0.17, 0.84)                 # 品红
        for w, alpha in ((5.0, 0.18), (1.6, 0.85)):
            cr.set_source_rgba(neon[0], neon[1], neon[2], alpha)
            cr.set_line_width(w)
            cr.set_dash([7, 6])
            cr.move_to(pad, sy)
            cr.line_to(W - pad, sy)
            cr.stroke()
        cr.set_dash([])
        text(cr, "门限 %.0f" % sq, W - pad - 4, sy - 18, 12, neon, weight=1, anchor="right")
        text(cr, "窗口 %d kHz" % (hi - lo),
             W - pad - 4, top + 12, 12, a.pal_hex("dim"), weight=1, anchor="right")

        # 可用频道的小旗标
        for st in a.stations:
            if lo <= st["freq"] <= hi:
                x = self.x_of(st["freq"], W) + pad
                cr.set_source_rgba(1.0, 0.17, 0.84, 0.95)
                cr.rectangle(x - 2.5, top - 3, 5, 10)
                cr.fill()

        # 当前频率指针
        if lo <= a.radio.freq <= hi:
            x = self.x_of(a.radio.freq, W) + pad
            ink = a.pal_hex("ink")
            g = cairo.LinearGradient(x - 26, 0, x + 26, 0)
            g.add_color_stop_rgba(0.0, ink[0], ink[1], ink[2], 0.0)
            g.add_color_stop_rgba(0.5, ink[0], ink[1], ink[2], 0.16)
            g.add_color_stop_rgba(1.0, ink[0], ink[1], ink[2], 0.0)
            cr.set_source(g)
            cr.rectangle(x - 26, top, 52, bot - top)
            cr.fill()
            for w, alpha in ((6.0, 0.14), (2.2, 0.95)):
                cr.set_source_rgba(ink[0], ink[1], ink[2], alpha)
                cr.set_line_width(w)
                cr.move_to(x, top)
                cr.line_to(x, bot)
                cr.stroke()
            cr.set_source_rgb(*ink)
            cr.move_to(x - 7, top)
            cr.line_to(x + 7, top)
            cr.line_to(x, top + 11)
            cr.close_path()
            cr.fill()

        # 左侧刻度栏（右对齐，保证和绘图区不重叠）
        gx = gutter - 6
        text(cr, "dBm", gx, top + 10, 11, a.pal_hex("dim"), weight=1, anchor="right")
        text(cr, "-51", gx, top + 26, 11, a.pal_hex("dim"), weight=1, anchor="right")
        text(cr, "%.0f" % a.display_floor(), gx, bot - 4, 11,
             a.pal_hex("dim"), weight=1, anchor="right")
        text(cr, "%.1f–%.1f" % (lo / 1000.0, hi / 1000.0), gx, bot + 20, 11,
             a.pal_hex("dim"), weight=1, anchor="right")
        if not pts:
            text(cr, "还没有频谱数据，点“扫描存台”", W / 2, (top + bot) / 2 - 8, 16,
                 a.pal_hex("dim"), weight=1, anchor="center")


class SpeakerIcon(Gtk.DrawingArea):
    """自绘扬声器图标（比主题 symbolic 图标在暗底上可靠）。"""

    def __init__(self, app):
        super().__init__()
        self.app = app
        self.set_size_request(30, 26)
        self.connect("draw", self.on_draw)
        GLib.timeout_add(260, self._tick)

    def _tick(self):
        if getattr(self.app, "_closing", False):
            return False
        if self.app.bridge is None:        # 没在放音就不用画
            return True
        self.queue_draw()
        return True

    def on_draw(self, _w, cr):
        ink = self.app.pal_hex("ink")
        W = self.get_allocated_width()
        H = self.get_allocated_height()
        s = min(W, H) / 26.0
        cx, cy = W / 2, H / 2
        cr.set_source_rgba(ink[0], ink[1], ink[2], 0.95)
        cr.set_line_width(2 * s)
        # 喇叭主体
        cr.move_to(cx - 11 * s, cy - 4 * s)
        cr.line_to(cx - 5 * s, cy - 4 * s)
        cr.line_to(cx + 1 * s, cy - 9 * s)
        cr.line_to(cx + 1 * s, cy + 9 * s)
        cr.line_to(cx - 5 * s, cy + 4 * s)
        cr.line_to(cx - 11 * s, cy + 4 * s)
        cr.close_path()
        cr.fill()
        # 声波
        vol = max(0.0, min(1.0, self.app.volume / 100.0))
        pulse = 0.55 + 0.45 * math.sin(time.time() * 3.2)
        for i, rad in enumerate((5, 9, 13)):
            if vol <= i / 3.0:
                continue
            cr.set_source_rgba(ink[0], ink[1], ink[2], 0.95 * (pulse if i == 2 else 1.0))
            cr.set_line_width(2 * s)
            cr.arc(cx + 2 * s, cy, rad * s, -0.9, 0.9)
            cr.stroke()


# ---------------------------------------------------------------- 底部 HUD 信息条
class InfoStrip(Gtk.DrawingArea):
    """底部信息条：RDS（PS/RT/PTY/PI）+ 噪声底/SNR + 录音状态，赛博朋克 HUD 风格。"""

    def __init__(self, app):
        super().__init__()
        self.app = app
        self.set_size_request(-1, 84)
        self.connect("draw", self.on_draw)

    def on_draw(self, _w, cr):
        a = self.app
        W = self.get_allocated_width()
        H = self.get_allocated_height()
        ink = a.pal_hex("ink")
        dim = a.pal_hex("dim")
        if a.skin()["panel_style"] == "outline":
            ar = a.area_rgb("info")
            aa = a.area_a("info")
            ink = ar
            cr.set_source_rgba(*a.pal_hex("panel"), 0.30)
            rounded(cr, 0, 0, W, H, a.skin()["radius"])
            cr.fill()
            frame_panel(cr, W, H, a.skin()["radius"], ar, aa, gap=4.0, wide=1.6)
        else:
            cr.set_source_rgb(*a.pal_hex("panel"))
            rounded(cr, 0, 0, W, H, 6)
            cr.fill()
            frame_panel(cr, W, H, 6, ink, 0.75, gap=4.0, wide=1.2)

        ps = clean(a.radio.ps) or "----"
        pi = ("%04X" % a.radio.pi) if getattr(a.radio, "pi", 0) else "----"
        pty = PTY_NAMES[a.radio.pty] if 0 <= getattr(a.radio, "pty", -1) < len(PTY_NAMES) else "—"
        rt = clean(a.radio.rt) or "等待 RDS 文本…"
        snr = ""
        try:
            floor = min(a.spectrum.values()) if a.spectrum else 0
            if floor:
                snr = "噪底 %.0f｜当前 %.0f dBm" % (
                    sig_dbm(floor), sig_dbm(a.signal))
        except (TypeError, ValueError):
            pass
        rec = "● 录音中 %s" % os.path.basename(getattr(a, "rec_path", "")) \
            if a.rec_proc is not None else ""

        y = max(22, int(H / 2) - 14)      # 信息条矮时靠上、高时竖直居中
        # 窄窗口（底部这条被按钮挤到 ~400 px）时 PTY/PI 列往后收，右上角的
        # "噪底/当前" 让位给录音提示（录音提示比噪底重要）。
        narrow = W < 620
        x_pty = 210 if not narrow else min(210, int(W * 0.38))
        x_pi = 286 if not narrow else min(286, int(W * 0.55))
        text(cr, "PS", 16, y - 13, 10, dim, weight=1)
        text(cr, ps, 16, y, 20, ink, weight=2)
        text(cr, "PTY", x_pty, y - 13, 10, dim, weight=1)
        text(cr, pty, x_pty, y, 16, ink, weight=1)
        text(cr, "PI", x_pi, y - 13, 10, dim, weight=1)
        text(cr, pi, x_pi, y, 16, ink, weight=1)
        right = rec or ("" if narrow else snr)
        if right:
            text(cr, right, W - 16, y + 2, 13, (1.0, 0.17, 0.84) if rec else dim,
                 weight=1, anchor="right")

        text(cr, "RT", 16, y + 28, 10, dim, weight=1)
        text(cr, rt[:70], 44, y + 26, 15, ink, weight=1)


# ---------------------------------------------------------------- 主窗口
class App(Gtk.Window):
    def __init__(self, freq_khz, audio=True):
        super().__init__(title="FM 收音机")
        self.set_default_size(1600, 820)
        # 允许缩得很小；具体怎么让出空间交给 apply_responsive() 动态处理
        self.set_size_request(360, 300)
        self._size_mode = None
        self.connect("size-allocate", self.on_size_allocate)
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
        self.freq_anim = 0.0                 # 调台时数字滑入的动画进度
        self.theme = dict(DEFAULT_THEME)
        self.theme.update(load_json(THEME, {}))
        self.span = [FMIN, FMAX]
        self.mono = False
        self.direct = bool(self.theme.get("direct", False))   # 硬件直通（音量用调谐器）
        self.volume = 70            # 独立音量（系统混音器 0-100；直通时是调谐器 0-15 的百分比）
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
        overlay = Gtk.Overlay()
        self.bgview = BackgroundView(self)
        overlay.add(self.bgview)
        # 顶栏固定不随皮肤变：设置/单声道/暂停/扫描/录音/输出/音量 永远在这里，
        # 这样任何皮肤（那怕是超高的 paper/console）都不会把按钮挤出屏幕。
        # 顶栏用 FlowBox：窗口变窄时按钮自动换行，不会被裁掉/盖住
        # 顶栏用普通 Box（GtkFlowBox 会把子项均匀撑满整行，按钮被拉成大方块）；
        # 窗口太窄时整条顶栏可以横向滚动，保证任何按钮都够得到。
        self.topbar = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        self.topbar.set_valign(Gtk.Align.START)
        self.topbar.set_border_width(8)
        self.body = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=16)
        self.body.set_border_width(16)
        # body 套一层 ScrolledWindow：窗口缩到比内容还小时自动出滚动条，
        # 永远不会出现"按钮被裁掉/盖住够不到"的情况（顶栏在滚动区外，始终可见）。
        self.bodyscroll = Gtk.ScrolledWindow()
        self.bodyscroll.set_policy(Gtk.PolicyType.AUTOMATIC, Gtk.PolicyType.AUTOMATIC)
        self.bodyscroll.set_shadow_type(Gtk.ShadowType.NONE)
        self.bodyscroll.set_overlay_scrolling(False)   # 太小的时候让滚动条一直可见
        self.bodyscroll.set_propagate_natural_width(False)
        self.bodyscroll.set_propagate_natural_height(False)
        root = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=0)
        # Overlay 的 overlay 子控件默认按"自然尺寸"摆，不写这两句缩小窗口会直接裁掉底部
        root.set_hexpand(True)
        root.set_vexpand(True)
        root.set_halign(Gtk.Align.FILL)
        root.set_valign(Gtk.Align.FILL)
        self.topscroll = Gtk.ScrolledWindow()
        self.topscroll.set_policy(Gtk.PolicyType.AUTOMATIC, Gtk.PolicyType.NEVER)
        self.topscroll.set_overlay_scrolling(False)
        self.topscroll.set_shadow_type(Gtk.ShadowType.NONE)
        self.topscroll.add(self.topbar)
        root.pack_start(self.topscroll, False, False, 0)
        self.bodyscroll.add(self.body)
        root.pack_start(self.bodyscroll, True, True, 0)
        overlay.add_overlay(root)
        self.add(overlay)

        self.build_widgets()
        self.build_layout()
        self.sync_bg_anim()

        self.update_output_label()
        vol = self.read_volume()
        if vol is not None:
            self.volume = vol
        self.add_events(Gdk.EventMask.KEY_PRESS_MASK)
        self.connect("key-press-event", self.on_key)
        self.connect("destroy", self.on_destroy)
        self.install_signals()
        GLib.timeout_add(700, self.tick)

    # ------------------------------------------------------------ 界面组装（皮肤驱动）
    def build_widgets(self):  # noqa: C901
        """把所有控件建一次；布局引擎只负责把它们摆到容器里。"""
        self.lcd = LCD(self)
        self.spectrum_view = Spectrum(self)
        self.gainbox = self.build_gainbox()
        self.info = InfoStrip(self)
        self.meter = SMeter(self)
        self.tileboard = TileBoard(self)
        self.volrow = self.build_volrow()
        self.stationlist = self.build_stationlist()

        # 功能按钮不再单独成行：它们直接进顶栏 FlowBox（窗口变窄时自动折行）
        self.mono_btn = Gtk.ToggleButton(label="单声道")
        self.mono_btn.get_style_context().add_class("fn")
        self.mono_btn.connect("clicked", self.on_mono)
        self.pause_btn = Gtk.Button(label="暂停")
        self.pause_btn.get_style_context().add_class("fn")
        self.pause_btn.connect("clicked", self.on_pause)
        scan_btn = Gtk.Button(label="扫描存台")
        scan_btn.get_style_context().add_class("fn")
        scan_btn.connect("clicked", lambda *_: self.scan())
        sweep_btn = Gtk.Button(label="扫窗口")
        sweep_btn.get_style_context().add_class("fn")
        sweep_btn.set_tooltip_text("把当前显示的这段频率扫一遍（结果会保存）")
        sweep_btn.connect("clicked", lambda *_: self.sweep_once())
        self.rec_btn = Gtk.ToggleButton(label="录音")
        self.rec_btn.get_style_context().add_class("fn")
        self.rec_btn.set_tooltip_text("把当前 FM 声音录成 WAV（存到 ~/音乐）")
        self.rec_btn.connect("toggled", self.on_record)
        out_btn = Gtk.Button(label="输出")
        out_btn.get_style_context().add_class("fn")
        out_btn.connect("clicked", self.on_output)
        color_btn = Gtk.Button(label="设置")
        color_btn.get_style_context().add_class("fn")
        color_btn.connect("clicked", self.open_settings)
        self.settings_btn = color_btn
        # 这几个也要留着引用：顶栏直接放它们（不再经过 fn_box）
        self.scan_btn = scan_btn
        self.sweep_btn = sweep_btn
        self.out_btn = out_btn

        # 直接输入 + 输出方式
        self.entry_box = Gtk.Box(spacing=10)
        lbl = Gtk.Label(label="直接输入 MHz")
        lbl.get_style_context().add_class("tag")
        self.entry_box.pack_start(lbl, False, False, 0)
        self.entry = Gtk.Entry()
        self.entry.set_width_chars(7)
        self.entry.set_placeholder_text("91.40")
        self.entry.connect("activate", self.on_entry)
        self.entry_box.pack_start(self.entry, False, False, 0)
        self.out_label = Gtk.Label(label="")
        self.out_label.get_style_context().add_class("tag")
        self.entry_box.pack_end(self.out_label, False, False, 0)

        # 顶栏：功能按钮 + 音量（固定显示，皮肤只影响下面的 body）
        for w in (self.mono_btn, self.pause_btn, self.scan_btn, self.sweep_btn,
                  self.rec_btn, self.out_btn):
            w.set_size_request(104, 38)
            w.set_valign(Gtk.Align.CENTER)
            self.topbar.pack_start(w, False, False, 0)
        spacer = Gtk.Box()
        spacer.set_hexpand(True)
        self.topbar.pack_start(spacer, True, False, 0)
        self.entry_box.set_valign(Gtk.Align.CENTER)
        self.topbar.pack_start(self.entry_box, False, False, 0)
        self.volrow.set_valign(Gtk.Align.CENTER)
        self.topbar.pack_start(self.volrow, False, False, 0)
        self.settings_btn.set_size_request(104, 38)
        self.settings_btn.set_valign(Gtk.Align.CENTER)
        self.topbar.pack_start(self.settings_btn, False, False, 0)

    def _clear(self, box):
        for ch in box.get_children():
            box.remove(ch)

    def _box(self, name, **kw):
        """取（或建）一个布局容器并复用它。

        换皮肤时必须复用同一个 Gtk.Box：如果每次新建、旧容器被 Python 回收，
        它里面的 LCD/频谱/列表会跟着被销毁，再往新容器里摆就会 GTK 断言甚至段错误
        —— 这就是"切主题闪退"的根因（容器一旦销毁，子控件就是 destroyed 状态）。
        """
        boxes = self.__dict__.setdefault("_layout_boxes", {})
        b = boxes.get(name)
        if b is None:
            b = Gtk.Box()
            boxes[name] = b
        else:
            self._clear(b)
        if "orientation" in kw:
            b.set_orientation(kw["orientation"])
        if "spacing" in kw:
            b.set_spacing(kw["spacing"])
        return b

    def build_layout(self):
        """按皮肤的 layout 字段换排版：功能控件都是同一批，只是换个摆法。"""
        if not hasattr(self, "body"):
            return
        layout = self.skin()["layout"]
        # 所有复用容器先清空：否则上一个布局用过的容器还攥着 LCD/频谱/列表，
        # 再 pack 到新容器里就会触发 gtk_box_pack 断言（child 已经有 parent）。
        for b in list(self.__dict__.get("_layout_boxes", {}).values()):
            self._clear(b)
        self._clear(self.body)
        for b in (self.body,):
            b.set_orientation(Gtk.Orientation.HORIZONTAL)
            b.set_spacing(16)
            b.set_border_width(16)

        def fix_width(widget, px):
            """把一列钉死成固定宽度（不参与横向拉伸）。

            必须 set_hexpand_set(True)：频道列表里的别名输入框是 hexpand 的，
            hexpand 会沿父链传播（gtk_widget_compute_expand），GtkBox 于是认为整列
            "可拉伸"并吃掉多出来的宽度 —— 表现就是左侧面板缩回自然宽度、窗口中间
            留下一大片空框（2026-11-11 那个 bug）。
            """
            widget.set_size_request(px, -1)
            widget.set_hexpand_set(True)
            widget.set_hexpand(False)

        if layout == "tiles":
            self.lcd.mode = "plain"
            self.body.set_orientation(Gtk.Orientation.VERTICAL)
            self.body.pack_start(self.tileboard, False, False, 0)
            mid = self._box("mid", spacing=16)
            mid.pack_start(self.spectrum_view, True, True, 0)
            rstack = self._box("rstack", orientation=Gtk.Orientation.VERTICAL, spacing=8)
            rstack.pack_start(self.stationlist, True, True, 0)
            rstack.pack_start(self.actbox, False, False, 0)
            fix_width(rstack, 460)
            self.stationlist.set_size_request(-1, -1)
            mid.pack_start(rstack, False, False, 0)
            self.body.pack_start(mid, True, True, 0)
            self.lcd.hide()

        elif layout == "paper":
            self.lcd.mode = "plain"
            self.lcd.set_size_request(-1, 210)
            self.body.set_orientation(Gtk.Orientation.VERTICAL)
            self.body.pack_start(self.lcd, False, False, 0)
            self.spectrum_view.set_size_request(-1, 150)
            self.body.pack_start(self.spectrum_view, True, True, 0)
            low = self._box("low", spacing=16)
            self.stationlist.set_size_request(-1, 150)
            low.pack_start(self.stationlist, True, True, 0)
            fix_width(self.actbox, 300)
            low.pack_end(self.actbox, False, False, 0)
            self.body.pack_start(low, True, True, 0)

        elif layout == "console":
            self.lcd.mode = "bare"
            self.lcd.set_size_request(-1, 230)
            self.body.set_orientation(Gtk.Orientation.VERTICAL)
            self.body.set_spacing(10)
            self.body.pack_start(self.lcd, False, False, 0)
            self.spectrum_view.set_size_request(-1, 200)
            self.body.pack_start(self.spectrum_view, True, True, 0)
            lowc = self._box("lowc", spacing=10)
            self.stationlist.set_size_request(-1, 190)
            lowc.pack_start(self.stationlist, True, True, 0)
            fix_width(self.actbox, 260)
            lowc.pack_end(self.actbox, False, False, 0)
            self.body.pack_start(lowc, True, True, 0)

        else:                                    # classic
            # 两行两列，整幅宽度都用上（用户 2026-11-11 指定的排布）：
            #   上行：[ 大屏频率 | 信号表 + 门限/增益/缩放 ]
            #   下行：[ 频谱 + RDS 信息条 | 频道列表 + 调台/存台按钮 ]
            # 右侧两行共用同一个宽度（RCOL_FRAC），所以大屏和频谱必然等长；
            # 按钮摆在频道列表正下方 = 窗口最右下角，那块空位不再浪费。
            self.lcd.mode = "panel"
            self.body.set_orientation(Gtk.Orientation.VERTICAL)
            self.body.set_spacing(10)
            top = self._box("top", orientation=Gtk.Orientation.HORIZONTAL, spacing=12)
            main = self._box("main", orientation=Gtk.Orientation.HORIZONTAL, spacing=12)
            self.body.pack_start(top, False, True, 0)
            self.body.pack_start(main, True, True, 0)

            rtop = self._box("rtop", orientation=Gtk.Orientation.VERTICAL, spacing=10)
            self.right_top = rtop
            rtop.pack_start(self.meter, False, False, 0)       # 信号表在上
            rtop.pack_start(self.gainbox, False, False, 0)     # 门限/增益/缩放 + 重筛
            fix_width(rtop, 336)          # 初始值，真实宽度由 apply_responsive 给
            top.pack_start(self.lcd, True, True, 0)
            top.pack_end(rtop, False, False, 0)

            lmid = self._box("lmid", orientation=Gtk.Orientation.VERTICAL, spacing=10)
            lmid.pack_start(self.spectrum_view, True, True, 0)
            lmid.pack_start(self.info, False, False, 0)        # RDS 信息条在左下
            main.pack_start(lmid, True, True, 0)

            rbot = self._box("rbot", orientation=Gtk.Orientation.VERTICAL, spacing=10)
            self.right_bot = rbot
            self.stationlist.set_size_request(-1, -1)
            rbot.pack_start(self.stationlist, True, True, 0)   # 列表吃掉余高
            rbot.pack_start(self.actbox, False, False, 0)      # 按钮钉在最右下角
            fix_width(rbot, 336)
            main.pack_end(rbot, False, False, 0)
            fix_width(self.stationlist, 336)
            main.pack_end(self.stationlist, False, False, 0)

        self.body.set_size_request(-1, -1)
        self.body.show_all()
        if layout == "tiles":
            self.lcd.hide()
        # show_all() 会把 apply_responsive() 隐藏过的控件又显示出来，收尾再套一次
        self.apply_responsive(getattr(self, "_size_mode", None) or "wide")

    # ------------------------------------------------------------ 响应式
    def on_size_allocate(self, _w, alloc):
        """窗口变大变小都跟着重排（用户要求：缩小窗口时 UI 也要跟着变）。

        分三档：
          wide   >= 1200 且 >= 700 高   —— 原样
          mid    < 1200 宽或 < 700 高   —— 收紧 LCD/频谱最小高度，隐藏 RDS 信息条
          small  < 900 宽 或 < 560 高   —— 再收紧，并隐藏 S 表（纯装饰）
        """
        mode = "wide"
        if alloc.width < 1200 or alloc.height < 700:
            mode = "mid"
        if alloc.width < 900 or alloc.height < 560:
            mode = "small"
        # 内容区高度 = 窗口高 - 顶栏（顶栏高度随换行变化，直接量）
        top = self.topscroll.get_allocated_height() if hasattr(self, "topscroll") else 56
        body_h = max(200, alloc.height - top - 26)
        self._win_w = alloc.width
        # 面板尺寸全部按高度比例算，所以高度变了也要重算（只比档位不够）
        bucket = body_h // 40
        if mode == self._size_mode and bucket == getattr(self, "_size_bucket", -1):
            return
        self._size_mode, self._size_bucket, self._body_h = mode, bucket, body_h
        self.apply_responsive(mode)

    def body_height(self):
        """内容区可用高度（窗口高 - 顶栏 - 边距），未知时按默认窗口估一个。"""
        h = getattr(self, "_body_h", 0)
        return h if h > 200 else 698

    def apply_responsive(self, mode):
        """所有面板都跟着窗口缩放（用户要求：不能只有左边的面板会变）。

        竖向按内容区高度取比例，横向按窗口宽度取比例：
          classic：上行 = 大屏 | 信号表+门限（行高由右边那段决定，大屏跟着拉到同高）
                   下行 = 频谱 + [RDS | 按钮] | 频道列表（拉到底部）
                    信号表 ~21% 高、RDS 信息条 ~16% 高，频谱吃掉剩下全部。
          其它布局还是老规矩：左列 LCD ~30% 高、频谱吃掉剩余。
        """
        compact = mode != "wide"
        tiny = mode == "small"
        h = self.body_height()
        w = getattr(self, "_win_w", 1600)
        layout = self.skin()["layout"]
        frac = 0.34 if layout == "paper" else (0.28 if layout == "console" else 0.30)
        if hasattr(self, "lcd"):
            if layout == "classic":
                # 只给下限：真实高度由同一行右边的「信号表 + 门限」自然高决定，
                # 大屏再竖着填满整行（否则底部会积一块空白）。
                self.lcd.set_size_request(-1, 150 if compact else 180)
            else:
                self.lcd.set_size_request(-1, max(140, min(300, int(h * frac))))
            self.lcd.set_hexpand(True)
        if hasattr(self, "spectrum_view"):
            base = {"paper": 150, "console": 200, "tiles": 300}.get(layout, 300)
            full = max(110, min(base, int(h * 0.34)))
            self.spectrum_view.set_size_request(-1, max(110, full // 2) if compact else full)
        if hasattr(self, "zoom_row"):
            self.zoom_row.set_visible(not compact)
        if hasattr(self, "info"):
            if layout == "classic":
                self.info.set_size_request(-1, max(78, min(130, int(h * 0.16))))
                # classic 里信息条独占底部一条，缩窗口时也别藏（只藏 S 表）
                self.info.set_visible(not tiny)
            else:
                self.info.set_size_request(-1, 64 if compact else 84)
                self.info.set_visible(not compact)
        if hasattr(self, "meter"):
            if layout == "classic":
                self.meter.set_size_request(-1, max(120, min(190, int(h * 0.21))))
            else:
                self.meter.set_size_request(-1, max(110, min(210, int(h * 0.22))))
            self.meter.set_visible(not tiny)
        if hasattr(self, "tileboard"):
            self.tileboard.set_size_request(-1, max(150, min(280, int(h * 0.34))))
        if hasattr(self, "stationlist"):
            sw = getattr(self, "list_scroller", None)
            if sw is not None:
                sw.set_min_content_height(max(70, min(210, int(h * 0.20))))
            if layout == "classic":
                # 信号列和频道列表（+按钮）共用同一个宽度，大屏与频谱才会等长
                rw = int(w * RCOL_FRAC)
                if hasattr(self, "right_top"):
                    self.right_top.set_size_request(rw, -1)
                if hasattr(self, "right_bot"):
                    self.right_bot.set_size_request(rw, -1)
        if hasattr(self, "actbox") and layout != "classic":
            self.actbox.set_size_request(max(276, min(420, int(w * 0.26))), -1)
        self._apply_extra_css(mode)

    def _apply_extra_css(self, mode):
        """档位影响的 CSS（紧凑时按钮更矮，省出纵向空间）。"""
        p = Gtk.CssProvider()
        css = ("button.fn { min-height: %dpx; padding: 0 12px; }"
               % (40 if mode == "wide" else 34))
        p.load_from_data(css.encode())
        Gtk.StyleContext.add_provider_for_screen(
            Gdk.Screen.get_default(), p, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION + 1)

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

    # ------------------------------------------------------------ 扫窗口（单次）
    def sweep_once(self):
        """把当前窗口扫一遍，更新频谱并保存（不动电台列表）。"""
        if getattr(self, "_sweeping", False):
            return
        self._sweeping = True
        self.hint = "正在扫 %.1f–%.1f MHz …" % (self.span[0] / 1000.0,
                                               self.span[1] / 1000.0)
        self.queue_draws()
        threading.Thread(target=self._sweep_loop, daemon=True).start()

    def _sweep_loop(self):
        lo, hi = self.span
        step = max(25, int((hi - lo) / 64))
        f = lo
        while f <= hi and getattr(self, "_sweeping", False):
            if f not in BLOCKED:
                try:
                    self.radio.tune(f)
                    time.sleep(0.03)
                    sig = self.radio.signal()
                    self.spectrum[f] = sig
                    self.peak[f] = max(sig, self.peak.get(f, 0))
                except OSError:
                    break
            f += step
        GLib.idle_add(self._sweep_done)

    def _sweep_done(self):
        self._sweeping = False
        self.save_spectrum()
        self.hint = "窗口已扫完并保存"
        self.spectrum_view.queue_draw()
        self.queue_draws()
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
    def build_volrow(self):
        row = Gtk.Box(spacing=10)
        self.vol_btn = Gtk.Button()
        self.vol_btn.get_style_context().add_class("fn")
        self.vol_btn.set_size_request(96, 46)
        self.vol_btn.set_tooltip_text("音量：点开拖动调节")
        self.vol_icon = SpeakerIcon(self)
        self.vol_btn.set_image(self.vol_icon)
        self.vol_pct = Gtk.Label(label="%d%%" % self.volume)
        self.vol_pct.get_style_context().add_class("gval")
        row.pack_start(self.vol_btn, False, False, 0)
        row.pack_start(self.vol_pct, False, False, 0)

        pop = Gtk.Popover.new(self.vol_btn)
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        box.set_border_width(14)
        ttl = Gtk.Label(label="音量")
        ttl.get_style_context().add_class("tag")
        ttl.set_xalign(0)
        box.pack_start(ttl, False, False, 0)
        self.vol_scale = Gtk.Scale.new_with_range(Gtk.Orientation.HORIZONTAL, 0, 100, 1)
        self.vol_scale.set_size_request(260, -1)
        self.vol_scale.set_value(self.volume)
        self.vol_scale.set_draw_value(True)
        # 存下 handler id：sync_volume_ui() 里要用它挡住回环，
        # 用 handler_block_by_func(self.set_volume) 是错的（这里连的是 lambda，
        # 按函数身份找不到，会抛 TypeError: nothing connected to ...）。
        self._vol_hid = self.vol_scale.connect(
            "value-changed", lambda sc: self.set_volume(int(sc.get_value())))
        box.pack_start(self.vol_scale, False, False, 0)
        mute = Gtk.Button(label="静音 / 恢复")
        mute.get_style_context().add_class("tiny")
        mute.connect("clicked", lambda *_: self.toggle_mute())
        box.pack_start(mute, False, False, 0)
        # 直通 = 厂家硬件路径：不起 arecord/ffmpeg（更省电），但声音绕过
        # PipeWire，系统音量/静音管不住、滑条改成调谐器的 16 级增益。
        self.direct_chk = Gtk.CheckButton(label="硬件直通（省电，音量用调谐器）")
        self.direct_chk.set_active(bool(getattr(self, "direct", False)))
        self.direct_chk.connect("toggled", lambda b: self.on_direct(b.get_active()))
        box.pack_start(self.direct_chk, False, False, 0)
        box.show_all()
        pop.add(box)
        self.vol_pop = pop
        self.vol_btn.connect("clicked", lambda *_: pop.popup())
        return row

    def toggle_mute(self):
        if self.volume > 0:
            self._vol_saved = self.volume
            self.set_volume(0)
        else:
            self.set_volume(getattr(self, "_vol_saved", 60))

    def sync_volume_ui(self):
        if hasattr(self, "vol_pct"):
            self.vol_pct.set_text("%d%%" % self.volume)
        if hasattr(self, "vol_scale"):
            if abs(self.vol_scale.get_value() - self.volume) > 0.5:
                hid = getattr(self, "_vol_hid", None)
                if hid is not None:
                    self.vol_scale.handler_block(hid)
                self.vol_scale.set_value(self.volume)
                if hid is not None:
                    self.vol_scale.handler_unblock(hid)

    def direct_mode(self):
        """直通模式：声音绕过 PipeWire，音量只能用调谐器的 16 级数字增益。"""
        return bool(getattr(self, "direct", False))

    def read_volume(self):
        """直通模式读调谐器音量；否则从 wpctl 读默认输出的音量（0-100）。"""
        if self.direct_mode():
            return int(round(self.radio.volume() * 100 / 15))
        return self._read_sink_volume()

    def _read_sink_volume(self):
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
        if self.direct_mode():
            # 直通模式：滑条 = 调谐器数字增益 0-15（系统音量完全不参与）
            try:
                self.radio.set_volume(round(self.volume * 15 / 100))
            except (OSError, ValueError):
                pass
            self.hint = "直通音量 %d%%（调谐器）" % self.volume
        else:
            try:
                subprocess.run(["wpctl", "set-volume", "@DEFAULT_AUDIO_SINK@",
                                "%d%%" % self.volume],
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                               timeout=4, check=False)
            except (OSError, subprocess.SubprocessError):
                pass
            self.hint = "音量 %d%%" % self.volume
        self.sync_volume_ui()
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
        """改门限：只影响"哪些台算可用"，不会删掉存台（删除是「按门限重筛」按钮）。"""
        self.theme["squelch"] = max(DBM_MIN, min(DBM_MAX - 1.0, float(dbm)))
        self.save_theme()
        self.sync_gainbox()
        # 门限变了以后"哪些台算可用"就变了，列表要立刻跟着变（存台本身不删）
        self.refresh_station_list()
        self.queue_draws()

    def set_gain(self, db):
        self.theme["gain"] = max(0.0, min(36.0, float(db)))
        self.save_theme()
        self.sync_gainbox()
        self.queue_draws()

    def build_gainbox(self):
        """门限 / 增益 / 缩放 + 重筛：每行一条，紧凑不占高度。"""
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6)
        box.set_valign(Gtk.Align.START)

        def row(title, tooltip, val_class, on_minus, on_plus, extra=None):
            r = Gtk.Box(spacing=8)
            lbl = Gtk.Label(label=title)
            lbl.get_style_context().add_class("tag")
            lbl.set_xalign(0)
            lbl.set_tooltip_text(tooltip)
            lbl.set_size_request(52, -1)
            r.pack_start(lbl, False, False, 0)
            val = Gtk.Label(label="")
            val.get_style_context().add_class(val_class)
            val.set_xalign(0)
            r.pack_start(val, True, True, 0)
            for text, cb in (("−", on_minus), ("+", on_plus)):
                b = Gtk.Button(label=text)
                b.get_style_context().add_class("tiny")
                b.set_size_request(38, 30)
                b.connect("clicked", lambda _b, f=cb: f())
                r.pack_start(b, False, False, 0)
            if extra is not None:
                r.pack_start(extra, False, False, 0)
            box.pack_start(r, False, False, 0)
            return val

        self.sq_label = row("门限", "低于门限的信号不算台：滤掉干扰/弱信号", "gval",
                            lambda: self.set_squelch(self.squelch_db() - 2),
                            lambda: self.set_squelch(self.squelch_db() + 2))
        self.gn_label = row("增益", "调大 = 显示更弱的信号；调小 = 只看强台", "gval",
                            lambda: self.set_gain(self.theme.get("gain", 24.0) - 4),
                            lambda: self.set_gain(self.theme.get("gain", 24.0) + 4))

        full = Gtk.Button(label="全段")
        full.get_style_context().add_class("tiny")
        full.set_size_request(52, 30)
        full.set_tooltip_text("频谱缩放回到整段 87.5–108.0 MHz")
        full.connect("clicked", lambda *_: (self.zoom_reset(), self.sync_zoom_scale()))
        self.zoom_row = row("缩放", "频谱横向缩放（滚轮/双击图上也能缩放）", "tag",
                            lambda: self.zoom_step(1.6),
                            lambda: self.zoom_step(1 / 1.6), extra=full)

        rescan = Gtk.Button(label="按门限重筛")
        rescan.get_style_context().add_class("tiny")
        rescan.set_size_request(-1, 30)
        rescan.set_tooltip_text("用当前门限把已存的频道重新过滤一遍")
        rescan.connect("clicked", lambda *_: self.refilter_stations())
        box.pack_start(rescan, False, False, 0)
        self.sync_gainbox()          # 首次显示就要有数字（原来只有改动时才刷新）
        return box

    def sync_gainbox(self):
        if not hasattr(self, "sq_label"):
            return
        self.sq_label.set_markup("<b>%.0f</b> <small>dBm</small>" % self.squelch_db())
        self.gn_label.set_markup("<b>%.0f</b> <small>dB</small>"
                                 % float(self.theme.get("gain", 24.0)))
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
        self.list_scroller = sw
        sw.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
        sw.set_overlay_scrolling(False)      # 行数多的时候滚动条要看得见
        sw.set_shadow_type(Gtk.ShadowType.NONE)
        sw.set_min_content_height(110)
        # 三列网格（频率 / 别名 / 信号）的表头
        self.list_head = Gtk.Grid(column_spacing=10)
        self.list_head.set_border_width(4)
        h1 = Gtk.Label(label="频率")
        h2 = Gtk.Label(label="别名")
        h3 = Gtk.Label(label="信号")
        h1.set_xalign(0); h2.set_xalign(0); h3.set_xalign(1)
        h1.set_size_request(96, -1); h3.set_size_request(56, -1)
        for w, c, x, e in ((h1, 0, 0, False), (h2, 1, 0, True), (h3, 2, 1, False)):
            w.get_style_context().add_class("colhead")
            if e:
                self.list_head.attach(w, c, 0, 1, 1)
            else:
                self.list_head.attach(w, c, 0, 1, 1)
        box.pack_start(self.list_head, False, False, 0)
        self.station_list = Gtk.ListBox()
        self.station_list.set_selection_mode(Gtk.SelectionMode.SINGLE)
        self.station_list.set_activate_on_single_click(True)
        self.station_list.connect("row-activated", self.on_station_activated)
        sw.add(self.station_list)
        box.pack_start(sw, True, True, 0)

        # 频道操作按钮：一整行 tiny 按钮（早先分三行 'fn' 按钮，占掉 ~120 px，
        # 在 paper/console 这类竖向排版的皮肤里会把最后一行挤出屏幕）。
        # 两行按钮（上一台/下一台/微调 一行，存台/别名/删除 一行）：
        # 一行 7 个会把右列最小宽度顶到 554 px，窗口一窄右列就反超左列。
        acts_r1 = Gtk.Box(spacing=6)
        acts_r2 = Gtk.Box(spacing=6)

        def act(row, label, tip, cb):
            b = Gtk.Button(label=label)
            b.get_style_context().add_class("tiny")
            b.set_tooltip_text(tip)
            b.set_size_request(-1, 30)
            b.connect("clicked", lambda *_: cb())
            row.pack_start(b, True, True, 0)
            return b

        act(acts_r1, "◀◀", "上一台（只跳信号高于门限的）", lambda: self.jump(-1))
        act(acts_r1, "▶▶", "下一台（只跳信号高于门限的）", lambda: self.jump(+1))
        act(acts_r1, "微调−", "减 10 kHz", lambda: self.fine(-1))
        act(acts_r1, "微调+", "加 10 kHz", lambda: self.fine(+1))
        act(acts_r2, "存台", "把当前频率存进列表", self.store_current)
        act(acts_r2, "别名", "给选中的频道起名（也可双击）", self.rename_selected)
        act(acts_r2, "删除", "删除选中的频道", self.delete_selected)
        acts_r1.set_homogeneous(True)
        acts_r2.set_homogeneous(True)
        # 按钮不再跟在列表后面：classic 布局把它们摆到频谱下方、RDS 信息条右侧
        # （用户 2026-11-11 的排版），其它布局自己决定放哪。
        self.actbox = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        self.actbox.pack_start(acts_r1, False, False, 0)
        self.actbox.pack_start(acts_r2, False, False, 0)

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
        good = self.usable_stations()
        hidden = len(self.stations) - len(good)
        for st in good:
            row = Gtk.ListBoxRow()
            row.freq = st["freq"]
            hb = Gtk.Grid(column_spacing=10)
            hb.set_border_width(3)
            fl = Gtk.Label(label=mhz(st["freq"]))
            fl.get_style_context().add_class("stfreq")
            fl.set_xalign(0)
            fl.set_size_request(84, -1)
            hb.attach(fl, 0, 0, 1, 1)
            ent = Gtk.Entry()
            ent.set_text(st.get("name", "") or "")
            ent.set_placeholder_text("别名")
            ent.set_width_chars(5)
            ent.set_max_width_chars(14)
            ent.set_hexpand(True)
            ent.get_style_context().add_class("stalias")
            ent.set_tooltip_text("直接在这里输入别名，回车或点别处即保存")
            ent.connect("activate", self.on_alias_commit, st)
            ent.connect("focus-out-event", self.on_alias_commit, st)
            hb.attach(ent, 1, 0, 1, 1)
            sl = Gtk.Label(label="%d%%" % int(st.get("signal", 0) * 100 / 65535))
            sl.get_style_context().add_class("tag")
            sl.set_size_request(48, -1)
            sl.set_xalign(1)
            hb.attach(sl, 2, 0, 1, 1)
            if abs(st["freq"] - cur) < 40:
                hb.get_style_context().add_class("cur")
            row.add(hb)
            self.station_list.add(row)
        self.station_list.show_all()
        if hasattr(self, "list_head"):
            self.list_head.show_all()
        if hidden > 0:
            self.count_label.set_text("%d 台（%d 台低于门限已隐藏）" % (len(good), hidden))
        else:
            self.count_label.set_text("%d 台" % len(good))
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

    def usable_stations(self):
        """信号高于门限的频道才算"可用"。

        下一个/上一个、数字召回、列表显示都只走这一份，避免切到听不清的弱台。
        全部都不达标时退回完整列表（否则会卡住切不了台）。
        """
        sq = dbm_sig(self.squelch_db())
        good = [st for st in self.stations if st.get("signal", 0) >= sq]
        return good or list(self.stations)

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

    # ---- 皮肤（只影响外观） ----
    def skin(self):
        return SKIN_DEFS.get(self.theme.get("skin", SKIN_DEFAULT),
                             SKIN_DEFS[SKIN_DEFAULT])

    def skin_key(self):
        return self.skin()["key"]

    def pal(self, key):
        return self.skin()["pal"][key]

    # ---- 分区颜色与透明度（荧光线框用；其它皮肤也认，只是默认 100%）----
    def area(self, key):
        conf = dict(DEFAULT_AREAS.get(key, {"color": "#22e6ff", "alpha": 100}))
        conf.update((self.theme.get("areas") or {}).get(key) or {})
        return conf

    def area_rgb(self, key):
        return hex_rgb(self.area(key)["color"])

    def area_a(self, key, base=1.0):
        return base * max(0, min(100, self.area(key)["alpha"])) / 100.0

    def set_area(self, key, color=None, alpha=None):
        areas = self.theme.setdefault("areas", {})
        cur = dict(areas.get(key) or {})
        if color is not None:
            cur["color"] = rgb_hex(color)
        if alpha is not None:
            cur["alpha"] = int(max(0, min(100, alpha)))
        areas[key] = cur
        self.save_theme()
        self.apply_css()
        if hasattr(self, "bgview"):
            self.bgview.queue_draw()
        self.queue_draws()

    def sync_bg_anim(self):
        if hasattr(self, "bgview"):
            self.bgview.sync_anim()

    def bg_conf(self):
        conf = dict(DEFAULT_BG)
        conf.update(self.theme.get("bgconf") or {})
        return conf

    def set_bg(self, **kw):
        conf = self.theme.setdefault("bgconf", {})
        conf.update(kw)
        self.save_theme()
        self.sync_bg_anim()

    def pal_hex(self, key):
        val = self.pal(key)
        if isinstance(val, str):
            return hex_rgb(val)
        return val

    def apply_css(self):
        css = build_css(self.skin(), {k: self.area(k) for k in DEFAULT_AREAS})
        provider = Gtk.CssProvider()
        provider.load_from_data(css.encode())
        screen = Gdk.Screen.get_default()
        if getattr(self, "_css_provider", None) is not None:
            Gtk.StyleContext.remove_provider_for_screen(screen, self._css_provider)
        Gtk.StyleContext.add_provider_for_screen(
            screen, provider, Gtk.STYLE_PROVIDER_PRIORITY_USER)
        self._css_provider = provider

    def set_skin(self, key):
        """换皮肤：只换外观（调色/字体/背景/排版），功能完全不动。"""
        if key not in SKIN_DEFS:
            return
        self.theme["skin"] = key
        self.save_theme()
        try:
            self.apply_css()
            self.sync_bg_anim()
            if hasattr(self, "body"):
                self.build_layout()
            self.queue_draws()
            self.hint = "皮肤：%s" % SKIN_DEFS[key]["name"]
        except Exception as exc:                    # 绝不能因为换皮肤把界面搞崩
            import traceback
            traceback.print_exc()
            self.hint = "换皮肤失败：%s（已保留界面）" % exc

    def on_skin_toggled(self, btn, key):
        if btn.get_active():
            self.set_skin(key)

    def on_spec_toggled(self, btn, key):
        if not btn.get_active():
            return
        self.theme["spec"] = key
        self.save_theme()
        if hasattr(self, "spectrum_view"):
            self.spectrum_view.queue_draw()

    def reset_look(self):
        self.theme.update(DEFAULT_THEME)
        self.theme["areas"] = {}
        self.theme["bgconf"] = {}
        self.theme["skin"] = SKIN_DEFAULT
        self.save_theme()
        self.apply_css()
        if hasattr(self, "bgview"):
            self.bgview.queue_draw()
        if hasattr(self, "body"):
            self.build_layout()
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
        """设置对话框：皮肤 / 每个功能区的颜色和透明度 / 背景 / 频谱样式。"""
        dlg = Gtk.Dialog(title="设置 · 皮肤 / 分区颜色与透明度 / 背景",
                         transient_for=self, modal=True)
        dlg.set_default_size(760, 780)
        dlg.add_button("关闭", Gtk.ResponseType.CLOSE)
        outer = dlg.get_content_area()
        outer.set_border_width(14)
        scroll = Gtk.ScrolledWindow()
        scroll.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
        outer.pack_start(scroll, True, True, 0)
        area = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=14)
        area.set_border_width(6)
        scroll.add(area)

        def title(text):
            lbl = Gtk.Label()
            lbl.set_markup("<b>%s</b>" % text)
            lbl.set_xalign(0)
            area.pack_start(lbl, False, False, 0)

        # ---------------- 皮肤（界面显示，与功能无关） ----------------
        title("皮肤（界面显示，随时可换，功能不变）")
        sgrid = Gtk.Grid(row_spacing=8, column_spacing=8)
        sgrid.set_column_homogeneous(True)
        for i, key in enumerate(SKIN_ORDER):
            sk = SKIN_DEFS[key]
            b = Gtk.ToggleButton(label=sk["name"])
            b.get_style_context().add_class("fn")
            b.set_active(self.skin_key() == key)
            b.connect("toggled", self.on_skin_toggled, key)
            sgrid.attach(b, i % 3, i // 3, 1, 1)
        area.pack_start(sgrid, False, False, 0)

        # ---------------- 分区颜色与透明度 ----------------
        title("功能区颜色与透明度（荧光线框皮肤最明显）")
        note = Gtk.Label(label="每个面板可以单独配色和调透明度；100% = 完全不透明。")
        note.set_xalign(0)
        note.set_line_wrap(True)
        note.get_style_context().add_class("tag")
        area.pack_start(note, False, False, 0)

        for key, name in AREA_NAMES:
            row = Gtk.Box(spacing=10)
            lbl = Gtk.Label(label=name)
            lbl.set_xalign(0)
            lbl.set_size_request(120, -1)
            row.pack_start(lbl, False, False, 0)
            cb = Gtk.ColorButton()
            cb.set_use_alpha(False)
            conf = self.area(key)
            cb.set_rgba(Gdk.RGBA(*hex_rgb(conf["color"]), 1.0))
            cb.connect("color-set", lambda b, k=key: self.set_area(
                k, color=(b.get_rgba().red, b.get_rgba().green, b.get_rgba().blue)))
            row.pack_start(cb, False, False, 0)
            sc = Gtk.Scale.new_with_range(Gtk.Orientation.HORIZONTAL, 0, 100, 1)
            sc.set_value(conf["alpha"])
            sc.set_size_request(220, -1)
            sc.set_draw_value(True)
            row.pack_start(sc, True, True, 0)
            sc.connect("value-changed", lambda w2, k=key: self.set_area(
                k, alpha=int(w2.get_value())))
            area.pack_start(row, False, False, 0)

        # ---------------- 背景 ----------------
        title("背景")
        bconf = self.bg_conf()
        brow = Gtk.Box(spacing=10)
        mode_lbl = Gtk.Label(label="背景样式")
        mode_lbl.set_size_request(120, -1)
        mode_lbl.set_xalign(0)
        brow.pack_start(mode_lbl, False, False, 0)
        combo = Gtk.ComboBoxText()
        for mid, mname in (("space", "星空（默认）"), ("color", "纯色"),
                           ("gradient", "渐变"), ("image", "图片")):
            combo.append(mid, mname)
        combo.set_active_id(bconf["mode"])
        combo.connect("changed", lambda c: self.set_bg(mode=c.get_active_id()))
        brow.pack_start(combo, True, True, 0)
        area.pack_start(brow, False, False, 0)

        crow = Gtk.Box(spacing=10)
        c1 = Gtk.Label(label="背景色")
        c1.set_size_request(120, -1)
        c1.set_xalign(0)
        crow.pack_start(c1, False, False, 0)
        cb1 = Gtk.ColorButton()
        cb1.set_rgba(Gdk.RGBA(*hex_rgb(bconf["color"]), 1.0))
        cb1.connect("color-set", lambda b: self.set_bg(color=rgb_hex((
            b.get_rgba().red, b.get_rgba().green, b.get_rgba().blue))))
        crow.pack_start(cb1, False, False, 0)
        c2 = Gtk.Label(label="渐变第二色")
        c2.set_xalign(0)
        crow.pack_start(c2, False, False, 0)
        cb2 = Gtk.ColorButton()
        cb2.set_rgba(Gdk.RGBA(*hex_rgb(bconf["color2"]), 1.0))
        cb2.connect("color-set", lambda b: self.set_bg(color2=rgb_hex((
            b.get_rgba().red, b.get_rgba().green, b.get_rgba().blue))))
        crow.pack_start(cb2, False, False, 0)
        area.pack_start(crow, False, False, 0)

        irow = Gtk.Box(spacing=10)
        i1 = Gtk.Label(label="背景图片")
        i1.set_size_request(120, -1)
        i1.set_xalign(0)
        irow.pack_start(i1, False, False, 0)
        fb = Gtk.FileChooserButton(title="选背景图片",
                                   action=Gtk.FileChooserAction.OPEN)
        flt = Gtk.FileFilter()
        flt.set_name("图片")
        flt.add_mime_type("image/png")
        flt.add_mime_type("image/jpeg")
        fb.add_filter(flt)
        if bconf.get("image") and os.path.exists(bconf["image"]):
            fb.set_filename(bconf["image"])
        fb.connect("file-set", lambda _b: self.set_bg(
            mode="image", image=fb.get_filename()))
        irow.pack_start(fb, True, True, 0)
        area.pack_start(irow, False, False, 0)

        drow = Gtk.Box(spacing=10)
        d1 = Gtk.Label(label="背景压暗")
        d1.set_size_request(120, -1)
        d1.set_xalign(0)
        drow.pack_start(d1, False, False, 0)
        dsc = Gtk.Scale.new_with_range(Gtk.Orientation.HORIZONTAL, 0, 90, 1)
        dsc.set_value(bconf["dim"])
        dsc.set_draw_value(True)
        dsc.connect("value-changed", lambda w2: self.set_bg(dim=int(w2.get_value())))
        drow.pack_start(dsc, True, True, 0)
        area.pack_start(drow, False, False, 0)

        # ---------------- 频谱样式 ----------------
        title("频谱显示")
        pbox = Gtk.Box(spacing=10)
        for key, name in SPEC_STYLES:
            b = Gtk.ToggleButton(label=name)
            b.get_style_context().add_class("fn")
            b.set_active(self.theme.get("spec", "line") == key)
            b.connect("toggled", self.on_spec_toggled, key)
            pbox.pack_start(b, True, True, 0)
        area.pack_start(pbox, False, False, 0)

        reset = Gtk.Button(label="恢复默认外观")
        reset.get_style_context().add_class("fn")
        reset.connect("clicked", lambda *_: self.reset_look())
        area.pack_start(reset, False, False, 0)

        dlg.show_all()
        dlg.run()
        dlg.destroy()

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
        self.freq_anim = 1.0
        self.queue_draws()
        if hasattr(self, "lcd"):
            self.lcd.poke(0.9)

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
        """频道切换：只在**信号高于门限**的频道之间跳（首尾循环）。"""
        freqs = [s["freq"] for s in self.usable_stations()]
        cur = self.radio.freq
        if not freqs:
            self.tune(cur + direction * STEP)
            self.hint = "还没有可用频道，先扫描"
            return
        hidden = len(self.stations) - len(self.usable_stations())
        if hidden > 0:
            self.hint = "已跳过 %d 个弱台（门限 %.0f dBm）" % (hidden, self.squelch_db())
        if direction > 0:
            later = [f for f in freqs if f > cur]
            target = later[0] if later else freqs[0]
        else:
            earlier = [f for f in freqs if f < cur]
            target = earlier[-1] if earlier else freqs[-1]
        self.tune(target)

    def recall(self, n):
        good = self.usable_stations()
        if n <= len(good):
            self.tune(good[n - 1]["freq"])
        else:
            self.hint = "只有 %d 个可用频道（门限以上）" % len(good)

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
        argv = [BRIDGE, "on", mhz(khz), "--" + self.output]
        if getattr(self, "direct", False):
            argv.append("--direct")
        try:
            subprocess.run(argv, check=False, timeout=15,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            self.bridge = True
        except (OSError, subprocess.SubprocessError):
            self.bridge = None

    def on_direct(self, on):
        """切换直通/软件回环：桥要重起，音量滑条的含义也跟着换。"""
        self.direct = bool(on)
        self.save_direct()
        self.stop_bridge()
        self.start_bridge(self.radio.freq)
        self.volume = self.read_volume() if self.read_volume() is not None else self.volume
        self.sync_volume_ui()
        self.hint = ("硬件直通：音量用调谐器（系统音量不生效）" if self.direct
                     else "软件回环：系统音量/静音生效")
        self.queue_draws()

    def save_direct(self):
        self.theme["direct"] = bool(self.direct)
        self.save_theme()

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
        for w in (self.lcd, self.meter):
            if hasattr(self, "tileboard"):
                break
        for w in (self.lcd, self.meter, getattr(self, "tileboard", self.lcd)):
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
        if not self.entry.has_focus() and self.entry.get_text():
            self.entry.set_text("")     # 只在有内容时清空，避免无谓的重排
        # 频率变了（外部调台/换台）就刷新列表里的"当前台"高亮
        i = self.station_index()
        if i >= 0:
            self.stations[i]["signal"] = self.signal    # 当前台的强度实时更新
        # 只在内容变化时重绘（信号量化到 2%，避免每拍整窗重画）
        # LCD 只在"频率/文字/状态"变化时重画；信号强度交给小得多的 S 表
        key = (self.radio.freq, self.stereo, clean(self.radio.ps), clean(self.radio.rt),
               self.radio.pi, self.hint, self.station_index(), len(self.stations),
               bool(self.scanning), self.mono)
        if key != getattr(self, "_draw_key", None):
            self._draw_key = key
            self.lcd.queue_draw()          # 不点亮 CRT 动画，只有调台时才动
            self.info.queue_draw()
        mkey = int(self.signal / 3277)     # 5% 一档
        if mkey != getattr(self, "_meter_key", None):
            self._meter_key = mkey
            self.meter.queue_draw()
            self.tileboard.queue_draw()
        # 频谱只在"指针/窗口/门限/数据"变化时才重画（待机基本不烧 CPU）
        sk = (self.radio.freq, tuple(self.span), round(self.squelch_db()),
              round(self.theme.get("gain", 24)), len(self.spectrum),
              self.theme.get("spec", "line"))
        if sk != getattr(self, "_spec_key", None):
            self._spec_key = sk
            self.spectrum_view.queue_draw()
        if getattr(self, "freq_anim", 0.0) > 0.0:
            self.freq_anim = max(0.0, self.freq_anim - 0.075)   # 约 220 ms 落定
        if int(time.time()) % 5 == 0:                  # 每 5 秒跟一次系统音量
            v = self.read_volume()
            if v is not None and v != self.volume:
                self.volume = v
                self.sync_volume_ui()
        if getattr(self, "_list_freq", None) != self.radio.freq:
            self.refresh_station_list()
        if self.audio and not self.bridge:             # 桥掉了就自动重拉一次
            now = time.time()
            if now - getattr(self, "_bridge_try", 0) > 10:
                self._bridge_try = now
                self.start_bridge(self.radio.freq)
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
