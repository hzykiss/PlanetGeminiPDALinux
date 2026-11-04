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

镜像能刷、能启动，但**还没到可用状态**，结论如下（下次继续从这里开始）：

正常的部分：

- 内核/initramfs 用 KDE 镜像那套 `#104`，`systemd` 15 s 起来、`systemctl is-system-running`
  是 `running`；`kos-platform`、`kos-data`、`quickshell` 都能跑，`kos-platform` 会
  正常接管 KWin bridge、修快捷键、读 shell 配置；
- 桌面壁纸 + 大时钟（KOS 的 DeskCenter）确实画出来了 → 说明 quickshell 能连上 KWin、
  能拿到输出尺寸（2160×1080，旋转正常）；
- `~/.local/share/kos/release.json` 显示 `0.1.1 / 2ca59a1`。

挡路的三个问题：

1. **bar / dock 完全不显示**。控件的 layer surface 确实建了（KWin 给它预留了
   35 px `barReservedHeight`，dock 的 `dockRect` 也在屏幕内），但屏幕上只有壁纸；
   之后起的普通窗口（`konsole`）也**不显示**，时钟冻在启动那一刻。
   KWin 日志里不停刷
   `Workspace::raiseWindow: closed window KWin::LayerShellV1Window(...) cannot be restacked`，
   看着像是 KOS 的 KWin 插件（`kos_bridge` / stage / overview）把合成器卡在某个
   冻结的画面上。下一步该验证：卸载 KOS 的 KWin 效果 + 用 `git ls-remote`/上游 issue
   对齐 KWin 6.8.2 的 layer-shell 行为，或者先用 `kosctl uninstall` 的路径把
   `kwinrc` 里的 KOS 效果全关掉再试。
2. **`kos-*` 用户单元开机不自启**。`systemctl --user show graphical-session.target -p Wants`
   里确实有 `kos-platform/kos-data/kos-shell`，但这次会话里三个都是 `inactive`；
   手动 `systemctl --user start kos-*` 之后才跑起来。也就是说 `graphical-session.target.wants`
   这条启用方式在本镜像的会话启动路径下**没有生效**（本镜像的 Plasma 会话是 tty1
   登录 shell 直接 `startplasma-wayland` 拉起来的）。修法候选：加 drop-in
   `graphical-session.target.d/50-kos.conf` 写 `[Unit] Wants=kos-shell.service ...`，
   或在 `gemini-nextkde` 的 prebaked 分支里 `systemctl --user start` 一次。
3. **`gemini-nextkde-install.service` 在预编译镜像里应该直接 disable**：它带
   `Wants=network-online.target`，而机器没网时 `systemd-networkd-wait-online` 长时间
   不结束，`multi-user.target` 一直被挂在 `waiting`（`systemctl is-system-running`
   卡在 `starting`，`systemctl list-jobs` 能看到 job 排队）。`ConditionPathExists` 只
   决定"要不要执行"，不解除 ordering 等待。

其它要补的：

- **截图工具**：NextKDE 镜像的包列表里没有 `spectacle`（KDE 镜像有），`gemini-screenshot`
  的 KDE 分支和 `grim` 都用不了（`grim` 要 `zwlr_screencopy_manager_v1`，KWin 不实现）。
  真机自测截图用：`su gemini -c "XDG_RUNTIME_DIR=/run/user/1001 WAYLAND_DISPLAY=wayland-1
  DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1001/bus spectacle --fullscreen
  --background --nonotify --output /tmp/x.png"` —— **必须给 `DBUS_SESSION_BUS_ADDRESS`**，
  否则 spectacle 静默不出图。
- `quickshell` 常驻 **635 MB RSS**（2 GB 机器），启动阶段还有一堆
  `PimWidgetService ... widget-snapshot.json failed` 的刷屏警告。
- `kwin_wayland` 日志 `KOS: No config file found, using defaults`（KOS 的 KWin 插件配置）。

回滚（本次实际做法，170 s 刷回 + 启动约 40 s）：

```bash
DEVICE_PASSWORD=gemini ./scripts/81-spft-flash.sh -p linux --reboot 10.15.20.83 \
    out-gemini/gemini-rootfs-kde.img
```
