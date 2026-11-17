# 刷机总纲（Gemini PDA，SP Flash Tool）

这份文档把「怎么把一个镜像刷进 Gemini」写到命令级，包含 2026-11-01 踩出来的
几个**必须**做的坑。脚本入口是 `scripts/81-spft-flash.sh`，本机工具是
`~/Applications/spflash-planet-2018`（Planet 版 SPFT v5.1720，console 模式）。

---

## 0. 一句话流程

```bash
# 宿主机：先把 libusb 的 usbfs 缓冲调大（否则长传输必掉，见 §1）
echo 1000 | sudo tee /sys/module/usbcore/parameters/usbfs_memory_mb

# 起刷机脚本（它自己开 SPFT 并等 preloader 窗口）
DEVICE_PASSWORD=toor OUT_DIR=$PWD/out-kali \
  ./scripts/81-spft-flash.sh -p linux --reboot 10.15.20.83 out-kali/gemini-kali.img

# 看到 "no --reboot given" / 已经开始扫描时，长按电源 10 秒关机 → 再按开机
# 看到 "Download Succeeded." 后：断开+重连 USB，让设备退出刷机模式并启动
```

正常情况下一台 9 GiB 的 Kali 镜像约 4~5 分钟（36 MB/s），6 GiB 的 Arch 镜像约 3 分钟。

---

## 1. 必须：`usbfs_memory_mb=1000`

**这是 2026-11-01 三次「刷到一半失败」的真正原因。** libusb 默认只允许 16 MiB 的
usbfs 缓冲，SPFT 的 DA 协议在长传输里会超过它，于是随机在中途报：

```text
Download failed.
Exception: err_code[-1073414141], err_msg[ ERROR : STATUS_DOWNLOAD_EXCEPTION ... ]
```

同一根线、同一个口，调到 1000 之后：

| 尝试 | 大小 | 结果 |
| --- | --- | --- |
| 12 GiB（旧镜像） | 20% | ❌ STATUS_DOWNLOAD_EXCEPTION |
| 9 GiB | 89% | ❌ STATUS_DOWNLOAD_EXCEPTION |
| 9 GiB，`usbfs_memory_mb=1000` | 100% | ✅ `Download Succeeded` |

临时生效（重启失效）：

```bash
echo 1000 | sudo tee /sys/module/usbcore/parameters/usbfs_memory_mb
cat /sys/module/usbcore/parameters/usbfs_memory_mb    # 1000
```

永久生效（二选一）：

```bash
# a) 内核命令行：/etc/default/grub 里 GRUB_CMDLINE_LINUX 追加 usbcore.usbfs_memory_mb=1000
# b) 开机写一次（usbcore 是内建时 (a) 才可以省；这里用 systemd）：
sudo tee /etc/systemd/system/usbfs-memory.service >/dev/null <<'EOF'
[Unit]
Description=Raise the usbfs memory limit for SP Flash Tool
After=sysinit.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'echo 1000 > /sys/module/usbcore/parameters/usbfs_memory_mb'

[Install]
WantedBy=multi-user.target
EOF
sudo systemctl enable --now usbfs-memory.service
```

`scripts/81-spft-flash.sh` 会检查这个值，低于 32 就打印警告（不会自己 sudo 改）。

---

## 2. 前置条件

| 项目 | 说明 |
| --- | --- |
| 设备连接 | USB 数据线（同时供电），设备会被识别成串口 gadget + 10.15.1x/20.x 网卡 |
| 宿主机地址 | B 机 `10.15.20.1/24`、A 机 `10.15.19.1/24`（NetworkManager 静态档案，`tools/nm-gadget-addresses.sh` 写） |
| 设备地址 | B 机 `10.15.20.83`、A 机 `10.15.19.82`（initramfs 按序列号分配） |
| 设备密码 | Kali 镜像 `toor`，Arch 镜像 `gemini`（`DEVICE_PASSWORD=`） |
| SPFT | `~/Applications/spflash-planet-2018`（`flash_tool.sh -i <config.xml>`，console 模式） |
| 镜像 | Kali: `out-kali/gemini-kali.img`；Arch: `out-gemini/gemini-rootfs-<flavour>.img` |

镜像都可以在 `images/` 里找到归档版（`scripts/67-archive-images.sh`，带
`SHA256SUMS`）：

```bash
./scripts/67-archive-images.sh              # 硬链接归档当前 out-*/ 下的镜像
STAMP=20261101 ./scripts/67-archive-images.sh   # 指定标签
./scripts/67-archive-images.sh --verify     # 校验归档
```

---

## 3. 脚本用法

```text
scripts/81-spft-flash.sh [选项] <镜像>

  -p, --partition NAME   只刷某个分区（我们用 "linux"，即整块 rootfs 分区 p29）
  -w, --write PART=IMG   一次会话写这个分区；可重复（见下面的"成对刷"）
      --reboot HOST      起 SPFT 后 ssh 重启该设备，让它的 preloader 窗口出现
  -n, --all              对 $DEVICES 里配置的设备依次刷（默认 A+B）
      --attempts N       显式重试次数（默认 1，见 §5 为什么）
  -h, --help             用法

环境变量：
  DEVICE_PASSWORD   设备 root 密码（--reboot 用）
  OUT_DIR           镜像/散列文件所在目录（out-kali 或 out-gemini）
  WAIT_SECONDS      等 preloader 的秒数（默认 130）
```

