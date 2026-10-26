# Gemini PDA WiFi / 键盘适配总结（NixOS → Arch Linux）

生成日期：2026-10-25

本文记录 Planet Computers Gemini PDA（MT6797 / Helio X27）上
**MT6797 WiFi + Gemini 键盘** 的适配过程、踩坑和可复用的构建方法。
NixOS 侧已经过真机启动验证：系统启动后可以看到 `wlan0`，NetworkManager
可以管理无线网卡。Arch Linux 侧复用了同一套内核、固件、服务顺序和键映射，
生成了 x25/x27 LinuxOnly 布局的 SP Flash ZIP。

---

## 1. 结论

### NixOS

- 内核：`linux-gemini 7.2.9`，release `7.2.9-gemini-da921x-lkro`
- WiFi 驱动：`mt6797-wifi` / `mt6797-btif-pio-platform` / `mt6797-consys`
- 固件：`WMT_SOC.cfg`、`WIFI_RAM_CODE_6797`、`ROMv3_patch_1_0_hdr.bin`、
  `ROMv3_patch_1_1_hdr.bin`
- 用户态：NetworkManager + wpa_supplicant（+ ModemManager）
- 键盘：`gemini-gb.map` / `gemini-us.map`（console），XKB `gemini` 布局
- 真机结果：启动后出现 `wlan0`，`nmcli device status` 可见

### Arch Linux ARM

- 内核：同一棵 `linux-gemini 7.2.9`，使用 `gemini_defconfig`
- 启动参数：`root=LABEL=GEMINIROOT rootwait rw`，由
  `CONFIG_CMDLINE_FORCE=y` 强制生效
- rootfs：Arch Linux ARM aarch64 + NetworkManager + wpa_supplicant
  + `gemini-wifi.service` + 固件 + 键映射
- SSH：`sshd.service` 已启用，允许 root 密码登录（默认密码 `gemini`）
- 镜像：`gemini-archlinux-x25-wifi-spflash.zip`（x25/x27 LinuxOnly 布局）

---

## 2. 硬件与软件栈

| 项目 | 内容 |
| --- | --- |
| SoC | MediaTek MT6797 / Helio X27 |
| WiFi/BT | MT6631 / consys |
| WiFi 内核驱动 | `mt6797-wifi`（AHB HIF）、`mt6797-btif-pio-platform` |
| 内核树 | `linux-gemini` 7.2.9（包含 Gemini DTS、DRM、USB gadget、WiFi） |
| 内核配置 | `arch/arm64/configs/gemini_defconfig` |
| 固件目录 | `/usr/lib/firmware`（Arch）/ 独立 firmware bundle（NixOS） |
| 网络管理 | NetworkManager（WiFi）+ wpa_supplicant |
| 键盘 | ckbcomp 生成的 console keymap + XKB `gemini` symbols |

### 固件文件与校验和

```text
f4a59b622a4e0c1470e475ce33f3edae43b27f1fbdeba54dc7cf07503d132880  WMT_SOC.cfg
5732c0730380e937b48ad169f2805b65e8d4a178265566c5083cb2cc2d249f1e  ROMv3_patch_1_1_hdr.bin
450c2b0949cf879217ac9aef81b18b860982f0e69340784b448b54365d8cf630  ROMv3_patch_1_0_hdr.bin
a69383d74d829430487c39eef6b5e281b25f901595c903a632a10aa8631426dd  WIFI_RAM_CODE_6797
```

来源：`nixos-gemini-build/blobs/`。

---

## 3. NixOS 侧修改

### 3.1 模块组合

`nix/gemini.nix` 的最小 bring-up 配置只保留：

```nix
../nixos/mainline-configuration.nix
../nixos/storage.nix
../nixos/power-policy.nix
../nixos/boot.nix
../nixos/wifi.nix
../nixos/console-keyboard.nix
```

移除了 `cellular.nix`、`gpu.nix`、`gnome.nix`、`bluetooth.nix`、
`audio.nix`、`media.nix` 等模块，避免把完整桌面/蜂窝依赖带进 bring-up 镜像。

### 3.2 WiFi：`nixos/wifi.nix`

核心逻辑：

1. 把 `geminiConnectivityFirmware` 和 `wireless-regdb` 合并成
   `gemini-wifi-firmware`。
