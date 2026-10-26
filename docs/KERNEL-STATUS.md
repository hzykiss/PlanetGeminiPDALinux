# 主线内核支持状态（MT6797 / Gemini PDA）

> 本文描述 **主线 Linux 7.3-rc7**。需要 WiFi / 键盘 / DRM 时，请使用
> `linux-gemini 7.2.9` 路径，见
> [NIXOS-WIFI-KEYBOARD-ADAPTATION-CN.md](NIXOS-WIFI-KEYBOARD-ADAPTATION-CN.md)。

本文件描述本工程生成的内核在 **主线 Linux 7.3-rc7** 上的设备支持情况。
“可用”指主线有驱动、设备树已启用；“实验”指已接入但尚未在真实设备上
验证或存在已知不确定性；“缺失”指主线没有驱动，需要后续开发。

> 结论：目前这是一个 **串口 + 存储 + I2C** 级别的 bring-up 内核。
> 不要期望开箱即用的图形界面、键盘或网络。
>
> 验证状态：内核、initramfs、rootfs 已在本工程的 QEMU `virt` 测试中
> 端到端启动到 systemd multi-user（`make test`）。**MT6797 硬件驱动
> 尚未在真机上验证**，尤其是 eMMC/SD 和 simplefb。

## 总表

| 功能 | 硬件 | 主线驱动 | 设备树 | 状态 |
| --- | --- | --- | --- | --- |
| CPU / GIC / PSCI | 10× Cortex-A53/A72, GICv3 | 有 | 有 | 可用 |
| 串口控制台 | UART0 (0x11002000) | `8250_mtk` | 有 | 可用（Gemini 上需 USB-UART 线） |
| 看门狗 | MT6797 WDT | `mtk_wdt` | 有 | 可用 |
| 时钟 | topckgen/infracfg/apmixedsys | `clk-mt6797` | 有 | 可用 |
| 引脚控制 | pinctrl | `pinctrl-mt6797` | 部分 | 可用 |
| PMIC wrapper | MT6797 pwrap + MT6351 | `mtk-pmic-wrap` | 有 | 可用（需本工程 reset 补丁） |
| PMIC regulator | MT6351 | **无** | 用 fixed-regulator 代替 | 实验/绕过 |
| RTC | MT6351 RTC | **无** | 未接 | 缺失 |
| eMMC | MSDC0 @0x11230000 | `mtk-sd`（按 MT6795 兼容） | 有 | 实验 |
| microSD | MSDC1 @0x11240000 | `mtk-sd` | 有（GPIO67 卡检测） | 实验 |
| I2C 0–7 | MT6797 I2C | `i2c-mt65xx` | 有 | 可用 |
| 加速度/陀螺 | BMI160 @i2c1 0x68 | `bmi160` | 有 | 可用（中断未接） |
| 气压计 | BMP280 @i2c1 0x77 | `bmp280` | 有 | 可用 |
| 湿度 | HTS221 @i2c1 0x5f | `hts221` | 有 | 可用 |
| 磁力计 | MMC3530 | **无** | 未接 | 缺失 |
| 光线/距离 | STK3x1x | **无** | 未接 | 缺失 |
| 显示 | NT36672 DSI + MT6797 disp | **无**（主线无 mt6797 DRM） | 通过 LK framebuffer | 实验（simplefb） |
| 背光 | LED/PMIC | 无专用驱动 | 未接 | 缺失 |
| 键盘 | AW9523 I2C 矩阵 | 主线只有 `pinctrl-aw9523` | 未接 | 缺失 |
| 触摸 | Solomon/Goodix | 部分型号有 Goodix 驱动 | 未接 | 缺失 |
| 电源/音量键 | PMIC keypad | **无**（MT6351 keypad） | 未接 | 缺失 |
| USB 2.0 | MUSB/ICUSB | 无 mt6797 PHY 支持 | 节点保留但 disabled | 缺失 |
| USB 3.0 / Type-C | SSUSB + FUSB301 | 无 | 未接 | 缺失 |
| Wi-Fi / BT | MT6631 / consys | **无** | 未接 | 缺失 |
| 基带 | MT6176 / CCCI | **无** | 未接 | 缺失 |
| 音频 | MT6351 codec | codec 驱动存在，machine 驱动需适配 | 未接 | 实验/缺失 |
| GPU | Mali-T880 MP4 | panfrost 理论支持 Midgard | 未接 | 缺失 |
| 充电/电量计 | BQ24261 | **无** | 未接 | 缺失 |
| 温度传感器 | MT6797 thermal | **无**（auxadc_thermal 不支持 mt6797） | 未接 | 缺失 |
| CPU 调频 | cpufreq-dt | 需要 OPP 表 | 未接 | 缺失 |
| 休眠/唤醒 | PSCI/Suspend | 需要 SPM 驱动 | 未接 | 缺失 |
| 振动 | MT6351 vibrator | **无** | 未接 | 缺失 |
| LED | AW9120 | **无** | 未接 | 缺失 |

