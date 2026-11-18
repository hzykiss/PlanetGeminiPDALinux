#!/bin/bash
# scripts/rootfs/desktops/kde.sh -- stock KDE Plasma 镜像（gemini-rootfs-kde.img）
#
# 这是发给日常使用的那套：plasmashell 画桌面/面板，KWin 当合成器。
# 改 KDE 特有的东西只改这个文件，不动 build.sh / 其他桌面。
. /scripts/rootfs/desktops/common.sh

# 输入法（中文）：fcitx5 由 **KWin 启动**，不是 XDG autostart 启动的 ——
#   ~/.config/kwinrc  [Wayland] InputMethod[$e]=/usr/share/applications/org.fcitx.Fcitx5.desktop
#   ~/.config/autostart/org.fcitx.Fcitx5.desktop  Hidden=true（屏蔽 /etc/xdg/autostart 那条）
# 两者缺一就会坏：裸名字 "fcitx" KWin 解析不出 Exec；谁抢先 autostart 谁占住
# org.fcitx.Fcitx5，KWin 拉起的那个实例会以 "Is there another fcitx already running?" 退出，
# 活下来的实例只有 "Using Wayland native input method protocol: 0"（按键打不进候选窗口）。
desktop_packages() {
	cat <<'EOF'
plasma-meta
konsole
dolphin
xdg-desktop-portal-kde
polkit-kde-agent
firefox
fcitx5
fcitx5-qt
fcitx5-gtk
fcitx5-chinese-addons
fcitx5-configtool
EOF
}

# 这块板子（Gemini PDA / MT6797 / Mali-T880 / 无源码编译需求）用不到的包。
# 都是 plasma-meta 这类元包或可选组件拉进来的依赖，所以用 -Rdd 删；删掉之后
# 设备上 `pacman -Syu` 也不会再装回来（没有任何包依赖它们了）。
# 体积按 %SIZE%（安装后大小），2026-11-18 实测合计约 370 MB：
#   drkonqi 崩溃对话框 + 它要的 gdb/guile/python 回溯工具     ~117 MB
#     （我们已经 mask 了 drkonqi-coredump-pickup，看崩溃用 coredumpctl 就够）
#   discover 软件中心 + AppStream 数据 + flatpak              ~63 MB
#     （没有图形包管理器需求；flatpak 在这台上只会白跑 generator）
#   Oxygen 主题/光标/图标/音效                                 ~161 MB
#     （默认外观是 Breeze，oxy* 只是"另一个可选主题"）
#   plasma-vault（KDE 加密盘）+ gocryptfs                      ~11 MB
#   plasma-meta 本身（元包，删掉可避免以后被依赖关系带回来）
# 注意：appstream / appstream-qt **不能**删（plasma-workspace 依赖），
#       kinfocenter 的 vulkan-tools、modemmanager 也别删（会连带 plasma-nm 的依赖）。
desktop_trim_packages() {
	# ⚠️ pac_trim 的参数是 `\` 续行，**不要在参数列表里夹注释**：注释行会把
	# 续行截断，下一行的包名就变成一条独立命令（实测报
	# "qt6-webengine: command not found"，然后整段装包阶段失败）。
	#
	# qt6-webengine（Chromium，273 MB）：整台机器上唯一链接它的是 fcitx5 的
	# libpinyindictmanager.so（词库管理 GUI，ldd 实测），输入法引擎 libpinyin.so
	# 不依赖它 —— 删掉只是没了那个配置对话框（真机 typing 测试已验证 你好）。
	pac_trim "KDE：去掉崩溃回溯/软件中心/Oxygen 主题/加密盘" \
		drkonqi gdb gdb-common guile gc source-highlight \
		python-pygdbmi python-sentry_sdk python-urllib3 python-psutil python-certifi \
		discover archlinux-appstream-data qt6-webview flatpak flatpak-kcm \
		qt6-webengine \
		oxygen oxygen-icons oxygen-cursors oxygen-sounds \
		plasma-vault gocryptfs \
		plasma-meta
	# qt6-webengine 被 fcitx5-chinese-addons / signon-ui 依赖（未带版本约束），
	# 装个 provides 占位包：`pacman -Dk` 干净，升级它们时也不会把 273 MB 拉回来。
	pac_install_stub qt6-webengine-stub
}

desktop_profile() { common_plasma_profile; }

