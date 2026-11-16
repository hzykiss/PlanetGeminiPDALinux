# plant-gemini-pda-linux

在 **Planet Computers Gemini PDA**（联发科 MT6797 / Helio X27）上运行
**Arch Linux ARM + `linux-gemini 7.3.4（本地移植树）` 内核**的移植工程。

本工程的目标是"能日常用的 Linux 设备"（现在是一台跑 KDE Plasma 的中文口袋电脑），
而不是研究快照：内核、rootfs、initramfs、刷机包、桌面、调试通道全部可复现，
并且每一项适配都记录实测证据。

> **一句话状态（2026-11-03）**：内核、显示（两种面板）、触摸、**整块键盘（含 Fn 层）**、
> 扬声器+麦克风（PipeWire）、电池/充电、SD 卡、8×A53 + 2×A72、cpufreq、热节流、
> **2.4 GHz + 5 GHz WiFi**、经典蓝牙 + BLE 扫描、SSH/USB 调试通道都已验证可用；
> 桌面已跑到 **KDE Plasma（中文 + fcitx5）/ Kali XFCE / niri / Hyprland / XFCE /
> NextKDE（Quickshell shell，主机交叉编译预装）**，
> 2160×1080 横屏、RDP 与截图可用；**休眠已可用（s2idle，合盖真休眠；SPM 深睡为实验开关）**，仍缺 cpuidle 深睡、
> BLE 配对连接、
> 蜂窝基带/GPS/摄像头。**整块键盘（含 Esc 与 Fn 层）已全部实测通过**。
>
> 两套可刷镜像：`make arch-x25-spflash`（Arch，KDE 桌面）、`make kali-image`（Kali
> NetHunter + XFCE）。设备侧工具 `gemini-config` 提供 raspi-config 风格的开关界面。

---

## 1. 实测数据

| 项目 | 实测值 |
| --- | --- |
| 内核 | `7.3.4-gemini-g<sha12>`（`linux-gemini` 树 + **32 个本工程补丁**，另有一份权威 DTS） |
| 启动 | **kernel 1.88 s + userspace 10.5 s ≈ 12.4 s** 到 multi-user |
| CPU | A53 ×8（16 核拓扑中 0–7）+ A72 ×2（8–9），A72 启动约 46 s 后自动上线 |
| 频率 | `schedutil`，221–1547 / 325–2002 / 338–2587 MHz（三档策略） |
| 温度 | 空闲 SOC 46–48 ℃，10 核满载 90 s → 57 ℃，无报错 |
| 显示 | 1080×2160（DRM/DSI + PWM 背光），fbcon `rotate:3`；两种面板自动识别：NT36672 / SSD2092，见 [docs/DISPLAY-LCM-CN.md](docs/DISPLAY-LCM-CN.md) |
| 触摸 | `novatek-nt36xxx`（i2c3 @0x62），10 点，x 0–1079 / y 0–2159 |
| 音频 | `mt6797-mt6351`；两台设备刷 `#99`（2026-10-30）后 PipeWire 走 `s24-32le`，扬声器不再爆音；HPL/HPR Mux=`Audio Playback`，扬声器/内置麦克风均用主机麦克风做声学验证；PipeWire 用 S24_LE（S32 采集/播放都是坏的，见 patch 0028/0029），Speaker+Mic 端点 |
| 媒体 | JPEG 硬解/硬编（`mtk-jpeg`，patch 0030 修好 M2M drain）+ **H.264/HEVC/VP9 硬解已跑通**（`mt6797-vdec` + VA-API，1080p 输出与软解逐字节相同，CPU 5.7 核→0.9 核）；`tools/gemini-media-check.sh` 可复测 |
| 电池 | `bq25890` 充电器 + `mt6351-fuel-gauge` 电量（gemini-pda-mainline 的方案：counter + OCV、学满充/学内阻，power supply 名 `battery`） |
| WiFi | 2.4 GHz + **5 GHz**（5180/5280/5320 实测关联，-45 dBm）；**WMM + HT40 + 接收 A-MPDU** 已启用。2026-10-30 修正后复测（host 放在另一频段）：**5 GHz 与 2.4 GHz 相当，5 GHz 略好**——A 5 GHz **46 / 29 Mbit/s**、B 5 GHz **47 / 29**，B 2.4 GHz **47 / 26**；A 的 2.4 GHz 只有 -63 dBm（B 同位置 -39 dBm，疑似天线问题）故仅 25 / 18。两台均 `home`(5 GHz) 优先 30、`home24`(2.4 GHz) 回退 10。硬件上限 433 Mbit/s（1×1 11ac VHT80），驱动只到 HT40，实测受**每帧一次中断**（≈4000 帧/s）限制，见 `docs/WIFI-RATE-CN.md` |
| 蓝牙 | 经典 BR/EDR 扫描到设备；BLE 扫描到 BLE 设备（连接未测） |
| 充电器类型 | ✅ MT6351 BC1.1 检测（`mt6351-usb` 的 `usb_type`，chrdet 中断驱动），输入限流按 SDP/DCP/CDP 自动调整 | 见 `docs/BT-BATTERY-CN.md` |
| 蓝牙语音 | 驱动 + 独立声卡就绪（`mt6797-btcvsd`，CONSYS SRAM ↔ PCM） | 端到端通话要真蓝牙耳机验证，见 `docs/BTCVSD-CN.md` |
| SD 卡 | 58.2 GiB SDXC，开机 0.65 s 枚举 |
| 键盘 | 逐键实测（`tools/keymap-probe.py`）：字母/数字/Enter/Tab 就是标准 US；`Del` 上报 `KEY_BACKSPACE`、`\|:` 键 `KEY_APOSTROPHE`、`Sym` 键 `KEY_COMMA`、`.?` 键 `KEY_DOT`。**Fn 层在 keyd 里**（Fn 上报 `KEY_LEFTMETA`），XKB 只补 4 个键；键位表见 `docs/gemini-keymap-check.xlsx` |
| 桌面 | KDE Plasma 6（zh_CN + fcitx5，2160×1080，scale=1）/ Kali XFCE(labwc) / niri / Hyprland / XFCE；xorg-xwayland 可用，**X11 会话不行**（DSI 驱动在 CRTC 重编程后不返回） |
| 输入 | `TouchpadEmulator` 把触摸屏当触摸板（相对模式），另有绝对模式；`gemini-config nonint do_touchpad` 切换 |
| 引导 | LK Android-v0 boot image（p22，16 MiB），initramfs 找 `LABEL=GEMINIROOT` |

