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
| `niri` | niri（可滚动平铺）+ **DMS**（Dux Modular Shell） | `niri-session` | dux-shell/quickshell、swaybg、kitty/foot、yazi、fcitx5、gemini-tray、firefox |
| `hyprland` | Hyprland | `Hyprland` | waybar、mako、fuzzel、hyprlock/hypridle、grim/slurp、foot/kitty、fcitx5 |
| `xfce` | XFCE 4.20 **Wayland**（labwc） | `startxfce4 --wayland` | xfce4-session/panel、底部 Dock 面板、WhiteSur 主题（macOS） |

## 旋转（重要）

内屏是 **DSI-1 原生竖屏 1080×2160**，但面板在设备树里**自带 `rotation 90`**
（DRM 的 panel orientation 属性），所以各桌面看到的已经是“被摆正过”的坐标系，
配置里再写的 transform 是**相对这份补偿**的，别照抄别的机器：

- niri（**已在设备上实测**）：`transform "normal"` → `niri msg outputs` 显示
  `Logical size: 1440x720`（scale 1.5）、`Transform: 90° counter-clockwise`，即横屏。
  写 `transform "90"` 会得到 180°（倒立的竖屏 1080×2160），这是最容易踩的坑。
- Hyprland：`monitor = DSI-1,1080x2160,0x0,1,transform,1`；aquamarine 是否补偿
  panel orientation 没验证过，进会话先 `hyprctl monitors` 看 logical 尺寸，
  已经是 2160×1080 就把 `transform,1` 改成 `transform,0`。
- XFCE（Wayland/labwc）：`~/.config/xfce4/labwc/autostart` 里
  `wlr-randr --output DSI-1 --transform 90`。labwc 不读 panel-orientation
  property，不转就是竖屏 1080×2160。
- X11（已放弃，见下文）：`~/.xinitrc` 里的 `xrandr --rotate left` 没机会跑，
  Xorg 的 fbdev 驱动一接管 `/dev/fb0` 就把整台机器锁死。
- KDE：登录脚本里等 KWin 的 socket 出现后 `kscreen-doctor ...rotation.left`

因为 niri 会自己做补偿，`niri msg output DSI-1 transform <值>` 这种临时改法
和配置文件的效果一致，可以拿来试值；试完记得把配置文件一起改掉。

### 触摸方向：实测结论（2026-10-30）

用 `tools/touch-viz.py`（全屏 3×3 网格 + 同时记录内核原始坐标与合成器映射后的
坐标）在 B 机上点了 4 个角落，得到：

| 点的位置 | 内核原始坐标 | labwc 给的坐标 | 落点 |
| --- | --- | --- | --- |
| 左上 TL | (206, 1740) | (420, 206) | TL ✅（加矩阵后） |
| 右上 TR | (194, 271)  | (1888, 194) | TR ✅ |
| 右下 BR | (951, 223)  | (1936, 951) | BR ✅ |
| 左下 BL | (909, 1815) | (344, 909) | BL ✅ |

加矩阵前 labwc 给出的坐标是 `x = 2*raw_x`、`y = raw_y/2`——也就是把 1080×2160 的
触摸范围**直接线性缩放**到 2160×1080 的输出盒子里，整体差一个 90° 旋转。
正确关系是：

```
显示_x = 2160 - 触摸_y        显示_y = 触摸_x
```

- **内核侧没问题**：DTS 上报的就是面板原生竖屏坐标，这是标准做法；KWin / niri /
  mutter 这类读 DRM panel-orientation 的合成器会把显示和触摸一起转。
- **labwc/wlroots 的问题**：`wlr_cursor_absolute_to_layout_coords()` 对绝对设备
  不看 `output->transform`（labwc 的 `<touch>` 配置也只有 deviceName/mapToOutput/
  forceMouseEmulation，没有旋转项）。
- 因此 XFCE 镜像里加了一条 udev 规则补上这一步：
  `rootfs/desktop-configs/xfce/udev/70-gemini-touch-labwc.rules`

  ```
  ACTION=="add|change", KERNEL=="event[0-9]*", \
    ATTRS{name}=="Solomon SSD20xx touchscreen", \
    ENV{LIBINPUT_CALIBRATION_MATRIX}="0 -1 1 1 0 0"
  ```

  即标准化坐标下的 `x' = 1 - y, y' = x`。**这条规则只能进 XFCE(labwc) 镜像**，
  KDE/niri 镜像装了会双重旋转。
- 调试工具留在 `tools/touch-viz.py`：起一个全屏网格窗口，把每次触摸的内核原始
  坐标（另一个 root 进程读 `/dev/input/eventN`）和合成器坐标都写进日志，按时间
  对齐就能算出差多少度。

### 能不能只在内核里解决（用户提过这个需求）

内核侧已经硬编码的部分（DTS，`out-gemini/gemini-decompiled.dts`）：

```
panel: ... { rotation = <0x10e>; }        /* 270° → DRM PANEL_ORIENTATION_RIGHT_UP */
touchscreen_solomon: touchscreen@53 {
    touchscreen-inverted-x;  touchscreen-inverted-y;
    touchscreen-size-x = <0x438>;   /* 1080 */
    touchscreen-size-y = <0x870>;   /* 2160 */
    panel = <0x43>;
}
```

即：**“屏幕该转多少”和“触摸的原始坐标系”都由内核告诉用户态**。但这能生效的
前提是合成器愿意读：niri / KDE / GNOME 读，labwc 不读。而**旋转本身无法放进
内核**：DSI 面板物理上就是竖屏 1080×2160，in-tree 的 `mtk-drm` 没有旋转级
（MT6797 DISP 没接 rotator），内核只能声明“需要转 90°”，真正转像素的是合成器的
KMS 属性。所以只要换一个合成器，就得在那边写一行（见上表）。

触摸的正确性同理：触摸上报的是面板原生竖屏坐标，合成器在旋转显示时会按同一个
`output.transform` 把触摸也映射一遍（wlroots/smithay 都这么做），所以**两者只要
一致就自动正确**。如果实测某个方向不对，那就是 DTS 里的
`touchscreen-inverted-x/y` 和 panel `rotation` 的组合不自洽，改 DTS 即可——
改完是全局生效，不需要任何桌面配置。

## niri + DMS

参考机是 Sunniwell Z96A（RK3568）。2026-11-22 起桌面壳从手搟的
waybar/mako/fuzzel/swaylock/swayidle 换成 **DMS（Dux Modular Shell）**，
2026-12-14 把非桌面部分和 KDE 镜像对齐了一遍（见 `docs/NIRI-IMAGE-CN.md`）。

| 项目 | 参考机 | Gemini |
| --- | --- | --- |
| 输出 | `eDP-1` 1920×1080 | `DSI-1` 1080×2160 + `transform "normal"`（面板自带 rotation 90） |
| 桌面壳 | DMS（AUR 装） | DMS（ALARM `dux-shell` 原生包，由 `dms.service` 拉起） |
| 顶栏 / 锁屏 / 通知 / 启动器 / 壁纸取色 | DMS 内置 | 同（`dms ipc call ...`） |
| GL | Mali-G52 硬件 | **niri 与 DMS 都走 panfrost**：niri 在 `config.kdl` 指定 `render-drm-device /dev/dri/renderD128`，panfrost 渲染、card0 扫描输出（`/etc/systemd/user/{niri,dms}.service.d/50-gemini.conf` 均写 `LIBGL_ALWAYS_SOFTWARE=0`）；排障时才改回 1 走 kms_swrast |
| 浏览器 | — | `firefox`（与 KDE 镜像同一个包） |
| 屏共享/截图 portal | `gnome;gtk` | 加装 `xdg-desktop-portal-gnome`（niri 自己实现了 Mutter ScreenCast 接口） |

