# Kali NetHunter 跑在 Gemini PDA 上

本项目的内核/initramfs/boot.img 直接复用，只把用户态换成 Kali。跟四种 Arch
桌面镜像并行，互不影响：

```bash
make kali-image          # 下载/复用 rootfs，套上 Gemini 适配，产出 out-kali/gemini-kali.img
KALI_IMG_SIZE=12G make kali-image   # 显式指定镜像大小（默认按 rootfs 体积 + 1.5 GiB 算）
```

脚本：`scripts/64-build-kali-image.sh`（必须 root 运行，`make` 目标已经处理）。

## 后续构建基座（2026-11-01 决定：改用方案 A）

现在用的 **NetHunter full rootfs（方案 C）** 是给 Android chroot 的，属主 uid 1000、
setuid 被剥、文件被裁，需要 `scripts/68-fix-kali-rootfs.sh` 兜底。
**后续构建默认改成方案 A：官方 Kali rolling 的容器 rootfs。**

| 方案 | 来源 | 说明 |
| --- | --- | --- |
| **A（默认，选定）** | `docker export kalilinux/kali-rolling`（arm64，79 包 / 147 MB） | 官方 rolling，属主/setuid/包数据库天然正确，永远最新；桌面自己 apt 装（~703 个包 / 1.2–1.5 GB） |
| B | kali.org 的 Kali ARM **板级**镜像（`kali-linux-<ver>-<board>-arm64.img.xz`） | 开箱完整桌面，但 Kali 没有通用 arm64 镜像，只能挑近似板子并丢掉其 boot/board 配置 |
| C（历史） | NetHunter full rootfs | 桌面预装，但需 `68` 修复 |

方案 A 的做法：

```bash
# 1. 取官方 rootfs（arm64）
docker pull --platform linux/arm64 kalilinux/kali-rolling
cid=$(docker create --platform linux/arm64 kalilinux/kali-rolling /bin/true)
sudo docker export "$cid" | sudo tar -xpf - -C out-kali/rootfs --numeric-owner
docker rm "$cid"

# 2. 装桌面与运行时（在同一个 arm64 容器里 chroot 装，即 scripts/65 的机制）
#    kali-desktop-xfce network-manager sudo openssh-server dbus polkitd #    labwc wlr-randr grim xwayland xinput alsa-utils network-manager-applet #    xfce4-power-manager xfce4-pulseaudio-plugin blueman upower libdbus-glib-1-2

# 3. 建桌面用户（容器 rootfs 里没有 kali）
useradd -m -s /usr/bin/zsh kali   # 密码 kali，加入 sudo/audio/video/input/netdev
```

之后流程不变：graft 内核/模块/固件/UCM/gemini 助手 → `68`（正常应该什么都不用修，
留作兜底）→ `65` → `66` TouchpadEmulator → 桌面模板/autologin → 出镜像。

代价：构建时多下载 ~1.2–1.5 GB（宿主机网络，很快），qemu 下装 703 个包约 10–15 分钟。
好处：彻底不需要 rootfs 修补，镜像就是"官方 Kali rolling + 我们的内核/工具"。

## 用什么 rootfs

上游给了两个包，选的是**第一个**：

| 包 | 大小 | 结论 |
| --- | --- | --- |
| `kali-nethunter-rootfs-full-arm64.tar.xz` | 1.76 GB（解开 8.4 GB） | ✅ 就是 rootfs，直接能当根文件系统用 |
| `kali-nethunter-2026.2-generic-arm64-full.zip` | 1.96 GB | ❌ 是给 TWRP 刷的 NetHunter 安装包（含 `bootkali` 之类的 Android 侧配套），不是可启动 rootfs |

注意：tar 包里有**一层顶层目录** `kali-arm64/`，脚本用 `--strip-components=1`
剥掉；不剥的话解出来的 `/etc/os-release` 都找不到（我第一版就踩了这个）。

## 适配了哪些东西

Kali 的 rootfs 是给「Android 里 chroot」设计的，独立启动缺这些，脚本会补上：

