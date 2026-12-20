# 工作进展与恢复手册（2026-10-27）

> 这份文件是**上下文重置后的接续点**：记录当前设备/工程的实测状态、已经做完的修复、
> 踩过的坑、以及下一轮该做什么。README 是面向使用者的说明，这里面向"接着干活"。

---

## 1. 现状快照（实测，2026-10-27 16:5x）

```text
内核     7.2.9-gemini-da921x-lkro（linux-gemini 树 + patches/kernel/ 下 10 个补丁）
启动     1.876s (kernel) + 10.656s (userspace) = 12.5s 到 multi-user
CPU      0-9（8×A53 + 2×A72，A72 启动约 46s 后自动上线，最高 2.587 GHz，schedutil）
WiFi     BM_WIFI_5G @ 5180 MHz（-45 dBm），WMM+HT40+接收聚合；RX 36.6 / TX 20.4 Mbit/s
         （2.4 GHz ch6：RX 51.3 / TX 24.0）；ping 39 ms
蓝牙     hci0 地址 62:C1:29:17:48:D5，经典 BR/EDR + BLE 扫描可用，默认不上电
音频     mt6797-mt6351；扬声器 + 内置麦克风都已用主机的麦克风/声学回环验证；
         HPL/HPR Mux = Audio Playback（不是 LoudSPK Playback），原生 PipeWire 可见
         "Internal speakers" / "Internal microphone"（见 2026-10-30 一节）
电池     bq25890 + mt6351-fgadc，100% / Full / 4.30 V / 37 ℃
失败单元 0
```

设备访问：USB gadget **A = `ssh root@10.15.19.82`（host 10.15.19.1）**，
**B = `ssh root@10.15.20.83`（host 10.15.20.1）**（密码 `gemini`，也可走 WiFi；
两台的 gadget MAC 相同，地址由 initramfs 按 eMMC serial 选择，见
`docs/NETCONSOLE-DEBUG-CN.md`）。
宿主机 sudo 口令在 `~/.pi/agent/.secrets/sudo-pass`（`sudo -S -p '' … < 该文件`）。

---

## 2. 已完成并验证的修复（按子系统）

| 子系统 | 结论 | 落点 |
| --- | --- | --- |
| 启动耗时 46s → 1.9s | dvfsp handoff 的 45s late 采样不再阻塞 probe；initramfs 里那个 30s 的 display gate 等待也去掉 | 补丁 `0004`、`initramfs/init`、提交 `ac8f59d`/`4a1f5b4` |
| 启动 logo / 控制台 | DRM 在 logo 数据被释放前注册；getty 不再 `TTYVTDisallocate`；`vconsole.conf` 不再设 `FONT`（换字体会清屏） | 补丁 `0006`、`e941b4e`、`df8aa56` |
| 用户态后不刷屏 / 关机日志 | `gemini-quiet-console`（loglevel=1）+ `gemini-verbose-on-shutdown`（关机恢复 verbose）+ 持久化 journal | `df8aa56`、`ee68838` |
| netconsole / pstore | EARLY 回放改 UDP、pstore 转发移用户态（各省 4s）；监听器 `make netconsole` | `de9b742`、`93ba4dd` |
| WiFi 连不上 | wpa_supplicant 2.12 的 RSN IE 有 2 个 AKM + WMM 厂商 IE | 补丁 `0002`、`0003` |
| WiFi 信号显示 | 固件关联后不再上报 beacon，改由数据帧刷新 RSSI | 补丁 `0008` |
| WiFi 管制域 | `regulatory.db` + `.p7s` 放进 initramfs（cfg80211 内建，早在 rootfs 之前请求） | `7453b97` |
| **WiFi 5 GHz** | `mt6797_wifi_bss_channel_check()` 拒绝所有带 DS Parameter Set 的 5GHz beacon | 补丁 `0010`（**扫描/关联/数据通路都实测通过**） |
| **WiFi 速率** | WMM/QoS + HT20/HT40 + 接收 A-MPDU；TC1 深队列；按 64 帧窗口容忍块确认乱序 | 补丁 `0011`/`0012`，实测 RX 21.7→36.6、TX 14.9→20.4 Mbit/s（5 GHz） |
| i2c6 / CPU 时钟 | dvfsp 门控设备在 handoff ready 后重探；内核侧改为 `-EPROBE_DEFER` | 补丁 `0005`、`0007`、`gemini-dvfsp-late-probe` |
| **第二种屏幕（SSD2092）** | 出厂有两种 LCM；LK 把检测到的名字写进 `/chosen/atag,videolfb`，内核据此选描述符（NT36672 burst / SSD2092 sync-pulse），**同一个 boot.img 两台机器都出图** | 补丁 `0013`，详见 [DISPLAY-LCM-CN.md](DISPLAY-LCM-CN.md) |
| **DSI 视频输出不自愈** | 超时/复位后 `lanes_ready` 不清零导致 PHY lane 再也不重新武装；SSD2092 还不锁第一帧视频流 → 复位后重武装 + 启用 300 ms 后重启一次视频流；附带 `mtk_dsi_regs` 调试节点 | 补丁 `0014` |
| 内屏无登录提示 / 家目录属主错 | `60-rootfs-inner.sh` 里 `systemctl disable getty@tty1` 覆盖了 overlay 的 enable；`useradd -m` 在容器里给 `/home/gemini` 写了错误的 uid | `60-rootfs-inner.sh`（enable getty@tty1 + `chown -R gemini:gemini`） |
| 控制台字号 | 8×16 在 1080×2160 上只有 270×67 格、极小 → `FONT=ter-v32n`（135×33），代价是开机 logo 被 VT 重置清掉 | `rootfs/overlay-linux-gemini/etc/vconsole.conf` |
| cpufreq | 之前完全缺失（clk controller 没绑上）；现在三档策略 `schedutil` | `c0159f6`、`a638fc6` |
| A72 | 供电/时钟就绪后可上线；`gemini-a72-online` 后台轮询自动上线（注意不能加 `After=`，会形成 ordering cycle） | `fa626cc`、`39cc7ec` |
| 音频 | AFE 拆成两个组件造成竞态 → 单组件；DAPM 互连开关存进 `asound.state` | 补丁 `0009`、`gemini-audio` |
| 蓝牙 | 默认镜像去掉内核级 `module_blacklist`，用 modprobe 黑名单 + `gemini-bt load`；BD 地址由 `md5(machine-id)` 推导 | `27507fe`、`ee68838` |
| 电池 | 工具 `gemini-battery`（含 `--limit-voltage` 保养限压） | `f96c084` |
| 时间同步 | 该网络封 UDP/123 → `gemini-time-sync` 用 HTTP `Date:` 兜底 | `c0159f6` |
| 镜像源 | `mirror.archlinuxarm.org` <1 B/s → 清华/中科大 | `9e86b76` |
| suspend 安全 | `/sys/power/state` 假装支持 `mem`，实际会睡死 → mask `sleep/suspend/hibernate/hybrid-sleep` | `f2f9566` |
| 工具/文档 | `gemini-audit`（子系统清单）、README 重写、`docs/SPFLASH.md §5.5` | `72500a7`、`fa1c3b4` |

---

## 3. 工作流：怎么刷机 / 怎么迭代（重要）

> 下面的 `10.15.19.82` 示例是 A；B 把地址换成 `10.15.20.83`，宿主机对应
> 网卡要分别有 `10.15.19.1/24` 和 `10.15.20.1/24`
> （`sudo tools/netconsole-host-setup.sh`）。

### 3.1 只改驱动模块 → **不用刷机**

`mt6797-wifi`、`mt6797-dvfsp-*`、`bluetooth` 等都是模块，rootfs 里的 `.ko` 可以直接替换：

```bash
cp out-gemini/modules/lib/modules/<kver>/kernel/drivers/.../foo.ko /tmp/
scp /tmp/foo.ko root@10.15.19.82:/usr/lib/modules/<kver>/kernel/drivers/.../foo.ko
ssh root@10.15.19.82 'depmod -a $(uname -r) && systemctl reboot'
```

注意：`mt6797_consys` 相关的（WiFi/BT）在**同一次启动内只能初始化一次**，`rmmod`+`insmod`
会 `-ETIMEDOUT`，必须重启。

2026-10-27 的 WiFi 提速就是这样部署的：本地 `make ... modules` 后把
`mt6797-wifi.ko` 拷到 `/usr/lib/modules/7.2.9-gemini-da921x-lkro/kernel/drivers/net/wireless/mediatek/mt6797/`
（旧文件保成 `mt6797-wifi.ko.orig`），`depmod -a`，重启，然后用
`curl` + `/sys/class/net/wlan0/link_diagnostics` 验收。p22/boot 完全没动。

### 3.2 改内核/initramfs/cmdline → 刷 p22（可全自动，无需物理插拔）

SPFT v5 在 `/home/hzy/Applications/spflash-planet-2018/`，支持 **console mode**：

```bash
# 配置模板见 /tmp/spflash/audio1.xml（scatter=BOOT-ONLY、download-only、BromUSB）
sudo -S -p '' env DISPLAY=:1 HOME=/home/hzy LD_LIBRARY_PATH=. \
   ./flash_tool -i /tmp/spflash/audio1.xml < ~/.pi/agent/.secrets/sudo-pass &
sleep 9
ssh root@10.15.19.82 'sync; systemctl reboot'     # 复位 → SPFT 抓到 preloader(约 3s 窗口)
# 日志出现 "BROM connected / WRITE TO PARTITION [boot] / Download Succeeded"（≈26 MB/s）
```

失败不会变砖：没抓到 preloader 时设备正常开机，重试即可。

### 3.3 日志与自检

```bash
make netconsole                       # 宿主机收 UDP 6666（日志见 logs/netconsole-*.log）
ssh root@<dev> gemini-audit           # 逐子系统 ok/partial/missing
ssh root@<dev> gemini-health          # 一屏概览
```

---

## 4. 踩过的坑（下次直接查这里）

1. **`git`/`make` 串行**：同一个 `out-gemini/` 目录**绝不能并发两次 make**（我犯过一次，产物差点不一致）。
2. `pacman` 需要 `--disable-sandbox`（内核没开 Landlock）。
3. 设备时间会被 HTTP 兜底纠正，但 `journalctl -b -1` 依赖持久化 journal（已启用）。
4. 内核 patch 里的 `module_blacklist=` 是**内核级**拒绝加载（EPERM），`modprobe.blacklist=` 只影响 alias 自动加载。
5. `mt6797_wifi_bss_parse()` 静默丢弃帧 → 表现为"某个 AP 消失"，已加限流 warn。
6. `wpa_supplicant -c` 的配置里 `wmm_enabled` 在 2.12 不是 network 字段（解析失败）。
7. `btmgmt --index 0 info` 在**未配置**（无 BD 地址）的控制器上返回 `Invalid Index`，要用 sysfs 的 `address` 判断。
8. `bus.mgmt` 的 BD 地址不能用 wlan0 MAC 推导（NM 每次随机化）；用 `md5(machine-id)`。
9. systemd：长跑的 oneshot 单元会算进 `systemd-analyze` 的启动时间；用 `Type=simple`。
10. `fbcon` logo 会被三样东西清掉：`ignore_loglevel` 刷屏、`TTYVTDisallocate=yes`、`vconsole.conf` 的 `FONT`。
11. **WMM 链路的数据必须走 TC1（描述符 queue `0x08`）**，不是非 QoS 的 TC5（`0x20`）：
    TC5 只有 13 页信用（1 帧在飞），TX 会被“发一帧等一个 TX-done”卡在 ~15 Mbit/s。
    换成 TC1 + 156 页后同一套代码到 ~20 Mbit/s。
12. **QoS AP 会把 EAPOL 放在 TID 6**；RX 必须按 QoS-Data 接受（否则四次握手静默失败），
    我们自身发 EAPOL 也用 TID 6（仍走 MCU 队列 + 固定速率）。
13. **块确认会把重传的洞延后送达**：严格“PN 必须递增”会把它们当 replay 丢掉，
    TCP 就一直在补洞（ixoo 实测 RX 从 19.9 掉到 8.7）。现在用 64 帧滑动窗口
    （`mt6797_wifi_data_rx_replay_window()`），重传洞只放行一次。
14. HT40 的 join 信道请求要带 `ucRfSco` + 中心信道，**固件授权必须原样回显**，否则
    驱动主动终止 join；5 GHz 上是 SCA(1)、2.4 GHz ch6 上是 SCB(3)。
15. 现场开关 40 MHz：`echo 0 > /sys/module/mt6797_wifi/parameters/ht40`，
    然后 `nmcli device disconnect/connect`（改完不重启也生效）。
16. **不要给 Gemini 配 vendor DTS 里的 PSCI idle 状态**（`0x0010000`/`0x1010000`）：
    BL31 收到 CPU_SUSPEND 只是把核停在 WFI 等 SPM 程序断电，没 SPM 程序就
    永不返回；表现为“ping 通、SSH 能连但不执行”，10 个核陆续进 idle 后全挂死。
    详见 `docs/CPUIDLE-CN.md`。
17. `cpuidle-psci` 只要有一个 present CPU 的 `enable-method` 不是 `"psci"` 就整体
    放弃注册，**而且不打日志**（A72 用的是 `mediatek,mt6797-psci`）。排查方法：
    `dynamic_debug` 打开 `file cpuidle-psci.c +p` 后手动 bind 设备。
18. 刷机前先 `pgrep -ax flash_tool` 确认没有残留实例，否则新实例抓不到 preloader；
    清理用 `pkill -x flash_tool`（`pkill -f` 会连自己的 shell 一起杀）。

---

## 5. 待办（按建议优先级）

| 优先级 | 任务 | 已有的线索 |
| --- | --- | --- |
| 1 | **触摸方向确认** | 驱动/10 点都正常（`event4`，x 0–1079 / y 0–2159）；需要人手指划一下 + `evtest` 抓包，必要时 DT 加 `touchscreen-swapped-x-y` / `invert-x` / `invert-y`（需刷 p22） |
| ~~2~~ | ~~WiFi 吞吐（WMM/HT）~~ ✅ 已做（补丁 `0011`/`0012`） | 5 GHz RX 21.7→**36.6**、TX 14.9→**20.4** Mbit/s，2.4 GHz RX **51.3** / TX **24.0**。发射侧仍受固件每帧处理（≈600 µs/帧）限制；发端聚合会让 TCP 崩，未启用。细节与坑见 `docs/WIFI-RATE-CN.md` 与本文第 4 节 11–15 条 |
| 3 | **BLE 配对** | 扫描已验证；需要一个 BLE 外设（耳机/温湿度计）测 `bluetoothctl pair/connect`；固件拒绝 LE event mask 高位（驱动 `HCI_QUIRK_BROKEN_LE_FEATURES`） |
| 4 | **cpuidle（续航）** | 2026-10-27 已试过 vendor 的 PSCI 状态（`0x0010000`），**会挂死**：BL31 只是把核停在 WFI 等 SPM 程序关机，没 SPM 就永不返回。已回滚，见 `docs/CPUIDLE-CN.md`。真要做必须走 SPM（SODI/DeepIdle）+ 唤醒源，几天量级、有挂死风险 |
| 5 | suspend/resume | 依赖 SPM/时钟/稳压器/唤醒源；现在 sleep targets 已 mask |
| 6 | 蜂窝基带 / GNSS / FM / 摄像头 | 无驱动（CCCI probe 长期 deferred） |
| 7 | 图形桌面 | panfrost 内核侧就绪，缺 Mesa/Wayland 集成 |

---

## 6. 产物与校验值（当前）

```text
out-gemini/archlinux-x25-spflash-package/        # 完整包内容（p22/p29/p32 + scatter + 说明）
  gemini-archlinux-p22.img   72cb0f1bbb1a440b…   # cpuidle-free + 面板 0013/0014
                                                 # （A 用 NT36672，B 用 SSD2092）
  gemini-archlinux-p29-rootfs.img  ec68fc5e1fc4ad8a… # WMM/HT wifi、gemini-audit、
                                                 # alsa-utils+alsa-restore、静态 resolv.conf
out-gemini/gemini-archlinux-x25-wifi-spflash.zip # ≈355 MB，10 项校验通过
docs/VALIDATION-CN.md                            # 两台设备全量刷机后的实测矩阵
out-gemini/p22-info/                             # 单独刷 boot（loglevel=7，推荐）
out-gemini/p22-fastest/                          # 单独刷 boot（loglevel=1）
```

补丁清单（`patches/kernel/`）：`0001`(netconsole) `0002`/`0003`/`0008`/`0010`(wifi)
`0004`/`0005`/`0007`(dvfsp 门控) `0006`(DRM/logo) `0009`(AFE 音频)。

---

## 7. 恢复工作时的最小检查

```bash
cd ~/plant-gemini-pda-linux && git log --oneline -3 && git status -s
ping -c2 -I usb0 10.15.19.82 2>/dev/null || ping -c2 10.15.19.82
ssh root@10.15.19.82 'gemini-audit | tail -20'
# 若设备不在 USB 上：看 WiFi 是否还连着 5G（BM_WIFI_5G），或插回 USB 口
```

如果设备起不来：SPFT（3.2 节）刷 `out-gemini/p22-info/gemini-archlinux-p22.img`，
必要时刷 `p29`（3 GiB rootfs）。

WiFi 提速后（2026-10-27）设备上的模块已经是新版（md5 `3d9f55eb…`），
包里的 p29 也已同步；**没有再刷整机**，因为刷 p29 会把 rootfs 回滚到镜像里的
状态（SSH host key、machine-id→蓝牙地址、NM 连接配置都会变），而模块热替换
已经验证过（三次重启 + 200 MB/100 MB 灌流）。真要重刷，用 3.2 节的 SPFT
console mode 选 `MT6797_Android_scatter_x25_x27_LinuxOnly_ARCH_BOOT-ONLY.txt`
只刷 p22 最安全。

## 2026-10-28：SSD2092 触摸打通 + KDE 镜像实刷

**触摸（B 机 SSD2092）**：根因是 SSD2092 上电后停在 boot 状态，普通寄存器读会把
地址回显（读 0x0056 得到 `56 00`），看上去像"完全没响应"。补上 vendor
`solomon_pre_init()` 的 DS 握手（4 字节命令帧：读 boot status → eflash 写
0xE003=0x0007 / 0xE000=0x0048 → 命令 0x000F 读版本 → 清中断 0x0001 → unstall 0x0002）
后同一块硬件立即正常：

```
SSD2092 boot status 0x8000, version 05 24 02 00 16 20 04 05 42 17 (ES2)
SSD20xx touchscreen detected: 1080x2160
```

对照结论：SSD2092 的 DSI init 序列表与 vendor 的 `init_setting[]` **逐条一致**（188 条，
脚本比对）；复位时序 / outp-outn(LP3101 bias) 供电也一致；把 DSI 初始化整段跳过则
芯片连 ACK 都没有 —— 说明触摸块的 I2C 依赖显示 IC 初始化完成。

**KDE 镜像**：`KDE=1 P29_SIZE=6G scripts/60-rootfs.sh` 产出的 6 GiB 镜像已实刷到 B
（p29 单分区，~4 分钟）。B 现在：`startplasma-wayland` + `kwin_wayland` + `plasmashell`
在 tty1 自启，`kscreen-doctor` 报 `DSI-1 2160x1080 Rotation 8`（SSD2092 用 right），
触摸控制器已识别；A 机仍是 FAT 上的 KDE 在线安装版（Rotation 2/left）。

镜像已复制到 `/home/hzy/kde-flash/`（scatter 只开 linux 分区）与
`/home/hzy/arch-return/gemini-archlinux-p29-kde.img`。

## 2026-10-28 夜：桌面卡顿定位（不是 GPU）

用户反馈"比树莓派 4 强很多，但同样 KDE 桌面明显更卡，点开设置程序要等很久"。

**先排除图形**：`GL_RENDERER = Mali-T880 MC4 (Panfrost)`，KWin 渲染在
`/dev/dri/renderD128`，全屏 glxgears 57 fps（等于面板刷新），**取消垂直同步后
1520 fps**，10 秒全屏合成为 KWin 只花 8 个 tick（80 ms）→ GPU 完全够用。
顺带把最吃 Mali 的三个合成特效默认关掉（blur / contrast / dim-inactive）。

**真正原因**：

1. eMMC 只跑在 legacy high-speed（48 MHz 8-bit），direct I/O 实测 **35 MB/s**；
   改用 DDR52（`mmc-ddr-1_8v`，patch 0020）后 **60 MB/s**。
   HS200 试过：模式能协商上，但读只有 2.3 MB/s（mainline 缺 vendor 的采样/焊盘延时
   表），已回退到 DDR52。
2. **A72 大核簇根本没上电**：`cpu8/cpu9 online=0`，dmesg 报

   ```
   mt6797-a72-preflight a72-power: error -EBUSY: cannot configure A72 OPP ownership
   ```

   （`maxcpus=8` 启动，A72 由 mt6797-a72-preflight 后置准入；它等 BUCKB 稳压器恢复
   后重试，但那时 `cpufreq_dt` 模块已经把 cpu8 的 OPP 表占了 → EBUSY → 簇不上电。）

   量化影响（冷启动一个 Qt 程序 `kwin_wayland --version`）：

   | 运行位置 | 耗时 |
   | --- | --- |
   | 默认调度（A53） | 1355–1443 ms |
   | `taskset -c 8`（A72，当时在线） | **182 ms** |
   | 锁死 A53 到最高频（1.55/2.0 GHz） | 1264 ms（只快 7%） |

   即：卡顿主要是"8 个 A53 干活、2 个 A72 闲置"，单线程启动慢 ~7 倍，正好解释
   为什么比 Pi 4（4×A72）还慢。

**修复（已生效）**：

1. `cpufreq_dt` 改成延迟加载（`/etc/modprobe.d/blacklist-cpufreq-dt.conf` +
   `cpufreq-dt-order.service`：等 `mt6797-a72-preflight` 绑定后再 `modprobe`）。
   这样 preflight 先拿到 cpu8 的 OPP，`CPU8/9 PSCI CPU_ON committed` 稳定成功；
   已有 `gemini-a72-online.service` 随后把 cpu8/9 带起来。
   （不这样做时两者在同一批 deferred probe 里抢 OPP，谁先谁后看运气：A 机连试
   三次全失败，B 机有时成功。）
2. `capacity-dmips-mhz`（patch 0021，A53@1.55=400 / A53@2.0=512 / A72@2.59=1024）
   让调度器看得见三簇差异，否则新进程永远留在启动它的小核上。

实测（冷启动 Qt 程序）：

| | 修复前 | 修复后 |
| --- | --- | --- |
| `kwin_wayland --version` | 1355–1525 ms | **485–572 ms** |
| `systemsettings --version` | ~1400 ms | **478 ms** |
| eMMC 直读 | 35 MB/s | 60 MB/s（DDR52） |

**仍可再提的空间**：eMMC HS200/HS400（vendor 用 HS400）需要 vendor 的采样/焊盘延时表，
mainline 默认值下模式能协商但读只有 2 MB/s；要拿这部分收益得先从 Gemian 系统里 dump
MSDC 寄存器。

### eMMC HS200 试探结果（2026-10-28 晚）

在 DDR52 之上再往上一档需要 HS200/HS400。mainline `mtk-sd` 只要求 DT 打开
`mmc-hs200-1_8v` + 板级采样延时，实测（同一块 64 GiB eMMC，同一 `mmcblk0p29` 直读）：

| `mediatek,hs200-cmd-int-delay` | 协商结果 | 64 MiB 直读 |
| --- | --- | --- |
| 0（默认） | HS200 | 2.3 MB/s |
| 1（mt6795 参考值） | HS200 | 2.3 MB/s |
| 13 | HS200 | 7.5 MB/s |
| 26（mt8173 参考值） | HS200 | 4.4 MB/s |
| —（DDR52，当前） | DDR52 | **60 MB/s** |

模式都能协商上，但数据通路在重传（速度 ≤7.5 MB/s），说明缺的是 vendor 的整套
**pad tune / cmd-int-delay / HS400 DS delay** 表（vendor 用
`pinctl = <0x03>, register_setting = <0x04>` 两张表，代码不在我们能拿到的 3.18
树里）。继续盲试没有意义，`mmc-ddr-1_8v` 保留。

要拿到 HS200/HS400 的收益，下一步是：刷 Gemian Debian 启动（vendor 内核跑 HS400），
用 `/dev/mem` dump MSDC 0x11230000 的 PAD_TUNE/PAD_TUNE0/PAD_DS_TUNE/…
寄存器（mainline 同名寄存器偏移见 `drivers/mmc/host/mtk-sd.c`），再翻译成
`mediatek,pad-tune` / `hs200-cmd-int-delay` / `hs400-ds-delay`。

## 2026-10-28 晚：触摸中断的安全实现 + B 设备事故记录

**目标**：SSD2092 板（B）的触摸从 20 ms 轮询改成共享 EINT 中断驱动，降低触摸延迟。

**第一版做法（有 bug，已废弃）**：Novatek 驱动在"放弃识别"时用
`devm_free_irq()` 把共享 EINT（GPIO85）交还给 Solomon。结果 **B 在启动约 28 s
（正是 Novatek 放弃的时刻）后整机卡死**：USB gadget 还在枚举，但无 IP、不通 ARP、
不在 WiFi、不发 netconsole，硬件看门狗也没复位（说明不是简单死循环，而是某个
workqueue/中断路径卡住）。A 不受影响，因为 A 上的 Novatek 芯片正常，走不到那条路径。
恢复办法只有物理断电重启（B 当时不在家，SPFT 已 armed 等 BROM）。

**现在的做法（安全）**：两个驱动都读 `/chosen/atag,videolfb` 判断本机是哪批面板：

- SS D2092 板（`*ssd2092*`）：Novatek 驱动 probe 直接 `-ENODEV`，从不申请 EINT；
  Solomon 在 probe 时就拿到 IRQ 并 `enable_irq()`（之前缺这一步，中断其实是关的）。
- NT36672 板：Solomon 驱动 probe 直接 `-ENODEV`，不再空轮询 0x53，也不再往
  KWin 注册幽灵触摸设备（A 上触摸设备从 2 个变回 1 个）。

这样没有任何"抢占/释放共享中断"的运行时动作，两个驱动各自只在自己芯片存在的板子上
注册。

**A 设备验证（内核 #88）**：

```
serial 0x22da8f3a   kernel #88   eMMC DDR52   直读 75.9 MB/s
cpu8=1 cpu9=1       plasma 运行中   2160x1080 Rotation 2
irq23 -> 3-0062 (Novatek)         触摸设备只有 1 个
systemsettings --version 473 ms
```

B 设备待物理重启后刷同一版内核（`/home/hzy/boot-only-fix/` 只写 p22 的 SPFT 包）。

## 2026-10-28 深夜：SD 提速 + HS200 现场扫参结果

**microSD（mmc1）**：原来固定在 legacy 25 MHz，实测 4.9 MB/s；改成 SD high speed
（50 MHz、3.3 V，不涉及 1.8 V 切换，patch 0023）后 `sd high-speed`，实测 6–8 MB/s。
写 9.7 MB/s。这块卡（CID 厂商串 "SDU1"，无品牌）本身偏慢，而且 SD 分区当前没挂载，
所以影响有限。

**HS200 现场扫参**：为免每次刷机，给 `mtk-sd` 加了 debugfs 旋钮（patch 0024）：
`/sys/kernel/debug/11230000.mmc` 可读 `cfg/iocon/patch_bit2/pad_tune/pad_tune0`，
可写 `iocon|pad_tune|pad_tune0|patch_bit2`，同时支持 DT 属性
`mediatek,iocon` / `mediatek,pad-tune` 覆盖默认采样设置。HS200 下当前值是

```
cfg=0x02000093 iocon=0x0 patch_bit2=0x548a180d
pad_tune0=0x002a2a00   -> DATRRDLY=10 CMDRDLY=10 RD_SEL=1 CMD_SEL=1
```

即驱动 CMD21 tuning 选的是 10/10，但吞吐只有 1.8 MB/s —— 说明选出来的采样点落在
重传区。现场扫 `DATRRDLY × CMDRDLY × RXDLYSEL` 的结果**不可复现**：
同一组 `(21,22)` 一次 34 MB/s、多次 1–3 MB/s，说明整条链路处在 CRC 重传边缘，
逐个试 pad 延时不是可靠路线。

结论：HS200 必须拿到 vendor 板上那套完整采样配置（vendor 用运行时 autok 校准 +
私有 pad 表，寄存器只能通过 `/proc/msdc_debug` 访问，`/dev/mem` 被拒、读命令会把内核
搞挂）。**下一步只能做离线逆向**：从 `debian_boot.img` 里 3.18 的 `Image` 反汇编，
定位 `msdc` 驱动的 `register_setting`/`pinctl` 表，翻译成 `mediatek,iocon`/`pad-tune`。

当前状态：A 已回退到 DDR52（`timing spec: 8`），SD 保持 high speed；patch
0023/0024 已入库，`mediatek,iocon`/`pad-tune` 支持保留但 DT 里不设值。

### vendor 内核反汇编：HS200/HS400 采样配置的线索

把 `debian_boot.img` 里的 3.18 `Image`（arm64、未压缩、20 MB）反汇编
（`llvm-objcopy -I binary -O elf64-littleaarch64` + `llvm-objdump -d`，
VA = 文件偏移 + 0xffffff8008000000），在 `drivers/mmc/host/mediatek/mt6797`
的 DT 解析函数（约 0x8f3000–0x8f5000）附近找到了它读取的属性名表：

```
clk_src  host_function  bootable  cd_level  cd-gpios
register_setting
dat0rddly dat1rddly dat2rddly dat3rddly dat4rddly dat5rddly dat6rddly dat7rddly
datwrddly cmdrrddly cmdrddly
cmd_edge  rdata_edge  wdata_edge
pinctl  pins_cmd pins_dat pins_clk pins_rst pins_ds
pinctl_sdr104 pinctl_sdr50 pinctl_ddr50
```

关键结论：vendor 的采样配置是**按数据线分别设读延时**（dat0..dat7rddly）+
**命令/数据采样边沿**（cmd_edge/rdata_edge/wdata_edge）+ **pinctrl 状态**
（pinctl/pinctl_sdr104/sdr50/ddr50）+ 一个 `register_setting` 表索引。
而 mainline 的 `mtk-sd` 只有一个 `DATRRDLY` 字段（`PAD_TUNE0[12:8]`），
我们扫的正是这一个维度，所以怎么调都落在重传区——这解释了之前"不可复现"的现象。

vendor 的 `msdc0` DT 里只有 `pinctl = <3>`、`register_setting = <4>`，具体数值在
驱动的两张 const 表里（还没定位；`register_setting` 是索引，`pinctl` 选 pinctrl 状态）。

**下一步（要继续做的）**：

1. 把刚加的 debugfs 旋钮扩展到 `MSDC_PAD_TUNE1`、`PAD_CMD_TUNE`、`PAD_DS_TUNE` 和
   `IOCON` 的 `RSPL/DSPL/DxSPL` 边沿位，按 vendor 的"多线 + 边沿"结构重新扫；
2. 在二进制里定位 `register_setting` 表（索引 4 对应的寄存器初值）——需要继续逆向
   `msdc_set_timing()`/`msdc_init_hw()` 的写寄存器序列；
3. 备选：刷一次 Gemian（vendor 内核跑 HS400）抓它启动时打印的寄存器设置日志，
   但这需要设备在手边，且要能接受一次断电风险。

当前 A 保持 DDR52（60–76 MB/s），SD high speed（6–8 MB/s），HS200 关闭。

## 2026-10-29：触摸批次判断修正 + 双机 WiFi 自动连接

**触摸 bug（已修）**：上一版用 `of_property_read_string(chosen, "atag,videolfb")`
判断面板批次，但这个属性**前面带二进制前缀（含 NUL）**，函数只返回空串，于是
B（SSD2092）被判成"没有 SSD2092"→ Solomon 驱动跳过、Novatek 占了共享 EINT，
B 的触摸直接没了。改成按**原始字节搜索**（`of_get_property` + 长度 + `memcmp` 循环，
内核里没有 `memmem`）：

```
A: solomon-ssd20xx: board has no SSD2092 LCM, this controller is absent
   novatek-nt36xxx: NT36772 trim 00 00 03 72 66 03 detected   irq23=3-0062
B: novatek-nt36xxx: board has the SSD2092 LCM, this controller is absent
   solomon-ssd20xx: using interrupt 23                        irq23=3-0053
```

**双机 WiFi 自动连接**：两台设备的 rootfs 都被 KDE 镜像替换过，原来的 NM 配置丢了
（只剩 `lo`）。现在给两台都装了三个 NetworkManager 配置（`home` = BM_WIFI_5G，
优先级 20；`qwrt5`/`qwrt24` = 手机热点，优先级 10），写在
`/etc/NetworkManager/system-connections/`、600 权限、`autoconnect=true`。
重启后自动连上、由 DHCP 分配地址。**口令只存在设备里，没有进仓库。**

IP 会变（DHCP），用主机上的助手按 eMMC 序列号找：

```bash
/home/hzy/bin/find-gemini        # 输出 "A <ip>" / "B <ip>"
```

2026-10-29 实测：A=0x22da8f3a、B=0x5b3ff93b，两台都 ssh 可达，A72 在线、DDR52、
Rotation 2、触摸各用各的中断。⚠️ 注意：两台设备用**同一个 gadget IP/MAC**，
主机上的 `10.15.19.82/32` 路由是全局的，USB 操作时务必每次按端口重设，否则会读错设备。

## 2026-10-29：eMMC HS400 打通（195 MB/s）

之前 HS200 怎么扫都不可复现，根因找到了：**数据选通线（DS）根本没 mux**。
vendor 用的是 HS400——靠 DS 线采样，不需要猜读延时；我们只把 DAT0-7 和 CMD 放进了
`mmc0_pins_default`，漏了 `MT6797_GPIO124__FUNC_MSDC0_DSL`。

补上这一条 + `mmc-hs400-1_8v` + `hs400-ds-delay = <0x12814>` 后（patch 0025）：

```
mmc0: new HS400 MMC card at address 0001
clock 200 MHz / 8 bit / timing 10 (mmc HS400)
256 MiB 直读：168 / 146 / 170 MB/s    64 MiB：195 MB/s
冷读整个 Qt6 库集（324 MB）：8.8 s → 1.7 s
```

对比：legacy high speed 35 MB/s → DDR52 60-76 MB/s → **HS400 ~190 MB/s（约 3×）**。
两台设备（A/B）都已刷入并验证：HS400 + A72 在线 + 触摸正常 + Rotation 2。SD 卡仍是
sd-high-speed。`hs400-ds-delay` 目前借的是 mt8183 的值，需要时可用
`/sys/kernel/debug/11230000.mmc` 现场微调 `pad_ds_tune`。

教训：`mtk-sd` 驱动对"没有 top_base"的 SoC 也会写 `PAD_DS_TUNE`，所以缺的只是 DT，
不用改驱动；而 HS200 在没有 DS 线时对采样延时极端敏感，不值得继续调。

## 2026-10-29：SD 卡提速到 high-speed 上限（UHS 已验证不可用）

B 机是三星 64G（CID mid=0x1b / oem "SM" / product "EC1S5"，真卡）。排查发现
microSD 的 pinctrl **只列了 CMD/DAT0-3**：`MSDC1_CLK`（GPIO134）从来没被我们 mux，
而且 drive-strength / input-enable / 内部上拉一个都没配，焊盘一直是复位状态。

补齐后（patch 0026）high-speed 稳定在 **22.3–22.4 MB/s**（48 MHz × 4 bit = 24 MB/s
理论值，效率 93%），之前是 16–20 且偶发掉到 6–8。

**UHS-I 试过，不能用**：MT6351 的 VMC 电压表里确实有 1.8 V，把 VMC 放开到
1.8–3.3 V 后 SDR50/SDR104 都能协商成功（192 MHz、4 bit、1.8 V 信号），
但**持续负载下会衰减**：

| 模式 | 第一次 | 后续 |
| --- | --- | --- |
| SDR104（192 MHz） | 48–69 MB/s | 11.9 → 4.1 → 2.9 MB/s |
| SDR50（100 MHz） | 7.3 MB/s | 4.1 → 3.6 → 3.2 MB/s |
| high-speed（48 MHz, 3.3 V） | 22.4 | 22.3 / 22.3 / 22.3 ✓ |

dmesg 没有 CRC 报错，链路是"慢慢变慢"而不是报错重传，判断是 1.8 V 采样点/焊盘
没有 vendor 的 `pinctl_sdr104/sdr50/ddr50` 表而不稳。所以 UHS 保持关闭，
`vqmmc` 仍锁 3.0 V；UHS 的 pinctrl 状态留在 DT 里，等以后拿到 vendor 焊盘表再启用。

A 机那张卡（product "SDU1"）本身很慢，high-speed 也只有 6.8 MB/s——是卡的限制。

## 2026-10-29：锁屏输密码无法解锁（setuid 位被构建脚本清掉）

**现象**：锁屏后输入正确密码无法解锁；日志里有
`kscreenlocker_greet: Worker not ready yet, cannot authenticate.` /
`unix_chkpwd: check pass; user unknown`，B 机则是
`Received prompt response, but no pending prompt was found!`。

**根因**：镜像里 **一个 setuid 程序都没有**（`find /usr -perm -4000` = 0）。
`60-rootfs-inner.sh` 结尾有一句

```sh
chown -R 0:0 "$ROOT/etc" "$ROOT/usr" "$ROOT/boot" "$ROOT/var"
```

而 **chown 会清掉文件的 setuid/setgid 位**，于是 `su`、`passwd`、`pkexec`、`mount`、
`kscreenlocker` 依赖的 `unix_chkpwd` 全变成 755。锁屏进程以普通用户身份跑，
`pam_unix` 必须通过 setuid 的 `unix_chkpwd` 校验密码 → 失败 → 无法解锁。

**修复**：

1. 构建脚本：chown 前把 `(mode, path)` 记下来，chown 之后按原 mode 恢复
   （`SETID_LIST`），新镜像不再丢这个位。
2. 已经产出的镜像/设备：用包内自己的 mtree 数据库恢复，见
   `scripts/87-fix-rootfs-modes.py <挂载点>`（同时修正 chown 造成的 group 丢失，
   比如 `wall` 的 tty、`dbus-daemon-launch-helper` 的 dbus 组）。
3. 设备上实测验证（以普通用户、锁屏用的 `kde` 服务做 PAM 认证）：

```
pam_start rc=0
pam_authenticate service=kde user=gemini rc=0     ← 密码 gemini 通过
setuid 文件数：17
```

**教训**：任何对已安装系统的 `chown -R` 都会顺手清掉 setuid；改归属必须同时恢复
`-perm -4000/-2000` 的位。

顺带：完整 SPFT 包已按新脚本重建（`out-gemini/gemini-archlinux-x25-wifi-spflash.zip`，
1748 MB，含 6 GiB KDE rootfs + HS400/A72/触摸/横屏调优，p29 内 setuid 17 个已核验）。

## 2026-10-29：KDE 程序启动仍然慢 —— 实测定位

用户反馈"设置"等程序打开还是慢。逐层测量（B 机，内核 #91，eMMC HS400）：

| 被测对象 | 窗口出现 / 耗时 |
| --- | --- |
| `kwriteconfig6 --help`（纯 Qt C++） | 0.25 s，CPU 0.03 s |
| 最小 QtQuick 窗口（`qml6` + Window） | 0.15 s |
| `kcmshell6 --list` / `systemsettings --list` | 0.42 / 0.46 s |
| `systemsettings`（设置主窗口） | **3.2–3.4 s，CPU 2.6–2.7 s** |
| `kcmshell6 kcm_keys` / `kcm_kscreen` | **4.3–4.5 s，CPU 3.3–3.4 s** |
| 冷页缓存（drop_caches 后）同一操作 | **6.0–6.2 s** |

窗口出现时间用 KWin 脚本（`workspace.windowAdded`）实测，不是猜的。

**CPU 采样剖析**（无 perf/strace，用 ptrace 每 2 ms 抓 PC+LR，5 s/660 样本）：

```
48%  libQt6Core      （KConfig/KPluginFactory/QString 之类的对象与字符串工作）
27%  libc            （malloc/free 为主）
18%  libfontconfig + libexpat
 2%  libQt6Qml       ← QML 编译/实例化其实不是瓶颈
 2%  ld-linux        （263 个 .so、9.3 万次重定位）
```

**逐一排除的假设**（都实测过，无改善）：
- QML 磁盘缓存：`QML_DISK_CACHE=off` 只慢 0.2 s，缓存没有坏；
- 字体：移走 80 MB Noto CJK、`FONTCONFIG_FILE` 换成最小配置 → 无变化；
- 语言包：`LANG=C` 启动时间一样（`/usr/share/locale` 454 MB 只是占空间）；
- 频率：把大核 min 钉到 1.4 GHz / 2.59 GHz 只有 ~0–12% 波动，且 CPU 本身健康
  （`openssl speed sha256`：A72 1.21 GB/s，A53 0.61 GB/s；温度 38–49 ℃ 无降频）；
- 渲染后端：`QT_QUICK_BACKEND=software` 只快 ~12%；
- ksycoca：启动时没有重建（mtime 不变），全量重建也只要 0.4 s。

**结论**：机器本身没问题，是 Plasma 6 的 KCM 框架在这颗 2×A72 上需要 ~3.3 s 的单核
CPU 时间（x86 笔记本上约 0.6–1 s，按单核性能折算基本吻合）。后续打开同一个程序是
"单实例激活"，几乎瞬时（0.4 s），所以体感差异主要来自**每次冷启动的第一次**。

**已落地的优化**：登录后预读 Qt/KDE 动态库到页缓存
（`/usr/local/bin/gemini-libs-preload` + 用户级 `gemini-libs-preload.service`，nice 19 /
ionice idle，约 2 s 后台 I/O）。实测**冷启动从 6.1 s 降到 5.5 s**，对每个程序的首次
启动都有效。已装到两台设备，也写进 overlay，后续镜像自带。

**没采用的**（需要用户权衡）：把大核最小频率钉高（省 ~0.3 s，费电）、设置类程序强制
软件渲染（快 12%，但界面会掉帧）、裁剪不用的 KCM 插件（省 0.3–0.4 s，功能变少）。

### 补充：为什么"比树莓派 CM4 还卡"——刷新率/合成路径排查

怀疑点是"模式标称刷新率与面板实际刷新率不符，导致 KWin 每帧排错时间"。实测：

| 设备 | 模式标称 | glxgears（小窗/全屏） |
| --- | --- | --- |
| A（NT36672） | 1080x2160@57.10 | 55.3 fps |
| B（SSD2092，厂商时钟 167333 kHz） | 1080x2160@64.95 | **60.1 fps** |

- B 的 dmesg 有 `HFP + HBP less than d-phy, FPS will under 60Hz`（porch 短于 D-PHY 下限），
  但实测合成率 60.1 fps，和面板实际能力一致；KWin 是按真实 vblank 调整的，所以**不是
  "标称 64.95 却只出 60"造成的系统性错帧**。
- 试过把模式时钟改成 154584 kHz（porch 不变，标称正好 60.0 Hz）：实测反而降到 55.9 fps，
  已回退到厂商时钟。
- 合成开销很小：10 秒全屏 glxgears 期间 KWin 只占 8 个 tick（80 ms CPU），GPU 空闲时
  panfrost 停在 238 MHz、有负载会升到 900 MHz；整机温度 38–49 ℃，无降频。

**结论**：桌面合成本身能跑满 60 fps，与 CM4 的差距主要不是帧率，而是：
1. **应用冷启动**（KDE KCM 框架 ~3.3 s 单核 CPU，见上一节）；
2. CM4 是 4 核 + 干净的 60 Hz HDMI + 常规发行版缓存已预热，而我们 2 核 A72 要单线程
   扛同样的 KCM 初始化，且首次启动还要读 200 MB 库。

**顺带发现**：`spectacle` 可用（`spectacle -b -n -f -o /tmp/shot.png`），现在可以远程
截图验证屏幕状态，不必依赖用户肉眼确认。

## 2026-10-29：多核/多线程利用与缓存预热

**多核是好的**（实测，不是看配置）：

| 并发 sha256 任务 | 总吞吐 |
| --- | --- |
| 1 | 313 MB/s |
| 2 | 533 MB/s |
| 4 | 909 MB/s |
| 8 | 1280 MB/s |
| 10 | 1528 MB/s |

10 核全部在线（`1111111111`），`cpu_capacity` = 239 / 396 / 1024 三档，
`capacity-dmips-mhz` 生效 ✓，plasmashell 的 affinity 是 0-9 ✓。也就是说
**并行负载能吃到 ~5× 扩展**，没有"只跑一个核"的问题。

单线程启动类负载本来就该落在大核：实测把 `kcmshell6 kcm_keys` 用
`taskset -c 8,9` 钉死只有 2.72 s，默认调度 2.80–3.04 s——差别在噪声范围，
说明调度器已经把它放到 A72 上了，**无需再钉核**。

**缓存预热（已落地并量化）**：把预读范围从"Qt/KDE 动态库"扩展到
`/usr/lib/qt6/plugins`、`/usr/lib/qt6/qml`、`/usr/share/plasma`、
`breeze`/`breeze-dark` 图标（1.5 万个小文件，顺带暖 dcache）、`/usr/share/locale/en`，
登录后由用户级 unit 以 idle 优先级在后台跑（约 10 s）：

| 场景 | `kcmshell6 kcm_keys` |
| --- | --- |
| 冷页缓存、无预热 | 4.37 s（sys 0.57 s） |
| 冷页缓存、完整预热 | **3.71 s**（sys 0.38 s） |
| 热页缓存 | 3.03 s |

两台设备上 `gemini-libs-preload.service` 均 `enabled` + `active`，也写进 overlay。

## 2026-10-29：电量健康度、充电安全定时器与输入限流（patch 0027）

用户报的四个现象，根因都在电源驱动里：

| 现象 | 根因 |
| --- | --- |
| UPower 里电池健康度 0 %、energy 0 Wh | 电量计只发布了 capacity / voltage_now / voltage_ocv / current_now / temp，**没有** `CHARGE_NOW` / `CHARGE_FULL` / `CHARGE_FULL_DESIGN` / `HEALTH`，UPower 无从算 health |
| 插着电会"自己停止充电"，拔插 VBUS 才恢复 | bq25896 的充电安全定时器配的是 12 h，驱动里没有任何地方复位它 |
| 充电随机启停 | 输入限流走 ILIM 引脚（3250 mA），接 0.5 A 的 SDP 口还要拉 2 A → VBUS 塌陷 |
| 容量在 47 %↔100 % 之间跳 | 被短路的电池报 +3.3 A / −13.2 A 尖峰、200 mV 抖动，积分进去就把 SOC 带歪了 |

改法（`patches/kernel/0027`，三个文件）：

- `mt6351-fgadc.c`：从 DT 的 `mediatek,capacity-model` 里取最接近 25 ℃ 的 profile 当
  design（4.268 Ah，按当前端电压即 18.54 Wh，可用 `mediatek,charge-full-design-microamp-hours`
  覆盖）；发布 `CHARGE_NOW`（模型的绝对电荷）、`CHARGE_FULL`（满电时学到的最好值，起点是
  design 值）、`CHARGE_FULL_DESIGN` 和 `HEALTH=Good`。另外丢弃 >6 A 的样点（返回 `-ENODATA`，
  让模型保留上一次可用估计）。
- `bq25890_charger.c`：新增 `ti,reset-safety-timer`（每次状态更新——IRQ 或本板用的轮询——
  写 `TMR_RST`）和 `ti,enable-ico`（打开输入电流优化器，让芯片自己找源能力上限）。
- `mt6797-gemini-pda.dts`：给 `bq25896` 节点打开上面两个属性。

实测：UPower 现在报 `energy-full = energy-full-design = 18.54 Wh`，健康度 100 %。

**注意**：这个电量计没有容量学习能力（模型锚在 OCV 上，端点按构造就是 Qmax 和 0），
所以 `CHARGE_FULL` 只会"涨到见过的最大值"，健康度在换电池之前会一直是 100 %，
不要拿它当老化指标。充电随机启停的另一半（源侧限流）交给 ICO 之后也不再需要手动
`gemini-battery --limit-input`。


## 2026-10-30：扬声器无声的真正原因 + 麦克风（PipeWire）

用户报"音频驱动之前修了但没使用，今天用发现还是没声音"。之前的两条修复
（AFE 单组件、DPCM 互连开关）仍然必要，但**不是全部**：

1. **HPL/HPR Mux = Open**。MT6351 的 DAPM 必须选中一个输入才会给
   `HPL/HPR Power` 上电；保存的 `asound.state` 里是 `Open`，所以
   `Speaker` 事件根本不会触发，外部功放 GPIO 也不动。
   `LoudSPK Playback` 是陷阱：它让 DAPM/功放动作（dmesg 有 enable/readback），
   但**没有声音**。正确的是 **`Audio Playback`**，与 NixOS 参考实现
   `nixos-gemini/nixos/audio-routes.nix` 一致。
2. **PipeWire 用 S32_LE 打开 capture，S32 录音是"假"的**：
   `arecord -f S16_LE` 正常，`arecord -f S32_LE` 只有几 LSB 噪声。
   ACP 默认协商 S32，所以桌面里麦克风看起来是死的。
   修法：`patches/kernel/0028` 让 AFE/ADDA 的 **capture** DAI 只声明
   S16_LE/S24_LE（playback 仍保留 S32），PipeWire 现在用 S24_LE。
3. **UCM**：新增 `conf.d/mt6797-mt6351` + `MediaTek/Gemini/{Gemini,HiFi}.conf`，
   把 Speaker/Headphones/Mic 暴露给 PipeWire，并在每次打开 PCM 前写好
   AFE 互连、HPL/HPR mux、ADC/PGA mux、PGA 增益。`CapturePCM` 必须写
   硬件名 `hw:${CardId},3`；自定义 plug PCM 会被 ACP 拒绝，整卡退回
   `off`/`pro-audio`（踩过）。
4. **状态**：`asound.state` 固化 `HPL/HPR = Audio Playback`、`Speaker on`、
   `Headphone Volume = 18,18`（100 %）、`PGA Volume = 4,4`，以及麦克风
   `ADC L/R = Left/Right Preamplifier`、`PGA L/R = AIN0`。
   `gemini-audio` 重写为按名字 `cset`（旧版用 `amixer sset Headphone/Headphone`
   从来没有真正切到 mux）。

**声学验证**（主机笔记本麦克风录 Gemini 放的 440 Hz，Goertzel 检测）：

| 测试 | 主机麦克风 RMS | 440 Hz 相对 420/460 Hz |
| --- | --- | --- |
| 环境底噪 | 0.119 | 无峰 |
| B，Audio Playback，100 % | 0.45–0.52 | +42 dB / +42 dB |
| A，Audio Playback，100 % | 0.35–0.38 | +34 dB / +41 dB |
| B，LoudSPK Playback | 0.147 | 无峰（功放动作但不出声） |
| B，Open | 0.136 | 无峰（功放不动） |

麦克风用设备自己的扬声器做声学回环（PipeWire `parecord` + `paplay`）：
B 在 1–2 s 窗口 RMS 0.153、440 Hz 能量 5106（邻近频点 1.2/3.8）；
A 在 1–2 s 窗口 RMS 0.305、440 Hz 能量 2786（邻近频点 8.3/12.7）。

**落点**：

- `patches/kernel/0028-afe-do-not-advertise-s32-capture.patch`
- `rootfs/overlay-linux-gemini/usr/share/alsa/ucm2/...`
- `rootfs/overlay-linux-gemini/var/lib/alsa/asound.state`
- `rootfs/overlay-linux-gemini/usr/local/bin/gemini-audio`
- `scripts/20-prepare-kernel-gemini.sh`（补丁列表 + 给 `mt6797-dai-adda.c` 加可写）

两台设备都已刷内核 `#98`（2026-10-30 01:36 构建）并验证：
A `0x22da8f3a`、B `0x5b3ff93b`；音频状态都是
`HPL Mux=Audio Playback`、`Speaker Switch=on`、`Headphone Volume=18,18`，
PipeWire 都有 "Internal speakers" + "Internal microphone"。
**听筒（Receiver，`RCV Mux`/`Handset Volume`）是另一条模拟路径**，本次验证的
是外放扬声器，不是听筒。

下一步（按用户安排）：两台设备的 netconsole（注意两台 gadget IP/MAC 相同，
必须按 USB 端口分别路由）→ WiFi 吞吐。
## 2026-10-30 深夜：netconsole 双机不冲突 + 2.4 GHz 吞吐

### netconsole：两台设备、两套 /24

两台 Gemini 的 gadget MAC 和原来的 `10.15.19.82` 完全相同，同时插 USB 时
宿主机只能把 `.82` 路由到其中一个口，另一台就“连不上”。现在 initramfs
按 eMMC serial 选地址：

| 设备 | serial | `usb0` | 宿主机 | USB 口 |
| --- | --- | --- | --- | --- |
| A | `0x22da8f3a` | 10.15.19.82/24 | 10.15.19.1/24 | 1-5 |
| B | `0x5b3ff93b` | 10.15.20.83/24 | 10.15.20.1/24 | 1-1 |

- `initramfs/init`：新增 `detect_usb_address()`，等 eMMC serial（最多 8 s），
  选 `USB_ADDR`/`HOST_ADDR`；`nc` 2323 和 netconsole target0 都用这组地址。
- `rootfs/.../gemini-forward-early-log`、`gemini-pstore-forward`：不再写死
  `10.15.19.1`，从 `usb0` 的 /24 推出宿主机 `.1`。
- `tools/netconsole-host-setup.sh`：给两个 gadget 网卡分配
  `10.15.19.1/24` / `10.15.20.1/24`（按 USB 端口 5/1；换线时子网跟着换）。
- `tools/netconsole-listen.py`：按源地址加 `[A/10.15.19.82]` /
  `[B/10.15.20.83]` 标签；sequence 缺口按设备分别统计（原来两台混在一个
  `last_seq` 里会误报）。
- 实测：两台同时在线，分别发 `NETCONSOLE TEST ...`，监听端同时收到
  `[A/10.15.19.82]` 和 `[B/10.15.20.83]`。A 保持旧 boot 的硬编码 `.82`
  也仍然正确；B 刷了带 serial 检测的新 boot。
- 注意：`gemini-quiet-console` 把 console loglevel 降到 1 后，netconsole
  只转发 warning 及更严重的消息；调试 WiFi 时先在两台上跑
  `gemini-loglevel verbose`，否则 `echo ... > /dev/kmsg` 不会出现在 UDP 里。

### WiFi：同一 AP 上 2.4 GHz 比 5 GHz 快

50 MB `curl` GET/PUT，宿主机 HTTP 服务：

| 设备 | 频段 | 下行 | 上行 |
| --- | --- | ---: | ---: |
| B | 5 GHz | 32.8 Mbit/s | 17.2 Mbit/s |
| B | 2.4 GHz（-39 dBm） | **49.3 Mbit/s** | **26.1 Mbit/s** |
| A | 5 GHz | 33.4 Mbit/s | 18.1 Mbit/s |
| A | 2.4 GHz（-62 dBm） | **36.9 Mbit/s** | **21.7 Mbit/s** |

两台设备都从现有 `home` 克隆出 `home24`（SSID `BM_WIFI_2.4G`，
`autoconnect-priority=30`，比 `home` 的 20 高），有 2.4 GHz 时优先连它，
不可用再回 5 GHz。切换/回退用 `nmcli connection up home` /
`nmcli connection down home24`，不需要刷机。2.4 GHz 的代价是 ch6 更拥挤，
且这个 SSID 是 mesh：B 重启后曾漫游到弱节点 `50:B3:B4:47:F2:2D`
（-73 dBm），吞吐掉到 **7.5/10.5 Mbit/s**。把 `home24` 钉到主节点
`50:B3:B4:47:F0:A1` 后，B 恢复到 **44.4/27.0 Mbit/s**，A 为
**36.9/21.7 Mbit/s**（`rx_replay_drops` B 493 / A 112，仍高于 5 GHz 的个位数；
现场干扰大时切回 5 GHz）。钉 BSSID 的命令：

```sh
nmcli connection modify home24 802-11-wireless.bssid 50:B3:B4:47:F0:A1
nmcli connection up home24
```
发端仍受固件每帧处理限制（≈600 µs/帧），20–26 Mbit/s 是当前驱动上限；
发端 A-MPDU 仍不要启用（TCP cwnd 会掉到 1）。

**落点**：`initramfs/init`、`rootfs/overlay-linux-gemini/usr/local/bin/
gemini-{forward-early-log,pstore-forward}`、`tools/netconsole-listen.py`、
`tools/netconsole-host-setup.sh`、`Makefile`（`netconsole-host`）、
`docs/NETCONSOLE-DEBUG-CN.md`、`docs/WIFI-RATE-CN.md`。

## 2026-10-30：扬声器爆音/杂音的真正原因（S32 播放）＋ 空闲挂起丢音

用户报“设备声音有爆音杂音”。上一节把模拟通路（HPL/HPR Mux、功放 GPIO、UCM）
都修正之后扬声器确实出声了，但音质是坏的：桌面里任何声音都是一片刺啦声，
而 `aplay` 直放同一个文件却正常。真凶是 **PipeWire 用 S32_LE 打开了播放 PCM**。

### 根因

`MT6797` 的 AFE（`mt6797-afe-pcm.c`）给 FE DAI 和 ADDA 播放 DAI 都声明了
`S32_LE`，而 `mt6797_afe_runtime_resume()` 里把 memif 固定成
`AFE_MEMIF_HDALIGN = 0`（注释原文 *force cpu use 8_24 format when writing
32bit data*），并且 `AFE_CONN_24BIT` 把所有输出端口强制成 24 bit。
于是 32 bit 样本被按“8_24 定点小数”重新定标再截断 —— 输出成了噪声，
而且电平大约翻倍。ALSA/PipeWire 永远挑 DAI 声明的最宽格式，所以桌面
**一直在听这个坏掉的路径**；而 patch 0028 当年只按“S32 采集是静音”就
断言“播放的 S32 是好的”，那句话是错的。

### 测量（设备 A，1 kHz／-12 dBFS，内置扬声器，内置麦克风 PGA 0 dB）

`aplay -D hw:0,0` 直接给三种格式，`arecord -D hw:0,3 -f S16_LE` 录声学输出：

| 播放格式 | 1 kHz 基波 | 2 kHz | 3 kHz | 5 kHz | 峰值 |
| --- | ---: | ---: | ---: | ---: | ---: |
| S16_LE | 5676 | -22 dB | -29 dB | -32 dB | 10470 |
| S24_LE | 5652 | -22 dB | -29 dB | -33 dB | 9336 |
| S32_LE | 987 | -36 dB | **+6 dB** | **+14 dB** | 32630（削顶） |

S32 的频谱是 3/5/7/9 kHz 镜像（= 8_24 定标 + 24 bit 截断的结果）：
-34 dBFS 的 1 kHz 出来比 -12 dBFS 的还响。用 PipeWire 播放同一文件
（`pw-play`，`pw-top` 显示 `S32LE 2 48000`）复现出完全一样的 3/5/7/9 kHz，
所以听感上的“爆音”就是这个。

> 踩坑提醒：上一轮排查时先怀疑功放自激（“5 kHz 啸叫”）和音量控制，
> 都是因为**测量链条本身经过了 PipeWire 的 S32 播放**，看到的谐波其实是
> 这个 bug。以后测模拟通路要么 `aplay` 直放、要么先确认 sink 的格式。

### 修法

`patches/kernel/0029-afe-do-not-advertise-s32-playback.patch`：
FE DAIs（`MTK_PCM_FORMATS`）、ADDA 播放 DAI（新的 `MTK_ADDA_PLAYBACK_FORMATS`）
和平台 `snd_pcm_hardware.formats` 都不再声明 `S32_LE`，只留 S16/S24。
ALSA/PipeWire 于是协商 **S24_LE**（实测与 S16 的电平、失真完全一致），
24 bit 的余量也给软件音量用。

`0028` 的注释同时改写，说明两个方向都不能用 32 bit。

### 附带：空闲挂起会吃掉开头 1 秒，并让功放重新编程（砰一声）

WirePlumber 默认 5 s 后挂起空闲节点。挂起再唤醒要重开 PCM + AFE + codec，
实测 `pw-play` 的第一个音头在 **1.95 s** 才出来（`pw-play` 自己只占 0.3 s），
而且 DAPM 重新上电会再跑一遍 `gemini_speaker_power()`（三脉冲 mode 3 编程），
又是一次爆音来源。新增
`rootfs/overlay-linux-gemini/etc/wireplumber/wireplumber.conf.d/51-gemini-no-suspend.conf`，
给 Speaker sink 设 `session.suspend-timeout-seconds = 0`；实测第一个音头
变成 **1.29 s**（纯 `pw-play` 启动时间）。代价是功放常开（静态电流），
不想要就删掉这个文件，延迟会回来但音频本身没问题。

### 验证

```sh
# 刷完新内核后：DAI 不再声明 S32
aplay -D hw:0,0 --dump-hw-params /dev/zero   # FORMAT 只有 S16_LE S24_LE
su gemini -s /bin/bash -c 'XDG_RUNTIME_DIR=/run/user/1001 pw-top -b -n1'  # sink 应为 S24LE
pactl list sinks | grep -E 'State:|Sample Spec'  # 播完 8 s 后仍是 IDLE（不 SUSPENDED）
```

### 刷入（新增 `scripts/81-spft-flash.sh`）

`boot`/`lk`/`logo`/`tee*`/`keystore` 这些启动链分区被 preloader 做了写保护：
从 Linux 里 `dd` 到 `/dev/mmcblk0p22` **返回成功但数据被丢弃**（用 `iflag=direct`
读回永远是旧内容，且 dmesg 没有任何 I/O 错误）。`p1`(recovery)、`p2`(para)、
`p28`(cache)、`p30`/`p31`(boot2/3) 是可以写的。所以只能走 preloader/DA。

关键发现：**preloader 每次开机都会以 `0e8d:2000` 枚举约 2 秒**，因此
SP Flash Tool 的 console 模式（`flash_tool -i config.xml`，会等 120 s）
只要在它开始 `Search usb` 之后重启设备，就能自动抓到并写入，全程无需按键：

```bash
# 生成 boot-only scatter + console 配置，然后在目标机上 reboot，等 "Download Succeeded"
DEVICE_PASSWORD=gemini ./scripts/81-spft-flash.sh --reboot 192.168.88.144
DEVICE_PASSWORD=gemini ./scripts/81-spft-flash.sh -n      # A、B 两台依次刷
```

两个坑：`file_name` 必须是**相对路径**（绝对路径会被当成 Enable(0)），
脚本把镜像复制到散列同目录；重启必须在日志出现 `Search usb` 之后，
早了会错过 preloader 窗口。

顺带验证过的旁路：把 `boot-recovery` 写进 `p2`(para/misc) 后 LK 会从
`recovery` 分区启动，因此可以先 `dd` 一个镜像到 p1 来在**不碰 boot 分区**的
前提下试内核（否则只能靠 SPFT）。清掉 misc 就恢复正常启动。

### 实测结果（两台都已刷 `#99`）

| | 内核 | sink 格式 | 1 kHz 谐波（经 PipeWire） | 起播延迟 |
| --- | --- | --- | --- | --- |
| A | `#99` | `s24-32le` | 2k -23 dB，3k -30 dB，5k -33 dB | 1.35 s（≈ `pw-play` 自身启动） |
| B | `#99` | `s24-32le` | 2k -37 dB，3k -40 dB，5k -46 dB | — |

对比刷之前的同一条链路：3 kHz **+6 dB**、5 kHz **+14 dB**（即“爆音”）。
sink 播完后保持 `IDLE`（`51-gemini-no-suspend.conf` 生效），不再每次出声先丢 0.9 s。

**残留（已知、不影响“没声音/爆音”这一条）**：每一段声音的**起音**仍有约
20 ms、+3.5 dB 的过冲（录到的包络 9377 → 稳态 6300），用 `aplay` 直放 S16
也一样，说明是 codec/功放上电瞬间的 DC 台阶或扬声器机械响应，不是软件音量路径。
要压下去可以在播放端加 20–30 ms 淡入（实测能把过冲从 1.5x 降到 1.3x）。

**落点**：`patches/kernel/0029-afe-do-not-advertise-s32-playback.patch`
（`scripts/20-prepare-kernel-gemini.sh` 已登记）、
`rootfs/overlay-linux-gemini/etc/wireplumber/wireplumber.conf.d/51-gemini-no-suspend.conf`、
`scripts/81-spft-flash.sh`。

## 2026-10-30：硬件解码能力实测 + mtk-jpeg 修复 + Landlock

### 现状盘点（`tools/gemini-media-check.sh`）

内核里只有 **JPEG 编解码** 两个 M2M 设备：

| 设备 | 驱动 | 能力 |
| --- | --- | --- |
| `/dev/video0` | `mtk-jpeg`（17003000.jpeg-encoder） | JPEG 编码，输入 YUYV，输出 JPEG |
| `/dev/video1` | `mtk-jpeg`（17004000.jpeg-decoder） | JPEG 解码，输入 JPEG，输出 YM12/YM16 |

**视频解码器（H.264/HEVC/VP8/VP9/MPEG2/4）没有任何硬件设备**。DTS 里
`16020000.video-codec`（`mediatek,mt6797-vcodec-dec`）和
`17002000.video-codec`（`mediatek,mt6797-vcodec-enc`）都在，但没有驱动 match
（in-tree `mtk-vcodec` 只认 mt8173/8183/8186/8192/8195/8188），所以一直没 probe，
`mtk-scpsys` 也一直报 `sync_state() pending due to 16020000.video-codec`。

要补上这条路需要两样都缺的东西：

1. **驱动**：MT6797 的 VDEC 寄存器组跟 MT8173 不是一套（MT6797 是
   `misc/vld/vld-top/mc/avc-vld/avc-mv/pp` 7 个 bank，MT8173 是
   `misc/ld/top/cm/ad/av/pp/hwd/hwq/hwb/hwg` 11 个），不能只加个 compatible；
2. **固件**：这条 IP 由 VPU/SCP 上的 MediaTek 固件驱动，`linux-firmware` 里没有
   MT6797 的 vcodec 固件，仓库里的 `sources/gemini-kernel-3.18` 只是残包
   （8 MB，没有 `drivers/misc/mediatek`），拿不到 vendor 驱动。

所以本机硬解只剩 JPEG —— 但软件解码其实够用（720p30 实测倍速）：

| 编码 | 软件解码 | 硬件解码 |
| --- | ---: | --- |
| H.264 | 10.8x | 无设备 |
| HEVC | 3.1x | 无设备 |
| VP9 | 2.2x | 无 wrapper |
| VP8 | 8.9x | 无设备 |
| MPEG-2 | 19.7x | 无设备 |
| MPEG-4 | 21.9x | 无设备 |
| MJPEG 1080p | 83.6 fps | **42.6 fps**（已修好，见下） |
| MJPEG 2160p | 35.3 fps | **15.5 fps** |

### 修好的：mtk-jpeg 的 V4L2 M2M 只能解“一帧”

修之前：单张 JPEG 能解出来，但 `gst-launch ... v4l2jpegdec` 永远不结束；
喂多帧（MJPEG 视频）只出第一帧就卡死（实测 3 帧只写 1 帧、`rc=124`）。
带 trace 跑出来的结论：**每一帧硬件都解完了、IRQ 也来了、payload 也对**，
问题出在 m2m 的 drain 约定没人实现：

1. drain 开始后，最后那个 capture buffer 必须带 `V4L2_BUF_FLAG_LAST`，
   否则用户态永远等不到 EOS；
2. STOP 命令到达时如果 capture 队列是空的，m2m core 会置 `next_buf_last`，
   要求驱动的 `buf_queue()` 用 `v4l2_m2m_dst_buf_is_last()` 把这个 buffer
   直接当 LAST 标记返回；
3. `stop_streaming()` 必须调 `v4l2_m2m_update_stop_streaming_state()`。

`patches/kernel/0030-mtk-jpeg-finish-m2m-drain.patch` 把这三条都补上，顺便把
解码帧的 `field` 设成 `V4L2_FIELD_NONE`（原来留着 `ANY`，GStreamer 会告警并
当成隔行）。修复后：

| 操作 | 修前 | 修后 |
| --- | --- | --- |
| `v4l2jpegdec` 单帧 | 解出来但等 EOS 卡住 | 仍会等 EOS（GStreamer 单帧路径的小毛病），画面正常 |
| `v4l2jpegdec` 多帧 / MJPEG 视频 | 第 1 帧后卡死 | **1080p 42.6 fps / 4K 15.5 fps** |
| `v4l2jpegenc` 多帧 | 第 1 帧后卡死 | 1080p 20 帧 380 ms（软件 618 ms） |

注意：**硬件 JPEG 解码并不比 libjpeg-turbo 快**（42.6 vs 83.6 fps），
它的价值在编码（快 1.6 倍、省 CPU）和把这块硬件用起来；要省电可以按需选用。

### 默认选路：软的更快就用软的，硬的更快就用硬的

实测（1080p，见上表）JPEG **解码**软件更快（83 vs 43 fps）、**编码**硬件更快
（380 ms vs 618 ms / 20 帧）。GStreamer 的 video4linux2 插件把
`v4l2jpegdec`/`v4l2jpegenc` 都排在 `primary + 1`（257），比软件的 `jpegdec`/
`jpegenc`（256）高一级，于是自动选路（decodebin/playbin/encodebin）会挑到更慢的
硬解。新增 `rootfs/overlay-linux-gemini/etc/environment.d/50-gemini-codecs.conf`：

```ini
GST_PLUGIN_FEATURE_RANK=jpegdec:MAX,v4l2jpegdec:0,jpegenc:0,v4l2jpegenc:MAX
```

效果（实测 `gst-inspect` 与 `decodebin` 自动选路）：解码用 `jpegdec`、
编码用 `v4l2jpegenc`；显式写 `v4l2jpegdec` 依旧可用（rank 不影响点名）。
两台设备的用户 systemd 会话已 `set-environment` 立即生效，镜像里随
`/etc/environment.d` 开机生效。KDE 播放器走 Qt6/ffmpeg，ffmpeg 默认软解，
无需配置。

### 顺手修好的：Landlock（pacman 7）

`pacman 7` 用 Landlock 给 hook/数据库访问做沙箱，之前内核没开
`CONFIG_SECURITY_LANDLOCK`，于是所有 `pacman -S/-Sy` 都失败：

```
error: restricting filesystem access failed because Landlock is not supported by the kernel!
```

已在 `patches/config/gemini-arch-linux-gemini.fragment` 打开
`CONFIG_SECURITY_LANDLOCK=y`（`CONFIG_LSM` 里本来就有 landlock）。两台设备刷
`#100` 后 `cat /sys/kernel/security/lsm` → `capability,landlock`，
`pacman -Sy` 在沙箱开启（`/etc/pacman.conf` 无 `DisableSandbox*`）下正常。

### 刷机踩坑：连续刷两台时 SPFT 会抓错设备

先刷 A 再立刻刷 B 时，第二次的 SPFT 可能抓到 A 的 preloader（A 的
`/dev/ttyACM0` 还没消失），结果 **A 被写两次、B 没变**（B 刷完仍报旧 `#NN`）。
判据：刷完对比 `head -c <image size> /dev/mmcblk0p22 | sha256sum` 与本地镜像；
两台要一台一台刷，中间等前一台进系统。

**落点**：`patches/kernel/0030-mtk-jpeg-finish-m2m-drain.patch`、
`patches/config/gemini-arch-linux-gemini.fragment`（landlock）、
`tools/gemini-media-check.sh`。

## 2026-11-05：电量突降 0 %、换电池后的 Qmax、面板电池/亮度图标消失

三件事碰在一起，都落在 B 机上：

1. **电量偶尔突然 0 % 并弹"电量不足"**。UPower 历史里容量每 5 s 在真实值和 0
   之间跳（`83.000` / `0.000` 交替），根因是 MT6351 FGADC 的电流采样会给出
   `-5.3 A`、`+2.8 A` 这种物理上不可能的值，模型对每个采样做 IR 补偿
   （R≈120 mΩ）后 OCV 被挪 0.6 V；采样不可用时驱动返回 `-ENODATA`，
   **UPower 把"读不到"画成 0 %**。已在 `patches/kernel/0036` 里改成
   5 采样中位数 + 端电压兜底 + 连续两次才判空 + 断点重锚每采样 ≤20 % +
   采样失败不再丢弃已发布估算，详见 `docs/BT-BATTERY-CN.md`。
2. **新电池是 4000 mAh**（原厂 4268）。板级 DTS 覆盖 `mediatek,capacity-model`
   与 `charge-full-design-microamp-hours`，否则满放停在 6 %、健康度 107 %。
3. **面板上的电池/亮度图标消失** = PowerDevil 根本没起来：
   `gemini-libs-preload.service` 同时 `After=plasma-workspace.target` 和
   `WantedBy=default.target` 造成 ordering cycle，systemd 拆环时把
   `plasma-powerdevil.service` 的 job 删掉了（`Found ordering cycle: … Job
   plasma-powerdevil.service/start deleted`）。去掉那条 `After=` 后本机 0 个
   ordering cycle、PowerDevil active、BrightnessControl 可读。

**落点**：`patches/kernel/0036-power-fgadc-robust-samples.patch`、
`patches/dts/mt6797-gemini-pda-linux-gemini.dts`（`&mt6351fgadc`）、
`rootfs/overlay-linux-gemini/home/gemini/.config/systemd/user/gemini-libs-preload.service`、
`docs/BT-BATTERY-CN.md`。B 已刷 `#105`/#107 验证：容量稳定、无 0 %/−ENODATA。

**设备识别提醒**（差点刷错机器）：两台 USB gadget 的 MAC 和 `usb0` 地址都可能相同，
网络侧看不出是谁。**eMMC 序列号唯一**：A = `0x22da8f3a`，B = `0x5b3ff93b`
（`cat /sys/block/mmcblk0/device/serial`）。本次 A 挂在宿主 `enp0s20f0u1`（10.15.19.82）、
B 挂在 `enp0s20f0u5`（10.15.20.83，需要 `ip route replace 10.15.20.83/32 dev
enp0s20f0u5 src 10.15.20.1` 才能过去，USB 重枚举后要重加）。

### 2026-11-05 续：电量计电流标度、库仑计解码、充电状态显示

上一节修的是"采样怎么用"，这一节是"采样本身是错的"：

- **电流放大 10 倍**：`MT6351_FGADC_CURRENT_LSB_NA` 写 1581220，注释和厂商 LK 的
  `UNIT_FGCURRENT` 都是 158122。把充电器 CC 固定成 448 mA 时旧驱动报 4.75 A，
  设 2048 mA 时直接超 6 A 上限返回 ENODATA。改成 158122 后同样设置读 0.47 A /
  0.78 A，读数也从"±3 A 乱跳"变成 ±10 % 的安静波形。
- **库仑计只解了一半**：`FG_CAR` 是 35 位累加器（CON1 位 34:19、CON2 位 18:3、
  CON3 位 2:0，符号在位 34），旧解码取的是中间 17 位的一小片，所以
  `charge_counter` 每 5 s 只走几十 µAh、永远对不上电流。修好后它的斜率与电流通道
  在两种充电电流下都吻合到 7 % 以内（LSB 标定为 2.51 nAh/计数，
  `car_lsb_nah_x100` 模块参数可在线调）。
- 结果：`charge_now` 按库仑计平滑走（15 s 内 +2290 µAh，正好 0.55 A），容量稳定，
  UPower 显示 charging、rate 正常，不再有 0 %/−ENODATA。
- **容量模型保持厂商 4268 mAh**（用户要求不覆盖）：代价是整次放电高估约 6 %。

**落点**：`patches/kernel/0037-power-fgadc-current-scale.patch`
（`mt6351-fgadc.c`、`mt6351/registers.h` 的 CON3、两个 host 测试）。
`make check-patches` 通过（54 个文件一致）。

### 2026-11-05 续二：面板显示的是冻结的旧画面（RDP/截图都看不出来）

用户反馈"一直显示没接充电器、在放电，但放了一晚上电量从 50 % 涨到快满"。
充电是真的（UPower 自己的 history 就是 61 %→100 % 一路 `charging`，库仑计也对得上
充电器的 CC），问题在**面板**：

- 截图取证：面板上的时钟停在 `09:10`，而系统 `date` 是 `09:37`；连拍两张（间隔 92 s）
  数字一模一样，**但壁纸和桌面上的大时钟在动**。
- 只重启 `plasma-plasmashell.service` 无效（新实例的时钟还是 09:10，而且桌面变黑、
  面板里 widget 数为 0）——说明是会话/合成器层面的残留，之后 **reboot 才恢复正常**
  （面板时钟立刻显示正确时间、图标和壁纸都回来）。
- 结论：**KDE 面板（layer-shell 表面）会整块冻住，连 plasmashell 重启都救不回来**；
  这时面板上的电池/网络/时间全是旧值。判断"UI 显示是否可信"最便宜的办法是对一眼
  时钟，别对着冻结的画面查电源栈。
- 顺带确认：`line_power_bq25890_charger_0` 的 `online=yes`、电池 `fully-charged`，
  内核与 UPower 一致；`0039` 把 IR 补偿限制在 150 mV（放电方向电流偏大 30-50 %，
  不再可能把锚点拉走）。

**落点**：`patches/kernel/0039-power-fgadc-bound-ir-correction.patch`
（`mt6351-fgadc-model.h` + `test-mt6351-fgadc-model-host.py`，板级扫描
22131 roots / 2844 fallbacks / 0 unusable）。`make check-patches` 55 个文件一致。

### 2026-11-05 续五：GNSS 打通了一半（CONSYS 会回 GPS 的 FUNC_CTRL 了）

之前 `docs/*` 里记的是"GNSS 有驱动没通，open 直接 EIO，dmesg
`GNSS power transition failed: -512`"。这一轮查清了 **-512 是假象**，并修掉一个会连累
Wi-Fi/BT 的真 bug。

**关键结论：CONSYS 其实会回应 GPS 功能请求。** 加日志后抓到的完整链路（1 次 open）：

```
mt6797-stp: rx ch=4 len=5 0206010000          <- WMT 事件：opcode 0x06, len 1, data 0x00（= OK）
mtk-wmt: rx MATCHED opcode=0x06, completing ...   <- 事务被正确唤醒
mtk-wmt: tx done wait=749                     <- 第一次 FUNC_CTRL(2, on) 成功
mtk-wmt: tx done wait=-512                    <- 第二次事务（关闭时的 FUNC_CTRL(2, off)）被信号打断
gnss: GNSS power transition failed: -512      <- 报错来自"关"，不是"开"
```

也就是说 `-512`（-ERESTARTSYS）来自**关闭时** `wait_for_completion_interruptible_timeout`
被 SIGTERM（我当时用 `timeout cat`）打断；而驱动把这个错误当成控制器级故障，走
`mt6797_consys_radio_fence()` 把整个 CONSYS（GNSS + BT + Wi-Fi 共用）标记为 ERROR ——
于是之后每次 open 都直接 EIO，看起来像"GNSS 完全不工作"。

**修了什么（`patches/kernel/0040`）**：
1. `mtk_wmt_transaction_common()` 遇到 `-ERESTARTSYS` 不再直接放弃，而是重试等待（最多 3 次），
   只有信号持续到来且始终没有回复时才返回 `-ERESTARTSYS`。硬件事务不能因为一次 Ctrl-C
   半途而废——那会被 CONSYS 判成致命错误。
2. `mt6797-consys.c` 按 vendor `mtk_wcn_consys_hw.c:454-457` 补上 **GPS AFE 位**
   （AFE 偏移 0x14 的 bit 12），由 `mt6979_consys.gps_afe` 模块参数控制，默认开。

**实测（设备 B，kernel #118）**：`/dev/gnss0` 连续 open/close 两次都成功、dmesg 无报错、
Wi-Fi 仍连着、`hci0` 仍在（不再有连坐）。

**还差什么（没通的部分，需要 vendor 侧资料）**：读 8 秒拿到 **0 字节**，STP 上也没有任何
GNSS（task 2）帧。说明 CONSYS 的 GPS 功能虽然应答了，但接收机还没开始输出。vendor 的
`wmt_func.c:405-606` 里还有三件事这个驱动没做：GPS_SYNC 写 0x0279、VCN28/LNA 供电、
co-clock 配置；这三样没有本地 vendor 源码可对照，属下一阶段工作。

**排查经验（值得记住）**：
- `-512`/`-ERESTARTSYS` 出现在 `wait_for_completion_interruptible_*` 里时，先怀疑**你自己发的信号**
  （`timeout`、Ctrl-C、SSH 断线），不要急着当成硬件故障；用不带信号的 python open/read 复测。
- 这台机器 `mtk-wmt.o` 是**内建**（`CONFIG_MTK_WMT=y`），改动要刷 boot.img；而 `mt6797-consys.ko`
  是**模块**（`CONFIG_MTK_MT6797_CONSYS_INVENTORY=m`），可以直接 scp `.ko` + `depmod` 生效——
  调试时先看清代码在哪个对象里，能省一轮刷机。
- `pr_info_ratelimited` 用的是**全局** ratelimit 预算，日志"没打出来"不等于代码没执行，
  关键诊断点要用普通 `pr_info`。

#### 续六：拿到 vendor 全套 connectivity 源码后，GPS 使能序列已与 vendor 对齐，但接收机仍然不出数据

**重要收获：本地现在有 vendor 的完整连接子系统源码**（gitignored，不占仓库）：
`sources/vendor-connsys-mt6797/` = `lineage-geminipda/android_kernel_planet_mt6797`
（分支 cm-14.1）的 `drivers/misc/mediatek/connectivity/` 全量 + 该板 vendor DTS
`aeon6797_6m_n.dts`。以后任何 BT/WiFi/FM/GPS 相关问题都以它为权威参照。
克隆方式（很轻，blobless + sparse）：

```bash
git clone --filter=blob:none --no-checkout --depth 1 \
    https://github.com/lineage-geminipda/android_kernel_planet_mt6797 /tmp/plan-kernel
cd /tmp/plan-kernel && git sparse-checkout init --cone && \
    git sparse-checkout set drivers/misc/mediatek/connectivity arch/arm64/boot/dts && git checkout
```

**vendor 的 GPS 打开流程（`wmt_func.c` / `wmt_ic_soc.c` / `mtk_wcn_consys_hw.c`）**：

| 步骤 | vendor 位置 | 我们现在的状态 |
| --- | --- | --- |
| GPS_LNA 引脚拉高（GPIO69） | `wmt_func.c:400-515`（`wmt_func_gps_pre_on`）+ 板级 DTS `gpslna_pins_oh` | ✅ `gnss_lna` regulator-fixed @ `&pio 69`，`mt6797_gnss_set_power()` 先开它再开 CONSYS |
| GPS_SYNC 引脚/寄存器 | `wmt_ic_soc.c:1503-1521`：`0x0279`(=MT6797) **不需要**，直接 return 0 | ✅ 无需做（mainline 注释一致） |
| PALDO 上电 | `wmt_func.c:539-548`，仅当 `co_clock_type != 0` | ✅ Gemini 的 `WMT_SOC.cfg` 是 0，不走这条 |
| WMT FUNCTION_CTRL(type=2, on) | `wmt_func.c:395-402` → `wmt_core_func_ctrl_cmd` | ✅ 已实测有回包（`0206010000`） |
| AFE GPS 位 + WBG_GPS 寄存器 | `mtk_wcn_consys_hw.c:454-470`（`CONFIG_MTK_GPS_REGISTER_SETTING`） | ✅ 0040 补的 0x14 bit12；0x50/0x54 本来就在 11 条 AFE 表里 |

结论：**vendor 文档化的 GPS 使能路径我们已经逐条对齐**（引脚、寄存器、WMT 命令、顺序），
板级 DTS 也证明 Gemini 只有 GPIO69 这一根 GPS 相关脚（没有 GPS_SYNC 脚）。

**但仍然没有数据**：`/dev/gnss0` 打开后连读 120 秒 0 字节，`rx_delivery` 一直是
`admitted=0 inactive=0 rejected=0`，向 STP task 2 写 `$PMTK000*32` 等探针也没有任何回包。
也就是说 CONSYS 的 GPS 引擎收下了"打开"命令却没有开始输出。

**剩下的可能（下一步）**：
1. **固件侧**：`ROMv3_patch_1_1_hdr.bin` 这套 patch 是否包含 GPS DSP 支持存疑；vendor 的
   `wmt_ic_soc.c` 里 GPS 相关只有 `ic_pin_ctrl`，patch 名字与 BT/WiFi 共用，没有单独的 GPS 镜像。
2. **modem/CCCI**：GPS 的时钟/coex 可能来自调制解调器子系统（本项目 CCCI 完全没通）。
   这是目前最像"卡住 GPS"的一环，但工程量远大于本轮。
3. 需要抓 vendor 真机的 STP 流量做对比（有 Android 机时可 `stp_dbg` 打开 task 2 的 hexdump）。

**教训**：先花 10 分钟去 GitHub 找 vendor 源码树，比在 mainline 里猜寄存器快得多——
`connectivity` 目录里 `wmt_func.c`、`wmt_ic_soc.c`、`mtk_wcn_consys_hw.c` 把引脚、AFE
偏移、WMT 命令序列全写明了，本轮所有"vendor 对齐"结论都出自这三个文件。

#### 续十一：NVRAM 里的 GPS 项、以及"文本协议"假设被排除

**1) `nvram` 分区是空的，但真正的 NVRAM 数据在 `nvdata`（ext4）里，完好**
B 的分区实况（`/dev/disk/by-partlabel/*`）：`nvram`(5M)、`proinfo`(3M)
**整块全零**（被某次 Format All 抹过），而 `nvdata`(32M) 是 ext4、1.08 MB 非零数据；
`nvcfg`(8M)、`protect1`(8M)、`protect2`(12.5M) 也都是 ext4 且有数据。
只读挂上 `nvdata` 后整棵 `APCFG` 可读，其中就是 GPS 的 NV 项：

`/nvdata/APCFG/APRDEB/GPS`，**54 字节**：`"/dev/stpgps"` + `01 00 00 00`
+ `80 ba 8c 01`(=`0x018CBA80`=**26 MHz**，GPS TCXO) + `ff 00 00 00` + …全 0…
+ 尾部 `aa 59`。同目录还有 `BT_Addr`/`WIFI`/`WIFI_CUSTOM`/`OMADM_USB`，
`APRDCL/` 有 `AUXADC`/`HWMON_*`/`MD_SBP`/`FILE_VER`，另有 `md/NVRAM`、`md3/NVRAM`
（modem 的 `NVD_DATA`/`CALIBRAT` 校准块）。
结论：**GPS 的 NV 只有这份几十字节配置，没有任何校准/镜像大块** —— 所以
"主机要先喂一大坨 NV 才能启动 DSP"这条路被排除；整分区已备份到
`sources/vendor-nvdata/nvdata.img`（32 MB，md5 `a4e66b15…`）。
另外原厂 Android 包里 20 个文件**没有** nvram/nvdata 镜像（MTK 从不发这个）。

**2) 单向探测都失败，而且"文本协议"假设也被排除**
- 裸 payload（不带 A5 头）首字节扫 0x00–0xFF、49 字节长度：0 回应；
- 行式命令探测：`\r\n`、`\n`、`\0`、`MNL\r\n`、`MNL\n`、`MNL\0`、`mnl\r\n`、
  `MNL\r`、`AT\r\n`、`MNLINIT\r\n`、`MNL INIT\r\n`、`GET VER\r\n`、`1\r\n`、
  `MNLop\r\n` —— 全部 0 回应。

**3) 但接收路径确认了 DSP→host 是"文本/行式"**
`0x9268` 是每个字节进入 ring 前的累积器：它把入参字节和 `.data` VA `0x2CC20C`
起的三个字节比较，命中就走 `0x9118`→`0x9226` 把缓冲区当一条完整消息处理，
否则追加进 `[ctx+0x300]` 缓冲区并补 `\0`。那三个字节是 **`00 0D 0A`
（NUL / CR / LF）**。配合 epoll 读循环里先 `printf` 再解析，说明**DSP 回来的
内容是 NMEA 之类的文本行**（这解释了为什么我们要找的"结束符"是行尾）。
反过来 `.rodata` 0x1db560 那簇（`UInitCfg`、`%d,%d,...,%f,%f,%d,%d`、
`GNSSOPMode,%d, _u1MTKChipID,%d,_fgGNSSOPMode,%d,_u1GNSSUsed,%d`、`MNLop`、`MNLVer`）
是**带 C 变量名的日志格式串**，不是线上命令 —— 别当成报文去发。

**4) 另一条"抓 Android 侧真实报文"的路已备好工具，但只能人在场时做**
`tools/android-capture/`（README-CN.md 是运行手册）：`backup-all.sh` 刷前整分区备份、
`flash-package.sh` 用 SPFT 控制台刷**整包**（含 pgpt 重写，`81-spft-flash.sh` 只能刷单分区）、
`capture-android.sh` 抓 logcat/YGPS。原厂 scatter 就是包里的 `Gemini_Android.txt`。
人不在场时不要做，原因：原厂镜像是 `user` 版（`ro.build.type=user`、无
`ro.adb.secure=0`）→ adb 首次连接要在屏幕上点授权，且 USB 调试默认关；
刷 Android 会重写 pgpt（system 2560M / userdata 3072M，没有 57.5G 的 linux 分区），
Linux 根分区整块消失；而还原必须让设备真的重启进 preloader（`authorized 0/1` 只重新
枚举 USB，不重启 SoC），Android 里没有 ssh/adb 就没有重启通道。

**5) 现状**：host→DSP 必须是二进制 MNL，而 DSP 对任何探测都完全沉默；
剩下只能把真正的 init 握手（版本/NV/时间/start 的 payload 逐字段）从代码里抠出来，
这是按天计的工作量。所有已完成的地基（A5 排队格式、wire=裸 payload、
dispatcher/router 地址、消息 id 目录、NV 项、rx 终止符）都记在上面，可随时续做。

#### 续十二：ixoo/gemini-pda-mainline 里已经有整套 GNSS 资料（重大参考）

`github.com/ixoo/gemini-pda-mainline` 有专门的 GNSS 文档和实验序列，
blobless 克隆（776 KB）已留在 `sources/reference-ixoo-mainline`：

- `docs/hardware/gemini-gnss.md` —— 原厂栈全链路（HAL→mnld→libmnl→`/dev/stpgps`
  →STP task 2→CONSYS MD32 ROM+ROMv3 patch→BORA 引擎→NMEA）
- `docs/hardware/gemini-gnss-driver.md`
- `experiments/2026-10-04-gemini-gps-re/`、`2026-11-01-gemini-gnss-re/`
- `experiments/2026-11-01-gemini-gnss-link/`（主线驱动第一步：常驻 STP 链路）
- `experiments/2026-11-01-gemini-gnss-stock-trace/`（`gnss-minihost.c`/`.py`、
  `hal-send.py`、`hal-listen.py` —— 抓原厂流量、脱离 mnld 的最小主机）
- `patches/proposals/0419/0422/0432/0435/0439/0451/0454` —— GNSS 驱动补丁序列

**GFNS 帧格式（和本项目逆向 libmnl 得到的 A5 格式完全一致）**

```
A5 CH TYPE LEN_HI LEN_LO SUM <LEN 字节 payload> A3
SUM = low byte of (CH + TYPE + LEN_HI + LEN_LO)
```
- 主机→DSP：`CH = 0`；DSP→主机：`CH >> 5` 是输出通道，TYPE `0x0a` = NMEA。
- 请求类型：`0x13` MNL_INIT、`0x14` MNL_INIT_CFG、`0x40` START、`0x41` STOP、
  `0x44` DEL_NV、`0x7e` ACK(28 B)、`0x83` UTC(12 B)；应答 `0x35` 固件收包计数、
  `0x36` ACK 复位。保持包每 `0x400` 字节、主机 ACK 每 `0x800` 字节。

**49 字节 MNL_INIT_CFG**（mnld 对 chip 0x6797、无 mnl.prop/无时钟校准时的取值）：
`[0]=1 if_type`、`[3]=2 dgps_mode`、`[5]=100 pps_duty`、`[8]=0xff u1ClockType(TCXO)`、
`[9..10]=2000 hw_Clock_Drift`、`[11..14]=26000000 hw_Clock_Freq`、
`[15..18]=115200 if_link_spd`、`[19..22]=1000 fix_interval`、
`[24..27]=0x800000f0`、`[28..31]=0xffff6797`、`[32]=2 GNSSOPMode`，其余 0。

**本项目实测（B，kernel 现网版本）**：按上面的顺序把
`0x13 → 0x14(49 B) → 0x44(4 B) → 0x83(12 B) → 0x40` 全部写进 `/dev/gnss0`
（脚本 `tools/gnss-gfns-start.sh`），然后监听 12 s —— **零字节回应**。
这和 ixoo 的 T3 结论一致：他们的 GFNS start 直接触发了固件异常，
推断是引擎缺 `MNL.bin` 镜像；之后他们**放弃了 GFNS**，改用"DSP host protocol"，
即 **由用户态加载 DSP 镜像、每秒喂 DSP、拿原始测量值自己算位置**
（补丁 0451/0454）。

**ixoo 已跑出来的结果**（说明这条路最终是通的）：
- T4：主线驱动下 DSP 起得来并上报测量值（室内、无星锁定）；
- T5：主线**跟踪到 2 颗实时卫星并收到导航电文**（还不足以定位，未测试开阔天空）；
- 用最小主机（停掉 mnld）在**原厂内核**上跟踪到最多 13 颗星。
所以下一步不是继续猜握手，而是把 `0454` + `experiments/.../gnss-minihost.c` 这套
"DSP host protocol + 用户态加载镜像" 搬过来 —— 这才是 ixoo 验证过能出数据的方案。

#### 续十三：ixoo 的最小主机（minihost）——协议已经公开，移植评估

`experiments/2026-11-01-gemini-gnss-stock-trace/gnss-minihost.py`（196 行 Python）
和 `gnss-minihost.c`（433 行 C，MIT）是**他们脱离 mnld/libmnl 跑通 DSP 的最小主机**。
副本已放在 `sources/reference-ixoo-mainline/gnss-minihost-copy/`。

**关键结论：DSP 侧协议是 `AA F0 … AA 0F` 帧，和 GFNS(A5) 完全无关；而且协议在
userspace，内核只当字节管道用 —— 不需要改内核。**

```python
PREAMBLE = b"\xaa\xf0";  TRAILER = b"\xaa\x0f"
stuff(x): 0xde -> de e0, 0xaa -> de df          # 转义
head  = (len(payload)+4 | seq<<12).to_bytes(2,"little") + ident.to_bytes(2,"little")
check = (sum(head) + sum(payload)) & 0xffff       # 2 字节小端
frame = AA F0 + stuff(head+payload+check) + AA 0F  # send_acked() 带重试
```
流程：从**设备自己的 libmnl.so 里按偏移取出 DSP 镜像**（校验哈希）→ 打开
`/dev/stpgps`（原厂要 4 个 ioctl，只查版本/co-clock 之类）→ 发 boot header →
发镜像分片（每片 ≤1400 B，按 seq 编号）→ 发 setup 命令 → 之后每秒一帧
（不带 `0xFE02`；step 6 还刻意省掉 `0xFE04/0xFE07/0xFE09/0xFE0A/0xFE05`）。
他们的自测：「帧与 step 5 抓包里的主机字节完全一致」。

**移植到本项目的可行性（评估结论：可行，且有明显边界）**

| 项目 | 状态 |
|---|---|
| 内核侧 | **不用改**。本项目驱动 `write_raw()` 把字节原样送 STP task 2，`read()` 收 task 2 帧；两个方向都已被 STP ack 证明通 |
| 设备节点 | 他们用 `/dev/stpgps` + 4 个 ioctl，我们用 `/dev/gnss0`；那 4 个 ioctl 只是查询（版本/co-clock），不影响数据通路，可以跳过 |
| DSP 镜像 | 从 libmnl.so 里按偏移取。**我们手里有同一个 stock 版本**（2936596 B，`sources/vendor-gps-android/` 里另有 LineageOS 版 2411928 B），镜像块可以从 `.rodata` 定位 |
| 协议常量 | minihost 的 `ident` 值/boot header/setup 载荷在**未公开的私有设置文件**里 → 需要我们自己从 libmnl.so 静态推出（帧结构已知，只是找 ident 与载荷） |
| 运行时依赖 | 32-bit bionic 挂死**不再是障碍**：协议是 Python 重写的，libmnl 只被当作**数据文件**读（不执行）。B 上没有 python3 → `pacman -S python`，或直接交叉编译那份 433 行 C |
| 风险 | 固件可能 assert/复位（共享 CONSYS，会影响 Wi-Fi）；他们建议「保存证据后普通重启」恢复 |

**下一步工作（按顺序）**
1. 在 stock libmnl.so 里定位 DSP 镜像块（找大块高熵 `.rodata`、以及引用它的代码），
   导出成 `/lib/firmware` 之外的文件，验证大小/哈希稳定；
2. 从 libmnl 里找 `AA F0` 帧的构造点（ident 常量 + boot header + setup 载荷 + 每秒帧），
   这和之前找 GFNS 是同一类活儿，但目标明确得多（有 minihost.py 做对照）；
3. 把 `minihost.py` 适配到 `/dev/gnss0`（去掉 ioctl、加超时/日志），在 B 上跑一次；
4. 若成功（收到 task-2 数据帧），再考虑把它做成内核 GNSS 驱动的一部分。

**gemini-config 里已经有 `gnss` 开关了**（默认关）：`rootfs/overlay-.../etc/systemd/system/gemini-gnss.service`
（oneshot/RemainAfterExit，`ConditionPathExists=/dev/gnss0`）+ `usr/local/bin/gemini-gnss`
（`status` 打印设备节点/模块/开关/内核日志，`probe` 重放已知无效的 GFNS 启动序列做回归，
`start`/`stop` 供单元调用，minihost 落地后把 daemon 挂在这里）。开关只在镜像里带了
那个单元时才出现在 `gemini-config` 里；已在 B 上验证 `list`/`nonint get_gnss`/`do_gnss`/`gemini-gnss status`。

**第一轮镜像定位的结果（负结果，但范围收窄了）**

- 修正后的 Thumb `add rX,pc` 判定是 `(h & 0xff00) == 0x4400 && ((h >> 3) & 0xf) == 0xf`，
  目标 = 字面量 + (指令地址 + 4)（之前用 `& 0x0087` 是错的，所以上一轮扫出空结果）。
- 熵扫描：`.rodata`（1.9 MB）里 32 KB 窗口熵 > 7.5 的只有两处，都落在同一段连续区间
  `0x2b3000..0x2c9000`（90112 字节）。但它是**数据不是代码**：`bx lr` 0%、`push{..,lr}` 0.4%、
  `bl/bl32` 2.6%（`.text` 是 9.9%），尾部是浮点系数；`.rel.dyn` 没有任何 addend 指向它，也没有
  单一指针，反而有 56 处分散的 add-pc 引用 → 系数/查找表。**DSP 镜像不在这里。**
- `AA F0` / `AA 0F` 全文件只命中 14 / 20 处，逐一看全是 Thumb 代码里的偶然字节；`movs #0xaa`
  只有 8 处、`movs #0xf0` 39 处，**±512 字节内没有任何一对** → boot 帧不是用立即数拼的，
  所以**按字节特征找 boot 帧走不通**。
- 之前「写重试循环的两个调用者 `0x1d044`/`0x1d15e` 是镜像分片发送点」**撤回**：它们落在
  NMEA/输出区（字符串在 `0x1d9xxx`），不是加载器。

**下一轮抓手（按可行性排序）**：① 从线程名串 `MNL_THREAD_DSP_INPUT`/`MNL_THREAD_MNL`/
`MNL_THREAD_PMTK_INPUT` 反查引用者（线程体就是 boot 序列，镜像的 offset/size 常量在旁边）；
② 从 `mtk_gps_mnl_run` 真身 `0x20724` 往下走初始化链；③ 拿 LineageOS 版 libmnl（2.4 MB）
做对照 dump，两版差异能暴露 boot 相关函数。

**突破：boot 帧模板在 `mnld` 里，不在 libmnl；而且已经解出第一帧**

`strings`/字节搜索 stock `mnld`（241072 B，`/vendor/bin/mnld`）只有 2 处 `AA F0`、
1 处 `AA 0F`，其中 `0x365f8..0x3666d` 是一段**真帧**（不是代码巧合）：

```
0365f8  aa f0 6e 00 08 fe 1a 00 … de df 8b 6d … 7a 16 aa 0f
```

按 minihost 的格式解出来，并且**校验和逐字节吻合**：

| 字段 | 值 |
|---|---|
| 长度头 | `0x006e` → payload = 110-4 = **106 字节**，seq = 0 |
| ident | **0xFE08** |
| 载荷 | `1a 00 00 00 00 00 c3 01 a5 02 … 02 00 fb 00 01 00 00 00 48 49 4a 4b 4c 4d 4e 4f` |
| 转义 | 载荷里含一个 `aa`，在文件里是 `de df`（113 原始字节 → 112） |
| 校验 | `sum(head)+sum(payload) & 0xffff == 0x167a` ✔ |

两点结论：① ident 是 **0xFE0x 家族**（和 minihost 提到的 `0xFE02/0xFE04/0xFE05/0xFE07/0xFE09/0xFE0A`
完全对得上）；② 载荷尾部是 ASCII `HIJKLMNO`，像是 mnld 运行时要打补丁的占位/自检串。

`mnld` 里没有 `.bin/.img` 固件名（只有 `/data/misc/gps/*.DAT` 的 EPO/AGPS 文件），
所以**DSP 镜像确实在 libmnl 里，帧模板在 mnld 里**——两条线现在分开了。

**下一步**：在 mnld 里 xref `0x365f8` 找发送函数，它附近就是其余静态模板和镜像分片发送点；
再顺着 libmnl 的镜像常量走。这条路比在 2.9 MB 的 libmnl 里盲搜小一个数量级（mnld 只有 241 KB）。

**xref `0x365f8` 的结果（模板位置很特别，发送点没直接命中）**

- 该帧位于 `.rodata`（addr 0x2db08, size 0x8ba8）的**最后 0xB8 字节**：`0x2db08+0x8ba8 = 0x366b0`，
  帧占 `0x365f8..0x3666d`，后面紧跟 0x36670 起的 32 位常量
  （`00000080 / 00000040 / 000000c0 / … / 1f / 3b / 5a`）。
- 指针 xref：全文件 4 字节指针等于 `0x365f8/9/a` 的**一个都没有**；Thumb add-pc 只有 3 处，
  其中唯一指向帧附近的 `0x17998 → 0x365f6` 实际落在 `MPE_VER_17103101_1.00_00` 字符串尾部，
  不是发送点。
- ident 立即数也查不到：`word == 0xfe08` 零处，`08 fe` 字节对 6 处，逐一看都是 Thumb-2
  指令碎片（如 `df f8 …`），唯一真实的一处就是模板内部那一字节。
  结论：**ident 不是写死的立即数**，多半是 `0xFE00 | 序号` 现算或从表里取。

**所以这一轮的落点**：模板与 ident 之间差一张「表」。下一步最省力的做法是把
`0x36000..0x366b0`（模板前后这 1.7 KB）整段 dump 出来找 (ident, 长度, 处理函数) 表，
而不是继续在全文件里猜立即数；如果那里只有数据没有表，就去 mnld 的 `write@plt` 调用点
（mnld 只有 9 处）反查，比 libmnl 的 28 处干净。

**dump 之后两个结论（其中一个推翻了上一条）**

1. `0x36000..0x366b0` 里**没有表**：整段是字符串（日志格式、`GPS NVRam :(%d * %d), dsp_dev(/dev/stpgps) : %s`、
   `MNLD_MNL_TRIG`、`GNS TEST …` 之类），全段 0xfe0x 只有模板自己那一字节。
   而且这帧就紧跟 `MPE_VER_17103101_1.00_00` 和 `mnld_mpe_socket` / `register mpe cb` /
   `mtk_gps_mnl_trig` 这些串 → **它是 MPE（外部引擎）握手帧，不是 DSP boot 帧**。
   帧格式模型仍然有效（校验和逐字节吻合），但这一帧的语义要改写。
2. 另一处 `AA F0`（`0x17ae8`）也不是帧：它夹在 `%s: ack:%02x …`、`hw_test_3332`、
   `%s: it's 3332` 这些自检日志串里，是硬件自检文本块的一部分。

所以 **mnld 里没有 DSP boot 模板**，boot 帧只能在 libmnl 里动态组装（镜像分片本身就是要拼的），
或者由 mnld 调用 libmnl 的 `mtk_gps_mnl_run` 后由那边生成。静态搜索到此收益明显下降，
剩下的两条路：① 回到 libmnl 但只跟 `mtk_gps_mnl_run`（0x20724）调用的线程体；
② 先不做逆向，把 minihost 的骨架（帧组装 + 转义 + 校验 + `send_acked`）照抄进
`tools/gnss-minihost/`，把 ident/载荷留成配置项，等常量齐了直接能跑。

**找到了 AA F0 帧的组装函数（这是本轮最实在的进展）**

用「`cmp rX,#0xaa` 与 `cmp rX,#0xde` 相邻」当特征扫 `libmnl.so` 的 `.text`，
唯一命中一处**逐字节转义循环**（`0xb16d0`，函数名区在 `mtk_gps_frame_sync_ftime_diff`
附近，符号已不可信）：

```
b16dc  ldrb r1,[r5,r6]      ; 取一字节
b16e0  cmp  r1,#0xaa        ; == 0xaa ?
b16e4  movs r1,#0xde        ;   发 de，再发 df
       ...  cmp r1,#0xde    ; == 0xde ? 发 de，再发 e0
```

它只有 **3 个 `bl` 调用者，全在 `0xb1764 / 0xb1790 / 0xb17a4`** —— 紧邻的包装函数就是
帧组装器，而且能看出结构：

```
b174a  movs r0,#0xf0        ; 写 AA F0 的前导
b1750  movs r1,#0x4         ; 先 stuff 4 字节长度头
b1768  ldrb r1,[r4,#0x6]  / [r4,#0x7] / [r4,#0x8] / [r4,#0x9]
b1778  ldrb.w r12,[r4,#0x3] ; 字段 3
b1780  ldrb r2,[r4,#0x2]    ; 字段 2
       → 然后分别 stuff 载荷、stuff 2 字节校验
```

也就是说 **帧结构体的字段在偏移 2/3/6/7/8/9**（ident、长度高低字节、seq 等），
组帧器从这里取数再用 `0xb16d0` 转义输出。**下一步只需在这 3 个调用点附近看结构体怎么填**，
ident 常量就在同一个函数的调用者里 —— 这比之前所有盲搜都窄。

**组帧器的边界还没定死（下一轮从这里接）**

- `0xb16d0` 的转义循环本身是一个函数（`push {r3-r7,lr}`）；
- 三个 `bl` 在 `0xb1764 / 0xb1790 / 0xb17a4`，属于它**后面**的另一个函数；
  从 `0xb1744` 往前扫 `push{b5xx}/push.w(e92d)` 只找到 `0xb16d0`，说明那个函数
  的序言不是这两种编码（或是 `0xb170c` 附近被我误判），所以**函数起点未确认**；
- 对 `0xb170c` / `0xb170d` 做 add-pc 指针引用扫描：**0 处**，所以它不是通过函数指针
  注册的，也就排除了"回调表"这条解释 —— 只是我起点猜错了。

接手的正确做法：把 `0xb1680..0xb1744` 整段反汇编（约 40 行）看清边界，再对该函数起点
重跑 add-pc 扫描找调用者；调用者里往结构体偏移 2/3/6/7/8/9 填值的地方就是 ident 常量。

**边界确认了，而且顺手纠正一个导致前面全部搜空的编码误区**

把 `0xb16f0..0xb1748` 完整反汇编后，函数起点确实是 `0xb170c`（`push.w {r0-r10,lr}`，
半字 `e92d`——我之前扫到了，只是没敢信），而且头两个字段已经读明白：

```
b170c  push.w {r0-r10, lr}
b1712  ldrb.w r8, [r1, #0x2]        ; 参数2 = 帧结构体
b171a  ldrb   r2, [r1, #0x3]
b1720  orr.w  r7, r8, r2, lsl #8    ; r7 = b[2] | b[3]<<8  —— 小端 16 位「长度头」
b1726  mov.w  r8, #0xaa             ; ← AA 前导在这里
b172a  lsl.w  r5, r7, #0x14         ; 取低 12 位 / 高 4 位
b1730  lsr.w  r9, r5, #0x14         ; r9 = 长度, 高 4 位 = seq
```

**重要纠正**：AA 是 `mov.w r8,#0xaa`（编码 `f04f 08aa`），不是 `movs`（`0x20xx`）。
前面几轮用「`movs #0xaa`」当特征搜遍了全库，**搜的编码根本不对**，所以一直"零命中"——
这解释了为什么按字节/立即数都找不到帧。要重搜必须包含 `f04f`（`mov.w`）形式。

对 `0xb170c` 做 `bl` 调用者扫描：**0 处**；add-pc 指针引用：**0 处**。所以它要么是通过
寄存器 `blx` 调的，要么我的 BL 解码在某些 `.w` 位置上偏了 —— 这是下一轮第一件要解决的事
（用 `blx rX` 的 `4788` 编码回扫，或用函数表/结构体字段里的地址反查）。

紧接的一轮把这些也试了，仍然没有出口：

- 全文件 4 字节字面量 == `0xb170c/0xb170d/0xb170f` 的：**0 处**（没有函数表/结构体里的地址）；
- `movw rX,#0xfe0x`：只有 3 处 `#0xfe70`（`0x57b1e / 0x589ca / 0x9c57e`），不是 ident 家族；
- `blx rX` 全库 293 处，要定位是哪一处调 `0xb170c` 需要数据流分析，**grep 类扫描到此为止**。

**结论：这条线该换工具了。** 三轮静态扫描（熵/字节特征/xref/立即数/表/转义指纹/边界）
已经把能靠字符串和线性扫描拿到的信息榨干，剩下的是"寄存器间接调用 + 结构体填充"的
数据流问题，属于反汇编器/反编译器的活。下一步建议：主机装 `radare2`（或直接用 Ghidra），
对 `libmnl.so` 做一次 `aac`（分析调用图）后在 `0xb170c` 上 `axt`（交叉引用），
这一步用 grep 做不了、用 radare2 是一次命令的事。

**radare2 一轮就打通了三级调用链（本轮最有效的一步）**

装 `radare2`（`pacman -S radare2`，自带 r2ghidra 包）后 `r2 -A` 直接给出
`axt`（交叉引用），grep 做不到的事一次就有：

```
fcn.0001152e  0x1155a  [CALL]  bl fcn.000b170c     ← 组帧器 0xb170c 的调用者
```

把 `0x11502..0x1158c` 反汇编后，整条链读通了：

```
0x1152e  push.w {..}
         sub.w  r6, r0, #0x200      ← ident = 参数 - 0x200
         lsl.w  r0, r8, #1 / uxth r3, r0   ← 长度换算
         bl     0xb1800             ← 先「填帧结构体」（长度头/ident/seq）
         bl     0xb170c             ← 再「转义 + AA F0 … AA 0F」发出去
```

所以：`0xb1800` = 结构体填充器，`0xb170c` = 组帧器，`0x1152e` = 通用发送包装
（ident 由调用方传入、且统一减 `0x200`）。

**但 `0x1152e` 也没有直接 `bl` 调用者（0 处）。** 原因是这个库里到处是函数指针派发，
同一段代码里就能看到 `ldr r3,[r4,#0x8]; blx r3`。也就是说：

- 发送函数、ident **都是数据驱动的**（注册在结构体/表里），所以任何"搜立即数 / 找 bl"都会空；
- 下一步必须去 `.data` 里找注册表：之前 msg_begin 那套是「两个入口、间隔 0x420、
  type 在 +0x444、fd 在 +0x440」，ident 表和函数指针很可能就在同一片结构体里，
  用 `pxw` 在 `.data`（vaddr 0x2cc000 / file 0x2cb000）里扫 `0x02xx` 家族即可。

**扫了 `.data`，没有立即命中**：在 `vaddr 0x2cc000..0x2cda00`（file 0x2cb000 起）按
「16 字节结构体里同时出现 `0x200..0x2ff` 或 `0xfe00..0xfeff` 的 word 和一个
`.text` 代码指针」扫，**0 个候选**。说明注册表要么在 `.data.rel.ro`（0x2cb2a8）/
`.bss` 里由启动代码填（`bss` 在板子上下次能 dump），要么 `-0x200` 里的那个数
不是 ident 本身而是长度/类型字段。

**接手建议（按性价比）**：
1. 用 `r2` 开调试/模拟（`r2 -d` 或 `rarun2`），在 `0xb170c` 下断点，直接看
   `r1` 指向的结构体里 `+2/+3`（长度头）和 ident 的实际值 —— 比继续静态推表快得多；
2. 或者在设备侧真发一帧后，用我们自己的 `write_raw` 路径把**自己发的字节**打出来
   （不需要原厂代码），反向验证结构体 → 字节的映射；
3. `0x1152e` 的调用方若在 `bss` 表里，只在运行时才有值，静态永远看不到 ——
   这也解释了本轮所有静态搜索都空。

**改为「在主机上直接执行厂商代码」，一轮就通了（不需要任何额外硬件）**

`pacman -S python-unicorn` 之后，用 unicorn 把 stock `libmnl.so` 映射进虚拟内存，
直接**调用**厂商的转义循环 `0xb16d0`（签名 `stuff(ctx, src, len)`，每字节经
`0x9e010(ctx, byte)` 输出，用 code hook 抓下来）：

- 输入：原厂 mnld 那帧的 106 字节载荷
- 输出：**107 字节**，`aa` 正确变成 `de df`
- 与厂商文件 `0x365f8` 那一帧**逐字节一致**

产物 `tools/gnss-minihost/emu.py`（`./emu.py` → `PASS stuff(): 107 字节`）。
意义：**厂商组帧代码现在可以在主机上当函数库调用**，绕开了 32 位 bionic 挂死、
也不需要设备参与。下一步给 `.plt`（`0x5d2c..0x63e8`）注册假 libc（memcpy/memset/printf），
`0xb1800`+`0xb170c` 就能跑起来，"给任意 ident → 看它生成什么字节"，把 ident 枚举
变成纯主机实验（这也回答了"要不要额外硬件"：**不需要**）。

**模拟 `0xb1800` 直接吐出了帧描述符布局（本轮最大收获）**

在 unicorn 里调 `0xb1800(r0=缓冲, r1=ident, r2=载荷指针, r3=长度)`，只 fake 了一个
PLT 调用，缓冲里就出现了完整描述符：

```
aa f0  44 00  1f 00  00 10 32 00  eb 04  aa 0f
└前导┘ └len┘  └ident┘ └载荷指针┘  └校验┘ └尾┘
        0x44=68     0x001f  0x00321000  0x04eb
```

即帧描述符结构（12 字节 + 尾）：

| 偏移 | 内容 |
|---|---|
| 0..1 | `AA F0` |
| 2..3 | `len+4 | seq<<12`（小端 16 位） |
| 4..5 | ident（小端 16 位） |
| 6..9 | **载荷指针**（小端 32 位，不是内联载荷！） |
| 10..11 | 校验（小端 16 位） |
| 12..13 | `AA 0F` |

传入 `r1=0x1f, r3=0x40` 得到 `len=0x44`（=0x40+4）、`ident=0x001f`，**完全自洽**，
说明 `0xb1800` 的语义就是"按 (ident, 载荷指针, 长度) 造描述符"，
`0xb170c` 再把描述符展开成线上字节（含转义）。

顺带确认：全文件 14 处 `AA F0` 没有一处是**静态描述符**（尾部都不是 `AA 0F`），
所以模板全是运行时造的——这也解释了为什么按静态数据搜永远找不到。

**下一步（同一套 harness 就能做）**：给 `.plt` 注册假 libc（`memcpy/memset/printf`），
然后直接模拟 `mtk_gps_mnl_run`（`0x20724`）跑整个引擎，用 emit hook 抓下来
**它自己产生的每一帧** —— 那就是 boot 帧全集，不需要再猜 ident。

**试着直接跑引擎：能跑，但不会自己发帧（本轮收尾结论）**

在 unicorn 里模拟 `mtk_gps_mnl_run`（`0x20724`，PLT 全部 fake 成"立即返回 0"）：

- 跑到 `pc=0` 正常返回，途中 **18 次 PLT 调用**（`0x5d58/0x5d70/0x5ddc…`）；
- `0x9e010`（发字节）**一次都没被调用** → 印证它只是"拷配置 + 起线程"，
  帧是线程里发的；
- 单独模拟三个线程体（`0x20242 / 0x20010 / 0x1ff6c`）也**零输出**：
  `0x20010` 停在 `0x2021e`（等待循环），`0x1ff6c` 直接返回到垃圾地址。

原因很清楚：线程体依赖 `pthread_create` 真跑起来 + `mnl.prop`/NVRAM 解析出的
配置结构 + 一个真的 DSP fd（`sendto`/`write` 到 `/dev/stpgps`）。把 PLT 全 fake 掉，
它们立刻"没有 fd → 没有配置 → 直接返回"。

**所以剩下的活是一次小型工程，不是一条命令**：要在 harness 里实现
`pthread_create`（立刻在同线程内调 start routine）、`socket/epoll/read/write`
的最小语义、以及按 `mnl.prop` 填配置结构；之后引擎才会自己走 boot 序列。
工作量估计 1–2 个会话，仍然**不需要任何硬件**。

**给 harness 补 libc 的第一步：符号名可恢复，但 PLT 桩布局要重新推**

- `.dynsym` 里有 **134 个 `R_ARM_JUMP_SLOT`** 重定位 —— 也就是每一个外部函数
  （`pthread_create`/`memcpy`/`socket`/`epoll_wait`/`write`…）的名字都能拿到，
  按 `GOT 地址 → 符号名` 建表即可；
- 但按「`ldr r12,[pc,#imm]` + `add r12,pc` + `ldr pc,[r12,#imm]` 三条指令、
  步长 4」去切 `0x5d2c..0x63e8` 的 PLT 桩，**一处都没匹配上**：这份库的 PLT0
  在 `0x5d2c`（`04 e0 2d e5` = `str lr,[sp,#-4]!`），桩的排布/步长和标准 12 字节版不同，
  需要按实际字节重新推（8 或 16 字节步长都试过不够，得先看清楚 PLT0 的 3 条指令）。

**接手点**：`emu.py` 里加一个 PLT 解析函数（`JMP_SLOT` 表已有，只差桩→GOT 的映射），
然后实现 5 个假函数就能让引擎跑起来：`pthread_create`（同线程内调 start routine）、
`memcpy`/`memset`、`malloc`（bump 分配）、`write`/`sendto`（**抓字节**）、
`epoll_wait`/`read`（返回 0 让循环空转）。

**PLT 布局推出来了，135 个桩全部命名（`emu.py plt` 可复现）**

关键：桩里**不存** GOT 地址，而是三条指令现算（`add r12,pc,#8` /
`add r12,r12,#imm` / `ldr pc,[r12,#imm]`），所以用算术切分怎么都对不上——
**要用 unicorn 真执行这三条指令**才能得到 GOT 地址，再查 `JMP_SLOT` 表拿名字。
PLT0 在 `0x5d2c`、桩从 **`0x5d40` 起、步长 12 字节**。

实测命名（引擎 boot 路径最相关的几个）：

| 桩 | 符号 |
|---|---|
| `0x5d58` | `memset` |
| `0x5d70` | `memcpy` |
| `0x5da0` | `write` |
| `0x5ddc` | `__strlen_chk` |
| `0x5f98` | `clock_gettime` |
| `0x60ac` | `ioctl` |

`emu.py` 里已带 `plt_names()`（`./emu.py plt` → `135 个 PLT 桩已命名`），
下一步按这份表注册假实现即可：
`pthread_create`（同线程调 start routine）、`memcpy`/`memset`、bump `malloc`、
`write`/`sendto`（**抓帧**）、`epoll_wait`/`read`（返回 0）。

#### GNSS 距离"日常能用的驱动"还差什么（2026-11-05 盘点）

| # | 层 | 现在 | 还差 |
|---|---|---|---|
| 1 | 帧常量 | 协议/描述符布局全解出，PLT 已命名 | 引擎模拟抓帧全集（5 个假函数，1 个会话） |
| 2 | 内核设备 | `/dev/gnss0` 存在，`write_raw`→STP ch2 通，open/close 有 func_ctrl | **open 时自动发 boot 序列 + 每秒 keep-alive + 每 0x800 字节回 ACK**；现在全靠用户态手发 |
| 3 | 接收路径 | task 2 帧能进 `consys-rx`（debug hook 证明过） | 把 task 2 帧真正喂给 `gnss` 子系统的 rx 回调（现在是丢弃/仅计数） |
| 4 | 输出格式 | DSP 吐的是**二进制测量值**，不是 NMEA | 二选一：① 让 DSP 开 NMEA 输出模式（若支持）；② 用户态/内核里算位置（需要星历 + 最小二乘，量不小） |
| 5 | 辅助数据 | 无 | EPO/AGPS 可选，冷启动 30 s–15 min 差距 |
| 6 | 电源/共存 | CONSYS 与 WiFi/BT 共享；suspend 已 mask | GPS 开/关时的 CONSYS 重配置、异常(assert)后的恢复 |
| 7 | 用户态服务 | `gemini-gnss.service` 占位 + `gemini-gnss status/probe` | daemon（喂帧/解析/发布位置）、Geoclue 接入、`gemini-config` 开关已就绪 |
| 8 | 验证 | 无星可用数据 | 户外实测（ixoo 记录：室外 158 s 首次定位，GPS-only 且断续） |

**`emu.py engine` 已落地（假 libc + 抓帧框架），但还没抓到帧**

`./emu.py engine` 会映射库和 `.data`（注意 `file = vaddr - 0x1000` 的位移）、
用 `plt_names()` 把桩地址映到名字、按名字分派假实现（`memcpy`/`memset` 真做、
`malloc` bump 分配、`pthread_create` 记下来同线程执行、`write`/`sendto` **抓字节**、
`read`/`epoll_wait` 返回 0、`clock_gettime` 给固定时间），然后跑 `0x20724`。

实测：**PLT 调用 10 次、线程 0 个、抓到 0 段输出** —— 全零配置下它连
`pthread_create` 都没走到，说明 `mtk_gps_mnl_run` 在配置无效时提前返回。
所以下一步不是补更多假函数，而是**先造一份有效配置**：`mnld` 里的 `mnl_config`
（`dev_dsp`、`gps_tcxo_hz/ppb/type`）与 `mnl.prop`/NVRAM 字段，可从 `0x20724`
开头那两段 `memcpy` 的目标偏移反推布局。

**已经把 `0x20724` 的 memcpy/memset 序列抓出来了**（按名字 hook 打印参数）：

```
memset(ctx=0x2cf2e8, 0, 744)       ← MNL 主上下文，744 字节，.bss
memcpy(dst=?, src=<arg0>, 80)      ← 配置结构 **正好 80 字节 = 0x50**
memcpy(dst=?, src=<cfg 里的指针>, 644)  ← 0x284 块，指针来自配置
memcpy(dst=?, src=<cfg+5>, 30)     ← 字符串 1，在配置 +5，30 字节
memcpy(dst=?, src=<cfg+0x23>, 30)  ← 字符串 2，在配置 +0x23，30 字节
memset(0x3eff54, 0, 128)           ← 栈上 128 字节缓冲
```

结论：**主上下文 `0x2cf2e8`（744 B）+ 配置 80 B 里有 1 个指针 + 2 个内联字符串（+5 / +0x23，各 30 B）**。
dst 读出来是 0，是因为配置全零导致那些指针为 NULL —— 这再次说明必须先造有效配置。
（`mnld` 的 `mnl_config` 里 `dev_dsp`、`gps_tcxo_hz/ppb/type` 与这 80 字节字段正好对得上，
下一步是把它 1:1 填进去。）

补测（把两个参数都填上）：把 `r1` 指向一块 0x284 的块、`+5` 写 `/dev/stpgps`、
`+0x23` 写版本串，`r0` 仍给 80 字节全零配置 —— 结果是 **PLT 调用 6 次、线程 0 个、
正常返回到 `pc=0`**。所以 `pthread_create` 是**被那 80 字节配置的内容门控的**
（不是缺参数块）。下一步必须解出 80 字节里哪个字段是"允许起线程"的门，
线索在 `mnld` 里读 `mnl.prop`/NVRAM 后调 `mtk_gps_mnl_run` 之前填的那些赋值。

（补一条负结果：`mnld` 的 Thumb 反汇编里**没有** `bl 0x4400 <mtk_gps_mnl_run@plt>`，
`0x4400` 只出现在 `sub.w sp,#0x4400` 之类的字面量里 —— 所以 mnld 对它的调用是
**间接的**（`blx rX`，地址来自 GOT/结构体），不能靠"找 bl 调用点"定位赋值处。
要么按 `mnld` 的 `mnl_config` 偏移反查读 `mnl.prop` 的代码，要么干脆**在设备侧试**：
反正 80 字节配置的字段不多，逐字段试探比继续静态挖更省时间。）

**字段枚举跑完了，门控不在 80 字节配置里**

- 对 80 字节配置做 4 字节粒度 × 5 种取值（`1/2/100/0xff/26000000`）共 **100 次运行**：
  `pthread_create` **全部 0 次**；
- GFNS 风格整体填（`if_type=1, dgps_mode=2, pps_duty=100, ClockType=0xff,
  Clock_Freq=26000000, link_spd=115200, fix_interval=1000, OPMode=2`）也是 0；
- 但**先跑 `mtk_gps_init`（`0x21f65`）再跑 `mnl_run`**，PLT 调用从 6 次涨到 **21 次**
  （init 自己 3 次），说明 init 确实改了内部状态，只是还不够。

结论：**线程门控是"运行到某个内部状态"**，不是配置里的某个字段 —— 这否定了"逐字段探"的路线。
正确做法是照 mnld 的调用顺序把导出函数依次跑一遍
（`mtk_gps_init` → `msg_init` → `agps_agent_init` → `mnl_run` …），
让它自己走到起线程那一步；顺序可从 `libmnl.so` 导出表 + mnld 的 `dt_init_array` 类逻辑得到。

**按序跑导出函数：状态确实在推进，但仍未起线程**

`libmnl.so` 有 **141 个 `mtk_gps_*` 导出**。按
`mtk_gps_init → msg_init → bee_init → mnl_run` 顺序跑（每次 `r0=80B配置, r1=0x284块`）：

| 调用 | 累计 PLT | 线程 |
|---|---|---|
| `mtk_gps_init` | 3 | 0 |
| `mtk_gps_msg_init` | 3（无新增） | 0 |
| `mtk_gps_bee_init` | 5 | 0 |
| `mtk_gps_mnl_run` | **23** | **0** |

PLT 计数单调上升（6 → 21 → 23），说明状态机在推进，但 `pthread_create` 仍未出现。
剩下的嫌疑是**运行 `mnl_run` 之前必须先把 DSP fd 打开**（mnld 是 `open(/dev/stpgps)`
拿到 fd 再调 run，而我们的 PLT 假实现返回 0 = stdin，代码可能按"无效 fd"处理），
以及要先注册 `mtk_gps_sys_event_create/_set` 这类回调。
下一步：在 run 之前先 fake 一个 `open` 返回 4（合法 fd），并调 `mtk_gps_sys_event_create`。

**（已试，仍 25 次 PLT / 0 线程 —— 引擎模拟到此为止，改走协议复刻。）**

#### 转折：**ixoo 的公开代码把整个 DSP boot 协议写全了**

之前以为 `gnss-minihost.py` 只是骨架、常量在私有配置里。实际上它**把帧序列全写死了**，
私有 JSON 里只剩"值"。从 `sources/reference-ixoo-mainline/gnss-minihost-copy/minihost.py`
读出的完整流程：

```
①  send_acked(frame(0xfe08, header),  期望 ACK 0xfe31)      ← boot 头
②  镜像分片：frame(0xfe0c, seq_u16 + part)，每片 1400 字节，
    每片期望 ACK 0xfe32(同 seq)                             ← **DSP 镜像从 libmnl.so 里切**
    镜像是 libmnl 在 image_offset 处 image_size 字节，sha256 校验
③  params["setup"] 逐条 frame(0xfe05, item)                 ← 一堆配置，不等 ACK
④  然后每秒一帧组（run_second）：
      0xfe00  4 字节（millis 低 16 位）
      0xfe01  17 字节状态（status[4:6] 来自配置；[11:15] 是 GPS 周内 units，大端混排）
      0xfe03  每条 params["lists"]
      0xfe04  28×0xff（仅第一次）
      0xfe08  params["setting"]（仅第一次再发 setting_first）
      0xfe1c  空
      0xfe05  b"\x29\x00"
⑤  退出时 frame(0xfe05, b"\x04\x00")
```

这解释了之前一切：**DSP 必须先把镜像喂进去（0xfe0c 分片 + 逐片 ACK），才会开始说话**；
而 0xfe31/0xfe32 是它回的 ACK ident。

**关键交叉验证**：我们早前从原厂 `mnld` 里挖出两块 AA F0 帧——
一块是 `0xfe08` + 106 字节载荷（当时误判成"MPE 握手"），
另一块是 **`0xfe31` + 6 字节 `00 00 52 9e 01 00`**（当时误判成"3332 硬件测试 ACK"）。
按这份协议看，它们正好是 **boot 头** 与 **boot 头 ACK** 的模板，判断完全对得上。

**剩的未知量只剩 5 个，且都能拿到**：

| 未知 | 拿法 |
|---|---|
| `header`（0xfe08 的载荷） | 原厂 mnld 的 106 字节模板（已有） |
| `image_offset/size/sha256` | 在 stock `libmnl.so` 里定位镜像并算 sha256（之前熵扫没收敛，但按 size 反推可行） |
| `setting` / `setting_first` | mnld 的 `.data`/NVRAM 里同族 blob；或先发空、看 DSP 反应 |
| `lists` / `setup` | 同上；`0xfe05` 那几条可从 mnld 的 `\x29\x00`/`\x04\x00` 邻域推 |
| `status4` | 17 字节状态里唯一非时间的字段，试 `0000` 起步 |

路线由此从"猜 ident"变成"**照公开协议 + 原厂模板复刻**"，
`tools/gnss-minihost/minihost.py` 只需把 `run_second`/`session` 补齐（帧函数已有）。

#### **DSP 镜像找到了：libmnl.so 里内嵌 28 个芯片的镜像，MT6797 是 `MT6797_DSP_0064_0175`**

按 `_DSP_` 版本串扫描 stock `libmnl.so`，发现它**内嵌了一整张"每芯片一个 DSP 镜像"的表**
（这正是 minihost 的 `image_offset`/`image_size` 指的东西）：

```
1140435  MT6752_DSP_CA54_B116      1582867  MT6752_DSP_0062_0160
1201883  MT6752_DSP_0062_0158      1644315  MT6757_DSP_0064_0178
1263331  MT6752_DSP_0062_0158      1705763  MT6759_DSP_0062_0158
1324779  MT6757_DSP_CA54_B116      1820467  MT3332_DSP_A175_0000
1369843  MT6582_DSP_0034_0000      1881915  MT6763_DSP_0062_0160
1414907  MT6580_DSP_0051_0000      2050578  MT6632_DSP_0021_0071
1476355  MT6752_DSP_0058_0132      2112026  MT6630_DSP_0064_0177
1521419  MT6582_DSP_0050_0000      **2525408  MT6797_DSP_0064_0175**  ← 我们的
```

共 **28 条**；条目大小不等（相邻间距 45064 / 53256 / 61448 / 123599 …），
说明每个条目是"头 + 版本串 + 载荷"，尺寸写在头里或由下一个条目推出。

另外 `1927300` 附近那串 `BINFO(): MT6797_E1 DSP` / `MT6797_WARNING(default)`
是**芯片探测的日志模板**，不是镜像表，别混淆。

**于是 `image_offset` / `image_size` 有了明确落点**（MT6797 条目在 ~`0x268AC0` 一带，
版本串 `MT6797_DSP_0064_0175` 在偏移 `2525408`），下一步只要解出条目头里的
size 字段（或按"下一条目起点 − 本条目起点"算），
`tools/gnss-minihost/minihost.py` 就能自己从 libmnl 切出镜像、按 0xfe0c 分片发出去。

**条目边界：暂时只能靠间距推，静态表没找到**

- MT6797 版本串在 `2525408`，前一串在 `2463960`（间隔 **61448**），
  后一串在 `2570472`（间隔 **45064**）；
- 版本串**前面 64 字节**是 `00 7b 00 7b …` 的规律数据，不是"头 + size"，说明版本串
  藏在镜像载荷里、不在条目开头；
- 全文件搜 4 字节字面量等于 `2525408 / 2463960 / 2570472` 的：**0 处**
  —— 说明那张"芯片 → 偏移/大小"的表**不是绝对地址**（可能是相对基址、或按名字在运行时扫串）。

所以实用做法：**按相邻版本串的中点切**（先不追求官方精确边界），
把切出来的字节按 0xfe0c 分片喂给 DSP，看它是否逐片回 `0xfe32` —— 会回就说明切对了区域。

#### 剩下的路（清单）

1. **切镜像**：按中点取 MT6797 区间，`sha256` 自算；用 `tools/gnss-minihost/minihost.py` 的
   `frame()`（已与原厂字节对齐）拼 `0xfe08 header` + `0xfe0c` 分片；
2. **设备上试**：`/dev/gnss0` 写入，收 `0xfe31` / `0xfe32`（有 ACK 即证明镜像对了）；
3. **补齐每秒组帧**：`0xfe00/0xfe01/0xfe03/0xfe08/0xfe1c/0xfe05`（`run_second` 已抄好）；
4. **看输出**：DSP 开始说话后，先记录它吐什么（二进制还是 NMEA）再决定解析路线；
5. **搬进内核**：把"open 时发 boot 序列 + 分片 + 每秒组帧 + ACK 节奏"做进
   `mt6797-consys` 的 GNSS 路径，`gemini-gnss.service` 才有意义；
6. **收尾**：`gemini-config` 的 `gnss` 开关已就绪，待驱动可用后默认值再议。

#### ★ 2026-11-05 19:10 **DSP 第一次回话了**

把原厂 mnld 那 106 字节模板按 `frame(0xfe08, …)` 组帧（117 字节，
`aa f0 6e 00 08 fe …`，与原厂字节一致），base64 送到 B，写进 `/dev/gnss0`：

```
consys-rx: len=26 b92014ed aaf0 0e00 31fe 00004313000000000093 01 aa0f a6b7
```

解出来正是 **`AA F0 | 0e 00 | ident = 0xFE31 | … | AA 0F`** ——
即 minihost 里 `send_acked(frame(0xfe08, header), 0xfe31, 0)` 所期待的
**boot 头 ACK**。也就是说：

- 通道对（STP task 2）、帧格式对（AA F0 + 转义 + 校验）、
- **0xfe08 头的内容对**（原厂 mnld 的 106 字节模板就是它）、
- DSP 固件**接受并回应**了。

这是这条线从零开始第一次拿到 DSP 的正向响应。

**随后镜像分片也被 ACK 了**（同一次发送：`0xfe08` 头 + `0xfe0c` 第 1 片，
载荷取自 libmnl 偏移 `2525408` 起的 1400 字节）：

```
consys-rx: len=22 aaf0 0e00 31fe …            ← boot 头 ACK (0xFE31)
consys-rx: len=18 9d200cc9 aaf0 0600 32fe 0100 3701 aa0f 8506
                  └ AA F0 | 06 00 | ident=0xFE32 | seq=01 00 | … | AA 0F
```

`0xFE32` + `seq=1` 正是 minihost `send_acked(..., 0xfe32, seq)` 要的**分片 ACK**。
所以：**boot 头 ✓、镜像分片 ✓、两个 ACK ident 都对上了**，
整条 `session()` 的机制已经全部跑通，剩下只是"把 100 多片发完 + 每秒组帧"。

**批量灌 33 片失败 → 必须"逐片等 ACK"（与 minihost 的 `send_acked` 一致）**

把 `0xfe08` 头 + 33 个 `0xfe0c` 分片（共 45663 字节）一次性 write 进去，
结果只回来 2 个 `0xfe32`，其中一个还是 `seq=0000`：

```
consys-rx: len=18 …aaf0 0600 32fe 0000 3601 aa0f…   ← seq=0，不是我们的 1..33
```

原因很清楚：STP 窗口有限（`write` 会返回 `-ENOSPC`），**DSP 要求逐片确认**——
这正是 minihost 用 `send_acked(..., 0xfe32, seq, retries=5)` 而不是批量发的原因。
所以接下来必须在设备侧写一个"发一片 → 读 ACK → 发下一片（超时重试 5 次）"的循环，
不能在主机侧拼成一个大 blob 灌下去。

**第二次尝试（分片文件 + 50 ms 间隔）也没拿到回读**

把 34 个分片拆成文件传到设备，`for f in /tmp/frag/*.bin; do cat $f >&3; sleep 0.05; done`：
传输成功（34 个文件），但回读仍是 **0 字节**，随后链路又断（`No route to host`），
没能取到内核日志确认 ACK 数量。

结论：**光靠 sleep 间隔不够，必须真的"读到 ACK 再发下一片"**（即实现
`send_acked` 的同步语义：发 → 读 → 匹配 `0xfe32(seq)` → 超时才重试）。
在 bash 里做需要可靠地读帧（`exec 3<>` + `read -N` 按帧头长度解析），
建议直接写一个小的静态编译 C（B 上没 python3），逻辑照抄 `minihost.py` 的
`Link.send_acked`，跑完 33 片再看 `0xfe05`/每秒组帧。

另外：**每次重连都要重做 `/32` 路由**（`ip neigh flush all` + `ip route replace
10.15.20.83/32 dev enp0s20f0u5 src 10.15.20.1`），本轮已两次因此中断。

**最短可用路径**：① 模拟抓帧（1 会话）→ ② 内核在 open 时发该序列 + 维持 keep-alive/ACK
（DSP 才会持续吐数据）→ ③ 先把 DSP 帧原样交给用户态 daemon，看能否拿到测量值 →
④ 若 DSP 支持 NMEA 模式就最省事，否则再决定要不要自己算位置。

**换了个更聪明的入口：直接看 `R_ARM_RELATIVE` 填的函数指针槽**

`.rel.dyn` 有 810 条重定位，其中 **40 条的 addend 落在 `.text`** —— 这些就是运行时才
填进去的函数指针，静态扫 `.data` 当然找不到（`.data` 里那些位置在文件里存的是 addend
而不是指针）。按这个思路直接命中一张**分发表**：

```
0x2cba2c: id 0   0x2112d(fn)   0x1c111(fn)
0x2cba40: id 1   0x2112d       0x1c111
0x2cba54: id 2   …
0x2cba68: id 3   …             （表项 0x14 字节，id 从 0 递增，另有 -1 作哨兵）
```

`0x2112d` 正好落在前面用线程名串定位到的 MNL 引擎区（`0x20dbc..0x21498`），所以这张
表就是 **MNL 消息号 → 处理函数** 的分发表，id 是 0/1/2/… 这种小整数，不是我们之前
假设的 `0x2xx`/`0xfe0x`（后者是 DSP 帧里的字段，不是 host 分发表的键）。

**另一个重要的负结果**：全文件 4 字节字面量等于 `0x1152e/0x1152f/0x1152d/0x1152c`
的 **0 处**，`.rel.dyn` 槽里也没有。也就是说那个「通用发送包装」**没有任何静态引用**
—— 要么是通过 `add rX,pc` 的偏移表算出来的地址，要么根本是别的构建遗留的死代码。
接手时先验证它是不是活的（`r2` 里查 `axt` 空+无字面量引用，优先怀疑后者），
否则会把时间花在一条不存在的路径上。

**方法论结论**：以后这类"符号被剥、又全是函数指针"的二进制，第一步就上 `r2 -A` + `axt`，
不要再花几轮做 grep 式特征扫描——三小时的特征搜索，radare2 一次命令就给了答案。

#### 续十：静态逆向了 stock libmnl，拿到 MNL 帧的排队格式和传输路径

（原厂 `libmnl.so` 2.9 MB 是 **ARM 模式**代码——和 LineageOS 那份 Thumb 版不同，
`llvm-objdump --triple=armv7-linux-gnueabi` 才能看；导出符号 `mtk_gps_dsp_init`
在 **0x217b8**，是 Thumb，混编。）

**1) 消息排队格式（`begin`=0xb4ec / `alloc`=0xb3ac / `send`=0xb5e0）**

```
frame[0] = 0xA5
frame[1] = 0x00
frame[2] = 消息 id
frame[3] = payload_len >> 8
frame[4] = payload_len & 0xFF
frame[5] = (frame[1]+frame[2]+frame[3]+frame[4]) & 0xFF   // 4 字节和校验
frame[6 ..] = payload                                    // 正好 payload_len 字节
frame[6+len] = 0xA3                                      // 尾标记，send 时写
总长 = payload_len + 7
```
`begin(id, len, &out)` 返回 `frame+6`，即调用者直接往 payload 里填东西。

**2) 但这个 0xA5/A3 头不上线**：flush（0xbab0 / 0xbaec）只把 **payload 本体**
（`[ctx+0x18]+[ctx+0x24]`，长度取 header 里的 len）交给路由器 0xad64，再由
**dispatcher 0x975c** `write(fd, payload, len)`。所以**一次 write 到 `/dev/gnss0` 就是一个
MNL 消息，没有长度前缀**（STP 层负责分帧）。dispatcher 的表项间隔 0x420，
`+0x440`=fd、`+0x444`=类型，选择子 3/4 分别对应 DSP（stpgps）和 AGENT socket。

**3) 消息 id 目录**（从 API 包装函数读出）：`0x01`、`0x03`、`0x14`、`0x70`、`0x71`，
另有通用 `send(id, buf, len)`；路由器里还会按 `0x0a 0x0b 0x22 0x24 0x32 0x34 0x36
0x40 0x41 0x43 0x45 0x47 0x49` 分流。`0x01`/`0x14` 的载荷固定 0x31(49) 字节，
由 0xbd52 从全局配置结构填。这些 id 同时被 MNL 的 shell 命令表用到
（`MNL_Shell_parser_proc`，含 `mnlsh0000>` 提示符）。

**4) 实测（关掉 WiFi/BT，`/dev/gnss0` 保持打开）**
- 256 个单字节 id → 0 回应；
- 按上面的 0xA5 帧格式扫 256 个 id（空载荷）→ 0 回应；
- `0x01`/`0x14` 带 49 字节全零载荷、`0x03`/`0x70`/`0x71`/`0x02`/`0x00` → 0 回应。
结合第 2 条（头不上线），这些探测**形式本身就不对**：DSP 收到的是裸 payload，
所以下一步该发的是"真正的消息内容"，而不是带头的帧。

**5) 卡在哪**：MNL 与 DSP 之间是**多步握手**（版本交换 `MNL_VER_18101202ALPS05_5.40_25`
/ `MT6628_DSP_0201_0036`，NV 读写 `gfns_nv_host_proc_nv_down_start/_data/_end`、
`nv_up_start/_data/_end`，时间注入，然后才 start 输出 NMEA）。每一步的 payload 布局都要
从代码里逐字段抠，工作量按天计；而且没有任何一处本地参考能核对字段含义。

**可复用的定位方法**（下次接着干从这里开始）：
- `begin`(0xb4ec) 的调用点 = 所有"发消息"的地方（13 处，集中在 0xbfc4-0xc14e 的 API 包装层，
  每个包装一个固定 id）；每个包装只有一个调用者，往上一层就是具体功能/命令；
- `send`(0xb5e0) → 0x9a08 唤醒发送线程 → flush(0xbab0/0xbaec) → router(0xad64) → write(0x975c)；
- 帧头/校验的权威代码在 `alloc`(0xb3ac) 的尾段（0xb486-0xb4d4）。

#### 续九：想直接把原厂 libmnl 跑起来抓帧，被 32 位 bionic 启动卡住

思路（用户 15:0x 同意）：把原厂 Android 的 `libmnl.so`/`mnld` 跑起来，给它们一个假的
`/dev/stpgps`，把 MNL 启动帧抓下来再回放进 `/dev/gnss0`。准备了什么：

- `system.img`（sparse 2.35 GB）→ `simg2img` → `debugfs` 抽出 `bin/linker`、`lib/`、`lib64/`、
  `vendor/{bin,lib,lib64,etcfirmware}`。注意这是 **system-as-root**：路径是 `/bin/linker`、`/lib`，
  不是 `/system/bin/linker`；`rdump` 要求目标目录**不存在**，否则报 `File exists`。
- 原厂 `libmnl.so` 是 2936596 B（比 LineageOS 那份 2411928 B 大），**导出了 `mtk_gps_dsp_init`
  等符号**，而且 `strings` 里有 `/dev/stpgps`、`/dev/gps_emi`、`/data/misc/EPO.DAT` ——
  说明**打开设备的就是 libmnl 自己**，不需要 mnld。
- 自写 stub（`clang --target=armv7-linux-gnueabi -nostdlib -fuse-ld=lld`，`_start` 里
  直接 syscall 打日志 + `dlopen("/vendor/lib/libmnl.so")` + 调 `mtk_gps_mnl_run`）。

结果（两条路都走到同一个死点）：

1. **qemu-arm**（宿主 chroot + binfmt）：64 位 Android 程序（`/system/bin/sh`）在 qemu-aarch64
   下正常；但**所有 32 位 bionic 程序**（mnld、ccci_rpcd、aee_core_forwarder、自写 stub）
   都在 libc 的第二个构造函数（`__libc_preinit`）里 `futex_wait` 卡死。换 qemu 5.2 / 7.2、
   换 chroot/binfmt 都一样；stub 有 `stub: start` 出现过一次，说明是竞态不是必然。
2. **直接在 Gemini 上跑 32 位**（`CONFIG_COMPAT=y`，比 qemu 快、真机环境）：linker 能加载、
   `dlopen` 能用（先 `dlopen("/system/lib/libcutils.so")` 提供 `property_get`，
   bionic 的 `RTLD_GLOBAL` 是 0，flags 只认 1/2，`0x102` 会报 invalid flags），
   **但同样卡在 `__libc_preinit` 的 futex**（`/proc/<pid>/syscall` 显示 `futex_do_wait`，
   `wchan=futex_do_wait`、utime=0，说明是阻塞不是自旋）。
   试过失败的手段：伪造 `/dev/__properties__`（128 KiB，magic `PROP`/version `fc6ed0ab`）、
   把 `/sys/devices/system/cpu/online` bind 成空文件、换 `MALLOC_*`。都无效。

**结论**：动态执行原厂 GPS 用户态这条路，卡在 bionic 启动，不是我们的 stub 写法问题
（连原厂 mnld 也卡）。要继续就得先解决"bionic 32 位在非 Android init 环境里的 `__libc_preinit`
死锁"，收益不确定。现场留下的东西：设备上有 `/system/{bin,lib}`、`/vendor/{bin,lib}`
（linker + libc/libm/libdl/libstdc++/libcutils/liblog + libmnl + 自写 stub），
宿主上有 `/tmp/androidsys`（完整抽取）和 `/usr/bin/qemu-arm-static`(5.2) + binfmt 注册。

**仍然成立的硬结论**（这一轮没有推翻任何一条）：原厂包里没有 GPS 镜像、原厂 defconfig 不启用
EMI 与 AFE GPS 位、我们与原厂的软件使能步骤等价、CONSYS 对 func_ctrl 回 ACK 后再无任何字节。
所以差距只能在 "DSP 需要 MNL 启动帧" 或 "DSP 侧固件/时钟" 二者之间，目前证据更偏前者但无法证实。

#### 续八：原厂 Android 包到手，EMI 假设被否，DSP 被证实"活着但不出数据"

**下载**：Planet 支持 wiki（`support.planetcom.co.uk/index.php/Gemini_Firmware`）的固件链接全部可用。
本机用 8 段并发 `curl -r` 重下 `Gemini_x25_x27_FOTA6_06052019.zip`（1,345,500,393 B）约 2 分钟；
注意 aria2 那次报"下载完成"其实只有 30 MB（残缺），单连接限速 ~180 KiB/s，多连接能跑满。

**原厂包里没有 MNL.bin**（`system.img` → sparse 2.35 GB → `simg2img` → `debugfs`）：
`/vendor/firmware/` 只有 `ROMv3_patch_1_0/1_1_hdr.bin`、`WIFI_RAM_CODE_6797`、`WMT_SOC.cfg`、
modem 镜像和 `pcm_*.bin`。再查原厂内核 defconfig（`lineage-geminipda/android_kernel_planet_mt6797`）：

```
CONFIG_MTK_GPS=y    CONFIG_MTK_COMBO_GPS=y
# CONFIG_MTK_GPS_EMI is not set            ← EMI/MNL.bin 那条路原厂根本没编
# CONFIG_MTK_GPS_REGISTER_SETTING is not set  ← 原厂连 AFE 0x14 的 GPS 位都不设
```

结论：**原厂 GPS 只要 `func_ctrl(GPS,on)` + 拉 LNA 引脚**，EMI 镜像和 AFE 位都不是必需。
（0041 的 EMI 加载器和 0040 的 AFE 位因此是"余量"，无害但用不上。）

**原始传输层抓包（决定性）**：在 `mt6797-consys-stp-session.c` 的
`mt6797_consys_stp_session_receive_locked()` 顶部临时加 raw rx dump（由 GNSS 上电时 arm 400 条），
WiFi/BT 关掉后开 `/dev/gnss0` 读 12 s，14 秒内**只有两帧**，两次 open 完全一致：

```
consys-rx: len=4  82000082
consys-rx: len=11 824005c702060100002888
```

即：① STP 控制帧；② STP 头 `82 40 05 c7` + WMT 事件 `02 06 01 00 00`（func 0x06 = GPS on，回 0x00 成功）
+ CRC `28 88`。**之后 12 秒一个字节都没有** —— 所以不是分帧/通道/CRC 解析问题（那些都在
`receive_locked` 之后），而是 **CONSYS 侧确实没有产生任何 GPS 数据**。
（调试代码验证完已从工作树移除，`tools/check-kernel-patches.sh` 恢复 59 文件全一致。）

**由此剩下的唯一解释**：DSP 在等 `mnld`/`libmnl` 那一侧的 MNL 启动/配置帧（我们目前一个都没发）。
libmnl.so 静态逆向已定位到：`read/write` 薄封装（`0xf370`/`0xf386`）、DSP 发包器 `0x8cd4`（2 项 fd 表，
`+0x440` fd、`+0x444` 类型）、按消息类型分派的大 switch（`0xa48c`，case 0x0a/0x0b/0x22/0x24/0x30/0x32/
0x34/0x35/0x36/0x40/0x47/0x49…），以及 mnld 自己那层 4 字节头 + LE16 长度（case 0x32 校验 `len+4==总长`）。
下一步建议：**用 qemu-arm + 原厂 `system.img` 里的 Android linker 直接跑 libmnl，把写往
`/dev/stpgps` 的字节抓下来**（比纯静态逆向快得多，材料都在 `~/Downloads/gemfw` 和
`sources/vendor-gps-android/`）。

#### 续七：按 vendor 的 EMI 思路补齐了（0041），并从官方 Android 仓库里挖了 GPS 全家桶

**新发现（vendor `gps/gps_emi.c`）**：GPS 引擎的运行内存是
`gConEmiPhyBase + 1 MiB` 的 1 MiB 窗口（CONSYS 共享 EMI 里），vendor 在开 GPS 之前会
① 把该窗口清零 ② 尝试从 `/vendor/firmware/MNL.bin` 读一张 ≤1 MiB 的镜像拷进去
③ 用 EMI-MPU **region 20** 给它设权限（`SET_ACCESS_PERMISSON(FF,FF,FF,FF,FF,N,FF,N)`）。

已按此实现并部署（`patches/kernel/0041`，`mt6797-consys.c`）：
- probe 时 map `shared_mem.start + 1 MiB`；
- 每次 GPS 上电前清零窗口 → `request_firmware_direct("MNL.bin")`（可选，缺失不报错）→
  `arm_smccc_smc(0x82000209, start, end, 0x00b6da28 | 20<<27)` 设 region 20。
- 实测（设备 B，kernel #124）：`GNSS image MNL.bin not installed (-2), EMI window left empty`，
  region 20 的 SMC 返回 0（成功），Wi-Fi/BT/GNSS open 全部正常。

**从官方 Android 侧扒料的结论**（`lineage-geminipda` 组织的 vendor/system/device 三个仓库，
blobless 克隆后逐个 `git ls-tree` 查过）：

- `proprietary/vendor/firmware/` 里**没有 MNL.bin**，只有 `ROMv3_patch_1_0/1_1_hdr.bin`、
  `WIFI_RAM_CODE_6797`、`WMT_SOC.cfg` 等；`system_geminipda` 的 `vendor/firmware/` 同样没有。
- `WMT_SOC.cfg` 内容确认了我们此前的假设：`co_clock_flag=0`、`wmt_gps_lna_enable=0`、
  `wmt_gps_lna_pin=0`、`coex_wmt_ant_mode=1`。
- GPS 用户态是 `vendor/bin/mnld`（171 KB）、`vendor/lib{,64}/libmnl.so`（32 位版 **2.4 MB**，
  已 strip）、`vendor/lib64/hw/gps.mt6797.so`（51 KB）。`libmnl.so` 里有
  `MNL_THREAD_DSP_INPUT`、`mtk_gps_mnl_run` 等符号，说明 **MNL 协议帧就是主机与 GPS DSP
  之间的实际接口**。
- 结论：**SOC 版 MT6797 的 GPS 不从文件加载固件**（`gps_emi.c` 那条 `/vendor/firmware/MNL.bin`
  路径在这个平台上没有对应文件，属 MT3326 外置芯片时代遗留），接收机之所以沉默，是
  因为缺少 `mnld` 那套 **MNL 握手/启动命令**，而不是缺一块固件文件。

已把这批 Android GPS 二进制存进 `sources/vendor-gps-android/`（libmnl.so、mnld、
gps.mt6797.so、WMT_SOC.cfg），供后续逆协议使用。

**下一步的全部选项（都需要较大投入）**：
1. 逆 `libmnl.so` 的 MNL 帧格式（strip 过的 ARM，2.4 MB）→ 用 `/dev/gnss0` 的 write 复现启动序列；
2. 找一台还能跑原厂 Android 的 Gemini（或任何 MT6797 机器）抓 STP task 2 的流量做样本；
3. 把 MNL 协议当成独立项目立项，GNSS 先挂起。

**顺带确认**：`gps_emi.c` 的 `write()` 是空实现，镜像只能由内核自己 `request_firmware` 读，
所以"从用户态灌镜像"这条路在 vendor 设计里不存在——我们 0041 的 `/lib/firmware/MNL.bin`
落点与之一致。

### 2026-11-05 续四：空闲 / 内存体检与优化（实测数据）

面板冻住的真因（上一节）修完后，按"收益/成本"做了一轮体检。基线（设备 B，kernel #113，
纯 stock Plasma）：启动 14.7 s、失败单元 0、**空闲 CPU 4.9%**、内存 1.3/3.6 GB、
soc 45 °C、journal 28.8 MB、磁盘 4.7/57 G。顺带发现**两台 Gemini 都是 3.6 GB 可用内存**
（文档原先写 2 GB，已改）。

已做（都有前后对比）：

1. **采样器 `gemini-fg-log` 从"每秒一行"改成"变化才写 + 30 s 心跳"**：写盘从
   ~7800 B/min 降到 ~200 B/30 s（约 20×），`kworker/u41:0-flush` 和 `systemd-udevd`
   直接从 top 里消失（原来它们在空闲时合计约 8% 单核）。读错（ERR）仍然逐行记录。
2. **关掉 Discover 通知器**（`~/.config/autostart/…discover.notifier.desktop` 里
   `Hidden=true`）：75 MB RSS，每 20 s 拉一次更新检查，而这台机器是刷镜像更新的。
3. **kded 模块 32 → 17**（-10~15 MB）。**踩坑：配置文件是 `kded5rc` 不是 `kded6rc`**
   —— KF6 的 kded 仍然 `openConfig("kded5rc")`（`kded/src/kded.cpp:isModuleAutoloaded`，
   组名 `Module-<pluginId>`、键 `autoload=false`）。写成 `kded6rc` 完全不生效；而且
   "重启 kded 后 `loadedModules` 变少"是懒加载假象，要等 ~20 s 再数（否则会误判成功）。
4. **关掉 blur / contrast 两个 KWin 效果**（panfrost 上最贵）。验证不是靠肉眼：读
   `busctl --user --machine=gemini@.host call org.kde.KWin /KWin org.kde.KWin
   supportInformation` 里的 "Loaded Effects" 列表，blur/contrast 已经不在里面。
5. **清掉 UPower 4 套陈旧历史**（`MT6351_FGADC-15/17/18`、`generic_id`，内核版本变更遗留的
   对象名），这类残留就是"第二个电池对象 0%"的来源。
6. **GPU devfreq 轮询 50 ms → 200 ms**（`gemini-devfreq-tune.service`）：simple_ondemand
   默认 20 Hz 唤醒，空闲时纯浪费。

试过但**放弃**：PowerDevil 的"闲置调暗"（`DimDisplayIdleTimeoutSec=180`）会把背光压到
**26/1023（几乎全黑）**，用户明确不要 —— 保持"永不调暗、永不关屏"。

记录待议（有数据但不值当）：`soc-thermal` 的 DT `polling-delay = <100>`（10 Hz，实测
`thermal_temperature` 事件 9.6 Hz）让 thermal kworker 常驻约 6% 单核。改成 250 ms 需要
刷 boot.img，而原注释写明 100 ms 是为"十核满载快速升温"定的安全值，收益仅约 0.6% 整机
→ 暂不动。

**GNSS 结论（有驱动、没通）**：`/dev/gnss0` 存在、`gnss_mtk_consys` 已加载，但 open 直接
`EIO`，dmesg 只有 `mt6797-gnss 18070000.consys:gnss: GNSS power transition failed: -512`。
调用链：`mt6797_gnss_set_power → mt6797_consys_gnss_set_power → func_wmt(…, 2, true)` →
STP `wait_for_completion_interruptible_timeout`；-512 = ERESTARTSYS，说明 CONSYS 没有回应
GPS 的 FUNC_CTRL 事务。真要打通需要研究 CONSYS/WMT 的 GPS 侧固件与补丁流程，不属于调参。

启动时间：`systemd-analyze` 14.7 s（kernel 2.2 + userspace 12.5），关键链
`local-fs.target`(6.4 s) → `basic.target`(7.3 s) → wpa_supplicant/NM(12.2 s) → sshd →
`multi-user.target`(12.5 s)。`gemini-config apply` 单独跑只要 1.65 s（开机时 4.9 s 是竞争
导致），所以启动项优化空间有限，暂不动。

### 2026-11-05 续三：面板"冻住"的真因是闲置关屏（PowerDevil 默认值）

追了一轮，之前"面板冻住、重启 plasmashell 无效、reboot 才好"的现象，根因不是合成器
也不是 KOS（这台 B 跑的是**纯 stock Plasma**，没有任何 kos 包/单元）：

- 症状时间点非常整齐：**登录后约 10 分钟**冻一次（09:44 登录→09:55 冻；10:31 登录→
  10:41 冻），而 KDE 的 PowerDevil 默认值就是 ~5 分钟调暗、~10 分钟关 DPMS。
- 现场取证：`/sys/class/drm/card0-DSI-1/dpms` 已经是 **Off**，
  `/sys/class/backlight/backlight/brightness` 被压到 **26/1023**（几乎全黑）。
- mtk-drm 的 DSI 面板**不响应 DPMS 关**、背光也不会灭，所以屏幕停在最后一帧：
  时钟/电池/任务栏全是那一刻的画面，此时用 SSH 截图（screencopy 走合成器）看到的东西
  与实际屏幕不一定一致，排查时极容易误判成"合成器卡死"或"面板 applet 不刷新"。
- 修法：给镜像加 `rootfs/overlay-linux-gemini/etc/xdg/powerdevilrc`（AC/BAT 都不调暗、
  不关屏、不挂起、`PowerButtonAction=16`），和 `kscreenlockerrc`（永不自动锁）配套。
  设备上直接写 `/etc/xdg/powerdevilrc` + `~/.config/powerdevilrc` 并重启
  `plasma-powerdevil.service` 即可，不用刷机。
- 判据：开机后放置 >12 分钟，`dpms` 仍为 `On`、`brightness` 不变、面板时钟与 `date` 一致。
- 同一机制对所有桌面都成立，所以一并改：XFCE（Arch/Kali）加
  `xfce4-power-manager.xml`（`dpms-enabled=false`、`blank-on-*=0`、`inactivity-*=14`），
  Hyprland 的 `hypridle.conf` 与 niri 的 `swayidle` 去掉 `dpms off` /
  `power-off-monitors`（锁屏保留）。XFCE/Hyprland/niri 侧是按同一原理改的，**未实机验证**。

**面板会用"最后一次渲染的画面"骗你（判据：对时钟）**：上一轮开机 09:45 面板正常，
09:55 之后整条面板停止更新（时钟停在 09:55，而 `date` 是 10:28）；期间新开窗口能正常
显示、任务栏不加按钮、把充电状态从 Charging 改成 Not charging 也不变。**重启
`plasma-plasmashell.service` 无效**（面板画面还在、桌面反而变黑），`systemctl reboot`
才恢复（下次开机约 10 分钟又冻）。注意这台机器（B）跑的是**纯 stock Plasma**、没有
NextKDE/KOS（无 kos 包、无 kos 单元、无 `~/.local/libexec/kos-platform`、
`nextkde.prebaked` 也不在），所以这是 Plasma/KWin 自身的问题；
`panelById(2).widgets.length` 返回 0 只是 API 对不上，不能拿来当判据。
查电源/网络前先对一眼时钟。

---

#### ★ 2026-11-05 晚：boot 头/分片已经"全 ACK"，但 DSP 灌完镜像就彻底静默（实测矩阵）

工具变了：`tools/gnss-minihost/dsp-sender.c` 已重写成 **freestanding C**（不用 libc，
raw arm64 syscall），`tools/gnss-minihost/build.sh` 用
`clang --target=aarch64-linux-gnu -nostdlib -static -fuse-ld=lld` 0.6 s 出 25 KB 静态 ELF。
**arm64 容器那条路彻底废了**（qemu-aarch64 里 `apk add gcc` 挂 31 分钟），
现在改一行代码 → 编译 → scp → 跑，一轮 20 秒。
新实验开关：`-x`(raw rx hex) `-S`(解扰) `-Y`(厂商 49 字节配置变体) `-U`(文档里的 8 条 setup 命令)
`-I n`(空载荷 ident 扫描) `-W n`(0xfe05 码扫描) `-P`(下载完再塞一片，看下载态) `-T`(真实 GPS 时间)
`-y`(每秒补 0xfe08) `-H HEX`(整份 boot 头) `-c n`/`-e`/`-j` `-g ms` `-f frag` `-t n`
（数值参数要贴着写，`-t3`，`-t 3` 只有部分能解析）。

**boot 头结构（今天定死两条）**
- `offset 0 = 26` 是**头部自身长度字段**（(106-2)/4 = 26 个字），改成 40 就再也收不到 `0xFE31`。
- `offset 22 = 分片数`，固件真的按它收：26→收 26 片、33→收 33 片、44→收 44 片。
- 模板里 `offset 15..18 = 45 00 80 04`（= 0x04800045 = 69 页 = 35328 B），
  `ceil(35328/1400) = 26`，正好等于模板里的 26 —— **说明这份模板是一份"真头"，
  对应一张 35328 字节的镜像**（表里唯一 0x47/0x45 档是 MT6759 的那张），不是随手编的。
- 改成 0x04800058 / 0x04800078（45056 / 61440 B）配对应分片数，**DSP 照样沉默**。

**下载态是"会关"的（重要）**
`-P` 在 33/33 全 ACK 之后再发一片 `0xfe0c`，**没有任何 `0xFE32`**
→ 固件在下完最后一帧就把下载会话关了。也就是说：它不是"还在等更多分片"，
而是**认为传输完成、随后没有把引擎跑起来**（`0xFE2C` 永远不到）。

**今天在 B 上试过、全部"全 ACK + 零输出"的组合**

| 实验 | 结果 |
|---|---|
| 镜像 45064 / 45056 / 61600，起点前移 2048 | 全 ACK，静默 |
| 每秒 `0xFE00/0xFE01/0xFE04/0xFE1C/0xFE05(29 00)` | 静默 |
| `0xFE01` 填真实 GPS 周内时（minihost.run_second 算法） | 静默 |
| 每秒补一帧 `0xFE08`（106 B 头 / 改成 10 B 零） | 静默 |
| `0xFE05 [code,00]` 扫 0x00–0x40，每个 150 ms | 静默（连 NAK 都没有） |
| 空载荷扫 ident `0xFE00`–`0xFE2F` | 静默 |
| 49 字节厂商启动配置（ixoo patch 0439 里那份：TCXO 26 MHz/2000 ppb/1 s，芯片字 0x800000f0+0xffff6797） | 静默 |
| 同上加 `0x01/0x0c/0x1c` 前缀（就是文档里"少见"的 0xFE05 0x0C/0x1C） | 静默 |
| 文档 step-5 的 setup 顺序 `0x32,0x0A,0x32,0x36,0x2A,0x34,0x0F,0x15`（各 2 字节）+ 10 B 0xfe08 + 真实时间 + 44 片/61600 B | 静默 |

**公开文档里的关键缺口（`sources/reference-ixoo-mainline/docs/hardware/gemini-gnss-driver.md`）**
这份文档本来就在仓库里，今天才细读，它把"我们缺什么"写得很直白：

1. boot 头 106 字节"**libmnl fills with the image's size and addresses** and with
   chip-dependent settings" → **镜像尺寸 + 加载/执行地址是运行时填的**，
   我们手里的 mnld 静态模板只有尺寸字，地址那部分是全套里唯一还没有的值。
2. step 5 实际发了 **44 片 / 61440 字节**（= 0x78 页），与表里 MT6797 条目自带的
   0x04800058（88 页 = 45056）**不一致** → 说明商用那份 libmnl 的 MT6797 条目很可能是
   120 页档（我们的两份 dump 都是 88 页档）。
3. **最后一帧之后约 7 ms DSP 就发 `0xFE2C`**（不是等主机再发什么），所以"全 ACK 但
   连 `0xFE2C` 都没有"只能是**镜像/头没被接受**，不是缺每秒帧。
4. setup = `0xFE05`，**u16 命令 + 参数**，step 5 顺序 `0x32,0x0A,0x32,0x36,0x2A,0x34,0x0F,0x15`
   （参数值仍然没公开；我们只发了 2 字节命令体）。
5. 每秒集里 `0xFE08` 只有 **10 字节**（不是 106），`0xFE03` 是"卫星+星座"2 字节对的
   追踪表/搜索表两张（6 B 与 126 B），`0xFE05` 2 字节 = 命令 0x29。

**静态逆向的两条新负结果（别再重复）**
- 镜像表在这两份 libmnl（stock 2936596 / LineageOS 2411928）里**没有任何静态引用**：
  没有 4 字节字面量、没有 `.rel.dyn` 的相对重定位指向它、`movw/movt` 拼出来的常量
  也没有一个落在 `[0x6388, 0xe0b38)`（之前那次扫描的过滤条件把 .text 全排除了，
  已经修正重扫，结果仍是 0）。所以"镜像地址"要么经运行期计算（找不到常量），
  要么根本不从这张表走。
- `mtk_gps_dsp_init`(0x217b8) **不是镜像加载器**，它只是把 115200 波特率、TCXO、
  芯片版本等打进 BINFO 日志；`mnld` 里 `0x365f8` 那帧同样没有任何引用（死数据）。
- 用 unicorn 把 **232 个导出函数**逐个跑（假 PLT，r0/r1/r2 给零块）时：
  没有一个读 MT6797 镜像、没有一个 `write()` 出帧、没有一个建线程；
  命中的"镜像区间读"都是 rodata 里别的表（如 0x1d8ee0、0x280013）。

**结论**：传输层（boot 头 + 33 片）100% 通，卡点已经收敛成**两个数据缺口**——
① boot 头里"镜像尺寸 + 地址"那部分（用 35328 字节那张模板的字段位置去猜没用，
DSP 会静默拒绝）；② setup 那 8 条 `0xFE05` 命令的参数。这两样都只存在于
ixoo 的私有 params 里，或者存在于 libmnl 的运行期代码中——而后者目前找不到
任何静态入口，下一步只能上真正的反编译器（Ghidra）在 `.text` 里从
`0x975c`（唯一 `write()` 的调用点）/ 路由表反推调用者，或者想办法把原厂
`mnld` 跑起来直接抓包（32 位 bionic `__libc_preinit` 的 futex 还挡着）。

## ★ 2026-11-06 凌晨：Gemian 抓包环境（plan B）状态与踩坑

目标：在真机上跑原厂 `mnld`，用 LD_PRELOAD 拦它的 `write()/read()`，抓出 106 字节 boot 头
的真实字段 + 八条 `0xFE05` setup 的参数（我们逆向缺的就是这些）。

### 已经跑通的
- `tools/gnss-capture/flash-gemian.sh` 一次会话刷 boot(p22) + linux(p29)，**单次约 4 分钟**
  （5 GiB，38 MB/s）。进度只能从 `~/debian-inspect/spft-gemian/flash.log` 里读
  `"% of image data"`；脚本 stdout 有时只显示到 "starting SP Flash Tool"，
  所以**用 `tail` 那个 log 看进度**，别以为没在走。
- **顺序必须是**：先起 SPFT（等 log 出现 `Search usb`），再 `ssh reboot` 设备。
  反过来一定抓不到 preloader（只有 ~2 s 窗口），白等 120 s。
- Gemian 用 `/data/system.img`（642 MB，内嵌 Android 树）当容器的 `/system`，
  不需要分区、不需要 Android 分区：`system.mount` + `/usr/lib/lxc-android/mount-android`
  + `pre-start.sh`（把 `/system/boot/android-ramdisk.img` 解到 tmpfs）。
- **LD_PRELOAD 注入 mnld 的正确做法**（已验证）：在 `/var/lib/lxc/android/pre-start.sh`
  末尾追加
  ```sh
  cp -f /root/libcap.so "$LXC_ROOTFS_PATH/libcap.so"
  sed -i "/^service mnld /a\    setenv LD_PRELOAD /libcap.so" "$LXC_ROOTFS_PATH"/init*.rc
  ```
  然后 `systemctl daemon-reload && systemctl restart lxc@android`（restart 要 setsid 后台，
  前台会拖到 ssh 超时）。验证：`tr '\0' '\n' < /proc/<mnld pid>/environ | grep LD_PRELOAD`。
- 容器 shell 是 Android 8 的 `sh`，**PATH 里没有 `/system/bin`**（`ls`/`setprop` 会 not found），
  且**容器里没有 `/tmp`**；日志要写 `/data/misc/gps/`（init 会创建）或 `/data/local/tmp`。
  宿主机侧路径：`/var/lib/lxc/android/rootfs/data/misc/gps/cap.log`。

### 走不通的（别再试）
- **把 FOTA6(Android 8.1, 2019-05) 的 `mnld` 塞进 Gemian(2019-02) 的 system.img**：
  一路缺符号 `libgeofence → sp_report_race(libutils) → mpe_dr_*(libDR) → mtk_gps_get_mnl_info(libmnl)
  → android_get_exported_namespace(libvndksupport)`，即使把 8.1 的 `lib/` 整套覆盖进去，
  还会卡在 **linker namespace**（vendor 命名空间看不到 system 侧的 libdl）。
  结论：**混库不可行**。
- **整棵 FOTA6 `system.img` 换上去 + 用 Gemian 的 ramdisk**：init 启动到一半停住，
  `logd`/`vold` 变僵尸，`mnld` 根本不启动（ramdisk 与 system 的 `.rc` 树不是同一版本）。
  要用就得连 FOTA6 自己的 ramdisk 一起用，并且 `pre-start.sh` 里删 `on nonencrypted`
  那步要跳过，否则服务全不启动 —— 未验证。
- 设备侧的 `/system` 是 **ro loop**，`mount -o remount,rw` 会失败
  （`is write-protected`）：要改就 `systemctl stop lxc@android` → `lsof/fuser` 清干净 →
  `umount /system` → `mount -o loop,rw /data/system.img /system`，改完再挂回 ro。

### 当前设备状态（2026-11-06 00:5x）
- 宿主机镜像已恢复成**纯净 Gemian** 的 `data/system.img`（md5 f26a8e36…），
  `linux-gnss.img` 里另有 `pre-start.sh` 补丁和 `/root/libcap.so`。
  这次恢复 **还没刷到设备上**（刷机时 B 的 ssh 超时，没抓到 preloader）。
- 想让 B 进入刷机模式：先起 `flash-gemian.sh`（无 `--reboot`），等 `Search usb`，
  再 `ssh root@10.15.20.83 'systemctl reboot'`。
- B 当时 load average 13（容器 `init` 卡住 + `aee_core_forwarder`/`debuggerd` 崩溃风暴），
  随后 SSH/ICMP 全断、USB gadget 还在枚举但网卡不出现 → **需要长按电源 10 s 冷启动**。

## ★ GNSS/驱动适配进展总览（2026-11-06，汇报用）

### 一、已完成（真机验证）
1. **内核侧**：patch 0041（EMI region 20 权限 + 可选 `MNL.bin`，实测 `not installed (-2)` 属正常）、
   patch 0454（`/dev/gnss0` 退化为纯字节管道：`open()` = `wmt_func_on(WMTDRV_TYPE_GPS)` +
   LNA(GPIO69) 拉高，`read/write` 直通 STP task 2，`close` 反向）。Wi-Fi/BT 不受影响，
   可反复 open/close，无 OWNER_ERROR。
2. **帧格式**（真机逐字节对齐）：`AA F0 … AA 0F`；2 字节头（低 12 位 = len+4，高 4 位 = seq，
   host 侧恒 0）；2 字节小端 ident；2 字节校验和 = sum(4 字节头)+sum(payload) 取低 16 位；
   `0xde→de e0`、`0xaa→de df` 转义。
3. **DSP 镜像**：`libmnl.so`(`MT6797_DSP_0064_0175`) @ 偏移 **2525408**，**45064 字节**
   （page word `0x04800058` → 88×512+8）；边界由相邻条目链式自洽证明；
   两份厂商库（stock 2936596 / Gemian 2411928）都声明同一大小。
4. **下载会话（boot）**：`0xFE08`(106B 头) → DSP 回 `0xFE31`；随后 `0xFE0C`(seq_u16 + ≤1400B)
   → 回 `0xFE32`(echo seq)。**"26 分片墙"是我方 bug**：header **第 22 字节 = 分片数**，
   置 33 后真实 45064 字节镜像 33/33 全 ACK、退出码 0；置 43/44 也接受（分片数可写）。
   第 0 字节必须保持 `0x1a`（改了就连 `0xFE31` 都没有）。每片必须**收到 ACK 再发下一片**
   （STP 窗口小 + GNSS 任务 ring 满会丢帧，batching 只会掉数据）。
5. **工具链**：`tools/gnss-minihost`（`build.sh`，freestanding aarch64，无需 libc/libgcc），
   真机能跑完整 boot；`dsp-sender` 已废弃合并。

### 二、卡住的部分（全部是"缺厂商常量"）
| 缺口 | 已知 | 缺什么 |
|---|---|---|
| A. boot 头 106 字节 | 结构、校验、DSP 接受（回 0xFE31） | **镜像描述字段**：size/load addr/exec addr/密钥。我们用的模板其 size 字段 = `0x04800045`（35328B ≈ 26 分片），其实对应 MT6759 条目，不是 MT6797 真值 |
| B. `0xFE05` setup 序列 | 顺序 `0x32,0x0A,0x32,0x36,0x2A,0x34,0x0F,0x15` | 每条命令的**参数字节** |
| C. 1 Hz 帧 | `0xFE00`(4B)/`0xFE01`(17B)/`0xFE03`(6B+126B lists)/`0xFE08`(10B)/`0xFE1C`(空)/`0xFE05 29 00` | 内容 |

**判据**：分片 ACK 只是流控（无状态码、不重复 ACK），**永远不能**证明镜像内容/边界正确。
所以 33/33 全 ACK 之后 DSP 完全静默（原厂在最后一帧后 ~7 ms 就发 `0xFE2C` = `$PMTK010,001`），
说明它认为启动未完成。已排除的廉价实验：改分片数/偏移/长度（33/43/44、2523360、61600）、
空 payload ident 扫描 `0xFE00..0xFE2F`、真 GPS 时间基准、49 字节 GFNS 配置六种框法、
只发命令 ID 的 8 条 setup、重复 boot 头当 `0xFE08`、第二份厂商库镜像。

### 三、当前路线（plan B：抓原厂 mnld）
在 B 上刷 stock Gemian（3.18 内核 + `/data/system.img` 里的 Android 8.1 容器），
跑原厂 `/vendor/bin/mnld`，用 `tools/gnss-capture/libcap.so`（armv7 freestanding
`write/read/open/openat` 拦截器，经 `/var/lib/lxc/android/pre-start.sh` 注入 `LD_PRELOAD`）
把 boot 头 + setup 帧原样抓下来。ixoo 的参考工程就是这么拿到参数的（未公开）。
- **走不通的**：把 Android 8.1 的 `mnld` 混进 Gemian 的 system.img（缺 `libgeofence`→
  `sp_report_race`→`mpe_dr_*`→`mtk_gps_get_mnl_info`→`android_get_exported_namespace`，
  最后卡 linker namespace）；整棵 FOTA6 `system.img` + Gemian ramdisk（init 早期停住，
  `logd`/`vold` 僵尸）。
- **触发点**：老版 mnld 不绑 `mtk_hal2mnl`（新版才会），下一步验证它 init 给的
  `/dev/socket/mnld`（fd 8）监听口。

### 四、拿到常量后的剩余工作量
| # | 步骤 | 估时 |
|---|---|---|
| 1 | 用户态 GNSS daemon：boot + 保活 + 停止（现有 minihost 收敛） | 2–3 天 |
| 2 | 接收解析：`0xFE28/29/2A/2B/2C/3A/3B/4A/4B` 已映射（含 `ror 3 ^ 0x59` 解扰）→ 测量量 | 1–2 天 |
| 3 | 定位解算：星历 → 卫星位置 → 最小二乘 | 2–3 天 |
| 4 | Geoclue / locationd 接入 + 冷/热启动 | ~2 天 |
| 5 | 户外实测（ixoo 开阔地 158 s 首定位） | 半天 |

**总体**：协议/内核/镜像/分片 ≈ 70% 完成；剩余 30% 全部压在"缺那几十个字节常量"，
常量到手后约 **1–2 周**可跑出首个定位。

## ★ 2026-11-06 01:0x：plan B 本轮结论（未抓到；环境已刷回 Arch/NextKDE）

### 本轮做到了什么
- **Gemian 环境完全可用**：刷 p22/p29 → 3.18.41+ 起来、`/system` 由 `/data/system.img` 挂载、
  LXC 容器 active、`mnld` 运行且 **`LD_PRELOAD=/libcap.so` 生效**（`/proc/<pid>/environ` 验证）、
  `/var/lib/lxc/android/rootfs/data/misc/gps/cap.log` 记录了 mnld 全部启动 I/O。
- **拦截器本身工作正常**（cap.log 里能看到 `O /data/nvram/.../GPS`、`R 6 52 52 …/dev/stpgps…`、
  `O /dev/gps_emi -2` 等真实调用），只是 mnld 之后再没有任何 DSP 流量。

### 为什么没抓到
- Gemian 自带的是**老版 mnld（171228 B, 2019-02）**，它**不建** abstract socket `mtk_hal2mnl`
  （ixoo 那台是新版 241072 B，会建）。
- 它确实有一个 `/socket/mnld` 监听口（`/proc/net/unix` inode 7961，STREAM|SO_ACCEPTCON），
  但从 Debian 侧 `/dev/socket/mnld`、`/var/lib/lxc/android/rootfs/socket/mnld`、
  `/proc/<pid>/root/{socket,dev/socket}/mnld` 连接全部 **ECONNREFUSED**；
  写了个 armv7 freestanding `tools/gnss-capture/trig.c`（静态、raw syscall，发
  `struct.pack('<II',1,cmd)`）从容器内 `/socket/mnld` 发 `0x65/0x66`，同样没有触发
  `open(/dev/stpgps)`（cap.log 无增长）。
- 换新版的尝试全部失败：混库（缺 `libgeofence`→`sp_report_race`→`mpe_dr_*`→
  `mtk_gps_get_mnl_info`→`android_get_exported_namespace`，最后卡 linker namespace）；
  整棵 FOTA6 system 树 + Gemian ramdisk（init 早期停住，logd/vold 僵尸）。

### 留在磁盘上的可复用件（下次直接接着做）
| 文件 | 说明 |
|---|---|
| `~/debian-inspect/debian_boot_gnss.img` | Gemian boot，cmdline 已加 `root=/dev/mmcblk0p29 rootfstype=ext4 rootwait rw` |
| `~/debian-inspect/linux-gnss.img` | 5 GiB Gemian rootfs：root 免密 key、pys、`/root/{hal-send,hal-listen}.py`、`/root/libcap.so`、`pre-start.sh` 已打 LD_PRELOAD 补丁、**容器 system.img 已还原成纯净版** |
| `~/debian-inspect/sys81.img` | FOTA6 Android 8.1 完整 system 树 + Gemian ramdisk（未跑通，供以后试验） |
| `tools/gnss-capture/{libcap.c,trig.c,build.sh,flash-gemian.sh}` | 拦截器 / 触发桩 / 刷机脚本（脚本可用 `BOOT_IMG=… ROOT_IMG=…` 刷任意镜像，本次就是用它在一次会话里刷 boot+rootfs） |
| `~/gem-fota6/sys.raw.img` | FOTA6 system（2.5 GiB），`/vendor/bin/mnld` 241072 + `/vendor/lib/libmnl.so` 2936596 |

### 下次的可行路线（按代价排序）
1. **给老版 mnld 找真正的触发口**：在设备上 `strace -f -e trace=network` 或看它 fd 8 的
   `getsockname`；也可以直接把 `hal-send.py` 用的那次 ixoo 抓包脚本改成走文件 socket。
2. **从 Gemian 的 `gps.mt6797.so`(HAL) 入手**：它才是发起 `gps_init/gps_start` 的一端，
   跑一个只有 HAL 的 bionic 小进程（用 Android 8 的 linker + 静态 stub）去 connect mnld。
3. **不用 mnld**：把 FOTA6 system 树 + **FOTA6 自己的 ramdisk**（zip 里的 `ramdisk.img`）
   配上，并让 `pre-start.sh` 跳过删 `on nonencrypted`，让新 mnld 直接跑起来。
4. **纯逆向**：用 unicorn 模拟 `0x34138`（`mtk_gps_dsp_init` 真正调用的内部函数）+ 真实
   `mnl.prop` 配置，等它 `pthread_create` 出 DSP_INPUT 线程后 hook `write` 抓缓冲区
   （`tools/gnss-minihost/emu_dsp.py` 已有骨架，缺的是 80 字节 config 内容）。

## ★ 2026-11-06：镜像属主丢失 → sshd 起不来、黑屏只剩鼠标（已修 + 加了护栏）

### 症状
设备 B 刷 11-06 的 KDE 镜像后：能 ping 通 USB 网卡、`systemd-resolved` 在 5355 上监听（说明系统已进多用户），
但 **22 端口一直 closed**，全端口扫描只剩 `2323`（initramfs 的 nc shell，switch_root 后已不能 exec）和 `5355`。
屏幕上只有鼠标光标、其余全黑（KWin 活着、plasmashell 直接 `Aborted (core dumped)`）。因为 ssh 是唯一入口，
设备就卡在这个状态，只能靠人工断电重启才能重刷。

### 根因（一个原因同时打挂 sshd / sudo / plasmashell）
`make rootfs-repack`（`scripts/71-repack-rootfs.sh`）是**从宿主机上的 `out-gemini/rootfs` 树**直接 `mke2fs -d` 的，
而 `scripts/60-rootfs-inner.sh` 结尾会为了「产物可被普通用户删除」执行
`chown -R "$HOST_UID:$HOST_GID" "$ROOT"` ——
于是这棵树的属主变成 `hzy`(uid 1000)、并且 **`chown` 顺手清掉了所有 setuid/setgid 位**。用它打出来的镜像里：

| 文件 | 应该是 | 实际 | 后果 |
| --- | --- | --- | --- |
| `/usr/share/empty.sshd` | 0:0 | 1000:1000 | sshd 启动即退出：`must be owned by root and not group or world-writable` |
| `/usr/bin/sudo` | 4755 0:0 | 0755 1000:1000 | sudo/su/passwd/mount/pkexec 全部无法提权 |
| `/etc/shadow` | 0600 0:0 | 0600 1000:1000 | 同上 |
| `/usr/bin/plasmashell` 等 | 0:0 | 1000:1000 | plasmashell 起动即 abort（黑屏只剩光标） |

容器里正常打出来的 flavour 镜像（`make rootfs-kde` 的 stage 11）一直是好的 —— **只有 host 侧的 repack 路径坏**，
所以「以前修过」的是构建收尾那段（`chown` 前先存 setuid 清单、之后恢复），它保护不到 repack。

### 修复（三处，缺一不可）
1. 新增 `tools/fix-rootfs-ownership.sh <rootfs>`：打包前把树校正回来 ——
   属主统一 `root:root`（`/home/*` 与 `/etc/passwd` 里声明的非 root 用户除外，用镜像自己的 passwd 取 uid/gid）、
   恢复 `alpm` 之类本来就该是别的属主的文件、**从 pacman 的 `mtree` 数据库恢复所有 setuid/setgid 位**
   （树自己已经丢了这些位，只能从 mtree 找权威值），最后逐项校验 `empty.sshd/sshd/sudo/su/passwd/shadow` 的属主与模式。
2. `scripts/71-repack-rootfs.sh`：打包前调用上面这个脚本；`mke2fs` 之后再跑
   `tools/check-image-ownership.sh <img>`（用 `debugfs` 直接读镜像里的 inode 属主/模式），**不通过就 die**。
3. `scripts/60-rootfs-inner.sh`：结尾那次 `chown -R "$HOST_UID"` 之后立刻把 setuid/setgid 位补回去，
   这样树本身也不再被破坏（repack 只剩属主需要校正）。

验证：`make rootfs-repack` 现在会打印 `[ownership] 恢复 22 个 setuid/setgid 文件 / 校验通过` 与
`[image-check] … 属主与 setuid 位正常`；容器里 `chroot /r /usr/bin/sshd -t` 返回 0。

### 顺带补的两个「无人值守」通道（这次就是被"进不去"卡住的）
- `gemini-bootlog-push`（`tools/gemini-bootlog-listen.sh` 配套）：`/etc/gemini/bootlog-push` 存在时，
  开机 25 s 后把 `systemctl --failed`、sshd 状态、监听端口、`/proc/cmdline` 和**完整 journal** 推到 `<host>:6667`。
- `gemini-remote-exec`：`gemini-remote-exec.socket` 在 **2222** 监听、`IPAddressAllow=10.15.0.0/16` 只放 USB 线侧，
  每连接一个 `gemini-remote-exec@.service`；协议是一行一条 `bash -c`，`__END__ rc=n` 结束。
  **不依赖 sshd/PAM/密钥**，所以 sshd 再坏也能进去 `systemctl reboot` 或修东西。
  宿主机用 `tools/gemini-remote.sh <ip> '命令'`。
- `tools/gnss-capture/flash-gemian.sh` 增加 `--expect-serial 0x22da8f3a|0x5b3ff93b`（刷前用 ssh 读 eMMC 序列号比对）
  与「同时在线多台 Gemini」告警 —— 两台设备的 Preloader `0e8d:2000` 和 gadget MAC 完全一样，手动冷启动很容易被抓错。

### 恢复步骤（设备现在处于坏镜像状态，需要一次人工断电）
1. 宿主机起扫描：`BOOT_IMG=out-gemini/gemini-boot.img ROOT_IMG=out-gemini/gemini-rootfs-kde.img setsid nohup ./tools/gnss-capture/flash-gemian.sh --expect-serial 0x5b3ff93b > /tmp/flash.log 2>&1 &`
   （等日志出现 `Search usb`）
2. 目标设备：长按电源 10 秒 → 按一下电源。
3. 约 2.5 分钟后 `Download Succeeded`；起来后先 `tools/check-image-ownership.sh` 已在宿主机侧通过，
   设备侧确认 `systemctl is-system-running`、`sshd` 在跑、`sudo -v` 正常。

### 2026-11-06 11:3x 镜像自检（KDE flavour，容器内 chroot 全项过一遍）

检查对象：`out-gemini/rootfs` + `gemini-rootfs-kde.img`（11-06 11:36，`plasma-meta 6.8 / kwin 6.8.2`，
无 `quickshell`/`kos-*` —— 确认是 **KDE** 而不是 NextKDE 那棵）。发现并修掉的：

| 问题 | 证据 | 处理 |
| --- | --- | --- |
| `/tmp` 里带进构建垃圾 | `audit*.sh`、`node-compile-cache` 5.1 MB、`yay` 构建目录 | 清空；`60-rootfs-inner.sh` 新增 stage 11 前的 hygiene 步骤（`/run`、`/tmp`、`/root/.npm`、pacman 缓存） |
| `/root/.npm` 82 MB | `du -sh` | 同上 |
| `/run` 带进构建期状态 | `sudo/ts`、`faillock`、`plasmalogin`、`systemd` … | 同上（`faillock` 里的 tally 会被 `pam_faillock` 当真） |
| `wlr-randr` 缺失但被辅助脚本依赖 | `gemini-display-daemon/-scale/-output-rotate` 都调它 | 加进图形栈包列表 + manifest，当前树已装（`/usr/sbin/wlr-randr`） |

核对通过的（关键项）：`sshd -t` rc=0 + 4 个 host key；`sudo 1.9.17p2` 4755 root:root；`zh_CN.utf8` 已生成、
`LANG=zh_CN.UTF-8`、时区 `Asia/Shanghai`、`plasma-localerc`/fcitx5 pinyin/`kwinrc InputMethod` 齐（⚠️ 当时写的是裸名 `fcitx`，这是个 bug，
2026-11-07 更正为 `.desktop` 绝对路径 + 屏蔽 XDG autostart，见 `DESKTOPS-CN.md`）；
`/etc/xdg/powerdevilrc` AC+BAT 都不调暗不关屏不挂起 `LidAction=0`；`kscreenlockerrc Autolock=false`；
内核与镜像同批（`wifi.ko` sha256 在 `out-gemini/modules` 与 rootfs 完全一致，vermagic `7.2.9-gemini-da921x-lkro`，
`cqm` 符号在 = roaming 补丁进模块）；`gemini-boot.img` = `Image.gz` + padded dtb(`d00dfeed`, 96562) + initramfs；
headers 111 MB + `build/source` 链接 + `Module.symvers` + `arch/arm64/Makefile` + `include/config/auto.conf`，
且没有构建机的 `scripts/basic/fixdep`；`yay 13.1.0`、`pi 1.5.0`、node v26.13.0、`~/.pi/agent/*.json` 与
`environment.d/50-pi.conf` 都是 600 gemini:gemini；zsh 5.9.2 + p10k + autosuggestions/syntax-highlighting；
Symbols Nerd 2 face + Meslo 72 face；`keyd` + `pmic.conf`、touchpad 单元 enabled（`touch-mode` 缺省 = rel = 开）；
41 个 `gemini-*` 命令、无坏 `ExecStart`、无悬空 wants、无世界可写文件、无 uid-1000 残留、`/root` 没有 authorized_keys。

已知但不改：`clang/lld/llvm` 没装（`gemini-build-module` 会打印要装的包，1.2 GB 放不进 6 GiB 镜像）；
镜像内剩余空间只有 ~550 MB（首次开机 `gemini-firstboot-resize` 会占满 57.5 G）；`/etc/gemini/bootlog-push`
这一轮保留（开机 25 s 推诊断日志，验证完再关）。

### 2026-11-06 12:2x A 机刷入后黑屏只剩光标 → plasmashell 放弃加载（已修）

A 机（`0x22da8f3a`）用 12:16 的镜像刷入成功（boot+linux 6 GiB，100%，`Download Succeeded`），
起来后 sshd/sudo/桌面进程都在，但屏幕全黑只有一个鼠标光标，`spectacle` 截图只有窗口和黑底。
`journalctl -b | grep "Aborting shell load"` 给出真因：

```
Aborting shell load: The activity manager daemon (kactivitymanagerd) is not running.
```

`plasma-kactivitymanagerd` 被掩码成 `/dev/null`（那是 11-05 给 NextKDE 省 240 MB 用的优化），
而掩码代码写在 `scripts/60-rootfs-inner.sh` 的**公共段**里，于是 stock KDE 镜像也被掩掉，
plasmashell 直接放弃整壳（壁纸、面板、桌面全没有）。窗口能画是因为 KWin 本身没问题。

现场验证修法（不用重刷）：删掉 7 个掩码 → daemon-reload → 重启 kactivitymanagerd →
重启 plasmashell，8 秒后壁纸 + 底部面板 + 系统托盘全部出现（截图 `/tmp/a3.png`，1.1 MB vs 之前的 6.9 KB 纯黑）。
镜像侧已把掩码块挪进 `DESKTOP=nextkde` 分支，12:30 重打包并复核（`/etc/systemd/user` 里已无掩码）。

同一轮顺带修掉的两个镜像问题（A 机上实测过）：
- `environment.d/50-pi.conf` 之前写成 `export DEEPSEEK_API_KEY=...` → systemd 报 `invalid variable name` 并丢弃，
  pi 的 key 从未生效；改成 `KEY=value` 后 `systemctl --user show-environment` 里能看到。
- 新刷镜像没有默认路由（initramfs 只配地址，NM 不接管 usb0）→ `gemini-time-sync` 永远失败、RTC 差 18 天；
  新增 `gemini-usb-gateway.service`（开机加默认路由）并在 `gemini-time-sync` 里兜底调用，
  实测校时成功、`ping 1.1.1.1` 通（主机侧要开 `ip_forward` + 对 10.15.19.0/24、10.15.20.0/24 都做 MASQUERADE）。

### 2026-11-06 12:32 刷 B（0x5b3ff93b）成功 + 全项验证

- 12:32:29 起 12 轮 SPFT 扫描循环（`WAIT_SECONDS=150`，B 跑坏镜像没有 ssh，只能靠手动冷启动），
  用户插入并冷启动后**第 1 轮就抓到 preloader**：boot 9.73M 20→100%，linux 6.00G 7→100%，
  **176 s、38.94 MB/s**，`Download Succeeded` / `All command exec done!`，脚本自动
  `authorized 0→1` 让设备退出 DA 模式；14 s 后 gadget（0525:a4a2 @ enp0s20f0u5）出现、
  10.15.20.83 通，30 s 后 sshd 可登（12:36:09）。
- B 验证（全部通过）：serial **0x5b3ff93b**、内核 `7.2.9-gemini-da921x-lkro #127`、
  p29 自动扩到 **57G**（用 5.2G 余 49G）、`is-system-running=running`、
  **`Aborting shell load` 计数 0**、kactivitymanagerd/plasmashell/kwin 全 active、
  截图有壁纸+面板+托盘（1.37 MB）、yay 13.1.0 / pi 1.5.0 / zsh 5.9.2、
  头文件 `kernelrelease` 正常、时间同步成功（12:36 正确）、`ping 1.1.1.1` 通、
  2222 应急通道实测可执行命令。
- 顺带修掉一个把整机拖成 `degraded` 的小东西：`gemini-bootlog-push.service` 在没人监听 6667 时
  failed。镜像里已删 `/etc/gemini/bootlog-push` 标记（改 opt-in）并给 `ExecStart` 加 `-`
  前缀；A/B 现场 `reset-failed` 后两台都是 `state=running`、`failed=0`。
- 远程重启的正确姿势（实测）：handler 里的后台 `systemctl reboot &` 会被 unit cgroup 杀掉，
  必须 `systemd-run --no-block --unit=remote-reboot /usr/bin/systemctl reboot`。
- 宿主机侧：设备每次重启后 gadget 重枚举会让 u5 丢 `10.15.20.1/24`，已把 NM 档案
  「有线连接 2」改成同时带 `10.15.19.1/24,10.15.20.1/24`（`never-default=yes`）。

### 2026-11-06 14:0x 构建脚本按系统/桌面拆分 + 全量 KDE 重建验收

用户要求：不同系统/桌面的构建各自独立，只有"通用问题"才动所有涉及的脚本，
NextKDE 特有的改动只碰 NextKDE 的构建脚本。已按此重构（commit `daf9991`）：

| 层 | 文件 | 说明 |
| --- | --- | --- |
| 宿主机驱动 | `scripts/60-rootfs.sh` | 起容器、传 env、挂载（新增 `scripts/rootfs` → `/scripts/rootfs` 只读）、归档 flavour 镜像 |
| 容器入口 | `scripts/60-rootfs-inner.sh` | 只剩 `exec /scripts/rootfs/build.sh` |
| 公共函数 | `scripts/rootfs/lib.sh` | `in_root`（正文写成镜像内脚本再 chroot，告别引号地狱）、`pacman_install(_list)`、`ln_wants`/`mask_user_unit`、`write_file`、`chown_gemini`、`hook` |
| 公共流程 | `scripts/rootfs/build.sh` | 阶段 1..11，所有 Arch 镜像完全一致 |
| 各桌面 | `scripts/rootfs/desktops/{kde,nextkde,niri,hyprland,xfce,none}.sh` | 只放该桌面的包/会话启动段/配置/单元；`common.sh` 放共用片段 |

`tools/check-manifest.sh` 新增 `[6/6] 构建脚本分层`：每个 `desktops/*.sh` 必须
`bash -n` 通过、必须有 `desktop_packages` 钩子、Makefile 必须有对应 `rootfs-<flavour>`
目标、驱动必须挂载 `scripts/rootfs`、入口必须 exec `build.sh`。

**全量重建验收（`make rootfs-kde`，28m44s，14:38 产出 6 GiB 镜像）**，与重构前基线逐项对比：

| 检查 | 结果 |
| --- | --- |
| 包数量 | 792 → 792，一个不多一个不少 |
| 文件清单 | 除 KDE 应用 26.08.2→26.08.3 的版本升级、以及被清掉的构建垃圾（emerge coredump、`/root/.config/yay`）外，**无真实差异** |
| 关键文件哈希（pacman.conf / locale / .bash_profile / .zprofile / 50-pi.conf / bootlog-push 单元 / symbols/us / keyd / kxkbrc） | **11/11 与基线一致** |
| KDE 掩码 / nextkde 标记 | 0 / 无（这次拆分的关键目标） |
| 内核头 | 113M，`make -C …/build ARCH=arm64 kernelrelease` = `7.2.9-gemini-da921x-lkro`，Module.symvers / autoconf.h / build+source 链接齐全 |
| 镜像级 | `sshd -t` rc=0、`empty.sshd` root:root 755、sudo 4755、pi 1.5.0、kwin 6.8.2、19 个 multi-user 单元 + gateway、`NoExtract` 6 条、zh_CN / Asia/Shanghai |
| 门禁 | `make manifest-check` / `manifest-check-rootfs` / `tools/check-image-ownership.sh` 全绿 |

过程中修掉自己引入的一个复制 bug：`cp -a /src/arch/arm64 "$HDR/"` 会拍平成
`$HDR/arm64`（随后 `find "$HDR/arch"` 返回 1，被 `set -e` 静默杀掉整段），
导致第一次重建的 headers 树不完整、`build`/`source` 链接没建；改成
`install -d "$HDR/$(dirname "$item")"` + `cp -a /src/$item "$HDR/$item"` 后 111M 正常。
另：`mke2fs` 之后的 `tar | zstd` 在 qemu 下要 ~8 分钟（以前实测 1 分钟），属仿真波动。

### 2026-11-06 15:2x 真机两个"日常难受"问题：每次开机刷 fetching gitstatusd、yay 本地编译卡死

**1. 终端每次都打印 `fetching gitstatusd...`**

p10k 的 `gitstatus` 加速器是一个**运行时从 GitHub 下载**的独立二进制；设备开机到桌面时常常
还没网（USB 网关于是才刚起来），p10k 于是每次都尝试下载、失败、卡在提示符之前。
固化做法（`scripts/rootfs/build.sh` 阶段 9，紧随 `.p10k.zsh` 安装之后）：

```zsh
typeset -g POWERLEVEL9K_DISABLE_GITSTATUS=true
```

关掉后端之后 p10k 走自带的慢速 git 状态路径，Gemini 的仓库规模完全够用，且**不再联网**。
想恢复就删掉 `~/.p10k.zsh` 末尾那段。

**2. yay 装软件本地编译"卡死"（其实是 OOM）**

根因：10 核 + 3.6 GB 内存，`makepkg.conf` 里 `#MAKEFLAGS="-j2"` 是注释状态 →
默认 `-j10`；C++ 包（wiliwili、qt6 系）在链接阶段单进程就要几百 MB，10 路并行直接触发
内核 OOM，编译器被杀，用户看到的是"卡住/莫名退出"。Arch ARM 的 `OPTIONS` 默认已经是
`!debug !lto`（不带 `-g`、不 LTO），所以调试信息不是这里的变量，**并行度才是**。

三层固化（都可审计）：

| 位置 | 内容 | 作用 |
| --- | --- | --- |
| `/etc/makepkg.conf` 末尾 | `MAKEFLAGS="-j2"` | makepkg/yay 的所有构建 |
| `/etc/environment.d/50-gemini-build.conf` | `MAKEFLAGS=-j2`、`CMAKE_BUILD_PARALLEL_LEVEL=2`、`NINJAFLAGS=-j2`、`CARGO_BUILD_JOBS=2` | cmake/ninja/cargo 类包（PAM 会话即可见） |
| `gemini-swapfile.service` + `/usr/local/bin/gemini-swapfile` | 4 GiB `/swapfile`，`pri=10`（低于 zram 默认 100） | zram 只有 ~1.8 GiB 且本身占内存，兜底防 OOM |

swapfile 细节：首次开机 `gemini-firstboot-resize` 先把 rootfs 长到整块 p29，unit 用
`After=gemini-firstboot-resize.service` 排在它之后；可用空间不足 `SIZE_MB+512` 时**只打日志
不报错**（`ExecStart=-`），不会把开机标成 degraded。`/etc/gemini/no-swapfile` 关闭，
`GEMINI_SWAP_MB=8192 gemini-swapfile` 可临时加大。

验证：`swapon --show`（zram0 pri=100 + /swapfile pri=10）、
`makepkg --printsrcinfo >/dev/null; grep ^MAKEFLAGS /etc/makepkg.conf`、
`systemctl show -p Environment gemini@` 或 `show-environment | grep CMAKE`、
终端里 `grep -c DISABLE_GITSTATUS ~/.p10k.zsh` = 1。实测 `yay -S wiliwili` 前用
`/usr/bin/time -v makepkg` 看 `Maximum resident set size`，改后不再出现 OOM kill
（`journalctl -k | grep -c "Out of memory"` = 0）。

### 2026-11-06 17:1x 编译并发数并入 gemini-config（默认 4，可 1-10）

原来 `MAKEFLAGS` / `CMAKE_BUILD_PARALLEL_LEVEL` 是构建期写死的 `-j2`；现在收成一个用户可见的
数值项，避免"想调快还得手改三个文件"：

* 默认 **4**（先给 8，按用户要求改成 4）；`nonint do_jobs default` 回默认；
* TUI：主菜单新增 **6 编译并发数**（`whiptail --menu`，1-10，当前项标 `← 当前`，
  回车即生效、不用重启）；`status` / `info` 里各有一行；
* 非交互：`gemini-config nonint do_jobs 4` / `get_jobs`；越界（0、11）报用法错误；
* 存储：`/etc/gemini-config/state.conf` 的 `jobs=N`；`apply`（开机 `gemini-config-apply`）
  会按它重写三个文件，所以手改 `makepkg.conf` 不会造成状态漂移；
* 兜底：`do_reset` 恢复默认 8；`scripts/rootfs/build.sh` 阶段 5 不再自己拼文件，改成调用
  `gemini-config nonint do_jobs 8`（单一实现，镜像与设备一致）。

顺带纠正一个我自己写错的东西：之前那份配置里的 `NINJAFLAGS=-j2` **无效**——ninja 二进制里
没有这个变量（实测设了不改并发），ninja 只认命令行 `-j`；通过 `cmake --build` 驱动时由
`CMAKE_BUILD_PARALLEL_LEVEL` 转交。已删掉这一行并写清边界。

验证（device A 实机 + arm64 chroot）：
`get_jobs`=4、`do_jobs 2/5/default` 三处文件同步变化、`do_jobs 0/11` 报错、`status` 显示
`编译并发数：4 路（MAKEFLAGS=-j4，1-10，TUI 主菜单可选）`、`apply` 在 state=4 时把
makepkg 改成 `-j4`；TUI 用假 whiptail（结果必须写 **stderr**，因为脚本用的是
`3>&1 1>&2 2>&3` 惯用法）驱动完整流转，选 5 → 三处变 5，再选 8 → 回到 8。

### 2026-11-06 18:0x 体检得出的优化/移植清单 + 条目一（启动 44 s → 15 s）

按用户要求把"还能优化什么、还要移植什么"整理成可勾选清单 `docs/OPTIMIZE-TODO-CN.md`
（11 条，含基线实测数据、每条的验证方法、以及"记录在案暂不投入"的三项），之后逐条做、每做完一条
就更新文档并推 GitHub。

**条目一 = 启动时间**，两处纯浪费：

| 问题 | 原因 | 处理 |
| --- | --- | --- |
| `fstrim.service` 开机跑 18.0 s | root 挂的是 `rw,relatime`（无 discard），Arch 的 `fstrim.timer` 是 `OnCalendar=weekly` + `Persistent=true`，镜像里没有 timer 时间戳 → 每次首启都"补做"全盘 trim，而它是 oneshot + `WantedBy=multi-user.target`，把桌面一起吊在后面 | overlay 加 `etc/systemd/system/fstrim.timer.d/50-gemini.conf` → `[Timer] Persistent=false`（仍按 weekly 定时跑） |
| `archlinux-keyring-wkd-sync` 128 s | 静态单元，每次开机联网刷 WKD；刷机镜像里的 keyring 本来就是新的 | `archlinux-keyring-wkd-sync.{service,timer}` → `/dev/null`（mask） |
| `gemini-bootlog-push` 25.5 s | 12:22 刷的镜像还带 marker，12:53 已删 | 不改代码，重启后自然消失（本次重启已验证） |

实测（设备 A，重启一次）：

```text
改前：Startup finished in 1.664s (kernel) + 42.376s (userspace) = 44.040s
改后：Startup finished in 1.678s (kernel) + 13.414s (userspace) = 15.093s
      multi-user.target reached after 13.406s
```

`archlinux-keyring-wkd-sync` 两单元 `is-enabled`=masked 且本次开机没启动；`fstrim.service`
本次没启动；系统 `running`、0 failed、桌面正常。剩余 blame 前四名（`gemini-cpufreq` 6.7 s、
`gemini-config-apply` 5.4 s、`gemini-gpu-freq` 4.1 s、`gemini-wifi` 4.1 s）是并行的硬件初始化，
要把它们挪到 `graphical.target` 之后才能再省 4–5 s，留作备选。

### 2026-11-06 18:1x 条目二：实用件补齐（全部进构建，刷完即用）

按"后面构建能直接带上、刷完不用再做一次"的要求，这一轮没有一条是设备上的临时操作：

| 项 | 落在哪 | 刷机后状态 |
| --- | --- | --- |
| `exfatprogs` + `ntfs-3g` | `scripts/rootfs/build.sh` 基础包 | U 盘/移动硬盘能挂（loop 文件实测 exfat、ntfs 都 OK） |
| `gst-plugins-good/bad` + `gst-libav` | 同上，图形栈 | `/etc/environment.d/50-gemini-codecs.conf` 里那套 JPEG 选路终于**有效**：插件到位后 `v4l2jpegdec`/`v4l2jpegenc` 才注册（rank 257），`gst-inspect-1.0 v4l2jpegdec` 正常；`avdec_h264` 软解也就位 |
| RDP 服务端 | `desktops/kde.sh` + overlay `gemini-rdp` / `gemini-rdp-certgen` | krdp 默认启用，3389 开箱在听 |

krdp 的两个坑（都记进 TODO 文档）：① 没配 users 直接退出（`No users configured for login.`）——
用 `krdpserverrc` 的 `SystemUserEnabled=true` 走 PAM；② **它自己不生成 TLS 证书**，
缺了就 `A valid TLS certificate ("") and key ("") is required for the server to run!`，
所以给用户单元挂 `ExecStartPre=-/usr/local/bin/gemini-rdp-certgen`，首次启动生成自签证书
（`~/.local/share/krdpserver/krdp.crt` + `.key` 600）。客户端仍要关 NLA（krdp 无 CredSSP），
Linux 用 `xfreerdp3 /cert:ignore /sec:tls`。

实测（设备 A）：`gemini-rdp on` → `active` + `3389/tcp` 在听 + `openssl s_client` 能握手；
`gemini-rdp off` → 端口消失；再 `on` → 回来。镜像离线核对：六个新包、两个新命令（755）、
`krdpserverrc`、certgen drop-in、`plasma-workspace.target.wants` 链接、`libgstvideo4linux2.so` 与
`libgstlibav.so` 全在。

### 2026-11-06 19:0x 条目三：内存（实测口径修正 + 真正有效的三处）

先把**一次全量 `make rootfs-kde`** 跑通（2254 s，5.6 G 树 / 6.0 G 镜像），确认条目一/二
确实是"构建自带"而不是我手工塞进树的：镜像里 `fstrim.timer` drop-in、两个 keyring mask、
`exfatprogs`/`ntfs-3g`/`gst-plugins-*`/`gst-libav` 六个包、`gemini-rdp`+`gemini-rdp-certgen`、
`krdpserverrc`+certgen drop-in+wants 链接、`MAKEFLAGS="-j4"` 全在。

条目三做的时候发现两件事值得记下来：

1. **关 kded 模块不省内存**：再关 8 个模块后加载数 13 → 9，但 `kded6` 的 RSS 反而从
   103 MB 变成 113 MB（噪声）。kded 的内存主体是 Qt 库，关模块只减少唤醒。仍然关掉（无害）。
2. **`kaccess` 不是 XDG autostart**：写 `~/.config/autostart/kaccess.desktop` + `Hidden=true`
   **完全无效**（父进程是 `systemd --user`，`plasma-kaccess.service` 是 static 单元，被
   `plasma-core.target` Wants 进来）。正确做法是 mask 用户单元
   `~/.config/systemd/user/plasma-kaccess.service → /dev/null`，已写进 `desktops/kde.sh`。

真正有效的三处（都进构建）：`baloofilerc`（`Indexing-Enabled=false`，去 ~37 MB）、
mask `plasma-kaccess`（去 ~60 MB）、`kded5rc` 再多关 8 个无用模块（内存无关，但减少唤醒）。
`ksecretd`（68 MB）没动——KWallet 在自动登录下解不开，但组件会读它，动了容易弹框。

实测（设备 A，改完重启）：`Mem used 1441 → 1251 MB`、`available 2247 → 2437 MB`，
**而且 `krdpserver` 还开着（~100 MB）**，等于实际省下 ~290 MB；启动 15.285 s，
`baloo_file`=`kaccess`=0 进程，3389 在听，截图 1.41 MB 桌面正常。

### 2026-11-06 22:2x 条目四：合盖省电（自研 lid 守护 + 救生定时器）

这块板子合盖既不会关屏（mtk-drm 不响应 DPMS）也不该挂起（sleep target 已 mask），
PowerDevil 的 `LidAction` 和 logind 的 `HandleLidSwitch` 又都只能选内建动作，所以自己写：
**python 守护读 `SW_LID`（`gpio-keys`）→ `gemini-lid-power closed/opened`**，
合盖 = 背光 0 + `gemini-cpufreq eco`，开盖 = 恢复原亮度 + `full`。

用户明确要求"人不在家也要能恢复"，所以重点全在救生绳上：

| 机制 | 说明 |
| --- | --- |
| `systemd-run --on-active=900s --timer-property=AccuracySec=1s --unit=gemini-lid-restore` | 每次合盖都 arm，到点无条件点亮；开盖取消 |
| 没有记录亮度时不动亮度 | 早期版本会直接拉到最大 1023，已在代码里禁掉 |
| SIGTERM 时恢复 | 守护进程被 stop/restart 不会留黑屏 |
| 启动 `EVIOCGSW` 对账 | 盖子开着却残留合盖状态（上次没恢复/刚重启）→ 立刻恢复 |
| SW_LID 设备全部消失 | 驱动异常也恢复 |
| `gemini-lid-power opened` | 任何情况下 root 一条命令救回 |

两个实测坑（值得记）：

1. `OnActiveSec` 默认 1 分钟精度窗口：60 秒的定时器实测 ~120 秒才触发（第一次测试就撞上，
   屏幕黑着等了 66 秒还没亮）。必须 `--timer-property=AccuracySec=1s`；改完 45 秒的测试 49 秒恢复。
2. 用 uinput 造的假 `Lid Switch` 设备：内核**只在状态变化时**才把 SW 事件送给客户端，
   每轮写入同一个值会被静默丢弃（表现为 logind 看到一次、晚打开的读端一条都收不到）。
   模拟脚本 `tools/lid/lidsim.py` 改成"先发相反值再发目标值"，之后与真合盖完全一致。

实测（设备 A）：`test 45` → 亮度 1023→0、`policy0 max` 1547000→1014000、定时器 active，
**49 秒自动恢复**；uinput 模拟合盖/开盖与真机同路径，`logind LidClosed` 也正确翻转。
开关进 `gemini-config`（硬件开关组「合盖省电」，默认开）。

### 2026-11-07 00:4x 条目六：soc-thermal 轮询 10 Hz → 1 Hz（已刷 p22 验证）

DT `polling-delay` 100 → 1000（`polling-delay-passive` 保持 40，只在真降频时才密采样）。
改的是权威 DT `patches/dts/mt6797-gemini-pda-linux-gemini.dts`，`make bootimg-gemini` → 刷 p22。

验证手段（这次找到了可量化的办法）：ftrace 的 `events/thermal/thermal_temperature`
计数 —— **9 次 / 10 秒**（改前应 100 次/10 秒），证明轮询真的降到 1 Hz。
设备侧 `od -An -tu4 --endian=big /proc/device-tree/thermal-zones/soc-thermal/polling-delay` = 1000。

安全性：满载 150 s（10 核 busy loop）soc 峰值 **75.8 °C**、稳定 70–75 °C，
`cooling_device*.cur_state` 全程 0（thermal 降频没触发过），离 85 °C 跳变点还很远。
顺带纠正一条旧印象："满载 46 °C"那次是只压 A72，全核满载其实是 70–75 °C。

诚实结论：CPU 收益低于测量噪声（改前/改后 45 s 的全 kworker 占用 12.4% / 15.0%），
真正的收益是**闲置唤醒 10 次/秒 → 1 次/秒**。所以这条不值得为它单独折腾构建，
但既然 DT 顺手能改、又只刷 10 MB 的 p22，就落地了。

刷机与回滚：`81-spft-flash.sh -p boot out-gemini/gemini-boot.img --reboot 10.15.19.82`
（14 s 完成、`flashed 'boot' OK`，设备自己回来，`uname -v` 仍是 `#127`——内核没重编，只换了 DT）；
刷前把整块 p22（16 MB）`dd` 出来存到 `~/p22-backup/p22-A-before-thermal-20261107.img.gz`。

### 2026-11-07 03:xx 条目七（GNSS）：在 qemu 里跑真 mnld，把所有协议字节抓下来了

**这轮打通了"怎么让厂商主机在主机上跑起来"**，四个坑按顺序踩的：

1. **32 位 bionic 只接受 pid ≤ 65535**（`Limited by the size of pthread_mutex_t…` →
   SIGABRT）。宿主 pid 一旦超过 65535，mnld 在 qemu 里必崩。**必须放进 PID 命名空间**：
   `unshare -pfm --mount-proc=… chroot …`。这一条同时解释了之前"preload 不生效""mnld 起不来"。
2. **抽象 socket 地址长度是 110 不是 108**：mnld 用 `sizeof(sockaddr_un)` 绑定，内核按长度+字节
   匹配 → ixoo 文档里 108 字节的 `hal-send.py` 永远 `ECONNREFUSED`（设备上一直触发不了也是这个）。
   python socket 模块拒绝 >108，所以改用 `tools/gnss-capture/harness/hal_send.c`。
3. **`/dev/stpgps` 不能是 tty**：mnld 先 `TCGETS`，成功就走串口 NMEA 分支。socket 文件又
   `open()` 不了（ENXIO）→ 用 `libspy.c` 这个 armv7 自由式 LD_PRELOAD 垫片把
   `open/openat/__open_2/__openat_2` 重定向到我们的 unix socket（**mnld 实际导入 `__open_2`**，
   只拦 `open` 没用）。
4. **LD_PRELOAD 的库必须落在 ld.config 命名空间搜索路径**（`/system/${LIB}`、`/vendor/${LIB}`），
   放 `/tmp`、`/lib` 会被静默忽略；用 overlayfs 给 /system 做可写层，别用 tmpfs 盖 `/system/lib`
   （`/` 是 shared 传播，会把宿主看到的镜像一起盖掉）。

**抓到的真东西（FOTA6 那对：mnld 241072 + libmnl 2936596）**

| 项 | 值 |
| --- | --- |
| boot header | 106 字节，byte22=`0x1c`=**28 分片**，byte15=`0x4c`=**76 页** → 76×512+8=38920，⌈38920/1400⌉=28 ✓ |
| DSP 镜像 | **libmnl 偏移 2209901，长度 39192**（不是之前一直试的 2525408/45064），sha256 `a1ac858f…` |
| 8 条 setup | `32 00 00 01 00`、`0a`+7 字节 0、`32 00 00 00 00`、`36 00 00 00 00`、`2a 00 00 00 00`、`34 00 00 01 00`、`0f 00 00 e8 03`、`15 00 00 02 00` |
| 每秒 | `fe00`(4B ms)、`fe01`(17B)、`fe03`(2B)、`fe03`(66B 卫星表)、`fe04`(28×ff 仅首秒)、`fe08`(10B `060010a8e803ffffffff`)、`fe08`(4B `10001000`)、`fe05 2900`、`fe08`(2B `1800`) |
| 时序 | 头→28 分片 0.23 s；**第 1 条 setup 发完 mnld 会等 DSP 先说话**，补一条 `0xFE2C`(54B，内容无所谓) 它才发余下 7 条 |

**真机重放（设备 A）**：header → 28 分片（全 ack，0.23 s）→ 8 条 setup → 23 个 1 Hz tick，
**DSP 一个字节都不回**。也就是说主机侧现在和厂商逐字节一致，**剩下的差距在内核/固件侧**
（CONSYS/WMT 上电、ROM patch、AFE/co-clock、镜像加载），不是协议。

产出：`tools/gnss-capture/libspy.c`（垫片）、`tools/gnss-capture/harness/{hal_send.c,replay.py,
capture-fota6-frames.txt,README-CN.md}`（帧记录里**不含**镜像 payload，只记偏移/长度/sha256；
镜像属厂商固件，按既定约束不入库）。

下一步（两条都便宜）：① 用 Gemian 那一对（mnld 171228 + libmnl 2411928）做同样抓包，
看它选的镜像/头部字段和我们抓的是否不同——它才是真机上跑通的那一对；② 若相同，就转去查内核侧
（WMT 上电时序、ROM patch 是否真的下发、AFE/co-clock 配置）。

#### 续：条目七的内核侧排除与一个新发现（2026-11-07 上午）

1. **EMI-MPU region 20 不是原因**。给 `mt6797-consys` 加了两个模块参数
   （`gps_emi_mpu` / `gps_emi_zero`，见补丁 0042），用
   `options mt6797_consys gps_emi_mpu=0` 关掉 region 20 后，日志确实出现
   `GNSS EMI region 20 skipped (gps_emi_mpu=0)`，但重放结果**完全一样**：
   头 + 28 分片全 ACK，DSP 依旧一字节不回。所以 0041 的 SMC 不是元凶（可以留着）。
2. **ROM patch 的哈希是编进内核 Image 的，不在模块里**。`mt6797-consys-fw.c` 属于
   `CONFIG_MTK_MT6797_CONSYS_FW_HANDOFF` → 编成 `mt6797-consys-fw-handoff.o` 进 vmlinux；
   `mt6797-consys.ko` 里连 `ROMv3` 字符串都搜不到。所以"只换 .ko 测 FOTA6 固件"必然失败：
   换完广播日志是 `error -EKEYREJECTED: failed to acquire verified firmware`
   （probe -129）→ 没有 `/dev/gnss0`、CONSYS 整块不工作，必须把固件文件换回去再重启。
   要试 FOTA6 的 ROM patch 得刷 boot.img（p22），这轮没做。
3. **固件指纹对照**：我们镜像里的 `ROMv3_patch_1_0/1_1` 与 **Gemian** 的完全相同
   （md5 `331f1678…` / `657bb059…`），FOTA6 的是 `7eba0b50…` / `35870859…`，
   `WMT_SOC.cfg` 三者一致。也就是说内核侧固件站的是 Gemian 这一队，
   而 DSP 镜像我们目前只能从 **FOTA6 那一对** 抓（Gemian 的 mnld 在沙箱里不 open
   `/dev/stpgps`）。**"固件版本 ↔ DSP 镜像/头部必须配套"是当前最强的剩余怀疑。**
4. **给 Gemian 的 mnld 预载任何拦 `open` 的垫片都会把它弄坏**：空垫片（只有 .init_array
   打印）预载后它照样绑 `@mtk_hal2mnl`，而只拦 open/`__open_2` 的版本就不绑了
   （日志显示它停在 `/dev/gps_emi` 之后）。所以要抓 Gemian 那一对，得换一种注入方式
   （例如直接给它补一个假的 `mtk_agps_set_param_with_payload_len` 之类），
   不能再用 LD_PRELOAD。
5. 这个内核构建里**没有 `consys-rx` 调试钩子**了（重放期间 dmesg 只有 open 时的两行），
   所以"传输期间有没有固件 assert"目前没有观测通道。

结论：条目七的下一步是二选一 —— (a) 刷 boot.img 试 FOTA6 的 ROM patch + FOTA6 镜像/头部
（配套假设的直接验证）；(b) 想办法抓到 Gemian 那一对的 DSP 镜像与头部，用它配我们现有的
Gemian 固件。两者都比继续改用户态协议更有信息量。

#### 续：ROM patch 与 DSP 镜像"必须配套"的假设已被否证（2026-11-07 09:10）

做法：把 `mt6797-consys-fw.c` 的固件指纹临时切成 **FOTA6**（1_0 `d8586420…`/211908 字节，
1_1 `8982bba2…`）→ `make bootimg-gemini` → 刷 p22（14 s，脚本自动重启）→ 设备上把
`/lib/firmware/ROMv3_patch_1_*` 换成 FOTA6 的两份。结果：

* 内核接受 FOTA6 的补丁（无 `EKEYREJECTED`），日志 `firmware patched`，
  `/dev/gnss0` 正常出现 → **FOTA6 的 ROM patch 与我们的 WMT 驱动兼容**；
* 再用 **FOTA6 那一对的原始字节**重放（header 106B byte22=28 + libmnl 偏移 2209901/39192 +
  8 条 setup + 17 个 1 Hz 心跳）：头与 28 分片全 ACK，**DSP 依旧零回应**。

到这里，"固件版本 ↔ DSP 镜像/头部必须配套"这条假设也被排除了。已经控制过的变量：
header 全部字段、镜像坐标/长度、setup 参数、每秒帧、EMI region 20、ROM patch 版本。
剩下没控制过的只有内核侧行为本身（WMT 上电/STP 会话的细节）和"镜像到底有没有被跳转执行"。
设备已回滚：`fw.c` 复原成 Gemian 指纹、刷回 `boot-gemianfw.img`、`/lib/firmware` 恢复
Gemian 两份（`patched=1, EKEY=0, gnss0=1, state=running`）。

### ★★ 2026-11-07 10:2x 条目七突破：DSP 在我们的内核上跑起来了

问题一直是"用错了厂商对"。真机 Gemian 上跑的 mnld/libmnl 与 FOTA6 那对不同，
它选的镜像和头部也不同。抓法（不再拦 open，只拦 write）：

* 垫片 `tools/gnss-capture/liblogw.c`（只导出 `write`，其余透传）→ mnld 正常打开真
  `/dev/stpgps`、正常把数据发给真 DSP，我们只把发出的字节抄到 `/data/misc/gps/wr.log`；
* 触发用 `tools/gnss-capture/harness/hal110.c`（abstract `@mtk_hal2mnl`，长度 **110**）发
  `{1,0x65}`、`{1,0x66}`；
* 真机抓到的：header 106B / byte15=`0x78`（120 页）/ byte20=`0x7b` / byte22=`0x2c`=44 分片；
  镜像在 **Gemian** libmnl **偏移 2008669、长度 61440**，sha256 `898a5cca…`；
  8 条 setup 与 FOTA6 那对完全相同。

**把这一对拿到我们的 Arch 内核（7.2.9-gemini）上重放：DSP 立刻出数据。**
15 秒 2410 帧：`0xfe29` 902、`0xfe2c` 373、`0xfe28` 372、`0xfe30` 372、`0xfe37` 373、`0xfe14` 18；
`0xfe29` 解扰（ror3 ^ 0x59）后是 PRN/星座码 1（GPS）/载噪比字段。

结论：**协议、分片、pacing、内核驱动全部 OK**；之前两周的静默纯粹是因为镜像/头部来自另一家
厂商包（FOTA6 的 39192 字节那张图在我们这颗 CONSYS 上就是起不来）。
剩下的是产品化：把这一对（用户自备镜像 + 抓到的头部）固化进 `gemini-gnss`，接 NMEA/位置输出。

### ★★ 2026-11-07 11:xx GPS 做成了可用功能：gemini-config 开关 + 托盘图标

真机验证（设备 A，Arch KDE）已跑通：

* **守护进程** `gemini-gnssd`：开机/手动 `systemctl start gemini-gnss` 后灌 44 个分片
  （逐片等 ACK）→ 8 条 `0xFE05` setup → 每秒 `0xFE00/01/03/04/08/1C/05 29`；
  接收线程把 `0xFE2x` 解扰（ror3 ^ 0x59），统计帧数、卫星号、有效通道，
  状态写到 `/run/gemini-gnss/status`（key=value，托盘与 `gemini-gnss status` 都读它）。
  实测 12 秒收 220~1300 帧，`sats`/`epoch` 都有值。
* **默认关**：`state.conf` 里 `gnss=1`（0=开/1=关）。`gemini-config` 的硬件开关组、
  `nonint do_gnss/get_gnss` 都走 `gemini-gnss on|off`。
* **托盘图标**（`gemini-gnss-tray`，StatusNotifierItem + dbusmenu）：
  * 图标是**十字准星**（圆+十字+中心点，线条少，22px 也认得出）；开=按面板前景色上色
    （浅色面板画深色、深色面板画白色），关=灰色，和 WiFi 断开时的置灰一致；
  * **图标尺寸已对齐 Breeze**（内容占画布 86%，和 SD 卡图标一样大；线宽 5）；
  * 左键点图标弹菜单：`打开/关闭 GPS`、`状态：…`、**`卫星：N 颗（编号…）`**、
    **`位置：经纬度`（或"还没定位"）**、`详情：终端运行 gemini-gnss status`；
  * 星数是"最近 10 秒还看得到"的实时值；0xFE03 我们每秒发 GPS 1..32 的候选星表
    （真机 mnld 也每秒发一份），发了之后 `0xFE29` 测量才稳定出现；
  * Plasma 的两个坑：① `Status=Passive` 的项会被收进"隐藏项"，所以状态恒为 `Active`；
    ② `IconName` 非空时 Plasma 忽略 `IconPixmap` —— 想要跟随面板配色必须把 IconName 置空。
  * 权限：`/etc/polkit-1/rules.d/49-gemini-gnss.rules` 放行 wheel 组的 manage-units；
    enable/disable（manage-unit-files）polkit 拒，所以托盘只用 start/stop。
* **镜像里带不带 DSP 镜像**：仓库不存厂商固件；构建机上若有 `~/gemini-gnss/dsp-image.bin`
  （sha256 `898a5cca…`、61440 字节）就烤进 `/etc/gemini/gnss/dsp-image.bin`，
  否则设备上 `sudo gemini-gnss provision <厂商 libmnl.so>` 自己配。

**还没做的**：经纬度那一行现在恒显示"还没定位"——DSP 已经在吐 `0xFE29` 测量值，
但要真出坐标还需要把测量值解算成位置（下一步：`0xFE2A/2B` 星历 + 最小二乘，
或找到 DSP 自己算好的位置报文）。接口已经留好：任何解算器把
`lat=/lon=/alt=` 写进 `/run/gemini-gnss/position`，托盘与命令行立刻显示。

### 2026-11-07 12:xx 浏览器进默认镜像 + 镜像尺寸 6 → 7 GiB
- `scripts/rootfs/desktops/kde.sh` 的 `desktop_packages` 加 `firefox`（159.0.1，装完 282 MiB）；
  ARM 仓库里有 aarch64 版，`make rootfs-kde` 直接带上，刷完就有浏览器。
- 装完 firefox 后 6 GiB 镜像树只剩 **85 MiB**（5.5G → 6.06G），所以
  `ROOTFS_SIZE_MB` 默认从 6144 提到 **7168**（`scripts/rootfs/lib.sh`、`60-rootfs.sh`、
  `71-repack-rootfs.sh` 三处一致）。代价只是刷机多写 1 GiB（约 +40 s），
  设备首启仍会自己长到 57 G。

### 2026-11-07 12:2x 镜像瘦身：清掉 944 MiB 自带垃圾
`scripts/rootfs/build.sh` 新增 `trim_junk "$ROOT"`（在打包前执行）：locale 只留 `zh*`/`en*`（-449 MiB）、
`/usr/share/doc`（-168）、`man`+`info`（-128）、`Oxygen*` 图标（-157）、`swcatalog`（-29）。
树 6059 → 5114 MiB，6 GiB 镜像余量 85 MiB → 828 MiB，firefox/桌面/GNSS/中文语言包全部仍可用。

### 2026-11-07 12:3x GNSS 原始帧日志 + 室内实测证据（解算器的前置条件）
- `gemini-gnssd` 新增 `GEMINI_GNSS_RAW=1`（或给路径）：把所有收到的帧记到
  `/var/log/gemini-gnss/raw.log`（`<monotonic> <ident> <len> <加扰 payload hex>`，32 MiB 轮转），
  抓包期间用 systemd drop-in 打开即可，正常镜像默认关闭。
- 新工具 `tools/gnss-analyze.py`：ident 统计、缺失 ident 提示、按 PRN 汇总（条数/C/N0/
  码相位范围/Doppler）、字段离散度体检，以及 `--dump <ident> N` 打印解扰后的原始字节。
- 设备 A 室内 321 s 抓包（14084 帧）结论：`0xfe29` 8496 条测量、`0xfe28` 1400 条 epoch，
  **完全没有 0xfe2a/0xfe2b 星历**（也没有 GLONASS/BeiDou 子帧）；每秒测量条数从 22 爬到 104
  （陆续捕获通道），室内只稳定跟到 PRN 2（C/N0 最高 25 dB-Hz）。
- 由此确认：**没有星历就没有位置**，室内不可能出 fix；同时厂商那张 0xfe29 字段表对本机固件
  不完全成立（byte21 只有 0/6、byte25 只有 0..23、byte6 的 0x40"有效位"从未置起），
  所以解算器必须先用开阔天空数据标定字段，再写星历解码 + 最小二乘。
- 状态文件改成诚实的计数：去掉 `valid`（基于不存在的 0x40 位），改为 `meas`（本秒 0xfe29 条数）
  和 `cno`（本秒最强 C/N0）；`gemini-gnss status` 多打印一行「本秒测量 : N 条，最强 C/N0 X dB-Hz」。

### 2026-11-07 12:4x USB-C host：其实早就通了，只剩插一个 U 盘
- 设备 A 实测 `11200000.usb -> musb-mtk`，MUSB HDRC 主机注册出 `usb1` 根集线器；原因是权威 DTS
  第 2431-2443 行本来就 `&usb11_tphy` / `&usb11_u2`(force-a-session-valid) / `&usb11` 全 okay，
  内核 `CONFIG_USB_MUSB_HDRC/HOST/MEDIATEK=y` 也齐。旧记录「/sys/class/usb_role/ 为空、没绑上」
  已作废。
- 两个口的分工：右口（i2c0 `fusb301a`）= USB1/MUSB **host**，`port0` 实测 `[host]/[source]`；
  左口（i2c1 `fusb301`）= USB3/MTU3 **gadget**，`port1` 实测 `[device]/[sink]`，我们的 RNDIS 在这个口。
- VBUS 链路明确：`usb11_drvvbus`(GPIO94) → `usb11_vbus`(GPIO72) → `fusb301a` 的 `vbus-supply`；
  空载时两个 regulator 都是 `disabled`（正确）。剩下只有"物理插 U 盘"没试。

### 2026-11-07 13:0x GeoClue 接好了（位置文件 → NMEA → unix socket → GeoClue）
- GeoClue 2.8.2 **没有本地串口 GPS 源**，只有 `network-nmea`（avahi 或 `nmea-socket` unix socket）。
  所以走 socket：`/etc/geoclue/geoclue.conf` 的 `[network-nmea]` 里
  `nmea-socket=/run/gemini-gnss/nmea.sock`（构建期由 `build.sh` 自动写）。
- 新程序 `gemini-gnss-nmea`（python3，`usr/local/bin`）：监听那个 unix socket，
  每秒把 `/run/gemini-gnss/position`（`lat=`/`lon=`/`alt=`，将来由解算器写）转成
  `$GPRMC` + `$GPGGA`（带校验和）。**没有位置时一个字节都不发**，不伪造 fix。
  单元 `gemini-gnss-nmea.service`（`Restart=always`、`MemoryMax=32M`、`ConditionPathExists=!/etc/gemini/no-gnss-nmea`）。
- 真机 A 上端到端验证（假位置 31.2304/121.4737/12.3 m）：

```
$ /usr/lib/geoclue-2.0/demos/where-am-i        # 另起 demos/agent 做授权
New location:
Latitude:    31.230400°
Longitude:   121.473700°
Accuracy:    0 meters
Altitude:    12.300000 meters
Description: GPS GGA+RMC
```

  即 GeoClue 正确解析了我们的 NMEA（描述字段就是它给 NMEA 源起的名字）。
- 现在整条链路只差**解算器**：DSP 测量 → 解算 → 写 `/run/gemini-gnss/position` → 应用拿得到位置。
  Firefox/KDE 等标准 GeoClue 客户端不需要任何改动；首次请求会由 agent（授权对话框）确认。

### 2026-11-07 13:5x 星历从公网取（RINEX）＋ 字段标定被卫星号字段卡住
- `tools/gnss-rinex.py`：IGS/BKG 的 BRDC（当日 RINEX 3 mixed nav）→ `nav.json`（32 颗 GPS）。
  两个坑：BNC 版 `toe` 是周内秒；数据行列偏移从第 4 列起（4×19 字符）。
- 解算器新增：`load_nav`、卫星速度（有限差分）、含 Sagnac 的预测多普勒、`doppler`（时间偏移搜索）、
  `ident`（把候选字段与可见星预测多普勒做相关，反推「这条记录属于哪颗星」）。
- 用户实际位置：广东东莞大岭山镇（约 22.92N, 113.87E）。按此重算，当时可见星
  16/26/31/27/28/3/4/32/8/29 —— **没有 PRN 2**，但记录里 11836 条 byte1=2、304 条 37。
  5 种类型 × 52 偏移 × 10 颗星的相关性最高只有 |r|=0.16：**字段对不上**，卫星号也不可信。
- 而且室内这 20 分钟只跟踪到**一颗**卫星 —— 室内根本没有 4 颗星，定不出位置；
  Android 的"室内定位"是 EPO/BEE 辅助 + WiFi/基站融合，不是室内 GNSS 解。
- 结论：星历侧已不依赖天空；剩下的（字段标定 + 0xFE02 aiding）需要一次 5–10 分钟的强信号抓包。

### 2026-11-07 14:4x WiFi 每次重启换 IP 的原因：固件每次给一个随机 MAC（已修）
- 现象：每次重启后设备在局域网里换地址（192.168.88.155 → .171 → .137），必须重新扫网段。
- 证据链：DHCP 租期 12 h、`dhcp_client_identifier = 01:12:6b:30:00:2a:b1` 用的就是 MAC；
  而 wlan0 的 MAC 每次开机都不一样（早上是 `00:08:22:10:b3:fb`，后来是 `12:6b:30:00:2a:b1`），
  `ip -d link` 里**没有 permaddr**（驱动没给固定地址）。
- 根因在 `drivers/net/wireless/mediatek/mt6797/radio.c`：站点地址取自 CONSYS 固件的
  capability（`capability->mac_address`），出厂 NVRAM 没烧 MAC 时固件每次上电自己编一个；
  驱动又没有 `.ndo_set_mac_address`，所以 NM 想统一 MAC（日志里
  `failed to set MAC address to BE:6F:... (scanning)`）也改不动。
- 修法：`patches/kernel/0043` 给驱动加 `mac_override` module 参数（覆盖后再允许 AIS 用它建帧、
  下发固件，所以要在探测阶段就定死）；用户态 `gemini-wifi-mac` 按 **eMMC 序列号派生** 一个
  `02:xx:...`（本地管理/单播；两台序列号不同 → 地址必然不同，不会冲突；重刷镜像也不变），
  存 `/var/lib/gemini/wifi-mac`，写 `/etc/modprobe.d/10-gemini-wifi-mac.conf`；
  `gemini-wifi-mac.service`（`Before=gemini-wifi.service`）保证在第一次 modprobe 之前跑。
- 实测（A 机，02:31:c4:4c:ff:8e）：第一次重启 MAC 变了、拿到新地址 .137；**第二次重启 MAC 与
  IP 都不变**，`ping 1.1.1.1` 通，说明覆盖 MAC 之后数据面正常（AIS/固件都接受了新地址）。
  B 机（序列号 0x5b3ff93b）派生出来是 02:7a:32:bd:bf:2c，天然不冲突。
- 顺带修：`sudo gemini-config` 报"找不到命令"= 文件丢了执行位（644，手工 `cat >` 部署留下的），
  `install -m755` 修好后正常；仓库里的 overlay 一直是 100755，`make manifest-check` 用 `[ -x ]`
  校验，所以这类问题只会出现在手改过的设备上。

## 2026-11-07 17:0x 刷完就自动连家里 WiFi（PSK 不进仓库）

问题：每次刷完机器都是"没网"状态，得从 gadget 手动 `nmcli device wifi connect` 一次；
用 B 做放电标定时又必须拔掉 USB 线（USB 也在供电），于是"先连 WiFi 再拔线"成了固定动作。

做法（三层，PSK 只存在于宿主一个目录）：

1. `tools/nm-export-wifi.sh`（root）把 `/etc/NetworkManager/system-connections/*.nmconnection`
   里带 `psk=` 的 WiFi 档案复制到 `~/.pi/agent/.secrets/wifi/`（目录 700、文件 600）。
2. `scripts/60-rootfs.sh` 若发现这个目录，就以只读挂到容器的 `/secrets/wifi`；
   `scripts/rootfs/build.sh` 在 stage 5 之前把它们净化后写进
   `/etc/NetworkManager/system-connections/`（600 root:root，NM 权限不对会直接忽略档案）：
   去掉 `interface-name=`（宿主是 `wlp2s0`，设备是 `wlan0`）、`bssid=`（会把设备钉死在某个 AP 上、
   影响漫游）、`timestamp=`/`permissions=`，并强制 `autoconnect=true`，
   名字里带 5G 的给 `autoconnect-priority=10`（2.4G 是 0），所以优先 5G、5G 没了自动落 2.4G。
3. 没有这个目录就只打一行日志、镜像不含 WiFi 密码 —— 仓库里从来没有 PSK
   （`git ls-files | grep -c nmconnection` = 0）。

真机验证（A，新档案从镜像里取出后装进 `/etc` 再重启，完全不手动干预）：
`wlan0 192.168.88.137/24, ssid BM_WIFI_5G, 活动连接 BM_WIFI_5G:wlan0, 默认路由 via 192.168.88.1 metric 600`，
启动 1.676s + 13.012s = 14.688s。因为 WiFi MAC 已经是序列号派生的固定值，租约也还是 `.137`。

**换密码/换网络**：`sudo tools/nm-export-wifi.sh [SSID档案名…]` 重新导出，再 `make rootfs-<flavour>`（或走
apply+repack 的快速循环）即可。

## 2026-11-07 18:2x 关掉 KWallet/ksecretd（省 70 MB RSS）＋ RDP 默认改成关

**内存**：`ksecretd` 是 D-Bus 激活的（`dbus-:1.2-...portal.desktop.kwallet@0.service`），
不是 Plasma 直接拉起的；自动登录拿不到 PAM 密码 → 钱包本来解不开，它只是常驻 70 MB。
四处一起改才干净：`kwalletrc` 里 `Enabled=false`；`kde-portals.conf` 注释掉
`Secret=kwallet`；**`portals/kwallet.portal` 改名 `.disabled`**（只注释那一行时，门户会回落到
这个声明了 Secret 接口的 `.portal`，后端照样被拉起再以 255 退出，每次开机 1.3 s CPU / 21 MB 峰值）；
mask `plasma-kwallet-pam.service`（自动登录没有密码可解锁）。实测 A 重启后：
`ksecretd` 0 个、内存 `used 1279 / avail 2408`（改前 1316/2371）、启动 14.80 s、0 failed。

**RDP**：`gemini-rdp` 说明里一直写着"本机没有防火墙、密码是 gemini"，但镜像过去是**默认开着**的。
现在默认关：不建 `plasma-workspace.target.wants` 链接、`krdpserverrc` 里 `Autostart=false`，
证书生成 drop-in 保留。实测 `gemini-rdp on` → 3389 立刻在听；`gemini-rdp off` → 停掉并取消自启，
`status` 会多打一行"默认关闭"的提示。

## 2026-11-07 19:0x-19:3x 进度刷成 3 秒 / 合盖深省电开关页 / 全量重构建

**进度**：`scripts/lib-progress.sh` 的心跳从 10 秒改成 **3 秒**（`PROGRESS_BEAT_SEC` 可改），
终端里用 `\r` 原地刷新一行、写日志时每 3 秒一行；带总耗时、当前阶段 `[n/11 名字 Xs]`、
提示（装包阶段数已装包数、mke2fs/zstd 数树大小）、负载和可用内存。外层包住 docker 的心跳
用步长 5（15 秒一行）避免和容器内那层双倍刷屏；当前阶段通过 `/tmp/.gemini-build-progress`
传给心跳子 shell（子 shell 看不到主 shell 后来改的变量）。

**合盖深省电**：`gemini-config` 新增主菜单 **7 合盖省电**（`lidpower lidgpu lidwifi lidbt
lidcpuoff` 一页 checklist，默认全开）。合盖时除了背光 0 + CPU eco，还会把 GPU 钉 238 MHz、
`nmcli radio wifi off`、`systemctl stop bluetooth`、cpu8/9 offline；开盖全部恢复。
实测：合盖 → 亮度 0 / cpu8/9 offline（在线核 0-7）/ wlan0 down / bluetooth inactive /
GPU 238 MHz；开盖 → 全恢复。**没有硬件断电**（DSI/OVL 那 14 个显示时钟合盖时还是
enable_cnt=1，pm_genpd 域仍是 on），真 suspend 要 SPM，见 OPTIMIZE item 11。

**全量构建**：`DESKTOP=kde make arch-x25-spflash` 32m45s 完成，
`out-gemini/gemini-rootfs-kde.img`（6.0G，4.7G 已用 / 894M 可用）+
`out-gemini/gemini-archlinux-x25-wifi-spflash.zip`（1.87G，含 p22 boot 10487808 /
p29 rootfs / p32 hostkey）。镜像核对：合盖五项默认全开、`kwalletrc` 关钱包、
`kwallet.portal.disabled`、krdp `Autostart=false` 且无 wants 链接、2 个 WiFi 档案、
DSP 镜像 61440 字节、firefox 在。

### 2026-11-07 19:4x 设备 B 刷上新镜像（第一次就成功）

用户手动冷启动 B（长按电源 10 s 再按一下）→ `/tmp/flashB-new.sh` 的 SPFT 已经在扫 1-1 口，
抓到了 preloader，**一轮就刷完**（166 s，boot 10487808 + linux 6.00G，`Download Succeeded`）。
刷完自动退出 DA 模式，B 以 `0525:a4a2` 重新枚举，约 58 s 后 ssh 可用。

验收（B，内核 `#133`，serial `0x5b3ff93b`）：`systemctl is-system-running` = running、
0 failed、根分区长到 57G（46G 可用）、合盖五项默认全开、`gemini-config` 有"7 合盖省电"页、
钱包关掉（`ksecretd` 0 个）、krdp `Autostart=false` 且 3389 不监听、2 个 WiFi 档案、
DSP 镜像 61440 字节、firefox/触摸板/并发 4 全在。

**首次开机就自动连上 WiFi**（B 从来没配过）：`BM_WIFI_5G` → `192.168.88.184`，
MAC `02:7a:32:bd:bf:2c` = 由 eMMC 序列号派生并写进 `mac_override`，与 A 的
`02:31:c4:4c:ff:8e` 不冲突 —— 这两件事（WiFi 档案烤入 + 稳定 MAC）第一次在"全新设备"上验证通过。

B 上的合盖深省电也实测了一遍：合盖 → 亮度 0 / cpu8-9 offline（在线核 0-7）/ GPU 238 MHz /
wlan0 down / bluetooth inactive；开盖全部恢复。

## ★ 2026-11-08 傍晚：电池档位（原厂 3.85 V / 副厂 3.7 V）做成开关

**起因**：用户换了电池，怀疑是 3.7 V 电芯（也可能是原厂 3.85 V）。此前内核一律按 4.352 V
充 —— 对 3.7 V 电芯是过充（实测电芯 68 °C），对 3.85 V 电芯没问题；而电量表只有一套
OCV 曲线，换电池后百分比必然偏。

**做法**：两套档案并存，一个开关选，切换不用重启。

* 内核（0049 + 0050）：`mt6351-fgadc` 额外解析 `mediatek,capacity-model-alt`、
  `mediatek,resistance-table-N-alt` 和电池节点的 `ocv-capacity-table-N-alt`；新增
  `pack_37` 模块参数（0644）。切换时作废旧 SoC 让下一采样按新表重锚，设计/学习容量一起换，
  并 `power_supply_changed()` 让 UPower 立即刷新。0049 把 IR 补偿上限从 150 mV 提到 400 mV。
* 器件树：`patches/dts/mt6797-gemini-battery.dtsi` 同时带两套表。原厂表取自
  **gemini-pda-mainline 的 0372 提案**（与厂商 `mt_battery_meter_table.h` 同源），内阻是
  供应商电压表 **+75 mΩ 检流路径** —— vendor 的 `factory-internal-resistance-micro-ohms =
  165000` 正是 90 mΩ 电芯 + 75 mΩ 路径；我们以前缺这 75 mΩ，正是负载下低报的根因。
  板级 DTS 的 `ti,battery-regulation-voltage` 保持厂商 4.352 V，3.7 V 档由用户态设 4.200 V。
* 用户态：`gemini-battery-profile [show|stock|aftermarket37|apply]` 同时写
  `constant_charge_voltage` 和 `pack_37`；`gemini-battery-profile.service`
  （`Before=NetworkManager.service`）开机重放；`gemini-config` 硬件页新增
  「副厂 3.7V 电池」，默认关 = 原厂。

**顺手修掉的构建坑**：插入式 DT 补丁（0060 加 seninf 节点）每跑一次 `prepare-gemini` 就再插
一份（`patch -N --forward` 只在整块 hunk 已存在时跳过，插入的上下文仍匹配），两份同名节点让
dtc 以 `duplicate_node_names` 中断整个 dtbs 构建 —— 以前没暴露是因为 .dtb 一直是最新的。
新增 `scripts/dt-dedupe.py`（按 (缩进, 节点名) 只删逐字节相同的块）并在 `20-prepare` 末尾调用。

**真机状态**：device B 现已在跑 `aftermarket37`（充电终止 4.192 V，档位文件已写），
开机单元已 enable；`pack_37` 要等刷入带 0050 的内核才生效（当前固件没有这个参数，
脚本会明确提示"只切了充电电压"）。

### 耳机没声音 / 外放没声音（2026-11-08 定案）

两条都不是"耳机口坏了"：

1. **插耳机完全没声 = MT6351 的 `Headphone Volume` 是 0,0（该控件 0 = 静音）**。
   这个控件在 PipeWire / UCM 里根本看不到（UCM 只切 port），所以 `wpctl` 显示
   `内置音频 Headphones`、音量 0.91，硬件却一点不响。
   - 判定：`amixer -c 0 cget numid=42` → `values=0,0`（范围 0..18，`dBscale-min=-10dB`）；
   - 修法：`amixer -c 0 cset numid=42 18,18`，并 `alsactl store` 让 `alsa-restore` 恢复；
   - 已固化：`gemini-audio` 的 `playback_route()` 现在**任何**分支都会设 18,18（以前只有
     `headphone`/`auto` 分支设，所以"先走外放、再插耳机"就没声）；`gemini-audio-route.service`
     也改成 `gemini-audio auto` 并在 `multi-user.target.wants` 里启用（以前 Arch 镜像没启用，
     全靠 asound.state 恢复）。
2. **外放不响 ≠ 故障**：`mt6797-mt6351.c` 里外放使能条件是
   `speaker_requested && !jack_present`，**插着耳机时外放功放被强制关掉**（GPIO243/244 读回 lo）。
   拔掉耳机后驱动按 3 次脉冲序列打开功放，日志
   `Gemini speaker amplifiers after enable=1 readback=1,1`、GPIO 变 `out hi`，即正常出声。
   注意 `Speaker Switch`（numid=46）是板上 **BD28623 功放 codec** 的开关，与那两个使能脚无关，
   拿它"切外放/耳机"是错的用法——按 `gemini-audio auto|speaker|headphone` 走。

诊断手法（以后复用）：AFE 的数字通路可以直接从
`/sys/kernel/debug/regmap/11220000.audio-controller/registers` 看——播放时
`AFE_CONN3(0x2c)` 应出现 `0x20`、`AFE_CONN4(0x30)` 应出现 `0x40`（DL1_CH1/CH2 → ADDA_DL），
空闲时都是 0；`AUDIO_TOP_CON0` 在播放时会从 `0x87fd4078` 变 `0x81fd4078`。

#### 根因与修复（2026-11-08 深夜，补丁 0066 / 会话级音频单元）

现象：耳机插着时整机没有声音（耳机、外放都没有），`Speaker Switch` 一关就静音、一开就有声。

根因：机器驱动的路由里 `Speaker` 是 codec `Headphone L/R` 的**唯一 sink**
（`{ "Speaker", NULL, "Headphone L" }` / `"Headphone R"`），而 `gemini_late_probe()`
又默认 `snd_soc_dapm_disable_pin(..., "Speaker")`。WirePlumber 一插耳机就把
`Speaker Switch` 关掉 → `Headphone L/R` 失去所有 sink → codec 内部耳机缓冲
（`HPL/HPR Power`、`DACL/DACR`）全部断电 → 全静音。也就是说这个开关其实是整条
耳机模拟通路的电源开关，不是"外放开关"。

修复（`patches/kernel/0066`）：
1. 新增独立 sink `SND_SOC_DAPM_HP("Headphone Out", NULL)` 并接 `Headphone L/R`
   （名字不能叫 `Headphone Jack`，那是耳机检测的 kcontrol 名）；
2. `gemini_late_probe()` 不再默认关掉 `Speaker` 引脚；外放功放仍旧只由耳机检测 +
   `Speaker Override` 决定。

实测（A 机，耳机插着，440 Hz 10 秒）：`Speaker Switch=on` 与 `=off` 两段**都只在耳机里
出声**；`Speaker Switch=off` 时 DAPM 里 `Headphone Out` / `DACL` / `HPL Power` 仍是 `On`
（修复前全是 `Off`）。

配套：WirePlumber 初始化声卡时会把 `Headphone Volume` 清成 `0,0`（= -10 dB），所以新增
会话级 `~/.config/systemd/user/gemini-audio-session.service`（等默认 sink 出现、再等 5 秒，
跑一次 `gemini-audio auto`）。两台机器重刷后实测开机 `Headphone Volume=18,18`、
`Result=success`。

#### 补充（2026-11-08 晚）：`Speaker Switch` 不是"外放开关"，外放与耳机共用一路模拟

- `Speaker Switch` 是机器驱动 `SOC_DAPM_PIN_SWITCH("Speaker")` 生成的 DAPM 引脚开关，
  关掉它等于切断 DAC→输出整段，**耳机也一起静音**（实测 `SS=off` 时 440 Hz 完全没声）。
  所以 `gemini-audio` 现在把它常开，真正的通断交给 `Speaker Override` + 耳机检测。
- `HPL/HPR Mux` 只有三档有效值：`Open` 全静音、`LoudSPK Playback` 和 `Audio Playback`
  都是"耳机 + 外放同时响"；`Headphone Volume` 最小是 -10 dB 而不是静音。
  → **外放功放与耳机插孔共用同一路模拟输出，无法只喂外放**。
  想"耳机线当天线、只听外放"就插一根没有耳机单元的 3.5mm 线。
- 内核补丁 `0061` 加了 `Speaker Override` 控件（插着插头也能开外放功放），
  默认按 `gemini-config` 的 `spk` 开关（默认开）行事，详见 `docs/FM-CN.md`。

## ★ 2026-11-09 凌晨：中断模式键盘——链路修通了，但撞上 aw9523 的 i2c 竞态（键盘最终仍走轮询）

用户要求"试着把键盘从轮询改成中断"，于是重新开了这条线。

### 1. 真因：设备树把 GPIO 号当成了 EINT 号
`aw9523` 节点原来写 `interrupts = <87 IRQ_TYPE_LEVEL_LOW>`。MT6797 的 pio 中断描述符吃的是
**EINT 通道号**，而 GPIO87 在 `keyboard_soc_pins` 里复用成 `FUNC_EINT10`。写成 87 时
`/proc/interrupts` 里是 `mt-eint … Level 87`（监听错引脚），按键永不产生中断 → 行中断恒 0、
i2c 冻结、keyd 收不到事件。改成 `interrupts = <10 IRQ_TYPE_LEVEL_LOW>` 并重新发布中断域后：

- `mt-eint 10 Level 6-005b` 正确注册；
- 按键 → AW9523 INT → EINT10 → mt-eint → `pinctrl-aw9523` 的嵌套分发 → 8 条行 IRQ
  (`243..250 aw9523 0..7`) 全部触发（实测计数 5/0/27/12/13/0/14/0）；
- 空闲 6 秒 0 次中断（i2c 总线真正静下来，这是轮询做不到的）。

闪现方法：`poll_override = -1` + `unbind/bind keyboard-matrix`，一次开机内可反复切换，
不需要重启（DT 里同时保留 `poll-interval = <20>` 作为安全网）。

### 2. 中断模式多报"幽灵键"，根因是 i2c 事务被撕开
现象：按一个键会多报一个**同一列、行号 = 列号**的键（`8`→`1`、`2`→`w`、`,`→`1`），
中断模式 15/78 次按键出现，轮询模式 0/16。

内核探针（`mkp scan init=… new=[8 个列字节]` + aw9523 的 SET/DIROUT/DIRIN/GET 打印）给出铁证：
驱动驱动列 0 后**第一次**读行寄存器返回 `0x7e`，之后 7 次同一寄存器均为 `0xbf`；而 `0x7e`
正是当时**输出寄存器 0x03** 的内容。

根因：`pinctrl-aw9523` 的 regmap 是 `.disable_locking = true`，其 **irq 线程**（读 `IN_STATE`）
和 `sync_unlock` 里的 `regcache_sync` 都不拿 `awi->i2c_lock`，而 **matrix_keypad 的扫描**拿。
两边并发 → `regmap_read` 的"写地址 / 读数据"两条 message 中间被插队 → 芯片内部地址指针被改掉
→ 扫描把 OUT 寄存器当行状态读回。轮询模式没有 irq 线程抢总线，所以干净。

### 3. 三种修法都不可用（重要：别重复踩）
| 修法 | 结果 |
| --- | --- |
| `disable_locking = false`（让 regmap 加锁） | `BUG: scheduling while atomic: irq/25-6-005b` —— `irq_mask/unmask` 在原子上下文跑，互斥锁睡不了 |
| irq 线程 + `regcache_sync` 手工加 `awi->i2c_lock` | **整机卡死**：扫描与 irq 线程互等，i2c 控制器被拖死，ping 通、22/2222 端口 accept 但零数据返回，用户态饿死；必须长按电源 10 秒恢复 |
| 全改成 `i2c_smbus_read_byte_data()`（adapter 锁内原子） | 思路正确但未完成：本文件里 `regmap_test_bits`、pinconf、缓存路径都要一起改 |

### 4. 结论（用户 02:3x 决定）
**键盘固定走轮询**（`poll-interval = <20>`，自适应 100 ms 空闲），中断域保留在 DT 里只为将来
实验/复现；`poll_override = -1` 是一键切过去的实验开关。设备 #154 已经是这个安全版本，
清理过探针、轮询正常。

### 5. 这轮的踩坑清单
1. **EINT 号 vs GPIO 号**：MT6797 的 pio `interrupts` 写 EINT 通道号（GPIO87→EINT10，
   GPIO64→EINT3），写 GPIO 号不会报错，只是永远不触发。
2. **"0 中断"不能当成功**：空闲 0 也可能意味着扫描彻底停了；必须真人按键 + 看行 IRQ、i2c、
   keyd 三处。`evtest` 在 stdin=/dev/null 时会打印完能力就退出，用
   `tools/kb-evdev-dump.py`（直接读 24 字节 input_event）。
3. **分层定位**：`tools/aw9523-i2c-probe.py` 绕开驱动直读 i2c-6@0x5b，证明芯片层干净后，
   才能确定锅在驱动。`i2cget` 报 `Device or resource busy` 反而是"驱动已绑定"的证据（要 `-f`）。
4. **给 i2c 驱动加锁可能带死整机**：改之前先准备好"看门狗自动刷回安全版"的脚本
   （`scripts/81-spft-flash.sh -p boot out-gemini/gemini-boot.img --reboot <WiFi IP>` 可以用 WiFi
   地址，不需要 USB gadget），并且先在**空闲**状态观察 20 s，再让人按键。
5. **`make bootimg-gemini` 会在 `modules_install` 挂**（缺 `rc-terratec-slim-2.ko`）：直接用
   `scripts/40-initramfs.sh` + `scripts/50-bootimg.sh` 两步出镜像，二者只需要 Image.gz + dtb。
6. 来源核查：ixoo 的 `2026-10-31-keyboard-eint10` 是**真机上跑通的**（station 19 次开机行中断
   可用、空闲 I2C5 0 次/秒），所以方向没错，是他们用的是自己写的 aw9523/pinctrl 组合，没有我们
   这个 regmap 竞态。

## 2026-11-14：从 gemini-pda-mainline 移植第一批（补丁 0078–0085 + 充电闸门）

上游 `origin/main` 到 `c1c3421f`，745 个 proposals 里挑出和本机痛点直接相关、
以及"小而稳"的两档，逐条核对后能移植的都移植了：

| 上游 | 我们 | 结果 |
| --- | --- | --- |
| 0655 声卡随系统挂起 | **0078** `.pm = &snd_soc_pm_ops` | 补上后 ASoC 核心的 suspend 才会被调用（0071 的 AFE 回调也因此才真正会跑） |
| 0712 memif HDALIGN | **0079** | S32_LE 不再按低 24 位读（PipeWire 开 S32_LE 时 48 dB 过响/溢出） |
| 0395 aw8736 | **0080** | 同一颗功放的另一种丝印 |
| 0500 panel 8bpc | **0081** | 管线保留厂商 dither（880 Mbit/s 的 mode clock 我们本来就对齐） |
| 0362-0365 矩阵键盘 | **0082** | `gpiod_get_array_value_cansleep` 一次读全部行（AW9523 每列 8 次 i2c → 1 次）+ 轮询时不再常拉高列 + 可选 ghost filter |
| 0758 mtk-sd 卡断电 | **0083** | `card_off_ms`（默认 100 ms）；`cd-supply` 支持一并带进来，本机是 `broken-cd` 所以不配该属性 |
| 0632 mtu3 总线 suspend | **0084** | 总线已 suspend 时不再否决系统挂起（本机版本把条件收在 `PMSG_IS_AUTO` 上，保留每轮 unbind mtu3 的既有做法） |
| 0607/0616 musb + USB11 PHY | **0085** | 卸载时先摘 transceiver；PHY 只读诊断 dump |
| 0495 DSI 中断掩到 poweron 之后 | 已在树里 | 我们的实现更彻底：`IRQF_NO_AUTOEN` + `irq_needs_power`（mt6797 为 true） |
| 0671 AFE suspend 挂到 DAI component | 等价于 0071 | 我们把 `mtk_afe_suspend/resume` 挂在 `mtk_afe_pcm_platform`（0009 之后 AFE 与平台共用一个 component） |
| 0718-0743 充电 | **用户态 `gemini-charge-guard`** | 上游那套建在他们的 `guard_*` 框架上（我们 bq25890 没有），改成每 30 s 读温度：≥45.0 ℃ 时输入限流 500 mA、充电电流 1.02 A、终止电压 -100 mV；回落到 ≤43.0 ℃ 逐项写回原值 |
| 0755/0757 合盖背光策略 | **`gemini-lid-power` 采纳语义** | 合盖时记下"屏幕是否亮着"（`/run/gemini-lid-power.lit`），开盖只在这时点灯；合盖前已熄屏的保持熄灭（连 2 s 补写也尊重这个标记） |
| 0595-0631 typec/fusb301 系列 | **未移植** | 我们的 fusb301 已经有轮询、只在 sink 时轮询等；剩下的是角色切换重构，而 USB gadget 是这台机器唯一的调试通道，风险大于收益 |
| GNSS 8 个（0422 等） | **未移植** | 上游走"把 MNL 协议搬进内核 GNSS 驱动"的路线，我们是用户态 `gemini-gnssd`；整套换掉等于重做解算链路 |
| btcvsd 5 个（蓝牙通话） | **未移植** | 我们的树里没有 btcvsd 平台驱动与 BT voice card，需要先移植驱动本体，属独立工程 |

实测（A 机，两分区都刷）：

- 键盘：`polling mode, interval 20 ms (adaptive)` 不变，但 i2c-6 中断从 ~936/s 降到 ~320/s
  （10 s 采样 3227 次）。
- 合盖：亮着合盖 → 开盖恢复 1023；先关屏再合盖 → 开盖保持熄灭（0755/0757 语义）。
- 音频：`gemini-fm-audio on 91.4 --direct` → `gemini-suspend test 20` → 醒后 AFE `02c/030`
  与睡前一致，桥按原参数重建。
- 充电闸门：`HOT=300 --once` → 2000000/2048000/4352000 降到 500000/1024000/4240000，
  再 `HOT=600 COOL=999 --once` → 逐项回到原值。
- `card_off_ms=100`、`udc=configured`、`systemctl is-system-running=running`、0 failed。

## 2026-11-14（下半场）：把剩下三块也补了 —— btcvsd / fusb301 / GNSS 内核引导

上一批之后还挂着的三项（当初列为"不跟"）这次都做了，A 机刷机实测：

### 1. 蓝牙语音 btcvsd（补丁 0086）

驱动 `mtk-btcvsd.c` 本来就在树里，缺的是 **MT6797 的声卡**、**DT 节点**和上游那五个修整。
补上后：

- DT：`bluetooth-voice@18000000`（PKV 0x18000000 64 KiB + SRAM bank2 0x18080000 32 KiB，
  中断 GIC_SPI 286，offset `0xf00 0x800 0xfd0 0xfd4 0xfd8`，来自 gemian 3.18 dtsi）
  + `bluetooth-voice-sound`；
- 实测：`lsmod` 里 `mtk_btcvsd` / `mt6797_btcvsd` 都在，`aplay -l` 出现
  `card 1: mt6797btcvsd [mt6797-btcvsd], device 0: BTCVSD`；
- 端到端通话还差真蓝牙耳机（HFP 协商后 SCO 走这张卡），见 `docs/BTCVSD-CN.md`。

### 2. fusb301（补丁 0087）

`-95 failed to poll Type-C status` 的真因是**挂起时轮询还在读 i2c**；另外 IRQ 与轮询两条
路径没有锁、Mode 写入不结束 attach、shutdown 会把 host 模式留给下一个内核。补上：
互斥锁、sleep PM ops（挂起停更新/醒来补读）、`fusb301_stop()` 挂在 shutdown/remove、
sink-only 口看到 sink 按拔出。实测一次 `gemini-suspend test 20` 前后 -95 计数都是 0，
醒来 `udc=configured`、两个口角色正确。

### 3. GNSS：内核从固件引导 DSP（补丁 0088）

上游那条独立 `drivers/gnss/mt6797.c` 用的是他们自己的 CONSYS STP API，本机没有；所以把
**引导逻辑**搬进了我们的 `mtk-consys.c`：open `/dev/gnss0` 时 `request_firmware()`
取 `mediatek/mt6797/gnss_dsp_6797.bin`（106 字节 header + 61440 字节镜像 = 44 片），
发 header/分片并等 `0xFE31`/`0xFE32`（5 次重试、等待翻倍），后者报 `dsp_ready=1`。
`gemini-gnssd` 看到 `dsp_ready=1` 就跳过自己灌镜像，只发 setup 帧。

- 固件由宿主的 `tools/gnss-dsp-firmware.py` 拼（header 取自 `tools/gnss-capture/harness/
  capture-gemian-frames.txt` 的 `HDR` 行，镜像仍是厂商文件、不进仓库），
  `scripts/60-rootfs.sh` 生成、`build.sh` 装进 `/lib/firmware/mediatek/mt6797/`。
- 实测（A）：内核日志 `GNSS DSP 已从固件引导（61440 字节 / 44 片）`，
  `dsp_ready=1`，`gemini-gnssd: 内核已从固件引导 DSP，跳过灌镜像`，
  15 s 内收到 1300+ 帧、每秒 6 条测量、C/N0 18 dB-Hz（室内，仍无定位）。
- **位置解算依旧在用户态**，这次改的是"谁引导 DSP"。

## 2026-11-14（第三批）：mmc 单块标志、PM:EM 每秒自唤醒、MT6351 充电器类型检测、视频硬解

三件事按"性价比"顺序做的，前两件现场验证通过，第三件把驱动/设备树/VA-API 全搬进来了，
但**解码会让 SoC 卡死**（见 `docs/VIDEO-DECODE-CN.md`），所以设备树里默认关闭。

### 1. mmc：每个请求都从多块模式开始（补丁 0089，上游 0774）

`mmc_blk` 在请求失败重试时会给它打上 `MQRQ_XFER_SINGLE_BLOCK`，**这个标志从不清除**，
而 `mmc_queue_req` 是 blk-mq 请求私有数据、按 tag 复用 —— 一次错误之后，同一个 tag 的
每个请求都会退化成"一个扇区一条命令"，直到队列消失。这正是我们 microSD 上见过的
"首个 512 MiB 11 MB/s，之后掉到 1.4–2.5 MB/s"。补丁在 `mmc_queue_prepare()` 里每次
准备请求时把 `flags` 清零。

### 2. PM: EM 只给有 perf domain 的 CPU 重试（补丁 0090，上游 0766）

`em_check_capacity_update()` 遍历所有 possible CPU，只要有一个没有 cpufreq policy 就
1 秒后再跑一次。永远不上线的 CPU 永远没有 policy → 这个 work 每秒自唤醒，永不停。
A72 集群下线（`gemini-cpufreq eco`、合盖真休眠之外的场景）时就属于这种情况。
现在只对"有 perf domain 的 CPU"重试。

### 3. MT6351 BC1.1 充电器类型检测（补丁 0091/0092/0093，上游 0685/0717/0765）

家里的充电器一直被 bq25890 判成 SDP，原因是**它的 D+/D- 根本没接到 bq25890**。
MT6797 的 USB2 PHY 可以把数据线交给 MT6351 的 BC1.1 比较器，厂商就是这么判断
"主机 / 充电主机 / 专用充电器 / Apple 充电器"的。

- `drivers/power/supply/mt6351-usb-type.c`（新驱动，376 行）：插上时把数据线切给 PMIC，
  跑 接触检测 → A1/A2/B2 三步比较，再切回来；结果作为 `mt6351-usb` 这个 power supply 的
  `usb_type` 报出来，不写任何充电寄存器。
- `0765` 把它从"每秒读一次 CHRDET"改成"电量计的 chrdet 中断触发"（`0685` 给电量计的
  MFD cell 补了 `chrdet` 中断资源），空闲时不再每秒唤醒系统。
- 用户态：`gemini-charge-guard` 每次巡检先按 `usb_type` 设输入限流
  （DCP 3 A / CDP 2 A / BrickID 2 A / SDP 1.5 A / Unknown 不动，后者保持 bq25890 自己的判断）。
- 实机（A，插在 PC 的 USB 口上）：`mt6351-usb` 出现，`usb_type` 报 **SDP**（正确 ——
  对端就是主机端口），输入限流自动降到 1.5 A；**切换数据线期间 USB gadget 没掉**
  （`udc=configured`，`usb0 10.15.19.82` 保持）。

### 4. 视频硬解：驱动与用户态都到了，但解码会卡死（补丁 0095/0097/0098）

- 内核：`drivers/media/platform/mediatek/mt6797-vdec/`（stateless V4L2，H.264/HEVC/VP9，
  输出 MM21），VDECSYS 时钟控制器改挂 VDEC 电源域并加 `need_runtime_pm`；
- 用户态：`tools/build-libva-v4l2-request.sh` 交叉编译出 `v4l2_request_drv_video.so`
  （六个 MM21 补丁），装进 `/usr/lib/dri/`；
- 实测：`/dev/video3` 注册成功、时钟 249.6 MHz、`vainfo` 列出三个件的 VLD 入口；
  **但喂码流就卡死**（mtk-wdt 31 s 复位，无 panic）→ 上电/复位序列还差（详见
  `docs/VIDEO-DECODE-CN.md` 的"继续调试步骤"）。
- 因此 DT 节点 `status = "disabled"`，两个只读诊断模块在 fragment 里是 `is not set`。

### 视频硬解：2026-11-14 晚的深挖（两个真因 + 一个未解）

真机（A）上带 `stop_at` 逐级中止 + sysfs 探针调了一晚：

- **修掉①**：VDECSYS 有四道门控，我们只开了两道（缺 `vdec_active`、
  `vdec_cken_eng`），引擎从来没时钟。四道都开之后故障点从"打开设备就挂"
  推到"真正开始解码才挂"。
- **修掉②**：VDEC 电源域不能沿用 bootloader 的 on 状态（SPM 上电序列没跑过），
  改成 `MTK_SCPD_KEEP_DEFAULT_OFF`（补丁 0099，等同上游 0696）。之后寄存器
  读不再挂死，但**恒返回 0**。
- **未解**：写门控寄存器（`GCON+0x0`）立刻挂死整机（mtk-wdt 31 s 复位、无 panic）。
  即"块没有真正点亮/加时钟"。诊断数据：TOPRGU 复位位=0、SPM 里 VDEC=on、
  `vdec_sel` 249.6 MHz 已 enable、`mm_smi_common` 已 enable。
- 诊断经验：硬复位会丢掉全部 `dev_info` 打点（journald 未落盘、pstore 只有本轮），
  只能用"能返回/不能返回"当判据；模块文件在硬复位后会变 0 字节（脏页丢失），
  装完必须 `sync` 并核 md5。
- 因此 DT 节点仍保持 `disabled`，镜像对外没有 `/dev/video` 解码节点。
  下一步清单在 `docs/VIDEO-DECODE-CN.md` 的"剩下什么"。

## 2026-11-16 晚：ixoo 上游第二批移植（A 类 4 项 + B 类 8 项，B 机全程实测）

上游基线从 `c1c3421f`（745 个 proposals）推进到 `68fd96a7`（**776 个**，
release series 到 **0794**）。这一批把"能直接对上本机痛点"的全部落地，
内核改动都在 `sources/linux-gemini`（工作树里还是一次提交前的状态，见文末提交信息），
DT 在 `patches/dts/`，用户态在 `rootfs/overlay-linux-gemini/`。

### A1 电池 headroom → 自动压 CPU 频（上游 0784/0785/0787/0790/0791/0794）

**问题**：老化电芯内阻大，A72 一拉满电压就塌到 PMIC 欠压点，整机掉电、无任何日志。
**现在**：电量计把"电芯还能供多少电流"（`CURRENT_MAX`）报出来，新模块
`drivers/cpufreq/battery-headroom.c` 用能量模型的最坏功耗把 CPU 压到该预算以下。

- 内核：`drivers/power/supply/mt6351-fuel-gauge.c` 的 0784/0787/0790/0791/0794 全套
  （headroom 计算、内阻学习加大步长、headroom 事件去抖 100 mA / 30 s），
  `drivers/cpufreq/battery-headroom.c` 新模块（`CONFIG_CPUFREQ_BATTERY_HEADROOM=m`
  加在 `patches/config/gemini-arch-linux-gemini.fragment`）。
- **本机适配 1：能量模型不存在。** cpufreq-dt 只有在 CPU 节点有
  `dynamic-power-coefficient` 时才注册 EM，我们和上游的 DTS 都没有，于是模块
  只会打印 `cpu0 has no energy model, left uncapped` 并 -ENODEV。已给 10 个核补上
  （A53 240、A72 490，单位 uW/MHz/V²，参照主线 mt8173 的 263/530，20 nm 略降；
  **尚未在真机标定**）。
- **本机适配 2：内阻默认值。** 电池节点原来没有
  `factory-internal-resistance-micro-ohms`，驱动 clamp 到下限 50 mΩ，headroom 被估成
  >10 A（永远不压频）。按实测（3 线程就能把满电拉到 3.6 V 以下）写 **450 mΩ**。
- **本机适配 3：不再乘"未知内阻 3 倍"。** 驱动在还没学到内阻时按 DT 值 ×3 保守估算；
  DT 值一旦是真实测量值（450 mΩ），×3 = 1.35 Ω → headroom 只剩 1.2 A、A72 被压到
  338 MHz。改成"DT 给了 factory 值就按 1 倍用"，只有没给时才用 3 倍。
- **本机适配 4：headroom 下限抬到 3.6 V。** 厂家节流点是 3.1 V，但这块板实测
  3.6 V 以上就断电。做成模块参数 `headroom_uv`（0644，可运行时改），
  `/etc/modprobe.d/50-mt6351-fuel-gauge.conf` 里设 3600000；换新电芯改回 3100000。
- **本机适配 5：模块自己轮询 + 上升平滑。** 电量计的 headroom 事件是"有人读属性才
  发"（0794 的懒通知），没有轮询者就一直不压频 → 模块加 `poll_ms=30000` 自唤醒。
  另外 headroom 在窗口之间能摆动 >1 A，直接跟会让 CPU 上限每 30 s 跳一次 →
  下降立刻生效、上升每次最多 +200 mA（`rise_step_ua`）。
- **用户态**：`/usr/local/bin/gemini-battery-headroom` +
  `gemini-battery-headroom.service`（`Type=exec`，等 policy8 出现再 modprobe，
  不吊 multi-user）+ `/etc/modprobe.d/50-battery-headroom.conf`
  （`charger=bq25890-charger-0 reserve_ua=700000`）。
- **B 机实测（2026-11-16 21:5x）**：满电、插着 USB，`headroom 3.29 A → CPU 预算
  2.59 A → caps 1131/2002/1547 MHz`；**6 个满载线程 15 秒，电池电压只掉到
  4.04 V（之前同样负载 3 秒内掉到 3.58 V 并硬断电）**。
  代价：满电时 A72 上限从 2587 降到 1131 MHz（这台电芯只能这样；新电芯把
  `headroom_uv` 改回 3.1 V 即可恢复）。算法本身是"先砍最高容量簇"，预算紧时
  A72 会先掉到底 —— 上游 0785 就是这么写的。

### A2 microSD：采样点 + 真断电（上游 0778/0779/0780/0781，0759）

- `drivers/mmc/host/mtk-sd.c`：新增 `mediatek,ckgen-delay`（`MSDC_CKGEN_MSDC_DLY_SEL`），
  原来硬写 1；`tuning-step` 与 `latch-ck` 我们本来就有。
- DT（`&mmc1`）：`mediatek,latch-ck = <1>`、`mediatek,ckgen-delay = <0>`
  （vendor 的"晚一级锁存 + 0 延迟"），另外 `cd-supply = <&mt6351_vmch_reg>`：
  槽位不再 always-on，卡死时驱动能真的断电 100 ms 再上电（`card_off_ms`）。
- B 机实测：`gemini-sd-speed` 自动档切到 sdr104，日志出现
  `card powered off for 100 ms` → `new UHS-I speed SDR104`，说明断电重启这条路真的走了。

### A3 键盘改回行中断（上游 0381 + 0382/0383）

**幽灵键的根因就是上游 0381**：aw9523 的 regmap `disable_locking`，irq 线程读
`IN_STATE` 不拿 `i2c_lock`，与矩阵扫描共用 regmap 的解锁工作缓冲；2026-11-09 我们
手工加锁把整机弄死，是因为锁**跨过了** `handle_nested_irq` 的嵌套分发（被分发的
`matrix_keypad_interrupt` 会 `disable_irq_nosync` → `chip_bus_lock` → 同一把锁，
同线程自锁）。现在的写法：

- `pinctrl-aw9523.c`：irq 线程只把**两段端口读**包进 `i2c_lock`，**分发前释放**；
  `irq_bus_lock` 里成对拿 `i2c_lock`，`irq_bus_sync_unlock` 里 `regcache_sync` 之后放。
- `matrix_keypad.c`：新增 `held-poll-interval`（上游 0382/0383）——按住一个键时
  同一行再按第二个键不产生中断（Shift+Z、Ctrl+Alt 都在同一行），有键按住就每 20 ms
  补扫一次，全松开再交回中断。顺手删掉了 probe 里重复了一遍的 `poll_override` 块。
- DT：`&keyboard_matrix` 删 `poll-interval`、加 `held-poll-interval = <20>`。
- **B 机实测**：`matrix-keypad keyboard-matrix: row interrupt mode`，
  i2c-6 中断计数 10 秒内 **0 次**（轮询模式是 940 次/秒），8 条行 IRQ 已注册。
  **真人按键验证待做**（我这边无法按键；回退不用刷机：`echo 20 > poll_override` + unbind/bind）。
- 没有跟 0385（ghost filter 的驱动扫描）：我们的 `needs-ghost-filter` 只解析不实现
  （0364/0365 从来没移植），DTS 也没开，所以那条不适用。

### A4 A72 最低两个频点 880 mV（上游 0775）

`cluster2_opp` 的 338/676 MHz 从 800/850 mV 提到 **880 mV**，`vproc-big` 的
`regulator-min-microvolt` 同样 800 → 880 mV：两核都下线时 VPROC2 停在最后一个
工作点的电压，而固件的 `CPU_ON` 是用 **750 MHz** 起这个簇的（880 mV 正好是
845 MHz 点的电压）。实测 `vproc-big = 880000`。

### B5 Caps Lock 指示灯（上游 0771/0772/0773）

- `matrix_keypad.c`：`linux,capslock-trigger` → 注册 `<dev>-capslock` 触发器、
  声明 `LED_CAPSL`、把 EV_LED 转成 trigger 事件（控制台和 Wayland 合成器都走这条）。
- DT：`led@12` 加 `linux,default-trigger = "keyboard-matrix-capslock"`。
- **踩到的坑：默认触发器有竞态**。LED 和 keypad 是两个模块，谁先 probe 谁说了算；
  LED 先 probe 时找不到触发器就保持 `none`（B 机两次启动一次成功一次失败）。
  所以加了 `gemini-capslock-led.service`（oneshot，最多重试 60 s，只在触发器存在
  且当前是 `[none]` 时设置）。
- 实测：`evtest --query /dev/input/event2 EV_LED LED_CAPSL` rc=0；
  用例程向 `/dev/input/event2` 写 `EV_LED LED_CAPSL 1/0`，
  `red:indicator-7` 的 brightness 跟着 255/0 变。

### B6 da9213-legacy：VPROC1 读缓存（上游 0749/0756）

我们的驱动结构比上游新（有事务/回滚），所以按语义重写而不是打补丁：

- `get_voltage_sel`/`is_enabled` 对 BUCKA 直接回答"最后一次已验证的写入"，
  不再每次走 I2C6（上游实测 schedutil 线程 13 % 时间花在 `is_enabled`）。
- 写入仍然先读寄存器：新增 `da9213_legacy_update_bits_transaction_ex(..., expect_old)`，
  读到的值不等于缓存时报 `selector 0x%02x changed behind the driver` 并返回 -EBUSY。
- BUCKB 一律读芯片（安全固件会写它的 selector）。
- 实测：`gemini-cpufreq eco/full` 来回切，0 条 "changed behind"，A72 频率正常。

### B7 aw8738 功放 DAPM 顺序（上游 0707）

功放原来比喂它的 codec 输出**早 90 ms** 上电（瞬态会听到"噗"一声）。
给 aw8738 的 widget 加更晚的 DAPM 子序列（`seq`），跟上游一致。

### B8 panfrost：dma-buf 共享 BO 不许被 purge（上游 0693）

`PANFROST_MADV_DONTNEED` 除了"只有一个用户"之外，再拒掉"已被 export/import"的 BO
（`base.import_attach || drm_gem_object_is_exported`）。QtWebEngine 每帧导入一次
dma-buf，原来会刷 1466 条 `panfrost_gem_open` 警告，且 shrinker 可能在别的进程手里
purge 掉它。

### B9 devfreq passive：跳过没有 policy 的离线核（上游 0715）

我们的 `governor_passive.c` 还是老逻辑：`get_target_freq_with_cpufreq()` 遇到没有
policy 的在线核返回 `-EINVAL`，`cpufreq_passive_register_notifier()` 对任何没有
policy 的 possible CPU 返回 `-EPROBE_DEFER`。A72 开机离线/晚上线时，mtk-cci-devfreq
会反复 defer，每次重试都把 CPU 轨抬到 CCI 的最高电压再掉下来。现在两个地方都跳过
（`!cpu_online(cpu) → continue`），与上游 0715 等价（我们这版没有 `cpu_without_opps()`）。

### B10 息屏省电三小项

- `leds-aw9120.c`：`LED_CORE_SUSPENDRESUME`（上游 0652）——挂起前由 LED 核心把所有
  输出清零，醒来恢复亮度（每个点亮的输出是毫安级）。
- `pwm-mtk-disp.c`：上游 0514 + 0788——duty 0 时把 block 关掉（`off_at_zero`，
  pwm-backlight 没有别的关屏手段），并释放 `clk_main`/`clk_mm`，下次非 0 duty 再打开；
  同时把"已经关了"的早退路径补全（`!state->enabled && !mdp->enabled → return 0`）。
  实测亮度 0 → 1023 → 0 → 700 来回切，`actual_brightness` 每次都跟上，0 条内核报错。
- `mt6797-gate-unused.c`：上游 0789——只有"DT 节点确实绑定了驱动"才算时钟使用者。
  本机 ICUSB 有 MUSB 主机驱动绑定，所以仍然保留；实测仍然 gate 了 24 个门控。

### 明确没跟的（以及原因）

- **0786（A72 ≥1885 MHz 标 turbo）**：这是把持续上限降到 1677 MHz 的散热策略，
  与我们的 `gemini-cpufreq full`（用户明确要满频）+ 0114 的热滤波 + 这次的
  headroom 压频冲突，属"再压一层"，不做。
- **0385（ghost filter 的驱动扫描）**：见 A3，我们的 ghost filter 从来没实现。
- 上游 0769/0777（serial console 关闭后断电）：只省 UART 时钟，优先级低于上面所有项。

### 这一批的验收（B 机，192.168.88.184，7.3.4-gemini-gb3b151f6aafa）

- `systemctl is-system-running` = running，0 failed；
- 内核 err 只有已知的 `debugfs: '11240000.mmc' already exists`；
- 键盘行中断模式、i2c 空闲 0 次/10 s；microSD SDR104 + 真断电重启；
- 电池 headroom 1.9-4.9 A 之间（随温度/窗口摆动，已被平滑），
  6 线程满载不再掉电；A72 上限由 headroom 决定（满电 1131-1378 MHz）；
- Caps Lock 触发器与指示灯联动正常；
- 亮度 0/1023 往返、GPU、音频、WiFi、蓝牙、VDEC、摄像头均无回归。

## 2026-11-16 深夜：A72 PMU、开机再省 1.7 s、以及「编译时机器重启」的定位与保护

这一节是接了用户两个报障/要求：① A72 簇的 perf 计数器；② **yay 编译时随机重启**。

### 1. 「编译时重启」的真因（实测证据链）

现场是 A 机（`0x22da8f3a`），插在 PC 的 USB 口上（BC1.1 判成 **SDP**，输入限流 1.5 A，
电池 100%、`Not charging`），用 yay 从源码编 `wiliwili`（C++/SDL2，332 个目标、-j4）。
每 0.5 s 采样一次电池电压/电流/各簇频率，每行 fsync，掉电后也能看到最后几百毫秒。

结论（三条叠加，缺一不可）：

1. **电芯老化**：内阻 ~0.4 Ω。8 个满载线程 60 s 实测 4.20 V → **3.78 V**；
   之前没有保护时 3-6 个线程 3 s 就把电压拉到 3.58 V 以下，PMIC 欠压**硬断电**。
2. **充电器帮不上忙**：PC 的 USB 口（SDP）只给 0.5-1.5 A，编译时负载峰值就要 1.5-2 A；
   而且电量满时 `bq25890` 已经进入"充满"状态（`charge_type=Fast` 但输入电流≈0），
   负载基本全压在电芯上——`battery/current_now` 在编译期间在 **-300 mA 与 +25 mA 之间来回跳**，
   就是"输入限流 + 充满终止"两个原因交替。
3. **断电是硬断电，不是内核崩**：`journalctl --list-boots` 里上一次启动停在半路
   （没有 `systemd-shutdow`、没有 panic），`/sys/fs/pstore/console-ramoops-0` 里是**本轮**的
   开场日志（这台机器没有 RTC，pstore 时间戳永远是 2010-01-01，别拿它判断上一次）。

所以"编译时随机重启"= **老化电芯 + 弱电源 + 满载电流** 的欠压断电，不是软件 bug。

### 2. 第三层保护：`gemini-power-guard`（新增，4 Hz 看电压降频）

内核里的 `battery-headroom`（上一节）靠**内阻模型估算**、30 s 才重算一次，对"编译刚开始
那一秒"没反应；`gemini-cpufreq eco` 又要用户手动切。所以补一个用户态守护：

- `tools/device/gemini-power-guard.c`（编译进 `/usr/local/bin/gemini-power-guard`，
  静态、RSS 1.4 MB、4 Hz 读 sysfs，CPU 占用 <0.1% 单核）。
- 档位表 `/etc/gemini/power-guard.conf`，每行 `电压(µV):A72(kHz):A53(kHz)`，
  默认 6 档：3960 mV 以上不压、3880 → 1885/1800、3800 → 1677/1547、
  3740 → 1300/1300、3660 → 1000/1000、3600 → 676/800。
- 采样用最近 3 次的中位数；**掉压立即降档**，回升要稳定 `HOLD_MS`（默认 2 s）才一档一档
  升回去，避免在阈值上来回抖。
- 只写 `scaling_max_freq`，而且**目标 = min(硬件最高, 档位, 用户上限 base)**：
  base 在"没被压过"时跟随 sysfs，所以 `gemini-cpufreq eco` 会被当成新的上限；
  内核 `battery-headroom` 的 freq_qos 另外再叠一层（两者取小）。
  换句话说：这个守护**只可能把上限压得更低**，不会把别的机制设的上限抬上去。
- `gemini-power-guard.service`（`Type=simple`、`Restart=always`、`Nice=-5`）：
  cpufreq-dt 是开机 ~50 s 才 modprobe 的，policy 还没出现时程序自己退出并由 Restart 重试。
- 每 2 s **重扫** cpufreq policy：A72（policy8）是 `gemini-a72-online` 在开机几十秒后
  才 bring up 的（也会被 eco/热插拔下线），只在启动时扫一次的话真正吃电的两个核
  永远进不了表；重扫时同一个 policy 沿用原来的 `base/capped`，否则会把刚压下来的值
  误当成"用户上限"。
- `gemini-config` 硬件开关组新增 **「满载时按电池电压自动限频（防重启）」**（`powguard`，默认开），
  关掉写 `/etc/gemini/no-power-guard` 标记（`do_powguard 0/1`）。

**实测**：
- 假电压自测（`POWER_GUARD_VBAT_FILE=`）：3.775 V → A53 立刻降到 1300 MHz（A72 目标 1300，
  但内核 qos 已经压到 1131，取小 → 保持 1131）；改回 4.23 V → 每 2 s 升一档。
- 8 个满载线程 60 s：最低 3778 mV，**没有重启**，守护日志能看到降档/升档；
- **真·yay 编 wiliwili 1.6.0（332 个目标，`-j4`，约 40 分钟）**：**编完并装上**
  （`pacman -Q wiliwili` = `1.6.0-1`），全程最低 **4084 mV**，无重启、无 OOM、无 panic。
  期间电池电流在 -300 mA ↔ +25 mA 之间来回（见下面第 2 条），A72 上限被内核
  headroom 压到 1.0-1.5 GHz。
- **另一个发现：编译时真正把 CPU 压下来的是热 throttling，不只是电压。**
  同一场编译里 `soc-thermal` 摸到过 85 °C 的 passive 跳变点，之后 `step_wise`
  按 `hysteresis = 20 °C` **一直压到 65 °C 才放**，于是 `cpufreq-cpu0/4/8` 的
  `cur_state` 长期停在 11-13/15，A53 只有 481-832 MHz、A72 845-1001 MHz（在这期间
  电压一直 4.2 V 以上，和欠压无关）。也就是说这台机器"编译慢"是**热设计**的结果，
  想快就得接受更热（改 `patches/dts` 里 `cpu_throttle` 的 trip/hysteresis），
  没有安全上的必要别动。

### 3. A72 簇的 perf 计数器（原来永远 probe 失败）

`pmu-a72` 一直 `status = "disabled"`，因为 `armv8pmu_probe_pmu()` 用
`smp_call_function_any(&supported_cpus)` 读 PMCNT，而固件把两个 A72 关着、用户态
（`gemini-a72-online`）十几秒后才拉起 → probe 报 `failed to probe PMU!` 就再也不重试。

修法（3 处）：
1. `drivers/perf/arm_pmuv3.c`：该簇没有任何在线核时返回 **-EPROBE_DEFER**（原来 -EAGAIN 直接失败）；
2. `drivers/soc/mediatek/mt6797-a72-power.c`：A72 online 回调里 `schedule_work()` 做一次
   `bus_rescan_devices(&platform_bus_type)`（`driver_deferred_probe_trigger()` 没有导出，
   而这个驱动是 built-in、rescan 用的公开 API；放 workqueue 里避免在 CPU 上线回调里阻塞）；
3. `mt6797.dtsi` 去掉 `pmu-a72` 的 `status = "disabled"`——PPI7 与 A53 共用，靠 GIC 的
   **partitioned PPI**（`ppi_a53`/`ppi_a72` 分区）区分，实测两簇可以同时注册。

实测（A 机）：`/sys/bus/event_source/devices/` 里出现 `armv8_cortex_a72`，
内核日志 `hw perfevents: enabled with armv8_cortex_a72 PMU driver, 7 counters available`；
`perf stat -e armv8_cortex_a72/cycles/ -C 8` 有数。

### 4. 开机时间：13.37 s → 11.68 s（A 机实测）

两个 `Type=oneshot` + `WantedBy=multi-user.target` 的单元原来压在关键路径上，
改成 `Type=exec`（job 在 execve 就结束，脚本继续在后台跑，`Before=` 的顺序仍然保留）：

- `gemini-battery-profile` 1.99 → 0.42 s（写充电终止电压，晚几百毫秒无所谓）；
- `gemini-time-sync` 5.9 s（刷机后第一次要 HTTP 探测）→ 后台。

另外 `gemini-config apply` 从 1.26 s 压到 0.90 s：`get_bt/get_cpu/get_gpu/get_spk/get_ant/
get_touchpad/get_a72` 全部改成 bash 内建读（原来每个都 fork `cat`/`tr`/`sort`），
`i2c_dev` 的 `tr+basename+dirname` 改成内建，`do_jobs` 内容没变就不重写文件。
`get_ssh`/`get_time` 改成看 `multi-user.target.wants`/`timers.target.wants` 链接
（`systemctl is-enabled` 各 ~50 ms）；顺带修掉一个真 bug：Arch 上 `SSH_UNIT` 判成 `ssh`
而 enable 出来的链接叫 `sshd.service`，于是每次开机都以为 SSH 是关的、白跑一次 `do_ssh`。

`get_cpu` 现在读 **state.conf**（而不是比较 scaling_max 与 cpuinfo_max）：有了
`battery-headroom` 的 freq_qos 之后，A72 的上限永远低于 `cpuinfo_max`，按 sysfs 比较会
永远显示"关"，然后每次开机都跑一遍 `do_cpu` 去"恢复满频"——既白花时间又和压频打架。

### 5. 顺手修的：microSD 槽位在"没插卡"时狂踢电源

`cd-supply` 的脉冲原来在每个 `MMC_POWER_OFF` 都执行，而 `broken-cd` 的空槽位每秒都要
重新探测一次 → 开机头两秒就打了 6 条 `card powered off for 100 ms`，每次还在 rescan
worker 里 `msleep(100)`。现在 3 s 内只允许脉冲一次（卡死恢复走的是 unbind/bind，
第一次就会立即脉冲，不受影响）。

### 6. 「充电器贡献 85 % 输入限流」被误判的 DCP 撑开（B 机 2026-11-16 23:0x~23:24）

B 机（`0x5b3ff93b`）当晚用 yay 编 wiliwili 时连续硬断电 **5 次**
（23:05/23:09/23:12/23:18/23:23，`last -x` 里能对上 `zsh_history` 里 23:00/23:07/23:16 三次
`yay -S wiliwili`；每次都在编译开始 2-4 分钟内），日志同样停在半路、无 shutdown/panic。
定位到内核 headroom 报的是 `headroom 4563249 uA / CPU budget 3863249 uA /
caps 2587000/2002000/1547000` —— **等于完全没压**：

- `50-battery-headroom.conf` 里有 `charger=bq25890-charger-0`，模块把充电器
  `input_current_limit` 的 85 % 加进预算；
- `mt6351-usb-type` 把那个 USB 口判成 **DCP → 3 A**，于是凭空多出 2.55 A；
- 而实际电源根本供不动：`bq25890-charger-0/voltage_now` 只有 **4.28-4.36 V**（正常 5 V），
  并且反复掉线（`online` 在 1/0 之间跳），电池 5 分钟里从 98 % 放到 82 %。
  也就是"插着电"其实一直在放电，预算却被虚高的 2.5 A 撑开了。

坐实这一点（B 机，临时卸载 `battery-headroom`、A72 放回 2587 MHz、2 个线程）：
**300 ms 内 4.06 V → 3.69 V**（3.75 V 阈值中止），折算内阻 0.3-0.4 Ω；同一状态下再叠
`gemini-camera` 预览，28 s 后整机掉电 —— 与 A 机的结论完全一致（电压塌穿，不是软件 crush）。

处置：`/etc/modprobe.d/50-battery-headroom.conf` **去掉 `charger=`**（只留 `reserve_ua`），
预算只按电芯的 `CURRENT_MAX` 算。改完 B 机：`headroom 2.10 A → 预算 1.40 A →
caps 338/962/1547 MHz`。接真 5 V/2 A 电源、并确认能持续供流时才把那行加回来。

顺带修了 `gemini-power-guard` 的一个硬伤：原来只在启动时扫一次 cpufreq policy，而
**A72（policy8）是 `gemini-a72-online` 在开机几十秒后才 bring up 的**（也能被 eco/热插拔
下线），于是真正吃电的两个核永远进不了表、永远不被压。现在每 2 s 重扫，同一个 policy
沿用原来的 `base/capped`。B 机实测：启动时 2 个 policy，`echo 1 > cpu8/online` 之后日志
`policy 数量 2 → 3` 并立刻按当前档位压上；假电压自测 3.400 V → 档 5（A53 降到 715 MHz）、
改回 4.350 V → 每 2 s 一档升回，12 s 到档 0（`policy0` 回到 1547 MHz）。

B 机部署状态（2026-11-16 23:5x，未重刷镜像，直接 scp 二进制 + 单元 + 配置）：
`gemini-power-guard` active、识别 3 个 policy、假电压自测通过；`battery-headroom` 重新
modprobe 后不再把充电器算进预算，界面层看到的 `policy8` 上限由内核 qos 决定（338 MHz）。

两台机器都已经对齐到同一份（2026-11-17 00:5x）：A 机���来跑的是**没有重扫**的旧二进制、
`50-battery-headroom.conf` 里也还留着 `charger=`。实测 A 机的 `VBUS` 也只有 **4.264 V**
（`usb_type=Unknown [SDP] DCP CDP BrickID`、`limit` 1.5 A、`ibus`≈0、`Not charging`），
和 B 机同样是"接着线供不动"，所以同样去掉 `charger=`。现在 A：guard（带重扫）active、
3 个 policy、`headroom 1.91 A → 预算 1.21 A → caps 338/650/1547 MHz`；B：338/962/1547 MHz。
两台二进制 md5 一致（`b40ebedf…`，对应提交 `61cc678` 的源码）；之后另一台终端在
中位档（eco）与 base 语义上又做了改进（见 `### 7.` 之前那一节的源码），需重新编译
后再同步到两台。

### 7. 踩到的坑：不要把 `cpufreq-dt-order.service` 拉进 multi-user 的单元

第一版 `gemini-power-guard.service` 写了 `Wants=/After=cpufreq-dt-order.service`
（想让它等 cpufreq 就绪），结果开机从 **11.7 s 变成 47 s**：`cpufreq-dt-order` 是 oneshot，
里面 `for i in $(seq 1 90); do [ -e /sys/bus/platform/drivers/mt6797-a72-preflight/a72-power ]`
最多 sleep 90 s，一旦被多用户目标拉进来（而不是被自己的 timer 在 50 s 拉起），
就整段压在关键路径上（实测 38.8 s）。

正确写法：**只保留 `Restart=always` + `RestartSec=10`**，policy 不存在时程序自己退出，
由 systemd 循环重试直到 `cpufreq-dt-order.timer` 把 cpufreq-dt 装好（实测重启 4 次后稳定，
开机 11.65 s 不变）。同理：任何 `Type=oneshot` 且内部会 sleep/等设备的单元都别写进
`Wants=`，要写就用 timer。

另外 `arm_pmu_device_probe()` 对 `-EPROBE_DEFER` 不再打 `failed to probe PMU!`
（原来每次延迟探测重试都刷一条 err，开机十几条）。

### 8. headroom 的分配顺序与 base 判定（2026-11-17 凌晨修正）

**① 上游 0785 的"先砍最高容量簇"在这台机器上很糟**：按贡献砍之前，一个 1.4 A 的预算会把
A72 一路压到 **338 MHz**（两核最小值），而两个 A53 簇照样满速——但电流其实主要花在 A53 上
（EM 最坏值 2056 mA/3.59 A）。改成**每次从当前功耗最大的 policy 降一档**（同样的预算、同样的
模型，只是分配顺序），实测 1.165 A 预算下是 `1131/962/897 MHz`，A72 保住了 1.1-1.5 GHz。

**② `gemini-power-guard` 的 base 不能取 `scaling_max_freq` 的瞬时值**：
那个是**生效值**，内核的 `freq_qos`（battery-headroom）和 thermal cooling 都会把它压低。
第一版把瞬时值当"用户上限"，结果一次热降频之后 base 被钉在 **338 MHz**，再也升不回去
（服务重启一次就复现）。现在 base 由 `/etc/gemini-config/state.conf` 的 `cpu=` 决定
（`0` = 全频 → `cpuinfo_max`；`1` = eco → `scaling_available_frequencies` 的中位档，
与 `gemini-cpufreq` 的 `median_opp` 同一规则），之后只允许**往上**跟到"未压时见过的最大值"
（qos/thermal 只会降不会升，所以最终会收敛到用户真正设的上限）。
同时记住"上次写进 sysfs 的值"，避免 qos 一直压着时每 250 ms 重复写同一个数。

**⑤ 交付物**：内核提交 `b19844889` → 版本串 `7.3.4-gemini-gb1984488959a`
（`make kernel-gemini` 1m44s，0 错误），`out-gemini/gemini-boot.img` 已刷 A 机，
`/usr/lib/modules/` 只留这一个目录；`make rootfs-repack` 重出 6.0 GiB linux 分区镜像，
`make manifest-check` / `manifest-check-rootfs` 都过。A 机实测：开机 11.58 s、
`running`、0 failed、内核 err 0 条、caps `1131/1092/1014 MHz`、8 线程 60 s 最低 4.22 V、
真·yay 编 wiliwili（332 目标 / -j4 / 约 40 min）最低 4.08 V 未断电。

**④ 两台设备已对齐**：B 机（另一台终端 2026-11-17 00:5x 做的）与本机在 conf（去掉
`charger=`）、单元（去掉 `Wants=/After=cpufreq-dt-order`）、`gemini-config` 上同 md5；
本文第 6 节的 `338/962/1547 MHz` 是"只改 conf"时的扩建值，按 ① 改完顺序后实测
`1131/962/897 MHz`。

**③ 编译负载下真正压频率的往往是热而不是电压**：`soc-thermal` 摸到 85 °C 后 step_wise
按 20 °C 回差一直压到 65 °C 才放，期间 A53 只有 481-832 MHz（电压一直 4.2 V 以上）。
想快就得改 `patches/dts` 的 `cpu_throttle`（trip/hysteresis），属于散热取舍，别当 bug。

### 9. 2026-11-17 凌晨（自主迭代）：电量计上电 OCV、摄像头 sensor 控制、能量模型标定受挫

上游 ixoo 参考树这晚前进到 `b4ad7ebd`（proposals 784 个，到 0805）。逐条 gap-check 后这一轮做了
三件事，另外把"没能做成的"也记清楚。

**① 上游 0795 + 0796：电量计的上电 OCV 锚点（移植，但本机寄存器对不上）**

- 0795（两行）：第一个有效的 headroom 值也要 `power_supply_changed`，否则等它的 CPU 限频从开机
  起就"没收到消息"（上游实测第一个 cap 晚了 155 s）。我们这版加了 30 s 轮询，影响小，但补上正确。
- 0796（40 行）：把**PMIC 上电时自己采的电池电压**（`AUXADC_ADC21`，bit15 = 就绪）当作第一个
  OCV 锚点，替掉"端电压 + 5 s 平均电流 × 内阻"那种在开机负载摆动下能差半伏的校正
  （上游症状：容量几秒内 70 % → 100 %，跨过 80 % 充电上限来回）。
- **本机实测这个寄存器不是电池电压**：`0x0e2a` 读到 `0xd5d1`，按上游那套"15 位 / 1.8 V 满量程 /
  3 倍分压"折算是 **3.62 V**，而同一时刻电池是 **4.29 V**（差 670 mV）。直接用会把容量锚到 **2 %**。
  所以移植时加了**可信度闸门**：折算值和刚读到的端电压相差 > 300 mV 就放弃并 `dev_info` 说明，
  退回原来的校正路径。日志现在是
  `start-up OCV 0xd5d1 折 3620379 uV 与实测 4293896 uV 相差太大，忽略`，容量保持 100 %。
  结论：这条在上游的板子上也许成立，**MT6351 + 我们这个 PMIC 配置下不成立**，代码留着但等于 no-op。

**② 摄像头：sensor 的 V4L2 控制项终于用起来了（`gemini-camera`）**

0113 把 hi556 注册成真 subdev 之后（`/dev/v4l-subdev1`，名字 `hi556 5-0020`），可用控制项有
`exposure`（6..2066）、`analogue_gain`（0..240）、`digital_gain`、`red/blue_balance`、
`horizontal_flip`、`test_pattern`、V/H blanking。这一轮给 `gemini-camera` 加了：

- `SensorCtl`（按 `/sys/class/video4linux/v4l-subdev*/name` 里以 `hi556` 开头的那个自动找节点，
  用 `v4l2-ctl --get/set-ctrl` 读写）；
- 新命令行：`--gain/--exposure/--red/--blue/--flip/--test-pattern/--sensor`；
- 预览与 `--capture` 默认**自动增益**（0.5 s 一次，按帧亮度把 `analogue_gain` 往 62/255 拉，
  `--no-auto-exposure` 关掉）。

**踩到的两个实机事实**（都不符合直觉，记下来免得再试）：

1. **`exposure` 写进去完全无效**：连拍 60 帧，中途把 exposure 从 100 改到 1500，帧亮度
   59.7 / 59.1 一动不动；单独跑 6 与 2066 也是 59.3 / 60.3。但 **`analogue_gain` 有效**
   （0 → 240 时帧亮度 43.0 → 78.3），`test_pattern` 也有效（1 → 全黑）——说明 i2c 通路和
   `s_ctrl` 都通，只有曝光寄存器在这条采集路径上不起作用（怀疑 hi556 内部 AEC 或该模式的
   exposure 另有关联寄存器）。所以自动曝光实际调的是**增益**。
2. **软件管线本来就会归一化亮度**：`--gain 38` 与 `--gain 0` 两张 PNG 的前 80 行均值是
   117.6 / 115.7（`auto_levels` 把画面拉平了），所以自动增益的可见收益主要在**暗光噪声**
   （把信号抬离 ADC 底噪），不是亮度。

**③ 能量模型标定：这轮做不成（记录方法学与原因）**

`dynamic-power-coefficient` 现在是 240（A53）/490（A72）的估算值（比 mt8173 的 263/530 略低，
按 20 nm 折算），它同时影响 EAS 放置和 `battery-headroom` 的"最坏电流"。标定思路是：
每个簇用 `taskset` 固定线程、`scaling_min/max_freq` 固定频率，量电池端功率，再
`C = P / (V² f)`。设备上的脚本 `/tmp/emcal.sh` 跑出来是这样：

```
idle 4292 mV 0 mA / a53small(4T@1.0G) 4289 47 / a53big(4T@1.4G) 4285 17 / a72(2T@1.6G) 4241 -74
```

**明显无效**：4 线程满载只有几十毫安、A72 甚至是负的。原因是**充电器在线**——电池接近满电时
系统从 VBUS 取电，电池电流≈0，CPU 的电流根本不出现在 `battery/current_now` 里
（这跟我们 11-16 记的"编译时充电器几乎不出力"是同一枚硬币的两面，取决于电池是否满、VBUS 强弱）。
**要标定必须拔掉 USB 线**（A 机还有 WiFi，不影响远程），这轮做不到，方法学和脚本留在文档里。
在那之前维持保守值：`battery-headroom` 的最坏值比实测高约 2 倍，正好当安全裕度。

**④ 顺手：`gemini-battery` 打印 headroom 与当前 cpufreq 上限**

```
battery : 100%  Not charging
voltage : 4.289 V
current : 0 mA
temp    : 37.0 C
charger : online=1 charge_type=N/A
limits  : input 1500 mA, charge 2048 mA, vterm 4.35 V
headroom: 1984 mA（电芯还能供，电量计估算）
cpufreq : 0@1014 4@1092 8@1131 MHz
```

一眼能看出"是不是被保护机制压着"（这一台日常就被 headroom 压在 1.0-1.1 GHz）。
`voltage_ocv` 不是每个电量计都提供（mt6351-fuel-gauge 没有），没有就只打端电压。

**⑤ 上游 0797-0805 的分诊结论（都不跟）**

| 提案 | 结论 |
| --- | --- |
| 0795 / 0796 | 已移植（0796 在本机被闸门判否，见 ①） |
| 0800 mtu3：device-default 口无对端时断电 | 不跟：我们的 gadget 是唯一 USB 调试通道，且需要 role provider 才触发 |
| 0801 mt6351-usb-type：按 VBUS 设 USB role | 不跟：同上（会动 gadget 的 pullup/时钟），另外它还改 BC1.1 检测时序，风险大于省下的待机电流 |
| 0802-0805 SPM SODI / cpuidle D4 | 不跟：vendor cpuidle+SODI 路线，我们 2026-11 已确认 vendor cpuidle 在没有完整 SPM 程序时会挂死，日常用 s2idle，深睡走 patches 0107-0112 的 mem 路径 |

### 10. 2026-11-17 上午：与提交号对齐（0018/0019 导出）、phy 日志噪音、A 机交付态

夜里那轮改完之后直接提交了内核树，于是 `LOCALVERSION` 的 `-gemini-g<sha12>` 跟着变，
而设备上只刷了 `boot`、`/usr/lib/modules/<旧版本>` 没换 —— 表现是**所有模块都加载不了**
（`wlan0` 不存在、`keyd` 起不来、`is-system-running=degraded`），而当时只有 WiFi 一条路，
ssh 干等了几小时。教训是老的（见 §7），这次又踩：**提交内核树之后必须重编 + 重装模块 +
重刷 boot，三件一起做；改内核树期间保留 USB gadget 通道。**

本轮收尾做了三件事：

1. **`phy-mtk-tphy` 的 debugfs 只建一次**（0019）。`mtk_phy_xlate()` 每次 `of_phy_get()`
   都会调 `phy_debugfs_init()`，而本机的 Type-C 控制器每次唤醒都重探并重新解析 phandle，
   于是同一批文件被建第二遍，每次唤醒打 6 条 err
   （`debugfs: 'type' already exists in 'phy-11290000.t-phy.N'`）。加 `dbgfs_done` 标记后，
   实测一次 s2idle 往返后 `journalctl -k -p err` 仍为 **0 行**（之前 6 行/次）。
2. **补丁导出补齐 0018/0019**（`patches/kernel-7.3.4/`），README 同步（am 范围改成 0001..0019，
   版本串改成 `7.3.4-gemini-g7100f0a4d5b2`）。
3. **A 机对齐到交付态**：`uname` = `7.3.4-gemini-g7100f0a4d5b2`，`/usr/lib/modules` 只剩这一个
   目录，内核头 `linux-gemini-headers-<同一版本>` 重建（114 MB，`build`/`source` 软链指回去），
   `make rootfs-repack` 出 6.0G 镜像 + 1.4G tar.zst，`manifest-check` 与
   `manifest-check-rootfs` 均「一致 ✓」。

验收（A 机，刷新后冷启动）：`Startup finished in 1.611s (kernel) + 9.877s (userspace) = 11.489s`、
`is-system-running=running`、0 failed、`journalctl -k -p err` 0 行、`/dev/uinput` 与 `keyd`
正常（`modules-load.d/uinput.conf` 自启生效，重启后无需手救）、`wlan0 192.168.88.137/24`
connected、`red:indicator-7` 的 `[keyboard-matrix-capslock]` 触发器在位、
`gemini-suspend test 20` rc=0 且醒后 WiFi 自动恢复、err 仍为 0。

#### 10.1 WiFi 终端故障日志降级（0020）

`mt6797_wifi_hif_runtime_terminal()` 在打印故障摘要之前，会先把 16 个 TX 队列的
计数器快照逐条 `dev_err` 出来（`terminal TX credits: available=…` + `terminal TX queue=0..15 …`）。
这些是**纯软件计数**，但每次唤醒只要触发一次固件重启就会打一轮 —— A 机实测一次 s2idle
往返后 `journalctl -k -p err` 从 0 行变 18 行，看起来像出事，其实驱动已经自愈。

现在这 17 条降到 `dev_info`（`loglevel=7` 仍然可见），真正的摘要
`runtime HIF fault -110 from mt6797_wifi_ais_hif_real_terminal+0x1c/0x30 …; WLAN firmware
powered off and stopped` 保持 `dev_err`。

验证（A 机，`gemini-suspend test 20` 触发一次真实 fault）：err 级只剩 **1 行**（那条摘要），
`grep -c "terminal TX queue="` 仍有 16 条（info 级），30 s 内 `gemini-wifi-recover` 报
「wifi 已连上：wlan0」，`nmcli` 回到 100，无需重启。

同轮把交付物对齐到 `7.3.4-gemini-g4d1cfa090879`：模块树/内核头都换成该版本、
`make rootfs-repack` 出 6.0G + 1.4G、`manifest-check` 与 `manifest-check-rootfs` 均「一致 ✓」、
boot.img 11032576 B。A 机冷启动 1.569 s + 9.927 s = **11.497 s**、running、0 failed、err 0 行。

### 11. 2026-11-17 傍晚：跟上游 0806-0816 —— 中断接收早就有了，补上的是「固件 802.11 省电」

参考树这轮从 `b4ad7ebd`（784 proposals，到 0805）前进到 **`e523d03e`（816 proposals）**，
26 个提交、`configs/`+`docs/`+`experiments/` 合计约 2447 行。逐条 gap-check 的结论：
**这一批只有两块内容，一块我们早就有，另一块是真空白。**

| 提案 | 内容 | 结论 |
| --- | --- | --- |
| 0807-0811 | WiFi **中断收包**（DT 给 SPI 283、WHIER 默认源 + 回读、CONSYS probe 时置 CCCR IENx） | **已有**（7.2.9 血统就带，见下） |
| 0812-0815 | WiFi **固件 802.11 省电**（`CMD_PS_PROFILE`，上游实测 143→86/93 mA） | **本轮实现**（本机没有） |
| 0806/0816 | cpuidle **SODI**（CPU0 的 WFI+SODI idle state，D5 阶段只到 "prepared"） | 暂不跟（见 ④） |

**① 中断收包：我们已经有，别重复移植**

- 权威 DTS `patches/dts/...gemini.dts` 的 `wifi@180f0000` 本来就写了
  `interrupts = <GIC_SPI 283 IRQ_TYPE_LEVEL_LOW>; interrupt-names = "hif"`（等价 0808）。
- `hif_runtime.c` 里是完整一套：写 `WHIER_DEFAULT` 并**回读比对**（不等就 -EIO，比上游 0809 更严）、
  `mt6797_wifi_ahb_irq_gate_update()` 写 CCCR IENx（0810）、`IRQF_NO_AUTOEN` + 线程化 IRQ +
  `rx_work` + rearm（0807）、`rx_pending` 时补排 `rx_work`，否则 unmask。
- A 机实测：`/proc/interrupts` 的 `254: … 283 Level 180f0000.wifi` 有计数，
  `/sys/kernel/debug/180f0000.wifi/recovery` 显示 `mode=2`（RUNTIME，即中断模式）。
  空闲 60 s 只有约 5 次中断（固件已经滤掉大部分信标）。

**② 固件 802.11 省电：本轮实现（内核树提交 `030945cd1`）**

上游那套在 mac80211 里（`bss_info_changed` 拿 `BSS_CHANGED_PS` + `join.c` 发 one-shot 命令），
我们这棵树是 **cfg80211 直连**（`radio.c` 自己实现 `cfg80211_ops`），所以改了三个文件：

1. `ais_protocol.{c,h}`：新增 `mt6797_wifi_ais_ps_profile_build()`，命令 **0x05**，
   payload `CMD_PS_PROFILE_T { ucBssIndex, ucPsProfile, 0, 0 }`。
   命令号和布局不是照抄上游，而是本仓库自带的厂商源码：
   `sources/vendor-connsys-mt6797/wlan/gen3/include/nic_cmd_event.h:78`（`CMD_ID_POWER_SAVE_MODE`）与
   `:623`（`CMD_PS_PROFILE_T`）。我们的驱动命令空间与 GEN3 逐条一致
   （`BSS_ACTIVATE=0x11`、`STA_UPDATE=0x13`、`CHANNEL=0x1c`），所以这条也按 GEN3 来。
2. `radio.c`：`mt6797_radio_ps_send()` / `mt6797_radio_ps_work()` / cfg80211 `.set_power_mgmt()`。
   - 只在**数据阶段**下发：`connected && pm_started`，WPA2 还要等端口授权（4 次握手完），
     否则会把 EAPOL 拖到 DTIM（未授权时只允许发 profile 0）；
   - 失败**只记日志**（`mt6797_wifi_hif_runtime_fail()` 保留），不拆一条能用的链路；
   - 按 `bss.generation` 去重：重连、唤醒、重复 `set_power_mgmt` 都不会多发；
   - 关联动作（`finish_pm`）、授权动作（`authorize_pending` / `change_station`）、
     唤醒（`resume_done`）、用户态开关都会 schedule 同一个 work，串行在 `connection_lock` 里。
3. 档位由 module 参数 `power_save` 选：**0 关 / 1 最大省电 / 2 fast（默认 2）**，
   运行时 `echo` 到 `/sys/module/mt6797_wifi/parameters/power_save` 即可改。

用户态接口（以前是 -95 `EOPNOTSUPP`，现在可用）：

```bash
iw dev wlan0 get power_save          # Power save: off / on
iw dev wlan0 set power_save on|off   # 触发 0x05 profile=2 / =0
```

A 机实测（`7.3.4-gemini-gb68173a3cec5`，模块热替换，未刷机）：

```text
off      irq 282/60s   rtt min/avg 0.937/1.803 ms
fast(2)  irq 367/60s   rtt min/avg 1.352/2.393 ms     日志: WLAN power save profile=2 sent
max(1)   irq 397/60s   rtt min/avg 9.490/74.494 ms    ← 只在 DTIM 醒，符合预期
off 再测 irq 244/60s   rtt min/avg 0.937/1.803 ms
```

三种档位固件**都接受**（没有任何 error 事件），链路不掉、`iw link` 正常、`journalctl -k -p err` 0 行。
`fast` 是日常档：RTT 只多 0.5 ms；`max` 会明显卡（74 ms 平均），只适合极端省电。
另外顺手去掉了"每次关联先发一遍 profile 0"的多余命令（新的一次关联本来就是常醒）。

**电池侧实测（同一台，两轮 A/B/A，共 4 组“关”样本）**

设备插在 PC 的 SDP 口、电量 100 %，`current_now` 恒在 0 附近量不出差值，所以用
「把 `input_current_limit` 压到 100 mA 让系统改从电池取电」的办法造出可测的放电电流
（`gemini-charge-guard` 会每 30 s 把限流写回 SDP 的 1.5 A，测的时候要先 `systemctl stop` 它）。

| 档位 | 电池电流 | 说明 |
| --- | --- | --- |
| off | -219 / -217 / -211 mA | 三轮基线一致 |
| fast(2) | **-152 / -158 mA** | 省 **≈60 mA（27%）** |
| max(1) | -157 mA | 与 fast 持平，延迟却是 30 倍 |

- 与上游 `143 → 86/93 mA`（省 50-57 mA）在同一量级，说明收益来自固件省电本身，不是我们这版实现。
- 吞吐不受影响：同一份 20 MB 文件 `curl` 下载，PS on 4.49/4.60 s，PS off 4.51/4.62 s（≈35 Mbit/s）。
- 关联状态下扫描正常（`iw dev wlan0 scan` 抓到 8 个 BSS），内核 err 0 行、无 `runtime HIF fault`。
- 因为 max 不比 fast 更省、延迟却差 30 倍，**默认档定为 fast**。

**默认启用 + NetworkManager**

驱动侧 `power_save_default=1`（默认）会置 `WIPHY_FLAG_PS_ON_BY_DEFAULT`，但**光靠它不够**：
wpa_supplicant 首次关联会把省电关掉（开机后 `iw get power_save` 是 off）。
可用路径是让 NM 在激活后重新打开——`nmcli c modify <ssid> 802-11-wireless.powersave 3`，
实测重连后立刻出现 `WLAN power save profile=2 sent` 且状态保持 on。
所以镜像里 `scripts/rootfs/build.sh` 在烤 WiFi 档案时强制写入
`[802-11-wireless] powersave=3`（设备侧的现有档案也已改成 enable）。

**③ 顺手留下的工具**

`/root/ps-ab.sh [每档秒数]`（仓库里是 `tools/device/ps-ab.sh`）做 4 档 × N 秒的
`off / fast / max / off` 对照，输出 `mA / irq / dV / cap / rtt`；正常应该**拔掉 USB、
用电池**跑（脚本会先判 `bq25890 online`）。本轮为了不拔线，是临时把
`input_current_limit` 压到 100 mA 造放电电流，所以表里的绝对值偏小（背着 USB 输入），
**差值**才是要看的东西。

**④ SODI（0806/0816）暂不跟**

0806 是"`SYS_CIRQ` 只克隆边沿，SPI 283 是电平 → 收包不能结束 SODI"的可选开关，
0816 才把 SODI 注册成 CPU0 的 idle state，而且上游自己写的是 **"prepared"**（D5 四窗口 180 s 的
电流对比还没跑）。我们的 `drivers/soc/mediatek/mt6797-spm-sleep.c` 只跑 vendor "mem" 的 PCM
（合盖 s2idle 那条，patches 0107-0112），vendor cpuidle 在完整 SPM 程序缺失时会挂死（2026-11 已确认）。
等上游出实测数据再评估。

**⑤ 部署状态（重要，别踩 §10 的坑）**

- 内核树这轮提交后 `LOCALVERSION` 变成 `-gemini-g030945cd1`，而 A 机**跑的还是**
  `7.3.4-gemini-gb68173a3cec5` + 医好的同版本模块（`/root/mt6797-wifi.ko.orig-20261117` 是原版备份）。
  下一次正式出镜像时必须 **boot + 模块 + rootfs 一起刷**，否则就是 §10 那次"所有模块都加载不了"。
- 热替换时的坑也复现了一次：`modprobe -r mt6797-wifi` 之后重新加载，固件下载 `-71`，
  `gemini-wifi-recover` 判定 `radio_fence` 并按 `RECOVER_REBOOT=1` 自动重启（30 s 后），
  起来后新模块正常。**模块热替换必然冒这个险**，有 USB gadget 时尽量走 `systemctl reboot` 而不是 `modprobe -r`。

## 12. 2026-11-17 深夜：省电开关进 TUI + 四条开机就一直在刷的驱动问题

### 12.1 `gemini-config` 的「WiFi 省电」开关（`wifips`）

这个开关本来就在（驱动不支持时自动隐藏），现在驱动支持了，所以把它做实：

- `default_state` 归到"默认开"（与镜像里 NM 档案的 `powersave=3` 一致）
- `do_wifips` 除 `gemini-wifi-power on|off` 外，同步改 NetworkManager 档案的
  `802-11-wireless.powersave`（3=开 / 2=关）。不同步的话关掉后下次连接又被 NM 打开。
  **keyfile 里那一段叫 `[wifi]`**（`[802-11-wireless]` 是 D-Bus 属性名）——
  `scripts/rootfs/build.sh` 里原来写的正是后者，所以 `powersave=3` 一次都没生效过；
  现在 awk 同时匹配两种写法。改 `nm_wifi_powersave()` 只在档案值不同时才调 nmcli，
  开机 `gemini-config-apply` 不会为此多花时间。
- 文案换成实测数据（fast 省 ~60 mA、ping +0.5 ms；max 延迟 70 ms 不推荐）。

A 机实测：`nonint do_wifips 1/0` → 档案 2/3、`iw get` off/on，断线重连后保持；
TUI「系统服务」组里可见；`status` 显示正确。

### 12.2 电池侧实测（两轮 A/B/A，熄屏与亮屏各一轮）

`current_now` 在插着 USB 时恒为 0，所以用「把 `input_current_limit` 压到 100 mA
让系统从电池取电」造出可测的放电电流（先 `systemctl stop gemini-charge-guard`，
它每 30 s 会把限流写回 SDP 的 1.5 A）。每档 120 s、每 2 s 采样一次取平均：

| 场景 | PS off | PS fast(2) | 省 |
| --- | --- | --- | --- |
| 亮屏静止 | -219 / -217 / -211 mA | -152 / -158 mA | **≈60 mA（27%）** |
| 熄屏静止 | -209 mA | -157 / -152 mA | **≈55 mA（26%）** |

与上游 `143 → 86/93 mA`（50-57 mA）同量级，说明收益来自固件省电本身。
吞吐不受影响（20 MB 下载 4.49/4.60 s vs 4.51/4.62 s），关联状态下扫描正常。
**s2idle 与 PS 相容**：`gemini-suspend test 20` 醒后 `iw get power_save`=on、
wlan0 地址不变、HIF fault / fence 均 0。

### 12.3 四条「开机就一直在刷」的驱动问题（内核树 `4cbc66a4b`）

| 问题 | 实测 | 修法 |
| --- | --- | --- |
| `mtk-msdc 11240000.mmc: card powered off for 100 ms` | 空卡槽时 **1842 条 / 1h52m**（16 次/分钟，VMCH 一直在切） | `msdc_ops_set_ios()` 的 POWER_OFF 只在 `mmc->card` 存在时脉冲（空槽没有卡可复位；unbind/bind 恢复路径不受影响）。修后 0 条 |
| `work func mt6797_accdet_work enqueued on deprecated workqueue` | 每次开机 1 条 | `system_wq` → `system_percpu_wq` |
| `work func mt6797_btif_stp_bootstrap_full_retry …` | 修完上一条后剩下的那条 | 同上 |
| `work func mt6797_cci_update …` | 同上 | `system_unbound_wq` → `system_dfl_wq`（7.3.4 把这两个都标了废弃） |
| `[PLANE:n:plane-n] pixel format with alpha exposed but blend mode not setup` | 每次开机 6 条 | mt6797 的 OVL 数据表补 `.blend_modes = PREMULTI\|COVERAGE`（硬件本来就有 AEN + 常量 alpha，之前只是没声明，`mtk_plane_init()` 因此不建属性）；不给 PIXEL_NONE，保证 `blend_mode \|\| has_alpha` 的 AEN 条件与原行为等价 |

刷后同一台机器：`msdc=0  wq=0  ovl=0`，`systemctl --failed` 空，
`tools/device-acceptance-check.sh` = 128 OK / 2 WARN（面板/触摸旧日志滚掉）/ 0 FAIL。
顺带清掉了设备上三个旧版本 `/usr/lib/modules/*`（8.9G → 稳定）。

### 12.4 剩下的内核噪音（看过，暂不动）

- 连接/断开瞬间 `RX data rejected error=-95/-74`（每次关联 2-3 条），是密钥安装窗口里的
  残留帧，链路无影响。
- `platform cci: deferred probe pending: wait for supplier …/BUCKA`、
  `a72-power`、`regulator-cpu-sram`、`11200000.i2c/clock-controller` 的 deferred probe：
  DT 里引用的 BUCKA/BUCKB 在这个 PMIC 上没有对应 regulator（实际存在的是
  `vproc-little/big`），相关功能都走别的路径；`/sys/class/devfreq/cci` 正常（16 档，
  当前 676 MHz）。动它等于改 A72 供电接线，收益不明、风险高，留着。
- `usb_phy_generic: dummy supplies not allowed for exclusive requests (id=vbus)`、
  `phy 112c0000.t-phy.1: no u3 intr efuse, but dts enable it`：DT 描述与实际硬件能力
  不符，但 USB host/gadget 都正常，碰它有丢调试通道的风险。

## 13. 2026-11-17 深夜：插电时 A72 从 1.13 提到 1.68 GHz（battery-headroom 的充电器加成）

**现象**：`scaling_max_freq` 写 2587000 会被弹回 1131000，`/proc/interrupts` 之外一切正常，
A72 永远上不了 2 GHz；`gemini-power-guard --status` 与 `scaling_max` 对不上，越查越乱。

**真因**：不是 cpufreq 驱动，是 `drivers/cpufreq/battery-headroom.c`（内核模块）用
`freq_qos` 压的上限：

```
battery_headroom: headroom 1.9 A, CPU budget 1.2 A, caps 1131000/1092000/897000 kHz
```

预算 = 电芯 `CURRENT_MAX`(1.9 A) − `reserve_ua`(0.7 A)。而 `charger=` 参数
**2026-11-16 被有意去掉**过：充电器输入限流的 85% 也会算进预算，而
`mt6351-usb-type` 会把普通口误判成 DCP、写 3 A 限流 → 预算虚高 2.5 A →
A72 放回 2587 MHz → 编译负载几秒就把电芯拉到 3.6 V 以下硬断电（当晚连掉 5 次）。

**本次做法**（内核树 `df6a552f2`）：把加成加回来，但加两个闸门
（`/etc/modprobe.d/50-battery-headroom.conf` 里显式写死，可现场改）：

| 参数 | 默认 | 作用 |
| --- | --- | --- |
| `charger=` | `bq25890-charger-0` | 插电时把输入限流的 85% 计入 |
| `charger_max_ua` | 1.2 A | **充电器最多只能贡献 1.2 A**；端口被谎报成 3 A 也涨不上去（实测把 `input_current_limit` 写 3 A，headroom/预算/上限完全不变） |
| `charger_floor_uv` | 3.7 V | 电芯电压低于 3.7 V 时充电器一律不计入（低电量+突发负载是最危险的组合） |
| `reserve_ua` / `leak_pct` | 0.7 A / 30% | 改成 0644，方便现场微调 |

**实测（A 机，PC 的 SDP 口、1.5 A 限流、电量 100%）**

| | A72 | A53 大 | A53 小 |
| --- | --- | --- | --- |
| 不加 `charger=` | 1131 MHz | 1092 MHz | 897 MHz |
| 加 `charger=`（现默认） | **1677 MHz** | **1495 MHz** | **1391 MHz** |

- 10 核满载 45 s（`/root/sag.sh` 每秒记电压）：A72 实测跑到 1677000 kHz，
  **最低电压 3.78 V**、无复位、WiFi/HIF 无异常。压力测试前后都用 `uptime` 确认没重启。
- 只在插电时生效；拔掉充电器仍是原来的 1131/1092/897（电芯老化，满载会掉压）。
- 排查提示：**`gemini-power-guard` 每 250 ms 会重写 `scaling_max_freq`**，
  所以手工 `echo` 进去的值会被覆盖，看到"写不进去"时先看 `journalctl -k | grep battery_headroom`
  和 `gemini-power-guard --status`，别怀疑 cpufreq 驱动。
- 反复 `modprobe -r/­modprobe battery_headroom` 会让 VPROC 电压与各 policy 上限处于临时状态
  （观察到上限 845→1001 漂移）；判断真实状态要**重启一次**再看，干净启动时
  `caps` 与各 `scaling_max_freq` 完全一致。

## 2026-11-18 上午：跟 ixoo 最新（0817–0823）：能抄的只有一条，且本机是 no-op

用户要求"分析上游最新有没有可以照抄的，抄过来"。本地参考树从 `7c3fcd37`（11-05）
快进到 `5bae59ac`（2026-11-17 21:08 -0500），**0816 之后新增的提案只有 0817–0823**，
全部围绕 **SODI / CPU0 cpuidle**，另加一条 fuel-gauge 和一条 WiFi 默认值。

### 逐条结论

| 提案 | 内容 | 结论 |
| --- | --- | --- |
| 0817 | SYS_CIRQ 改回 kick 之后编程（0816 提前后在 ping 下 21 个周期就复位） | 不跟：我们树里**没有 SODI**（`mt6797-spm-sleep.c` 961 行，无 `sodi_*`），只做 `mem` |
| 0818 | `power_save` 默认 2（fast） | **已有**（`030945cd1`，`radio.c` 里默认 2） |
| 0819 | `sodi_idle` 开关（不注册 CPU0 cpuidle） | 不跟（同上） |
| 0820 | `sodi_idle_states` 1/2（只注册 WFI） | 不跟（同上） |
| 0821 | `sodi_timer_cap`（周期在下一个 local timer 前 1 ms 结束） | 不跟（同上） |
| 0822 | 检查 CPU0 的 SGI/PPI（GICR 0x19200000）与 ISR_EL1 | 不跟（同上） |
| 0823 | 上电 OCV 当作"静置 OCV"用来学内阻 | **已抄**（见下），本机 no-op |

上游自己把 SODI 判死了：D5a/D5b/D5f 在"两个 idle state + 入站 ping"下都会复位，
D5g/D5h 只把挂死点定位到"周期本身"，最终结论写在
`experiments/2026-11-07-mt6797-cpuidle/README.md` 的 Conclusion：
**这颗芯片在已装固件上没有 WFI 以下的 per-core idle state**，可用的杠杆只有
"暗屏 hotplug" 和 "`mem` suspend"。所以我们不往 SODI 投时间是对的。

### 抄了什么：0823（`mt6351-fuel-gauge`，内核树 `4917cb0`）

`mt6351_fg_pwron_anchor()` 里 `anchor_trusted = false` → **`true`**：上电前采的 OCV
不依赖内阻，可以当作静置值参与学内阻，不必等第一次静置或充满。上游遇到的现象是
"开机就上 1.5–1.8 A 负载跑 5 分钟，headroom 一直用老化假设值"。

本机上仍是 no-op：这颗 PMIC 的 `AUXADC_ADC21` 读到 **3.62 V**（电池 4.28 V），
前面的可信度闸门直接返回（日志 `start-up OCV 0xd5d1 折 3620379 uV 与实测 4276098 uV
相差太大，忽略`）。所以抄它是为了**保持与上游同步**，行为不变。

验证（A 机，热替换模块，没刷机）：`install -m644` 新 `.ko` → `modprobe -r/-i` →
`start-up OCV … 忽略` 照旧出现、`battery_headroom` 的 caps 与断电前完全一致
（1391/1625/1677 MHz）、`headroom 1980 mA`、`grep -c "driver failed to report"` = 0、
`journalctl -k -p err` 无新增。

### 顺手做的同步审计（都已在树里，别重复"移植"）

- microSD 采样（0778/0779/0780/0781）：DTS 已有 `mediatek,latch-ck = <1>`、
  `mediatek,ckgen-delay = <0>`，`mtk-sd.c` 有 `ckgen_dly`；
- PWM 时钟门控（0788）、gate-unused 只认已绑定驱动的节点（0789）：`pwm-mtk-disp.c`、
  `mt6797-gate-unused.c` 都是新版；
- Caps Lock 指示灯（0771–0773）：`leds-aw9120` + `/sys/class/leds/input2::capslock` 在跑；
- eMMC HS400（0627）：DTS 有 `mmc-hs400-1_8v` + `hs400-ds-delay`，启动日志是 HS400。

### 两条"可以抄但没抄"的（要用户点头）

1. **`leak_pct` 30 % → 50 %**（上游 0785 在 T11 实测：目标 3.10 V 被超了最多 28 mV）。
   A 机实测（运行时写参数，不重启）：30 % → caps `1391/1625/1677`；
   50 % → `1274/1495/1495` MHz。也就是用 5–11 % 的频率换更厚的安全边。
   我们有 `gemini-power-guard` 看真实电压兜底，所以**没有改默认值**；
   要更保守就直接 `echo 50 > /sys/module/battery_headroom/parameters/leak_pct`，
   或在 `/etc/modprobe.d/50-battery-headroom.conf` 里加 `leak_pct=50`。
2. **暗屏时 hotplug 掉 A53 大簇/L 簇**（上游实测 D = 34.5 mA、L = 25.6 mA、
   CPU1–3 再 8.9 mA；暗屏只剩 CPU0 时整机 77–80 mA）。我们的 `gemini-idle-dim`
   熄背光后目前什么都不做，这是省电余量；但要处理"音频/RDP/编译在跑时不能下线"，
   属行为改动，等确认。

### 顺带记下的上游电量/待机数字

- 600 s s2idle = **73.3 mA**（电池、暗屏、CPU1–7 下线、CONSYS/相机卸载）；
  `mem` = **42 mA**。这两个数正好是我们 `liddeep`（SPM 深睡实验开关）的价值依据。

## 2026-11-18 中午：落地上游两条（headroom 50 % 边距 + 熄屏后下线大核）

第 1 项分析完之后用户要求把这两条都落地。

### 1) `battery-headroom` 的 `leak_pct` 默认 30 % → 50 %（内核树 `385201ce3`）

上游 `2c0f6ed1` 的依据：T11 实测 headroom 把自己定的 3.10 V 地板超了最多 28 mV，
而 L 簇一档值 33–47 mV；按那次 headroom，50 % 能把最低样本压在 3.12 V。
我们这颗电芯是 2018 年的、同样老化，所以跟。

A 机实测（干净启动，插着 PC 的 SDP 口、电量 100 %）：

| `leak_pct` | policy0 (A53 小) | policy4 (A53 大) | policy8 (A72) |
| --- | --- | --- | --- |
| 30（旧默认） | 1391 MHz | 1625 MHz | 1677 MHz |
| 50（新默认） | 1274 MHz | 1495 MHz | 1495 MHz |

代价 5–11 % 频率；收益是载重时电压更不容易塌（`gemini-power-guard` 仍是最外层兜底）。
现场改：`echo 30 > /sys/module/battery_headroom/parameters/leak_pct`（0644），
或 `/etc/modprobe.d/50-battery-headroom.conf` 里加 `leak_pct=30`。

### 2) `gemini-idle-park`：熄屏之后把 A53 大簇 + A72 下线

`gemini-idle-dim` 只是把背光写 0，10 个核还全在线。新工具在"熄屏满 30 s 且没人在用"
时把 `cpu4-9` 下线（保留整个小簇 cpu0-3），亮屏/有活动立刻上线。
依据是上游 2026-11-17 的量测：A72 两个核 -34.5 mA、A53 大簇 -25.6 mA、
cpu1-3 再 8.9 mA，暗屏只剩 CPU0 时整机 77–80 mA。

不动的情况（都有实测）：有 PCM 在播（放歌/放视频/FM 桥）、有 RDP 会话
（`/proc/net/tcp*` 里 3389 的 ESTABLISHED）、CPU 忙 >20 %、合盖中、背光还亮着。

**A 机实测（2026-11-18）**

| 场景 | 结果 |
| --- | --- |
| 熄屏 30 s | `online=0-3`，日志「熄屏：下线 cpu9 8 7 6 5 4」 |
| parked 时网络 | `ping 192.168.88.1` 正常（ssh 全程走 WiFi 没断） |
| 注入一个按键 | 背光 1023、`online=0-9` 在 3 s 内恢复，`gemini-cpufreq apply` 自动重放档位 |
| 放音（`speaker-test -D hw:0,0`）| 5 s 内 unpark（`pcm=RUNNING` 检出），停止后按 GRACE 重新 park |
| 假 RDP 连接（本机 3389 建链）| `rdp_active` 检出，连接断开后不再检出 |
| 电源子系统 | parked 时只剩 policy0（1274 MHz），`gemini-power-guard --status` 正常、0 报错 |
| 常驻开销 | 唤醒态 **0.13 % 单核**（30 s 采样：0/0/1 jiffies），parked 态更低 |

**两个性能坑（值得记住）**

- 这台机器 **fork 一次 ≈ 4.6 ms、`sleep` 一次 ≈ 12 ms**（`sh -c true` 24 ms）。
  第一版每轮 `sleep 3` + 几个 `$(...)` 就把常驻开销做到 0.6 % 单核（380 ms/60 s），
  比它省下来的电还多。现在：睡用「自己持有读写端的 FIFO + `read -t`」（内建，不 fork）、
  取第一个词不用 `$( )` 而写全局变量、`/proc/net/tcp*` 用 `readarray` 一次读完。
- `why_not` 里枚举 233 个进程的 `comm` 要 42 ms：删掉（并行编译由 CPU 忙判据覆盖，
  单线程编译本来就只用 1 个核，下线 4-9 不影响它）；PCM/RDP 检查节流到 `MEDIA_SECS=5`。

**开关**：`touch /etc/gemini/no-idle-park` 或 `systemctl disable --now gemini-idle-park`；
配置 `/etc/gemini/idle-park.conf`（`PARK_CPUS=4-9` / `GRACE=30` / `POLL=3` / `MEDIA_SECS=5`）；
手动 `gemini-idle-park park|restore|status`。

### 顺带踩到的构建坑（会重复踩，记牢）

- **`make -C sources/linux-gemini O=... M=drivers/xxx` 会把产物编到源码树里**
  （`sources/linux-gemini/drivers/xxx/*.o/.ko`），`out-gemini/` 下那份还是旧的。
  正确姿势是给目标路径：
  `make -C sources/linux-gemini O=$PWD/out-gemini/kernel ARCH=arm64 LLVM=1 LOCALVERSION= drivers/power/supply/x.ko`
- **必须显式 `LOCALVERSION=`**：树里有未提交改动时 `setlocalversion` 会加 `+`，
  vermagic 变成 `7.3.4-gemini-g<sha>+`，`insmod` 报 `Invalid module format`
  （`scripts/20` 会传这个变量，手工编译别忘了）。
- 模块热装顺序：`install -m644` → `sync` → `modprobe -r`（有消费者时先卸消费者）→ `modprobe`。
  本次卸 `mt6351-fuel-gauge` 时 `battery-headroom` 还开着所以要先卸它，否则 `-EBUSY`。

## 2026-11-18 下午：第 2 项 —— X11 复测，卡点收窄成"旋转"

**先纠正一个前提**：Arch+KDE 镜像里**根本没装** X11（`xorg-server` 等一个都没有），
2026-11-01 那次"X11 起来但屏幕卡死"是 **Kali/XFCE 镜像**的结论。所以这一项先做最小复现。

### 复现步骤（A 机，全程 ssh 监控，可自愈）

1. `pacman -S xorg-server xorg-xinit xorg-xauth xorg-xrandr xterm xord-xwd xorg-fonts-misc`；
2. **必须有** `/etc/X11/xorg.conf.d/20-gemini.conf`：`Driver "modesetting"` +
   `Option "kmsdev" "/dev/dri/card0"` + `Option "AutoAddGPU" "false"`。
   没有它 Xorg 直接死在
   `Cannot run in framebuffer mode. Please specify busIDs for all framebuffer devices`
   （mediatek-drm 是 platform 设备，Xorg 的 udev 自动配置挑不中它，退回 fbdev）。
3. 临时钩子：`~/.zprofile` 顶部判断 `/etc/gemini/x11-test`（内容是 epoch 截止时间），
   没到期就 `startx /bin/sleep 3600 -- :0 vt1 -ac`。**截止时间写在标志文件里**，
   这样即使连不上也能保证下一次开机自动回到 Plasma（不会 X11 死循环）。
   `-logfile` 在"elevated privileges"下会被 Xorg 拒绝，日志改用 `/var/log/Xorg.0.log`。
4. 重启（`tty1` 起 X），ssh 进去验证。

### 结果 1：X11 本身现在能跑（老结论已失效）

```
X.Org X Server 1.21.1.26
# xrandr
Screen 0: minimum 320 x 200, current 1080 x 2160, maximum 4096 x 4096
DSI-1 connected primary 1080x2160+0+0 (normal left inverted right x axis y axis)
   1080x2160     57.10*+
```
`xrandr` 立刻返回、`journalctl -b -k | grep -c "DSI timeout"` = **0**。
也就是说 2026-11-01 那个"Xorg 一起来就卡在 `mtk_dsi_host_transfer`"已经被
11-14 加的 DSI 超时重试 + `lane_ready` 重编程（补丁 0103 那一批）修掉了。

### 结果 2：真正的卡点是**旋转**（第二次 modeset）

`xrandr --output DSI-1 --rotate left`（→ 2160x1080）之后：

```
[  62.528] (II) modeset(0): Allocate new frame buffer 2160x1080 stride
[  61.xx ] mediatek-drm: [drm] polling dsi wait not busy timeout!   ← 之后每 2 s 一条
```

`DSI_INTSTA` 的 `DSI_BUSY`(bit31) 再也不清，所有 DCS 命令都堵在
`mtk_dsi_wait_for_idle()`，`xrandr` 挂死（我们那次 ssh 里的 `runuser` 直接被
`timeout` 杀）。引擎复位（`DSI_CON_CTRL` 的 RESET）清不掉它。**重启后一切正常**，
机器没有硬挂（面板停在最后一帧、背光 1023、ssh/WiFi 全程可用）。

为什么 Wayland 不受影响：Wayland 的旋转是 plane/transform 属性，KWin 不重发
面板 DCS；X11 的 `--rotate` 是一次完整的 CRTC 重新 modeset（新 fb + 面板重新初始化）。

### 预备的修复（内核树 `f4ade2a6e`，已编译，**未刷机验证**）

`mtk_dsi_wait_for_idle()` 原来超时后只 `mtk_dsi_enable() + reset_engine()`，
现在改成：超时 → 清 `DSI_START` → 引擎复位 → **DPHY 复位** → `lanes_ready=false`
→ 重新 `lane_ready()` → 只再等 200 ms，仍忙就返回 `-EBUSY`；
`mtk_dsi_host_send_cmd()` 检查返回值，命令直接失败而不是每 2 s 重试到永远。
预期效果二选一：X11 旋转能过，或者旋转失败但**不再挂死**（面板/桌面继续可用）。

### 现场状态（2026-11-18 12:1x）

A 已回到 Wayland：`is-system-running=running`、0 failed、KWin 在跑、背光 1023、
`~/.zprofile` 已从 `~/.zprofile.bak-x11test` 还原（无钩子残留）、`/etc/gemini/x11-test` 已删。
X11 相关的包装在机器上（`xorg-server`/`xterm`/`xwd`/字体 + `20-gemini.conf`），
下次要复测直接重新写钩子即可。

### 2026-11-18 下午：熄屏下线与"大核开关"的交互排查（用户提出）

问题：熄屏下线（`gemini-idle-park`）会不会跟 `gemini-config` 的「Cortex-A72 大核」开关
（`state.conf a72=1` = 用户关了 A72）打架？亮屏恢复时会不会把用户关掉的 A72 拉起来？

**结论：会，老版本有两个口子，已修（三处）。**

| 位置 | 老行为 | 现在的行为 |
| --- | --- | --- |
| `unpark()` 的兜底 | `STATE` 文件丢了就 `expand PARK_CPUS`=4-9 无条件上线 | **不回退**：没有记录就什么都不做（只收回自己下线过的核） |
| `unpark()` 的 a72 判断 | 无 | 读 `state.conf` 的 `a72=1`，cpu8/9 **一律不碰**，日志「cpu8 保持下线（用户关了 A72）」 |
| `park()` 的记录时机 | 先下线、最后写 `STATE` | **两阶段**：先写 `STATE` 再下线，中途被杀也能被 restore 收回 |

顺带修的同类问题：

* `gemini-cpufreq` 的 `wait_policies()` 以前死等 **3 个 policy**（A72 的 policy8）。
  用户关了大核时 policy8 永远不出现 → `gemini-cpufreq apply` 白等 120 s，期间每秒
  还 fork 两次（`policies | wc -l`）。现在期望值跟 `state.conf a72` 走（3 或 2），
  并且 `GEMINI_CPU_WAIT` 可以压短（`gemini-idle-park` 亮屏恢复时传 10 s）。
* `gemini-a72-online`：内核 preflight 对 PSCI CPU_ON 有**前置条件**
  （`CPU8 … with CPU4 prerequisite`、`CPU9 … with CPU8 prerequisite`）。
  熄屏下线期间用户打开大核时 cpu4-7 可能还下线着 → 直接写 cpu8 会 `EAGAIN`，
  大核"打不开"。现在先把 cpu4 拉起来、再带 3 次重试；失败会提示看
  `dmesg | grep a72-preflight`。

**实测（A 机，脚本逐项验证）**

| 场景 | 结果 |
| --- | --- |
| `a72=1` 时 park→restore | `online=0-3` → `0-7`，**8/9 保持下线** ✓ |
| `STATE` 被删后 restore | 什么都不做（不把 4-9 拉起来）✓ |
| 正常 park→restore（4-9） | `0-9` 回来；policy4/8 的 `scaling_max_freq` 直接就是 **1495000**（headroom 的 QoS 还在，不是 `apply` 给的 2587） |
| 下线状态下 `gemini-config nonint do_a72 0` | 先上 cpu4，再上 cpu8/9 → `online=0-4,8-9`（5-7 等亮屏恢复）✓ |

**为什么 `scaling_max_freq` 还能是 1495**：`battery-headroom` 在模块加载时
`cpufreq_cpu_get()` 拿了 policy 引用，cpu 下线**不会销毁** policy 对象，
所以 `freq_qos` 的 MAX 约束仍然挂在同一个 policy 上；重新上线时
`cpufreq_policy_online` 先把它拉到"未列出的初始频率 845 MHz"，随后 QoS 立刻压到
headroom 的值。`gemini-power-guard` 按 **policy 路径**（`policy8`）合并 base，
A72 上下线一次不会把它的上限搞混（源码注释里就是为这个写的）。

**其它不需要动的写入者**（逐一查过 `/sys/devices/system/cpu/*/online` 的写入点）：
`gemini-deep-suspend` 只上线自己下线过的那几个（`A72_OFF` 列表）；
`gemini-suspend`（s2idle）不热插拔；`gemini-config` 的 `do_a72` 就是用户意图本身；
`gemini-health`/`gemini-config` 里的 `online` 只是显示。

## 2026-11-18 下午：第 3 项 —— VDEC 500 MHz / 零拷贝，结论是"都不做，且加护栏"

### 3.1 500 MHz：PLL 能编程，但解码第一帧就把整机挂死（实测两次）

`mt6797-vdec` 本来就有 `clk_mhz` / `max_clk_mhz` 两个模块参数（不刷设备树就能试主频）。
A 机实测：

| 配置 | 时钟读回 | 结果 |
| --- | --- | --- |
| 设备树（442 MHz） | 442 MHz | 1080p H.264 300 帧 **77.2 / 81.3 / 83.6 / 78.5 / 81.9 fps**（五次，含冷/热） |
| `modprobe mt6797-vdec clk_mhz=500 max_clk_mhz=600` | **500 MHz**（日志 `vdec clock 499999064 Hz`），PLL 接受 | 解码刚开始 → **ssh 立刻 reset，整机挂死**，`journalctl -b-1 -k` 停在挂死前一行、`pstore` 只有上一次开机的 7 s 内容（**无 Oops/panic，纯总线挂死**），靠 mtk-wdt 31 s 复位 |

也就是说：**限制不在时钟树**（vdecpll 到 500/600 MHz 都能编程），而在 Vcore ——
厂商抬 VDEC 频率时同时用 **MMDVFS** 抬 Vcore，我们的内核树里**没有 MMDVFS**
（`grep -rn mmdvfs sources/linux-gemini/drivers` 零命中）。所以 442 MHz 就是这台机器的天花板。

**新增护栏**（`mt6797-vdec-core.c`）：`MVDEC_SAFE_MAX_MHZ 442`，`max_clk_mhz` 超过它只告警并夹回，
`clk_mhz` 也先夹到 `max_clk_mhz`。实测 `modprobe ... clk_mhz=500 max_clk_mhz=700`：

```
mt6797-vdec 16020000.video-decoder: max_clk_mhz=700 超过安全上限 442 MHz（500 MHz 解码会挂死，需要 MMDVFS 抬 Vcore），按 442 MHz 处理
mt6797-vdec 16020000.video-decoder: registered as /dev/video1, vdec clock 442000000 Hz
```
解码照常 78.5 / 81.9 fps。

### 3.2 零拷贝：这台 SoC 没有硬件去瓦片单元，v4l2-m2m 也不让流水

- 硬件：`drivers/media/platform/mediatek/` 里的 `mdp` 只支持 MT8173，`mdp3` 的 compatible 全是
  **MT8183/8188/8195**（`grep 6797` 零命中）。MT6797 没有 MDP/VPP 这类"读瓦片写线性"的块。
- 所以 MM21 → NV12 只能 CPU 去瓦片；`libva-v4l2_request` 的 0007 补丁已经把它放到**后台线程**
  （1080p 4.7 ms/帧，不占解码关键路径），`LIBVA_V4L2_REQUEST_MM21_EXPORT=1` 能零拷贝导出带瓦片的
  MM21，但下游（mpv/KWin/ffmpeg）没人认这个 modifier。
- 驱动侧也不可能"多帧在飞"：`mvdec_device_run()` 走标准 `v4l2_m2m`，框架在
  `mvdec_job_done()`（也就是硬件中断）之后才调度下一帧，**同一 context 只能 1 帧在飞**。
  想重叠就得改 m2m 框架或多 context 共享硬件 —— 对单条码流没有意义。
- 结论：**77-84 fps（1080p）就是这台机器的硬解上限**，实时播放（30-60 fps）绰绰有余，
  再往上只在 >60 fps 素材下才有意义。这一项按"不适用"结案。

### 3.3 顺手踩到的构建坑：单模块 `make <dir>/` 会把 Module.symvers 写残

`make -C sources/linux-gemini O=… ARCH=arm64 LLVM=1 drivers/media/platform/mediatek/mt6797-vdec/`
看起来"编了"（日志有 `LD [M] mt6797-vdec.o`），实际上 ① 编的是**内建**的 `.o`，`.ko` 时间戳没变；
② 它跑了一次 `MODPOST Module.symvers`，把 `out-gemini/kernel/Module.symvers` **整个覆盖**成
"只有这次涉及到的符号"（13037 行，但 `v4l2_m2m_init` 之类全没了），之后
`make … mt6797-vdec.ko` 会报 `symbol 'v4l2_m2m_init' undefined!`。

正确姿势：**要么直接给 `.ko` 目标**（`make … drivers/…/foo.ko`），要么先跑一次
`make … -j8 modules`（20 s，会重新 modpost 全树）把 `Module.symvers` 修回来，再编单模块。
判据：`grep -c v4l2_m2m_init out-gemini/kernel/Module.symvers` 应该是 1。

## 2026-11-18 下午：全部开关的"打架"审计（用户要求）

起因是熄屏下线会把用户关掉的 A72 拉起来（见上一节）。把 `gemini-config` 的每个开关
连同所有会写同一个旋钮的服务/定时器逐一过了一遍。

### 结论表（★ = 真会打架，已修）

| 开关（state.conf 键） | 还有谁会碰它 | 结论 |
| --- | --- | --- |
| ★ `bt`（蓝牙） | `gemini-bt-load.timer`（开机 +20 s）→ `gemini-bt ensure` → `load()` **无条件** modprobe + `systemctl start bluetooth` | 用户关了蓝牙 → **每次开机 20 s 后又被打开**。已让 `gemini-bt load/ensure` 先读 `state.conf bt=1` 直接跳过（日志「用户关掉了蓝牙…跳过加载」） |
| ★ `wifi`（射频） | `gemini-wifi-watch`（每 90 s）、`gemini-wifi-recover`（开盖/唤醒/看门狗）、`gemini-wifi-bestap`、`gemini-lid-power` 的 `wifi_wait_back` | 关掉 Wi-Fi 后：看门狗认为"没地址=故障"→ recover **把射频打开**；合盖循环还会空等 120 s 地址。已给四个脚本加 `wifi_disabled()` 闸门（watch/bestap 直接退出、recover 的 `nm_on()` 不再开射频、lid-power 不再等地址） |
| ★ `bat37`（电池档位） | `gemini-charge-guard` 过热时把终止电压 −100 mV 并把原值记在 `/run/gemini-charge-guard.forced`，降温后写回 | 过热期间换档位 → 降温时把**旧档位的电压**写回，档位被悄悄改回。已让 `gemini-battery-profile` 换档时删掉那份记录 |
| ★ （无开关）背光 | `gemini-idle-dim` 熄屏后按存值恢复 | 熄屏期间用户按亮度键调亮 → 有输入活动就跳回旧亮度。已改成"背光已经是亮的就尊重它，只作废状态" |
| `a72` | `gemini-idle-park`、`gemini-cpufreq apply`、`gemini-a72-online` | 上一节已修（三处） |
| `cpu`（full/eco） | `battery-headroom`（freq_qos）、`gemini-power-guard`（250 ms 重写）、`gemini-idle-park` 恢复时 `apply`、`gemini-boot-boost` 收尾 `apply` | 不冲突：三个压频层都从 `state.conf cpu=` 取 base；`get_cpu` 也特意读配置而不是 sysfs（2026-11-16 改过） |
| `gpu` | `gemini-gpu-freq.service`（开机）、`gemini-gpu-freq apply` | 不冲突（只有它写 devfreq min/max，`apply` 读 state.conf） |
| `vdec` | `gemini-vdec on/off`（写 `/etc/modprobe.d/50-gemini-vdec.conf` 黑名单 + unbind） | 不冲突：黑名单在，udev/apply 都不会自己加载 |
| `wifips`（省电） | `do_wifips` 同时写运行时和 NM 档案（`802-11-wireless.powersave`） | 不冲突：NM 重连后自己重放；驱动 `power_save_default` 只是开机初值 |
| `spk` / `ant`（外放覆盖 / 天线模式） | `gemini-audio auto`（插拔时有 `gemini-audio-jack` 重跑） | 不冲突：`auto` 每次都读 `/etc/gemini/spk-override`、`/etc/gemini/antenna-mode` |
| `als` / `accel`（传感器） | 只有 `gemini-config` 自己（i2c bind/unbind） | 不冲突 |
| `time` | `gemini-time-sync.timer`；关掉后没有任何别的调用者 | 不冲突 |
| `ssh` / `jobs` / `audioawake` | 无第二个写入者（`audioawake` 只是 WirePlumber 的一个 conf 文件） | 不冲突 |
| `powguard` | `gemini-power-guard.service`（Restart=always）；`do_powguard` 同时 enable/disable | 不冲突 |
| `lidkbd` / `lidsuspend` | `gemini-suspend-guard` 发现上次休眠异常退出时会**改回** `lidsuspend`（`lid-power.conf` + `state.conf`） | **有意为之**（否则会反复挂死/复位），保留 |
| `liddeep` | `gemini-deep-suspend`（只上线自己下线过的核） | 不冲突 |
| `gnss` | `gemini-gnss` 服务 enable/disable；托盘只能 start/stop（polkit 拦住 manage-unit-files） | 不冲突 |
| `touchpad`（Kali） | `gemini-touchpad.service` 的 `ExecCondition` 读 `/etc/gemini/touch-mode` | 不冲突 |

### 实测（A 机）

| 测试 | 结果 |
| --- | --- |
| `bt=1` 时 `gemini-bt load` / `ensure 2` | `bt: 用户关掉了蓝牙（state.conf bt=1），跳过加载` / `…不重试` |
| `wifi=1` + 射频手动关 + 跑 watch/recover | watch 直接返回、recover 之后 `nmcli radio wifi` **仍是 disabled** |
| 熄屏 `dimmed 500`、手动把背光设 100，再触发恢复 | 背光停在 **100**（不再跳回 500） |
| 有 `charge-guard.forced` 时换档位 `stock` | 记录文件被清掉 ✓ |

### 顺带说明为什么"其它开关"没这类问题

`gemini-config` 的每个 `do_<x>` 都会 `set_config_var` 落盘，开机 `apply_all` 再按
`state.conf` 逐项对账（`get_<x>` 对比真相再 `do_<x>`）。所以"用户意图"只有一个权威来源；
上面四条之所以出问题，都是**别的服务在开机/唤醒时绕过 state.conf 直接动旋钮**。
以后新增任何"自动动作"（定时器、唤醒钩子、看门狗）都必须先问一句：
*它动的这个东西，是不是某个开关管的？* 是就先读 `state.conf`。

## 2026-11-18 下午：第 4 项 —— 开机再挤时间（-1.11 s，附"剩下 3-4 s 在哪"）

起点（A 机本次实测）：`Startup finished in 1.864s (kernel) + 10.132s (userspace) = 11.996s`，
`multi-user.target @10.125s`，`Started KDE Plasma Workspace` ≈ 开机后 22.0 s。

### 改动：两个 oneshot 改成 Type=exec

| 单元 | 原类型 | 它在关键链上的代价 | 改后 |
| --- | --- | --- | --- |
| `gemini-config-apply.service` | `oneshot` + `RemainAfterExit` | 1.278 s（`multi-user` 的链尾） | `Type=exec`（job 在 execve 就结束，`apply_all` 后台继续） |
| `gemini-usb-gateway.service` | `oneshot` | 1.058 s（改完上一个后它成了链尾） | `Type=exec`（没有单元依赖它"完成"） |

实测（A 机，两次重启，同一份镜像）：

```
改前： multi-user @10.125s   kernel 1.864 + userspace 10.132 = 11.996s   plasma ≈ 22.0s
改后： multi-user @ 9.016s   kernel 1.657 + userspace  9.459 = 11.117s   plasma ≈ 21.1s
```

`multi-user` **-1.11 s**，`Started KDE Plasma Workspace` **-0.9 s**。改动同时进了 overlay
（`rootfs/overlay-linux-gemini/etc/systemd/system/`）。

### 为什么剩下的 3-4 s 不好拿（这次逐项量过）

新的关键链：`basic.target @7.25 → gemini-battery-profile @7.36+0.45 → NetworkManager +0.83
→ network.target @8.76 → sshd +0.19 → multi-user @9.02`。往下的硬骨头：

| 段 | 时间 | 为什么不砍 |
| --- | --- | --- |
| `dev-mmcblk0p29.device` + `systemd-udev-trigger` | 2.44 s + 1.77 s | eMMC 上 30 个分区要枚举 + blkid；砍掉 trigger 就丢 MODALIAS 自动加载，无人值守时刷坏只能长按 11 s 救，**以前评估过、明确不做** |
| `systemd-remount-fs` + `systemd-tmpfiles-setup` | 0.49 + 0.52 s | 根文件系统 remount 与 tmpfiles 是 sysinit 的基本盘 |
| `NetworkManager` | 0.83 s | `Type=dbus`，要等它 notify ready；`network.target` 就是它 |
| `gemini-battery-profile` | 0.45 s | 实测脚本本体只有 68 ms（apply）+ 75 ms（show），剩下是单元启动开销；它在 NM 之前，砍不动多少 |
| `gemini-cpufreq.service` | 5.6 s（blame 第一） | 它等 policy8（A72）出现，但由 `gemini-cpufreq.timer` 启动、**不在** multi-user 的依赖里，不拖任何东西 |
| 会话段（multi-user → plasma） | 12 s | KWin 的 DRM 初始化 3.2 s + plasmashell 的 QML 5.5 s + 面板 8-12 s，§16b 已经拆过，靠 CPU 提频（`gemini-boot-boost`）只能省 4 s 里的 1/3 |

结论：这一轮拿到的是"整条 systemd 事务"的 1.1 s；再往下要么动 udev（不划算），
要么动 KWin/plasmashell 的加载（图形栈，收益/风险都不好看）。用户最初的目标 4-5 s
在 systemd 这一侧拿不到，除非接受 udev-trigger 的风险。

## 2026-11-18 下午：第 5 项 —— FM 九个频点（64 MHz 公共 SPI 时钟）

现象（2026-11-08 起就记在案）：90.9 / 91.0 / 91.1 / 91.2 / 103.8 / 103.9 / 104.0 /
104.1 / 104.2 MHz 这九个频点 `fm` 报 `VIDIOC_S_FREQUENCY: Invalid argument`，
`fmscan` 扫到就中断 —— 因为驱动里 `fm_spi_hopping()` 命中就直接 `-EINVAL`。

### 根因与实现

这九个频点在 26 MHz 公共 SPI 时钟下收不到；厂商在**调台中途**把 FM PLL 变成 64 MHz，
再把公共 SPI 时钟切过去。源码就在本仓库的厂商 FM 库里
（`sources/vendor-connsys-mt6797/fmradio/mt6631/pub/mt6631_fm_lib.c:1083-1116`）：

| 步 | 寄存器 | 动作 |
| --- | --- | --- |
| 1 | `0x81021138` | D7 = 1，不让 TOP2/64M 睡 |
| 2 | `0x80026000` | D28 = 1，锁 64M PLL |
| 3 | `0x8002110C` | 轮询 D27（PLL_RDY），10 µs 一次、最多 100 次 |
| 4 | `0x81026004` | D0 = 1，公共 SPI 时钟 = 64 MHz |

写进 `radio-mt6797.c` 的新函数 `mt6797_fm_spi_hop()`，插在 `mt6797_fm_tune()` 写完
`CHANNEL_SET`/channel 参数之后、`0x60 = 7` 之前（与厂商同位置）。两个要点：

- **不用手工还原**：每次调台开头的 `mt6797_fm_ramp_down()`（厂商同款，我们早就有了）
  第一步就是 `0x81026004` D0=0（回 26 MHz）、`0x80026000` D28=0（解锁）、
  `0x81021138` D7=0（允许睡），所以更快的时钟不会漏到下一个频点。
- 失败只告警不失败：厂商也是这样（`flag_spi_hopping == false` 就继续用 26 MHz）。

同时删掉 `s_frequency`、`s_hw_freq_seek` 里两处针对这九个频点的拒绝，以及
`gemini-radio.py` 里的 `BLOCKED` 集合（现在是空集，一键扫描不再跳点、手工输入不再提示）。

### 实测（A 机，`radio-mt6797.ko` 热替换，不需要刷机）

```
91.4 / 100.8 MHz（对照，26 MHz SPI）：rc=0，信号 13107 / 20752
90.9  16383   91.0  14199   91.1  12014   91.2  10922
103.8 22937   103.9 22937   104.0 19660   104.1 18568   104.2 16383
内核日志：64M PLL ready after 1 poll(s), switching the SPI clock
          tune: TDD/FDD mode, parameter …, done 1: 0
回到 91.4：不再出现 "64M PLL ready"（说明 64M 已经放掉）
```

九个频点的信号读数与普通频点同一量级，不再有 `done 1` 之外的状态。
桥也验过：`gemini-fm-audio on 90.9` / `on 104.0` 都能起来、`hw:0,4` 采集
`state: RUNNING`、PipeWire 里出现 `Lavf63.1.102` 流。

### 顺手修掉一个真 bug：root 起桥没有声音

测 104.0 时发现 `gemini-fm-audio status` 说"运行中（软件回环）"但
`回环进程：arecord 在 / ffmpeg 不在`，泵日志里是
`XDG_RUNTIME_DIR (/run/user/0) is not owned by us (uid 1001)` +
`[PulseAudio outdev] Cannot connect context: Access denied`。

根因在 `start_pipe()`：`uid = getuid()`，从 ssh/systemd（root）起的桥于是把
`/run/user/0` 和 `/run/user/0/bus` 通过 `env` 传给 `runuser -u gemini --` 之后的进程，
PipeWire 直接拒绝 → ffmpeg 退出，只剩 arecord，**用户听到的是没声音**。
桌面里点托盘图标（以 gemini 身份跑）不会踩到，所以一直没被发现。

修法：root 时用会话用户的 uid（`getpwnam(session_user())->pw_uid`）。
实测后 `pgrep` 里 `runuser … XDG_RUNTIME_DIR=/run/user/1001`，
`wpctl status` 出现 `Lavf63.1.102`，泵日志 0 条 error。

### 提交

- 内核树 `8cecd13ac`：`media: radio-mt6797: tune the nine channels that need the 64 MHz SPI clock`
- 主仓库：`gemini-radio.py`（BLOCKED 集清空）、`tools/fm/gemini-fm-audio.c`（uid）、
  `docs/FM-CN.md`、`docs/OPTIMIZE-TODO-CN.md`（P2 行 + 第 12 条标已解决）、`README.md`

### 第 5 项之后：完整镜像重建 + yay/pi 的手工补救

`make rootfs-kde`（全量）实测 **51m10s**，`out-gemini/gemini-rootfs-kde.img` 6.0 GiB
（内核 `7.3.4-gemini-g8cecd13acaf1`，boot 12:53 / rootfs 13:44）。

构建本身成功，但 **yay + pi 又没装进去**（`manifest-check-rootfs` 报 5 处不一致）：
宿主到 `aur.archlinux.org` 是 `TLS connect error … unexpected eof`（fake-ip 代理老问题），
`build.sh` 的 stage 8 只 `warn` 不失败，于是镜像少了 yay/pi。手工补救（不用重跑全量）：

1. 宿主下载 yay 的 **GitHub release**（GitHub 通，AUR 不通）：
   `curl -fL -o yay_13.1.0_aarch64.tar.gz …/v13.1.0/yay_13.1.0_aarch64.tar.gz`
   （sha256 `be9bde82…`，与 AUR `yay-bin` 的 PKGBUILD 一致），再自己写一份 PKGBUILD
   （`source=` 用同一个 URL，`package()` 里 `install -Dm755 "yay_${pkgver}_${CARCH}/yay"`）。
2. 在 arm64 容器里 chroot 进 `out-gemini/rootfs`：`su gemini -c "makepkg -f --nondeps"`
   → `pacman -U`（这样 pacman 数据库里有 `yay-bin 13.1.0-1`）→
   `npm install -g @earendil-works/pi-coding-agent`（容器里 registry 是通的，装出 pi 1.5.2）。
3. 补 `~/.pi/agent/{settings,models,models-store}.json` 与
   `~/.config/environment.d/50-pi.conf`（内容来自宿主 `~/.pi/agent/.secrets/pi/`，
   0600；stage 8 失败时这几步也会被一起跳过）。
4. `sudo tools/fix-rootfs-ownership.sh out-gemini/rootfs`（先删掉残留的
   `var/cache/pacman/pkg/download-*`，属主是 alpm 会让校验失败）→ `make rootfs-repack`
   （1 分钟，镜像 + tar.zst 都重出，体检通过）→ `cp` 成 `gemini-rootfs-kde.img`，
   并把 `gemini-rootfs.tar.zst` 拷回 `cache/rootfs-base-kde.tar.zst` 重算 `.meta`
   （否则下次 `REUSE=1` 又回到没有 yay 的旧基线）。
5. `make manifest-check-rootfs` → **一致 ✓**。

**新踩到的坑（记牢）**：在容器里 chroot 之前，必须**先** `mount --bind $R $R`
（pacman 要它才能确定根挂载点），**再**挂 `/proc`、`/sys`、`/dev`；顺序反过来的话
自 bind 会把这些子挂载盖掉，chroot 里的 `/dev/null` 变回普通空文件，表现是
`makepkg: /dev/null: Permission denied` 和 `Failed to create the directory $BUILDDIR`。
另外 `SRCDEST` 目录也要 `chown gemini`，否则 makepkg 直接拒绝。

## 2026-11-18 晚：构建提速 + 压缩包改成"只在明确要求时打"

用户的两条要求：**优化构建速度**；**刷机压缩包不要每次都打**（压缩慢、也暂时没用）。

### 1) 压缩包：默认一律不打

`make rootfs-kde` / `rootfs-<flavour>` 从来不会产出 zip（zip 只在
`make arch-x25-spflash[-nextkde]` / `make spflash` 里，脚本 `scripts/78/79`）。
这次把这一点写进 `make help`、README，并在 `scripts/72-pack-rootfs.sh` 里顺手
**默认不再生成 1.5 GB 的 `gemini-rootfs.tar.zst`** —— 它只有两个用途：
刷机 zip（现在不打）和"增量构建的起点缓存"。新规则：

| 情况 | tar.zst |
| --- | --- |
| 全量构建（`FULL=1`，会刷新增量缓存） | 生成 |
| `MAKE_TARBALL=1` | 生成 |
| 增量构建（默认） | **跳过**（省 34 s + 1.5 GB 写盘） |

### 2) 默认增量构建（`FULL=1` 强制全量）

以前每次 `make rootfs-kde` 都是全量：`pacman -Syu` + 装 851 个包（qemu 里 24 分钟）。
现在 `scripts/60-rootfs.sh` 会先算"构建输入哈希"（kver + desktop + `desktops/*.sh`
+ `build.sh` + `lib.sh` 内容，与 `build.sh:build_inputs_hash()` 完全一致），
和 `out-gemini/cache/rootfs-base-<flavour>.meta` 对上就**自动走增量**
（`REUSE=1`），对不上（改了包列表/桌面脚本/构建脚本/内核版本）就自动全量。
`FULL=1` 或 `REUSE=0` 强制全量；`ROOTFS_REUSE_FORCE=1` 是"只改了注释"时的强制复用。

增量构建不会 `pacman -Syu`（这是它的本质），日志里会明确写出来，
提示"要最新软件包就 FULL=1"。

### 3) yay 的包搬到宿主预制（AUR 不通也能装）

以前 stage 8 在容器里 `git clone aur.archlinux.org/yay-bin` + `makepkg`：
本机代理经常把 AUR 掐断（`TLS connect error: unexpected eof`），于是**镜像悄悄少装
yay+pi**，只能在构建后用容器补（2026-11-18 下午就补了一次）。现在：

- `tools/build-yay-pkg.sh`：宿主上从 GitHub release 下 yay 的预编译二进制
  （sha256 必须等于 AUR `yay-bin` 的 PKGBUILD），再用 bsdtar + zstd 打成
  `out-gemini/cache/pkgs/yay-bin-<ver>-1-aarch64.pkg.tar.zst`（**0.5 s**，
  不需要 makepkg、不需要 arm64、不需要 qemu）。`.PKGINFO`/`.MTREE` 都写全，
  所以 `pacman -Qkk yay-bin` 干净（实测 `3 total files, 0 altered files`）。
- `build.sh` stage 8 见到这个包就 `pacman -U`（几秒）；没有才退回老的
  clone+makepkg，失败仍然只告警。

### 4) pi 由宿主 npm 装（qemu 里 200 s → 宿主 20 s）

`npm install -g` 在 arm64/qemu 里要 200 s 以上，因为跑的是模拟的 node。
pi 的预编译原生模块随包发（`linux-arm64` 那份在 `pi-tui/native/linux/prebuilds/` 里），
所以 **x86 宿主装出来的树在设备上能用**。现在 `60-rootfs.sh` 在容器结束后
用宿主 npm 装到 `$ROOTFS_DIR/usr`（`--no-audit --no-fund --cache out-gemini/cache/npm`），
实测 **20.7 s**；容器里的 stage 8 收到 `HOST_INSTALL_PI=1` 就跳过 npm。
装出来的结构与原来完全一样（`usr/bin/pi` → `../lib/node_modules/.../cli.js`）。

### 5) 两处"在 qemu 里干重复活"的清理

- **setid 校验**：stage 10 以前在容器里把 851 个 `mtree` 解压两遍、逐文件 `stat`
  再比一遍（qemu 下要一两分钟），而打包侧 `tools/fix-rootfs-ownership.sh` 会在**原生**
  x86 容器里做同样的事、`tools/check-image-ownership.sh` 还会验镜像里的 inode。
  容器侧只留"套一遍 mode"的保底（几秒），校验交给打包侧。
- **trim_junk**（locale/man/info/doc/Oxygen 图标/AppStream，约 780 MiB、几十万个文件）：
  从容器搬到 `scripts/72-pack-rootfs.sh`，原生几秒；`ROOTFS_PACK=container`
  的回退路径仍然在容器里做（保留函数）。

### 6) 顺手抓到并修掉的两个真 bug

- **powerlevel10k 的 clone 在 qemu 里要 ~20 分钟**：全量构建的 shell extras 阶段实测
  **1242 s**（上一次 663 s），几乎全是 `git clone https://github.com/romkatv/powerlevel10k`
  —— qemu 里 git 慢得离谱。现在 `60-rootfs.sh` 在**宿主**克隆一次（钉提交
  `d05a1b0`，`out-gemini/cache/p10k`，4.3 MB，2.9 s）并只读挂进容器，chroot 里只做
  文件拷贝（41 s）。
- **`PACK_ON_HOST=1` 时容器在"把树交还宿主用户"的 chown 之前就 `exit 0`**：于是树留在
  root 名下，宿主侧后续步骤（这次新加的宿主 npm 装 pi）直接
  `EACCES: mkdir .../node_modules/@earendil-works`。已把 chown（+setid 补回）段移到
  `exit 0` 之前；真正的 root:root 与 setid 仍由打包时的
  `tools/fix-rootfs-ownership.sh` 统一校正。

### 实测（A 机，2026-11-18 一天内连续几次全量/增量）

| 场景 | 今早 | 现在 | 省 |
| --- | --- | --- | --- |
| 全量 `make rootfs-kde` | 51m10s | **30m08s** | **-21 min（-41%）** |
| 增量（默认，基线一致时） | ~12 min（手动 `REUSE=1` 8m22s） | **5m59s** | -6 min |
| 只重打镜像 `make rootfs-repack` | 1m24s | 1m26s | —（现在顺带做 trim） |

全量构建的阶段耗时对比（qemu 容器内）：

| 阶段 | 之前 | 现在 |
| --- | --- | --- |
| pacman 装 851 个包 | 1452 s | 1257 s（**qemu 的物理下限**，已无优化空间） |
| TouchpadEmulator + FM/C 工具（chroot 编译） | 128 s | 101 s |
| yay-bin + pi | 239 s | **24 s**（yay 用宿主预制包；pi 挪到宿主 npm） |
| shell extras（zsh/p10k/字体） | 663–1242 s | **41 s**（宿主克隆 p10k） |
| 清理 setid / 伪文件系统 | 315 s | **139 s**（去掉重复 mtree 校验；trim 挪到打包侧） |
| 容器合计 | 2905 s | **1661 s** |
| 宿主 npm 装 pi | （在容器里，~200 s） | **6 s** |
| 原生打包（trim + mke2fs + tar） | 162 s | **140 s** |

判据：`make manifest-check` / `make manifest-check-rootfs` 都是一致 ✓
（yay-bin 13.1.0-1 在 pacman 数据库里、pi 1.5.2 在 `/usr/lib/node_modules/`、
p10k 主题与 `.p10k.zsh` 都在），镜像 `gemini-rootfs-kde.img` 6.0 GiB。

**还能再快的只剩两件事**（都写在这里免得以后重复评估）：
① pacman 在 qemu 里装 851 个包 ~21 分钟 —— 要么宿主机原生 `pacman --root`，
   要么接受；② TouchpadEmulator/FM/C 工具在 chroot 里编译 ~100 s，可以改用宿主
clang + rootfs sysroot 交叉编译（NextKDE 已经是这么做的），预计省 80 s。

## 2026-11-18 晚（二）：装包搬回 x86 原生 + 镜像裁剪 645 MB

用户指令：把"构建提速 A 方案"做掉，并分析 KDE 镜像里有没有用不到的包（例如
NVIDIA / Intel 显卡驱动之类）顺手排掉。

### 1) 先说结论：那些驱动本来就不在镜像里

把 834 个包的 `%SIZE%` 全列出来按名字筛 `nvidia/intel/amd/radeon/vulkan/xf86-/ucode/
firmware` —— **一个都没有**。原因很早就成立：`build.sh` stage 2 开头就
`pacman -Rdd linux-aarch64` + 删掉所有 `linux-firmware*`，而 ALARM 的
`mesa` 是单包（panfrost 在里头，不需要单独驱动），所以镜像里从来没装过
NVIDIA/Intel/AMD 的固件或 `xf86-video-*`。真正的大头是别的东西（见 3）。

### 2) A 方案：解包/pacman 搬到 x86 原生容器（PACMAN_NATIVE=1，默认开）

起因是量出来的一个数：同一个 82 MB 包（解出 275 MB）用 `bsdtar` 解包，
**原生 6.7 s / arm64-qemu 39.1 s（5.8 倍）**；整棵树 4.8 GB 折算下来，光解包在
qemu 里就要 ~11 分钟，占"装 851 个包"那一步（1257-1452 s）的一半以上。

做法（两段式）：

```
make rootfs-kde
  ├─ [x86_64 容器] scripts/rootfs/build.sh（PACMAN_NATIVE=1）
  │     解 ALARM tarball + pacman --root <镜像> --arch aarch64 -Syu/装包
  │     装包脚本/hook 里的 aarch64 二进制靠内核 binfmt（qemu-aarch64-static，
  │     flags F）+ 镜像里临时放一份解释器 → 行为与 arm64 容器一致，只是不做 JIT
  └─ [arm64 容器] scripts/rootfs/build.sh（SKIP_BOOTSTRAP=1）
        overlay / 内核模块 / 内核头 / 系统配置 / 桌面配置 / 编译 C 工具 /
        yay+pi / shell extras / 清理 / 打包
```

`PACMAN_NATIVE=0` 可退回"全部在 arm64 容器里"的老路，脚本在原生阶段失败时也会
**自动退回**（日志 `[!] x86 原生装包失败，退回全部在 arm64 容器里构建`）。

连贯性细节（都是踩出来的）：

- **伪文件系统是 per-container 的**：原生容器退出后它挂的 `/proc`、`/dev` 就没了，
  而 `SKIP_BOOTSTRAP=1` 又会跳过 stage 1 → arm64 容器里 chroot 跑 pacman 时报
  `could not open file: /etc/mtab` / `could not determine filesystem mount points`
  （症状很隐蔽：TouchpadEmulator、fm、yay、pi 全都"静默没装进镜像"）。
  修法：把挂载抽成 `mount_root_fs()`，两个容器都调。
- **宿主 `/usr/bin/qemu-aarch64-static` 在这台机器上是个空目录**（multiarch 注册
  用的 `flags F` 已经把二进制读进内核了），要真的解释器得从
  `multiarch/qemu-user-static` 镜像里 `cat` 出来缓存到
  `out-gemini/cache/qemu-aarch64-static`，再只读挂进容器。
- 判断解释器在不在用 `-s` 而不是 `-x`（缓存出来那份是 644）。

### 3) 镜像裁剪：实测 -645 MB（磁盘/镜像），包数 834 → 811

先看数据（`%SIZE%` 排序 + 反向依赖闭包），挑出"没人真用"的顶层包：

| 去掉的东西 | 体积 | 理由 / 验证 |
| --- | --- | --- |
| drkonqi + gdb + gdb-common + guile + gc + source-highlight + python-{pygdbmi,sentry_sdk,urllib3,psutil,certifi} | ~117 MB | KDE 崩溃对话框栈回溯。我们早就 mask 了 `drkonqi-coredump-pickup`，看崩溃用 `coredumpctl` |
| discover + archlinux-appstream-data + qt6-webview + flatpak + flatpak-kcm | ~63 MB | 图形包管理器/Flatpak 在这台上只会白跑 generator（`appstream` 本身保留，plasma-workspace 依赖它） |
| oxygen + oxygen-cursors + oxygen-icons + oxygen-sounds | ~161 MB | Oxygen 是"另一个可选主题"，默认外观是 Breeze |
| plasma-vault + gocryptfs | ~11 MB | KDE 加密盘，没人用 |
| plasma-meta | ~0 | 元包，删掉才能让上面那些依赖不再被 `-Syu` 装回来 |
| **qt6-webengine** | **273 MB** | 实测整机只有 `fcitx5` 的 `libpinyindictmanager.so`（词库管理 GUI）链接它；`libpinyin.so` 不依赖 → 删掉只丢一个配置对话框 |
| ttf-meslo-nerd 只留 `MesloLGS NF` 4 个 face | ~150 MB | 包里 72 个 face（202 MB），p10k 只认 MesloLGS；写了 `NoExtract` 防升级装回 |

合计：`/usr` **4828 → 3897 MB**，`gemini-rootfs.tar.zst` 1.4 → 1.2 GB。

两处工程处理：

- `pac_trim()`（lib.sh）：`-Rdd`（这些包被 meta/可选组件依赖，正常 `-R` 会拒），
  名字没装就跳过，所以列表可以跨 flavour 共用；裁剪后跑一次 `pacman -Dk` 依赖体检，
  缺依赖只告警但必须为 0。
- `qt6-webengine` 被 `fcitx5-chinese-addons`/`signon-ui`（未带版本约束）依赖，
  直接删会让 `-Dk` 报缺、而且设备上升级 fcitx5 时 pacman 会把它**装回来**。
  新增 `tools/build-stub-pkg.sh`：造一个只有 `.PKGINFO` + `provides = qt6-webengine`
  的空包（`qt6-webengine-stub`，Host 上 0.1 s 打完，随 `/pkgcache` 挂进容器，
  裁剪后 `pacman -U`）。装完 `pacman -Dk` = 数据库正常。

真机验证（A，只刷 linux 分区，172 s）：

- `pacman -Qq | wc -l` = **811**，`pacman -Qq oxygen-cursors discover drkonqi gdb guile flatpak gocryptfs qt6-webengine` 全空、只剩 `qt6-webengine-stub`；
- `pacman -Dk` = 数据库正常；`is-system-running` = running，0 failed；
- `usr` = 3897 MB，`/usr/share/fonts` 385 → 193 MB（Meslo 只剩 4 个 face）；
- **中文输入仍然正常**：uinput 注入 `ctrl+space` → `n i h a o space enter`，
  `/tmp/im3.txt` 里是 `344 275 240 345 245 275` = 你好。fcitx5 由 KWin 拉起（父进程
  `kwin_wayland`）、`libpinyin.so` 无缺失依赖、日志无 error。

### 4) 实测

| 场景 | 之前 | 现在 |
| --- | --- | --- |
| 全量 `make rootfs-kde` | 30m08s（今早 51m10s） | **24m03s**（含裁剪与打包） |
| 其中装包阶段 | 1257-1452 s | **742 s**（原生解包 + binfmt 跑脚本） |
| 镜像 `/usr` | 4828 MB | **3897 MB** |
| 包数 | 834 | **811** |

剩余大头（下次别再重复量）：原生装包里 **下载** 仍占相当一部分（镜像每天在动，
缓存命中不了就要重下）；arm64 那段的 `TouchpadEmulator` 125 s 可以改宿主 clang
交叉编译（NextKDE/libva 已同款，预计省 110 s）；清理阶段 139 s 的 `chown -R`/setid
可以交给打包容器（`tools/fix-rootfs-ownership.sh` 本来就在那儿做同样的事）。

### 用户决定（2026-11-18 23:0x）：上面那 6 项**全部保留**，裁剪撤回

裁剪做完刷进 A 机验证过（811 包、`pacman -Dk` 正常、中文输入正常），但用户要求
"这 6 项都要保留，不要删除掉"，于是全部回滚：

- `scripts/rootfs/desktops/kde.sh` 的 `desktop_trim_packages()` 改成**空函数**
  （钩子 `hook desktop_trim_packages` 与裁剪后的 `pacman -Dk` 依赖体检都留着，
  将来要临时裁包把列表填回去即可）；`pac_trim()`、`pac_install_stub()`、
  `tools/build-stub-pkg.sh` 也留着备用（占位包这条路是通用的）。
- `scripts/rootfs/build.sh` stage 3：**ttf-meslo-nerd 不再裁剪**（72 个 face 全留），
  对应的 Meslo `NoExtract` 段一并删掉；noto-cjk 的裁剪（Sans Regular/Bold）保留。
- `trim_junk()`（`scripts/rootfs/build.sh` 与 `scripts/72-pack-rootfs.sh` 各一份）：
  **不再删 `/usr/share/icons/oxygen`、`Oxygen_*`、`/usr/share/swcatalog`** ——
  否则包还在、文件却被删了，`pacman -Qkk` 会报缺、选 Oxygen 主题没图标、
  Discover 没有软件清单。locales（除 zh/en）/man/info/doc 的清理保留。

重建后两台都刷入同一份全量镜像（boot + linux 一次会话）：
**834 个包**、`/usr` 4828 MB（打包侧裁掉 locale/man/doc 后设备上 4526 MB）、
Meslo 72 个 face、`qt6-webengine`/`oxygen-cursors`/`discover` 都在、`pacman -Dk` 正常、
`is-system-running=running`、0 failed。

## 2026-11-18 深夜：第 4 项 X11 / 第 6 项 BLE 配对 / 第 7 项 MUSB 全速经 hub

用户点名做这三项。结论先摆：#4 **查清了**（X11 会话能起、旋转必挂，且根本不需要它 ——
X11 程序走 Xwayland 已实测可用）；#6 **只到"能连、不能配"**，根因指向固件 LE 能力残缺；
#7 **卡在硬件**（右侧口什么都没插），代码侧定位到了可疑点并留下诊断脚本。

### 4) X11 会话：能起，但旋转必挂 DSI，而且已经不需要它

做法（A 机，全部可远程完成）：装 `xorg-server xorg-xinit xorg-xrandr xorg-xauth
xf86-input-libinput`，写 `/etc/X11/xorg.conf.d/20-gemini.conf`
（`Driver "modesetting"` + `kmsdev /dev/dri/card0` + `AutoAddGPU false`），
在 `~/.zprofile` 顶部放一段带截止时间的钩子（`/etc/gemini/x11-test` 存 epoch，
过期自动删除，`startx /bin/sleep 3600 -- :0 vt1 -ac`），然后重启。

- **不带旋转完全正常**：`Xorg :0 vt1` 起来、`xrandr` 立刻答
  `DSI-1 connected primary 1080x2160+0+0 57.10*`、libinput 把
  keyboard-matrix / keyd / TouchpadEmulator 全绑上了。
- **`xrandr --output DSI-1 --rotate left` 必然挂**：日志停在
  `modeset(0): Allocate new frame buffer 2160x1080`，Xorg 主线程卡在
  `mtk_dsi_host_transfer+0x138`（`/proc/<pid>/task/*/wchan` 实测），内核每 2 s 刷一条
  `polling dsi wait not busy timeout (INTSTA=0x80000790, START=0x00000001)`，计数一路涨到 45+。
- **为什么旋转会重编程 DSI**：`mtk_ovl_supported_rotations()` 只有
  `ROTATE_0 | ROTATE_180 | REFLECT_X | REFLECT_Y` —— **MT6797 的 OVL 不能转 90°**，
  所以 Xorg 只能让 CRTC 换一个 2160x1080 的旋转 mode（模式变了 → DSI 重新初始化）。
  Wayland 那边不碰这个坑，因为 KWin 是**在 GPU 里转好再交给 plane**（plane 永远 ROTATE_0）。
- **DSI 重新初始化又是这块板的老弱点**：2026-11-14 合盖黑屏（0103）修过一版
  “超时后重新拉 PHY 再发一次”，今天这次实测：`wait_for_idle` 超时后的
  复位（`writel(0, DSI_START)` + enable/reset_engine/reset_dphy + 重跑 lane_ready）
  **清不掉 INTSTA 的 BUSY**，之后每条 DCS 都超时 → 只有重开机能救。
- **所以 X11 全屏会话这条路到此为止**：面板是竖屏、必须转 90°，而转 90° 就得重编程
  DSI、就必挂；不转则整屏是竖的没法用。
- **X11 程序并不需要它**：`xorg-xwayland 24.1.15` 本来就在镜像里，Plasma 会话里
  `DISPLAY=:0` 是 KWin 的 Xwayland（rootless，`-wm` 让 KWin 当窗口管理器）。
  实测装 `xorg-xeyes` → `runuser -u gemini -- env DISPLAY=:0 XAUTHORITY=…
  xeyes` → Xwayland 按需拉起，`xwininfo -root -children` 看到
  `0x80000a "xeyes": ("xeyes" "XEyes") 200x150+100+128` ✓。
- 清理：`.zprofile.bak-x11test` 还原、`/etc/gemini/x11-test` 删除、`getty@tty1` 正常，
  两台都回到 Plasma Wayland。xorg-server 等包只装在 A 的设备上（下次刷镜像就没了）。

### 6) BLE：扫描可用、链路能建立，**配对接不上**（固件侧残缺）

环境：A `62:D4:E5:09:66:ED`、B `63:F0:16:96:81:74`（`version 8 manufacturer 70`，
LMP subver 0x0307），两边都报 `supported settings: … le advertising secure-conn`。

实测（A 为 central，B 用 `btmgmt le on` + `btmgmt advertising on` 当外设）：

1. **扫描 ✅**：A `scan le` 找到 B，另外还找到屋里两个真 BLE 设备
   （`lemesh.light.wy0d02` 14:D8:81:0C:E5:7E、`ydy.light.wy0a01` 04:AE:47:AB:37:8B）。
2. **LE 链路 ✅**（btmon 全程抓包）：`LE Create Connection` → `LE Connection Complete
   Status: Success`（Handle 512，Role Central，interval 40 ms）→ `ATT: Exchange MTU
   Request (517)` → `LE Read Remote Used Features` 成功（对端报 LE Encryption / DLE /
   LL Privacy / Ext Scan Filter Policies）。
3. **配对 ❌**：内核直接报
   `Bluetooth: hci0: unexpected SMP command 0x0b from 63:f0:16:96:81:74`
   （0x0b = SMP Pairing Public Key，即 LE Secure Connections 的公钥），随后链路被拆，
   `bluetoothctl info` 始终 `LE.Paired: no / LE.Connected: no`。
   关掉 SC（`btmgmt sc off`，两边都关）再配也起不来（连 SMP 交互都没有）。
4. **外设角色在固件里就是残的**（B 侧实测，这条最关键）：
   `Opcode 0x2006 (LE Set Advertising Parameters) failed: -22`、
   `Opcode 0x200c (LE Set Scan Enable) tx timeout` / `-110`，
   于是 BlueZ 连 advertising 实例都注册不上（`btmgmt advinfo`：`Instances list with 0 items`），
   只能靠 `btmgmt advertising on` 用控制器默认广播。
5. **代码里的根因线索**：`drivers/bluetooth/hci_mt6797.c` 打了
   `HCI_QUIRK_BROKEN_LE_FEATURES`（注释：固件把 LE Read Max Data Length 当未知命令、
   拒绝 LE event mask >bit4），而这条 quirk 在 `net/bluetooth/hci_sync.c:~4604`
   里是**直接 return 0 —— 根本不发 LE Set Event Mask**，于是 LE 事件掩码就是固件默认值；
   同时 `hci_event.c:~1242` 把 `le_features` 清成只剩 `HCI_LE_ENCRYPTION`。
   SC 的公钥/DHKey 完成事件如果不在固件默认掩码里，SMP 的状态机就永远等不到，
   “unexpected public key” 正是这种错位。

下一步（都需要再动内核，未做）：① 用真 BLE 键鼠（HOGP）复测，确认是协议层还是设备层；
② 重编 `bluetooth.ko` 试显式发一份更大掩码的 `LE Set Event Mask`，看固件到底接受哪些位；
③ 外设角色要先解决固件 `LE Set Advertising Parameters` 的 -22。

### 7) MUSB 全速经 hub：卡在硬件，代码侧已锁定三个可疑点

- **硬件不在**：A 的右侧口 `lsusb -t` 只有 `musb-hdrc/1p, 480M` 根 hub，
  没有任何下游设备（hub、全速设备都没有插），所以没法复现，只能做代码分析。
- 代码事实（`sources/linux-gemini/drivers/usb/musb/`）：
  - `musb_host.c:2716/2718`：`hcd->self.uses_pio_for_control = 1`、`hcd->has_tt = 1`。
    **控制传输全走 PIO**，而 PIO + split 是这类问题的经典弱区。
  - hub 地址/端口寄存器**是**会写的（`musb_host.c:553-556` 的 RX 侧、
    `772-775` 的 TX 侧，只在 `musb->is_multipoint` 时）——之前“‘驱动从不写 hub 地址’
    的怀疑不成立。
  - 但 TX 那一段里留着一句仓库自带的
    `/* FIXME if !epnum, do the same for RX ... */`：**ep0 的 RX hub 寄存器可能不新鲜**，
    而“地址 0 的 GET_DESCRIPTOR”正好是控制-IN。
- 三个候选实验（按代价排序，都改 `musb_hdrc`，**内置 = 要刷 boot.img**）：
  1. `uses_pio_for_control = 0`（让控制传输走 DMA），一行改动；
  2. 在 TX 路径里对 `epnum == 0` 也补写 `rxfunaddr/rxhubaddr/rxhubport`（消掉那句 FIXME）；
  3. 用 usbmon 看该 URB 到底有没有上总线（有 `S` 列=1 才是真发了 split）。
- 留了诊断脚本 `tools/device/usb-hub-diag.sh`（设备上 root 跑）：
  `usb-hub-diag.sh` 静态收集（USB 树、musb 参数、每个设备的 speed/tt、历史 -71 记录），
  `usb-hub-diag.sh watch 30` 监听 30 s（采 usbmon 1u，统计 split 行、打印地址 0 的 URB
  与本轮内核增量），硬件插上后一条命令就能定性“控制器没发出去”还是“真·split 失败”。
- 顺带记录一次事故与恢复：为了中止一个 `btmgmt`/nmcli 误判的“WiFi 不通”，
  我对 B 执行了 `nmcli con up`，把 `wlan0` 打进了已知的 CONSYS fence
  （`journalctl -k | grep -c fence` = 12，`wlan0` 直接消失），**重启即恢复**
  （`wlan0 192.168.88.184/24`、`usb0 10.15.20.83/24`、running、0 failed）。
  教训：判断“WiFi 通不通”别 ping 网关（家里网关不回 ICMP），用
  `nmcli -g GENERAL.STATE` 或 `ip -4 -br addr show wlan0`。

## 2026-11-19 凌晨：WiFi"NM 报 connected 但一个包都发不出去"的检测与自愈

起因是 A 机在一次蓝牙实验后出现"关联正常、ping 不通、ssh 报 No route to host"：
`iw dev wlan0 link` 显示 `Connected to 50:b3:b4:47:f0:9f`、`nmcli` 的
`GENERAL.STATE` 是 100 (connected)、IPv4 地址也在，但

```
arping -c2 -w3 -I wlan0 192.168.88.1   -> 0 个响应
ping 192.168.88.1                      -> 100% packet loss
tx_packets 还在涨（1948 -> 1954），rx_packets 一动不动
```

而 `gemini-wifi-recover` 和 `gemini-wifi-watch` 的判据都是"网卡在 + 有 IPv4 / NM 报
connected"，于是两者都打印"wifi 已连上"直接退出 —— **20 分钟没人来救**。
根因是 CONSYS 在 **BTIF** 侧 fence（`BTIF PIO IRQ fenced: -74`），WiFi 的 AIS 路径
没看到 HIF fault，所以驱动的自愈也没触发。

### 修法

1. `gemini-wifi-recover` 新增 `link_alive()`：向默认网关发 ARP 探测。
   有回应 ⇒ 通；**探针确实发出去了（tx_packets 涨）却一个回包都没收到 ⇒ 死**；
   没有默认路由 / 没有 `arping` 时判不出，按"通"处理（不乱动）。
2. 新增 `--check` 子命令（判据只此一份，给看门狗用）：
   `0` 通 / `1` 网卡在但数据面死 / `2` 网卡不存在。
3. `nm_connect()` 里"NM 报 connected"不再直接 `return 0`，还要 `link_alive`；
   `--force` 可跳过这个短路。
4. `gemini-wifi-watch` 在"有地址"之后加一道 `gemini-wifi-recover --check -q`，
   失败就走原来的 strike → recover 流程，日志区分
   "有地址但数据面不通" / "没有 IPv4"。

### 反面教训：不要再往 debugfs `hif_fault` 里注射故障

`gemini-wifi-recover` 原来在"网卡在但关联不上"时会 `echo -5 >
/sys/kernel/debug/180f0000.wifi/hif_fault`（想逼驱动自己重启固件）。这次实测
（00:32:40）这一步把驱动直接打成终局：

```
mt6797-wifi: runtime HIF fault -110 from mt6797_radio_tx_work+0x550/0x6a8
             WLAN fenced and stopped with cleanup failure
             WLAN firmware state unknown after HIF fault; reboot required
             failed to start verified WLAN firmware: -108
             error -ESHUTDOWN: failed WLAN initialization
```

本来"重载模块就能救回来"的状态，被这一步变成**必须重启**。
现在顺序改成：先 `fenced()` 判断（已 fence 就按 `RECOVER_REBOOT` 给结论），
没 fence 才 `reload_wifi`；`driver_restart()` 保留但标注"不要再用"。

### 实测

| 场景 | 结果 |
| --- | --- |
| 死状态 `gemini-wifi-recover --check` | `数据面: ✗ 不通（wlan0 有地址但 ARP 无回应）` rc=1 |
| 死状态 `STRIKES=1 gemini-wifi-watch` | 记为"有地址但数据面不通 1/1"→ 调恢复 → 重载 → 重启 |
| 重启后 `--check` | `数据面: ✓ 通（wlan0）` rc=0 |
| 宿主 `ping 192.168.88.137` | 0% 丢包，RTT 69-91 ms |
| 健康状态 `STRIKES=1 gemini-wifi-watch` | 无动作、无 strike 文件（rc=0） |
| B 机（同一份脚本） | `--check` = 通，rc=0 |

两台已部署（`gemini-wifi-recover` md5 `ae2eec6e…`、`gemini-wifi-watch` md5 `823b9695…`），
下次构建镜像时随 overlay 一起进镜像。

## 2026-11-19：BLE 配对结案 —— 固件拒绝 `LE Set Event Mask`（0x2001 恒 0x0d）

上一节把 BLE 配对卡在 "`unexpected SMP command 0x0b`"（对端 LE SC 公钥在状态机意料之外）。
本轮用 `btmgmt hci-cmd` 直接对控制器发原始 HCI 命令，把"到底是掩码问题还是别的问题"钉死。

**用法（踩过一次坑）**：`btmgmt -i hci0 hci-cmd <opcode> [event] [timeout] [param...]`，
opcode 是 **OGF<<10 | OCF**（LE 命令是 `0x20xx`，不是 `0x08xx`；写成 `0x0801`
得到的是 OGF=0x02 的另一条命令，回 0x0d，容易误判）。

| 命令 | 参数 | 结果 |
| --- | --- | --- |
| `LE Read Buffer Size` 0x2002 | 无 | `00 00 01 02` ✓ |
| `Write LE Host Supported` 0x0c56 | `01 00` | status 0x00 ✓（**证明参数传递正常**） |
| `Reset` 0x0c03 | 无 | status 0x00 ✓ |
| `LE Set Event Mask` 0x2001 | `1f 00 00 00 00 00 00 00`（4.0 基础） | **0x0d Invalid Parameters** |
| ” | `9f 01 …`（+ P-256 / DHKey 事件） | **0x0d** |
| ” | `ff … ff`（全 1） | **0x0d** |
| ” | 单 bit（`01 …` / `00 01 …`） | **0x0d** |
| ” | 全 0 | **0x0d** |
| `LE Set Scan Enable` 0x200c | `00 00` | 0x0d（同状态下，复位后） |

**结论**：固件**根本不接受 `LE Set Event Mask`**（不是"某些位不支持"，是任何掩码都 0x0d），
所以内核那句 `HCI_QUIRK_BROKEN_LE_FEATURES` 的"不发 LE Set Event Mask、保留 HCI_Reset
留下的默认掩码"是**唯一可行**的做法。若 SC 相关的两个事件
（`LE Read Local P-256 Public Key Complete` 0x08、`LE Generate DHKey Complete` 0x09）
不在固件默认掩码里，SMP 就永远等不到本地公钥 → 对端公钥一到就 "unexpected"，
与我们抓到的现象完全一致。再加上 `LE Set Advertising Parameters` 在固件里直接 -22
（外设角色不可用），**BLE 配对在这块板子上是固件限制，软件层无法修复**。

**可用的替代**：经典蓝牙（BR/EDR）HID / A2DP 链路是好的（`hidp`/`rfcomm` 都在），
需要键鼠/耳机就用经典蓝牙设备，不要用 BLE-only 的。

**运维注意**：`btmgmt hci-cmd 0x0c03`（Reset）会把控制器复位到"未配置"状态
（BD 地址变成 `00:00:46:02:79:01`、LE 关闭），之后必须 `systemctl restart bluetooth`
恢复；别在有人用蓝牙时发这条。

## 2026-11-19 01:0x：右侧 USB-C 接上 hub + TF 读卡器 —— 高速路径全通，全速设备仍缺

用户把 4 口 hub 接到右侧口（MUSB/`usb1`），并在 hub 上插了一个 TF 读卡器 + 7.8 GB exFAT 卡。

### 硬件与枚举（全部正常）

| 项 | 值 |
| --- | --- |
| hub | `214b:7250` USB2.0 HUB，4 口，**Single TT**（`bDeviceProtocol=1`、`wHubCharacteristic=0x00e0`），MaxPower 100 mA，高速 |
| 读卡器 | `14cd:1212` Generic Mass Storage（Super Top），bcdUSB 2.00，Bulk-Only，**高速** |
| 卡 | 7.82 GB、exFAT、label `TF`、UUID `7FF7-7F83`、单分区 |
| 拓扑 | `1-1` = hub（Dev 002）、`1-1.4` = 读卡器（Dev 003）→ `/dev/sda` + `/dev/sda1` |

### 实测（全部通过）

- **读写正确**：写 256 MB（`/dev/urandom`）+ `sync` → md5 校验一致 → 删除；**0 个 SCSI 错**
  （没有 `Media removed` / `hostbyte` / `I/O error`）。
- **速度**：写 84.1 MB/s（页缓存，非卡速）；冷缓存读 **7.0–7.1 MB/s**（`bs=1M`/`64K` 都是 7 左右），
  与 2026-11-07 换卡前的 6.8 MB/s 一致 ⇒ 是读卡器/卡的上限，不是链路问题
  （`dd` 的 sys 时间 200 MB 只用 0.16 s，排除 PIO 拷贝瓶颈）。
- **挂载着卡进 s2idle 20 s**：醒后 `cat` 文件内容完好、卸载干净、拓扑里 Dev 号没变
  （只有 `usb 1-1: reset high-speed USB device number 2/3` 两条正常的 resume 复位）。
- **桌面侧**：udisks 认到 `IdLabel=TF IdType=exfat`（Plasma 的磁盘设备小程序/Dolphin 可直接挂载）；
  overlay 的 `71-gemini-hide-internal-disks.rules` 只匹配 `mmcblk0p*`，不影响 USB 存储。

### 结论与下一步

`hcd->has_tt = 1` 是**无条件**设的（`musb_host_alloc()`），`is_multipoint = 1`
（regdump 头 `MUSB (M)HDRC` 可证），所以 hub 地址/端口寄存器确实会被写 ——
但**全速设备**经 hub 仍在地址 0 的 `GET_DESCRIPTOR` 就 -71。今天接的读卡器是**高速**设备，
不触发这条路径，所以只能用**真·全速设备**复现（用户手上那只是 `1ea7:0064` 的 2.4G 接收器）。

已把抓取脚本补成 `tools/device/usb-hub-diag.sh fs N`：开 `musb_host.c`/`musb_core.c` 动态调试
（能直接看到 `--> hw0 urb … spd1 dev0 ep0out h_addr01 h_port04 bytes 8` 这种"写进
TXHUBADDR/TXHUBPORT 的值"）+ usbmon 采样 + 轮询 sysfs 找 `speed=1.5` 的新设备，
结束自动关动态调试并给判据。硬件参考值：`HWVers a503`、`ConfigData 00`（厂商核没实现）、
`DevCtl 5d`、`Power f0`。

## 2026-11-19 02:0x：2.4G 接收器插上 hub —— 定位到"MUSB 核心做不了 split"，并让它干净失败

用户把 2.4G 无线鼠标接收器（全速 12 Mbps）插到 hub 上。结论：**经 hub 用不了，且这是
MUSB 主控的能力问题，不是软件没编程、也不是 hub/接收器的问题**。已有硬证据。

### 决定性证据（ftrace 的 musb_log tracepoint，不是 dynamic debug）

先踩了个坑：`musb_dbg()` 在 7.3.4 里**只发 tracepoint 不打印**（`musb_trace.c` 里
`trace_musb_log()`），所以 `file musb_host.c +p` 打开动态调试后只能看到 `musb_core.c`
里那几条 `dev_dbg`（`TX/RX ep%d fifo`），`musb_ep_program` 的那行根本不会出现。正确做法是
`echo 1 > /sys/kernel/debug/tracing/events/musb/enable`。

触发方式：`USBDEVFS_RESET`（ioctl 0x5514）复位 hub（**不要**用 `usb1-port1/disable`
切换，那会把 hub 搞得枚举不出来）。

抓到的完整序列（全速设备，`spd2`）：

```
--> hw0 urb ... spd2 dev0 ep0out h_addr02 h_port04 bytes 8   ← split 信息写对了(hub=dev2, 端口4)
Start TX0 pio                                                 ← SETUP 已发
<== csr0 0010   →  MUSB_CSR0_H_ERROR                          ← 硬件当场报错（约 40 µs）
no response, csr0 0010  →  -EPROTO(-71)
```

同一个 hub 下的高速读卡器（`spd3`）一切正常（`h_addr02 h_port00`，无错误），
hub 本身在 Windows 上带全速设备也正常。⇒ **这颗 MUSB 核心的 split 事务做不了**，
`hcd->has_tt = 1`（`musb_host_alloc` 无条件设）只是"声称支持"。

### 已落地（补丁 0033/0034，两台已刷 7.3.4-gemini-g8634e6576002）

- `musb_hdrc.split_supported`（默认 0）：全速/低速设备挂高速 hub 时在 `urb_enqueue`
  直接返回 `-ENOTSUPP(-524)` + 一条 `dev_warn_once` 说明"要直插"。
  usbcore 见 `-ENOTSUPP` 会立刻跳出重试循环 → **不再 attempt power cycle**。
  这条很关键：那个 hub 是共享取电的，之前每次插全速设备都会把同 hub 上的读卡器
  一起断电重枚举（实测 `1-1.2` 从 Dev 11 变 12）。现在读卡器保持 `Dev 003` 不动。
- `musb_hdrc.force_fs`（默认 0，**实验性、实测无效**）：想清 `MUSB_POWER` 的
  HSENAB/HSMODE 让根端口跑全速，从而 hub 以全速工作、其后的全速设备不需要 split。
  实测清位不生效（复位后 hub 仍报 480M，接着全速设备报 `parent hub has no TT`），
  所以保持 0，正常用法仍是"全速设备直插右口"。

### 现状

- B（带 hub）：hub `214b:7250` + 读卡器 `14cd:1212` 正常，接收器每次开机只留 3 条
  err（两条 core 的 `error -524` + 一条 `unable to enumerate`），不再影响读卡器。
- 内核版本名变成 `-gemini-g8634e6576002`，模块同步安装；**换版本名必须 boot+模块
  一起更新**（只刷 boot 会出现"驱动全没了"的假象）。
- 全速设备要么直插右侧 Type-C，要么换一个 USB 1.1 hub。

## 2026-11-19 上午：照抄 georgewhewell 分支（A1 SP5509 落地、A2 蜂窝定位、B/C 评估）

用户不在家，自主迭代。清单与依据见 `docs/GEORGEWHEWELL-BRANCHES-CN.md`。

### A1 ✅ SP5509 摄像头（唯一直接改善体验的一项，已真机验证）

按上游 `codex/mt6797-seninf-mainline` 的 419fa91 / 9ffdd7d / 018e57d / c09e814 移植进
`drivers/media/i2c/hi556.c`（补丁 **0036**）：

- `hi556_config` 抽象：per-module 的 `analog_gain_reg` / `exposure_min` / `exposure_margin` /
  `supports_digital_gain` / `sequential_power`；Hi-556 与 SP5509 各一套寄存器表。
- SP5509：全局表 + **2592×1944@440 MHz / 1296×972@220 MHz / 640×480@110 MHz** 三个模式，
  MCLK 24 MHz，曝光 min/margin 4/4（Hi-556 是 6/2）。
- 曝光/模拟增益按 SP5509 的**组保持**写：`0x0046 ← 0x0100` → 写值 → `0x0046 ← 0x0000`。
- 保留本树已有的 hflip、红/蓝平衡、数字增益控件（`gemini-camera` 在用）。
- `config_override` 模块参数（0=按 compatible，1=Hi-556，2=SP5509，**默认 2**），
  这样不刷 boot 也能验证；DTS 的 `camera_sub` 已改成
  `compatible = "siliconfile,sp5509", "hynix,hi556"`（下次刷机后按兼容串选同一份配置）。

**真机实测（A 机，640×480 流中直接回读 I2C）**

| 设置 | 寄存器回读 | 帧亮度（中央区域均值/1023） |
| --- | --- | --- |
| `analogue_gain` 0 / 120 / 240 | `0x0076` = 0x0000 / 0x0078 / 0x00f0 | 70.3 / 119.5 / 173.7 |
| `exposure` 4 / 100 / 516 | `0x0074` = 0x0004 / 0x0064 / 0x0204 | 65.6 / 87.0 / 164.7 |
| `red_balance` 256 / 1024 | `0x007c` = 0x0100 / 0x0400 | — |
| `horizontal_flip` 1 | `0x000e` = 0x0000（默认 0x0100） | — |

**关键**：改之前 `analogue_gain` 写 0x0076 **读回恒 0**（等于没生效），曝光写进去画面不变；
现在两者都线性响应。**帧率**：640×480 400 帧 3.71 s（**108 fps**）、1296×972 50 帧 2.5 s
（20 fps）、2592×1944 30 帧 1.4 s（21 fps）。

顺手改了 `gemini-camera` 的自动曝光：从"只调 analogue_gain"改成**先曝光、到限再动增益**
（`ae_step()`），预览和抓拍两条路径都用；实测一次抓拍打印
`自动曝光：exposure=60 gain=240（帧亮度 75/255）`。

两个移植时的坑：
- 板级 DT 的 `link-frequencies` 是 Hi-556 的 437 MHz，SP5509 是 440 MHz → 检查改为**告警不 fail**；
- 板级 DT 没有 `clock-names`，`devm_v4l2_sensor_clk_get(dev, "clk")` 会 -ENOENT → 退回按第一个时钟取。

### A2 ⛔ 蜂窝（CCCI/MD1）：代码全在树里，但被"文件系统授权"闸门挡住，未强行激活

实测链条（A 机）：

```
10001000.modem-cold-owner  deferred: waiting for scoped read-only MD1 filesystem authority
10014000.modem (CCCI)      deferred: CCCI lifecycle handoff is not valid
```

- `CONFIG_MTK_MT6797_CCCI=y` / `MD1_COLD_OWNER=y` / `MD1_LK_HANDOFF_PROBE=y` **本来就是开的**
  （`out-gemini/kernel/.config` 可查），`modem@10014000` 的 DTS 也是 `okay`。
- LK 交接探针已经验证成功：`verified LK hand-off: table=0x88000000/0xa20
  MD1=0xb4000000/0x8000000 smem=0x88000000/0x600000 ... header=v5 platform=MT6797_S00`，
  且 `LK MD1 load evidence: flags=0x5 image-loaded=1 execution=unknown`。
- 卡点是 `mt6797-md1-fs-provider.c`：它提供"只读 MD1 文件系统授权"（misc 设备
  `/dev/mt6797-md1-fs-provider`，`device_initcall`），但**这个文件不在 `drivers/soc/mediatek/Makefile`
  里**，所以 provider 从未注册 → cold-owner 永远 defer → CCCI 的 lifecycle 判定失败。
- 即使把它编进去，还需要**用户态**把 MD1 的 Z 镜像封进 provider（seal）才会授权；
  上游那个分支**也没有提供这个用户态工具**（我给了 `git ls-tree` 证据）。

结论：**这是刻意留的 staging 闸门，不是 bug**。激活等于真机跑一次调制解调器冷启动
（MD1 上电/复位/时钟/EMI-MPU），无人值守时失败可能挂死整机、只能长按电源，
所以这轮**只定位不动手**。以后要尝试的完整步骤写在
`docs/GEORGEWHEWELL-BRANCHES-CN.md` §1.2。

### B 类：评估后这轮不做（记录原因）

| 项 | 为什么不做 |
| --- | --- |
| HEVC（`vdec_hevc_req_mt6797`，+752 行） | 属 **mtk-vcodec** 的 request-API 驱动，我们树里没有该解码器；我们的 VDEC 是独立的 `mt6797-vdec`（H.264 已 442 MHz/77 fps、与软解逐字节一致）。整体移植是中型项目，且只有 HEVC 片源受益 |
| 显示走 M4U（`integration/mt6797-iommu-production`） | `CONFIG_MTK_IOMMU=y` 已开但不接管显示；改 DTS 走 M4U 若出错会**黑屏**，无人值守时无法现场恢复 → 不做 |
| 音频拓扑从 DT 解析 | 纯整理，我们音频（含 FM 桥）已经工作 |

### C 类

- ✅ **被动扫描（C1，补丁 0037）**：上游 01c9480。我们原来 `active = request->n_ssids != 0`，
  在 5 GHz DFS（`IEEE80211_CHAN_NO_IR`）频道上照样发 probe request。现在频道表里只要有一个
  被动频道就整轮走被动扫描（固件对整张表只接受一种类型）。
- ✅ **DA9214（C2）不用抄**：我们的树已经用另一个驱动绑上了 ——
  `7-0068: name=da9214-legacy driver=da9213-legacy-regulator`，
  `vproc-little` 1.1 V enabled、`vproc-big` 1.0 V disabled（`/sys/class/regulator`）。
  之前记的 4 条永久 deferred probe 现在也不在了（只剩 cold-owner 和 modem 两条，属 A2 的闸门）。
- ⛔ WCIR/HIF 证据解码（`w0-hif-node-fix`）、BMI120 IMU 识别、novatek NT36772 加固、
  振动马达：都是诊断/健壮性/新功能，这轮不做（振动马达还需要 DTS + 无法远程验证手感）。

## 2026-11-19 中午：摄像头"颜色不对"的真因（不是镜头、不是白平衡）+ 蜂窝开关 + 关断省电体检

用户反馈：A1 的镜头并没有被挡，颜色是处理错了。照此在 B 机重查，找到**三个真 bug**。

### 1) 去马赛克核系数写反（主因，画面满屏水平细条纹 + 偏绿）

`gemini-camera` 的 Malvar-He-Cutler 核里，绿通道插值写成了
`中心 4 + 四邻域 −1 + 距离 2 的 +2`，而论文是 `中心 4 + 四邻域 +2 + 距离 2 的 −1`
（`_K_ROW/_K_COL` 的垂直邻域 −2 也应为 −1）。后果：

- "红点上的绿" ≈ 红通道值、"蓝点上的绿" ≈ 蓝通道值 → 亮度按**行奇偶交替**；
- 实测（同一帧）G 偶行 95.73 / 奇行 90.98（差 5%）；渲染后行差 **7.64/255**；
- 系数改正后：G 偶行 137.30 / 奇行 137.21（差 **0.07%**），行差降到 **0.18/255**。

### 2) 黑电平台阶 64 没扣，白平衡增益因此系统性偏低 → 偏绿

SP5509/Hi-556 的 OB 台阶实测**恒为 64**（`expo=4/gain=0` 时四相位全是 64.0）。
不扣台阶做灰世界，R/B 的"相对信号"被台阶抬高 → 算出的增益偏小：

| | R 增益 | B 增益 | 天花板区 R/G/B | 偏色 |
| --- | --- | --- | --- | --- |
| 不扣台阶 + 中位数（旧） | 1.93* | 2.19* | 177.7 / 163.9 / 193.8 | **18%** |
| 扣台阶 + 中位数 | 1.78 | 1.93 | — | — |
| 扣台阶 + 截尾均值（现用） | 1.76 | 1.90 | — | **4%** |

（*旧值是在错误的绿通道上算出来的，数值偶然，偏色才是判据。）

### 3) 自动曝光永远不动作（判据取错了域）

旧实现看的是 **8bit 拉伸后**的均值（目标 62/255），而管线里有自动色阶——画面再暗也会
被拉到"看起来正常"，于是自动曝光永远停在最暗一档（实测 `exposure=530 / gain=0`，
而原始信号只有 6/959）。现在改成看**原始 RAW 扣台阶后的 p99**（目标 760/959）：
先加曝光（线性、噪声低），曝光到上限才加模拟增益（0..240 ≈ 每 120 一档 ×2）。
实测 B 机直接走到 `exposure=2079 / gain=240`、原始信号 647/959。

### 另外两项画质改进

- **多帧平均**：抓拍默认 4 帧（`--frames N`），暗光下噪声 std 10.9 → 8.7（其余是固定图样噪声）。
- **色度降噪跑两遍 3×3**：亮度一点不糊，红/青斑点压掉一大半（人眼对色度分辨率不敏感）。

### 实测结果（B 机，1296×972 / 2592×1944）

- 通道均值 **R=183.7 G=182.7 B=182.2**（偏色 0.8%），唯一色 11.6 万 / 45 万；
- 之前那张"油膜绿"完全消失，画面是正常的白天花板 + 灯具 + 空调；
- 分辨率/细节不变（1296×972 与 2592×1944 均正常）。

### 3.5) 一个必须记住的坑：`test_pattern` 不会自己复位

调试时设过 `test_pattern=1`（sensensor 内部测试图，注入在 Bayer 之前），之后忘了清零，
拍到的是**纯绿平面**（因为测试图只点亮绿像素）。`gemini-camera` 现在每次抓拍前
无条件 `test_pattern=0`（除非显式指定）。

### 4) 蜂窝开关进 gemini-config（默认关）+ `gemini-cell`

- `gemini-config` 硬件组新增 **蜂窝网络**（`cell`，**默认关**）：
  关 = 解绑一切 MD1/CCCI 设备 + 写 `/etc/modprobe.d/70-gemini-cell.conf` 黑名单；
  开 = 解除屏蔽（只是解除，不会真的起来，见下）。
- 新命令 `gemini-cell status|off|on|rails`：打印已绑定设备、延迟探测原因、`VMODEM/VMD1` 电源轨。
- 实测（A/B 两台）：`VMODEM`/`VMD1` **恒为 disabled**，`已绑定设备: 0`，
  延迟探测停在 `waiting for scoped read-only MD1 filesystem authority` ——
  调制解调器本来就完全不上电，这个开关把"保持不上电"变成显式契约。

### 5) 关断省电体检（用户要求：关闭状态尽量不给硬件上电）

逐项实测（A 机，读 `regulator/*/state` 与 `debugfs/regulator/*/use_count`）：

| 开关 | 关掉时做了什么 | 电源轨是否真的掉 | 结论 |
| --- | --- | --- | --- |
| `bt` | `gemini-bt unload`（卸 btmtk + hci_mt6797） | **vcn33-bt 1/enabled → 0/disabled** | ✅ 真省电 |
| `cell` | 解绑 + 黑名单 | VMODEM/VMD1 本来就 disabled | ✅ 契约明确 |
| `gnss` | 停 `gemini-gnss`（释放 CONSYS 租约） | vcn28/vcn33 不变（与 WiFi 共用） | ⚠️ 不省轨，仅停功能 |
| `vdec` | 卸模块 + 黑名单 | 无独立轨（域由 scmi/pd 管） | ✅ 域可关（实测模块不绑） |
| `accel`/`als` | i2c 驱动 unbind | 供电是 always-on（VIO28/VS2） | ⚠️ 无轨可省 |
| `a72`/`cpu`/`gpu` | CPU 下线 / 频率档位 | 非轨级（DVFS） | ✅ 实测大核下线省 34.5 mA |
| `wifi` | `nmcli radio wifi off` | **vcn33-wifi 仍 1/enabled** | ⚠️ 见下 |

**WiFi 为什么不能靠"卸载模块"省电（2026-11-19 实测，血泪）**：`vcn33-wifi`/`vcn28` 的
消费者是 `18070000.consys-*`（由 `mt6797-wifi` 模块注册）。`modprobe -r mt6797-wifi`
确实把两条轨都放掉了（use_count 1→0、state disabled），但**再 `modprobe` 回来时
固件初始化超时**（`failed to start verified WLAN firmware: -110` → `probe failed -110`）
→ `radio_fence` → `gemini-wifi-recover` 判定软件救不回来 → 30 秒后自动重启。
B 机就是这样丢了一次 WiFi。**结论：WiFi 的省电只能在 WiFi 真正不用时才值得，而且必须
重启**；`nmcli radio wifi off` 只让射频停发，模块和电源轨都留着（这是有意的，不是 bug）。

## 2026-11-19 下午：蜂窝调制解调器（MD1）真的跑起来了 —— A 机首次冷启动成功

这是 §43.2 第 6 项（原记录"卡在 fs authority、上游也没做"）的落地。**结论：调制解调器完整
启动、CCCI 链路通、AT 口可用、IMEI 能读**，剩下的只是插 SIM 卡和用户态拨号栈。

### 关键链条（每一步都是实测的）

1. **文件系统权威是唯一闸门**：`modem-cold-owner@10001000` 的 probe 第一件事是
   `mt6797_md1_fs_provider_require()`。内核里 `/dev/mt6797-md1-fs-provider` 一直在
   （`CONFIG_MTK_MT6797_MD1_FS_PROVIDER=y`），只是**没人注册根目录**，所以永远
   `-EPROBE_DEFER`（日志 `waiting for scoped read-only MD1 filesystem authority`）。
   上游确实没有用户态工具 —— 我们补了 `tools/device/md1-fs-register.py`（ioctl 0xf0/0xf2/0xf3/0xf5）。
2. **Z/X/Y 不是三个分区，是分区里的 `md/` 子目录**（实测对照）：

   | 根 | 分区 | 目录 | 调制解调器会读/写的东西 |
   | --- | --- | --- | --- |
   | Z | p6 nvdata | `md/` | `NVRAM/{NVD_DATA,NVD_CORE,NVD_IMEI,CALIBRAT,IMPORTNT}` |
   | X | p8 protect1 | `md/` | `ST6TA001` `ST33A004` `MP0D_000` |
   | Y | p9 protect2 | `md/` | `ST6TB001` `ST33B004` |

   用**空 tmpfs** 也能注册（`--ram-roots`），调制解调器会在里面建同样的目录结构 ——
   但没有校准/IMEI 数据，**启动到 CCCI HS1 之后停住**，AP 侧 25 s 握手超时 → 链路被拆。
   换成真实 NV 分区后一切正常。
3. **注册就是扣扳机**：内核随即写 EMI-MPU（多数区域 LK 已锁、值相同就跳过）、
   MT6351（VMODEM/VMD1 900 mV、VSRAM_MD 1.0 V 上电）、SPM、看门狗钥匙，
   最后一次写 boot vector（`vector[0x20000024]=0x1`，2 次轮询后 GO）。
4. **MD 看门狗要特殊处理**：固件在校准/写 NVRAM 期间会把 MD_WDT 重新武装
   （读回 `MD_RGU[00]=0x20140922`），随后发 `md-wdt` IRQ。驱动原来把这条 IRQ 当"链路已死"
   直接拆链路；现在加了一个模块参数 `wdt_fatal`（`/sys/module/mtk_mt6797_ccci/parameters/`）：
   **默认仍按厂商语义当致命**，`wdt_fatal=0` 时打印寄存器证据 + 重写厂商的禁用钥匙
   （MD `0x55000008` / L1 `0x00002200`，与 `cldma_platform.c` 步骤 5 一致）并继续。
   有了真实 NVRAM 之后实测 **0 次 WDT IRQ**（5 分钟）。
5. **CCCI 起来之后**：`MD1 accepted CCCI HS1 v2; runtime reply queued (644 bytes)`、
   `wwan wwan0: port wwan0at0 attached`、`/dev/wwan0at0` 出现，AT 直接可用。

### AT 实测（A 机，无 SIM）

```
ATI      → MTK2 / MOLY.LR11.W1630.MD.MP.V105.8          （厂商 LTE 固件）
AT+CGSN  → 351769090000808                              （IMEI，来自 NVRAM）
AT+CGMR  → MOLY.LR11.W1630.MD.MP.V105.8, 2018/12/08
AT+CFUN=1→ OK（射频打开；随后收到 +EUSIM/+EIND 的 SIM 检测事件）
AT+CPIN? → ERROR                                        （没插 SIM）
AT+CSQ   → +CSQ: 99,99                                  （无信号）
```
即：**调制解调器是活的，缺的只是 SIM 卡**（Gemini 有两个卡槽）。

### 用户态开关（默认关）

- `gemini-config` 硬件组「蜂窝网络」（`cell`，**默认关**）→ `/etc/gemini/cell-on` 标记。
- 新命令 `gemini-md1`：`status` / `on`（挂载 NV + 注册 + 等 AT 口）/ `on --tmpfs`（实验）/
  `at 'ATI'` / `off`（反注册 + 卸载；真正断电要重启）。
- 新单元 `gemini-md1.service`（`ConditionPathExists=/etc/gemini/cell-on`），开机自动冷启动；
  `gemini-cell on` 也会立即调它。参数 `/etc/gemini/md1.conf`（`WDT_FATAL=0`）。
- 实测：**冷启动到 AT 可用约 6 s**，`gemini-md1 at ATI` 直接回答固件版本。

### 风险与回退

- 冷启动会写 MPU/PMIC/SPM/看门狗/boot vector；失败会置 fatal latch（`reset/reboot required`），
  SoC 若挂死只能长按电源 10 秒。**因为是用户态触发，重启一次就回到安全状态**（默认不注册）。
- NV 三个分区在第一次尝试前已整盘备份到 A 机 `/root/md1-backup/{p6,p8,p9}.img`。
- 开关关掉（`gemini-config nonint do_cell 1`）时：撤注册、卸载分区、写 modprobe 黑名单；
  调制解调器在本次启动内仍带电（电源由冷启动候选持有），**下次重启才不再上电**。

### 还没做（要硬件/时间）

- **插 SIM 卡**：`AT+CPIN?` 变 READY 之后才有网络注册、短信、通话、数据。
- **用户态拨号栈**：ModemManager 已装（`mmcli`）但默认 disabled；接 SIM 后可以试
  `systemctl enable --now ModemManager` + `mmcli -L`。数据还要 APN（`nmcli` 的 gsm 连接或 mmcli bearer）。
- **RF 校准**：`CALIBRAT` 目录里是出厂数据，未经真机发射验证（没有 SIM 无法测）。

## 2026-11-19 下午：内核滚到 stable v7.3.5（两台已刷，零回归）

在 7.3.4 移植树基础上换基座：`git branch -f base-735 <vanilla v7.3.5>` 后
`git rebase base-735 master` —— **39 个提交重放，零冲突，8 秒完成**。

- **为什么这么干净**：stable 7.3.5 只改了 466 个文件（x86/arm64 KVM、`drivers/gpu/drm` 70 个、
  nvme、xfs、smb、iommu、thermal/intel、rtw88/brcmfmac），**没有一条 MT6797 的**；
  我们这棵树改了 1057 个文件，**重叠只有 `net/bluetooth/hci_sync.c`**
  （stable 改 advertising resume，我们改 `LE Set Event Mask` 的 quirk，相距几百行，自动合上）。
- **构建**：内核 `438 s`（原地 rebase，`KERNEL_OUT` 里的 `.o` 全部复用；换目录才是 ≈29 min 全量）；
  `make rootfs-kde REUSE=1 ROOTFS_REUSE_FORCE=1` **6m50s**（容器 317 s + 原生打包 92 s）——
  必须 `FORCE`，因为安全阀把 `KVER` 算进了缓存哈希。
- **刷机**：`--write boot=out-gemini/gemini-boot.img --write linux=out-gemini/gemini-rootfs-kde.img`
  一次会话写完（A 174 s / B 190 s）。**boot 和 linux 必须成对刷**：版本串变了模块目录也变，
  只刷 boot 会看到"摄像头/JPEG/VDEC 节点全没了、keyd 起不来、WiFi 没有"的假故障。
- **验收**：A/B 都是 `7.3.5-gemini-g6febacdb8a52`、`is-system-running=running`、0 failed、
  内核 err 0、`/usr/lib/modules` 里只有这一个版本目录；`device-acceptance-check.sh`
  A **127 OK / 3 WARN / 0 FAIL**、B **129 OK / 1 WARN / 0 FAIL**
  （WARN 全是开机后已滚出 journal 的 SSD2092 面板 / 触摸 / Hi-556 识别行）。
  7.3.4 那批修正（A72 admission、GPU 442.5 夹频、VDEC 442 MHz、A53-only PMU、电量计 latch 重试、
  WiFi 省电 fast 档、MUSB 干净拒绝）全部原样带过来。
- **补丁导出改成自包含**：`patches/kernel-7.3.5/` 有 39 个补丁，**`0001` 就是整份移植 delta**
  （7.9 MB），所以「干净 v7.3.5 + 全部 39 个 `git am`」= 刷机树，已用临时 worktree 验证
  `git diff` 为空（7.3.4 那代做不到，它的 `0001` 没导出）。
- **文档**：新增 `docs/KERNEL-7.3.5-PORT-CN.md`（滚下一个 stable 的固定步骤）、
  `patches/kernel-7.3.5/README.md`；`config.env` / README / BUILD-MANIFEST / KERNEL-STATUS 同步到 7.3.5。
- 旧基准仍可回退：`sources/linux-gemini` 的 `base-735` 分支上是 vanilla v7.3.5，
  `aa55a6b76` 是 vanilla v7.3.4；7.3.4 的补丁在 `patches/kernel-7.3.4/`。

## 2026-11-19 收尾快照：先存盘，后续再优化适配

> 用户决定："先保存当前的进展，后续再优化适配吧"。下面是**下次从零接手**需要的全部入口，
> 不用重新量。已经做完的事不重复列（见前文各节）；这里只记"现在在哪、下一步动哪里"。

### 1) 当前状态

| 项 | 值 |
| --- | --- |
| 内核 | **`7.3.5-gemini-g050a4e82951c-rel`**（stable v7.3.5 + 40 个移植提交；debug 版 `...g050a4e82951c` 的模块也一起在镜像里，回滚只换 boot 分区），两台 A `192.168.88.137` / B `192.168.88.184` 都已刷（2026-11-19 晚） |
| 仓库 | `main` = `origin/main`（`github.com:hzykiss/PlanetGeminiPDALinux`），工作树干净 |
| 体检 | `tools/device-acceptance-check.sh`：A 126 OK / 4 WARN / 0 FAIL，B 128 OK / 2 WARN / 0 FAIL（WARN 全是已滚出 journal 的识别行 + 自愈的 WiFi HIF fault） |
| 启动 | 稳态 **A 10.97 s / B 11.63 s**（`ldconfig` 3.4 s 已拿下，见 §45.3；剩余结构下限是 NetworkManager ≈8.7 s） |
| 内存 | 稳定态 ~1.28 GB（35%，3.6 GB 可用） |
| 桌面 | stock KDE Plasma 6.8.2 + 中文 + fcitx5；另有 Kali XFCE / niri / Hyprland / XFCE / NextKDE 镜像 |

### 2) 剩余待办清单（按"能不能现在动手"分类）

**A. 现在就能做**（纯软件，零风险）

| # | 项 | 卡点 / 入口 |
| --- | --- | --- |
| A1 | 摄像头曝光**有光场景**复测 | ✅ 2026-11-19 晚复测（固定增益、exposure 4/500/2079）：mean **39.2 / 41.2 / 48.7**、max **92 / 102 / 134**，单调上升 ⇒ 曝光链路有效，结案 |
| A2 | `make arch-x25-spflash` 打不出 zip | ✅ 2026-11-19 已修：默认沿用量出来的镜像大小（6 GiB），`P29_SIZE=` 可覆盖；`resize2fs` 不搬数据块 ⇒ 缩到 3 G 本来就不可能（见 §45.4） |
| A3 | 上游化 | 从 `patches/kernel-7.3.5/` 挑 4 组：VDEC/MMDVFS、SPM `mem` 挂起、`matrix_keypad` 自适应轮询、`battery-headroom` 内阻语义 |
| A4 | 开机再挤 4–5 s | ✅ 2026-11-19 拿下 3.4 s：`ldconfig.service` 的两条条件是"触发条件"，补一条非触发 `ConditionNeedsUpdate=/etc` 即可跳过（§45.3）。剩余瓶颈是 NM/KWin，未动 |
| A5 | plasmashell 缓慢增长 | 加定期重启守卫；再往下要砍 systemtray/portals（需用户点头） |
| A6 | 大卡 FAT32 写目录失败 | ✅ 2026-11-19 在 B 的 59.7 GB 卡上复测**不复现**（5000 目录项 + 1 GiB 读写 0 错误、fsck 干净）；新增 `gemini-tfcard selftest` 供插 A 的卡时一键判定（§45.5） |
| A7 | NextKDE 专享 3–5% | quickshell 定时器 4.8% / 音频栈 3.4% / sugov 3.5%，只在继续维护 NextKDE 时做 |

**B. 卡硬件 / 外场**

| # | 项 | 卡在哪 |
| --- | --- | --- |
| B1 | 两块电芯都老化 | 满载 3 s 从 4.2 V 塌到 3.1–3.3 V 硬断电 ⇒ 换芯后把 `battery-headroom` 的 `headroom_uv` 回 3.10 V、内阻改真实值即恢复满频 |
| B2 | 能量模型系数标定（240/490） | **必须拔 USB** 才能从 `battery/current_now` 量到 CPU 电流 |
| B3 | GNSS 定位 | 只差户外 5–10 分钟强信号抓包（标定 `0xFE29` 卫星号字段） |
| B4 | 蜂窝 | 冷启动/AT/IMEI 已通（`gemini-md1`，默认关）；缺 nano-SIM、ModemManager/APN、RF 校准 |
| B5 | 摄像头 ISP / 后摄 | 无 ISP（LSC/3A/硬件降噪）；后摄口 `i2c2 0x28` 无 ACK = 没模块 |
| B6 | microSD 更快 | A 的卡 SDR104 已 37 MB/s；192 MHz 两块卡都不稳，要更快得换卡 |

**C. 挂起 / 已结案（别重复评估）**

- **ixoo 的 cpuidle/SODI**：⏸ 等上游跑通再照抄 —— 触发条件与四层照抄入口见 `docs/OPTIMIZE-TODO-CN.md` §43.6，证据见 `docs/IXOO-REFERENCE-CN.md` §7，同步点 `8016e423`
- X11 会话（OVL 只 0/180°，面板 90°）、MUSB 全速经 hub（主控无 split）、BLE 配对（固件拒 `LE Set Event Mask`）、VDEC 500 MHz/零拷贝（无 MMDVFS）、DPMS 关屏（面板不响应 ⇒ `gemini-idle-dim`）、键盘中断模式（aw9523 幽灵键 ⇒ 保持自适应轮询）

**D. 要盯着的（不是待办）**

WiFi `HIF -110/-125` 自愈（`-108` 终局靠 `RECOVER_REBOOT=1` 自动重启）；电量计 `BATADC` 读偏（`AUXADC_ADC21` 3.62 V vs 电池 4.29 V ⇒ 上游 OCV 锚点在本机是 no-op）；`mt6351-usb-type` 检测时摘数据线 ~0.4 s；netconsole 开机头 1–2 s 收不到。

### 3) 下次怎么接着干

1. `git -C sources/reference-ixoo-mainline fetch --filter=blob:none origin main` 后看
   `git log --oneline 8016e423..origin/main`，**只关心非 `cpuidle:` 前缀的提交**（cpuidle 那批是挂起项）。
2. 先做 A1/A2/A3（当天能出结果、零风险），B2 顺手（拔 USB 就能量）。
3. 刷机一律 `--write boot=… --write linux=…` 成对刷（版本串变了模块目录也变）；构建用
   `make rootfs-kde REUSE=1 ROOTFS_REUSE_FORCE=1`（约 7–12 分钟）。

## 2026-11-19 傍晚：release 内核（关调试设施）—— B 已刷，A 仍用 debug 版

用户要求："额外构建一个发布版本的内核镜像，给设备 B 刷入，关闭一些无用的调试开关"。

### 1) 新增的构建入口

| 目标 | 产物 |
| --- | --- |
| `make kernel-gemini-release` | `out-gemini/kernel-release/`、`out-gemini/modules-release/` |
| `make bootimg-gemini-release` | 上面 + `out-gemini/boot-release/`、`out-gemini/gemini-boot-release.img` |
| 配置 | `patches/config/gemini-release.fragment`（`RELEASE=1` 时由 `scripts/20` 叠加） |
| 版本名 | **`7.3.5-gemini-g6febacdb8a52-rel`**（`-rel` 后缀 ⇒ `/usr/lib/modules` 下是另一个目录，两版内核共存，回滚只要换 boot 分区） |

关掉的是 `FTRACE` / `FUNCTION_TRACER` / `FUNCTION_GRAPH_TRACER` / `DYNAMIC_DEBUG` /
`KALLSYMS_ALL`；**故意保留** `DEBUG_FS`（regmap、`wifi/recovery`、VDEC/FM 诊断）、
`MAGIC_SYSRQ`（initramfs 救援）、`PANIC_ON_OOPS` + `PSTORE_*`（崩溃现场）、
`DEBUG_BUGVERBOSE`（BUG 行号）。

### 2) 体积对比（同一棵树，debug → release）

| 项 | debug | release | 变化 |
| --- | --- | --- | --- |
| `Image.gz` | 9.8 MiB | **7.8 MiB** | −20 % |
| `vmlinux` | 33 MiB | **24 MiB** | −27 % |
| `.text` | 13.71 MiB | **11.09 MiB** | −19 % |
| boot 镜像 | 11.0 MiB | **8.6 MiB** | −22 % |
| 模块树 | 32 MiB | **27 MiB** | −16 % |
| `/proc/kallsyms` | 135 038 行 | **52 813 行** | −61 % |
| `dynamic_debug/control` | 4091 条 | **0** | — |
| `available_tracers` | `function_graph function nop` | **（空）** | — |

### 3) 实测（B 机 `0x5b3ff93b`，`--write boot=out-gemini/gemini-boot-release.img`）

- `uname -r` = `7.3.5-gemini-g6febacdb8a52-rel`、`is-system-running=running`、0 failed、
  `/dev/{video0-3,gnss0,radio0}` 都在、背光 1023、DSI `dpms=On`、58 个模块加载。
- **启动时间没有变快**：同条件稳态 debug `2.196 s + 9.565 s = 11.761 s` vs
  release `2.101 s + 9.467 s = 11.569 s`（差 0.2 s，噪声级；之前看到的 14.6/15.6 s 是
  "刷机后首启"的假象，别当基线）。**收益在体积和攻击面，不在启动。**
- 内存同条件两次采样：debug 1368 MB / release 1272 MB（`Slab` 129.2 → 126.7 MB），
  差异在 page cache 与会话噪声内，不宜当省内存宣传。
- `gemini-suspend test 20` rc=0，醒后 `wlan0 192.168.88.184` 10 s 自愈；
  验收脚本干净启动 **129 OK / 1 WARN / 0 FAIL**（WARN = Hi-556 识别日志已滚出 journal）。

### 4) 两个踩到的坑（都已写进 fragment 注释）

1. **`merge_config.sh -m` 走的是 `alldefconfig`，`# CONFIG_X is not set` 是注释、不生效**，
   必须写 `CONFIG_X=n`。`patches/config/gemini-arch-linux-gemini.fragment` 里那 7 条
   "is not set" 之所以看起来对，只是因为那些符号默认就是 n。
2. **`SLUB_DEBUG` 关不掉**：`mm/Kconfig.debug` 里是 `bool "..." if EXPERT` + `default y`，
   `EXPERT=n` 时它不可见，`=n` / `scripts/config -d` / 再 `olddefconfig` 三种写法都会被改回 y
   （实测）。要关只能开 `CONFIG_EXPERT=y`，但那会翻出 279 个默认值（噪声大），
   而且 Arch 官方内核同样 `SLUB_DEBUG=y` —— 保留。

### 5) 已知问题（release 上跑 s2idle 后暴露，pre-existing）

`gemini-suspend test 20` 之后 journal 里会出现一条：

```
i2c i2c-0: Transfer while suspended
WARNING: drivers/i2c/i2c-core.h:57 at __i2c_transfer ... CPU#4: kworker/4:2
Workqueue: events bh_poll [battery_headroom]
  bq25890_get_chip_state ← __bq25890_handle_irq ← ... ← bq25890_power_supply_get_property
```

即 `battery_headroom` 的延迟轮询在 i2c-0 已挂起后仍去读充电器（不是 release 特有，
debug 版同样存在，只是没撞上）。修法：给 `drivers/cpufreq/battery-headroom.c` 加
`register_pm_notifier()` —— `PM_SUSPEND_PREPARE` 里 `cancel_delayed_work_sync()` + 置
`suspending` 标志（`bh_update()` 早退），`PM_POST_SUSPEND` 清标志并重新 arm。
代价：改内核 ⇒ 版本串变 ⇒ **两台都要重刷 boot + 重装模块**，所以留到下次一起做。

## 2026-11-19 晚：A1–A4 + A9 五项落地（两台已刷 `-rel`）

按用户"把 A1 到 A4、A9 这五项做了"的要求，一晚做完并全部实测。细节表在
`docs/OPTIMIZE-TODO-CN.md` **§45**，这里只记结论与判据：

| # | 项 | 结果 | 判据 |
| --- | --- | --- | --- |
| A2 | `battery_headroom` 挂起期轮询 | 内核提交 `050a4e82951c` + `patches/kernel-7.3.5/0040`（补丁 39→40） | 两台 `gemini-suspend test 20`：`grep -c "Transfer while suspended"` 醒后 **0**、rc=0、caps 不变 |
| A1 | release 内核变体进镜像 | `build.sh` stage 3 现在同时带 debug + `-rel` 两套模块与两个 boot 镜像；两台 `uname -r` = `7.3.5-gemini-g050a4e82951c-rel` | `/usr/lib/modules` 两个目录；`/boot/gemini-boot-release.img` 在；A 216 s / B 200 s |
| A3 | 开机 `ldconfig` 3.4 s | 新增 `etc/systemd/system/ldconfig.service.d/50-gemini.conf`（非触发条件） | `ConditionResult=no`、`blame` 里没有 ldconfig；稳态 **A 10.97 s / B 11.63 s** |
| A4 | `arch-x25-spflash` 尺寸 | `scripts/79` 默认沿用镜像大小、`@P29_SIZE@`/`@P29_SECTORS@` 占位符、`LC_ALL=C` 解析 | `resize2fs -P` = 6096 MiB（缩不动）已写进注释 |
| A9 | 58 GB 卡 FAT32 | B 的 59.7 GB 卡复测**不复现**（300 目录×3 文件 + 单目录 5000 文件 + 1 GiB 读写 34 MiB/s、md5 一致、fsck 干净） | 新增 `gemini-tfcard selftest [文件数] [MiB]`，B 上实跑 4.1 s 通过 |

构建与收尾：`make bootimg-gemini-release` 438 s；`make rootfs-kde REUSE=1
ROOTFS_REUSE_FORCE=1` **13m59s**；随后 `ROOTFS_UPDATE_BASE=1 make rootfs-repack`
刷新 `cache/rootfs-base-kde.{tar.zst,meta}`（下次 REUSE 不再需要 FORCE）；
`make manifest-check` 与 `make manifest-check-rootfs` 均一致 ✓。

**踩坑记录**：

1. `resize2fs` **不能搬数据块**：`-P` 报的"最小尺寸"就是 6096 MiB（≈原大小），
   想靠 `P29_SIZE=3G` 省 zip 体积从一开始就不可能。要更小的包只能重打文件系统
   （`mke2fs -d` 时就把数据摊紧），不是在 zip 脚本里缩。
2. `resize2fs`/`dumpe2fs` 的输出按 locale 走（本机中文），匹配英文串会静默拿到空值 → 必须 `LC_ALL=C`。
3. 条件单元的 `|` 前缀是**触发条件**：不满足也照跑；只有**不带 `|`** 的同名条件
   才会真正阻止启动（`systemctl show -p ConditionResult` 可当场验证）。
4. 刷完第一次开机 `ldconfig` 仍会跑一次（`/etc/.updated` 与 `systemd-update-done`
   的先后关系），第二次起才省——别把首启数字当回归。
5. `make rootfs-repack` **不带 DESKTOP**，会写成 `cache/rootfs-base-none.*`；
   要刷 kde 的增量基线得 `DESKTOP=kde ROOTFS_UPDATE_BASE=1 make rootfs-repack`
   （或像这次一样手工 `cp` + 按 `kver/desktop/desktops/*.sh/build.sh/lib.sh`
   的哈希重写 `.meta`）。

## 2026-11-24 晚：同步 ixoo（`8016e423..2392da9a`，171 个提交）——采纳两项电量/充电修复

`git fetch --filter=blob:none origin main`（本地工作树还停在 `7c3fcd37`，看新内容一律
`git show origin/main:<path>`）：**171 个提交里 167 个是 `cpuidle:`**（D5m → D6h/D7a 的 SODI
深睡实验），非 cpuidle 只有 4 个。逐条评估见 `docs/IXOO-REFERENCE-CN.md` §8，结论：

| 项 | 处置 |
| --- | --- |
| 0853 电量计：插着充电器时不用上电 OCV | **采纳**（内核补丁 `patches/kernel-7.3.5/0042`） |
| station init：`battery-headroom` 的 `fallback_ua=1000000` | **采纳**（`etc/modprobe.d/50-battery-headroom.conf`） |
| `cpu:` 两个提交（image 138 断电复盘、谁关了 A72 flag） | 只作事实记录（`IXOO-REFERENCE-CN.md` §8.3） |
| 键盘扩展器 EINT 父中断 `5-005b`（EINT 10，电平）/ 触摸屏 `3-0062`（EINT 8，边沿） | 事实记录，我们 DTS 与之一致 |
| cpuidle 167 个 + proposals 0832-0852/0854 | **继续挂起**（D6g 首次记录到"按键从 power-down 入口唤醒 CPU0"，但仍无产品化状态） |

### 为什么这两条值得拿

1. **0853**：`mt6351_fg_pwron_anchor()` 原来只信"上电 OCV 与实测端电压差 ≤300 mV"这一道闸门
   （本机 `0x0e2a` 曾读到 3.62 V 而电池 4.29 V）。但插着充电器开机的采样是**带 I×R 的、
   根本不是静置电压**：他们实测带载断电后几秒插线上电读到 3.566 V → 1 % → UPower 判临界关机；
   充电中开机读到 35 %（实际约 10 %）。3.566 V 与真实值只差一百多毫伏，原来的闸门拦不住。
   现在先读 PMIC 的 `CHR_CON0` `0x0f78` bit5 `RGS_CHRDET`（与 `mt6351-usb-type.c` 同一个位），
   有充电器就跳过，日志 `charger present: start-up OCV not used`。
2. **`fallback_ua=1000000`**：电量计开机要 11-20 s 才报第一次 `CURRENT_MAX`，`fallback_ua=0`
   （默认）意味着这段窗口不限频 —— 本机 2026-11-11"低电量开机十几秒一重启"正是它。
   `gemini-power-guard`（250 ms 看电压）只能兜住已经掉下去的那一半。

### 验证

- `make rootfs-kde REUSE=1` **4m17s**（内核增量 17 s，模块编译 0 警告）：镜像里
  `.../7.3.5-gemini/kernel/drivers/power/supply/mt6351-fuel-gauge.ko` 含
  `charger present: start-up OCV not used`，`/etc/modprobe.d/50-battery-headroom.conf` 带
  `fallback_ua=1000000`；
- `patches/kernel-7.3.5/` 现在 **42 个**补丁，"vanilla v7.3.5 + 全部 am" 得到的树与
  `sources/linux-gemini` 的 master **逐字节相同**（`git diff master | wc -l` = 0，退出码 0）；
- `make manifest-check` / `manifest-check-rootfs` / `check-image-ownership.sh` 全过；
- 版本串仍是 `7.3.5-gemini`（2026-11-24 起默认不带提交号），所以**这次刷机不需要重装模块**，
  只要 `--write boot=… --write linux=…` 成对刷一次即可。

## 2026-11-25：滚到 v7.3.6 + CPU 指令集优化 + KDE 电源管理接管

### 一、stable v7.3.6

`sources/linux-gemini` 从 v7.3.5 rebase 到 vanilla **v7.3.6**
（`base-736` = `7a6845e5066577…`，tarball sha256 `8183d475…`，与 kernel.org 的
`sha256sums.asc` 一致）。上游这版动了 2508 个文件、我们 delta 涉及 1057 个，
重迭 21 个；19 个自动合上，冲突只有 4 个文件、全在 `0001`
（panfrost 的 `panfrost_gpu_power_on`/`panfrost_device_reset` 被上游改成 `void`，
我们的 `panfrost_gpu_prepare_power_on()` 钩子保留在 soft_reset 之前；
`mt6797-afe-clk.c` 是 delta 里纯错误标签重命名，取上游）。
完整步骤/坑见 `docs/KERNEL-7.3.6-PORT-CN.md`，补丁导出在 `patches/kernel-7.3.6/`（42 个）。

**关键坑**：prep 树是 `git init` 出来的无关历史，必须
`git rebase --onto base-736 base-735 master`；写成 `git rebase base-736 master`
会把 vanilla 的 7.3.4/7.3.5 提交重放一遍，几百个文件 add/add 冲突。

### 二、CPU 指令集优化（按评估结论只做真正有收益的三处）

评估：两簇都是 ARMv8.0-A（A53×8 + A72×2），**没有** ARMv8.2 的 SVE/dotprod/fp16，
所以能加的只有基线之上大家都支持的 **CRC + Crypto**（crc32/crc32c、aes、sha1/sha2、pmull）；
`-mcpu=cortex-a72` 对 A53 会生成不最优的调度，且需 per-cluster 编译，收益/复杂度比不划算。

1. **内核 -O2**：`patches/config/gemini-arch-linux-gemini.fragment` 把
   `CONFIG_CC_OPTIMIZE_FOR_SIZE`（厂商 defconfig 的选择）改成
   `CONFIG_CC_OPTIMIZE_FOR_PERFORMANCE`。注意 `merge_config.sh` 只认 `CONFIG_X=n`，
   写 `# CONFIG_X is not set` 是空操作（第一次就这么白改了）。
   顺带记一笔：`patches/config/gemini.fragment` 是 **vanilla 目标**用的另一份配置，
   gemini 目标读的是 `gemini-arch-linux-gemini.fragment`。
2. **我们自己的 C 工具**：`scripts/rootfs/build.sh` 里 TouchpadEmulator（`CC="gcc -O2
   -march=armv8-a+crc+crypto"`，上游 Makefile 只有 `CC ?= gcc`，从 CC 带参数最稳）、
   fmtools 的 `fm`/`fmscan`、`gemini-fm-audio`、`tools/device/*.c`（lid-state /
   input-activity / power-guard / lid-watch / gnss-nmea / scale-guard）全部加
   `-march=armv8-a+crc+crypto`。
3. **本地编译（yay/makepkg）**：`/etc/makepkg.conf` 的 `CFLAGS` 由
   `-march=armv8-a` 改成 `-march=armv8-a+crc+crypto`。这是**包内文件**，升级 `pacman`
   包会被覆盖，所以走既有机制：`gemini-image-patches` 新增 `patch_makepkg_flags`，
   `90-gemini-image-patches.hook` 的 Target 加 `pacman`，清单已登记。

不改的部分（记下来免得反复评估）：系统里 800 多个包仍是 ALARM 的通用 `-march`，
要全局开得自建仓库或全量重编，收益只在少数热点（zstd/aes-gcm/ffmpeg 的 crc 类循环），
代价是构建时间翻倍 + 失去二进制缓存；LTO 同理（`OPTIONS` 里 `!lto` 保持）。

### 三、KDE 电源管理接管（`gemini-power-bridge`）

需求：KDE「系统设置 → 电源管理 / 屏幕锁定」应该是**控制面板**，
但执行必须是我们的程序（PowerDevil 的 DPMS 关屏会让 mtk-drm 的 DSI 面板冻在最后一帧，
裸 `systemctl suspend` 在这台机器上会 EBUSY / 醒不回来）。

新的分工：

| KCM 里的项 | 谁执行 | 怎么接到我们这边 |
| --- | --- | --- |
| 关闭显示器（超时） | `gemini-idle-dim` | bridge 每 5 s 写 `/run/gemini-power.policy` 的 `BLANK_SECS` = KCM 超时 **−5 s**，先把背光写 0；等 PowerDevil 真去 DPMS 关时屏幕已经黑了，冻帧看不见 |
| 调暗显示器 | PowerDevil 自己 | 只写背光，安全；不重复做 |
| 自动挂起 | `gemini-suspend` | PowerDevil→logind→`systemd-suspend.service`，其 `ExecStart` 被 drop-in 换成 `gemini-suspend enter 1800`（mtu3 每轮解绑、RTC 唤醒、醒后补背光/usb0/WiFi/FM） |
| 合盖时 | `gemini-lid-power` | bridge 把 KCM 的值记到 `/var/lib/gemini/power-lid-action` + `/run/gemini-power.lid-action`，并**删掉** KDE 那份 `LidAction`（否则两套逻辑各动作一次）；1/2=休眠、4=锁定、5=关屏、0=只黑屏 |
| 自动锁定 | kscreenlocker | 不改它的配置；bridge 在有真实输入时调 `ScreenSaver.SimulateUserActivity`（keyd/TouchpadEmulator 抓走了设备，KWin 看不到按键，否则打字时会被锁屏） |

- 镜像 `/etc/xdg/powerdevilrc` 从"全部不动作"改成 KDE 合理默认：AC 调暗 300 s / 关屏
  600 s、电池 120 s / 300 s、自动挂起从不、`LidAction=0`（合盖由我们执行，
  KCM 里选了值才会被中和并翻译）。`gemini-config` →「系统服务 → KDE 电源联动」
  （`kdepm`，默认开）可整套关掉，回到 `idle-dim.conf` / `lid-power.conf`。
- 兜底：bridge 还看 `card*-DSI-1/dpms`，发现"DPMS 关了但背光还亮"（手动点了关闭显示器）
  就切回 `On`，避免冻帧。
- 文件：`usr/local/bin/gemini-power-bridge`、`etc/gemini/power-bridge.conf`、
  `gemini-power-bridge.service`、`systemd-suspend.service.d/50-gemini.conf`；
  `gemini-idle-dim` 的阈值、`gemini-lid-power` 的合盖判定都改成读 bridge 的运行时文件。
- 验证方式（不需要真人）：`gemini-power-bridge status` 看解出来的策略；
  改 KCM 里"关闭显示器=1 分钟"后 `cat /run/gemini-power.policy` 应出现 `BLANK_SECS=55`；
  `systemctl suspend` 后 `journalctl -b -t gemini-suspend` 应出现我们的休眠日志
  （而不是 `systemd-sleep` 的 EBUSY）。

## 2026-11-25：B 机刷入 v7.3.6 + KDE 电源联动上机验证（三处真货 bug）

B（`0x5b3ff93b`，`192.168.88.184`）先用 `--write boot --write linux` 一次刷完
（186 s），`uname -r` = `7.3.6-gemini`、`running`、0 failed、验收 127 OK / 3 WARN / 0 FAIL。
随后在真机上把「KDE 电源管理 → 我们的执行器」这条链路整条跑通，过程中修掉三处只在
真机才暴露的问题：

### 1. `suspend.target` / `sleep.target` 被镜像屏蔽（KDE「挂起会话」因此完全无效）
- 现象：`systemctl suspend` 被 logind 直接拒：
  `Unit suspend.target is masked, refusing operation`；解掉 suspend 之后又冒出
  `Unit sleep.target is masked.`（logind 是先拉起 `sleep.target`，再经 `suspend.target`
  进 `systemd-suspend.service`）。
- 后果：我们的 `systemd-suspend.service.d/50-gemini.conf`（→ `gemini-suspend enter 1800`）
  永远轮不到，KCM 里选"挂起会话"什么都不发生。
- 来源：`out-gemini/rootfs/etc/systemd/system/{sleep,suspend}.target → /dev/null`，日期
  10-27，是当年"suspend 不可用"时的手工 mask，混进了 REUSE 基线 tar，所以每次增量构建
  都会带回来。`scripts/`、`rootfs/` 里都没有生成它的代码。
- 修法：`scripts/rootfs/build.sh` 的清理阶段加一段显式解除
  （`suspend.target` / `sleep.target` / `suspend-then-hibernate.target`），
  **`hibernate.target` 继续屏蔽**——这颗 SoC 只有 PSCI s2idle，`mem` 会挂死。
- 实测（20 s RTC 覆盖）：`PM: suspend entry (s2idle)` → 20 s 后 `PM: suspend exit`，
  `gemini-suspend` 依次重绑 mtu3、重探 fusb301、补回 usb0 地址、打印醒后自检，
  `state=ok`、wlan0 地址不变、背光回 1023。KDE 自动挂起走的也是这条路。

### 2. `gemini-idle-dim` 开机就算出"空闲 14 天"（没有 RTC 备电 + 时钟跳变）
- 现象：刚开机 `gemini-idle-dim status` 打印 `输入活动 : 1218685s 前`。
- 根因：开机时系统时钟落后两周（journal 里是 11-10），循环把那个旧 epoch 写进
  `/run/gemini-idle-dim.last`；随后 `gemini-time-sync` 把时钟往前跳两周，"空闲"立刻变成
  两周 → 只要 `BLANK_SECS > 0` 就会一开机就熄屏。
- 修法：新增 `sane_idle()`——`$LAST` 非法 / 在未来 / 距今 > 6 小时，一律视为"刚有活动"
  并把 `$LAST` 校准到当前。`one_round()`、`loop()`、`status` 全部走它。

### 3. 只看 `~/.config/powerdevilrc` → 新机器"全是 0"
- 现象：镜像里 `/etc/xdg/powerdevilrc` 已经是 300/600，可 bridge 生成
  `DIM_SECS=0 BLANK_SECS=0`。
- 根因：KDE 的配置是"系统默认 + 用户覆盖"两层，bridge 只读了用户那份；机器上没有
  用户文件时读到的就是空。
- 修法：`pd_val()` / `ks_val()` 按键回退到 `/etc/xdg/powerdevilrc` /
  `/etc/xdg/kscreenlockerrc`（路径可用 `GEMINI_PD_SYS` / `GEMINI_KS_SYS` 覆盖，便于主机自测）。
  另外把两个 `WhenIdle` 布尔的门控从 `cfg_true` 换成 `cfg_not_false`：键不存在时按 KDE
  默认（true）算，只有显式 `false` 才算用户关掉——KCM 有时只写超时、不写布尔。
- 实测（B 机）：无用户配置 → `DIM 300 / BLANK 595`；用 `kwriteconfig6` 模拟 KCM 改成
  20 s/40 s → `DIM 20 / BLANK 35`；空闲 83 s 时背光 `1023 → 0`，写一个字节进
  `/run/gemini-idle-dim.pipe` 立刻恢复 1023。

验证命令（都在设备上）：
```bash
cat /run/gemini-power.policy          # SOURCE=kde / PROFILE / DIM_SECS / BLANK_SECS / LID_ACTION
/usr/local/bin/gemini-power-bridge status
/usr/local/bin/gemini-idle-dim status | head -3
systemctl show systemd-suspend.service -p ExecStart   # → gemini-suspend enter 1800
journalctl -b -k | grep -E "PM: suspend (entry|exit)"
```

## 2026-11-25：A/B 两份优化清单落地（WiFi 保留 phy、电量计计数电量、托盘合并、启动再挤几秒）

用户的要求是"把 A 和 B 的所有事项都做了再刷入"。A 是我们自己这几天的实测清单，
B 来自上游 ixoo `2392da9a..ac53e6ef`（74 个提交，见 `docs/IXOO-REFERENCE-CN.md` §9）。

### A1 microSD 档位：同一张卡不再每次开重量 128 MiB

`gemini-sd-speed` 原来每次开机 `apply` 都会在后台 dd 128 MiB 测速（慢卡 20 s、好卡 3.5 s），
而结论按卡身份存在 `/var/lib/gemini/sd-speed.result` 里。现在加了
`cached_speed()` / `cached_valid()`：**卡身份和档位都没变就直接用上次的结论**，
要重测仍然 `gemini-sd-speed test`。

unbind/bind 那一步（约 2.5 s）**故意保留**：内核模块参数 `sd_speed_mode` 的默认值仍是保守的
`hs50`（`mtk_sd` 是内建的，没有 `.ko`、没有 initstate，`modprobe.d` 改不了），
要按结论设上限只能重扫一次卡。所以省下的是"耗时的测速"，不是"重扫"。

实测（B 机）：服务整体 6.38 s → 0.4 s 左右；`journalctl -u gemini-sd-speed` 里
出现"用上次的结论"。

### A2 cpufreq：不再为等 A72 轮询一秒一次，也不再把 A72 落下

`gemini-cpufreq.service` 是 `After=basic.target` 的 oneshot，开机时它要等 `policy8`
（A72 的 cpufreq 策略，要等 `gemini-a72-online` 用 PSCI 把 cpu8/9 拉起来，约 5–6 s）。
原来的做法是**每秒 fork 一次 `policies | wc -l`** 一直等到 120 s。

现在：先对**已经存在**的 policy 立刻应用档位（A53 立即可用），`policy8` 还没出现时
用 `systemd-run --on-active=8 --unit=gemini-cpufreq-a72` 排一次补应用
（用 systemd-run 而不是 `&`，否则会被 oneshot 的 cgroup 一起杀掉）。

### A3 ldconfig 直接关掉

`ldconfig.service` 的上游条件 `ConditionNeedsUpdate=|/etc` 里那个 `|` 是"触发条件"，
**不满足也照跑**，于是每次开机白扫 137 个 `/usr/lib/*`（eMMC 上 3.4 s，正好在
local-fs → sysinit → basic 的关键链上）。而且它到底跑不跑取决于 `/etc` 与 `/usr` 的
mtime（overlay `cp -a` 会把这带进镜像），同一份配置在不同次构建里时有时无 ——
B 机 11-25 一次开机扫了 3.5 s，另一次是 skipped。

drop-in 现在把 `ExecStart=` 清空后写 `/bin/true`：单元照常"成功"，`systemd-update-done`
照常写 `/etc/.updated`，缓存不会过期（pacman/libalpm 每次事务后自己调 `ldconfig`）。

### A4 两个托盘合并成一个进程

FM 与 GPS 两个托盘各是一个 `python3` + GObject 进程（实测 RSS 48 MB + 40 MB，PSS ~56 MB）。
现在两个模块都改成 `setup(bus=None, suffix="", loop=None)`：由新的 `gemini-tray`
统一建**一个** `Gio` 会话总线、**一个** `GLib.MainLoop`，再把各自的对象路径
（`SNI_PATH` / `MENU_PATH`）加上 `-fm` / `-gnss` 后缀注册进去 ——
同一条连接上不能有两个 `/StatusNotifierItem`，加了后缀就互不干扰。
一个模块 import 失败只记日志，不影响另一个。

自启条目换成 `desktop-configs/kde/autostart/gemini-tray.desktop`；
`scripts/rootfs/build.sh` 里显式删掉旧的两个条目（REUSE 构建只覆盖不删除，
留着就会再起两个独立托盘）。

### B1 电量计：计数电量跨短时间关机（上游 0858 + 我们自己的用户态）

内核补丁直接套上游 0858（`counted_charge_uah` 读写属性；插着充电器拒写 `-EBUSY`、
超过满充 `-ERANGE`、上电 OCV 比写入值高一个满充的 10 % 以上 `-ESTALE`）。

用户态 `gemini-fg-keep`：
- `gemini-fg-keep-save.service`（`Before=shutdown.target reboot.target`）关机前 save；
- `gemini-fg-keep-restore.service` 开机 restore（最多等 15 s 让驱动 probe 完）；
- 我们再加一道闸：关机时间超过 `MAX_AGE`（默认 6 h）或时钟明显不对（没有 RTC 备用电池，
  冷启动可能差几个月）就**不恢复**，宁可让驱动按电压自己算。

实测（B 机）：属性 `counted_charge_uah = 4055271`，`capacity=100 %`，`restore` 没有报错。

### B2 WiFi：固件重下时**不再销毁 phy**（上游 0866/0867 的机制，我们重写）

这是这次最有价值的一项。原来每次 HIF fault（s2idle 醒来几乎必有一次）都会
`unregister_netdev + wiphy_free` 再重建：**换一个 wlanN**、NetworkManager 整轮重连、
wpa_supplicant 的 wdev/ifindex 全丢、`systemd-rfkill` 还会把旧 phy 的状态套到新 phy 上。

实现（`radio.c` / `core.c`，约 90 行）：

- `mt6797_wifi_radio_halt()`：置 `halted`、carrier off、stop queue、flush/cancel 各 work、
  清 tx 队列、`cfg80211_disconnected` —— **不** unregister，netdev/wiphy 留着；
- `mt6797_wifi_radio_resume()`：只清"本次固件寿命"里的状态（连接、扫描、序列号、
  省电/CCMP 下发记录），保留 netdev 的 MAC（`mac_override` 派生的那个）；
- `scan`/`connect` 在 halted 时返回 `-EBUSY`，`ndo_open` 在 halted 时返回 0（上游 0870 的语义）；
- `core.c` 的 recovery 变成 halt → 重下固件 → resume，只有第一次启动才真正 register。

**真机踩到的一个坑（值得记）**：第一版 halt 里用 `dev_close()` 复用 ndo_stop，结果
wpa_supplicant 报 `supplicant interface state: completed -> interface_disabled`，
NetworkManager 这次激活以 `ip-config-unavailable` 失败，之后**一直停在 disconnected、
不会自己重连**（phy 保留的意义就没了）。改成"只做数据面收尾、netdev 保持 UP"之后，
NM 走的就是"AP 掉了"的常规重连路径。

实测（B 机，用 `/sys/kernel/debug/180f0000.wifi/hif_fault` 注入 `-125`）：

```
WLAN halted for a firmware restart; phy kept (wlan0)
WLAN firmware ready (WCIR 0x300279)
WLAN resumed on the kept phy (wlan0, 02:7a:32:bd:bf:2c)
WLAN restarted after HIF fault (restart 1)
```

`wlan0` 名字、MAC、IPv4（192.168.88.184）都没变，`nmcli` 自己回到 `100 (connected)`，
`restarts=2 failures=0`。两次注入之间隔 35 s 都能干净恢复。

⚠️ **不要连着注入两次**：第二次打在"正在重下固件"的窗口里 → `-110`（下载超时）→
紧接着 `-108 ESHUTDOWN` → 只能重启（这是这颗 CONSYS 的既有行为，不是本次改动引入的）。
故障时 U 口 gadget 还能用（走 `10.15.20.83`），所以远程救得回来。

### B3 掩掉 systemd-rfkill

`scripts/rootfs/build.sh` 把 `systemd-rfkill.service` / `.socket` 掩成 `/dev/null`
（上游 gemini-base 70 的做法）。它 5 s 后写盘、再来时把旧 phy 的 block 套到新 phy 上，
而且会和我们 `state.conf` 的 wifi 开关互相打架。代价：rfkill 的软件 block 不再跨重启保留。

### B4 没做的两项（附理由）

- **0872「静默链路上挂住 WLAN 中断」**：我们的 IRQ 同时送命令响应
  （`mt6797_wifi_hif_wait_event` 的等待截止是几百毫秒到 1.5 s），挂 1 s 会把一次慢命令
  变成链路故障。收益只是空闲中断/CPU（我们没有 SODI，省的不是深睡电流），风险不对等。
- **arch-root 72/73「挂起前把 CPU 弄回来」**：他们那条 22–41 s 卡顿来自 SODI
  （全系统只剩一个 CPU 在线 + 深睡程序），我们的 s2idle 根本不下线 CPU，
  实测 4 轮悬起/唤醒都没有卡顿。等真用上 SODI 再回来抄 sleep hook。

### 顺带修的

`gemini-idle-dim` 的"上次输入时间"在开机时可能是个陈旧值：没有 RTC 备用电池，
开机系统时钟比上次记录的时间落后十几天，`/run/gemini-idle-dim.last` 一写下去，
`gemini-time-sync` 一跳时间，"空闲"就变成十几天 → 一开机就熄屏。
新增 `sane_idle()`：`LAST<=0`、`LAST>now`、或 `now-LAST>6 h` 时把 LAST 重置成 now。

**`wpctl set-volume` 会把 `Headphone Volume` 写回 0,0**（2026-11-16 那次"用
`alsactl restore -f route-*.state` 加速"留下的副作用）：`apply_state()` 在 restore 之后会
用 `wpctl set-volume @DEFAULT_AUDIO_SINK@ <原音量>` 保住用户音量，而这一步会让
WirePlumber/ACP 按自己的 collection 重写 codec 控件 —— 没插耳机时把那条通路的
`Headphone Volume` 写回 0（0 = -10 dB，插上耳机几乎没声）。实测：restore 后 18,18 →
一次 `wpctl set-volume` 之后 0,0。修法是 wpctl 之后按 state 文件里的值再 cset 一次；
`gemini-audio verify` 现在那条是 ✓。

`gemini-power-bridge` 的 KCM 读取补上"用户文件缺键就回退 `/etc/xdg/powerdevilrc`"，
并把 `DimDisplayWhenIdle` / `TurnOffDisplayWhenIdle` 的判据改成"显式 false 才算关"
（KDE 默认是 true，键不在文件里不代表用户关掉了它）。

## 2026-11-25 下午：第二轮 7 项（sd-speed / cpufreq / ldconfig / 托盘 / 磁盘传感器 / mtune 结论 / fg-keep udev）

用户"把一里面的 7 条都做了"这一轮的结论与实测（细节表在 `docs/OPTIMIZE-TODO-CN.md` §47）：

| 项 | 改动 | 真机结果（B） |
| --- | --- | --- |
| `gemini-sd-speed` | 同卡同档位直接用上次结论（不再要求"档位没变"——开机必然 rebind） | 服务 **6.38 s → 0.00 s**；rebind ~2.5 s 按设计保留 |
| `gemini-cpufreq` | A53 立刻应用，A72 policy 由 `systemd-run --on-active=8` 补 | 不再阻塞 5.6 s（本来也不在关键链上） |
| `ldconfig.service` | `ExecStart=` + `/bin/true`（11-19 的 `ConditionNeedsUpdate=` 是**触发**条件，假修） | 3.507 s → 0 |
| 托盘 | FM+GNSS 合并成 `gemini-tray`，一个解释器 | 88 MB → **39 MB** |
| 磁盘传感器 | udev 规则给 `LABEL=GEMINIROOT` 豁免 `UDISKS_IGNORE` | `HintIgnore: true → false`，系统监视器有磁盘数据 |
| `-mtune=cortex-a72` | **不采用**（实测 A53 上 memcpy −57%、fmac −43%） | `+crc+crypto` 保留：CRC 444 → 1593 MB/s（3.6×） |
| `gemini-fg-keep` | restore 改由 udev `power_supply battery:add` 拉起；加 `.done` 幂等；新增 15 min 保存 timer | 插充电器时按设计跳过（内核 EBUSY），关机保存验证过 |

顺带交付的新工具 **`tools/overlay-push.sh` / `make overlay-push IP=…`**：改一行脚本不必再
"4 min 构建 + 3 min 刷 6 GB"，只把 overlay 的差异推给设备、修权限、`daemon-reload` 并重启
受影响单元（实测把 7 个文件的改动在几秒内落地，然后才做镜像固化）。白名单外的东西
（`/etc/hosts`、`~/.config/kwinoutputconfig.json` 这类会被运行时改写的）一律不推。

期间修掉两个自己的 bug：ssh 在推送循环里吃掉 here-string 的剩余清单（表现为"报告同步 N 项、
只写了第一项"）→ 加 `ssh -n`，喂脚本给远端 bash 时另用不带 `-n` 的函数；`fg-keep` 拿 shell
的 `$?` 去判 EBUSY/ESTALE（重定向失败一律是 1）→ 改成先看 `charger/online` 与当前计数自己判断。

## 2026-11-25 晚：把 p28（原厂 cache 分区 432 MiB）做成 pacman 包缓存

起因：`lsblk` 里 33 个分区看着浪费。结论是**不删任何分区**（改 GPT 风险远大于收益，
除 p29 外总共才 0.8 GB），但 p28 这个原厂 Android 的 `cache` 分区我们完全没用，正好给
`/var/cache/pacman/pkg`。

- **为什么是包缓存**：它是"留着有用（离线重装/回滚、升级少下流量），删了无害"的目录，
  而且只有一个消费者，占用永远可预期。432 MiB 装不下 834 个包的全部历史（约 1.5–1.8 GB），
  所以按"最近下载的最值钱"裁剪：先删非当前安装版本，不够才删当前版本，都从最旧的删起。
- **格式化参数是为这个尺寸挑的**（实测可用空间）：默认 `mkfs.ext4` 只有 395 MiB，
  `-m 0` → 401、`-b 4096` → 413、`-J size=4`（默认 64 MiB 日志在这个尺寸上太浪费）→ 420、
  `-i 32768`（13824 个 inode 够放几千个包）→ **423 MiB**。
- **三道边界**（`/etc/gemini/pkg-cache.conf`）：稳态 `TARGET_MB=340`（≈80%）、
  硬上限 `HARD_MB=390`（≈92%，只在下载过程中短暂出现）、事务前空余 `FREE_MIN_MB=220`
  （aarch64 上 plasma/qt 大升级的下载量常见 150–220 MiB，不留够会下到一半 ENOSPC）。
- **落地件**：`var-cache-pacman-pkg.mount`（`ConditionPathExists=/dev/disk/by-label/geminipkg`，
  p28 没格式化时被跳过、缓存自动退回根分区，开机不会多出 failed 单元）、
  `95-gemini-pkg-cache.hook`（PreTransaction 用 `--headroom` 腾地方，PostTransaction 裁到预算）、
  `gemini-pkg-cache-trim.timer`（每周兜底，管手工 `pacman -Sw`）、
  `gemini-pkg-cache`（`status|trim|format|mount|umount`）。
- **真机验证（B）**：格式化后 `df` 424M；真实 `pacman -Sw tree` 落到 p28；
  造 400 MiB 假包 → `trim` 从 391M 裁到 291M（删最旧的 1 个）；再造 4×90 MiB →
  `trim --headroom` 从 361M 腾到 91M（空余 301M）；重启后 mount 单元自动挂上、
  0 failed；**刷 rootfs（只写 p29）后 p28 与缓存内容原样保留**。
- 顺带发现：构建机自己的 `/var/cache/pacman/pkg` **24 GB**（`du` 实测；`df` 报的
  274262 MiB 是整块 btrfs 的数字，别拿它当目录占用）。当天做了宿主机清理：
  `paccache -rk1` 删 4126 个旧包（18.1 GiB）+ `-ruk0` 再删 10 个未安装版本（230 MiB）
  → 24 G 降到 5.4 G；`~/.cache` 6.0 G → 298 M（yay/Edge/JetBrains/pip/drkonqi/go-build/arduino）；
  `~/.local/share/baloo` 8.5 G（索引早关，死数据）；`images/` 里 11-01 的旧 Kali/rootfs 快照
  与 `gemini-images-1109`、`arch-return` 两份整盘快照；`out/spft-flash`、`out-kali/spft-flash`
  各留 0 份（镜像本体在 `out-gemini/`、`out-kali/`）；`out-gemini/gemini-rootfs.tar.zst` 与
  `cache/rootfs-base-kde.tar.zst` md5 相同 → 改硬链接省 1.5 G。
  根分区 **268 G → 169 G**（可用 683 G → 782 G）。

## 2026-11-26 凌晨：自编译 LK 第一次启动成功（Android 8 线）+ 显示仍卡

用户目标一直是「自编译一个带启动菜单的 LK」。之前卡了三周（Android 7 线 `dguidipc/gemini-lk`
编出来的镜像黑屏 + 固定周期复位，见 `docs/LK-CN.md` §7）。今晚定位到根因并绕过：

- **根因**：厂商 preloader 是 **Android 8 BSP** —— mblock v2（`mblock_magic`/`mblock_version`/
  `mblock_sanity_check`/`reserved_num` 这些串只在 v2 里有）+ `BOOT_ARGUMENT` 里
  `dram_rank_size[4]` 从 `u32` 变 `u64`。Android 7 线是 mblock v1（`mblock_info_t` 3076 B vs
  22544 B），结构错位 → 读 boot_reason/part_info 全错 → 黑屏。厂商镜像里还有
  `K97V1_64_BSP` 字符串，说明这块板在 Android 8 里就叫 `k97v1_64_bsp`。
- **做法**：改用 `dguidipc/gemini-lk-android8` + target `k97v1_64_bsp`（其 `project/*.mk` 与
  Gemini 的 `aeon6797_6m_n.mk` 几乎逐行一致），`make lk-a8`（`scripts/91-build-gemini-lk-a8.sh`）。
- **结果**：把 `platform_init()` 里的显示/security/bat_init/rtc 等段 `#if 0` 掉、并把
  `boot_linux_fdt()` 的 `target_atag_videolfb` 也关掉之后，**LK 完整跑到 `boot_linux()`，
  内核正常启动**（用户听到 35 个振动标记全过；设备 `uname -r` 7.3.6-gemini、running、
  p20 头部 `8816 8858 a475 0500`）。可刷回镜像存进仓库
  `prebuilt/lk-a8/BOOT-WORKING-lk.img`（md5 `3d65bd62449157291fde601de4d6a58a`）。
- **剩下唯一的活**：LK 自己的显示/背光会卡死（启动菜单要画字）。已用「63 s 看门狗 + 主机侧
  测 preloader 周期」的客观判据确认：`mt_disp_init()`/`fill_rect`/`update` 都执行完，
  死在之后的 `mt65xx_backlight_on()`（`led_mode 5` → `disp_bls_set_backlight` → `ddp_pwm.c`）
  或 `drv_video_init()`。用户要求今天先收工，B 机已刷回原厂 LK
  （p20 md5 `75652d0f51df0649394c2813bce9c3db`，`running`）。
- 细节（证据链、探针方法论、下次实验步骤）全在 **`docs/LK-A8-PORT-CN.md`**；
  探针也教会一条纪律：振动计数不可靠（9/12/17/20/21 都误报过），
  停顿结构 + 看门狗周期才是判据。

## 2026-11-26 下午：把 LK 显示崩溃点逼进 `disp_lcm_probe()`

上午那条「`mt_disp_init`/`fill_rect`/`update` 都执行完、死在背光或 fbcon」的结论**是错的**
—— 它是靠振动计数（8 声）推出来的。下午改用**看门狗周期判据**（客观、不用人数声）重做，
区间一路收紧到 `disp_lcm_probe()` 内部：

| 探针放在 | preloader 周期 | 结论 |
| --- | --- | --- |
| `platform_init()` 第一行（基线） | **65.1 s** | 判据机制可靠 |
| `mt_disp_update()` 之后 | 23.1 s | 没到 → 显示块里就崩了 |
| `if (!g_fb_base)` 里 | 23.0 s | `mblock_reserve_ext()` 成功 |
| `primary_display_init()` 之后 | 23.1 s | 没到 → 崩在它内部 |
| `dpmgr_init()` 之后 | **65.3 s** | 到了 |
| `disp_lcm_probe()` 之后 | 23.0 s | 没到 → 崩在 probe 里 |
| `_display_interface_path_init()` 之后 | **65.2 s** | 到了 |

判据：`gemini_hang_long()`（`mtk_wdt_set_time_out_value(31)` + 忙等）→ 到了就 31 s 超时
（实测周期 65 s），没到就是 `mtk_wdt_init()` 的 10 s 超时（周期 23 s）。

顺手排除两条：`CFG_DISPLAY_*` 宏在 `primary_display_init()` 之前求值（改常量仍 23 s，
但作为隐患保留常量版）；背光加上/去掉都一样（根本没执行到）。

**下次从这里开始**：在 `disp_lcm.c` 的 `if (lcm_drv->init_power) { lcm_drv->init_power(); }`
之后放同一个探针 —— 65 s 就是 `compare_id()` 的问题，23 s 就是 `init_power()` 的问题。
若是 `compare_id()`，可以先做「单 LCM 变体」（`_lcm_count()==1` 会让 probe 跳过
path init / init_power / compare_id）来验证后面的 fbcon/背光，再回头修 DSI 读通道。

另外 `--exp37` 改成**编译期开关**（`GEMINI_LK_NO_DISPLAY`，脚本只追加一行 `DEFINES`），
不再用「逐行注释」那种脆弱的文本手术；产物 358,320 B、头部 `8816 8858 a475 0500`，
与已验证的 `prebuilt/lk-a8/BOOT-WORKING-lk.img` 同大小同 dsize（字节不同，未实机验证）。
B 机已刷回原厂 LK（p20 md5 `75652d0f51df0649394c2813bce9c3db`），按用户要求收工。

## 2026-11-27 深夜：FM/GPS 托盘图标从面板消失（合并托盘的三个坑）

用户报「FM 和 GPS 的底部快捷开关没了」。D-Bus 里 `org.kde.StatusNotifierWatcher`
的 `RegisteredStatusNotifierItems` **列着它们**（`...-<pid>-1_fm/StatusNotifierItem`），
但面板上什么都不画 —— 三个独立原因，都是 2026-11-25 合并托盘时引入的：

1. **bus name 不合 SNI 规范**：合并时为了区分两个图标拼成
   `org.kde.StatusNotifierItem-<pid>-1_fm`。watcher 只校验有没有 owner 所以照收，
   但 systemtray 用正则解析 pid 决定归属，失败就**静默丢弃**。改成 `-<pid>-1` / `-<pid>-2`
   （`gemini-tray` 给每个模块设 `BUS_ID`）。
2. **`Gio.bus_get_sync()` 是单例连接**：第二个图标再注册 `/StatusNotifierItem` 抛
   `An object is already exported for the interface org.kde.StatusNotifierItem at
   /StatusNotifierItem`，`gemini-tray` 只记 stderr 就跳过 → GPS 图标压根没起来。
   改用 `Gio.dbus_address_get_for_bus_sync()` + `Gio.DBusConnection.new_for_address_sync()`
   各开一条真连接（同进程同主循环，省内存不变）。
3. **`IconName` 空 = 不画**：GNSS 原按 11-07 的"IconName 非空时 Plasma 忽略 IconPixmap"
   把 IconName 置空只发 pixmap；2026-11-27 复测：**IconName 为空时 Plasma 6.8 完全不画**
   （连 pixmap 都不用）。改成始终给非空 IconName，pixmap 只作兜底。

实测（B 机）：面板上 FM 文字图标 + 十字准星 GPS 图标都回来了。

**排查干扰项（记一笔，别再上当）**：背光 0 / `card0-DSI-1/dpms` = Off 之后 KWin
不再出帧，`spectacle` 截到的是**最后一帧**（面板时钟停住不走），很容易误判成
"合成器冻结"。恢复要 `kscreen-doctor --dpms on` + 写 `brightness=1023`
（只发 `SimulateUserActivity` 不够）。

## 2026-12-05：U-Boot 换上游原版 + extlinux `/chosen` 回放补丁（A 机启动 11 s）

**背景**：U-Boot 从"自己的 4 文件 overlay 定制"改成直接用上游 `miromraz/u-boot`
（钉 `32c7ef6a`，`scripts/95-build-uboot-gemini.sh` 只做解包 + 应用 `patches/uboot/*.patch`
+ defconfig + make）。刷入 A 后启动变成 **3 分钟**，查出三层独立原因：

1. **extlinux/booti 路径丢掉 LK 的 `/chosen`**（真正的回归）：LK 把 efuse 校准只通过
   control FDT 的 `/chosen`（`atag,devinfo` 等 22 个属性）交给内核，`boot_android`
   有 `gemini_copy_lk_chosen()`，extlinux 路径没有 → `firmware:atag-devinfo`
   拿不到属性返回 `-ENODEV` → nvmem provider 不注册 → `dvfsp-handoff`/`i2c7`(DA9214)/
   `a72-power`/`cci`/`13040000.gpu`/`thermal` 全部 deferred。GPU 没有 devfreq，
   KWin 掉到 llvmpipe；`cpufreq-dt-order.service` 空等 90 s。
   **修法**：`patches/uboot/0001` 在 `arch/arm/mach-mediatek/mt6797/init.c` 的
   `ft_board_setup()` 里调 `gemini_copy_lk_chosen(blob, lk)`（跳过 `bootargs`/
   `linux,initrd-*`/`u-boot,version`，写失败只告警）。
2. **`cpufreq-dt-order.service` 的 90 s oneshot** 挂在 `multi-user` 关键链上：
   改 `Type=simple`（job 在 execve 即完成，90 轮等待在后台跑），timer `OnBootSec 50s→10s`。
3. **`var-cache-pacman-pkg.mount` 等 `geminipkg` 标签 90 s**：p28 实际 label 是原厂
   `cache`（`gemini-pkg-cache` 从没跑过 format）。`e2label /dev/mmcblk0p28 geminipkg`
   + `daemon-reload` 后正常挂载。`swapfile.swap` 是干扰项（手动 `swapon` 只要 0.014 s）。

**验证（A 机 192.168.88.137）**：把 `/boot/mt6797-gemini-pda.dtb` 恢复成原版
（md5 `21b11f18…`，不含 `atag,devinfo`）后刷 U-Boot 重启：`/proc/device-tree/chosen/`
里 22 个 LK 属性齐全（`atag,devinfo` 412 B / 103 words，末字 `0x64`），
`mt6797-atag-calibration0` 注册，deferred 只剩 4 个 modem 项，
cpufreq `boost/policy0/policy4/policy8`、GPU max 442.5 MHz、cpu8/9 在线、
KWin renderer `Mali-T880 MC4 (Panfrost)`、js fault 0，
`systemd-analyze` = **1.583 s kernel + 9.564 s userspace = 11.147 s**（multi-user 9.202 s），
running、0 failed。

**提交**：`8a76c0d`（U-Boot 重写 + 补丁 + cpufreq-dt-order + /boot 布局 + dts `&rtc`
+ `gemini-config` set -u 修复）。`make manifest-check` / `manifest-check-rootfs` 一致 ✓。
**B 机（序列号 `0x5b3ff93b`）2026-12-05 晚已刷同一份**：B 的 rootfs 是旧镜像
（`/boot` 只有 `Image.gz`/`gemini-boot.img`，没有 extlinux），所以刷前先补
`/boot/Image` + `initramfs.cpio.gz` + `mt6797-gemini-pda.dtb`（`21b11f18…`）+ `extlinux.conf`；
再 `--write boot=out-gemini/uboot/u-boot-gemini-boot.img --write boot2=out-gemini/gemini-boot.img`
（30 s）。验证：p22 md5 `4d4709ae…`、boot2 md5 `5ea78c5d…` 与本地一致，
`/chosen/atag,devinfo` 412 B、`u-boot,version=2026.10-rc5`（走 extlinux/booti）、
cpufreq `boost/policy0/4/8`、GPU 442.5 MHz、cpu8/9 在线、
KWin `Mali-T880 MC4 (Panfrost)`、启动 **11.58 s**、running / 0 failed。
旧 rootfs 缺 `cpufreq-dt-order` 的修复，用 `tools/overlay-push.sh --ip 10.15.20.83`
推了 3 个文件（service/timer/gemini-config）并重启单元；WiFi 现在是
**192.168.88.185**（DHCP 变了，USB 仍是 10.15.20.83）。

## 2026-12-05 晚：U-Boot 补丁 0002（充电保活 + bootcount 自恢复）与内核 0045

先按"上游有没有新东西"做了调研（U-Boot 的 16 个 gemini 分支、ixoo 自 8016e423 起的 245 个
提交、georgewhewell 的 52 个分支），结论：内核侧没有可移植的新补丁（214 个 cpuidle 仍未跑通，
13 个 wifi 全是他们 mac80211 架构；0853/0858/0866/0867/WCIR 我们已在 0041–0044），
U-Boot 侧有两项值得移植。

### 补丁 `patches/uboot/0002`（三个文件）

从上游 `gemini-charger`（8eb22f0）与 `gemini-bootfallback`（cc819dc/42cd37a/d10bc8d/f3e2421）
移植，只取功能：

1. `arch/arm/dts/mt6797-gemini-pda.dts`：i2c0（`0x11007000` + APDMA `0x11000100`）与
   `charger@6b`（`ti,bq25896`），源时钟按 i2c5 的做法建 62.4 MHz fixed-clock，aliases 加 `i2c0`。
2. `board/planet/gemini-pda/gemini-pda.c`：
   - `gemini_charger_init()`：REG00 把 IINLIM 抬到 ≥500 mA（只升不降）、清 EN_HIZ；
     REG03 置 `WD_RST|CHG_CONFIG` 清 OTG；REG07 关看门狗；best-effort，失败只打印。
   - `bootcount_store()/bootcount_load()` 覆盖 generic 弱符号，计数存 MT6351 RTC SPAR1
     （`0x4032`，magic `0xbc00`）。**只增不减**（不清 TOPRGU 锁存 —— preloader/LK 会提前清，
     上游 f3e2421 实测过），清零交给 Linux。
   - `board_late_init()`：`gemini_disable_emmc_cache()` 后调充电初始化，
     `gemini_check_fastboot_request()` 后打印非零计数。
3. `configs/gemini-pda_defconfig`：`CONFIG_BOOTCOUNT_LIMIT/GENERIC`、
   `CONFIG_SYS_BOOTCOUNT_ADDR=0x40000ff8`、`CONFIG_BOOTCOUNT_BOOTLIMIT=3`、
   `CONFIG_BOOTCOUNT_ALTBOOTCMD="boot_android boot2; bootmenu 3"`
   （用 `boot_android boot2` 而不是 `fastboot usb 0`，救援命令本身不会把设备钉在 fastboot）。

### 内核 `patches/kernel-7.3.6/0045`

`drivers/rtc/rtc-mt6397.c` 在 rtc 设备上暴露 `bootcount` 属性（`/sys/class/rtc/rtc0/bootcount`，
读写 RTC_SPAR1，magic 校验，写走 `mtk_rtc_write_trigger`）；`include/linux/mfd/mt6397/rtc.h`
加 `RTC_SPAR1`。同一个提交里把之前工作树里未提交的 reboot-mode 支持
（`&rtc { mode-bootloader = <0x2000>; }` + `rtc: rtc` label + `mtk_rtc_reboot_mode_write()`）
一并收进 git 历史，避免它只存在于工作树。内核版本名不变（`7.3.6-gemini`），
但 rtc 是内建，所以**必须刷 boot**。

### 用户态

`/usr/local/bin/gemini-bootcount`（`show|clear`）+ `gemini-bootcount-clear.service`
（`ConditionPathExists=/sys/class/rtc/rtc0/bootcount`，`After=local-fs.target`，
`WantedBy=multi-user.target`，多用户达成即清零）。

### B 机验证（`0x5b3ff93b`，10.15.20.83，内核 `#238`）

- 刷 `--write boot=u-boot-gemini-boot.img --write boot2=gemini-boot.img`（14 s），
  并把新的 `Image`/`initramfs.cpio.gz` 拷进 p29 的 `/boot`（extlinux 路径）。
- 首次启动：`/sys/class/rtc/rtc0/bootcount` = 1（U-Boot 增），`gemini-bootcount clear` → 0。
- 再启动：服务在 multi-user 时清零，journal 有 `bootcount 已清零`，读 0。
- `echo 3 > bootcount` 后重启：`/proc/device-tree/chosen/bootargs` 变成 LK 的那串
  （`console=ttyMT0,921600n1 root=/dev/ram … bootopt=64S3,32N2,64N2 …`），
  证明 `bootcount_inc` 推到 4、`bootlimit` 生效、走了 `altbootcmd` 的 `boot_android boot2`；
  服务随后清零，下一次启动回到 extlinux（bootargs 为 `console=tty0 root=LABEL=GEMINIROOT …`）。
- 充电保活无法从 Linux 侧直接观测（`bq25890` 驱动 probe 会重写 REG00），
  已确认的是 i2c0 访问没有把总线搞死、每次启动都正常。

### 全量镜像与刷机

- 第一次 `make rootfs-kde` 失败：宿主重启后 binfmt 丢失，原生 pacman 阶段每个 hook 都
  `call to execv failed (Exec format error)`，最后 `exec /bin/bash: exec format error`
  （arm64 容器起不来）。修复：`docker run --rm --privileged multiarch/qemu-user-static --reset -p yes`，
  `docker run --rm --platform linux/arm64 alpine uname -m` = aarch64 后重跑。
- 第二次全量 **14m25s**，838 包，`out-gemini/gemini-rootfs-kde.img` 6.0 GiB；
  `tools/check-image-ownership.sh` 通过、`make manifest-check[-rootfs]` 均一致；
  镜像里 `/usr/local/bin/gemini-bootcount`（0755 876 B）、
  `multi-user.target.wants/gemini-bootcount-clear.service`（→ ../…，120777）、
  `/boot/{Image,initramfs.cpio.gz,mt6797-gemini-pda.dtb,extlinux/extlinux.conf}` 都在。
- 刷 B：`--write boot=u-boot-gemini-boot.img --write boot2=gemini-boot.img
  --write linux=gemini-rootfs-kde.img --reboot 192.168.88.185` → **188 s**（6 GiB 全程无掉线）。
- 刷后验收：`#238`、running、0 failed、bootcount 0（服务已清零）、`/chosen/atag,devinfo` 412 B、
  `bootargs` 是 extlinux 的 `root=LABEL=GEMINIROOT maxcpus=8`、cpufreq boost/policy0/4/8、
  cpu8/9 online、policy8 max 1495000、GPU 442.5 MHz、KWin `Mali-T880`、0 js fault、
  `Startup 1.925 s kernel + 9.873 s userspace = 11.798 s`、WiFi `192.168.88.185/24`。

### 发布包

`out-gemini/release-20261205/`（tar.zst 1.42 GB）：

```
u-boot-gemini-boot.img  538624 B      → boot  (p22)
gemini-boot.img         11755520 B    → boot2 (p30)
gemini-rootfs-kde.img   6442450944 B  → linux (p29, GEMINIROOT)
SHA256SUMS / README-BOOT.txt（刷机命令、分区对应、自恢复说明、验收参考）
```

`out-gemini/gemini-release-20261205.tar.zst` sha256 `af906614a11db4f7f15fbfba4234adf2f1e5b8dc00cfe7cac3ba75aea5d30ca0`。

⚠️ `scripts/79-make-arch-x25-spflash.sh`（整盘 spflash zip）仍是 **p22=内核** 的旧模型，
没有 boot2/p30 条目；U-Boot 化之后**不能再用它**，发布包按上面的三镜像 + 刷机命令交付。

## 2026-12-06：摄像头硬件 AWB/flip、VDEC 门控与 50 ms 等待修复（HEVC/VP9 打通）、启动复核

本轮对应清单里的「1/2/3」三项。

### 2) 摄像头：确认 subdev 早已就绪 + 修两处真回归
- `/dev/v4l-subdev1` = `hi556 5-0020`，exposure/analogue_gain/red_balance/blue_balance/
  horizontal_flip/link_frequency 全在（旧记录"没有 subdev"过时）；`v4l2-ctl -c exposure=500`
  实测落到芯片 0x0074。
- **0046**：7.3.4 端口删掉了 `hi556_mbus_code()`，`hi556_assign_pad_format` 恒设 SGRBG10，
  `--flip 1` 时 Bayer 红绿互换、`MBRA` 被 STREAMON 拒绝（-EPIPE）。恢复动态报码
  （flip=1 → `SRGGB10 0x300f`，=0 → `SGRBG10 0x300a`）。
- `gemini-camera`：按 subdev `horizontal_flip` 自动选 `MBRA/MBgA`、抓拍后复位 flip、
  新增 `--hw-awb`（红/蓝平衡硬件闭环，实测 red=267/blue=350）；顺带修 `preview_worker`
  调用不存在的 `_auto_exposure()`（预览转换失败）与 `start_stream` 未传 `auto_exposure`
  （`--no-auto-exposure` 无效）。
- B 机验证：`--flip 1` 抓拍 rc=0 且读回 flip=0；`--hw-awb` 抓拍成功。
- `hi556_suspend()` 不检查 streaming（s2idle 期间流会黑帧/-EPIPE）已记入 `docs/CAMERA-CN.md`，未修。

### 1) 硬解：HEVC/VP9 后端本就在树里，修两个回归
- 调研结论：`mt6797-vdec-hevc.c`（1207 行）与 HEVC controls 都在；上游 `codex/*` 分支的
  `vdec_hevc_req_mt6797.c` 属另一套 request-API 驱动、连 probe 都不发生，不可用。
- **0047**：`mvdec_h264_reset()`/`vp9_reset()` 写 `MVDEC_GCON + 0x00 = 1`，把 vdecsys
  时钟驱动（`setclr_inv`：0 = 开）使能的 VDEC0 门控重新关上 → VLD 无时钟、fetch 超时
  （`picture not started: -110`）→ H.264/HEVC/VP9 全黑。改写 0 后三种编码恢复。
- **0048**：`VLD_FETCH_STATUS` bit0（fetch-done）这硬件不可靠，不置位时旧代码每帧付满
  **50 ms** 超时 → 1080p H.264 300 帧硬解 20.3 s（软解 3.1 s）。改为 2 ms 窗口 + 超时继续
  （后续 shifter 走位校验数据），h264/hevc/vp9 三处。
- 修复后实测（B 机 7.3.6-gemini，刷机后）：
  - 1080p H.264 300 帧：硬件 2.99 s / CPU 4.3 s，软解 1.91 s / 10.6 s，MD5 一致；
  - 1080p HEVC 120 帧：硬件 1.55 s / CPU 2.1 s，软解 1.50 s / 7.2 s，MD5 一致；
  - 640x360 H.264 60 帧：MD5 一致。
  **结论**：硬解墙钟≈软解（受 libva 单请求在飞 + CPU 去瓦片串行限制），CPU 约为软解
  30–40%，收益是省电/发热而非提速。

### 3) 启动：复核后决定不再优化
- B 机 `1.925 s 内核 + 9.873 s 用户态 = 11.798 s`；三条候选全被实测否掉：`systemd-udev-settle`
  的 `ConditionResult=no`（drop-in 早已防住）、`gemini-firstboot-resize` 仅首启、NetworkManager
  实测 989 ms（不是记录里的 8.7 s）。结论写入 `docs/OPTIMIZE-TODO-CN.md` §48，标注不再评估。

### 构建与刷机
- `make rootfs-kde REUSE=1 ROOTFS_REUSE_FORCE=1` 共 4 次（每次 4.5–5 min），最后产出
  `out-gemini/gemini-rootfs-kde.img`（02:44，6.0 GiB，模块 `1ee5013b`）。
- B 机刷 `boot2 + linux`：`--write boot2=gemini-boot.img --write linux=gemini-rootfs-kde.img
  --reboot 10.15.20.83`（188 s / 258 s），刷后 running、0 failed、`/boot/Image` b9b076b8、
  模块 1ee5013b；U-Boot 分区（p22）未动。A 机不在线未刷。

### 提交
`2ddba47`（0046 + gemini-camera + 文档）、`7af872e`（0047）、`3fe8966`（0048）、
`f9281dc`（补丁计数 42→48）。`make manifest-check` / `manifest-check-rootfs` 均一致 ✓。

## 2026-12-07：WiFi HIF AP-DMA 试做（补丁 0050，默认关闭）

- **目标**：RX 每帧 ~375 次 4 字节 MMIO 读（约 150-165 µs）是 4.4 MiB/s 吞吐的一块
  成本，厂商用 AP-DMA（`0x11000080`）直接搬进内存。本轮把这条链路接通并实测。
- **实现**：`drivers/dma/mediatek/mtk-hif-dma.c`（`CONFIG_MTK_HIF_DMA=m`，DTS
  `hif_dma` 节点 `okay`）+ `wifi@180f0000` 的 `dmas = <&hif_dma 0>; dma-names = "rx";`
  + `hif.c` 新增 `mt6797_wifi_ahb_cmd53_read_into(hif, addr, buf, len, capacity)`：
  DMA 搬完整的 512 字节对齐 burst（最多 2560），因此要求调用方给出 buffer 容量；
  小寄存器读继续走 PIO。任何 DMA 失败永久退回 PIO，不会破坏 Wi-Fi。
- **第一个 bug（已修）**：原条件 `length == transfer_length` 对典型以太网帧永不成立
  （1504 字节会被 plan 向上对齐到 1536），所以 DMA 从未触发（`bytes_transferred=0`）。
  改成 `capacity >= transfer_length` 后 DMA 生效：一次 50 MiB 下载期间 IRQ 97
  （`11000080.dma-controller`）增约 76k 次。
- **实测（B 机 `7.3.6-gemini`）**：50 MiB 下载
  - PIO：**4.19-4.28 MiB/s**（11.7-12.0 s）
  - 单帧同步 DMA：**2.0-3.0 MiB/s**（16.9-25.2 s），并且每帧多 1.1-1.6 次线程化
    DMA 完成中断。
  原因是每帧一次 `dma_map_sg`/`unmap` + 在 `hif->lock` 内同步等完成，引擎延迟与
  调度成本大于 PIO 的 150 µs。
- **结论**：`mt6797_wifi.hif_dma` **默认 0**（补丁 0050 保留代码/DTS 供实验）。
  要拿到真实收益必须按厂商做法：预映射常驻 buffer + 多帧聚合 + 异步重叠，
  单帧同步 DMA 在这颗 SoC 上是负优化。
- **验证技巧**：`dma0chan0/bytes_transferred` 对 slave-sg 不更新，判断是否真的在跑
  要看 `/proc/interrupts` 的 `11000080.dma-controller` 计数（下载前后差值），
  或直接对比吞吐/CPU。
- 内核树两个提交（`e5b1caa59` 启用 + `662b3df90` 默认关闭），导出为
  `patches/kernel-7.3.6/0050-wifi-mt6797-hif-ap-dma-for-bulk-cmd53-reads.patch`；
  `patches/config/gemini-arch-linux-gemini.fragment` 加 `CONFIG_DMADEVICES=y` +
  `CONFIG_MTK_HIF_DMA=m`，`patches/dts/...` 加 `dmas`/`hif_dma okay`。

## 2026-12-19：niri/DMS 指针移动与启动优化 + 构建固化

用户要求把三项优化全部做完、固化到构建流程并提交仓库。

- **niri 本地补丁** `patches/niri/0001-optimize-pointer-motion-hot-paths.patch`（上游 v26.04）：
  `ext_workspace` 无 manager 时跳过每帧 refresh 并清 Map；pointer motion 已算 `contents_under`
  后，用 `pointer_contents_fresh` 让紧随其后的 `refresh_pointer_contents()` 不重复 hit-test；
  `CursorManager` 缓存最近命名光标。配套 `patches/niri/README.md`。
- **DMS 启动**：`scripts/rootfs/desktops/niri.sh` 的 `dms.service.d/50-gemini.conf` 加
  `DMS_DISABLE_HOT_RELOAD=1`、`DMS_DISABLE_CAVA=1`、`DMS_DISABLE_POLKIT=1`（不关 matugen；
  niri 已 spawn polkit-gnome，再开 DMS 内置 agent 会冲突）。B 上冷启动约 15 s，日志无
  polkit 重复注册错误。
- **boot-boost**：`gemini-boot-boost` 识别 niri 会话的 `dms`/`qs`（不绑 niri 本体），
  A72 上线后临时绑 8,9 + nice/ionice，DMS 就绪后提前收尾并恢复 CPU/nice/ionice；保留
  `--seconds/--force/no-boost` 与 plasmashell 旧行为。
- **构建固化**：新增 `scripts/61-niri-bake.sh`（宿主用 rustup aarch64 target + rootfs sysroot
  交叉编译，按补丁/提交/脚本哈希缓存，strip 后安装并自动重打 `gemini-image-patches` 标题），
  `scripts/60-rootfs.sh` 在 `DESKTOP=niri` 打包前自动调用，`make niri-bake` 可手动重编+repack；
  `tools/check-manifest.sh` 支持并检查 `patches/niri/`，已登记 `docs/BUILD-MANIFEST-CN.md`。
- **实测**：B 上 60 Hz 合成指针移动 240 次，带符号基线约 444.5M cycles、优化版约 366.2M
  cycles（不同次采样有波动，约 −18%，真实触摸仍需复验）；`ext_workspace::refresh` 与重复
  `contents_under` 已退出热点。B 此前已实机跑过优化版 niri + DMS flags + 新 boot-boost；
  A 仍离线。
- **镜像**：`REUSE=1 ROOTFS_REUSE_FORCE=1 make rootfs-niri` 成功，生成
  `out-gemini/gemini-rootfs-niri.img`（6.0 GiB，md5 `00d47533724bb60956a4f9634f8c79be`），
  镜像内 `/usr/bin/niri` 23,349,664 B、DMS flags 与中文快捷键标题均通过 manifest-check-rootfs；
  该 12-19 版本随后已 SPFT 刷入 B 机（2026-12-20 又刷入含 cursor-only 优化的新镜像，见下）。

## 2026-12-20：niri 指针移动第二轮（cursor-only 快速渲染）+ 构建固化

在 0001 的指针缩短路径之后，B 机实测 CPU 仍集中在 DRM atomic/Panfrost/重复场景工作。
本轮增加：

- **patches/niri/0002-cursor-only-fast-redraw-and-rule-cache.patch**（6 文件 +257/-39）：
  - 纯指针移动走 cursor-only 快速路径（`Backend::try_render_cursor_only` / tty vblank /
    `Niri::render_cursor_only_element`），只提交 cursor plane；不能安全走快路径时自动回退
    全量渲染；
  - `pointer_contents_fresh` 跨帧保留，避免重复 `contents_under` hit-test；
  - window rules 用全局 dirty generation 控制 `refresh_window_rules()` 重算；
- **patches/smithay/0001-drm-compositor-cursor-only-frame.patch**（Smithay `ff5fa7df`）：
  `DrmCompositor::queue_cursor_only_frame`，克隆上一帧 plane 状态、跳过非 cursor plane，
  仅更新 cursor 位置（无变化返回 NoChange，不适用返回 NotApplicable）。

构建固化：`scripts/61-niri-bake.sh` 自动把 Smithay clone/reset 到
`out-gemini/cache/smithay-src`、应用 `patches/smithay/*.patch`，给 niri `Cargo.toml`
追加 `[patch]` 覆盖依赖（去掉 `--locked`），缓存键同时包含 Smithay 补丁与提交；
`tools/check-manifest.sh` 与 `docs/BUILD-MANIFEST-CN.md` 已登记两个新补丁。
源码/缓存/产物全部在 `~/.` 或 `out-gemini/cache/`，不走 `/tmp`。

实测（B 机，60 Hz uinput 指针移动 9 s）：受控 A/B（重启后空桌面、丢弃 DMS 启动首轮）
niri 10.55%→9.7% 单核（约 -8%）；motion 期间 niri user/sys ≈7.0%/2.4%。带窗口首测
12.6%→7.3-8.0% 含环境差异，不作为稳定值。perf 剩余主要在内核 DRM atomic、libgallium/EGL、
内存分配与事件循环；`queue_cursor_only_frame` 确认被调用。交互测试（foot 输入、DMS 搜索
框输入/Esc、overview、workspace 切换）均正常，无 panic/ERROR。


### 镜像与刷机验证（2026-12-20 12:45）

- `DESKTOP=niri make niri-bake` 重新打包：`out-gemini/gemini-rootfs.img` 与
  `out-gemini/gemini-rootfs-niri.img`（6,442,450,944 B；sha256
  `11ee0b20343125103d2be3c3fcf6b6c54e5f19d9935544b0514de98a0942cfbe`，md5
  `09fa23dbdff9a220e8c9afc743155482`），内嵌 `/usr/bin/niri` md5
  `7372c75d406918c0f286877167986483`（含 0002 + Smithay 补丁与中文标题）。
- `make manifest-check` 与 `make manifest-check-rootfs` 均通过。
- 已用 `scripts/81-spft-flash.sh --write linux=out-gemini/gemini-rootfs-niri.img --reboot
  192.168.88.184` 刷入 B（`0x5b3ff93b`）p29（176 s）；重启后内核 `7.3.6-gemini`、
  `systemctl is-system-running = running`、失败单元 0、niri/dms 均 active、
  `/usr/bin/niri` md5 与镜像一致、Wi-Fi 回到 `192.168.88.184/24`。A 仍离线。


## 2026-12-20 晚：内核滚到 stable v7.3.10 + ixoo 1055/1040/1038 + niri/Smithay 安全修复

- **内核**：`sources/linux-gemini` 从 v7.3.6 滚到 stable **v7.3.10**
  （vanilla 提交 `8d80ca1f3712…`，tarball sha256 `42d0e97a7573…`）。原 52 提交经
  `git rebase --onto base-7310 base-736 master` 重放（仅 2 处冲突：`matrix_keypad.c`
  采用 7.3.10 的 input_dev+mutex；`mmc/core/queue.c` 接受 stable 已内置的
  `flags=0` 修复）；合入 ixoo **1055**（fuel-gauge rest 窗口末尾带载判据）、
  **1040**（`mtk_disp_ovl` probe 停 bootloader overlay 并轮询 FLOW_CTRL_DBG）、
  **1038**（`mtk_iommu` 空指针保护 + DT reserved regions）。共 55 提交，
  自包含补丁 `patches/kernel-7.3.10/`（0001 + 54 增量，干净 v7.3.10 `git am` 后 tree
  `c2993658…` 与 master^{tree} 一致）。配方见 `docs/KERNEL-7.3.10-PORT-CN.md`。
  产物 `gemini-boot.img` sha256 `e97914ed6a368779d91424f6c80d53986d4b55ed8467315b69d00b5b742752ea`。
- **niri / Smithay**：新增 `patches/niri/0003-power-key-wake-ignore-tty-idle-and-cursor-warp.patch`
  （04e367 wake 后 3s 忽略电源键、b116e1a 不重复 warp、78b7adf/835d6be/1bff286 tty 空闲不合成但
  1 FPS 回调；6 文件 +131/-15）与 `patches/smithay/0002-drm-compositor-cursor-buffer-safety.patch`
  （0eee982 不 panic、82b88fd 越界防护、4645e03 commit 成功后再更新帧）；`scripts/61-niri-bake.sh`
  已自动套并编译成功（5m44s）。DMS 缺 `TERMINAL` 修复：`90-niri.conf` 与 DMS drop-in 加
  `TERMINAL=foot`；`desktop_post` 在构建期 chroot 内 `niri validate -c` 并断言显示 1.5 倍/
  renderD128/无 dms input 层/无 dwt/desktopContextMenu off，实测通过。
- **镜像与刷机**：清掉旧 7.3.5 release 模块/头/启动图残留后 repack，最终
  `out-gemini/gemini-rootfs-niri.img`（= `gemini-rootfs.img` 硬链接）sha256
  `3fefb0e16870a9eb5e2dcbee70885f1954e9cf968337042323fd1577a8ffc375`。
  B（`0x5b3ff93b` / `192.168.88.184`）用
  `--write boot2=out-gemini/gemini-boot.img --write linux=out-gemini/gemini-rootfs-niri.img`
  一次刷入（170 s；U-Boot p22 未动）。重启 21 s 验证：`uname -r 7.3.10-gemini`、running、
  0 failed、`niri`/`dms` active、`niri validate` valid、`TERMINAL=foot` 注入所有用户进程；
  WiFi BM_WIFI_5G 192.168.88.184/24、battery 100% 4.31V；VDEC H.264 640x360 硬件与软解
  MD5 相同（`cd97f402…`）；摄像头抓拍 1296x972；niri 窗口 spawn + grim 截图 2160x1080
  （101236 色）；`gemini-suspend test 20` rc=0（醒后一次已知 `runtime HIF fault -125` 自愈，
  约 10 s 内恢复 IPv4，USB/eMMC/显示/键盘/音频/摄像头/FM 正常）。`device-acceptance-check.sh`
  已适配 niri/DMS（原无条件检查 KWin/plasmashell 导致 2 个假 FAIL），重跑 **129 OK / 2 WARN / 0 FAIL**
  （WARN 为已知 md1 pre-LK -EEXIST 两条日志和 Hi-556 启动日志已滚出 journal）。
- **未做**：7.3.10 的 `-rel` release 变体未重编（旧 7.3.5 release 产物已清理）；需要时再
  `make bootimg-gemini-release` 并用新的 rootfs 重打/刷入。

### 2026-12-20 晚：默认壁纸轮换 + 5 张星空壁纸 + kitty 纯黑半透明

- **壁纸**：旧 `gemini-cosmos.png` 原图顶部 89 px 有灰条/重复带（用户截图可见），已按
  `1822x911+89+89` 裁切 Lanczos 缩到 2160x1080；默认壁纸改为新下载的无水印高清
  `starry-milkyway-mountains.jpg`，并新增 `starry-milkyway-silhouette.jpg`、
  `starry-purple-horizon.jpg`、`starry-galaxy.jpg`、`starry-deep-field.jpg`
  （均 2160x1080，放 `rootfs/desktop-configs/wallpapers/`，构建时进
  `~/Pictures/wallpapers/`）。`config.kdl` 的 swaybg 与 overlay
  `~/.local/state/dms/session.json` 的 `wallpaperPath` 同步指向新默认。
- **kitty**：修正 include 文件名（DMS 2.1.2 实际生成 `dank-theme.conf` /
  `dank-tabs.conf`，旧配置的 `dms-theme.conf` 不存在），在 include 之后固定
  `background #000000`、`background_opacity 0.80`、`dynamic_background_opacity yes`、
  tab_bar/margin/inactive 黑底，DMS 换壁纸重写主题也不会覆盖。
- **构建/刷机**：`make rootfs-niri REUSE=1 ROOTFS_REUSE_FORCE=1` 6m01s（rc=0，manifest
  两向一致），`gemini-rootfs-niri.img` sha256 `8b9ff23de1570f6ae8637b98fc8eb774ffe9e66c3ac55f97da8fe26ce52552d8`；
  B 机只刷 linux（176 s）。重启后 `7.3.10-gemini` running、0 failed、niri/dms active
  （DMS 首次启动的 What's new 弹窗可按 Esc 关闭）；截图 2160x1080 顶部完整星空、无灰条；
  DMS 已生成 `dank-theme.conf`，kitty 实际配置读取为 `background=Color(0,0,0) opacity=0.8`，
  开窗截图可见 20% 壁纸透出。A 机仍未上线。

## 2026-12-20 晚：内存优化——唯一常驻 Python 托盘改为 C 单进程

- **盘点**（B 机 `192.168.88.184`，DMS/niri 启动完成）：全系统常驻 Python 只有
  `/usr/local/bin/gemini-tray`（pid1495，PSS 33 MB / RSS 48 MB，一个 python3 加载
  `gemini-fm-tray`(801 行) + `gemini-gnss-tray`(590 行) 两个模块，各开独立 session-bus
  连接）；`gemini-gnssd`/`gemini-camera`/`gemini-radio` 都按需运行，稳态不占内存。
  `free -m` 当时 used 1314 MiB / available 2204 MiB（total 3518）。
- **重写**：新增 `tools/device/gemini-tray.c`（cbuild，GLib/GIO 单进程 + 两个独立
  GDBusConnection，保持 SNI/dbusmenu 路径、总线名 `org.kde.StatusNotifierItem-<pid>-1/-2`、
  FM/GNSS 菜单/文案/动作/图标与 Python 版一致；只发 IconName、不生成 IconPixmap）。
  删除 overlay 里三个旧 Python 文件（`gemini-tray`/`gemini-fm-tray`/`gemini-gnss-tray`），
  `scripts/rootfs/build.sh` 的 C 工具编译循环加入 gemini-tray（链接 gio-2.0）并清理 REUSE
  基线里的旧模块/旧链接；`completion-hide`、manifest 与 README/NIRI 文档同步。
- **实测**：C 版两条 D-Bus 连接正常注册到 StatusNotifierWatcher（`…-1536-1/-2`），
  FM/GNSS 的 SNI 属性、GetLayout/GetGroupProperties（含 root id 0 排序）、GNSS 开关、
  FM 静音（wpctl）与 Python 版一致；托盘进程 RSS **7,864 kB / PSS 2,812 kB**
  （冷启动，手动运行 4.9 MB），较 Python 版 PSS **33 MB** 省约 **28–30 MB**；
  `scripts/rootfs/build.sh` 增补 `pkg-config --cflags/--libs gio-2.0`（容器内 gcc 编）。
- **构建/刷机**：`make rootfs-niri REUSE=1 ROOTFS_REUSE_FORCE=1` rc=0（约 7.5 min），
  新 `out-gemini/gemini-rootfs-niri.img`（= `gemini-rootfs.img` 硬链接，6.0 GiB）内
  `/usr/local/bin/gemini-tray` 68,840 B ELF BuildID `3fe474ef…`，旧 Python 模块已不在；
  manifest 两向通过。SPFT 只刷 B 的 linux 分区（174 s），重启后 `uname -r` 仍
  `7.3.10-gemini`、running、0 failed、niri/dms active；wm 验收 **129 OK / 2 WARN / 0 FAIL**。
  启动 141 s 后稳态 `used 1085 MiB`、`available 2433 MiB`、`pgrep python3` 为空
  （仅开机前约 110 s 的 `gemini-forward-early-log` 嵌入式 Python 临时存在，随后退出）。
- **仍按需的 Python 工具**（本次未改 C，稳态不常驻）：`gemini-gnssd`（打开 GNSS 时）、
  `gemini-camera`、`gemini-radio` + `gemini-radio-skins.py`（GUI）、`md1-fs-register.py`
  （只在蜂窝冷启动用）。以后若要默认开机零 Python，可再把 `gemini-forward-early-log`
  内嵌 Python 换 C（仅省开机前 110 s 的 ~15 MB RSS）。