别把 `LIBGL_ALWAYS_SOFTWARE` 写进 `environment.d`：`niri-session` 会把它广播给
systemd/D-Bus，让 DMS、portal、Firefox 全部一起切换渲染路径（说明见
`docs/NIRI-IMAGE-CN.md` 的「渲染（panfrost）」一节）。

快捷键把 **Alt 作为 niri `mod-key`**（`Mod+…` = Alt+…），同时保留旧的 **Ctrl+Alt+…** 兼容键位
（Gemini 没有 Super 键，Fn 被 keyd 当符号层）；触摸/键盘/截图/
电源/音频这些与 KDE 镜像共用同一套 overlay 工具与内核。锁屏归 DMS 管（KDE 那个
“永不自动锁屏”的 `kde-lock-ac.sh` 不适用于 niri）。

配置在 `rootfs/desktop-configs/niri/`，打包时整份复制到 `~gemini/.config/`。

## Hyprland

同样的配色和快捷键（`SUPER` 即 Mod），`hyprland.conf` 里用
`AQ_DRM_DEVICES=/dev/dri/card1:/dev/dri/card0`（渲染 panfrost、扫描 mtk），
所以**不需要** niri 那种软件光栅。附带 hyprlock（Catppuccin 锁屏）、hypridle（同
niri 的空闲策略）、waybar（`hyprland/workspaces` 模块）、fuzzel、mako。
配置在 `rootfs/desktop-configs/hyprland/`。

## XFCE（macOS 风格）

- 会话：**XFCE 4.20 的 Wayland 会话** = `startxfce4 --wayland`，合成器是
  **labwc**，会话管理器是 xfce4-session。
- 主题：**WhiteSur**（GTK + 图标 + labwc 窗口装饰），构建时用 `sassc` 从固定 tag
  编译（`vinceliuice/WhiteSur-gtk-theme`、`WhiteSur-icon-theme`，tag `2026-09-10`），
  装到 `/usr/share/themes`、`/usr/share/icons`；`WS_THEME=0` 可跳过（退回
  adw-gtk-theme + Papirus）。产出：`WhiteSur-{Dark,Light}-solid{,-hdpi,-xhdpi}`
  （约 11 MB）和图标 `WhiteSur`/`WhiteSur-dark`/`WhiteSur-light`（约 120 MB）。
- 顶部：xfce4-panel 一条菜单栏（whisker 菜单在左 + 状态区/时钟在右），
  强白按钮用 WhiteSur 的 GTK CSD（红黄绿在左、标题居中 ✓ 实测）。
- Dock：**底部第二条 xfce4-panel**（居中、半透明、自动隐藏、预置启动器）。
  没用 Plank：Plank 只有 X11 实现，在 Wayland 下是 Xwayland 里一张飘着的普通窗口，
  labwc 不认 `_NET_WM_WINDOW_TYPE_DOCK`。
- 壁纸：`bigsur.png`（2160×1080 深蓝渐变）。
- 配置全部是**静态文件**，会话启动时被读取，没有运行时脚本改配置：

```
rootfs/desktop-configs/xfce/xfce4/labwc/rc.xml          labwc 配置（WhiteSur 主题、圆角 8、快捷键）
rootfs/desktop-configs/xfce/xfce4/labwc/environment     WLR_DRM_DEVICES/LIBGL 软光栅/XKB/输入法
rootfs/desktop-configs/xfce/xfce4/labwc/autostart       wlr-randr 转 90° + fcitx5
rootfs/desktop-configs/xfce/xfce4/labwc/lock            阻止 startxfce4 改写 environment
rootfs/desktop-configs/xfce/xfconf/xfce-perchannel-xml/ xsettings / xfce4-panel / xfce4-desktop
```

  `/usr/local/bin/gemini-xfce-mac`（首次登录由 autostart 跑一次）只做回退检查：
  主题不存在就退回 `adw-gtk3-dark`/`Papirus-Dark`，并把主题/图标/壁纸再写一遍。

### 为什么不是 X11（重要）

`DESKTOP=xfce` 最初是 `startx` + `xf86-video-fbdev`。实测**一启动 Xorg 就硬挂整机**：
SSH 立刻断，内核一行 oops 都没有；只给 Device 段时先报
`Cannot run in framebuffer mode. Please specify busIDs`，一旦配上显式 fbdev Device
就死。所以 X11 在本板上不可用，XFCE 只能走 Wayland。

### XFCE Wayland 踩过的坑

1. **Xorg 挂机**：见上，改成 labwc。
2. **labnag 报 "Config errors detected"**：两个原因，都已修：`<snapping><range>10</range>`
   在 labwc 0.20 已废弃（要写 `<range inner="" outer=""/>`）；以及 xkb 布局
   被推成 `gemini(gb)`——`startxfce4` 会把 `/etc/vconsole.conf` 的
   `KEYMAP=gemini-gb` 翻译成 `XKB_DEFAULT_LAYOUT=gemini(gb)`，而
   xkeyboard-config 里没有 gemini 这套 symbols。修法：environment 里显式写
   `XKB_DEFAULT_LAYOUT=us` **并放一个 `lock` 文件**（没有 lock 时 startxfce4
   会用 sed 把 environment 改回去），console 键盘映射仍由 `/etc/vconsole.conf` 管。
3. **tasklist / showdesktop 插件不能用**：它们要窗口列表协议
   （wlr-foreign-toplevel 之类），labwc 不提供，面板会弹 config error。所以菜单栏
   只放 whisker + 状态区 + 时钟，`Alt-Tab` 切换窗口。
4. **忘了装 `xorg-xwayland`** → labwc 报 `Cannot find Xwayland binary`，X11 应用
   全部起不来；已加进包列表。
5. **getty 启动次数耗尽**：自动登录的 shell `exec` 的会话一崩就退出，重复
   5 次后 systemd 报 `start-limit-hit`，tty1 直接变成没有登录提示的死屏，
   只能 `systemctl reset-failed getty@tty1` 救。现在 autologin drop-in 里写了
   `StartLimitIntervalSec=0`。
6. **`GTK_IM_MODULE=fcitx` 在 Wayland 下会弹 "Wayland Diagnose" 提示**：GTK3
   走 text-input 协议，environment 里只留 `QT_IM_MODULE`/`XMODIFIERS`。

### WhiteSur 安装脚本的三个坑（构建时已处理）

上游 `install.sh` 是给**交互登录 shell** 写的，直接塞进容器里跑会静默失败：

1. 它调用 `setterm`/`clear`，没有 `TERM` 时 `set -e` 会中途退出，错误只落在
   `/tmp/WhiteSur.lock/error_log.txt`（`setterm: $TERM is not defined`），
   表现是“跑完了但一个主题都没生成”；→ 传 `TERM=xterm-256color`。
2. 它用 `logname` + `getent passwd` 推 `MY_HOME`，容器里没有登录记录 →
   `USER`/`MY_HOME` 为空；→ 传 `USER=root HOME=/root`。
3. 它调用 `which`；容器/最小 rootfs 里没有就 `rc=127`。→ 基础包列表里加了 `which`。

另外两点：`--shell -i arch` 会顺带装 `gnome-theme-switcher`（XFCE 用不上，
构建后删掉），**并且必须在 chroot 里跑**，否则编译出来的主题会装进构建容器自己的
`/usr/share/themes`，镜像里啥也没有（上一版就是这么丢的）。图标主题还需要
`gtk-update-icon-cache` 才能生成缓存，已显式加进 xfce 包列表。

## 首次开机扩展根分区（所有桌面/纯控制台都带）

刷进去的 `gemini-rootfs.img` 只有 3–6 GiB，而 eMMC 上 p29 有几十 GiB、SD 卡也
通常更大，所以镜像里放了 `gemini-firstboot-resize`：

```
rootfs/overlay-linux-gemini/usr/local/bin/gemini-firstboot-resize
rootfs/overlay-linux-gemini/etc/systemd/system/gemini-firstboot-resize.service
rootfs/overlay-linux-gemini/etc/systemd/system/multi-user.target.wants/…
```

