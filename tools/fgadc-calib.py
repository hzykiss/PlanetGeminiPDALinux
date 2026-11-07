#!/usr/bin/env python3
"""fgadc-calib.py —— 用 gemini-fg-log 的日志做 FGADC 电流/电量标度分析

数据来源（设备上）：
    systemctl enable --now gemini-fg-log      # 1 Hz，变化才写 + 30 s 心跳
    /var/log/gemini-fg.log                    # 拿回来分析

日志一行（键值对，值已按桶粗化；ERR = 读失败）：
    <epoch.frac> cap=.. chg=.. v=.. i=.. car=.. ocv=.. st=.. cv=.. ci=..
        cap = mt6351-fgadc/capacity (%)            chg = charge_now (µAh, 桶 5 mAh)
        v   = voltage_now (µV, 桶 2 mV)            i   = current_now (µA, 桶 25 mA)
        car = charge_counter (µAh, 桶 5 mAh)       ocv = voltage_ocv (µV, 桶 2 mV)
        st  = status                               cv/ci = bq25890 的电压/电流 (IBUS)

三种用法：
  1) 总览：      fgadc-calib.py /path/gemini-fg.log
     按 st 切相、给出每相的时长/电压/电流/库仑计变化，并检查
     "current_now 积分" 与 "charge_counter 变化" 是否自相矛盾。
  2) 容量核验：  加 --design-mah 4000
     用放电段的 Δcharge_counter 与 Δcapacity 反推等效满容量，看跟 DT 里写的
     charge-full-design 是否一致（不一致说明 car_lsb 或设计容量要改）。
  3) 电流标定：  加 --ref-ua <外部实测电流, µA>
     用"表报电流 vs 外部真值"的比值反推新的 MT6351_FGADC_CURRENT_LSB_NA，
     并给出需要改的驱动常量（当前 158122）。

注意：日志里的 i 是 25 mA 桶，标定时要用同一段稳定放电的均值，别用瞬时值。
"""
import argparse
import re
import sys

KEYS = ("cap", "chg", "v", "i", "car", "ocv", "st", "cv", "ci")


def parse(path):
    rows = []
    bad = 0
    for line in open(path, encoding="utf-8", errors="replace"):
        line = line.strip()
        if not line or " " not in line:
            continue
        ts, rest = line.split(" ", 1)
        try:
            t = float(ts)
        except ValueError:
            bad += 1
            continue
        rec = {"t": t}
        for k, v in re.findall(r"(\w+)=(\S+)", rest):
            if k in KEYS:
                try:
                    rec[k] = int(v)
                except ValueError:
                    rec[k] = v          # ERR / 未知
        rows.append(rec)
    rows.sort(key=lambda r: r["t"])
    return rows, bad


def num(rec, key):
    v = rec.get(key)
    return v if isinstance(v, int) else None


def phases(rows, gap=60.0):
    """按 st 变化切相；间隔超过 gap 秒也断开（设备重启/日志中断）。"""
    out = []
    for r in rows:
        st = r.get("st", "?")
        if out and out[-1]["st"] == st and r["t"] - out[-1]["end"] <= gap:
            out[-1]["end"] = r["t"]
            out[-1]["rows"].append(r)
        else:
            out.append({"st": st, "start": r["t"], "end": r["t"], "rows": [r]})
    return [p for p in out if len(p["rows"]) >= 2]


def avg(rows, key):
    vals = [num(r, key) for r in rows]
    vals = [v for v in vals if v is not None]
    return sum(vals) / len(vals) if vals else None


def fmt(v, unit="", scale=1.0, nd=1):
    if v is None:
        return "?"
    return f"{v / scale:.{nd}f}{unit}"


