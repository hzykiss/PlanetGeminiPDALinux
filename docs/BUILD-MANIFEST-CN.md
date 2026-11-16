# 构建清单（BUILD MANIFEST）

> **规矩：往构建里加任何东西（脚本、单元、软件包、字体、桌面配置、内核补丁），
> 必须同时更新本文件，然后跑 `tools/check-manifest.sh` 核对。**
> 这份表是"镜像里到底应该有什么"的唯一权威，专门对付 2026-11-05 那种
> "改了源码但镜像没重建 / 默认值没打开"的静默缺失。

## 1. 内核（`patches/kernel/` + 权威 DTS）
| 类别 | 内容 |
| --- | --- |
| **内核源码树** | `sources/linux-gemini` = **mainline stable v7.3.4**（gregkh 标签，`d50d994bffa3`）+ linux-gemini 7.2.9 的 Gemini 支持，2026-11-16 移植（`config.env` 的 `GEMINI_KERNEL_BASE`/`_BASE_SHA`）。树里有自己的 git 历史，**版本名带 HEAD 提交号**：`7.3.4-gemini-g<sha12>`（`20-prepare` 写 `CONFIG_LOCALVERSION`，`kernel_scm_rev()` 取 HEAD 或 `GEMINI_KERNEL_SHA`） |
| 补丁 | `scripts/20-prepare-kernel-gemini.sh` 按序套用 `patches/kernel/`（105 个在用；`0001-clk-*`、0036/0037/0039/0044/0046/0050 旧电量计、**0052 CPU PMU（fork 自带 PPI 分区写法）** 已停用）。移植到 7.3.4 时有 16 个补丁不再适用（上游已实现/已删除对应符号），清单见 `docs/KERNEL-STATUS.md`；移植本身的步骤与修正补丁见 `docs/KERNEL-7.3.4-PORT-CN.md` + `patches/kernel-7.3.4/` |
| 板级 DT | `patches/dts/mt6797-gemini-pda-linux-gemini.dts` 唯一权威，打完补丁覆盖进内核树 |
| **模块**补丁 | 0033 wifi CQM、0041 GNSS EMI、0042 EMI 窗口开关、0027 bq25890、0044 电量计的 ADC=0/3.0V 下限 → 改了必须重跑 `make bootimg-gemini` |
| **内建**补丁 | 0035 ASoC、0038 mtk-scpsys、0040 mtk-wmt → 随 Image 走 |

## 2. 命令（`rootfs/overlay-linux-gemini/usr/local/bin/`，38 个）
| 命令 | 作用 |
| --- | --- |
| `gemini-config` | 主设置工具（whiptail TUI + `nonint` 接口） |
| `gemini-info` / `gemini-health` / `gemini-audit` / `gemini-battery` | 状态/体检 |
| `gemini-cpufreq` / `gemini-gpu-freq` / `gemini-a72-online` / `gemini-dvfsp-late-probe` / `gemini-fg-log` | 频率、A72 上电、电池采样 |
| `gemini-output-rotate` / `gemini-display-scale` / `gemini-display-daemon` / `gemini-kde-rotation` / `gemini-brightness` / `gemini-scale-guard` / `gemini-screenshot` | 显示与截图 |
| `gemini-wifi-start` / `gemini-wifi-bestap` / `gemini-wifi-power` / `gemini-wifi-recover` / `gemini-bt` / `gemini-usb-gateway` | 网络（`gemini-wifi-recover`：唤醒/开盖后把被 CONSYS 摘掉的 wlan0 逐级救回来，`--status` 只看现状，配置 `/etc/gemini/wifi-recover.conf`） |
| `gemini-fstrim` | `fstrim.service` 的包装：开机头 10 分钟内触发就推迟 15 分钟（这块板 RTC 每次开机都是出厂时间，`gemini-time-sync` 一跳时间就把本周的 trim 顶到"刚刚过去"，eMMC 上要跑 18 s，正好和桌面启动抢 I/O） |
| `gemini-usb-addr` | RNDIS 网卡 `usb0` 的 IPv4 看门狗（`apply`/`status`）：地址平时只在 initramfs 里配一次，USB 重新枚举（拔插线、s2idle 后 fusb301 重探测）后就会丢，丢了主机就 ssh 不进来；由 `gemini-usb-addr.timer` 每 20 s 检查一次，按 eMMC 序列号补回 10.15.19.82 / 10.15.20.83 |
| `gemini-wifi-mac` | 钉死 WiFi 站地址（固件每次开机给随机 MAC → DHCP 每次发新 IP），由 `gemini-wifi-mac.service` 在 `gemini-wifi.service` 之前执行 |
| `gemini-audio` / `gemini-keymap` / `gemini-touchpad-check` / `gemini-powermenu` | 音频/键盘/触摸/电源菜单。`gemini-audio` 的路由是**一次 `alsactl restore -f /etc/gemini/audio/route-*.state`**（20-50 ms），不再逐条 `amixer cset`（20+ 个 fork，140-210 ms）；`status` 用一次 `amixer contents` + awk（780 → 73 ms），另有 `verify [auto\|speaker\|headphone]` 读回控件自检 |
| `gemini-swapfile` | 兜底 swapfile（默认 4 GiB，优先级 10，低于 zram）：zram 只有 ~1.8 GB 且本身占内存，yay 本地编译 C++ 包时链接阶段会 OOM。首次开机长完 rootfs 后由 `gemini-swapfile.service` 创建并启用；`/etc/gemini/no-swapfile` 关闭，`GEMINI_SWAP_MB` 改大小 |
| `gemini-rdp` | 开/关 Gemini 上的 RDP 服务端（krdp）：`on` / `off` / `status`（默认）。**默认是关的**：镜像不建 enable 链接、`krdpserverrc` 里 `Autostart=false`，要远程桌面得显式 `sudo gemini-rdp on`；开起来后 Windows mstsc / `xfreerdp3` 能连当前已登录的 KDE 会话；客户端必须关 NLA（krdp 不支持 CredSSP）。⚠️ 本机无防火墙、密码是系统口令（初始 `gemini`），只在可信网络里开 |
| `gemini-rdp-certgen` | 给 krdp 生成自签 TLS 证书（`~/.local/share/krdpserver/krdp.{crt,key}`，幂等）。krdpserver **自己不会生成**，缺证书会直接退出；由用户单元的 `ExecStartPre=-` 和 `gemini-rdp on` 调用 |
| `gemini-lid-power` | 合盖处理本体：`closed`（锁键盘→记住亮度→写 0→默认进 s2idle 循环）、`opened`（恢复亮度/键盘/WiFi）、`restore`（救生定时器，先确认盖子真开着）、`status`、`test [秒]`、`toggle`。每次合盖 arm 一个 `MAX_DARK_SEC`（默认 900 s）的救生定时器；无记录亮度时用持久化的上次亮度兜底。**深省电（ECO/GPU/大核/WiFi/蓝牙）2026-11-12 已删除** |
| `gemini-lid-state` | **C（`tools/device/gemini-lid-state.c`，构建时编译）**：打印盖子**当前真实状态**（`open`/`closed`/`unknown`，`EVIOCGSW` 读 `SW_LID`，不等事件）：`gemini-lid-state [-q]`。给 `gemini-lid-power` 的救生定时器和休眠循环做判据（合着的盖子绝不能被点亮）；测试可用 `GEMINI_LID_STATE_FAKE=closed\|open` 伪造 |
| `gemini-lid-watch` | 合盖开关守护（python）：读 `SW_LID`（板上是 `gpio-keys`），闭/开时调 `gemini-lid-power`；开机用 `EVIOCGSW` 对账，设备消失或收到 SIGTERM 时也恢复亮度 |
| `gemini-boot-boost`（开机早期钉 performance，底栏画出后 `gemini-cpufreq apply` 交回）|
| `gemini-image-patches` | 重打**会被包升级覆盖**的包内修改：`symbols/us` 四键（xkeyboard-config）、`kde-portals.conf` 的 `Secret=kwallet`（plasma-workspace）、`kwallet.portal` → `.disabled`（kwallet）。`--check` 只体检（不合规退出 1，`make manifest-check-rootfs` 会用它核对镜像），`--root DIR` 供构建容器用。由 `90-gemini-image-patches.hook`（pacman PostTransaction）自动调用 |
| `gemini-suspend` | s2idle 休眠：`status` / `check` / `enter [秒]` / `test [秒]` / `verify` / `guard`；三层自恢复（RTC 唤醒 + 31 s 硬件看门狗 + 醒后兜底重启）。醒来还会 `mtu3` 绑回 → **重新探测 fusb301**（不弹它 USB 网卡不回来）→ **补回 usb0 地址**（initramfs 给的那份）。配置 `/etc/gemini/suspend.conf`（`SUSPEND_BOUNCE_FUSB301` / `SUSPEND_FUSB301_DEV`），开机守卫 `gemini-suspend-guard.service` |
| `gemini-fm-tray` | 托盘里的 FM 快捷启动（StatusNotifierItem + dbusmenu）：左键开 `gemini-radio`，右键菜单有 开始/停止播放、静音、频道列表、退出；图标 `usr/share/icons/hicolor/scalable/apps/gemini-fm-{dark,light,off}.svg`，自启条目 `desktop-configs/kde/autostart/gemini-fm-tray.desktop` |
| `gemini-mem-tune` | 把用户会话的冷页压进 zram：`--status` / `--dry-run` / `--target 30` / `--chunk 64`；配置 `/etc/gemini/mem-tune.conf`，`/etc/gemini/no-mem-tune` 可关 |
| `gemini-time-sync` / `gemini-firstboot-resize` / `gemini-flash-boot` / `gemini-session-type` / `gemini-session-guard` / `gemini-libs-preload` / `gemini-loglevel` / `gemini-quiet-console` / `gemini-forward-early-log` / `gemini-pstore-forward` | 系统 |
| `gemini-bootlog-push` | 开机把 `systemctl --failed`、sshd 状态、监听端口和完整 journal 推到 `<host>:6667`（`/etc/gemini/bootlog-push` 存在时），配 `tools/gemini-bootlog-listen.sh` 用；ssh 起不来时的唯一诊断通道 |
| `gemini-battery-profile` | 电池档位：原厂 3.85 V（4.352 V / 4268 mAh）⇄ 副厂 3.7 V（4.200 V / 4x4000 mAh） | 写 charger 的 `constant_charge_voltage` 和 `/sys/module/mt6351_fgadc/parameters/pack_37`；设置存 `/etc/gemini/battery-profile` |
| `gemini-charge-guard` | 充电温度闸门：电池 ≥45.0 ℃ 时降输入限流/充电电流/终止电压，回落到 ≤43.0 ℃ 恢复档位 | `--status` / `--once` / `--loop`（systemd 常驻）；参数 `/etc/gemini/charge-guard.conf` |
| `gemini-remote-exec` | 应急命令通道：`gemini-remote-exec.socket` 在 2222 监听但只允许 10.15.0.0/16（USB 线侧），每连接一个 `gemini-remote-exec@.service`；每行一条 `bash -c`，`__END__ rc=n` 结束。sshd 起不来时仍能进设备（`tools/gemini-remote.sh`），`/etc/gemini/no-remote-exec` 可关闭 |
| `gemini-build-module` | 用镜像自带的内核头编译树外模块（自动 modules_prepare，LLVM=1） |
| `gemini-gnss` | GPS（CONSYS/BORA DSP）开关/诊断：`on/off/toggle/status/probe/provision` |
| `gemini-gnssd` | GPS 守护进程：灌 DSP 镜像 + 每秒喂帧 + 解扰收测量（`gemini-gnss.service` 跑它） |
| `firefox` | 默认浏览器（KDE 镜像自带，`desktops/kde.sh`） |
| — | 打包前 `scripts/rootfs/build.sh` 的 `trim_junk` 清掉装机包自带的垃圾（locales 除 zh/en、man/info/doc、Oxygen 图标、AppStream），省 944 MiB |
| `gemini-gnss-nmea` | 把 `/run/gemini-gnss/position` 变成 `$GPRMC/$GPGGA`，走 unix socket 喂给 GeoClue |
| `gemini-gnss-tray` | 托盘图标（StatusNotifierItem）：点开菜单可开关，并显示**当前卫星数**与**经纬度** |
| `gemini-nextkde` / `gemini-kos-wait` | KOS 桌面 |