| 项目 | 做法 |
| --- | --- |
| 根分区 | `/etc/fstab` 写 `LABEL=GEMINIROOT / ext4 rw,noatime`（内核 cmdline 就是按这个 LABEL 找根） |
| 内核模块 | 把 Arch 构建出来的 `/usr/lib/modules/7.2.9-gemini-…`（**含已生成的 modules.dep**）整棵拷进去，不需要在 arm64 上再跑 depmod |
| 固件 | MT6797 的 `WIFI_RAM_CODE_6797`、`WMT_SOC.cfg`、`ROMv3_patch_*` → `/lib/firmware`（Debian 路径） |
| 音频 | ALSA UCM `MediaTek/Gemini/{Gemini,HiFi}.conf` + `conf.d/mt6797-mt6351.conf` → `/usr/share/alsa/ucm2`；wireplumber 的「喇叭不复位/不静音」调参 → `/etc/wireplumber/wireplumber.conf.d` |
| 控制台 | `/etc/vconsole.conf`（`KEYMAP=gemini-gb`）+ PDA 键盘 keymap |
| 网络 | NetworkManager 的两个 conf.d（usb0 交给 initramfs、不接管）、ssh 允许 root 密码登录 |
| 登录 | getty@tty1 **自动登录 `kali`**（不是 root）+ `StartLimitIntervalSec=0`（会话崩了不会把 tty 卡死） |
| 首次开机 | `gemini-firstboot-resize`（p29 + ext4 自动扩容），以及 systemd wants 链接 |
| 桌面模板 | XFCE 4.20 Wayland 会话的配置模板放在 `/usr/share/gemini/kali-desktop/`，另有 `gemini-kali-gui` 负责安装/启用 |
| 设置工具 | `gemini-config`（raspi-config 风格 whiptail TUI，`/etc/gemini-config/state.conf` + `gemini-config-apply.service` 开机应用） |
| ALSA 基线 | `/var/lib/alsa/asound.state` 随镜像走 + `gemini-audio-route.service` 在任何会话之前套一遍 DAPM 路由 |

### 跟 Arch 镜像对齐的 systemd 单元

Kali 的 rootfs 里没有这些单元，`scripts/64-build-kali-image.sh` 会把 Arch overlay 里同名文件
（它们只操作 sysfs / modprobe，不依赖发行版）装进去并启用：

| 单元 | 什么时候跑 | 作用 |
| --- | --- | --- |
| `gemini-wifi.service` | 开机 | 载入 MT6797 WiFi 固件 → `wlan0`（模块在 udev 里被黑名单，顺序可控） |
| `gemini-dvfsp-late-probe.timer` | boot+25 s | 等 DVFSP handoff 变 `ready` 后重探 i2c6 / CPU clk / CPU SRAM |
| `cpufreq-dt-order.timer` | boot+50 s | 等 A72 preflight 绑上后 `modprobe cpufreq_dt`，并把 governor 切成 `schedutil` |
| `gemini-a72-online.service` | 开机（轮询） | cpu8/9 上线（`maxcpus=8` 启动） |
| `gemini-bt-load.timer` | boot+180 s | 载入 CONSYS 蓝牙模块并写 BD 地址（见下文为什么要等 3 分钟） |
| `gemini-time-sync.timer` | boot+20 s，之后每 5 min 敲一次（脚本内部节流成 6 h；开机那一次没网只告警） | RTC 没有电池备份、路由器又拦 UDP/123，所以用 HTTP `Date:` 头对时；没网时按「上次校时+单调时钟」恢复。⚠️ 2026-11-04 前的镜像只装了 `.timer` 没装 `.service`，这条从来没跑过（已修 `scripts/64-build-kali-image.sh`） |
| `gemini-audio-route.service` | 登录之前 | 套 DAPM 路由（否则 PipeWire 只剩 Dummy Output） |
| `gemini-quiet-console` / `gemini-verbose-on-shutdown` | 开机 / 关机 | 控制台日志噪音 |
| `gemini-config-apply.service` | 开机 | 应用 `gemini-config` 存的开关状态 |

反过来的：Debian 自带但在这块板子上无意义、只会显示 failed 的单元被 **mask** 掉——
`lightdm`（抢 tty7 → Wayland 会话拿不到 DRM master）、`plymouth-quit`、
`plymouth-quit-wait`（没有 plymouthd，见踩坑 5）、`pcscd.socket`、`run-rpc_pipefs.mount`。

## 桌面：为什么又是 Wayland + labwc

- Kali 自带 **XFCE 4.20**（`/usr/share/wayland-sessions/xfce-wayland.desktop` 存在），
  `startxfce4 --wayland` 需要 **labwc**，而 Kali 默认没装（rootfs 里没有 labwc/sway）。
