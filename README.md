# plant-gemini-pda-linux

在 **Planet Computers Gemini PDA**（联发科 MT6797 / Helio X27）上运行
**主线 Linux 内核 + Arch Linux ARM** 的构建工程。

本工程会：

1. 拉取并锁定一份主线 Linux 内核源码；
2. 在其上合入 Gemini PDA 的设备树（DTS）以及必要的 MT6797 补丁；
3. 用 LLVM/clang 交叉编译 arm64 内核、DTB 和模块；
4. 生成一个带救援 Shell 的 initramfs；
5. 按 Gemini LK 引导程序的要求打包成 Android boot image（`gemini-boot.img`）；
6. 用 Docker + qemu-user 构建 Arch Linux ARM rootfs，并生成 ext4 镜像和整卡镜像；
7. 提供刷机、备份、串口调试和状态检查脚本。

> **重要：先读 [docs/KERNEL-STATUS.md](docs/KERNEL-STATUS.md)。**
>
> 截至 2026 年，主线内核里 MT6797 的支持非常有限：串口、eMMC/SD、I2C
> 和少量传感器可以工作；**显示、USB、Wi-Fi/蓝牙、基带、音频、键盘/触摸
> 在主线内核中还没有可用驱动**。本工程的目标是提供一个可编译、可启动、
> 可持续开发的 bring-up 基线，而不是一个日常可用的发行版。
>
> 日常使用请继续使用 Gemian（3.18 下游内核）或原厂 Android。
> 刷机有风险，请先按 [docs/FLASHING.md](docs/FLASHING.md) 做好备份。
>
> **需要 WiFi / 键盘 / DRM 时**，本工程另提供已验证的
> `linux-gemini 7.2.9` 构建路径（见下面“WiFi / 键盘 Arch 镜像”），
> 不再依赖主线 7.3-rc7 的缺失驱动。

---

## 1. 硬件与引导要点

| 项目 | 内容 |
| --- | --- |
| SoC | MediaTek MT6797 / MT6797X（Helio X27），4×A53 + 4×A53 + 2×A72 |
| 内存/存储 | 4 GiB RAM / 64 GiB eMMC + microSD |
| 屏幕 | 5.99" 1080×2160（面板 NT36672，下游 DTS 里写作 R63419） |
| PMIC | MT6351（I2C/PMIC wrapper），充电 BQ24261，Type-C FUSB301 |
| 键盘 | AW9523 I2C GPIO 扩展器扫描矩阵 |
| 连接 | MT6631 Wi-Fi/BT，MT6176 基带 |
| Bootloader | 修改版 LK（Little Kernel），Android boot image v0 |
| 内核加载地址 | `0x40080000`，ramdisk `0x45000000`，tags `0x44000000` |
| cmdline 要求 | 必须包含 `bootopt=64S3,32N2,64N2`（LK 只检查第 18 个字符后的 `64`） |

设备树必须以 **DTB 追加在 `Image.gz` 之后** 的方式打包（arm64 不支持
32 位 ARM 的 appended DTB），并且 DTB 末尾要预留至少 16 KiB 给 LK
写入它自己的属性。本工程的脚本已经处理这些细节。

Gemini 的 LK 通过按键选择启动分区：

```
          [ESC] [银色侧键]
[0][0] -> boot      正常启动
[0][1] -> boot2
[1][0] -> recovery  按住 ESC 启动（不初始化基带，最适合内核调试）
[1][1] -> boot3
```

---

## 2. 主机要求

- Arch Linux x86_64（其他发行版也可，只要工具齐全）
- `git curl libarchive cpio make clang lld llvm python bc openssl e2fsprogs kmod docker`
- Docker 可用（构建 arm64 rootfs 用；首次会自动注册 qemu-user binfmt）
- 约 15 GiB 磁盘、8 GiB 内存（内核构建）

Arch 上安装依赖：

```bash
sudo pacman -S --needed git curl libarchive cpio make clang lld llvm \
                 python bc openssl e2fsprogs kmod docker
sudo systemctl enable --now docker
```

没有 sudo 时也能构建内核（本工程会把 `bc` 下载到 `.toolchain/`），但
rootfs 需要 Docker。

---

## 3. 快速开始

```bash
cd ~/plant-gemini-pda-linux

make deps       # 检查依赖
make sources    # 拉取并锁定主线内核（默认 7.3-rc7 提交）
make prepare    # 打补丁、安装 Gemini DTS、生成 .config
make kernel     # 编译 Image.gz + DTB + 模块
make modules    # 编译 gemini_simplefb.ko
make initramfs  # 生成 busybox initramfs（含救援 Shell）
make bootimg    # 生成 out/gemini-boot.img
make rootfs     # 生成 Arch Linux ARM rootfs + out/gemini-rootfs.img
make image      # 生成 SD 卡镜像、校验和、构建信息
make check      # 检查镜像一致性
make test       # 在 QEMU 中启动 kernel + rootfs（需要 Docker）
make status     # 查看版本与产物
```

