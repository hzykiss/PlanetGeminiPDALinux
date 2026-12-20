# 构建清单（BUILD MANIFEST）

> **规矩：往构建里加任何东西（脚本、单元、软件包、字体、桌面配置、内核补丁），
> 必须同时更新本文件，然后跑 `tools/check-manifest.sh` 核对。**
> 这份表是"镜像里到底应该有什么"的唯一权威，专门对付 2026-11-05 那种
> "改了源码但镜像没重建 / 默认值没打开"的静默缺失。

## 1. 内核（`sources/linux-gemini` 移植树 + 权威 DTS）
| 类别 | 内容 |
| --- | --- |
| **内核源码树** | `sources/linux-gemini` = **mainline stable v7.3.10**（gregkh 标签；本地 vanilla 提交 `8d80ca1f3712`，tarball sha256 `42d0e97a7573…`）+ linux-gemini 7.2.9 的 Gemini 支持（2026-11-16 移植到 7.3.4，2026-11-19 滚到 7.3.5，2026-11-24 滚到 7.3.6，2026-12-20 滚到 7.3.10；`config.env` 的 `GEMINI_KERNEL_BASE`/`_BASE_SHA`）。树里有自己的 git 历史，**55 个提交**在 v7.3.10 之上（52 个 Gemini 提交 + ixoo 1055/1040/1038）。**版本名默认 `7.3.10-gemini`（不带提交号）**，`KERNEL_LOCALVERSION_SHA=1` 才变成 `7.3.10-gemini-g<sha12>`（`20-prepare` 写 `CONFIG_LOCALVERSION`，`kernel_scm_rev()` 取 HEAD 或 `GEMINI_KERNEL_SHA`）；提交号无论哪种模式都写到 `$OUT_DIR/kernel-source-sha.txt`，`make status` 会列。默认不带是为了让改内核不改变 `/usr/lib/modules/<KVER>`，从而不必反复全量构建/重装模块 |
| 补丁 | **已不适用**：本工程的内核改动全部并入 `sources/linux-gemini` 移植树（带 git 历史，版本名默认只见 `-gemini`，提交号看 `out-gemini/kernel-source-sha.txt`）；7.2.9 时代的 113 个补丁归档在 `patches/kernel-archive/`，当前一代的 55 个补丁（**自包含**，含整份 delta）在 `patches/kernel-7.3.10/`，上一代在 `patches/kernel-7.3.6/`，更早在 `patches/kernel-7.3.5/`、`patches/kernel-7.3.4/`，配方见 `docs/KERNEL-7.3.10-PORT-CN.md`。`scripts/20-prepare-kernel-gemini.sh` 现在只做 DT 交付/去重/配置与断言 |
| 板级 DT | `patches/dts/mt6797-gemini-pda-linux-gemini.dts` 唯一权威，打完补丁覆盖进内核树 |
| **Release 变体** | `make bootimg-gemini-release` → `out-gemini/gemini-boot-release.img` + `out-gemini/modules-release/`，版本名 **`-rel`** 后缀（`/usr/lib/modules` 下另一个目录，两版共存）。配置来自 `patches/config/gemini-release.fragment`（`RELEASE=1` 时由 `scripts/20` 叠加）：关 `FTRACE`/`FUNCTION_TRACER`/`FUNCTION_GRAPH_TRACER`/`DYNAMIC_DEBUG`/`KALLSYMS_ALL`，**保留** `DEBUG_FS`/`MAGIC_SYSRQ`/`PANIC_ON_OOPS`/`PSTORE_*`/`DEBUG_BUGVERBOSE`。体积：`Image.gz` 9.8→7.8 MiB、boot 镜像 11.0→8.6 MiB、`kallsyms` 135k→53k（启动时间无变化） |

> **用 release 内核出 rootfs**：`scripts/60-rootfs.sh` 的 KVER 取自 `out-gemini/kernel-release.txt`，
> 而容器里只挂 `/out`、只认 `/out/modules`。所以只建了 release 变体时，要临时造这几样
> （建完还原，否则以后 `make kernel-gemini` 会写进 release 目录）：
>
> ```bash
> cd out-gemini
> cp -n kernel-release.txt kernel-release.txt.debug
> cp kernel-version-release.txt kernel-release.txt        # KVER 换成 -rel
> mv modules modules-debug; ln -s modules-release modules
> mv kernel  kernel-debug;  ln -s kernel-release  kernel
> cd .. && DESKTOP=kde MODULES_DIR=out-gemini/modules-release RELEASE=1 \
>   OUT_DIR=out-gemini CACHE_DIR=out-gemini/cache OVERLAY_DIR=rootfs/overlay-linux-gemini \
>   ROOTFS_DIR=out-gemini/rootfs bash scripts/60-rootfs.sh
> ```
>
> 忘了造 `modules` 链接的报错是 `cp: cannot stat '/out/modules/lib/modules/7.3.6-gemini-...-rel'`，
> 构建会在 [3/11] overlay 阶段直接退出（2026-11-23 实测踩过一次）。
| **模块**补丁 | 0033 wifi CQM、0041 GNSS EMI、0042 EMI 窗口开关、0027 bq25890、0044 电量计的 ADC=0/3.0V 下限 → 改了必须重跑 `make bootimg-gemini` |
| **内建**补丁 | 0035 ASoC、0038 mtk-scpsys、0040 mtk-wmt → 随 Image 走 |

