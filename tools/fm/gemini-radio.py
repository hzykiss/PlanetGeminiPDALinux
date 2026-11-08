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
import subprocess
import sys
import threading
import time

import gi

gi.require_version("Gtk", "3.0")
from gi.repository import GLib, Gtk, Pango  # noqa: E402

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


def clean(text):
    return "".join(c if 0x20 <= ord(c) <= 0x7E else " " for c in text).strip()


CSS = b"""
window, .view { background-color: #1b1d22; color: #e6e6e6; }
headerbar { background-color: #23262d; color: #e6e6e6; }
label.freq { font-size: 96px; font-weight: 300; letter-spacing: 2px; color: #ffffff; }
label.station { font-size: 26px; color: #7ec8ff; }
label.rds { font-size: 20px; color: #cfd3da; }
label.hint { font-size: 15px; color: #8b9099; }
button.big { font-size: 34px; min-width: 92px; min-height: 76px;
             background-image: none; background-color: #2b3038; color: #ffffff;
             border-radius: 14px; border: 1px solid #3a4150; }
button.big:hover { background-color: #39404c; }
button.preset { font-size: 18px; min-height: 52px; background-image: none;
                background-color: #2b3038; color: #e6e6e6; border-radius: 10px;
                border: 1px solid #3a4150; }
button.preset:active, button.preset:hover { background-color: #39404c; }
headerbar button { background-image: none; background-color: #2f343c;
                   color: #e6e6e6; border-radius: 8px; }
headerbar button:hover { background-color: #3b424c; }
button.preset.active { background-color: #2f6fb0; border-color: #4d94d8; }
levelbar block.filled { background-color: #4d94d8; border-radius: 6px; }
levelbar trough { min-height: 22px; border-radius: 6px; background-color: #2b3038; }
scale trough { min-height: 34px; }
"""


