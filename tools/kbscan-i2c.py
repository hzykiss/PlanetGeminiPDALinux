#!/usr/bin/env python3
"""Scan the Gemini's 8x7 keyboard matrix from userspace, over i2c.

Written to answer "why is Fn+M dead while Fn+L works": the kernel's
matrix-keypad driver is configured with `drive-inactive-cols`, which drives the
not-yet-selected columns push-pull HIGH.  Two keys pressed in the SAME matrix
row then short a LOW-driven column to a HIGH-driven one, the row reads high and
the second key is never reported.  This tool scans with the inactive columns
left HIGH-Z instead, and with that every same-row chord works.

Usage (as root, on the device):

    # stop the kernel driver so it does not fight us for the columns
    echo keyboard-matrix > /sys/bus/platform/drivers/matrix-keypad/unbind
    ./kbscan-i2c.py [seconds]          # prints "(none)" and every change
    # ...press keys, then put the driver back:
    echo keyboard-matrix > /sys/bus/platform/drivers/matrix-keypad/bind

While the driver is unbound the desktop gets no keyboard input at all, so keep
these runs short.  The aw9523 input device is at i2c bus 6 / address 0x5b (the
DTS says i2c5, the kernel numbers it 6); I2C_SLAVE_FORCE is needed because the
aw9523-pinctrl driver holds the address.

Reading the output: each line lists the keys currently down, e.g.
    "LEFTMETA M"    -> the Fn+M chord, both keys detected (good)
    "LEFTMETA"      -> only Fn, M was swallowed (what drive-inactive-cols did)
The key names come from the board DTS `linux,keymap`; the table below is that
DTS extracted (row, col) -> key, so it stays valid as long as the DTS does.
"""

import fcntl
import os
import sys
import time

I2C_BUS = "/dev/i2c-6"          # &i2c5 in the DTS
I2C_ADDR = 0x5B                 # aw9523
I2C_SLAVE_FORCE = 0x0706

# aw9523 registers
REG_IN0 = 0x00                  # port 0 input state  (matrix rows)
REG_OUT1 = 0x03                 # port 1 output state (matrix columns)
REG_CFG0 = 0x04                 # port 0 direction, bit=1 -> input
REG_CFG1 = 0x05                 # port 1 direction, bit=1 -> input (= high-Z)
REG_INTR0 = 0x06
REG_INTR1 = 0x07
REG_ID = 0x10
REG_GCR = 0x11

ROWS, COLS = 8, 7

# BOARD_DTS_KEYMAP_BEGIN (patches/dts/mt6797-gemini-pda-linux-gemini.dts)
KEYMAP = {
    (0, 0): "1", (0, 1): "2", (0, 2): "3", (0, 3): "4", (0, 4): "5",
    (0, 5): "6", (0, 6): "7",
    (1, 0): "U", (1, 1): "W", (1, 2): "Y", (1, 3): "T", (1, 4): "E",
    (1, 5): "Q", (1, 6): "R",
    (2, 0): "S", (2, 1): "D", (2, 2): "TAB", (2, 3): "F", (2, 4): "G",
    (2, 5): "A", (2, 6): "H",
    (3, 0): "Z", (3, 1): "C", (3, 2): "N", (3, 3): "X", (3, 4): "V",
    (3, 5): "B", (3, 6): "LEFTSHIFT",
    (4, 0): "COMMA", (4, 1): "LEFTALT", (4, 2): "M", (4, 3): "LEFTMETA",
    (4, 4): "SPACE", (4, 5): "DOT", (4, 6): "LEFTCTRL",
    (5, 0): "APOSTROPHE", (5, 1): "LEFT", (5, 2): "DOWN", (5, 3): "RIGHTSHIFT",
    (5, 4): "UP", (5, 5): "RIGHT", (5, 6): "L",
    (6, 0): "8", (6, 1): "9", (6, 2): "BACKSPACE", (6, 3): "P", (6, 4): "O",
    (6, 5): "ENTER", (6, 6): "0",
    (7, 0): "J", (7, 1): "K", (7, 2): "I", (7, 3): "ESC", (7, 4): "ESC",
    (7, 5): "ESC", (7, 6): "ESC",
}
# BOARD_DTS_KEYMAP_END


def main():
    seconds = float(sys.argv[1]) if len(sys.argv) > 1 else 120.0

    fd = os.open(I2C_BUS, os.O_RDWR)
    fcntl.ioctl(fd, I2C_SLAVE_FORCE, I2C_ADDR)

    def wr(reg, val):
        os.write(fd, bytes([reg, val]))

    def rd(reg):
        os.write(fd, bytes([reg]))
        return os.read(fd, 1)[0]

    wr(REG_GCR, 0x00)            # both ports in GPIO mode
    wr(REG_INTR0, 0xFF)          # no interrupts, we poll
    wr(REG_INTR1, 0xFF)
    wr(REG_CFG0, 0xFF)           # rows: inputs
    wr(REG_CFG1, 0xFF)           # columns: inputs = high-Z
    wr(0x02, 0xFF)
    wr(REG_OUT1, 0xFF)
    time.sleep(0.05)

    chip, idle = rd(REG_ID), rd(REG_IN0)
    print("chip=0x%02x idle_rows=0x%02x (inactive columns HIGH-Z)"
          % (chip, idle), flush=True)
    if chip != 0x23:
        print("unexpected chip id - is the keyboard flex connected?", flush=True)

    def scan():
        down = []
        for col in range(COLS):
            wr(REG_CFG1, 0xFF & ~(1 << col))   # this column becomes an output
            wr(REG_OUT1, 0xFF & ~(1 << col))   # ... driven LOW
            state = rd(REG_IN0)                # rows: cleared bit = pressed
            wr(REG_CFG1, 0xFF)                 # back to high-Z right away
            for row in range(ROWS):
                if not (state >> row) & 1:
                    down.append(KEYMAP.get((row, col), "r%dc%d" % (row, col)))
        return down

    t0 = time.time()
    last = None
    beat = 0.0
    while time.time() - t0 < seconds:
        down = scan()
        if down != last:
            print("%6.2f %s" % (time.time() - t0, " ".join(down) or "(none)"),
                  flush=True)
            last = down
        if time.time() - beat > 30:
            beat = time.time()
            print("%6.2f alive" % (time.time() - t0), flush=True)
        time.sleep(0.05)


if __name__ == "__main__":
    main()
