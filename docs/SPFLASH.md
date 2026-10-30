# 使用 MTK SP Flash Tool 刷入 Gemini PDA

本文说明如何用 **MediaTek SP Flash Tool（SPFT）** 把本工程生成的
`gemini-boot.img` 和 `gemini-rootfs.img` 刷进 Gemini PDA。

> **先读**
>
> - 刷机有变砖风险；请先按 [FLASHING.md](FLASHING.md) 备份 `boot`、
>   `recovery`、`nvram`、`nvdata` 等分区。
> - 不要使用 **Format All + Download**，也不要刷 `preloader`/`lk`/
>   `nvram`，除非你明确知道自己在做什么。
> - 第一次只刷 **recovery** 分区，并按住 **ESC** 启动测试。
> - 内核目前只有串口输出，请先准备 USB-UART 串口线（[SERIAL.md](SERIAL.md)）。
> - **没有 SD 卡**、要把 rootfs 放进 eMMC 的话，先看
>   [SPFLASH-NO-SD.md](SPFLASH-NO-SD.md)。

---

## 0. 一条命令刷 `boot`（推荐，无需按键）

`boot`/`lk`/`logo`/`tee*`/`keystore` 这些启动链分区被 preloader 写保护：
从设备里 `dd` 到 `/dev/mmcblk0p22` 会**静默丢弃**（读回永远是旧内容，dmesg
里也没有 I/O 错误）。只有 preloader/DA 能写，所以要走 SPFT；而 preloader
每次开机都会以 `0e8d:2000` 枚举约 2 秒，因此可以在设备已经跑 Linux 的情况下
「起 SPFT → 重启设备」完成刷机：

```bash
# 刷 out-gemini/gemini-boot.img 到 boot，并先重启 192.168.88.144
DEVICE_PASSWORD=gemini ./scripts/81-spft-flash.sh --reboot 192.168.88.144

# 两台（A 10.15.19.82 / B 10.15.20.83，默认 DEVICES 变量）
DEVICE_PASSWORD=gemini ./scripts/81-spft-flash.sh -n

# 换分区/换镜像
./scripts/81-spft-flash.sh -p recovery out-gemini/gemini-boot.img
```

脚本做的事：用 `patches/scatter/` 里的散列文件生成一份「只勾选目标分区」的
副本 + SPFT console 配置（`flash_tool -i config.xml`），启动工具后等日志出现
`Search usb` 再 `ssh reboot` 目标机，轮询到 `Download Succeeded` 为止。

两个必须知道的坑：

- scatter 里的 `file_name` 必须是**相对路径**（相对散列文件所在目录），写绝对
  路径会被工具判定成 `Enable(0)`，于是"没有可下载的分区"。
- 重启要等 `Search usb` 之后；先重启再起工具会错过 preloader 的 ~2 s 窗口。

设备重启后宿主机的 USB gadget 网卡会重新枚举并丢掉静态地址，用
`sudo tools/netconsole-host-setup.sh` 恢复（A `10.15.19.1`，B `10.15.20.1`）；
两台设备也在 WiFi 上（`home`），刷完也可以直接用 WiFi 的 IP 连。

---

## 1. 为什么用 SPFT

Gemini 的 bootloader 是修改版 LK，支持两种刷写方式：

| 方式 | 适用 | 说明 |
| --- | --- | --- |
| fastboot | 开发调试 | 需要 LK 暴露 fastboot；命令简单 |
| **SP Flash Tool** | 官方/救砖 | 走 MTK BROM/preloader，不依赖 fastboot |
| dd（设备内） | 已有 Linux | `dd if=... of=/dev/disk/by-partlabel/recovery` |

SPFT 通过 USB 进入 MTK 的 **Download Mode**（BROM/preloader），把文件
按 scatter 文件里的地址写入 eMMC。它不需要 Android 或 Linux 正常运行，
因此也用于救砖。

---

## 2. 准备

### 2.1 软件

- **SP Flash Tool**：优先使用 Planet 官方 Gemini 固件包内附带的版本
  （通常是 v5.16xx–v5.19xx，支持 MT6797）。单独下载时建议
  v5.1640 / v5.1728 / v5.1752 / v5.1804。
- **scatter 文件**：必须使用与当前设备分区布局匹配的
  `MT6797_Android_scatter.txt`。最可靠的来源是 **Planet 官方 Gemini
  Linux/Android 固件包**，或你之前刷过的 Linux 镜像包。
