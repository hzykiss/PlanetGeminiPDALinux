#!/usr/bin/env python3
"""gen-audio-route-states.py —— 从一份 `alsactl store` 全量快照生成"最小 state 文件"。

为什么需要：`gemini-audio` 原来每调一次路由要 fork 二十多个 `amixer`（每个 ~18 ms，
在这颗 A53 上一共 140-210 ms），而整卡 `alsactl restore -f` 只要 ~19 ms。
但**不能**直接恢复整份快照：那会把用户/ PipeWire 调过的音量（Lineout/PGA/Handset…）
一起打回构建时抓到的值。

所以这里从全量快照里只挑出 `gemini-audio` 真正负责的那十几个控件，按用途生成几份
最小 state 文件（放 `rootfs/overlay-linux-gemini/etc/gemini/audio/`）：

    route-speaker.state        播放路由 + Speaker Override=1（插着插头也允许外放）
    route-headphone.state      播放路由 + Speaker Override=0
    route-antenna.state        3.5mm 天线模式 + 播放路由 + Override=1
    route-antenna-nospk.state  同上但 Override=0（/etc/gemini/spk-override=0）
    antenna-off.state          只关天线模式（恢复插头检测）
    route-capture.state        内置麦克风采集路由

用法（换了内核/编解码器控件后重跑一次，然后人工 review diff）：

    ssh root@<ip> alsactl store -f /tmp/state.dump
    scp root@<ip>:/tmp/state.dump /tmp/state.dump
    tools/gen-audio-route-states.py --dump /tmp/state.dump \\
        --out rootfs/overlay-linux-gemini/etc/gemini/audio

生成结果只包含指定的控件，其余控件保持设备当前值不变（`alsactl restore` 只应用
文件里出现的控件）。
"""
import argparse
import os
import re
import sys

# 播放链路：DL1 -> ADDA -> MT6351 DAC -> HPL/HPR（外放功放由 Speaker Override 决定）。
PLAYBACK = [
    ("DAC In Mux", ["'Normal Path'"]),
    ("ADDA_DL_CH1 DL1_CH1", ["true"]),
    ("ADDA_DL_CH2 DL1_CH2", ["true"]),
    ("HPL Mux", ["'Audio Playback'"]),
    ("HPR Mux", ["'Audio Playback'"]),
    # 耳机口自己的输出音量（0..18，出厂 state 是 0 = 完全静音）。放在路由里而不是
    # 只放耳机分支，否则"先外放、之后插耳机就没声音"。
    ("Headphone Volume", ["18", "18"]),
    # Speaker Switch 是 SOC_DAPM_PIN_SWITCH("Speaker")，关掉连耳机一起静音 → 常开。
    ("Speaker Switch", ["true"]),
]

CAPTURE = [
    ("UL1_CH1 ADDA_UL_CH1", ["true"]),
    ("UL1_CH2 ADDA_UL_CH2", ["true"]),
    ("AIF Out Mux", ["'Normal Path'"]),
    ("ADC L Mux", ["'Left Preamplifier'"]),
    ("ADC R Mux", ["'Right Preamplifier'"]),
    ("PGA L Mux", ["AIN0"]),
    ("PGA R Mux", ["AIN0"]),
]

ANTENNA_ON = [("Antenna Mode", ["true"])]
ANTENNA_OFF = [("Antenna Mode", ["false"])]
OVERRIDE_ON = [("Speaker Override", ["true"])]
OVERRIDE_OFF = [("Speaker Override", ["false"])]

VARIANTS = [
    ("route-speaker.state", PLAYBACK + OVERRIDE_ON),
    ("route-headphone.state", PLAYBACK + OVERRIDE_OFF),
    ("route-antenna.state", ANTENNA_ON + PLAYBACK + OVERRIDE_ON),
    ("route-antenna-nospk.state", ANTENNA_ON + PLAYBACK + OVERRIDE_OFF),
    ("antenna-off.state", ANTENNA_OFF),
    ("route-capture.state", CAPTURE),
]


def parse_dump(text):
    """把 `alsactl store` 的输出拆成 {控件名: 原始块文本}。"""
    m = re.search(r"^state\.(\S+)\s*\{", text, re.M)
    if not m:
        sys.exit("不是 alsactl store 的格式（找不到 state.<card> {）")
    card = m.group(1)
    blocks = {}
    # control.N { ... }，块内缩进一层，靠行首统计花括号深度切分。
    for bm in re.finditer(r"^\tcontrol\.\d+ \{\n(.*?)^\t\}", text, re.M | re.S):
        body = bm.group(1)
        nm = re.search(r"^\t\tname '(.+)'$", body, re.M)
        if not nm:
            continue
        key = nm.group(1)
        if key in blocks:
            sys.exit("快照里控件名重复，无法按名字挑选: %s" % key)
        blocks[key] = body
    return card, blocks


def set_values(body, values):
    """把块里的 value/value.N 序列替换成 values（保留 comment 段不动）。"""
    lines = body.splitlines(keepends=True)
    out, i, replaced = [], 0, False
    while i < len(lines):
        line = lines[i]
        if re.match(r"^\t\tvalue(\.\d+)? \S", line):
            # 跳过原来的一串 value 行
            while i < len(lines) and re.match(r"^\t\tvalue(\.\d+)? \S", lines[i]):
                i += 1
            if len(values) == 1:
                out.append("\t\tvalue %s\n" % values[0])
            else:
                for n, v in enumerate(values):
                    out.append("\t\tvalue.%d %s\n" % (n, v))
            replaced = True
            continue
        out.append(line)
        i += 1
    if not replaced:
        sys.exit("块里找不到 value 行：%r" % body[:40])
    return "".join(out)


def build(card, blocks, spec):
    parts = ["state.%s {\n" % card]
    missing = []
    for n, (name, values) in enumerate(spec, start=1):
        if name not in blocks:
            missing.append(name)
            continue
        parts.append("\tcontrol.%d {\n" % n)
        parts.append(set_values(blocks[name], values))
        parts.append("\t}\n")
    parts.append("}\n")
    if missing:
        sys.exit("快照里没有这些控件（内核过期？）：%s" % ", ".join(missing))
    return "".join(parts)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dump", required=True, help="alsactl store 的全量快照")
    ap.add_argument("--out", required=True, help="输出目录（/etc/gemini/audio）")
    ap.add_argument("--check", action="store_true", help="只校验，不写文件")
    args = ap.parse_args()

    with open(args.dump, encoding="utf-8") as fh:
        card, blocks = parse_dump(fh.read())

    os.makedirs(args.out, exist_ok=True)
    for fname, spec in VARIANTS:
        text = build(card, blocks, spec)
        path = os.path.join(args.out, fname)
        if args.check:
            old = open(path, encoding="utf-8").read() if os.path.exists(path) else ""
            if old != text:
                print("不一致: %s（可重跑本脚本覆盖）" % path)
                return 1
            continue
        with open(path, "w", encoding="utf-8") as fh:
            fh.write(text)
        print("写入 %s（%d 个控件）" % (path, len(spec)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
