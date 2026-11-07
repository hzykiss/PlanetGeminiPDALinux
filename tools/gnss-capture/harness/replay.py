#!/usr/bin/env python3
"""在真机 /dev/gnss0（或 Gemian 的 /dev/stpgps）上重放厂商主机序列：
   header(106B) -> N 个 1400 字节分片 -> 8 条 0xFE05 setup -> 每秒帧。
收包用独立读线程（厂商驱动的 poll 不可靠，select 说可读时 read 会永久阻塞）。

默认 header 是 **2026-11-07 在真机 Gemian 上抓到的那个**（byte15=0x78 120 页 / byte22=44 分片），
配套镜像在 Gemian 的 libmnl 里：偏移 2008669、长度 61440。
用这一对在本项目内核上重放，DSP 才会真正跑起来（产 0xFE28/0xFE29/0xFE2C/0xFE30/0xFE37）。
其他厂商对（如 FOTA6 的 0xFE08 len=106 byte22=0x1c）只会 ACK 分片、之后完全静默。

用法: DEV=/dev/gnss0 replay.py <image_file> <off> <len> <secs> [--noboot]，但收包改成独立读线程 + 队列。
原因：厂商 /dev/stpgps 的 poll 不可靠，select 说可读时 read 会永久阻塞
（ixoo 的 minihost 也是因为这个才开读线程）。
用法: DEV=/dev/stpgps replay4.py <image_file> <off> <len> <secs> [--noboot]"""
import os, queue, struct, sys, threading, time

DEV=os.environ.get("DEV","/dev/gnss0")
HDR=bytes.fromhex(os.environ.get("HDR","1a0000000000c301a502000000000078008004807b002c000000000005009d006f3c8889a2040000dc00c10028005c4a1e00c53728005c4a8f65070000002800ff008000470064005000d8005000bb0003003c006f00890088000200fb000100000048494a4b4c4d4e4f"))

def stuff(p):
    o=bytearray()
    for b in p:
        if b==0xde: o+=b"\xde\xe0"
        elif b==0xaa: o+=b"\xde\xdf"
        else: o.append(b)
    return bytes(o)
def frame(ident,payload):
    h=struct.pack("<HH",(len(payload)+4)&0x0fff,ident)
    return b"\xaa\xf0"+stuff(h)+stuff(payload)+struct.pack("<H",(sum(h)+sum(payload))&0xffff)+b"\xaa\x0f"
def unstuff(b):
    o=bytearray(); i=0
    while i<len(b):
        if b[i]==0xde and i+1<len(b): o.append(0xaa if b[i+1]==0xdf else 0xde); i+=2
        else: o.append(b[i]); i+=1
    return bytes(o)
def scratch(b):
    return bytes((((x>>3)|((x&7)<<5))^0x59) for x in b)

q=queue.Queue()
fd=os.open(DEV, os.O_RDWR)
def reader():
    buf=b""
    while True:
        try: d=os.read(fd,8192)
        except OSError: time.sleep(0.05); continue
        if not d: continue
        buf+=d
        while True:
            i=buf.find(b"\xaa\xf0")
            if i<0: break
            j=buf.find(b"\xaa\x0f",i+2)
            if j<0: break
            raw=buf[i:j+2]; buf=buf[j+2:]
            body=unstuff(raw[2:-2])
            if len(body)>=8:
                q.put((struct.unpack_from("<H",body,2)[0], body[4:-2]))
th=threading.Thread(target=reader); th.daemon=True; th.start()

def write_frame(ident,payload):
    f=frame(ident,payload); off=0; end=time.time()+2
    while off<len(f):
        try: off+=os.write(fd,f[off:])
        except OSError:
            if time.time()>end: raise
            time.sleep(0.01)

lib,off,ilen,secs=sys.argv[1],int(sys.argv[2]),int(sys.argv[3]),int(sys.argv[4])
noboot="--noboot" in sys.argv
img=open(lib,"rb").read()[off:off+ilen]
log=open(os.environ.get("LOG","/tmp/replay4.log"),"w",buffering=1,encoding="utf-8",errors="replace")
def L(s): log.write("%.3f %s\n"%(time.time()%100000,s))
def drain(t):
    end=time.time()+t; got=[]
    while time.time()<end:
        try: got.append(q.get(timeout=max(0.02,end-time.time())))
        except queue.Empty: break
    return got
def wait_for(pred, timeout):
    end=time.time()+timeout
    while time.time()<end:
        try: item=q.get(timeout=max(0.02,end-time.time()))
        except queue.Empty: break
        if pred(item): return item
        L("rx %04x %s"%(item[0],item[1].hex()))
    return None

if not noboot:
    drain(0.5)
    write_frame(0xfe08,HDR); L("tx header")
    r=wait_for(lambda x:x[0]==0xfe31, 5.0)
    if not r: L("!! no 0xFE31"); os._exit(4)
    L("rx fe31 ok")
    seq=1; n=0; bad=0
    while n<ilen:
        part=img[n:n+1400]; n+=len(part)
        ok=False
        for attempt in range(6):
            write_frame(0xfe0c,struct.pack("<H",seq)+part)
            r=wait_for(lambda x: x[0]==0xfe32 and x[1][:2]==struct.pack("<H",seq), 0.2*(2**attempt))
            if r: ok=True; break
        if not ok: L("!! fragment %d no ack"%seq); bad+=1
        seq+=1
    L("image sent: %d fragments, %d without ack"%(seq-1,bad))
    setup=[bytes.fromhex(x) for x in ("3200000100","0a0000000000000000","3200000000","3600000000",
                                      "2a00000000","3400000100","0f0000e803","1500000200")]
    for k,s in enumerate(setup):
        write_frame(0xfe05,s); L("tx setup %d %s"%(k,s.hex()))
        if k==0: time.sleep(3.0)
        for ident,pl in drain(0.25): L("rx %04x %s"%(ident,pl.hex()))
    time.sleep(0.5)

t0=time.time(); tick=0; first=True
while time.time()-t0<secs:
    ms=int((time.time()*1000)%65536)
    write_frame(0xfe00,struct.pack("<HH",0,ms))
    write_frame(0xfe01,bytes.fromhex("00000000ed2400000000000100abdc0000"))
    write_frame(0xfe03,bytes.fromhex("0000"))
    write_frame(0xfe03,bytes.fromhex("012001010e011d011701020115010b0110011c0105011401160112010601130107010901190108010d011e010a01030104011b011a0118010f0111010301"))
    if first:
        write_frame(0xfe04,b"\xff"*28); first=False
    write_frame(0xfe08,bytes.fromhex("060010a8e803ffffffff"))
    write_frame(0xfe08,bytes.fromhex("10001000"))
    write_frame(0xfe05,b"\x29\x00")
    write_frame(0xfe08,bytes.fromhex("1800"))
    tick+=1; L("tick %d tx"%tick)
    for ident,pl in drain(0.85):
        L("rx %04x len=%d %s | scr=%s"%(ident,len(pl),pl.hex()[:80],scratch(pl)[:40].hex()))
write_frame(0xfe05,bytes.fromhex("0400")); L("stop sent"); os._exit(0)
