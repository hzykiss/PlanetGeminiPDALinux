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
  └─ ~/.zprofile  →  exec niri-session   （重入时靠 *_EXECUTION_STRING 守卫跳过，见下）
       ├─ systemctl --user import-environment
       ├─ dbus-update-activation-environment --all
       └─ systemctl --user --wait start niri.service
            └─ niri --session          (Type=notify, BindsTo=graphical-session.target)
                 ├─ graphical-session.target
                 │    └─ dms.service   ← /etc/systemd/user/graphical-session.target.wants/dms.service
                 └─ config.kdl spawn-at-startup:
                      swaybg、fcitx5 -d、polkit-gnome、cliphist、gemini-tray
```

### `niri-session` 的登录-shell 重入（2026-12-15 上机踩到，必须保留守卫）

`niri-session` 发现自己在登录 shell 里（`$SHELL` 在 `/etc/shells` 且 `$1 != -l`）时会
`exec bash -c "exec -l '$SHELL' -c '$0 -l $*'"`，即**再开一个登录 shell**。
而 Gemini 的会话正是从 `~/.zprofile` 里 `exec niri-session` 起来的，那个重入的
`zsh -l -c 'niri-session -l'` 会**再读一遍 `~/.zprofile`** → 无限递归
（实测：`niri-session` 烧 32% CPU 空转、`niri.service` 永远 inactive、只有黑屏+光标）。

守卫（`scripts/rootfs/desktops/niri.sh` 的 `desktop_profile()`，已进镜像）：

```sh
case "${ZSH_EXECUTION_STRING}${BASH_EXECUTION_STRING}" in
    *niri-session*) ;;                 # 是 niri-session 的重入 → 什么都不做
    *) exec niri-session ;;            # 原始登录 shell → 正常启动会话
 esac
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

## 渲染（panfrost）：niri 不再走软光栅（2026-12-18 实测更正）

这台机器只有 `card0`（mediatek-drm）能扫描输出，panfrost 只有 `renderD128`。
但 niri 26.04 支持在 `config.kdl` 里指定 render node：

```kdl
debug {
    render-drm-device "/dev/dri/renderD128"
}
```

niri 会选 panfrost 用 `renderD128` 渲染，再自动配同卡的 primary node，显示仍走
`card0` 的 DSI-1。日志会有一条 `card1` 不能加载 resource handles 的预期告警
（`Operation not supported (os error 95)`），随后正常输出 1080x2160@65。

以前认为“niri 自己必须 kms_swrast”，把 `niri.service` 设成
`LIBGL_ALWAYS_SOFTWARE=1`；实测概览/大面积重绘时 CPU 明显偏高、滑动更容易掉帧。
现在 niri 和 DMS 都走 panfrost：

| 位置 | 值 | 作用范围 |
| --- | --- | --- |
| `/etc/systemd/user/niri.service.d/50-gemini.conf` | `LIBGL_ALWAYS_SOFTWARE=0` | niri 进程本身（`niri.service` 的 Environment） |
| `/etc/systemd/user/dms.service.d/50-gemini.conf` | `0` | 只覆盖 DMS（保险） |
| `~/.config/niri/config.kdl` 的 `environment {}` | **不设 LIBGL** | 写进 config 或 environment.d 会把变量传给子进程/整个 user manager |

**不要**写进 `~/.config/environment.d/90-niri.conf`：`niri-session` 会
`import-environment` + `dbus-update-activation-environment --all`，等于把设置灌给
整个 user manager 和 D-Bus。排障时临时把 niri 的 drop-in 改回 `1` 即可回到 kms_swrast。

### DMS 桌面右键交互层（移动鼠标时 CPU 偏高）

