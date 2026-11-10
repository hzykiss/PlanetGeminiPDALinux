#!/bin/bash
# Restore the ownership/mode fidelity of a built rootfs tree before it is packed
# into an ext4 image.
#
# Why this exists (2026-11-06 incident): `scripts/60-rootfs-inner.sh` ends with
#   chown -R "${HOST_UID}:${HOST_GID}" "$ROOT"
# so the unprivileged host user can inspect and delete the tree.  `chown` also
# clears the setuid/setgid bits, so after a build the tree is owned by e.g.
# hzy:hzy and every setuid binary is plain 0755.  Building an image straight
# from that tree (which is what `make rootfs-repack` used to do) ships a system
# where:
#   * sshd refuses to start  -- "/usr/share/empty.sshd must be owned by root"
#   * sudo/su/passwd/mount/pkexec cannot raise privilege
#   * plasmashell aborts, so the panel shows a cursor on a black background
# and, because sshd is the only way in, the board then needs a human to
# power-cycle it.  Flavour images built inside the container were always fine;
# only the host-side repack path was affected.
#
# Usage: sudo tools/fix-rootfs-ownership.sh <rootfs-dir> [--quiet]
# Exit codes: 0 fixed/verified, 1 the tree is still wrong, 2 usage.
set -uo pipefail

ROOT=${1:-}
QUIET=0
[ "${2:-}" = "--quiet" ] && QUIET=1

if [ -z "$ROOT" ] || [ ! -d "$ROOT" ]; then
	echo "用法: $0 <rootfs-dir> [--quiet]" >&2
	exit 2
fi
if [ "$(id -u)" -ne 0 ]; then
	echo "必须以 root 运行（chown 需要 CAP_CHOWN）" >&2
	exit 2
fi
ROOT=$(cd "$ROOT" && pwd)