- 触发条件：`/var/lib/gemini/firstboot-resize.done` 不存在。
- 步骤：① `sfdisk -N` 把根分区扩到下个分区起点（没有下一个就到磁盘末尾，
  预留 34 个扇区给 GPT 备份表）② `partx -u` 让内核立刻认新尺寸 ③ `resize2fs`
  在线扩 ext4。根是 rw 挂载，ext4 支持在线扩容，不需要重启。
- 只处理 ext2/3/4 和 mmc/nvme/sd 分区；其他情况写标记后直接退出（不会每次开机重试）。
- 重新刷一个新的 rootfs 镜像会自动再跑一次（新文件系统没有这个标记）。

实测（A 机，niri 镜像）：刷完 `df -h /` 是 6.0G，首次启动后变成
`/dev/mmcblk0p29 57G 3.6G 51G 7% /`，`journalctl -u gemini-firstboot-resize`
里能看到 `根设备 /dev/mmcblk0p29（ext4，分区 29，磁盘 /dev/mmcblk0）`。

## 落点

```
config.env                                   DESKTOP + P29_SIZE 默认值
scripts/60-rootfs.sh                         宿主机驱动：-e DESKTOP、挂载 desktop-configs/scripts/rootfs
scripts/60-rootfs-inner.sh                   容器内极薄入口（只 exec scripts/rootfs/build.sh）
scripts/rootfs/build.sh                      公共阶段 1..11（所有桌面共享）
scripts/rootfs/lib.sh                        容器内公共函数（in_root/pacman/单元/文件/hook）
scripts/rootfs/desktops/<flavour>.sh         单个桌面的包列表、会话启动段、配置、单元
  ├─ kde.sh / nextkde.sh                     Plasma 两种形态（NextKDE 的掩码绝不能进 KDE）
  ├─ niri.sh / hyprland.sh / xfce.sh         各自合成器/桌面（XFCE 含 WhiteSur 主题编译）
  └─ common.sh                               多桌面共用片段（Plasma 启动段、zh_CN locale）
rootfs/desktop-configs/{niri,hyprland,xfce}/ 各桌面的 ~/.config 模板
rootfs/desktop-configs/xfce/xfce4/labwc/     XFCE 的 Wayland 会话：rc.xml/environment/autostart
rootfs/desktop-configs/xfce/xfconf/          xsettings / xfce4-panel / xfce4-desktop 静态配置
rootfs/desktop-configs/xfce/bin/             gemini-xfce-mac（首次登录的主题回退检查）
rootfs/desktop-configs/wallpapers/           catppuccin-mocha.png / bigsur.png
rootfs/overlay-linux-gemini/usr/local/bin/gemini-firstboot-resize   首次开机扩分区
Makefile                                     rootfs-{kde,niri,hyprland,xfce} 目标
```

## 验证建议

1. `make rootfs-niri`（或 `rootfs-xfce`）后，把 `out-gemini/gemini-rootfs.img` 刷到 p29
   （见 `docs/DEVICES-CN.md`；6 GiB 走 preloader 大约 3 分钟）；
2. 开机进 tty1 自动登录，`df -h /` 应已经是整块盘；
3. niri 已经实测通过（截图确认 waybar / 壁纸 / 窗口渲染正常）：
   `niri msg outputs` 看 `Logical size: 1440x720`、`Scale: 1.5`；起不来时先看 `LIBGL_ALWAYS_SOFTWARE`；
   `niri msg action screenshot-screen` 会自动存到 `~/Pictures/Screenshots/`，
   `scp` 回来就能当验收凭据；
4. Hyprland：`AQ_DRM_DEVICES` 多 GPU 变量不对会黑屏；`hyprctl monitors` 核对方向；
5. XFCE（**已实测通过**，截图确认：横屏 2160×1080、Apple 菜单图标、底部 Dock、
   WhiteSur 窗口红黄绿按钮在左）：
   - 起不来先看 `journalctl -b` 里 getty 是否 `start-limit-hit`（→ `systemctl
     reset-failed getty@tty1`）；
   - 配置报错会有 labnag 窗口：“Config errors detected”；也可以用
     `WLR_BACKENDS=headless timeout 6 labwc -C ~/.config/xfce4/labwc -d` 离线看
     labwc 的报错；
   - 方向：`wlr-randr` 看 `Transform: 90`；截图：`grim /tmp/x.png`（在会话里
     带上 `XDG_RUNTIME_DIR`/`DBUS_SESSION_BUS_ADDRESS`/`WAYLAND_DISPLAY`）；
   - 主题是否生成看 `ls /usr/share/themes` 里有没有 `WhiteSur-Dark-solid`，
     构建日志里有 `[rootfs] WhiteSur themes installed: …`。

## 可选增强：zsh + powerlevel10k + Meslo Nerd Font + fastfetch

**状态：2026-11-01 在 KDE（Arch）镜像上实机装好并验证；2026-11-03 已写进构建脚本**，
默认关闭，构建时加 `GEMINI_SHELL_EXTRAS=1` 打开：

```bash
GEMINI_SHELL_EXTRAS=1 make rootfs-kde      # Arch（60-rootfs-inner.sh 里，容器内的 chroot）
GEMINI_SHELL_EXTRAS=1 make kali-image      # Kali（scripts/69-shell-extras.sh，arm64 容器 + apt）
```

装的是什么 / 为什么：

| 组件 | 包 / 来源 | 说明 |
| --- | --- | --- |
| `zsh` | `pacman -S zsh` / `apt install zsh` | 登录 shell |
| powerlevel10k | <https://github.com/romkatv/powerlevel10k>，钉 `d05a1b0` | 装到 `/usr/share/zsh-theme-powerlevel10k`（Arch 仓库没有这个包，AUR 也只是一个 clone 包装） |
| 图标字体 | Arch: `ttf-meslo-nerd`（3.5.1，72 个 face，含 Regular/Bold/Italic/BoldItalic） | p10k 的图标全部来自 Nerd Font；这四种样式齐了才算“图标齐全” |
| `fastfetch` | `pacman -S fastfetch` / `apt install fastfetch` | 装了但**不自动运行**，手动敲 `ff` 才显示（2026-11-03 按用户要求改） |

设备上实际执行的步骤（可直接复用）：

```bash
pacman -S --needed zsh fastfetch ttf-meslo-nerd
git clone --depth=1 https://github.com/romkatv/powerlevel10k /tmp/p10k
install -d /usr/share/zsh-theme-powerlevel10k && cp -a /tmp/p10k/. /usr/share/zsh-theme-powerlevel10k/
cp /usr/share/zsh-theme-powerlevel10k/config/p10k-lean.zsh ~/.p10k.zsh
# ~/.zshrc：
#   source /usr/share/zsh-theme-powerlevel10k/powerlevel10k.zsh-theme
#   [[ -r ~/.p10k.zsh ]] && source ~/.p10k.zsh
#   ff                                   # 手动调用才显示，登录不再自动打印
usermod -s /usr/bin/zsh gemini      # Kali 镜像里是 kali 用户
fc-cache -f                          # ttf-meslo-nerd 的 post-install 已经做过
```

验证：

```bash
pacman -Q zsh fastfetch ttf-meslo-nerd        # 三个包都在
fc-list | grep -ci meslo                       # 72 个 face
getent passwd gemini | cut -d: -f7             # /usr/bin/zsh
zsh -ic 'echo $POWERLEVEL9K_MODE'              # nerdfont-complete
fastfetch --version                            # 2.70.0
```

### 构建里怎么做的（2026-11-03 已实现）

