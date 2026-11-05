# 刷 Android 抓 GPS、再还原 Linux —— 运行手册

目标：让设备短暂跑原厂 Android 8.1，把 `mnld`→GPS DSP 的 MNL 初始化报文抓下来
（Linux 侧 mainline 驱动已经证明：STP 通道、WMT func_on、AFE、固件、NV 全部正常，
但 DSP 对任何探测都零字节回应，缺的只有这套握手内容）。

---

## 结论先说：**人不在家时不要做**

三个硬约束，任何一条都足以让远程操作变成"砖到回家"：

1. **原厂镜像是 `user` 版，adb 不可用（无人值守下）**
   `system.img:/build.prop` 里 `ro.build.type=user`、`ro.sys.usb.storage.type=mtp`，
   没有 `ro.adb.secure=0`（默认 1）→ adb 首次连接必须**在屏幕上点"允许 USB 调试"**；
   USB 调试默认关。而 Gemini 没有键鼠能让远端点那个框。
   GPS 触发器也在最后面：唯一现成的是 `/app/YGPS`（MTK 工程模式），同样要靠 adb 启动。
2. **刷 Android 会重写分区表，Linux 根分区整块消失**
   原厂 scatter（`Gemini_Android.txt`，本身就是 SPFT 散列表）：

   | | Android | 现在（Linux） |
   |---|---|---|
   | system | 2560 M | 16 M |
   | cache | 432 M | 432 M |
   | userdata | 3072 M | 16 M |
   | linux 根 | — | **57.5 G (p29)** |
   | boot2/boot3 | — | 16 M × 2 |

   刷之前 pgpt 会被改掉，`mmcblk0p29`（根文件系统、SSH host key、nvdata 之外的
   一切用户数据）直接没了。早期分区（含 `nvdata` 32 M）偏移不变，NVRAM 不受影响。
3. **还原需要设备重新进 preloader，而这只能靠一次真正的重启**
   Linux 侧的套路是"先起 SPFT，再 `ssh reboot`"。Android 里没有 ssh、没有 adb 就无法
   重启 → `authorized 0/1` 只能让 USB 重新枚举，**不会重启 SoC**。
   所以一旦 Android 起来后 adb 又不通，设备就只能等人到家长按电源键。

**因此**：`backup-all.sh`、`flash-package.sh`、还原包都已经准备好（见下），
但**破坏性步骤（第 3 步起）请在你能摸到设备时再跑**，全程 30–45 分钟。

---

## 已准备好的东西

| 文件 | 作用 |
|---|---|
| `tools/android-capture/backup-all.sh <ip>` | 刷前把每个分区整份 dd 回主机（跳过 57.5 G 根分区，可 `--include-linux`），带 md5 校验清单 |
| `tools/android-capture/flash-package.sh <scatter> <dir> [--reboot ip]` | 用 SPFT 控制台刷**整包**（含 pgpt）——`scripts/81-spft-flash.sh` 只能刷单分区，整包必须用这个 |
| `tools/android-capture/capture-android.sh <ip>` | adb 侧抓取：logcat 全量 + 启动 YGPS + `dmesg`（需 root，取不到就跳过） |

原厂包：`~/Downloads/gem_x27.zip`（1.35 GB，20 个文件，含 `Gemini_Android.txt` 散列表 +
全部镜像）。已解出的 `system_raw.img` 在 `~/Downloads/gemfw/.../`。
Linux 还原包：`out-gemini/gemini-archlinux-x25-wifi-spflash.zip`（或
`-nextkde.zip`），解开的目录 `out-gemini/archlinux-x25-spflash-package/` 里就有
`MT6797_Android_scatter_x25_x27_LinuxOnly_ARCH.txt` + `gemini-archlinux-p22/p29/p32.img`。

---

## 在家时的执行顺序

### 0) （可选但推荐）顺手把 GPS NV 项再确认一次
`nvdata` 是 ext4，GPS 项 `/APCFG/APRDEB/GPS` 只有 54 字节
（`"/dev/stpgps"` + 26 MHz TCXO），已备份 `sources/vendor-nvdata/nvdata.img`。

