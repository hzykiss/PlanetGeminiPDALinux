#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把 RINEX 3 导航电文（mixed / GPS 部分）转成 gnss-solve.py 用的星历 JSON。

为什么要这个：我们的接收机在室内只能拿到 25 dB-Hz 左右的信号，解不出广播星历
（LNAV 50 bps 一般要 ≥30 dB-Hz），但**星历本身是公开数据**——IGS 的广播星历
每天都会打包成 BRDC 文件。拿到它就能：

  * 直接算卫星位置（不需要解 LNAV）；
  * 反推每个卫星的多普勒，用来标定 0xfe29 的字段；
  * 生成 0xFE02 辅助信道（预测码相位 + 多普勒），让 DSP 在弱信号下多跟踪几颗。

用法：

    gnss-rinex.py fetch [--date YYYY-MM-DD] [-o out.json]
    gnss-rinex.py parse <file.rnx[.gz]> [-o out.json] [--at "2026-11-07T05:30:00"]
    gnss-rinex.py show <out.json> [--prn 2]

输出 JSON 的结构（角度一律是「半圈」，与 gnss-solve.py 解码出的单位一致）：

    {"source": "...", "created": "...", "reference_sow": 403800.0,
     "satellites": {"2": {"week": 2340, "toe": ..., "sqrtA": 5153.7, ...}}}