| 位置 | 做什么 |
| --- | --- |
| `scripts/60-rootfs.sh` | 把 `GEMINI_SHELL_EXTRAS` 和 `WS_THEME` 转发进 docker（**两个都没转发过**，所以 `WS_THEME=0` 以前也无效） |
| `scripts/60-rootfs-inner.sh`（Arch） | `GEMINI_SHELL_EXTRAS=1` 时在 chroot 里 `pacman -S zsh git fastfetch ttf-meslo-nerd`、clone p10k 到 `/usr/share/zsh-theme-powerlevel10k`、写 `~/.p10k.zsh`（`config/p10k-lean.zsh`）、`usermod -s /usr/bin/zsh gemini`、**`cp .bash_profile .zprofile`** |
| `scripts/69-shell-extras.sh`（Kali） | 同样的东西走 arm64 Kali 容器 + `apt install zsh fastfetch fonts-meslo-nerd`（没有那个包就打日志跳过），p10k 从 **宿主机** clone（Kali rootfs 里没有 git），装给用户 `kali`；`64-build-kali-image.sh` 里由 `GEMINI_SHELL_EXTRAS` 控制调用，失败只 warn |
| `rootfs/desktop-configs/shell/zshrc` | 唯一的 `~/.zshrc` 模板（两个发行版共用）：p10k 主题 + lean 配置 + 历史设置 + **`ff` 函数**（fastfetch 只在手动调用时运行；2026-11-03 之前是登录即打印，导致 tty1 和每个新 Konsole 都会刷一屏） |

**换登录 shell 必须同步 `.zprofile`**：这个镜像没有显示管理器，桌面是 tty1 的登录 shell
自己启动的，配置写在 `~/.bash_profile`；zsh 永远不读 `.bash_profile`，不复制就是
“开机只有一个空控制台”（2026-11-01 在设备上真的踩过，见下一节的坑）。

顺带修掉的老 bug：`TouchpadEmulator` 那段原来写在**容器**里
（`retry pacman` 里的 `retry` 在容器作用域根本不存在，`install ... /usr/bin/` 也装进
了容器），现在整段 `chroot` 进 rootfs 执行，工具链用完即删。

注意：

- 图标只有在**终端模拟器里选了这个 Nerd Font**（KDE 是 Konsole 配置文件、XFCE 是
  `xfce4-terminal` 的字体设置）才会显示；字体只是装进 `/usr/share/fonts`。
  设备上没配 Konsole profile，所以第一眼图标可能是方框。
- `p10k-lean.zsh` 是免交互的现成配置，不需要跑 `p10k configure`（那个向导要 TTY）。
- Kali 里桌面用户是 `kali`（登录 shell 本来就是 zsh，不用复制 profile），Arch 里是 `gemini`。

### BLE 鼠标/键盘（HOGP）需要 CONFIG_UHID

`input-hog` 把 GATT 报文经 `/dev/uhid` 交给内核，缺 `CONFIG_UHID` 时设备会显示
"已连接"却没有任何输入设备（日志 `input-hog profile accept failed`）。镜像已在
内核 fragment 里开 `CONFIG_UHID=m`，并由 `etc/modules-load.d/gemini-bt-hid.conf`
在 bluetoothd 之前加载 `uhid`/`hidp`。细节见 `docs/BT-BATTERY-CN.md`。

### fastfetch 不再随登录运行（2026-11-03）

`~/.zshrc` 里原来有一句 `command -v fastfetch >/dev/null && fastfetch ...`，因为这台机器的
**登录 shell 就是 tty1 启动 Plasma 的那个 shell**，再加上每个新开的 Konsole 都是交互式
zsh，于是开机和每次开终端都会刷一屏系统信息。现在改成 `ff` 函数，只在手动敲 `ff` 时显示
（logo 仍按 `/etc/os-release` 的 ID 选 arch/kali/auto）。fastfetch 包本身保留。

## 托盘电池图标：满电+插电时会消失（2026-11-03 定位，未修完）

**现象**：电池 100% 且插着充电器时，桌面右下角的电池图标消失（用户报告的就是这个）。

**根因**（读 powerdevil 6.8.2 的 applet 源码确认，设备上 `org.kde.plasma.battery.so`
就是 powerdevil 提供的）：

```qml
Plasmoid.status: {                     // applets/batterymonitor/main.qml
    if (inhibitionControl.isManuallyInhibited || !powerProfilesControl.isInDefaultPowerProfile)
        return PlasmaCore.Types.ActiveStatus;
    if (batteryControl.hasCumulative &&
        (batteryControl.state === BatteryControlModel.Discharging ||
         batteryControl.state === BatteryControlModel.Charging))
        return PlasmaCore.Types.ActiveStatus;
    return PlasmaCore.Types.PassiveStatus;      // ← 满电时走这里
}
```

状态为 Passive 的托盘项会被系统托盘收进"隐藏区"（`applets/systemtray/qml/AbstractItem.qml`:
`inHiddenLayout: effectiveStatus === PassiveStatus`）。而且它的
`CompactRepresentation.qml` 里各元素都用 `isSomehowFullyCharged` 关掉了，所以即使
强行显示也是空的。**这台机器没有 power-profiles-daemon**，`isInDefaultPowerProfile`
恒为真，所以满电时必然是 Passive。

试过但**无效**的：
- 托盘配置 `shownItems=org.kde.plasma.battery` / `showAllItems=true`
  （在 `[Containments][2][Applets][7][General]` 里）—— 强制 Active 也不显示，
  因为 applet 自己什么都不画；
- 自建挂件 `org.gemini.batterymonitor`（读 `org.kde.plasma.private.battery` 的
  `BatteryControlModel`）：applet 能被面板创建（`widgetById()` 查得到，
  `journalctl _COMM=plasmashell` 里没有加载错误），但面板里**画不出来**，
  尺寸/位置都不对。踩过的坑：类型名是 `BatteryControlModel` 不是
  `BatteryControl`（写错会报 "BatteryControl is not a type"，plasma 会弹"发生错误"）；
  面板 applet 的尺寸要靠 `Layout.minimum*/preferred*`，只写 `implicitWidth` 会是 0 宽。

**还能试的路子**（需要在设备前交互调试）：
1. 继续调自建挂件（用 `plasmoidviewer`/面板里直接加，看它到底被放在哪）；
2. 装 `power-profiles-daemon` 并把 profile 固定成非默认值（power-saver/performance）——
   按上面的源码，这会让电池 applet **恒为 Active**，代价是电源策略被改；
3. 接受现状（满电时不显示）。

### 2026-11-05 续：图标"冻住"是另一回事——闲置关屏

上面讲的是"满电时图标被收进隐藏区"，是 Plasma 的设计。但同一天在设备 B（纯 stock
Plasma）上发现另一种更像故障的现象：**整块面板（时钟、电池、任务栏）都不再更新**，
新开的窗口也不刷新，重启 `plasma-plasmashell.service` 无效，`reboot` 才好，然后约
10 分钟又犯。

真因不是合成器，是**屏幕被闲置关掉了**：

```
cat /sys/class/drm/card0-DSI-1/dpms            -> Off
cat /sys/class/backlight/backlight/brightness  -> 26    （max 1023，几乎全黑）
```

PowerDevil 默认值是 ~5 min 调暗、~10 min 关 DPMS；mtk-drm 的 DSI 面板**不响应 DPMS 关、
背光也不灭**，所以屏幕停在最后一帧 —— 面板上的一切都停在那一刻，看起来像桌面卡死。
两次开机的冻结时刻都精确落在登录后 ~10 分钟（09:44→09:55、10:31→10:41）。

修法（已进镜像，`rootfs/overlay-linux-gemini/etc/xdg/powerdevilrc`）：AC/BAT 都不调暗、
不关屏、不挂起、`PowerButtonAction=16`；XFCE 镜像用
`rootfs/desktop-configs/{xfce,kali}/xfce4/xfconf/xfce-perchannel-xml/xfce4-power-manager.xml`
（`dpms-enabled=false`、`blank-on-*=0`、`inactivity-*=14`），Hyprland/niri 的 idle 脚本
也不再 `dpms off / power-off-monitors`。设备上不刷机就能改：
`/etc/xdg/powerdevilrc` + `~/.config/powerdevilrc` 然后重启 `plasma-powerdevil`。

