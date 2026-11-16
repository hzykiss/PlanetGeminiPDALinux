#!/usr/bin/env bash
# Fetch/pin the linux-gemini tree used for WiFi / DRM / USB / keyboard.
source "$(dirname "$0")/lib.sh"
ensure_dirs
need_cmd git

# 2026-11-16 起 sources/linux-gemini 是本地移植树（v7.3.4 + Gemini 支持），
# 它的 HEAD 是移植提交而不是上游提交：origin 不是 linux-gemini 上游时一律不动，
# 否则 checkout 会把所有移植工作丢掉。
if [ -d "$GEMINI_LINUX_DIR/.git" ] && \
   [ "$(git -C "$GEMINI_LINUX_DIR" remote get-url origin 2>/dev/null || echo -)" != "$GEMINI_KERNEL_REPO" ]; then
	log "linux-gemini: 本地移植树 $(git -C "$GEMINI_LINUX_DIR" rev-parse --short=12 HEAD)（基准 ${GEMINI_KERNEL_BASE:-?}），保持原样"
elif [ -d "$GEMINI_LINUX_DIR/.git" ]; then
	have="$(git -C "$GEMINI_LINUX_DIR" rev-parse HEAD)"
	if [ "$have" = "$GEMINI_KERNEL_SHA" ]; then
		log "linux-gemini source already at $have"
	else
		log "linux-gemini source at $have, fetching $GEMINI_KERNEL_SHA"
		git -C "$GEMINI_LINUX_DIR" fetch --depth=1 origin "$GEMINI_KERNEL_SHA"
		git -C "$GEMINI_LINUX_DIR" checkout -f FETCH_HEAD
	fi
elif [ -f "$GEMINI_LINUX_DIR/Makefile" ]; then
	log "using existing $GEMINI_LINUX_DIR (not a git checkout)"
else
	log "cloning linux-gemini from $GEMINI_KERNEL_REPO"
	rm -rf "$GEMINI_LINUX_DIR"
	mkdir -p "$(dirname "$GEMINI_LINUX_DIR")"
	git clone --depth=1 --branch "$GEMINI_KERNEL_REF" "$GEMINI_KERNEL_REPO" "$GEMINI_LINUX_DIR"
	if [ "$(git -C "$GEMINI_LINUX_DIR" rev-parse HEAD)" != "$GEMINI_KERNEL_SHA" ]; then
		git -C "$GEMINI_LINUX_DIR" fetch --depth=1 origin "$GEMINI_KERNEL_SHA"
		git -C "$GEMINI_LINUX_DIR" checkout -f FETCH_HEAD
	fi
fi

if [ -d "$GEMINI_LINUX_DIR/.git" ]; then
	log "linux-gemini source: $(git -C "$GEMINI_LINUX_DIR" rev-parse HEAD)"
else
	log "linux-gemini source: existing tree at $GEMINI_LINUX_DIR (no .git)"
fi
