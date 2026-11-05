# tools/gnss-minihost — GNSS 最小主机骨架

协议层已经**用原厂数据验证到字节级**（`minihost.py selftest` 通过）：

```
帧 = AA F0 + stuff(长度头 + ident + 载荷 + 校验) + AA 0F
长度头 = (len(载荷)+4 | seq<<12) 小端；ident 小端 16 位
校验   = (sum(长度头) + sum(载荷)) & 0xffff 小端
stuff  = 0xde -> de e0, 0xaa -> de df
```

校验基准是原厂 `/vendor/bin/mnld` 偏移 `0x365f8` 的真实帧（ident 0xFE08、
106 字节载荷、含一个被转义的 0xaa、校验 0x167a、整帧 117 字节）。
注意那帧是 **MPE 握手帧**，不是 DSP boot 帧——留着只做回归。

## 为什么只写骨架

DSP boot 帧的 ident 与载荷常量还在逆向（`docs/PROGRESS-CN.md` 续十三）。
本骨架把「拼帧 / 转义 / 校验 / 等 ACK / 往 /dev/gnss0 写」全部做好，
常量一填就能跑，不用再改协议代码。

## 用法

```bash
./minihost.py selftest          # 只跑协议自检
./minihost.py frames cfg.txt    # 打印要发的帧（hex）
./minihost.py run cfg.txt --yes # 真发（cfg 每行：ident_hex payload_hex [seq]）
```

设备侧前提：`/dev/gnss0` 存在、`gemini-config` 里 `gnss` 开关已开（或直接
`systemctl start gemini-gnss`）。**不要用 `timeout` 包住读**：被信号打断的
WMT 事务会把 CONSYS 打成 OWNER_ERROR，之后 `open()` 直接 EIO 直到重启。

## `emu.py` —— 在主机上直接执行厂商代码（零硬件）

`pacman -S python-unicorn` 后：

```
$ ./emu.py            # PASS stuff(): 107 字节, 与预期一致
```

它把 stock `libmnl.so` 映射进 unicorn，直接调用厂商的转义循环 `0xb16d0`，
用**原厂 mnld 那帧的 106 字节载荷**当输入，输出 107 字节且 `aa → de df` 正确
—— 和原厂文件里的帧逐字节一致。也就是说**厂商的组帧代码已经可以在主机上当函数库调用**，
不需要设备、不需要 Android 用户态、不需要 32 位 bionic。

下一步（`emu.py run`）：`0xb1800`（填结构体）和 `0xb170c`（组帧发送）会经 `.plt`
调 libc，需要在 `0x5d2c..0x63e8` 注册假实现（memcpy/memset/printf），之后就能
"给任意 ident，让它自己生成字节"，等于把 ident 枚举变成纯主机实验。

## `dsp-sender.c` —— 同步等 ACK 的发送器（下一步的执行体）

真机已验证：`frame(0xfe08, 106字节原厂模板)` 会得到 `0xFE31`，
单个 `frame(0xfe0c, seq+1400B)` 会得到 `0xFE32(seq)`；
但**批量或定时灌分片会被丢**（STP 窗口有限），必须一片一确认 ——
这正是本程序的 `send_acked()`。

```
dsp-sender /dev/gnss0 <libmnl.so> <image_off> <image_len> [seconds]
# MT6797: image_off 2525408, image_len 45064（到下一个版本串为止）
```

交叉编译（B 上没有 python3/编译器）：

```
clang --target=aarch64-linux-gnu --sysroot=out-gemini/rootfs -static -O2 \
      -o dsp-sender tools/gnss-minihost/dsp-sender.c
```

状态：**已写、语法检查通过，尚未在真机跑过**。

### 编译卡点（2026-11-05 实测）

```
clang --target=aarch64-linux-gnu --sysroot=out-gemini/rootfs -fuse-ld=lld ...
  → ld.lld: unable to find library -lgcc / cannot open crtend.o
```

`out-gemini/rootfs` 里有 `usr/lib/libc.a`，但**没有 `libgcc.a` / `crtend*.o`**
（rootfs 是运行镜像，不带 GCC 运行时/启动文件）。两条路：

1. **用项目的 arm64 容器**（最省事，和内核/NextKDE 交叉编译同一套路）：
   `docker run --platform linux/arm64 ... pacman -S gcc` 里 `gcc -static` 编；
2. **全 syscall 版**：`-nostdlib` + `_start` + 手写 `open/read/write/close/select`
   （B 上跑的程序其实只用到这几个），彻底不用 libc/libgcc。
