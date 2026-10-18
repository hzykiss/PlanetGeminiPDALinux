# 排错指南

## 构建阶段

### `bc: command not found`

`make deps` 会自动把 Arch 的 `bc` 包解压到 `.toolchain/bin`。如果失败：

```bash
sudo pacman -S bc
```

### `clang: error: unknown target 'aarch64-linux-gnu'`

本工程用 `LLVM=1`，不需要 GNU 交叉编译器；确认 `clang`、`ld.lld`、
`llvm-ar` 等都在 PATH 中。

### `scripts/kconfig/merge_config.sh: ... not found`

内核源码不完整或版本太旧；`make distclean && make sources`。

### 补丁不能应用

主线更新后补丁可能冲突：

```bash
cd sources/linux
git apply --check ../../patches/kernel/0001-*.patch
```

需要按新代码手动 rebase，然后重新生成 patch。

### DTB 编译警告

`dtc` 的 `W=1` 警告通常不影响启动；`make check` 只检查关键项。

## 启动阶段

### 串口完全没有输出

1. 先确认 LK 自己有输出（preloader/LK 日志）。如果 LK 都没有，是串口
   接线/VCC/波特率问题，见 [SERIAL.md](SERIAL.md)。
2. 如果 LK 有输出但内核没有：
   - 确认刷的是 `gemini-boot.img`，不是旧的 Android boot；
   - 确认 DTB 已追加在 Image.gz 后（`make bootimg` 会做）；
   - 串口接法/波特率 921600；
   - 尝试从 recovery 启动（ESC）。

### LK 打印 `lk_wdt_dump(): watchdog timeout in LK` / PC 在 `0x4602984c`

LK 在解析/修补 DTB 时失败。常见原因：

- DTB 太小，LK 写属性时越界：本工程用 `dtc -p 16384` 预留 16 KiB；
- 缺少 CPU `clock-frequency`：本工程已为所有 CPU 添加；
- DTB 结构/地址不符合 LK 预期（例如 `scp` 节点缺失）。

用串口看 LK 日志，或对比已知可启动的 Gemian boot.img。

### 内核启动到 `Kernel panic - not syncing: VFS: Unable to mount root fs`

initramfs 没有找到根分区。进入救援 Shell 后：

```sh
blkid
dmesg | grep -iE 'mmc|msdc'
```

- 如果没有 `mmcblk*`：MMC 驱动没 probe，检查 `dmesg` 里的时钟/电源错误；
- 如果有分区但标签不对：

```sh
blkid /dev/mmcblk0p29
e2label /dev/mmcblk0p29 GEMINIROOT
```

- 如果根分区在 SD 卡：确认卡插好、`mmc1` 探测成功。

### `mmc0: error -110` / 超时

- LK 可能没有给 eMMC 供电/时钟；
- `mtk-sd` 的 MT6795 兼容数据可能不完全适配 MT6797；
- 尝试降低 `max-frequency`（DTS 里改成 50 MHz / 25 MHz）；
- 去掉 `mmc-hs200-1_8v`、`mmc-ddr-1_8v` 只保留 highspeed。

### `pwrap: ... cannot get pwrap reset`

reset 补丁没打上，或 `infrasys` 没有 `#reset-cells`。检查：

```bash
grep -n reset-cells sources/linux/arch/arm64/boot/dts/mediatek/mt6797.dtsi
grep -n mt6797_infra_rst_desc sources/linux/drivers/clk/mediatek/clk-mt6797.c
make prepare
```

### `gemini_simplefb: framebuffer ... overlaps System RAM`

说明 LK 的 `/memory` 节点包含了 framebuffer 区域，内核可能已经把那些页
分配出去。此时默认拒绝注册是安全的。可以：

- 在 DTS 的 `reserved-memory` 里显式保留该区域（地址需与 LK 一致）；
- 或临时 `insmod gemini_simplefb.ko force=1`（有风险）。

### 显示花屏/偏移

面板实际是 1080×2160。尝试：

```bash
rmmod gemini_simplefb
insmod /usr/lib/modules/$(uname -r)/extra/gemini_simplefb.ko \
    width=1080 height=2160 stride=4320 format=a8r8g8b8
```

或 `width=2160 height=1080 stride=8640`。也可以给内核加
`fbcon=rotate:1` 旋转控制台。

### 启动后立刻重启

- 看门狗超时：检查是否在 early boot 卡住；串口加 `loglevel=8`；
- 电源不足：接充电器；
- 内核 panic 后自动重启：cmdline 加 `panic=0`。

## 刷机阶段

### `fastboot devices` 没有设备

- Linux udev 权限：用 root 或加 udev 规则；
- 换 USB 线/口，确认是数据线；
- 确认设备处于 fastboot 模式（不同 LK 版本按键不同）；
- 用 SP Flash Tool 作为替代。

### `fastboot: error: cannot load 'gemini-boot.img'`

路径不对；用绝对路径或确认在工程根目录。

### `fastboot flash recovery` 失败/分区不存在

- 分区表与 LK 版本不匹配；
- 用 `fastboot getvar all` 查看分区；
- 或者用 SP Flash Tool + 对应 scatter。

### 刷完无法启动，但 recovery 还能进

说明 `boot` 分区被改坏了：把备份的 `boot.img` 刷回，或只使用 recovery
分区测试。

## rootfs / Arch 阶段

### `pacman: keyring is not writable` / 签名错误

在容器里重建 keyring：

```bash
docker run --rm --privileged --platform linux/arm64 \
  -v $PWD/out/rootfs:/mnt menci/archlinuxarm:latest \
  bash -c 'chroot /mnt pacman-key --init && chroot /mnt pacman-key --populate archlinuxarm'
```

### rootfs 启动后没有 getty

检查：

```bash
systemctl status serial-getty@ttyS0
systemctl enable --now serial-getty@ttyS0
```

或临时在串口 root shell 里：

```bash
/sbin/agetty -L 921600 ttyS0 vt100
```

### 时间不对

主线没有 MT6351 RTC 驱动，系统启动时间会从 1970 或构建时间开始；
`systemd-timesyncd` 需要网络。可以手动 `date -s`。

## Docker / binfmt

### `exec format error`

arm64 binfmt 没注册：

```bash
docker run --rm --privileged multiarch/qemu-user-static --reset -p yes
docker run --rm --platform linux/arm64 alpine uname -m   # 应输出 aarch64
```

### rootfs 构建很慢/网络失败

ALARM 镜像源偶尔不稳定；重试，或修改 rootfs 里的
`/etc/pacman.d/mirrorlist` 后重新运行 `make rootfs`。

## 获取帮助时请附上

- `out/BUILD-INFO.txt`
- 完整串口日志（从 preloader 到失败点）
- `out/boot/kernel.config`
- `dmesg`（如果能进救援 Shell）
- `make status` 输出