**排查陷阱**：SSH 里用 `spectacle` 截图走 screencopy（合成器侧），不保证等于物理屏幕上
那一帧，所以别用截图判断"面板是否在刷新"。判据是 `dpms` 状态 + 面板时钟 vs `date`。

**别用"闲置调暗"当折中**：实测 PowerDevil 的 `DimDisplayIdleTimeoutSec=180` 会把背光从
83/1023 压到 **26/1023**（几乎全黑），比关屏好不了多少，所以这里选了"永不调暗 + 永不关屏"。


## tty1 开机时的 `no matches found: .../wayland-?` 报错（2026-11-03 修）

现象：每次开机，tty1 上（Plasma 起来之前那几秒）刷一串
`/home/gemini/.zprofile:27: no matches found: /run/user/1001/wayland-?`。

原因：登录 shell 是 **zsh**，而 `.zprofile` 里那段"等到 compositor 起来再转屏"的循环写的是

```sh
for sock in "$XDG_RUNTIME_DIR"/wayland-?; do
```

zsh 默认开着 `nomatch`：**通配符匹配不到任何文件就报错并中止该命令**（bash 会把模式原样传下去）。
KWin 的 socket 在循环刚启动时还不存在，于是每 0.1 秒重试一次就报一次。

修法：不要用通配符，直接枚举编号（这段逻辑在 `scripts/60-rootfs-inner.sh` 的 `.bash_profile`
heredoc 里，构建时会复制成 `.zprofile`，所以改脚本才不会再犯）：

```sh
for i in 0 1 2 3 4 5 6 7 8 9; do
    sock="$XDG_RUNTIME_DIR/wayland-$i"
    [ -S "$sock" ] || continue
    ...
```

顺带修掉一个潜在 bug：原来 `plasma_pid=$!` 写在
`command -v gemini-scale-guard … && gemini-scale-guard --watch &` **之后**，取到的是
看门狗的 pid，`wait "$plasma_pid"` 等的不是 Plasma。现在 `startplasma-wayland &` 之后立刻取 pid。

验证：`cat /tmp/kde-rotation.log` 出现 `rotated via wayland-1 after 2.4s`（新写法才打得出
`wayland-N` 的字面量），tty1 不再刷报错。

## 汉化 + fcitx5 中文输入法（KDE / Arch，2026-11-01 实机验证）

```bash
# 1. 中文 locale
sed -i 's/^#zh_CN.UTF-8/zh_CN.UTF-8/' /etc/locale.gen
locale-gen
echo 'LANG=zh_CN.UTF-8' > /etc/locale.conf      # 系统级；Plasma 也会读 ~/.config/plasma-localerc

# 2. 输入法
pacman -S --needed fcitx5 fcitx5-chinese-addons fcitx5-configtool fcitx5-gtk fcitx5-qt
```

用户侧配置（`gemini`）：

```ini
# ~/.config/kwinrc  —— Plasma 6 Wayland 下 fcitx5 必须由 KWin 启动
# 这个键是 .desktop 文件的**绝对路径**（kwin.kcfg 里 type="Path"），KWin 用
# readPathEntry 读它、再取该 .desktop 的 Exec 当命令，并通过 WAYLAND_SOCKET
# 把 input-method 连接交给这个子进程。
[Wayland]
InputMethod[$e]=/usr/share/applications/org.fcitx.Fcitx5.desktop
```

```ini
# ~/.config/autostart/org.fcitx.Fcitx5.desktop —— 必须屏蔽 XDG autostart 那一份
# 否则它会先启动并占住 org.fcitx.Fcitx5，KWin 拉起的实例报
# "Failed to create addon: dbus ... Is there another fcitx already running?" 退出，
# 而活下来的那个实例只有 "Using Wayland native input method protocol: 0"（打不出中文）。
[Desktop Entry]
Type=Application
Name=Fcitx 5 (started by KWin as input method)
Exec=/usr/bin/fcitx5
Hidden=true
```

```ini
# ~/.config/plasma-localerc —— 桌面语言/格式
[Formats]
LANG=zh_CN.UTF-8

[Translations]
LANGUAGE=zh_CN
```

```ini
# ~/.config/fcitx5/profile —— 默认输入法 = 拼音
[Groups/0]
Name=Default
Default Layout=us
DefaultIM=pinyin
[Groups/0/Items/0]
Name=keyboard-us
Layout=
[Groups/0/Items/1]
Name=pinyin
Layout=
[GroupOrder]
0=Default
```

```sh
# ~/.config/environment.d/50-fcitx5.conf —— 只给 XWayland/X11 应用用；
# Wayland 原生应用走 kwin 的 text-input，**不要**再设 GTK_IM_MODULE/QT_IM_MODULE
XMODIFIERS=@im=fcitx
```

验证：

```bash
grep -E '^(LANG|LANGUAGE)' /proc/$(pgrep -x plasmashell)/environ   # LANG=zh_CN.UTF-8 / LANGUAGE=zh_CN
ls /usr/share/locale/zh_CN/LC_MESSAGES/ | grep -c plasma           # 139 份等离子翻译
pgrep -af fcitx5                                                   # /usr/bin/fcitx5（用户 gemini）
kreadconfig6 --file kwinrc --group Wayland --key InputMethod        # /usr/share/applications/org.fcitx.Fcitx5.desktop
fcitx5-diagnose | grep -E 'DefaultIM|wayland'                      # DefaultIM=pinyin
journalctl -b -t fcitx5 | grep -m1 'input method protocol'         # 必须是 : 1（: 0 = 没接上 KWin）
cat /proc/$(pgrep -x fcitx5)/cgroup | head -1                      # 应落在 plasma-kwin_wayland.service
```

使用：`Ctrl+Space` 切换中英（fcitx5 默认），托盘里也有 fcitx5 图标；
`fcitx5-configtool` 可以加/换输入法（拼音、双拼、五笔…）。

### ⚠️ 一个必须记住的坑：换 zsh 登录 shell 会“丢桌面”

KDE 会话是由**登录 shell** 在 tty1 上启动的（Arch 镜像写在 `~/.bash_profile` 里：
设置 `KWIN_DRM_DEVICES` → `startplasma-wayland` → 等 wayland socket 后转屏）。
把 `gemini` 的 shell 改成 zsh 之后 `.bash_profile` 不再执行，**开机只剩 tty、没有桌面**。
修法：把同样的内容放到 `~/.zprofile`（本次就是 `cp .bash_profile .zprofile`）。
以后构建如果默认用 zsh，模板里这两个文件都要写。

## 键盘布局：US 还是 UK（`gemini-us` / `gemini-gb`）

Gemini/Astro 的物理键盘有 US 和 UK 两种版本，差别就在数字行和几个符号：

| 键 | US（`gemini-us`） | UK（`gemini-gb`） |
| --- | --- | --- |
| Shift+2 | `@` | `"` |
| Shift+3 | `#` | `£` |
| Shift+4 | `$`（AltGr: €） | `$`（AltGr: €） |
| Shift+6/7/8 | `^ & *` | `^ & *` |
| Shift+9/0 | `( )` | `( )` |
| 反斜杠 | Enter 左侧独立键 | `#` 兼作 |

参考图（US 版，Astro Slide 同款布局）：`docs/keyboard-us.jpg`。

### 切换

```bash
# 控制台：直接改 /etc/vconsole.conf，然后重启 vconsole 服务
sed -i 's/^KEYMAP=.*/KEYMAP=gemini-us/' /etc/vconsole.conf
systemctl restart systemd-vconsole-setup
localectl status                      # VC Keymap: gemini-us

# 临时（不清屏、立即生效）
gemini-keymap us        # 或 gemini-keymap gb
```

GUI（KDE/Wayland）用的是 XKB 布局，跟控制台 keymap 是两套。镜像里给用户写的是
`~/.config/kxkbrc` → `LayoutList=gemini`（`gemini` = 标准 `us` + 3 个键的修正，见下节）。