- **MTK USB VCOM 驱动**（Windows）：固件包里的
  `MTK_USB_VCOM_Drivers` / `Driver_Auto_Installer`。
- **本工程产物**：
  - `out/gemini-boot.img`
  - `out/gemini-rootfs.img`（可选，SD 卡启动时不需要）
  - `out/SHA256SUMS`（建议先校验）

Windows 下建议把文件放到简单路径，例如 `C:\gemini\`，避免中文和空格。

### 2.2 硬件

- 电量 > 50%，刷机过程中不要拔线；
- 使用质量好的 USB-C 数据线，优先插主板 USB 2.0 口，不要经过 Hub；
- Gemini 的 USB-C 口在机身左侧。

### 2.3 校验镜像

```bash
cd ~/plant-gemini-pda-linux
sha256sum -c out/SHA256SUMS
```

### 2.4 检查 boot.img 是否能放进 recovery

Gemini 的 `recovery` 和 `boot` 分区通常都是 **16 MiB**：

```bash
stat -c '%s bytes' out/gemini-boot.img
# 15255552 bytes = 14.55 MiB，可以放进 16 MiB
```

如果以后往 initramfs 里加了东西导致超过 16 MiB，SPFT 会报分区越界。

### 2.5 检查 scatter 里的分区大小

用一个简单脚本列出 scatter 的分区名和大小：

```bash
python3 - <<'EOF'
import re, sys
txt = open('MT6797_Android_scatter.txt', errors='ignore').read()
for blk in re.split(r'-\s*partition_index', txt):
    n = re.search(r'partition_name:\s*(\S+)', blk)
    s = re.search(r'partition_size:\s*(0x[0-9a-fA-F]+)', blk)
    if n and s:
        size = int(s.group(1), 16)
        print(f'{n.group(1):24s} {size:>12d} bytes  ({size/1024/1024:.1f} MiB)')