## 2. 命令（`rootfs/overlay-linux-gemini/usr/local/bin/`，38 个）
| 命令 | 作用 |
| --- | --- |
| `gemini-config` | 主设置工具（whiptail TUI + `nonint` 接口） |
| `gemini-info` / `gemini-health` / `gemini-audit` / `gemini-battery` | 状态/体检 |
| `gemini-cpufreq` / `gemini-gpu-freq` / `gemini-a72-online` / `gemini-dvfsp-late-probe` / `gemini-fg-log` | 频率、A72 上电、电池采样 |
| `gemini-output-rotate` / `gemini-display-scale` / `gemini-display-daemon` / `gemini-kde-rotation` / `gemini-brightness` / `gemini-scale-guard` / `gemini-screenshot` | 显示与截图 |
| `gemini-niri-display` | **niri 专属**（2026-12-15）：守住屏幕方向。DMS 的显示/缩放设置会把 niri 报出的最终变换（已含 DT panel rotation 的 90°）当用户设置写回 IPC，每改一次缩放就多转 90°（实测 180°、720x1440）；脚本只盯 `DSI-1` 的 transform，不是 `90° counter-clockwise` 就 `niri msg output DSI-1 transform normal`，scale/mode 不动。用户单元 `gemini-niri-display.service`（`scripts/rootfs/desktops/niri.sh` 写 `/etc/systemd/user/` + wants 链到 `graphical-session.target`） |
| `gemini-wifi-start` / `gemini-wifi-bestap` / `gemini-wifi-power` / `gemini-wifi-recover` / `gemini-bt` / `gemini-usb-gateway` | 网络（`gemini-wifi-recover`：唤醒/开盖后把被 CONSYS 摘掉的 wlan0 逐级救回来，`--status` 只看现状，配置 `/etc/gemini/wifi-recover.conf`） |
| `gemini-fstrim` | `fstrim.service` 的包装：开机头 10 分钟内触发就推迟 15 分钟（这块板 RTC 每次开机都是出厂时间，`gemini-time-sync` 一跳时间就把本周的 trim 顶到"刚刚过去"，eMMC 上要跑 18 s，正好和桌面启动抢 I/O） |
| `gemini-usb-addr` | RNDIS 网卡 `usb0` 的 IPv4 看门狗（`apply`/`status`）：地址平时只在 initramfs 里配一次，USB 重新枚举（拔插线、s2idle 后 fusb301 重探测）后就会丢，丢了主机就 ssh 不进来；由 `gemini-usb-addr.timer` 每 20 s 检查一次，按 eMMC 序列号补回 10.15.19.82 / 10.15.20.83 |
| `gemini-usb-mac` | 按 eMMC 序列号给 USB RNDIS gadget 派生**每台不同**的 MAC / USB 序列号（`dev_addr=02:0a:<序列号>`、`host_addr=02:0b:<序列号>`），写 `/etc/modprobe.d/10-gemini-usb-gadget.conf` 并加载 `g_ether`；原因：`g_ether.*` 原来写死在 `CONFIG_CMDLINE` 里，两台机器 MAC 相同、宿主机分不清两个 gadget 口。由 `gemini-usb-mac.service`（`basic.target.wants`）在开机早期执行，`gemini-usb-mac status|show` 可查 |
| `gemini-wifi-mac` | 钉死 WiFi 站地址（固件每次开机给随机 MAC → DHCP 每次发新 IP），由 `gemini-wifi-mac.service` 在 `gemini-wifi.service` 之前执行 |
| `gemini-audio` / `gemini-keymap` / `gemini-touchpad-check` / `gemini-powermenu` | 音频/键盘/触摸/电源菜单。`gemini-audio` 的路由是**一次 `alsactl restore -f /etc/gemini/audio/route-*.state`**（20-50 ms），不再逐条 `amixer cset`（20+ 个 fork，140-210 ms）；`status` 用一次 `amixer contents` + awk（780 → 73 ms），另有 `verify [auto\|speaker\|headphone]` 读回控件自检。**路由前后会保住用户音量**：state 文件里带 `Headphone/Lineout Volume` 这类增益控件，本机 sink 走硬件音量，重设后 PipeWire 读成 100%（实测 0.40 → 1.00），所以 `apply_state` 前后用 `wpctl get/set-volume` 接一下；拿不到用户会话就跳过 |
| `gemini-swapfile` | 兜底 swapfile（默认 4 GiB，优先级 10，低于 zram）：zram 只有 ~1.8 GB 且本身占内存，yay 本地编译 C++ 包时链接阶段会 OOM。首次开机长完 rootfs 后由 `gemini-swapfile.service` 创建并启用；`/etc/gemini/no-swapfile` 关闭，`GEMINI_SWAP_MB` 改大小 |
| `gemini-rdp` | 开/关 Gemini 上的 RDP 服务端（krdp）：`on` / `off` / `status`（默认）。**默认是关的**：镜像不建 enable 链接、`krdpserverrc` 里 `Autostart=false`，要远程桌面得显式 `sudo gemini-rdp on`；开起来后 Windows mstsc / `xfreerdp3` 能连当前已登录的 KDE 会话；客户端必须关 NLA（krdp 不支持 CredSSP）。⚠️ 本机无防火墙、密码是系统口令（初始 `gemini`），只在可信网络里开 |
| `gemini-rdp-certgen` | 给 krdp 生成自签 TLS 证书（`~/.local/share/krdpserver/krdp.{crt,key}`，幂等）。krdpserver **自己不会生成**，缺证书会直接退出；由用户单元的 `ExecStartPre=-` 和 `gemini-rdp on` 调用 |
| `gemini-lid-power` | 合盖处理本体：`closed`（锁键盘→记住亮度→写 0→默认进 s2idle 循环）、`opened`（恢复亮度/键盘/WiFi）、`restore`（救生定时器，先确认盖子真开着）、`status`、`test [秒]`、`toggle`。每次合盖 arm 一个 `MAX_DARK_SEC`（默认 900 s）的救生定时器；无记录亮度时用持久化的上次亮度兜底。**深省电（ECO/GPU/大核/WiFi/蓝牙）2026-11-12 已删除** |
| `gemini-lid-state` | **C（`tools/device/gemini-lid-state.c`，构建时编译）**：打印盖子**当前真实状态**（`open`/`closed`/`unknown`，`EVIOCGSW` 读 `SW_LID`，不等事件）：`gemini-lid-state [-q]`。给 `gemini-lid-power` 的救生定时器和休眠循环做判据（合着的盖子绝不能被点亮）；测试可用 `GEMINI_LID_STATE_FAKE=closed\|open` 伪造 |
| `gemini-lid-watch` | 合盖开关守护（python）：读 `SW_LID`（板上是 `gpio-keys`），闭/开时调 `gemini-lid-power`；开机用 `EVIOCGSW` 对账，设备消失或收到 SIGTERM 时也恢复亮度 |
| `gemini-boot-boost`（开机早期钉 performance，底栏画出后 `gemini-cpufreq apply` 交回）|
| `gemini-image-patches` | 重打**会被包升级覆盖**的包内修改：`symbols/us` 四键（xkeyboard-config）、`kde-portals.conf` 的 `Secret=kwallet`（plasma-workspace）、`kwallet.portal` → `.disabled`（kwallet）、`/usr/bin/niri` 里快捷键总览标题（niri）。`--check` 只体检（不合规退出 1，`make manifest-check-rootfs` 会用它核对镜像），`--root DIR` 供构建容器用。由 `90-gemini-image-patches.hook`（pacman PostTransaction）自动调用 |
| `gemini-suspend` | s2idle 休眠：`status` / `check` / `enter [秒]` / `test [秒]` / `verify` / `guard`；三层自恢复（RTC 唤醒 + 31 s 硬件看门狗 + 醒后兜底重启）。醒来还会 `mtu3` 绑回 → **重新探测 fusb301**（不弹它 USB 网卡不回来）→ **补回 usb0 地址**（initramfs 给的那份）。配置 `/etc/gemini/suspend.conf`（`SUSPEND_BOUNCE_FUSB301` / `SUSPEND_FUSB301_DEV`），开机守卫 `gemini-suspend-guard.service` |
| `gemini-fm-tray` | 托盘里的 FM 快捷启动（StatusNotifierItem + dbusmenu）：左键开 `gemini-radio`，右键菜单有 开始/停止播放、静音、频道列表、退出；图标 `usr/share/icons/hicolor/scalable/apps/gemini-fm-{dark,light,off}.svg`。**2026-12-20 起旧的 Python 模块文件已删除**，功能并入 C 版 `gemini-tray`（`tools/device/gemini-tray.c`，构建时编译） |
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
| `gemini-gnss-tray` | 托盘图标（StatusNotifierItem）：点开菜单可开关，并显示**当前卫星数**与**经纬度**。**2026-12-20 起旧的 Python 模块文件已删除**，与 FM 托盘一起并入 C 版 `gemini-tray`（同一进程两条独立 session-bus 连接，SNI 名 `…-<pid>-1/-2`） |
| `gemini-tray` | **托盘合并进程（2026-12-20 起为 C，`tools/device/gemini-tray.c`，cbuild）**：一个 GLib/GIO 主循环 + 两条独立 session-bus 连接，同时跑 FM（bus name `…-<pid>-1`）与 GPS（`…-<pid>-2`）两个 StatusNotifierItem/dbusmenu；不再依赖 python3/GObject。实测 PSS 33 MB → 4.9 MB（RSS 48 MB → 9.9 MB）。`gemini-tray status` 打印版本；旧 `gemini-fm-tray`/`gemini-gnss-tray` Python 文件已从 overlay 删除。图标只用 IconName（FM 按面板明暗 `gemini-fm-dark/light`，GNSS `gemini-gnss`/`-off`），不再生成 IconPixmap |
| `gemini-fg-keep` | **电量计的"计数电量"跨短时间关机保留**（配内核 `counted_charge_uah`，来自 ixoo 0858）：`save` 把关机前的计数电量与时间戳写 `/var/lib/gemini/fg-keep`，`restore` 开机写回去，`status` 只看差多少。这颗电芯 OCV 曲线在 3.74–3.87 V 之间几乎是平的（约 4 mV 一格），带载关机再等一分钟后上电会把 51 % 读成 18 %。三道闸：内核插着充电器拒写（-EBUSY）、上电 OCV 高 10 % 以上拒写（-ESTALE）、我们这边关机超过 `MAX_AGE`（默认 6 h）或时钟明显不对就不恢复。配置 `/etc/gemini/fg-keep.conf`，`/etc/gemini/no-fg-keep` 关闭；`gemini-fg-keep-save.service`（关机/重启前）/ `gemini-fg-keep-restore.service`（**由 `/etc/udev/rules.d/73-gemini-fg-restore.rules` 在 `power_supply battery:add` 时拉起**，脚本自己只兜底等 2 s）/ `gemini-fg-keep-save.timer`（开机 10 min 后、之后每 15 min 存一次，兜住热复位与掉电）。`.done` 里记已处理的时间戳，同一份保存不会被写第二次（第二次会被内核判 `-ESTALE`） |
| `gemini-pkg-cache` | **软件包缓存（eMMC p28「cache」分区，432 MiB）的维护**：`status` / `trim [--quiet] [--headroom]` / `format --yes` / `mount|umount`。p28 是原厂 Android 留下的 cache 分区，我们这套 Linux 本来完全没用；挂到 `/var/cache/pacman/pkg` 后，最近下载的包留着可离线重装/回滚，432 MiB 装不下全部历史（834 包约 1.5–1.8 GB），所以按"最近的最值钱"裁剪：先删非当前安装版本、不够才删当前版本，都从最旧的删起。格式化参数为 432 MiB 这个尺寸挑过（`-b 4096 -m 0 -J size=4 -i 32768`，可用 423 MiB，默认参数只有 395）。三道边界在 `/etc/gemini/pkg-cache.conf`：稳态 340 MiB（≈80 %）、硬上限 390 MiB、事务前至少腾出 220 MiB 给下载。由 `var-cache-pacman-pkg.mount` 挂载、`95-gemini-pkg-cache.hook`（pacman 事务前后）、`gemini-pkg-cache-trim.timer`（每周兜底）驱动；p28 没格式化时 mount 单元被 Condition 跳过，缓存自动退回根分区，不影响开机 |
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
- `niri/autostart/geoclue-demo-agent.desktop`
- `niri/dms/settings.json`（默认 `desktopContextMenu: off`，避免全屏交互层在鼠标移动时重绘）
- `niri/environment.d/90-niri.conf`
- `niri/environment.d/fcitx5.conf`
- `niri/environment.d/locale.conf`
- `niri/fcitx5/profile`
- `niri/kitty/kitty.conf`
- `niri/niri/config.kdl`
- `niri/niri/dms/alttab.kdl`
- `niri/niri/dms/colors.kdl`
- `niri/niri/dms/input.kdl`
- `niri/niri/dms/layout.kdl`
- `niri/niri/dms/windowrules.kdl`
- `niri/niri/dms/wpblur.kdl`
- `shell/zshrc`
- `wallpapers/bigsur.png`
- `wallpapers/catppuccin-mocha.png`
- `wallpapers/gemini-cosmos.png`（已裁掉原图顶部灰色横条）
- `wallpapers/gemini-niri.png`
- `wallpapers/starry-milkyway-mountains.jpg`（niri 默认壁纸）
- `wallpapers/starry-milkyway-silhouette.jpg`
- `wallpapers/starry-purple-horizon.jpg`
- `wallpapers/starry-galaxy.jpg`
- `wallpapers/starry-deep-field.jpg`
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
- `rootfs/desktops/niri.sh`（**niri + DMS 专有**：包列表 / zh_CN / `graphical-session.target.wants/dms.service`
  + `/etc/systemd/user/{niri,dms}.service.d/50-gemini.conf`（niri/DMS 均走 panfrost，renderD128；DMS 设 `TERMINAL=foot`）/ `.bash_profile` 用 `niri-session` / `desktop_post` 在构建期跑 `niri validate -c` 并断言 DSI-1 1.5 倍/旋转、renderD128、`desktopContextMenu off`、touchpad 不写 dwt）