DMS 在 niri 上开启 `desktopContextMenu` 时会额外映射全屏的 `dms:desktop-input` 层。
实测鼠标在桌面上移动时，DMS 每秒产生约 46 次 panfrost 渲染、qs 约占 6% 单核；
关闭后约 1 次/秒、qs <1%。niri 镜像默认在 `~/.config/dms/settings.json` 里写
`"desktopContextMenu": "off"`。需要桌面右键菜单时可在 DMS 设置里改回 `auto`，
代价是移动指针时多一份 DMS 重绘。

## 指针移动/启动优化（2026-12-19 固化）

这三项都由构建流程带入镜像，设备侧不需要手工改：

1. **niri 本地补丁**（`patches/niri/0001-optimize-pointer-motion-hot-paths.patch`，上游固定 tag
   `v26.04` / `8ed0da44`）：
   - `ext_workspace` 无客户端时不再每帧构建/遍历 HashMap；manager 销毁后清缓存，下一次
     bind 后的 refresh 正常重建。DMS 实际走 niri IPC，不使用该协议；
   - 指针移动已算过 `contents_under` 时，`pointer_contents_fresh` 让紧随其后的
     `refresh_pointer_contents()` 不重复做一次全屏 surface hit-test（其他会改变场景/重绘的
     入口清掉标记）；
   - `CursorManager` 缓存最近一次 `(CursorIcon, scale, XCursor)`，避免每帧/动画检查反复查
     `RefCell<HashMap>`，reload 主题时清空。
   注意：`on_pointer_motion` 末尾的 `queue_redraw_all()`（上游）仍是必要的光标位置更新，
   DMS/客户端 frame callback 仍会触发；这项只削掉重复查找/构建，不改变渲染后端。
2. **DMS 启动**（`scripts/rootfs/desktops/niri.sh` 生成的
   `/etc/systemd/user/dms.service.d/50-gemini.conf`）：`DMS_DISABLE_HOT_RELOAD=1`（镜像的
   48 MB 运行时 shell 目录是只读拷贝，不需要 Quickshell watchFiles）、`DMS_DISABLE_CAVA=1`
   （cava 未安装）、`DMS_DISABLE_POLKIT=1`（niri 已 spawn polkit-gnome，DMS 自带的
   PolkitService 再注册只会冲突）。**不关** `matugen`：Dynamic/Material You 取色依赖它；
   也不关默认音乐/天气控件。重启时间实测约 15 s（其中 Quickshell 首个日志约 10 s、
   QML 初始化约 5 s），旧设置的 30–40 s 是 DMS 与 niri/主题/热重载叠加的结果。
3. **开机 boost**（`rootfs/overlay-linux-gemini/usr/local/bin/gemini-boot-boost`）：现在除
   `plasmashell` 外也识别 niri 会话语义下的 `dms` 和 `qs`，不绑 `niri` 本体（避免 swaybg/
   fcitx5/托盘等子进程继承 A72 绑核）；A72 上线后把桌面壳暂时绑 CPU 8,9 并提一点优先级，
   收尾恢复 CPU online/nice/ionice 再 `gemini-cpufreq apply`。提前收尾：plasmashell 跑满
   25 s 或 `qs` 跑满 12 s（`PLASMA_READY_SECS`/`NIRI_READY_SECS` 可调），最长仍受
   `BOOST_SECS`/`--seconds` 限制。

构建侧：`scripts/61-niri-bake.sh` 在**宿主**用 rustup aarch64 target + rootfs sysroot 交叉编译
niri（不在 qemu 里从源码编），reset 到 `NIRI_REF` 后套 `patches/niri/*.patch`；同时把 Smithay
钉到 `ff5fa7df`（`out-gemini/cache/smithay-src`）并应用 `patches/smithay/*.patch`，通过 Cargo
`[patch]` 让 niri 用本地 Smithay 编译。默认 strip（137 MB → 约 23 MB）并安装到 rootfs 的
`/usr/bin/niri`；装完自动跑一次 `gemini-image-patches --root`（快捷键总览标题“快捷键帮助”）。
脚本按补丁/提交/脚本哈希缓存二进制在 `out-gemini/cache/niri-build/`，niri 源码在
`out-gemini/cache/niri-src/`，Smithay 源码在 `out-gemini/cache/smithay-src/`，cargo 增量目标在
`out-gemini/cache/niri-target/`（`NIRI_FORCE=1` 可强制重编；`NIRI_STRIP=0` 可保留调试符号）。
`scripts/60-rootfs.sh` 在 `DESKTOP=niri` 的 rootfs 容器完成后、打包前会自动调用；改完补丁后
可 `make niri-bake` 手工重编 + repack。

