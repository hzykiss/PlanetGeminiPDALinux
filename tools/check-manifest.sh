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
#
# 清单里的四类行：cmd（overlay 里的脚本）/ unit（systemd 单元）/ patch（内核补丁）/
# cfg（overlay 里的配置与 drop-in）/ cbuild（构建时用镜像里的 gcc 编出来的 C 工具，
# 源码在本仓库 tools/ 下——它们在 overlay 里没有文件，所以不能用 cmd 登记）。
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
block=$(sed -n '/MANIFEST-BEGIN/,/MANIFEST-END/p' "$MANIFEST" | grep -E '^(cmd|unit|patch|cfg|cbuild) ')
[ -n "$block" ] || { echo "no machine-readable block in $MANIFEST" >&2; exit 2; }

mapfile -t CMDS  < <(printf '%s\n' "$block" | awk '$1=="cmd"{print $2}')
mapfile -t UNITS < <(printf '%s\n' "$block" | awk '$1=="unit"{print $2}')
mapfile -t PATCHES < <(printf '%s\n' "$block" | awk '$1=="patch"{print $2}')
mapfile -t CFGS   < <(printf '%s\n' "$block" | awk '$1=="cfg"{print $2}')
mapfile -t CBUILDS < <(printf '%s\n' "$block" | awk '$1=="cbuild"{print $2}')
# 每个 cbuild 项是 "<命令名> <源码相对路径>"
cbuild_src() { printf '%s\n' "$block" | awk -v n="$1" '$1=="cbuild" && $2==n {print $3}'; }

if [ "$LIST" = 1 ]; then
	printf 'cmd (%d): %s\n\n' "${#CMDS[@]}" "${CMDS[*]}"
	printf 'unit (%d): %s\n\n' "${#UNITS[@]}" "${UNITS[*]}"
	printf 'patch (%d): %s\n' "${#PATCHES[@]}" "${PATCHES[*]}"
	printf 'cfg (%d): %s\n' "${#CFGS[@]}" "${CFGS[*]}"
	printf 'cbuild (%d): %s\n' "${#CBUILDS[@]}" "${CBUILDS[*]}"
	exit 0
fi

fail=0
err() { printf '  ✗ %s\n' "$*"; fail=$((fail + 1)); }
ok()  { printf '  ✓ %s\n' "$*"; }

# --- 1. manifest -> repository -------------------------------------------
echo "[1/6] 清单 → 仓库输入"
missing=0
for c in "${CMDS[@]}"; do
	[ -x "$OVERLAY/usr/local/bin/$c" ] || { err "命令缺失: $c"; missing=1; }
done
for u in "${UNITS[@]}"; do
	[ -f "$OVERLAY/etc/systemd/system/$u" ] || { err "单元缺失: $u"; missing=1; }
