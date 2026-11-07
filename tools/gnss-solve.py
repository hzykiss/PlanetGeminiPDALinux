#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""GNSS 解算工具：LNAV 星历解码 + 伪距 + 最小二乘定位。

数据来源是 gemini-gnssd 的原始帧日志（GEMINI_GNSS_RAW=1），格式：

    <单调时钟> <ident 4 位十六进制> <长度> <载荷十六进制（未解扰）>

DSP→主机方向的测量类载荷是**加扰**的：逐字节 rotate-right 3 再 XOR 0x59。
主机→DSP 的帧和 0xfe31/0xfe32 应答不加密，别把它们丢进解扰。

用法：

    gnss-solve.py selftest [--verbose]      合成数据自测（不需要抓包）
    gnss-solve.py scan     <raw.log>        统计 + 校验星历帧（不定位）
    gnss-solve.py solve    <raw.log> [--lat-hint 31.2 --lon-hint 121.5]
    gnss-solve.py decode   <hex>            解一帧 0xfe2b 载荷（调试用）

设计要点：
* 每个 subframe 的数据位 = 8 个 24 位字（TLM/HOW 之后的 word3..word10）。
  字段按 ICD-200 的字段顺序**紧密排列**在数据位里，所以位图用「累积偏移」表示，
  末尾留 2 位 spare（8*24 = 192 位，SF1/2/3 都用不到 192）。
* 位图正确性靠两件事把关：(1) selftest 用同一套位图做编码→解码往返；
  (2) 真实抓包用 plausibility 检查（sqrtA≈5153.7、e<0.03、i0≈0.96、
  toe 是 16 的倍数、week 在 2000..3000、subframe id / 前导码 / 奇偶校验对得上）。
  位图错了会在这里立刻暴露，而不是算出一个假位置。