- `rootfs/desktops/hyprland.sh`
- `rootfs/desktops/xfce.sh`
- `rootfs/desktops/none.sh`
- `rootfs/desktops/common.sh`（多桌面共用片段）
- `61-nextkde-bake.sh`
- `61-niri-bake.sh`（niri 26.04 本地优化补丁的宿主交叉编译：clone/fetch 固定 `v26.04` →
  应用 `patches/niri/*.patch`；clone/fetch Smithay `ff5fa7df` 到 `out-gemini/cache/smithay-src`、
  应用 `patches/smithay/*.patch` 并通过 Cargo `[patch]` 覆盖依赖 Smithay 源；用 out-gemini/rootfs
  作为 sysroot 编译 → strip/缓存 → 覆盖 `$ROOT/usr/bin/niri`；`scripts/60-rootfs.sh` 在
  `DESKTOP=niri` 容器完成后、打包前自动调用；`NIRI_SRC`/`NIRI_REF`/`NIRI_TARGET_DIR`/
  `NIRI_SMITHY_SRC`/`NIRI_SMITHY_REF`/`NIRI_FORCE` 可覆盖；`make niri-bake` 可手动重编 + repack）
- `patches/niri/0001-optimize-pointer-motion-hot-paths.patch`（2026-12-19，niri/DMS 指针移动热路径：
  ext_workspace 空实例早退、pointer_contents 避免重复 hit-test、CursorManager last-name 缓存；
  配套 `patches/niri/README.md`）
