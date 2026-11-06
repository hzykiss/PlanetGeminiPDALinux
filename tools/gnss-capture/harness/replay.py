#!/usr/bin/env python3
"""在真 DSP 上重放 mnld+libmnl 抓到的真实序列：
header(106B, byte22=28) → 28 个 1400 字节分片 → 8 条 0xFE05 setup → 1 Hz 流。
用法: dsp_replay.py <libmnl> <img_off> <img_len> <seconds> [--noboot]"""
import os, select, struct, sys, time

DEV="/dev/gnss0"
HDR=bytes.fromhex("1a0000000000c301a502000000008c4c0080048000001c000000000005009d006f3c8889a2040000dc00c10028005c4a1e00c53728005c4a8f65000000002800ff008000470064005000d8005000bb0003003c006f00890088000200fb000100000048494a4b4c4d4e4f")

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
def scratch(b):  # DSP→host 的测量帧要 ror3 + xor 0x59
    return bytes((((x>>3)|((x&7)<<5))^0x59) for x in b)

fd=os.open(DEV, os.O_RDWR)
buf=b""
def rx(timeout):
    global buf
    end=time.time()+timeout
    while time.time()<end:
        r,_,_=select.select([fd],[],[],min(0.2,end-time.time()))
        if not r: continue
        try: d=os.read(fd,65536)
        except OSError: return None
        if not d: continue
        buf+=d
        while True:
            i=buf.find(b"\xaa\xf0")
            if i<0: break
            j=buf.find(b"\xaa\x0f",i+2)
            if j<0: break
            raw=buf[i:j+2]; buf=buf[j+2:]
            body=unstuff(raw[2:-2])
            if len(body)<8: continue
            hlen,ident=struct.unpack_from("<HH",body,0)
            pl=body[4:-2]
            yield ident,pl
    return
def write_frame(ident,payload):
    f=frame(ident,payload)
    off=0
    end=time.time()+2
    while off<len(f):
        try:
            n=os.write(fd,f[off:])
            off+=n
        except OSError as e:
            if time.time()>end: raise
            time.sleep(0.01)

lib,off,ilen,secs=sys.argv[1],int(sys.argv[2]),int(sys.argv[3]),int(sys.argv[4])
noboot="--noboot" in sys.argv
img=open(lib,"rb").read()[off:off+ilen]
log=open("/tmp/replay.log","w",buffering=1)
def L(s): log.write("%.3f %s\n"%(time.time()%100000,s))

if not noboot:
    # 先读掉残留
    for _ in rx(0.5): pass
    write_frame(0xfe08,HDR); L("tx header")
    got=False
    for ident,pl in rx(3.0):
        L("rx %04x %s"%(ident,pl.hex()))
        if ident==0xfe31: got=True; break
    if not got: L("!! 头没有回 ack"); os.close(fd); sys.exit(4)
    seq=1; n=0
    while n<ilen:
        part=img[n:n+1400]; n+=len(part)
        for attempt in range(6):
            write_frame(0xfe0c,struct.pack("<H",seq)+part)
            ok=False
            for ident,pl in rx(0.2*(2**attempt)):
                if ident==0xfe32 and pl[:2]==struct.pack("<H",seq): ok=True; break
                L("rx %04x %s"%(ident,pl.hex()))
            if ok: break
        if not ok: L("!! 分片 %d 没有 ack"%seq)
        seq+=1
    L("image sent: %d 分片"% (seq-1))
    # 8 条 setup（按抓包顺序，第一条后停一下等 DSP）
    setup=[bytes.fromhex(x) for x in ("3200000100","0a0000000000000000","3200000000","3600000000",
                                      "2a00000000","3400000100","0f0000e803","1500000200")]
    for k,s in enumerate(setup):
        write_frame(0xfe05,s); L("tx setup %d %s"%(k,s.hex()))
        if k==0: time.sleep(3.0)
        for ident,pl in rx(0.25): L("rx %04x %s"%(ident,pl.hex()))
    time.sleep(0.5)

t0=time.time(); tick=0
first=True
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
    for ident,pl in rx(0.9):
        L("rx %04x len=%d %s | scr=%s"%(ident,len(pl),pl.hex()[:80],scratch(pl)[:40].hex()))
write_frame(0xfe05,bytes.fromhex("0400")); L("stop sent")
os.close(fd)
L("done")