实测（B 机，60 Hz 合成指针移动 240 次）：0001 版本带符号基线约 444.5M cycles、优化版约
366.2M cycles（不同次采样有波动，约 −18%）；`ext_workspace::refresh`、重复
`contents_under` 从热点消失，优化版 perf 仍看到 DRM atomic/Panfrost、内存分配和
`PointerHandle::motion`。

## 2026-12-20：cursor-only 快速渲染与 window rules generation

在 0001 之上新增 `patches/niri/0002-cursor-only-fast-redraw-and-rule-cache.patch` 与
`patches/smithay/0001-drm-compositor-cursor-only-frame.patch`（上游 niri `v26.04` /
Smithay `ff5fa7df`）：

1. **cursor-only 快速路径**：纯指针移动引起的重绘只更新 DRM cursor plane（通过 Smithay
   `DrmCompositor::queue_cursor_only_frame` 提交 partial atomic），跳过全场景合成；不适用
   （锁屏、弹窗、调试叠加、未完成动画、元素形状/commit 变化等）时自动回退原全量渲染。
2. **`pointer_contents_fresh` 持久化**：同一次指针位置不重复做 `contents_under` hit-test；
   约束/捕获/全量重绘等会清掉标记。
3. **window rules generation**：`refresh_window_rules()` 只在窗口状态变动 bump 的全局
   generation 变化时重算，不再每帧重复求值。

实测（B 机）：
- 受控 A/B（重启后空桌面、丢弃 DMS 启动首轮）：niri 稳态 10.55%（10.4/10.7）→ 9.7%
  （9.8/9.6），约 −8%；motion 期间 niri 7.0% user + 2.4% sys。首轮带窗口测试的
  12.6%→7.3-8.0% 包含设备/DMS 状态差异，不能作为稳定收益。
- perf 剩余热点主要是内核 DRM atomic（`drm_mode_atomic_ioctl`、`queue_work_on`）、
  EGL/libgallium、内存分配与事件循环。
- 交互回归：foot 打开/点击聚焦/键盘输入、DMS 搜索框弹出/输入/Esc、overview 开关、
  workspace 切换均正常，无 niri panic/ERROR 日志；真实触摸滑动手感仍待按验收步骤复验。
- 构建缓存/源码默认全部在 `out-gemini/cache/`，不使用 `/tmp`（宿主 /tmp 是 tmpfs）。
- **固化与上机验证（2026-12-20）**：`DESKTOP=niri make niri-bake` 重新打包出
  `out-gemini/gemini-rootfs-niri.img`（sha256
  `11ee0b20343125103d2be3c3fcf6b6c54e5f19d9935544b0514de98a0942cfbe`）；镜像内
  `/usr/bin/niri` md5 `7372c75d406918c0f286877167986483`。已用 SPFT 刷入 B 机
  （`0x5b3ff93b`）`linux` 分区（176 s）：重启后 `7.3.6-gemini`、`running`、失败单元 0、
  `niri.service`/`dms.service` active、Wi-Fi `192.168.88.184/24`；A 机离线未刷。

## 与 KDE 镜像对齐的桌面能力

- **触摸**：绝对模式由合成器处理（面板 `rotation` + niri）；相对/触摸板模式由
  `gemini-touchpad.service` + `TouchpadEmulator`（overlay + 公共阶段编译），开关
  `gemini-config nonint do_touchpad 0|1`，默认相对。