> 本工程已在 QEMU `virt` 机器上完成端到端验证：内核启动 → initramfs
> 找到 `GEMINIROOT` → `switch_root` → systemd 到达 multi-user → 串口
> getty 登录提示。这不能验证 MT6797 硬件驱动，但能验证镜像/根文件系统
> 和启动流程本身。`make test` 会自动跑这两项测试。

### WiFi / 键盘 Arch 镜像（linux-gemini 7.2.9）

主线 7.3-rc7 没有 MT6797 WiFi/键盘/DRM 驱动。本工程额外提供
`linux-gemini 7.2.9` 路径，使用与 NixOS 真机验证相同的
`gemini_defconfig`、WiFi 固件、NetworkManager 和键映射：

```bash
make prepare-gemini
make kernel-gemini JOBS=8
make initramfs-gemini
make bootimg-gemini
make rootfs-gemini
make arch-x25-spflash
```

产物（文件名固定，重新构建就地覆盖，不保留旧副本）：

```text
out-gemini/gemini-archlinux-x25-wifi-spflash.zip   # 完整刷机包
out-gemini/archlinux-x25-spflash-package/          # 解开的同一份内容
```

`make arch-x25-spflash` 每次会先清掉上次的包目录和 zip，并在结束时删除
3 GiB 打包用临时镜像、p32 暂存镜像，所以不会出现 `-v2`/`-new` 之类的
副本。已有的旧包用 `make clean-images` 一次性清掉（只删 zip/包目录/打包
用镜像，保留 kernel/boot/rootfs 构建树，不会触发重编）。

该包适配 **x25/x27 LinuxOnly** 布局，输出与 NixOS 包相同的三分区结构：

```text
gemini-archlinux-p22.img          # boot
gemini-archlinux-p29-rootfs.img   # Arch rootfs, label GEMINIROOT
gemini-archlinux-p32-hostkey.img  # NixOS 风格 host-key 参考，可禁用
```

p29 的 ext4 标签是 `GEMINIROOT`。p32 是可选参考镜像，scatter 默认写入；
不想覆盖 p32 时把 userdata 的 `is_download` 改成 false。

- 内核 cmdline 沿用 NixOS 已验证的 `clk_ignore_unused`、
  `regulator_ignore_unused`、`fbcon=rotate:3`、`GEMINI_A72_CI9_M39` 等，
  并在 initramfs 写入 `14000000.syscon/activate_drm`，复现 NixOS 的显示激活。
- SSH 已启用，允许 root 密码登录；默认密码 `gemini`（请首次登录后修改）。
- 控制台默认 `gemini-gb`，`gemini-keymap us` 可切 US。
- `gemini-wifi.service` 加载 WMT/WIFI 固件，NetworkManager 管理 `wlan0`。

完整适配记录见
[docs/NIXOS-WIFI-KEYBOARD-ADAPTATION-CN.md](docs/NIXOS-WIFI-KEYBOARD-ADAPTATION-CN.md)，
刷机说明见
[docs/ARCHLINUX-X25-X27-WIFI-SPFLASH-CN.txt](docs/ARCHLINUX-X25-X27-WIFI-SPFLASH-CN.txt)。

### 抓启动日志（netconsole）

镜像已内置 USB gadget（`usb0`，设备 `10.15.19.82/24`）+ netconsole，
宿主机接上左侧 USB-C 口后即可实时收内核日志，不需要串口：

```bash
NIC=$(ip -br link | awk '$3=="42:00:15:19:82:00"{print $1}')
sudo ip addr replace 10.15.19.1/24 dev "$NIC" && sudo ip link set "$NIC" up
make netconsole      # 先起监听，再给设备上电
```

`make netconsole` 会把日志写到 `logs/netconsole-<时间>.log`，并剥掉
netconsole 的扩展头、显示内核时间戳和丢包数量。完整流程（含抓不到包时
的排查顺序、早期日志回放、运行期增删目标）见
[docs/NETCONSOLE-DEBUG-CN.md](docs/NETCONSOLE-DEBUG-CN.md)。

也可以直接：

```bash
make all
```

所有中间产物在 `out/`，源码在 `sources/`，两者都不会提交到 git。

### 可调参数

内核配置由 `patches/config/gemini.fragment` 叠加在 arm64 `defconfig` 上生成；
`make prepare` 每次都会重新生成 `.config`，因此请改 fragment 而不是直接
改 `out/kernel/.config`。其他参数编辑 `config.env`，或用环境变量覆盖：

