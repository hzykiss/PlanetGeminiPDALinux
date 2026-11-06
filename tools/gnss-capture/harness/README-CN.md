# GNSS：在 qemu-arm 里跑真 mnld，用假 DSP 抓包（2026-11-07 跑通）

目的：把厂商**真正**发给 DSP 的东西（boot header 的全部字段、镜像字节、8 条 `0xFE05`
setup 参数、每秒帧）抓下来，不依赖 Gemini 硬件、也不需要 SP Flash。
之所以要这样：libmnl 里没有静态帧模板（帧全是运行时拼的），mnld 的 106 字节模板是死的、
字段还是错的（它描述的是 35328 字节 / 26 分片，真实的是 38912 字节 / 28 分片）。

## 一、四个必须踩到的坑（不看会白折腾一晚上）

1. **32 位 bionic 只接受 pid ≤ 65535**
   `Limited by the size of pthread_mutex_t, 32 bit bionic libc only accepts pid <= 65535`
   → 宿主 pid 一超过 65535，mnld 直接 SIGABRT。**必须放进 PID 命名空间**：
   `unshare -pfm --mount-proc=$B/proc chroot $B /qemu-arm-static ...`。
   这一条是之前"mnld 在 qemu 里起不来 / preload 不生效"的真正原因。
2. **抽象 socket 的地址长度是 110，不是 108**
   mnld 用 `bind(len=sizeof(sockaddr_un)=110)`，内核按 **长度+字节** 匹配。
   ixoo 文档里的 108 字节写法永远 `ECONNREFUSED`（这也是设备上 hal-send.py 一直失败的原因）。
   python 的 socket 模块拒绝 >108，所以要用 `harness/hal_send.c`（C，110 字节）发。
3. **`/dev/stpgps` 不能长得像 tty**
   mnld 会 `TCGETS`：成功就认定是串口，走 NMEA 分支，AA F0 协议那条路虽然还会跑但会被搅乱。
   socket 文件又 `open()` 不了（ENXIO）。所以要用 `libspy.c` 这个 LD_PRELOAD 垫片把
   `open/openat/__open_2/__openat_2` 里的 `/dev/stpgps` 换成连到我们 unix socket 的 fd。
   注意 mnld 实际导入的是 **`__open_2`**（fortify 版），只拦 `open` 是拦不到的。
4. **LD_PRELOAD 的库必须放在命名空间搜索路径里**
   `/system/etc/ld.config.txt` 的 default namespace 只有 `/system/${LIB}` 和 `/vendor/${LIB}`，
   放在 `/tmp` 或 `/lib` 会被静默忽略（映射都没建立）。放进 `/system/vendor/lib/` 才行。
   为了能写这个目录：`mount -t overlay overlay -o lowerdir=<system.img挂载点>,upperdir=...,workdir=...`，
   别用 tmpfs 盖 `/system/lib`——`/` 是 shared 传播，会把宿主看到的镜像也盖掉。

顺带：mnld 要靠 `hal2mnl` 的 `{1,0x65}`(init) + `{1,0x66}`(start) 触发；抓到帧的前提是
它已经把 `/data/agps_supl`、`/data/misc/gps` 之类目录建好，绑定 socket 大约要 8-15 秒。

## 二、跑一遍的步骤