- **键盘**：`/etc/keyd/default.conf`（Fn 层）+ `pmic.conf`（Esc/电源键）与 KDE 相同；
  niri 快捷键把 **Alt 设为 `mod-key`**（`Mod+…` 即 Alt+…），同时保留旧的整套
  **Ctrl+Alt+…** 作为兼容键位（如 Ctrl+Alt+C 行为不变）；Gemini 没有 Super 键，Fn 被 keyd 占作符号层。
  **Alt+H**（以及 Alt+Slash / Ctrl+Alt+Slash）弹出 niri 快捷键悬浮总览；Ctrl+Alt+H 仍保留为向左聚焦。
  总览条目控制在 28 条核心快捷键，保证在默认 1.5 倍缩放（1440x720 逻辑分辨率）下**完整显示不被裁切**：
  说明全部为简体中文（`hotkey-overlay-title`），并用 `hide-not-bound` 过滤未绑定项；媒体键、工作区数字
  直达、±10% 列宽/窗口高度、`Ctrl+Print` 等次要/独立项不再进总览（**键位功能仍保留**）。
  硬编码标题 `Important Hotkeys` 由 `gemini-image-patches` 改成「快捷键帮助」，niri 重启/重新登录后生效。
- **截图**：`gemini-screenshot`（keyd Fn+R）在 niri 下走 `niri msg action screenshot-screen`
  —— 依赖 glob `NIRI_SOCKET`，因为 `niri msg` 不从 `WAYLAND_DISPLAY` 推导 socket 名。
- **托盘**：`gemini-tray`（2026-12-20 起为 C 单进程，FM + GNSS 合并）由 `config.kdl` spawn，注册
  StatusNotifierItem 失败会每 10 s 重试，等 DMS 的托盘宿主就绪。图标解析有两个只在
  niri/DMS 上才暴露的坑，见下一节。

### 托盘图标：两个只有 niri/DMS 才暴露的坑（2026-12-15 上机定案）

症状：顶栏里 FM/GNSS 两个图标先是**品红色方块**，把 hicolor cache 修好后 FM 正常、
GNSS 仍然不见。两个独立原因，缺一不可：

1. **`hicolor/icon-theme.cache` 是在 overlay 之前生成的**。构建时 pacman/包内 hook 做的
   那份（4776 B）里 `strings … | grep -c gemini` = 0，而 Qt 的 `QIconLoader` **优先读 cache**。
   所以两种表现：
   - KDE（`KIconLoader` 直接扫目录）从来不出问题 —— 这也是它一直没被发现的原因；
   - DMS（Quickshell）按 `IconName` 查 `gemini-fm-off` / `gemini-gnss-off`，cache 里没有
     → 画成品红占位块。
   修法已固化进 `scripts/rootfs/build.sh` stage 10（overlay 之后）：
   `in_root` 里跑 `gtk-update-icon-cache -f -t /usr/share/icons/hicolor`。
   现场手工验证：`gtk-update-icon-cache -f -t /usr/share/icons/hicolor` → cache 从 4776 B
   变 5012 B 且含 6 个 gemini 条目；**但 DMS 进程必须重启**（`QIconLoader` 在进程内缓存目录
   索引），`systemctl --user restart dms.service` 后品红块消失。
