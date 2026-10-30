# 桌面环境：KDE / niri / Hyprland / XFCE（macOS 风格）

镜像里的桌面由 `DESKTOP` 选择，全部走 **tty1 自动登录 + 从登录 shell 启动会话**
（这块 GPU 上图形登录管理器起不来，KDE 一直也是这么做的）。

```bash
make rootfs-kde        # 等价于 DESKTOP=kde      make rootfs-gemini
make rootfs-niri       #        DESKTOP=niri
make rootfs-hyprland   #        DESKTOP=hyprland
make rootfs-xfce       #        DESKTOP=xfce
DESKTOP=none make rootfs-gemini   # 纯控制台（默认）
```

`P29_SIZE` 会跟着走：`none` 3 GiB，带桌面的 6 GiB（可用 `P29_SIZE=8G` 覆盖）。
`KDE=1` 仍兼容，等价于 `DESKTOP=kde`。

| DESKTOP | 会话 | 启动命令 | 主要组件 |
| --- | --- | --- | --- |
| `kde` | Plasma 6 Wayland | `startplasma-wayland`（+ 旋转补丁脚本） | plasma-meta、konsole、dolphin |
| `niri` | niri（可滚动平铺） | `niri` | waybar、mako、fuzzel、swaybg、swaylock、swayidle、foot/kitty、yazi、fcitx5 |
| `hyprland` | Hyprland | `Hyprland` | waybar、mako、fuzzel、hyprlock/hypridle、grim/slurp、foot/kitty、fcitx5 |
| `xfce` | XFCE 4（X11/fbdev） | `startx`（`~/.xinitrc`） | xfce4-session/xfwm4/panel、Plank Dock、WhiteSur 主题（macOS） |

## 旋转（重要）

内屏是 **DSI-1 原生竖屏 1080×2160**，三种桌面各自在自己配置里转 90°：

- niri：`~/.config/niri/config.kdl` 里 `output "DSI-1" { mode "1080x2160"; transform "90" }`
- Hyprland：`monitor = DSI-1,1080x2160,0x0,1,transform,1`
- XFCE：`~/.xinitrc` 里 `xrandr --output DSI-1 --rotate left`（fbdev 下通常不支持，
  `fbset`/fbcon 的 `rotate:3` 已经是横屏）
- KDE：登录脚本里等 KWin 的 socket 出现后 `kscreen-doctor ...rotation.left`

## niri（移植自 192.168.88.141 的 niri 迁移成果）

参考机是 Sunniwell Z96A（RK3568），打包时做了这些**针对 Gemini 的改动**：

| 项目 | 参考机 | Gemini |
| --- | --- | --- |
| 输出 | `eDP-1` 1920×1080 | `DSI-1` 1080×2160 + `transform 90` |
| VA-API | `LIBVA_DRIVER_NAME=v4l2_request`（VPU） | 删除，视频走 ffmpeg 软解（实测更快） |
| 顶栏 | DMS / DankMaterialShell（AUR，无 ARM 包） | waybar |
| 锁屏/通知/壁纸 | DMS 内置 | swaylock / mako / swaybg |
| GL | Mali-G52 硬件 | `LIBGL_ALWAYS_SOFTWARE=1`：面板在 card0(mediatek)、
渲染在 card1(panfrost)，niri 不能跨设备渲染，只能 kms_swrast |

保留的东西：Catppuccin Mocha 配色、全套 `Mod` 快捷键（平铺/工作区/列宽/截图）、
动画全关、无阴影、圆角 8、fcitx5 输入法、cliphist 剪贴板、swayidle 5 分钟锁屏 /
7 分钟关屏、`environment.d` 里的 Wayland/Qt/Electron 变量。

配置在 `rootfs/desktop-configs/niri/`，打包时整份复制到 `~gemini/.config/`。

## Hyprland

同样的配色和快捷键（`SUPER` 即 Mod），`hyprland.conf` 里用
`AQ_DRM_DEVICES=/dev/dri/card1:/dev/dri/card0`（渲染 panfrost、扫描 mtk），
所以**不需要** niri 那种软件光栅。附带 hyprlock（Catppuccin 锁屏）、hypridle（同
niri 的空闲策略）、waybar（`hyprland/workspaces` 模块）、fuzzel、mako。
配置在 `rootfs/desktop-configs/hyprland/`。

## XFCE（macOS 风格）

- 主题：**WhiteSur**（GTK + 图标），构建时用 `sassc` 从固定 tag 编译
  （`vinceliuice/WhiteSur-gtk-theme`、`WhiteSur-icon-theme`，tag `2026-09-10`），
  装到 `/usr/share/themes`、`/usr/share/icons`；`WS_THEME=0` 可跳过（退回
  adw-gtk-theme + Papirus）。
- Dock：**Plank** 底部居中、透明背景、放大效果，预置 thunar/终端/浏览器。
- 顶部：xfce4-panel 一条菜单栏（whisker 菜单 + 任务列表 + 状态区），
  窗口按钮在左（`CHM|`），标题居中，与 macOS 一致。
- 壁纸：`bigsur.png`（2160×1080 渐变，构建时生成）。
- 首次登录由 `~/.config/autostart/xfce4-macos.desktop` 调用
  `/usr/local/bin/gemini-xfce-mac` 应用全部设置（之后可再手动跑一次覆盖改动）。

## 落点

```
config.env                                   DESKTOP + P29_SIZE 默认值
scripts/60-rootfs.sh                         -e DESKTOP、挂载 rootfs/desktop-configs
scripts/60-rootfs-inner.sh                   每个桌面的包列表、会话启动、配置安装
rootfs/desktop-configs/{niri,hyprland,xfce}/ 各桌面的 ~/.config 模板
rootfs/desktop-configs/wallpapers/           catppuccin-mocha.png / bigsur.png
Makefile                                     rootfs-{kde,niri,hyprland,xfce} 目标
```

## 验证建议

1. `DESKTOP=niri make rootfs-niri` 后，把 `out-gemini/gemini-rootfs.img` 刷到 p29；
2. 开机进 tty1 自动登录，日志看 `~/.local/share/xorg` 或 `journalctl -b`：
   - niri：`niri validate` 可离线校验配置；起不来时先看 `LIBGL_ALWAYS_SOFTWARE`；
   - Hyprland：`AGQ` 多 GPU 变量不对会黑屏，检查 `AQ_DRM_DEVICES`；
   - XFCE：`/var/log/Xorg.0.log`，fbdev 起不来就换 `xf86-video-modesetting`（需要
     glamor/GL）。
