# plant-gemini-pda-linux

在 **Planet Computers Gemini PDA**（联发科 MT6797 / Helio X27）上运行
**Arch Linux ARM + `linux-gemini 7.2.9` 内核**的移植工程。

本工程的目标是"能日常用的命令行 Linux 设备"，而不是研究快照：内核、rootfs、
initramfs、刷机包、调试通道全部可复现，并且每一项适配都记录实测证据。

> **一句话状态（2026-10-30）**：显示、触摸、键盘、扬声器+麦克风（PipeWire）、电池/充电、
> SD 卡、8×A53 + 2×A72（自动上线）、cpufreq、热节流、**2.4 GHz + 5 GHz WiFi**、
> 经典蓝牙 + BLE 扫描、SSH/USB 调试通道都已验证可用；**缺 cpuidle/suspend**（故已
> 屏蔽系统睡眠）、BLE 配对连接、WiFi WMM/HT 吞吐、蜂窝基带/GPS/摄像头。

---

## 1. 实测数据

| 项目 | 实测值 |
| --- | --- |
| 内核 | `7.2.9-gemini-da921x-lkro`（`linux-gemini` 树 + 9 个本工程补丁） |
| 启动 | **kernel 1.88 s + userspace 10.5 s ≈ 12.4 s** 到 multi-user |
| CPU | A53 ×8（16 核拓扑中 0–7）+ A72 ×2（8–9），A72 启动约 46 s 后自动上线 |
| 频率 | `schedutil`，221–1547 / 325–2002 / 338–2587 MHz（三档策略） |
| 温度 | 空闲 SOC 46–48 ℃，10 核满载 90 s → 57 ℃，无报错 |
| 显示 | 1080×2160（DRM/DSI + PWM 背光），fbcon `rotate:3`；两种面板自动识别：NT36672 / SSD2092，见 [docs/DISPLAY-LCM-CN.md](docs/DISPLAY-LCM-CN.md) |
| 触摸 | `novatek-nt36xxx`（i2c3 @0x62），10 点，x 0–1079 / y 0–2159 |
| 音频 | `mt6797-mt6351`；两台设备刷 `#99`（2026-10-30）后 PipeWire 走 `s24-32le`，扬声器不再爆音；HPL/HPR Mux=`Audio Playback`，扬声器/内置麦克风均用主机麦克风做声学验证；PipeWire 用 S24_LE（S32 采集/播放都是坏的，见 patch 0028/0029），Speaker+Mic 端点 |
| 媒体 | 只有 JPEG 硬解/硬编（`mtk-jpeg`，patch 0030 修好 M2M drain）；H.264/HEVC/VP8/VP9 无驱动+无固件，软件解码 1080p H.264 ≈10x 实时；`tools/gemini-media-check.sh` 可复测 |
| 电池 | `bq25890` 充电器 + `mt6351-fgadc` 电量（4.30 V / 37 ℃ / capacity） |
| WiFi | 2.4 GHz + **5 GHz**（5180/5280/5320 实测关联，-45 dBm）；**WMM + HT40 + 接收 A-MPDU** 已启用。2026-10-30 修正后复测（host 放在另一频段）：**5 GHz 与 2.4 GHz 相当，5 GHz 略好**——A 5 GHz **46 / 29 Mbit/s**、B 5 GHz **47 / 29**，B 2.4 GHz **47 / 26**；A 的 2.4 GHz 只有 -63 dBm（B 同位置 -39 dBm，疑似天线问题）故仅 25 / 18。两台均 `home`(5 GHz) 优先 30、`home24`(2.4 GHz) 回退 10。硬件上限 433 Mbit/s（1×1 11ac VHT80），驱动只到 HT40，实测受**每帧一次中断**（≈4000 帧/s）限制，见 `docs/WIFI-RATE-CN.md` |
| 蓝牙 | 经典 BR/EDR 扫描到设备；BLE 扫描到 BLE 设备（连接未测） |
| SD 卡 | 58.2 GiB SDXC，开机 0.65 s 枚举 |
| 引导 | LK Android-v0 boot image（p22，16 MiB），initramfs 找 `LABEL=GEMINIROOT` |

---

## 2. 快速开始

### 2.1 构建

