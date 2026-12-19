# plant-gemini-pda-linux
#
# Build a mainline Linux kernel + Arch Linux ARM rootfs for the
# Planet Computers Gemini PDA (MediaTek MT6797 / Helio X27).
#
# Every target is a thin wrapper around scripts/; run them directly if you
# prefer to see exactly what happens.
#
# Quick start:  make deps sources kernel modules initramfs bootimg rootfs image

SHELL := /bin/bash
.DEFAULT_GOAL := help

.PHONY: overlay-push help all deps sources sources-gemini prepare prepare-gemini kernel kernel-gemini modules initramfs bootimg rootfs image \
        prepare-gemini-release kernel-gemini-release initramfs-gemini-release bootimg-gemini-release \
        initramfs-gemini bootimg-gemini rootfs-gemini arch-x25-spflash lk-gemini lk-vanilla lk-a8 lk-a8-exp37 \
        rootfs-kde rootfs-niri rootfs-hyprland rootfs-xfce rootfs-nextkde \
        nextkde-bake niri-bake rootfs-repack arch-x25-spflash-nextkde kali-image \
        netconsole netconsole-host status check test spflash clean clean-images distclean

help:
	@printf '\n%s\n\n' "plant-gemini-pda-linux - mainline Linux + Arch Linux ARM for the Gemini PDA"
	@printf '  %-12s %s\n' \
	  "deps"      "check host dependencies (clang/lld, cpio, bsdtar, docker, ...)" \
	  "sources"   "clone/pin the mainline kernel source" \
	  "sources-gemini" "clone/pin the linux-gemini tree (7.3.5 port, WiFi/DRM/USB)" \
	  "prepare"   "apply Gemini DTS + kernel patches and generate .config" \
	  "kernel"    "build Image.gz, dtbs and modules" \
	  "modules"   "build the out-of-tree gemini_simplefb module" \
	  "initramfs" "build the busybox initramfs (rootfs discovery + rescue shell)" \
	  "bootimg"   "package Image.gz + padded DTB + initramfs into gemini-boot.img" \
	  "rootfs"    "build the Arch Linux ARM rootfs and gemini-rootfs.img" \
	  "rootfs-kde|rootfs-niri|rootfs-hyprland|rootfs-xfce|rootfs-nextkde" "rootfs with that desktop (DESKTOP=...); 默认增量（基线一致时 6 分钟），FULL=1 全量" \
	  "rootfs-repack" "re-pack the existing rootfs tree into gemini-rootfs.img（不再默认压 tar）" \
	  "nextkde-bake" "cross-compile NextKDE into out-gemini/rootfs" \
	  "niri-bake"   "cross-compile patched niri into out-gemini/rootfs and repack" \
	  "image"     "assemble boot.img, rootfs image, SD card image and checksums" \
	  "all"       "everything above" \
	  "status"    "show versions, source revisions and built artifacts" \
	  "test"      "boot the kernel + rootfs in QEMU (requires docker)" \
	  "plan"      "inspect a scatter file: SCATTER=/path/to/scatter.txt plan" \
	  "spflash"   "build the ready-to-flash SP Flash Tool ZIP (3 GiB rootfs) —— 压缩包只在明确要求时打" \
	  "kernel-gemini" "build linux-gemini 7.3.5 (WiFi/DRM/USB) for Arch (KERNEL_LOCALVERSION_SHA=1 → 版本名带提交号)" \
	  "kernel-gemini-release" "同上，但关掉调试设施（FTRACE/DYNAMIC_DEBUG/SLUB_DEBUG/KALLSYMS_ALL），版本名带 -rel" \
	  "bootimg-gemini-release" "出 out-gemini/gemini-boot-release.img（release 内核 + 自己的模块树）" \
	  "arch-x25-spflash" "Arch Linux ARM x25/x27 WiFi/keyboard SP Flash ZIP（可选，很慢）" \
	  "netconsole" "listen on UDP 6666 for the device netconsole (USB gadget)" \
	  "netconsole-host" "assign the host USB-gadget /24s for devices A and B" \
	  "clean-images" "delete built flash packages/images, keep kernel/rootfs trees" \
	  "clean"     "remove build output (keeps sources and toolchain)" \
	  "distclean" "remove build output, sources and toolchain"
	@printf '\n'