2. **GNSS 托盘的 `GetAll` 要 13 秒**，DMS 直接把它整个丢掉：
   `WARN quickshell.dbus.properties: Error updating properties … via GetAll` +
   `WARN quickshell.service.sni.item: Failed to load tray item "…-2/StatusNotifierItem"`，
   随后 `TrayRecovery: re-registered` 也只恢复 FM。根因在 `gemini-gnss-tray`：
   PyGObject 构造 `a(iiay)` 是**按字节建 Python 对象**，5 个尺寸（16/22/24/32/48）合计约
   18 KB，A53 上单次要 **0.81 s**；旧 `_sni_prop()` 每次调用都重建整张 14 属性表，
   `_sni_all()` 对 12 个属性各调一次 → `GetAll` 实测 **12.5 s**（单属性 `busctl` 也 ~1 s）。
   Plasma 逐属性读且容忍慢，所以 KDE 下没事；Quickshell 一次性 `GetAll` 且超时短。
   修法（`rootfs/overlay-linux-gemini/usr/local/bin/gemini-gnss-tray`）：
   - 新增 `PIXMAP_VARIANT_CACHE` + `_pixmap_variant()`，像素和 `GLib.Variant` 一起按
     `(tint, active)` 缓存；
   - `_sni_prop()` 改成 if/elif 只构造被问到的那一个属性（不再建整张表）。
   实测 `_sni_all()`：12.5 s → 首次 1.15 s / 之后 **0.001 s**；重启 tray + dms 后
   `TrayRecovery` 同时恢复 `gemini-fm` 与 `gemini-gnss`，截图里键盘布局 + `FM` + 十字准星
   三个图标齐全。

诊断命令（复现/回归都用得上）：

```bash
E="env XDG_RUNTIME_DIR=/run/user/1001 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1001/bus"
P=$(pgrep -x gemini-tray | head -1)   # 旧 Python 版用 pgrep -f "python3 /usr/local/bin/ge"
runuser -u gemini -- $E busctl --user call org.kde.StatusNotifierItem-$P-2 \
  /StatusNotifierItem org.freedesktop.DBus.Properties GetAll s org.kde.StatusNotifierItem  # 计时
gtk-update-icon-cache -f -t /usr/share/icons/hicolor; strings /usr/share/icons/hicolor/icon-theme.cache | grep -c gemini
runuser -u gemini -- journalctl --user -u dms.service -b | grep -E "tray item|GetAll|re-registered"
```

⚠️ `pkill -f "gemini-tray"` 若同一条 ssh 命令行里也写了这个字面量会**杀掉自己的 ssh**；
取 PID 用 `pgrep -f "gemini""-tray"` 或 `pgrep -f "python3 /usr/local/bin/ge"`。

- **输入法**：fcitx5 全家桶 + `~/.config/fcitx5/profile`（pinyin 默认，与 KDE 同一份内容）
  + `environment.d/fcitx5.conf`（GTK/GLFW）+ `90-niri.conf`（`QT_IM_MODULE=fcitx`）。
- **音频**：`gemini-audio-jack`/`gemini-audio-session` 用户单元（overlay）与 KDE 相同。
- **电源/合盖**：`/etc/xdg/powerdevilrc` 由 overlay 提供，`gemini-power-bridge` 读它并
  写 `/run/gemini-power.policy`（`gemini-idle-dim` 的 DIM/BLANK、`gemini-suspend` 的挂起）；
  `systemd-suspend.service` 的 drop-in 也是公共的，`gemini-suspend test 20` 可直接用。
  niri 没有 KDE 的 lid 守护，但合盖仍由 `gemini-lid-power`（系统级）处理。
- **应用**：`firefox`、`kitty`、`foot`、`btop`、`yazi`、`pavucontrol`、`polkit-gnome` 等；
  DMS 自带启动器（Alt+D 或 Ctrl+Alt+D 打开 `dms ipc call spotlight toggle`）。

### 屏幕方向：DMS 的显示设置会多转 90°（2026-12-15 上机定案）

Gemini 的 DSI 面板物理是竖屏，板级 DTS 用 `rotation = <270>` 声明，所以 niri 在
`output "DSI-1" { transform "normal" }` 下报出的**最终**变换是`90° counter-clockwise`
（物理 2160x1080，默认 1.5 倍缩放 → 逻辑 1440x720，正确）。DMS 的显示/缩放设置把 niri 报的**最终**变换当成“用户设置”
写回 niri IPC（`~/.config/niri/dms/outputs.kdl` 里就写着 `transform "90"`），于是每在
DMS 里改一次缩放就多转 90°：实测变成 `Transform: 180°`、逻辑 `720x1440`（画面竖起来）。

