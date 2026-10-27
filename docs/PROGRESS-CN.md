# 工作进展与恢复手册（2026-10-27）

> 这份文件是**上下文重置后的接续点**：记录当前设备/工程的实测状态、已经做完的修复、
> 踩过的坑、以及下一轮该做什么。README 是面向使用者的说明，这里面向"接着干活"。

---

## 1. 现状快照（实测，2026-10-27 16:5x）

```text
内核     7.2.9-gemini-da921x-lkro（linux-gemini 树 + patches/kernel/ 下 10 个补丁）
启动     1.876s (kernel) + 10.656s (userspace) = 12.5s 到 multi-user
CPU      0-9（8×A53 + 2×A72，A72 启动约 46s 后自动上线，最高 2.587 GHz，schedutil）
WiFi     BM_WIFI_5G @ 5180 MHz（-45 dBm），192.168.88.155/24，ping 39 ms，HTTP ≈309 KB/s
蓝牙     hci0 地址 62:C1:29:17:48:D5，经典 BR/EDR + BLE 扫描可用，默认不上电
音频     mt6797-mt6351 声卡；播放/录音已实测；路由由 asound.state 开机恢复
电池     bq25890 + mt6351-fgadc，100% / Full / 4.30 V / 37 ℃
失败单元 0
```

设备访问：USB gadget `ssh root@10.15.19.82`（密码 `gemini`，也可走 WiFi）。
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
| i2c6 / CPU 时钟 | dvfsp 门控设备在 handoff ready 后重探；内核侧改为 `-EPROBE_DEFER` | 补丁 `0005`、`0007`、`gemini-dvfsp-late-probe` |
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

### 3.1 只改驱动模块 → **不用刷机**

`mt6797-wifi`、`mt6797-dvfsp-*`、`bluetooth` 等都是模块，rootfs 里的 `.ko` 可以直接替换：

```bash
cp out-gemini/modules/lib/modules/<kver>/kernel/drivers/.../foo.ko /tmp/
scp /tmp/foo.ko root@10.15.19.82:/usr/lib/modules/<kver>/kernel/drivers/.../foo.ko
ssh root@10.15.19.82 'depmod -a $(uname -r) && systemctl reboot'
```

注意：`mt6797_consys` 相关的（WiFi/BT）在**同一次启动内只能初始化一次**，`rmmod`+`insmod`
会 `-ETIMEDOUT`，必须重启。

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

---

## 5. 待办（按建议优先级）

| 优先级 | 任务 | 已有的线索 |
| --- | --- | --- |
| 1 | **触摸方向确认** | 驱动/10 点都正常（`event4`，x 0–1079 / y 0–2159）；需要人手指划一下 + `evtest` 抓包，必要时 DT 加 `touchscreen-swapped-x-y` / `invert-x` / `invert-y`（需刷 p22） |
| 2 | **WiFi 吞吐（WMM/HT）** | 现在两个频段都 ≈2.5 Mbit/s。补丁 `0003` 目前**丢弃** WMM 厂商 IE；要提速需：assoc 带 HT/WMM IE、TX 加 QoS 控制字段、RX 处理 A-MPDU。参考 `docs/IXOO-REFERENCE-CN.md`（对方主线驱动 WMM/HT 下 22.6/20.5 Mbit/s） |
| 3 | **BLE 配对** | 扫描已验证；需要一个 BLE 外设（耳机/温湿度计）测 `bluetoothctl pair/connect`；固件拒绝 LE event mask 高位（驱动 `HCI_QUIRK_BROKEN_LE_FEATURES`） |
| 4 | **cpuidle（续航）** | 需新写 MT6797 SPM/CPUSYS idle 驱动；DT 无 idle-states、psci 无 `cpu_suspend`。**风险：空闲态写错会挂死，需要人在机器旁断电** |
| 5 | suspend/resume | 依赖 SPM/时钟/稳压器/唤醒源；现在 sleep targets 已 mask |
| 6 | 蜂窝基带 / GNSS / FM / 摄像头 | 无驱动（CCCI probe 长期 deferred） |
| 7 | 图形桌面 | panfrost 内核侧就绪，缺 Mesa/Wayland 集成 |

---

## 6. 产物与校验值（当前）

```text
out-gemini/archlinux-x25-spflash-package/        # 完整包内容（p22/p29/p32 + scatter + 说明）
  gemini-archlinux-p22.img   791b6fdb031ecd1e…   # 与 p22-info 一致
  gemini-archlinux-p29-rootfs.img                # 含修好的 mt6797-wifi.ko（5GHz 补丁）
out-gemini/gemini-archlinux-x25-wifi-spflash.zip # ≈379 MB，9 项校验通过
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