all: deps sources prepare kernel modules initramfs bootimg rootfs image
	@$(MAKE) --no-print-directory status

deps:
	@bash scripts/00-deps.sh

sources:
	@bash scripts/10-sources.sh

sources-gemini:
	@bash scripts/10-sources-gemini.sh

prepare: sources
	@bash scripts/20-prepare-kernel.sh

kernel: prepare
	@bash scripts/30-build-kernel.sh

GEMINI_KERNEL_ENV = LINUX_DIR=sources/linux-gemini KERNEL_OUT=out-gemini/kernel OUT_DIR=out-gemini INITRAMFS_DIR=out-gemini/initramfs ROOTFS_DIR=out-gemini/rootfs

prepare-gemini: sources-gemini
	@$(GEMINI_KERNEL_ENV) bash scripts/20-prepare-kernel-gemini.sh

kernel-gemini: prepare-gemini
	@$(GEMINI_KERNEL_ENV) bash scripts/30-build-kernel.sh

GEMINI_ARCH_ENV = $(GEMINI_KERNEL_ENV) CACHE_DIR=out-gemini/cache OVERLAY_DIR=rootfs/overlay-linux-gemini

initramfs-gemini: kernel-gemini
	@$(GEMINI_ARCH_ENV) bash scripts/40-initramfs.sh

bootimg-gemini: initramfs-gemini
	@$(GEMINI_ARCH_ENV) bash scripts/50-bootimg.sh

# U-Boot boot-menu payload (chainloaded by LK from the boot/p22 partition).
# Upstream miromraz/u-boot tree, pinned by commit; only the minimal defect
# fixes in patches/uboot/ are applied — see docs/UBOOT-GEMINI-CN.md.
uboot-gemini:
	@bash scripts/95-build-uboot-gemini.sh

# Release 构建（RELEASE=1）：关掉 FTRACE/DYNAMIC_DEBUG/SLUB_DEBUG/KALLSYMS_ALL
# （见 patches/config/gemini-release.fragment），版本名带 -rel，产物全部在 *-release 目录，
# 与 debug 版共存、可以只换 boot 分区回滚。
GEMINI_RELEASE_ENV = LINUX_DIR=sources/linux-gemini KERNEL_OUT=out-gemini/kernel-release \
	OUT_DIR=out-gemini BOOT_DIR=out-gemini/boot-release CACHE_DIR=out-gemini/cache \
	INITRAMFS_DIR=out-gemini/initramfs-release MODULES_DIR=out-gemini/modules-release \
	ROOTFS_DIR=out-gemini/rootfs RELEASE=1 BOOT_IMG_NAME=gemini-boot-release.img \
	KERNEL_RELEASE_FILE=out-gemini/kernel-version-release.txt

prepare-gemini-release: sources-gemini
	@$(GEMINI_RELEASE_ENV) bash scripts/20-prepare-kernel-gemini.sh

kernel-gemini-release: prepare-gemini-release
	@$(GEMINI_RELEASE_ENV) bash scripts/30-build-kernel.sh

initramfs-gemini-release: kernel-gemini-release
	@$(GEMINI_RELEASE_ENV) bash scripts/40-initramfs.sh

bootimg-gemini-release: initramfs-gemini-release
	@$(GEMINI_RELEASE_ENV) bash scripts/50-bootimg.sh

# The MediaTek bootloader (LK) itself: scripts/90 clones dguidipc/gemini-lk,
# applies patches/lk/*.patch and builds out-gemini/lk.bin (boot menu) or
# out-gemini/lk-vanilla.bin (vendor behaviour).  Flashing it is a separate,
# recoverable-but-scary step: ./scripts/81-spft-flash.sh -p lk out-gemini/lk.bin
lk-gemini:
	@bash scripts/90-build-gemini-lk.sh