```bash
make deps                 # 主机依赖（clang/lld、cpio、docker…）
make sources-gemini       # 拉取并锁定 linux-gemini 7.2.9
make kernel-gemini        # Image.gz + DTB + 内核模块
make initramfs-gemini     # busybox initramfs（含 netconsole / pstore / USB 调试）
make bootimg-gemini       # → out-gemini/gemini-boot.img
make rootfs-gemini        # Arch Linux ARM rootfs（docker + qemu-user）
make arch-x25-spflash     # → out-gemini/gemini-archlinux-x25-wifi-spflash.zip
```

> 另有一条**主线 Linux 7.3-rc7** 的构建路径（`make kernel` / `rootfs` / `image`，产物在
> `out/`），保留作为"上游化研究基线"（显示/USB/WiFi 在主线仍缺失，见
> [docs/KERNEL-STATUS.md](docs/KERNEL-STATUS.md)）。日常镜像一律用带 `-gemini` 的目标。

产物（固定文件名，重新构建就地覆盖）：

```text
out-gemini/archlinux-x25-spflash-package/       # 给 SP Flash Tool 用
  gemini-archlinux-p22.img                      #   boot：内核 + DTB + initramfs
  gemini-archlinux-p29-rootfs.img               #   linux：3 GiB ext4，label GEMINIROOT
  gemini-archlinux-p32-hostkey.img              #   userdata：可选的 host key 参考镜像
  MT6797_Android_scatter_x25_x27_LinuxOnly_ARCH.txt
  MT6797_Android_scatter_x25_x27_LinuxOnly_ARCH_BOOT-ONLY.txt
out-gemini/gemini-archlinux-x25-wifi-spflash.zip
out-gemini/p22-info/      # 单独刷 boot 的镜像（loglevel=7）
out-gemini/p22-fastest/   # 启动最快（loglevel=1）
```

### 2.2 刷机

**A. GUI / Windows**：SP Flash Tool **v5.1640+**，`Download Only`，只加载包内
scatter（boot / linux 会写，userdata 可选）。详见
[docs/SPFLASH.md](docs/SPFLASH.md) 与包内 `README-FLASH-CN.txt`。

**B. Linux 命令行（无需物理插拔，支持远程迭代）**：SPFT v5 自带 console mode，
配合"复位时 preloader 会枚举约 2.8 s"，可以完全自动化：

```bash
# 1) 写一个 console-mode 配置（scatter + DA + download-only）
#    见 docs/SPFLASH.md §5.5
# 2) 启动 SPFT（它会在 120 s 内等待 preloader）
sudo env DISPLAY=:0 LD_LIBRARY_PATH=/path/to/spflash \
     /path/to/spflash/flash_tool -i download.xml
# 3) 触发设备复位，SPFT 会抓到预加载器并写入
ssh root@<device> 'systemctl reboot'
```

实测 `26 MB/s`，日志 `BROM connected → DA Connected → WRITE TO PARTITION [boot]
→ Download Succeeded`。**驱动模块（`mt6797-wifi.ko` 等）不需要刷机**：
`scp` 到 `/usr/lib/modules/<kver>/…` 后 `depmod -a` + 重启即可。

### 2.3 登录

```text
用户：root / gemini      默认密码：gemini
控制台：tty1（面板）或 ttyS0 921600n8（串口）
远程：USB gadget A = 10.15.19.82/24（host 10.15.19.1），B = 10.15.20.83/24（host 10.15.20.1）；SSH 已启用
```

首启后请先 `passwd` 改密码。

---

## 3. 设备上的工具（`/usr/local/bin/gemini-*`）

| 命令 | 作用 |
| --- | --- |
| `gemini-health` | 一屏概览：系统/电源/温度/网络/蓝牙/存储/告警 |
| `gemini-audit` | 逐子系统 `[ok]/[partial]/[missing]` 清单 + "未移植"列表 |
| `gemini-battery` | 电量摘要；`--watch`；`--limit-voltage/--limit-charge/--limit-input` |
| `gemini-bt` | `load / unload / power on\|off / scan / status`（经典 + BLE 扫描） |
| `gemini-audio` | `status / speaker / headphone / test / record` |
| `gemini-cpufreq` | `show / set <gov> / max <kHz>` |
| `gemini-brightness` | 背光百分比（`60`、`+10`、`-10`） |
| `gemini-a72-online` | 上线 cpu8/9（预检就绪才做；开机自动执行） |
| `gemini-loglevel` | `quiet / verbose / status`：内核日志是否上屏 |
| `gemini-time-sync` | HTTP `Date:` 兜底对时（本网络封了 UDP/123） |
| `gemini-wifi-power` | WiFi 省电状态（驱动未实现，仅报告） |
| `gemini-keymap` | `gb / us` 控制台键盘切换 |
| `gemini-flash-boot` | 把 `/boot/gemini-boot.img` 写到 `recovery` 槽 |

