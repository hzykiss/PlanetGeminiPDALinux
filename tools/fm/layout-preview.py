#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""在开发机上离屏渲染 gemini-radio 的真实界面（假调谐器），用来调排版/截图对比。

为什么需要它：`gemini-radio` 打开 `/dev/radio0` 才能启动，开发机（x86 主机）上没有
这颗调谐器；而排版（classic / tiles / paper / console 四套 + 三档响应式）只有在真
GTK 布局里才看得准。这个脚本把 `Radio` 换成一个返回固定数据的假对象，直接复用
`App` 跑起来，再用 ImageMagick 的 `import` 从 Xvfb 抓图。

依赖（主机上一次性准备）：
    sudo pacman -S --needed python-cairo xorg-server-xvfb
    python3 -c 'import gi; gi.require_version("Gtk","3.0")'  # python-gobject 要有

用法：
    Xvfb :99 -screen 0 1920x1080x24 &
    DISPLAY=:99 tools/fm/layout-preview.py /tmp/fm.png            # 1600x820 默认皮肤
    DISPLAY=:99 tools/fm/layout-preview.py /tmp/fm.png 1200 700 neon
    DISPLAY=:99 tools/fm/layout-preview.py /tmp/fm.png 900 600 neon

参数：<输出 png> [宽 高] [皮肤 key] [右列宽度占比]
皮肤 key 见 gemini-radio-skins.py（hud / neon / synth / terminal / paper / glass /
wire / tiles / receiver / magazine / sdr）。皮肤只写进 `$HOME/.config/gemini-radio/theme.json`，
所以建议把 HOME 指到临时目录，别踩到自己真实配置：

    HOME=/tmp/fmhome DISPLAY=:99 tools/fm/layout-preview.py /tmp/fm.png 1600 820 neon

抓完图会打印每个模块的分配区域（宽高、是否 hexpand），调"谁该占多宽"时直接看数字。
"""
import importlib.util
import json
import os
import random
import sys

import cairo
import gi

gi.require_version("Gtk", "3.0")
gi.require_version("Gdk", "3.0")
from gi.repository import Gdk, GLib, Gtk  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
SRC = os.environ.get("FM_SRC", os.path.join(HERE, "gemini-radio.py"))

spec = importlib.util.spec_from_file_location("gemradio", SRC)
radio = importlib.util.module_from_spec(spec)
spec.loader.exec_module(radio)          # noqa: E402


class FakeRadio:
    """够 App 用的假调谐器：固定频率/信号，没有 RDS。"""

    def __init__(self):
        self.fd = None
        self.freq = 100800
        self.ps = ""
        self.rt = ""
        self.pi = 0
        self.pty = -1
        self.muted = False

    def close(self):
        pass

    def tune(self, khz):
        self.freq = khz

    def read_freq(self):
        return self.freq

    def signal(self):
        return 29490

    def stereo(self):
        return False

    def poll_rds(self):
        return None

    def audmode(self, mono):
        pass

    def set_mute(self, on):
        self.muted = on


radio.Radio = FakeRadio

args = sys.argv[1:]
out = args[0] if args else "/tmp/fm-layout.png"
w = int(args[1]) if len(args) > 1 else 1600
h = int(args[2]) if len(args) > 2 else 820
skin = args[3] if len(args) > 3 else None
if len(args) > 4:                       # 试不同右列宽度（classic 布局的左列因此不同）
    radio.RCOL_FRAC = float(args[4])

if skin:
    path = os.path.expanduser("~/.config/gemini-radio/theme.json")
    os.makedirs(os.path.dirname(path), exist_ok=True)
    cur = {}
    if os.path.exists(path):
        try:
            cur = json.load(open(path))
        except (OSError, ValueError):
            cur = {}
    cur["skin"] = skin
    with open(path, "w") as f:
        json.dump(cur, f)

app = radio.App(100800, audio=False)
app.set_default_size(w, h)
app.resize(w, h)
app.show_all()

# 造一点频谱和几个台：没有真机也要看得出排版效果
random.seed(7)
spec_data = {}
for khz in range(radio.FMIN, radio.FMAX + 1, 100):
    base = 9000 + 3500 * random.random()
    if abs(khz - 100800) < 400:
        base = 46000
    if abs(khz - 106000) < 300:
        base = 24000
    spec_data[khz] = int(base)
app.spectrum = spec_data
app.peak = dict(spec_data)
app.signal = 29490
app.stations = [
    {"freq": 100800, "name": "", "signal": 31457},
    {"freq": 105000, "name": "", "signal": 21626},
    {"freq": 106600, "name": "", "signal": 22282},
    {"freq": 107500, "name": "", "signal": 39321},
]
app.refresh_station_list()
app.queue_draws()


def dump():
    print("窗口 %dx%d 皮肤 %s 右列 %.0f%%" %
          (w, h, skin or "(theme.json)", radio.RCOL_FRAC * 100))
    for name in ("lcd", "spectrum_view", "info", "meter", "stationlist", "actbox"):
        wid = getattr(app, name, None)
        if wid is None:
            continue
        a = wid.get_allocation()
        print("  %-14s %4d,%-4d %4dx%-4d hexpand=%s" %
              (name, a.x, a.y, a.width, a.height, wid.get_hexpand()))
    for key, box in sorted(app.__dict__.get("_layout_boxes", {}).items()):
        a = box.get_allocation()
        print("  box:%-10s %4d,%-4d %4dx%-4d" % (key, a.x, a.y, a.width, a.height))
    return False


def shot():
    """离屏渲染窗口本身（不用抓屏幕：Xvfb 的根窗口是 32 位 ARGB，截图会全黑）。"""
    ww, wh = app.get_size()
    surface = cairo.ImageSurface(cairo.FORMAT_ARGB32, ww, wh)
    cr = cairo.Context(surface)
    app.draw(cr)                      # 连子控件一起画
    surface.write_to_png(out)
    print("wrote %s（%dx%d）" % (out, ww, wh))
    Gtk.main_quit()
    return False


root = Gdk.get_default_root_window()

GLib.timeout_add(900, dump)
GLib.timeout_add(900, shot)
Gtk.main()