---

## 2. 快速开始

### 2.1 构建

```bash
make deps                 # 主机依赖（clang/lld、cpio、docker…）
make sources-gemini       # 拉取并锁定 linux-gemini 7.3.4（本地移植树）
make kernel-gemini        # Image.gz + DTB + 内核模块
make initramfs-gemini     # busybox initramfs（含 netconsole / pstore / USB 调试）
make bootimg-gemini       # → out-gemini/gemini-boot.img
make rootfs-gemini        # Arch Linux ARM rootfs（docker + qemu-user）
make rootfs-kde           # 同上 + KDE Plasma 桌面（另有 niri / hyprland / xfce / nextkde）
make arch-x25-spflash     # → out-gemini/gemini-archlinux-x25-wifi-spflash.zip
make arch-x25-spflash-nextkde  # NextKDE 版本：rootfs + 主机交叉编译 + 打包
make rootfs-repack        # 只把改过的 rootfs 树重新打成 ext4 镜像（不重建 rootfs）
make kali-image           # → out-kali/gemini-kali.img（Kali NetHunter + XFCE）
```

`make kernel-gemini` 每次都会把 `patches/dts/mt6797-gemini-pda-linux-gemini.dts` 整份装进
内核树——**改 DT 只改这个文件**，不要再去动那些老的 dts 补丁。