class App(Gtk.Window):
    def __init__(self, freq_khz, audio=True):
        super().__init__(title="FM 收音机")
        self.set_default_size(1600, 800)
        self.set_position(Gtk.WindowPosition.CENTER)
        self.audio = audio
        self.bridge = None
        self.scanning = False
        self.output = "auto"
        self.presets = self.load_presets()

        header = Gtk.HeaderBar()
        header.set_show_close_button(True)
        header.props.title = "FM 收音机"
        self.scan_btn = Gtk.Button(label="扫描")
        self.scan_btn.connect("clicked", self.on_scan)
        header.pack_end(self.scan_btn)
        save_btn = Gtk.Button(label="存为预置")
        save_btn.connect("clicked", self.on_save_preset)
        header.pack_end(save_btn)
        self.pause_btn = Gtk.Button(label="暂停")
        self.pause_btn.connect("clicked", self.on_pause)
        header.pack_end(self.pause_btn)
        self.mono_btn = Gtk.ToggleButton(label="单声道")
        self.mono_btn.connect("clicked", self.on_mono)
        header.pack_end(self.mono_btn)

        self.out_box = Gtk.ComboBoxText()
        for oid, label in (("auto", "自动"), ("headphone", "耳机"), ("speaker", "外放")):
            self.out_box.append(oid, label)
        self.out_box.set_tooltip_text("声音走耳机还是外放（自动 = 插了耳机走耳机）")
        self.out_box.connect("changed", self.on_output_changed)
        header.pack_end(self.out_box)
        self.set_titlebar(header)

        try:
            self.radio = Radio()
        except OSError as e:
            self.fatal(f"打不开 {RADIO_DEV}：{e}\n先确认 radio-mt6797 模块已加载。")
            return
        if self.audio:
            self.start_bridge(freq_khz)
        try:
            self.radio.tune(freq_khz)
        except OSError as e:
            self.fatal(f"调台失败：{e}")

        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=14)
        box.set_border_width(22)
        self.add(box)

        # 频率 + 大按钮
        frow = Gtk.Box(spacing=18)
        down = Gtk.Button(label="◀")
        down.get_style_context().add_class("big")
        down.connect("clicked", lambda *_: self.step(-STEP))
        frow.pack_start(down, False, False, 0)
        self.freq_label = Gtk.Label(label="")
        self.freq_label.get_style_context().add_class("freq")
        frow.pack_start(self.freq_label, True, True, 0)
        up = Gtk.Button(label="▶")
        up.get_style_context().add_class("big")
        up.connect("clicked", lambda *_: self.step(STEP))
        frow.pack_end(up, False, False, 0)
        box.pack_start(frow, False, False, 0)

        self.station_label = Gtk.Label(label=" ")
        self.station_label.get_style_context().add_class("station")
        box.pack_start(self.station_label, False, False, 0)

        # 信号
        srow = Gtk.Box(spacing=14)
        sig_lbl = Gtk.Label(label="信号")
        sig_lbl.get_style_context().add_class("hint")
        srow.pack_start(sig_lbl, False, False, 0)
        self.level = Gtk.LevelBar()
        self.level.set_min_value(0)
        self.level.set_max_value(65535)
        srow.pack_start(self.level, True, True, 0)
        self.chan_label = Gtk.Label(label="")
        self.chan_label.get_style_context().add_class("hint")
        srow.pack_start(self.chan_label, False, False, 0)
        box.pack_start(srow, False, False, 0)

        # RDS
        self.rt_label = Gtk.Label(label="")
        self.rt_label.get_style_context().add_class("rds")
        self.rt_label.set_line_wrap(True)
        self.rt_label.set_xalign(0)
        box.pack_start(self.rt_label, False, False, 0)

        # 频率手工输入（回车生效）+ 说明
        frow2 = Gtk.Box(spacing=12)
        f_lbl = Gtk.Label(label="频率")
        f_lbl.get_style_context().add_class("hint")
        frow2.pack_start(f_lbl, False, False, 0)
        self.freq_entry = Gtk.Entry()
        self.freq_entry.set_width_chars(7)
        self.freq_entry.set_max_width_chars(7)
        self.freq_entry.set_placeholder_text("91.4")
        self.freq_entry.set_tooltip_text("输入 87.5 – 108.0 之间的频率（MHz），回车生效")
        self.freq_entry.connect("activate", self.on_entry_tune)
        frow2.pack_start(self.freq_entry, False, False, 0)
        mhz = Gtk.Label(label="MHz")
        mhz.get_style_context().add_class("hint")
        frow2.pack_start(mhz, False, False, 0)
        vol_note = Gtk.Label(label="音量用系统音量（键盘音量键 / 托盘图标）")
        vol_note.get_style_context().add_class("hint")
        frow2.pack_end(vol_note, False, False, 0)
        box.pack_start(frow2, False, False, 0)

        # 预置 / 扫描结果
        self.list_title = Gtk.Label(label="预置台")
        self.list_title.set_xalign(0)
        self.list_title.get_style_context().add_class("hint")
        box.pack_start(self.list_title, False, False, 0)
        self.flow = Gtk.FlowBox()
        self.flow.set_max_children_per_line(8)
        self.flow.set_selection_mode(Gtk.SelectionMode.NONE)
        self.flow.set_valign(Gtk.Align.START)
        scroller = Gtk.ScrolledWindow()
        scroller.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
        scroller.add(self.flow)
        box.pack_start(scroller, True, True, 0)

        self.hint = Gtk.Label(label="耳机线就是天线：不插耳机基本收不到台。")
        self.hint.get_style_context().add_class("hint")
        self.hint.set_xalign(0)
        box.pack_start(self.hint, False, False, 0)

        self.out_box.set_active_id(self.output)
        self.refresh_presets()
        self.update_freq()
        self.connect("destroy", self.on_destroy)
        GLib.timeout_add(400, self.tick)
        self.show_all()

    # ---- 音频桥 ----
    def start_bridge(self, khz):
        if not os.access(BRIDGE, os.X_OK):
            self.hint_extra = "（没装 gemini-fm-audio，不会有声音）"
            return
        try:
            subprocess.run([BRIDGE, "on", f"{khz / 1000:.1f}", f"--{self.output}"], check=False,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                           timeout=20)
            self.bridge = True
        except Exception:
            self.bridge = None

    def on_output_changed(self, box):
        mode = box.get_active_id()
        if not mode:
            return
        self.output = mode
        self.save_presets()
        if self.bridge and os.access(BRIDGE, os.X_OK):
            try:
                subprocess.run([BRIDGE, "route", mode], check=False,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                               timeout=10)
            except Exception:
                pass

    def stop_bridge(self):
        if self.bridge:
            try:
                subprocess.run([BRIDGE, "off"], check=False,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                               timeout=10)
            except Exception:
                pass
            self.bridge = None

    # ---- 界面刷新 ----
    def update_freq(self):
        self.freq_label.set_text(f"{self.radio.freq / 1000:.1f} MHz")
        if hasattr(self, "freq_entry") and not self.freq_entry.has_focus():
            self.freq_entry.set_text(f"{self.radio.freq / 1000:.1f}")

    def step(self, delta):
        khz = self.radio.freq + delta
        if khz in BLOCKED:
            khz += delta
        try:
            self.radio.tune(khz)
        except OSError:
            pass
        self.update_freq()
        self.mark_active()

    def tick(self):
        if self.scanning:
            return True
        try:
            t = self.radio._tuner()
        except OSError:
            return True
        sig = t.signal
        self.level.set_value(max(0, sig))
        self.chan_label.set_text(f"{sig}  {'立体声' if t.rxsubchans & TUNER_SUB_STEREO else '单声道'}")
        try:
            real = self.radio.read_freq()
        except OSError:
            real = self.radio.freq
        if real != self.radio.freq:
            self.radio.freq = real
            self.radio.ps = self.radio.rt = ""
            self.radio._blocks.clear()
            self.update_freq()
            self.mark_active()
        self.radio.poll_rds()
        ps, rt = clean(self.radio.ps), clean(self.radio.rt)
        if ps:
            pty = PTY_NAMES[self.radio.pty] if 0 <= self.radio.pty < 32 else "?"
            self.station_label.set_text(f"{ps}   {pty}   PI {self.radio.pi:04X}")
        else:
            self.station_label.set_text("（没有 RDS）" if sig < 8000 else " ")
        self.rt_label.set_text(rt)
        return True

    def on_entry_tune(self, entry):
        txt = entry.get_text().strip().replace(",", ".")
        try:
            mhz = float(txt)
        except ValueError:
            self.set_hint(f"“{txt}”不是频率，请输入像 97.4 这样的数字（MHz）")
            return
        khz = int(round(mhz * 1000))
        if khz < FMIN or khz > FMAX:
            self.set_hint(f"{mhz:.1f} MHz 超出 {FMIN/1000:.1f} – {FMAX/1000:.1f} MHz")
            return
        if khz in BLOCKED:
            self.set_hint(f"{mhz:.1f} MHz 这个频点是驱动不支持的那九个之一（SPI 时钟切换没实现），换个频点")
            return
        try:
            self.radio.tune(khz)
        except OSError as e:
            self.set_hint(f"调台失败：{e}")
            return
        self.set_hint("耳机线就是天线：不插耳机基本收不到台。")
        self.update_freq()
        self.mark_active()
        entry.select_region(0, -1)

    def set_hint(self, text):
        self.hint_extra = text
        self.hint.set_text(text)

    def on_pause(self, btn):
        """暂停 = 把 FM 的声音断开（调谐器要不要停不重要，按键不涉及它）。

        首选 V4L2 静音位（瞬时、不打断链路）；写不进去就退化成停掉音频桥，
        效果一样是没声音。"""
        want = not self.radio.muted
        try:
            self.radio.set_mute(want)
        except OSError:
            self.radio.muted = want
            if want:
                self.stop_bridge()          # 断开音频桥 = 没声音
            else:
                self.start_bridge(self.radio.freq)
        btn.set_label("继续" if want else "暂停")
        self.set_hint("已暂停：FM 声音已断开（按住调台仍然有效）" if want else
                      "耳机线就是天线：不插耳机基本收不到台。")

    def on_mono(self, btn):
        self.radio.audmode(btn.get_active())

    # ---- 预置 ----
    def load_presets(self):
        try:
            with open(PRESETS) as f:
                data = json.load(f)
        except Exception:
            return [91400, 101700, 97400, 105200]
        if isinstance(data, list):
            return sorted({int(x) for x in data})
        self.output = data.get("output", "auto")
        return sorted({int(x) for x in data.get("presets", [])})

    def save_presets(self):
        os.makedirs(os.path.dirname(PRESETS), exist_ok=True)
        with open(PRESETS, "w") as f:
            json.dump({"presets": self.presets, "output": self.output}, f)

    def refresh_presets(self, title="预置台"):
        self.list_title.set_text(title)
        for child in self.flow.get_children():
            self.flow.remove(child)
        for khz in self.presets:
            b = Gtk.Button(label=f"{khz / 1000:.1f}")
            b.get_style_context().add_class("preset")
            if khz == self.radio.freq:
                b.get_style_context().add_class("active")
            b.connect("clicked", lambda _b, f=khz: self.goto(f))
            self.flow.add(b)
        self.flow.show_all()

    def mark_active(self):
        self.refresh_presets(self.list_title.get_text())

    def goto(self, khz):
        try:
            self.radio.tune(khz)
        except OSError:
            pass
        self.update_freq()
        self.mark_active()

    def on_save_preset(self, _btn):
        if self.radio.freq not in self.presets:
            self.presets = sorted(self.presets + [self.radio.freq])
            self.save_presets()
            self.mark_active()

    # ---- 扫描 ----
    def on_scan(self, _btn):
        if self.scanning:
            return
        self.scanning = True
        self.scan_btn.set_label("扫描中…")
        self.scan_btn.set_sensitive(False)
        threading.Thread(target=self.scan_worker, daemon=True).start()

    def scan_worker(self):
        found = []
        khz = FMIN
        while khz <= FMAX:
            if khz not in BLOCKED:
                try:
                    self.radio.tune(khz)
                    time.sleep(0.12)
                    if self.radio.signal() > 12000:
                        found.append(khz)
                except OSError:
                    pass
            khz += STEP
        GLib.idle_add(self.scan_done, found)

    def scan_done(self, found):
        self.scanning = False
        self.scan_btn.set_label("扫描")
        self.scan_btn.set_sensitive(True)
        if found:
            self.presets = sorted(set(self.presets) | set(found))
            self.save_presets()
            self.refresh_presets(f"扫描到 {len(found)} 个台（已并进预置）")
        else:
            self.refresh_presets("没扫到台（耳机插了吗？）")
        return False

    # ---- 退出 ----
    def on_destroy(self, *_):
        self.stop_bridge()
        try:
            self.radio.close()
        except Exception:
            pass
        Gtk.main_quit()

    def fatal(self, msg):
        d = Gtk.MessageDialog(transient_for=self, modal=True,
                              message_type=Gtk.MessageType.ERROR,
                              buttons=Gtk.ButtonsType.CLOSE, text=msg)
        d.run()
        d.destroy()
        raise SystemExit(1)


def main():
    freq = 91400
    audio = True
    args = sys.argv[1:]
    i = 0
    while i < len(args):
        if args[i] == "--no-audio":
            audio = False
        elif args[i] in ("--freq", "-f") and i + 1 < len(args):
            i += 1
            freq = int(float(args[i]) * 1000 + 0.5)
        elif args[i] in ("-h", "--help"):
            print(__doc__)
            return
        i += 1

    style = Gtk.CssProvider()
    style.load_from_data(CSS)
    Gtk.StyleContext.add_provider_for_screen(
        __import__("gi.repository.Gdk", fromlist=["Gdk"]).Screen.get_default(),
        style, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)
    App(freq, audio)
    Gtk.main()


if __name__ == "__main__":
    main()
