#!/bin/bash
# scripts/rootfs/desktops/niri.sh -- niri（scrollable tiling Wayland 合成器）镜像
#
# niri 自己读 DRM 的 panel-orientation 属性并转屏，所以触摸/显示都不需要额外
# 矩阵；屏幕方向写在 ~/.config/niri/config.kdl（output DSI-1, transform 90）。
. /scripts/rootfs/desktops/common.sh

desktop_packages() {
	cat <<'EOF'
niri
xwayland-satellite
foot
kitty
# DMS = Dux Modular Shell（原 DankMaterialShell）。ALARM 的 extra 里就有 aarch64 原生包，
# 不用编译也不用 AUR：dux-shell 依赖 quickshell（QtQuick 场景图，走 panfrost）。
# 顶栏 / 通知 / 锁屏 / 启动器 / 壁纸取色全部由它接管，waybar+mako+swaylock+fuzzel+swayidle
# 这一整套（以及各自的配色配置）在 2026-11-22 全部删除。
quickshell
dux-shell
# DMS 的默认字体：Inter（界面）、Material Symbols（图标）、Fira Code（等宽）
inter-font
ttf-material-symbols-variable
# 按壁纸生成 Material You 配色（DMS 的 optdep，缺了只能选内置调色板）
matugen
# 壁纸兜底：DMS 首帧要 30-40 s，这期间由 swaybg 先把图铺上（配置里 spawn）
swaybg
wl-clipboard
cliphist
brightnessctl
playerctl
# grim: /usr/local/bin/gemini-screenshot（Fn+R，keyd 调）在非 KDE 桌面用 grim 回退；
# 没有它 Fn+R 在 niri 下静默失败
grim
pavucontrol
polkit-gnome
gnome-keyring
# portal 后端：niri 自带 /usr/share/xdg-desktop-portal/niri-portals.conf，内容是
#   default=gnome;gtk;  Access=gtk;  Notification=gtk;  Secret=gnome-keyring;
# 所以只缺 gnome 那一半；没有它，DMS/浏览器要的 ScreenCast/Screenshot 没有后端。
xdg-desktop-portal-gtk
xdg-desktop-portal-gnome
# 浏览器：KDE 镜像里是基础包，niri 之前漏了（用户要求“除桌面外和 KDE 一样”）
firefox
adw-gtk-theme
papirus-icon-theme
gsettings-desktop-schemas
dconf
# 主题字体：config.kdl / kitty 按 JetBrainsMono Nerd Font 排版
ttf-jetbrains-mono-nerd
btop
# images are expected to carry these two (KDE pulls them transitively; niri does
# not) — tools/check-image-ownership.sh treats them as required
cifs-utils
libutempter
yazi
fcitx5
fcitx5-qt
fcitx5-gtk
fcitx5-chinese-addons
fcitx5-configtool
EOF
}