## 3. systemd 单元（overlay `etc/systemd/system/`，28 个）
- `cpufreq-dt-order.timer`
- `gemini-a72-online.service`
- `gemini-audio-route.service`
- `gemini-bt-load.service`
- `gemini-bt-load.timer`
- `gemini-config-apply.service`
- `gemini-cpufreq.service`
- `gemini-cpufreq.timer`
- `gemini-devfreq-tune.service`
- `gemini-dvfsp-late-probe.service`
- `gemini-dvfsp-late-probe.timer`
- `gemini-early-log-forward.service`
- `gemini-fg-log.service`
- `gemini-firstboot-resize.service`
- `gemini-gnss.service`
- `gemini-gpu-freq.service`
- `gemini-nextkde-install.service`
- `gemini-pstore-forward.service`
- `gemini-quiet-console.service`
- `gemini-session-guard.service`
- `gemini-session-guard.timer`
- `gemini-time-sync.service`
- `gemini-time-sync.timer`
- `gemini-touchpad.service`
- `gemini-verbose-on-shutdown.service`
- `gemini-wifi-bestap.service`
- `gemini-wifi-bestap.timer`
- `gemini-wifi.service`

## 4. 软件包
| 层 | 包 |
| --- | --- |
| 基础 | `sudo openssh vim nano htop less kbd terminus-font which i2c-tools usbutils pciutils evtest networkmanager dhcpcd zram-generator bash-completion wpa_supplicant iw iproute2 wireless-regdb dialog libnewt bluez bluez-utils alsa-utils` |
| 图形栈 | `mesa mesa-utils libglvnd fontconfig noto-fonts noto-fonts-cjk noto-fonts-emoji ttf-dejavu ttf-nerd-fonts-symbols ttf-nerd-fonts-symbols-mono pipewire pipewire-pulse wireplumber wlr-randr（`gemini-display-daemon/-scale/-output-rotate` 依赖） xdg-desktop-portal xdg-user-dirs polkit udisks2 upower rtkit keyd git sassc` |
| KDE | `plasma-meta konsole dolphin xdg-desktop-portal-kde polkit-kde-agent fcitx5 fcitx5-qt fcitx5-gtk fcitx5-chinese-addons fcitx5-configtool` |
| 内核头 | `/usr/src/linux-gemini-headers-$KVER`（`/usr/lib/modules/$KVER/` 的 `build`/`source` 指向它） |
| 包管理/开发 | `nodejs npm git base-devel` + `yay-bin`（AUR 预编译）+ 全局 `@earendil-works/pi-coding-agent` |
| Shell extras（**默认开**，`GEMINI_SHELL_EXTRAS=1`） | `zsh fastfetch ttf-meslo-nerd zsh-completions zsh-autosuggestions zsh-syntax-highlighting bash-completion` |
| 字体（图标完整性） | `ttf-meslo-nerd`（p10k 要的 MesloLGS）+ `ttf-nerd-fonts-symbols`（**全量 Nerd 图标集**，2.5 MiB）+ `ttf-nerd-fonts-symbols-mono` + `noto-fonts-emoji`；`/etc/fonts/conf.d/60-gemini-nerd-fonts.conf` 把 `MesloLGS NF` 别名到 `MesloLGS Nerd Font`，并给 `monospace`/`sans-serif` 追加 `Symbols Nerd Font` 兜底 |

