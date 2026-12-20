# plant-gemini-pda-linux

在 **Planet Computers Gemini PDA**（联发科 MT6797 / Helio X27）上运行
**Arch Linux ARM + `linux-gemini 7.3.10（本地移植树）` 内核**的移植工程。

本工程的目标是"能日常用的 Linux 设备"（现在是一台跑 KDE Plasma 的中文口袋电脑），
而不是研究快照：内核、rootfs、initramfs、刷机包、桌面、调试通道全部可复现，
并且每一项适配都记录实测证据。

> **一句话状态（2026-12-20）**：内核已滚到主线 **stable v7.3.10**（Gemini 支持整体移植，
> 版本名默认 `7.3.10-gemini`，`KERNEL_LOCALVERSION_SHA=1` 时才是 `7.3.10-gemini-g<sha12>`；
> 两台设备已刷入并验收），
> **引导链改为 U-Boot**（p22；上游 `miromraz/u-boot@32c7ef6a` + `patches/uboot` 的三个补丁（`/chosen` 回放 + 充电保活/坏启动自恢复 + 图形启动菜单），
> 修复后启动 ~11 s、GPU/cpufreq/A72 全部正常），
> 性能侧本轮再拿下 **ThinLTO**（`#239`，B 启动 12.6 s）、**libva 多帧在飞**（1080p 硬解 -7.5%）、
> **IRQ 亲和**（VDEC→cpu8、WiFi/GPU/JPEG→cpu9）与 **A72 回归修复**（`cpufreq-dt` 必须先让 preflight 认领 OPP 表），
> 显示（两种面板）、触摸、**整块键盘（含 Fn 层）**、扬声器+麦克风、电池/充电、SD 卡、
> **8×A53 + 2×A72 三簇全开**、cpufreq、热节流、**2.4/5 GHz WiFi**、经典蓝牙 + BLE 扫描、
> **音频、FM 收音、摄像头、JPEG 与 H.264/HEVC/VP9 硬解**、GNSS（有测量无定位）、
> **s2idle 合盖休眠**、SSH/USB/RDP 调试通道全部在新内核上复测通过；
> 桌面跑 **KDE Plasma（中文 + fcitx5）**，另有 Kali XFCE / **niri + DMS** / Hyprland / XFCE / NextKDE。
> 设备侧适配体检脚本 `tools/device-acceptance-check.sh` 在当前镜像上 **0 FAIL**
> （B 机 129 OK / 1 WARN，A 机 127 OK / 3 WARN；WARN 都是开机后已经滚出 journal 的识别日志）。
>
> 两套可刷镜像：`make rootfs-kde` / `make arch-x25-spflash`（Arch，KDE 桌面）、
> `make kali-image`（Kali NetHunter + XFCE）。设备侧 `gemini-config` 提供 raspi-config 风格开关。

---

## 1. 实测数据