- `patches/niri/0002-cursor-only-fast-redraw-and-rule-cache.patch`（2026-12-20，在 0001 上增量：指针
  移动只提交 cursor plane 的 DRM 快速路径（`Backend::try_render_cursor_only` / tty 的 vblank
  分支）、`pointer_contents_fresh` 跨帧保留、window rules 脏标记 generation 避免无效重算；
  配套 `patches/niri/README.md`）
- `patches/smithay/0001-drm-compositor-cursor-only-frame.patch`（2026-12-20，上游 Smithay
  `ff5fa7df` 的 `DrmCompositor::queue_cursor_only_frame`：仅改变鼠标 plane 位置并提交 partial
  atomic，跳过全场景合成；配合 niri 0002 使用，见 `patches/smithay/README.md`）
- `patches/niri/0003-power-key-wake-ignore-tty-idle-and-cursor-warp.patch`（2026-12-20，在 0001+0002 上增量：唤醒后 3 秒忽略电源键（niri 04e36733a50e）、不重复 warp 光标 + startup 居中（b116e1a）、无活动 TTY/空闲输出时不重绘/仍在 1 FPS 发 frame callbacks（78b7adf/835d6be/1bff286）；6 文件 +131/-15；`patches/niri/README.md`）
- `patches/smithay/0002-drm-compositor-cursor-buffer-safety.patch`（2026-12-20，在 0001 上增量：cursor buffer 映射失败不再 panic（0eee982）、copy_to_bo 的 bpp/stride/行长度越界检查（82b88fd）、commit_frame 成功后才写 pending/current frame（4645e03）；`patches/smithay/README.md`）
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
- `90-build-gemini-lk.sh`（Android 7 线 LK，`make lk-gemini`）
- `91-build-gemini-lk-a8.sh`（Android 8 线 LK，`make lk-a8` / `lk-a8-exp37`，见 `docs/LK-A8-PORT-CN.md`）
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
| `gemini-idle-dim` | 空闲一段时间后把背光关掉（"软熄屏"）：判据是**真实输入事件**（`gemini-input-activity` 读 `/dev/input/event*`，兼容 keyd/TouchpadEmulator 的 EVIOCGRAB；logind `IdleHint` 在本机不会清零，2026-11-15 实测会误熄），只写 `/sys/class/backlight`、不动 DRM DPMS（mtk-drm 面板不响应 DPMS 关，会"背光还亮、画面冻住"）；有 `idle` 抑制锁（播放器放视频）时不熄；合盖时让路给 gemini-lid-power。`status`/`once`/`restore`/`loop`；配置 `/etc/gemini/idle-dim.conf`（`IDLE_SECS=300`、`POLL=15`），`/etc/gemini/no-idle-dim` 关闭。**2026-11-25 起阈值优先取 `/run/gemini-power.policy` 的 `BLANK_SECS`**（KDE「关闭显示器」超时减 5 s，由 `gemini-power-bridge` 写），没有策略文件才用 `IDLE_SECS` |
| `gemini-idle-park` | 熄屏满 `GRACE`（默认 30 s）后把 A53 大簇 + A72（`PARK_CPUS=4-9`）下线，亮屏立刻上线（上游 ixoo 实测 A72 -34.5 mA、A53 大簇 -25.6 mA；暗屏只剩 CPU0 时整机 77-80 mA）。不动的情况：有 PCM 在播（`pcm_running`）、有 RDP 会话（`/proc/net/tcp*` 里 3389 的 ESTABLISHED）、CPU 忙 >20 %、合盖中、背光还亮着。判据/`read_b`/`first_word` 全部走 bash 内建（这台机器 fork 一次 4.6 ms，`sleep` 一次 12 ms，所以用 FIFO + `read -t` 当睡、读 `/proc` 用 `readarray`）；常驻实测 0.13 % 单核。`status`/`once`/`park`/`restore`/`loop`；配置 `/etc/gemini/idle-park.conf`（`PARK_CPUS`/`GRACE`/`POLL`/`MEDIA_SECS`），`/etc/gemini/no-idle-park` 关闭 |
| `gemini-power-bridge` | **KDE 电源管理联动**（2026-11-25）：常驻每 5 s 读 `~/.config/powerdevilrc`（KCM 写的）与 `kscreenlockerrc`，按 AC/电池档位解出策略写 `/run/gemini-power.policy`，让 KCM 成为唯一的**控制面板**而执行仍由我们做：`TurnOffDisplayIdleTimeoutSec` → `gemini-idle-dim` 提前 `BLANK_LEAD`(5 s) 把背光写 0（PowerDevil 的 DPMS 关到来时屏幕已黑，DSI 冻帧看不见）；`DimDisplayIdleTimeoutSec` 交给 PowerDevil（只写背光，安全）；`AutoSuspendIdleTimeoutSec` 由 PowerDevil 发起、经 logind 进 `systemd-suspend.service`，而它的 `ExecStart` 已被 drop-in 换成 `gemini-suspend enter 1800`；合盖动作记成意图写 `/run/gemini-power.lid-action`（`gemini-lid-power` 读它决定 休眠/锁定/关屏/默认），并把 KDE 那份 `LidAction` 删掉避免双重动作；有真实输入时调 `ScreenSaver.SimulateUserActivity`（keyd/TouchpadEmulator 抓走了设备，KWin 看不到按键，否则 kscreenlocker 会在打字时锁屏）。`status`/`once`/`loop`；配置 `/etc/gemini/power-bridge.conf`，`/etc/gemini/no-power-bridge` 关闭，`gemini-config` →「系统服务 → KDE 电源联动」 |
| `gemini-backlight` | 亮度持久化的唯一入口：`save` 把 `/sys/class/backlight/backlight/brightness` 写进 `/var/lib/gemini/backlight`，`restore` 写回。sysfs 的值不在磁盘上，冷启动必然回到 `max`；`systemd-backlight@` 在这台机上是 static 单元、只被 udev 拉起跑 load，关机时没人 save（实测 `/var/lib/systemd/backlight` 一直是空的），所以自己做了 `gemini-backlight-persist.service`（oneshot：ExecStart restore / ExecStop save）。`save` 有防呆：当前值低于 `max` 的 5% 时不覆盖旧值，免得 `gemini-idle-dim` 熄屏时关机把「几乎全黑」存下来 |
| `gemini-input-activity` | **C（`tools/device/gemini-input-activity.c`，构建时编译）**：读 `/dev/input/event*` 的真实输入活动：`[秒数]` 等一次输入（0=有/1=超时），`--watch FIFO` 常驻并在有输入时写一个字节，供 `gemini-idle-dim` 立即恢复背光；只统计 `EV_KEY/EV_REL/EV_ABS`，忽略 `EV_SYN/EV_MSC/EV_SW` |
| `gemini-vdec` | 视频解码走硬件（VDEC，默认）还是软件：`on` = 删掉 modprobe 黑名单 + 加载模块 + bind 平台设备；`off` = unbind + 卸载模块 + 写 `/etc/modprobe.d/50-gemini-vdec.conf` 黑名单（重启也不加载），VA-API 随之没有解码器、ffmpeg/mpv 自动退回软解；`status` 看模式/模块/VA-API/开机是否加载 |
| `gemini-wifi-watch` | WiFi 看门狗（timer 每 90 s）：网卡在、但连续 2 次没有 IPv4 → 调 `gemini-wifi-recover`；覆盖"s2idle 返回后驱动 restart 过、扫描能用却永远关联不上"的状态（A 机 2026-11-14 20:37 实测，重载驱动即恢复）。`touch /etc/gemini/no-wifi-watch` 可关 |
| `/etc/systemd/system/systemd-suspend.service.d/50-gemini.conf` | 把 `systemd-suspend.service` 的 `ExecStart` 换成 `/usr/local/bin/gemini-suspend enter 1800`：KDE 的自动挂起、Kickoff 的休眠、`loginctl suspend`、`systemctl suspend` 全部落到我们的休眠流程（mtu3 每轮解绑、RTC 唤醒、醒后补背光/usb0/WiFi/FM）。默认的 `systemd-sleep` 在这台机器上会因 mtu3 返回 -EBUSY 而失败 |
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
| 镜像裁剪（KDE） | `scripts/rootfs/desktops/kde.sh` 的 `desktop_trim_packages()` + `scripts/rootfs/lib.sh` 的 `pac_trim`/`pac_install_stub` | **当前刻意留空**（2026-11-18 用户决定：drkonqi 崩溃回溯、Discover/AppStream/flatpak、Oxygen 主题全家、plasma-vault/gocryptfs、qt6-webengine 全部保留）。钩子仍在 `build.sh` stage 2 末尾调用（`hook desktop_trim_packages`），裁剪后还会跑一次 `pacman -Dk` 依赖体检；将来要临时裁包把列表填回函数里，配套用 `tools/build-stub-pkg.sh` 给"被裁但还有包依赖"的包装 provides 占位包 |
| 字体裁剪 | `scripts/rootfs/build.sh` stage 3 + `pacman.conf` 的 `NoExtract` | 只裁 noto-cjk（留 Sans Regular/Bold，内存考量：Qt 会把整份 TTC 读进内存）；**ttf-meslo-nerd 不裁**（2026-11-18 用户决定，72 个 face 全留） |
| KWallet / `ksecretd` | `scripts/rootfs/desktops/kde.sh` + `rootfs/desktop-configs/kde/kwalletrc` | 自动登录解不开钱包，`ksecretd` 白占 70 MB RSS：`kwalletrc` 关掉、`kde-portals.conf` 的 Secret 行注释、`portals/kwallet.portal` 改名 `.disabled`（只注释那一行不够，门户会回落到它）、mask `plasma-wallet-pam`/`plasma-kwallet-pam`。重启后 `ksecretd` 0 个，used 1316→1279 MB |

