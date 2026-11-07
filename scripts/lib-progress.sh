#!/usr/bin/env bash
# lib-progress.sh -- 构建进度输出（被 scripts/lib.sh 和 scripts/rootfs/build.sh 引用）
#
# 为什么需要：整份镜像构建跑在 qemu 里的 arm64 容器中，一个 pacman 阶段就能
# 静默十几分钟。控制台只看到"卡住"，没法判断是在下载、在装包，还是早就死了。
# 这里给出三件事：
#   stage "名字" [序号]   每个阶段一行（带序号、上一阶段耗时）
#   beat_start/stop       长任务期间每 3 秒刷新一行进度（已用时间 + 当前阶段 + 提示）
#   progress_summary      结束时的总耗时
#
# 刷新方式：
#   * 输出是终端时用 \r 原地刷新同一行（不刷屏）；
#   * 重定向到日志时每次一行（每隔 3 秒一行，方便 tail / grep）。
#   间隔可用 PROGRESS_BEAT_SEC 覆盖（默认 3 秒）。
#
# 心跳是一个后台子 shell，被 kill 掉即止；它不会影响前台命令的退出码、标准输入
# 和信号语义，所以可以安全地包住 pacman/chroot/mke2fs。
#
# beat_start 的第二个参数是"提示片段"（每 tick 求值一次并显示），例如：
#   beat_start "装包阶段" 'echo "$(ls "$ROOT/var/lib/pacman/local" 2>/dev/null | wc -l) 个包"'

PROGRESS_T0=${PROGRESS_T0:-$SECONDS}
PROGRESS_EPOCH=${PROGRESS_EPOCH:-$(date +%s)}
PROGRESS_BEAT_SEC=${PROGRESS_BEAT_SEC:-3}
_PROG_IDX=0
_PROG_TOTAL=0
_PROG_T0=0
_PROG_NAME=
_BEAT_PID=
_BEAT_DESC=
_BEAT_HINT=
_BEAT_T0=0
_PROG_TTY=0
[ -t 2 ] && _PROG_TTY=1
# 心跳跑在后台子 shell 里，看不到主 shell 后来更新的 _PROG_NAME/_PROG_IDX，
# 所以当前阶段同时写一份到文件，tick 里读它（否则阶段切换后心跳还报上一阶段）。
_PROG_FILE=${PROGRESS_STATE_FILE:-/tmp/.gemini-build-progress}

# 把秒数格式化成 12m05s / 1h02m03s
_prog_elapsed() {
	local s=$1
	if [ "$s" -ge 3600 ]; then
		printf '%dh%02dm%02ds' $((s / 3600)) $(((s % 3600) / 60)) $((s % 60))
	else
		printf '%dm%02ds' $((s / 60)) $((s % 60))
	fi
}

# 清掉正在刷新的那一行（终端模式）
_prog_clear() {
	[ "$_PROG_TTY" = 1 ] && printf '\r\033[K' >&2
	return 0
}

# 阶段总数（只影响显示 [n/total]）
stage_total() { _PROG_TOTAL=${1:-0}; }

# stage "名字" [序号]
stage() {
	local name=$1 n=${2:-}
	_prog_clear
	if [ "$_PROG_T0" != 0 ]; then
		printf '    \033[2m（上一阶段 %ss）\033[0m\n' "$((SECONDS - _PROG_T0))" >&2
	fi
	_PROG_T0=$SECONDS
	_PROG_NAME=$name
	if [ -n "$n" ]; then
		_PROG_IDX=$n
		printf '\n\033[1;35m[%s/%s]\033[0m \033[1m%s\033[0m\n' \
			"$n" "$_PROG_TOTAL" "$name" >&2
	else
		_PROG_IDX=$((_PROG_IDX + 1))
		printf '\n\033[1;35m[%s%s]\033[0m \033[1m%s\033[0m\n' \
			"$_PROG_IDX" "${_PROG_TOTAL:+/$_PROG_TOTAL}" "$name" >&2
	fi
	# 给心跳子 shell 用（它看不到这里更新过的变量）；时间是 epoch，和 tick 的 now 同源
	printf '%s|%s|%s|%s\n' "$_PROG_IDX" "$_PROG_TOTAL" "$name" "$(date +%s)" \
		> "$_PROG_FILE" 2>/dev/null || true
}