```bash
make KERNEL_REF=v7.4 sources          # 换内核版本/标签
make ROOTFS_SIZE_MB=8192 rootfs       # 更大的 rootfs
make BOOT_CMDLINE="bootopt=64S3,32N2,64N2" bootimg
```

---

## 4. 产物

| 文件 | 用途 |
| --- | --- |
| `out/gemini-boot.img` | 刷入 `boot` / `recovery` / `boot2` / `boot3` 分区 |
| `out/gemini-rootfs.img` | ext4 根文件系统，卷标 `GEMINIROOT` |
| `out/gemini-rootfs.tar.zst` | 同样内容的 tar 包，便于手工安装 |
| `out/gemini-sdcard.img` | MBR + ext4 的整张 SD 卡镜像（推荐先这样试） |
| `docs/SPFLASH.md` | 使用 MTK SP Flash Tool 刷入的详细指导 |
| `docs/NIXOS-WIFI-KEYBOARD-ADAPTATION-CN.md` | WiFi/键盘/显示适配记录（含 NixOS 验证过程） |
| `docs/ARCHLINUX-X25-X27-WIFI-SPFLASH-CN.txt` | Arch 版 x25/x27 WiFi 刷机包说明（随包分发） |
| `docs/NETCONSOLE-DEBUG-CN.md` | 用 netconsole + USB gadget 抓启动日志的调试手册（含 pstore 事后取证） |
| `docs/ARCH-WIFI-CN.md` | Arch 镜像 WiFi：驱动约束、两个补丁、排错流程 |
| `docs/BOOT-TIME-CN.md` | 开机 46 秒的去向（dvfsp probe 的 45s 等待）与修复 |
| `docs/IXOO-REFERENCE-CN.md` | 同类工程 `ixoo/gemini-pda-mainline` 的对比笔记（采纳/不采纳项） |
| `out/SHA256SUMS`、`out/BUILD-INFO.txt` | 校验和与构建信息 |
| `out/gemini-archlinux-spflash.zip` | **Windows 直接刷机包**：两个 scatter + boot.img + 3 GiB rootfs + 中文说明 |

注意：

- `gemini-boot.img` 约 14.5 MiB，Gemini 的 `boot`/`recovery` 分区都是
  16 MiB，请不要再往 initramfs 里塞大文件；
- rootfs 默认 6 GiB，因此 SD 卡至少 8 GB；
- rootfs 的 `/boot/gemini-boot.img` 保存了当前内核镜像，设备上可用
  `sudo gemini-flash-boot recovery` 把新内核写到 recovery 分区；
- rootfs 内的 `/usr/share/doc/gemini/` 有完整文档。

rootfs 默认包含：systemd、OpenSSH、NetworkManager、zram-generator、
vim/nano/htop、i2c-tools、usbutils、evtest、terminus 字体等。

默认账号（**请尽快修改**）：

```
root / gemini
gemini / gemini   （在 wheel 组，可用 sudo）
```

QEMU 下验证结果示例：

```
[gemini-init] switching to Arch Linux ARM on /dev/vda1
[  OK  ] Reached target Multi-User System.
Arch Linux ARM 7.3.0-rc7-gemini+ (ttyAMA0)
gemini login:
```

---

## 5. 刷机（摘要）

强烈建议先刷到 **recovery 分区** 测试：按住 ESC 开机即从 recovery 启动，
不会动 Android 的 `boot` 分区，也不会初始化基带。

```bash
# 1) 备份！见 docs/FLASHING.md
./scripts/85-backup.sh

# 2) 把 boot.img 刷到 recovery（需要 fastboot）
./scripts/80-flash.sh boot recovery

# 3) 准备根文件系统（二选一）
#    a. 写入 SD 卡（推荐，不影响机身存储）
./scripts/80-flash.sh sd /dev/sdX --yes
#    b. 或写入 eMMC 的某个 Linux 分区（会清空该分区）
./scripts/80-flash.sh rootfs /dev/mmcblk0p29 --yes
```

如果 bootloader 不提供 fastboot，可以用 SP Flash Tool 的
“Download Only”模式只勾选 `recovery` 分区刷入 `gemini-boot.img`；
或者在已有的 Gemian 系统里：

```bash
sudo dd if=out/gemini-boot.img of=/dev/disk/by-partlabel/recovery
sync
```

详细步骤、分区说明和救砖方法见 **[docs/FLASHING.md](docs/FLASHING.md)**；
使用 MTK SP Flash Tool 的完整图文流程见 **[docs/SPFLASH.md](docs/SPFLASH.md)**；
**没有 SD 卡、刷入内部 eMMC** 见 **[docs/SPFLASH-NO-SD.md](docs/SPFLASH-NO-SD.md)**。

---

## 6. 串口控制台（必须）