常用命令：

```bash
# Kali（root 密码 toor）
DEVICE_PASSWORD=toor OUT_DIR=$PWD/out-kali \
  ./scripts/81-spft-flash.sh -p linux --reboot 10.15.20.83 out-kali/gemini-kali.img

# Arch KDE（root 密码 gemini）
OUT_DIR=$PWD/out-gemini \
  ./scripts/81-spft-flash.sh -p linux --reboot 10.15.20.83 out-gemini/gemini-rootfs-kde.img

# 内核 + rootfs 成对刷（换了内核版本时**必须**这样）：一次 preloader 会话写两个分区
DEVICE_PASSWORD=gemini ./scripts/81-spft-flash.sh \
  --write boot=out-gemini/gemini-boot.img \
  --write linux=out-gemini/gemini-rootfs-kde.img \
  --reboot 10.15.20.83

# 设备已经不能 ssh（卡在 initramfs / 刷机模式）时：不要 --reboot，
# 脚本会提示"reboot the device now"，此时手工长按电源 10 秒再开机
DEVICE_PASSWORD=toor OUT_DIR=$PWD/out-kali \
  ./scripts/81-spft-flash.sh -p linux out-kali/gemini-kali.img
```

⚠️ **内核和 rootfs 不能分两次刷**：模块装在 `/usr/lib/modules/<uname -r>` 里，先刷其中一个
必然出现"新内核配旧模块"或"旧内核找不到模块"，那一次开机会没有 Wi-Fi/显示驱动，
也就没法再 ssh 触发第二次刷机。`--write` 把两个分区放进同一个 scatter、同一个 DA 会话。

脚本做四件事：

1. 生成只勾选目标分区的 scatter（`out-*/spft-flash/<时间戳>/linux-only-scatter.txt`）
   和 console 模式的 `flash.xml`（`file_name` 必须是**相对路径**，绝对路径会被
   工具判成 `Enable(0)`，日志里是 `rom list:Index(23), Enable(0),Path:`）；
2. 起 SPFT，等日志出现 `Search usb`（此时它才开始扫端口，120 s 窗口）；
3. `--reboot` 的话 ssh 重启设备，让它在开机那 2 秒里以 `0e8d:2000` 枚举；
4. 轮询日志，等到 `Download Succeeded` 或超时/报错。

---

## 4. 为什么必须「先起 SPFT 再重启设备」

preloader **每次开机只枚举约 2 秒**（`0e8d:2000`），SPFT 的 console 模式会等
120 s。顺序反过来（先重启设备再起工具）基本必然错过窗口。

设备已经开机在跑 Linux 时，直接 `--reboot` 最省事；设备起不来（root 分区坏了）时，
它会停在 initramfs 的救援环境，这时可以：

```bash
# initramfs 里有一个 nc 救援 shell（<设备IP>:2323）
printf 'id; uname -r\n' | socat - TCP:10.15.20.83:2323

# 从救援 shell 里强制重启（busybox 的 reboot 对 /init 无效，用 sysrq）
printf 'echo 1 > /proc/sys/kernel/sysrq; echo b > /proc/sysrq-trigger\n' \
  | socat - TCP:10.15.20.83:2323
```

实测 `busybox reboot` 不生效（PID 1 是我们的 `/init` 脚本），**sysrq-b 才可以**。

---

## 5. 失败后怎么救（重要，别乱试）

刷写中途失败会让设备停在**下载代理(DA)已加载**的状态（USB `0e8d:2001`，
对应 `usb_setting.xml` 里的 `DA_HIGHSPEED_VCOM`）。SPFT 的 *Search usb* 只会从
BROM/Preloader（`0003`/`2000`）开新会话，**2001 永远等不到握手**。

因此：

| 做法 | 结果 |
| --- | --- |
| 直接重跑 `81-spft-flash.sh` | 白等 120 s ❌ |
| `pkill flash_tool` 再起一个 | 把设备留在 DA 模式，更难救 ❌ |
| `authorized 0 → 1`（软件拔插） | 只重新授权/枚举，DA 状态不变 ❌ |
| `unbind`/`bind` USB 驱动 | 同上 ❌ |
| `USBDEVFS_RESET` ioctl | 把 `2000` 变成 `2001`（DA 模式），不是重启 ❌ |
| **长按电源 10 秒 → 开机** | ✅ 唯一可靠的办法（板子有电池，主机口没有 VBUS 开关） |

所以脚本默认**只刷一次**，失败时直接告诉你冷启动；要重试用 `--attempts N`，
且每次重试前必须先冷启动。

---

## 6. 刷完之后启动设备

