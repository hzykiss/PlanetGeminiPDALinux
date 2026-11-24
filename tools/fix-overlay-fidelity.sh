#!/bin/bash
# Restore the symlink / permission fidelity that a Windows worktree loses.
#
# Why this exists (2026-11-22 incident): this repo is edited on Windows
# (D:\WorkBuddy\PlanetGeminiPDALinux), where git runs with core.symlinks=false
# because creating symlinks there needs Developer Mode.  Two things are silently
# destroyed on the way to the build machine:
#
#   1. The 50 symlinks in rootfs/overlay-linux-gemini are checked out as plain
#      text files whose *content* is the link target (26 bytes for
#      "../gemini-touchpad.service").  `cp -a /overlay/.` in the container copies
#      them faithfully, so the image ships regular files where systemd expects
#      symlinks.  systemd then reports every unit as "disabled" and none of the
#      gemini-* services start:
#         * gemini-touchpad.service  -> no uinput mouse emulation on the touch
#           screen (absolute touch still works, so it just looks like "the
#           touchpad is gone")
#         * gemini-usb-mac.service   -> USB gadget stays CDC-ACM instead of
#           RNDIS, so there is no usb0 / 10.15.20.83 and no netconsole
#         * gemini-config-apply     -> switches in state.conf never applied
#   2. drvfs has no metadata, so every file in the worktree reports 0777.  rsync
#      keeps it and the image gets world-writable system files:
#         * /etc/sudoers.d/10-wheel at 0777 -> sudo IGNORES it, which surfaces as
#           "gemini is not in the sudoers file" for an account that is in wheel
#         * /etc/localtime as a text file -> the system runs in UTC
#
# The fix is done here, on the Linux side, right before the overlay is handed to
# the container: fake symlinks are replaced by real ones and modes are derived
# from the file type (shebang / ELF = 0755, sudoers = 0440, secrets = 0600,
# everything else 0644).  Idempotent, so it can run on every build.
#
# Usage: tools/fix-overlay-fidelity.sh <dir> [<dir> ...] [--dry-run] [--quiet]
# Exit: 0 ok, 2 usage.
set -uo pipefail

DRY=0
QUIET=0
DIRS=()
for a in "$@"; do
	case "$a" in
	--dry-run) DRY=1 ;;
	--quiet) QUIET=1 ;;
	-h | --help)
		sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'
		exit 0
		;;
	-*)
		echo "未知参数: $a" >&2
		exit 2
		;;
	*) DIRS+=("$a") ;;
	esac
done