想要 zsh + powerlevel10k + Nerd Font + fastfetch（默认是 bash）就在前面加
`GEMINI_SHELL_EXTRAS=1`：它会把登录 shell 换成 zsh，并把 `~/.bash_profile` 复制成
`~/.zprofile`（这个镜像没有显示管理器，桌面是 tty1 的登录 shell 拉起来的，zsh 不读
`bash_profile`）。细节见
[docs/DESKTOPS-CN.md](docs/DESKTOPS-CN.md) 的「可选增强」一节。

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
→ Download Succeeded`。

**C. 一条命令（日常用这个）**：`scripts/81-spft-flash.sh` 把上面那套全包了——生成
只刷一个分区的 scatter、起 SPFT、等 `Search usb`、ssh 让设备重启、抓 preloader、
等 `Download Succeeded`：

```bash
DEVICE_PASSWORD=gemini ./scripts/81-spft-flash.sh --reboot 10.15.20.83           # 刷 boot
DEVICE_PASSWORD=gemini ./scripts/81-spft-flash.sh -p linux --reboot 10.15.20.83 out-gemini/gemini-rootfs.img
```

**引导程序（LK）本身也能改**：`make lk-gemini` 从厂商 LK 源码编出
`out-gemini/lk.bin`，里面带启动菜单（boot / boot2 / boot3 / recovery / fastboot /
关机，可三系统启动），**键盘方向键 + Enter / 数字键**直接选，键盘没响应时电源键
轻按换项、按住 1.2 秒启动；`./scripts/81-spft-flash.sh -p lk out-gemini/lk.bin
--reboot 10.15.20.83` 刷入，细节和救砖方法见 [docs/LK-CN.md](docs/LK-CN.md)。

前提：`usbfs_memory_mb ≥ 32`（见 [docs/FLASHING-CN.md](docs/FLASHING-CN.md)），
失败**不要立刻重试**（设备会停在 DA 模式，只能长按电源 10 s 冷启动）。**驱动模块（`mt6797-wifi.ko` 等）不需要刷机**：
`scp` 到 `/usr/lib/modules/<kver>/…` 后 `depmod -a` + 重启即可。

### 2.3 登录

```text
Arch 镜像：root / gemini   默认密码：gemini（gemini 自启 Plasma，无显示管理器）
Kali 镜像：root / kali     默认密码：toor / kali（kali 自启 XFCE）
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
| `gemini-time-sync` | 校时：HTTP `Date:` 头 + 状态文件/单调时钟兜底（本网络封了 UDP/123、RTC 没电池）；`--status`/`--check`/`--force` |
| `gemini-wifi-power` | WiFi 省电状态（驱动未实现，仅报告） |
| `gemini-wifi-recover` | 唤醒/开盖后把消失的 wlan0 逐级救回来：等待自愈 → 重载 `mt6797-wifi` → 连 CONSYS 一起 reload；网卡在却 40 s 连不上也会升级为重载驱动；`--status` 只看现状，配置 `/etc/gemini/wifi-recover.conf` |
| `gemini-wifi-watch` | WiFi 看门狗（`gemini-wifi-watch.timer`，每 90 s）：网卡在但连续 2 次没有 IPv4 → 调 `gemini-wifi-recover`；网卡整个不见则直接交给它。`touch /etc/gemini/no-wifi-watch` 可关 |
| `gemini-keymap` | `gb / us` 控制台键盘切换 |
| `gemini-config` | raspi-config 风格的 whiptail 界面（ssh/bt/wifi/校时/传感器/大核/CPU 全频段/GPU 高频/音频唤醒/触摸板模式）：**空格**切换、回车应用、Esc 返回；`nonint do_<f> 0\|1` 可脚本化 |
| `gemini-output-rotate` / `gemini-display-scale` | 面板转 90°（labwc/XFCE 用）与缩放（`1.5` 等），存 `~/.config/gemini-display.conf` |
| `gemini-screenshot` | 截图（Fn+R 调它）：找 seat0 用户 → Spectacle D-Bus，非 KDE 回落 `grim` |
| `gemini-touchpad-check` | 触摸屏绝对/相对模式判定（`gemini-touchpad.service` 的 `ExecCondition`） |
| `gemini-session-type` / `gemini-session-guard` | X11/Wayland 会话切换与看门狗（X11 目前不可用） |
| `gemini-usb-gateway` | 给 USB gadget 侧配默认路由（`10.15.x.x → .1`，metric 1000） |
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
| `0001-netconsole` | 把 NETCONSOLE 移出 NET_CORE 菜单守卫，不必编整个网络栈 |
| `0002-mt6797-wifi RSN` | wpa_supplicant 2.12 的 RSN IE 同时声明 PSK + PSK-SHA256，驱动只接受 1 个 → 连不上任何 WPA2 |
| `0003-mt6797-wifi assoc IEs` | 容忍但不转发厂商 IE（WMM），否则关联请求被驱动白名单拒绝 |
| `0004-mt6797-dvfsp probe` | 45 s 的 late 采样不再阻塞 probe，开机 46 s → 1.9 s |
| `0005-i2c6` | handoff 未就绪时 `-EPROBE_DEFER`，而不是整轮启动都不可用 |
| `0006-dts: DRM at boot` | 去掉 `mediatek,drm-on-demand`，让 DRM 在 logo 数据释放前注册 → 企鹅可见 |
| `0007-clk / cpu-sram` | DVFSP 未就绪时改为延迟，配合用户态补探恢复 cpufreq |
| `0008-mt6797-wifi RSSI` | 固件关联后不再上报 beacon，RSSI 改由数据帧刷新 |
| `0009-AFE 单组件` | 拆成两个组件注册造成 `CPU DAI DL1 not registered` |
| `0010-mt6797-wifi 5 GHz` | 带 DS Parameter Set 的 5 GHz beacon 被丢 → 5 GHz 扫描/关联可用 |
| `0011-mt6797-wifi RX backlog` | 有界 RX 积压续跑（`rx_work` 重挂），吞吐前提 |
| `0012-mt6797-wifi WMM/HT/A-MPDU` | WMM/QoS + HT20/HT40 + 接收 A-MPDU，速率 46/29 Mbit/s |
| `0013-panel: SSD2092` | 第二种 LCM（SSD2092），按 `/chosen/atag,videolfb` 运行时选描述符，一个镜像两台机器都出图 |
| `0014-mtk-dsi 恢复` | PHY 重新武装 + 启用后 300 ms 重启一次视频流，附 `mtk_dsi_regs` |
| `0015-console 字体` | 把 Terminus 12x24 编进内核（`fbcon=font:TER12x24`），180×45 网格 |
| `0017-touch: SSD20xx` | Solomon SSD20xx 驱动（第二种 LCM 的触摸），新驱动 + Kconfig/Makefile |
| `0018-dts: 关加速度计` | 否则 KWin 跟姿态转屏，横屏保不住 |
| `0019-dts: 关环境光` | 亮度手动（传感器留着给 `gemini-config` 开关，见 0031） |
| `0020-dts: eMMC DDR52/HS200` | 应用启动快一截 |
| `0021-dts: 簇容量` | `capacity-dmips-mhz`，调度器才会用 A72 |
| `0022-touch: 跳过不存在的控制器` | 两块板都带两个触摸节点，按 `/chosen/atag,videolfb` 跳过没有的那颗（否则共享 EINT 被占死） |
| `0023-dts: microSD 高速` | SD 高速 50 MHz / 3.3 V（UHS 实测不稳，见 0026） |
| `0024-mtk-sd 采样/调参` | `mediatek,iocon`/`pad-tune` + debugfs 调参口，找这块板的采样延迟 |
| `0025-dts: eMMC HS400` | 把 data-strobe 引脚 mux 出来跑 HS400 |
| `0026-dts: microSD pad` | 时钟引脚、驱动强度、上拉补齐 |
| `0027-power: 电量/充电` | 电池 health/energy 属性；充电器安全定时器 + ICO |
| `0073-0077 电量计换主线方案` | MT6351 AUXADC（BATADC/BAT_TEMP）+ `mt6351-fuel-gauge`（counter + OCV、学满充 Q、学内阻 R）；自研 fgadc 的 0036/0037/0039/0044/0046/0050 停用 |
| `0078-0085 从 gemini-pda-mainline 移植` | 声卡随系统挂起（0655）、memif HDALIGN（0712）、aw8736（0395）、panel 8bpc（0500）、矩阵键盘一次数组读 + ghost filter（0362-0365）、mtk-sd 卡断电窗口（0758）、mtu3 总线 suspend（0632）、musb/phy 卫生（0607/0616） |
| `0086-0088 Bluetooth 语音 / fusb301 / GNSS 引导` | btcvsd 声卡（CONSYS SRAM ↔ PCM，含上游 0527/0528/0531/0537/0538/0540）；fusb301 状态更新加锁 + sleep PM ops + shutdown 留在 sink（0595/0597/0623/0624/0631）；GNSS 内核从 gnss_dsp_6797.bin 引导 DSP（0636 的做法） |
| `0089-0105 mmc / PM:EM / 充电器类型 / 视频硬解 / 门控 / WiFi / 音频域 / 相机` | 0774 单块标志复位、0766 EM 只给有 perf domain 的核重试、0685+0717+0765 MT6351 BC1.1 充电器类型（chrdet 中断）、0697+0727-0753 MT6797 stateless 视频解码器（DT 默认关）、0698/0716 只读诊断模块、0099 VDEC 电源域不再沿用 loader 状态 ；0100 关掉 loader 留下的基础设施门控（24 道，SPM 深睡前提）；0101 WiFi 固件重下不进挂起窗口（避免终局 -108）；0102 MT6797 `audio` 域补上 infra 26 MHz 总线时钟（挂起时 SRAM 掉电握手才回得来 ack，之前音频域整个 s2idle 期间都带电） ；0104 hi556 白平衡/翻转控件（seninf 还没走 subdev，先备着）；0105 WiFi 醒后头 10 s 拒绝扫描（`scan_guard_ms`，避免 scan work 摸到坏 HIF 打 -110）|
| `0106-0113 VDEC 时钟 / SPM mem / WiFi 唤醒 / 摄像头 subdev` | 0106 VDEC `clk_mhz`/`max_clk_mhz` 实验参数；0107 SPM `mem` 驱动（不默认加载）、0108 `mtk_wdt.suspend_keep_running` 可写；0109 WiFi suspend 前等 scan/join 收尾、`bss_parse` 信任 beacon 的 DS/HT 信道；0110 suspend 期间 CCI 不再 fence DVFSP；0111 SPM `stop_at` 分段调试参数；0112 EMI-MPU 受控 reclaim（B 实测深睡醒后 WiFi/BT 恢复、无需重启）；0113 seninf 与 sensor 真正协商格式（1296×972、flip 后 SRGGB10/MBRA 可流） |
| `0028-AFE: S32 capture` | S32 录音只有几 LSB 噪声 → 不再声明，PipeWire 用 S24_LE |
| `0029-AFE: S32 playback` | AFE `8_24` memif 把 32-bit 采样变成 3/5/7/9 kHz 镜像 → 扬声器嗡嗡声 |
| `0030-mtk-jpeg m2m drain` | 补齐 EOS/LAST，MJPEG 硬解/硬编不再只出一帧就卡死 |
| `0031-dts: 保留传感器` | BMI160/STK3310 留在 DT 里，由 `gemini-config` 决定 bind 不 bind |
| `0032-dts: Esc 的矩阵格子` | row7 col3–6 四个空格子映射成 `KEY_ESC`。**留作保险**：这台机器的 Esc 实际是 PMIC 电源键（keyd 里拆 tap/hold），补丁对当前硬件无作用 |