- 守护：`gemini-niri-display`（overlay）+ 用户单元
  `gemini-niri-display.service`（`scripts/rootfs/desktops/niri.sh` 写
  `/etc/systemd/user/` 并链到 `graphical-session.target`，`ExecStart=… loop`）。
  它只盯 transform：不是 `90° counter-clockwise` 就 `niri msg output DSI-1 transform normal`，
  **scale/mode/position 不动**，所以在 DMS 里改缩放仍然生效（守护 5 s 内把方向掰回来）。
- 手工：`gemini-niri-display status|once|loop`；临时改方向用
  `niri msg output DSI-1 transform normal`（要 `NIRI_SOCKET`）。
- 实测：模拟 DMS 写 `transform 90`（→ 180°、720x1440），5 s 后守护改回 `90° counter-clockwise`
  / 1440x720（scale 1.5 保留），日志 `方向不对（180°），改回 transform normal` → `已纠正`。

## 已知差异（有意为之）

| 差异 | 说明 |
| --- | --- |
| 远程桌面 | KDE 用 `krdp`（`gemini-rdp`）。niri 镜像没有 kRDP；需要时用 `wayvnc` 或额外装。 |
| 锁屏策略 | KDE 镜像有 `kde-lock-ac.sh` 强行“永不自动锁屏”。niri 的锁屏归 DMS 管（DMS 设置里 “Automatically lock after”），默认策略与 KDE 不同；无人值守时建议在 DMS 设置里关掉它。 |
| 系统监视器 | `plasma-systemmonitor` / `ksystemstats` 是 KDE 专属；niri 用 `btop` 或 DMS 的进程页。 |
| KWallet | KDE 的 `kwalletrc`/`ksecretd` 那套补丁只作用于 KDE 镜像；niri 用 `gnome-keyring`（portal Secret 后端）。 |
| 外观缩放 | KDE 镜像可 1.25/1.5 分式缩放（`gemini-scale-guard`）。niri 默认 `output "DSI-1" { scale 1.5 }`（逻辑 1440x720；需要改时直接改 `config.kdl` 的 scale，panfrost 已验证支持）；`kitty` 的 `font_size 8.0` 按 1.5 倍缩放等效原 12 号字。 |

## 构建

```bash
make rootfs-niri            # 首次是全量（约 20-30 min）；之后 REUSE=1 约 6-10 min
make niri-bake              # 改 patches/niri 后手工重编 niri 并 repack（复用 cargo 缓存）
```

`rootfs-niri` 结束前会自动运行 `scripts/61-niri-bake.sh`（`SKIP_NIRI_BAKE=1` 可调试跳过）；
首次编译 niri 全部依赖在宿主交叉编译约 8–12 分钟（视机器负载；本次实测 11 分钟），
之后同哈希只安装缓存（约 0–2 秒），改补丁会触发 cargo 增量重编。首次还需要 `patches/`、`vendor-blobs/`（FM/GNSS/SPM 固件）和
`~/.pi/agent/.secrets/pi/`（pi API key）；缺 vendor blob 时只告警。构建完：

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

## 壁纸与 kitty 终端（2026-12-20）

- **默认壁纸**：`/home/gemini/Pictures/wallpapers/starry-milkyway-mountains.jpg`（2160x1080）；
  `swaybg` 的启动路径（`~/.config/niri/config.kdl`）与 DMS 会话状态
  （overlay `~/.local/state/dms/session.json` 的 `wallpaperPath`）要保持同一个文件，
  否则 DMS 自己画完会盖住 swaybg。
- **可选的星空壁纸**都放在 `/home/gemini/Pictures/wallpapers/`（DMS 设置里的壁纸选择器
  直接列这个目录）：`starry-milkyway-mountains.jpg`、`starry-milkyway-silhouette.jpg`、
  `starry-purple-horizon.jpg`、`starry-galaxy.jpg`、`starry-deep-field.jpg` 和
  `gemini-cosmos.png`（已裁掉原图顶部 89 px 灰条，保留 2:1）。