| 项目 | 实测值 |
| --- | --- |
| 内核 | `7.3.10-gemini`（默认不带提交号；`KERNEL_LOCALVERSION_SHA=1` → `7.3.10-gemini-g<sha12>`，提交号另记在 `out-gemini/kernel-source-sha.txt`）：主线 **stable v7.3.10** + linux-gemini 的 Gemini 支持整体移植（改动在 `sources/linux-gemini` 的 git 历史里；7.2.9 时代的 113 个补丁已归档，见 §5）。默认开 **ThinLTO**（`CONFIG_LTO_CLANG_THIN`，`patches/config/gemini-arch-linux-gemini.fragment`） |
| 启动 | **A `1.60 + 9.33 = 10.94 s`、B `2.82 + 8.97 = 11.79 s`**（multi-user 8.91 / 8.79 s；含 `ldconfig` 不再跑、`systemd-udev-settle` 已从链路摘掉的收益）；LTO 内核（`#239`）B 实测 `2.89 + 9.74 = 12.63 s`（multi-user 9.38 s） |
| 适配体检 | `tools/device-acceptance-check.sh`：**A 127 OK / 3 WARN / 0 FAIL、B 129 OK / 1 WARN / 0 FAIL**（显示/键盘/音频/FM/相机/硬解/GNSS/电量/CPU 三簇/GPU/休眠/网络/内核配置；WARN = 滚出 journal 的识别日志） |
| CPU | A53 ×8（16 核拓扑中 0–7）+ A72 ×2（8–9），A72 启动约 46 s 后自动上线 |
| 频率 | `schedutil`，硬件上限 1547 / 2002 / 2587 MHz（`policy0/4/8`），实际被 `battery-headroom` 压到 **1391 / 1495 / 1495 MHz**（电芯老化 + SDP 口 500 mA；换电池 + 3 A PD 可恢复）；A72 由 fail-closed 的 admission 计划上线，见 §5.1 |
| GPU | panfrost（Mali-T880），devfreq 238–**442.5 MHz**（`gemini-gpu-freq` 夹上限：本板 GPU 时钟父频只到 500.5 MHz，520 档实测掉帧翻倍并触发 bus fault） |
| 温度 | 空闲 SOC 46–48 ℃，10 核满载 90 s → 57 ℃，无报错 |
| 显示 | 1080×2160（DRM/DSI + PWM 背光），fbcon `rotate:3`；两种面板自动识别：NT36672 / SSD2092，见 [docs/DISPLAY-LCM-CN.md](docs/DISPLAY-LCM-CN.md) |
| 触摸 | `novatek-nt36xxx`（i2c3 @0x62），10 点，x 0–1079 / y 0–2159 |
| 音频 | `mt6797-mt6351`；两台设备刷 `#99`（2026-10-30）后 PipeWire 走 `s24-32le`，扬声器不再爆音；HPL/HPR Mux=`Audio Playback`，扬声器/内置麦克风均用主机麦克风做声学验证；PipeWire 用 S24_LE（S32 采集/播放都是坏的，相关改动见归档的 0028/0029），Speaker+Mic 端点 |
| 媒体 | JPEG 硬解/硬编（`mtk-jpeg`，M2M drain 已修）+ **H.264/HEVC/VP9 硬解已跑通**（`mt6797-vdec` + VA-API，1080p 输出与软解逐字节相同、CPU 5.7 核→0.9 核；2026-12-06 用 `patches/kernel-7.3.6/0047` 修掉 7.3.6 上的 VDEC 门控回归，三种编码 640x360 也逐字节一致）；**0048** 去掉每帧 50 ms 的 fetch 等待，**libva 0008** 多帧在飞再省 7.5%（1080p 300 帧 4022→3719 ms，输出 md5 不变）；`tools/gemini-media-check.sh` 可复测 |
| 电池 | `bq25890` 充电器 + `mt6351-fuel-gauge` 电量（gemini-pda-mainline 的方案：counter + OCV、学满充/学内阻，power supply 名 `battery`） |
| WiFi | 2.4 GHz + **5 GHz**（5180/5280/5320 实测关联，-45 dBm）；**WMM + HT40 + 接收 A-MPDU** 已启用。2026-10-30 修正后复测（host 放在另一频段）：**5 GHz 与 2.4 GHz 相当，5 GHz 略好**——A 5 GHz **46 / 29 Mbit/s**、B 5 GHz **47 / 29**，B 2.4 GHz **47 / 26**；A 的 2.4 GHz 只有 -63 dBm（B 同位置 -39 dBm，疑似天线问题）故仅 25 / 18。两台均 `home`(5 GHz) 优先 30、`home24`(2.4 GHz) 回退 10。硬件上限 433 Mbit/s（1×1 11ac VHT80），驱动只到 HT40，实测受**每帧一次中断**（≈4000 帧/s）限制，见 `docs/WIFI-RATE-CN.md`；2026-12-06 内核 **0049**（HIF 关闸窗口内连跑 + 锁外拷贝）实测吞吐 **4.4 MB/s 不再提升**（每帧 PIO 4B 读 150–165 µs，纯 MMIO 上限 ~9 MB/s，已近极限） |
| 蓝牙 | 经典 BR/EDR 扫描到设备；BLE 扫描到 BLE 设备（连接未测） |
| 充电器类型 | ✅ MT6351 BC1.1 检测（`mt6351-usb` 的 `usb_type`，chrdet 中断驱动），输入限流按 SDP/DCP/CDP 自动调整 | 见 `docs/BT-BATTERY-CN.md` |
| 蓝牙语音 | 驱动 + 独立声卡就绪（`mt6797-btcvsd`，CONSYS SRAM ↔ PCM） | 端到端通话要真蓝牙耳机验证，见 `docs/BTCVSD-CN.md` |
| SD 卡 | 58.2 GiB SDXC，开机 0.65 s 枚举 |
| 键盘 | 逐键实测（`tools/keymap-probe.py`）：字母/数字/Enter/Tab 就是标准 US；`Del` 上报 `KEY_BACKSPACE`、`\|:` 键 `KEY_APOSTROPHE`、`Sym` 键 `KEY_COMMA`、`.?` 键 `KEY_DOT`。**Fn 层在 keyd 里**（Fn 上报 `KEY_LEFTMETA`），XKB 只补 4 个键；键位表见 `docs/gemini-keymap-check.xlsx` |
| 桌面 | KDE Plasma 6（zh_CN + fcitx5，2160×1080，scale=1）/ Kali XFCE(labwc) / niri + DMS / Hyprland / XFCE；xorg-xwayland 可用，**X11 会话不行**（DSI 驱动在 CRTC 重编程后不返回） |
| 输入 | `TouchpadEmulator` 把触摸屏当触摸板（相对模式），另有绝对模式；`gemini-config nonint do_touchpad` 切换 |
| 引导 | BROM → preloader → ATF/TEE → 原厂 LK（p20）→ **U-Boot**（p22，上游 `miromraz/u-boot@32c7ef6a` + `patches/uboot/0001+0002+0003`，0003 是 titan2-boot 风格的图形菜单 `gemini_menu`）→ extlinux（p29 `/boot`）→ 内核；initramfs 挂 `LABEL=GEMINIROOT`。`reboot bootloader` 进 fastboot 远程刷机，见 [docs/UBOOT-GEMINI-CN.md](docs/UBOOT-GEMINI-CN.md) |

---

## 2. 快速开始

### 2.1 构建

```bash
make deps                 # 主机依赖（clang/lld、cpio、docker…）
make sources-gemini       # 拉取并锁定 linux-gemini 7.3.10（本地移植树）
make kernel-gemini        # Image.gz + DTB + 内核模块
make initramfs-gemini     # busybox initramfs（含 netconsole / pstore / USB 调试）
make bootimg-gemini       # → out-gemini/gemini-boot.img
make uboot-gemini         # → out-gemini/uboot/u-boot-gemini-boot.img（引导器，刷 boot/p22；
                          #   上游 miromraz/u-boot 钉住提交 + patches/uboot/0001+0002+0003）
make bootimg-gemini-release  # 同上，但关掉 FTRACE/DYNAMIC_DEBUG/KALLSYMS_ALL（版本名带 -rel，体积 −22%）
                             # 镜像里 debug 与 -rel 两套模块共存 ⇒ 回滚只换 boot 分区；两台设备现在跑 -rel
make rootfs-gemini        # Arch Linux ARM rootfs（docker + qemu-user）
make rootfs-kde           # 同上 + KDE Plasma 桌面（另有 niri / hyprland / xfce / nextkde）
                          #   默认「增量」：上次全量产物与本次输入一致时 ~6 分钟；
                          #   要最新软件包/改了包列表就 make rootfs-kde FULL=1（~30 分钟）
# 刷机压缩包是**可选**的，默认构建不会打（压缩 6 GiB 要几分钟，而且日常刷机
# 用的是 scripts/81-spft-flash.sh 直接写分区，不需要 zip）：
make arch-x25-spflash     # → out-gemini/gemini-archlinux-x25-wifi-spflash.zip
                          #   p29 的大小按镜像**实际字节数**自动算（resize2fs 不搬数据块，
                          #   缩不下去），要改就 P29_SIZE=8G 显式覆盖
make arch-x25-spflash-nextkde  # NextKDE 版本：rootfs + 主机交叉编译 + 打包
make rootfs-repack        # 只把改过的 rootfs 树重新打成 ext4 镜像（不重建 rootfs）
make kali-image           # → out-kali/gemini-kali.img（Kali NetHunter + XFCE）
```