lk-vanilla:
	@bash scripts/90-build-gemini-lk.sh --vanilla

# The Android 8 line of the same bootloader -- this is the one that actually boots
# on this hardware (see docs/LK-A8-PORT-CN.md).  scripts/91 clones
# dguidipc/gemini-lk-android8, applies patches/lk-a8/*.patch and builds
# out-gemini/lk-a8.img from target k97v1_64_bsp; --exp37 rebuilds the variant that
# is known to boot Linux.
lk-a8:
	@bash scripts/91-build-gemini-lk-a8.sh
lk-a8-exp37:
	@bash scripts/91-build-gemini-lk-a8.sh --exp37

# Desktop flavours: DESKTOP=<kde|niri|hyprland|xfce|nextkde|none> picks
# scripts/rootfs/desktops/<flavour>.sh (the only file that carries that
# desktop's packages/session/config); scripts/rootfs/build.sh is the shared
# pipeline and scripts/rootfs/lib.sh its helpers.  Every image is 6 GiB.
# Arch images ship zsh + powerlevel10k + Nerd Font icons + fastfetch by default
# (GEMINI_SHELL_EXTRAS=0 opts out; Kali: scripts/69-shell-extras.sh).  WS_THEME=0
# skips WhiteSur.  Every image also ships kernel headers, yay and pi -- see
# docs/BUILD-MANIFEST-CN.md and `make manifest-check`.
#
# 增量构建（~4 分钟）：复用上一次全量构建的包树，只重跑 overlay / 内核模块 / 配置 +
# 打包；不会 pacman -Syu，改了包列表或 desktops/*.sh 会被 .meta 里的 hash 挡下。
#   make rootfs-kde REUSE=1
rootfs-kde:
	@DESKTOP=kde $(MAKE) --no-print-directory rootfs-gemini
rootfs-niri:
	@DESKTOP=niri $(MAKE) --no-print-directory rootfs-gemini
rootfs-hyprland:
	@DESKTOP=hyprland $(MAKE) --no-print-directory rootfs-gemini
# NextKDE（KOS Desktop Shell）：镜像里只装 Plasma/KWin + quickshell 运行环境，
# 源码在主机上交叉编译（clang --target=aarch64 + lld，sysroot 就是 rootfs）
# 后直接进 rootfs，设备侧零编译。
rootfs-nextkde:
	@DESKTOP=nextkde $(MAKE) --no-print-directory rootfs-gemini

# 把 NextKDE 交叉编译进已有的 nextkde rootfs 并重打镜像（约 5–10 分钟）
nextkde-bake:
	@$(GEMINI_ARCH_ENV) bash scripts/61-nextkde-bake.sh

# 把带本地优化的 niri 交叉编译进已有 rootfs 并重打镜像（rootfs-niri 会自动调用 bake；
# 这个入口用于改 patches/niri 后手工重编；无补丁变化时只复用缓存，约 1–2 分钟 pack）
niri-bake:
	@$(GEMINI_ARCH_ENV) bash scripts/61-niri-bake.sh
	@$(GEMINI_ARCH_ENV) bash scripts/71-repack-rootfs.sh

# 核对构建清单（docs/BUILD-MANIFEST-CN.md）与仓库/镜像是否一致
# 加脚本、加单元、加补丁、加软件后先更新清单再跑这个。
manifest-check:
	@bash tools/check-manifest.sh

# 只把 overlay（脚本/单元/配置）的差异推到设备，不重打 6 GB 镜像
#   make overlay-push IP=192.168.88.184            # 推送并重启受影响单元
#   make overlay-push IP=192.168.88.184 DRY=1      # 只看差异
overlay-push:
	@./tools/overlay-push.sh --ip "$(IP)" $(if $(DRY),--dry-run) $(if $(ALL),--all) $(if $(PRUNE),--prune) $(if $(CONFIG),--config)

