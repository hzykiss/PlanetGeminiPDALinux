#!/usr/bin/env bash
# Install zsh + powerlevel10k + a Nerd Font + fastfetch into the Kali rootfs.
#
#   GEMINI_SHELL_EXTRAS=1 ./scripts/69-shell-extras.sh
#   POWERLEVEL10K_COMMIT=<sha> ./scripts/69-shell-extras.sh
#
# Why a script and not just apt: the theme is cloned at a pinned commit (the
# upstream tree has no usable release tarball) and Kali's own repositories are
# only reachable from inside the rootfs, so this runs apt in an arm64 Kali
# container with docker + qemu-user binfmt, exactly like 65/66 do.
#
# The Kali user is `kali` and its login shell is already zsh, so - unlike the
# Arch images - nothing has to be copied to ~/.zprofile: the desktop launch line
# lives there already (see 64-build-kali-image.sh).
source "$(dirname "$0")/lib.sh"

KALI_DIR="${KALI_DIR:-$PROJECT_ROOT/out-kali}"
KALI_ROOT="${KALI_ROOT:-$KALI_DIR/rootfs}"
SRC="${POWERLEVEL10K_SRC:-$CACHE_DIR/powerlevel10k}"
REPO="${POWERLEVEL10K_REPO:-https://github.com/romkatv/powerlevel10k}"
# pinned: the theme renders correctly with this revision and the lean config
COMMIT="${POWERLEVEL10K_COMMIT:-d05a1b00f9a61f9578bf9dc19b8451942dde8734}"
IMAGE="${KALI_BAKE_IMAGE:-kalilinux/kali-rolling}"
SHELLDIR="$PROJECT_ROOT/rootfs/desktop-configs/shell"

# docker wants absolute bind-mount sources
SRC="$(realpath -m "$SRC")"
KALI_ROOT="$(realpath -m "$KALI_ROOT")"

[ -d "$KALI_ROOT/usr" ] || die "no Kali rootfs at $KALI_ROOT"
[ -f "$SHELLDIR/zshrc" ] || die "missing $SHELLDIR/zshrc"
command -v docker >/dev/null 2>&1 || die "docker is required"

if [ ! -d "$SRC/.git" ]; then
	log "cloning $REPO"
	mkdir -p "$(dirname "$SRC")"
	git clone -q "$REPO" "$SRC" || die "clone failed"
fi
git -C "$SRC" fetch -q origin || die "fetch failed"
git -C "$SRC" checkout -q "$COMMIT" 2>/dev/null || die "cannot check out $COMMIT"
log "source: $SRC @ $(git -C "$SRC" rev-parse --short HEAD)"

log "installing zsh/powerlevel10k/fastfetch into $KALI_ROOT"
docker run --rm --privileged --platform linux/arm64 \
	-e DEBIAN_FRONTEND=noninteractive \
	-v "$SRC:/src" -v "$SHELLDIR:/shell:ro" -v "$KALI_ROOT:/kali" "$IMAGE" /bin/bash -c '
set -e
mount -t proc proc /kali/proc
mount --rbind /dev /kali/dev
mount --rbind /sys /kali/sys
cp /etc/resolv.conf /kali/etc/resolv.conf
trap "umount -R /kali/proc /kali/dev /kali/sys 2>/dev/null || true" EXIT

chroot /kali /bin/bash -c "
	export DEBIAN_FRONTEND=noninteractive LC_ALL=C.UTF-8
	apt-get update -qq
	apt-get install -y --no-install-recommends zsh fastfetch || \
		apt-get install -y --no-install-recommends zsh
	# The Nerd Font is what makes the powerlevel10k glyphs render; without it
	# every icon is a box, but the shell still works.
	apt-get install -y --no-install-recommends fonts-meslo-nerd 2>/dev/null || \
		echo \"note: no fonts-meslo-nerd package; install a Meslo Nerd Font by hand\"
	apt-get clean
	rm -rf /var/lib/apt/lists/* /var/cache/apt/archives/*.deb
"
# the theme itself comes from the host clone (Kali has no git by default and the
# rootfs should not carry a checkout either)
rm -rf /kali/usr/share/zsh-theme-powerlevel10k
install -d /kali/usr/share/zsh-theme-powerlevel10k
cp -a /src/. /kali/usr/share/zsh-theme-powerlevel10k/
rm -rf /kali/usr/share/zsh-theme-powerlevel10k/.git
install -m644 /kali/usr/share/zsh-theme-powerlevel10k/config/p10k-lean.zsh \
	/kali/home/kali/.p10k.zsh
install -m644 /shell/zshrc /kali/home/kali/.zshrc
chroot /kali /bin/bash -c "
	usermod -s /usr/bin/zsh kali 2>/dev/null || true
	chown kali:kali /home/kali/.zshrc /home/kali/.p10k.zsh
"
'
log "shell extras installed for user kali (login shell: zsh)"