## 5. 桌面/会话配置（`rootfs/desktop-configs/`）
- `gemini-xkb-symbols`
- `hyprland/environment.d/90-hyprland.conf`
- `hyprland/fuzzel/fuzzel.ini`
- `hyprland/hypr/hypridle.conf`
- `hyprland/hypr/hyprland.conf`
- `hyprland/hypr/hyprland.lua`
- `hyprland/hypr/hyprlock.conf`
- `hyprland/mako/config`
- `hyprland/waybar/config.jsonc`
- `hyprland/waybar/power-menu.sh`
- `hyprland/waybar/style.css`
- `kali/bin/gemini-kali-desktop-setup`
- `kali/bin/gemini-kali-gui`
- `kali/gemini-kali-desktop.service`
- `kali/gemini-kali-desktop.timer`
- `kali/panel-default.xml`
- `kali/x11-xinitrc`
- `kali/xfce4/labwc/autostart`
- `kali/xfce4/labwc/environment`
- `kali/xfce4/labwc/lock`
- `kali/xfce4/xfconf/xfce-perchannel-xml/xfce4-power-manager.xml`
- `kali/xorg.conf.d/20-gemini.conf`
- `kde/autostart/org.fcitx.Fcitx5.desktop`
- `kde/autostart/org.kde.discover.notifier.desktop`
- `kde/environment.d/50-fcitx5.conf`
- `kde/fcitx5/profile`
- `kde/kded5rc`
- `kde/kwinrc`
- `kde/plasma-localerc`
- `keyd/default.conf`
- `keyd/pmic.conf`
- `nextkde/autostart/org.fcitx.Fcitx5.desktop`
- `nextkde/environment.d/50-fcitx5.conf`
- `nextkde/fcitx5/profile`
- `nextkde/kwinrc`
- `nextkde/plasma-localerc`
- `niri/environment.d/90-niri.conf`
- `niri/environment.d/fcitx5.conf`
- `niri/environment.d/locale.conf`
- `niri/fuzzel/fuzzel.ini`
- `niri/mako/config`
- `niri/niri/config.kdl`
- `niri/waybar/config.jsonc`
- `niri/waybar/power-menu.sh`
- `niri/waybar/style.css`
- `shell/zshrc`
- `wallpapers/bigsur.png`
- `wallpapers/catppuccin-mocha.png`
- `xfce/autostart/xfce4-macos.desktop`
- `xfce/bin/gemini-xfce-mac`
- `xfce/environment.d/90-xfce.conf`
- `xfce/udev/70-gemini-touch-labwc.rules`
- `xfce/xfce4/labwc/autostart`
- `xfce/xfce4/labwc/environment`
- `xfce/xfce4/labwc/lock`
- `xfce/xfce4/labwc/rc.xml`
- `xfce/xfce4/xfconf/xfce-perchannel-xml/xfce4-desktop.xml`
- `xfce/xfce4/xfconf/xfce-perchannel-xml/xfce4-panel.xml`
- `xfce/xfce4/xfconf/xfce-perchannel-xml/xfce4-power-manager.xml`
- `xfce/xfce4/xfconf/xfce-perchannel-xml/xsettings.xml`
- `xfce/xinitrc`

## 6. 可选开关（默认值已定）
| 开关 | 默认 | 说明 |
| --- | --- | --- |
| `GEMINI_SHELL_EXTRAS` | `1` | zsh + p10k + 补全/高亮/自动建议 + fastfetch + Nerd 字体；设 0 退回 bash |
| `WS_THEME` | `1` | XFCE 的 WhiteSur 主题（KDE/NextKDE 不用） |
| `DESKTOP` | `kde` | `kde` / `nextkde` / `xfce` / `niri` / `hyprland` |
| `PI_API_KEY_ENV` | `DEEPSEEK_API_KEY` | 密钥从 `~/.pi/agent/.secrets/pi/`（只读挂载）注入，不进仓库 |

## 7. 构建脚本（`scripts/`）
- `00-deps.sh`
- `10-sources-gemini.sh`
- `10-sources.sh`
- `20-prepare-kernel-gemini.sh`
- `20-prepare-kernel.sh`
- `30-build-kernel.sh`
- `32-build-modules.sh`
- `40-initramfs.sh`
- `50-bootimg.sh`
- `60-rootfs-inner.sh`（容器内极薄入口，只 exec `rootfs/build.sh`）
- `60-rootfs.sh`（宿主机驱动）
- `rootfs/lib.sh`（容器内公共函数：`in_root`/`pacman_install`/单元/文件/hook）
- `rootfs/build.sh`（公共阶段 1..11，所有 Arch 镜像一样）
- `rootfs/desktops/kde.sh`（**KDE 专有**）
- `rootfs/desktops/nextkde.sh`（**NextKDE 专有**）
- `rootfs/desktops/niri.sh`
- `rootfs/desktops/hyprland.sh`
- `rootfs/desktops/xfce.sh`
- `rootfs/desktops/none.sh`
- `rootfs/desktops/common.sh`（多桌面共用片段）
- `61-nextkde-bake.sh`
- `64-build-kali-image.sh`
- `65-kali-packages.sh`
- `66-touchpad-emulator.sh`
- `67-archive-images.sh`
- `68-fix-kali-rootfs.sh`
- `69-shell-extras.sh`
- `70-assemble.sh`
- `71-repack-rootfs.sh`
- `75-plan-internal.sh`
- `78-make-spflash.sh`
- `79-make-arch-x25-spflash.sh`
- `80-flash.sh`
- `81-spft-flash.sh`
- `85-backup.sh`
- `90-build-gemini-lk.sh`
- `90-qemu-test.sh`
- `95-check.sh`
- `99-status.sh`
- `flash-toggle.sh`
- `lib-progress.sh`（stage/beat 进度输出，`lib.sh` 与 60-rootfs-inner 共用）
- `lib.sh`

### 7a. 开机时间相关的调整（不是 gemini-* 单元，故不进上面的可执行清单）

| overlay 路径 | 作用 |
| --- | --- |
| `etc/systemd/system/fstrim.timer.d/50-gemini.conf` | `[Timer] Persistent=false`：不再在首次开机"补做"全盘 trim（实测省 18 s；仍按 weekly 定时跑） |
| `etc/systemd/system/archlinux-keyring-wkd-sync.service` | 指向 `/dev/null` 的 mask：不再开机联网刷 WKD（实测省 128 s 后台时间） |
| `etc/systemd/system/archlinux-keyring-wkd-sync.timer` | 同上 |