⚠️ **坑**：`localectl set-keymap gemini-us` 会被模糊匹配成发行版自带的 **`us-acentos`**
（因为 kbd 的 keymap 名在 `/usr/share/kbd/keymaps/gemini/` 子目录里，localectl 的搜索会命中别的 `us*`）。
所以控制台 keymap 要**直接写 `/etc/vconsole.conf`**，不要用 `localectl set-keymap`。

改完控制台 keymap 后当前 VT 立即生效；GUI 的布局改动需要**重新登录**（或 System Settings →
Keyboard 里手动选 `us`）。

### 键盘映射（2026-11-02 定稿：Fn 层在 keyd，XKB 只补 3 个键）

先把整块键盘**逐个键测**了一遍（`tools/keymap-probe.py`，每行一批、按满就停），
拿到的是 LED 图和厂商 kbd keymap 都不可靠、只有实测才准的表：

| 印在键上的字 | 矩阵上报 | 备注 |
| --- | --- | --- |
| `1`…`0` `Q`…`P` `A`…`L` `Z`…`M` `Tab` `Ctrl` `Alt` `Shift` | 就是同名 keycode | 和标准 US 完全一致 |
| `Del`（右上角） | **`KEY_BACKSPACE`** | 全键盘唯一能擦字的键 |
| `\` `\|` `:` | **`KEY_APOSTROPHE`** | 位置是反斜杠，keycode 却是单引号 |
| `/` 在上 `,` 在下（`Sym`） | **`KEY_COMMA`** | 普通层 `/`，Shift 层 `,`（US 默认是 `,`/`<`） |
| `.` `?` `☺` | **`KEY_DOT`** | 普通层 `.`，Shift 层要 `?`（US 默认是 `>`） |
| `△` `▽` `◁` `▷` | `KEY_UP/DOWN/LEFT/RIGHT` | Fn 层 = PgUp/PgDn/Home/End |
| `Fn` | `KEY_LEFTMETA` | 因此**不能**用 XKB level3 做 Fn 层 |
| `Esc`（顶排最左，Fn 标 `On/Off`） | **`KEY_POWER`**（来自 `mtk-pmic-keys`，不是矩阵键） | tap = Esc、长按 ≥1 s = 电源菜单，在 keyd 的 `pmic.conf` 里拆（2026-11-03 实机确认） |

分两层实现：

1. **Fn 层放 keyd**（`rootfs/desktop-configs/keyd/default.conf` → `/etc/keyd/default.conf`，
   `keyd.service` 已 enable）。因为 Fn 上报 `KEY_LEFTMETA`，若用 XKB 的 level3，
   Fn+X 到应用那儿就成了 Super+X，会被 KWin 的全局快捷键先吃掉；放在合成器
   下面还顺带让 Fn 层在 VT 里也能用。`[main]` 里三条：
   `leftmeta = layer(fn)`、`apostrophe = backslash`（把那个反斜杠键修正回来）。
   顶排最左的 `Esc` **不在矩阵里**，它是 MT6351 的电源键（`mtk-pmic-keys` 报
   `KEY_POWER`），所以那条 `power = timeout(esc, 1000, command(gemini-powermenu))`
   写在另一个文件 `pmic.conf` 里——keyd 的通配 `[ids] *` **匹配不到这类"只有电源键"的设备**
   （日志里是 `DEVICE: ignoring ... (mtk-pmic-keys)`），必须用显式
   `[ids] 0001:0001` 才会 `match`。
   Fn 层按**键帽上印的字**做，不按厂商 keymap（厂商那份是欧洲版的第三/四列）：
   `1`→`~` `2`→`` ` `` `5`→`<` `6`→`>` `7`→`[` `8`→`]` `9`→`{` `0`→`}`、
   `I`→`+` `O`→`-` `P`→`=`（`U` 没有 Fn 标记，按了就是 `u`）、
   `J`→`_` `K`→`;` `L`→`"`、反斜杠键→`:`、`M`→`'`、
   `Q`→play `W`→prev `E`→next `R`→截图 `T`→麦克风静音、
   `C`→vol- `V`→vol+ `B`→bright- `N`→bright+、`Tab`→CapsLock、
   方向键→Home/PgDn/PgUp/End，另外 `[fn+shift]` 的 `1`…`0` → F1…F10。
   注意 **Fn 的符号标记印在键帽的下边缘**（不是上边缘），第一版就是把这个读错了一格。
2. **XKB 只补 4 个键**：`include "us(basic)"` + `<BKSL>`=`[bar, backslash]`（那个
   `\ \| :` 键：普通 `|`、Shift `\`，Fn `:` 由 keyd 发 `S-semicolon`）、
   `<AB08>`=`[slash, comma]`、`<AB09>`=`[period, question]`、`<LSGT>`=`[less, greater]`。
   最后这条是因为 Shift 层被 `?` `/` 占了：**`<` `>` 改由 Fn+5 / Fn+6 发 `KEY_102ND`**
   （ISO 102nd 键），再由 `<LSGT>` 映射成 `less`/`greater`。
   控制台 kbd map 里 `keycode 43 = | \`、`51 = slash comma`、`52 = period question`、
   `86 = less greater` 已经对齐（kbd map 只在 keyd 没跑时才起作用）。

   ⚠️ **`<AC11>` 千万不要覆盖**（2026-11-03 踩的坑）：那个键的 keycode 是
   `KEY_APOSTROPHE`，改成 `[backslash, bar]` 之后 keyd 的 `[fn] m = apostrophe`
   也跟着被映射成反斜杠——表现就是 **Fn+M 出 `\`（应 `'`）、Fn+L 出 `|`（应 `"`）**。
   正确做法是让 keyd 的 `[main] apostrophe = backslash` 负责那个物理键，
   `<AC11>` 保持 stock 的 `apostrophe, quotedbl`。

`Del` 的取舍：**所有层都是 BackSpace**（这是全键盘唯一能擦字的键），没有 Delete；
控制台 map 也改成 `keycode 14 = BackSpace`，两边一致。要 Delete 只能另找键。

#### 为什么镜像里改的是 `symbols/us` 而不是自定义布局名（2026-11-03 实测）

一开始用的是独立布局名 `gemini`（`rootfs/desktop-configs/gemini-xkb-symbols` →
`/usr/share/X11/xkb/symbols/gemini` + `kxkbrc` 的 `LayoutList=gemini`），
后来发现**这台机器上它永远不会生效**：

- 每次会话启动后 `kxkbrc` 都被改写成 `LayoutList=us`，`getLayoutsList` 只返回 `us`；
- 只在 `kxkbrc` 里写 gemini、`localectl set-x11-keymap gemini`、会话环境里
  `XKB_DEFAULT_LAYOUT=gemini` 都没用；把 gemini 注册进 `rules/evdev.xml`
  （`xkbcli list` 已能看到）也没用；
- 唯一能让 gemini 生效的办法是 `chattr +i ~/.config/kxkbrc` 挡住回写——说明是**会话自己在
  启动/退出时把当前布局写回 kxkbrc**，而它手里一直是 us。

所以最终方案是**直接改 stock 的 `us` 布局**：`scripts/60-rootfs-inner.sh` 在构建时把上面
4 个键的覆盖写进 `/usr/share/X11/xkb/symbols/us` 的 `basic` 段（幂等，已在构建里验证
`xkbcli compile-keymap --layout us` 通过），`kxkbrc` 就老老实实写 `LayoutList=us`。
`symbols/gemini` 仍然装着、`evdev.xml` 里也注册着（所以手动选 `gemini` 也能用），
只是**实际跑的是打过补丁的 `us`**——两处符号要保持一致。

副作用/注意：
- 这是 `xkeyboard-config` 包的文件，`pacman -Syu` 升级该包会覆盖，升级后要重新跑
  `make rootfs-kde arch-x25-spflash`（或手动重打补丁）；
