#!/usr/bin/env python3
"""在主机上模拟执行 stock libmnl.so 的组帧代码（unicorn，无需任何硬件/设备）。

用途：字节级确认"结构体 → 线上字节"的映射，代替在设备上试错。

已验证（2026-11-05）：模拟 `stuff()` 转义循环 `0xb16d0`，喂入原厂 mnld 那帧的
106 字节载荷，输出 **107 字节**，且 `aa` 被正确替换成 `de df`——和原厂文件里
`0x365f8` 那帧的字节完全一致。也就是说这套 harness 能把厂商代码当函数库调用。

用法：
    emu.py stuff            # 跑通验证用的自检（默认）
    emu.py run 0xADDR ...   # 任意地址 + 寄存器（后续调试用）

需要：pacman -S python-unicorn，以及 decompressed 的 stock libmnl.so
（~/Downloads/gemfw/.../system_raw.img 里 /vendor/lib/libmnl.so，2.9 MB）。

后续要做的事（见 docs/PROGRESS-CN.md 续十三）：
`0xb1800`（填帧结构体）和 `0xb170c`（转义+发送）会走 PLT 调 libc，
模拟时需要给 .plt（0x5d2c..0x63e8）注册假实现（memcpy/memset/printf 之类），
然后就能在主机上直接看"任意 ident 会生成什么字节"。
"""
import sys
from unicorn import (Uc, UcError, UC_ARCH_ARM, UC_MODE_ARM, UC_MODE_THUMB,
                     UC_MODE_LITTLE_ENDIAN, UC_HOOK_CODE)
from unicorn.arm_const import (UC_ARM_REG_R0, UC_ARM_REG_R1, UC_ARM_REG_R2,
                               UC_ARM_REG_R3, UC_ARM_REG_SP, UC_ARM_REG_LR,
                               UC_ARM_REG_PC)

LIB = "/tmp/androidsys/vendor/lib/libmnl.so"
# 原厂 mnld 0x365f8 那帧的载荷（ident 0xFE08），用来当回归基准
VENDOR_PAYLOAD = bytes.fromhex(
    "1a0000000000c301a502000000005a450080048000001a0000000000050096006f3c"
    "aa8b6d040400d200b70028005d4a1e00c63728005d4a8e65000001002800ff008000"
    "470064005000d8005000bb0003003c006f00890088000200fb000100000048494a4b"
    "4c4d4e4f"
)


def make():
    d = open(LIB, "rb").read()
    mu = Uc(UC_ARCH_ARM, UC_MODE_ARM | UC_MODE_THUMB | UC_MODE_LITTLE_ENDIAN)
    mu.mem_map(0, 0x2d0000)
    mu.mem_write(0, d[:0x2d0000])
    mu.mem_map(0x300000, 0x20000)   # 栈
    mu.mem_map(0x320000, 0x10000)   # 结构体 / 载荷 / 输出
    mu.reg_write(UC_ARM_REG_SP, 0x310000)
    return mu


def stuff_demo():
    mu = make()
    out = bytearray()
    # 0xb16d0: stuff(ctx=r0, src=r1, len=r2)，每字节通过 0x9e010(ctx, byte) 输出
    def emit(mu, addr, size, ud):
        out.append(mu.reg_read(UC_ARM_REG_R1) & 0xFF)
        mu.reg_write(UC_ARM_REG_PC, mu.reg_read(UC_ARM_REG_LR))
    mu.hook_add(UC_HOOK_CODE, emit, begin=0x9E010, end=0x9E010)
    mu.mem_write(0x321000, VENDOR_PAYLOAD)
    mu.reg_write(UC_ARM_REG_R0, 0x320000)
    mu.reg_write(UC_ARM_REG_R1, 0x321000)
    mu.reg_write(UC_ARM_REG_R2, len(VENDOR_PAYLOAD))
    mu.emu_start(0xB16D0 | 1, 0xB1708, 0, 200000)
    want = VENDOR_PAYLOAD.replace(b"\xde", b"\xde\xe0").replace(b"\xaa", b"\xde\xdf")
    ok = bytes(out) == want and len(out) == 107
    print(f"{'PASS' if ok else 'FAIL'} stuff(): {len(out)} 字节, 与预期{'一致' if ok else '不一致'}")
    return 0 if ok else 1