---

## 4. 调试

- **netconsole**：设备 initramfs 起 `usb0` 后启用，宿主机 `make netconsole`
  即收全量日志；启动前 ~1.9 s 的日志由用户态 `gemini-forward-early-log` 以 UDP 补发；
- **pstore**：普通重启后下一轮开机自动把上一轮 `console-ramoops` 发给宿主机
  （`gemini-pstore-forward`），也可在设备上直接 `cat /sys/fs/pstore/console-ramoops-0`；
- **串口**：`ttyS0,921600n8`（左侧 USB 口切 UART，见 [docs/SERIAL.md](docs/SERIAL.md)）；
- **initramfs shell**：`nc 10.15.19.82 2323`（A）/ `nc 10.15.20.83 2323`（B），switch_root 后仍可用。

手册：[docs/NETCONSOLE-DEBUG-CN.md](docs/NETCONSOLE-DEBUG-CN.md)。

---

## 5. 本工程的内核补丁（`patches/kernel/`）

| 补丁 | 解决的问题 |
| --- | --- |
| `0001-netconsole-*` | 把 NETCONSOLE 移出 NET_CORE 菜单守卫，能在不编整个网络驱动栈的前提下启用 |
| `0002-mt6797-wifi-accept-multi-akm-sta-rsn` | wpa_supplicant 2.12 的 RSN IE 同时声明 PSK + PSK-SHA256，驱动只接受 1 个 → 连不上任何 WPA2 |
| `0003-mt6797-wifi-wpa-supplicant-2.12-assoc-ies` | 容忍但不转发厂商 IE（WMM），否则关联请求被驱动白名单拒绝 |
| `0004-mt6797-dvfsp-do-not-block-probe-on-late-sample` | 45 s 的 late 采样不再阻塞 probe（`probe_wait_late_ms=0`），开机时间 46 s → 1.9 s |
| `0005-i2c6-defer-until-dvfsp-ready` | I2C6 在 handoff 未就绪时改为 `-EPROBE_DEFER`，而不是整轮启动都不可用 |
| `0006-gemini-dts-register-drm-at-boot-for-the-logo` | 去掉 `mediatek,drm-on-demand`，让 DRM 在 logo 数据被释放前注册 → 企鹅 logo 可见 |
| `0007-defer-cpu-clock-and-sram-probe-until-handoff-ready` | `clk-mt6797-cpu` / `cpu-sram-regulator` 失败改为延迟，配合用户态补探恢复 cpufreq |
| `0008-mt6797-wifi-report-signal-from-data-frames` | 固件关联后不再上报 beacon，RSSI 改由数据帧刷新（`iw link` 才有信号） |
| `0009-afe-register-one-component-with-dais` | AFE 拆成两个组件注册造成竞态（`CPU DAI DL1 not registered`）；改为单组件 |
| `0010-mt6797-wifi-accept-5ghz-beacons-with-ds-params` | 5 GHz beacon 只要带 DS Parameter Set 就被丢（多数 AP 都带）→ **5 GHz 扫描/关联可用** |
| `0013-panel-add-the-gemini-ssd2092-lcm-variant` | Gemini 出厂有两种 LCM（NT36672 / SSD2092）；按 LK 写下的 `/chosen/atag,videolfb` 在运行时选描述符，**同一个镜像两台机器都能出图** |
| `0028-afe-do-not-advertise-s32-capture` | AFE/ADDA capture 不再声明 S32_LE（S32 录音只有几 LSB 噪声）；PipeWire 因此用 S24_LE，**麦克风在桌面里可用** |
| `0014-mtk-dsi-restart-the-video-stream-once-after-enable` | DSI 超时/复位后 PHY lane 不再重新武装、SSD2092 又不会锁上第一帧视频流 → 恢复动作 + 启用后 300 ms 重启一次视频流，并附 `mtk_dsi_regs` 调试节点 |

补丁由 `scripts/20-prepare-kernel-gemini.sh` 自动、幂等地应用。