if [ ${#DIRS[@]} -eq 0 ]; then
	echo "用法: $0 <dir> [<dir> ...] [--dry-run] [--quiet]" >&2
	exit 2
fi

say() { [ "$QUIET" = 1 ] || echo "[fidelity] $*"; }
run() { if [ "$DRY" = 1 ]; then say "would: $*"; else "$@"; fi; }

# A link target is only trusted when it is one of the shapes this tree actually
# uses.  Absolute targets can not be resolved on the build host (they live in the
# image), so they are matched against the prefixes the repo really links to.
link_target_ok() { # <parent-dir> <target>
	local parent=$1 t=$2
	case "$t" in
	../* | ./*) [ -e "$parent/$t" ] && return 0 ;;
	/dev/null) return 0 ;;
	/usr/lib/systemd/system/*) return 0 ;;
	/usr/lib/systemd/user/*) return 0 ;;
	/usr/share/zoneinfo/*) return 0 ;;
	/etc/systemd/system/*) return 0 ;;
	/home/*/.config/systemd/user/*) return 0 ;;
	esac
	return 1
}

links_fixed=0
modes_fixed=0
crlf_fixed=0

for dir in "${DIRS[@]}"; do
	if [ ! -d "$dir" ]; then
		echo "[fidelity] 跳过不存在的目录: $dir" >&2
		continue
	fi
	dir=$(cd "$dir" && pwd)
	say "处理 $dir"

	# 1. fake symlink -> real symlink
	while IFS= read -r -d '' f; do
		sz=$(stat -c %s "$f" 2>/dev/null) || continue
		[ "$sz" -gt 0 ] && [ "$sz" -le 200 ] || continue
		content=$(cat "$f" 2>/dev/null) || continue
		# 必须正好等于文件长度：真正的链接目标没有结尾换行
		[ "$sz" -eq "${#content}" ] || continue
		case "$content" in *[[:space:]]*) continue ;; esac
		printf '%s' "$content" | grep -qE '^(\.\./|/)[A-Za-z0-9._@+/~-]+$' || continue
		parent=$(dirname "$f")
		link_target_ok "$parent" "$content" || continue
		say "链接 ${f#"$dir"/} -> $content"
		run rm -f "$f"
		run ln -s "$content" "$f"
		links_fixed=$((links_fixed + 1))
	done < <(find "$dir" -xdev -type f -size -201c -print0)

	# 2. mode: derive from what the file is, never from the drvfs 0777
	while IFS= read -r -d '' d; do
		case "${d#"$dir"/}" in
		*/.ssh) want=700 ;;
		*) want=755 ;;
		esac
		cur=$(stat -c %a "$d")
		[ "$cur" = "$want" ] && continue
		run chmod "$want" "$d"
		modes_fixed=$((modes_fixed + 1))
	done < <(find "$dir" -xdev -type d -print0)

	while IFS= read -r -d '' f; do
		rel=${f#"$dir"/}
		case "$rel" in
		etc/sudoers | etc/sudoers.d/*) want=440 ;;
		etc/shadow | etc/shadow- | etc/gshadow | etc/gshadow-) want=600 ;;
		etc/ssh/ssh_host_*_key | etc/ssh/authorized_keys*) want=600 ;;
		home/*/.ssh/id_* | home/*/.ssh/authorized_keys) want=600 ;;
		*)
			if [ "$(head -c 2 "$f" 2>/dev/null)" = '#!' ]; then
				want=755
			elif [ "$(head -c 4 "$f" 2>/dev/null | od -An -tx1 | tr -d ' \n')" = "7f454c46" ]; then
				want=755
			else
				want=644
			fi
			;;
		esac
		cur=$(stat -c %a "$f")
		[ "$cur" = "$want" ] && continue
		run chmod "$want" "$f"
		modes_fixed=$((modes_fixed + 1))
	done < <(find "$dir" -xdev -type f -print0)
	# 3. CRLF -> LF
	#
	# 在 Windows 上改配置（编辑器、Python 的 write_text、PowerShell 重定向）默认
	# 写 CRLF。swaylock / fuzzel / mako 这类自己解析的行式配置会把 \r 一起读进值里：
	#   color=0b1022\r  -> 解析失败 -> 锁屏退回纯白（2026-11-22 实测，屏幕白得刺眼）。
	# 带 NUL 的文件按二进制处理，不动（firmware 里的 \r 是数据）。
	while IFS= read -r -d '' f; do
		grep -qU $'\r' "$f" 2>/dev/null || continue
		if head -c 4096 "$f" 2>/dev/null | LC_ALL=C grep -qU $'\x00' 2>/dev/null; then
			continue
		fi
		say "换行 CRLF->LF ${f#"$dir"/}"
		if [ "$DRY" = 1 ]; then
			say "would: sed -i 's/\\r\$//' $f"
		else
			sed -i 's/\r$//' "$f"
		fi
		crlf_fixed=$((crlf_fixed + 1))
	done < <(find "$dir" -xdev -type f -size -2M -print0)

done

if [ "$DRY" = 1 ]; then
	say "dry-run：将修复 $links_fixed 个符号链接、$modes_fixed 个权限、$crlf_fixed 个 CRLF（未改动）"
else
	say "完成：修复 $links_fixed 个符号链接、$modes_fixed 个权限、$crlf_fixed 个 CRLF"
fi
exit 0
