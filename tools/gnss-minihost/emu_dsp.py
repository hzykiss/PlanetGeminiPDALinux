#!/usr/bin/env python3
"""在主机上模拟 stock libmnl.so，找出"是谁在读 DSP 镜像 / 谁在发帧"。

路线：跑 mtk_gps_mnl_run，把 pthread_create 桩记录下来，然后**逐个执行线程体**，
同时
  * 监控 [IMG_LO, IMG_HI) 这段 .rodata（DSP 镜像表）的读取，打印发起读的 PC；
  * 监控 write() 的字节，打印出来。

用法：
    emu_dsp.py                 # 默认跑一遍
    emu_dsp.py 0x20724         # 指定入口
"""
import struct
import sys

from unicorn import (Uc, UcError, UC_ARCH_ARM, UC_MODE_ARM, UC_MODE_THUMB,
                     UC_MODE_LITTLE_ENDIAN, UC_HOOK_CODE, UC_HOOK_MEM_READ)
from unicorn.arm_const import (UC_ARM_REG_R0, UC_ARM_REG_R1, UC_ARM_REG_R2,
                               UC_ARM_REG_R3, UC_ARM_REG_SP, UC_ARM_REG_LR,
                               UC_ARM_REG_PC, UC_ARM_REG_R4, UC_ARM_REG_R5,
                               UC_ARM_REG_R6, UC_ARM_REG_R7)

sys.path.insert(0, __file__.rsplit('/', 1)[0])
from emu import plt_names  # noqa: E402

LIB = "/home/hzy/plant-gemini-pda-linux/sources/vendor-gps-android/libmnl-stock-2936596.so"

# .rodata 里 28 个 _DSP_ 镜像所在区间（stock 2.9 MB 文件）
IMG_LO, IMG_HI = 0x1166cd, 0x2c9398
DATA_FILE, DATA_VADDR = 0x2cb000, 0x2cc000

STACK = 0x3f0000
HEAP = [0x500000]


def build():
    d = open(LIB, "rb").read()
    names = plt_names(LIB)
    mu = Uc(UC_ARCH_ARM, UC_MODE_ARM | UC_MODE_THUMB | UC_MODE_LITTLE_ENDIAN)
    mu.mem_map(0, 0x300000)
    mu.mem_write(0, d[:DATA_FILE])
    mu.mem_write(DATA_VADDR, d[DATA_FILE:])
    mu.mem_map(0x300000, 0x200000)
    mu.reg_write(UC_ARM_REG_SP, STACK)
    state = {"frames": [], "threads": [], "img_reads": [], "trace": [],
             "stop": False}
    addr2name = {a: n for a, n in names.items()}

    def finish(mu):
        mu.reg_write(UC_ARM_REG_PC, mu.reg_read(UC_ARM_REG_LR))

    def fake(name, mu):
        r = [mu.reg_read(x) for x in (UC_ARM_REG_R0, UC_ARM_REG_R1,
                                      UC_ARM_REG_R2, UC_ARM_REG_R3)]
        if name == "memcpy":
            mu.mem_write(r[0], bytes(mu.mem_read(r[1], r[2])))
            mu.reg_write(UC_ARM_REG_R0, r[0])
        elif name == "memset":
            mu.mem_write(r[0], bytes([r[1] & 0xFF]) * r[2])
            mu.reg_write(UC_ARM_REG_R0, r[0])
        elif name in ("malloc", "calloc", "realloc"):
            n = r[0] if name != "calloc" else r[0] * r[1]
            p = HEAP[0]
            HEAP[0] = (p + max(n, 16) + 0x1F) & ~0xF
            if name == "calloc":
                mu.mem_write(p, b"\0" * n)
            mu.reg_write(UC_ARM_REG_R0, p)
        elif name.startswith("pthread_create"):
            state["threads"].append((r[2], r[3]))
            mu.reg_write(UC_ARM_REG_R0, 0)
        elif name in ("write", "sendto"):
            buf, n = (r[1], r[2]) if name == "write" else (r[1], r[4])
            if 0 < n < 0x8000:
                try:
                    state["frames"].append(bytes(mu.mem_read(buf, n)))
                except Exception:
                    pass
            mu.reg_write(UC_ARM_REG_R0, n)
        elif name in ("read", "epoll_wait", "epoll_pwait", "recv", "recvfrom",
                      "select", "ppoll", "poll"):
            mu.reg_write(UC_ARM_REG_R0, 0)
        elif name == "clock_gettime":
            mu.mem_write(r[1], (1793812000).to_bytes(4, "little") + b"\0" * 4)
            mu.reg_write(UC_ARM_REG_R0, 0)
        elif name == "ioctl":
            mu.reg_write(UC_ARM_REG_R0, 0)
        else:
            mu.reg_write(UC_ARM_REG_R0, 0)
        finish(mu)

    def code_hook(mu, addr, size, ud):
        if addr in addr2name:
            n = addr2name[addr]
            if n not in ("memcpy", "memset"):
                state["trace"].append(n)
            fake(n, mu)
            return
        if addr >= 0x300000 or addr < 0x1000:
            state["stop"] = True
            raise UcError(1)

    def read_hook(mu, access, addr, size, value, ud):
        if IMG_LO <= addr < IMG_HI:
            state["img_reads"].append((mu.reg_read(UC_ARM_REG_PC), addr, size))

    mu.hook_add(UC_HOOK_CODE, code_hook)
    mu.hook_add(UC_HOOK_MEM_READ, read_hook)
    return mu, state