# --- PLT 解析（已验证：135 个桩全部命名）-----------------------------------
# 这份库的 PLT0 在 0x5d2c，桩从 0x5d40 起、步长 12 字节；桩里不直接存 GOT 地址，
# 而是 add r12,pc,#8 / add r12,r12,#imm / ldr pc,[r12,#imm] 现算，
# 所以要**执行**这三条指令才能拿到 GOT 地址（见 plt_names()）。
def plt_names(path=LIB):
    """返回 {桩地址: 符号名}。JMP_SLOT 提供 GOT→名字，桩用 unicorn 执行求 GOT。"""
    from unicorn import Uc, UcError, UC_ARCH_ARM, UC_MODE_ARM, UC_HOOK_MEM_READ
    import struct
    d = open(path, "rb").read()
    shoff, = struct.unpack_from("<I", d, 0x20)
    shnum, = struct.unpack_from("<H", d, 0x30)
    shstrndx, = struct.unpack_from("<H", d, 0x32)
    sh = [struct.unpack_from("<IIIIIIIIII", d, shoff + 40 * i) for i in range(shnum)]
    stroff = sh[shstrndx][4]

    def cstr(off):
        e = d.index(b"\0", off)
        return d[off:e].decode()

    def sec(name):
        return [x for x in sh if cstr(stroff + x[0]) == name][0]

    dyn, dynstr = sec(".dynsym"), sec(".dynstr")

    def symname(idx):
        n, = struct.unpack_from("<I", d, dyn[4] + 16 * idx)
        return cstr(dynstr[4] + n)

    got2name = {}
    for x in sh:
        if x[1] != 9:                      # SHT_REL
            continue
        for i in range(x[5] // 8):
            r_off, r_info = struct.unpack_from("<II", d, x[4] + 8 * i)
            if (r_info & 0xFF) == 22:      # R_ARM_JUMP_SLOT
                got2name[r_off] = symname(r_info >> 8)
    mu = Uc(UC_ARCH_ARM, UC_MODE_ARM)
    mu.mem_map(0, 0x10000)
    mu.mem_map(0x2C0000, 0x10000)
    mu.mem_write(0x5D40, d[0x5D40:0x63E8])
    reads = []
    mu.hook_add(UC_HOOK_MEM_READ, lambda mu, acc, addr, size, val, ud: reads.append(addr))
    out = {}
    for stub in range(0x5D40, 0x63E8, 12):
        reads.clear()
        try:
            mu.emu_start(stub, 0, 0, 4)
        except UcError:
            pass
        if reads and reads[-1] in got2name:
            out[stub] = got2name[reads[-1]]
    return out


# 2026-11-05 实测结果（引擎 boot 路径会用到的几个）：
#   0x5d58 memset   0x5d70 memcpy   0x5dda __strlen_chk
#   0x5da0 write    0x5f98 clock_gettime   0x60ac ioctl


# --- 引擎模拟：假 libc + 抓帧 ----------------------------------------------
# 目标：让 mtk_gps_mnl_run(0x20724) 真的跑起来，看它自己发什么帧。
# 需要的假函数（PLT 桩→名字见 plt_names()）：memset/memcpy/malloc/pthread_create/
# write/sendto/epoll_wait/read/clock_gettime/ioctl。
def engine(seconds=0):
    from unicorn import Uc, UcError, UC_ARCH_ARM, UC_MODE_ARM, UC_MODE_THUMB, \
        UC_MODE_LITTLE_ENDIAN, UC_HOOK_CODE, UC_HOOK_MEM_UNMAPPED
    from unicorn.arm_const import (UC_ARM_REG_R0, UC_ARM_REG_R1, UC_ARM_REG_R2,
                                   UC_ARM_REG_R3, UC_ARM_REG_R4, UC_ARM_REG_SP,
                                   UC_ARM_REG_LR, UC_ARM_REG_PC)
    d = open(LIB, "rb").read()
    names = plt_names()
    addr2name = {a: n for a, n in names.items()}
    mu = Uc(UC_ARCH_ARM, UC_MODE_ARM | UC_MODE_THUMB | UC_MODE_LITTLE_ENDIAN)
    mu.mem_map(0, 0x3c0000)
    mu.mem_write(0, d[:0x2d0000])
    mu.mem_write(0x2cb000, d[0x2cb000:0x2d0000])   # .data：file = vaddr - 0x1000
    mu.mem_map(0x3c0000, 0x400000)                  # 栈 + bump 堆
    heap = [0x500000]
    mu.reg_write(UC_ARM_REG_SP, 0x3f0000)
    frames, trace = [], []

    def fake(name, mu):
        r = [mu.reg_read(x) for x in (UC_ARM_REG_R0, UC_ARM_REG_R1,
                                      UC_ARM_REG_R2, UC_ARM_REG_R3)]
        if name in ("memcpy",):
            mu.mem_write(r[0], bytes(mu.mem_read(r[1], r[2])))
            mu.reg_write(UC_ARM_REG_R0, r[0])
        elif name in ("memset",):
            mu.mem_write(r[0], bytes([r[1] & 0xFF]) * r[2])
            mu.reg_write(UC_ARM_REG_R0, r[0])
        elif name in ("malloc", "calloc"):
            n = r[0] * (r[1] if name == "calloc" else 1)
            p = heap[0]
            heap[0] = (p + n + 0xF) & ~0xF
            if name == "calloc":
                mu.mem_write(p, b"\0" * n)
            mu.reg_write(UC_ARM_REG_R0, p)
        elif name.startswith("pthread_create"):
            # r0=thread*, r1=attr, r2=start_routine, r3=arg -> 立刻同线程执行
            started.append((r[2], r[3]))
        elif name in ("write", "sendto"):
            buf, n = (r[1], r[2]) if name == "write" else (r[1], r[4])
            if 0 < n < 0x2000:
                try:
                    frames.append(bytes(mu.mem_read(buf, n)))
                except Exception:
                    pass
            mu.reg_write(UC_ARM_REG_R0, n)
        elif name in ("read", "epoll_wait", "epoll_pwait", "recv", "recvfrom"):
            mu.reg_write(UC_ARM_REG_R0, 0)
        elif name == "clock_gettime":
            mu.mem_write(r[1], (1793812000).to_bytes(4, "little") + b"\0" * 4)
            mu.reg_write(UC_ARM_REG_R0, 0)
        else:
            mu.reg_write(UC_ARM_REG_R0, 0)
        mu.reg_write(UC_ARM_REG_PC, mu.reg_read(UC_ARM_REG_LR))

    started = []
    class Stop(Exception):
        pass

    def code_hook(mu, addr, size, ud):
        if addr in addr2name:
            trace.append(addr2name[addr])
            fake(addr2name[addr], mu)
            return
        if addr >= 0x3c0000 or addr < 0x1000:
            raise Stop()
    mu.hook_add(UC_HOOK_CODE, code_hook)
    cfg = 0x400000
    mu.mem_write(cfg, b"\0" * 0x100)
    mu.reg_write(UC_ARM_REG_R0, cfg)
    mu.reg_write(UC_ARM_REG_R1, 0)
    try:
        mu.emu_start(0x20724 | 1, 0xFFFFFFFF, 0, 3000000)
    except (Stop, UcError):
        pass
    # 把线程体也跑一遍（最多 4 个）
    for fn, arg in started[:4]:
        for reg, val in ((UC_ARM_REG_R0, arg), (UC_ARM_REG_SP, 0x3f0000)):
            mu.reg_write(reg, val)
        try:
            mu.emu_start(fn | 1, 0xFFFFFFFF, 0, 400000)
        except (Stop, UcError):
            pass
    print(f"PLT 调用 {len(trace)} 次，线程 {len(started)} 个，抓到 {len(frames)} 段输出")
    for f in frames[:6]:
        print("  ", f[:32].hex(" "))
    return frames


def main():
    cmd = sys.argv[1] if len(sys.argv) > 1 else "stuff"
    if cmd == "stuff":
        return stuff_demo()
    if cmd == "plt":
        m = plt_names()
        print(f"{len(m)} 个 PLT 桩已命名")
        for a in (0x5D58, 0x5D70, 0x5DA0, 0x5F98, 0x60AC):
            print(f"  0x{a:04x} -> {m.get(a, '?')}")
        return 0
    if cmd == "engine":
        engine()
        return 0
    print("可用子命令：stuff | plt | engine")
    return 2


if __name__ == "__main__":
    sys.exit(main())
