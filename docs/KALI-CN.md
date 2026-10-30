# Kali NetHunter 跑在 Gemini PDA 上

本项目的内核/initramfs/boot.img 直接复用，只把用户态换成 Kali。跟四种 Arch
桌面镜像并行，互不影响：

```bash
make kali-image          # 下载/复用 rootfs，套上 Gemini 适配，产出 out-kali/gemini-kali.img
KALI_IMG_SIZE=12G make kali-image   # 显式指定镜像大小（默认按 rootfs 体积 + 1.5 GiB 算）
```

脚本：`scripts/64-build-kali-image.sh`（必须 root 运行，`make` 目标已经处理）。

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
| 登录 | getty@tty1 自动登录 root + `StartLimitIntervalSec=0`（会话崩了不会把 tty 卡死） |
| 首次开机 | `gemini-firstboot-resize`（p29 + ext4 自动扩容），以及 systemd wants 链接 |
| 桌面模板 | XFCE 4.20 Wayland 会话的配置模板放在 `/usr/share/gemini/kali-desktop/`，另有 `gemini-kali-gui` 负责安装/启用 |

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

### 已验证 / 待验证

| 项目 | 状态 |
| --- | --- |
| 启动 + systemd + SSH（root/toor） | ✅ |
| 首次开机扩容 12G → 57G | ✅ |
| 显示：2160×1080 横屏（labwc `wlr-randr` transform 90） | ✅ 截图确认 |
| XFCE Wayland：面板 + 底部 Dock + Kali 壁纸 + 无桌面图标 | ✅ 截图确认（`docs/kali-xfce-wayland.png`） |
| 触摸：labwc 校准矩阵已装（`LIBINPUT_CALIBRATION_MATRIX` 在 udev 里可见） | ⏳ 需用手指实测（与 Arch XFCE 镜像同一套参数，那边已 4 角验证） |
| 音频：ALSA 直放 + PipeWire sink（S24_LE 48k） | ✅ |
| 麦克风 | ⏳ HiFi profile 的 capture 探针仍失败 |
| Wi-Fi | ⏳ 内核驱动/固件都在，但 `modprobe.d` 里有 Arch 那套 wifi 黑名单（要 firmware_class.path 由 gemini-wifi.service 设置），Kali 没装那个服务 |
