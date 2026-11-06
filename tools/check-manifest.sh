#!/usr/bin/env bash
# check-manifest.sh -- 核对 docs/BUILD-MANIFEST-CN.md 与真实构建输入/产物
#
# 用途：构建清单是"镜像里应该有什么"的权威表。这个脚本双向核对：
#   1. 清单里写的每一项，仓库/镜像里确实存在（防止清单写错或文件被删）；
#   2. 仓库/镜像里新增的每一项，清单里确实写了（防止"加了东西忘了登记"）。
#
# 用法:
#   tools/check-manifest.sh                 # 只核对仓库输入（fast）
#   tools/check-manifest.sh --rootfs DIR    # 另核对已构建的 rootfs 树
#   tools/check-manifest.sh --list          # 打印解析出的清单
#
# 退出码: 0 = 全部一致, 1 = 有不一致（详情见输出）, 2 = 用法/环境错误
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

MANIFEST=docs/BUILD-MANIFEST-CN.md
OVERLAY=rootfs/overlay-linux-gemini
ROOTFS=""
LIST=0
while [ $# -gt 0 ]; do
	case "$1" in
	--rootfs) ROOTFS="${2:-}"; shift 2 ;;
	--list) LIST=1; shift ;;
	-h|--help) sed -n '2,20p' "$0"; exit 0 ;;
	*) echo "unknown option: $1" >&2; exit 2 ;;
	esac
done
[ -f "$MANIFEST" ] || { echo "missing $MANIFEST" >&2; exit 2; }

# --- parse the machine-readable block -------------------------------------
block=$(sed -n '/MANIFEST-BEGIN/,/MANIFEST-END/p' "$MANIFEST" | grep -E '^(cmd|unit|patch) ')
[ -n "$block" ] || { echo "no machine-readable block in $MANIFEST" >&2; exit 2; }

mapfile -t CMDS  < <(printf '%s\n' "$block" | awk '$1=="cmd"{print $2}')
mapfile -t UNITS < <(printf '%s\n' "$block" | awk '$1=="unit"{print $2}')
mapfile -t PATCHES < <(printf '%s\n' "$block" | awk '$1=="patch"{print $2}')

if [ "$LIST" = 1 ]; then
	printf 'cmd (%d): %s\n\n' "${#CMDS[@]}" "${CMDS[*]}"
	printf 'unit (%d): %s\n\n' "${#UNITS[@]}" "${UNITS[*]}"
	printf 'patch (%d): %s\n' "${#PATCHES[@]}" "${PATCHES[*]}"
	exit 0
fi

fail=0
err() { printf '  ✗ %s\n' "$*"; fail=$((fail + 1)); }
ok()  { printf '  ✓ %s\n' "$*"; }

# --- 1. manifest -> repository -------------------------------------------
echo "[1/5] 清单 → 仓库输入"
missing=0
for c in "${CMDS[@]}"; do
	[ -x "$OVERLAY/usr/local/bin/$c" ] || { err "命令缺失: $c"; missing=1; }
done
for u in "${UNITS[@]}"; do
	[ -f "$OVERLAY/etc/systemd/system/$u" ] || { err "单元缺失: $u"; missing=1; }
done
for p in "${PATCHES[@]}"; do
	[ -f "patches/kernel/$p" ] || { err "补丁缺失: $p"; missing=1; }
done
[ "$missing" = 0 ] && ok "cmd ${#CMDS[@]} / unit ${#UNITS[@]} / patch ${#PATCHES[@]} 全部存在"

# --- 2. repository -> manifest (the "did you register it?" direction) -----
echo "[2/5] 仓库输入 → 清单（新增项有没有登记）"
unregistered=0
while read -r f; do
	base=$(basename "$f")
	printf '%s\n' "${CMDS[@]}" | grep -qx -- "$base" || { err "未登记的命令: $base"; unregistered=1; }
done < <(find "$OVERLAY/usr/local/bin" -maxdepth 1 -name 'gemini-*' -type f | sort)
while read -r f; do
	base=$(basename "$f")
	printf '%s\n' "${UNITS[@]}" | grep -qx -- "$base" || { err "未登记的单元: $base"; unregistered=1; }
done < <(find "$OVERLAY/etc/systemd/system" -maxdepth 1 \( -name 'gemini-*' -o -name 'cpufreq-dt-order.timer' \) -type f | sort)
while read -r f; do
	base=$(basename "$f")
	printf '%s\n' "${PATCHES[@]}" | grep -qx -- "$base" || { err "未登记的补丁: $base"; unregistered=1; }
done < <(find patches/kernel -maxdepth 1 -name '*.patch' -type f | sort)
[ "$unregistered" = 0 ] && ok "overlay / patches 里没有未登记的文件"

