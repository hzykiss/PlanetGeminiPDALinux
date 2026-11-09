#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""gemini-radio 的皮肤（主题）定义：把「界面显示」和「功能」完全分开。

每个皮肤只描述外观，不含任何业务逻辑：
    name      设置里显示的名字
    layout    布局引擎：classic / tiles / paper / console
    bg        背景画法：plain / grid / synth / blobs / paper / terminal / steel
    freq      大号频率的画法：solid（实心）/ outline（空心霓虹）/ mono（终端）
    gauge     S 表：arc（弧形指针）/ bar（条形）/ off（不画）
    spec      频谱：glow（霓虹辉光）/ line（细线）/ fill（面）/ ascii（字符）
    panel     True = 界面用面板卡片，False = 直接画在窗口背景上（纸感）
    mono      True = 整界面用等宽字体（终端/仪表风）
    scan      True = 显示 CRT 扫描线
    radius    圆角
    pal       调色板（键与 PALETTE 相同，另加 accent/accent2/bg）

换皮肤只改 theme.json 里的 "skin"，功能代码完全不用动。
"""

# 调色板键：bg window panel ink dim line btn btn_ink btn_hover btn_fn btn_on
#           btn_on_ink entry grid bar accent accent2
SKINS = {}


def skin(key, name, **kw):
    pal = dict(
        bg="#05060a", window="#05060a", panel="#070d15", ink="#6ff8ff", dim="#2f9bb4",
        line="#0d3b52", btn="#08131d", btn_ink="#9ffcff", btn_hover="#0e2433",
        btn_fn="#060e17", btn_on="#ff2bd6", btn_on_ink="#0a0510", entry="#040a11",
        grid=(0.11, 0.50, 0.62), bar=(0.15, 0.98, 1.0),
        accent="#ff2bd6", accent2="#00ffd5",
    )
    pal.update(kw.pop("pal", {}))
    base = dict(layout="classic", bg="plain", freq="solid", gauge="arc", spec="glow",
                panel=True, mono=False, scan=False, radius=6, dark=True,
                panel_style="fill")   # fill = 实心卡片；outline = 荧光描边
    base.update(kw)
    base["key"] = key
    base["name"] = name
    base["pal"] = pal
    SKINS[key] = base
    return base


# ---------------------------------------------------------------- 1 军规 HUD
skin("hud", "军规 HUD（青霓虹）", layout="classic", bg="grid", freq="solid",
     gauge="arc", spec="glow", scan=True, radius=6,
     pal=dict(bg="#05060a", window="#05060a", panel="#070d15", ink="#6ff8ff",
              dim="#2f9bb4", line="#0d3b52", btn_on="#ff2bd6"))

# ---------------------------------------------------------------- 2 合成波
skin("synth", "合成波（紫粉网格）", layout="classic", bg="synth", freq="solid",
     gauge="arc", spec="glow", radius=12,
     pal=dict(bg="#160424", window="#160424", panel="#1e0a33", ink="#ff8fdc",
              dim="#b06ad0", line="#3d1a5c", btn="#250f3d", btn_ink="#ffd7f5",
              btn_hover="#341650", btn_fn="#1b0a2e", btn_on="#35f0ff",
              btn_on_ink="#12001f", entry="#120422", accent="#35f0ff",
              accent2="#ff2bd6", grid=(0.55, 0.30, 0.75), bar=(0.95, 0.35, 0.80)))

# ---------------------------------------------------------------- 3 终端
skin("terminal", "绿色荧光终端", layout="console", bg="terminal", freq="mono",
     gauge="bar", spec="ascii", panel=False, mono=True, radius=2,
     pal=dict(bg="#02120a", window="#02120a", panel="#03170d", ink="#29ff7a",
              dim="#12924a", line="#0d5c2f", btn="#03170d", btn_ink="#29ff7a",
              btn_hover="#062b16", btn_fn="#03170d", btn_on="#29ff7a",
              btn_on_ink="#02120a", entry="#02120a", accent="#29ff7a",
              accent2="#b6ffcf", grid=(0.16, 0.60, 0.32), bar=(0.16, 1.0, 0.45)))

# ---------------------------------------------------------------- 4 极简白纸
skin("paper", "极简白纸", layout="paper", bg="paper", freq="solid",
     gauge="off", spec="line", panel=False, radius=3, dark=False,
     pal=dict(bg="#faf9f5", window="#faf9f5", panel="#ffffff", ink="#14151a",
              dim="#8a8b8f", line="#d8d7d2", btn="#ffffff", btn_ink="#14151a",
              btn_hover="#f0efe9", btn_fn="#ffffff", btn_on="#14151a",
              btn_on_ink="#faf9f5", entry="#ffffff", accent="#d93a2b",
              accent2="#d93a2b", grid=(0.55, 0.55, 0.55), bar=(0.12, 0.12, 0.14)))

# ---------------------------------------------------------------- 5 玻璃拟态
skin("glass", "玻璃拟态", layout="classic", bg="blobs", freq="solid",
     gauge="arc", spec="glow", radius=18,
     pal=dict(bg="#0b1533", window="#0b1533", panel="#1a2140", ink="#f2f7ff",
              dim="#9fb0d0", line="#4a5f92", btn="#232c4d", btn_ink="#e8f1ff",
              btn_hover="#2f3a5f", btn_fn="#1d2545", btn_on="#7ce7ff",
              btn_on_ink="#0b1533", entry="#151d3a", accent="#ff7ad9",
              accent2="#7ce7ff", grid=(0.62, 0.72, 0.92), bar=(0.70, 0.92, 1.0)))

# ---------------------------------------------------------------- 6 霓虹线框
skin("wire", "霓虹线框", layout="classic", bg="grid", freq="outline",
     gauge="arc", spec="line", panel=False, radius=2,
     pal=dict(bg="#03060a", window="#03060a", panel="#050b12", ink="#59ffd8",
              dim="#2b8a78", line="#12564a", btn="#03060a", btn_ink="#59ffd8",
              btn_hover="#0a1c1a", btn_fn="#03060a", btn_on="#ff3d78",
              btn_on_ink="#0a0010", entry="#03060a", accent="#ff3d78",
              accent2="#59ffd8", grid=(0.20, 0.72, 0.62), bar=(0.35, 1.0, 0.85)))

# ---------------------------------------------------------------- 7 磁贴
skin("tiles", "磁贴仪表盘", layout="tiles", bg="plain", freq="solid",
     gauge="bar", spec="fill", panel=True, radius=16,
     pal=dict(bg="#0c0e12", window="#0c0e12", panel="#171a21", ink="#f0f3f7",
              dim="#7d8794", line="#262b35", btn="#1d2129", btn_ink="#eef2f7",
              btn_hover="#262b35", btn_fn="#1a1e25", btn_on="#ffb43d",
              btn_on_ink="#1a1206", entry="#12151b", accent="#ffb43d",
              accent2="#4cd6ff", grid=(0.45, 0.50, 0.56), bar=(1.0, 0.72, 0.24)))

# ---------------------------------------------------------------- 8 掌机 LCD
skin("receiver", "复古掌机 LCD", layout="classic", bg="steel", freq="mono",
     gauge="bar", spec="line", panel=True, mono=True, radius=8,
     pal=dict(bg="#2a2b2e", window="#2a2b2e", panel="#1b1c1f", ink="#9ee06a",
              dim="#5f7a44", line="#3a4a2e", btn="#3a3b3f", btn_ink="#dbe6d2",
              btn_hover="#4a4b50", btn_fn="#333438", btn_on="#9ee06a",
              btn_on_ink="#1b2410", entry="#11160c", accent="#9ee06a",
              accent2="#ffe08a", grid=(0.35, 0.50, 0.28), bar=(0.62, 0.88, 0.42)))

# ---------------------------------------------------------------- 9 杂志
skin("magazine", "杂志排版", layout="paper", bg="paper", freq="solid",
     gauge="off", spec="line", panel=False, radius=0, dark=False,
     pal=dict(bg="#f4f2ec", window="#f4f2ec", panel="#ffffff", ink="#101013",
              dim="#6f6d68", line="#141418", btn="#f4f2ec", btn_ink="#101013",
              btn_hover="#e6e3da", btn_fn="#f4f2ec", btn_on="#e09b0a",
              btn_on_ink="#1a1200", entry="#ffffff", accent="#e09b0a",
              accent2="#101013", grid=(0.45, 0.44, 0.42), bar=(0.10, 0.10, 0.12)))

# ---------------------------------------------------------------- 10 SDR 工作台
skin("sdr", "SDR 工作台（专业密集）", layout="classic", bg="plain", freq="mono",
     gauge="bar", spec="fill", panel=True, mono=True, radius=3,
     pal=dict(bg="#121417", window="#121417", panel="#191c20", ink="#dce2e8",
              dim="#7b848d", line="#2b3138", btn="#22262c", btn_ink="#dce2e8",
              btn_hover="#2c3239", btn_fn="#1e2227", btn_on="#49f07a",
              btn_on_ink="#0d1a10", entry="#141719", accent="#49f07a",
              accent2="#5cc8ff", grid=(0.48, 0.54, 0.60), bar=(0.35, 0.95, 0.55)))


# ---------------------------------------------------------------- 11 荧光线框（用户设计）
skin("neon", "荧光线框（星空 / 可调透明度和颜色）", layout="classic", bg="space",
     freq="solid", gauge="arc", spec="glow", radius=10, panel_style="outline",
     pal=dict(bg="#0a0b1e", window="#0a0b1e", panel="#101336", ink="#7ef0ff",
              dim="#6f7bb8", line="#2a3f8f", btn="#0b1030", btn_ink="#9df3ff",
              btn_hover="#16205a", btn_fn="#0a0f2c", btn_on="#ff62d0",
              btn_on_ink="#12001f", entry="#0a1030", accent="#22e6ff",
              accent2="#a78bfa", grid=(0.35, 0.55, 0.85), bar=(0.30, 0.90, 1.0)))

DEFAULT_SKIN = "hud"


def get(key):
    return SKINS.get(key) or SKINS[DEFAULT_SKIN]


def order():
    return list(SKINS.keys())
