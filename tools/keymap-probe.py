#!/usr/bin/env python3
"""Capture exactly N key presses from the Gemini keyboard matrix (runs on the device).

Unlike tools/keymap-learn.sh (fixed time window + evtest text parsing) this stops
by itself after N presses and reports the raw MSC_SCAN / keycode pairs, so a
capture can be split into per-row batches and a mis-press is obvious from the
count instead of silently shifting the whole layout.

    python3 keymap-probe.py 12 300 [25]     # 12 presses, 300 s window, 25 s idle stop
    KEYBOARD_DEV=/dev/input/event2 ...      # override the device

It also stops after 25 s without a press (once at least one was seen), so a key
that turns out to be dead does not hold the device grabbed until the timeout:
instead the count comes back short and the missing key is obvious.

The device is grabbed (EVIOCGRAB) while capturing, so the presses do not leak
into the running desktop session.

Output: one line per press, ``idx=1 scan=8 code=22 KEY_U``.
"""
import fcntl
import os
import select
import struct
import sys
import time

DEV = os.environ.get("KEYBOARD_DEV", "/dev/input/event2")
EVIOCGRAB = 0x40044590

# struct input_event: struct timeval + __u16 type + __u16 code + __s32 value
_FMT = "@llHHi" if struct.calcsize("@l") == 8 else "@iiHHi"
_SZ = struct.calcsize(_FMT)

EV_SYN, EV_KEY, EV_MSC = 0, 1, 4
MSC_SCAN = 4


def keyname(code: int) -> str:
    try:
        with open("/usr/include/linux/input-event-codes.h") as fh:
            for line in fh:
                if line.startswith("#define KEY_") and line.split()[2] == str(code):
                    return line.split()[1]
    except OSError:
        pass
    return f"KEY_{code}"


def main() -> int:
    n = int(sys.argv[1]) if len(sys.argv) > 1 else 1
    window = float(sys.argv[2]) if len(sys.argv) > 2 else 300.0
    idle = float(sys.argv[3]) if len(sys.argv) > 3 else 25.0
    fd = os.open(DEV, os.O_RDONLY)
    grabbed = False
    try:
        fcntl.ioctl(fd, EVIOCGRAB, 1)
        grabbed = True
    except OSError as exc:
        print(f"warn: cannot grab {DEV}: {exc}", file=sys.stderr)
    print(f"capture {n} presses on {DEV} (grab={grabbed}, {window:.0f}s)",
          flush=True)

    scan = None
    got = 0
    now = time.time()
    deadline = now + window
    last = now
    while got < n:
        now = time.time()
        left = (min(deadline, last + idle) if got else deadline) - now
        if left <= 0:
            why = "TIMEOUT" if now >= deadline else "IDLE"
            print(f"{why} after {got}/{n} presses", file=sys.stderr)
            break
        if not select.select([fd], [], [], min(left, 0.5))[0]:
            continue
        data = os.read(fd, _SZ * 64)
        for off in range(0, len(data) - _SZ + 1, _SZ):
            _, _, etype, code, value = struct.unpack_from(_FMT, data, off)
            if etype == EV_MSC and code == MSC_SCAN:
                scan = value
            elif etype == EV_KEY and value == 1:
                got += 1
                last = time.time()
                print(f"idx={got} scan={scan} code={code} {keyname(code)}",
                      flush=True)
                scan = None
    if grabbed:
        try:
            fcntl.ioctl(fd, EVIOCGRAB, 0)
        except OSError:
            pass
    os.close(fd)
    return 0 if got == n else 1


if __name__ == "__main__":
    sys.exit(main())