- **kitty**：DMS 2.1.2 生成的配色文件是 `dank-theme.conf` / `dank-tabs.conf`（不是
  `dms-theme.conf`）。`kitty.conf` 最后 include `dank-theme.conf`，随后覆写
  `background #000000`、`background_opacity 0.80`、`dynamic_background_opacity yes`、
  标签栏/非活动标签黑底 —— 换壁纸后 DMS 重写主题也不会丢掉纯黑与透明。
  判据：`kitty +runpy 'from kitty.config import load_config; c=load_config("/home/gemini/.config/kitty/kitty.conf"); print(c.background, c.background_opacity)'`
  → `Color(0, 0, 0) 0.8`；niri 下窗口应能透出 20% 壁纸。

## 已知注意点

- **DMS 首帧/启动**：已用 `DMS_DISABLE_HOT_RELOAD/CAVA/POLKIT=1` 把冷启动压到约 15 s
  （见「指针移动/启动优化」）；Quickshell 首次 QML 初始化仍占约 10+5 s，`swaybg` 先铺
  壁纸，`gemini-boot-boost` 会在开机阶段钉高频（niri 下 `qs` 满 12 s 或上限 100 s）帮它；
  如果换回 DMS 默认设置或开了桌面右键交互层，指针移动时 CPU 会回升。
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

## 夜间模式关闭后仍偏暖（2026-12-18 修复）

现象：DMS 打开夜间模式（Night Mode / gamma 调色）后再关掉，UI 显示已关闭、
`wayland.gamma.getState` 和 DRM 的 `GAMMA_LUT` 属性都变回 `0`，但屏幕依然是暖色。

根因在 MTK DRM 的 gamma 驱动而不是 DMS：`mtk_gamma_set()`（以及同类的
`mtk_aal_gamma_set()`）在 `state->gamma_lut == NULL` 时直接 `return`，没有关掉
硬件 gamma 表。关闭夜间模式时 niri 把 CRTC 的 `GAMMA_LUT` blob 清成 0，
`mtk_gamma_set()` 被调用却什么也不做，AAL/gamma 硬件仍保持上一次的暖色 LUT。

修复（`patches/kernel-7.3.6/0052-drm-mediatek-disable-hardware-gamma-lut-when-property-is-cleared.patch`）：
LUT 为空时清 `GAMMA_LUT_EN`，并在支持 relay 的平台上置 `GAMMA_RELAY_MODE`
（AAL 同样处理 `AAL_GAMMA_LUT_EN`/`AAL_RELAY_MODE`），恢复线性输出。

验证用 `/tmp/gamma_lut.py`（DRM atomic `GAMMA_LUT` 属性）：开启夜间模式时属性为非零 blob
（512 项 LUT，例如中点为 32831/28610/22814），关闭后属性回到 0；刷入修复内核后
硬件 gamma 表也会真正关闭。DMS 自身无需改动；下次开启夜间模式会重新写 LUT。

2026-12-19 已用修复内核重建 niri 镜像并刷入 B：`7.3.6-gemini #244`
（`/boot/Image` md5 `7660e8b2e52cd908629908c017c4a3aa`），`dms ipc call night
enable/disable` 状态切换正常，`niri`/`dms` active，DMS `desktopContextMenu:"off"`
在新 rootfs 里保留；niri 仍走 panfrost `/dev/dri/renderD128`。


## 2026-12-20（第二轮）：TERMINAL / validate / niri 0003 / Smithay 0002

- **DMS 缺终端**：DMS 2.1.2 从 `Quickshell.env("TERMINAL")` 取终端，缺失时 launcher 打开
  `htop/nvim` 等 TUI 应用会瞬间退出。已在 `rootfs/desktop-configs/niri/environment.d/90-niri.conf`
  加 `TERMINAL=foot`，并在 `scripts/rootfs/desktops/niri.sh` 的 `dms.service.d/50-gemini.conf`
  再加 `Environment=TERMINAL=foot` 兜底。