> 这两个是**屏蔽**（symlink → `/dev/null`），所以只写进本表、不写进上面 `unit <名字>`
> 的机器可读块——阶段 3 的 `[ -f ]` 检查会把 `/dev/null` 判成"镜像缺单元"。
### 7a-1. 合盖省电（条目四）与 logind 的关系

| 文件 | 说明 |
| --- | --- |
| `/etc/gemini/lid-power.conf` | `MAX_DARK_SEC=900`（救生定时器秒数）、`ECO=1`、`LID_KB_LOCK/LID_KB_GRACE`（开盖后 1.2 s 才解锁键盘，避开掰盖子的幽灵键）、`LID_WIFI_RECOVER=1`（开盖调 wifi-recover）；不是 gemini-* 单元的一部分，故只在此登记 |
| `/etc/gemini/wifi-recover.conf` | `WAIT=8`（网卡缺失先等几秒）、`CONNECT_WAIT=40`（等 NM 自己连） |
| `gemini-display-wake` | 唤醒/开盖后调 `org.freedesktop.ScreenSaver.SimulateUserActivity`，清掉"屏幕已空白"的会话状态（长睡后背光 1023、DPMS On、无 DSI 报错却全黑、点触摸不亮的那一类）；`-q` 静默 |
| `gemini-display-watch` | 每次 s2idle 唤醒后给显示子系统拍"体检照"（背光/DPMS/连接器/DSI 寄存器/会话状态 + 一张 spectacle 截图），存 `/var/log/gemini-display/`（保留最近 12 次），用于区分"开盖黑屏"是 do_opened 没跑 / 面板没初始化 / 合成器没画；`--now` 立刻拍一次 |
| `gemini-idle-dim` | 空闲一段时间后把背光关掉（"软熄屏"）：判据是**真实输入事件**（`gemini-input-activity` 读 `/dev/input/event*`，兼容 keyd/TouchpadEmulator 的 EVIOCGRAB；logind `IdleHint` 在本机不会清零，2026-11-15 实测会误熄），只写 `/sys/class/backlight`、不动 DRM DPMS（mtk-drm 面板不响应 DPMS 关，会"背光还亮、画面冻住"）；有 `idle` 抑制锁（播放器放视频）时不熄；合盖时让路给 gemini-lid-power。`status`/`once`/`restore`/`loop`；配置 `/etc/gemini/idle-dim.conf`（`IDLE_SECS=300`、`POLL=15`），`/etc/gemini/no-idle-dim` 关闭 |
| `gemini-input-activity` | **C（`tools/device/gemini-input-activity.c`，构建时编译）**：读 `/dev/input/event*` 的真实输入活动：`[秒数]` 等一次输入（0=有/1=超时），`--watch FIFO` 常驻并在有输入时写一个字节，供 `gemini-idle-dim` 立即恢复背光；只统计 `EV_KEY/EV_REL/EV_ABS`，忽略 `EV_SYN/EV_MSC/EV_SW` |
| `gemini-vdec` | 视频解码走硬件（VDEC，默认）还是软件：`on` = 删掉 modprobe 黑名单 + 加载模块 + bind 平台设备；`off` = unbind + 卸载模块 + 写 `/etc/modprobe.d/50-gemini-vdec.conf` 黑名单（重启也不加载），VA-API 随之没有解码器、ffmpeg/mpv 自动退回软解；`status` 看模式/模块/VA-API/开机是否加载 |
| `gemini-wifi-watch` | WiFi 看门狗（timer 每 90 s）：网卡在、但连续 2 次没有 IPv4 → 调 `gemini-wifi-recover`；覆盖"s2idle 返回后驱动 restart 过、扫描能用却永远关联不上"的状态（A 机 2026-11-14 20:37 实测，重载驱动即恢复）。`touch /etc/gemini/no-wifi-watch` 可关 |
| `/etc/systemd/logind.conf.d/50-gemini-lid.conf` | `HandleLidSwitch=ignore` / `HandleLidSwitchExternalPower=ignore` / `HandleLidSwitchDocked=ignore`——合盖由 `gemini-lid-power` 自己处理，logind 去 suspend 一个已 mask 的 target 只会刷错误日志 |

`gemini-lid-power.service` 是普通 systemd 单元（已在上面 `unit` 块里登记），
它由 `gemini-lid-power.service` 常驻接管（镜像里默认启用，没有总开关了；要停就 `systemctl disable --now gemini-lid-power`）。`gemini-config` →「6 合盖设置」里只有 `lidsuspend`（真休眠，默认开）和 `lidkbd`（锁键盘，默认开）。

### 7a-2. 存储 / 媒体 / 远程桌面（构建期直接带上）

| 项 | 落在哪 | 说明 |
| --- | --- | --- |
| `exfatprogs`、`ntfs-3g` | `scripts/rootfs/build.sh` 基础包 | U 盘/移动硬盘能被 udisks2 挂上（loop 文件实测 exfat、ntfs 均可挂载） |
| `gst-plugins-good`、`gst-plugins-bad`、`gst-libav` | 同上，图形栈 | 没有它们 `/etc/environment.d/50-gemini-codecs.conf` 的 `GST_PLUGIN_FEATURE_RANK`（`jpegdec:MAX,v4l2jpegdec:0,jpegenc:0,v4l2jpegenc:MAX`）是死配置：`v4l2jpegdec`/`v4l2jpegenc`（mtk-jpeg，rank 257）要到这时才注册 |
| krdp（`app-org.kde.krdpserver`） | `scripts/rootfs/desktops/kde.sh` | 写 `~/.config/krdpserverrc`（`SystemUserEnabled=true` + 证书路径 + `Autostart=false`）、给用户单元挂 `ExecStartPre=-/usr/local/bin/gemini-rdp-certgen`，**故意不建 enable 链接** → 刷完 3389 不监听；`sudo gemini-rdp on` 才开（本机无防火墙、初始密码 gemini，默认开等于把机器交给局域网） |
| 输入法（KDE / NextKDE，两者都跑 KWin） | `rootfs/desktop-configs/{kde,nextkde}/kwinrc` + `rootfs/desktop-configs/{kde,nextkde}/autostart/org.fcitx.Fcitx5.desktop` | Wayland 下 fcitx5 必须由 KWin 以 input-method 协议启动：`kwinrc [Wayland] InputMethod[$e]=<.desktop 绝对路径>`（裸名 `fcitx` 解析不出 Exec），并屏蔽 `/etc/xdg/autostart/org.fcitx.Fcitx5.desktop`（否则它先占住 D-Bus 名，KWin 拉起的实例报 `Is there another fcitx already running?` 直接退出）。判据：`waylandmodule.cpp ... Using Wayland native input method protocol: 1`、`fcitx5-remote -t` 状态在 1/2 间切换 |
| KWallet / `ksecretd` | `scripts/rootfs/desktops/kde.sh` + `rootfs/desktop-configs/kde/kwalletrc` | 自动登录解不开钱包，`ksecretd` 白占 70 MB RSS：`kwalletrc` 关掉、`kde-portals.conf` 的 Secret 行注释、`portals/kwallet.portal` 改名 `.disabled`（只注释那一行不够，门户会回落到它）、mask `plasma-wallet-pam`/`plasma-kwallet-pam`。重启后 `ksecretd` 0 个，used 1316→1279 MB |

## 7b. 宿主机侧的校验/运维工具（`tools/`）

