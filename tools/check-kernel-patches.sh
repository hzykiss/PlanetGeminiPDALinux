#!/usr/bin/env bash
#
# 检查 patches/ 是否完整覆盖了 sources/linux-gemini 里的本地改动。
#
# 做法（唯一被验证过的可靠办法）：
#   1. 找出我们改过的文件：tarball 里所有文件都是 epoch 时间戳（1970），
#      所以 mtime 晚于 1980 的必然是本地动过的（实测 48 个）。
#   2. 按 GEMINI_KERNEL_SHA 从 raw.githubusercontent 逐个取回这些文件的
#      **上游原始版本**（浅克隆这个 mega-repo 会超时；codeload 下载会被截断）。
#   3. 把这些原始文件放进临时树，按 scripts/20-prepare-kernel-gemini.sh 里
#      的顺序打补丁（patches/kernel/*），最后把权威板级 DTS
#      patches/dts/mt6797-gemini-pda-linux-gemini.dts 覆盖上去。
#   4. 逐文件与 sources/linux-gemini 比对，任何不一致都说明有改动没进补丁，
#      或者补丁本身漂移了（打在了错误位置）。
#
# 用法：tools/check-kernel-patches.sh [-v]
#   退出码 0 = 完全可复现；非 0 = 有不一致（会列出文件和首个差异行）。

set -uo pipefail

PROJECT_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$PROJECT_ROOT"

LINUX_DIR=${LINUX_DIR:-sources/linux-gemini}
WORK=${WORK:-/tmp/kcheck}
PREPARE=scripts/20-prepare-kernel-gemini.sh
AUTH_DTS=patches/dts/mt6797-gemini-pda-linux-gemini.dts
DTS_PATH=arch/arm64/boot/dts/mediatek/mt6797-gemini-pda.dts
VERBOSE=0
[ "${1:-}" = "-v" ] && VERBOSE=1

# shellcheck source=/dev/null
. ./config.env
: "${GEMINI_KERNEL_SHA:?config.env 缺 GEMINI_KERNEL_SHA}"
: "${GEMINI_KERNEL_REPO:?config.env 缺 GEMINI_KERNEL_REPO}"

# github.com/<owner>/<repo> -> raw.githubusercontent.com/<owner>/<repo>/<sha>
RAW_BASE=$(printf '%s\n' "$GEMINI_KERNEL_REPO" |
	sed -E 's#^https?://github\.com/#https://raw.githubusercontent.com/#; s#\.git$##')
RAW_BASE="$RAW_BASE/$GEMINI_KERNEL_SHA"

[ -d "$LINUX_DIR" ] || { echo "找不到 $LINUX_DIR" >&2; exit 1; }

rm -rf "$WORK"
mkdir -p "$WORK/raw" "$WORK/tree"

echo "==> 收集本地改过的文件（mtime 晚于 1980）"
mapfile -t TOUCHED < <(find "$LINUX_DIR" -type f -newermt @315532800 | sed "s#^$LINUX_DIR/##" | sort)
echo "    ${#TOUCHED[@]} 个文件"

echo "==> 取回上游原始版本（有缓存）"
missing_upstream=()
for f in "${TOUCHED[@]}"; do
	dst="$WORK/raw/$f"
	[ -s "$dst" ] && continue
	mkdir -p "$(dirname "$dst")"
	code=000
	for attempt in 1 2 3; do
		code=$(curl -sS -o "$dst.tmp" -w '%{http_code}' --max-time 60 "$RAW_BASE/$f" 2>/dev/null || echo 000)
		[ "$code" = 200 ] || [ "$code" = 404 ] && break
		sleep $((attempt * 2))
	done
	if [ "$code" = 200 ]; then
		mv "$dst.tmp" "$dst"
	elif [ "$code" = 404 ]; then
		# 404 = 这个文件是补丁新建的，上游本来没有；用空文件当基线
		rm -f "$dst.tmp"; : > "$dst"
		missing_upstream+=("$f")
	else
		rm -f "$dst.tmp"
		echo "!! $f 取回失败（http $code）" >&2
		exit 2
	fi
done
[ ${#missing_upstream[@]} -gt 0 ] && echo "    上游不存在的（补丁新建）：${missing_upstream[*]}"

echo "==> 搭一棵临时树并打补丁"
for f in "${TOUCHED[@]}"; do
	mkdir -p "$WORK/tree/$(dirname "$f")"
	cp "$WORK/raw/$f" "$WORK/tree/$f"
done

# 只取 prepare 脚本里真正应用的补丁，顺序一致很重要（后一个依赖前一个的上下文）
mapfile -t PATCHES < <(grep -oE 'patches/kernel/[0-9]{4}-[A-Za-z0-9._-]+\.patch' "$PREPARE")
echo "    补丁 ${#PATCHES[@]} 个"
applied=0
skipped=0
dts_only=0
failed=0
for p in "${PATCHES[@]}"; do
	[ -f "$p" ] || { echo "    !! 列表里的补丁不存在：$p"; continue; }
	if patch -p1 -N --forward --batch -s --fuzz=2 -d "$WORK/tree" <"$p" >/dev/null 2>&1; then
		applied=$((applied + 1))
	else
		# 已经在树里（只可能发生在多补丁叠加时），用反向 dry-run 确认
		if patch -p1 -R --forward --batch -s --dry-run -d "$WORK/tree" <"$p" >/dev/null 2>&1; then
			skipped=$((skipped + 1))
		elif # 只改板级 DTS 的补丁失败是预期的：这棵树里那份 DTS 是旧快照，
		     # 最后会被 patches/dts/ 里的权威版本整体覆盖
		     [ "$(grep -c '^+++ b/' "$p")" = \
		       "$(grep '^+++ b/' "$p" | grep -c "$DTS_PATH")" ]; then
			dts_only=$((dts_only + 1))
		else
			echo "    !! 应用失败：$p"
			failed=1
		fi
	fi
done
echo "    成功 $applied 个，跳过（已存在）$skipped 个，只改板级 DTS、由权威 DTS 取代 $dts_only 个"

echo "==> 覆盖权威板级 DTS"
if [ -f "$AUTH_DTS" ]; then
	mkdir -p "$WORK/tree/$(dirname "$DTS_PATH")"
	cp "$AUTH_DTS" "$WORK/tree/$DTS_PATH"
else
	echo "    !! 缺 $AUTH_DTS"
fi

echo "==> 与 $LINUX_DIR 逐文件比对"
bad=0
for f in "${TOUCHED[@]}"; do
	if ! cmp -s "$WORK/tree/$f" "$LINUX_DIR/$f"; then
		bad=$((bad + 1))
		echo "    差异：$f"
		[ "$VERBOSE" = 1 ] && diff -u "$WORK/tree/$f" "$LINUX_DIR/$f" | head -8
	fi
done
if [ "$failed" != 0 ]; then
	echo "==> 有补丁应用失败（见上），补丁集本身需要修" >&2
	exit 1
fi
if [ "$bad" = 0 ]; then
	echo "==> OK：${#TOUCHED[@]} 个文件全部一致，补丁集 + 权威 DTS 完整可复现"
	exit 0
fi
echo "==> 有 $bad 个文件不一致：说明有本地改动没进补丁，或补丁上下文已漂移" >&2
exit 1
