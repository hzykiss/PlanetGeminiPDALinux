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
}