| 脚本 | 作用 |
| --- | --- |
| `tools/fix-rootfs-ownership.sh` | 打包前把 rootfs 树的属主校正成 `root:root`（`/home/*` 与 passwd 里的非 root 用户除外），并从 pacman `mtree` 恢复所有 setuid/setgid 位；校验失败退出 1 |
| `tools/build-libva-v4l2-request.sh` | 交叉编译 libva-v4l2_request（VA-API 后端，六个 MM21 补丁）到 `out-gemini/rootfs/usr/lib/dri/` |
| `tools/check-image-ownership.sh` | 用 `debugfs` 直接读镜像 inode，断言 `empty.sshd/sshd/sudo/su/passwd/mount/shadow/passwd` 的属主与模式 —— 属主错了的镜像刷上去 sshd 必然起不来 |
| `tools/audit-package-permissions.py` | 按 pacman `mtree` 逐条比对 mode/uid/gid：专抓"该带 setuid 却掉了"（`unix_chkpwd` 6755 → 锁屏输密码永远失败就是这一类）和"该是 root 属主却不是"。`--root DIR` 可体检挂载好的镜像，`--only-setid` 给构建当断言；`scripts/72-pack-rootfs.sh` 打包前强制跑它，不过就拒绝出镜像 |
| `tools/gemini-remote.sh` | 走 `gemini-remote-exec`（2222，仅 USB 线侧）的应急命令通道，sshd 坏掉时仍能进设备 |
| `tools/nm-export-wifi.sh` | 主机侧（root）：把家里的 WiFi 档案导到 `~/.pi/agent/.secrets/wifi/`（700/600），构建时以只读挂进容器并去掉 `interface-name`/`bssid`，刷完开机即自动连；PSK 永不进仓库 |
| `tools/gnss-capture/flash-watch.sh` | 盯一个 USB 口等 `0e8d:2000` 自动刷机（口是唯一可靠的机器区分手段）；`flash-gemian.sh --expect-port` 负责拒绝刷错 |
| `tools/fgadc-calib.py` | 主机侧：把 `gemini-fg-log` 的日志做分相统计、容量核验和电流标定（`--ref-ua` 给出建议的 `CURRENT_LSB_NA`） |
| `tools/kb-evdev-dump.py` | 本机调试 | 直接读 `/dev/input/eventN` 的 24 字节 `input_event`，输出 DOWN/UP 与同时按住键数（判幽灵键）；`evtest` 在 stdin=/dev/null 时打印完能力就退出，抓不到事件 |
| `tools/aw9523-i2c-probe.py` | 本机调试 | 绕过内核驱动直读 i2c-6@0x5b 的 AW9523（输入/输出/方向寄存器），按 matrix_keypad 真实顺序逐列驱动验证矩阵电气层，用于分层定位幽灵键 |
| `tools/gnss-analyze.py` | 离线分析 `gemini-gnssd` 的原始帧日志（ident 统计、按 PRN 汇总、`--dump`） |
| `tools/gemini-bootlog-listen.sh` | 接收设备开机推来的诊断日志（6667） |
| `tools/check-manifest.sh` | 本清单与仓库输入的双向核对（`make manifest-check[-rootfs]`） |
| `scripts/72-pack-rootfs.sh` | 把树打成 ext4 镜像 + tar.zst：在**原生 x86_64** 的一次性 alpine 容器（`gemini-packer:latest`）里跑 `fix-rootfs-ownership` + `mke2fs -d` + `tar\|zstd`。同一棵树 qemu 里 371 s、原生 ~85 s；不需要宿主 sudo。`scripts/71-repack-rootfs.sh` 只是 `exec` 它 |
| `out-gemini/cache/rootfs-base-<flavour>.tar.zst`（+ `.meta`） | 增量构建（`make rootfs-<flavour> REUSE=1`）的起点：全量构建的成品树存档，`.meta` 里是 `KVER + desktops/*.sh + build.sh + lib.sh` 的 sha256，对不上就强制全量 |

## 7c. overlay 里的 systemd drop-in / D-Bus 服务覆盖

`rootfs/overlay-linux-gemini/` 是被 `cp -a /overlay/. "$ROOT/"` **整棵树**拷进镜像的，
所以放在这里的东西不需要任何构建脚本配合。但恰恰因为"什么都不用做"，以前加过
drop-in 却因为宿主机上父目录不存在而**根本没生成**（2026-11-07 的
`systemd-udev-settle.service.d/`），或者生成了却没人核对它在镜像里。下列文件现在由
`tools/check-manifest.sh` 的 `cfg` 类别双向核对（仓库里存在 + 已构建的 rootfs 里存在）。

| 路径（相对 overlay） | 作用 |
| --- | --- |
| `etc/systemd/system/NetworkManager.service.d/10-gemini-wifi.conf` | 只 `Wants=gemini-wifi.service`，**不能写 `After=`**：写了就把 WiFi 固件（~1.6 s）串到 NM（~0.8 s）前面，直接落在 multi-user 关键路径上（2026-11-07 实测 -1.7 s） |
| `etc/systemd/system/systemd-udev-settle.service.d/50-only-firstboot.conf` | `ConditionPathExists=!/var/lib/gemini/firstboot-resize.done` —— 首启扩容之后再没人需要 udev-settle，省 ~1 s |
| `etc/systemd/system/getty@.service.d/10-keep-boot-logo.conf` | 控制台不因 getty 启动而滚屏（保留开机信息） |
| `etc/systemd/system/sshd.service.d/10-gemini-diagnostics.conf` | sshd 的诊断参数（日志级别/存活） |
| `etc/systemd/system/fstrim.timer.d/50-gemini.conf` | `Persistent=false`：首启不再补做全盘 trim（省 18 s） |
| `etc/ssh/sshd_config.d/10-gemini-password-login.conf` | 允许密码登录（出厂镜像没有用户的 authorized_keys，不打开就连不进去；`PasswordAuthentication yes`） |
| `etc/ssh/sshd_config.d/20-gemini-locale.conf` | `SetEnv LANG=zh_CN.UTF-8`：ssh 会话默认是 `LANG=C`，Qt 程序会报 "Detected locale C ... switched to C.UTF-8"，中文也乱码 |
| `etc/systemd/user/plasma-plasmashell.service.d/50-gemini-logging.conf` | 只对 plasmashell 关掉 `qt.sql.qsqlquery` 的 warning：Plasma 6.8.2 启动时查 kactivitymanagerd 的“最近使用”数据库，表为空会打 24 条 `QSqlQuery::value: not positioned on a valid record`（上游噪音） |
| `usr/share/libalpm/hooks/90-gemini-image-patches.hook` | pacman `PostTransaction` 钩子（`Target = xkeyboard-config / plasma-workspace / kwallet`）：升级完自动跑 `gemini-image-patches --quiet`，把被覆盖的三处包内补丁重打回去。**新增"改动包内文件"的调整时，除了加补丁逻辑，也要把包名加到这个 Target 列表** |
| `usr/share/dbus-1/services/org.kde.KSplash.service`（由 `gemini-image-patches` 改写，不是 overlay 文件） | 把 `plasma-workspace` 的 `org.kde.KSplash`（= `plasma_waitforname`）的 `Exec` 换成 `/bin/true`：镜像不开机动画（`ksplashrc Engine=none`），没人认领这个名字，原来每次开机要干等 60 s 才超时失败。2026-11-08 深夜从“放一个同名用户级覆盖文件”改成“直接改包内文件 + pacman 钩子重打”，因为两个同名服务文件会让 dbus-broker 打一条 error 级的 duplicate name |

