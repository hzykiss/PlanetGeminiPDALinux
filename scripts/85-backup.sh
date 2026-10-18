#!/usr/bin/env bash
# Back up the Gemini's boot-related partitions before flashing anything.
#
# Two options are printed:
#   1. a shell snippet to run *on the Gemini* from a rooted Android or
#      from an existing Gemian/Arch installation;
#   2. the SP Flash Tool readback procedure for a full eMMC dump.
source "$(dirname "$0")/lib.sh"

cat <<'EOF'
===========================================================================
 READ THIS BEFORE FLASHING
===========================================================================

A full eMMC backup is strongly recommended.  There is no way to recover a
wiped NVRAM/modem partition from this project.

1) Quick backup from a rooted Android or an existing Linux installation
-----------------------------------------------------------------------
Run the following *on the Gemini* (needs root):

  su -c '
    mkdir -p /sdcard/gemini-backup
    for p in boot recovery boot2 boot3 lk preloader nvram nvdata nvcfg \
             protect1 protect2 persist persistbak; do
      d=/dev/disk/by-partlabel/$p
      [ -e "$d" ] && dd if="$d" of=/sdcard/gemini-backup/$p.img bs=4M
    done
    sync
  '

Then copy /sdcard/gemini-backup to your PC.

2) Full eMMC readback with SP Flash Tool (Windows/Linux, download mode)
-----------------------------------------------------------------------
  * Use a scatter file from a Gemini firmware release that matches your
    partition layout.
  * Readback tab: dump EMMC_BOOT_1 (0x0 - 0x40000) and EMMC_USER
    (0x0 - end of eMMC) to ROM_0/ROM_1.
  * Use WwR_MTK to split the dump into flashable partition images.

Official references:
  https://github.com/gemian/gemian/wiki/Flashing
  https://forum.hovatek.com/thread-21970.html

3) What this project writes
-----------------------------------------------------------------------
  gemini-boot.img      -> 'boot' or 'recovery' partition (Android boot img)
  gemini-rootfs.img    -> an ext4 partition / SD card (label GEMINIROOT)
  gemini-sdcard.img    -> whole SD card (MBR + ext4 partition)

The kernel does not modify any Android partition by itself.  The only
persistent change is the boot image you choose to flash.
EOF