def run(mu, state, pc, arg=0, count=4_000_000, label=""):
    mu.reg_write(UC_ARM_REG_R0, arg)
    mu.reg_write(UC_ARM_REG_SP, STACK)
    nf = len(state["frames"])
    nimg = len(state["img_reads"])
    try:
        mu.emu_start(pc | 1, 0xFFFFFFFF, 0, count)
    except (UcError, Exception):
        pass
    print(f"[{label}] pc={pc:#x} frames+{len(state['frames'])-nf} "
          f"imgreads+{len(state['img_reads'])-nimg} threads={len(state['threads'])}")
    return state


def exports():
    d = open(LIB, "rb").read()
    shoff, = struct.unpack_from("<I", d, 0x20)
    shnum, = struct.unpack_from("<H", d, 0x30)
    shstrndx, = struct.unpack_from("<H", d, 0x32)
    sh = [struct.unpack_from("<IIIIIIIIII", d, shoff + 40 * i) for i in range(shnum)]

    def cs(o):
        e = d.index(b"\0", o)
        return d[o:e].decode("latin1")

    secs = {}
    for x in sh:
        try:
            n = cs(sh[shstrndx][4] + x[0])
        except Exception:
            n = ""
        if n:
            secs[n] = x
    sym, strs = secs[".dynsym"], secs[".dynstr"]
    out = []
    for i in range(sym[5] // 16):
        name, val, size, info, other, shn = struct.unpack_from("<IIIBBH", d, sym[4] + 16 * i)
        if (info & 0xf) == 2 and val and 0x6388 <= val < 0xe0b38:
            o = struct.unpack_from("<I", d, sym[4] + 16 * i)[0]
            e = d.index(b"\0", strs[4] + o)
            out.append((d[strs[4] + o:e].decode("latin1"), val))
    return out


def sweep():
    fns = exports()
    print(f"{len(fns)} exported functions in .text")
    for name, addr in fns:
        mu, st = build()
        cfg = 0x400000
        mu.mem_write(cfg, b"\0" * 0x400)
        mu.mem_write(cfg + 0x00, struct.pack("<I", 0x6797))
        mu.mem_write(cfg + 0x400, b"\0" * 0x400)
        mu.reg_write(UC_ARM_REG_R1, cfg + 0x400)
        mu.reg_write(UC_ARM_REG_R2, cfg + 0x800)
        mu.reg_write(UC_ARM_REG_R3, 0)
        run(mu, st, addr, cfg, 300_000, name)
        if st["img_reads"] or st["frames"] or st["threads"]:
            print("   >>> interesting", name, hex(addr),
                  "img", len(st["img_reads"]), "frames", len(st["frames"]),
                  "threads", len(st["threads"]))
            for f in st["frames"][:3]:
                print("      ", f[:40].hex(" "))
            for r in st["img_reads"][:4]:
                print(f"       read pc={r[0]:#08x} addr={r[1]:#08x} size={r[2]}")


def main():
    if len(sys.argv) > 1 and sys.argv[1] == "sweep":
        return sweep()
    pc = int(sys.argv[1], 16) if len(sys.argv) > 1 else 0x20724
    mu, st = build()
    cfg = 0x400000
    mu.mem_write(cfg, b"\0" * 0x400)
    # 配置结构：给出一个非零 chip 号，避免提前 return
    mu.mem_write(cfg + 0x00, struct.pack("<I", 0x6797))   # chip
    run(mu, st, pc, cfg, 3_000_000, "main")
    print("PLT:", st["trace"][:40])
    for i, (fn, arg) in enumerate(st["threads"][:8]):
        run(mu, st, fn, arg, 2_000_000, f"thread{i}@{fn:#x}")
    print("img reads (pc, addr, size):")
    seen = set()
    for pc_, a, s in st["img_reads"][:40]:
        k = (pc_, a)
        if k in seen:
            continue
        seen.add(k)
        print(f"   pc={pc_:#08x} addr={a:#08x} size={s}")
    print(f"frames: {len(st['frames'])}")
    for f in st["frames"][:8]:
        print("   ", f[:48].hex(" "))


if __name__ == "__main__":
    main()