EOF
```

重点看：

- `recovery` ≥ 15,255,552 字节；
- 如果要把 rootfs 刷到 `linux` 分区，`linux` ≥ 6,442,450,944 字节
  （6 GiB，即 `0x180000000`）。

Gemian 常见的 scatter 里：

```
recovery  0x1000000      (16 MiB)
boot      0x1000000      (16 MiB)
linux     0x76ddfffff    (~31.7 GiB)
userdata  0xc0000000     (3 GiB)
```

不同固件/分区工具的结果不同，**以你手上的 scatter 为准**。

---

## 3. 先备份（强烈建议）

SPFT 的 Readback 可以完整读回 eMMC。至少备份：

- `EMMC_BOOT_1`：`0x0` – `0x40000`（preloader 区）
- `EMMC_USER`：`0x0` – eMMC 末尾（完整用户区）

步骤概要：

1. SPFT 打开 scatter；
2. 切到 **Readback** 页；
3. Add 一个条目，命名 `ROM_0`，Start `0x0`，Length `0x40000`，
   选择 `EMMC_BOOT_1` 区域，Save；
4. 再 Add 一个条目，命名 `ROM_1`，Start `0x0`，Length 填 eMMC_USER
   总大小（可从 scatter 最后一个分区的
   `physical_start_addr + partition_size` 计算），选择 `EMMC_USER`；
5. 点 Readback，关机后插入 USB，等待完成（可能需要约 1 小时）。

更快的办法是在已 root 的 Android/Gemian 上 `dd` 备份启动相关分区，
见 [FLASHING.md](FLASHING.md) 和 `scripts/85-backup.sh`。

---

## 4. Windows 下刷入

以下以常见 SPFT 5.x 界面为例。不同版本按钮文字略有差异。

### 4.1 安装驱动

1. 解压 `MTK_USB_VCOM_Drivers`；
2. Windows 10/11 需要先禁用驱动签名强制（高级启动 → 禁用驱动程序
   签名强制），否则 VCOM 驱动可能装不上；
3. 运行 `InstallDriver.exe` / `Driver_Auto_Installer.exe`；
4. 设备关机，用 USB 连接电脑，设备管理器里应短暂出现
   `MediaTek PreLoader USB VCOM (Android)`；
5. 如果出现黄色感叹号，卸载设备并重新安装驱动。

> 不要同时打开 Phone Suite、adb、ModemManager 等会抢占串口的程序。

### 4.2 打开 scatter

1. 运行 `flash_tool.exe`；
2. 点击 **Scatter-loading File**，选择你的
   `MT6797_Android_scatter.txt`；
3. 列表会显示所有分区。确认 `recovery`、`boot`、`linux` 等分区存在，
   地址/大小与预期一致；
4. 如果提示 “Please check the platform of the scatter file” 或
   “DA and scatter mismatch”，说明 SPFT 版本与 scatter 不匹配，
   换用固件包内附带的 SPFT。

### 4.3 刷 boot.img 到 recovery（推荐第一次这样做）

1. 顶部下拉框选择 **Download Only**（不要选 Format All + Download，
   也不要选 Firmware Upgrade）；
2. 在分区列表中 **只勾选 `recovery`**；
3. 点击 `recovery` 行的 **Location / File** 单元格，选择
   `C:\gemini\gemini-boot.img`；
4. 确认其他所有分区都 **没有** 勾选（尤其 preloader、lk、nvram）；
5. 点击 **Download**（绿色下载箭头）；
6. **立即** 把关机状态的 Gemini 用 USB 线插入电脑；
7. SPFT 会先显示红色进度条（下载 DA），然后黄色（写入），最后
   **绿色圆圈** 表示成功；
8. 断开 USB，按住 **ESC** 开机，从 recovery 启动。

> 如果错过 preloader 的握手窗口（通常只有几秒），SPFT 会超时。
> 拔掉 USB，确认设备关机，重新点 Download，再插线。

### 4.4 刷 rootfs 到 linux 分区（可选）

如果不想用 SD 卡，可以把 Arch rootfs 刷进 eMMC 的 Linux 分区。

1. 确认 scatter 中的 `linux` 分区 ≥ 6 GiB；
2. 顶部仍选 **Download Only**；
3. **只勾选 `linux`**（不要勾 `userdata`，那会清空 Android 数据）；
4. 点击 `linux` 行的 Location，选择
   `C:\gemini\gemini-rootfs.img`；
5. 点 Download → 关机插线 → 等绿色圆圈；
6. 首次启动后，如果分区比 6 GiB 大，可以扩展文件系统：

```bash
lsblk -f
sudo resize2fs /dev/disk/by-partlabel/linux
# 或 resize2fs /dev/mmcblk0pXX
```

> **注意**
>
> - 如果设备是原厂 Android 布局、没有 `linux` 分区，不要强行刷
>   `userdata`；请用 SD 卡启动，或先用 Planet Partition Tool 重新分区
>   （会清空数据）。
> - `gemini-rootfs.img` 带卷标 `GEMINIROOT`，initramfs 靠卷标找根分区，
>   刷到 `linux` 或 `userdata` 或 SD 卡都可以，只要卷标没被改。
> - SPFT 只写入镜像长度，分区剩余空间不会自动扩展，需手动
>   `resize2fs`。

### 4.5 刷 SD 卡（不走 SPFT）

SD 卡启动不需要 SPFT 写 rootfs：

```bash
./scripts/80-flash.sh sd /dev/sdX --yes
```

然后把 `gemini-boot.img` 按 4.3 刷到 recovery，插卡、按住 ESC 开机。

---

## 5. Linux 下刷入

SPFT 也有 Linux 版（通常是 `SPFlashToolV5.*_Linux.zip`）。老版本依赖
Qt4/libpng12，在较新的 Arch 上可能跑不起来；可以：

- 使用 Planet 固件包里的 Linux 版；
- 或在 Ubuntu 18.04/20.04 虚拟机/容器里运行，并把 USB 设备直通进去。

### 5.1 udev 规则

创建 `/etc/udev/rules.d/99-mtk-vcom.rules`：

```
SUBSYSTEM=="usb", ATTR{idVendor}=="0e8d", MODE="0666", GROUP="plugdev", ENV{ID_MM_DEVICE_IGNORE}="1"
SUBSYSTEM=="usb", ATTR{idVendor}=="0e8d", ATTR{idProduct}=="0003", MODE="0666"
SUBSYSTEM=="usb", ATTR{idVendor}=="0e8d", ATTR{idProduct}=="2000", MODE="0666"
```

然后：

```bash
sudo udevadm control --reload-rules
sudo udevadm trigger
sudo systemctl stop ModemManager    # 防止它抢占 VCOM 串口
sudo modprobe -r usbserial option   # 如已加载
```

### 5.2 运行

```bash
unzip SPFlashToolV5.*_Linux.zip
cd SPFlashToolV5.*
sudo ./flash_tool
```

之后的步骤与 Windows 相同：

1. Scatter-loading 选择 scatter；
2. **Download Only**；
3. 只勾选 `recovery`（或 `linux`），选择对应镜像；
4. 点 Download；
5. 关机插入 USB；
6. 等待绿色圆圈。

用 `lsusb` 可以在插线瞬间看到：

```
0e8d:0003 MediaTek Inc. MT6227 phone
0e8d:2000 MediaTek Inc. MT65xx Preloader
```

如果没有出现，换 USB 口/线，或检查 udev/驱动。

### 5.3 深色桌面下白字白底的修复

SP Flash Tool v6 在 Linux 上会自己调用 `QPalette::setBrush` 设一套
“半套”深色配色：背景是深色、文字是白色，但 `Base`/`AlternateBase`
仍是白色。于是在 KDE 深色主题下会出现白底白字（常见于“下载/读回”
标签页、列表表头）。它自带 Qt5，改系统主题或 `QT_STYLE_OVERRIDE`
都没用。

用 `LD_PRELOAD` 忽略它的 `setBrush` 调用即可强制回 Qt 默认浅色配色：

```bash
cd SPFlashToolV6目录
gcc -shared -fPIC -O2 -o liblightpalette.so \
    ~/plant-gemini-pda-linux/tools/spflash-lightpalette.c
