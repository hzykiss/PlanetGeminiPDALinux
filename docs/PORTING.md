# 移植笔记：把 Gemini PDA 接到主线

本文件记录本工程的内核/DTS 是怎么来的、改了主线什么、以及后续如何继续。

## 1. 参考源码

| 源码 | 用途 |
| --- | --- |
| `torvalds/linux`（本工程锁定 7.3-rc7） | 目标主线 |
| `gemian/linux`（5.6-rc2） | `mt6797-gemini-pda.dts` 的起点、`gemini_pda_defconfig` |
| `Jasu/gemini-pda-buildroot` | 4.19 时代的主线 DTS、reset/clk 补丁、启动/DTB 笔记 |
| `gemian/gemini-linux-kernel-3.18` | 下游完整 DTS（`aeon6797_6m_n.dts`）、寄存器/GPIO/中断号 |
| `postmarketOS/pmaports` | 设备包、分区/loop 启动方式、fastboot 参数 |
| `gemian/gemian.wiki` | 刷机、boot.img 地址、硬件笔记 |

## 2. 主线缺什么

MT6797 从 2017 年起有基础 SoC 支持（时钟、pinctrl、UART、I2C、SCPSYS、
看门狗、PMIC wrapper）。但 **没有任何 Gemini 板级支持**，而且
`arch/arm64/boot/dts/mediatek/mt6797.dtsi` 里没有：

- MMC/MSDC 控制器节点
- USB（MUSB/SSUSB）节点
- SPI 控制器节点
- PMIC wrapper 节点
- EFUSE / AUXADC / thermal 节点
- EINT（外部中断）控制器

因此 Gemini DTS 需要自己补节点。本工程的策略是：

- **只启用主线有驱动的设备**；
- 没有驱动的设备保留为 disabled 节点或干脆不写，避免 probe 报错；
- 用 fixed-regulator 绕过缺失的 MT6351 regulator 驱动。

## 3. 本工程对主线做的修改

### 3.1 `patches/kernel/0001-clk-mediatek-mt6797-infracfg-reset.patch`

MT6797 的 PMIC wrapper 驱动声明了 `PWRAP_CAP_RESET`，会强制请求
`resets = <&infrasys ...>`。主线 mt6797 infracfg 只注册了时钟，没有
reset controller，导致 pwrap probe 失败。

补丁内容：

1. `drivers/clk/mediatek/clk-mt6797.c`：在 `mtk_infrasys_init()` 中用
   `mtk_register_reset_controller_with_dev()` 注册 3 个 reset bank
   （`0x120/0x130/0x140`，`MTK_RST_SIMPLE`）；
2. `arch/arm64/boot/dts/mediatek/mt6797.dtsi`：给 `infrasys` 加
   `#reset-cells = <1>`；
3. 新增 `include/dt-bindings/reset/mt6797-resets.h`（来自 Jasper
   Mattsson 的补丁，按主线新 API 适配）。

这是后续可以提交上游的候选补丁。

### 3.2 设备树 `patches/dts/mt6797-gemini-pda.dts`

结构：

- `/chosen`：串口 stdout、LK framebuffer 属性；
- `/memory` + `reserved-memory`：LK 会重写，保留 Gemini 的保留区；
- `pwrap@1000d000` + `mt6351` 子节点；
- 4 个 `regulator-fixed`（eMMC/SD 的 vmmc/vqmmc）；
- `mmc0@11230000`（eMMC，8-bit，HS200）、`mmc1@11240000`（SD，GPIO67 卡检测）；
- `usb@11200000`：保留但 disabled（缺 PHY 驱动）；
- `scp@10020000`：LK 需要，disabled；
- 所有 CPU 的 `clock-frequency` 与 L2 cache 节点；
- `&uart0`、`&i2c0..7` 启用；
- i2c1 上挂 BMI160 / BMP280 / HTS221；
- `&pio` 里定义 SD 卡检测引脚。

### 3.3 `src/gemini-simplefb`

因为主线没有 MT6797 显示驱动，而 LK 已经初始化了面板，所以用一个小模块
把 LK 的 framebuffer 暴露成 `simple-framebuffer`：

- 从 `/chosen` 读 `atag,videolfb-fb_base_h/l`、`vramSize`；
- 检查是否与 System RAM 重叠（重叠时默认拒绝，`force=1` 强制）；
- `platform_device_register_resndata("simple-framebuffer", ...)`；
- 由内核 `CONFIG_FB_SIMPLE` + `fbcon` 接管。

### 3.4 内核配置

`patches/config/gemini.fragment` 在 arm64 `defconfig` 上打开：