## 7b. 宿主机侧的校验/运维工具（`tools/`）

| 脚本 | 作用 |
| --- | --- |
| `tools/fix-rootfs-ownership.sh` | 打包前把 rootfs 树的属主校正成 `root:root`（`/home/*` 与 passwd 里的非 root 用户除外），并从 pacman `mtree` 恢复所有 setuid/setgid 位；校验失败退出 1 |
| `tools/build-libva-v4l2-request.sh` | 交叉编译 libva-v4l2_request（VA-API 后端，六个 MM21 补丁）到 `out-gemini/rootfs/usr/lib/dri/` |
| `tools/build-yay-pkg.sh` | 在宿主用 GitHub release 的预编译二进制打出 `yay-bin` 的 pacman 包（0.5 s，含 `.PKGINFO`/`.MTREE`）→ `out-gemini/cache/pkgs/`，AUR 连不通也能把 yay 装进镜像 |
| `tools/build-stub-pkg.sh` | 造"只有元数据、`provides` 某个被裁掉的包"的空包（如 `qt6-webengine-stub`），让 `pacman -Dk` 干净、升级依赖者时不会把大包拉回来 |
| `tools/check-image-ownership.sh` | 用 `debugfs` 直接读镜像 inode，断言 `empty.sshd/sshd/sudo/su/passwd/mount/shadow/passwd` 的属主与模式 —— 属主错了的镜像刷上去 sshd 必然起不来 |
| `patches/upstream/` | 可回馈上游的 6 个补丁（musb split、tphy debugfs、mmc 单块标志、matrix_keypad 批量读行/自适应轮询、对应 DT 绑定、aw9523 中断线程加锁）+ `README.md`（收件人、提交前还差什么、明确不上游的清单）；**只用于对外提交，不进镜像** |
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
| `scripts/95-build-uboot-gemini.sh` | 构建 `boot`/p22 里的 U-Boot（`make uboot-gemini`）：解包上游 `miromraz/u-boot` 钉住的提交后应用 `patches/uboot/*.patch`（目前 3 个：`0001` extlinux 路径回放 LK 的 `/chosen`、`0002` 充电保活 + bootcount 自恢复、`0003` 图形启动菜单（含 `console_mute` + `fb_sync`）），再 `make gemini-pda_defconfig && make`；没有 overlay / 变体。产物 `out-gemini/uboot/u-boot-gemini-boot.img`。启动路径与补丁原因见 `docs/UBOOT-GEMINI-CN.md`，图形菜单与 titan2-boot 的对比见 `docs/UBOOT-MENU-VS-TITAN2-CN.md` |
| `patches/uboot/0003-gemini-graphical-boot-menu.patch` | titan2-boot 风格的像素级启动菜单（只加一个板级命令，不碰上游引导逻辑）：新增 `board/planet/gemini-pda/menu_ui.c`（491 行）实现 `gemini_menu [delay]`（读 `bootmenu_N`、rot=3 直写 `simple-framebuffer`、Terminus 16x32、整行选中条 + 倒计时进度条、键盘 Up/Down/Enter，条目经 `run_command` 分发，`console`/`exit` 由命令自己处理）+ `gemini_recovery`（写 p2/para 的 `bootloader_message.command[32]="boot-recovery"` 再 `boot_android recovery`，失败时清掉命令返回菜单）；`run_command` 前后把 `stdout/stderr` 临时切到 `serial`（`console_mute`，否则命令输出会画到菜单上），每帧用 `fb_sync()`（`video_damage` + `video_sync`）显式清 dcache（`CONFIG_VIDEO_DAMAGE=y` 时 `video_sync()` 只清 damage 矩形，不标脏就什么都不清，表现为选中条里的黑竖线）；`CONFIG_BOOTCOMMAND` 改为 `gemini_menu 5`，`bootmenu_0..7` 重排为 Linux/Android/Recovery/Fastboot/UMS/Console/Reset/Exit，`CONFIG_CMD_BOOTMENU` 保留作 console 回退（视频不可用 / rot≠3 时自动退回 `bootmenu 5`） |
| `patches/uboot/0002-gemini-charger-and-bootcount-fallback.patch` | 两项上游已实现、我们缺的功能：① `gemini_charger_init()` 在 `board_late_init()` 里通过 i2c0 把 BQ25896 的输入限流抬到 ≥500 mA、清 EN_HIZ、`WD_RST\|CHG_CONFIG` 并关掉 REG07 的 40 s I2C 看门狗（否则停在 fastboot 时寄存器被复位、掉到 100 mA）；② `CONFIG_BOOTCOUNT_LIMIT` 的自恢复：计数存 MT6351 RTC SPAR1（warm RGU 复位后 DRAM 不可靠），U-Boot 每次启动只增，超过 `bootlimit=3` 就跑 `altbootcmd="boot_android boot2; bootmenu 3"`；清零由内核 `rtc` 设备的 `bootcount` 属性 + `gemini-bootcount-clear.service` 完成（**不能**按 TOPRGU WDT_STATUS 判定，preloader/LK 会提前清掉，见上游 f3e2421）。DTS 加 i2c0 节点与 `charger@6b` |
| `patches/uboot/0001-mediatek-mt6797-replay-lk-chosen-on-extlinux-boot.patch` | 最小上游缺陷修复：`arch/arm/mach-mediatek/mt6797/init.c` 的 `ft_board_setup()` 里调用新增的 `gemini_copy_lk_chosen(blob, lk)`，把 LK 的 `/chosen`（`atag,devinfo` 等 22 个属性）回放进内核 DTB。缺它时 extlinux/`booti` 路径丢 efuse 校准 → GPU/thermal/cpufreq/A72/cci/i2c7 全 deferred，启动从 ~11 s 变成 3 分钟、KWin 掉 llvmpipe。**只改 U-Boot 源码，不动内核**；`boot_android` 路径不受影响 |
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
| `etc/systemd/system/ldconfig.service.d/50-gemini.conf` | **直接把 `ldconfig.service` 变成空操作**（2026-11-25）：`ExecStart=` 清空后写 `/bin/true`。上游那两条 `ConditionNeedsUpdate=|/etc` 是**触发条件**（`\|` 前缀 = 条件不满足也照跑），所以每次开机白扫 137 个 `/usr/lib/*`（eMMC 上 3.4 s，在 local-fs → sysinit → basic 的关键链上）；而且它到底跑不跑取决于 `/etc` 与 `/usr` 的 mtime（overlay `cp -a` 会带进来），同一镜像在不同次构建里时有时无。缓存不会过期：pacman/libalpm 每次事务后自己调 `ldconfig`，`systemd-update-done` 仍会写 `/etc/.updated` |
| `etc/ssh/sshd_config.d/10-gemini-password-login.conf` | 允许密码登录（出厂镜像没有用户的 authorized_keys，不打开就连不进去；`PasswordAuthentication yes`） |
| `etc/ssh/sshd_config.d/20-gemini-locale.conf` | `SetEnv LANG=zh_CN.UTF-8`：ssh 会话默认是 `LANG=C`，Qt 程序会报 "Detected locale C ... switched to C.UTF-8"，中文也乱码 |
| `etc/systemd/user/plasma-plasmashell.service.d/50-gemini-logging.conf` | 只对 plasmashell 关掉 `qt.sql.qsqlquery` 的 warning：Plasma 6.8.2 启动时查 kactivitymanagerd 的“最近使用”数据库，表为空会打 24 条 `QSqlQuery::value: not positioned on a valid record`（上游噪音） |
| `usr/share/libalpm/hooks/90-gemini-image-patches.hook` | pacman `PostTransaction` 钩子（`Target = xkeyboard-config / plasma-workspace / kwallet / plasma-systemmonitor / pacman / niri`）：升级完自动跑 `gemini-image-patches --quiet`，把被覆盖的包内补丁重打回去。**新增"改动包内文件"的调整时，除了加补丁逻辑，也要把包名加到这个 Target 列表** |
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
`patch` = 内核补丁（2026-11-16 起归档在 `patches/kernel-archive/`，构建不再套用，见第 1 节），`cfg` = 必须随镜像一起进设备的 overlay 配置（drop-in / D-Bus 服务覆盖），
`cbuild` = **构建时用镜像里的 gcc 编出来的 C 工具**（`<命令名> <tools/ 下的源码>`）：它们在 overlay 里没有文件，
所以不能登记成 `cmd`，但必须能被查——2026-11-08 就有 FM 工具因为 qemu 下 `collect2` 崩溃而静默缺失，只有镜像侧检查能抓到。

