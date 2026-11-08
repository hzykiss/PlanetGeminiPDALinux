#!/usr/bin/env python3
"""
AW9523 键盘展开器 i2c 直读探针 —— 不经内核驱动，直接验证矩阵电气层。

用法（设备上，先解绑键盘驱动）:
    echo keyboard-matrix > /sys/bus/platform/drivers/matrix-keypad/unbind
    python3 aw9523-i2c-probe.py        # 等按键，然后做延时扫描
    echo keyboard-matrix > /sys/bus/platform/drivers/matrix-keypad/bind

寄存器（i2c-6 @0x5b）: 0x00/0x01 输入, 0x02/0x03 输出,
0x04/0x05 方向(1=输入), 0x06/0x07 中断屏蔽, 0x10 ID, 0x11 GCR。

用途: 分层定位"幽灵键"是电气还是驱动。
- 本脚本按 matrix_keypad 的真实顺序逐列驱动并读行（列=物理低，其余列释放为
  高阻），结果干净 → 矩阵、GPIO、芯片都正常，问题在内核驱动路径；
- 实测（2026-11-09）: 芯片层干净，幽灵只出现在中断模式，根因是
  pinctrl-aw9523 的 regmap 不加锁、irq 线程与键盘扫描并发导致 i2c 事务被撕开。
"""
import subprocess, time, sys
B, A = "6", "0x5b"
IN, OUT, C0, C1 = "0x00", "0x03", "0x04", "0x05"
def g(r):
    o = subprocess.run(["i2cget","-y","-f",B,A,r],capture_output=True,text=True).stdout.strip()
    return int(o,16) if o else 0
def s(r,v):
    subprocess.run(["i2cset","-y","-f",B,A,r,"%#04x"%v],capture_output=True)
def ready():
    # 驱动扫描结束时的空闲态：列 OUT=1(物理高) 但被释放为输入(高阻)，行输入
    s(OUT,0x7f); s(C1,0xff); s(C0,0xff); time.sleep(0.02)
def wait_key(timeout=180):
    s(C0,0xff); s(C1,0x00); s(OUT,0x00)   # 所有列拉低当输出
    t0=time.time()
    while time.time()-t0<timeout:
        if g(IN)!=0xff: return True
        time.sleep(0.2)
    return False
def scan(delay):
    res={}
    for n in range(7):
        bit=1<<n
        s(OUT, 0x7f & ~bit)     # OUT: 该列=0（有效）
        s(C1,  0xff & ~bit)     # CONF: 该列=输出，其它列=输入(高阻)
        if delay: time.sleep(delay)
        res[n]=[g(IN) for _ in range(8)]
        s(OUT, 0x7f); s(C1, 0xff)   # 释放
    return res
print("等待按键...", flush=True)
if not wait_key():
    print("超时"); s(C0,0xff); sys.exit(1)
print("检测到按键", flush=True)
for d in (0, 0.0002, 0.001, 0.002, 0.005, 0.02):
    ready(); res=scan(d)
    print("== 延时 %.1f ms ==" % (d*1000), flush=True)
    for n in sorted(res):
        rr=res[n]; uniq=sorted(set("%#04x"%x for x in rr))
        print("   列%d: 首读=%#04x 唯一值=%s%s" % (n, rr[0], uniq, "  ← 首读异常" if len(uniq)>1 else ""), flush=True)
s(C0,0xff); s(C1,0xff); s(OUT,0x7f)
print("完成", flush=True)