```bash
# 0) 需要一个可写的 /system：下面用 FOTA6 的 system.img（/mnt/anda）做 lowerdir
B=/tmp/broot
sudo mkdir -p $B/{proc,dev,data,tmp,system,socket} /tmp/upper /tmp/work
sudo mount -t overlay overlay -o lowerdir=/mnt/anda,upperdir=/tmp/upper,workdir=/tmp/work $B/system
sudo mount -t proc proc $B/proc
sudo mount --rbind /dev $B/dev && sudo mount --make-rslave $B/dev
sudo cp /usr/bin/qemu-arm-static $B/qemu-arm-static
sudo mkdir -p $B/system/vendor/lib $B/data/misc/gps $B/data/agps_supl $B/data/nvram
clang --target=armv7-linux-gnueabi -shared -fPIC -nostdlib -O2 -ffreestanding \
      -fno-builtin -fno-stack-protector -fuse-ld=lld -o /tmp/libspy.so ../libspy.c
sudo cp /tmp/libspy.so $B/system/vendor/lib/libspy.so
cc -O2 -o /tmp/hal_send harness/hal_send.c

# 1) 起 mnld（PID 命名空间 + preload），等它 bind hal2mnl
sudo env ANDROID_ROOT=/system ANDROID_DATA=/data \
     LD_LIBRARY_PATH=/system/vendor/lib:/system/lib \
     LD_PRELOAD=/system/vendor/lib/libspy.so \
     unshare -pfm --mount-proc=$B/proc chroot $B /qemu-arm-static /system/vendor/bin/mnld &
sleep 15; grep -c mtk_hal2mnl /proc/net/unix      # 应该是 1

# 2) 触发 init + start（注意用 110 长度）
/tmp/hal_send mtk_hal2mnl 110 0x65; sleep 2; /tmp/hal_send mtk_hal2mnl 110 0x66
```

假 DSP 那一侧（本目录的 python 驱动，见 `capture-fota6-frames.txt` 的注释）要做的只有：
接受连接、解析 `aa f0 … aa 0f`、对 `0xFE08` 回 `0xFE31`、对 `0xFE0C` 回 `0xFE32` + 原样回 seq；
mnld 发完第一条 `0xFE05` 后会**等 DSP 先说话**，这时补一条 `0xFE2C`（54 字节，内容无所谓）
它就会把余下 7 条 setup 和每秒帧全部发出来。

## 三、抓到的东西（见 `capture-fota6-frames.txt`）

* 真实 boot header（106 字节）：byte22 = `0x1c` = 28 分片，byte15 = `0x4c` = 76 页
  → 76×512+8 = 38920 字节，`ceil(38920/1400)` = 28 ✓（静态模板里的 0x45/0x1a 描述的是别的镜像）
* 镜像：`libmnl-stock-2936596.so` **偏移 2209901，长度 39192**（28×1400 送完，最后一片 1392），
  sha256 `a1ac858fd29efacbb299ef11ff77cf9295eea3add3af808d28eaf9848a…`
  —— **不是** 之前一直猜的 2525408 / 45064；那个偏移处的数据虽然也在 libmnl 里，但 mnld 根本不用它
* 8 条 setup（`0xFE05`，实际参数）：
  `32 00 00 01 00` / `0a 00 00 00 00 00 00 00 00` / `32 00 00 00 00` / `36 00 00 00 00` /
  `2a 00 00 00 00` / `34 00 00 01 00` / `0f 00 00 e8 03` / `15 00 00 02 00`
* 每秒：`fe00`(4B 毫秒) `fe01`(17B 状态) `fe03`(2B 空表) `fe03`(66B 卫星表) `fe04`(28×ff，仅首秒)
  `fe08`(10B `060010a8e803ffffffff`) `fe08`(4B `10001000`) `fe05 2900` `fe08`(2B `1800`)

## 四、用这些字节在真 DSP 上重放的结果

`harness/replay.py` 在设备 A 上按上面的字节原样重放（header → 28 分片 → 8 条 setup → 1 Hz 流）：

```
tx header → rx fe31 ✓
28 个分片全部 fe32 ✓（0.23 秒）
8 条 setup → 没有任何回应
23 个 1 Hz tick → 依旧没有任何 DSP 帧
```

**结论**：主机侧现在与厂商完全逐字节一致，DSP 仍然不开口 —— 说明剩下的差距在
**内核/固件侧**（CONSYS/WMT 上电、ROM patch、AFE/co-clock、DSP 镜像加载位置等），
不再是协议问题。下一步应该拿 Gemian 那一对（mnld 171228 + libmnl 2411928）做同样的抓包，
对比它选的镜像/头部字段是否不同。