2. `gemini-wifi.service` 在 `systemd-udevd` 之后、NetworkManager 之前运行：
   - 检查 `WMT_SOC.cfg` / `WIFI_RAM_CODE_6797`；
   - 把固件目录写入
     `/sys/module/firmware_class/parameters/path`；
   - `modprobe mt6797-btif-pio-platform`；
   - `modprobe mt6797-wifi`；
   - 轮询 `/sys/bus/platform/devices/180f0000.wifi/net/*`，出现网卡后
     `ip link set up` 并记录到 `/run/gemini-wifi/interface`。
3. 黑名单：

```nix
boot.blacklistedKernelModules = [
  "mt6797-consys"
  "mt6797-btif-pio-platform"
  "mt6797-wifi"
];
```

这样 udev 不会在固件路径设置好之前自动加载模块；显式 `modprobe` 仍然有效。

4. NetworkManager 配置：

```nix
networking.networkmanager = {
  enable = true;
  dhcp = "internal";
  unmanaged = [ "interface-name:usb0" ];
  wifi.scanRandMacAddress = false;
  settings.keyfile.path = "/persist/NetworkManager/system-connections";
};
networking.modemmanager.enable = true;
networking.dhcpcd.enable = false;
```

5. `NetworkManager.service` 只 `Wants` 而不 `Requires` `gemini-wifi.service`：
   WiFi 失败不能阻止 USB gadget / SSH 这条救急通道。

### 3.3 键盘：`nixos/console-keyboard.nix` + `nix/console-keymaps.nix`

`nix/console-keymaps.nix` 用 `ckbcomp` 从 Gemini XKB symbols 生成：

```text
gemini-gb.map
gemini-us.map
```

`nixos/console-keyboard.nix`：

- `console.packages = [ keymaps ]`
- `console.keyMap = ".../gemini-gb.map"`
- 安装 `gemini-keymap gb|us` 运行时切换脚本
- `services.xserver.xkb = { layout = "gemini"; variant = "gb"; model = "pc105"; ... }`
- `XKB_CONFIG_ROOT` 指向 Gemini XKB 数据

### 3.4 内核与固件

- `nix/kernel.nix` 使用 `linux-gemini` 源码和 `gemini_defconfig`。
- `nix/connectivity-firmware.nix` 把 4 个 blobs 安装到
  `$out/lib/firmware`，并校验长度和 sha256。
- 内核配置关键项：

```text
CONFIG_CFG80211=m
CONFIG_MAC80211=m
CONFIG_RFKILL=y
CONFIG_MT6797_WIFI_AHB_HIF=m
CONFIG_MTK_MT6797_WIFI=m
CONFIG_MTK_MT6797_WIFI_RADIO=y
```

### 3.5 构建过程中修掉的环境问题

#### (1) `bpftools` → all-target binutils

NetworkManager 的 `nativeBuildInputs` 无条件包含 `bpftools`，
交叉编译时会拉入 `binutils --enable-targets=all`，会为十几种架构
编译 binutils，耗时数小时。

处理：

- 在 overlay 中从 NetworkManager 的 `nativeBuildInputs` 去掉 `bpftools`；
- 强制 `-Dclat=false`（本镜像不需要 CLAT/eBPF）；
- systemd 设置 `withLibBPF = false`。

注意：native NetworkManager 和 cross NetworkManager 都要处理；
native 构建的 `buildPlatform == hostPlatform`，默认会把 `clat` 打开。

#### (2) polkit setuid

容器内 `sandbox = false`，Nix 以 root 构建，但构建进程缺少
`CAP_FSETID`，polkit 的 `meson_post_install.py` 执行
`chmod 4755 pkexec` 失败。

处理：patch 掉包内 setuid 设置。NixOS 实际使用
`/run/wrappers/bin` 的 setuid wrapper，因此包内 `pkexec` 不需要 setuid。

#### (3) `/homeless-shelter`

GObject introspection 的 `g-ir-scanner` 会把缓存写到
`$HOME/.cache/g-ir-scanner`，而 Nix 构建的 `HOME=/homeless-shelter`。
目录被创建后，下一次构建的纯净性检查报：

```text
error: home directory "/homeless-shelter" exists
```

处理：

- 不能在构建中途删除（会破坏 `g-ir-scanner` 的缓存目录）；
- 在两次构建之间删除，并使用自动重试循环：
  `rm -rf /homeless-shelter` → 重新 `nix build`；
- 或给相关包设置 `XDG_CACHE_HOME=$TMPDIR/gi-cache`。

---

