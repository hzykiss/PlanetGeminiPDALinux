#!/bin/bash
# Assert that an ext4 rootfs image can actually be logged into: ownership and the
# setuid bits are what a host-side repack silently destroys.
#
# 2026-11-06: `make rootfs-repack` built an image from a tree that
# `60-rootfs-inner.sh` had chowned to the build user, so /usr/share/empty.sshd was
# uid 1000 and sudo had lost 4755.  The board booted to a black screen with a
# cursor (plasmashell aborted) and sshd refused to start, i.e. it could only be
# recovered by hand.  This check runs at the end of every repack so that can not
# happen again.
#
# Usage: tools/check-image-ownership.sh <image>
# Exit: 0 ok, 1 problems found, 2 usage/tooling problem.
set -uo pipefail

IMG=${1:-}
if [ -z "$IMG" ] || [ ! -f "$IMG" ]; then
	echo "用法: $0 <rootfs.img>" >&2
	exit 2
fi
if ! command -v debugfs >/dev/null 2>&1; then
	echo "[image-check] 需要 e2fsprogs 的 debugfs" >&2
	exit 2
fi

fail=0
stat_of() {  # stat_of <path> -> "uid gid mode"
	debugfs -R "stat $1" "$IMG" 2>/dev/null | awk '
		/^Inode:/ { for (i = 1; i <= NF; i++) if ($i == "Mode:") mode = $(i + 1) }
		/^User:/  { uid = $2; gid = $4 }
		END { if (mode != "") print uid, gid, mode }'
}

check() {  # check <path> <uid> <gid> <mode>
	local p=$1 euid=$2 egid=$3 emode=$4 out uid gid mode
	out=$(stat_of "$p")
	if [ -z "$out" ]; then
		echo "[image-check] 缺文件 $p" >&2
		fail=1
		return
	fi
	read -r uid gid mode <<<"$out"
	# debugfs 打印八进制模式（如 04755），统一去掉前导 0 再比
	mode=${mode#0}
	if [ "$uid" != "$euid" ] || [ "$gid" != "$egid" ] || [ "$mode" != "$emode" ]; then
		echo "[image-check] $p 应为 $euid:$egid $emode，实际 $uid:$gid $mode" >&2
		fail=1
	fi
}

check /usr/share/empty.sshd 0 0 755
check /usr/bin/sshd 0 0 755
check /usr/bin/sudo 0 0 4755
check /usr/bin/su 0 0 4755
check /usr/bin/passwd 0 0 4755
check /usr/bin/mount 0 0 4755
# 2026-11-09：unix_chkpwd 是 pam_unix 以非 root 身份校验密码时用的 setuid 助手，
# 掉成 0755 后锁屏/切换用户输正确密码也永远失败。mount.cifs / utempter 同理
# （前者 6755 = setuid+setgid，正是老正则会漏掉的那一类）。
check /usr/bin/unix_chkpwd 0 0 6755
check /usr/bin/mount.cifs 0 0 6755
check /usr/lib/utempter/utempter 0 0 2711
check /etc/shadow 0 0 600
check /etc/passwd 0 0 644

if [ "$fail" -ne 0 ]; then
	echo "[image-check] $IMG 不能用：属主/setuid 不对，刷上去会 sshd 起不来（黑屏只剩鼠标）" >&2
	echo "[image-check] 修复：sudo tools/fix-rootfs-ownership.sh <rootfs-dir> 后重新打包" >&2
	exit 1
fi
echo "[image-check] $IMG 属主与 setuid 位正常"
exit 0