另外两项 overlay 负载不受 `cfg` 核对（不是 drop-in），但必须存在：

| 路径（相对 overlay） | 作用 |
| --- | --- |
| `usr/local/bin/gemini-powermenu` | 会话菜单（**不绑定按键**，手动运行）：挑**真的在监听**的 wayland socket、清掉卡住的 `plasma-shutdown`、用 `qml6` 起自己的 QML 菜单，按退出码执行关机/重启/注销。电源键仍是 `power = timeout(esc, 1000, power)` |
| `usr/share/gemini/powermenu.qml` | 上面那个菜单的界面（`关��/重启/注销/取消`，支持触屏 + 方向键/回车/Esc） |
| `tools/fm/fmtools/{fm,fmscan}.c` + `tools/fm/gemini-fm-audio.c` | FM 工具：构建时用镜像里的 gcc 编成 `/usr/local/bin/{fm,fmscan,gemini-fm-audio}`（fmtools 是上游 GPL-2+ 原样 vendored；音频桥是本仓库代码） |
| `tools/device/gemini-lid-state.c` / `gemini-input-activity.c` | 设备侧小工具（原来都是 python3，解释器启动 103 ms）：构建时用镜像里的 gcc 编成 `/usr/local/bin/{gemini-lid-state,gemini-input-activity}`。只碰 `EVIOCGSW`/`select`/`read`，启动 <2 ms（lid-state 含 fork 约 27 ms vs python 的 161 ms） |
| `tools/gen-audio-route-states.py` | **开发机用**（不入镜像）：从 `alsactl store` 全量快照裁剪出 `etc/gemini/audio/route-*.state`（只含 `gemini-audio` 负责的控件，不会冲掉用户/PipeWire 调的音量）；换了内核/控件后重跑一次并 review diff |
| `tools/fm/gemini-radio-skins.py` | 皮肤定义（界面显示与功能分离：11 套皮肤 + 分区颜色/透明度 + 背景模式），构建时装到 `/usr/local/bin/gemini-radio-skins.py` |
| `tools/fm/layout-preview.py` | **开发机用**（不入镜像）：假调谐器 + Xvfb 离屏渲染 `gemini-radio` 的排版，抓图并打印每个模块的分配区域；调界面用 |
| `tools/fm/gemini-radio.py` + `tools/fm/gemini-radio.desktop` | FM 图形界面（python3 + GTK3，装成 `/usr/local/bin/gemini-radio` 与 `/usr/share/applications/gemini-radio.desktop`；启动时自动拉起 gemini-fm-audio） |

## 8. 机器可读清单
`tools/check-manifest.sh`（`make manifest-check` / `make manifest-check-rootfs`）解析下面这段：`cmd` = overlay 里的命令，`unit` = 单元文件，
`patch` = `patches/kernel/` 里的补丁，`cfg` = 必须随镜像一起进设备的 overlay 配置（drop-in / D-Bus 服务覆盖），
`cbuild` = **构建时用镜像里的 gcc 编出来的 C 工具**（`<命令名> <tools/ 下的源码>`）：它们在 overlay 里没有文件，
所以不能登记成 `cmd`，但必须能被查——2026-11-08 就有 FM 工具因为 qemu 下 `collect2` 崩溃而静默缺失，只有镜像侧检查能抓到。

<!-- MANIFEST-BEGIN (machine readable; tools/check-manifest.sh parses this) -->

cfg etc/systemd/system/NetworkManager.service.d/10-gemini-wifi.conf
cfg etc/systemd/user/plasma-plasmashell.service.d/50-gemini-logging.conf
cfg etc/systemd/system/getty@.service.d/10-keep-boot-logo.conf
cfg etc/systemd/system/sshd.service.d/10-gemini-diagnostics.conf
cfg etc/systemd/system/fstrim.timer.d/50-gemini.conf
cfg etc/systemd/system/fstrim.service.d/50-gemini.conf
cfg etc/wireplumber/wireplumber.conf.d/52-gemini-btcvsd.conf
cfg etc/systemd/system/systemd-udev-settle.service.d/50-only-firstboot.conf
cfg etc/systemd/system/systemd-logind.service.d/50-gemini-no-watchdog.conf
cfg etc/systemd/system/systemd-journald.service.d/50-gemini-no-watchdog.conf
cfg etc/systemd/system/systemd-udevd.service.d/50-gemini-no-watchdog.conf
cfg etc/systemd/system/systemd-timesyncd.service.d/50-gemini-no-watchdog.conf
cfg etc/systemd/system/systemd-resolved.service.d/50-gemini-no-watchdog.conf
cfg etc/ssh/sshd_config.d/10-gemini-password-login.conf
cfg etc/ssh/sshd_config.d/20-gemini-locale.conf
cfg usr/share/libalpm/hooks/90-gemini-image-patches.hook
cfg etc/systemd/user/plasma-plasmashell.service.d/55-malloc.conf
cfg etc/systemd/user/plasma-kwin_wayland.service.d/55-malloc.conf
cfg etc/systemd/user/plasma-kded6.service.d/55-malloc.conf
cfg etc/sysctl.d/60-gemini-zram.conf
cfg etc/environment.d/60-gemini-malloc.conf
cfg etc/environment.d/50-gemini-codecs.conf
cfg etc/gemini/sd-speed.conf
cfg etc/gemini/tfcard.conf
cfg etc/udev/rules.d/72-gemini-tfcard.rules
cfg etc/gemini/suspend.conf
cfg etc/gemini/battery-profile
cfg etc/gemini/charge-guard.conf
cfg etc/modules-load.d/gemini-usb-type.conf
cfg etc/modules-load.d/gemini-gate-unused.conf
cfg etc/gemini/completion-hide
cfg etc/gemini/lid-power.conf
cfg etc/gemini/wifi-recover.conf
cfg etc/gemini/idle-dim.conf
cfg etc/gemini/audio/route-speaker.state
cfg etc/gemini/audio/route-headphone.state
cfg etc/gemini/audio/route-antenna.state
cfg etc/gemini/audio/route-antenna-nospk.state
cfg etc/gemini/audio/antenna-off.state
cfg etc/gemini/audio/route-capture.state
unit gemini-idle-dim.service
cmd gemini-a72-online
cmd gemini-audio
cmd gemini-audio-jack
cmd gemini-audit
cmd gemini-battery
cmd gemini-brightness
cmd gemini-battery-profile
cmd gemini-camera
cmd gemini-charge-guard
cmd gemini-bootlog-push
cmd gemini-boot-boost
cmd gemini-remote-exec
cmd gemini-build-module
cmd gemini-bt
cmd gemini-config
cmd gemini-cpufreq
cmd gemini-display-daemon
cmd gemini-display-scale
cmd gemini-dvfsp-late-probe
cmd gemini-fg-log
cmd gemini-firstboot-resize
cmd gemini-flash-boot
cmd gemini-forward-early-log
cmd gemini-gnss
cmd gemini-gnssd
cmd gemini-gnss-nmea
cmd gemini-gnss-tray
cmd gemini-gpu-freq
cmd gemini-health
cmd gemini-image-patches
cmd gemini-fm-tray
cmd gemini-sd-speed
cmd gemini-tfcard
cmd gemini-suspend
cmd gemini-deep-suspend
cmd gemini-mem-tune
cmd gemini-info
cmd gemini-kde-rotation
cmd gemini-keymap
cmd gemini-kos-wait
cmd gemini-libs-preload
cmd gemini-loglevel
cmd gemini-nextkde
cmd gemini-output-rotate
cmd gemini-powermenu
cmd gemini-pstore-forward
cmd gemini-scale-guard
cmd gemini-screenshot
cmd gemini-session-guard
cmd gemini-session-type
cmd gemini-time-sync
cmd gemini-touchpad-check
cmd gemini-rdp
cmd gemini-lid-power
cmd gemini-lid-watch
cmd gemini-rdp-certgen
cmd gemini-swapfile
cmd gemini-usb-gateway
cmd gemini-wifi-bestap
cmd gemini-wifi-power
cmd gemini-wifi-recover
cmd gemini-wifi-watch
cmd gemini-display-watch
cmd gemini-display-wake
cmd gemini-idle-dim
cbuild gemini-lid-state tools/device/gemini-lid-state.c
cbuild gemini-input-activity tools/device/gemini-input-activity.c
cmd gemini-vdec
cmd gemini-wifi-start
cmd gemini-fstrim
cmd gemini-usb-addr
cmd gemini-wifi-mac
unit cpufreq-dt-order.timer
unit gemini-wifi-watch.service
unit gemini-wifi-watch.timer
unit gemini-a72-online.service
unit gemini-audio-route.service
unit gemini-battery-profile.service
unit gemini-charge-guard.service
unit gemini-bootlog-push.service
unit gemini-remote-exec.socket
unit gemini-remote-exec@.service
unit gemini-boot-boost.service
unit gemini-sd-speed.service
unit gemini-sd-speed.timer
unit gemini-tfcard-mount.service
unit gemini-tfcard-umount.service
unit gemini-suspend-guard.service
unit gemini-mem-tune.service
unit gemini-mem-tune.timer
unit gemini-bt-load.service
unit gemini-bt-load.timer
unit gemini-config-apply.service
unit gemini-cpufreq.service
unit gemini-cpufreq.timer
unit gemini-devfreq-tune.service
unit gemini-dvfsp-late-probe.service
unit gemini-dvfsp-late-probe.timer
unit gemini-early-log-forward.service
unit gemini-fg-log.service
unit gemini-firstboot-resize.service
unit gemini-gnss-nmea.service
unit gemini-gnss.service