**构建产物只留最近两份**（`IMAGE_KEEP`，默认 2；`IMAGE_PRUNE=0` 关掉）：
`make rootfs-*` 归档 flavour 镜像后自动删掉更老的 `gemini-rootfs*.img`，
`scripts/81-spft-flash.sh` 结尾把 `out*/spft-flash/<时间戳>-<ip>` 也裁到两份
（每个目录里都有一份镜像）。`>64 MiB` 的镜像在临时目录里用**硬链接**而不是拷贝，
所以一次刷机不再额外吃 6 GiB（安全性靠 `scripts/72` 打镜像时先 `rm -f` 再 mke2fs：
inode 每次都变，旧链接永远指向当年刷进去的那份；boot 这类小文件仍是拷贝）。依据：2026-11-19 这套仓库曾堆到 **876 GB**，
其中 750 GB 是 310 个闪存临时目录里的重复镜像。

内核源码树是 **`sources/linux-gemini`**（本地移植树，自带 git 历史，不入库）：
`make prepare-gemini` 只做"装板级 DTS + 电池 dtsi + DTS 去重 + 生成 config + 断言 CONFIG"，
**不再逐个套用 `patches/kernel` 里的补丁**（那些已归档，见 §5）。内核版本名默认是
**`7.3.10-gemini`**（不带提交号），这样改内核不会改变 `/usr/lib/modules/<krel>`，
`make rootfs-* REUSE=1` 与设备上的模块目录就不用跟着重建/重装；需要按提交号区分构建时
（A/B 对比、存档）加 **`KERNEL_LOCALVERSION_SHA=1`** → `7.3.10-gemini-g<sha12>`，
提交号无论哪种模式都写在 `out-gemini/kernel-source-sha.txt`（`make status` 会列出来）。
⚠️ 只有**显式带提交号**时才需要“换了提交就重装模块”；结构体布局变了（如开 `PERF_EVENTS`）
仍然必须 boot + rootfs 成对刷，因为旧模块会与新内核不匹配。

`sources/linux-gemini` 丢了的话照 [docs/KERNEL-7.3.10-PORT-CN.md](docs/KERNEL-7.3.10-PORT-CN.md) 重建
（第一代 7.3.4 移植的完整配方在同名的 7.3.4 文档里）。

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

**引导程序（LK）本身也能改**，但两条源码线的结论完全不同（细节
[docs/LK-A8-PORT-CN.md](docs/LK-A8-PORT-CN.md) / [docs/LK-CN.md](docs/LK-CN.md)）：

- **Android 8 线（`make lk-a8`）已经能启动 Linux** —— 厂商 preloader 就是 Android 8 BSP
  （mblock v2、64 位 `dram_rank_size[]` 的 BOOT_ARGUMENT），这块板在 Android 8 里叫
  `k97v1_64_bsp`。已知可启动的镜像随仓库提供：
  `prebuilt/lk-a8/BOOT-WORKING-lk.img`（md5 `3d65bd62449157291fde601de4d6a58a`），
  它关掉了 LK 自己的显示初始化（内核会重新初始化面板）。**启动菜单还差显示这一关。**
- **Android 7 线（`make lk-gemini`）编出来的镜像从来没启动过**（mblock v1 与 preloader 不匹配），
  里面那份菜单/键盘代码是给将来移植用的。

刷写都只写 512 KiB 的 `lk` 分区、可回滚：
`./scripts/81-spft-flash.sh -p lk out-gemini/lk-a8.img --reboot <ip>`，
回滚用 `~/p22-backup/lk-p20-b.orig`。

**U-Boot 启动菜单（2026-12-05 起）**：p22 现在是 U-Boot（`make uboot-gemini`），
菜单第 0 项从 p29 的 `/boot/extlinux/extlinux.conf` 启动 Linux；`-p boot`/`--write boot=`
刷的是**引导器**，内核刷 `--write boot2=`。源码补丁有三个：
`0001` 回放 LK 的 `/chosen`（缺它时 GPU/cpufreq/A72 全 deferred、启动 3 分钟）；
`0002` 让 BQ25896 在菜单/fastboot 期间保持充电，并加 bootcount 自恢复
（连续 3 次没进到用户态就改从 `boot2` 启动；清零由 `gemini-bootcount-clear.service` 做）；
`0003` 是 titan2-boot 风格的图形菜单 `gemini_menu`（`BOOTCOMMAND="gemini_menu 5"`，
标题 `Planet Gemini PDA`、右下角署名、倒计时进度条，条目仍读 `bootmenu_N`，
视频不可用/非 rot=3 时自动退回文本 `bootmenu`），详见
[docs/UBOOT-GEMINI-CN.md](docs/UBOOT-GEMINI-CN.md) §4 与
[docs/UBOOT-MENU-VS-TITAN2-CN.md](docs/UBOOT-MENU-VS-TITAN2-CN.md)。
远程进 fastboot：`printf bootloader > /run/systemd/reboot-param; systemctl reboot --no-block`。
细节（分区布局、`INITRD` 必需、恢复）见 [docs/UBOOT-GEMINI-CN.md](docs/UBOOT-GEMINI-CN.md)。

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

## 3. 设备上的工具（`/usr/local/bin/gemini-*`，共 70 个）

**配置与总览**

| 命令 | 作用 |
| --- | --- |
| `gemini-config` | raspi-config 风格的 whiptail 界面：SSH / 蓝牙 / WiFi / 校时 / 传感器 / 大核 / CPU 全频段 / GPU 高频 / 视频硬解 / 电池档位 / 天线模式 / 触摸板模式 / 合盖设置 / SD 卡速度 / TF 卡 / 编译并发。**空格切换、回车应用、Esc 返回**；`nonint do_<f> 0\|1` 可脚本化 |
| `gemini-info` / `gemini-health` / `gemini-audit` | 一屏概览 / 电源温度网络存储告警 / 逐子系统 `[ok]/[partial]/[missing]` 清单 |
| `gemini-image-patches` | 包内补丁（xkb 四键、portal、KSplash）的幂等重打器，`--check` 给结论；pacman 升级后由 hook 自动调用 |

**电源 / 合盖 / 休眠**

