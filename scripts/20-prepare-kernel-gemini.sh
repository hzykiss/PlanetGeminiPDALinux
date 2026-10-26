#!/usr/bin/env bash
# Prepare the linux-gemini 7.2.9 kernel for the Arch Linux ARM build.
# Unlike 20-prepare-kernel.sh this does not apply mainline patches or install
# patches/dts: the linux-gemini tree already contains the Gemini DTS, WiFi,
# DRM, USB gadget and the rest of the hardware support validated on NixOS.
source "$(dirname "$0")/lib.sh"
ensure_dirs
require_kernel_source
install_bc_if_needed

NETCONSOLE_PATCH="$PROJECT_ROOT/patches/kernel/0001-netconsole-move-outside-net-core.patch"
if [ -f "$NETCONSOLE_PATCH" ]; then
	chmod u+w "$LINUX_DIR/drivers/net/Kconfig" 2>/dev/null || true
	if patch -p1 -N --forward --dry-run -d "$LINUX_DIR" < "$NETCONSOLE_PATCH" >/dev/null 2>&1; then
		log "applying NETCONSOLE Kconfig placement patch"
		patch -p1 -N --forward -d "$LINUX_DIR" < "$NETCONSOLE_PATCH"
	else
		log "NETCONSOLE Kconfig patch already applied or not needed"
	fi
fi

log "generating linux-gemini kernel configuration"
make -s -C "$LINUX_DIR" ARCH=arm64 LLVM=1 O="$PWD/$KERNEL_OUT" gemini_defconfig </dev/null
"$LINUX_DIR/scripts/kconfig/merge_config.sh" -m -O "$PWD/$KERNEL_OUT" \
	"$PWD/$KERNEL_OUT/.config" \
	"$PROJECT_ROOT/patches/config/gemini-arch-linux-gemini.fragment" >/dev/null
make -s -C "$LINUX_DIR" ARCH=arm64 LLVM=1 O="$PWD/$KERNEL_OUT" olddefconfig </dev/null

f="$KERNEL_OUT/.config"
for opt in CONFIG_ARCH_MEDIATEK=y CONFIG_MMC_MTK=y CONFIG_MTK_PMIC_WRAP=y \
	   CONFIG_PINCTRL_MT6797=y CONFIG_SERIAL_8250_MT6577=y \
	   CONFIG_CFG80211=y CONFIG_MAC80211=y CONFIG_MTK_MT6797_WIFI=m \
	   CONFIG_MTK_MT6797_WIFI_RADIO=y CONFIG_MT6797_WIFI_AHB_HIF=m \
	   CONFIG_CMDLINE_FORCE=y; do
	if ! grep -qx "$opt" "$f"; then
		die "expected $opt in $f (Kconfig symbol changed?)"
	fi
done
if grep -qx 'CONFIG_CMDLINE_EXTEND=y' "$f"; then
	die "CONFIG_CMDLINE_EXTEND is still enabled; Arch cmdline would be appended"
fi

log "kernel configuration ready: $f"
