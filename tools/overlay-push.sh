#!/bin/bash
# overlay-push.sh -- 只把 overlay（脚本/单元/配置）的差异推到设备，不重打 6 GB 镜像
#
# 为什么：改一行 gemini-* 脚本，正常流程是 `make rootfs-kde REUSE=1`（4 分钟）+
# SPFT 刷 linux 分区（3 分钟），而设备上只是 /usr/local/bin 里一个文件变了。
# 本工具把这条路压到几秒：对比本地 overlay 与设备上的同名文件（md5+mode），
# 只传差异、修权限/符号链接，然后 daemon-reload 并重启受影响的服务。
#
# 用法：
#   tools/overlay-push.sh --ip 192.168.88.184              # 对比并推送（会重启受影响单元）
#   tools/overlay-push.sh --ip 10.15.20.83 --dry-run       # 只看会改什么
#   tools/overlay-push.sh --ip 192.168.88.184 --list       # 同 --dry-run
#   tools/overlay-push.sh --ip ... --no-restart            # 只传文件
#   tools/overlay-push.sh --ip ... --all                   # 忽略差异，整棵树覆盖
#   tools/overlay-push.sh --ip ... --prune                 # 顺带删掉设备上多出来的文件
#
# 覆盖范围（左=仓库路径，右=设备路径）：
#   rootfs/overlay-linux-gemini/**            -> /**                 （全量）
#   rootfs/desktop-configs/<flavour>/autostart/** -> /home/gemini/.config/autostart/**
#   rootfs/desktop-configs/<flavour>/<其它>   不自动推（kwinrc/xfconf 等由构建脚本铺开，路径不是 1:1）
#
# 不做的事（故意）：
#   * 不动 /etc/NetworkManager/system-connections（WiFi 密码在仓库外，构建时注入）；
#   * 不动内核模块/boot（那必须重新构建 + 刷 boot 分区）；
#   * 默认不删设备上的文件（--prune 才删）。
set -u

IP=${GEMINI_IP:-}
FLAVOUR=${DESKTOP:-kde}
DRY=0
ALL=0
PRUNE=0
RESTART=1
VERBOSE=0
SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8)

usage() { sed -n '2,30p' "$0"; exit "${1:-0}"; }

while [ $# -gt 0 ]; do
	case "$1" in
	--ip | --host) IP=${2:-}; shift 2 ;;
	--flavour) FLAVOUR=${2:-}; shift 2 ;;
	--dry-run | --list | -n) DRY=1; shift ;;
	--all) ALL=1; shift ;;
	--prune) PRUNE=1; shift ;;
	--no-restart) RESTART=0; shift ;;
	--config) CONFIG=1; shift ;;
	-v | --verbose) VERBOSE=1; shift ;;
	-h | --help) usage 0 ;;
	*) echo "未知参数：$1" >&2; usage 2 ;;
	esac
done

REPO=$(cd "$(dirname "$0")/.." && pwd)
OVL="$REPO/rootfs/overlay-linux-gemini"
DESK="$REPO/rootfs/desktop-configs/$FLAVOUR"

[ -n "$IP" ] || { echo "需要 --ip <设备地址>（或 GEMINI_IP 环境变量）" >&2; exit 2; }
[ -d "$OVL" ] || { echo "找不到 overlay：$OVL" >&2; exit 2; }

say() { printf '%s\n' "$*"; }
dbg() { [ "$VERBOSE" = 1 ] && printf '  %s\n' "$*" || true; }