DTS 的改法变了（2026-11-03）：`patches/dts/mt6797-gemini-pda-linux-gemini.dts` 是**整份权威
DTS**，`20-prepare-kernel-gemini.sh` 在打完补丁后把它覆盖进内核树。原因是一打补丁
（0006、0018…0031、0032）都动 DT，其中几份是照着别的基线写的、hunk 早已对不上，
树里的 DT 才是真正刷进设备的那份。**以后改 DT 只改这个文件**；补丁里残留的 DT hunk
只作历史记录。同理，0013/0017/0022/0024/0027 都按当前树重新生成过，保证
「干净源码 + 补丁 + 权威 DTS」逐字节等于刷机用的树。

补丁由 `scripts/20-prepare-kernel-gemini.sh` 自动、幂等地应用。

---

## 6. 仓库结构

```text
config.env                    # 版本/路径/命令行集中配置
Makefile                      # 构建与刷机入口（make help）
scripts/                      # 00-deps … 99-status，全部可单独运行
scripts/rootfs/               # 镜像构建分层：build.sh（公共）+ desktops/<flavour>.sh（各桌面）
initramfs/init                # watchdog / usb0 / netconsole / pstore / 找根分区
patches/kernel/               # 111 个内核补丁（见上一节）
patches/dts/                  # mt6797-gemini-pda-linux-gemini.dts = 权威板级 DTS
patches/config/               # 内核 config fragment（cmdline 也在这里）
rootfs/overlay-linux-gemini/  # Arch rootfs 的 /etc、/usr/local/bin、固件、asound.state
rootfs/desktop-configs/       # 桌面模板：kde / niri / hyprland / xfce / kali，                              #   以及 keyd 的键盘映射和 symbols/gemini
rootfs/overlay/               # 主线 7.3-rc7 路径的 overlay
tools/                        # 键盘测量/注入、mkbootimg、netconsole、usbfs、qemu-test
nixos-adaptation/             # NixOS 侧已验证配置的参考副本
docs/                         # 见下
out-gemini/ out-kali/ out/    # 构建产物（不提交）
```