### GPS（CONSYS/BORA DSP）的数据面与托盘图标（2026-11-07）

* `gemini-gnss.service` = `Type=simple` 跑 `/usr/local/bin/gemini-gnssd`；`ConditionPathExists=/dev/gnss0`。
* **DSP 镜像不在仓库里**（厂商固件）：构建时如果 `~/gemini-gnss/dsp-image.bin`
  （或 `$GNSS_IMAGE`）存在且 sha256 = `898a5cca…`（61440 字节），`scripts/rootfs/build.sh`
  会烤进 `/etc/gemini/gnss/dsp-image.bin`；设备上也可以
  `sudo gemini-gnss provision <你的厂商 libmnl.so>` 自己配。
* 默认**关**：`/etc/gemini-config/state.conf` 里 `gnss=1`（0=开/1=关，和其它开关一致）。
* 托盘图标：`/usr/share/icons/hicolor/scalable/apps/gemini-gnss.svg`（**十字准星**：开=跟随面板前景色，关=灰色；
  同目录 `gemini-gnss-off.svg`）；`gemini-gnss-tray` 自己把 SVG 渲成 ARGB pixmap
  再上色，并以 `IconName=""` + `IconPixmap` 交给 Plasma（IconName 非空时 Plasma 会忽略 pixmap）。
* 权限：`/etc/polkit-1/rules.d/49-gemini-gnss.rules` 只放行 wheel 组对
  `gemini-gnss.service` 的 **manage-units**（start/stop）。enable/disable 需要
  manage-unit-files，polkit 默认拒 → 托盘因此只用 start/stop，开机是否自启看 `state.conf`。