- 不能用 X11：这台机器的内屏只有 mediatek DRM 的 fbdev 模拟，Xorg 的 fbdev
  驱动一接管 `/dev/fb0` 就硬挂整机（实测两次，无 oops）。所以即使 Kali 的
  lightdm + XFCE 默认是 X11，也必须换成 Wayland。
- 所以设备上第一次要联网装三个包（USB gadget 已经有了，宿主做 NAT 即可）：

```bash
# 设备上（root）
ip route replace default via 10.15.20.1 dev usb0     # B 机；A 机是 10.15.19.1
gemini-kali-gui install      # apt 装 labwc wlr-randr grim，部署 ~/.config 与触摸规则
gemini-kali-gui enable       # tty1 自动登录后 exec startxfce4 --wayland
systemctl restart getty@tty1
```

宿主要做 NAT（否则设备没网）：

```bash
sudo sysctl -w net.ipv4.ip_forward=1
sudo iptables -w 5 -t nat -A POSTROUTING -s 10.15.20.0/24 -o wlp2s0 -j MASQUERADE
sudo iptables -w 5 -A FORWARD -s 10.15.20.0/24 -o wlp2s0 -j ACCEPT
sudo iptables -w 5 -A FORWARD -d 10.15.20.0/24 -i wlp2s0 -j ACCEPT
```

## 桌面用户与首启安装（2026-10-31 晚）

**不要用 root 跑桌面。** Kali 的 NetHunter rootfs 自带 `kali` 用户（uid 100000，
在 `sudo` 组里），镜像现在：

- `chown -R kali:kali /home/kali`（压缩包里 home 的属主是 1000，跟 uid 100000 对不上，
  不修的话用户写不了 `~/.config`，xfconf / panel 全部失败）；
- 把 `kali` 加进 `audio video input netdev plugdev sudo`；
- 密码设成 `kali`（`openssl passwd -6` 写 `/etc/shadow`）；
- 桌面模板（`rootfs/desktop-configs/kali/xfce4/`）直接放到 `/home/kali/.config`；
- `/home/kali/.zprofile` 里写会话钩子（不是 root 的，也不吃 `.bash_profile`——Kali 的
  登录 shell 是 **zsh**）；
- `getty@tty1` 的 autologin 改成 `kali`。

### 桌面包在构建时就装进去（2026-10-31 晚）

构建主机是 x86，但 docker + qemu-user binfmt 能跑 arm64 容器，所以现在
`scripts/65-kali-packages.sh` 会在构建阶段用一个 `kalilinux/kali-rolling`
容器 chroot 进 rootfs，让 **rootfs 自己的 apt** 装好
`labwc wlr-randr grim alsa-utils xwayland`（约 10 分钟，qemu 模拟）。
镜像因此是**完整可离线启动**的（约 9 GiB），首启不需要网络。

`gemini-kali-desktop-setup` 保留为兜底：`KALI_BAKE_PKGS=0` 构建、或安装失败时，
首启的 `gemini-kali-desktop.timer` 会再装一次；装过的话镜像里已经有
`/var/lib/gemini/kali-desktop.done`，服务直接跳过。

### （旧）为什么首启还要联网装东西

Kali 的 NetHunter rootfs 是「给 Android chroot 用」的，**没有 labwc、wlr-randr、
grim、xorg-xwayland、alsa-utils**（`aplay`/`amixer`/`alsactl` 全没有）。镜像构建跑在
x86 主机上、没有 arm64 chroot，装不了这些包。所以：

- `gemini-kali-desktop.service` + `.timer`（boot+30 s，`ConditionPathExists=!`
  标记文件 `/var/lib/gemini/kali-desktop.done`）跑一次
  `/usr/local/bin/gemini-kali-desktop-setup`：
  等默认路由 → 用 HTTP 头对时（RTC 没电池，时间不对 apt 会拒签名）→
  `apt-get install labwc wlr-randr grim xorg-xwayland alsa-utils` →
  `gemini-kali-gui install && enable` → `alsa-restore` + `gemini-audio speaker` +
  `alsactl store` → `systemctl restart getty@tty1`。