LD_PRELOAD=$PWD/liblightpalette.so QT_QPA_PLATFORM=xcb ./SPFlashToolV6.sh
```

`tools/spflash-lightpalette.c` 是一个空实现的 `QPalette::setBrush`
符号，只影响 SPFT 自己构造调色板，不影响扫描/下载逻辑。

### 5.4 命令行替代：mtkclient

如果 SPFT 在 Linux 上依赖太麻烦，可以用开源的
[mtkclient](https://github.com/bkerler/mtkclient)：

```bash
# 仅作示例，请先阅读 mtkclient 文档并备份
mtk w recovery out/gemini-boot.img
mtk w linux    out/gemini-rootfs.img
```

它同样走 BROM/preloader，但命令和兼容性请以 mtkclient 文档为准。

---

### 5.5 Linux 命令行自动化（console mode，无需手工插拔）

SPFT v5 自带 **console mode**：`flash_tool -i <配置 xml>`，完全无 GUI。配合
"设备复位时 preloader 会枚举约 3 秒"这一点，可以做成**远程迭代**：

```bash
# 1) 配置（console_mode.xsd 约束）：只刷 boot
cat > /tmp/p22-download.xml <<'XML'
<?xml version="1.0" encoding="UTF-8"?>
<flashtool-config version="1.0">
  <general>
    <chip-name>MT6797</chip-name>
    <storage-type>EMMC</storage-type>
    <download-agent>/path/to/MTK_AllInOne_DA.bin</download-agent>
    <scatter>/path/to/MT6797_Android_scatter_x25_x27_LinuxOnly_ARCH_BOOT-ONLY.txt</scatter>
    <connection type="BromUSB" high-speed="true"/>
  </general>
  <commands>
    <download-only/>
  </commands>
</flashtool-config>
XML

# 2) 启动 SPFT（需要 root 访问 USB 设备；DISPLAY 只用于生成窗口，console mode 无需交互）
sudo -S env DISPLAY=:0 HOME=$HOME LD_LIBRARY_PATH=/path/to/spflash \
     /path/to/spflash/flash_tool -i /tmp/p22-download.xml > /tmp/flash.log 2>&1 &

# 3) 让设备复位（SPFT 在 120 s 内扫描 USB，复位后 1–3 s 会看到 preloader）
ssh root@10.15.19.82 'sync; systemctl reboot'