* 自启动：`rootfs/desktop-configs/kde/autostart/gemini-gnss-tray.desktop`。
unit gemini-gpu-freq.service
unit gemini-nextkde-install.service
unit gemini-pstore-forward.service
unit gemini-quiet-console.service
unit gemini-session-guard.service
unit gemini-session-guard.timer
unit gemini-time-sync.service
unit gemini-lid-power.service
unit gemini-swapfile.service
unit gemini-time-sync.timer
unit gemini-usb-gateway.service
unit gemini-touchpad.service
unit gemini-verbose-on-shutdown.service
unit gemini-wifi-bestap.service
unit gemini-wifi-mac.service
unit gemini-wifi-bestap.timer
unit gemini-wifi.service
unit gemini-usb-addr.service
unit gemini-usb-addr.timer
patch 0001-clk-mediatek-mt6797-infracfg-reset.patch
patch 0001-netconsole-move-outside-net-core.patch
patch 0002-mt6797-wifi-accept-multi-akm-sta-rsn.patch
patch 0003-mt6797-wifi-wpa-supplicant-2.12-assoc-ies.patch
patch 0004-mt6797-dvfsp-do-not-block-probe-on-late-sample.patch
patch 0005-i2c6-defer-until-dvfsp-ready.patch
patch 0006-gemini-dts-register-drm-at-boot-for-the-logo.patch
patch 0007-defer-cpu-clock-and-sram-probe-until-handoff-ready.patch
patch 0008-mt6797-wifi-report-signal-from-data-frames.patch
patch 0009-afe-register-one-component-with-dais.patch
patch 0010-mt6797-wifi-accept-5ghz-beacons-with-ds-params.patch
patch 0011-mt6797-wifi-rx-continuation.patch
patch 0012-mt6797-wifi-wmm-ht-aggregation.patch
patch 0013-panel-add-the-gemini-ssd2092-lcm-variant.patch
patch 0014-mtk-dsi-restart-the-video-stream-once-after-enable.patch
patch 0015-console-add-terminus-12x24-as-a-built-in-font.patch
patch 0017-touch-add-solomon-ssd20xx-for-the-ssd2092-lcm.patch
patch 0018-dts-disable-the-accelerometer-keep-a-fixed-landscape.patch
patch 0019-dts-disable-the-ambient-light-sensor.patch
patch 0020-dts-emmc-use-ddr52-hs200-instead-of-high-speed.patch
patch 0021-dts-give-the-cpu-clusters-their-real-capacity.patch
patch 0022-touch-skip-the-absent-touch-controller.patch
patch 0023-dts-microsd-run-at-sd-high-speed.patch
patch 0024-mmc-mtk-sd-board-sampling-setup-and-tuning-knob.patch
patch 0025-dts-emmc-run-in-hs400-with-the-data-strobe-pin.patch
patch 0026-dts-complete-the-microsd-pad-setup.patch
patch 0027-power-battery-health-and-charger-restart.patch
patch 0028-afe-do-not-advertise-s32-capture.patch
patch 0029-afe-do-not-advertise-s32-playback.patch
patch 0030-mtk-jpeg-finish-m2m-drain.patch
patch 0031-dts-keep-sensors-enabled-for-userspace.patch
patch 0032-dts-give-the-unmapped-matrix-cells-key-esc.patch
patch 0033-mt6797-wifi-cqm-roaming.patch
patch 0034-pstore-checkpoint-at-notice-level.patch
patch 0035-asoc-unrouted-fe-probe-is-not-an-error.patch
patch 0036-power-fgadc-robust-samples.patch
patch 0037-power-fgadc-current-scale.patch
patch 0038-pmdomain-admit-a-365mhz-gpu-point-for-the-hw9-bin.patch
patch 0039-power-fgadc-bound-ir-correction.patch
patch 0040-gnss-keep-a-wmt-transaction-alive-and-enable-the-gps.patch
patch 0041-gnss-give-the-receiver-its-shared-emi-window.patch
patch 0042-gnss-emi-window-module-params.patch
patch 0043-wifi-mt6797-mac-override-param.patch
patch 0044-power-gauge-ignore-charger-adc-zero.patch
patch 0045-power-charger-log-empty-adc.patch
patch 0046-power-publish-filtered-current.patch
patch 0047-power-clamp-input-current-to-port-type.patch
patch 0048-power-sdp-default-1p5a.patch
patch 0049-power-allow-a-bigger-ir-correction.patch
patch 0050-power-select-the-installed-cell-chemistry.patch
patch 0051-power-give-the-gauge-the-current-direction.patch
patch 0061-power-charge-from-a-2A-source.patch
patch 0065-input-matrix-keypad-adaptive-poll.patch
patch 0066-ASoC-mediatek-mt6797-give-headphones-their-own-sink.patch
patch 0067-ASoC-mediatek-mt6797-let-UL2-record-the-CONSYS-I2S-input.patch
patch 0068-clk-mediatek-mt6797-dont-register-clk13m-twice.patch
patch 0069-mmc-mtk-sd-let-userspace-cap-the-sd-slot-speed.patch
patch 0070-ASoC-mt6351-add-antenna-mode-jack-ignore.patch
patch 0062-drm-mediatek-mt6797-small-framebuffer.patch
patch 0063-input-matrix-keypad-poll-override.patch
patch 0052-arm64-dts-mediatek-mt6797-describe-cpu-pmu.patch
patch 0053-pinctrl-mediatek-mt6797-describe-msdc1-pad-fields.patch
patch 0054-pinctrl-aw9523-no-default-irq-trigger.patch
patch 0055-soc-mediatek-mt6797-consys-let-the-FM-receiver-use-the-STP-link.patch
patch 0056-media-radio-add-the-MT6797-CONSYS-FM-receiver.patch
patch 0057-ASoC-mediatek-mt6797-add-the-CONSYS-I2S-input-and-FM-path.patch
patch 0058-media-mediatek-add-the-MT6797-sensor-interface.patch
patch 0059-media-i2c-hi556-stream-at-24-MHz.patch
patch 0060-arm64-dts-mediatek-mt6797-describe-the-sensor-interface.patch
patch 0064-ASoC-mediatek-mt6797-allow-speakers-with-headphones.patch
patch 0071-ASoC-mediatek-mt6797-keep-open-streams-across-system-suspend.patch
patch 0073-iio-adc-mt6359-auxadc-add-the-MT6351-channels.patch
patch 0074-dt-bindings-iio-adc-add-the-MT6351-AUXADC-channels.patch
patch 0075-dt-bindings-iio-adc-mt6359-auxadc-allow-the-MT6351.patch
patch 0076-mfd-mt6397-add-the-MT6351-AUXADC-and-fuel-gauge-cells.patch
patch 0077-power-supply-add-the-MT6351-fuel-gauge-from-mainline.patch
patch 0078-ASoC-mt6797-suspend-the-sound-card-with-the-system.patch
patch 0079-ASoC-mt6797-describe-the-memif-HD-alignment.patch
patch 0080-ASoC-aw8738-add-the-AW8736-compatible.patch
patch 0081-drm-panel-nt36672e-declare-8-bpc-so-the-dither-stays.patch
patch 0082-Input-matrix_keypad-one-array-read-and-the-ghost-filter.patch
patch 0082-dt-bindings-input-document-needs-ghost-filter.patch
patch 0083-mmc-mtk-sd-power-the-card-off-for-real.patch
patch 0084-usb-mtu3-let-a-suspended-bus-suspend-the-system.patch
patch 0085-usb-musb-and-phy-small-MT6797-USB-hygiene.patch
patch 0086-ASoC-mediatek-add-the-MT6797-Bluetooth-voice-path.patch
patch 0087-usb-typec-fusb301-lock-and-stop-the-status-reader.patch
patch 0088-gnss-boot-the-MT6797-DSP-from-its-firmware-file.patch
patch 0089-mmc-core-start-each-request-in-multi-block-mode.patch
patch 0090-PM-EM-retry-the-capacity-update-only-for-CPUs-with-a-perf-domain.patch
patch 0091-mfd-mt6397-give-the-MT6351-fuel-gauge-the-charger-detect-irq.patch
patch 0092-power-supply-add-MT6351-BC1.1-USB-charger-type-detection.patch
patch 0093-power-supply-mt6351-usb-type-detect-at-the-charger-detect-irq.patch
patch 0095-clk-mediatek-mt6797-power-VDECSYS-through-runtime-PM.patch
patch 0097-media-mediatek-add-the-MT6797-stateless-video-decoder.patch
patch 0098-soc-mediatek-add-the-MT6797-VDEC-bring-up-probes.patch
patch 0099-pmdomain-mediatek-do-not-adopt-the-loader-VDEC-power-state.patch
patch 0100-soc-mediatek-gate-the-MT6797-infra-clocks-nothing-uses.patch
patch 0101-wifi-mt6797-keep-the-firmware-restart-out-of-the-suspend-window.patch
patch 0102-pmdomain-mediatek-give-the-MT6797-AUDIO-domain-its-bus-clock.patch
patch 0103-drm-mediatek-retry-a-DSI-command-after-re-arming-the-PHY-lanes.patch
patch 0104-media-i2c-hi556-add-white-balance-and-flip-controls.patch
patch 0105-wifi-mt6797-refuse-scans-right-after-resume.patch
patch 0106-media-mt6797-vdec-allow-overriding-the-clock-rate.patch
patch 0107-soc-mediatek-add-MT6797-SPM-mem-suspend.patch
patch 0108-watchdog-mtk_wdt-let-suspend_keep_running-be-toggled.patch
patch 0109-wifi-mt6797-quiesce-scan-join-before-suspend.patch
patch 0110-devfreq-mt6797-cci-ignore-policy-removal-while-suspended.patch
patch 0111-soc-mediatek-mt6797-spm-sleep-add-stop-at-debug.patch
patch 0112-soc-mediatek-allow-a-controlled-EMI-MPU-reclaim.patch
patch 0113-media-mediatek-seninf-negotiate-formats-with-the-sensor.patch
patch 0114-thermal-mediatek-filter-the-zone-garbage-samples.patch
patch 0115-dts-mediatek-mt6797-leave-the-a72-pmu-disabled.patch

<!-- MANIFEST-END -->

### 构建进度（每 3 秒刷新）

`scripts/lib-progress.sh` 的 `beat_start` 每 **3 秒**刷一次进度（`PROGRESS_BEAT_SEC` 可改）：
终端里用 `\r` 原地刷新一行，重定向到日志时每 3 秒一行。一行里带：
总耗时、当前阶段（容器内是 `[n/11] 阶段名`）、该阶段已用时、可选提示
（装包阶段数已装包数、mke2fs/zstd 阶段数树大小）、`/proc/loadavg` 和可用内存。
外层包住整个 arm64 容器的心跳用步长 5（每 15 秒一行），避免和容器内那层双倍刷屏。
自测：`PROGRESS_BEAT_SEC=3 bash -c 'source scripts/lib-progress.sh; stage_total 2; stage 演示 1; beat_start 心跳 "echo 42 个包"; sleep 8; beat_stop'`
