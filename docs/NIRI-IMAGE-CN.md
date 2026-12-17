# niri + DMS 镜像（`make rootfs-niri`）

镜像 `out-gemini/gemini-rootfs-niri.img`：**niri 26.04 + DMS（Dux Modular Shell，`dux-shell` 2.1.x）**，
其余部分与 KDE 镜像共用同一套公共构建阶段，所以内核、overlay 工具、触摸板模拟、
音频/电源/合盖、yay + pi、zsh/p10k、Nerd 字体等全部一致。

## 和其它镜像的关系

| 层 | 来源 | niri 镜像是否一致 |
| --- | --- | --- |
| 内核 / 模块 / 固件 / 设备树 | `scripts/20..50`、`patches/` | 完全一致（同一份 `gemini-boot.img`） |
| 系统基包、overlay、`gemini-*` 工具 | `scripts/rootfs/build.sh` 阶段 2/3/5/7..9 | 完全一致 |
| TouchpadEmulator / keyd / 触摸方向 | build.sh + overlay | 完全一致 |
| 电量计、充电、合盖、s2idle、风扇/温控 | overlay 单元 | 完全一致 |
| WiFi / 蓝牙 / FM / GPS / 摄像头 / VDEC | 内核 + overlay | 完全一致 |
| 桌面 | `scripts/rootfs/desktops/niri.sh` + `rootfs/desktop-configs/niri/` | 仅此一层不同 |
| KDE 专属（kRDP、System Monitor、KWallet、KDE 锁屏守护） | `desktops/kde.sh` | **没有**，见下文“已知差异” |

公共阶段里与桌面无关的部分（启动日志转发、`gemini-mem-tune`、`gemini-charge-guard`、
`gemini-irq-affinity`、`gemini-idle-dim`、`gemini-boot-boost`、`gemini-fg-keep` 等）都是
systemd 系统级/`default.target` 级单元，niri 会话里照常工作。

## 启动链

```
getty@tty1 (autologin gemini)
  └─ ~/.zprofile  →  exec niri-session
       ├─ systemctl --user import-environment
       ├─ dbus-update-activation-environment --all
       └─ systemctl --user --wait start niri.service
            └─ niri --session          (Type=notify, BindsTo=graphical-session.target)
                 ├─ graphical-session.target
                 │    └─ dms.service   ← /etc/systemd/user/graphical-session.target.wants/dms.service
                 └─ config.kdl spawn-at-startup:
                      swaybg、fcitx5 -d、polkit-gnome、cliphist、gemini-tray
```

`~/.config/systemd/user/default.target.wants/` 里的三个用户单元
（`gemini-audio-jack`、`gemini-audio-session`、`gemini-libs-preload`）由 user manager
在登录时启动，和桌面无关。

### DMS 为什么走 systemd unit 而不是 `config.kdl` 的 spawn

- `dms.service` 自带 `Type=notify`、`BusName=org.freedesktop.Notifications`、
  `Restart=on-failure`、`Before=tray.target`，由 systemd 管生命周期；
- 在 `config.kdl` 里再 `spawn "dms run"` 会起第二个实例、抢通知服务；
- niri 重启时 unit 会自己回来。

对应实现：`scripts/rootfs/desktops/niri.sh` 的 `desktop_system_units()` 建
`/etc/systemd/user/graphical-session.target.wants/dms.service` 符号链接。

## 软光栅（LIBGL）的三处设置，别改错

这台机器只有一个可扫描的 DRM 设备（`/dev/dri/card0`，mediatek-drm），panfrost 只有
`renderD128`，所以 **niri 自己**必须用 Mesa `kms_swrast`；但 DMS/Qt Quick、portal、
浏览器必须用 panfrost，否则 2160×1080 上卡成幻灯片。

| 位置 | 值 | 作用范围 |
| --- | --- | --- |
| `/etc/systemd/user/niri.service.d/50-gemini.conf` | `LIBGL_ALWAYS_SOFTWARE=1` | niri 进程本身（`niri.service` 的 Environment） |
| `/etc/systemd/user/dms.service.d/50-gemini.conf` | `0` | 只覆盖 DMS（保险，DMS 必须 panfrost） |
| `~/.config/niri/config.kdl` 的 `environment {}` | **不设** | 曾经写过 `1`，会把 niri spawn 的终端/输入法/托盘一起拖成 llvmpipe，已删除 |

`niri.service` 的 `Environment=` 只进 niri 自己的 environ，**不会**传给 spawn 的
子进程（子进程继承的是登录会话的环境，那里没有 LIBGL 变量）——这正是我们要的：
niri 自己 kms_swrast，其余应用 panfrost。