---

## 7. 已知缺口与影响

| 缺口 | 影响 | 状态 |
| --- | --- | --- |
| **cpuidle / mem 深睡** | 空闲只做 WFI（+BL31 的 SPARK2 retention），没有 cpuidle 省电态；`mem` 深睡也未打通 | 2026-10-27 试过 vendor 的 PSCI idle 状态（`0x0010000`）→ **挂死已回滚**；要更深必须走 SPM(SODI/DeepIdle)，见 `docs/CPUIDLE-CN.md`；2026-11-15 的 0107+0110+0112 已让 `mem` 进入/唤醒并在醒后重新 claim CONNSYS（`gemini-deep-suspend`），B 实测 WiFi/BT 恢复、无需重启；**开盖 EINT 唤醒也已验证**（25 s deep 在 22 s 被唤醒）。`gemini-config` 新增「合盖 SPM 深睡（实验）」`liddeep`，默认关；日常仍用 s2idle，见 `docs/CPUIDLE-CN.md` / `docs/OPTIMIZE-TODO-CN.md` §38/§41 |
| ~~suspend/resume~~ | ✅ **s2idle 可用**（2026-11-09 打通，2026-11-12 补齐多轮合盖循环）：`echo freeze` 进出正常，RTC 唤醒、硬件看门狗、醒后兜底三道保险；合盖"真休眠"会一直睡到开盖（每轮解绑 mtu3 → 冻 → 绑回，睡醒后等 WiFi 自愈完再睡），**默认开**（"合盖省电"深省电那套 2026-11-12 已整套删除：SoC 停下来以后那些动作多余，且断 WiFi 会偶发丢网卡） | 见 `docs/SUSPEND-CN.md`。**WiFi 在 s2idle 后只能靠驱动自愈，绝不可为了省电 unbind 驱动或 `radio off`**（-108 是终局，只能冷启动）；2026-11-14 晚起音频电源域也能真正断电（补丁 0102，之前每次挂起都报 `Failed to power off domain audio … -110`），并新增 `gemini-wifi-watch` 看门狗兜住"驱动 restart 过之后扫描能用却永远关联不上"的状态；vendor 的 `mem` 深睡已可通过 0107/0110/0112 进入（`gemini-deep-suspend`，实验开关 `liddeep`）；`systemctl suspend` 目标仍 mask，日常统一走 `gemini-suspend` |
| ~~WiFi 5 GHz~~ | ✅ 已修复（补丁 `0010`）：过去所有 5 GHz beacon 因带 DS Parameter Set 被丢，现在扫描/关联/数据通路都正常 | 吞吐见下一行 |
| ~~WiFi 吞吐~~ | ✅ 已修复（补丁 `0011`/`0012`）：WMM/QoS + HT20/HT40 + 接收 A-MPDU，现测 5 GHz **46 / 29 Mbit/s**（RX/TX）、2.4 GHz **47 / 26** | 硬件原始上限 433 Mbit/s（VHT80），但驱动只到 HT40 且固件每帧一次中断（≈4000 帧/s，空口只用到 1/3）→ 现实上限 ~45–50 Mbit/s，发端 A-MPDU 会让 TCP 崩，未启用；见 `docs/WIFI-RATE-CN.md` §8 |
| **BLE 连接** | BLE 扫描正常（实测发现 3 个 BLE 设备），配对/连接未验证 | 固件拒绝 LE event mask 高位，驱动按 4.0 LE 降级 |
| **WiFi 省电** | 驱动无 `set_power_save` | 无实现 |
| **蜂窝基带（CCCI）** | 无移动数据/通话/短信 | probe 长期 deferred，无驱动 |
| ~~FM~~ | ✅ **能收音出声**（2026-11-08）：调谐/立体声/RDS + CONSYS I2S 软件回环到 PipeWire，`fm` / `fmscan` / `gemini-radio` GUI + 托盘 | 见 `docs/FM-CN.md`；九个频点（90.9–91.2、103.8–104.2 MHz）驱动拒绝 |
| **摄像头** | 🚧 **前摄 + 真 V4L2 subdev + 图形界面已通**（2026-11-15）：Hi-556 + mt6797-seninf，`/dev/media1` 里 hi556(`/dev/v4l-subdev1`)→seninf(`/dev/v4l-subdev0`)→camsv0(`/dev/video3`)；1296×972/2592×1944 Bayer、红蓝平衡/增益/曝光/翻转/测试图案可用（0113 协商格式）；**`gemini-camera`** 预览/拍照（菜单“Gemini 摄像头”，约 20 fps，存 `~/图片/GeminiCamera/`）；`tools/camera-frame-to-color.py` 出彩色。**无 ISP（LSC/标定 AWB/降噪/3A）**；后摄 MAIN 口无模块（i2c2 0x28 无 ACK） |
| **视频硬解** | ✅ `mt6797-vdec` + VA-API（`LIBVA_DRIVER_NAME=v4l2_request`）实测：1080p 300 帧输出与软解**逐字节一致**，**77 fps**（442 MHz；去瓦片跑在后台线程，与下一帧解码重叠），CPU ~0.9 核（软解 5.7 核）；`ffmpeg -hwaccel vaapi -vaapi_device /dev/dri/renderD128 -i in.mp4 -f null -` 即可。软/硬解可在 `gemini-config` 里切（`gemini-vdec`） | 见 `docs/VIDEO-DECODE-CN.md` |
| **空闲熄屏** | ✅ `gemini-idle-dim`：读 `/dev/input/event*` 的**真实输入**（`gemini-input-activity`，兼容 keyd/TouchpadEmulator 的 EVIOCGRAB），空闲 300 s 后只关背光（不走 DRM DPMS，避免 mtk-drm 面板"背光还亮、画面冻住"），按键/触摸立即恢复；有 `idle` 抑制锁或 RDP 会话时不熄；合盖让路给 `gemini-lid-power` | 见 `docs/OPTIMIZE-TODO-CN.md` §40（§37 的 IdleHint 判据已废弃） |
| **GNSS** | ⚠️ DSP 由**内核**从固件引导（`gnss_dsp_6797.bin`），每秒出测量帧，**但没有定位** | 缺解算器 + 星历字段未标定，见 `docs/GNSS-CN.md`、`docs/GNSS-DSP-BOOT-CN.md` |
| ~~图形桌面~~ | ✅ KDE Plasma / Kali XFCE(labwc) / niri / Hyprland / XFCE / **NextKDE（Quickshell）**，2160×1080；**X11 会话不可用**（Xorg 在 DSI 重编程后卡住，已回退到 Wayland） | 见 `docs/DESKTOPS-CN.md`、`docs/NEXTKDE-CN.md` |
| ~~触摸方向~~ | ✅ 面板 `rotation=270` + 合成器 transform；labwc 需 libinput 校准矩阵（XFCE 镜像专用，KDE/niri 不能装） | 已 4 角实测 |
| ~~键盘~~ | ✅ 逐键实测 + keyd Fn 层 + XKB 四键覆盖 + 控制台 map；**Esc = PMIC 电源键，keyd 里 tap→Esc / 长按 ≥1 s→电源菜单（从按下计时）**（2026-11-03 实机确认） | 见 `docs/DESKTOPS-CN.md` 键盘章节 |
| ~~闲置关屏~~ | ✅ 各桌面都关掉"空闲关屏"：DSI 面板不响应 DPMS 关且不灭背光，关屏后画面停在最后一帧（看着像死机） | `docs/DESKTOPS-CN.md` |
| **上游化** | `patches/kernel/` 里 111 个补丁文件（编号到 0113，含历史备份/重复编号）仍是树外补丁（2 个纯 DTS 已被权威板级 DTS 取代），只有显示/USB/WiFi 之外的部分上游早已有 | `docs/KERNEL-STATUS.md` 是主线路径的基线；当前剩余项见 `docs/OPTIMIZE-TODO-CN.md` §41 |