<!-- MANIFEST-BEGIN (machine readable; tools/check-manifest.sh parses this) -->

cfg etc/systemd/system/NetworkManager.service.d/10-gemini-wifi.conf
cfg etc/systemd/user/plasma-plasmashell.service.d/50-gemini-logging.conf
cfg etc/systemd/system/getty@.service.d/10-keep-boot-logo.conf
cfg etc/systemd/system/sshd.service.d/10-gemini-diagnostics.conf
cfg etc/systemd/system/fstrim.timer.d/50-gemini.conf
cfg etc/systemd/system/systemd-suspend.service.d/50-gemini.conf
cfg etc/gemini/power-bridge.conf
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
cfg etc/modprobe.d/50-battery-headroom.conf
cfg etc/modprobe.d/50-mt6351-fuel-gauge.conf
cfg etc/systemd/system/ldconfig.service.d/50-gemini.conf
cfg etc/gemini/power-guard.conf
cfg etc/gemini/completion-hide
cfg etc/gemini/lid-power.conf
cfg etc/gemini/wifi-recover.conf
cfg etc/gemini/idle-dim.conf
cfg etc/gemini/md1.conf
cfg etc/gemini/idle-park.conf
cfg etc/gemini/fg-keep.conf
cfg etc/gemini/pkg-cache.conf
cfg usr/share/libalpm/hooks/95-gemini-pkg-cache.hook
cfg etc/gemini/audio/route-speaker.state
cfg etc/gemini/audio/route-headphone.state
cfg etc/gemini/audio/route-antenna.state
cfg etc/gemini/audio/route-antenna-nospk.state
cfg etc/gemini/audio/antenna-off.state
cfg etc/gemini/audio/route-capture.state
unit gemini-backlight-persist.service
unit gemini-idle-dim.service
unit gemini-power-bridge.service
unit gemini-fg-keep-save.service
unit var-cache-pacman-pkg.mount
unit gemini-pkg-cache-trim.service
unit gemini-pkg-cache-trim.timer
unit gemini-fg-keep-save.timer
unit gemini-fg-keep-restore.service
unit gemini-md1.service
unit gemini-idle-park.service
unit gemini-battery-headroom.service
unit gemini-capslock-led.service
unit gemini-power-guard.service
cmd gemini-a72-online
cmd gemini-audio
cmd gemini-audio-jack
cmd gemini-backlight
cmd gemini-audit
cmd gemini-battery-headroom
cmd gemini-capslock-led
cmd gemini-battery
cmd gemini-brightness
cmd gemini-battery-profile
cmd gemini-md1
cmd gemini-cell
cmd gemini-camera
cmd gemini-charge-guard
cmd gemini-bootlog-push
cmd gemini-boot-boost
cmd gemini-bootcount
cmd gemini-irq-affinity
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
cmd gemini-gpu-freq
cmd gemini-health
cmd gemini-image-patches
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
cmd gemini-screenshot
cmd gemini-session-guard
cmd gemini-session-type
cmd gemini-time-sync
cmd gemini-touchpad-check
cmd gemini-rdp
cmd gemini-lid-power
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
cmd gemini-power-bridge
cmd gemini-fg-keep
cmd gemini-pkg-cache
cmd gemini-idle-park
cbuild md1-fs-register.py tools/device/md1-fs-register.py
cbuild gemini-lid-state tools/device/gemini-lid-state.c
cbuild gemini-input-activity tools/device/gemini-input-activity.c
cbuild gemini-power-guard tools/device/gemini-power-guard.c
cbuild gemini-lid-watch tools/device/gemini-lid-watch.c
cbuild gemini-gnss-nmea tools/device/gemini-gnss-nmea.c
cbuild gemini-scale-guard tools/device/gemini-scale-guard.c
cbuild gemini-tray tools/device/gemini-tray.c
cmd gemini-vdec
patch niri/0001-optimize-pointer-motion-hot-paths.patch
patch niri/0002-cursor-only-fast-redraw-and-rule-cache.patch
patch niri/0003-power-key-wake-ignore-tty-idle-and-cursor-warp.patch
patch smithay/0001-drm-compositor-cursor-only-frame.patch
patch smithay/0002-drm-compositor-cursor-buffer-safety.patch
cmd gemini-niri-display
cmd gemini-wifi-start
cmd gemini-fstrim
cmd gemini-usb-addr
cmd gemini-usb-mac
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
unit gemini-bootcount-clear.service
unit gemini-irq-affinity.service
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
* **DSP 镜像随仓库维护**（厂商固件）：放在 `vendor-blobs/gnss/dsp-image.bin`（也认
  `$GNSS_IMAGE`、`~/gemini-gnss/dsp-image.bin`）；构建时如果
  （或 `$GNSS_IMAGE`）存在且 sha256 = `898a5cca…`（61440 字节），`scripts/rootfs/build.sh`
  会烤进 `/etc/gemini/gnss/dsp-image.bin`；设备上也可以
  `sudo gemini-gnss provision <你的厂商 libmnl.so>` 自己配。
