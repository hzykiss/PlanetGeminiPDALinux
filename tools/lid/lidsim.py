#!/usr/bin/env python3
"""用 uinput 造一个 "Lid Switch" 设备模拟合盖/开盖（测试用）。

用法: lidsim.py closed|opened [hold秒=12]
设备保持 hold 秒；期间每 3 秒重发一次 SW 事件（守护进程是 5 秒一轮枚举，
早发的事件会错过）。到期销毁，内核把 SW_LID 复位成"开"。
"""
import fcntl, struct, sys, time

UI_SET_EVBIT = 0x40045564
UI_SET_SWBIT = 0x4004556d
UI_DEV_SETUP = 0x405c5503
UI_DEV_CREATE = 0x5501
UI_DEV_DESTROY = 0x5502
EV_SW, EV_SYN, SW_LID = 0x05, 0x00, 0x00

def ev(t, c, v):
    return struct.pack("=qqHHi", 0, 0, t, c, v)

state = sys.argv[1] if len(sys.argv) > 1 else "closed"
hold = float(sys.argv[2]) if len(sys.argv) > 2 else 12.0
val = 1 if state == "closed" else 0

fd = open("/dev/uinput", "wb", buffering=0)
fcntl.ioctl(fd, UI_SET_EVBIT, EV_SW)
fcntl.ioctl(fd, UI_SET_SWBIT, SW_LID)
fcntl.ioctl(fd, UI_DEV_SETUP, struct.pack("=HHHH80sI", 0x19, 1, 1, 1, b"Lid Switch (sim)\0", 0))
fcntl.ioctl(fd, UI_DEV_CREATE)
# 注意：内核只在"状态发生变化"时才把 SW 事件送给客户端，所以每轮先发相反值再发目标值，
# 否则写入会被静默吞掉（这台内核上第一次测试就是这样：logind 只看到一次，晚打开的
# 读端一条都收不到）。
flip = ev(EV_SW, SW_LID, 1 - val) + ev(EV_SYN, 0, 0)
msg = ev(EV_SW, SW_LID, val) + ev(EV_SYN, 0, 0)
print("simulated lid %s (hold %.0fs)" % (state, hold), flush=True)
t0 = time.time()
while time.time() - t0 < hold:
    fd.write(flip)
    time.sleep(0.2)
    fd.write(msg)
    time.sleep(2.8)
fcntl.ioctl(fd, UI_DEV_DESTROY)
fd.close()
