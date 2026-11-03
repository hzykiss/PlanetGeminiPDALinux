#!/usr/bin/env bash
# Regenerate patches/lk/*.patch from a working gemini-lk checkout.
#
#   tools/lk-regen-patches.sh [LK_DIR]          # default ~/src/gemini-lk-full
#
# Only needed when you change the LK sources themselves; normal builds use the
# patches as they are (scripts/90-build-gemini-lk.sh applies them to a fresh
# clone).  Two patches are produced:
#
#   0001-build-with-modern-gcc.patch  makefile + mmc_core.[ch]
#   0002-gemini-boot-menu.patch       mt_boot.c, rules.mk, gemini_menu.c,
#                                     gemini_kbd.c, gemini_kbd.h
#
# New files are emitted as /dev/null diffs by hand because they are untracked in
# the checkout, which is also why the generators below cannot simply use
# `git diff` for them.
set -euo pipefail

LK_DIR="${1:-$HOME/src/gemini-lk-full}"
[ -d "$LK_DIR/.git" ] || { echo "$LK_DIR is not a gemini-lk checkout" >&2; exit 1; }
OUT="$(cd "$(dirname "$0")/.." && pwd)/patches/lk"
mkdir -p "$OUT"

python3 - "$LK_DIR" "$OUT" <<'PY'
import os, subprocess, sys

lk_dir, out = sys.argv[1], sys.argv[2]

def git(*args):
    return subprocess.run(["git", "-C", lk_dir, *args], capture_output=True,
                          text=True, check=True).stdout

def newfile(rel):
    lines = open(os.path.join(lk_dir, rel)).read().splitlines()
    out_lines = ["diff --git a/%s b/%s" % (rel, rel), "new file mode 100644",
                 "--- /dev/null", "+++ b/%s" % rel,
                 "@@ -0,0 +1,%d @@" % len(lines)]
    out_lines += ["+" + l for l in lines]
    return "\n".join(out_lines) + "\n"

BUILD_FILES = ["lk/makefile", "lk/platform/mt6797/mmc_core.c",
               "lk/platform/mt6797/include/platform/mmc_core.h"]
MENU_TRACKED = ["lk/app/mt_boot/mt_boot.c", "lk/app/mt_boot/rules.mk",
                "lk/kernel/main.c", "lk/platform/mt6797/platform.c"]
MENU_NEW = ["lk/app/mt_boot/gemini_menu.c", "lk/app/mt_boot/gemini_kbd.c",
            "lk/app/mt_boot/gemini_kbd.h"]

HDR1 = """From 0000000000000000000000000000000000000000 Mon Sep 17 00:00:00 2001
Subject: [PATCH 1/2] build this 2018 LK tree with a modern GCC

arm-none-eabi-gcc 16 turns the implicit declarations and implicit ints of the
2018 sources into hard errors, and GCC 10+ defaults to -fno-common, which makes
every global defined in a header collide at link time.  Patch the makefile to
restore the old dialect (-fcommon, -Wno-error=...), and fix the two real type
problems in mmc_core: mmc_set_write_protect/mmc_set_boot_wp/mmc_set_user_wp are
declared with u32 partition ids but defined with a Region argument, and the boot
/wp helpers have no prototype at all.

"""

HDR2 = """From 0000000000000000000000000000000000000000 Mon Sep 17 00:00:00 2001
Subject: [PATCH 2/2] app/mt_boot: Gemini boot menu, driven by the keyboard and the
 power key

The vendor LK already loads a kernel from boot, boot2, boot3 or recovery, but it
picks one with volume keys that the Gemini does not have.  Two input sources are
added here:

  * gemini_kbd.c reads the keyboard straight off the AW9523 GPIO expander on
    I2C5 (0x5b): P0 are the eight matrix rows (inputs with the board pull-ups),
    P1 the seven columns (outputs, one driven low at a time), which is the same
    scan gpio-matrix-keypad performs in the kernel.  The key table is copied
    from the board DTS.  Initialisation is allowed to fail - wrong pinmux, a
    gated I2C clock, a missing pull-up - in which case the menu simply says so
    and the power key still works.
  * the MT6351 PMIC power key, the only key the SoC itself sees: tap moves the
    selection, a >= 1.2 s hold boots it (the PMIC only force-resets after 11 s).

Menu behaviour: a 3 s countdown boots the highlighted entry, any key opens the
menu, up/down (or a tap) moves, enter/esc/space or a digit boots, and 20 s of
inactivity boots the highlighted entry so the device cannot get stuck there.

Choosing boot/boot2/boot3 sets g_gemini_boot_part, which mt_boot.c now uses
instead of the hardcoded "boot" (and instead of the vendor volume-key test),
which is what makes triple boot possible.

"""

p1 = HDR1 + git("diff", "--", *BUILD_FILES)
open(os.path.join(out, "0001-build-with-modern-gcc.patch"), "w").write(p1)

p2 = HDR2
for f in MENU_NEW:
    p2 += newfile(f)
p2 += git("diff", "--", *MENU_TRACKED)
open(os.path.join(out, "0002-gemini-boot-menu.patch"), "w").write(p2)

for name, text in (("0001-build-with-modern-gcc.patch", p1),
                   ("0002-gemini-boot-menu.patch", p2)):
    print("%-34s %4d lines" % (name, len(text.splitlines())))
PY