---

## 6. 仓库结构

```text
config.env                    # 版本/路径/命令行集中配置
Makefile                      # 构建与刷机入口（make help）
scripts/                      # 00-deps … 99-status，全部可单独运行
initramfs/init                # watchdog / usb0 / netconsole / pstore / 找根分区
patches/kernel/               # 上面 9 个补丁
patches/dts/                  # 主线路径用的 DTS（Arch 路径用 linux-gemini 自带 DTS）
patches/config/               # 内核 config fragment（cmdline 也在这里）
rootfs/overlay-linux-gemini/  # Arch rootfs 的 /etc、/usr/local/bin、固件、asound.state
rootfs/overlay/               # 主线 7.3-rc7 路径的 overlay
tools/                        # mkbootimg / unpackbootimg / mksdcard / netconsole-listen
nixos-adaptation/             # NixOS 侧已验证配置的参考副本
docs/                         # 见下
out-gemini/                   # 构建产物（不提交）
```

---

## 7. 已知缺口与影响

| 缺口 | 影响 | 状态 |
| --- | --- | --- |
| **cpuidle** | 空闲只做 WFI（+BL31 的 SPARK2 retention），没有更深的省电态 | 2026-10-27 试过 vendor 的 PSCI idle 状态（`0x0010000`）→ **挂死已回滚**；要更深必须走 SPM(SODI/DeepIdle)，见 `docs/CPUIDLE-CN.md` |
| **suspend/resume** | 合盖不睡眠；`systemctl suspend` 会被 cleanly 拒绝 | 已将 `sleep/suspend/hibernate/hybrid-sleep.target` **mask**，避免"睡死" |
| ~~WiFi 5 GHz~~ | ✅ 已修复（补丁 `0010`）：过去所有 5 GHz beacon 因带 DS Parameter Set 被丢，现在扫描/关联/数据通路都正常 | 吞吐见下一行 |
| ~~WiFi 吞吐~~ | ✅ 已修复（补丁 `0011`/`0012`）：WMM/QoS + HT20/HT40 + 接收 A-MPDU，现测 5 GHz **46 / 29 Mbit/s**（RX/TX）、2.4 GHz **47 / 26** | 硬件原始上限 433 Mbit/s（VHT80），但驱动只到 HT40 且固件每帧一次中断（≈4000 帧/s，空口只用到 1/3）→ 现实上限 ~45–50 Mbit/s，发端 A-MPDU 会让 TCP 崩，未启用；见 `docs/WIFI-RATE-CN.md` §8 |
| **BLE 连接** | BLE 扫描正常（实测发现 3 个 BLE 设备），配对/连接未验证 | 固件拒绝 LE event mask 高位，驱动按 4.0 LE 降级 |
| **WiFi 省电** | 驱动无 `set_power_save` | 无实现 |
| **蜂窝基带（CCCI）** | 无移动数据/通话/短信 | probe 长期 deferred，无驱动 |
| **GNSS / FM / 摄像头** | 无定位、无 FM、无拍照 | 无驱动 |
| **图形桌面** | 只有 console（fbcon）；panfrost 已就绪但无 Mesa/Wayland 栈 | 需另行集成 |
| **触摸方向** | 驱动/10 点正常，旋转后是否需要 swap/invert 未真机确认 | 需手指验证（`evtest`） |

---

## 8. 文档索引