---

## 8. 文档索引

| 文档 | 内容 |
| --- | --- |
| [docs/LK-CN.md](docs/LK-CN.md) | **LK（引导程序）+ 启动菜单**：源码来源、为什么不能直接 make、菜单操作、刷机与回滚 |
| [docs/VIDEO-DECODE-CN.md](docs/VIDEO-DECODE-CN.md) | 视频硬解（VDEC）：三个真因（vdecpll、dma-heap、ffmpeg 用法）、后台去瓦片线程（+48%）、逐字节对比数据、剩余优化 |
| [docs/PROGRESS-CN.md](docs/PROGRESS-CN.md) | **工作进展与恢复手册**：实测快照、已完成修复、工作流（自助刷机）、待办 |
| [docs/OPTIMIZE-TODO-CN.md](docs/OPTIMIZE-TODO-CN.md) | **待优化 / 待移植清单**（41 节 + 基线实测数据 + 逐条状态；当前剩余项汇总在 §41） |
| [docs/TODO-CN.md](docs/TODO-CN.md) | **NextKDE 专项待优化清单**（2026-11-05 基线）：键盘轮询、音频栈、sugov、shell 定时器、内存、开机前 3 项；部分已被 0049/32M 等后续改动超越，见文首更新说明 |
| [docs/KERNEL-STATUS.md](docs/KERNEL-STATUS.md) | 主线 7.3-rc7 路径的驱动支持矩阵（历史基线） |
| [docs/HARDWARE.md](docs/HARDWARE.md) | 硬件与引导要点（分区、PMIC、键盘、面板） |
| [docs/BOOT-TIME-CN.md](docs/BOOT-TIME-CN.md) | 46 s → 1.9 s 的完整分析、VT 日志开销、logo/console 细节 |
| [docs/BTCVSD-CN.md](docs/BTCVSD-CN.md) | 蓝牙语音 btcvsd：CONSYS SRAM ↔ PCM、DT 节点、五个上游修整、声卡验证 |
| [docs/FUSB301-CN.md](docs/FUSB301-CN.md) | Type-C CC 控制器 fusb301：状态更新加锁、sleep PM ops（-95 的根因）、shutdown 留在 sink |
| [docs/BT-BATTERY-CN.md](docs/BT-BATTERY-CN.md) | 蓝牙（含 BD 地址坑）、电池/充电/限压、音频、cpufreq、A72、5 GHz 现状 |
| [docs/BUILD-LAYOUT-CN.md](docs/BUILD-LAYOUT-CN.md) | **构建脚本分层**：改一个桌面只动 `desktops/<flavour>.sh`；含"改哪里"决策表 |
| [docs/DESKTOPS-CN.md](docs/DESKTOPS-CN.md) | 桌面环境构建：KDE / niri / Hyprland / XFCE（macOS 风格），`make rootfs-<桌面>` |
| [docs/NEXTKDE-CN.md](docs/NEXTKDE-CN.md) | **NextKDE（Quickshell shell）**：在主机上交叉编译再装进镜像（clang + lld + rootfs 当 sysroot，约 5 分钟）、`make nextkde-bake`、kosctl 补丁与四个坑、复现清单 |
| [docs/GEMINI-CONFIG-CN.md](docs/GEMINI-CONFIG-CN.md) | `gemini-config`：raspi-config 风格的 whiptail TUI（空格切换/回车应用/Esc 返回），开关 SSH/蓝牙/WiFi/自动校时/传感器/大核/CPU 全频段/GPU 高频/音频唤醒/触摸板模式；含 `gemini-time-sync` 的三层校时方案 |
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
| [docs/KALI-CN.md](docs/KALI-CN.md) | **Kali NetHunter 镜像**：rootfs 来源与那条坑（uid 1000/setuid/缺文件）、首启装桌面、音频 UCM、systemd 单元对齐、桌面模板 |
| [docs/TOUCHPAD-CN.md](docs/TOUCHPAD-CN.md) | 触摸屏当触摸板（`TouchpadEmulator`）：手势、unit、arm64 构建、uinput |
| [docs/WIFI-RATE-CN.md](docs/WIFI-RATE-CN.md) | WiFi 速率剖析：每帧一次中断的上限、A-MPDU 取舍 |
| [docs/CPUIDLE-CN.md](docs/CPUIDLE-CN.md) | cpuidle 尝试与回滚（PSCI idle 状态会挂死） |
| [docs/VALIDATION-CN.md](docs/VALIDATION-CN.md) | 各子系统的验收脚本与预期输出 |
| [docs/PORTING.md](docs/PORTING.md) · [docs/REFERENCES.md](docs/REFERENCES.md) | 移植步骤总览与参考链接 |
| [docs/SPFLASH-NO-SD.md](docs/SPFLASH-NO-SD.md) | 没有 SD 卡时用 SPFT 直接刷 eMMC |
| [docs/ARCHLINUX-X25-X27-WIFI-SPFLASH-CN.txt](docs/ARCHLINUX-X25-X27-WIFI-SPFLASH-CN.txt) | 随刷机包分发的中文说明 |

