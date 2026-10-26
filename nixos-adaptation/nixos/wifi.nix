# Minimal MT6797 WiFi bring-up for the Gemini x25/x27 image.
# The kernel already provides cfg80211/mac80211 and mt6797-wifi; this module
# supplies the vendor WMT/WIFI firmware, loads the two modules in order, and
# lets NetworkManager own wlan0.  SSH is already enabled by the mainline
# configuration and is reachable once wlan0 gets a lease.
{ pkgs, lib, geminiConnectivityKernel, geminiConnectivityFirmware, ... }:
let
  firmwareBundle = pkgs.symlinkJoin {
    name = "gemini-wifi-firmware";
    paths = [ geminiConnectivityFirmware pkgs.wireless-regdb ];
  };
  start = pkgs.writeShellScript "gemini-wifi-start" ''
    set -eu
    export PATH=${lib.makeBinPath [pkgs.coreutils pkgs.gnugrep pkgs.kmod pkgs.iproute2]}:$PATH
    firmware=${firmwareBundle}/lib/firmware
    test -r "$firmware/WMT_SOC.cfg"
    test -r "$firmware/WIFI_RAM_CODE_6797"
    echo "$firmware" > /sys/module/firmware_class/parameters/path
    modprobe -d ${geminiConnectivityKernel} mt6797-btif-pio-platform
    modprobe -d ${geminiConnectivityKernel} mt6797-wifi
    mkdir -p /run/gemini-wifi
    for attempt in $(${pkgs.coreutils}/bin/seq 1 30); do
      set -- /sys/bus/platform/devices/180f0000.wifi/net/*
      if [ "$#" -eq 1 ] && [ -d "$1" ]; then
        interface=$(basename "$1")
        ip link set dev "$interface" up
        printf '%s\n' "$interface" > /run/gemini-wifi/interface
        echo "wifi=ready interface=$interface"
        exit 0
      fi
      sleep 1
    done
    echo "wifi=no-netdev" >&2
    exit 1
  '';
in {
  # Udev must not load these before the ordered firmware service.
  boot.blacklistedKernelModules = [
    "mt6797-consys"
    "mt6797-btif-pio-platform"
    "mt6797-wifi"
  ];

  systemd.services.gemini-wifi = {
    description = "Start Gemini MT6797 WiFi firmware and netdev";
    wantedBy = [ "multi-user.target" ];
    after = [ "systemd-udevd.service" ];
    before = [ "NetworkManager.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      Restart = "no";
      TimeoutStartSec = "120s";
      UMask = "0077";
      ExecStart = start;
    };
  };

  # Do not make NetworkManager/boot depend on WiFi succeeding.  The USB gadget
  # SSH path must remain usable if the radio fails.
  systemd.services.NetworkManager = {
    after = [ "gemini-wifi.service" ];
    wants = [ "gemini-wifi.service" ];
  };

  networking.networkmanager = {
    enable = true;
    dhcp = "internal";
    unmanaged = [ "interface-name:usb0" ];
    wifi.scanRandMacAddress = false;
    settings.keyfile.path = "/persist/NetworkManager/system-connections";
  };
  networking.modemmanager.enable = true;
  networking.dhcpcd.enable = false;

  # The baseline self-accept gate runs after these managers when
  # networking.networkmanager is enabled.
  systemd.services.gemini-baseline-self-accept = {
    after = [ "NetworkManager.service" "ModemManager.service" ];
    requires = [ "NetworkManager.service" "ModemManager.service" ];
  };
}
