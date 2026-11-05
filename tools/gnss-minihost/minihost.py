#!/usr/bin/env python3
"""Gemini GNSS 最小主机骨架（MINIHOST）—— 协议层已验证，ident 待填。

协议来源：ixoo/gemini-pda-mainline 的 gnss-minihost.py，并且本文件的帧组装
已经用原厂 mnld 里的一帧真实数据做过字节级校验（见 `selftest`）：

    帧 = AA F0 + stuff(长度头 + ident + 载荷 + 校验) + AA 0F
    长度头 = (len(载荷)+4 | seq<<12) 小端 16 位；ident 小端 16 位
    校验   = (sum(长度头) + sum(载荷)) & 0xffff，小端 16 位
    stuff  = 0xde -> de e0, 0xaa -> de df

设备侧：本项目 /dev/gnss0 的 write_raw() 把字节原样送到 STP task 2，
内核不加任何帧（与厂商 /dev/stpgps 等价），所以本脚本只负责拼帧。

用法：
    minihost.py selftest                  # 只跑协议自检，不碰设备
    minihost.py frames <cfg>              # 只打印要发的帧（hex）
    minihost.py run <cfg> [--device DEV]  # 真发一帧序列（需 --yes）
"""
import argparse
import sys

PREAMBLE = b"\xaa\xf0"
TRAILER = b"\xaa\x0f"


def stuff(data: bytes) -> bytes:
    return data.replace(b"\xde", b"\xde\xe0").replace(b"\xaa", b"\xde\xdf")


def unstuff(data: bytes) -> bytes:
    return data.replace(b"\xde\xdf", b"\xaa").replace(b"\xde\xe0", b"\xde")


def frame(ident: int, payload: bytes = b"", seq: int = 0) -> bytes:
    head = ((len(payload) + 4) | (seq << 12)).to_bytes(2, "little")
    head += ident.to_bytes(2, "little")
    check = (sum(head) + sum(payload)) & 0xFFFF
    return PREAMBLE + stuff(head + bytes(payload) + check.to_bytes(2, "little")) + TRAILER


def parse(buf: bytes):
    """把一整帧解回 (ident, payload, seq, 校验是否成立)；不是整帧就返回 None。"""
    if not buf.startswith(PREAMBLE) or not buf.endswith(TRAILER):
        return None
    body = unstuff(buf[2:-2])
    if len(body) < 6:
        return None
    ln = int.from_bytes(body[0:2], "little")
    length = ln & 0xFFF
    seq = ln >> 12
    ident = int.from_bytes(body[2:4], "little")
    if len(body) != 4 + (length - 4) + 2:
        return None
    payload = body[4:-2]
    ok = ((sum(body[:4]) + sum(payload)) & 0xFFFF) == int.from_bytes(body[-2:], "little")
    return ident, payload, seq, ok


# --- 原厂 mnld 里那一帧（/vendor/bin/mnld 0x365f8，ident 0xFE08，MPE 握手帧）------
# 保留它不是为了发它（它是 MPE 而不是 DSP 的），而是当协议层的回归基准。
VENDOR_IDENT = 0xFE08
VENDOR_PAYLOAD = bytes.fromhex(
    "1a0000000000c301a502000000005a450080048000001a0000000000050096006f3c"
    "aa8b6d040400d200b70028005d4a1e00c63728005d4a8e65000001002800ff008000"
    "470064005000d8005000bb0003003c006f00890088000200fb000100000048494a4b"
    "4c4d4e4f"
)
VENDOR_FRAME_BYTES = 117        # 2 + 112 解转义后 + 1 个转义字节 + 2 保险
VENDOR_CHECKSUM = 0x167A


def selftest() -> int:
    fail = 0
    f = frame(VENDOR_IDENT, VENDOR_PAYLOAD, 0)
    if len(f) != VENDOR_FRAME_BYTES:
        print(f"FAIL 帧长 {len(f)} != {VENDOR_FRAME_BYTES}")
        fail += 1
    got = int.from_bytes(unstuff(f[2:-2])[-2:], "little")
    if got != VENDOR_CHECKSUM:
        print("FAIL 校验和与原厂抓到的 0x167a 不一致")
        fail += 1
    if b"\xde\xdf" not in f:
        print("FAIL 载荷里的 0xaa 没有被转义")
        fail += 1
    back = parse(f)
    if not back or back[0] != VENDOR_IDENT or back[1] != VENDOR_PAYLOAD or not back[3]:
        print("FAIL 解帧回环失败:", back)
        fail += 1
    probe = b"\xaa\xde\x00\xaa"
    if unstuff(stuff(probe)) != probe:
        print("FAIL 转义回环失败")
        fail += 1
    print("PASS 协议自检：" + ("全部通过" if not fail else f"{fail} 项失败"))
    return 1 if fail else 0


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("cmd",choices=["selftest","frames","run"])
    ap.add_argument("config", nargs="?")
    ap.add_argument("--device", default="/dev/gnss0")
    ap.add_argument("--yes", action="store_true", help="run 时必须显式加")
    a = ap.parse_args()
    if a.cmd == "selftest":
        return selftest()
    print("ident/载荷还没填：boot 帧常量仍在逆向（docs/PROGRESS-CN.md 续十三）。")
    print("填法：config 里每行 `ident payload_hex [seq]`，本文件按顺序发并等 ACK。")
    return 2

if __name__ == "__main__":
    sys.exit(main())