**不要**写进 `~/.config/environment.d/90-niri.conf`：`niri-session` 会
`import-environment` + `dbus-update-activation-environment --all`，等于把软光栅灌给
整个 user manager 和 D-Bus（DMS、portal、Firefox 全部 llvmpipe）。

## 与 KDE 镜像对齐的桌面能力

- **触摸**：绝对模式由合成器处理（面板 `rotation` + niri）；相对/触摸板模式由
  `gemini-touchpad.service` + `TouchpadEmulator`（overlay + 公共阶段编译），开关
  `gemini-config nonint do_touchpad 0|1`，默认相对。
- **键盘**：`/etc/keyd/default.conf`（Fn 层）+ `pmic.conf`（Esc/电源键）与 KDE 相同；
  niri 快捷键把 **Alt 设为 `mod-key`**（`Mod+…` 即 Alt+…），同时保留旧的整套
  **Ctrl+Alt+…** 作为兼容键位（如 Ctrl+Alt+C 行为不变）；Gemini 没有 Super 键，Fn 被 keyd 占作符号层。
- **截图**：`gemini-screenshot`（keyd Fn+R）在 niri 下走 `niri msg action screenshot-screen`
  —— 依赖 glob `NIRI_SOCKET`，因为 `niri msg` 不从 `WAYLAND_DISPLAY` 推导 socket 名。
- **托盘**：`gemini-tray`（FM + GNSS 合并进程）由 `config.kdl` spawn，注册
  StatusNotifierItem 失败会每 10 s 重试，等 DMS 的托盘宿主就绪。
- **输入法**：fcitx5 全家桶 + `~/.config/fcitx5/profile`（pinyin 默认，与 KDE 同一份内容）
  + `environment.d/fcitx5.conf`（GTK/GLFW）+ `90-niri.conf`（`QT_IM_MODULE=fcitx`）。
- **音频**：`gemini-audio-jack`/`gemini-audio-session` 用户单元（overlay）与 KDE 相同。
- **电源/合盖**：`/etc/xdg/powerdevilrc` 由 overlay 提供，`gemini-power-bridge` 读它并
  写 `/run/gemini-power.policy`（`gemini-idle-dim` 的 DIM/BLANK、`gemini-suspend` 的挂起）；
  `systemd-suspend.service` 的 drop-in 也是公共的，`gemini-suspend test 20` 可直接用。
  niri 没有 KDE 的 lid 守护，但合盖仍由 `gemini-lid-power`（系统级）处理。
- **应用**：`firefox`、`kitty`、`foot`、`btop`、`yazi`、`pavucontrol`、`polkit-gnome` 等；
  DMS 自带启动器（Alt+D 或 Ctrl+Alt+D 打开 `dms ipc call spotlight toggle`）。

## 已知差异（有意为之）

| 差异 | 说明 |
| --- | --- |
| 远程桌面 | KDE 用 `krdp`（`gemini-rdp`）。niri 镜像没有 kRDP；需要时用 `wayvnc` 或额外装。 |
| 锁屏策略 | KDE 镜像有 `kde-lock-ac.sh` 强行“永不自动锁屏”。niri 的锁屏归 DMS 管（DMS 设置里 “Automatically lock after”），默认策略与 KDE 不同；无人值守时建议在 DMS 设置里关掉它。 |
| 系统监视器 | `plasma-systemmonitor` / `ksystemstats` 是 KDE 专属；niri 用 `btop` 或 DMS 的进程页。 |
| KWallet | KDE 的 `kwalletrc`/`ksecretd` 那套补丁只作用于 KDE 镜像；niri 用 `gnome-keyring`（portal Secret 后端）。 |
| 外观缩放 | KDE 镜像可 1.25/1.5 分式缩放（`gemini-scale-guard`）。niri 用 `GDK_SCALE=1`；要放大用 niri 的 `output { scale 1.25 }`（panfrost 已验证支持）。 |

## 构建

```bash
make rootfs-niri            # 首次是全量（约 20-30 min）；之后 REUSE=1 约 6-10 min
```

首次还需要 `patches/`、`vendor-blobs/`（FM/GNSS/SPM 固件）和 `~/.pi/agent/.secrets/pi/`
（pi API key）；缺 vendor blob 时只告警。构建完：

```bash
ls -l out-gemini/gemini-rootfs-niri.img
make manifest-check
```

## 上机验收清单（刷机后按顺序）