desktop_system_units() {
	# 中文界面。DMS 的日期/星期、GTK 应用、输入法都需要 zh_CN.UTF-8：
	#   * 缺了它 DMS 的时钟只会退化成英文日期，GTK 应用打印
	#     "Locale not supported by C library, using fallback 'C'"；
	#   * （换 DMS 之前这条更致命：waybar 会直接禁用 clock 模块。）
	# 只有 kde.sh / nextkde.sh 调过这个函数，niri 之前漏了（2026-11-22 实测发现）。
	common_zh_cn_locale

	# DMS（Dux Shell）自己带 user unit，官方入口就是 `systemctl --user enable dms.service`。
	# 以前靠 config.kdl 的 `spawn-sh-at-startup "... exec dms run"`，好处是简单，坏处是：
	#   * niri 重启会再拉一个实例，抢 org.freedesktop.Notifications；
	#   * 拿不到 dms.service 的 Restart=on-failure / Before=tray.target / notify 就绪语义。
	# niri-session 会拉起 graphical-session.target，所以这里只需要一个 wants 链接。
	install -d "$ROOT/etc/systemd/user/graphical-session.target.wants"
	ln -sfn /usr/lib/systemd/user/dms.service \
		"$ROOT/etc/systemd/user/graphical-session.target.wants/dms.service"

	# niri 用 panfrost 渲染（config.kdl 末尾 debug.render-drm-device=/dev/dri/renderD128），
	# 由 mediatek-drm card0 扫描输出。2026-12-18 实测旧方案 kms_swrast 会在这块
	# A53/A72 上让概览/大面积重绘 CPU 偏高；niri 26.04 支持指定 render node 后
	# 不再需要软光栅。两个 drop-in 都显式写 0，且仍不要写进 environment.d：
	# niri-session 会把它们 import 给整个 user manager。
	write_file /etc/systemd/user/niri.service.d/50-gemini.conf <<'EOF'
[Service]
# niri 自身用 panfrost；仅在需要排障时才临时改为 1 走 kms_swrast。
Environment=LIBGL_ALWAYS_SOFTWARE=0
EOF
	write_file /etc/systemd/user/dms.service.d/50-gemini.conf <<'EOF'
[Service]
# 保险：即使有人把 LIBGL_ALWAYS_SOFTWARE 写进了 environment.d，
# DMS（quickshell/Qt Quick 场景图）也必须用 panfrost，否则顶栏/锁屏会卡成幻灯片。
Environment=LIBGL_ALWAYS_SOFTWARE=0
# DMS 的终端选择走 Quickshell.env("TERMINAL")；为空时 launcher 里打开 TUI 应用会
# 立刻退出。environment.d 也给 user manager，这里再显式兜一层。
Environment=TERMINAL=foot
# 启动/常驻优化（2026-12-19 实测）：
#   * 生产镜像不需要 Quickshell 监视 48 MB 的运行时 QML 目录热重载；
#   * cava 未安装，跳过每次启动的 which cava；
#   * polkit-gnome 已在 niri config.kdl 的 spawn-at-startup 注册成认证代理，
#     DMS 内置 PolkitService 再注册只会报 "An authentication agent already exists"。
Environment=DMS_DISABLE_HOT_RELOAD=1
Environment=DMS_DISABLE_CAVA=1
Environment=DMS_DISABLE_POLKIT=1
EOF

	# 方向守护（2026-12-15 上机踩到）：DMS 的显示/缩放设置会把 niri 报出的**最终**
	# 变换（已经含 DT 面板 rotation 的 90°）当成用户设置写回 niri IPC，于是每在 DMS
	# 里改一次缩放就多转 90°（实测变成 `Transform: 180°`、逻辑 720x1440，画面竖起）。
	# gemini-niri-display 只盯 transform：不是 90° 就改回 `transform normal`，
	# scale/mode/position 一律不动，所以 DMS 里改缩放仍然生效。
	write_file /etc/systemd/user/gemini-niri-display.service <<'EOF'
[Unit]
Description=Gemini：守住 niri 的屏幕方向（DMS 显示设置会多转 90°）
Documentation=file:/usr/local/bin/gemini-niri-display
PartOf=graphical-session.target
After=niri.service

[Service]
Type=simple
ExecStart=/usr/local/bin/gemini-niri-display loop
Restart=always
RestartSec=5

[Install]
WantedBy=graphical-session.target
EOF
	ln -sfn ../gemini-niri-display.service \
		"$ROOT/etc/systemd/user/graphical-session.target.wants/gemini-niri-display.service"
}