# --- 3. optional: verify a built rootfs tree -----------------------------
if [ -n "$ROOTFS" ]; then
	echo "[3/5] 已构建 rootfs：命令与单元 ($ROOTFS)"
	[ -d "$ROOTFS" ] || { echo "rootfs 目录不存在: $ROOTFS" >&2; exit 2; }
	bad=0
	for c in "${CMDS[@]}"; do
		[ -x "$ROOTFS/usr/local/bin/$c" ] || { err "镜像缺命令: $c"; bad=1; }
	done
	for u in "${UNITS[@]}"; do
		[ -f "$ROOTFS/etc/systemd/system/$u" ] || { err "镜像缺单元: $u"; bad=1; }
	done
	[ "$bad" = 0 ] && ok "镜像里命令与单元齐全"

	echo "[4/5] 已构建 rootfs：内核头 / 字体 / yay / pi / zsh"
	kv=$(cat "$ROOTFS/usr/lib/modules/"*/modules.dep 2>/dev/null >/dev/null; ls -1 "$ROOTFS/usr/lib/modules" 2>/dev/null | head -1)
	# 镜像里的符号链接是绝对路径（/usr/lib/modules/KVER/build ->
	# /usr/src/linux-gemini-headers-KVER），必须按 rootfs 根解析，不能交给宿主机。
	link_ok() {  # link_ok <rel-path>: 存在，且若为符号链接其目标也在 rootfs 里
		local p="$ROOTFS/$1" t
		[ -e "$p" ] || [ -L "$p" ] || return 1
		[ -L "$p" ] || return 0
		t=$(readlink "$p")
		case "$t" in
		/*) [ -e "$ROOTFS$t" ] ;;
		*) [ -e "$(dirname "$p")/$t" ] ;;
		esac
	}
	for probe in \
		"usr/lib/modules/$kv/build:内核头 build 链接" \
		"usr/lib/modules/$kv/source:内核头 source 链接" \
		"usr/src/linux-gemini-headers-$kv/Makefile:内核头 Makefile" \
		"usr/src/linux-gemini-headers-$kv/Module.symvers:内核头 Module.symvers" \
		"usr/src/linux-gemini-headers-$kv/arch/arm64/Makefile:内核头 arch/arm64/Makefile" \
		"usr/src/linux-gemini-headers-$kv/include/generated/autoconf.h:内核头 autoconf.h" \
		"usr/bin/yay:yay" \
		"usr/lib/node_modules/@earendil-works/pi-coding-agent:pi 包" \
		"usr/bin/pi:pi 启动器" \
		"usr/bin/zsh:zsh" \
		"usr/bin/fastfetch:fastfetch" \
		"usr/share/zsh/plugins/zsh-autosuggestions:zsh-autosuggestions" \
		"usr/share/zsh/plugins/zsh-syntax-highlighting:zsh-syntax-highlighting" \
		"usr/share/zsh/site-functions/_pacman:zsh-completions (_pacman)" \
		"usr/share/zsh-theme-powerlevel10k:powerlevel10k" \
		"etc/fonts/conf.d/60-gemini-nerd-fonts.conf:字体兜底配置" \
		"usr/share/fonts:字体目录" \
		"home/gemini/.config/environment.d/50-pi.conf:pi API key" \
		"home/gemini/.pi/agent/settings.json:pi 配置"; do
		p=${probe%%:*}; desc=${probe##*:}
		link_ok "$p" && ok "$desc" || err "镜像缺 $desc ($p)"
	done
	# Nerd 字体按包的文件特征检查（不依赖 fc-list）
	if compgen -G "$ROOTFS/usr/share/fonts/**/*Symbols*Nerd*" >/dev/null 2>&1 ||
	   find "$ROOTFS/usr/share/fonts" -iname '*symbols*nerd*' -print -quit 2>/dev/null | grep -q .; then
		ok "Symbols Nerd Font 已安装"
	else
		err "镜像缺 Symbols Nerd Font（ttf-nerd-fonts-symbols）"
	fi
	ok "检查完成（细节见上面的 ✗ 行）"

	echo "[5/5] 已构建 rootfs：桌面/会话配置与可选开关"
	for f in etc/gemini-config/state.conf etc/keyd/default.conf etc/keyd/pmic.conf; do
		[ -e "$ROOTFS/$f" ] && ok "$f" || err "镜像缺 $f"
	done
	# /etc/gemini/touch-mode 可以不存在：gemini-touchpad-check 与 gemini-config 都把
	# "缺失" 当作 rel（相对/触摸板模式），只有切到绝对模式时才会写这个文件。
	if [ -e "$ROOTFS/etc/gemini/touch-mode" ]; then
		[ "$(cat "$ROOTFS/etc/gemini/touch-mode")" = rel ] &&
			ok "touch-mode=rel" || err "touch-mode 不是 rel"
	else
		ok "touch-mode 缺失 = rel（默认）"
	fi
	grep -q '^touchpad=0' "$ROOTFS/etc/gemini-config/state.conf" 2>/dev/null &&
		ok "touchpad 默认开" || err "state.conf 没有 touchpad=0"
else
	echo "[3/5] 跳过 rootfs 检查（未给 --rootfs）"
	echo "[4/5] 跳过"
	echo "[5/5] 跳过"
fi

echo
if [ "$fail" -gt 0 ]; then
	echo "结果: $fail 处不一致（清单 $MANIFEST 需要更新，或构建输入真的缺东西）"
	exit 1
fi
echo "结果: 一致 ✓"