注意：只解析 G（GPS）记录。GLONASS/BeiDou 的星历格式完全不同，等需要再单独做。
"""

from __future__ import annotations

import argparse
import datetime as dt
import gzip
import json
import math
import os
import subprocess
import sys

GPS_EPOCH = dt.datetime(1980, 1, 6, tzinfo=dt.timezone.utc)
WEEK = 604800.0

# IGS/BKG 的公开广播星历（每天一个文件，混合星座，MN=mixed nav）
DEFAULT_BASE = "https://igs.bkg.bund.de/root_ftp/IGS/BRDC"


def _rinex_float(tok: str) -> float:
    """RINEX 用 D 表示指数（旧格式），RINEX 3 一般是 e；两种都吃。"""
    return float(tok.replace("D", "E").replace("d", "e"))


def _gps_time(d: dt.datetime) -> tuple:
    """返回 (week, sow)。RINEX 导航电文的历元就是 GPS 时间。"""
    if d.tzinfo is None:
        d = d.replace(tzinfo=dt.timezone.utc)
    delta = d - GPS_EPOCH
    total = delta.total_seconds()
    week = int(total // WEEK)
    return week, total - week * WEEK


def _epoch_from_tokens(y, mo, dy, hh, mm, ss) -> dt.datetime:
    sec = int(float(ss))
    frac = float(ss) - sec
    return dt.datetime(int(y), int(mo), int(dy), int(hh), int(mm), sec,
                       int(round(frac * 1e6)), tzinfo=dt.timezone.utc)


def parse_rnx(path: str):
    """解析 RINEX 导航文件，返回 {prn: [记录, ...]}（每条记录是 dict）。"""
    opener = gzip.open if path.endswith(".gz") else open
    with opener(path, "rt", errors="replace") as f:
        lines = f.readlines()
    # 跳过文件头
    i = 0
    while i < len(lines) and "END OF HEADER" not in lines[i]:
        i += 1
    i += 1
    out = {}
    while i < len(lines):
        line = lines[i].rstrip("\n")
        if not line.strip() or not line.startswith("G"):
            i += 1
            continue
        try:
            prn = int(line[1:3])
            # 第 1 行：SV + 历元 + af0/af1/af2
            y, mo, dy, hh, mm, ss = line[4:23].split()
            af0 = _rinex_float(line[23:42])
            af1 = _rinex_float(line[42:61])
            af2 = _rinex_float(line[61:80])
            blk = lines[i + 1:i + 8]

            def blk_line(k, c):
                """第 k 行（0..6）的第 c 个 19 字符字段（c=0 从第 4 列开始）。"""
                return lines[i + 1 + k][4 + 19 * c: 23 + 19 * c]
            def f(c):
                return _rinex_float(blk_line(0, c))
            def g(c):
                return _rinex_float(blk_line(1, c))
            def h(c):
                return _rinex_float(blk_line(2, c))
            def i4(c):
                return _rinex_float(blk_line(3, c))
            def i5(c):
                return _rinex_float(blk_line(4, c))
            def i6(c):
                return _rinex_float(blk_line(5, c))
            r = {
                "prn": prn,
                "epoch": _epoch_from_tokens(y, mo, dy, hh, mm, ss).isoformat(),
                "af0": af0, "af1": af1, "af2": af2,
                "iode": f(0), "crs": f(1), "dn": f(2), "m0": f(3),
                "cuc": g(0), "e": g(1), "cus": g(2), "sqrtA": g(3),
                "cic": h(1), "omg0": h(2), "cis": h(3),
                "i0": i4(0), "crc": i4(1), "w": i4(2), "omgdot": i4(3),
                "idot": i5(0), "codes": i5(1), "week": i5(2),
                "health": i6(1), "tgd": i6(2), "iodc": i6(3),
            }
            # 第 4 行第一个字段：标准 RINEX 3 是完整历元，但 BNC/RTCM 生成的
            # 文件里常常只写周内秒（例如 "5.255680000000e+05"）。两种都要吃。
            toe_tokens = lines[i + 3][4:23].split()
            if len(toe_tokens) >= 6:
                toe_epoch = _epoch_from_tokens(*toe_tokens[:6])
                r["toe_sow"] = _gps_time(toe_epoch)[1]
                r["toe_epoch"] = toe_epoch.isoformat()
            else:
                r["toe_sow"] = _rinex_float(toe_tokens[0])
                r["toe_epoch"] = None
            r["toc_epoch"] = r["epoch"]
            r["toc_sow"] = _gps_time(dt.datetime.fromisoformat(r["epoch"]))[1]
            out.setdefault(prn, []).append(r)
            i += 8
        except (ValueError, IndexError):
            i += 1
    return out


def to_solve_units(r: dict) -> dict:
    """转成 gnss-solve.py 的 Ephemeris 期望单位（角度：半圈）。"""
    toe = r["toe_sow"]
    toc = r["toc_sow"]
    return {
        "prn": r["prn"],
        "wn": int(r["week"]) % 1024,
        "toe": toe,
        "toc": toc,
        "af0": r["af0"], "af1": r["af1"], "af2": r["af2"],
        "tgd": r["tgd"],
        "iode": int(r["iode"]),
        "sqrtA": r["sqrtA"],
        "e": r["e"],
        "m0": r["m0"] / math.pi,
        "dn": r["dn"] / math.pi,
        "w": r["w"] / math.pi,
        "omg0": r["omg0"] / math.pi,
        "omgdot": r["omgdot"] / math.pi,
        "i0": r["i0"] / math.pi,
        "idot": r["idot"] / math.pi,
        "cuc": r["cuc"], "cus": r["cus"],
        "crc": r["crc"], "crs": r["crs"],
        "cic": r["cic"], "cis": r["cis"],
        "svh": int(r["health"]),
        "iodc": int(r["iodc"]),
        "epoch": r["epoch"],
        "toe_epoch": r["toe_epoch"],
    }


def build_nav(records: dict, at: dt.datetime | None = None) -> dict:
    """每颗星挑 toe 离 at 最近的那条记录（多站文件里同一颗星会重复很多次）。"""
    if at is None:
        at = dt.datetime.now(dt.timezone.utc)
    ref_week, ref_sow = _gps_time(at)
    sats = {}
    for prn, recs in records.items():
        best = min(recs, key=lambda r: abs(_sow_diff(r["toe_sow"], ref_sow)))
        d = to_solve_units(best)
        # 只保留「年龄」在 4 小时以内的，太老的星历算出来的位置没意义
        age = abs(_sow_diff(d["toe"], ref_sow))
        if age > 4 * 3600 and abs(age - WEEK) > 4 * 3600:
            d["stale"] = True
        sats[str(prn)] = d
    return {
        "source": "RINEX 3 mixed nav / GPS",
        "created": dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds"),
        "reference_sow": ref_sow,
        "reference_week": ref_week,
        "satellites": sats,
    }


def _sow_diff(a, b):
    d = a - b
    while d > WEEK / 2:
        d -= WEEK
    while d < -WEEK / 2:
        d += WEEK
    return d


def cmd_fetch(args):
    d = args.date or dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%d")
    day = dt.datetime.strptime(d, "%Y-%m-%d").replace(tzinfo=dt.timezone.utc)
    doy = day.timetuple().tm_yday
    yyyy = day.strftime("%Y")
    stamp = "%s%03d" % (yyyy, doy)
    names = [
        "BRDC00WRD_S_%s0000_01D_MN.rnx.gz" % stamp,
        "BRDC00WRD_R_%s0000_01D_MN.rnx.gz" % stamp,
        "BRDC00IGS_R_%s0000_01D_GN.rnx.gz" % stamp,
    ]
    cache = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                         "..", "var", "gnss-nav")
    cache = os.path.normpath(cache)
    os.makedirs(cache, exist_ok=True)
    for name in names:
        url = "%s/%s/%03d/%s" % (args.base, yyyy, doy, name)
        out = os.path.join(cache, name)
        if os.path.exists(out) and not args.force:
            print("[nav] 已有缓存 %s" % out)
            break
        print("[nav] 下载 %s" % url)
        rc = subprocess.call(["curl", "-sS", "-o", out + ".part", "-w",
                              "  HTTP %{http_code}  %{size_download} 字节\n", url])
        if rc == 0 and os.path.getsize(out + ".part") > 10000:
            os.rename(out + ".part", out)
            break
        if os.path.exists(out + ".part"):
            os.unlink(out + ".part")
    else:
        print("[nav] 所有候选文件名都拿不到，试试 gnss-rinex.py parse <本地文件>")
        return 1
    args.file = out
    return cmd_parse(args)


def cmd_parse(args):
    records = parse_rnx(args.file)
    at = dt.datetime.fromisoformat(args.at) if args.at else None
    if at is not None and at.tzinfo is None:
        at = at.replace(tzinfo=dt.timezone.utc)
    nav = build_nav(records, at)
    nav["source_file"] = os.path.basename(args.file)
    out = args.out or os.path.splitext(args.file)[0] + ".json"
    with open(out, "w") as f:
        json.dump(nav, f, indent=1, sort_keys=True)
    n = len(nav["satellites"])
    fresh = sum(1 for s in nav["satellites"].values() if not s.get("stale"))
    print("[nav] %s → %s：%d 颗星（%d 颗新鲜），参考周内秒 %.0f"
          % (os.path.basename(args.file), out, n, fresh, nav["reference_sow"]))
    return 0


def cmd_show(args):
    nav = json.load(open(args.file))
    sats = nav["satellites"]
    print("来源: %s  生成: %s  参考 SOW %.0f" %
          (nav.get("source_file", nav["source"]), nav["created"], nav["reference_sow"]))
    print("%-5s %-8s %-9s %-8s %-8s %-6s" % ("PRN", "sqrtA", "toe", "i0(deg)", "e", "年龄h"))
    for prn in sorted(sats, key=lambda k: int(k)):
        if args.prn and int(prn) != args.prn:
            continue
        s = sats[prn]
        age = _sow_diff(s["toe"], nav["reference_sow"]) / 3600.0
        print("%-5s %-8.2f %-9.0f %-8.2f %-8.4f %-6.2f%s"
              % (prn, s["sqrtA"], s["toe"], s["i0"] * 180.0, s["e"], age,
                 "  [stale]" if s.get("stale") else ""))
    return 0


def main(argv=None):
    ap = argparse.ArgumentParser(description="RINEX 广播星历 → 解算器用 JSON")
    sub = ap.add_subparsers(dest="cmd", required=True)

    p = sub.add_parser("fetch", help="下载当天的 BRDC 文件并解析")
    p.add_argument("--date", help="YYYY-MM-DD（UTC），默认今天")
    p.add_argument("--base", default=DEFAULT_BASE)
    p.add_argument("-o", "--out")
    p.add_argument("--at", help="参考时刻（ISO8601），用来挑最合适的 toe")
    p.add_argument("--force", action="store_true")

    p = sub.add_parser("parse", help="解析本地 RINEX 文件")
    p.add_argument("file")
    p.add_argument("-o", "--out")
    p.add_argument("--at")

    p = sub.add_parser("show", help="看解析结果")
    p.add_argument("file")
    p.add_argument("--prn", type=int)

    a = ap.parse_args(argv)
    if a.cmd == "fetch":
        return cmd_fetch(a)
    if a.cmd == "parse":
        return cmd_parse(a)
    if a.cmd == "show":
        return cmd_show(a)
    return 2


if __name__ == "__main__":
    sys.exit(main())