done
for p in "${PATCHES[@]}"; do
	case "$p" in
		*/*) [ -f "patches/$p" ] || { err "补丁缺失: $p"; missing=1; } ;;
		*)   [ -f "patches/kernel/$p" ] || { err "补丁缺失: $p"; missing=1; } ;;
	esac
done
for c in "${CFGS[@]}"; do
	[ -f "$OVERLAY/$c" ] || { err "配置缺失: $c"; missing=1; }
done
for c in "${CBUILDS[@]}"; do
	src=$(cbuild_src "$c")
	[ -f "$src" ] || { err "编译型命令 $c 的源码缺失: ${src:-<未写源码路径>}"; missing=1; }
done
[ "$missing" = 0 ] && ok "cmd ${#CMDS[@]} / unit ${#UNITS[@]} / patch ${#PATCHES[@]} / cfg ${#CFGS[@]} / cbuild ${#CBUILDS[@]} 全部存在"

# --- 2. repository -> manifest (the "did you register it?" direction) -----
echo "[2/6] 仓库输入 → 清单（新增项有没有登记）"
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
while read -r f; do
	rel=${f#patches/}
	printf '%s\n' "${PATCHES[@]}" | grep -qx -- "$rel" || { err "未登记的非内核补丁: $rel"; unregistered=1; }
done < <(find patches/niri -maxdepth 1 -name '*.patch' -type f 2>/dev/null | sort)
while read -r f; do
	rel=${f#patches/}
	printf '%s\n' "${PATCHES[@]}" | grep -qx -- "$rel" || { err "未登记的非内核补丁: $rel"; unregistered=1; }
done < <(find patches/smithay -maxdepth 1 -name '*.patch' -type f 2>/dev/null | sort)
# overlay 里的 drop-in 和 D-Bus 服务覆盖最容易"加了却没人发现"（2026-11-07 就有一次
# 因为宿主机上 .d 目录不存在而根本没生成），所以这两类也强制登记。
while read -r f; do
	rel=${f#"$OVERLAY"/}
	printf '%s\n' "${CFGS[@]}" | grep -qx -- "$rel" || { err "未登记的 overlay 配置: $rel"; unregistered=1; }
done < <(find "$OVERLAY/etc/systemd/system" -path '*.d/*.conf' -type f | sort)
# 用户单元的 drop-in 一样会"加了却没人发现"（2026-11-08 加了 plasmashell 的日志规则）。
while read -r f; do
	rel=${f#"$OVERLAY"/}
	printf '%s\n' "${CFGS[@]}" | grep -qx -- "$rel" || { err "未登记的 overlay 配置: $rel"; unregistered=1; }
done < <(find "$OVERLAY/etc/systemd/user" -path '*.d/*.conf' -type f 2>/dev/null | sort)
while read -r f; do
	rel=${f#"$OVERLAY"/}
	printf '%s\n' "${CFGS[@]}" | grep -qx -- "$rel" || { err "未登记的 overlay 配置: $rel"; unregistered=1; }
done < <(find "$OVERLAY/home" -path '*/dbus-1/services/*.service' -type f 2>/dev/null | sort)
# pacman 钩子也登记：它是"升级后自动重打包内补丁"的唯一保证（2026-11-08 加），
# 漏登记就等于下次升级 xkeyboard-config / plasma-workspace / kwallet 时补丁丢光。
while read -r f; do
	rel=${f#"$OVERLAY"/}
	printf '%s\n' "${CFGS[@]}" | grep -qx -- "$rel" || { err "未登记的 overlay 配置: $rel"; unregistered=1; }
done < <(find "$OVERLAY/usr/share/libalpm/hooks" -name '*.hook' -type f 2>/dev/null | sort)
# sshd 的 drop-in 目录同理（2026-11-08 加了 locale，属于"只改 ssh 会话环境"的那类）
while read -r f; do
	rel=${f#"$OVERLAY"/}
	printf '%s\n' "${CFGS[@]}" | grep -qx -- "$rel" || { err "未登记的 overlay 配置: $rel"; unregistered=1; }
done < <(find "$OVERLAY/etc/ssh/sshd_config.d" -name '*.conf' -type f 2>/dev/null | sort)
# 内存/电源这类"系统级调参"文件（sysctl、environment.d）同样必须登记：
# 2026-11-09 就出现过"写了 60-gemini-malloc.conf 却没进镜像"的隐患，靠这条兜住。
# /etc/gemini 下的功能数据文件（开关状态、补全屏蔽名单、合盖配置…）也要登记：
# 它们决定了 gemini-config 的行为，漏掉就是"改了却没进镜像"。
while read -r f; do
	rel=${f#"$OVERLAY"/}
	printf '%s\n' "${CFGS[@]}" | grep -qx -- "$rel" || { err "未登记的 overlay 配置: $rel"; unregistered=1; }
done < <(find "$OVERLAY/etc/gemini" -maxdepth 1 -type f 2>/dev/null | sort)
for d in "$OVERLAY/etc/sysctl.d" "$OVERLAY/etc/environment.d"; do
	while read -r f; do
		rel=${f#"$OVERLAY"/}
		printf '%s\n' "${CFGS[@]}" | grep -qx -- "$rel" || { err "未登记的 overlay 配置: $rel"; unregistered=1; }
	done < <(find "$d" -name '*.conf' -type f 2>/dev/null | sort)
done
# 构建时编译的 C 工具（tools/device/*.c）也必须登记，否则"漏编进镜像"没人发现
# （2026-11-08 就有 FM 工具因 qemu 下 collect2 崩溃而静默缺失）。
while read -r f; do
	base=$(basename "$f" .c)
	printf '%s\n' "${CBUILDS[@]}" | grep -qx -- "$base" || { err "未登记的编译型命令: $base（$f）"; unregistered=1; }
done < <(find tools/device -maxdepth 1 -name '*.c' -type f 2>/dev/null | sort)
[ "$unregistered" = 0 ] && ok "overlay / patches 里没有未登记的文件"

# --- 3. optional: verify a built rootfs tree -----------------------------
if [ -n "$ROOTFS" ]; then
	echo "[3/6] 已构建 rootfs：命令、单元与 overlay 配置 ($ROOTFS)"
	[ -d "$ROOTFS" ] || { echo "rootfs 目录不存在: $ROOTFS" >&2; exit 2; }
	bad=0
	for c in "${CMDS[@]}"; do
		[ -x "$ROOTFS/usr/local/bin/$c" ] || { err "镜像缺命令: $c"; bad=1; }
	done
	for u in "${UNITS[@]}"; do
		[ -f "$ROOTFS/etc/systemd/system/$u" ] || { err "镜像缺单元: $u"; bad=1; }
	done
	for c in "${CFGS[@]}"; do
		[ -f "$ROOTFS/$c" ] || { err "镜像缺配置: $c"; bad=1; }
	done
	for c in "${CBUILDS[@]}"; do
		[ -x "$ROOTFS/usr/local/bin/$c" ] || { err "镜像缺编译型命令: $c（构建时 gcc 没编出来？）"; bad=1; }
	done
	[ "$bad" = 0 ] && ok "镜像里命令、单元与 overlay 配置齐全"
	# 包内补丁（xkb 四键 / KWallet 门户）必须真的打在镜像里，否则设备一升级就回默认。
	if [ -x "$ROOTFS/usr/local/bin/gemini-image-patches" ]; then
		if bash "$ROOTFS/usr/local/bin/gemini-image-patches" --check --root "$ROOTFS" --quiet; then
			ok "镜像里包内补丁（xkb 四键 / KWallet 门户）在位"
		else
			err "镜像里包内补丁不合规（见上面的 ✗ 行）"
			bad=1
		fi
	else
		err "镜像缺命令: gemini-image-patches（升级后无法自动重打包内补丁）"
		bad=1
	fi

	echo "[4/6] 已构建 rootfs：内核头 / 字体 / yay / pi / zsh"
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

	echo "[5/6] 已构建 rootfs：桌面/会话配置与可选开关"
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
	echo "[3/6] 跳过 rootfs 检查（未给 --rootfs）"
	echo "[4/6] 跳过"
	echo "[5/6] 跳过"
fi

# --- [6] 构建脚本分层（2026-11-06 重构后的约定）-----------------------------
# 每个桌面一个 scripts/rootfs/desktops/<flavour>.sh，公共流程在 build.sh。
# 这一阶段挡住两类退化：桌面脚本语法坏了没人发现；加了桌面但 Makefile 没目标。
echo "[6/6] 构建脚本分层（scripts/rootfs）"
for f in scripts/rootfs/lib.sh scripts/rootfs/build.sh scripts/rootfs/desktops/*.sh \
	scripts/60-rootfs-inner.sh scripts/60-rootfs.sh \
	scripts/71-repack-rootfs.sh scripts/72-pack-rootfs.sh; do
	[ -f "$f" ] || { err "缺 $f"; continue; }
	bash -n "$f" 2>/dev/null && ok "语法 $f" || err "语法错误 $f"
done
grep -q 'scripts/rootfs:/scripts/rootfs:ro' scripts/60-rootfs.sh &&
	ok "驱动挂载 scripts/rootfs" || err "60-rootfs.sh 没有挂载 scripts/rootfs"
grep -q '/scripts/rootfs/build.sh' scripts/60-rootfs-inner.sh &&
	ok "容器入口 exec build.sh" || err "60-rootfs-inner.sh 没有 exec build.sh"
# 打包层：71 只做委派，真正的打包在 72（原生 x86_64 容器，见 docs/OPTIMIZE-TODO-CN.md §18）
[ -x scripts/72-pack-rootfs.sh ] && ok "scripts/72-pack-rootfs.sh 存在" ||
	err "缺 scripts/72-pack-rootfs.sh（打包搬不到原生容器，会慢 4-5 倍）"
grep -q '72-pack-rootfs.sh' scripts/71-repack-rootfs.sh &&
	ok "71-repack 委派给 72" || err "71-repack-rootfs.sh 没有委派给 scripts/72-pack-rootfs.sh"
grep -q 'ROOTFS_REUSE' scripts/rootfs/build.sh && grep -q 'ROOTFS_REUSE' scripts/60-rootfs.sh &&
	ok "增量构建（REUSE=1）接线齐全" || err "ROOTFS_REUSE 没有接进 60-rootfs.sh / build.sh"
grep -q 'PACK_ON_HOST' scripts/rootfs/build.sh && grep -q 'PACK_ON_HOST' scripts/60-rootfs.sh &&
	ok "打包交给宿主（PACK_ON_HOST）接线齐全" || err "PACK_ON_HOST 没有接进 60-rootfs.sh / build.sh"
for f in scripts/rootfs/desktops/*.sh; do
	n=$(basename "$f" .sh)
	[ "$n" = common ] && continue
	if [ "$n" = none ]; then
		# 无桌面就是默认目标（make rootfs / rootfs-gemini）。
		grep -qE '^rootfs(-gemini)?:' Makefile && ok "Makefile 有默认 rootfs 目标" ||
			err "Makefile 缺默认 rootfs 目标"
	else
		grep -q "^rootfs-$n:" Makefile && ok "Makefile 有 rootfs-$n 目标" ||
			err "Makefile 缺 rootfs-$n 目标"
	fi
	if [ "$n" != none ]; then
		grep -q '^desktop_packages' "$f" && ok "$n 定义 desktop_packages" ||
			err "$n 缺 desktop_packages（它会装不出桌面）"
	fi
done


echo
if [ "$fail" -gt 0 ]; then
	echo "结果: $fail 处不一致（清单 $MANIFEST 需要更新，或构建输入真的缺东西）"
	exit 1
fi
echo "结果: 一致 ✓"