| 命令 | 作用 |
| --- | --- |
| `gemini-battery` / `gemini-battery-profile` | 电量摘要（`--watch`）；原厂 3.85 V / 副厂 3.7 V 电芯档位（充电终止电压） |
| `gemini-charge-guard` | 充电温度闸门：电池 ≥45 ℃ 降输入/充电电流与终止电压，回落自动恢复 |
| `gemini-cpufreq` | `show / set / max / full / eco / perf / apply`（三簇 schedutil） |
| `gemini-gpu-freq` | `boost / stock / apply / status`；`boost` 把 devfreq 夹在 **442.5 MHz** 上限 |
| `gemini-a72-online` | 上线 cpu8/9（fail-closed 计划通过才做；开机自动） |
| `gemini-suspend` | s2idle：`status / check / enter [秒] / test / verify / guard / bail-cancel`（RTC 唤醒 + 看门狗 + 醒后兜底三道保险） |
| `gemini-deep-suspend` | vendor SPM `mem` 深睡（实验开关 `liddeep`，默认关） |
| `gemini-lid-power` / `gemini-lid-watch` | 合盖动作（锁键盘 → 背光 0 → 真休眠循环）与 SW_LID 事件守护（含 5 s 轮询兜底） |
| `gemini-idle-dim` | 空闲 300 s 只关背光（不走 DPMS，避免 mtk-drm 冻帧），有输入/抑制锁/RDP 立即恢复 |
| `gemini-display-wake` / `gemini-display-watch` | 唤醒后补一次 `SimulateUserActivity`；每次唤醒存背光/dpms/DSI 日志/截图，黑屏三类一眼可分 |
| `gemini-mem-tune` / `gemini-swapfile` / `gemini-fstrim` | 冷页压进 zram（目标 34 %）、4 GiB swapfile、避开开机 I/O 的 fstrim 推迟 |

**音频 / 收音 / 媒体 / 摄像头**

| 命令 | 作用 |
| --- | --- |
| `gemini-audio` | `status / speaker / headphone / auto / antenna / test / record / verify`（路由走 6 个最小 alsactl state 文件，20–50 ms） |
| `gemini-audio-jack` | `alsactl monitor` 事件驱动，插拔/被改开关后 ≤2 s 重跑 `gemini-audio auto` |
| `fm` / `fmscan` / `gemini-fm-audio` / `gemini-radio` / `gemini-tray` | FM 调谐（fmtools）、软件回环桥、GTK 界面；托盘 FM+GNSS 已合并为 C 版 `gemini-tray` |
| `gemini-vdec` | 硬解开关：`on/off/status`（卸载后 ffmpeg/mpv 自动退回软解） |
| `gemini-camera` | 前摄预览/拍照（V4L2 + 去马赛克/白平衡，约 20 fps，存 `~/图片/GeminiCamera/`） |
| `gemini-brightness` | 背光百分比（`60`、`+10`、`-10`） |
| `gemini-screenshot` | 截图（Fn+R 调它）：找 seat0 用户 → Spectacle D-Bus，非 KDE 回落 `grim` |

**网络 / 存储 / GNSS**

| 命令 | 作用 |
| --- | --- |
| `gemini-wifi-mac` / `gemini-wifi-start` | 按 eMMC 序列号派生固定 MAC（出厂没烧，否则每次重启都换 IP）；CONSYS 侧起网 |
| `gemini-wifi-recover` | 唤醒/开盖后逐级救回 wlan0：等待自愈 → 重载驱动 → 连 CONSYS 一起 reload；网卡在却 40 s 连不上也升级；`--status` 诊断 |
| `gemini-wifi-watch` / `gemini-wifi-bestap` | WiFi 看门狗（每 90 s）与"同 SSID 有更强 AP 就重连"（驱动没有 CQM/漫游） |
| `gemini-usb-addr` / `gemini-usb-gateway` | 运行期 USB 重新枚举后补 `usb0` 地址与默认路由（否则 SSH 断） |
| `gemini-rdp` / `gemini-rdp-certgen` | kRDP 服务开关（默认关）与自签证书生成，Windows 客户端要关 NLA |
| `gemini-sd-speed` / `gemini-tfcard` | microSD 档位（`auto/sdr104/sdr50/hs50/dt`，带卡身份缓存）；TF 卡自动挂载/格式化 |
| `gemini-gnss` / `gemini-gnssd` / `gemini-gnss-nmea` / `gemini-tray` | GNSS 上电与 DSP 引导、每秒测量帧、NMEA 喂给 GeoClue（C）；托盘见 C 版 `gemini-tray` |

**系统 / 会话 / 调试**

| 命令 | 作用 |
| --- | --- |
| `gemini-time-sync` | 校时：HTTP `Date:` 头 + 状态文件/单调时钟兜底（本网络封 UDP/123、RTC 没电池）；`--status/--check/--force` |
| `gemini-bt` | `load / unload / power on\|off / scan / status / ensure`（经典 + BLE） |
| `gemini-loglevel` / `gemini-keymap` | 内核日志是否上屏；控制台键盘 `us/gb` |
| `gemini-output-rotate` / `gemini-display-scale` / `gemini-kde-rotation` | 面板转 90°、缩放、KDE 会话内的旋转纠偏；存 `~/.config/gemini-display.conf` |
| `gemini-touchpad-check` | 触摸屏绝对/相对模式判定（`gemini-touchpad.service` 的 `ExecCondition`） |
| `gemini-scale-guard` | KDE 分数缩放护栏（坏值会导致黑屏，冷却后自动回退） |
| `gemini-session-type` / `gemini-session-guard` | X11/Wayland 会话切换与看门狗（X11 目前不可用） |
| `gemini-lid-state` / `gemini-input-activity` | **C 实现**（原 Python）：读 SW_LID 状态（27 ms/次）与"有真实输入"检测（RSS 1.4 MB） |
| `gemini-boot-boost` | 开机把三簇钉 `performance` 撑过 plasmashell 启动，随后交回 schedutil |
| `gemini-libs-preload` / `gemini-bootlog-push` / `gemini-pstore-forward` / `gemini-forward-early-log` | 预热热库、开机日志推送、pstore 转发、早期日志补发 |
| `gemini-remote-exec` | USB 线侧免 ssh 的救援通道（`2222`，一行一条 `bash -c`） |
| `gemini-firstboot-resize` / `gemini-flash-boot` / `gemini-build-module` / `gemini-kos-wait` / `gemini-nextkde` / `gemini-powermenu` / `gemini-fg-log` / `gemini-bootlog-push` | 首启扩分区、把 boot 镜像写 recovery 槽、编外部模块、NextKDE 会话等待、关机菜单等杂项 |

---

## 4. 调试

- **netconsole**：设备 initramfs 起 `usb0` 后启用，宿主机 `make netconsole`
  即收全量日志；启动前 ~1.9 s 的日志由用户态 `gemini-forward-early-log` 以 UDP 补发；
- **pstore**：普通重启后下一轮开机自动把上一轮 `console-ramoops` 发给宿主机
  （`gemini-pstore-forward`），也可在设备上直接 `cat /sys/fs/pstore/console-ramoops-0`；
