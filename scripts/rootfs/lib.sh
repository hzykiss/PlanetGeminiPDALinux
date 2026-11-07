#!/bin/bash
# scripts/rootfs/lib.sh -- 容器内（arm64 qemu 构建容器）公共函数。
#
# 只被 scripts/rootfs/build.sh 与各桌面脚本 source，不单独执行。
# 约定：
#   * 这个文件在 *构建容器* 里跑，$ROOT 是镜像的根（/out/rootfs）；
#   * 想在 *镜像里* 执行命令请用 in_root（正文写成 here-doc，允许单引号/反引号，
#     再也不会踩 "整段系统配置是一个单引号字符串，里面一个撇号就把引号闭合" 那个坑）。
set -euo pipefail

: "${ROOT:=/out/rootfs}"
: "${DESKTOP:=none}"
# firefox 装进去后 6 GiB 只剩 85 MiB，留出余量给后续实测：7 GiB
: "${ROOTFS_SIZE_MB:=6144}"
: "${ROOTFS_LABEL:=GEMINIROOT}"

# --- 输出 -------------------------------------------------------------------
# /lib-progress.sh 由 scripts/60-rootfs.sh 挂进容器；手工跑本脚本时用空实现兜底。
if [ -r /lib-progress.sh ]; then
	# shellcheck source=/dev/null
	. /lib-progress.sh
else
	stage() { echo "==> [$1] ${2}"; }
	stage_total() { :; }
	beat_start() { :; }
	beat_stop() { :; }
	progress_summary() { :; }
fi

say() { echo "[rootfs] $*"; }
warn() { echo "[rootfs] WARNING: $*" >&2; }
die() { echo "[rootfs] ERROR: $*" >&2; exit 1; }

# --- 在镜像里执行一段脚本 ---------------------------------------------------
#   in_root <<'EOF'
#     pacman -S --noconfirm ...
#   EOF
# 正文被写成 $ROOT/tmp/_gemini-step.sh 再 chroot 执行，所以：
#   * 可以随便用单引号、双引号、$、反引号，不用为外层引号转义；
#   * 出错会带上脚本内容（chroot 退出码非 0 时把脚本留在 /tmp 供排查）。
in_root() {
	local body
	body=$(cat)
	install -d "$ROOT/tmp"
	printf '%s\n' "$body" > "$ROOT/tmp/_gemini-step.sh"
	chmod 755 "$ROOT/tmp/_gemini-step.sh"
	local rc=0
	chroot "$ROOT" /bin/bash -euo pipefail /tmp/_gemini-step.sh || rc=$?
	if [ "$rc" -ne 0 ]; then
		warn "in_root 脚本失败（rc=$rc），内容保存在镜像 /tmp/_gemini-step.sh"
	else
		rm -f "$ROOT/tmp/_gemini-step.sh"
	fi
	return "$rc"
}

# 同上，但失败只告警（可选步骤）。
in_root_soft() { in_root || warn "可选步骤失败，已跳过"; }

# --- pacman -----------------------------------------------------------------
# pacman_install "描述" 包名...
# 在镜像里安装（带重试），包名可以一次给很多个。
pacman_install() {
	local desc=$1; shift
	[ "$#" -gt 0 ] || return 0
	say "  · $desc"
	install -d "$ROOT/tmp"
	printf '%s\n' "$@" > "$ROOT/tmp/_gemini-pkgs.txt"
	in_root <<'EOS'
mapfile -t pkgs < /tmp/_gemini-pkgs.txt
rm -f /tmp/_gemini-pkgs.txt
retry() {
	local n=0
	until "$@"; do
		n=$((n + 1))
		[ "$n" -ge 6 ] && return 1
		echo "retrying ($n/6): $*" >&2
		sleep 5
	done
}
retry pacman -S --noconfirm --needed --disable-download-timeout --disable-sandbox "${pkgs[@]}"
EOS
}

# 从标准输入读包名（一行一个，忽略空行/注释），用于桌面脚本的包清单。
pacman_install_list() {
	local desc=$1
	local -a pkgs=()
	local line
	while IFS= read -r line; do
		line=${line%%#*}
		line=${line//[[:space:]]/}
		[ -n "$line" ] && pkgs+=("$line")
	done
	[ "${#pkgs[@]}" -gt 0 ] || return 0
	pacman_install "$desc" "${pkgs[@]}"
}

# --- systemd 单元 -----------------------------------------------------------
# ln_wants multi-user.target sshd.service [/usr/lib/systemd/system/]
# 建 <target>.wants/<unit> 相对/绝对链接（install -d 保证目录存在）。
ln_wants() {
	local target=$1 unit=$2 prefix=${3:-/usr/lib/systemd/system/}
	install -d "$ROOT/etc/systemd/system/$target.wants"
	ln -sfn "${prefix}${unit}" "$ROOT/etc/systemd/system/$target.wants/$unit"
}

# 用相对链接（../unit）指向 /etc/systemd/system 下的单元，避免绝对路径失效。
ln_wants_local() {
	local target=$1 unit=$2
	install -d "$ROOT/etc/systemd/system/$target.wants"
	ln -sfn "../$unit" "$ROOT/etc/systemd/system/$target.wants/$unit"
}

# 掩码一个用户级单元（写 /etc/systemd/user/<unit> -> /dev/null）。
mask_user_unit() {
	local unit=$1
	install -d "$ROOT/etc/systemd/user"
	ln -sfn /dev/null "$ROOT/etc/systemd/user/$unit"
}

# --- 文件 -------------------------------------------------------------------
# install_file <源> <镜像内绝对路径> [mode]
install_file() {
	local src=$1 dst=$2 mode=${3:-}
	install -d "$ROOT$(dirname "$dst")"
	if [ -n "$mode" ]; then
		install -m "$mode" "$src" "$ROOT$dst"
	else
		install -m "${mode:-644}" "$src" "$ROOT$dst"
	fi
}

# 把一段 here-doc 写成镜像里的文件：write_file <镜像内路径> <mode> <<'EOF'
write_file() {
	local dst=$1 mode=${2:-644} body
	body=$(cat)
	install -d "$ROOT$(dirname "$dst")"
	printf '%s\n' "$body" > "$ROOT$dst"
	chmod "$mode" "$ROOT$dst"
}

# 把 $ROOT 里某个文件的属主改回 gemini（用户可能还不存在时静默跳过）。
chown_gemini() {
	local uid gid
	uid=$(awk -F: '$1=="gemini"{print $3}' "$ROOT/etc/passwd" 2>/dev/null || true)
	gid=$(awk -F: '$1=="gemini"{print $4}' "$ROOT/etc/passwd" 2>/dev/null || true)
	[ -n "$uid" ] || return 0
	chown -R "$uid:$gid" "$ROOT/home/gemini/$1" 2>/dev/null || true
}

# --- 桌面脚本钩子 -----------------------------------------------------------
# 每个 scripts/rootfs/desktops/<flavour>.sh 可以定义下面任意函数：
#   desktop_packages       打印额外包名（每行一个，可在外面 chroot 之前调用）
#   desktop_profile        ~/.bash_profile 里启动会话的那段（打印）
#   desktop_in_root_setup  装完包之后在镜像里执行（here-doc 传给 in_root）
#   desktop_config         复制/生成桌面配置文件（$ROOT 可直接用）
#   desktop_system_units   额外的单元 enable/mask（默认调用 desktop_config 之后）
#   desktop_post           全部收尾（可选）
hook() {
	local fn=$1
	shift
	if declare -F "$fn" >/dev/null 2>&1; then
		"$fn" "$@"
	fi
}