## 4. NixOS 验证方法

```bash
systemctl status gemini-wifi.service
journalctl -u gemini-wifi.service -b
dmesg | grep -iE 'mt6797|wifi|wmt|consys'
nmcli device status
ip link show
nmcli device wifi list
```

键盘：

```bash
cat /etc/vconsole.conf
gemini-keymap us
gemini-keymap gb
```

真机结果：启动后可以看到 `wlan0`，NetworkManager 可以扫描/连接 WiFi。

---

## 5. Arch Linux 侧复用

### 5.1 内核

Arch 工程没有使用 mainline 7.3-rc7，而是直接使用
`linux-gemini 7.2.9`：

```text
sources/linux-gemini/                  # 从 NixOS 的 linux-gemini 源码复制
patches/config/gemini-arch-linux-gemini.fragment
scripts/20-prepare-kernel-gemini.sh
```

`gemini-arch-linux-gemini.fragment` 只覆盖 Arch 需要改的部分：

```text
CONFIG_CMDLINE="console=tty0 console=ttyS0,921600n8 earlycon maxcpus=8 \
  nokaslr loglevel=7 log_buf_len=1M clk_ignore_unused fbcon=rotate:3 \
  regulator_ignore_unused ... GEMINI_A72_CI9_M39 \
  root=LABEL=GEMINIROOT rootwait rw"
# CONFIG_CMDLINE_EXTEND is not set
CONFIG_CMDLINE_FORCE=y
CONFIG_DEBUG_INFO_NONE=y
CONFIG_KERNEL_GZIP=y
CONFIG_CFG80211=m
CONFIG_MAC80211=m
CONFIG_MTK_MT6797_WIFI=m
CONFIG_MTK_MT6797_WIFI_RADIO=y
CONFIG_MT6797_WIFI_AHB_HIF=m
```

构建：

```bash
make prepare-gemini
make kernel-gemini JOBS=8
```

生成：

```text
out-gemini/kernel/arch/arm64/boot/Image.gz
out-gemini/kernel/arch/arm64/boot/dts/mediatek/mt6797-gemini-pda.dtb
out-gemini/modules/lib/modules/7.2.9-gemini-da921x-lkro/
```

### 5.2 initramfs / boot image

```bash
LINUX_DIR=sources/linux-gemini \
KERNEL_OUT=out-gemini/kernel \
OUT_DIR=out-gemini \
INITRAMFS_DIR=out-gemini/initramfs \
CACHE_DIR=out/cache \
bash scripts/40-initramfs.sh

LINUX_DIR=sources/linux-gemini \
KERNEL_OUT=out-gemini/kernel \
OUT_DIR=out-gemini \
INITRAMFS_DIR=out-gemini/initramfs \
CACHE_DIR=out/cache \
bash scripts/50-bootimg.sh
```

生成 `out-gemini/gemini-boot.img`（约 9 MiB）。

内核 `CONFIG_CMDLINE_FORCE=y` 会覆盖 boot image header 里的
`bootopt=...`，实际使用 NixOS 已验证的硬件参数
（`clk_ignore_unused`、`regulator_ignore_unused`、`fbcon=rotate:3`、
`GEMINI_A72_CI9_M39` 等）加上 `root=LABEL=GEMINIROOT`。

同时把 NixOS stage1 的显示激活移植到 Arch initramfs：在
`switch_root` 前写入

```text
/sys/devices/platform/14000000.syscon/activate_drm
```

这样 MIPI/DSI host 的 one-way gate 在 DRM host 注册前打开，复现 NixOS
真机可显示的行为。

### 5.3 Arch rootfs overlay

新增 `rootfs/overlay-linux-gemini/`，与原 overlay 并存：

```text
etc/vconsole.conf                         KEYMAP=gemini-gb
etc/modprobe.d/gemini-wifi-blacklist.conf
etc/systemd/system/gemini-wifi.service
etc/systemd/system/NetworkManager.service.d/10-gemini-wifi.conf
etc/NetworkManager/conf.d/99-gemini.conf   usb0 unmanaged
etc/ssh/sshd_config.d/10-gemini-password-login.conf
usr/local/bin/gemini-wifi-start
usr/local/bin/gemini-keymap
usr/lib/firmware/{WMT_SOC.cfg,WIFI_RAM_CODE_6797,ROMv3_patch_*.bin}
usr/share/kbd/keymaps/gemini/{gemini-gb,gemini-us}.map
```

