#!/usr/bin/env bash
# Archive the built system images into ./images/ with a manifest.
#
# Every build overwrites out-gemini/gemini-rootfs.img (and out-kali/gemini-kali.img),
# and a rebuild costs 20-40 minutes, so keep the usable images around:
#
#   ./scripts/67-archive-images.sh              # link what exists
#   ./scripts/67-archive-images.sh --copy       # copy instead of hardlink
#   ./scripts/67-archive-images.sh --verify     # re-check the architves' sha256
#
# Images are hardlinked when possible (same filesystem) so archiving costs no
# space; a later rebuild unlinks the build path and the archive keeps the old
# inode.  images/ is in .gitignore - only docs/IMAGES.md is committed.
source "$(dirname "$0")/lib.sh"

ARCHIVE_DIR="${ARCHIVE_DIR:-$PROJECT_ROOT/images}"
STAMP="${STAMP:-$(date +%Y%m%d-%H%M)}"
mode=link
case "${1:-}" in
--copy) mode=copy ;;
--verify) mode=verify ;;
--help | -h) sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
esac

mkdir -p "$ARCHIVE_DIR"

if [ "$mode" = verify ]; then
	[ -f "$ARCHIVE_DIR/SHA256SUMS" ] || die "no $ARCHIVE_DIR/SHA256SUMS"
	( cd "$ARCHIVE_DIR" && sha256sum -c SHA256SUMS )
	exit $?
fi

# name:flavour -> candidate source paths (out-gemini is the Arch tree, out-kali the Kali one)
archive_one() {
	local src="$1" name="$2"
	[ -f "$src" ] || return 1
	local dst="$ARCHIVE_DIR/$name-$STAMP.img"
	if [ -e "$dst" ]; then
		log "already archived: $(basename "$dst") (set STAMP=... to keep another one)"
		return 0
	fi
	if [ "$mode" = copy ]; then
		cp --sparse=always "$src" "$dst"
	else
		ln "$src" "$dst" 2>/dev/null || cp --sparse=always "$src" "$dst"
	fi
	log "archived $(basename "$src") -> $(basename "$dst") ($(du -h "$dst" | cut -f1))"
}

archived=0
for f in "$OUT_DIR"/gemini-rootfs*.img "$PROJECT_ROOT"/out-gemini/gemini-rootfs*.img; do
	[ -f "$f" ] || continue
	name=$(basename "$f" .img)                      # gemini-rootfs-<flavour>
	archive_one "$f" "$name" && archived=$((archived + 1))
done
archive_one "$PROJECT_ROOT/out-kali/gemini-kali.img" "gemini-kali" && archived=$((archived + 1))

# checksums for everything in the archive
( cd "$ARCHIVE_DIR" && sha256sum ./*.img > SHA256SUMS.tmp && mv SHA256SUMS.tmp SHA256SUMS )
log "archived $archived image(s); manifest:"
# do not parse ls: its column layout depends on the locale
for f in "$ARCHIVE_DIR"/*.img; do
	[ -f "$f" ] || continue
	printf '  %-6s %s\n' "$(du -h "$f" | cut -f1)" "$(basename "$f")"
done
log "verify with: ./scripts/67-archive-images.sh --verify"
