#!/usr/bin/env python3
"""Turn a gemini-calib-log capture into an OCV table and an internal-resistance figure.

The logger on the device writes one line per second:

    <epoch> cap=<%> v=<uV> i=<uA> ocv=<uV> car=<count> chg=<uAh> st=<Charging|Discharging|Full>
    ac=<0|1> bl=<backlight> vi=<uV charger side>

Usage:
    fgadc-curve.py /tmp/gemini-calib.log
    fgadc-curve.py log --table          # print only a DTS-ready table

What it derives:

* **Rest OCV** - samples where |i| stayed under REST_UA for at least REST_SEC.
  That is the only place a state of charge can be read straight off the cell.
* **Internal resistance** - median of (ocv - v) / |i| over discharging samples with
  |i| above LOAD_UA.  Device B's DT says 10 mOhm, the pack is two orders of magnitude
  away from that, which is why the percentage follows the terminal voltage.
* **Capacity** - integrates |i| over the discharge, and compares it with the change in
  charge_counter and in the reported percentage, so a mis-scaled coulomb counter shows
  up as a ratio far from 1.
"""

import sys

REST_UA = 50_000
REST_SEC = 120
LOAD_UA = 400_000


def parse(path):
    rows = []
    with open(path, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            parts = line.split()
            if len(parts) < 3:
                continue
            try:
                t = float(parts[0])
            except ValueError:
                continue
            d = {}
            for kv in parts[1:]:
                if "=" in kv:
                    k, v = kv.split("=", 1)
                    d[k] = v
            def num(k):
                try:
                    return float(d.get(k, "nan"))
                except ValueError:
                    return float("nan")
            rows.append({
                "t": t,
                "cap": num("cap"),
                "v": num("v"),
                "i": num("i"),
                "ocv": num("ocv"),
                "car": num("car"),
                "chg": num("chg"),
                "st": d.get("st", "?"),
                "ac": num("ac"),
            })
    return rows


def rests(rows):
    """Return [(t, cap, v, duration)] for runs of near-zero current."""
    out, run = [], []
    for r in rows:
        if abs(r["i"]) < REST_UA:
            run.append(r)
            continue
        if len(run) >= REST_SEC:
            out.append((run[-1]["t"], run[-1]["cap"], run[-1]["v"], len(run)))
        run = []
    if len(run) >= REST_SEC:
        out.append((run[-1]["t"], run[-1]["cap"], run[-1]["v"], len(run)))
    return out


def resistance(rows):
    samples = []
    for r in rows:
        if r["st"] != "Discharging" or abs(r["i"]) < LOAD_UA:
            continue
        if r["ocv"] <= 0 or r["v"] <= 0:
            continue
        samples.append((r["ocv"] - r["v"]) / abs(r["i"]) * 1000.0)  # mOhm
    if not samples:
        return None
    samples.sort()
    return samples[len(samples) // 2]


def discharge_charge(rows):
    """Integrate |i| dt over the discharge and compare with the counters."""
    tot = 0.0
    prev = None
    car0 = car1 = cap0 = cap1 = None
    for r in rows:
        if r["st"] != "Discharging":
            prev = None
            continue
        if prev is not None:
            dt = r["t"] - prev["t"]
            if 0 < dt < 5:
                tot += (abs(r["i"]) + abs(prev["i"])) / 2 * dt
        else:
            car0, cap0 = r["car"], r["cap"]
        car1, cap1 = r["car"], r["cap"]
        prev = r
    return {
        "mah": tot / 3.6e9,
        "car": None if car0 is None else car1 - car0,
        "cap": None if cap0 is None else cap0 - cap1,
    }


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("-")]
    if not args:
        print(__doc__)
        return 2
    rows = parse(args[0])
    if not rows:
        print("没有解析到任何样本")
        return 1

    t0, t1 = rows[0]["t"], rows[-1]["t"]
    print("样本 %d 条，时长 %.1f 分钟（%.2f → %.2f）" % (len(rows), (t1 - t0) / 60, t0, t1))
    print("状态分布: " + ", ".join(
        "%s %d" % (s, sum(1 for r in rows if r["st"] == s))
        for s in sorted({r["st"] for r in rows})))

    if "-t" in sys.argv or "--table" in sys.argv:
        for _, cap, v, dur in rests(rows):
            print("  %5.0f%%  %7.3f V  （静置 %ds）" % (cap, v / 1e6, dur))
        return 0

    r_all = resistance(rows)
    print("\n内阻（放电中位数）: %s" % ("--" if r_all is None else "%.0f mOhm" % r_all))

    d = discharge_charge(rows)
    print("放电积分: %.0f mAh（库仑计 %s，百分比变化 %s）" % (
        d["mah"],
        "--" if d["car"] is None else "%.0f counts" % d["car"],
        "--" if d["cap"] is None else "%.0f%%" % d["cap"]))
    if d["car"] not in (None, 0) and d["mah"] > 0:
        print("  1 count = %.3f mAh（DT car_lsb_nah_x100=251 对应 0.251 uAh/count * 1.15 调整）"
              % (d["mah"] / abs(d["car"]) * 1000))
    if d["cap"] not in (None, 0) and d["mah"] > 0:
        print("  100%% ≈ %.0f mAh（按此放电段推算）" % (d["mah"] / abs(d["cap"]) * 100))

    print("\n静置 OCV 表（按百分比排序，可直接抄进 DTS 的 capacity-model）:")
    pts = [(cap, v / 1e6) for _, cap, v, _ in rests(rows)]
    pts.sort()
    if not pts:
        print("  （这次记录里没有 >= %ds 的静置段）" % REST_SEC)
    for cap, v in pts:
        print("  %5.0f%%  %.3f V" % (cap, v))

    vs = [r["v"] for r in rows if r["st"] == "Discharging" and r["v"] > 2_500_000]
    if vs:
        print("\n放电终端电压: 最低 %.3f V / 最高 %.3f V" % (min(vs) / 1e6, max(vs) / 1e6))
    return 0


if __name__ == "__main__":
    sys.exit(main())
