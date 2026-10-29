#!/usr/bin/env python3
"""Receive netconsole datagrams from the Gemini PDA and print them readably.

The Arch image enables CONFIG_NETCONSOLE_EXTENDED_LOG, so every packet looks
like the /dev/kmsg extended format (see linux-gemini kernel/printk/printk.c,
info_print_ext_header()):

    <facility<<3|level>,<seq>,<ts_usec>,<c|->[,caller=Cn|Tn];<text>

This tool strips that header, adds a host timestamp, reports sequence gaps
(netconsole happily drops messages when the link or the host is slow) and
appends everything to a log file.

Typical use on the host, before powering the device on:

    sudo ip addr replace 10.15.19.1/24 dev <A-usb-nic>
    sudo ip addr replace 10.15.20.1/24 dev <B-usb-nic>
    sudo ip link set <A-usb-nic> up
    sudo ip link set <B-usb-nic> up
    make netconsole                     # or: python3 tools/netconsole-listen.py

Options:
    --port 6666        UDP port to listen on (device sends to 6666)
    --bind 0.0.0.0     address to bind
    --out FILE         append log here (default logs/netconsole-<ts>.log)
    --raw              do not strip the extended header
    --no-check         skip the host-IP sanity check
    --selftest         inject three fake packets to verify the listener
"""

from __future__ import annotations

import argparse
import datetime as dt
import os
import socket
import subprocess
import sys
import threading
import time

HOST_IPS = ("10.15.19.1", "10.15.20.1")
DEVICE_LABELS = {
    "10.15.19.82": "A",
    "10.15.20.83": "B",
}

LEVELS = "01234567"  # emergency .. debug


def parse_packet(payload: bytes):
    """Split an extended-format packet. Returns (fields|None, text_bytes)."""
    semi = payload.find(b";")
    if semi < 0 or semi > 160:
        return None, payload
    head = payload[:semi].split(b",")
    if len(head) < 4:
        return None, payload
    try:
        level = int(head[0])
        seq = int(head[1])
        ts_usec = int(head[2])
    except ValueError:
        return None, payload
    return (level, seq, ts_usec, head[3:]), payload[semi + 1:]


def unescape(raw: bytes) -> str:
    """Undo printk's \\xNN escaping of non-printable characters."""
    out = bytearray()
    i = 0
    n = len(raw)
    while i < n:
        if raw[i : i + 1] == b"\\" and raw[i + 1 : i + 2] == b"x" and i + 3 < n:
            try:
                out.append(int(raw[i + 2 : i + 4], 16))
                i += 4
                continue
            except ValueError:
                pass
        out.append(raw[i])
        i += 1
    return out.decode("utf-8", "replace")


def peer_label(peer) -> str:
    ip = peer[0]
    name = DEVICE_LABELS.get(ip)
    return f"{name}/{ip}" if name else ip


def host_interfaces():
    try:
        res = subprocess.run(
            ["ip", "-br", "addr", "show"], capture_output=True, text=True, timeout=5
        )
    except (OSError, subprocess.SubprocessError):
        return []
    return [ln for ln in res.stdout.splitlines() if ln.strip()]


def check_host(port: int) -> None:
    lines = host_interfaces()
    have = [ip for ip in HOST_IPS if any(f"{ip}/" in ln for ln in lines)]
    if have:
        return
    print(
        "[warn] no local interface has a Gemini host address; the devices send to\n"
        f"       {HOST_IPS[0]}:{port} (A) and {HOST_IPS[1]}:{port} (B).  Run, for each\n"
        "       gadget interface (MAC 42:00:15:19:82:00):\n"
        f"         sudo ip addr replace {HOST_IPS[0]}/24 dev <A-usb-nic>\n"
        f"         sudo ip addr replace {HOST_IPS[1]}/24 dev <B-usb-nic>\n"
        "         sudo ip link set <A-usb-nic> up\n"
        "         sudo ip link set <B-usb-nic> up\n"
        "       A is the unit on USB port 1-5, B on port 1-1 with the default cabling;\n"
        "       the listener receives both source addresses on the same UDP port.\n",
        file=sys.stderr,
    )
    if not lines:
        print("[warn] `ip` is not usable here; skipping interface listing", file=sys.stderr)


def selftest_sender(bind_addr: str, port: int) -> None:
    time.sleep(0.4)
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    target = "127.0.0.1" if bind_addr in ("0.0.0.0", "::") else bind_addr
    for i in range(1, 4):
        body = f"[selftest] netconsole listener works (packet {i}/3)\n".encode()
        header = f"6,{i},{(i * 1000000):d},-;".encode()
        sock.sendto(header + body, (target, port))
        time.sleep(0.2)
    sock.close()


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--port", type=int, default=6666)
    ap.add_argument("--bind", default="0.0.0.0")
    ap.add_argument("--out", default=None)
    ap.add_argument("--raw", action="store_true")
    ap.add_argument("--no-check", action="store_true")
    ap.add_argument("--selftest", action="store_true")
    args = ap.parse_args()

    stamp = dt.datetime.now().strftime("%Y%m%d-%H%M%S")
    out_path = args.out or os.path.join("logs", f"netconsole-{stamp}.log")
    os.makedirs(os.path.dirname(out_path) or ".", exist_ok=True)
    out = open(out_path, "a", buffering=1, encoding="utf-8", errors="replace")

    if not args.no_check:
        check_host(args.port)

    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    try:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 8 << 20)
    except OSError:
        pass
    sock.bind((args.bind, args.port))

    banner = f"# netconsole listening on {args.bind}:{args.port}, log={out_path}"
    print(banner, flush=True)
    out.write(banner + "\n")

    if args.selftest:
        threading.Thread(target=selftest_sender, args=(args.bind, args.port), daemon=True).start()

    received = 0
    selftest_seen = 0
    last_seq = {}
    drops = {}
    try:
        while True:
            payload, peer = sock.recvfrom(65535)
            received += 1
            now = dt.datetime.now().strftime("%H:%M:%S.%f")[:-3]
            fields, text = (None, payload) if args.raw else parse_packet(payload)
            tag = peer_label(peer)

            if fields is None:
                line = f"{now} [{tag}] {unescape(text).rstrip()}"
            else:
                level, seq, ts_usec, extra = fields
                mark = ""
                previous = last_seq.get(peer)
                if previous is not None and seq > previous + 1:
                    gap = seq - previous - 1
                    drops[peer] = drops.get(peer, 0) + gap
                    mark = f" [+{gap} dropped]"
                last_seq[peer] = max(seq, previous or 0)
                frag = ""
                if any(f.startswith(b"ncfrag=") for f in extra):
                    frag = " [fragmented]"
                kern = ts_usec / 1_000_000
                level_ch = LEVELS[level & 7] if (level & 7) < 8 else "?"
                body = unescape(text).rstrip()
                first, *rest = body.split("\n")
                line = f"{now} [{tag}] [{kern:9.6f}] <{level_ch}>{mark}{frag} {first}"
                # the initramfs hands the whole boot log over as one UDP stream
                for extra in rest:
                    line += "\n" + extra

            print(line, flush=True)
            out.write(line + "\n")

            if args.selftest and "[selftest]" in line:
                selftest_seen += 1
                if selftest_seen >= 3:
                    print("# selftest ok: listener receives UDP; Ctrl-C to stop", flush=True)
                    return 0
    except KeyboardInterrupt:
        pass
    finally:
        gap_text = sum(drops.values())
        summary = f"# received {received} packets, seq gaps {gap_text}, log={out_path}"
        print(summary, flush=True)
        out.write(summary + "\n")
        out.close()
        sock.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
