#!/bin/sh
# Give the two Gemini USB gadget NICs permanent static addresses through
# NetworkManager, so the 10.15.19.82 / 10.15.20.83 addresses survive every
# device reboot / USB re-plug without running anything by hand.
#
#   sudo tools/nm-gadget-addresses.sh
#
# Both units advertise the same gadget MAC (42:00:15:19:82:00), so the profiles
# are keyed on the *interface name* instead: NetworkManager derives
# enp0s20f0u<port> from the USB port.
#
# 2026-11-05: every gadget port now gets BOTH host addresses (10.15.19.1/24 for
# A, 10.15.20.1/24 for B) instead of mapping port 5 -> A and port 1 -> B.  The
# two devices are frequently plugged into whichever port is free, and a wrong
# guess silently breaks ssh/flashing (the host keeps 10.15.20.1 while A answers
# only on 10.15.19.82, and the flash script then cannot reboot it).
# Nothing else is touched: the profiles get never-default=yes, so they never
# compete with WiFi for the default route (netconsole/rpmsg only need the link).
set -eu

[ "$(id -u)" -eq 0 ] || { echo "run as root: sudo $0" >&2; exit 1; }
command -v nmcli >/dev/null || { echo "NetworkManager (nmcli) not found" >&2; exit 1; }

changed=0
nmcli -t -f NAME,DEVICE connection show | while IFS=: read -r name dev; do
	case "$dev" in
	enp0s20f0u*) ;;
	*) continue ;;
	esac
	# Both addresses on every gadget port, so A or B can live in any port.
	addr="10.15.19.1/24,10.15.20.1/24"
	printf '%s (%s) -> %s\n' "$name" "$dev" "$addr"
	nmcli connection modify "$name" \
		ipv4.method manual \
		ipv4.addresses "$addr" \
		ipv4.gateway "" \
		ipv4.never-default yes \
		ipv4.may-fail no \
		ipv6.method disabled \
		connection.autoconnect yes
	nmcli connection up "$name" >/dev/null
done

echo "done; current gadget addresses:"
ip -br addr show | grep -E '^enp0s20f0u' || true