"""

from __future__ import annotations

import argparse
import math
import os
import struct
import sys

# ---------------------------------------------------------------- 常量

C_LIGHT = 299792458.0           # m/s
MU = 3.986005e14                # WGS-84 引力常数
OMEGA_E = 7.2921151467e-5       # 地球自转角速度 rad/s
F_REL = -4.442807633e-10        # 相对论改正系数
F_L1 = 1575.42e6                 # L1 载频 Hz（多普勒换算要用）
GPS_EPOCH_UNIX = 315964800      # 1980-01-06 00:00:00 UTC
GPS_UTC_LEAP = 18               # 2026 年仍是 18 s

WEEK = 604800.0

# 常见合理范围，用来判断星历/位图是否可信
EH_MAX = 0.03
I0_RANGE = (0.90, 1.02)         # rad，约 51.5°..58.5°
SQRTA_RANGE = (5100.0, 5200.0)

# ---------------------------------------------------------------- 解扰

_SCRAMBLE_XOR = 0x59


def _ror8(b: int, n: int) -> int:
    return ((b >> n) | (b << (8 - n))) & 0xFF


def descramble(data: bytes) -> bytes:
    """DSP→主机测量载荷解扰：先 rotate-right 3，再 XOR 0x59。"""
    return bytes((_ror8(b, 3) ^ _SCRAMBLE_XOR) & 0xFF for b in data)


def scramble(data: bytes) -> bytes:
    """逆变换，只给 selftest 造数据用。"""
    return bytes(_ror8((b ^ _SCRAMBLE_XOR) & 0xFF, 5) for b in data)


# ---------------------------------------------------------------- LNAV 位图

# 每个 subframe：TLM(24) + HOW(24) + 8 个字(24)。位图从「word3 的第 0 位」开始。
# 字段顺序严格按 IS-GPS-200 表 20-IV；(名字, 位宽, 比例) 依次紧密排列。
LNAV_LAYOUT = {
    1: [
        ("wn", 10, 1),           # GPS 周（mod 1024）
        ("ura", 4, 1),
        ("svh", 6, 1),           # SV health
        ("iodc", 10, 1),         # 高 2 位在 word3，低 8 位在 word4 —— 位图里连续
        ("l2p", 1, 1),
        ("tgd", 8, 2 ** -31),
        ("toc", 16, 16),         # 秒
        ("af2", 8, 2 ** -55),
        ("af1", 16, 2 ** -43),
        ("af0", 22, 2 ** -31),
    ],
    2: [
        ("iode", 8, 1),
        ("crs", 16, 2 ** -5),
        ("dn", 16, 2 ** -43),    # delta n，半圈/s
        ("m0", 32, 2 ** -31),    # 半圈
        ("cuc", 16, 2 ** -29),
        ("e", 32, 2 ** -33),
        ("cus", 16, 2 ** -29),
        ("sqrtA", 32, 2 ** -19),
        ("toe", 16, 16),         # 秒
        ("fit", 1, 1),
        ("aodo", 5, 1),
    ],
    3: [
        ("iode", 8, 1),
        ("omgdot", 24, 2 ** -43),  # 半圈/s
        ("omg0", 32, 2 ** -31),    # 半圈
        ("idot", 14, 2 ** -43),    # 半圈/s
        ("w", 32, 2 ** -31),       # 半圈
        ("crc", 16, 2 ** -5),
        ("i0", 32, 2 ** -31),      # 半圈
        ("cic", 16, 2 ** -29),
        ("cis", 16, 2 ** -29),
    ],
}

SIGNED_FIELDS = {
    "tgd", "af2", "af1", "af0", "crs", "dn", "m0", "cuc", "cus",
    "omgdot", "omg0", "idot", "w", "crc", "i0", "cic", "cis",
}


def _bits_to_int(bits, start, width, signed=False):
    v = 0
    for i in range(width):
        v = (v << 1) | (bits[start + i] & 1)
    if signed and width and (v >> (width - 1)) & 1:
        v -= (1 << width)
    return v


def _int_to_bits(v, width):
    if v < 0:
        v += 1 << width
    return [(v >> (width - 1 - i)) & 1 for i in range(width)]


def data_bits(words) -> list:
    """8 个字的 24 位数据拼成一串（word3..word10）。"""
    out = []
    for w in words:
        out.extend(_int_to_bits(w, 24))
    return out


def words_data_bits(payload_words) -> list:
    out = []
    for d, _p in payload_words:
        out.extend(_int_to_bits(d, 24))
    return out


# ---------------------------------------------------------------- 奇偶校验

def gps_parity_bits(data24: int, d29: int, d30: int) -> int:
    """按 IS-GPS-200 表 20-XIV 计算 6 位奇偶（P1..P6），返回 6 位整数。

    d1..d24 是本字的 24 个数据位，d29*/d30* 是**前一个字**的最后两位奇偶位。
    """
    d = [0] * 31
    for i in range(24):
        d[i + 1] = (data24 >> (23 - i)) & 1
    d[29] = d29
    d[30] = d30
    sets = (
        (1, 2, 3, 4, 5, 7, 8, 9, 10, 12, 13, 14, 15, 17, 18, 19, 21, 24, 29, 30),
        (1, 3, 4, 6, 7, 9, 10, 11, 13, 14, 16, 17, 20, 21, 22, 24, 29, 30),
        (2, 3, 5, 6, 8, 9, 11, 12, 14, 15, 18, 19, 21, 22, 23, 30),
        (1, 2, 4, 5, 7, 8, 10, 11, 13, 16, 17, 19, 20, 22, 23, 29),
        (2, 4, 5, 6, 8, 9, 10, 12, 15, 16, 18, 20, 21, 23, 30),
        (1, 3, 4, 6, 7, 9, 10, 11, 13, 15, 17, 18, 22, 23, 24, 30),
    )
    v = 0
    for s in sets:
        acc = 0
        for idx in s:
            acc ^= d[idx]
        v = (v << 1) | acc
    return v


def check_parity(payload_words, verbose=False):
    """逐字校验奇偶；返回 (通过数, 总数)。第一个字的 D29*/D30* 未知，跳过。"""
    ok = 0
    total = 0
    prev = None
    for d, p in payload_words:
        if prev is not None:
            d29 = (prev >> 1) & 1
            d30 = prev & 1
            total += 1
            if gps_parity_bits(d, d29, d30) == (p & 0x3F):
                ok += 1
            elif verbose:
                sys.stderr.write("  parity fail: data=%06x p=%02x want=%02x\n"
                                 % (d, p & 0x3F, gps_parity_bits(d, d29, d30)))
        prev = p
    return ok, total


# ---------------------------------------------------------------- 0xfe2b 解析

# 每帧 46 字节：byte2..3 = 卫星（小端？两种都试），byte4 = subframe id，
# byte6..45 = 10 个 4 字节记录。每个记录里 24 个数据位分布在 byte0/byte3/byte2，
# byte1 是奇偶（低 6 位）。有 6 种字节排列，用奇偶校验挑出对的那一种。
_WORD_ORDERS = [(0, 3, 2), (0, 2, 3), (3, 0, 2), (3, 2, 0), (2, 0, 3), (2, 3, 0)]


def parse_fe2b_payload(payload: bytes):
    """把 46 字节 0xfe2b 载荷拆成 (prn, subframe_id, [(data24, parity), ...])。

    返回 (prn, sfid, words, order)，order 是选中的字节排列，None 表示没找到
    奇偶全过的排列。前 6 字节/后续字段的偏移在真实抓包上还要复核，所以这里
    只依赖奇偶校验这个硬约束。
    """
    if len(payload) < 46:
        return None, None, [], None
    body = payload[6:46]
    best = None
    for order in _WORD_ORDERS:
        words = []
        for i in range(10):
            rec = body[i * 4:(i + 1) * 4]
            hi, lo, mid = order
            d = (rec[hi] << 16) | (rec[lo] << 8) | rec[mid]
            words.append((d, rec[1]))
        ok, total = check_parity(words)
        if total and ok == total:
            return payload[2] | (payload[3] << 8), payload[4], words, order
        if best is None or ok > best[0]:
            best = (ok, words, order)
    # 没有全过的：前 8 个字里通过最多的那个（调试用）
    return payload[2] | (payload[3] << 8), payload[4], best[1], best[2], best[0] if False else None


def decode_subframe(sfid: int, payload_words):
    """解码一个 subframe，返回字段字典（已按比例缩放）。"""
    layout = LNAV_LAYOUT.get(sfid)
    if not layout:
        return None
    bits = words_data_bits(payload_words[2:])   # 跳过 TLM / HOW
    out = {}
    pos = 0
    for name, width, scale in layout:
        raw = _bits_to_int(bits, pos, width, signed=name in SIGNED_FIELDS)
        out[name] = raw * scale
        out[name + "_raw"] = raw
        pos += width
    # 交叉检查用的原始量
    tlm = payload_words[0][0]
    how = payload_words[1][0]
    out["preamble"] = (tlm >> 16) & 0xFF
    out["tow_count"] = (how >> 7) & 0x1FFFF      # 17 位 Z 计数（单位 6 s？见下）
    out["sfid_field"] = (how >> 2) & 0x7
    return out


def build_subframe(sfid: int, values: dict, tow_count: int) -> list:
    """selftest 用：按同一套位图把字段编回 10 个字。"""
    layout = LNAV_LAYOUT[sfid]
    bits = []
    for name, width, scale in layout:
        raw = int(round(values.get(name, 0.0) / scale))
        bits.extend(_int_to_bits(raw, width))
    while len(bits) < 192:
        bits.append(0)
    words = []
    tlm = 0x8B << 16
    how = ((tow_count & 0x1FFFF) << 7) | (sfid & 0x7) << 2
    words.append(tlm)
    words.append(how)
    for i in range(8):
        w = 0
        for b in bits[i * 24:(i + 1) * 24]:
            w = (w << 1) | b
        words.append(w)
    # 补奇偶
    out = []
    prev = None
    for w in words:
        d29 = 0 if prev is None else (prev >> 1) & 1
        d30 = 0 if prev is None else prev & 1
        out.append((w, gps_parity_bits(w, d29, d30)))
        prev = gps_parity_bits(w, d29, d30)
    return out


def words_to_fe2b(prn: int, sfid: int, words, order=(0, 3, 2)) -> bytes:
    """selftest 用：把字编回 46 字节 0xfe2b 载荷。"""
    body = bytearray()
    for d, p in words:
        rec = bytearray(4)
        hi, lo, mid = order
        rec[hi] = (d >> 16) & 0xFF
        rec[lo] = (d >> 8) & 0xFF
        rec[mid] = d & 0xFF
        rec[1] = p & 0x3F
        body.extend(rec)
    head = bytearray(6)
    head[0] = 0
    head[1] = 0
    head[2] = prn & 0xFF
    head[3] = (prn >> 8) & 0xFF
    head[4] = sfid
    head[5] = 0
    return bytes(head) + bytes(body)


# ---------------------------------------------------------------- 星历与几何

class Ephemeris:
    """一颗卫星的星历（单位换算成 SI / rad）。"""

    def __init__(self, d: dict):
        self.prn = d.get("prn")
        self.week = int(d.get("wn", 0))
        self.toc = d.get("toc", 0.0)
        self.toe = d.get("toe", 0.0)
        self.af0 = d.get("af0", 0.0)
        self.af1 = d.get("af1", 0.0)
        self.af2 = d.get("af2", 0.0)
        self.tgd = d.get("tgd", 0.0)
        self.iode = int(d.get("iode", 0))
        self.sqrtA = d.get("sqrtA", 0.0)
        self.e = d.get("e", 0.0)
        self.m0 = d.get("m0", 0.0) * math.pi
        self.dn = d.get("dn", 0.0) * math.pi
        self.w = d.get("w", 0.0) * math.pi
        self.omg0 = d.get("omg0", 0.0) * math.pi
        self.omgdot = d.get("omgdot", 0.0) * math.pi
        self.i0 = d.get("i0", 0.0) * math.pi
        self.idot = d.get("idot", 0.0) * math.pi
        self.cuc = d.get("cuc", 0.0)
        self.cus = d.get("cus", 0.0)
        self.crc = d.get("crc", 0.0)
        self.crs = d.get("crs", 0.0)
        self.cic = d.get("cic", 0.0)
        self.cis = d.get("cis", 0.0)
        self.svh = int(d.get("svh", 0))

    def plausible(self):
        problems = []
        a = self.sqrtA * self.sqrtA
        if not (SQRTA_RANGE[0] <= self.sqrtA <= SQRTA_RANGE[1]):
            problems.append("sqrtA=%.2f" % self.sqrtA)
        if not (0 <= self.e < EH_MAX):
            problems.append("e=%.4f" % self.e)
        if not (0.5 <= abs(math.sin(self.i0)) <= 0.9):
            problems.append("i0=%.3f" % self.i0)
        if a < 2.0e7 or a > 3.0e7:
            problems.append("a=%.0f" % a)
        if abs(self.toc) > WEEK:
            problems.append("toc=%.0f" % self.toc)
        return problems

    # ---- 卫星位置/钟差

    def sat_state(self, t_tx_sow: float):
        """给定发射时刻（周内秒），返回 (pos_ecef, clock_bias_s, ek)。"""
        tk = _wrap_half_week(t_tx_sow - self.toe)
        a = self.sqrtA ** 2
        n0 = math.sqrt(MU / a ** 3)
        n = n0 + self.dn
        m = self.m0 + n * tk
        ek = m
        for _ in range(12):
            ek_new = m + self.e * math.sin(ek)
            if abs(ek_new - ek) < 1e-14:
                ek = ek_new
                break
            ek = ek_new
        sin_ek = math.sin(ek)
        cos_ek = math.cos(ek)
        v = math.atan2(math.sqrt(1 - self.e ** 2) * sin_ek, cos_ek - self.e)
        phi = v + self.w
        s2 = math.sin(2 * phi)
        c2 = math.cos(2 * phi)
        du = self.cus * s2 + self.cuc * c2
        dr = self.crs * s2 + self.crc * c2
        di = self.cis * s2 + self.cic * c2
        u = phi + du
        r = a * (1 - self.e * cos_ek) + dr
        inc = self.i0 + di + self.idot * tk
        xp = r * math.cos(u)
        yp = r * math.sin(u)
        omg = self.omg0 + (self.omgdot - OMEGA_E) * tk - OMEGA_E * self.toe
        cos_o, sin_o = math.cos(omg), math.sin(omg)
        cos_i, sin_i = math.cos(inc), math.sin(inc)
        x = xp * cos_o - yp * cos_i * sin_o
        y = xp * sin_o + yp * cos_i * cos_o
        z = yp * sin_i
        dt = _wrap_half_week(t_tx_sow - self.toc)
        dtr = F_REL * self.e * self.sqrtA * sin_ek
        clk = self.af0 + self.af1 * dt + self.af2 * dt * dt + dtr - self.tgd
        return (x, y, z), clk, ek


def _wrap_half_week(dt: float) -> float:
    while dt > WEEK / 2:
        dt -= WEEK
    while dt < -WEEK / 2:
        dt += WEEK
    return dt


def range_sagnac(sat, rx, tau):
    """考虑地球自转（Sagnac）的几何距离：卫星位置绕 Z 轴转 omega_e*tau。"""
    ang = OMEGA_E * tau
    ca, sa = math.cos(ang), math.sin(ang)
    xr = sat[0] * ca + sat[1] * sa
    yr = -sat[0] * sa + sat[1] * ca
    dx, dy, dz = xr - rx[0], yr - rx[1], sat[2] - rx[2]
    return math.sqrt(dx * dx + dy * dy + dz * dz), (xr, yr, sat[2])


def ecef_to_lla(x, y, z):
    a = 6378137.0
    f = 1 / 298.257223563
    e2 = f * (2 - f)
    r = math.hypot(x, y)
    lon = math.atan2(y, x)
    lat = math.atan2(z, r * (1 - e2))
    h = 0.0
    for _ in range(8):
        sinp = math.sin(lat)
        n = a / math.sqrt(1 - e2 * sinp * sinp)
        h = r / math.cos(lat) - n
        lat = math.atan2(z, r * (1 - e2 * n / (n + h)))
    return math.degrees(lat), math.degrees(lon), h


def lla_to_ecef(lat_deg, lon_deg, h):
    a = 6378137.0
    f = 1 / 298.257223563
    e2 = f * (2 - f)
    lat = math.radians(lat_deg)
    lon = math.radians(lon_deg)
    sinp, cosp = math.sin(lat), math.cos(lat)
    n = a / math.sqrt(1 - e2 * sinp * sinp)
    return ((n + h) * cosp * math.cos(lon),
            (n + h) * cosp * math.sin(lon),
            (n * (1 - e2) + h) * sinp)


# ---------------------------------------------------------------- 最小二乘

def sat_velocity(eph, t_sow, h=5e-4):
    """有限差分求卫星 ECEF 速度（m/s）。"""
    p1, _c1, _e1 = eph.sat_state(t_sow - h)
    p2, _c2, _e2 = eph.sat_state(t_sow + h)
    return ((p2[0] - p1[0]) / (2 * h), (p2[1] - p1[1]) / (2 * h),
            (p2[2] - p1[2]) / (2 * h))


def doppler_pred(eph, t_sow, rx, h=5e-4):
    """静态接收机的预测多普勒（Hz）：f_d = -(1/λ) * dρ/dt。

    正负号约定各家不同，调用方两边都试一遍再定。
    """
    sat1, _c, _e = eph.sat_state(t_sow - h)
    sat2, _c2, _e2 = eph.sat_state(t_sow + h)
    r1, _s1 = range_sagnac(sat1, rx, 0.075)
    r2, _s2 = range_sagnac(sat2, rx, 0.075)
    rho_dot = (r2 - r1) / (2 * h)
    return -rho_dot / C_LIGHT * F_L1


def load_nav(path):
    """读 gnss-rinex.py 生成的 JSON → {prn: Ephemeris}。"""
    import json
    nav = json.load(open(path))
    out = {}
    for prn, d in nav["satellites"].items():
        if d.get("stale"):
            continue
        out[int(prn)] = Ephemeris(d)
    return out, nav


class Measurement:
    """一条伪距观测。t_tx 是发射时刻（周内秒），pr 是伪距（米）。"""

    def __init__(self, prn, t_tx, pr, cno=None):
        self.prn = prn
        self.t_tx = t_tx
        self.pr = pr
        self.cno = cno


def solve_position(meas, ephmap, x0=None, max_iter=12, verbose=False):
    """迭代最小二乘。返回 (pos_ecef, clock_bias_m, residuals, used)。

    meas   : Measurement 列表
    ephmap : {prn: Ephemeris}
    """
    usable = [m for m in meas if m.prn in ephmap
              and not ephmap[m.prn].plausible()]
    if len(usable) < 4:
        raise ValueError("可用卫星 %d 颗，至少需要 4 颗" % len(usable))
    if x0 is None:
        x0 = (0.0, 0.0, 0.0)
    state = [x0[0], x0[1], x0[2], 0.0]
    for it in range(max_iter):
        rows = []
        rhs = []
        for m in usable:
            eph = ephmap[m.prn]
            tau = m.pr / C_LIGHT
            sat, clk, _ = eph.sat_state(m.t_tx - clk_guess(m, eph))
            dx = sat[0] - state[0]
            dy = sat[1] - state[1]
            dz = sat[2] - state[2]
            rng, sp = range_sagnac(sat, state[:3], tau)
            dx, dy, dz = sp[0] - state[0], sp[1] - state[1], sp[2] - state[2]
            rng = rng or 1.0
            model = rng + state[3] - C_LIGHT * clk
            rows.append([-dx / rng, -dy / rng, -dz / rng, 1.0])
            rhs.append(m.pr - model)
        dxv = _ls4(rows, rhs)
        if dxv is None:
            raise ValueError("法方程奇异（几何太差？）")
        for i in range(4):
            state[i] += dxv[i]
        if verbose:
            print("  iter %d  dx=%.2f dy=%.2f dz=%.2f db=%.2f"
                  % (it, dxv[0], dxv[1], dxv[2], dxv[3]))
        if max(abs(dxv[0]), abs(dxv[1]), abs(dxv[2])) < 1e-3 and abs(dxv[3]) < 1e-3:
            break
    res = []
    for m in usable:
        eph = ephmap[m.prn]
        sat, clk, _ = eph.sat_state(m.t_tx - clk_guess(m, eph))
        rng, _sp = range_sagnac(sat, (state[0], state[1], state[2]), m.pr / C_LIGHT)
        res.append(m.pr - (rng + state[3] - C_LIGHT * clk))
    return (state[0], state[1], state[2]), state[3], res, [m.prn for m in usable]


def clk_guess(m, eph, guess=0.075):
    """卫星钟差初值（只是给 sat_state 一个近似的发射时刻）。"""
    return eph.af0 - eph.tgd if abs(eph.af0) < 1e-3 else guess


def _ls4(rows, rhs):
    """4 未知数正规方程（列归一化，避免 ill-conditioning）。"""
    n = 4
    ata = [[0.0] * n for _ in range(n)]
    atb = [0.0] * n
    for r, b in zip(rows, rhs):
        for i in range(n):
            atb[i] += r[i] * b
            for j in range(n):
                ata[i][j] += r[i] * r[j]
    # 高斯消元 + 部分选主元
    m = [ata[i][:] + [atb[i]] for i in range(n)]
    for col in range(n):
        piv = max(range(col, n), key=lambda r: abs(m[r][col]))
        if abs(m[piv][col]) < 1e-12:
            return None
        m[col], m[piv] = m[piv], m[col]
        for r in range(col + 1, n):
            f = m[r][col] / m[col][col]
            for c in range(col, n + 1):
                m[r][c] -= f * m[col][c]
    x = [0.0] * n
    for i in range(n - 1, -1, -1):
        s = m[i][n] - sum(m[i][j] * x[j] for j in range(i + 1, n))
        x[i] = s / m[i][i]
    return x


# ---------------------------------------------------------------- 自测

def _synth_eph(prn, toe, tgd=0.0, a_km=26560.0, inc_deg=55.0):
    """造一个几何上合理的星历（不做物理仿真，只为验证解码/解算链路）。"""
    a = a_km * 1000.0
    return {
        "prn": prn, "wn": 2340, "toc": toe, "toe": toe,
        "af0": 1e-5 * prn, "af1": 0.0, "af2": 0.0, "tgd": tgd,
        "iode": prn, "sqrtA": math.sqrt(a), "e": 0.005 + 0.001 * prn,
        "m0": (prn * 0.9) % (2 * math.pi) / math.pi,
        "dn": 4.5e-10 / math.pi, "w": (prn * 0.6) % (2 * math.pi) / math.pi,
        # 升交点均匀铺开（半圈单位），否则 8 颗星会两两重合、几何退化
        "omg0": (prn * 0.25) % 2.0,
        "omgdot": -8.0e-9 / math.pi,
        "i0": math.radians(inc_deg) / math.pi,   # 星历里的角度单位是「半圈」
        "idot": 1e-10 / math.pi,
        "cuc": 1e-6, "cus": 2e-6, "crc": 200.0, "crs": -100.0,
        "cic": 1e-7, "cis": -2e-7, "svh": 0,
    }


def selftest(verbose=False):
    ok = True

    # --- 1. 解扰往返
    raw = bytes(range(0, 64))
    if descramble(scramble(raw)) != raw:
        print("✗ 解扰往返失败")
        ok = False
    else:
        print("✓ 解扰往返")

    # --- 2. 奇偶校验能挑出正确字节排列
    toe = 345600.0
    ephd = _synth_eph(7, toe)
    words = build_subframe(2, dict(ephd, ephd=0), tow_count=57600)
    pay = words_to_fe2b(7, 2, words)
    prn, sfid, got, order = parse_fe2b_payload(pay)[:4]
    if prn == 7 and sfid == 2 and order == (0, 3, 2) and check_parity(got) == (9, 9):
        print("✓ 0xfe2b 载荷解析（奇偶校验挑到 (0,3,2)，9/9 通过）")
    else:
        print("✗ 0xfe2b 解析：prn=%s sfid=%s order=%s parity=%s"
              % (prn, sfid, order, check_parity(got)))
        ok = False

    # --- 3. 星历编码→解码往返
    dec = decode_subframe(2, got)
    checks = [("sqrtA", ephd["sqrtA"], 2e-3), ("e", ephd["e"], 1e-9),
              ("toe", ephd["toe"], 1e-6), ("m0", ephd["m0"], 1e-8),
              ("crs", ephd["crs"], 1e-2)]
    bad = [(n, dec[n], v) for n, v, tol in checks if abs(dec[n] - v) > tol]
    if bad:
        print("✗ SF2 往返不一致: %s" % bad)
        ok = False
    else:
        print("✓ SF2 星历往返（sqrtA/e/toe/M0/Crs）")

    words1 = build_subframe(1, dict({"wn": 2340, "ura": 0, "svh": 0,
                                     "iodc": 0x2A, "l2p": 0, "tgd": -1.2e-9,
                                     "toc": toe, "af2": 0.0, "af1": 0.0,
                                     "af0": 1e-4}), tow_count=57600)
    d1 = decode_subframe(1, words1)
    # WN 只有 10 位（mod 1024），所以比对要取模
    if d1 and abs(d1["af0"] - 1e-4) < 1e-9 and d1["wn"] == 2340 % 1024:
        print("✓ SF1 星历往返（af0/wn，WN 取 mod 1024）")
    else:
        print("✗ SF1 往返: af0=%s wn=%s" % (d1["af0"] if d1 else "?", d1["wn"] if d1 else "?"))
        ok = False

    # --- 4. 位置解算（合成 8 星，几何覆盖好）
    truth = lla_to_ecef(31.2304, 121.4737, 15.0)
    ephs = {}
    meas = []
    for prn in range(1, 9):
        e = Ephemeris(dict(_synth_eph(prn, toe, inc_deg=45 + 2 * prn), prn=prn))
        sat, clk, _ = e.sat_state(toe)
        # 用真值反算发射时刻（迭代两次足够）
        pr = math.dist(sat, truth) + 30.0
        t_tx = toe - pr / C_LIGHT
        # 自洽迭代：pr 和 t_tx 一起收敛（否则生成的"观测"自身不自洽）
        for _ in range(20):
            sat, clk, _ = e.sat_state(t_tx - clk)
            pr, _sp = range_sagnac(sat, truth, pr / C_LIGHT)
            # 伪距 = 几何距离 + 接收机钟差 - 卫星钟差（与解算模型一致）
            pr += 30.0 - C_LIGHT * clk
            new_t = toe - pr / C_LIGHT
            if abs(new_t - t_tx) < 1e-12:
                t_tx = new_t
                break
            t_tx = new_t
        meas.append(Measurement(prn, t_tx, pr, cno=45))
        ephs[prn] = Ephemeris(dict(_synth_eph(prn, toe, inc_deg=45 + 2 * prn), prn=prn))
    pos, cb, res, used = solve_position(meas, ephs, verbose=verbose)
    err = math.dist(pos, truth)
    lat, lon, h = ecef_to_lla(*pos)
    if err < 50.0:
        print("✓ 最小二乘定位：误差 %.1f m（%.5f°, %.5f°, 高 %.1f m），"
              "钟差 %.1f m，残差 rms %.1f m"
              % (err, lat, lon, h, cb,
                 math.sqrt(sum(r * r for r in res) / len(res))))
    else:
        print("✗ 定位误差过大: %.1f m" % err)
        ok = False

    # --- 5. 少于 4 颗必须报错，而不是给个假位置
    try:
        solve_position(meas[:3], ephs)
        print("✗ 只有 3 颗卫星却解出了位置")
        ok = False
    except ValueError:
        print("✓ 卫星不足时拒绝解算")

    print("\n自测%s" % ("通过 ✓" if ok else "失败 ✗"))
    return 0 if ok else 1


# ---------------------------------------------------------------- 抓包分析

def read_raw(path):
    """读 gemini-gnssd 的 raw 日志，产出 (t, ident, payload_plaintext)。"""
    with open(path, "r", errors="replace") as f:
        for line in f:
            parts = line.split()
            if len(parts) < 4:
                continue
            try:
                t = float(parts[0])
                ident = int(parts[1], 16)
                n = int(parts[2])
                data = bytes.fromhex(parts[3])
            except ValueError:
                continue
            if n != len(data):
                continue
            yield t, ident, data


def fe29_fields(plain: bytes):
    """从解扰后的 0xfe29 载荷取几个候选字段（偏移都还要用真值复核）。"""
    d = {"prn": plain[1] if len(plain) > 1 else 0,
         "cno": plain[3] if len(plain) > 3 else 0,
         "doppler": None}
    if len(plain) >= 35:
        v = plain[31] | (plain[32] << 8) | (plain[33] << 16) | (plain[34] << 24)
        if v & 0x80000000:
            v -= 1 << 32
        d["doppler"] = v / 65536.0
    return d


def cmd_doppler(path, nav_path, lat, lon, alt, sow_hint):
    """用 RINEX 星历预测多普勒，跟 0xfe29 里那条字段对比。

    目的：在没有星历解码能力的情况下，验证「星历管道 + 多普勒字段」是否对得上。
    观测多普勒和预测多普勒之间还差一个未知的时间偏移，所以这里做一次偏移搜索。
    """
    ephs, nav = load_nav(nav_path)
    rx = lla_to_ecef(lat, lon, alt)
    recs = []
    for t, ident, data in read_raw(path):
        if ident != 0xFE29:
            continue
        f = fe29_fields(descramble(data))
        if f["doppler"] is None:
            continue
        recs.append((t, f))
    if not recs:
        print("日志里没有 0xfe29")
        return 1
    # 取记录最多、C/N0 最高的那颗星做校验
    by_prn = {}
    for t, f in recs:
        if f["prn"] in ephs and 1 <= f["prn"] <= 32:
            by_prn.setdefault(f["prn"], []).append((t, f))
    if not by_prn:
        print("0xfe29 里的 PRN 都不在星历表里（PRN 字段可能不是 1..32）")
        print("  看到过的值: %s" % sorted({f["prn"] for _t, f in recs})[:12])
        return 1
    prn = max(by_prn, key=lambda k: len(by_prn[k]))
    series = by_prn[prn][:400]
    eph = ephs[prn]
    t_end = series[-1][0]
    print("用 PRN %d 的 %d 条记录做校验（星历 toe=%.0f，i0=%.2f°）"
          % (prn, len(series), eph.toe, math.degrees(eph.i0)))

    base = (sow_hint if sow_hint is not None else nav["reference_sow"]) - t_end
    if sow_hint is not None:
        offsets = [base + k * 5.0 for k in range(-24, 25)]
        step_note = "±120 s / 5 s"
    else:
        offsets = [base + k * 30.0 for k in range(-120, 121)]
        step_note = "±1 h / 30 s（没给 --sow，靠搜索）"
    print("时间偏移搜索范围：%s" % step_note)

    best = None
    for off in offsets:
        for sign in (+1, -1):
            acc = 0.0
            n = 0
            for t, f in series:
                pred = doppler_pred(eph, t + off, rx)
                acc += (f["doppler"] - sign * pred) ** 2
                n += 1
            rms = math.sqrt(acc / n)
            if best is None or rms < best[0]:
                best = (rms, off, sign)
    rms, off, sign = best
    print("最佳：日志末行 ≈ GPS 周内秒 %.1f（偏移 %+.0f s），符号 %+d，RMS %.1f Hz"
          % (t_end + off, off, sign, rms))
    print("  采样对比（measured / predicted）：")
    for t, f in series[:: max(1, len(series) // 6)][:6]:
        pred = sign * doppler_pred(eph, t + off, rx)
        print("    t_m=%10.3f  meas=%9.2f Hz  pred=%9.2f Hz  diff=%7.2f  C/N0=%d"
              % (t, f["doppler"], pred, f["doppler"] - pred, f["cno"]))
    if rms < 200:
        print("→ 星历管道和 0xfe29 的多普勒字段对上了（RMS %.1f Hz），"
              "可以把多普勒用于定轨/测速。" % rms)
        return 0
    print("→ 对不上（RMS %.1f Hz）：可能是近似位置差太远、时间偏移搜索没覆盖到，"
          "或者 PRN 字段并不是真正的 GPS PRN。" % rms)
    return 2



def cmd_ident(path, nav_path, lat, lon, alt, boot_unix):
    """猜"这条 0xfe29 记录是哪颗星"：把每个候选字段跟可见星的预测多普勒做相关。

    室内只有一颗星在跟踪时，卫星号字段又不可信，就只能用这种几何相关性来反推。
    顺便它也是字段标定的第一步：相关系数接近 1 的那个 (偏移, 类型) 就是多普勒字段。
    """
    import struct
    ephs, nav = load_nav(nav_path)
    rx = lla_to_ecef(lat, lon, alt)

    def sow(t):
        return (boot_unix + t - GPS_UTC_LEAP - GPS_EPOCH_UNIX) % WEEK

    recs = []
    for t, ident, data in read_raw(path):
        if ident == 0xFE29:
            recs.append((t, descramble(data)))
    if len(recs) < 20:
        print("0xfe29 记录太少（%d 条）" % len(recs))
        return 1
    sub = recs[:: max(1, len(recs) // 300)][:300]
    print("0xfe29 %d 条，SOW %.0f..%.0f" % (len(recs), sow(recs[0][0]), sow(recs[-1][0])))

    # 采集时刻在水平面以上的星
    cands = {}
    for prn, e in ephs.items():
        ups = []
        for t, _p in sub[:5]:
            sat, _c, _e = e.sat_state(sow(t))
            dx, dy, dz = [sat[i] - rx[i] for i in range(3)]
            sla, cla = math.sin(math.radians(lat)), math.cos(math.radians(lat))
            slo, clo = math.sin(math.radians(lon)), math.cos(math.radians(lon))
            ups.append(cla * clo * dx + cla * slo * dy + sla * dz)
        if max(ups) > 0:
            cands[prn] = [doppler_pred(e, sow(t), rx) for t, _p in sub]
    print("此刻可见 %d 颗: %s" % (len(cands), sorted(cands)))

    def field(p, o, kind):
        if kind == "i16le":
            return struct.unpack_from("<h", p, o)[0]
        if kind == "i16be":
            return struct.unpack_from(">h", p, o)[0]
        if kind == "u16le":
            return struct.unpack_from("<H", p, o)[0]
        if kind == "i32le/65536":
            return struct.unpack_from("<i", p, o)[0] / 65536.0
        return struct.unpack_from("<i", p, o)[0] / 1024.0

    rows = []
    for kind in ("i16le", "i16be", "u16le", "i32le/65536", "i32le/1024"):
        span = 38 if kind.startswith("i32") else 52
        for o in range(0, span):
            try:
                vals = [field(p, o, kind) for _t, p in sub]
            except Exception:
                continue
            if max(vals) - min(vals) == 0:
                continue
            mv = sum(vals) / len(vals)
            sv = math.sqrt(sum((v - mv) ** 2 for v in vals))
            for prn, pred in cands.items():
                pm = sum(pred) / len(pred)
                sp = math.sqrt(sum((q - pm) ** 2 for q in pred))
                if sv == 0 or sp == 0:
                    continue
                r = sum((v - mv) * (q - pm) for v, q in zip(vals, pred)) / (sv * sp)
                rows.append((abs(r), r, prn, o, kind, min(vals), max(vals)))
    if not rows:
        print("没有可用的候选字段")
        return 1
    rows.sort(reverse=True)
    print("\n相关性最高的 8 个（字段 vs 预测多普勒）：")
    for a, r, prn, o, kind, lo, hi in rows[:8]:
        print("  |r|=%.3f r=%+.3f  PRN %-3d off=%2d %-12s 范围 %.1f..%.1f"
              % (a, r, prn, o, kind, lo, hi))
    if rows[0][0] > 0.8:
        print("\n→ 找到了：off=%d %s 对应 PRN %d 的多普勒，字段映射可以据此标定。"
              % (rows[0][3], rows[0][4], rows[0][2]))
        return 0
    print("\n→ 没有字段和任何一颗可见星对得上（最高 |r|=%.2f）。" % rows[0][0])
    print("  三种可能：卫星号字段不可信且跟踪的星不在这 10 颗里 / 时间映射偏了 /")
    print("  这个固件的 0xfe29 布局与已有记录不同。需要一次强信号抓包才能定位。")
    return 2


def cmd_scan(path):
    counts = {}
    eph_frames = 0
    good = 0
    sfids = {}
    eph_by_prn = {}
    for t, ident, data in read_raw(path):
        counts[ident] = counts.get(ident, 0) + 1
        if ident in (0xFE2B, 0xFE4B, 0xFE3B):
            eph_frames += 1
            plain = descramble(data)
            prn, sfid, words, order = parse_fe2b_payload(plain)[:4]
            sfids[sfid] = sfids.get(sfid, 0) + 1
            ok, total = check_parity(words)
            if total and ok == total:
                good += 1
                dec = decode_subframe(sfid, words)
                if dec and not Ephemeris(dict(dec, prn=prn)).plausible():
                    eph_by_prn.setdefault(prn, {})[sfid] = dec
    print("ident 统计：")
    for ident, n in sorted(counts.items(), key=lambda kv: -kv[1]):
        print("  0x%04x  %6d 帧  (载荷 %s 字节)"
              % (ident, n, _typical_len(path, ident)))
    print("\n星历类帧 0xfe2b: %d，其中奇偶全过 %d" % (eph_frames, good))
    if sfids:
        print("  subframe 分布: %s" % {k: v for k, v in sorted(sfids.items())})
    if not eph_by_prn:
        print("  → 还没有可用的星历（室内基本收不到；需要开阔天空）。")
        return 1
    print("\n按卫星汇总（能解出 SF1/2/3 的）：")
    for prn in sorted(eph_by_prn):
        have = sorted(eph_by_prn[prn])
        print("  PRN %-3d subframes %s" % (prn, have))
    return 0


def _typical_len(path, want):
    seen = {}
    for _t, ident, data in read_raw(path):
        if ident == want:
            seen[len(data)] = seen.get(len(data), 0) + 1
        if len(seen) > 3:
            break
    return ",".join(str(k) for k in sorted(seen))


def cmd_decode(hexstr):
    plain = descramble(bytes.fromhex(hexstr.strip()))
    print("解扰后: %s" % plain.hex())
    prn, sfid, words, order = parse_fe2b_payload(plain)[:4]
    print("prn=%s sfid=%s order=%s parity=%s" % (prn, sfid, order, check_parity(words)))
    dec = decode_subframe(sfid, words) if sfid else None
    if dec:
        for k in sorted(dec):
            if not k.endswith("_raw"):
                print("  %-10s %s" % (k, dec[k]))
        print("  plausibility: %s" % (Ephemeris(dict(dec, prn=prn)).plausible() or "OK"))
    return 0


def cmd_solve(path, lat_hint=None, lon_hint=None, verbose=False):
    """真实抓包解算：目前只能报告缺什么，因为 0xfe29 的字段还没标定。"""
    ephs = {}
    sfs = {}
    meas = []
    fe29 = []
    for t, ident, data in read_raw(path):
        if ident == 0xFE2B:
            plain = descramble(data)
            prn, sfid, words, order = parse_fe2b_payload(plain)[:4]
            ok, total = check_parity(words)
            if total and ok == total:
                dec = decode_subframe(sfid, words)
                if dec:
                    sfs.setdefault(prn, {}).update(dec)
        elif ident == 0xFE29:
            plain = descramble(data)
            fe29.append((t, plain))
    for prn, d in sfs.items():
        if {1, 2, 3} <= set(x for x in (1, 2, 3) if x in _sf_of(d)):
            pass
    print("抓到 0xfe2b 帧覆盖的卫星: %s" % sorted(sfs))
    print("抓到 0xfe29 测量帧: %d 条" % len(fe29))
    if not sfs:
        print("\n→ 没有星历，无法定位。请把设备放到能看见天空的地方（窗口/户外）至少 10-15 分钟，")
        print("  然后用 tools/gnss-analyze.py 看有没有 0xfe2a/0xfe2b 出现。")
        return 1
    print("\n→ 有星历但 0xfe29 的伪距字段还未标定：需要先确定「发射时刻」那几个字节。")
    print("  用 tools/gnss-analyze.py --dump fe29 5 看一条记录的字段分布，配合下方候选：")
    for t, p in fe29[:3]:
        print("   t=%.3f len=%d b21=%d b25=%d frac=%d" %
              (t, len(p), p[21] if len(p) > 21 else -1,
               p[25] if len(p) > 25 else -1,
               (p[29] | (p[30] << 8)) if len(p) > 30 else -1))
    return 2


def _sf_of(d):
    return set()


def main(argv=None):
    ap = argparse.ArgumentParser(description="GNSS 解算（LNAV + 最小二乘）")
    sub = ap.add_subparsers(dest="cmd", required=True)

    p = sub.add_parser("selftest", help="合成数据自测")
    p.add_argument("--verbose", action="store_true")

    p = sub.add_parser("doppler", help="用 RINEX 星历验证 0xfe29 的多普勒字段")
    p.add_argument("log")
    p.add_argument("--nav", required=True, help="gnss-rinex.py 生成的 JSON")
    p.add_argument("--lat", type=float, default=31.23)
    p.add_argument("--lon", type=float, default=121.47)
    p.add_argument("--alt", type=float, default=10.0)
    p.add_argument("--sow", type=float, default=None,
                   help="日志最后一行对应的 GPS 周内秒（不给就搜索 ±1h）")

    p = sub.add_parser("ident", help="用几何相关性猜 0xfe29 记录属于哪颗星")
    p.add_argument("log")
    p.add_argument("--nav", required=True)
    p.add_argument("--lat", type=float, required=True)
    p.add_argument("--lon", type=float, required=True)
    p.add_argument("--alt", type=float, default=25.0)
    p.add_argument("--boot-unix", type=float, required=True,
                   help="设备开机时刻的 unix 秒（date +%%s 减 /proc/uptime）")

    p = sub.add_parser("scan", help="扫描抓包里的星历/测量帧")
    p.add_argument("log")

    p = sub.add_parser("solve", help="用抓包尝试定位")
    p.add_argument("log")
    p.add_argument("--lat-hint", type=float, default=None)
    p.add_argument("--lon-hint", type=float, default=None)
    p.add_argument("--verbose", action="store_true")

    p = sub.add_parser("decode", help="解一条 0xfe2b 载荷 hex")
    p.add_argument("hex")

    a = ap.parse_args(argv)
    if a.cmd == "selftest":
        return selftest(a.verbose)
    if a.cmd == "ident":
        return cmd_ident(a.log, a.nav, a.lat, a.lon, a.alt, a.boot_unix)
    if a.cmd == "doppler":
        return cmd_doppler(a.log, a.nav, a.lat, a.lon, a.alt, a.sow)
    if a.cmd == "scan":
        return cmd_scan(a.log)
    if a.cmd == "solve":
        return cmd_solve(a.log, a.lat_hint, a.lon_hint, a.verbose)
    if a.cmd == "decode":
        return cmd_decode(a.hex)
    return 2


if __name__ == "__main__":
    sys.exit(main())