def main():
    ap = argparse.ArgumentParser(description="FGADC 电流/电量标度分析")
    ap.add_argument("log")
    ap.add_argument("--design-mah", type=float, default=None,
                    help="DT 里的 charge-full-design-microamp-hours/1000，例如 4000")
    ap.add_argument("--ref-ua", type=float, default=None,
                    help="外部实测的放电电流（µA，正数），用于反推 CURRENT_LSB_NA")
    ap.add_argument("--lsb-na", type=float, default=158122.0,
                    help="当前驱动里的 MT6351_FGADC_CURRENT_LSB_NA")
    a = ap.parse_args()

    rows, bad = parse(a.log)
    if not rows:
        sys.exit(f"日志里没有可用数据：{a.log}")
    span = rows[-1]["t"] - rows[0]["t"]
    print(f"样本 {len(rows)} 行（坏行 {bad}），跨度 {span / 60:.1f} 分钟")
    err = sum(1 for r in rows for k in KEYS if r.get(k) == "ERR")
    print(f"读失败(ERR) 字段数：{err}")

    print("\n== 分相统计 ==")
    print(f"{'状态':<16}{'时长':>9}{'cap%':>7}{'v(mV)':>8}{'i(mA)':>9}{'car(mAh)':>10}{'ocv(mV)':>9}")
    for p in phases(rows):
        dur = p["end"] - p["start"]
        car = [num(r, "car") for r in p["rows"]]
        car = [c for c in car if c is not None]
        dcar = (car[-1] - car[0]) / 1000.0 if len(car) > 1 else None
        print(f"{p['st']:<16}{dur:8.0f}s{fmt(avg(p['rows'], 'cap')):>7}"
              f"{fmt(avg(p['rows'], 'v'), '', 1000):>8}{fmt(avg(p['rows'], 'i'), '', 1000):>9}"
              f"{(f'{dcar:+.1f}' if dcar is not None else '?'):>10}"
              f"{fmt(avg(p['rows'], 'ocv'), '', 1000):>9}")

    # 放电段：Δcar 与 Δcap 的一致性 → 等效满容量
    print("\n== 放电段核验 ==")
    for p in phases(rows):
        if p["st"] != "Discharging":
            continue
        car = [num(r, "car") for r in p["rows"] if num(r, "car") is not None]
        cap = [num(r, "cap") for r in p["rows"] if num(r, "cap") is not None]
        if len(car) < 2 or len(cap) < 2:
            continue
        dq = abs(car[-1] - car[0]) / 1000.0        # mAh
        dc = abs(cap[-1] - cap[0])                  # %
        dur = p["end"] - p["start"]
        i_avg = avg(p["rows"], "i")
        i_int = abs(i_avg) * dur / 3600 / 1000 if i_avg is not None else None
        print(f"  {dur:6.0f}s  Δcap {dc:5.1f}%  Δcar {dq:6.1f} mAh  "
              f"∫i dt {i_int if i_int is None else round(i_int, 1)} mAh")
        if dc > 0:
            full = dq / (dc / 100.0)
            print(f"    → 由 Δcar/Δcap 反推满容量 {full:.0f} mAh"
                  + (f"（DT 写的 {a.design_mah:.0f} mAh，比值 {full / a.design_mah:.3f}）"
                     if a.design_mah else ""))
        if i_int and dq:
            print(f"    → ∫i dt / Δcar = {i_int / dq:.3f}"
                  f"（≈1 才说明 current_now 与库仑计同一标度；偏离多少就是 LSB 差多少）")

    if a.ref_ua:
        dis = [r for r in rows if r.get("st") == "Discharging"]
        if not dis:
            sys.exit("\n没有 Discharging 数据，无法用 --ref-ua 标定")
        rep = avg(dis, "i")
        if rep is None or rep == 0:
            sys.exit("\n放电段没有可用的 current_now")
        new_lsb = a.lsb_na * (a.ref_ua / abs(rep))
        print("\n== 电流标定 ==")
        print(f"  表报平均 {abs(rep) / 1000:.1f} mA，外部实测 {a.ref_ua / 1000:.1f} mA，"
              f"比值 {a.ref_ua / abs(rep):.4f}")
        print(f"  现在的 LSB_NA  {a.lsb_na:.0f}")
        print(f"  建议改成       {new_lsb:.0f}"
              f"（驱动 sources/linux-gemini/drivers/power/supply/mt6351-fgadc.c，"
              f"是内建，要重编内核并刷 boot.img）")
        print("  改完复测：同条件再跑一遍，表报电流应≈外部实测。")


if __name__ == "__main__":
    main()
