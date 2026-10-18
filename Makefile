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

.PHONY: help all deps sources prepare kernel modules initramfs bootimg rootfs image \
        status check test spflash clean distclean

help:
	@printf '\n%s\n\n' "plant-gemini-pda-linux - mainline Linux + Arch Linux ARM for the Gemini PDA"
	@printf '  %-12s %s\n' \
	  "deps"      "check host dependencies (clang/lld, cpio, bsdtar, docker, ...)" \
	  "sources"   "clone/pin the mainline kernel source" \
	  "prepare"   "apply Gemini DTS + kernel patches and generate .config" \
	  "kernel"    "build Image.gz, dtbs and modules" \
	  "modules"   "build the out-of-tree gemini_simplefb module" \
	  "initramfs" "build the busybox initramfs (rootfs discovery + rescue shell)" \
	  "bootimg"   "package Image.gz + padded DTB + initramfs into gemini-boot.img" \
	  "rootfs"    "build the Arch Linux ARM rootfs and gemini-rootfs.img" \
	  "image"     "assemble boot.img, rootfs image, SD card image and checksums" \
	  "all"       "everything above" \
	  "status"    "show versions, source revisions and built artifacts" \
	  "test"      "boot the kernel + rootfs in QEMU (requires docker)" \
	  "plan"      "inspect a scatter file: SCATTER=/path/to/scatter.txt plan" \
	  "spflash"   "build the ready-to-flash SP Flash Tool ZIP (3 GiB rootfs)" \
	  "clean"     "remove build output (keeps sources and toolchain)" \
	  "distclean" "remove build output, sources and toolchain"
	@printf '\n'

all: deps sources prepare kernel modules initramfs bootimg rootfs image
	@$(MAKE) --no-print-directory status

deps:
	@bash scripts/00-deps.sh

sources:
	@bash scripts/10-sources.sh

prepare: sources
	@bash scripts/20-prepare-kernel.sh

kernel: prepare
	@bash scripts/30-build-kernel.sh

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

clean:
	rm -rf out .toolchain/bc* 
	@echo "removed out/ (and cached bc package)"

distclean: clean
	rm -rf sources .toolchain
	@echo "removed sources/ and .toolchain/"
