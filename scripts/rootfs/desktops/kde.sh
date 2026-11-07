#!/bin/bash
# scripts/rootfs/desktops/kde.sh -- stock KDE Plasma 镜像（gemini-rootfs-kde.img）
#
# 这是发给日常使用的那套：plasmashell 画桌面/面板，KWin 当合成器。
# 改 KDE 特有的东西只改这个文件，不动 build.sh / 其他桌面。
. /scripts/rootfs/desktops/common.sh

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

	# RDP 服务端（krdp 随 plasma 一起装好）默认就启用：镜像刷完直接能连，
	# 不用再手工 enable 一次。桌面没内屏/远程排障时这是唯一入口。
	# 关掉：sudo gemini-rdp off（或在 TUI 里别开）。
	# 单元是用户级的（WantedBy=plasma-workspace.target），所以手工建 enable 链接；
	# chroot 里没有 user manager，跑不了 systemctl --user enable。
	uunit=$ROOT/home/gemini/.config/systemd/user/plasma-workspace.target.wants
	mkdir -p "$uunit"
	ln -sfn /usr/lib/systemd/user/app-org.kde.krdpserver.service \
		"$uunit/app-org.kde.krdpserver.service"

	# krdpserver 自己不会生成 TLS 证书，缺了就**直接退出**：
	#   A valid TLS certificate ("") and key ("") is required for the server to run!
	# 所以：配置里写死证书路径（SystemUserEnabled=true 走 PAM，用系统账号密码），
	# 再给用户单元挂一个 ExecStartPre 生成证书（幂等，已存在就不动手）。
	ucfg=$ROOT/home/gemini/.config
	cat > "$ucfg/krdpserverrc" <<'KRDPRC'
[General]
Autostart=true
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

	if [ -f "$ROOT/etc/passwd" ]; then
		gid=$(awk -F: '$1=="gemini"{print $4}' "$ROOT/etc/passwd")
		uid=$(awk -F: '$1=="gemini"{print $3}' "$ROOT/etc/passwd")
		chown -R "${uid:-1001}:${gid:-1001}" "$ROOT/home/gemini/.config/systemd" \
			"$ROOT/home/gemini/.config/krdpserverrc" 2>/dev/null || true
	fi
}
