#!/usr/bin/env bash
# Fetch/pin the mainline kernel source tree.
source "$(dirname "$0")/lib.sh"
ensure_dirs
need_cmd git

if [ -d "$LINUX_DIR/.git" ]; then
	have="$(git -C "$LINUX_DIR" rev-parse HEAD)"
	if [ "$have" = "$KERNEL_REF" ] || [ "$have" = "$KERNEL_SHA" ]; then
		log "kernel source already at $have"
	else
		log "kernel source at $have, fetching $KERNEL_REF"
		if git -C "$LINUX_DIR" fetch --depth=1 origin "$KERNEL_REF"; then
			git -C "$LINUX_DIR" checkout -f FETCH_HEAD
		else
			die "cannot fetch $KERNEL_REF (try 'make distclean' and re-run)"
		fi
	fi
else
	log "cloning mainline Linux from $KERNEL_REPO"
	rm -rf "$LINUX_DIR"
	mkdir -p "$(dirname "$LINUX_DIR")"

	if [[ "$KERNEL_REF" =~ ^[0-9a-f]{40}$ ]]; then
		git clone --depth=1 --branch master "$KERNEL_REPO" "$LINUX_DIR"
		if [ "$(git -C "$LINUX_DIR" rev-parse HEAD)" != "$KERNEL_REF" ]; then
			# A pinned commit that is not the branch tip.
			git -C "$LINUX_DIR" fetch --depth=1 origin "$KERNEL_REF"
			git -C "$LINUX_DIR" checkout -f FETCH_HEAD
		fi
	else
		git clone --depth=1 --branch "$KERNEL_REF" "$KERNEL_REPO" "$LINUX_DIR"
	fi
fi

cd "$LINUX_DIR"
rev="$(git rev-parse HEAD)"
ver="$(make -s kernelversion 2>/dev/null || true)"
cd "$PROJECT_ROOT"

log "kernel source: $rev ($ver)"
printf '%s\n' "$rev" > "$OUT_DIR/kernel-revision.txt"