`60-rootfs-inner.sh` 的增量：

- pacman 增加 `wpa_supplicant iw iproute2 wireless-regdb dialog`；
- 拷贝内核模块后执行 `depmod -a "$KVER"`；
- 启用 `sshd.service` 和 `gemini-wifi.service`；
- 保留 overlay 里的 `KEYMAP=gemini-gb`；
- SSH 允许 root 密码登录（见下）。

### 5.4 SSH / root 密码

rootfs 中已经：

- 启用 `sshd.service`
- `PermitRootLogin yes`
- `PasswordAuthentication yes`
- `KbdInteractiveAuthentication yes`
- root 密码：`gemini`
- 普通用户 `gemini` 密码：`gemini`

首次登录后请立即修改：

```bash
passwd
passwd gemini
```

### 5.5 x25/x27 SP Flash 打包

```bash
env LINUX_DIR=sources/linux-gemini \
    KERNEL_OUT=out-gemini/kernel \
    OUT_DIR=out-gemini \
    INITRAMFS_DIR=out-gemini/initramfs \
    ROOTFS_DIR=out-gemini/rootfs \
    CACHE_DIR=out-gemini/cache \
    OVERLAY_DIR=rootfs/overlay-linux-gemini \
    bash scripts/79-make-arch-x25-spflash.sh
```

生成：

```text
out-gemini/gemini-archlinux-x25-wifi-spflash.zip
out-gemini/archlinux-x25-spflash-package/
├── gemini-archlinux-p22.img          # boot
├── gemini-archlinux-p29-rootfs.img   # 3 GiB, label GEMINIROOT
├── gemini-archlinux-p32-hostkey.img  # 16 MiB, label linux, 参考镜像
├── MT6797_Android_scatter_x25_x27_LinuxOnly_ARCH.txt
├── MT6797_Android_scatter_x25_x27_LinuxOnly_ARCH_BOOT-ONLY.txt
├── README-FLASH-CN.txt
├── CHECK-LAYOUT.txt
└── SHA256SUMS.txt
```

scatter 与 NixOS 包结构一致，启用三个分区：

```text
boot      (p22) -> gemini-archlinux-p22.img
linux     (p29) -> gemini-archlinux-p29-rootfs.img
userdata  (p32) -> gemini-archlinux-p32-hostkey.img
```

p32 只是 NixOS 风格的 host-key 参考镜像，Arch rootfs 当前不依赖它；
不想覆盖 p32 时把 userdata 的 `is_download` 改成 `false`。

---

## 6. 关键经验 / 坑

1. **NixOS 与 Arch 的 rootfs 角色不同**
   - NixOS x25 包：p29 是 Nix store（`gemini-data`），p32 是 host key；
   - Arch 包：p29 是普通 Arch rootfs（`GEMINIROOT`），p32 是可选 host-key
     参考镜像。
   两者的 scatter 不能混用。

2. **内核 cmdline 必须强制**
   - `gemini_defconfig` 自带 NixOS 专用 cmdline（`rdinit=/init`、
     `g_ether`、baseline lease 等）；
   - Arch 必须设置 `CONFIG_CMDLINE_FORCE=y` 和
     `root=LABEL=GEMINIROOT`，同时保留 NixOS 的
     `clk_ignore_unused`、`regulator_ignore_unused`、`fbcon=rotate:3`、
     `GEMINI_A72_CI9_M39` 等硬件参数；否则可能找不到 root 或显示异常。
   - 显示还需要在 initramfs 写入
     `/sys/devices/platform/14000000.syscon/activate_drm`（NixOS stage1
     的同一逻辑）。

3. **固件加载顺序**
   - 必须先把固件目录写入
     `/sys/module/firmware_class/parameters/path`；
   - 再 `modprobe mt6797-btif-pio-platform`、`modprobe mt6797-wifi`；
   - 用 modprobe blacklist 阻止 udev 提前加载。

4. **NetworkManager 的 `bpftools` 是交叉编译大坑**
   - 去掉 `bpftools` 并强制 `clat=false`；
   - native 和 cross 两份 NetworkManager 都要处理。

5. **Bluetooth HCI 卡住启动**
   - `hci_mt6797` 驱动打印
     `waiting for a configured address` 后可能卡住；
   - Arch 只启用 WiFi，因此在 cmdline 加
     `module_blacklist=hci_mt6797,btmtk`，禁用 Bluetooth HCI；
   - 该 blacklist 不影响 `mt6797-wifi` / `mt6797-btif-pio-platform`。