# 只推"我们自己的东西"。/etc 下大量文件（hosts、locale.conf、machine-id、fstab…）和
# /home/gemini/.config 下的 KDE 配置都会被运行时改写，整棵 overlay 覆盖过去会把用户的
# 设置（例如 kwinoutputconfig.json 里的 RDP 双屏布局）打回去。--config 才推用户配置。
CONFIG=0
pushable() { # pushable <设备路径>
	local p=$1
	case "$p" in
	/usr/local/bin/* | /usr/share/* | /etc/gemini/* | /etc/gemini) return 0 ;;
	/etc/systemd/system/* | /usr/lib/systemd/*) return 0 ;;
	/etc/udev/* | /etc/modprobe.d/* | /etc/modules-load.d/* | /etc/polkit-1/*) return 0 ;;
	/etc/xdg/* | /etc/keyd/* | /etc/ssh/sshd_config.d/* | /etc/vconsole.conf) return 0 ;;
	/usr/lib/tmpfiles.d/* | /usr/lib/sysusers.d/* | /usr/lib/udev/*) return 0 ;;
	/home/gemini/.config/autostart/*) return 0 ;;
	/home/gemini/.config/systemd/user/*) return 0 ;;
	/home/gemini/.local/share/dbus-1/services/*) return 0 ;;
	esac
	[ "$CONFIG" = 1 ] && case "$p" in /home/gemini/*) return 0 ;; esac
	return 1
}

SSH_PASS=${DEVICE_PASSWORD:-gemini}
# 注意 -n：ssh 会读 stdin，而推送循环的输入正是 here-string 里的清单，
# 少了它第一条就把后面所有条目吃掉，表现为"报告同步了 N 项、其实只写了第一项"。
ssh_dev() { sshpass -p "$SSH_PASS" ssh -n "${SSH_OPTS[@]}" "root@$IP" "$@" </dev/null; }
# 需要把脚本喂给远端 bash 时用这个（不能带 -n）
ssh_pipe() { sshpass -p "$SSH_PASS" ssh "${SSH_OPTS[@]}" "root@$IP" "$@"; }
scp_dev() { sshpass -p "$SSH_PASS" scp "${SSH_OPTS[@]}" "$@" </dev/null; }

ssh_dev true 2>/dev/null || { echo "连不上 $IP（用 sshpass + 密码 $SSH_PASS）" >&2; exit 1; }

# ---- 本地清单：<md5|link:目标> <mode> <type> <设备路径> ----
local_list() {
	(
		cd "$OVL" && find . \( -type f -o -type l \) -printf '%y\t%m\t%P\n'
	) | while IFS=$'\t' read -r t m p; do
		case "$p" in
		etc/NetworkManager/system-connections/*) continue ;;
		esac
		pushable "/$p" || continue
		case "$t" in
		f) h=$(md5sum "$OVL/$p" | cut -d' ' -f1); printf '%s\t%s\t%s\t/%s\n' "$h" "$m" f "$p" ;;
		l) printf 'link:%s\t%s\t%s\t/%s\n' "$(readlink "$OVL/$p")" "$m" l "$p" ;;
		esac
	done
	if [ -d "$DESK/autostart" ]; then
		( cd "$DESK/autostart" && find . \( -type f -o -type l \) -printf '%y\t%m\t%P\n' ) |
			while IFS=$'\t' read -r t m p; do
				case "$t" in
				f) h=$(md5sum "$DESK/autostart/$p" | cut -d' ' -f1)
				   printf '%s\t%s\t%s\t/home/gemini/.config/autostart/%s\n' "$h" "$m" f "$p" ;;
				l) printf 'link:%s\t%s\t%s\t/home/gemini/.config/autostart/%s\n' \
					"$(readlink "$DESK/autostart/$p")" "$m" l "$p" ;;
				esac
			done
	fi
}

# ---- 设备清单：只报"我们关心的路径"，避免整盘 find ----
remote_list() {
	local paths
	paths=$(cut -f4 <<<"$LOCAL" | sed 's/[][*?]/\\&/g' | tr '\n' '\0' | xargs -0 -n 200 printf '%s\n' | sort -u)
	{
		printf '%s\n' "$paths" | while read -r p; do
			printf 'if [ -e %q ] || [ -L %q ]; then\n' "$p" "$p"
			printf '  if [ -L %q ]; then printf "link:%%s\\t-\\tl\\t%%s\\n" "$(readlink %q)" %q;\n' "$p" "$p" "$p"
			printf '  else printf "%%s\\t%%s\\tf\\t%%s\\n" "$(md5sum %q | cut -d" " -f1)" "$(stat -c %%a %q)" %q; fi\n' "$p" "$p" "$p"
			printf 'fi\n'
		done
	} | ssh_pipe 'bash -s'
}

LOCAL=$(local_list | sort -t$'\t' -k4)
REMOTE=$(remote_list | sort -t$'\t' -k4)

# 兜底：清单要点是"设备上这一百多个文件长什么样"，如果远端一条都没回来，
# 说明 ssh 管道出了问题（例如误加了 ssh -n 把 stdin 吃掉），这时绝不能当成
# "设备上一个文件都没有"去整棵覆盖。
if [ -z "$REMOTE" ] && [ "$(printf '%s' "$LOCAL" | grep -c .)" -gt 0 ]; then
	echo "设备清单为空（ssh 管道异常？），中止以免整棵覆盖。" >&2
	exit 1
fi

# 逐条比较
TODO=""
while IFS=$'\t' read -r h m t p; do
	r=$(printf '%s\n' "$REMOTE" | awk -F'\t' -v p="$p" '$4 == p')
	if [ "$ALL" = 1 ]; then
		TODO+="U	$t	$m	$p"$'\n'; continue
	fi
	if [ -z "$r" ]; then
		TODO+="N	$t	$m	$p"$'\n'; continue
	fi
	rh=$(cut -f1 <<<"$r"); rm_=$(cut -f2 <<<"$r")
	if [ "$h" != "$rh" ]; then TODO+="U	$t	$m	$p"$'\n'
	elif [ "$t" = f ] && [ "$m" != "$rm_" ]; then TODO+="M	$t	$m	$p"$'\n'
	fi
done <<<"$LOCAL"

EXTRA=""
if [ "$PRUNE" = 1 ]; then
	while IFS=$'\t' read -r rh rm_ rt rp; do
		[ -n "${rp:-}" ] || continue
		printf '%s\n' "$LOCAL" | awk -F'\t' -v p="$rp" '$4 == p {found=1} END{exit !found}' || EXTRA+="D	$rt	$rm_	$rp"$'\n'
	done <<<"$REMOTE"
fi

n=$(printf '%s' "$TODO" | grep -c . || true)
[ "$PRUNE" = 1 ] && n=$((n + $(printf '%s' "$EXTRA" | grep -c . || true)))

if [ "$n" = 0 ]; then
	say "设备与仓库一致（overlay + $FLAVOUR/autostart），不用推。"
	exit 0
fi

say "差异 $n 项："
printf '%s' "$TODO" | while IFS=$'\t' read -r a t m p; do
	[ -n "${p:-}" ] || continue
	case "$a" in N) tag="新增" ;; U) tag="修改" ;; M) tag="权限" ;; esac
	printf '  %s  %s  %s\n' "$tag" "$p" "${m:+mode=$m}"
done
[ "$PRUNE" = 1 ] && printf '%s' "$EXTRA" | while IFS=$'\t' read -r a t m p; do
	[ -n "${p:-}" ] || continue
	printf '  删除  %s\n' "$p"
done

if [ "$DRY" = 1 ]; then
	say ""
	say "（--dry-run：没有改动设备。去掉 --dry-run 才会推送）"
	exit 0
fi

# ---- 推送 ----
changed=()
while IFS=$'\t' read -r a t m p; do
	[ -n "${p:-}" ] || continue
	src=""
	case "$p" in
	/home/gemini/.config/autostart/*) src="$DESK/autostart/${p#/home/gemini/.config/autostart/}" ;;
	*) src="$OVL${p}" ;;
	esac
	[ "$VERBOSE" = 1 ] && say "push $a $p <- $src"
	case "$t" in
	f)
		scp_dev -q "$src" "root@$IP:/tmp/overlay-push.tmp" || { echo "传 $p 失败" >&2; exit 1; }
		ssh_dev "install -D -m $m /tmp/overlay-push.tmp '$p'" || exit 1
		;;
	l)
		tgt=$(readlink "$src")
		ssh_dev "mkdir -p '$(dirname "$p")'; ln -sfn '$tgt' '$p'" || exit 1
		;;
	esac
	changed+=("$p")
done <<<"$TODO"

[ "$PRUNE" = 1 ] && while IFS=$'\t' read -r a t m p; do
	[ -n "${p:-}" ] || continue
	ssh_dev "rm -f '$p'" || true
	changed+=("$p")
done <<<"$EXTRA"

# ---- 让改动生效 ----
need_reload=0
udev=0
for p in "${changed[@]}"; do
	case "$p" in
	/etc/systemd/system/* | /usr/lib/systemd/system/*) need_reload=1 ;;
	/etc/udev/rules.d/*) udev=1 ;;
	esac
done
[ "$need_reload" = 1 ] && ssh_dev "systemctl daemon-reload"

restart=()
if [ "$RESTART" = 1 ]; then
	for p in "${changed[@]}"; do
		case "$p" in
		/etc/systemd/system/*.service | /etc/systemd/system/*.timer)
			u=$(basename "$p"); restart+=("$u") ;;
		/usr/local/bin/*)
			base=$(basename "$p")
			# 谁的 ExecStart/ExecCondition 用到这个脚本，就重启谁
			units=$(ssh_dev "grep -lE '(ExecStart|ExecCondition|ExecStop)=.*$base' /etc/systemd/system/*.service /usr/lib/systemd/system/*.service 2>/dev/null | xargs -r -n1 basename" | tr -d '\r')
			[ -n "$units" ] && while read -r u; do restart+=("$u"); done <<<"$units"
			# 用户级单元（托盘/桌面）
			units=$(ssh_dev "grep -lE '(ExecStart|ExecCondition|ExecStop)=.*$base' /home/gemini/.config/systemd/user/*.service 2>/dev/null | xargs -r -n1 basename" | tr -d '\r')
			[ -n "$units" ] && while read -r u; do restart+=("--user:$u"); done <<<"$units"
			;;
		esac
	done
	if [ ${#restart[@]} -gt 0 ]; then
		mapfile -t restart < <(printf '%s\n' "${restart[@]}" | sort -u)
		for u in "${restart[@]}"; do
			case "$u" in
			--user:*)
				uu=${u#--user:}
				ssh_dev "systemd-run --user --machine=gemini@.host --collect --quiet --unit=overlay-push-restart true 2>/dev/null; \
					runuser -u gemini -- env XDG_RUNTIME_DIR=/run/user/1001 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1001/bus systemctl --user restart '$uu'" \
					>/dev/null 2>&1 && say "  重启（用户） $uu" || true
				;;
			*)
				if ssh_dev "systemctl is-active --quiet '$u'" 2>/dev/null; then
					ssh_dev "systemctl restart '$u'" >/dev/null 2>&1 && say "  重启 $u" || say "  重启 $u 失败"
				else
					dbg "$u 没在跑，不重启"
				fi
				;;
			esac
		done
	fi
fi
[ "$udev" = 1 ] && ssh_dev "udevadm control --reload && udevadm trigger" >/dev/null 2>&1 && say "  udev 规则已重载"

say ""
say "完成：$n 项已同步到 $IP。"
say "提示：这只改文件；内核模块/boot 仍要走 make + 刷机。镜像里要固化请照常 make rootfs-kde。"