desktop_system_units() {
	# ⚠️ 绝对不要在这个镜像里掩码 Plasma 的会话辅助单元。掩掉
	# plasma-kactivitymanagerd 会让 plasmashell 直接放弃整壳加载：
	#   "Aborting shell load: The activity manager daemon (kactivitymanagerd) is not running."
	# 表现是黑屏 + 只有一个鼠标光标（窗口仍然能画，因为 KWin 没坏）。
	# 那个优化只属于 NextKDE，见 desktops/nextkde.sh。
	common_zh_cn_locale

	# RDP 服务端（krdp）默认**关**：本机没有防火墙、账号初始密码是 gemini，
	# 3389 一开就是整个局域网可连（还能远程操作这台机器）。需要时一条命令：
	#   sudo gemini-rdp on     （开 + 开机自启）
	#   sudo gemini-rdp off    （关 + 取消自启）
	# 所以这里**不**建 plasma-workspace.target.wants 的 enable 链接；
	# 证书生成 drop-in 仍然留着，用户 open 时立刻就能起。

	# krdpserver 自己不会生成 TLS 证书，缺了就**直接退出**：
	#   A valid TLS certificate ("") and key ("") is required for the server to run!
	# 所以：配置里写死证书路径（SystemUserEnabled=true 走 PAM，用系统账号密码），
	# 再给用户单元挂一个 ExecStartPre 生成证书（幂等，已存在就不动手）。
	ucfg=$ROOT/home/gemini/.config
	cat > "$ucfg/krdpserverrc" <<'KRDPRC'
[General]
Autostart=false
SystemUserEnabled=true
Certificate=/home/gemini/.local/share/krdpserver/krdp.crt
CertificateKey=/home/gemini/.local/share/krdpserver/krdp.key
KRDPRC
	udrop=$ROOT/home/gemini/.config/systemd/user/app-org.kde.krdpserver.service.d
	mkdir -p "$udrop"
	cat > "$udrop/10-gemini-cert.conf" <<'KRDPDROP'
[Service]
ExecStartPre=-/usr/local/bin/gemini-rdp-certgen
KRDPDROP
	# 无障碍辅助进程 kaccess 实测常驻 ~60 MB，而且它不是 XDG autostart 拉起的
	# （父进程是 systemd --user，`plasma-kaccess.service` static，被 plasma-core.target
	# Wants 进来）——所以 ~/.config/autostart/kaccess.desktop 写 Hidden=true 没用，
	# 必须 mask 这个用户单元。默认关掉，需要时删掉这个链接即可。
	mkdir -p "$ucfg/systemd/user"
	ln -sfn /dev/null "$ucfg/systemd/user/plasma-kaccess.service"
	# 钱包关掉后，"用 PAM 凭据解锁钱包" 这个单元也没意义了（自动登录本来就没密码），
	# 开机它会白跑一次并留下 "Started Unlock kwallet from pam credentials" 一行。
	ln -sfn /dev/null "$ucfg/systemd/user/plasma-kwallet-pam.service"
	# 2026-11-09 内存整理（3.6 GB 机器上 Plasma 常驻 ~1.4 GB，目标压到 ~1.1-1.2 GB）：
	# 这几个用户单元默认没用，实测合计约 55 MB（PSS）：
	#   plasma-xembedsniproxy    只给老式 X11 托盘图标（XEmbed）用，纯 Wayland 会话不需要
	#   plasma-gmenudbusmenuproxy 把 GTK 应用的菜单代理给 Plasma 全局菜单，我们没用全局菜单
	#   at-spi-dbus-bus / at-spi Registry  无障碍总线，没开读屏软件时白占
	#   drkonqi-coredump-pickup 崩溃收集器（会再拉一个 22 MB 的 launcher），用 coredumpctl 就够
	# 想恢复：删掉对应链接后 daemon-reload 即可。
	for u in plasma-xembedsniproxy plasma-gmenudbusmenuproxy at-spi-dbus-bus \
	         drkonqi-coredump-pickup; do
		ln -sfn /dev/null "$ucfg/systemd/user/$u.service"
	done

	# KWallet / ksecretd：自动登录拿不到密码，钱包本来就解不开（KDE 会一直弹解锁框），
	# 而 ksecretd 实测常驻 ~70 MB RSS（free -m 视角约省 25 MB）。所以直接禁用钱包：
	#   1) kwalletrc 里 Enabled=false —— 任何组件想用钱包都会被拒，守护进程不常驻；
	#   2) 把 xdg-desktop-portal 的 Secret 后端指掉，并且把 portals/ 里的
	#      kwallet.portal 改名禁用 —— 只改 kde-portals.conf 不够：门户会在
	#      "没人认领 Secret" 时回落到任何声明了该接口的 .portal 文件，
	#      kwallet 后端于是照样被拉起、然后以 status=255 退出
	#      （每次开机 ~1.3 s CPU + 21 MB 峰值 + 一串 journal 噪音）。
	# 想恢复：删掉 kwalletrc 里的 Enabled=false，把 kde-portals.conf 的 Secret 行和
	#         kwallet.portal.disabled 改回来。
	install -m 644 "$ROOT/usr/share/xdg-desktop-portal/kde-portals.conf" \
		"$ROOT/usr/share/xdg-desktop-portal/kde-portals.conf.dist" 2>/dev/null || true
	# 具体的那两处改动不在这里打：统一由 /usr/local/bin/gemini-image-patches 负责
	# （build.sh 阶段 5 会对 $ROOT 跑一次；设备上 pacman 升级后由
	#  /usr/share/libalpm/hooks/90-gemini-image-patches.hook 再跑一次）。
	# 这样"镜像里的结果"和"升级后自动修复的结果"永远是同一份实现。

	if [ -f "$ROOT/etc/passwd" ]; then
		gid=$(awk -F: '$1=="gemini"{print $4}' "$ROOT/etc/passwd")
		uid=$(awk -F: '$1=="gemini"{print $3}' "$ROOT/etc/passwd")
		chown -R "${uid:-1001}:${gid:-1001}" "$ROOT/home/gemini/.config/systemd" \
			"$ROOT/home/gemini/.config/krdpserverrc" 2>/dev/null || true
	fi
}