# 连已构建的 rootfs 树一起核对（内核头、字体、yay、pi、zsh、配置）
manifest-check-rootfs:
	@bash tools/check-manifest.sh --rootfs out-gemini/rootfs

# 只把 out-gemini/rootfs 重打成 ext4 镜像 + tar（rootfs 里改过东西之后用）。
# 2026-11-08 起在原生 x86_64 容器里打包（scripts/72），约 1.5 分钟，且不再需要 sudo。
rootfs-repack:
	@$(GEMINI_ARCH_ENV) bash scripts/71-repack-rootfs.sh

# 完整流程：rootfs + 预编译 + 打包成刷机 zip
arch-x25-spflash-nextkde: rootfs-nextkde nextkde-bake
	@$(GEMINI_ARCH_ENV) DESKTOP=nextkde bash scripts/79-make-arch-x25-spflash.sh
rootfs-xfce:
	@DESKTOP=xfce $(MAKE) --no-print-directory rootfs-gemini

rootfs-gemini: bootimg-gemini
	@$(GEMINI_ARCH_ENV) bash scripts/60-rootfs.sh

arch-x25-spflash: rootfs-gemini
	@$(GEMINI_ARCH_ENV) bash scripts/79-make-arch-x25-spflash.sh

# Kali NetHunter: foreign rootfs (no pacman), same kernel/boot image/modules.
kali-image: bootimg-gemini
	@cat ~/.pi/agent/.secrets/sudo-pass | sudo -S -p '' env $(GEMINI_ARCH_ENV) KALI_IMG_SIZE="$(KALI_IMG_SIZE)" bash scripts/64-build-kali-image.sh

netconsole:
	@python3 tools/netconsole-listen.py

netconsole-host:
	@sudo bash tools/netconsole-host-setup.sh

modules: kernel
	@bash scripts/32-build-modules.sh

initramfs: modules
	@bash scripts/40-initramfs.sh

bootimg: initramfs
	@bash scripts/50-bootimg.sh

rootfs: prepare
	@bash scripts/60-rootfs.sh

image: bootimg rootfs
	@bash scripts/70-assemble.sh

status:
	@bash scripts/99-status.sh

test:
	@bash scripts/90-qemu-test.sh

plan:
	@bash scripts/75-plan-internal.sh "$(SCATTER)"

spflash: bootimg
	@bash scripts/78-make-spflash.sh

check:
	@bash scripts/95-check.sh

# 验证 patches/ + 权威 DTS 能完整重建 sources/linux-gemini（改动是否都进了补丁）。
check-patches:
	@tools/check-kernel-patches.sh

clean:
	rm -rf out .toolchain/bc* 
	@echo "removed out/ (and cached bc package)"

# Flash packages, zips and packaged images only.  Build trees under out/ and
# out-gemini/ (kernel, boot, rootfs, modules, cache) are kept, so the next
# package build does not have to recompile anything.
clean-images:
	rm -f out/*.zip out/*.zip.sha256 out-gemini/*.zip out-gemini/*.zip.sha256
	rm -rf out/spflash-package out/gemini-archlinux-p22-bootfix \
	       out-gemini/archlinux-x25-spflash-package
	rm -f out/gemini-archlinux-p22.img out/gemini-archlinux-p22-bootfix.zip \
	      out/gemini-rootfs-3g.img out/gemini-sdcard.img \
	      out-gemini/gemini-rootfs-3g.img out-gemini/gemini-archlinux-p32-hostkey.img \
	      out-gemini/gemini-rootfs.tar.zst out/gemini-rootfs.tar.zst
	rm -rf out-gemini/p32root
	@echo "removed flash packages/images (build trees untouched)"

distclean: clean
	rm -rf sources .toolchain
	@echo "removed sources/ and .toolchain/"