主线内核在 Gemini 上目前**只有串口输出**可用。Gemini 支持 MediaTek 的
“USB UART”模式：用 USB-C 转 USB-A 转接头 + 四线 USB-A 线 + FTDI 串口线，
把 VCC/GND/D-/D+ 接到 FTDI 上，插上后 preloader 会自动把 USB 口切到
UART 模式。

- 波特率：**921600 8N1**
- 设备节点：`/dev/ttyUSB0`（FTDI）
- 需要给 USB 线提供 VCC，否则 preloader 检测不到

接线与排错见 **[docs/SERIAL.md](docs/SERIAL.md)**。

```bash
picocom -b 921600 /dev/ttyUSB0
# 或
miniterm.py /dev/ttyUSB0 921600 -f direct
```

---

## 7. 内核与 rootfs 的工作方式

- 内核命令行由 `CONFIG_CMDLINE_FORCE=y` 强制指定为：
  `console=ttyS0,921600n8 console=ttyAMA0,115200 console=tty0 loglevel=7 root=LABEL=GEMINIROOT rootwait rw`
- initramfs 的 `/init` 会：
  1. 等待 MMC 探测；
  2. 加载 `gemini_simplefb.ko`（读取 LK 放在 `/chosen` 里的 framebuffer 地址）；
  3. 按卷标 `GEMINIROOT` 查找根分区；
  4. 找不到时再尝试挂载分区里的 `gemini-rootfs.img`（loop）；
  5. 都失败则进入救援 Shell，而不是直接 panic。
- rootfs 的 `/etc/fstab` 使用 `LABEL=GEMINIROOT`，所以根分区可以放在
  SD 卡或 eMMC 的任意分区。

---

## 8. 工程结构

```
plant-gemini-pda-linux/
├── config.env                  # 所有可调参数
├── Makefile
├── patches/
│   ├── dts/mt6797-gemini-pda.dts    # Gemini 设备树（主线绑定）
│   ├── kernel/                      # MT6797 infracfg reset 等补丁
│   └── config/gemini.fragment       # 内核配置片段
├── src/gemini-simplefb/             # LK framebuffer -> simplefb 模块
├── initramfs/init                   # 根文件系统发现 + 救援 Shell
├── rootfs/overlay/                  # 主线 7.3-rc7 路径的 Arch rootfs 配置
├── rootfs/overlay-linux-gemini/     # linux-gemini 7.2.9 路径的配置（WiFi/键盘）
├── nixos-adaptation/                # NixOS 侧已验证配置的参考副本
├── tools/                           # mkbootimg / unpackbootimg / mksdcard
├── scripts/                         # 构建、刷机、备份、检查脚本
├── docs/                            # 硬件、状态、刷机、串口、移植笔记
├── sources/                         # 内核源码（不提交）
└── out/                             # 构建产物（不提交）
```

---

## 9. 当前状态与后续工作

已实现（可编译/已做静态检查，硬件上仍需验证）：

- 10 核 CPU、GICv3、PSCI、UART0 串口；
- PMIC wrapper + MT6351（含 infracfg reset 补丁）；
- eMMC（MSDC0）与 microSD（MSDC1），fixed-regulator 方式绕开缺失的
  MT6351 regulator 驱动；
- I2C 0–7，BMI160/BMP280/HTS221 传感器；
- LK framebuffer → `simplefb`（实验性，可能得到 fbcon 文本控制台）；
- Arch Linux ARM rootfs、initramfs 救援、串口 getty、zram swap；
- SD 卡启动、recovery 分区试刷、备份与检查脚本；
- QEMU 端到端启动验证（`make test`）。

尚缺（需要驱动开发，欢迎继续）：

- 显示（Mediatek DRM/DSI、NT36672 面板、背光）；
- 键盘（AW9523 矩阵）、触摸（Solomon/Goodix）、按键；
- USB（MT6797 MUSB/SSUSB PHY、Type-C FUSB301）；
- Wi-Fi/BT（MT6631/consys）、基带（MT6176/CCCI）——主线缺失；
  `linux-gemini` 路径已提供 WiFi，蓝牙仍未启用；
- 音频（MT6351 codec + mt6797 machine driver）、GPU（Mali-T880）、
  充电/电量计、RTC、振动、LED。

详见 [docs/KERNEL-STATUS.md](docs/KERNEL-STATUS.md)、
[docs/PORTING.md](docs/PORTING.md) 和
[docs/REFERENCES.md](docs/REFERENCES.md)（含所有参考仓库的提交号）。

---

## 10. 许可与致谢

- 设备树与 MT6797 支持来自 Linux 内核社区、Gemian 项目和
  Jasper Mattsson（gemini-pda-buildroot）的工作。
- 本工程新增部分：GPL-2.0。
- “Gemini PDA” 是 Planet Computers 的商标，本工程与 Planet Computers
  无隶属关系。