6. **MT6797 watchdog 导致的自动重启**
   - 内核 `CONFIG_WATCHDOG_NOWAYOUT=y`，bootloader 可能已经启动 watchdog；
   - 用户态 90 秒内没有打开 `/dev/watchdog` 就会复位；
   - NixOS stage1 打开 watchdog 并喂狗；Arch initramfs 已移植：
     在 display gate 之前打开 `/dev/watchdog`，每 2 秒喂一次；
   - 典型现象：Bluetooth `hci_mt6797` 打印
     `waiting for a configured address` 后系统重启（其实不是蓝牙崩溃，
     而是 watchdog 到点复位）。
   - 如果只需要修复这个问题，不必重刷 rootfs：用
     `MT6797_Android_scatter_x25_x27_LinuxOnly_ARCH_BOOT-ONLY.txt`
     只写 p22（新的 `gemini-archlinux-p22.img`）即可。

7. **polkit setuid**
   - root 构建但缺少 `CAP_FSETID` 时 `chmod 4755` 会 EPERM；
   - NixOS 用 `/run/wrappers`，包内不需要 setuid。

8. **无串口时用 USB gadget + netconsole / nc 取日志**
   - g_ether 是内核 built-in，cmdline 里带 `g_ether.*` 参数；
   - Arch initramfs 设置 usb0 `10.15.19.82/24`；
   - netconsole：`usb0 10.15.19.82:6666 -> 10.15.19.1:6666`，
     cmdline 使用 `loglevel=8 ignore_loglevel`，所有内核消息都会发送；
     宿主机设 `10.15.19.1/24`，用 `nc -u -l -p 6666` 或 `socat` 接收；
   - 同时启动 `nc -lk -s 10.15.19.82 -p 2323 -e /bin/sh`；这个 shell 在
     `switch_root` 后仍然存在，rootfs/systemd 卡住时也能连进去；
   - 宿主机执行 `nc 10.15.19.82 2323` 进入 shell，看 `dmesg`、
     `journalctl -b`、`ps`、`systemctl status`。

9. **`/homeless-shelter` 不能中途删**
   - g-ir-scanner 正在使用时会失败；
   - 在构建之间删除并重试。

10. **Arch rootfs 的 p29 可以扩展**
   - 镜像只有 3 GiB，p29 分区约 57.5 GiB；
   - 启动后 `resize2fs /dev/mmcblk0p29`。

---

## 7. 产物与校验和

### NixOS WiFi/键盘包

```text
/home/hzy/plantnixos/gemini-nixos-x25-x27-wifi-spflash.zip
sha256 = b79673c848c038e1e23dedca277dd6d6086764d045376d1f00d925e11ea3e1aa
```

### Arch Linux ARM WiFi/键盘包

```text
/home/hzy/plant-gemini-pda-linux/out/gemini-archlinux-x25-wifi-spflash.zip
sha256 = 9983e92468ef98216c192bab80a3321fe5a7769b47ca8c68385c124c92634310

gemini-archlinux-p22.img
sha256 = 95b09efcc80ccad8daeabf5a2b2feab34674607a6c96c55c79c92ec2d40ea12f
```

### Arch 内核

```text
7.2.9-gemini-da921x-lkro
```

### 相关文件

```text
docs/NIXOS-WIFI-KEYBOARD-ADAPTATION-CN.md
docs/ARCHLINUX-X25-X27-WIFI-SPFLASH-CN.txt
docs/ARCHLINUX-X25-X27-WIFI-CHECK-LAYOUT.txt
```

---

## 8. 后续建议

1. 首次登录后修改 root / gemini 密码。
2. 扩展 p29：`resize2fs /dev/mmcblk0p29`。
3. 如果需要桌面：再安装 GNOME/Wayland，并把
   `nix/keyboard/gemini-symbols` 安装到 `/usr/share/X11/xkb/symbols/gemini`，
   设置 XKB layout `gemini`、variant `gb`。
4. 蓝牙/蜂窝/音频尚未在 Arch rootfs 中启用；需要时再按 NixOS 的
   `bluetooth.nix`、`cellular.nix`、`audio.nix` 逐项移植。
5. WiFi 连接信息默认由 NetworkManager 保存；如果 rootfs 是只读或需要
   持久化，请把 `/etc/NetworkManager/system-connections` 放到可写分区。
