# NextKDE（KOS Desktop Shell）在这个工程里的构建方式

## 它是什么

[NextKDE](https://github.com/NextKde/NextKde)（上游安装文档用的是
`https://github.com/SuceV587/NextKde`）是一个基于 **Quickshell** 的桌面 shell：
顶栏、浮动 Dock、启动器/全局搜索、通知中心、设置，液态玻璃/磨砂/Material 外观，
下接 KWin、NetworkManager、PipeWire、BlueZ、systemd。它**替代 plasmashell**，
但合成器仍然是 **KWin（Plasma 6 Wayland）**。

组件划分：

| 部分 | 语言 | 作用 |
| --- | --- | --- |
| shell | QML（Quickshell） | 顶栏/Dock/启动器/通知/设置等界面 |
| `kos-platform` | C++（Qt6 / KF6 / KWin 头文件） | 桌面接入（窗口、工作区、快捷键……） |
| `kos-data-service` | Go | 指标/历史/共享天气等服务 |
| `tools/kosctl` | Python 3.9+ | 选版本、`doctor` 依赖检查、`install`、`start` |

上游要求：Plasma 6 Wayland + **KWin 6.6+** + **Quickshell 0.3.x** + Qt 6.6+。

## 在这台 Gemini 上的可行性（2026-11-03 核对）

| 项目 | 结论 |
| --- | --- |
| `quickshell` 有没有 aarch64 包 | **有**，ALARM `extra/quickshell 0.3.2-1` |
| 构建依赖 | 全部可从 ALARM 装（cmake 4.4.5、ninja、gcc 16.1、go 1.27、patchelf、extra-cmake-modules 6.31、qt6-* 6.12、kwin 6.8.2、kdecoration、libplasma、kglobalaccel、kio、kcmutils、kiconthemes、kwindowsystem、vulkan-headers、wayland-protocols） |
| 能不能在**做镜像时**就编好 | **能**：在 x86_64 主机上交叉编译（见下） |
| qemu arm64 容器里编 | 能，但要 **30–60 分钟**（纯用户态模拟），已弃用 |
| 设备上原生编译 | 可行但慢（4×A72/A53 + 2 GB 内存，30–60 分钟），现在只在开发调试时用 |

## 本工程的做法：主机交叉编译，镜像里只带产物

**原则**：能在主机编的绝不在设备上编（2026-11-04 定）。设备只有 4×A72/A53 + 2 GB
内存、p29 只有 6 GB，原生编译既慢又占空间。

关键在于 **rootfs 本身就是一套完整的 aarch64 用户态**：Qt6/KF6/KWin 的头文件和库
都在里面，所以 clang 可以把它当 sysroot 直接交叉编译，链接用 lld（主机的 GNU ld
没有 aarch64 后端）。这样整份 NextKDE 在 8 核主机上 **约 5 分钟**编完。

1. `make rootfs-nextkde` 只装**运行环境**：`kwin plasma-workspace plasma-desktop
   konsole dolphin quickshell xdg-desktop-portal-kde polkit-kde-agent patchelf` +
   fcitx5；会话仍是 `startplasma-wayland`（KDE 分支的 `.zprofile`）。
2. `make nextkde-bake`（`scripts/61-nextkde-bake.sh`，约 5 分钟）：
   - **每次编上游最新的发布版本**：脚本自己解析 GitHub 上最新的 release tag
     （先问 `releases/latest`，被限流就取 `git ls-remote` 里版本号最大的 tag，
     再不行才用默认分支），clone/更新到 `out-gemini/cache/NextKde`，
     不钉具体提交。要临时固定版本就 `NEXTKDE_REF=v0.1.1 make nextkde-bake`；
   - 从 `out-gemini/cache/pacman-pkg` 里把**只在编译期需要**的三样东西解到
     `out-gemini/cache/aarch64-build-stash`（镜像里故意不带，省 ~1.5 GB）：
     gcc 包的 `crt*.o` / `libgcc.a` / `libstdc++` 头文件、`extra-cmake-modules`、
     `vulkan-headers`；缓存被清过就从 `ALARM_MIRROR` 下载；
   - 生成 `out-gemini/aarch64-toolchain.cmake`
     （`--target=aarch64-linux-gnu`、`CMAKE_SYSROOT=out-gemini/rootfs`、
     `-fuse-ld=lld`、`QT_HOST_PATH=/usr`）并把两处 `cmake -S -B`
     （主工程 + `kwin/glass-effect` 子工程）都补上工具链；
   - 以 `gemini` 身份跑 `KOS_SKIP_SYSTEMD=1 KOS_SKIP_WINDOW_DEFAULTS=1
     KOS_BUILD_SPATIAL=OFF ./tools/kosctl install`；`/usr` 的安装（KWin 效果、
     KOS 装饰、`Kos.SurfaceShape` QML 模块、翻译）由 shim 的 `sudo` 重定向进
     rootfs；
   - 修正 `kosctl` 写进单元/`.desktop` 的宿主绝对路径，启用
     `graphical-session.target.wants/{kos-platform,kos-data,kos-shell}.service`，
     把 `/home/gemini` 交还 uid 1001，写 `/var/lib/gemini/nextkde.prebaked`；
   - 最后调 `scripts/71-repack-rootfs.sh` 重打 `gemini-rootfs.img` + `tar.zst`
     （`NEXTKDE_REPACK=0` 可跳过）。
3. `make arch-x25-spflash-nextkde`：以上 + `scripts/79-…` 打包成刷机 zip
   （`out-gemini/gemini-archlinux-x25-wifi-spflash-nextkde.zip`）。

设备侧因为存在 `/var/lib/gemini/nextkde.prebaked`：
`gemini-nextkde-install.service` 被 `ConditionPathExists=!/var/lib/gemini/nextkde.prebaked`
挡住，**不会编译**；`gemini-nextkde install` 只做两件事：跑一次
`kos-settings --install-window-defaults`（写默认装饰/动画，见下），然后
`systemctl --user enable --now kos-platform kos-data kos-shell`。
开机零等待、不需要联网。

```bash
gemini-nextkde status    # 预编译标记 / kos-* 单元 / shell 进程
gemini-nextkde start     # 重新拉起 shell
make rootfs-repack       # rootfs 树改过之后只重打镜像（不重建 rootfs）
```

## 交叉编译时踩到的两个坑（都会在脚本里处理）

- **`kos-settings` 不能在交叉环境里跑**：它安装完会用 `QProcess` 拉起
  `python3 tools/gtk-window-buttons.py` 同步 GTK 窗口按钮，aarch64 二进制在
  qemu-user（binfmt）下 `fork()` 直接返回 `EINVAL`，整个 `kosctl install`
  就在这里失败。所以交叉编译时用 `KOS_SKIP_WINDOW_DEFAULTS=1` 跳过，
  由设备首次开机原生跑一次（`gemini-nextkde install`）。
- **sudo 时间戳是按父进程算的**：`kosctl` 装 `/usr` 时会调 `sudo`，而那是另一个
  进程树，之前的 `sudo -v` 不算数。脚本在非交互模式下从 stdin 读一次口令，
  通过 `SUDO_ASKPASS` 提供给 shim，并在后台每 4 分钟续一次时间戳。

## 验证清单（首次开机之后）

```bash
systemctl status gemini-nextkde-install.service   # 应该 Done 过
cat /var/lib/gemini/nextkde.done                  # 时间戳
pgrep -a quickshell                               # shell 在跑
pgrep -a plasmashell                              # 仍在跑，但只画壁纸
tail -50 /var/log/gemini-nextkde.log
cat ~/.local/share/kos/release.json               # 装的是哪个 commit
```

镜像里（不用开机也能查）：

```bash
# 三个用户单元应该已挂到 graphical-session.target 下
ls out-gemini/rootfs/home/gemini/.config/systemd/user/graphical-session.target.wants/
# KWin 插件是 aarch64 的
file out-gemini/rootfs/usr/lib/qt6/plugins/kwin/effects/plugins/kos_bridge.so
# 单元里的路径必须是设备路径，不能出现宿主路径
grep ExecStart out-gemini/rootfs/home/gemini/.config/systemd/user/kos-*.service
```

界面看：顶部面板 + 底部浮动 Dock；`kosctl status` 里能看到服务状态。

## 复现这一版镜像（2026-11-04 晚的产物）

整条链路都是脚本，钉住下面这些版本就能复现（`out-gemini/` 里除了 `cache/` 都可删）：

```bash
make deps                    # 会检查 clang/lld/cmake/ninja/go/patchelf 和宿主 Qt6 版本
make rootfs-nextkde          # 只装运行环境，30–40 分钟（qemu 容器里做）
make nextkde-bake            # 交叉编译 + 装进 rootfs + 重打镜像，约 5 分钟
make arch-x25-spflash-nextkde  # 打包刷机 zip，约 3 分钟
```

| 输入 | 这一版用的值 |
| --- | --- |
| NextKDE 源码 | 最新 release tag，这一版是 **`v0.1.1`**（`2ca59a1fbe7cd8c4b9c0b9fd960edca6788425c5`）；默认自动解析，`NEXTKDE_REF` 可覆盖 |
| 内核 | `gemini-7.2.9` @ `26d6aadf1023ffb227dceb8d507b99bd164156d1`（`config.env`） |
| rootfs | Arch Linux ARM aarch64，`quickshell 0.3.2-1` / `kwin 6.8.2-2` / `plasma-workspace 6.8.2-1` |
| 宿主工具 | clang 23.1.4 + lld、cmake 4.4.4、ninja 1.13.2、go 1.27.3、patchelf 0.19.2、zstd 1.5.7 |
| 宿主 Qt6 | `qt6-base 6.12.0-3`（必须和 rootfs 的 qt6-base 同版本，`make deps` 会比对） |
| 镜像 | 6 GiB ext4，label `GEMINIROOT`，`ROOTFS_SIZE_MB=6144`；p29 收成 `P29_SIZE=6G` |
| 刷机包 | `out-gemini/gemini-archlinux-x25-wifi-spflash-nextkde.zip`，约 1.67 GB（含 p29 6 GiB 未压缩 + p22/p32 各 16 MiB，共 10 个文件）；sha256 见同目录 `.sha256` 旁文件，`scripts/79` 只在包内写 `SHA256SUMS.txt` |

不想重编 30 分钟的 rootfs 时，改完树只重打镜像：

```bash
make rootfs-repack           # scripts/71-repack-rootfs.sh
```

**关于"可复现"**：这里刻意**不钉提交**——每次 bake 都取上游最新的发布版本
（当前 `v0.1.1`），所以上游发新版后 zip 的 sha256 自然会变。上游目前只发源码 tag，
没有 aarch64 二进制发布包（核对过 releases 页面，只有 `v0.1.0`/`v0.1.1` 两个 tag，
没有 asset），所以只能从源码编；万一以后发了预编译包，直接把它解进 rootfs 就能跳过
第 2 步的编译。`release.json` 里的 `"dirty": true` 是因为脚本改了 `tools/kosctl`
的两个 `cmake` 调用，属正常。

## 还没做的优化

按实测数据排好序的待办（键盘矩阵 20 ms 轮询导致 2900 次中断/秒、音频栈、sugov、shell 定时器、
内存、开机前 3 项、未验证改动、想提上游的三个补丁）统一记在 [TODO-CN.md](TODO-CN.md)，
改之前先看那里的数据和验收方式，别重新量一遍。

## 风险 / 需要注意

- **Mali-T880（panfrost）+ 液态玻璃**：NextKDE 的模糊/玻璃效果靠 shader，T880 是
  Midgard，性能有限。如果卡顿，先在 NextKDE 设置里关模糊/玻璃，或降
  `KOS_*` 里的效果开关（上游文档 `docs/AppearanceArchitecture.zh-CN.md`）。
- **内存**：这台机器实际是 **3.7 GB**（`MemTotal 3777328 kB`）+ 1.8 GB zram，不是 2 GB；裁完 CJK 字体、掩掉无用 Plasma 组件之后，A 机实测 `MemAvailable` 约 2.09 GB、quickshell 625 MB / kwin 209 MB / kos-platform 75 MB，`SwapFree == SwapTotal`（zram 完全没用上）。
- **显示缩放**：本机必须 `scale=1`（2160×1080），分数缩放虽然 2026-11-03 复测可用，
  但 NextKDE 自己的缩放设置和 KWin 是两套，先别动。
- **回退**：本镜像里 plasmashell 仍然装着，`kosctl stop`/停掉 quickshell 后
  `systemctl --user restart plasma-plasmashell.service` 就能回到原生 Plasma。
- 上游只维护最新正式版，本工程也**跟着取最新 release**（不钉提交）。想复刻某一次
  的镜像才需要 `NEXTKDE_REF=<tag>`。
- 交叉编译的版本记在 `/var/lib/gemini/nextkde.prebaked`（`时间戳 tag (commit)`）；
  升级 NextKDE 就是重跑 `make nextkde-bake`。

## 真机测试结论（2026-11-04，B 机 / 2160×1080 面板）

第一次刷进设备时结论是"能开机但桌面不可用"：只有壁纸 + 一个大时钟，KOS 的
bar / dock / 窗口全都不出现。**根因不是渲染或合成器问题**，而是两个镜像配置缺失：

1. **镜像里没有 `kscreenlockerrc` → KDE 默认 5 分钟后自动锁屏。** 锁屏（kscreenlocker
   的 greeter）画的就是"壁纸 + 大时钟"，它是全屏表面而且永远压在 layer-shell 之上，
   于是 KOS 的 bar/dock 起不来、之后开的窗口也看不见，KWin 日志里满屏
   `raiseWindow: closed window KWin::LayerShellV1Window(...) cannot be restacked`。
   设备上手工执行 `loginctl lock-session` 能 100% 复现同一张画面。
   修法：`rootfs/overlay-linux-gemini/etc/xdg/kscreenlockerrc`（所有 Arch 镜像都带）：
   `Autolock=false / LockOnResume=false / LockOnStart=false / RequirePassword=true`。
   KDE 镜像以前没这个症状是因为设备上手工装过 `kde-lock-ac.sh` 守护，镜像里没有。
2. **`kos-*` 用户单元不自启。** `~/.config/systemd/user/graphical-session.target.wants`
   里的符号链接是对的（`systemctl --user show graphical-session.target -p Wants` 也能
   列出三个单元），但真机启动事务里就是没有它们，三个单元一直 `inactive`；手动
   `systemctl --user start kos-shell` 立刻正常。改成同时放
   `~/.config/systemd/user/default.target.wants/`（kos-shell 自带
   `After=plasma-kwin_wayland.service` + `Restart=on-failure`，先起来也会自己重试），
   真机重启验证三个单元全部 `active`。

另外两个必改项：

3. **预编译镜像要 `systemctl disable gemini-nextkde-install.service`。** 它的
   `ConditionPathExists=!` 只决定"执不执行"，`Wants=network-online.target` 仍然生效，
   离线开机时 `multi-user.target` 会被吊在 `waiting`（`is-system-running` = starting）。
   `scripts/61` 写 `nextkde.prebaked` 时会顺手删掉那条 wants 链接。
4. **`spectacle` / `wl-clipboard` / `cliphist` 要在包列表里。** `gemini-screenshot`（Fn+R）
   要 spectacle；KOS 的剪贴板历史要 `wl-paste` + `cliphist`，否则 kos-platform 每次启动
   都警告 `Clipboard history disabled; optional tools missing`。

验证手法（真机，全在 `/usr/local/bin/gemini-*` 之外）：

```bash
# 状态
systemctl --machine=gemini@.host --user is-active kos-platform kos-data kos-shell
loginctl show-session "$(loginctl list-sessions --no-legend | awk '$2==1001 && $4=="seat0"{print $1}')" -p LockedHint
# 截图（grim 在 KWin 上不可用；必须给 DBUS 地址，否则 spectacle 静默不出图）
su gemini -c "XDG_RUNTIME_DIR=/run/user/1001 WAYLAND_DISPLAY=wayland-1 \
  DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1001/bus \
  spectacle --fullscreen --background --nonotify --output /tmp/x.png"
```

判断"画面是活着还是冻住"时别只看 md5：KWin 只在有 damage 时才重绘，静止画面连续
截图本来就一样。要放一个每秒变化的动画窗口（或用 bar 上的时钟）当判据。

还有两个坑（排查时踩到、以后别再踩）：

- `systemctl --user restart plasma-kwin_wayland.service` 会把会话搞成**嵌套 Wayland**
  （`WAYLAND_DISPLAY` 被继承，日志 `automatically choosing Wayland because
  WAYLAND_DISPLAY is set`），屏幕上什么都不再出现；要重来就重启机器。
- 在 ssh 里 `pkill -f quickshell` 会杀掉 ssh 自己（命令行里含该字符串），而且
  `pkill -x quickshell` 才是对的。同理别在一条长脚本里停 plasma 单元，ssh 会断。

已知仍需上游/后续处理的问题：

- KOS 的 glass 效果在 Mesa/panfrost 上着色器编译失败
  （`Failed to compile fragment shader: 0:17(1): error: #extension directive is not
  allowed in the middle of a shader`），KWin 退化成 `KOS continuous corners: shader
  failed; using native arcs`——功能不受影响，只是圆角不再是连续曲率。可以在
  `kwinrc` 里 `glassEnabled=false` 省掉这条日志，但没必要。
- `quickshell` 常驻 ~600 MB RSS（2 GB 机器），首次启动还有一堆
  `PimWidgetService ... widget-snapshot.json failed` 刷屏。
- `~/.config/plasmashellrc` 里 `ShellPackage=org.kos.desktop` 指向的其实是
  **锁屏的 LookAndFeel 包**（metadata: `KPackageStructure=Plasma/LookAndFeel`），
  plasmashell 会静默回退到 stock shell。目前无害（目标是"桌面只要壁纸"），
  但如果以后 plasmashell 开始画锁屏样式的大时钟，第一件事就是把它改回
  `org.kde.plasma.desktop`。

## 性能实测与优化（2026-11-05，A 机 / 2160×1080）

用 Quickshell 写了一个全屏动画客户端（`swap`/`sync`/`render` 分项计时）+ 一个
uinput 虚拟鼠标（60 Hz 连续相对运动）+ 逐项停掉图层做对照，结论如下。

### 合成器能做到多少

| 场景 | p50 | p95 | max | 超 25 ms 帧 |
| --- | --- | --- | --- | --- |
| KOS shell 全开 + 全屏动画 + 指针 60 Hz | 17 ms（58 fps） | 34 ms | 103 ms | 15–23 / 200 |
| 停掉 kos-shell（只剩壁纸 + kwin） | 17 ms | 18 ms | 20 ms | **0 / 250** |
| 再停 plasmashell（纯 kwin） | 17 ms | 18 ms | 21 ms | 0 / 250 |

慢帧分解一律是 `sync=0 render=0 swap=33..84 ms` → **瓶颈在合成器/GPU，不在客户端**；
且卡顿成串出现（4–5 帧 ×34 ms，约每 42 帧一次），是 GPU 周期性的背压，不是客户端掉帧。
把 DeskCenter 的小组件全隐藏后卡顿从 7.6% 降到 4%；`barVisibilityMode=autoHide`、
停 `kos-data`、卸载 `kos_bridge`、停 plasmashell 都没有改善。

### 指针移动不是重活：软件光标那条结论已推翻（2026-11-05 复测）

本节原先写着"mtk-drm 没有 CURSOR plane，KWin 用软件光标，每次指针移动要重新合成整块
2160×1080，kwin 52% CPU"。**这个结论是错的**，两处都错：

1. **驱动本来就有 CURSOR plane**：`mtk_crtc_plane_type()` 把每个 comp 的**最后一块 OVL 层**
   注册成 `DRM_PLANE_TYPE_CURSOR`，`mtk_drm_drv.c` 还设了
   `mode_config.cursor_width/height = 512`，OVL 的格式表里也有 ARGB8888 —— 硬件光标是能用的。
   `/sys/kernel/debug/dri/0/state` 里看不出类型，这才被误读成"只有 6 个 OVERLAY"。
2. **实测指针移动几乎不耗 CPU**：用 uinput 注入设备以 60 Hz 发相对位移，kwin
   **0.0%**（空桌面 10 s 采样），shell 从 14.6% 涨到 16.9%；把指针推到屏幕底部沿 Dock
   横穿也还是 kwin 0.0%。对照"全屏动画客户端"那档 kwin 是 45-50%，所以合成负载是真的存在，
   只是**指针移动不产生合成负载**。

复测手法（之前那次 52% 的测量是注入器写错 ioctl 常量或算术单位错导致的假数据，别再引用）：
uinput 要按 `UI_SET_EVBIT=0x40045564` / `UI_SET_KEYBIT=0x40045565` / `UI_SET_RELBIT=0x40045566`
设置能力，`UI_DEV_SETUP=0x405c5503`、`UI_DEV_CREATE=0x5501`；注入是否真的到达 KWin 用
**`shakecursor` 特效**验证（摇动光标会在屏幕上画出圆环，spectacle 能截到）；CPU 百分比 =
`(utime+stime 差值) / 采样秒数`（100 Hz tick，别再乘 100，否则 14.6% 会显示成 146%）。

结论：**指针延迟不需要内核改动**，硬件光标已经在用；顺着"加 cursor plane"改 mtk-drm 是白费。
手指移动的观感差异来自 TouchpadEmulator 的 1:1 映射与面板触摸上报率，不是合成器。

### GPU 只暴露 238 MHz：已修好（2026-11-05）

- `panfrost: GPU DVFS table type 9, supported-hw 0x200` → 本机是 hw bin **9**，
  而板级 DTS 只给这个 bin 一条 `opp-supported-hw = <0x737>`（含 bit 9）的 238 MHz 点。
- 直接往 DTS 里加频点**不行**：`mtk-scpsys.c` 的 `scpsys_gpuldo_validate_dt()`
  把白名单 9 个 `{频率, 三档微伏, hw 掩码}` 写死，要求 GPU 的 OPP 表逐点精确命中、
  不多不少，否则整个 power-controller 不注册 → GPU 永远 deferred
  （症状：只有背光，`dmesg` 里 `supplier 10006000.power-controller not ready`）。
- 做法：DTS 加 `opp-365000000-hw9` / `opp-442500000-hw9`（`hw 掩码 0x200`，
  微伏**沿用** 238 安全点的 `859500/859500/862500`，只改频率、不动轨电压），
  同时在 `points[]` 白名单里补同样的两条（`patches/kernel/0038`）。
  **别加 520 MHz**：panfrost 的 gpu 时钟父频上限是 500.5 MHz（`clock rate = 500500000`），
  520 档会让帧时间翻倍（p50 17→33 ms）并触发 GPU 故障。
- 实测（A 机，全屏动画 + 60 Hz 指针，**同一干净会话内交错配对**）：

  | 上限 | 帧 p50 | p95 | 超 25 ms | 说明 |
  | --- | --- | --- | --- | --- |
  | 238 MHz | 21–49 ms | 71–102 ms | 43–59% | 每两帧掉一帧，帧率像 30 fps |
  | **442.5 MHz** | 17 ms | 35–36 ms | **7–8%** | 基本贴着 vsync，偶发一次长帧 |
  | 520 MHz（禁用） | 33 ms | 51 ms | 57.7% | 越过父频上限，另有 GPU 故障 |

  指针移动 60 Hz 时 kwin CPU 也从 ~52% 降到 ~36%。
  **测这个必须用新会话、且别反复重启测试客户端**：每起停一次 `quickshell -p ...`
  都会在 KWin 里留下一个失效的 layer surface（就是 `cannot be restacked` 那个已知缺陷），
  同一会话里连测 6 轮后 238 MHz 的晚帧率会从 43% 涨到 59%、MemAvailable 掉 500 MB，
  于是后测的那一档总是更差——交错配对 + 少量轮次才有意义。
- `cur_freq` 与 `clk_summary` 一致（442.5 时 `mfg_bg3d` = 442.499878 MHz），
  所以没有分频错配的问题。
- 注意 `Unhandled Page fault in AS0/AS1 at VA 0x...` 这类 panfrost 报错**在 238 MHz
  原配置下也存在**（17 s 内 60 条），不是提频引入的；提频后 365/442.5 档 17 s 内 0 条。

### 运行时开关：`gemini-config` 的 `gpu`（默认开）

高频档不是写死的：`gemini-config` 的 **GPU 高频** 开关（`gpu`，默认开）调用
`gemini-gpu-freq boost|stock`，开 = `min 238 / max 442.5 MHz` + `simple_ondemand`（空闲仍是
238 MHz，待机功耗不变），关 = 锁 238 MHz 省电降温（实测掉帧 4.6% → 8.4%）。开机由
`gemini-gpu-freq.service` 按 `/etc/gemini-config/state.conf` 应用；老 boot 镜像只暴露一档时
helper 会明确提示要更新 boot 镜像。

### 壁纸：plasmashell 其实画不出来，改由 KOS 接管（2026-11-05）

镜像里 `~/.config/plasmashellrc` 是 `ShellPackage=org.kos.desktop`，而 `org.kos.desktop` 是个
**LookAndFeel 包**（KOS 的锁屏/桌面皮肤），plasmashell 把它当 shell 包加载时拿不到桌面
containment —— 实测它**连 `plasma-org.kde.plasma.desktop-appletsrc` 都不建，一像素壁纸都不画**。
（把 ShellPackage 改回 `org.kde.plasma.desktop` 它立刻画壁纸，但同时冒出一条 Plasma 自己的
底部面板，等于两套 UI 叠加。）

所以壁纸必须由 KOS 自己画，plasmashell 在 NextKDE 镜像里是纯占 188 MB 的空转进程：

- `scripts/61-nextkde-bake.sh` 写 `~/.local/state/quickshell/kos/wallpaper.ini`：
  `mode=image` / `fitMode=crop` / `image=/usr/share/wallpapers/gemini/gemini-2160x1080.png` /
  `takeoverEnabled=true`；
- `rootfs/overlay-linux-gemini/usr/share/wallpapers/gemini/gemini-2160x1080.png` 是构建前用
  ImageMagick 从 Breeze `Next` 的 7680×2160 原图中心裁 2:1 再缩到面板原生的 **2160×1080**
  （纹理 8.9 MB；直接用原图是 66 MB）；
- `scripts/60-rootfs-inner.sh` 的 nextkde 分支写
  `/usr/lib/systemd/user/plasma-plasmashell.service.d/gemini-nextkde.conf`，内容是
  `ConditionPathExists=!/etc/gemini/nextkde.enabled` —— 只在 NextKDE 镜像里跳过 plasmashell，
  KDE 镜像没有那个标记文件，行为不变（用条件而不是 `mask`，免得记成 failed）。

实测：plasmashell 188 MB 消失，quickshell 从 624 涨到 667-683 MB（壁纸层自己的缓冲），
指针 60 Hz 时 kwin 占用 45.2/46.7%（plasma 画壁纸）vs 46.5/46.0%（KOS 画壁纸）——**完全一样**，
即少一个合成图层并没有让指针更便宜。净收益主要是少一个进程和一段确定性
（壁纸不再依赖 plasmashell 的隐藏默认 containment）。

### 全新构建自检：一次 `make rootfs-nextkde && make nextkde-bake` 就该带上全部优化（2026-11-05）

以前所有优化都是"先在设备上试、再就地改进 rootfs"，容易留下"只有当前这棵树有、下次构建没有"的
坑。2026-11-05 用一份 rootfs 副本（`ROOT=/home/hzy/nk-verify/rootfs make nextkde-bake`）跑了两遍
全新构建，抓出两个**增量构建看不出来**的缺陷，都已修：

1. **工具链文件缺链接期 `--sysroot`**：CMake 只把它塞进编译命令，链接时 clang 不会自己补，
   于是一旦 `.build` 被清空、从零 configure，就会在编译器自检阶段报
   `ld.lld: unable to find library -lc/-lstdc++/-lgcc_s` 然后整个 bake 失败（增量构建沿用缓存
   里的旧参数，看不出问题）。现在 `KOS_LINK_FLAGS` 里显式写了 `--sysroot=$ROOT` 和 `-L$ROOT/usr/lib`。
2. **`wallpaper.ini` 的属主改不动**：它写成后要 chown 到目标用户 1001，普通用户没权限，
   `set -e` 直接让脚本死在那里——后面的 glass、控制中心 QML、prebaked 标记、属主恢复全都没跑，
   构建看起来"成功"其实漏了四步。现在走 `sudo_`。

自检清单（新构建跑完直接核这些，全部应通过）：

| 检查 | 期望 |
| --- | --- |
| `~/.config/kwinrc` | 有 `glassEnabled=false`，其余三个 KOS 特效 `=true` |
| `ControlCenterPanel.qml` | 有 `    visible: true`；`_prewarming` 出现 9 次 |
| `~/.local/state/quickshell/kos/wallpaper.ini` | `takeoverEnabled=true`，属主 1001:1001 |
| `~/.config/systemd/user/{default,graphical-session}.target.wants` | 各 3 个 kos `*.service` 链接 |
| `~/.local/share/kos/platform/kwin/window-bridge.js` | 含 `kos-drain-commands`（上游补丁已打） |
| `~/.local/libexec/kos-platform` | 属主 1001:1001（不是宿主用户） |
| `/var/lib/gemini/nextkde.prebaked` | 本次构建的时间戳 + `v0.1.1 (2ca59a1)` |
| `/etc/systemd/system/multi-user.target.wants/` | **没有** nextkde 相关链接 |
| `/usr/lib/systemd/user/plasma-plasmashell.service.d/` | 有让位 drop-in |
| `/etc/systemd/user/*.service` | 7 个指向 `/dev/null` 的 mask |
| `/etc/xdg/kscreenlockerrc` | `Autolock=false` |
| `/etc/systemd/journald.conf.d/50-gemini.conf` | `SystemMaxUse=64M` |
| `/usr/share/fonts/noto-cjk/` | 只剩 `NotoSansCJK-{Regular,Bold}.ttc` |
| `~/.config/systemd/user/kos-shell.service.d/` | 有 `wait-compositor.conf` |

### 上游补丁：KWin bridge 的 50 ms 空轮询改成"入队唤醒"（2026-11-05）

`kos-platform` 和 KWin 之间的命令是**拉模型**：KWin 里的 `window-bridge.js` 每 50 ms 调一次
`org.kos.Platform.TakeCommand` 抽队列。队列 99% 时间是空的，于是整个会话期间每秒白跑 20 次
D-Bus 往返——A 机实测这部分值 **1.9% 单核**（daemon 的 `QDBusConnection` 线程每次都醒），
把轮询间隔改成 100 s 后 `kos-platform` 从 3.9–4.0% 掉到 2.1%，很干净地归因。

KWin 的脚本 API 只能往外调（`callDBus`），daemon 没法直接插进脚本，所以用它的
`registerShortcut` 当反向通道：

- `kwin/window-bridge.js`：注册一个**没有键位**的快捷键 `kos-drain-commands`（不会占用户按键），
  被调用时立刻抽一次队列；平时的定时器只当兜底，放慢到 500 ms，收到命令后 600 ms 内仍保持
  50 ms 的急停档。
- `platform/src/kwin/KWinBridge.cpp`：`Enqueue()` 之后调
  `org.kde.kglobalaccel /component/kwin invokeShortcut "kos-drain-commands"`（平台本来就
  这样触发 Plasma 的 Overview），并按 20 ms 限流，避免连点时刷爆 kglobalaccel。

实测（A 机）：空闲 `TakeCommand` **120 次/6 s → 12 次/6 s**（20/s → 2/s），
`kos-platform` 空闲 **3.9–4.0% → 2.3%**，命令从入队到桥接取到 **37–52 ms**
（慢轮询档是 500 ms，说明走的是唤醒键；这个数字还含 journald 落盘延迟）。

补丁位置 `patches/nextkde/0001-window-bridge-drain-on-demand.patch`，`scripts/61-nextkde-bake.sh`
在 `git reset --hard` 之后自动 `git apply`（已应用则跳过，上下文漂移则报错退出）。
两个已试过但不可行的唤醒通道，别再试：`workspace.cursorPosChanged` 能连上但在这台机器上
从不触发（`workspace.cursorPos` 恒为屏幕中心 1080,540，Wayland 下脚本侧没维护），
`workspace.desktop*` 之类的信号只在动作**完成之后**才发，帮不上"命令还没执行"的忙。

### QuickSearch 不需要预热，空闲 CPU 也不是面板/小组件/壁纸（2026-11-05 量完）

控制中心那套 unmap→重映射的 1.9 s 罪名**不适用于 QuickSearch**。同一台机上量到：

| 场景 | quickshell CPU |
| --- | --- |
| 外壳重启后 40 s 起连开 4 次 QuickSearch | 0.39 / 0.28 / 0.41 / 0.23 s |
| 长会话里连开 2 次 | 0.30 / 0.23 s |
| 已预热的控制中心（对照） | 0.27 / 0.55 s |

也就是 QuickSearch 首开就已经在"已预热"的水平，没有一次性 polish 罚款，加 `_prewarming`
只是复杂度，没有可测收益——**不做**。之前记的 0.34/0.69 s 是全新会话首次 app 搜索、
图标要从磁盘冷加载时的数字。

**打字**才是值得关注的路径，但也已经够便宜：用 uinput 键盘注入（EV_KEY + `UI_SET_KEYBIT`,
12 键/秒）交错测量 → 空闲 15.9/15.0%，关闭状态打字 14.6/16.9%，打开 QuickSearch 打字
17.6/16.5%，即 **+1.0~1.5% 单核，约 1 ms/键**。第一次 app 模式搜索曾量到 27.8%，那是
图标首次冷加载的一次性成本，不是稳态。

**空闲 ~15% 单核的归属**（都做了 A/B，结论是"都不是"）：隐藏控制面板内容
`contentItem.visible: panel.isOpen || panel._prewarming` → 14.6%（基线 15.0%）；隐藏全部
DeskCenter 小组件 → 14.2%；关掉壁纸接管 → 14.3%。线程分解是主线程 8.5% + 3 个
QSGRenderThread 合计 ~3%，剩下的属于顶栏/时钟/实时小组件这类每秒更新的常态开销，
不要再往这三处找。

顺带记两个命令行细节：`qs -c kos ipc call quicksearch` 的 `toggle`/`show` **必须带模式**
（`app` / `window` / `clipboard`，否则报 "Too few arguments"）；uinput 键盘注入的能力位是
`UI_SET_EVBIT=0x40045564` + `UI_SET_KEYBIT=0x40045565`，按键码 a/b/n…=30/48/49。

### 内存：再省 ~240 MB，掩掉 KOS 用不到的 Plasma 辅助进程（2026-11-05）

字体裁完之后最大的一块浪费不在 KOS 里，而在**为了跑 plasmashell 而带起来的 Plasma 会话全家桶**：
这些单元全在 `plasma-core.target` 下、本身没有 `WantedBy`，在 KOS 桌面上一个都不干活。

| 单元 | RSS | 在这台机器上 |
| --- | --- | --- |
| `plasma-kaccess` | 66 MB | 无障碍键盘助手（粘滞键/筛选键），不用 |
| `plasma-kactivitymanagerd` | 69 MB | KDE「活动」；KOS 自己的 ActivityUsage 不走它 |
| `plasma-gmenudbusmenuproxy` | 37 MB | GTK 全局菜单 DBus 代理，不用 |
| `plasma-xembedsniproxy` | 33 MB | 只服务 X11 托盘图标，镜像里没有 X11 程序 |
| `xdg-document-portal` | 24 MB | flatpak 文档访问，用不到 |
| `at-spi-dbus-bus` + registry | 10 MB | 无障碍总线 |
| `kde-baloo` | 小 | 文件索引器，在 eMMC 上白耗 I/O |

做法是在 `scripts/60-rootfs-inner.sh` 的 nextkde 分支里把它们的名字软链到 `/dev/null`
（`/etc/systemd/user/<unit>.service → /dev/null`），不是删除包——升级 Plasma 不会把它们拉回来，
想恢复只要删掉链接。**故意保留** `plasma-polkit-agent`（GUI 提权弹窗）、`ksecretd`、
`plasma-kded6`、`xdg-desktop-portal`（截图/录屏）和 **Xwayland**（以后可能要跑 X11 程序）。

A 机实测（重启后 2 min）：MemAvailable 1.92 → **2.09 GB**，AnonPages 1.09 → **0.99 GB**，
进程榜里上述七个全部消失，空闲 shell 仍然 15.3%（掩码不改变 shell 的常态开销），
`systemctl is-system-running = running`，整次启动的 warning 集合与掩码前**逐条相同**（没有新增噪音），
桌面截图（bar / 托盘图标 / DeskCenter / Dock）与掩码前一致。

### 内存构成：不是泄漏，是 CJK 字体（2026-11-05 量完并裁掉）

先定性：**没有泄漏**。重启 kos-shell 后 RSS 就是 811 MB，稳定在 784 MB，之后连做 60 次弹窗
开关（控制中心 / QuickSearch / 启动器 + Overview 各 15 次）再空闲 4 min，RSS 变化 ≤ 3 MB，
`RssAnon`/`RssFile`/fd 数都不动。（早先读到的 595 MB 是刚启动未预热时的中途值。）

构成（`smaps` 求和 785 MB）：

| 项 | 大小 | 说明 |
| --- | --- | --- |
| anon 匿名 | 380 MB | 47 个 4-14 MB 的块，纹理/后台缓冲（2160×1080 一帧 ≈ 8.9 MB） |
| **CJK 字体** | **215 MB** | NotoSansCJK Bold 97 + Medium 77 + Regular 40（+Serif） |
| Qt6 库 | 129 MB | libQt6Gui/Quick/Qml/Core… |
| libLLVM + libgallium | 33 MB | panfrost 的着色器编译器，砍不掉 |
| 其他 /usr | ~30 MB | 加密库、quickshell 本体等 |

字体为什么这么大：`noto-fonts-cjk` 装 7 个 Sans 字重 + 7 个 Serif，**每个 TTC 16-27 MB**，
而 Qt 只要用到某个字重就把整份 TTC 读进内存，界面刚好用到了 Regular + Medium + Bold。

裁剪（`scripts/60-rootfs-inner.sh`）：只留 `NotoSansCJK-{Regular,Bold}.ttc`，删掉其余 Sans 字重
和全部 Serif，`fc-cache -f`，并在 `/etc/pacman.conf` 写 `NoExtract` 防止升级又装回来。

效果：**quickshell RSS 785 → 612-647 MB（−110~150 MB）**，`gemini-rootfs.tar.zst` 1.5 → 1.3 GB，
截图对比文字粗细/中文渲染无差别。剩下的大头是那 ~400 MB 匿名纹理（DeskCenter/壁纸/图标），
以及只为壁纸活着的 plasmashell（203 MB）。

#### 补记：预热少了一个 Timer，导致控制中心「点不开」（2026-11-05 修）

预热那段补丁里 `_prewarm()` 会调 `_prewarmClose.restart()`，但落地到镜像/设备的那一版**没有定义
`_prewarmClose` 这个 Timer**，于是：

- `_prewarming = true` 已经生效，紧接着抛 `ReferenceError: _prewarmClose is not defined`；
- 少了后面那句 `_prewarming = false`，这个标记**永久为 true**；
- 而 门禁是 `contentItem.opacity: panel._prewarming ? 0 : …`、`enabled/mask/grabFocus` 同样被它门住，
  结果面板既不可见也点不动 —— 用户看到的就是「右上角控制中心点不开」。

日志里的证据：`journalctl -b _SYSTEMD_USER_UNIT=kos-shell.service | grep ReferenceError` 有若干条
`ReferenceError: _prewarmClose is not defined`。生成补丁的脚本（`scripts/61`）本身是完整的，坏的是
当时手工打进 rootfs/设备的那份，所以**只有那台机器坏**。

现在的写法（`scripts/61` 与镜像一致）还顺手补了三个洞：

- `_prewarmClose` 只在 `panel.isOpen` 时才去关，避免用户在这 2.5 s 内自己打开面板被它反手关掉；
- 关完之后等 450 ms（`_prewarmDone`）再放开 `_prewarming`，否则关闭动画会被看见（panel 会闪一下）；
- 加了一个 15 s 的兜底 Timer：只要 `_prewarming` 卡住且面板没开，就强制放开——**这类"标记卡住 =
  UI 永久失效"的补丁必须有兜底**，否则下次再写错一个 id，整场会话都没控制中心。

验收：修后 `ReferenceError` 不再出现；用 uinput 注入指针点**最右侧那个开关胶囊**（2160×1080 下
约 `(2132, 17)`，`bar` 里由 `ControlCenterToggle` 实现）能弹出控制中心，再点一次收起；
`qs -c kos ipc call control-center toggle` 也能开合并正常渲染。

⚠️ 别把它和**齿轮图标**搞混：齿轮（约 `(2067, 17)`）打开的是 KOS 的「设置（外观/主题）」独立窗口。
图标从左到右大致是：`«` 收纳展开(≈1935)、托盘(≈1970)、网络(≈1999)、电池(≈2032)、设置齿轮(≈2067)、
通知铃(≈2095)、控制中心胶囊(≈2132)。

⚠️ 用 uinput 注入指针做点击测试时的两个坑：① **相对移动会被 libinput 的指针加速缩放**，所以
"移动 N 像素"落不到指定像素上（想精确点击几乎必然点偏，先前的误判就是这么来的）；正确做法是
建一个**绝对坐标**设备（`UI_ABS_SETUP` + `ABS_X/ABS_Y` 值域 0..2159 / 0..1079 + `BTN_LEFT`，
`struct uinput_abs_setup` 是 28 字节：`u8 code` + 3 字节填充 + `input_absinfo` 六个 i32）。
② 面板打开时的截图约 1.10 MB、关闭约 1.05 MB，用体积当判据不可靠（差异太小），
要看裁剪图确认。

### 控制中心打开卡顿：面板被 unmap（2026-11-05 修）

现象：右上角控制中心**每次**点开都明显卡。实测（A 机）打开和关闭各烧掉 **~2.0 s 单核 CPU**，
全部在 quickshell 进程的 **GUI 线程用户态**（`/proc/<pid>/stat` 的 utime），kwin 只有 5-10%：

| 面板 | 每次打开耗 CPU |
| --- | --- |
| 控制中心 | **2.0 s** |
| QuickSearch | 0.3-0.7 s |
| Overview | 0.1-0.2 s |
| 应用启动器 | 0.1-0.2 s |

排查过程（每一步都实测过，所以列出来免得重复走）：与 `glass` 特效无关（加载/卸载一样）、
与外观配置无关（liquid/blur 全零、frosted、widgetStyle=glass、cornerExponent=2 全无变化）、
与渲染后端无关（软件渲染 1.6 s），也不是 `ControlCenterService.refresh()`、壁纸取色
（`WallpaperColorSource`）、blur region 发布、`layer.enabled`（squircle 遮罩）——
这些改完全都仍是 2.0 s。`eu-stack` 采样显示主线程在 **QV4 JIT** 里跑，
`QSG_RENDER_TIMING` 抓到单帧 `polish=287 ms` + `blockedForSync=269 ms`：即打开时整棵
面板子树一起重新 polish（所有绑定重算）。

根因是面板窗口 `visible: popupMotion.mapped`——关一次就 unmap，场景图被丢掉，下次打开
从头 polish 一遍。修法：**窗口常驻映射**，靠已有的 `contentItem.opacity`（关闭时 progress=0）
和 `mask`（关闭时 `emptyRegion`，点击照常穿透）隐藏：

```qml
// desktop/modules/bar/ControlCenterPanel.qml
-    visible: popupMotion.mapped
+    visible: true
```

实测：每次开/关从 **2.0 s 降到 0.2-0.8 s**，空闲 CPU 反而更低（shell 4.8% / kwin 3.9%）。

还剩"shell 启动后的第一次打开仍要 ~2 s"这一项，用**预热**解决：启动 8 s 后静默走一次
真实开关路径（`ControlCenterService.toggleRequested()`，此时 `_prewarming=true` →
`contentItem.opacity=0`、`mask=emptyRegion`、不抢焦点，用户看不见也点不到），2.5 s 后
自动关掉；这一次把 polish 成本挪进开机窗口（时间线上 shell 启动后约 19-21 s 烧掉 ~2.5 s），
用户第一次点就只剩 **0.2-0.8 s**。

两个坑记下来：① 预热**必须走真实开关路径**，直接在 QML 里调 `coordinator.openAll()`
不算数（实测首次打开仍是 1.8-2.0 s，因为真正贵的部分在 `toggleControlCenter` 这条链上）；
② 静默预热用 `opacity: 0` 还是 `0.004` 效果一样（渲染与否都不影响，贵的是一次性绑定求值）。

以上两处都由 `scripts/61-nextkde-bake.sh` 在 `kosctl install` 之后用 python 锚点补丁
写进镜像（上游改了这些行会直接报错，不会静默失效）。

### 残余掉帧：只有 glass 特效（2026-11-05 定位完）

把四个 KOS KWin 特效在运行中逐个 `unloadEffect`/`loadEffect` 二分（同一会话、同一个
动画客户端、不重启客户端，避免 layer surface 泄漏干扰）：

| 加载情况 | p95 | max | 超 25 ms |
| --- | --- | --- | --- |
| 四个全卸载 | 19 ms | 37 ms | 0.2% |
| **只 glass** | 24 ms | 79 ms | **4.8%** |
| 只 kos_bridge | 19 ms | 27 ms | 0.1% |
| 只 kos_dock_window_animation | 19 ms | 22 ms | 0.0% |
| 只 kos_context_menu_input | 19 ms | 30 ms | 0.1% |

结论：**`glass.so` 是唯一的代价来源**（它是 blur 实现，每帧参与 bar/dock/DeskCenter
的合成；它的 continuous-corners 着色器在这块 panfrost/GLES 上还编译失败——
`kwin/kos-bridge/windowappearance/continuousclip.cpp` 把 `#extension` 插在
`#version` 之后，Mesa 直接报 `#extension directive is not allowed in the middle of a
shader`，只能走 fallback）。镜像里已改为 `kwinrc [Plugins] glassEnabled=false`
（`scripts/61` 落盘），实测 **0.54% 晚帧、p95 19 ms**，Dock 玻璃底略平、其余外观一致。

另外确认：**指针移动不是代价**（动画进行中加 60 Hz 指针：4.2% → 4.6%，几乎不变），
之前"指针 52% CPU"是空桌面下每次移动重合成整屏的绝对值；**调频切换也不是原因**
（pin 442.5 = 4.3% vs governor 4.6%），但 **pin 238 = 8.4%**，所以 442.5 上限确实必要。

### 结论：往 60 fps 走的可选路线

1. **减少被合成的层/面积**：DeskCenter 现在是整屏透明 ARGB 面板，
   每帧都要和壁纸、bar、dock 一起 blend；把它改成只覆盖小组件网格（或让 bar/dock 不透明），
   实测等价于“停掉 kos-shell”那一档 → 0 掉帧。这属于上游 KOS 的改动，需要在 QML 侧做。
2. ~~改 GPU DVFS 设计~~ 已完成：见上面「GPU 只暴露 238 MHz：已修好」，
   365/442.5 MHz 两档已进 DTS + 内核白名单。
3. 用 CPU 合成**不可行**：KWin 6 只有 OpenGL 合成后端（QPainter 后端已删除），
   llvmpipe 要在这块板上达到 60 fps 需要 ~140 MP/s 的混合吞吐，4×A53/A72 做不到。

### 内存构成（A 机实测）

`quickshell 594–648 MB`、`kwin_wayland 220 MB`、`plasmashell 197 MB`、`fcitx5 97 MB`、
`kded6 87 MB`、`kos-platform 69 MB`；`MemAvailable ≈ 1.9 GB / 3.7 GB`，zram 交换区**一次没用过**
（即没有真正内存压力，占用来自 2160×1080 多图层 shell 的纹理）。想省 ~200 MB 可以让 KOS
接管壁纸（`takeoverEnabled=true` + 静态图）后停掉 plasmashell，代价是要处理壁纸来源。
