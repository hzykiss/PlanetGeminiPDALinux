#!/bin/sh
# Configure the host-side USB gadget interfaces for Gemini netconsole.
#
# Both Gemini units present the same gadget MAC (42:00:15:19:82:00), so the
# host must give them distinct /24s.  The initramfs picks the device address
# from the eMMC serial:
#
#   A (0x22da8f3a)  usb0 10.15.19.82/24  -> host 10.15.19.1
#   B (0x5b3ff93b)  usb0 10.15.20.83/24  -> host 10.15.20.1
#
# The default cabling puts A on USB port 1-5 (enp0s20f0u5*) and B on port 1-1
# (enp0s20f0u1*).  If the cables are swapped, the two subnets simply swap too;
# the listener still receives both and labels them by source IP.
#
# Run as root:  sudo tools/netconsole-host-setup.sh
#               sudo tools/netconsole-host-setup.sh --wait   (used by udev)
#
# --wait keeps polling for up to 30 s: udev fires on the "add" event, when the
# gadget interface is still DOWN, so gemini-gadget-net.service needs the delay.
set -eu

if [ "$(id -u)" -ne 0 ]; then
	echo "run as root: sudo $0" >&2
	exit 1
fi

wait_secs=0
[ "${1:-}" = "--wait" ] && wait_secs=30
i=0
while :; do
	set -- $(ip -br link | awk '$2=="UP" && $3=="42:00:15:19:82:00" {print $1}')
	[ "$#" -gt 0 ] && break
	[ "$wait_secs" -eq 0 ] && break
	[ "$i" -ge "$wait_secs" ] && break
	i=$((i + 1))
	sleep 1
done
if [ "$#" -eq 0 ]; then
	echo "no USB gadget interface with MAC 42:00:15:19:82:00" >&2
	echo "is the device connected and usb0 up?" >&2
	exit 1
fi

# Sort by USB port number so the mapping is stable (port 5 = A, port 1 = B).
for iface in "$@"; do
	port=$(printf '%s\n' "$iface" | sed -n 's/.*u\([0-9][0-9]*\).*/\1/p')
	[ -n "$port" ] || port=0
	printf '%s %s\n' "$port" "$iface"
done | sort -n | while read -r port iface; do
	case "$port" in
	5) ip=$(printf '10.15.19.1') ;;
	1) ip=$(printf '10.15.20.1') ;;
	*) ip= ;;
	esac
	if [ -z "$ip" ]; then
		# Unknown port: keep the first unassigned address.
		if ip -4 addr show | grep -q '10\.15\.19\.1/'; then
			ip=10.15.20.1
		else
			ip=10.15.19.1
		fi
	fi
	ip addr replace "$ip/24" dev "$iface"
	ip link set "$iface" up
	echo "$iface (USB port $port) -> $ip/24"
done

echo
echo "host addresses configured; start the listener with:"
echo "  python3 tools/netconsole-listen.py"