- **构建期校验**：`niri.sh` 的 `desktop_post()` 在 chroot 内执行
  `niri validate -c /tmp/niri-validate.$$/config.kdl`，失败即 `die`；随后断言
  `output "DSI-1"` 的 mode `1080x2160` / transform `normal` / scale 1.5、
  `debug.render-drm-device "/dev/dri/renderD128"`、无 active `include "dms/input.kdl"`、
  touchpad 无 `dwt`、`dms/settings.json` 的 `desktopContextMenu` 为 `off`。本次 REUSE
  rootfs 构建日志出现 `niri 配置校验通过（niri validate + 语义断言）`。
- **niri 0003**：合入上游 `04e36733a50e`（睡眠唤醒后 3 秒忽略电源键，logind
  `PrepareForSleep` 监听）、`b116e1a`（不重复 warp 光标，启动仍居中）、
  `78b7adf`/`835d6be`/`1bff286`（TTY 不活跃/空闲输出不合成，frame callback 兜底 1 FPS）。
- **Smithay 0002**：合入 `0eee982`（cursor buffer 映射失败不 panic）、`82b88fd`
  （cursor buffer 越界写防护）与 `4645e03`（commit 成功才更新 pending/current frame）。
- 构建：`NIRI_NO_FETCH=1 NIRI_SMITHY_NO_FETCH=1 bash scripts/61-niri-bake.sh`（5m44s，
  smithay + niri 编译、strip、安装并重打中文标题）；`make rootfs-niri REUSE=1
  ROOTFS_REUSE_FORCE=1`（4m38s）→ `out-gemini/gemini-rootfs-niri.img`，
  镜像内 `/usr/bin/niri` md5 `53c61890f988b440458ebf020d4a6b13`（23,314,968 B）。本次同时将
  内核升到 7.3.10（详见 `docs/KERNEL-7.3.10-PORT-CN.md`），旧 7.3.5 release 模块残留已清理。
- 刷机与验证：见 `docs/PROGRESS-CN.md` 2026-12-20 末尾记录。

- 最终镜像：`out-gemini/gemini-rootfs-niri.img` 与 `gemini-rootfs.img` 同一 inode
  （6,442,450,944 B，sha256 `3fefb0e16870a9eb5e2dcbee70885f1954e9cf968337042323fd1577a8ffc375`）；
  `boot2` 内核 `out-gemini/gemini-boot.img` sha256
  `e97914ed6a368779d91424f6c80d53986d4b55ed8467315b69d00b5b742752ea`；
  `bootimg-gemini` 因版本变更整棵重编，旧 7.3.5 release 残留模块/头文件已清掉。
- 设备 B（`0x5b3ff93b`，`192.168.88.184`）一次刷 `boot2` + `linux`（170 s），重启 21 s
  后 `uname -r = 7.3.10-gemini`、`running`、0 failed；`niri.service`/`dms.service` active，
  `niri validate -c config.kdl` = valid，用户进程环境 `TERMINAL=foot`；`foot` 窗口可 spawn、
  `grim` 截图 2160x1080（101236 色）；硬件 H.264 640x360 2 s 与软解输出 MD5 完全一致
  （`cd97f402c948fcbdd901dc9f8ea02cf9`）；摄像头抓拍 1296x972 正常；`gemini-suspend test 20`
  返回 0（醒来 WiFi 出现一次已知自愈 `runtime HIF fault -125`，10 s 后恢复 192.168.88.184，
  USB/eMMC/显示/键盘/音频/摄像头/FM 自检正常）；`device-acceptance-check.sh` 适配 niri/DMS 后
  **129 OK / 2 WARN / 0 FAIL**（WARN 是两条已知 md1 pre-LK -EEXIST 日志与 Hi-556 开机识别日志滚出 journal）。
