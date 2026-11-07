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
	if [ -f "$ROOT/usr/share/xdg-desktop-portal/kde-portals.conf" ]; then
		sed -i 's|^org.freedesktop.impl.portal.Secret=.*|# &  # Gemini: KWallet 关闭（见 ~/.config/kwalletrc）|' \
			"$ROOT/usr/share/xdg-desktop-portal/kde-portals.conf"
	fi
	if [ -f "$ROOT/usr/share/xdg-desktop-portal/portals/kwallet.portal" ]; then
		mv "$ROOT/usr/share/xdg-desktop-portal/portals/kwallet.portal" \
			"$ROOT/usr/share/xdg-desktop-portal/portals/kwallet.portal.disabled"
	fi

	if [ -f "$ROOT/etc/passwd" ]; then
		gid=$(awk -F: '$1=="gemini"{print $4}' "$ROOT/etc/passwd")
		uid=$(awk -F: '$1=="gemini"{print $3}' "$ROOT/etc/passwd")
		chown -R "${uid:-1001}:${gid:-1001}" "$ROOT/home/gemini/.config/systemd" \
			"$ROOT/home/gemini/.config/krdpserverrc" 2>/dev/null || true
	fi
}