# 4) 看结果
grep -E "BROM connected|WRITE TO PARTITION|Download Succeeded" /tmp/flash.log
```

实测输出：

```text
Begin  MediaTek SP Flash Tool v5.1720.00
Connecting to BROM...
BROM connected → Downloading & Connecting to DA... → DA Connected
[23] WRITE TO PARTITION [ boot ]
download speed: 26.40MB/s
Download Succeeded.
```

要点与坑：

- scatter 里的 `file_name` 必须是镜像的**相对文件名**（例如
  `gemini-archlinux-p22.img`），所以把这个文件名对应的镜像放在 scatter 同目录；
- `-c download` 可以覆盖配置里的命令，`-s <scatter>` 可覆盖 scatter 路径；
- 如果这次没抓到 preloader，设备会正常开机回到系统（**不会变砖**），重试即可；
- 一旦进入下载模式，设备会停在 preloader 直到 SPFT 完成或超时——所以中途失败可以
  再跑一遍，不需要物理干预；
- **驱动模块**（如 `mt6797-wifi.ko`）不需要刷机：`scp` 到
  `/usr/lib/modules/<kver>/kernel/...` 后 `depmod -a` + 重启即可，迭代更快。

## 6. 首次启动

1. 刷完 recovery 后，断开 USB；
2. 关机；
3. **按住 ESC** 再开机（进入 recovery 模式，不初始化基带）；
4. 串口（921600 8N1）应看到 LK → 内核 → initramfs → systemd；
5. 登录：

```
Arch Linux ARM 7.3.0-rc7-gemini+ (ttyS0)
gemini login: root
Password: gemini
```

如果根分区在 SD 卡，确认卡已插入、卷标为 `GEMINIROOT`；如果在
`linux` 分区，确认已按 4.4 刷入。

---

## 7. 常见错误与处理

| SPFT 提示 | 原因 | 处理 |
| --- | --- | --- |
| `BROM ERROR: S_TIMEOUT` | 错过 preloader 窗口 / 驱动 | 重机关机，点 Download 后立刻插线 |
| `BROM ERROR: S_DL_GET_DRAM_SETTING_FAIL` | DA/SPFT 版本不匹配 | 换固件包内附带的 SPFT |
| `BROM ERROR: S_DA_SDMMC_READ_FAILED` | eMMC 通信/供电 | 换线/换口，充电后再试 |
| `STATUS_BROM_CMD_SEND_DA_FAIL` | 驱动/USB 被占用 | 停 ModemManager，换 USB 2.0 口 |
| `ERROR: S_PARTITION_NOT_FOUND` | scatter 与分区表不匹配 | 用匹配当前固件的 scatter |
| `image is too large` / 越界 | 镜像大于分区 | 检查分区大小；缩小 rootfs 或换分区 |
| 绿色圆圈但无法启动 | 刷错分区 / DTB 问题 | 串口看 LK 日志；刷回备份的 recovery |
| 设备管理器无反应 | 驱动/线/口 | 换线，装 VCOM 驱动，禁用驱动签名 |
| 刷到一半断开 | USB/供电 | **不要慌**，重新进入 Download 再刷；必要时用完整固件 Firmware Upgrade |

### 救砖

- 只刷坏 `recovery`/`boot`：用 SPFT 刷回备份的 `recovery.img`/`boot.img`。
- 刷坏 `preloader`/`lk`：
  - 重新打开 SPFT，加载 **完整官方固件** 的 scatter；
  - 选择 **Firmware Upgrade**（会清空数据）；
  - 关机插线，等待完成；
  - 如果 BROM 还能识别（`lsusb` 能看到 `0e8d:0003`），通常能救回。
- 完全无反应：尝试不同 USB 口/电脑、电池充电、按键组合；最后手段是
  拆机找 test point（不建议）。

---

## 8. 刷机检查清单

- [ ] 已备份 `boot`、`recovery`、`nvram`、`nvdata`
- [ ] 使用与当前分区布局匹配的 scatter
- [ ] SPFT 选择 **Download Only**
- [ ] 只勾选目标分区（recovery 或 linux）
- [ ] `gemini-boot.img` < 16 MiB
- [ ] `linux` 分区 ≥ 6 GiB（如果用 eMMC rootfs）
- [ ] 电量 > 50%，USB 线可靠
- [ ] 刷完按住 ESC 启动，串口 921600 有输出
- [ ] 登录后 `passwd` 修改默认密码

---

## 9. 参考

- Planet 官方 Gemini Linux Flashing Guide（需登录 Planet 支持站点）
- Gemian wiki：<https://github.com/gemian/gemian/wiki/Flashing>
- Gemian 内核编译/boot.img 参数：
  <https://github.com/gemian/gemian/wiki/KernelCompilation>
- Hovatek SP Flash Tool 教程：
  <https://forum.hovatek.com/thread-13970.html>
- 本工程刷机/备份总览：[FLASHING.md](FLASHING.md)