`Download Succeeded.` 之后设备仍停在刷机模式，不会自己启动。两种做法：

```bash
# a) 软件「拔插」（不用人跑到机器旁）：
for d in /sys/bus/usb/devices/*; do [ -f "$d/idVendor" ] && \
  printf '%s %s:%s\n' "$d" "$(cat $d/idVendor)" "$(cat $d/idProduct)"; done
sudo -S -p '' sh -c 'echo 0 > /sys/bus/usb/devices/1-1/authorized; sleep 4; \
  echo 1 > /sys/bus/usb/devices/1-1/authorized'
# b) 物理拔插一次 USB 线（效果相同）
```

之后设备正常启动；Kali 镜像会：

- p29 首次开机自动扩到 57 G（`gemini-firstboot-resize`）；
- tty1 自动登录 `kali`（密码 `kali`）并进 XFCE 4.20 Wayland（2160×1080 横屏）；
- `gemini-kali-desktop.done` 已存在（桌面包构建时装好），不需要联网；
- SSH `root`/`toor` 一直可用（`usb0` 走 10.15.20.83，Wi-Fi 另有地址）。

---

## 7. 常见现象对照

| 现象 | 含义 / 处理 |
| --- | --- |
| `Search usb, timeout set as 120000 ms` 后 `S_TIMEOUT` | 没等到 preloader：确认设备在重启（§4），或它在 DA 模式（§5） |
| `STATUS_DOWNLOAD_EXCEPTION (-1073414141)` | 长传输掉了：先确认 `usbfs_memory_mb=1000`（§1），再重刷 |
| `rom list:Index(x), Enable(0),Path:` | scatter 里用了绝对路径（脚本已处理） |
| 设备完全没反应、`lsusb` 也没有 `0e8d` | 换线/换口，或电池没电 |
| 刷完设备起不来、ping 通但 22 端口拒绝 | root 分区不完整：重新刷（这次带 §1 的修复） |
| `mmc0: error -110 ... cmd8`，没有 `/dev/mmcblk0*` | eMMC 枚举失败，普通 reboot 无效，**必须冷启动**（长按 10 s / 拔电池） |

---

## 7.5 两个会让刷机"莫名超时"的坑（2026-11-04 踩到）

**① `~/.ssh/known_hosts` 里有旧指纹 → 设备不会重启 → SPFT 空等 120 s。**
每次刷全新的 rootfs，设备会生成新的 sshd host key；`--reboot <ip>` 用的
`ssh -o StrictHostKeyChecking=no` 对**已存在但不一样**的指纹依然会拒绝密码认证
（客户端提示 `Offending ED25519 key`，并把 password/keyboard-interactive 全关掉），
于是重启命令失败、SPFT 扫不到 preloader，日志只有
`SearchUSBPortPool failed / Connect BROM failed: S_TIMEOUT`。
`scripts/81-spft-flash.sh` 现在给这条 ssh 加了 `-o UserKnownHostsFile=/dev/null`；
手工操作时先 `ssh-keygen -R <ip>`。

**② 把「旧 rootfs 的 /etc」整个恢复到「新 rootfs」上，会连登录 shell 一起改掉。**
本次为了保住 Wi-Fi 配置，把 `/etc` + `/home/gemini` 打包恢复，结果 `/etc/passwd`
里 gemini 的 shell 是 `/usr/bin/zsh`（设备上那版镜像带 `GEMINI_SHELL_EXTRAS=1`），
而回滚用的 `gemini-rootfs-kde.img` 里**没有 zsh**、shell 是 `/bin/bash` →
`/bin/login -f` 每次立刻退出，`getty@tty1` 反复重启（`restart counter is at 63`），
桌面永远起不来。判据与修法：

```sh
getent passwd gemini          # 看登录 shell
su - gemini -c true           # "failed to execute /usr/bin/zsh" 就是这个问题
usermod -s /bin/bash gemini && systemctl restart getty@tty1
```

只恢复真正需要的文件（`/etc/NetworkManager/system-connections/`、
`/etc/gemini-config/state.conf`、`/home/gemini/.config`）比整个 `/etc` 安全得多。

## 8. 相关脚本一览

| 脚本 | 作用 |
| --- | --- |
| `scripts/81-spft-flash.sh` | 本文件的主角：生成 scatter、起 SPFT、等结果 |
| `scripts/67-archive-images.sh` | 归档 `out-*/` 里的镜像到 `images/` + SHA256SUMS |
| `scripts/85-backup.sh` | 备份 p22 等关键分区 |
| `scripts/78-make-spflash.sh` / `scripts/79-make-arch-x25-spflash.sh` | 生成完整的 SPFT ZIP 包 |
| `scripts/64-build-kali-image.sh` | 构建 Kali 镜像（含构建时装桌面包） |
| `scripts/65-kali-packages.sh` | 用 arm64 容器在 rootfs 里装 `labwc/alsa-utils/...` |
| `scripts/60-rootfs.sh` | 构建 Arch rootfs（`DESKTOP=kde\|niri\|hyprland\|xfce`） |