| 文档 | 内容 |
| --- | --- |
| [docs/PROGRESS-CN.md](docs/PROGRESS-CN.md) | **工作进展与恢复手册**：实测快照、已完成修复、工作流（自助刷机）、待办 |
| [docs/KERNEL-STATUS.md](docs/KERNEL-STATUS.md) | 主线 7.3-rc7 路径的驱动支持矩阵（历史基线） |
| [docs/HARDWARE.md](docs/HARDWARE.md) | 硬件与引导要点（分区、PMIC、键盘、面板） |
| [docs/BOOT-TIME-CN.md](docs/BOOT-TIME-CN.md) | 46 s → 1.9 s 的完整分析、VT 日志开销、logo/console 细节 |
| [docs/BT-BATTERY-CN.md](docs/BT-BATTERY-CN.md) | 蓝牙（含 BD 地址坑）、电池/充电/限压、音频、cpufreq、A72、5 GHz 现状 |
| [docs/DESKTOPS-CN.md](docs/DESKTOPS-CN.md) | 桌面环境构建：KDE / niri / Hyprland / XFCE（macOS 风格），`make rootfs-<桌面>` |
| [docs/GEMINI-CONFIG-CN.md](docs/GEMINI-CONFIG-CN.md) | `gemini-config`：raspi-config 风格的 whiptail TUI，开关 SSH/蓝牙/WiFi/传感器/大核/音频唤醒/触摸板模式，需要重启的开关会提示 |
| [docs/TOUCHPAD-CN.md](docs/TOUCHPAD-CN.md) | **触摸屏当触摸板**（`TouchpadEmulator`）：开关、手势、systemd 单元、arm64 构建、uinput 内核选项、排错 |
| [docs/FLASHING-CN.md](docs/FLASHING-CN.md) | **刷机总纲**：usbfs 限额（长传输掉线的真因）、SPFT 时序、刷后 `authorized 0→1` 启动、失败后的冷启动 |
| [docs/DEVICES-CN.md](docs/DEVICES-CN.md) | 两台开发机 A/B：WiFi/USB 地址、免按键刷机（preloader + SPFT console）、分区写保护、音频验收 |
| [docs/ARCH-WIFI-CN.md](docs/ARCH-WIFI-CN.md) | WiFi 驱动约束（RSN/AKM/WMM）与两个 wpa_supplicant 补丁 |
| [docs/DISPLAY-LCM-CN.md](docs/DISPLAY-LCM-CN.md) | **两种屏幕（NT36672 / SSD2092）的识别、时序、黑屏排查顺序** |
| [docs/NETCONSOLE-DEBUG-CN.md](docs/NETCONSOLE-DEBUG-CN.md) | netconsole + pstore 调试手册（含真实 panic 案例） |
| [docs/IXOO-REFERENCE-CN.md](docs/IXOO-REFERENCE-CN.md) | 同类工程 `ixoo/gemini-pda-mainline` 的对照与取舍 |
| [docs/SPFLASH.md](docs/SPFLASH.md) | SP Flash Tool 全流程（含 Linux console mode 自动化） |
| [docs/FLASHING.md](docs/FLASHING.md) | 备份、recovery 槽试刷、eMMC 操作 |
| [docs/SERIAL.md](docs/SERIAL.md) | 串口调试（左侧 USB 口切 UART） |
| [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md) | 常见故障 |
| [docs/NIXOS-WIFI-KEYBOARD-ADAPTATION-CN.md](docs/NIXOS-WIFI-KEYBOARD-ADAPTATION-CN.md) | NixOS 侧 WiFi/键盘/显示适配记录（本工程的输入之一） |
| [docs/ARCHLINUX-X25-X27-WIFI-SPFLASH-CN.txt](docs/ARCHLINUX-X25-X27-WIFI-SPFLASH-CN.txt) | 随刷机包分发的中文说明 |

---

## 9. 安全与风险

- **刷机只写 p22 boot / p29 linux / 可选 p32 userdata**，绝不碰 preloader、lk、nvram、
  nvdata、protect1/2、GPT；
- 模式只用 `Download Only`，不要 `Format All + Download` / `Firmware Upgrade`；
- 首次操作前务必按 [docs/FLASHING.md](docs/FLASHING.md) 做备份；
- `suspend` 未实现，镜像已 mask 睡眠入口；`cpuidle` 未实现时设备空闲更热更耗电；
- 蓝牙「上电」（`gemini-bt power on`）会跑厂商初始化序列，历史上曾卡死过一次；
  现在驱动默认不自动上电（BlueZ `AutoEnable=false`），出问题只需断电重启。

---

## 10. 致谢

- 内核与硬件适配来自 [`georgewhewell/linux-gemini`](https://github.com/georgewhewell/linux-gemini)
  与 [`ixoo/gemini-pda-mainline`](https://github.com/ixoo/gemini-pda-mainline) 的公开研究；
  对照笔记见 [docs/IXOO-REFERENCE-CN.md](docs/IXOO-REFERENCE-CN.md)；
- Gemian / postmarketOS / Planet 社区提供了设备信息与早期引导资料；
- 本工程新增：Arch rootfs 与刷机包、netconsole/pstore 调试链路、9 个针对
  wpa_supplicant 2.12 / DVFSP 门控 / AFE 组件 / 启动耗时的修复。
