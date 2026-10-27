# Gemini PDA 硬件与启动笔记

## 1. 基本规格

| 项目 | 参数 |
| --- | --- |
| 型号 | Planet Computers Gemini PDA（GEMD0000-00 系列） |
| SoC | MediaTek MT6797 / MT6797X（Helio X25/X27） |
| CPU | 2× Cortex-A72 @2.3–2.6 GHz + 8× Cortex-A53 |
| GPU | ARM Mali-T880 MP4 |
| RAM | 4 GiB LPDDR3 |
| 存储 | 64 GiB eMMC 5.1 + microSD |
| 屏幕 | 5.99" 1080×2160；**出厂有两种模组**：Novatek NT36672（信利）或 Solomon SSD2092，见 [DISPLAY-LCM-CN.md](DISPLAY-LCM-CN.md) |
| PMIC | MediaTek MT6351 |
| 充电 | Richtek BQ24261（部分批次 RT9466） |
| Type-C | FUSB301 |
| 键盘 | AW9523B I2C GPIO 扩展器 + 矩阵 |
| 触摸 | Solomon SSD2092 / Goodix（不同批次） |
| Wi-Fi/BT | MediaTek MT6631（consys） |
| 基带 | MediaTek MT6176 |
| 传感器 | BMI160（加速度+陀螺）、MMC3530（磁力）、BMP280（气压）、HTS221（湿度）、STK3x1x（光感/距离） |
| LED | AW9120 |
| HDMI | SiI9022 |

## 2. 内存与保留区（从下游设备树整理）

```
0x40000000   DRAM 起始
0x44400000   ram_console (64 KiB)
0x44410000   pstore (0xe0000)
0x444f0000   minirdump (64 KiB)
0x44600000   ATF reserved (64 KiB)
0x44610000   ATF ramdump (192 KiB)
0x44640000   cache dump (192 KiB)
0x44800000   preloader (1 MiB)
0x46000000   LK (4 MiB)
...
top of RAM   LK framebuffer（大小约 0x17bb000）
```

LK 会在启动时重写 `/memory` 节点，以上地址仅用于理解布局。

## 3. 启动链路

```
BootROM -> preloader -> LK -> Linux (Image.gz + appended DTB) -> initramfs -> rootfs
```

LK 的行为（与主线相关）：

- 使用 Android boot image v0；
- 从 boot image 的 cmdline 读取 `bootopt=64S3,32N2,64N2`；
- 把 DTB 追加在 kernel 之后（不是 boot image 的 `dt` 字段）；
- 会向 DTB 末尾写入 `firmware/android/*`、serial、boot mode 等属性，
  因此 DTB 必须预留空间（本工程预留 16 KiB）；
- 要求每个 CPU 节点都有 `clock-frequency`；
- 通过 `/chosen/atag,videolfb-*` 传递 framebuffer 信息；
- 通过 `/chosen/atag,boot` 传递 boot mode。

## 4. 启动模式与分区

```
          [ESC] [银色侧键]
[0][0] -> boot
[1][0] -> recovery    （按住 ESC，不初始化基带）
[0][1] -> boot2
[1][1] -> boot3
```

分区名（fastboot / by-name）：

```
boot, recovery, boot2, boot3, lk, preloader, nvram, nvdata, nvcfg,
protect1, protect2, persist, persistbak, system, vendor, userdata, ...
```

Gemian / postmarketOS 使用 `mmcblk0p29` 及之后的 Linux 数据分区。
postmarketOS 的做法是在 `p29/p30/p31` 里放一个 `postmarketOS.img`
文件再 loop 挂载；本工程的 initramfs 也支持同样的 `gemini-rootfs.img`
方式。

## 5. I2C 设备（Gemian wiki 整理）

| I2C 设备名 | 说明 |
| --- | --- |
| `fusb301a` / `fusb301` | Type-C 控制器 |
| `speaker_amp` | 扬声器功放 |
| `rt9466` | 充电器（部分批次） |
| `sw_charger` / `buck_boost` | 充电相关 |
| `msensor_mmc3530` | 磁力计 |
| `i2c_lcd_bias` | 屏幕偏压 |
| `alsps` | 光感/距离 |
| `humidity` | HTS221 |
| `gsensor_bmi160` / `gyro_bmi160` | BMI160 |
| `barometer` | BMP280 |
| `aw9120_led` | LED 控制器 |
| `aw9523_key` | 键盘 GPIO 扩展器 |
| `solomon_touch` / `cap_touch` | 触摸屏 |
| `sii9022_hdmi` | HDMI 发送器 |
| `rt5735-regulator` | 5A buck |

主线上目前只接了 BMI160、BMP280、HTS221。

## 6. 串口

- UART0 寄存器基址 `0x11002000`，主线设备节点 `ttyS0`；
- 默认 921600 8N1；
- 物理层通过 USB-C 的 USB UART 模式（preloader 检测到特定接线后切换）；
- 详见 [SERIAL.md](SERIAL.md)。

## 7. Framebuffer

下游设备树的 `/chosen` 示例：

```dts
atag,videolfb-fb_base_h = <0x0>;
atag,videolfb-fb_base_l = <0x5e605000>;
atag,videolfb-vramSize   = <0x017bb000>;
atag,videolfb-fps        = <6000>;
atag,videolfb-lcmname    = "r63419_wqhd_truly_phantom_2k_cmd_ok";
```

实际面板至少有两种：NT36672（信利，burst video）与 SSD2092（Solomon，
sync-pulse video）。LK 检测到的 LCM 驱动名会写进 `/chosen/atag,videolfb`，
内核据此选描述符，详见 [DISPLAY-LCM-CN.md](DISPLAY-LCM-CN.md)。
`fb_base` 在不同内存配置的机器上
可能不同，所以 `gemini_simplefb` 只在运行时读取，不写死。

## 8. 参考

- MT6797 规格书与寄存器表（96boards X20 页面）
- Gemian wiki：<https://github.com/gemian/gemian/wiki>
- Jasu 的硬件笔记：
  <https://github.com/Jasu/gemini-pda-buildroot/tree/master/docs>
- postmarketOS 设备包：
  <https://gitlab.com/postmarketOS/pmaports/-/tree/master/device/testing/device-planet-geminipda>