- **串口**：`ttyS0,921600n8`（左侧 USB 口切 UART，见 [docs/SERIAL.md](docs/SERIAL.md)）；
- **initramfs shell**：`nc 10.15.19.82 2323`（A）/ `nc 10.15.20.83 2323`（B），switch_root 后仍可用；
- **适配体检**：`tools/device-acceptance-check.sh`（scp 到设备后 `bash /tmp/…` 跑）逐项验证
  显示/键盘/音频/FM/相机/JPEG/VDEC/GNSS/WiFi 参数/电量计/CPU 三簇/GPU 上限/休眠/网络/内核
  CONFIG/命令在位，输出 `[OK]/[WARN]/[FAIL]` 与汇总 —— **换内核或重刷镜像后第一件事就是跑它**。

手册：[docs/NETCONSOLE-DEBUG-CN.md](docs/NETCONSOLE-DEBUG-CN.md)。

---

## 5. 内核改动放在哪（`sources/linux-gemini` + `patches/kernel-archive/`）

2026-11-16 内核升级到主线 **stable v7.3.4**、2026-11-19 滚到 **v7.3.5**、2026-11-24 滚到 **v7.3.6**、2026-12-20 再滚到 **v7.3.10** 之后，内核改动不再以"构建时逐个 patch"的形式存在：

| 东西 | 位置 |
| --- | --- |
| 当前生效的全部内核改动（驱动、DTS、Kconfig） | `sources/linux-gemini` —— 移植树，自带 git 历史；**不入库**（`sources/` 在 `.gitignore` 里） |
| 滚动步骤（下载 tarball → `git rebase --onto base-73x base-736 master` → 构建 → `REUSE_FORCE` 重出 rootfs → `--write boot2= --write linux=` → 导出/验证补丁） | [docs/KERNEL-7.3.10-PORT-CN.md](docs/KERNEL-7.3.10-PORT-CN.md)（上一代见 [7.3.6](docs/KERNEL-7.3.6-PORT-CN.md)） |
| 第一次 7.3.4 移植的完整配方（套 988 文件 delta、解 16 个 reject） | [docs/KERNEL-7.3.4-PORT-CN.md](docs/KERNEL-7.3.4-PORT-CN.md) |
| **当前一代的内核改动（55 个补丁，自包含）** | `patches/kernel-7.3.10/`（`0001` 是整份 delta；`git am` 到干净 v7.3.10 = 刷机树；上一代 `patches/kernel-7.3.6/`） |
| **可以回馈上游的 6 个补丁**（不进镜像，只作提交素材） | `patches/upstream/`（musb split 拒绝 / tphy debugfs 一次性 / mmc 单块标志 / matrix_keypad 批量读行+自适应轮询 / 对应 DT 绑定 / aw9523 i2c_lock；`checkpatch` 0 errors，README 里写明提交前还差什么） |
| 上一代（7.3.4）的导出补丁 | `patches/kernel-7.3.4/`（历史；那代 `0001` 没导出，不自包含） |
| **7.2.9 时代的 113 个补丁（历史，构建不再使用）** | `patches/kernel-archive/` |
| 板级 DTS（唯一权威，整份覆盖进树） | `patches/dts/mt6797-gemini-pda-linux-gemini.dts` |
| **U-Boot 源码补丁**（非内核，构建时套） | `patches/uboot/`（目前 2 个：`0001` extlinux 路径回放 LK 的 `/chosen`；`0002` fastboot 充电保活 + bootcount 自恢复；`make uboot-gemini` 解包上游后 `patch -p1` 应用） |
| **niri / Smithay 本地补丁**（非内核，niri 镜像构建时套） | `patches/niri/`（`0001` 指针热路径、`0002` cursor-only 快路径 + rule cache、`0003` 唤醒电源键/TTY 空闲/光标 warp）与 `patches/smithay/`（`0001` DRM cursor-only frame、`0002` cursor buffer 安全修复）；由 `scripts/61-niri-bake.sh` 固定上游并交叉编译，见 [docs/NIRI-IMAGE-CN.md](docs/NIRI-IMAGE-CN.md) |

为什么归档：那些补丁的效果**已经全部在移植树里**（树的 git 历史 + `patches/kernel-7.3.10/`
的 55 个导出提交），构建时再套一遍既没必要，也会因为 7.3.4/7.3.5 的代码变化产生误判
（批量重套会把"集成树已有"的代码再插一遍，造成重复定义）。归档保留了每条的原始内容与
历史，查"当初为什么这么改"或要回退到 7.2.9 时直接翻。

### 5.1 移植到 7.3.4 时踩到并已修好的东西

| 类别 | 具体 |
| --- | --- |
| 上游 API 变更 | `mgmt_tx` 的 cookie 改为**传值**且驱动无法回报；`MMSYS_ROUTE` 多出 fsid/tsid 两个参数（我们 75 条表项名里已含实例号，留空）；`of_drm_get_panel_orientation()` 被删 → 自己解析 DT `rotation`（用 DPI 尺寸猜会变竖屏）；`mt6351-fuel-gauge` 需要 `MODULE_IMPORT_NS("IIO_CONSUMER")` |
| CPUCAPS 变更 | `HAS_BBML2_NOABORT` 被删、`WORKAROUND_2457168` 不再算能力、`REPEAT_TLBI`→`REPEAT_TLBI_SYNC`、新增 `HAS_BBML3` / `WORKAROUND_NVIDIA_OLYMPUS_1027` |
| **A72 admission（最隐蔽）** | fork 的 late-CPU 计划是 **fail-closed**：`mt6797_psci.c` 的四张能力表必须与内核位图**逐位相同**、每个能力都要有分类 case。7.3.4 新增的两个能力没进表 → 权重 39≠41 → 计划 -EAGAIN → **两颗 A72 永久离线**，日志只有一行 `arm64-late-cpu-profile: blocked: required evidence is incomplete (proof mask 0x35008)`。现已补齐（`HAS_BBML3` 直接判 absent，`NVIDIA_OLYMPUS_1027` 按 erratum 归 absent） |
| GPU speed-bin | 同一块板 7.2.9 读成 hw 0x200（type 9），7.3.4 读成 hw 0x1000（type 12）→ OPP 表把 520/610/780/900 MHz 也暴露给 devfreq，但父频只到 500.5 MHz。**OPP 节点不能删**（mtk-scpsys 的 GPU-OPP 白名单逐点校验，删了连 power domain 都不注册），改为 `gemini-gpu-freq` 把 `max_freq` 夹在 442.5 MHz |
| 重复定义污染 | 批量套补丁时"集成树已有"的代码被再插一遍：`mt6397-core.c`、`mt6797-dai-adda.c`、`font_ter12x24.c`、`mt6797-mt6351.c`（整条 DAI link 重复 → 声卡注册失败、`No soundcards found`）、`mt6797-consys.c`、`rx_metadata.c`、`mt6797-spm-sleep.c`、`ais_join.c`、`matrix_keypad.c`、`data_rx.c`、`radio.c`（6 个函数） |
| 电量计 | `mt6351-usb-type` 的 BC1.1 检测会重写 `TOP_CKPDN` 的 FGADC 时钟位，而电量计只在 probe 初始化一次 → 开机 20 条 `driver failed to report … -110`、容量 0 %、电压恒 5.4 V。已在电流/电压读路径加"超时 → 重新上电 FGADC → 重试一次" |
| PMU | 7.3.4 的 A72 PMU 必然 probe 失败（probe 时 A72 还没上线，`smp_call_function_any` 无人可调），所以 `pmu-a72` 标 `disabled`，只保留 A53 的 7 个计数器。**这是本次唯一的 perf 回退**：A72 没有硬件计数/采样，`perf record -e cpu-clock --cpu 8` 之类软件事件仍可用，详见 §7 |