- MT6797 clk/pinctrl/PMIC wrapper/SCPSYS/IOMMU/EFUSE；
- `MMC_MTK`、ext4、loop；
- `SERIAL_8250_MT6577`、`FB_SIMPLE`、`FRAMEBUFFER_CONSOLE`；
- I2C + BMI160/BMP280/HTS221；
- `CONFIG_CMDLINE_FORCE=y` 和固定 cmdline（LK 会覆盖 `/chosen/bootargs`）。

## 4. 关键地址/中断（来自下游 DTS）

| 设备 | 地址 | 中断 |
| --- | --- | --- |
| UART0 | `0x11002000` | SPI 91 |
| PMIC wrapper | `0x1000d000` | SPI 178 |
| eMMC MSDC0 | `0x11230000` | SPI 79 |
| SD MSDC1 | `0x11240000` | SPI 80 |
| MSDC2 | `0x11250000` | SPI 81 |
| I2C0 | `0x11007000` | SPI 84 |
| I2C1 | `0x11008000` | SPI 85 |
| USB2 (MUSB) | `0x11200000` / `0x11210000` | SPI 73 |
| USB3 (SSUSB) | `0x11270000` | SPI 126/127 |

## 5. 如何在 QEMU 里做冒烟测试

本工程的内核配置包含 `CONFIG_CMDLINE_FORCE=y`，cmdline 里有
`console=ttyAMA0,115200`，所以可以直接在 QEMU virt 上启动：

```bash
sudo pacman -S qemu-system-aarch64    # 或使用 docker

qemu-system-aarch64 \
  -M virt -cpu cortex-a53 -m 2G -smp 4 \
  -kernel out/boot/Image.gz \
  -initrd out/boot/initramfs.cpio.gz \
  -append "console=ttyAMA0" \
  -nographic
```

预期：内核启动、initramfs 打印 `Gemini PDA initramfs`，找不到根分区后
进入救援 Shell。这能验证 kernel/initramfs/DTB 之外的大部分逻辑，
但 **不能验证 MT6797 驱动**（MMC、pwrap 等不会 probe）。

## 6. 继续开发的方向

### 6.1 eMMC/SD

- 确认 `mtk-sd` 的 MT6795 兼容数据是否覆盖 MT6797 的 DMA/时序差异；
- 检查时钟父级：`CLK_TOP_MUX_MSDC50_0`、`CLK_INFRA_MSDC0`；
- 可能需要补 `reset`、`pinctrl`、`vmmc/vqmmc` 的真实 regulator；
- 调试手段：串口 `dmesg | grep -iE 'mmc|msdc'`。

### 6.2 USB

- MT6797 的 USB2 是 MUSB + “ICUSB” PHY，USB3 是 SSUSB + xHCI；
- 主线 `musb-mtk` 只支持部分 SoC，需要补 MT6797 的 PHY 初始化；
- 可参考下游 `drivers/misc/mediatek/mu3phy/mt6797/` 和
  `drivers/misc/mediatek/usb20/`；
- 打通后可以接 USB 网卡/键盘，极大改善可用性。

### 6.3 显示

- 需要 MT6797 DRM/KMS（OVL、RDMA、DSI、MIPI TX）、NT36672 面板驱动、
  背光；
- 主线 `drivers/gpu/drm/mediatek/` 可作为 MT8173/MT8183 的参考；
- 在下游 3.18 中对应 `drivers/misc/mediatek/video/mt6797/` 和 LCM 驱动。

### 6.4 键盘/触摸/按键

- AW9523：主线有 `pinctrl-aw9523`，但没有 GPIO/keypad 驱动；可以基于
  `gpio-aw9523`（需新写）或 matrix-keypad 实现；
- 触摸：Solomon SSD2092 无主线驱动；Goodix 型号可用 `goodix` 驱动；
- 电源键/音量键走 MT6351 keypad，需要 MFD/input 驱动。

### 6.5 电源/音频

- MT6351 regulator/RTC/charger 需要 MFD + regulator + RTC 驱动；
- 音频：主线有 `sound/soc/codecs/mt6351.c` 和
  `sound/soc/mediatek/mt6797/` 的 machine driver 骨架，需要接 DAI/时钟。

## 7. 提交上游的建议

1. 把 infracfg reset 补丁整理成正式 patch（含 binding 文档）；
2. 给 `mtk-sd` 增加 `mediatek,mt6797-mmc` 兼容数据（如果确认与 MT6795 不同）；
3. 给 `auxadc_thermal` 增加 MT6797 数据；
4. 提交 `mt6797-gemini-pda.dts`（需要先有最小可用外设）；
5. 显示/USB/键盘驱动分别走对应子系统。

## 8. 参考链接

- <https://github.com/gemian/linux>
- <https://github.com/Jasu/gemini-pda-buildroot>
- <https://github.com/gemian/gemini-linux-kernel-3.18>
- <https://github.com/gemian/gemian/wiki/LinuxMainlining>
- <https://patchwork.kernel.org/project/linux-mediatek/list/>
- <https://mtk.bcnfs.org/>