### 1) 刷前备份
```bash
tools/android-capture/backup-all.sh 10.15.20.83
# 产物 out-gemini/backup-10_15_20_83-<时间戳>/<分区>.img + manifest.txt(md5 校验)
```

### 2) 解 Android 包到工作目录
```bash
mkdir -p ~/android-flash && cd ~/android-flash
unzip -o ~/Downloads/gem_x27.zip
cd Gemini_x25_x27_FOTA6_06052019        # 里面就是 Gemini_Android.txt + 全部镜像
```

### 3) 刷 Android（⚠️ 破坏性：pgpt 重写，Linux 根分区消失）
```bash
cd /home/hzy/plant-gemini-pda-linux
tools/android-capture/flash-package.sh \
  ~/android-flash/Gemini_x25_x27_FOTA6_06052019/Gemini_Android.txt \
  ~/android-flash/Gemini_x25_x27_FOTA6_06052019 \
  --reboot 10.15.20.83
```
刷完设备停在刷机模式，需要"拔插"才开机（不用真拔线）：
```bash
d=$(for x in /sys/bus/usb/devices/*; do [ -f "$x/idVendor" ] && [ "$(cat $x/idVendor)" = 0e8d ] && echo "$x"; done | head -1)
echo 0 | sudo -S -p '' tee $d/authorized; sleep 4
echo 1 | sudo -S -p '' tee $d/authorized
```

### 4) 抓取（需要屏幕确认一次 adb 授权）
```bash
lsusb | grep -i -E "18d1|0e8d|google"      # Android 的 adb 设备
adb devices                                 # 首次会提示未授权 → 在设备上点"允许"
tools/android-capture/capture-android.sh 10.15.20.83   # 实际用 adb，ip 参数仅作标记
```
抓取脚本会：全量 `logcat -b all` 落盘、`am start` 起 YGPS、再抓一次 logcat；
libmnl 自带 `MNLMsgS/MNLMsgR/MNLMsgA/MNLMsgF` 日志，**帧内容极可能直接出现在 logcat 里**。
若 adb 拿不到 root，`dmesg` 会取不到（脚本会跳过）。

### 5) 还原 Linux
```bash
adb reboot            # 或 adb shell reboot；必须让设备真的重启，SPFT 才能抓到 preloader
tools/android-capture/flash-package.sh \
  out-gemini/archlinux-x25-spflash-package/MT6797_Android_scatter_x25_x27_LinuxOnly_ARCH.txt \
  out-gemini/archlinux-x25-spflash-package
```
`p29` 根分区 6 GiB，传输按经验几分钟；SPFT 会重写 pgpt 回到 Linux 布局。
开机后按老方法恢复 SSH 路由（见下）并核对身份 `0x5b3ff93b`。

### 6) 刷完后恢复主机路由（每次 USB 重新枚举都要做）
```bash
sudo ip neigh flush all
sudo ip route replace 10.15.20.83/32 dev enp0s20f0u5 src 10.15.20.1
cat /sys/block/mmcblk0/device/serial    # 应为 0x5b3ff93b = B
```

---

## 若 adb 起不来（最可能踩的坑）怎么办

- 屏幕上确认过授权也只到"授权"这一步，如果 **USB 调试本身是关的**：无人值守下没有
  通道打开它（Android 里没有远程 shell）。
- 兜底：`adb reboot` 不行就**手动长按电源键 10 s 后重新开机**，同时在主机上把
  `flash-package.sh` 先起好（它会扫 180 s 找 preloader），一次按键就能恢复 Linux。
  这就是为什么这一步必须有人在场。

## 备选（不动分区）

- 双系统 `boot2`/`boot3`：只有 16 M，装不下 2.5 G 的 system + 3 G 的 userdata，做不了。
- 把 Android 跑在 Linux 内核上（bionic chroot / qemu-arm）：已经证实 32-bit bionic 在
  `__libc_preinit` 的 futex 里挂死，`CONFIG_COMPAT` 原生也一样，这条路已封。