- 之后 tty1 自动登录 `kali` → `startxfce4 --wayland` 直接进桌面。
- 没网时控制台会打印提示；联网后手动 `gemini-kali-desktop-setup` 即可（幂等，日志
  `/var/log/gemini-kali-desktop.log`）。
- `alsa-utils` 是音频的关键：没有 `amixer` 时 `gemini-audio speaker` 会
  **静默成功**（它把所有 `amixer` 错误都丢掉），DAPM 路由其实没配上，PipeWire 就只剩
  **Dummy Output**；没有 `alsactl` 时 `alsa-restore.service` 根本不存在。

### 转屏（labwc 不读 panel-orientation）

`gemini-output-rotate`（`/usr/local/bin`，内部是带重试的
`wlr-randr --output DSI-1 --transform 90`）由 `~/.config/xfce4/labwc/autostart`
调用。**不要**把这条放到 `~/.config/autostart/*.desktop`：实测 xfce4-session 没执行
那个条目（面板/桌面都起来了，屏幕还是 1080×2160 竖屏）。修好后 `grim` 出来的图应该
是 **2160×1080**。

### 触摸的两种模式

`gemini-config` 新增 `touchpad` 开关（默认**关** = 绝对模式，点哪指哪），
完整实现/构建/排错见 [TOUCHPAD-CN.md](TOUCHPAD-CN.md)：