- 排查时别信 `localectl status` 的 `VC Keymap`——`localectl set-x11-keymap` 会把
  `/etc/vconsole.conf` 的 `KEYMAP` 改坏（这台机器上变成了 `us-acentos`），
  改完要么手工写回 `KEYMAP=gemini-us`，要么用 `loadkeys` 验证。

`Fn+R` 的截图：keyd 里是 `r = command(gemini-screenshot)`，
`/usr/local/bin/gemini-screenshot` 会找 seat0 的登录用户，用
`busctl --user --machine=<user>@.host call org.kde.Spectacle / org.kde.Spectacle FullScreen i 0`
让 Spectacle 存图（默认 `~/图片/Screenshots`），非 KDE 桌面回落到 `grim`。
不用 `Print` 键是因为这个桌面里没有任何组件绑定 Print，按了没反应。
`Fn+T` 是 `t = micmute`（`KEY_MICMUTE` → `XF86AudioMicMute`），Plasma 的音量小程序
自己绑了 `mic_mute`，所以直接生效（实测 `wpctl` 里出现 `[MUTED]`）。

验证办法（不需要人肉按键）：

```bash
# 设备上：keyd 把注入的虚拟键盘也当键盘处理，monitor 直接打印重映射后的键名
timeout 20 keyd monitor > /tmp/mon.log &
python3 tools/keymap-inject.py meta+1 meta+7 meta+u apostrophe shift+dot meta+6
# -> 应该看到 ` `[` `=` `\` `?` `<`（前者是 keyd 输出，后者是 XKB 之后的字符）
```

或走整条 GUI 链路再截图：`spectacle --fullscreen -b -n -o /tmp/x.png`
（跑在 `env -i` 里时必须给 `QT_QPA_PLATFORM=wayland`，否则 Qt 会去试 xcb 然后 core dump）。

#### 踩过的坑（都别再踩）

- **keyd 2.6.0 不支持行尾注释**：`1 = S-grave   # ~` 会让 keyd 把 `#` 之后当 action，
  整条绑定被丢弃（`keyd check` 报 `invalid key or action`）。注释只能单独一行。
  上一版配置就是因为这个**一条都没生效**，却看起来“测过了”。
- **厂商 kbd map 里有一批 kbd 不认识的 keysym**（`U+03a9`→`Omega`、`U+2122`→`trademark`、
  `U+2190`→箭头、`U+263a`），`loadkeys` 会报 `unknown keysym` 并让整份 map 落到
  `lk_add_key called with bad keycode -1`，结果是**只加载了一半**。镜像里的
  `gemini-us.map`/`gemini-gb.map` 已把这些 >U+00FF 的符号换成 `VoidSymbol`
  （`U+20AC` 欧元保留，kbd 支持），现在 `loadkeys gemini-us` 零告警。
- **KWin 不会因为 `kxkbrc` 改动就换布局**：`org.kde.keyboard /Layouts` 只有
  `getLayoutsList`/`setLayout(u)`（没有按名字设），改完必须**重启会话/重启**。
  这台机器没有 sddm，桌面是 `getty@tty1` 自动登录后 `.zprofile` 里 `startplasma-wayland`。
- 这台机器上 Wayland display 是 **`wayland-1`**（不是 `wayland-0`）；
  root 想用 `busctl --user` 得清掉继承来的 `DBUS_SESSION_BUS_ADDRESS`（root 指向
  `/run/user/0/bus`，会 `Operation not permitted`）：
  ```bash
  su gemini -c 'env -i PATH=/usr/bin XDG_RUNTIME_DIR=/run/user/1001 \
    DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1001/bus busctl --user ...'
  ```

#### 还没做的

- ~~`Esc` 是死的~~ **已解决（2026-11-03）**：它压根不是矩阵键——MT6351 PMIC 的
  电源键就是它（DTS 里 `mtk-pmic-keys` 的 `power` 子节点，`power-off-time-sec = 11`
  也是这条线的硬复位）。所以**不需要刷内核**。keyd 的 `pmic.conf` 里现在是
  `power = timeout(esc, 1000, command(gemini-powermenu))`：tap < 1 s → Esc，
  按住 ≥1 s → 由 `gemini-powermenu` 拉起 KDE 的"重启/关机/注销/取消"界面。
  计时是**从按下算**的（实测：按下后 1.02 s 执行命令，此时键还按着）。
  DT 里那条把 (7,3)…(7,6) 四个空格子映射成 `KEY_ESC` 的补丁（0032）**留着当保险**：
  对这台机器没有作用，但万一以后某批机器真把 Esc 接进矩阵，它就能用。
- **为什么长按不直接发 `KEY_POWER`**（踩过的两个坑，别再试）：
  1. `systemd-logind` 的"短按/长按"阈值是 **5 s**，PowerDevil 又按自己的时长判断，
     所以按住时发出的 `KEY_POWER` 只有**松手**那一刻才会被 PowerDevil 处理——
     `timeout(esc, 1000, power)` 的观感就是"松手才弹菜单"（用户最初的抱怨）。
  2. 想让它"按住 1 秒就动作"只能伪造一次完整短按（`macro(power)`），但那等于
     真的按了一下电源键：这台机器 `PowerButtonAction` 默认是**关机**，
     2026-11-03 试的时候设备直接关机重启了。
  现在的对策：`~/.config/powerdevilrc` 里 `[AC][SuspendAndShutdown] PowerButtonAction=16`
  （`PromptLogoutDialog`），**误碰电源键不再会关机**；长按走 `command()` 直接调
  `/usr/bin/plasma-shutdown`。
- ⚠️ **遗留**：Plasma 6.8 Wayland 下 `plasma-shutdown` 独立启动后**不一定画出窗口**
  （`org.kde.Shutdown` 的 D-Bus 激活也常报 `already registered; quitting`），
  所以长按有时只是"没有反应"。这个是 KDE 这边的问题：`org.kde.ksmserver` 在
  Wayland 下是空壳（没有 `logout` 方法）、`PromptLogoutDialog` 也是空操作。
  要换行为就改 `pmic.conf` 里那一行（例如 `command(systemctl poweroff)` 直接关机，
  `command(loginctl lock-session)` 锁屏）。
- Fn+3 / Fn+4 的 `£` `€`、`.?` 键上的 `☺`、A/D/F 上的 □▦✛ 三个窗口图标、`,/` 键的
  `Sym` 层都没做：keyd 只能发键名，这些要么走 keyd 的 UTF-8+`~/.XCompose`
  （GTK4 对超大 XCompose 有崩溃 bug），要么先不做。
- 长按 Esc 的动作由 `pmic.conf` 的 `command(gemini-powermenu)` 决定（弹 KDE 电源界面），
  不再是 `KEY_POWER`；真实电源键（keyd 没跑的时候）由 PowerDevil 的
  `PowerButtonAction=16` 处理（什么都不做，所以不会误关机）。

### ⚠️ 同一行的两个键不能同时按（`drive-inactive-cols`，2026-11-03 实测修好）

症状：`Fn+M` 没反应（`Fn+L` 正常）、`Fn+空格` `Fn+.` `Fn+,` 也全都没反应，
最后连"按住 M 再按空格"（完全不涉及 Fn）也丢键。

用 `evtest --grab /dev/input/event2` 抓原始事件就能看出来：按住 Fn 时硬件根本
没产生第二个键的 `EV_KEY`。对照板级 DTS 的 `linux,keymap` 发现 `M`、空格、`.`、`,`、
`Fn`、`Alt`、`Ctrl` **全在同一根行线（行 4）上**，而键盘节点里有
`drive-inactive-cols`：

```dts
keyboard_matrix: keyboard-matrix {
        compatible = "gpio-matrix-keypad";
        gpio-activelow;
        drive-inactive-cols;        /* ← 罪魁祸首，已删 */
```

