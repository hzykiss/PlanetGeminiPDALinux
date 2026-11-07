#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""gnss-analyze.py — 离线分析 gemini-gnssd 记下的原始帧日志。

用法:
    tools/gnss-analyze.py RAW.log                 # 概览 + 每颗卫星一行
    tools/gnss-analyze.py RAW.log --idents        # 只看 ident 统计
    tools/gnss-analyze.py RAW.log --dump fe29 5   # 打印某 ident 前 5 条（解扰后）

日志格式（gemini-gnssd 的 GEMINI_GNSS_RAW=1 产生）：
    <monotonic 秒> <ident 十六进制> <payload 长度> <payload hex（**加扰**）>

背景：DSP→主机方向的测量负载每个字节要 rotate-right 3 再 XOR 0x59；
0xFE31/0xFE32 这两个 ACK 是明文。字段含义见 docs/PROGRESS-CN.md 的续十三/续十四，
注意那张字段表来自厂商 Gemian 固件，本机（同一张镜像）实测的可疑点也记在文档里。
"""
import sys
import collections

MEAS = 0xfe29
EPOCH = 0xfe28
GPS_EPOCH_YEAR = 1980


def unscr(b):
    return bytes((((x >> 3) | (x << 5)) & 0xFF) ^ 0x59 for x in b)


def load(path):
    rows = []
    with open(path, "r", encoding="utf-8", errors="replace") as f:
        for line in f:
            p = line.split()
            if len(p) != 4:
                continue
            try:
                rows.append((float(p[0]), int(p[1], 16), bytes.fromhex(p[3])))
            except ValueError:
                continue
    return rows


def ident_table(rows):
    cnt = collections.Counter(i for _, i, _ in rows)
    lens = collections.defaultdict(set)
    for _, i, p in rows:
        lens[i].add(len(p))
    print("%-8s %8s  %s" % ("ident", "帧数", "payload 长度"))
    for i, n in cnt.most_common():
        print("  0x%04x %8d  %s" % (i, n, sorted(lens[i])))
    known = {0xfe31: "boot ACK（明文）", 0xfe32: "分片 ACK（明文）",
             0xfe28: "epoch 头（每秒若干条）", 0xfe29: "每通道测量记录",
             0xfe2a: "GPS 子帧批头", 0xfe2b: "GPS 子帧", 0xfe2c: "epoch 结束",
             0xfe30: "未映射 57 字节记录", 0xfe37: "未映射 61 字节记录",
             0xfe3a: "GLONASS 批头", 0xfe3b: "GLONASS 串",
             0xfe4a: "BeiDou 批头", 0xfe4b: "BeiDou 子帧"}
    miss = [k for k in known if k not in cnt]
    print("\n没有出现的 ident:", ", ".join("%04x(%s)" % (k, known[k]) for k in sorted(miss)) or "无")
    if miss:
        print("提示: 没有任何 0xfe2a/0xfe2b 说明接收机还没解出**星历**（室内几乎必然如此），")
        print("      没有星历就算不出位置——想定位得把设备放到能看见天空的地方再抓一次。")


def per_sat(rows):
    meas = [(t, unscr(p)) for t, i, p in rows if i == MEAS and len(p) >= 40]
    if not meas:
        print("没有 0xfe29 测量记录。")
        return
    print("0xfe29 测量记录 %d 条，跨度 %.1f s" % (len(meas), meas[-1][0] - meas[0][0]))
    # 每秒记录条数：反映接收机在搜/在跟踪多少通道
    buckets = collections.Counter(int(t) for t, _ in meas)
    keys = sorted(buckets)
    head = [buckets[k] for k in keys[:10]]
    print("每秒记录条数（前 10 秒）: %s" % head)
    print()
    print("%-6s %-5s %-6s %-6s %-8s %-8s %-6s" %
          ("PRN", "条数", "C/N0", "b5", "codePhase", "Doppler", "相位"))
    by = collections.defaultdict(list)
    for _, x in meas:
        prn = x[1]
        if 0 < prn <= 200:
            by[prn].append(x)
    for prn in sorted(by):
        xs = by[prn]
        b3 = [x[3] for x in xs]
        b5 = collections.Counter(x[5] for x in xs).most_common(1)[0][0]
        chips = collections.Counter(x[25] for x in xs)
        dop = [int.from_bytes(x[31:35], "little", signed=True) / 65536.0 for x in xs]
        ph = [int.from_bytes(x[35:39], "little", signed=True) for x in xs]
        print("%-6d %-5d %-6d %-6d %-8s %-8.1f %-6d" %
              (prn, len(xs), max(b3), b5,
               "0..%d" % max(chips), max(dop, key=abs), ph[0]))
    print("\n字段离散度（用来判断映射是否可信）")
    for name, idx in (("b3", 3), ("b5", 5), ("b6", 6), ("b21", 21), ("b25", 25)):
        v = [x[idx] for _, x in meas]
        print("  %-4s min %-4d max %-4d 唯一值 %d" % (name, min(v), max(v), len(set(v))))
    print("  提示: 厂商文档说 b21 是「1.5s 单位的发射时刻」、b25 是「整码片数（0..1022）」。")
    print("        若这里 b25 只有 0..2x、b21 只有 0/6 两三个值，说明这张固件的字段位置与文档不同，")
    print("        在写解算器之前必须先按实测定标（这正是缺开阔天空数据时无法完成的一步）。")


def dump(rows, ident, n):
    k = 0
    for t, i, p in rows:
        if i != ident:
            continue
        print("%.3f %04x len %d" % (t, i, len(p)))
        print("  raw   %s" % p.hex())
        print("  plain %s" % unscr(p).hex())
        k += 1
        if k >= n:
            break


def main(argv):
    if len(argv) < 2 or argv[1] in ("-h", "--help"):
        print(__doc__)
        return 0
    rows = load(argv[1])
    if not rows:
        print("日志为空或格式不对：%s" % argv[1])
        return 1
    print("共 %d 帧，跨度 %.1f s（monotonic 时间）\n" %
          (len(rows), rows[-1][0] - rows[0][0]))
    if "--dump" in argv:
        k = argv.index("--dump")
        dump(rows, int(argv[k + 1], 16), int(argv[k + 2]) if len(argv) > k + 2 else 3)
        return 0
    ident_table(rows)
    if "--idents" in argv:
        return 0
    print()
    per_sat(rows)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