# 一行进度：⏳ 12m05s [2/11 装包] 431 个包 · 负载 3.2 · 可用 7.9G
_prog_line() {
	local now el msg hint load avail st
	# 当前阶段以文件为准（子 shell 里的变量是 beat_start 那一刻的快照）
	if [ -r "$_PROG_FILE" ]; then
		IFS='|' read -r st_idx st_total st_name st_t0 < "$_PROG_FILE" 2>/dev/null || true
		[ -n "${st_name:-}" ] && { _PROG_IDX=$st_idx; _PROG_TOTAL=$st_total; _PROG_NAME=$st_name; _PROG_T0=$st_t0; }
	fi
	now=$(date +%s)
	el=$((now - PROGRESS_EPOCH))
	msg="$( [ $((now % 6)) -lt 3 ] && echo '⏳' || echo '⌛' ) $(_prog_elapsed "$el")"
	if [ -n "${_BEAT_DESC:-}" ]; then
		msg="$msg ${_BEAT_DESC}"
	fi
	if [ -n "${_PROG_NAME:-}" ] && [ "${_PROG_IDX:-0}" -gt 0 ] 2>/dev/null; then
		if [ "${_PROG_TOTAL:-0}" -gt 0 ] 2>/dev/null; then
			msg="$msg ［${_PROG_IDX}/${_PROG_TOTAL} ${_PROG_NAME} $((now - _PROG_T0))s］"
		else
			msg="$msg ［${_PROG_NAME} $((now - _PROG_T0))s］"
		fi
	fi
	if [ -n "${_BEAT_HINT:-}" ]; then
		hint=$(eval "$_BEAT_HINT" 2>/dev/null | head -1)
		[ -n "$hint" ] && msg="$msg · $hint"
	fi
	load=$(cut -d' ' -f1-3 /proc/loadavg 2>/dev/null)
	avail=$(awk '/^MemAvailable:/{printf "%.1fG", $2/1048576}' /proc/meminfo 2>/dev/null)
	[ -n "$load" ] && msg="$msg · 负载 $load"
	[ -n "$avail" ] && msg="$msg · 可用 $avail"
	if [ "$_PROG_TTY" = 1 ]; then
		printf '\r\033[K\033[2m   %s\033[0m' "$msg" >&2
	else
		printf '    \033[2m%s\033[0m\n' "$msg" >&2
	fi
}

# beat_start "描述" ["提示片段"] [步长]：后台每 PROGRESS_BEAT_SEC 秒刷新一次
# 步长 N = 每 N 个 tick 才输出一行（外层包住整个 arm64 容器时用 5，
# 否则它和容器内那层 3 秒一行的心跳会把日志刷成两倍）。
beat_start() {
	_BEAT_DESC=${1:-}
	_BEAT_HINT=${2:-}
	local stride=${3:-1}
	_BEAT_T0=$SECONDS
	(
		local iv=$PROGRESS_BEAT_SEC n=0
		[ "$iv" -ge 1 ] 2>/dev/null || iv=3
		while :; do
			sleep "$iv" || exit 0
			n=$((n + 1))
			[ $((n % stride)) -eq 0 ] || continue
			_prog_line
		done
	) &
	_BEAT_PID=$!
}

# beat_stop：停心跳并报告本段耗时
beat_stop() {
	if [ -n "$_BEAT_PID" ]; then
		kill "$_BEAT_PID" 2>/dev/null || true
		wait "$_BEAT_PID" 2>/dev/null || true
		_BEAT_PID=
	fi
	_prog_clear
	if [ -n "$_BEAT_DESC" ]; then
		printf '    \033[1;32m✓\033[0m %s（%ss）\n' "$_BEAT_DESC" \
			"$((SECONDS - _BEAT_T0))" >&2
		_BEAT_DESC=
		_BEAT_HINT=
	fi
	return 0
}

progress_summary() {
	_prog_clear
	printf '\n\033[1;32m==>\033[0m 构建结束，总耗时 %dm%02ds\n' \
		$(( (SECONDS - PROGRESS_T0) / 60 )) $(( (SECONDS - PROGRESS_T0) % 60 )) >&2
}

# 便捷封装：with_beat "描述" 命令…（失败时不因 set -e 提前退出，返回原退出码）
with_beat() {
	local desc=$1
	shift
	beat_start "$desc"
	"$@"
	local rc=$?
	beat_stop
	return $rc
}
