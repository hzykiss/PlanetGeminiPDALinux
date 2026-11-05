#!/usr/bin/env bash
# backup-all.sh — 刷机前把设备上的分区整份备份到主机（默认跳过 57.5G 的 linux 根分区）
#
# 用法：
#   tools/android-capture/backup-all.sh <ip> [--include-linux]
#
# 产物：$OUT_DIR/backup-<ip>-<时间戳>/<分区名>.img  + manifest.txt（含 md5、大小）
# 说明：只读 dd，不改设备。root 分区 (57.5G) 需要 --include-linux 才会备份，
#       而它本来就有整包镜像（out-gemini/*.zip），所以默认跳过。
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
OUT_DIR="${OUT_DIR:-$PROJECT_ROOT/out-gemini}"
DEVICE_PASSWORD="${DEVICE_PASSWORD:-gemini}"

die() { echo "错误: $*" >&2; exit 1; }
log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }

HOST="${1:-}"; shift || true
[ -n "$HOST" ] || die "用法: backup-all.sh <ip> [--include-linux]"
INCLUDE_LINUX=0
for a in "$@"; do [ "$a" = "--include-linux" ] && INCLUDE_LINUX=1; done

SSH=(sshpass -p "$DEVICE_PASSWORD" ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=8 "root@$HOST")
"${SSH[@]}" true || die "ssh $HOST 不通（先修路由，见 README）"

DEST="$OUT_DIR/backup-$(echo "$HOST" | tr . _)-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$DEST"
log "备份到 $DEST"

# 分区表快照（lsblk + partlabel 符号链接）
"${SSH[@]}" 'lsblk -o NAME,SIZE,LABEL,PARTLABEL' > "$DEST/lsblk.txt"
"${SSH[@]}" 'for l in /dev/disk/by-partlabel/*; do echo "$(basename $l) $(readlink -f $l)"; done' > "$DEST/partlabel.txt"

: > "$DEST/manifest.txt"
# 逐个分区 dd 回来：用设备端 dd + gzip，主机端 gunzip 落盘
while read -r name dev; do
	[ -n "$name" ] || continue
	case "$name" in
		linux) [ "$INCLUDE_LINUX" = 1 ] || { log "跳过 $name ($dev)"; continue; } ;;
	esac
	log "备份 $name ($dev)"
	if "${SSH[@]}" "dd if=$dev bs=1M 2>/dev/null | gzip -1 | base64" > "$DEST/$name.b64"; then
		base64 -d "$DEST/$name.b64" 2>/dev/null | gunzip > "$DEST/$name.img" 2>/dev/null || true
		size=$(stat -c%s "$DEST/$name.img" 2>/dev/null || echo 0)
		if [ "$size" -gt 0 ]; then
			md5=$(md5sum "$DEST/$name.img" | cut -d' ' -f1)
			devmd5=$("${SSH[@]}" "head -c $size $dev | md5sum" 2>/dev/null | cut -d' ' -f1)
			if [ "$md5" = "$devmd5" ]; then state=OK; else state="MD5_MISMATCH(dev=$devmd5)"; fi
			printf '%s %s %s %s\n' "$name" "$size" "$md5" "$state" >> "$DEST/manifest.txt"
			log "  -> $size 字节, $state"
		else
			printf '%s 0 FAIL %s\n' "$name" "$dev" >> "$DEST/manifest.txt"
			log "  -> 失败"
		fi
		rm -f "$DEST/$name.b64"
	else
		log "  -> 读取失败，跳过"
	fi
done < "$DEST/partlabel.txt"

log "完成，清单：$DEST/manifest.txt"