这个属性让"当前没被选中的列"被**推挽驱动成高电平**。同一行两个键同时按下时，
行线被同时短接到"低电平的活动列"和"高电平的非活动列"——两个推挽输出对打，
行线读到高电平，于是后按的那个键永远读不到。不同行的组合（`Fn+L`）不受影响。

修法：**删掉 `drive-inactive-cols`**。没有这个属性时内核把非活动列设成输入
（高阻），行线只靠外部上拉，任何同行组合都能正常识别。代价是无二极管的矩阵
理论上有 ghosting（三键成矩形时可能多出一个幻影键），实际使用中可忽略。

验证方法（不刷机、用 `tools/kbscan-i2c.py`）：解绑内核驱动 → 用 userspace 通过
i2c 直接扫 AW9523（非活动列保持高阻）→ 按 `Fn+M`，日志里应该出现
`LEFTMETA M` 两个键；改回推挽就是只剩 `LEFTMETA`。实测高阻模式下
`Fn+M`、`M+SPACE` 都正常，于是才改 DTS 重建内核并刷 boot。

- 板级 DTS 是 `patches/dts/mt6797-gemini-pda-linux-gemini.dts`（权威文件），
  改完 `make kernel-gemini bootimg-gemini` 再 `scripts/81-spft-flash.sh` 刷 boot；
- 用 `dtc -I dtb -O dts out-gemini/boot/mt6797-gemini-pda.dtb | grep -c drive-inactive-cols`
  应为 0，刷完在设备上 `grep -c drive-inactive-cols /sys/firmware/fdt` 也应为 0；
- ⚠️ 暂停中的 LK 键盘扫描（`docs/LK-CN.md`）用的是 `OUT1 = ~(1<<col)`，即
  **同样把非活动列推挽拉高**，恢复那项工作时必须改成逐列切 CONF（非活动列高阻），
  否则 Fn 层的行 4 组合同样全废。

### 测量工具（以后键盘再对不上时用这个）

```bash
# ① 逐键测量（设备上，root）：每批 N 次按键后自己停，空闲 30 s 也停
tools/keymap-probe.py 11 180 30          # 只看这一批该按的几个键
#   -> idx=1 scan=0 code=2 KEY_1 …
# ② 整排/整块原始抓取（evtest --grab + 空闲看门狗）
tools/keymap-raw.sh /tmp/raw.log 900 50   # 有按键就继续，安静 50 s 自动放开 grab
#   注意：grep "value 1" 会误中 MSC_SCAN=1 的行，正确过滤是
#   grep "type 1 (EV_KEY)" | grep "value 1"
# ③ 验证 keyd 的行不行（不需要碰真键盘）
python3 tools/keymap-inject.py meta+7 shift+dot
HOLD=2.6 python3 tools/keymap-inject.py esc   # 长按：测 timeout()/overload()
keyd monitor | grep down                # 同时开一个窗口看输出
```

老脚本 `tools/keymap-learn.sh` + `tools/keymap-legend.txt` + `tools/keymap-to-xkb.py`
还在（它按固定时长录、再拿 legend 顺序对齐，一次按错就跑偏），现在只作为
“想再生成一份带 Fn 层的 XKB 布局”的参考；当前方案不需要它。

### KDE 的分数缩放：曾经会打死 panfrost，2026-11-03 复测已可用

**2026-11-01 的旧故障**（保留记录）：把缩放设成 **1.25** 后 `panfrost` 开始刷
`js fault, js=0, status=INSTR_INVALID_ENC` + `Gave up allocating registers`，
KWin 空转 90% CPU、屏幕黑掉；普通 reboot 清不掉（要断电冷启动），而且写坏的
`~/.config/kscreen/*` 会让它每次开机复发。

**2026-11-03 在当前镜像上复测（Mesa 26.2.6 / kwin 6.8.2）：1.25、1.5、1.75、2 全部正常**。
代码是同样的 `KWIN_DRM_DEVICES=/dev/dri/card1:/dev/dri/card0`（panfrost 渲染、
mediatek 扫描输出），`kwinrc` 里 `blurEnabled=false` / `translucencyEnabled=false`。
测试方法：`kscreen-doctor output.DSI-1.scale.1.25` 逐个试，每次等 5 s 后看
`dmesg | grep -icE "js fault|Gave up allocating|INSTR_INVALID_ENC"` 是否增加、
KWin CPU 是否正常，并截图确认画面（该轮 4 个值全部 0 报错、CPU 9–12%）。

既然曾经复发过，镜像里加了一道**只对真故障反应**的护栏 `/usr/local/bin/gemini-scale-guard`
（由 `~/.zprofile` 调用，源码在 `rootfs/overlay-linux-gemini/usr/local/bin/`）：

| 模式 | 时机 | 行为 |
| --- | --- | --- |
| `--start` | `startplasma-wayland` 之前 | 若配置里的 scale 等于 `pending`（上次会话没确认过就死了）且有 `good` 值，就先退回 `good` |
| `--watch` | 启动之后常驻 | 15 s 后无 panfrost 报错 → 把当前值记为 `good`；之后若出现报错且 scale 是分数 → 立刻改回整数（`kscreen-doctor` + 写配置），KWin 卡死（CPU>80% 且命令失败）就重启 |

状态存在 `~/.config/gemini-scale.state`（`good=` / `pending=`），日志
`/tmp/gemini-scale-guard.log`。因为确认后才写 `good`，**用户正常在系统设置里改缩放不会被误回退**。

需要更大 UI 又不想动缩放时的老办法仍然可用：只调字体 DPI
（`系统设置 → 字体`，或 `xfconf-query -c xsettings -p /Xft/DPI -s 144` 那种 ×1.5 的等效写法）。

### 旧方案：靠 legend 反向生成 XKB 布局（已不再用于 Fn 层）

`tools/keymap-learn.sh`（定长录制）+ `tools/keymap-legend.txt`（每键四个符号）+
`tools/keymap-to-xkb.py`（生成 FOUR_LEVEL 布局）这套还在，但**不再用于当前镜像**：
它把 Fn 当成 `Mod5`/LevelThree，Fn+X 会和 Super+X 撞车（见上一节）；
而且它要求“按键顺序和 legend 完全一致”，按错一个就整份错，采到的数据也没法自我校验。
现在它只作为“想再生成一份带 Fn 层的 XKB 布局”的参考。

### 键盘映射速查表（2026-11-02 实测，B 机）

电子表格版：`docs/gemini-keymap-check.xlsx`（每排物理键三行，第二张表含 keycode 明细）；
用户核对后定稿的是 `docs/gemini-keymap-check-modify.xlsx`——keyd/XKB 就是按它实现的。

| 按键 | 普通 | Shift | Fn | Fn+Shift |
| --- | --- | --- | --- | --- |
| `1`…`0` | 1…0 | ! @ # $ % ^ & * ( ) | ~ ` £ € < > [ ] { } | F1…F10 |
| `Q` `W` `E` `R` `T` | — | — | play prev next 截图 麦克风静音 | — |
| `U` | — | — | —（按了就是 `u`） | — |
| `I` `O` `P` | — | — | `+` `-` `=` | — |
| `J` `K` `L` | — | — | `_` `;` `"` | — |
| `\ \| :` 键（L 右边） | `\|` | `\` | `:` | — |
| `M` | — | — | `'` | — |
| `/ ,` 键（Sym） | `/` | `,` | — | — |
| `. ? ☺` 键 | `.` | `?` | — | — |
| `C` `V` `B` `N` | — | — | vol- vol+ bright- bright+ | — |
| `Tab` | — | — | CapsLock | — |
| `Del` | BackSpace | BackSpace | BackSpace | BackSpace |
| `△` `▽` `◁` `▷` | 方向键 | — | PgUp PgDn Home End | — |
| `Esc` | **Esc**（keyd 把 PMIC 电源键的 tap 拆出来；长按 ≥1 s = 电源菜单） | | | |
| `Fn` | 层键（keyd `layer(fn)`，不再发 Super） | | | |