## 为什么 eMMC 用 “MT6795 兼容”

MT6797 的 MSDC 控制器与 MT6795 属于同一代 IP，寄存器布局一致；主线
`mtk-sd` 没有单独的 `mediatek,mt6797-mmc` 兼容字符串。设备树里写的是：

```dts
compatible = "mediatek,mt6795-mmc";
```

时钟映射：

```dts
clocks = <&topckgen CLK_TOP_MUX_MSDC50_0>,   /* source */
         <&infrasys CLK_INFRA_MSDC0>;        /* hclk   */
```

如果 eMMC 探测失败，第一件要检查的是时钟父级/分频和 LK 留下的
MSDC 寄存器状态。可通过串口 `dmesg | grep -i msdc` 查看。

## 为什么用 fixed-regulator

主线没有 MT6351 regulator 驱动，但 LK 已经把 eMMC/SD 需要的电源打开。
设备树用 `regulator-fixed` + `regulator-always-on` 欺骗 MMC core，
让它认为电源存在。这样不需要写 regulator 驱动也能 probe。

副作用：

- 内核无法改变电压，HS200/HS400 调压不可用；
- 无法在 suspend 时省电；
- 如果 LK 没有打开某路电源，内核也无能为力。

## 显示：simplefb 方案

MT6797 的显示控制器（OVL/RDMA/DSI）没有主线驱动，但 LK 在启动时已经
初始化了面板并分配了 framebuffer，地址/大小通过 `/chosen` 里的
`atag,videolfb-*` 属性传给内核。主线不解析这些属性，所以本工程提供了
`gemini_simplefb.ko`：

1. 读取 `/chosen/atag,videolfb-fb_base_h/l` 和 `vramSize`；
2. 检查该区域是否与 System RAM 重叠（重叠则拒绝注册，除非 `force=1`）；
3. 注册一个 `simple-framebuffer` 平台设备；
4. `simplefb` + `fbcon` 接管控制台。

默认分辨率按 1080×2160、32bpp、stride=4320 处理，可通过模块参数覆盖：

```bash
insmod gemini_simplefb.ko width=1080 height=2160 stride=4320 format=a8r8g8b8 force=1
```

如果显示花屏/偏移，说明 LK 的 framebuffer 方向或 stride 与默认值不同，
可以在串口上试不同参数。注意：这只是把 LK 已经画好的画面显示出来，
**没有硬件加速、没有 KMS、不能改分辨率**。

## 后续优先级建议

1. **eMMC/SD 稳定性**：确认时钟、DMA、卡检测；这是能装 Arch 的前提。
2. **USB**：MUSB 或 SSUSB + PHY，打通 USB 网卡/键盘/串口，极大方便调试。
3. **显示**：DRM/KMS + DSI + NT36672 面板 + 背光。
4. **键盘**：AW9523 gpio/matrix keypad。
5. **电源**：MT6351 regulator + RTC + charger。
6. **Wi-Fi/BT/音频/GPU**：工作量最大，建议先做 1–5。

## 参考

- MT6797 功能规格书：
  <https://www.96boards.org/documentation/consumer/mediatekx20/additional-docs/docs/MT6797_Functional_Specification_V1_0.pdf>
- Gemian 主线化笔记：
  <https://github.com/gemian/gemian/wiki/LinuxMainlining>
- Jasper Mattsson 的 mainline bring-up：
  <https://github.com/Jasu/gemini-pda-buildroot>
- postmarketOS Gemini 设备包（下游 3.18 内核）：
  `device/testing/device-planet-geminipda`
