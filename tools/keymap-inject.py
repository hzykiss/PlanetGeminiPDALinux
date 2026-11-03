#!/usr/bin/env python3
"""Inject key sequences through a *virtual* keyboard (runs on the device, root).

Used to verify keyd/XKB behaviour without touching the real hardware: keyd grabs
our uinput device (its config has ``[ids] *``) exactly like it grabs the matrix
keyboard, so ``keyd monitor`` shows what the real keyboard would produce.

    python3 keymap-inject.py meta+1 meta+7 meta+u a

Each argument is one key combination (``+`` separated key names from
/usr/include/linux/input-event-codes.h, lowercase without the KEY_ prefix); the
keys are pressed together, held briefly, then released in reverse order.

    timeout 20 keyd monitor > /tmp/mon.log &      # watch it happen
    python3 keymap-inject.py meta+1 meta+shift+1
"""
import fcntl
import os
import re
import struct
import sys
import time

UI_SET_EVBIT = 0x40045564
UI_SET_KEYBIT = 0x40045565
UI_DEV_CREATE = 0x5501
UI_DEV_DESTROY = 0x5502
EV_SYN, EV_KEY = 0, 1

EVENT = "@llHHi" if struct.calcsize("@l") == 8 else "@iiHHi"

# how long the keys stay pressed; override for hold/tap tests
HOLD = float(os.environ.get("HOLD", "0.05"))

CODES = {}
_hdr = "/usr/include/linux/input-event-codes.h"
if os.path.exists(_hdr):
    for _line in open(_hdr):
        # the header puts trailing comments on some lines, e.g.
        # "#define KEY_POWER 116 /* SC System Power Down */"
        m = re.match(r"#define\s+KEY_([A-Z0-9_]+)\s+(\d+)", _line)
        if m:
            CODES[m.group(1).lower()] = int(m.group(2))

ALIASES = {
    "meta": "leftmeta", "super": "leftmeta", "win": "leftmeta",
    "shift": "leftshift", "ctrl": "leftctrl", "control": "leftctrl",
    "alt": "leftalt", "escape": "esc", "del": "delete", "bs": "backspace",
    "enter": "enter", "return": "enter", "space": "space",
}


def keycode(name: str) -> int:
    name = ALIASES.get(name, name)
    if name in CODES:
        return CODES[name]
    raise SystemExit(f"unknown key name: {name!r}")


def emit(fd, etype: int, code: int, value: int) -> None:
    os.write(fd, struct.pack(EVENT, 0, 0, etype, code, value))
    os.write(fd, struct.pack(EVENT, 0, 0, EV_SYN, 0, 0))


def main() -> int:
    specs = [[keycode(k) for k in arg.split("+")] for arg in sys.argv[1:]]
    if not specs:
        print(__doc__)
        return 2

    fd = os.open("/dev/uinput", os.O_WRONLY | os.O_NONBLOCK)
    fcntl.ioctl(fd, UI_SET_EVBIT, EV_KEY)
    fcntl.ioctl(fd, UI_SET_EVBIT, EV_SYN)
    for code in range(0, 256):
        try:
            fcntl.ioctl(fd, UI_SET_KEYBIT, code)
        except OSError:
            pass
    name = b"keymap-inject" + b"\0" * (80 - len("keymap-inject"))
    # struct uinput_user_dev: name[80], input_id(4*u16), ff_effects_max,
    # absmax[64], absmin[64], absfuzz[64], absflat[64]
    user_dev = name + struct.pack("@HHHH", 0x03, 0x1234, 0x5678, 1) + \
        struct.pack("@I", 0) + b"\0" * (64 * 4 * 4)
    os.write(fd, user_dev)
    fcntl.ioctl(fd, UI_DEV_CREATE)
    time.sleep(0.7)                    # let udev/keyd notice the new device

    for spec in specs:
        for code in spec:
            emit(fd, EV_KEY, code, 1)
        # HOLD=<seconds> keeps the keys down that long (to test keyd's
        # timeout()/overload() hold-versus-tap actions), default 0.05 s.
        time.sleep(HOLD)
        for code in reversed(spec):
            emit(fd, EV_KEY, code, 0)
        time.sleep(0.12)
        print("sent " + "+".join(f"{c}" for c in spec), flush=True)

    time.sleep(0.3)
    fcntl.ioctl(fd, UI_DEV_DESTROY)
    os.close(fd)
    return 0


if __name__ == "__main__":
    sys.exit(main())