---

## 9. 安全与风险

- **刷机只写 p22 boot / p29 linux / 可选 p32 userdata**，绝不碰 preloader、lk、nvram、
  nvdata、protect1/2、GPT；
- 模式只用 `Download Only`，不要 `Format All + Download` / `Firmware Upgrade`；
- 首次操作前务必按 [docs/FLASHING.md](docs/FLASHING.md) 做备份；
- 休眠是 **s2idle**（`gemini-suspend`），睡眠入口仍 mask，合盖由 `gemini-lid-power` 负责；
  唤醒后 USB 网卡（usb0）会自动恢复（重新探测 fusb301），WiFi 需 10–40 s 重连；
- `cpuidle` 未实现时设备空闲更热更耗电；
- 蓝牙「上电」（`gemini-bt power on`）会跑厂商初始化序列，历史上曾卡死过一次；
  现在驱动默认不自动上电（BlueZ `AutoEnable=false`），出问题只需断电重启。

---

## 10. 致谢

- 内核与硬件适配来自 [`georgewhewell/linux-gemini`](https://github.com/georgewhewell/linux-gemini)
  与 [`ixoo/gemini-pda-mainline`](https://github.com/ixoo/gemini-pda-mainline) 的公开研究；
  对照笔记见 [docs/IXOO-REFERENCE-CN.md](docs/IXOO-REFERENCE-CN.md)；
- Gemian / postmarketOS / Planet 社区提供了设备信息与早期引导资料；
- 本工程新增：Arch/Kali rootfs 与刷机包、桌面与中文输入、键盘逐键实测与 keyd Fn 层、
  `gemini-config`、触摸板模拟、netconsole/pstore 调试链路，以及 32 个针对
  wpa_supplicant 2.12 / DVFSP 门控 / AFE 组件 / DSI 恢复 / 启动耗时的修复。