desktop_post() {
	# DMS 2.1.2 需要 TERMINAL 才能从 launcher/右键菜单打开 htop/nvim 等 TUI 应用。
	grep -qx 'TERMINAL=foot' "$ROOT/home/gemini/.config/environment.d/90-niri.conf" || \
		die "niri: environment.d/90-niri.conf 缺 TERMINAL=foot"
	grep -qx 'Environment=TERMINAL=foot' \
		"$ROOT/etc/systemd/user/dms.service.d/50-gemini.conf" || \
		die "niri: dms.service drop-in 缺 TERMINAL=foot"

	# 构建期校验 niri 配置：KDL 语法错会让 niri 启动时静默回退整份默认配置，
	# 丢掉 DSI-1 旋转/1.5 缩放、快捷键和全部硬件适配（Titan2 的 ed35434 就是这样）。
	# niri v26.04 自带 `niri validate -c <file>`，不需要 Wayland 会话。
	local cfg="$ROOT/home/gemini/.config/niri/config.kdl"
	[ -f "$cfg" ] || die "niri: 缺配置文件 $cfg"
	local cfgdir="$ROOT/tmp/niri-validate.$$"
	rm -rf "$cfgdir"
	mkdir -p "$cfgdir"
	cp -a "$ROOT/home/gemini/.config/niri/." "$cfgdir/"
	chmod -R a+rX "$cfgdir"
	if ! env -u WAYLAND_DISPLAY -u WAYLAND_SOCKET -u DISPLAY \
	       -u XDG_RUNTIME_DIR -u NIRI_SOCKET \
	       chroot "$ROOT" /usr/bin/env -u WAYLAND_DISPLAY -u WAYLAND_SOCKET \
	       -u DISPLAY -u XDG_RUNTIME_DIR -u NIRI_SOCKET \
	       /usr/bin/niri validate -c "/tmp/niri-validate.$$/config.kdl"; then
		rm -rf "$cfgdir"
		die "niri validate 失败：$cfg（语法/字段错误会让 niri 整份回退默认配置）"
	fi
	rm -rf "$cfgdir"

	# 语义断言：validate 只保证能解析，下面这些是这台机器的硬性适配。
	grep -Eq '^[[:space:]]*render-drm-device[[:space:]]+"/dev/dri/renderD128"' "$cfg" || \
		die "niri: config.kdl 缺 debug.render-drm-device /dev/dri/renderD128（不能回退 kms_swrast）"
	awk '
		/^[[:space:]]*output[[:space:]]+"DSI-1"[[:space:]]*\{/ { inblk = 1 }
		inblk && /^[[:space:]]*mode[[:space:]]+"1080x2160"/ { m = 1 }
		inblk && /^[[:space:]]*transform[[:space:]]+"normal"/ { t = 1 }
		inblk && /^[[:space:]]*scale[[:space:]]+1\.5([[:space:]]|$)/ { s = 1 }
		inblk && /^[[:space:]]*\}/ { inblk = 0 }
		END { exit !(m && t && s) }
	' "$cfg" || die "niri: output DSI-1 缺 mode 1080x2160 / transform normal / scale 1.5"
	if grep -Eq '^[[:space:]]*include[[:space:]]+"dms/input\.kdl"' "$cfg"; then
		die "niri: 不能 include dms/input.kdl（会打开 dwt，废掉 Touchpad Emulator）"
	fi
	if grep -Eq '^[[:space:]]*dwt([[:space:]]|$)' "$cfg"; then
		die "niri: touchpad 不能写 dwt（Touchpad Emulator 是虚拟鼠标）"
	fi
	grep -Eq '"desktopContextMenu"[[:space:]]*:[[:space:]]*"off"' \
		"$ROOT/home/gemini/.config/dms/settings.json" || \
		die "niri: dms/settings.json 缺 desktopContextMenu=off"
	say "niri 配置校验通过（niri validate + 语义断言）"
}

desktop_profile() {
	cat <<'PROF'

# Start niri on the panel console (no display manager).  The rotation is part
# of ~/.config/niri/config.kdl (output DSI-1, transform normal -- the panel
# orientation in the device tree already accounts for the 90 deg).
# environment.d/*.conf is normally consumed by the systemd *user manager*,
# but this session is started straight from the login shell, so those files
# would never reach the compositor (LIBGL_ALWAYS_SOFTWARE, QT_QPA_PLATFORM, ...).
# Emulate what systemd does and export them here.
if [ -d "$HOME/.config/environment.d" ]; then
    set -a
    for f in "$HOME"/.config/environment.d/*.conf; do
        [ -r "$f" ] && . "$f"
    done
    set +a
fi
if [ -z "${WAYLAND_DISPLAY}" ] && [ -z "${DISPLAY}" ] && [ "$(tty)" = "/dev/tty1" ]; then
    # 用 niri-session 而不是裸 niri：它负责 import-environment、启动
    # graphical-session.target 并把 niri.service 拉起来 —— dms.service 就挂在
    # graphical-session.target.wants 上。
    #
    # 但 niri-session 发现自己在登录 shell 里时会
    #   exec bash -c "exec -l $SHELL -c 'niri-session -l'"
    # 重新进入登录 shell，那一步会再读本文件 → 无限递归（2026-12-15 实测：
    # tty1 上 niri-session 烧 32% CPU 空转、niri.service 永远 inactive）。
    # 重入时 *_EXECUTION_STRING 里带着 niri-session，据此跳过。
    case "${ZSH_EXECUTION_STRING}${BASH_EXECUTION_STRING}" in
        *niri-session*) ;;
        *) exec niri-session ;;
    esac
fi
PROF
}
