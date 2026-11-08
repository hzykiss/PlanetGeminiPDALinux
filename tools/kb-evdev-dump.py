#!/usr/bin/env python3
"""
矩阵键盘 evdev 抓包器 —— 判断"多报幽灵键"这类问题用。

用法（设备上）:
    python3 kb-evdev-dump.py /dev/input/event2 120     # 抓 120 秒

输出 /tmp/kb.log，每行 DOWN/UP <键名> held=<当前同时按住的键>。
末行 END events=N maxheld=M。

为什么不用 evtest: evtest 在本机 stdin 给 /dev/null 时会打印完能力列表就退出，
抓不到事件；keyd monitor 只能看到层处理后的结果。这个脚本直接读 24 字节
input_event（arm64: timeval 16 + type 2 + code 2 + value 4）。

判据: 正常打字 maxheld 应为 1（Shift+字母/符号为 2）。中断模式下按一个键
maxheld 会变成 2，且多出来的是"同一列、行号等于列号"的幽灵键 —— 见
docs/PROGRESS-CN.md 2026-11-09 那节。
"""
import struct, time, sys, os, select
RT={1:'ESC',2:'1',3:'2',4:'3',5:'4',6:'5',7:'6',8:'7',9:'8',10:'9',11:'0',14:'BS',15:'TAB',
    16:'q',17:'w',18:'e',19:'r',20:'t',21:'y',22:'u',23:'i',24:'o',25:'p',28:'ENTER',
    30:'a',31:'s',32:'d',33:'f',34:'g',35:'h',36:'j',37:'k',38:'l',42:'LSHIFT',
    44:'z',45:'x',46:'c',47:'v',48:'b',49:'n',50:'m',51:',',52:'.',57:'SPACE'}
dev=sys.argv[1] if len(sys.argv)>1 else '/dev/input/event2'
dur=float(sys.argv[2]) if len(sys.argv)>2 else 120
fd=os.open(dev, os.O_RDONLY|os.O_NONBLOCK)
t0=time.time(); out=open('/tmp/kb.log','w')
out.write("START\n"); out.flush()
held=[]; maxheld=0; n=0
while time.time()-t0<dur:
    r,_,_=select.select([fd],[],[],0.2)
    if not r: continue
    try: data=os.read(fd,24*64)
    except BlockingIOError: continue
    for off in range(0,len(data)-23,24):
        sec,usec,typ,code,val=struct.unpack_from('=qqHHi',data,off)
        if typ!=1: continue
        n+=1
        nm=RT.get(code,'KEY%d'%code)
        if val==1:
            held.append(nm); maxheld=max(maxheld,len(held))
            out.write("DOWN %s held=%s\n"%(nm,','.join(held)))
        elif val==0:
            if nm in held: held.remove(nm)
            out.write("UP   %s\n"%nm)
        else:
            out.write("REP  %s\n"%nm)
        out.flush()
out.write("END events=%d maxheld=%d\n"%(n,maxheld)); out.close()
