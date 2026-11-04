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
| 刷机包 | `out-gemini/gemini-archlinux-x25-wifi-spflash-nextkde.zip`，1 847 898 030 B，sha256 `c15b00fb1b77a44b604fbd49015acb2c5d7039d6e29e1d71dfac431bf33a3190` |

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

## 风险 / 需要注意

- **Mali-T880（panfrost）+ 液态玻璃**：NextKDE 的模糊/玻璃效果靠 shader，T880 是
  Midgard，性能有限。如果卡顿，先在 NextKDE 设置里关模糊/玻璃，或降
  `KOS_*` 里的效果开关（上游文档 `docs/AppearanceArchitecture.zh-CN.md`）。
- **内存**：Quickshell + KWin + 浏览器在 2 GB 上很紧，建议开 zram（镜像默认有）并少开标签页。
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