* 默认**关**：`/etc/gemini-config/state.conf` 里 `gnss=1`（0=开/1=关，和其它开关一致）。
* 托盘图标：`/usr/share/icons/hicolor/scalable/apps/gemini-gnss.svg`（**十字准星**：开主题色，关灰色；
  同目录 `gemini-gnss-off.svg`）。2026-12-20 起 FM/GNSS 托盘统一由 C 版 `gemini-tray`
  （`tools/device/gemini-tray.c`）提供，只传非空 `IconName`（`gemini-gnss`/`gemini-gnss-off`），
  `IconPixmap` 恒空（Plasma 6.8 以 IconName 为准；DMS/Quickshell 同样按主题图标查）。
* 权限：`/etc/polkit-1/rules.d/49-gemini-gnss.rules` 只放行 wheel 组对
  `gemini-gnss.service` 的 **manage-units**（start/stop）。enable/disable 需要
  manage-unit-files，polkit 默认拒 → 托盘因此只用 start/stop，开机是否自启看 `state.conf`。
* 自启动：由 `gemini-tray` 同一进程负责；KDE 用 `rootfs/desktop-configs/kde/autostart/gemini-tray.desktop`，niri 用 `config.kdl` 的 `spawn-at-startup "gemini-tray"`。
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
unit gemini-usb-mac.service

<!-- MANIFEST-END -->

### 构建进度（每 3 秒刷新）

`scripts/lib-progress.sh` 的 `beat_start` 每 **3 秒**刷一次进度（`PROGRESS_BEAT_SEC` 可改）：
终端里用 `\r` 原地刷新一行，重定向到日志时每 3 秒一行。一行里带：
总耗时、当前阶段（容器内是 `[n/11] 阶段名`）、该阶段已用时、可选提示
（装包阶段数已装包数、mke2fs/zstd 阶段数树大小）、`/proc/loadavg` 和可用内存。
外层包住整个 arm64 容器的心跳用步长 5（每 15 秒一行），避免和容器内那层双倍刷屏。
自测：`PROGRESS_BEAT_SEC=3 bash -c 'source scripts/lib-progress.sh; stage_total 2; stage 演示 1; beat_start 心跳 "echo 42 个包"; sleep 8; beat_stop'`