say() { [ "$QUIET" = 1 ] || echo "[ownership] $*"; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
SETID_LIST=$TMP/setid
OWNER_LIST=$TMP/owners

# find arguments shared by every pass: skip the home trees, which belong to the
# interactive user rather than to root.
not_home() {
	find "$ROOT" -xdev -mindepth 1 \
		\( -path "$ROOT/home" -o -path "$ROOT/home/*" \) -prune -o "$@"
}

# 1. Remember the special bits and the legitimate non-root owners before the
#    chown below wipes both.
#
#    Careful with "legitimate": after a build the WHOLE tree is owned by the host
#    user, so blindly snapshotting "every non-root owner" and restoring it later
#    would put the tree straight back into the broken state.  Only uids that the
#    image itself declares in /etc/passwd (pacman's `alpm`, the interactive
#    user's numeric uid when it is baked in) and that are not the host uid are
#    worth preserving; /home/* is pruned out anyway and handled per-user below.
tree_uid=$(stat -c %u "$ROOT")
keep_uids=$(awk -F: -v host="$tree_uid" '$3 != 0 && $3 != host { print $3 }' "$ROOT/etc/passwd" 2>/dev/null | tr '\n' ' ')
not_home -type f \( -perm -4000 -o -perm -2000 \) -printf '%m %p\n' > "$SETID_LIST" 2>/dev/null || true
: > "$OWNER_LIST"
if [ -n "$keep_uids" ]; then
	# shellcheck disable=SC2086
	not_home -printf '%U:%G %p\n' 2>/dev/null |
	awk -v keep="$keep_uids" 'BEGIN { n = split(keep, k, " "); for (i = 1; i <= n; i++) ok[k[i]] = 1 }
		{ split($1, ug, ":"); if (ug[1] in ok) print }' > "$OWNER_LIST"
fi

# 2. Make the tree root-owned, leaving the home directories alone.
say "属主统一为 root:root（/home/* 除外）"
find "$ROOT" -xdev -mindepth 1 \
	\( -path "$ROOT/home" -o -path "$ROOT/home/*" \) -prune -o \
	-exec chown -h 0:0 {} + 2>/dev/null || true

# 3. Give the home directories back to their users, using the uids recorded in
#    the image's own passwd (never the host's).
for home in "$ROOT"/home/*; do
	[ -d "$home" ] || continue
	name=$(basename "$home")
	uid=$(awk -F: -v n="$name" '$1 == n { print $3; exit }' "$ROOT/etc/passwd" 2>/dev/null)
	gid=$(awk -F: -v n="$name" '$1 == n { print $4; exit }' "$ROOT/etc/passwd" 2>/dev/null)
	if [ -n "$uid" ] && [ -n "$gid" ]; then
		chown -R "$uid:$gid" "$home" 2>/dev/null || true
		say "  /home/$name -> $uid:$gid"
	fi
done

# 4. Restore the non-root owners captured in step 1 (alpm and friends).
if [ -s "$OWNER_LIST" ]; then
	while read -r ug path; do
		[ -n "${ug:-}" ] && [ -n "${path:-}" ] || continue
		chown -h "$ug" "$path" 2>/dev/null || true
	done < "$OWNER_LIST"
	say "恢复 $(wc -l < "$OWNER_LIST") 个特殊属主"
fi

# 5. Put the setuid/setgid bits back.  Two sources, because the tree may already
#    have lost them: what we captured in step 1, plus pacman's own mtree
#    databases, which record the mode/uid/gid every packaged file is supposed to
#    have and survive the chown.
#
#    (Repacking a tree that the build had already chowned to HOST_UID is exactly
#    how the 2026-11-06 image shipped without setuid bits, so trusting only the
#    tree state would repeat the bug.)
mtree_list=$TMP/mtree-setid
: > "$mtree_list"
while IFS= read -r mtree; do
	gzip -dc "$mtree" 2>/dev/null | awk '
		{
			mode = ""; 
			for (i = 2; i <= NF; i++) {
				if ($i ~ /^mode=/) mode = substr($i, 6)
			}
			# 任何带 setuid(4)/setgid(2)/sticky(1) 的模式：1xxx..7xxx
			# 注意 6xxx = setuid+setgid 同时置位（unix_chkpwd / mount.cifs 就是
			# 6755）——老版本只收了 [124]xxx，于是这两个最关键的 PAM/mount 助手
			# 被打回 0755，锁屏输密码永远失败（2026-11-09 实机踩到）。
			if (mode ~ /^[1-7][0-7][0-7][0-7]$/) print mode, $1
		}' >> "$mtree_list"
done < <(find "$ROOT/var/lib/pacman/local" -name mtree -type f 2>/dev/null)

count=0
{
	cat "$SETID_LIST" 2>/dev/null
	cat "$mtree_list" 2>/dev/null
} | awk '!seen[$2]++' | while read -r mode path; do
	[ -n "${mode:-}" ] && [ -n "${path:-}" ] || continue
	target="$ROOT/${path#./}"
	[ -e "$target" ] || continue
	if chmod "$mode" "$target" 2>/dev/null; then
		echo "$target" >> "$TMP/restored"
	fi
done
count=$( [ -f "$TMP/restored" ] && wc -l < "$TMP/restored" || echo 0 )
say "恢复 $count 个 setuid/setgid 文件"

# 6. Verify what actually matters for reachability: anything failing here would
#    produce an image that cannot be logged into.
fail=0
check() {  # check <path> <expected-uid> <expected-mode>
	local p=$1 euid=$2 emode=$3 uid mode
	if [ ! -e "$ROOT$p" ]; then
		echo "[ownership] 缺文件 $p" >&2
		fail=1
		return
	fi
	uid=$(stat -c %u "$ROOT$p")
	mode=$(stat -c %a "$ROOT$p")
	if [ "$uid" != "$euid" ] || [ "$mode" != "$emode" ]; then
		echo "[ownership] $p 应为 uid=$euid mode=$emode，实际 uid=$uid mode=$mode" >&2
		fail=1
	fi
}
check /usr/share/empty.sshd 0 755
check /usr/bin/sshd 0 755
check /usr/bin/sudo 0 4755
check /usr/bin/su 0 4755
check /usr/bin/passwd 0 4755
check /etc/shadow 0 600

# 6b. 全量 mtree 校验：凡是 mtree 记着带 setuid/setgid/sticky 的文件，树里必须
#     一模一样。上面那几条硬编码断言只覆盖"忘了就进不去系统"的那几个，而
#     unix_chkpwd(6755) 这种"进得去但功能全废"的正是被漏掉的（2026-11-09）。
{
while IFS= read -r mtree; do
	gzip -dc "$mtree" 2>/dev/null | awk '
		{
			mode = ""
			for (i = 2; i <= NF; i++) if ($i ~ /^mode=/) mode = substr($i, 6)
			if (mode ~ /^[1-7][0-7][0-7][0-7]$/) print mode, $1
		}' | while read -r mode path; do
		target="$ROOT/${path#./}"
		[ -e "$target" ] || continue
		actual=$(stat -c %a "$target" 2>/dev/null)
		[ "$actual" = "$mode" ] || echo "setid 不符: $path 应为 $mode 实际 ${actual:-?}"
	done
done < <(find "$ROOT/var/lib/pacman/local" -name mtree -type f 2>/dev/null)
} > "$TMP/mtree-bad" 2>&1
if [ -s "$TMP/mtree-bad" ]; then
	echo "[ownership] mtree 里这些 setid 文件仍不符：" >&2
	sed 's/^/  /' "$TMP/mtree-bad" >&2
	fail=1
else
	say "mtree 里所有 setid 文件与实际一致"
fi

# 7. No stray non-root file anywhere outside /home.
stray=$(not_home -not -uid 0 -print 2>/dev/null | head -5)
if [ -n "$stray" ]; then
	echo "[ownership] 仍有非 root 属主（举例）：" >&2
	printf '  %s\n' $stray >&2
	fail=1
fi

if [ "$fail" -ne 0 ]; then
	echo "[ownership] 校验失败：不要把这样的树打成镜像" >&2
	exit 1
fi
say "校验通过"
exit 0
