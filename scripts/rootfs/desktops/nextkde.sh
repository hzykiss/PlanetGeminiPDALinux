#!/bin/bash
# scripts/rootfs/desktops/nextkde.sh -- NextKDE 镜像（gemini-rootfs-nextkde.img）
#
# NextKDE = KOS Desktop Shell（Quickshell 写的桌面外壳）+ KWin 当合成器 +
# plasma-workspace 的工作区服务；plasmashell 被 KOS 取代。
#
# 和 kde.sh 的关键区别（都在这一个文件里，不会影响 stock KDE）：
#   * 多装 quickshell / spectacle / wl-clipboard / cliphist；
#   * 掩码一批 Plasma 会话辅助单元省 ~240 MB（kactivitymanagerd 等，KOS 不用 Activities）；
#   * plasmashell 用 ConditionPathExists 跳过（省 188 MB，壁纸由 KOS 自己画）；
#   * 首次开机要让 gemini-nextkde-install.service 干活（/etc/gemini/nextkde.enabled）。
#
# kos-platform / kos-data-service 在主机上交叉编译（scripts/61-nextkde-bake.sh），
# 镜像里只带运行环境，不带 gcc/go/cmake（省 ~1.5 GB）。
. /scripts/rootfs/desktops/common.sh

# 输入法（中文）：与 stock KDE 同一套机制 —— fcitx5 必须由 **KWin 启动**（Wayland 下
# KWin 通过 WAYLAND_SOCKET 把 input-method 连接交给子进程），所以：
#   ~/.config/kwinrc  [Wayland] InputMethod[$e]=/usr/share/applications/org.fcitx.Fcitx5.desktop
#   ~/.config/autostart/org.fcitx.Fcitx5.desktop  Hidden=true（屏蔽 /etc/xdg/autostart 那条）
# 裸名字 "fcitx" KWin 解析不出 Exec；谁抢先 autostart 谁占住 org.fcitx.Fcitx5，
# KWin 拉起的那个实例会以 "Is there another fcitx already running?" 退出，
# 活下来的实例只有 "Using Wayland native input method protocol: 0"。

desktop_packages() {
	cat <<'EOF'
kwin
plasma-workspace
plasma-desktop
konsole
dolphin
quickshell
xdg-desktop-portal-kde
polkit-kde-agent
spectacle
wl-clipboard
cliphist
fcitx5
fcitx5-qt
fcitx5-gtk
fcitx5-chinese-addons
fcitx5-configtool
EOF
}

desktop_profile() { common_plasma_profile; }

desktop_system_units() {
	common_zh_cn_locale

	# 首次开机让 gemini-nextkde-install.service 跑（scripts/61 已经把 KOS 编好塞进
	# 镜像，这个单元负责设备侧的最后一步：GTK 按钮同步等原生步骤）。
	install -d "$ROOT/etc/gemini"
	: > "$ROOT/etc/gemini/nextkde.enabled"
	ln_wants_local multi-user.target gemini-nextkde-install.service

	# 壁纸由 KOS shell 画（scripts/61 写 wallpaper.ini），plasmashell 在 NextKDE 里
	# 既画不出桌面（ShellPackage 指向 LookAndFeel 包，连 appletsrc 都不建）又白占
	# 188 MB，直接跳过。用 ConditionPathExists 而不是 mask：KDE 镜像没有
	# /etc/gemini/nextkde.enabled，完全不受影响。
	write_file /usr/lib/systemd/user/plasma-plasmashell.service.d/gemini-nextkde.conf 644 <<'CONF'
[Unit]
ConditionPathExists=!/etc/gemini/nextkde.enabled
CONF

	# Plasma 的会话辅助单元由 plasma-core.target 拉起，在 KOS 桌面上全都没用：
	# kaccess 是辅助键盘、kactivitymanagerd 记 KDE Activities（KOS 自己计数）、
	# xembedsniproxy/gmenudbusmenuproxy 只服务 X11 托盘和 GTK 全局菜单、
	# baloo 在慢速 eMMC 上索引文件。实测省 ~240 MB RSS，无新增告警。
	#
	# ⚠️ 只能在 NextKDE 里掩：stock KDE 掩掉 kactivitymanagerd 会让 plasmashell
	# 放弃整壳加载（黑屏只剩光标，2026-11-06 事故）。
	# Xwayland 与 plasma-polkit-agent 故意保留（X11 程序和 GUI 提权还要用）。
	for _u in plasma-kaccess plasma-kactivitymanagerd plasma-xembedsniproxy \
		plasma-gmenudbusmenuproxy kde-baloo at-spi-dbus-bus xdg-document-portal; do
		mask_user_unit "$_u.service"
	done
}
