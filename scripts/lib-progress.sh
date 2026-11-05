#!/usr/bin/env bash
# lib-progress.sh -- 构建进度输出（被 scripts/lib.sh 和 60-rootfs-inner.sh 引用）
#
# 为什么需要：整份镜像构建跑在 qemu 里的 arm64 容器中，一个 pacman 阶段就能
# 静默十几分钟。控制台只看到"卡住"，没法判断是在下载、在装包，还是早就死了。
# 这里给出三件事：
#   stage "名字"      每个阶段一行（带序号、上一阶段耗时）
#   beat_start/stop   长任务期间每 10 s 打一行心跳（已用秒数）
#   progress_summary  结束时的总耗时
#
# 心跳是一个后台子 shell（sleep 10 循环），被 kill 掉即止；它不会影响前台命令
# 的退出码、标准输入和信号语义，所以可以安全地包住 pacman/chroot/mke2fs。

PROGRESS_T0=${PROGRESS_T0:-$SECONDS}
_PROG_IDX=0
_PROG_TOTAL=0
_PROG_T0=0
_BEAT_PID=
_BEAT_DESC=
_BEAT_T0=0
_BEAT_N=0

# 阶段总数（只影响显示 [n/total]）
stage_total() { _PROG_TOTAL=${1:-0}; }

# stage "名字" [序号]
stage() {
	local name=$1 n=${2:-}
	if [ "$_PROG_T0" != 0 ]; then
		printf '    \033[2m（上一阶段 %ss）\033[0m\n' "$((SECONDS - _PROG_T0))" >&2
	fi
	_PROG_T0=$SECONDS
	if [ -n "$n" ]; then
		printf '\n\033[1;35m[%s/%s]\033[0m \033[1m%s\033[0m\n' \
			"$n" "$_PROG_TOTAL" "$name" >&2
		_PROG_IDX=$n
	else
		_PROG_IDX=$((_PROG_IDX + 1))
		printf '\n\033[1;35m[%s%s]\033[0m \033[1m%s\033[0m\n' \
			"$_PROG_IDX" "${_PROG_TOTAL:+/$_PROG_TOTAL}" "$name" >&2
	fi
}

# beat_start "描述"：后台每 10 s 打一次"已用 Ns"
beat_start() {
	_BEAT_DESC=$1
	_BEAT_T0=$SECONDS
	_BEAT_N=0
	(
		while :; do
			sleep 10 || exit 0
			_BEAT_N=$((_BEAT_N + 1))
			printf '    \033[2m… %s（已用 %ss）\033[0m\n' \
				"$_BEAT_DESC" "$((SECONDS - _BEAT_T0))" >&2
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
	if [ -n "$_BEAT_DESC" ]; then
		printf '    \033[1;32m✓\033[0m %s（%ss）\n' "$_BEAT_DESC" \
			"$((SECONDS - _BEAT_T0))" >&2
		_BEAT_DESC=
	fi
}

progress_summary() {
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