```bash
# 1) 系统
uname -r; systemctl is-system-running; systemctl --failed --no-legend | wc -l
# 2) 合成器 / shell
pgrep -x niri; systemctl --user status dms.service --no-pager | head -5
pgrep -af 'dms run'; systemctl --user show -p ActiveState niri.service
# 3) 托盘（应只有一个进程，两个 SNI）
pgrep -af gemini-tray
busctl --user get-property org.kde.StatusNotifierWatcher /StatusNotifierWatcher \
  org.kde.StatusNotifierWatcher RegisteredStatusNotifierItems
# 4) 输入法
fcitx5-remote -t; fcitx5-remote   # 1=英文 2=拼音
# 5) 截图（Fn+R 或直接跑）
gemini-screenshot; ls -t ~/Pictures/Screenshots | head -1
# 6) 触摸/键盘
gemini-config nonint get_touchpad      # 0=相对（TouchpadEmulator）
systemctl is-active gemini-touchpad
journalctl -k | grep -m1 'polling mode'
# 7) 外设工具
gemini-radio --version 2>/dev/null; gemini-gnss status | head -5
# 8) 电源
gemini-idle-dim status | head -5; gemini-power-bridge status
gemini-suspend test 15                 # 应 rc=0，wlan0 地址不变
# 9) 性能/内存
free -m; gemini-vdec status
```

判据（与 KDE 镜像相同的部分）：`systemctl is-system-running` = `running`、失败单元 0、
`/usr/lib/modules` 只有一个内核目录、`make manifest-check` 与
`make manifest-check-rootfs` 一致。

## 已知注意点

- **DMS 首帧较慢**（Quickshell 场景图 + 字体，约 30-40 s）；`swaybg` 先铺壁纸，
  `gemini-boot-boost` 会在开机阶段钉高频 25 s 帮它。
- **DMS 会写 `~/.config/niri/dms/*.kdl`**；镜像里预置了同名空文件，保证首次启动前
  `config.kdl` 的 `include` 能解析。**不要 include `dms/input.kdl`**（它默认带 dwt，
  会禁掉虚拟触摸板）。
- niri 的 `output "DSI-1"` 写 `transform "normal"`：设备树的 panel orientation 已经
  负责 90°，写成 `90` 会得到倒立竖屏。

## 构建记录（2026-12-14 首次成型）

| 场景 | 命令 | 实测 |
| --- | --- | --- |
| 全量（首次，要装 676 个包） | `make rootfs-niri` | **1h33m**（含内核增量 3 min；其中桌面包批次因镜像慢重试 4 轮） |
| 增量（只改 overlay / 桌面配置） | `make rootfs-niri REUSE=1` | **6m20s** |

- 产物：`out-gemini/gemini-rootfs-niri.img`（6 GiB 稀疏，实占 4.9 GiB）+
  `gemini-rootfs.tar.zst`（1.4 GiB）；REUSE 基线自动存为
  `out-gemini/cache/rootfs-base-niri.{tar.zst,meta}`（下次增量直接复用，不像 KDE 那次
  还从没有 base 开始）。
- **ALARM 镜像实测很慢**（`ca.us.mirror.archlinuxarm.org` 单连接 ~37 KB/s，
  `de/eu/sg` 与 `mirror.archlinuxarm.org` 在宿主上直接 0 字节/证书失败）。桌面包批次连续
  失败过三次，pacman 的 `retry 6` 逐次命中缓存才装完：
  失败文件分别是 `libime-1.1.18-1`（10 MB 截断）、`libmediainfo-26.10-1` 的 `.sig`、
  `pavucontrol-1:6.2-2`（Empty reply），第 4 轮成功。
  缓存里 903 个包只有 `poppler-26.12.0-1` 缺 `.sig`（宿主补下 566 B 即可）。
  `qt6-webengine-6.140.0-3`（85 MB，被 `fcitx5-chinese-addons` 依赖）早就在缓存里，
  不用重下。
- **别在构建里手动 pkill `sleep 3`**：会连带杀掉自己的 ssh（命令行里含同样字符串）。
- **宿主最后一步“原生打包”之后心跳可能停不下来**（本次两次都遇到：容器内 `[11/11]`
  已生成镜像与 tar、`tools/check-image-ownership.sh` 通过，但 `60-rootfs.sh` 只剩一个
  反复重启的 `sleep 3` 子进程、`78.x` 秒数持续增长）。判别：`pstree -p <60-rootfs pid>`
  只有 `sleep`、`docker ps` 为空、镜像 mtime 已是本次构建。处置：确认
  `check-image-ownership.sh` 通过 + `make manifest-check-rootfs` 一致后直接
  `kill <pid>`（产物都在，`72-pack-rootfs.sh` 的属主修复已生效）。
