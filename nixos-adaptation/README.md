# NixOS WiFi / 键盘适配参考文件

本目录是从 `plantnixos/nixos-gemini-build` 工作树复制出来的关键文件，
用于记录 NixOS 侧已经真机验证的 WiFi、键盘、显示和构建修复。
完整说明见：

- `docs/NIXOS-WIFI-KEYBOARD-ADAPTATION-CN.md`
- `docs/NIXOS-X25-X27-WIFI-SPFLASH-CN.txt`
- `docs/NIXOS-SPFLASH-CN.txt`

## 文件

- `nixos/wifi.nix`：MT6797 WMT/WIFI 固件加载顺序、`gemini-wifi.service`、
  NetworkManager/ModemManager 配置。
- `nixos/console-keyboard.nix`：console keymap、`gemini-keymap gb|us`、
  XKB `gemini` 布局。
- `nix/console-keymaps.nix`：用 `ckbcomp` 从 Gemini XKB symbols 生成
  `gemini-gb.map` / `gemini-us.map`。
- `nix/desktop-keyboard.nix`、`nix/keyboard/gemini-symbols`：Gemini XKB
  符号表。
- `nix/connectivity-firmware.nix`：4 个 WiFi 固件 blob 的安装和校验。
- `nix/kernel.nix`：`linux-gemini 7.2.9` 的 `gemini_defconfig` 构建。
- `nix/gemini.nix`：最小 bring-up 模块组合，以及构建环境修复
  （bpftools/clat、polkit setuid、systemd BPF 关闭）。

## 注意

这些文件不是独立的 Nix flake；它们是对上游
`georgewhewell/nixos-gemini` 工作树的修改参考。使用时复制回
`nixos-gemini-build` 对应路径，并按主文档中的步骤构建。

上游内核：

```text
https://github.com/georgewhewell/linux-gemini
ref: gemini-7.2.9
rev: 26d6aadf1023ffb227dceb8d507b99bd164156d1
```

NixOS 产物（本机，文件名示例）：

```text
<构建目录>/gemini-nixos-x25-x27-wifi-spflash.zip
sha256 = b79673c848c038e1e23dedca277dd6d6086764d045376d1f00d925e11ea3e1aa
```