规模对照：7.2.9→7.3.4 上游改了 **13626** 个文件；我们这棵 fork 改了 **988** 个（其中 748 个是
新增文件、0 删除）；两边同时改到的只有 **74** 个文件 —— 所以移植工作量主体是"把新增文件放进去"，
真正的合并只在 74 个文件里（16 个 hunk 需要手工解）。

---

## 6. 仓库结构

```text
config.env                    # 版本/路径/命令行集中配置
Makefile                      # 构建与刷机入口（make help）
scripts/                      # 00-deps … 99-status，全部可单独运行
scripts/rootfs/               # 镜像构建分层：build.sh（公共）+ desktops/<flavour>.sh（各桌面）
initramfs/init                # watchdog / usb0 / netconsole / pstore / 找根分区
patches/kernel/               # 已清空（见 §5）：内核改动在 sources/linux-gemini 里
patches/kernel-7.3.10/        # 当前一代的 55 个内核改动（自包含，git am 可重放）
patches/kernel-7.3.6/         # 上一代 7.3.6 的内核导出（历史）
patches/upstream/             # 可回馈上游的 6 个补丁（不进镜像）
patches/kernel-7.3.4/         # 上一代（7.3.4）的导出补丁（历史）
patches/kernel-archive/       # 7.2.9 时代的 113 个补丁（历史，构建不再使用）
patches/dts/                  # mt6797-gemini-pda-linux-gemini.dts = 权威板级 DTS
patches/config/               # 内核 config fragment（cmdline 也在这里）
rootfs/overlay-linux-gemini/  # Arch rootfs 的 /etc、/usr/local/bin、固件、asound.state
rootfs/desktop-configs/       # 桌面模板：kde / niri / hyprland / xfce / kali / nextkde，
                              #   以及 keyd 的键盘映射和 symbols/gemini
rootfs/overlay/               # 主线 7.3-rc7 路径的 overlay
tools/                        # 键盘测量/注入、mkbootimg、netconsole、usbfs、qemu-test、
                              #   gen-audio-route-states.py、device/（两个 C 工具）、
                              #   device-acceptance-check.sh（设备适配体检）
sources/linux-gemini          # 内核移植树（自带 git 历史；.gitignore，不入库）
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
| ~~WiFi 5 GHz~~ | ✅ 已修复（归档补丁 `0010` 的效果已在树里）：过去所有 5 GHz beacon 因带 DS Parameter Set 被丢，现在扫描/关联/数据通路都正常 | 吞吐见下一行 |
| ~~WiFi 吞吐~~ | ✅ 已修复（归档补丁 `0011`/`0012` 的效果已在树里）：WMM/QoS + HT20/HT40 + 接收 A-MPDU，现测 5 GHz **46 / 29 Mbit/s**（RX/TX）、2.4 GHz **47 / 26** | 硬件原始上限 433 Mbit/s（VHT80），但驱动只到 HT40 且固件每帧一次中断（≈4000 帧/s，空口只用到 1/3）→ 现实上限 ~45–50 Mbit/s，发端 A-MPDU 会让 TCP 崩，未启用；见 `docs/WIFI-RATE-CN.md` §8 |
| **A72 硬件 PMU** | `pmu-a72` 标 `disabled`（probe 时 A72 还没上线），只有 A53 的 7 个硬件计数器；`perf stat -e cycles --cpu 8` 报 `No supported events found`，但 `task-clock`/`context-switches`/`perf record -e cpu-clock` 在 A72 上正常。设备功能不受影响（内核与桌面都不用 PMU），只影响我们自己调 A72 的 IPC/cache-miss 分析 | 暂不修：修法要么每次开机留一条 `failed to probe PMU!`（err 级），要么把 A72 上线提前到 SMP 阶段（风险高），见 §5.1 |
| **A72 能力清单耦合** | 上游每新增一个 `SCOPE_LOCAL_CPU` 能力，都可能让 A72 **静默离线**（fail-closed 计划，不报错不 panic） | 升级内核时必须核对 `arch/arm64/tools/cpucaps` 差异并同步 `mt6797_psci.c` 的四张表；`tools/device-acceptance-check.sh` 会检查 `cpu8/online` |
| **BLE 连接** | BLE 扫描正常（实测发现 3 个 BLE 设备），配对/连接未验证 | 固件拒绝 LE event mask 高位，驱动按 4.0 LE 降级 |
| **WiFi 省电** | 驱动无 `set_power_save` | 无实现 |
| **蜂窝基带（CCCI）** | 无移动数据/通话/短信 | probe 长期 deferred，无驱动 |
| ~~FM~~ | ✅ **能收音出声**（2026-11-08）：调谐/立体声/RDS + CONSYS I2S 软件回环到 PipeWire，`fm` / `fmscan` / `gemini-radio` GUI + 托盘 | 见 `docs/FM-CN.md`；全频段可用（2026-11-18 起九个 64 MHz SPI 频点也支持） |
| **摄像头** | 🚧 **前摄 + 真 V4L2 subdev + 图形界面已通**（2026-11-15）：Hi-556 + mt6797-seninf，`/dev/media1` 里 hi556(`/dev/v4l-subdev1`)→seninf(`/dev/v4l-subdev0`)→camsv0(`/dev/video3`)；1296×972/2592×1944 Bayer、红蓝平衡/增益/曝光/翻转/测试图案可用（0113 协商格式）；**`gemini-camera`** 预览/拍照（菜单“Gemini 摄像头”，约 20 fps，存 `~/图片/GeminiCamera/`）；`tools/camera-frame-to-color.py` 出彩色。**无 ISP（LSC/标定 AWB/降噪/3A）**；后摄 MAIN 口无模块（i2c2 0x28 无 ACK） |
| **视频硬解** | ✅ `mt6797-vdec` + VA-API（`LIBVA_DRIVER_NAME=v4l2_request`）实测：1080p 300 帧输出与软解**逐字节一致**，**80 fps**（442 MHz；0048 去掉 50 ms fetch 等待、libva 0008 多帧在飞，去瓦片跑在后台线程），CPU ~0.9 核（软解 5.7 核）；`ffmpeg -hwaccel vaapi -vaapi_device /dev/dri/renderD128 -i in.mp4 -f null -` 即可。软/硬解可在 `gemini-config` 里切（`gemini-vdec`） | 见 `docs/VIDEO-DECODE-CN.md` |
| **空闲熄屏** | ✅ `gemini-idle-dim`：读 `/dev/input/event*` 的**真实输入**（`gemini-input-activity`，兼容 keyd/TouchpadEmulator 的 EVIOCGRAB），空闲 300 s 后只关背光（不走 DRM DPMS，避免 mtk-drm 面板"背光还亮、画面冻住"），按键/触摸立即恢复；有 `idle` 抑制锁或 RDP 会话时不熄；合盖让路给 `gemini-lid-power` | 见 `docs/OPTIMIZE-TODO-CN.md` §40（§37 的 IdleHint 判据已废弃） |
| **GNSS** | ⚠️ DSP 由**内核**从固件引导（`gnss_dsp_6797.bin`），每秒出测量帧，**但没有定位** | 缺解算器 + 星历字段未标定，见 `docs/GNSS-CN.md`、`docs/GNSS-DSP-BOOT-CN.md` |
| ~~图形桌面~~ | ✅ KDE Plasma / Kali XFCE(labwc) / **niri + DMS（dux-shell）** / Hyprland / XFCE / **NextKDE（Quickshell）**，2160×1080；**X11 会话不可用**（Xorg 在 DSI 重编程后卡住，已回退到 Wayland） | 见 `docs/DESKTOPS-CN.md`、`docs/NEXTKDE-CN.md` |
| ~~触摸方向~~ | ✅ 面板 `rotation=270` + 合成器 transform；labwc 需 libinput 校准矩阵（XFCE 镜像专用，KDE/niri 不能装） | 已 4 角实测 |
| ~~键盘~~ | ✅ 逐键实测 + keyd Fn 层 + XKB 四键覆盖 + 控制台 map；**Esc = PMIC 电源键，keyd 里 tap→Esc / 长按 ≥1 s→电源菜单（从按下计时）**（2026-11-03 实机确认） | 见 `docs/DESKTOPS-CN.md` 键盘章节 |
| ~~闲置关屏~~ | ✅ 各桌面都关掉"空闲关屏"：DSI 面板不响应 DPMS 关且不灭背光，关屏后画面停在最后一帧（看着像死机） | `docs/DESKTOPS-CN.md` |
| **上游化** | 内核基座已经跟上主线 **stable v7.3.10**（不再是被上游甩开 5 个点发布的 7.2.9），Gemini 支持以"整棵 fork 树"的方式维护；113 个树外补丁已归档 | 后续可随 v7.3.y 点发布滚动（固定步骤见 `docs/KERNEL-7.3.10-PORT-CN.md`），升级检查清单见 §5.1 与 `docs/KERNEL-STATUS.md` |

---

## 8. 文档索引

| 文档 | 内容 |
| --- | --- |
| [docs/LK-A8-PORT-CN.md](docs/LK-A8-PORT-CN.md) | **自编译 LK 走通记录（Android 8 / `k97v1_64_bsp`）**：mblock v2 证据、可复现构建、启动成功所需的旁路、探针方法论、显示/背光待办 |
| [docs/UBOOT-GEMINI-CN.md](docs/UBOOT-GEMINI-CN.md) | **U-Boot 启动菜单**：为什么是 U-Boot（自编译 LK 显示不过）、上游 `miromraz/u-boot` 能力清单、分区布局、extlinux 条目（`INITRD` 必需）、`patches/uboot/0001`（`/chosen` 回放）、`0002`（充电保活 + bootcount 自恢复）、`0003`（titan2-boot 风格图形菜单 `gemini_menu` + `gemini_recovery`）、fastboot 远程通道、恢复 |
| [docs/UBOOT-MENU-VS-TITAN2-CN.md](docs/UBOOT-MENU-VS-TITAN2-CN.md) | **我们的图形菜单 vs titan2-boot**：两者定位（菜单是 U-Boot 命令 vs 菜单就是引导器）、逐模块对比、各自优缺点、"照抄"三档评估（界面已抄完 / 抄架构 3–6 周 / 直接编译不可行）、只值得借的三个点 |
| [docs/LK-CN.md](docs/LK-CN.md) | **LK（引导程序）+ 启动菜单（Android 7 线）**：源码来源、为什么不能直接 make、菜单/键盘实现、刷机与回滚（该线镜像未启动过，代码留作移植） |
| [docs/VIDEO-DECODE-CN.md](docs/VIDEO-DECODE-CN.md) | 视频硬解（VDEC）：三个真因（vdecpll、dma-heap、ffmpeg 用法）、后台去瓦片线程（+48%）、逐字节对比数据、剩余优化 |
| [docs/PROGRESS-CN.md](docs/PROGRESS-CN.md) | **工作进展与恢复手册**：实测快照、已完成修复、工作流（自助刷机）、待办 |
| [docs/OPTIMIZE-TODO-CN.md](docs/OPTIMIZE-TODO-CN.md) | **待优化 / 待移植清单**（41 节 + 基线实测数据 + 逐条状态；当前剩余项汇总在 §41） |
| [docs/TODO-CN.md](docs/TODO-CN.md) | **NextKDE 专项待优化清单**（2026-11-05 基线）：键盘轮询、音频栈、sugov、shell 定时器、内存、开机前 3 项；部分已被 0049/32M 等后续改动超越，见文首更新说明 |
| [docs/KERNEL-7.3.10-PORT-CN.md](docs/KERNEL-7.3.10-PORT-CN.md) | **滚 stable 的固定步骤（当前）**：7.3.10 下载/sha256、`rebase --onto` 2 处冲突、ixoo 1055/1040/1038 合入、55 个自包含补丁验证与刷机 |
| [docs/KERNEL-7.3.6-PORT-CN.md](docs/KERNEL-7.3.6-PORT-CN.md) | 上一代：7.3.6 做了什么（2508 文件/重叠 21 个/真冲突 4 个）、`rebase --onto` 的四处手工合并、并行下载拼接顺序坑 |
| [docs/KERNEL-7.3.5-PORT-CN.md](docs/KERNEL-7.3.5-PORT-CN.md) | 上一代（7.3.4→7.3.5）的滚动记录，466 文件/只重叠 1 个 |
| [docs/KERNEL-7.3.4-PORT-CN.md](docs/KERNEL-7.3.4-PORT-CN.md) | **7.3.4 移植配方**：下载 stable 树、套 988 文件 delta、解 reject、`git am` 修正补丁、构建与部署顺序（含"改了提交号必须重装模块"的坑） |
| [docs/KERNEL-STATUS.md](docs/KERNEL-STATUS.md) | 内核支持矩阵 + 升级史（7.2.9 → 7.3.4 的移植方法、API 变更、重复定义清单、A72/GPU/PMU/电量计四笔修正、回退路径） |
| [docs/HARDWARE.md](docs/HARDWARE.md) | 硬件与引导要点（分区、PMIC、键盘、面板） |
| [docs/BOOT-TIME-CN.md](docs/BOOT-TIME-CN.md) | 46 s → 1.9 s 的完整分析、VT 日志开销、logo/console 细节 |
| [docs/BTCVSD-CN.md](docs/BTCVSD-CN.md) | 蓝牙语音 btcvsd：CONSYS SRAM ↔ PCM、DT 节点、五个上游修整、声卡验证 |
| [docs/FUSB301-CN.md](docs/FUSB301-CN.md) | Type-C CC 控制器 fusb301：状态更新加锁、sleep PM ops（-95 的根因）、shutdown 留在 sink |
| [docs/BT-BATTERY-CN.md](docs/BT-BATTERY-CN.md) | 蓝牙（含 BD 地址坑）、电池/充电/限压、音频、cpufreq、A72、5 GHz 现状 |
| [docs/BUILD-LAYOUT-CN.md](docs/BUILD-LAYOUT-CN.md) | **构建脚本分层**：改一个桌面只动 `desktops/<flavour>.sh`；含"改哪里"决策表 |
| [docs/DESKTOPS-CN.md](docs/DESKTOPS-CN.md) | 桌面环境构建：KDE / niri + DMS / Hyprland / XFCE（macOS 风格），`make rootfs-<桌面>` |
| [docs/NIRI-IMAGE-CN.md](docs/NIRI-IMAGE-CN.md) | niri + DMS 镜像：启动链、软光栅三分、与 KDE 镜像的对齐/差异、上机验收清单 |
| [docs/NEXTKDE-CN.md](docs/NEXTKDE-CN.md) | **NextKDE（Quickshell shell）**：在主机上交叉编译再装进镜像（clang + lld + rootfs 当 sysroot，约 5 分钟）、`make nextkde-bake`、kosctl 补丁与四个坑、复现清单 |
| [docs/GEMINI-CONFIG-CN.md](docs/GEMINI-CONFIG-CN.md) | `gemini-config`：raspi-config 风格的 whiptail TUI（空格切换/回车应用/Esc 返回），开关 SSH/蓝牙/WiFi/自动校时/传感器/大核/CPU 全频段/GPU 高频/音频唤醒/触摸板模式；含 `gemini-time-sync` 的三层校时方案 |
| [docs/TOUCHPAD-CN.md](docs/TOUCHPAD-CN.md) | **触摸屏当触摸板**（`TouchpadEmulator`）：开关、手势、systemd 单元、arm64 构建、uinput 内核选项、排错 |
| [docs/FLASHING-CN.md](docs/FLASHING-CN.md) | **刷机总纲**：usbfs 限额（长传输掉线的真因）、SPFT 时序、刷后 `authorized 0→1` 启动、失败后的冷启动 |
| [docs/DEVICES-CN.md](docs/DEVICES-CN.md) | 两台开发机 A/B：WiFi/USB 地址、免按键刷机（preloader + SPFT console）、分区写保护、音频验收 |
| [docs/ARCH-WIFI-CN.md](docs/ARCH-WIFI-CN.md) | WiFi 驱动约束（RSN/AKM/WMM）与两个 wpa_supplicant 补丁 |
| [docs/DISPLAY-LCM-CN.md](docs/DISPLAY-LCM-CN.md) | **两种屏幕（NT36672 / SSD2092）的识别、时序、黑屏排查顺序** |
| [docs/NETCONSOLE-DEBUG-CN.md](docs/NETCONSOLE-DEBUG-CN.md) | netconsole + pstore 调试手册（含真实 panic 案例） |
| [docs/IXOO-REFERENCE-CN.md](docs/IXOO-REFERENCE-CN.md) | 同类工程 `ixoo/gemini-pda-mainline` 的对照与取舍（**最近同步 `8016e423`，2026-11-19**：新增 28 个提交全是 cpuidle/SODI 实验，无可采纳项；我们把可用的那半 —— SPM `mem` 挂起 —— 已在 0107 落地） |
| [docs/GEORGEWHEWELL-BRANCHES-CN.md](docs/GEORGEWHEWELL-BRANCHES-CN.md) | 同一基线的 `georgewhewell/linux-gemini` 52 个分支逐项对比：SP5509 摄像头、蜂窝 CCCI、HEVC、M4U 等哪些能照抄 |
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
  `gemini-config`、触摸板模拟、netconsole/pstore 调试链路，以及一整套针对
  wpa_supplicant 2.12 / DVFSP 门控 / AFE 组件 / DSI 恢复 / 启动耗时 / 视频硬解 / FM /
  摄像头 / 电量计 / A72 admission 的修复（现在都收在 `sources/linux-gemini` 这棵移植树里，
  配方与移植期补丁见 §5）。