- **开**：上游项目
  [TouchpadEmulator](https://github.com/CalcProgrammer1/TouchpadEmulator)
  抓住触摸屏（EVIOCGRAB）并用 `/dev/uinput` 发虚拟鼠标：单指拖动移光标、
  轻点=左键、按住 1 s=拖拽、按住一指再点第二指=右键、双指滑动=滚轮
  （`scripts/66-touchpad-emulator.sh` 在 arm64 容器里编译，钉在提交 `aa6a487`）；
- **关**：进程直接退出，设备原样交给合成器。

依赖内核 `CONFIG_INPUT_UINPUT=m`（fragment 已加，构建时生成 `uinput.ko`）和
`libdbus-glib-1-2`（构建时 apt 装进镜像）。

### X11 会话（可选，默认 Wayland）

```bash
gemini-session-type            # 看当前
gemini-session-type x11        # 切到 X11（Xorg + xfwm4）
gemini-session-type wayland    # 切回（默认）
systemctl restart getty@tty1   # 重新登录使设置生效
```

X11 下转屏和触摸由 `~/.xinitrc` 负责（`xrandr --rotate left` +
`xinput set-prop ... "Coordinate Transformation Matrix" 0 -1 1 1 0 0`），然后
`exec startxfce4`。

两个注意点：

1. **历史上 Xorg 的 fbdev 驱动会把整机锁死**（SSH 秒断、无 oops）。现在用的是
   `modesetting` 驱动（KMS），Xorg 能起来；但从 SSH 里起不行——logind 会拒绝把
   `/dev/dri/card0` 交给非 seat 会话（`failed to take device /dev/dri/card0:
   Operation not permitted`），必须从 tty1 的登录会话里启动。
2. 万一 X11 起不来（或把机器挂死），硬件看门狗 31 s 会重启，然后
   `gemini-session-guard.timer`（boot+60 s）发现没有 Xorg 就把
   `/etc/gemini/session-type` 改回 `wayland` 并重启 getty —— 不会死循环。

### 屏幕方向"固化"（守护进程）

labwc 不读 panel-orientation，转屏只能靠 userspace；但 XFCE 的「显示」对话框、
会话重启都会把输出打回 `Transform: normal`（竖屏）。所以有一个用户级守护：

- `~/.config/systemd/user/gemini-display.service`（enabled）→
  `/usr/local/bin/gemini-display-daemon`：每 3 秒读一次 `wlr-randr`，发现
  `Transform`/`Scale` 跟 `~/.config/gemini-display.conf` 不一致就重新应用。
- 实测：手动把输出设成 `normal`，6 秒内自动回到 `Transform: 90`。
- X11 会话里没有 Wayland socket，daemon 直接干净退出（`Restart=on-failure` 不会循环）。

### 缩放（为什么 XFCE 里设 1.5 倍没反应）

XFCE 的「显示」对话框在 **Wayland 会话里改不了缩放**：它只会去调 X11 的 xrandr
（外加一个只影响 GTK 的 DPI 提示），而输出缩放归合成器（labwc）管，所以点
Apply 什么都不发生。要用我们的小工具（它会记住设置，登录时自动重放）：

```bash
gemini-display-scale          # 看当前值
gemini-display-scale 1.25     # 更小
gemini-display-scale 1.5      # 6 寸 2160x1080 上比较舒服
gemini-display-scale 1        # 回原生
```

实现上就是 `wlr-randr --output DSI-1 --transform 90 --scale 1.5`，值写进
`~/.config/gemini-display.conf`，由 `~/.config/xfce4/labwc/autostart` 里的
`gemini-output-rotate` 每次登录重放（顺带保证横屏）。

**注意 GTK3 的分数缩放**：GTK3 在 Wayland 下不支持 1.25/1.5 这类非整数缩放，
面板/对话框会被合成器整体放大一圈（略糊），GTK4/Qt 应用是清晰的。
想要"清晰 + 字大"，就保持 `scale=1` 只调字体 DPI：

```bash
xfconf-query -c xsettings -p /Xft/DPI -s 144   # 默认 96；越大字越大
```

## NetHunter rootfs 的两个"先天缺陷"（2026-11-01 修复）

Kali 的 NetHunter tarball 是**给 Android chroot 用的**，不是给独立启动用的，所以：

1. **所有文件的属主都是 uid/gid 1000，而且 setuid 位被去掉了**。后果：
   ```
   $ sudo -i
   sudo: /usr/bin/sudo must be owned by uid 0 and have the setuid bit set
   ```
   `su`、`mount`、`ping`、`pkexec`、`unix_chkpwd` 同理；logrotate / plocate 也写不了缓存。
   实测整个 rootfs 有 **31 万个**文件属于 uid 1000。
2. **包里该有的文件被裁掉了**，但 dpkg 数据库还记着。最典型的是
   `/usr/lib/aarch64-linux-gnu/NetworkManager/1.58.1/libnm-device-plugin-wifi.so`——
   少了它 NetworkManager 日志会说
   `manager: (wlan0): 'wifi' plugin not available; creating generic device`，
   **wlan0 一直是 unmanaged**，于是右上角网络菜单里根本没有 Wi-Fi 列表。

修复脚本 `scripts/68-fix-kali-rootfs.sh`（`64-build-kali-image.sh` 在生成镜像前调用）：

1. `find -xdev -uid 1000 -not -path '$ROOT/home/*' -exec chown -h 0:0 {} +`
2. 按清单恢复 setuid：`sudo su passwd chsh chfn newgrp gpasswd expiry mount umount ping
   pkexec fusermount3 polkit-agent-helper-1 unix_chkpwd dbus-daemon-launch-helper(4754)`
3. 在 arm64 容器里跑 `dpkg -V`，把"文件缺失/被改"的包 `apt-get install --reinstall`
   （network-manager 的插件就是这样补回来的）
4. 另外 mask 掉 `plymouth-start.service`（这板子没有 splash，只会 failed）

已经在跑的设备可以只做第 1、2 步（第 3 步联网 `apt-get install --reinstall
network-manager`）；做完之后 `systemctl restart NetworkManager`，`wlan0` 立刻变成
`disconnected`（受管），面板可以正常连 Wi-Fi，`systemctl is-system-running` 也回到
`running`。

## 桌面外观：为什么之前"跟官方 Kali 完全不一样"（已修）

rootfs 没问题（`kali-desktop-xfce`、`kali-themes`、`xfce4-goodies`、`nm-applet`、
`blueman`、`upower`、`xfce4-power-manager` 都在，`xsettings` 用的也是
`Kali-Purple-Dark`）。不一样的是**面板布局**：

- 早期模板直接套用了 Arch XFCE 镜像那套「仿 macOS 的两条面板」（顶栏
  菜单+任务列表+托盘+时钟，底部 Dock）。放在 Kali 上自然跟官方面板两回事。
- 现在改成 **kali-themes 自带的 `/etc/xdg/xfce4/panel/default.xml`**：
  左侧 Kali 菜单 + 常用程序 + 4 个工作区 + 任务栏，右侧网络 / 音量 / 通知 /
  电池 / 时钟 / 会话菜单。模板文件在
  `rootfs/desktop-configs/kali/xfce4/panel-default.xml`
  （构建时装到 `/etc/xdg/xfce4/panel/default.xml`）。
- **官方 default.xml 本身有 bug**：`plugin-ids` 里列了 `16` 和 `18`，但文件里
  没有这两个插件的定义 → 首次登录必弹
  `Plugin "(null)" could not be loaded`，而且正好缺的是**音量**和**电池**两个
  状态图标。模板里补上 `plugin-16 = pulseaudio`、`plugin-18 =
  power-manager-plugin` 就齐了。
- 状态图标在 Wayland 下的边界：`systray` 插件能显示 **StatusNotifier**
  项（实测 `nm-applet`、`blueman` 都在），纯 XEmbed 的托盘客户端
  （部分老 applet）不会出现；音量/电池用面板插件（不走托盘）最稳。

切换布局时注意：`xfconfd` 会缓存面板通道，**删了
`~/.config/xfce4/xfconf/xfce-perchannel-xml/xfce4-panel.xml` 之后必须
`pkill xfconfd`（或重新登录）**再起面板，否则还是旧布局。
`gemini-kali-gui install` 现在会自动删掉旧模板留下的那份仿 macOS 配置。

## 触摸

和 XFCE 镜像同一个问题、同一个修法：labwc/wlroots 对触摸只做线性缩放、不看
`output->transform`，所以要一条 libinput 校准矩阵（`x' = 1-y, y' = x`）：

```
/etc/udev/rules.d/70-gemini-touch-labwc.rules
ENV{LIBINPUT_CALIBRATION_MATRIX}="0 -1 1 1 0 0"
```

`gemini-kali-gui install` 会自动装（模板在 `/usr/share/gemini/`）。
如果以后换成会读 panel-orientation 的合成器（niri/KDE），**必须删掉这条规则**，
否则会双重旋转。

## 音频自检

```bash
cat /proc/asound/cards                  # 应看到 mt6797-mt6351 (HiFi)
aplay -D hw:0,0 /usr/share/sounds/alsa/Front_Center.wav   # 绕过 PipeWire 直放
pw-top                                 # 会话里看 PipeWire 采样格式
```

内核侧扬声器爆音/杂音的修复见 `docs/PROGRESS-CN.md`；PipeWire 链路应协商
`s24-32le`，看到 `S32LE` 说明内核没带新 patch。

## 已知风险（刷之前读）

1. **eMMC 刷完可能枚举失败**（`mmc0: error -110 … cmd8` → 没有 `/dev/mmcblk0*`，
   屏幕停在 46 秒那条 dvfsp 日志）。普通 reboot 无效，必须**冷启动**（长按电源 10 秒）。
2. **刷完要拔插一次 USB** 设备才会重新上电开机（用户实测）。
3. SPFT 长传输偶发 `STATUS_DOWNLOAD_EXCEPTION`（今天在 6 GB 处失败过两次），
   重试即可；失败后 p29 是半写状态，只能整块重刷。
4. Hyprland 在这块 GPU 上会把整机挂死（今天实测：终止会话后设备不再响应 ARP，
   宿主侧 `cdc_ether: NETDEV WATCHDOG: transmit queue timed out`，只能断电重来）。
   Kali 这边用 labwc，不要用 Hyprland。

## 首次启动实测记录（2026-10-31，B 机）

刷入 12 GiB 镜像、SPFT 写了 420 s，`Download Succeeded`，设备自己起来（这次不用拔插
USB）。开机后确认：

```
PRETTY_NAME="Kali GNU/Linux Rolling"     # 2026.2
uname -r        7.2.9-gemini-da921x-lkro
df -h /         /dev/mmcblk0p29  57G  8.2G  used     # 首次开机扩容生效（12G -> 57G）
/proc/asound/cards  0 [mt6797mt6351]: mt6797-mt6351
ssh root@10.15.20.83  （密码 toor）
```

### 踩坑 1：RTC 时间落后 7 个月 → apt 全线失败

设备开机时是 `2026-03-23`（比真实时间早 7 个月，MT6351 RTC 没有电池备份），
于是 apt 报：

```
OpenPGP signature verification failed: ... InRelease
  Verifying signature: Not live until 2026-10-30T11:37:28Z
E: The repository 'http://http.kali.org/kali kali-rolling InRelease' is not signed.
```

修法（一次性 + 开机自愈）：

```bash
date -u -s "$(date -u '+%Y-%m-%d %H:%M:%S')"   # 从宿主同步，或
systemctl enable --now systemd-timesyncd        # 有网就自动校准
hwclock -w                                      # 写回 RTC
```

### 踩坑 2：root 的 shell 是 **zsh**

Kali 把 root 的登录 shell 换成了 `/usr/bin/zsh`，所以 `~/.bash_profile` 里的
“自动进桌面”那段**根本不会执行**。必须写到 `~/.zprofile`（`gemini-kali-gui enable`
现在两个都写）。

### 踩坑 3：lightdm 抢走活动 VT → Wayland 会话拿不到 DRM master

Kali 默认启用 lightdm（X11）。它在这块 GPU 上起不来，但会把 **tty7 设成活动 VT**，
于是 tty1 上的 Wayland 会话被 libseat/logind 拒绝：

```
[ERROR] [backend/backend.c:105] Timeout waiting session to become active
[ERROR] [backend/backend.c:399] Failed to start a DRM session
```

修法：`systemctl disable --now lightdm`，并在启动会话前 `chvt 1`
（`gemini-kali-gui` 里已包含）。

### 踩坑 4：面板/桌面配置的两个小陷阱

- xfconf 只读 `~/.config/xfce4/xfconf/xfce-perchannel-xml/*.xml`；第一次我把模板
  放到 `~/.config/xfconf/`，结果面板用的是 Kali 默认配置（还弹 “Plugin (null)
  could not be loaded”）。
- 写文件前必须先停 `xfconfd`，否则它会把自己缓存里的旧配置写回文件，把新文件覆盖掉；
  重启面板要用 `pkill -9 xfce4-panel`（有模态对话框时 `--quit` 退不掉）。
- Kali 的 xfdesktop 把监视器记为 `monitor0`（Arch 那边是 `monitorDSI-1`），
  所以 `xfce4-desktop.xml` 两个分支都写了。

### 踩坑 5：`plymouth-quit-wait` 把 getty 拖死 → 桌面根本起不来

把 `plymouth-quit.service` mask 掉之后，Debian 的 `getty@tty1.service` 仍然
`After=plymouth-quit-wait.service`，而后者会一直 `activating`（等一个永远不会退出的
plymouthd），于是 **agetty 永远排不到**：`systemctl list-jobs` 里能看到
`plymouth-quit-wait.service start running` + `getty@tty1.service start waiting`，
表现就是「SSH 能进、屏幕停在开机日志、没有桌面、`labwc` 进程数为 0」。
两个 plymouth 单元都要 mask，`getty@tty1` 立刻就能起来。

### 踩坑 6：`After=multi-user.target` + `WantedBy=multi-user.target` 是死循环

Arch 镜像里 `gemini-dvfsp-late-probe.service` / `cpufreq-dt-order.service` 用
`After=multi-user.target` 把 45 s 的等待挪出启动关键路径，但同时又
`WantedBy=multi-user.target`——这是一个 ordering cycle，Kali 的 systemd 会
**直接把 job 丢掉**（`ConditionResult=no`、完全没有日志）。结果就是
`cpufreq` 目录不存在、cpu8/9 不上线。
改成 **timer**（`OnBootSec=25s` / `50s`，`WantedBy=timers.target`）即可，两边镜像
都这么做了。

### 踩坑 7：`gemini-bt load` 在开机后前 3 分钟必然失败

`btmgmt --index 0 public-addr` 在开机后 40 s / 100 s / 160 s 都失败
（`Invalid Index`），同一台机器 182 s 时同一条命令 2.8 s 就成功——CONSYS/WMT 的
初始化还没让 mgmt 接受 `SET_PUBLIC_ADDRESS`。另外**两个 `gemini-bt load` 并发**
也会互相打架（`gemini-config-apply` 和 timer 各起一个），所以：
`gemini-bt` 里加了 `flock`，`gemini-config apply` 在 `bt=on` 时直接交给 timer 处理，
timer 放在 boot+180 s。`bluetoothd` 有 `ConditionPathIsDirectory=/sys/class/bluetooth`，
模块被黑名单时开机必然被跳过，所以由 `gemini-bt load` 结尾 `systemctl start bluetooth`。

### 踩坑 8：/var/lib/alsa/asound.state 不在镜像里 → 只有 Dummy Output

`alsa-restore.service` 在开机时找不到 `/var/lib/alsa/asound.state`（构建时没装），
卡片的 Speaker 开关保持关闭，PipeWire 的 ACP 探测认为没有可用 profile，
只剩 Dummy Output。现在镜像里带了 asound.state，另外
`gemini-audio-route.service` 在会话之前再套一遍 DAPM 路由。
（判断依据：`wpctl status` 里设备有 `Built-in Audio` 但没有 sink，
`journalctl -u alsa-restore` 里是 `Cannot open /var/lib/alsa/asound.state`。）

### 音频：ALSA 直放 + PipeWire 都要过两道关

1. **DAPM 路由必须先配**：机器驱动的 ASoC 后端在没配路由时打不开 PCM，
   dmesg 会报
   `Playback_1: ASoC: no backend DAIs enabled ... possibly missing ALSA mixer-based
   routing or UCM profile`。`gemini-audio speaker` 会把
   `DAC In Mux=Normal Path`、`HPL/HPR Mux=Audio Playback`、`Speaker Switch=1`
   设好；之后 `aplay -D hw:0,0 /tmp/tone.wav` 直接能响（S16_LE 48k stereo ✓）。
   基线用 `alsactl store` 存到 `/var/lib/alsa/asound.state`，开机由
   `alsa-restore.service` 恢复。
2. **PipeWire 的 ACP 探针会把整个 profile 判为 unsupported**：UCM 的 `HiFi` verb
   同时有 Speaker 和 Mic，而 capture PCM 的探测在这颗内核上失败，于是
   `ucm_probe_profile_set: Profile HiFi (Mic, Speaker) not supported` →
   PipeWire 只剩 `Dummy Output`。

   修法：在 UCM 里加一个**只有播放设备**的 verb：

   ```
   /usr/share/alsa/ucm2/MediaTek/Gemini/Playback.conf     # Speaker + Headphones
   conf.d/mt6797-mt6351/mt6797-mt6351.conf:
       SectionUseCase."Playback" { File "/MediaTek/Gemini/Playback.conf" ... }
   ```

   实测结果：

   ```
   wpctl status  →  * 49. Built-in Audio Internal speakers [vol: 0.40]
   /proc/asound/card0/pcm0p/sub0/hw_params
        format: S24_LE     channels: 2     rate: 48000
   node.name = alsa_output.platform-sound.Playback__Speaker__sink
   ```

   `S24_LE` 正是内核补丁要求的 “s24-32le”；看到 `S32_LE` 就说明内核没带新补丁。
   麦克风仍可用 `wpctl set-profile`/`pactl set-card-profile` 切回 `HiFi`（那条 profile
   的 capture 探针问题还没解决，属于待办）。

### 已验证 / 待验证（2026-10-31 二次修复后）

| 项目 | 状态 |
| --- | --- |
| 启动 + systemd + SSH（root/toor） | ✅ |
| 首次开机扩容 12G → 57G | ✅ |
| 显示：2160×1080 横屏（labwc `wlr-randr` transform 90） | ✅ 截图确认 |
| XFCE Wayland：面板 + 底部 Dock + Kali 壁纸 + 无桌面图标 | ✅ 截图确认（`docs/kali-xfce-wayland.png`） |
| 触摸：labwc 校准矩阵已装（`LIBINPUT_CALIBRATION_MATRIX` 在 udev 里可见） | ⏳ 需用手指实测（与 Arch XFCE 镜像同一套参数，那边已 4 角验证） |
| 音频：ALSA 直放 + PipeWire sink（S24_LE 48k） | ✅ |
| 麦克风 | ⏳ HiFi profile 的 capture 探针仍失败 |
| Wi-Fi | ✅ `gemini-wifi.service` 载入固件后 `nmcli dev wifi list` 能看到 AP（"关联"要自己填密码） |
| Bluetooth | ✅ 手动 `gemini-bt load` + `power on` + `scan` 都通过（BD 地址由 machine-id 派生）；开机由 timer 在 boot+180 s 自动做 |
| cpufreq / A72 | ✅ 三个 policy 都是 `schedutil`，cpu0–9 全在线 |
| `gemini-config` | ✅ TUI（whiptail）与 `nonint/list/status/info/apply` 都可用 |
| X11 应用 | ⏳ `xorg-xwayland` 不在 Kali rootfs 里，`gemini-kali-gui install` 已把它加进 apt 列表 |
