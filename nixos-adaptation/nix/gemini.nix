# The normal Gemini system: one maintained kernel and one module composition.
{
  nixpkgs,
  linux-gemini,
  ixoo-kernel,
  u-boot-gemini,
  ...
}: let
  buildSystem = "x86_64-linux";
  targetSystem = "aarch64-linux";
  buildPkgs = import nixpkgs {
    system = buildSystem;
    config.allowUnfree = true;
  };
  crossPkgs = (buildPkgs.pkgsCross.aarch64-multiplatform).extend (final: prev: {
    # Avoid pulling bpftools -> all-target binutils into the cross build.
    # The NixOS system does not need systemd's BPF framework for this image.
    systemd = prev.systemd.override {withLibBPF = false;};
  });
  kernelCompiler = crossPkgs.stdenv.cc;
  mainlineNixosLeaseSelfAcceptToken = "gemini-baseline-lease-v1-4e8e71c5b0c2aa1543c6fb079cc22964d0a7e25b942cb350f7a1e3d69b8c4052";
  userspace = import ./userspace.nix {inherit buildPkgs crossPkgs; ubootSource = u-boot-gemini;};
  inherit
    (userspace)
    gpuUserspace
    desktopUserspace
    desktopProtocolCheck
    desktopKeyboard
    desktopKeyboardProtocolCheck
    ;
  spmFirmware = import ./spm-firmware.nix {inherit buildPkgs;};
  cellularFsRegister = import ./cellular-helper.nix {inherit buildPkgs crossPkgs linux-gemini;};
  kernel = import ./kernel.nix {
    inherit buildPkgs spmFirmware;
    compiler = kernelCompiler;
    source = linux-gemini;
  };
  esim = import ./esim {
    pkgs = system.pkgs;
    buildPkgs = system.pkgs.buildPackages;
  };
  dtb = import ./dtb.nix {inherit buildPkgs kernel;};
  system = nixpkgs.lib.nixosSystem {
    system = buildSystem;
    modules = [
      ../nixos/mainline-configuration.nix
      ../nixos/storage.nix
      ../nixos/power-policy.nix
      ../nixos/boot.nix
      ../nixos/wifi.nix
      ../nixos/console-keyboard.nix
      ({
        config,
        lib,
        pkgs,
        ...
      }: {
        _module.args.geminiBootJournaled = true;
        _module.args.geminiBootKernel = kernel;
        _module.args.geminiBootDtb = dtb;
        _module.args.geminiBootInitrd = image.initramfs;
        _module.args.geminiBootManager = buildPkgs.runCommand "gemini-systemd-bootaa64.efi" {} ''
          cp ${crossPkgs.systemd}/lib/systemd/boot/efi/systemd-bootaa64.efi "$out"
        '';
        _module.args.geminiLeaseSelfAcceptToken = mainlineNixosLeaseSelfAcceptToken;
        _module.args.geminiCellularHelper = cellularFsRegister;
        _module.args.geminiGpuKernel = kernel;
        _module.args.geminiConnectivityKernel = kernel;
        _module.args.geminiConnectivityFirmware = import ./connectivity-firmware.nix {inherit buildPkgs;};
        _module.args.geminiSpmKernel = kernel;
        _module.args.geminiCpufreqKernel = kernel;
        _module.args.geminiSpmFirmware = spmFirmware;
        _module.args.geminiGpuSmoke = gpuUserspace.smoke;
        _module.args.geminiDesktop = desktopUserspace // {protocolCheck = desktopProtocolCheck;};
        _module.args.geminiDesktopKeyboard = {
          inherit (desktopKeyboard) data check;
          protocolCheck = desktopKeyboardProtocolCheck;
        };
        _module.args.geminiEsim = esim;
        systemd.packages = [config.nix.package];
      })
      {
        nixpkgs.overlays = [
          (import ./cross-fixes.nix)
          (final: prev: {
            # Avoid bpftools -> all-target binutils in the cross NixOS build.
            # systemd's BPF framework is disabled above; NetworkManager also
            # lists bpftools as a native build input even though CLAT/BPF is
            # disabled for cross builds (see its `clat` meson option).
            systemd = prev.systemd.override {withLibBPF = false;};
            networkmanager = prev.networkmanager.overrideAttrs (old: {
              # Native (buildPackages) NetworkManager would otherwise enable
              # CLAT because buildPlatform == hostPlatform, which needs
              # bpftools -> all-target binutils. This image does not need CLAT.
              mesonFlags =
                builtins.filter (f: !(prev.lib.hasPrefix "-Dclat=" f)) (old.mesonFlags or [])
                ++ ["-Dclat=false"];
              nativeBuildInputs = builtins.filter
                (p: (p.pname or "") != "bpftools")
                (old.nativeBuildInputs or []);
            });
            # Nix builds here run as root (sandbox = false), but the build
            # process lacks CAP_FSETID, so polkit's post-install chmod 4755
            # fails. NixOS uses the /run/wrappers setuid wrappers anyway, so
            # skip the in-package setuid bits just like a nixbld build does.
            polkit = prev.polkit.overrideAttrs (old: {
              postPatch = (old.postPatch or "") + ''
                substituteInPlace meson_post_install.py \
                  --replace-fail 'if os.geteuid() == 0:' 'if False:' \
                  --replace-fail 'if os.geteuid() == 0 and polkitd_gid is not None:' 'if False:'
              '';
            });
          })
        ];
        nixpkgs.hostPlatform = targetSystem;
        nixpkgs.buildPlatform = buildSystem;
      }
    ];
  };

  imageArgs = {
    inherit buildPkgs crossPkgs ixoo-kernel kernel;
    serviceabilityDtb = dtb;
    nixosToplevel = system.config.system.build.toplevel;
    authorizedKeys = ../nixos/authorized_keys;
    unattendedRecovery = true;
    stage1PersistentHostKey = true;
    displayActivation = true;
    watchdogLeaseSeconds = 720;
    kernelLeaseSelfAcceptToken = mainlineNixosLeaseSelfAcceptToken;
    stage2BaselineAcceptScript = system.config.systemd.services.gemini-baseline-self-accept.script;
    leaseSelfAcceptToken = mainlineNixosLeaseSelfAcceptToken;
    persistentStorage = {inherit (system.config.gemini.storage) dataLabel;};
  };

  image = import ./mainline-nixos.nix imageArgs;
  efiBootFiles = import ./gemini-efi-boot-files.nix {
    inherit buildPkgs kernel;
    bootloader = crossPkgs.systemd;
    linuxBundle = image.bundle;
    versionedEntry = true;
    entryDtb = true;
  };
  uboot = import ./uboot.nix {
    inherit buildPkgs crossPkgs;
    source = u-boot-gemini;
  };
  bootloader = import ./uboot-carrier.nix {
    inherit buildPkgs uboot;
    linuxBundle = image.bundle;
  };

in {
  inherit buildPkgs crossPkgs kernelCompiler system kernel dtb image efiBootFiles uboot bootloader userspace esim;
  mtkclient = import ./mtkclient-rtc.nix {inherit buildPkgs;};
}
