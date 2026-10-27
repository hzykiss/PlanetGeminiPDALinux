# 两种 LCM（屏幕）的识别与适配（NT36672 / SSD2092）

> 结论先行：**Gemini PDA 出厂至少有两种不同的屏幕模组**，时序和初始化序列
> 完全不同。LK 会检测装的是哪一种并把名字写进 DTB，本工程的内核据此在
> 运行时选描述符，所以**同一个 boot.img 两台机器都能出图**。

---

## 1. 怎么判断手里这台是哪一种屏

LK 把检测结果写进 `/chosen/atag,videolfb`（二进制 blob，末尾是 LCM 驱动名）：

```bash
# 设备上（root）
tr -d '\0' < /proc/device-tree/chosen/atag,videolfb | strings
```

| 输出里的名字 | 面板 | 本工程的支持 |
| --- | --- | --- |
| `aeon_nt36672_fhd_dsi_vdo_x600_xinli` | Novatek NT36672（信利），**burst** 视频模式 | 原始支持（`gemini_panel_desc`） |
| `aeon_ssd2092_fhd_dsi_solomon` | Solomon Systech SSD2092，**sync-pulse** 视频模式 | 补丁 `0013`（`gemini_ssd2092_panel_desc`） |

内核日志里会直接打印选中的是哪一个：

```
panel-novatek-nt36672e 1401c000.dsi.0: Gemini LCM: Gemini SSD2092 1080x2160 panel
panel-novatek-nt36672e 1401c000.dsi.0: Gemini LCM: Gemini NT36672 1080x2160 panel
```

> 触摸屏的 IC 也随机型不同：NT36672 模组是 Novatek NT36772（I2C3 `0x62`，
> `novatek-nt36672e`/`novatek-nt36xxx` 驱动能读到 trim）；SSD2092 模组在
> 同一个地址上不 ACK，`i2ctransfer -f 3 r2@0x62` 返回 `-ENXIO`，属正常现象，
> 与显示无关。

## 2. 两种面板的时序（都以 Planet vendor 源码为准）

vendor 源码：<https://github.com/gemian/gemini-linux-kernel-3.18>
（`drivers/misc/mediatek/lcm/aeon_nt36672_fhd_dsi_vdo_x600_xinli/`、
`drivers/misc/mediatek/lcm/aeon_ssd2092_fhd_dsi_solomon/`）。

| 项 | NT36672 | SSD2092 |
| --- | --- | --- |
| 分辨率 | 1080×2160 | 1080×2160 |
| lane | 4 × RGB888 | 4 × RGB888 |
| video 模式 | `BURST_VDO_MODE` → `MIPI_DSI_MODE_VIDEO \| ..._VIDEO_BURST` | `SYNC_PULSE_VDO_MODE` → `MIPI_DSI_MODE_VIDEO \| ..._VIDEO_SYNC_PULSE` |
| vendor PLL_CLOCK | 440 → lane 880 MHz → pixel 146667 kHz | 502 → lane 1004 MHz → pixel 167333 kHz |
| porch（HSA/HBP/HFP） | 10 / 42 / 42 | 4 / 20 / 26 |
| porch（VSA/VBP/VFP） | 3 / 15 / 10 | 1 / 43 / 76 |
| 行/场总长 | 1174 × 2188（≈57 Hz） | 1130 × 2280（≈65 Hz） |
| 初始化表 | `nt36672e_gemini_1080x2160_init()` | `nt36672e_ssd2092_1080x2160_init()`（188 条，逐条转写） |

**DRM 时序必须用标准顺序**：`hsync_start = hdisplay + hfp`、
`hsync_end = hsync_start + hsa`、`htotal = hsync_end + hbp`（V 同理）。
换成别的排法（例如把 vendor 的 HSA 填进 front porch），MTK DSI 拿到的
HSA/HBP/HFP 就会错位 —— SSD2092 上直接黑屏。

## 3. 踩过的坑（按重要性）

1. **SSD2092 只认 vendor 的行/场总长。** 为了消掉内核里
   `HFP + HBP less than d-phy, FPS will under 60Hz` 的警告，曾把
   1130×2280 @65 Hz 改成 1220×2280 @60 Hz（加大消隐）→ **立刻黑屏**。
   这条警告是 MTK DSI 每行进出 LP 的余量提示，vendor 自己也是这么跑的，
   **不要"优化"它**。
2. **不要在开机初始化期间发 DCS 读。** 为了打印面板 ID / 电源模式而加的
   `mipi_dsi_dcs_read()` 有概率超时，而 `mtk_dsi` 的超时路径会
   `mtk_dsi_enable() + reset_engine()`：reset 会清掉 PHY lane 状态，但软件
   标志 `dsi->lanes_ready` 仍是 `true`（只在 poweroff 清零），于是 PHY 再也
   不重新配置 → **命令发得出去、视频出不来**，表现为"同一版内核有时亮有时黑"。
   面板驱动里现在一条读都没有。
3. **SSD2092 不会锁上第一帧视频流。** 面板初始化完、视频流也已 start，
   它仍然黑着，直到 DSI 引擎被复位/视频流被重启一次才出图（实测：读一次
   面板寄存器就会触发这套动作，然后画面出现）。所以 `mtk_dsi` 在
   `mtk_output_dsi_enable()` 之后 300 ms 主动做一次
   "stop → reset_engine → 重新武装 lane → set_mode → start"（补丁 `0014`）。
   该动作对 NT36672 无副作用（实测两台都正常）。
4. **`fb0/blank = 4` 是正常的**，两台都一样；不要拿它当黑屏判据。
   LED 背光（`/sys/class/backlight/backlight`）和偏压（LP3101）分别控制，
   背光亮 ≠ 有图像。

## 4. 黑屏排查顺序（实测有效）

```bash
# 0) 装的是哪种屏
tr -d '\0' < /proc/device-tree/chosen/atag,videolfb | strings
dmesg | grep "Gemini LCM"

# 1) KMS 是否认为在出图
grep -E "mode:|enable=|plane_mask" /sys/kernel/debug/dri/0/state
cat /sys/class/drm/card0-DSI-1/status   # 期望 connected
cat /sys/class/graphics/fb0/blank       # 4 是正常的

# 2) DSI 引擎寄存器（补丁 0014 附带）
cat /sys/kernel/debug/mtk_dsi_regs
#   mode=0x1 SYNC_PULSE / 0x3 BURST；refcount>0；lanes_ready=1；无 "Wait DSI IRQ Timeout"

# 3) 面板偏压（LP3101，I2C1 0x3e），应为 0x0f/0x0f
i2cget -f -y 1 0x3e 0x00; i2cget -f -y 1 0x3e 0x01

# 4) 背光
cat /sys/class/backlight/backlight/actual_brightness   # 1023 = 满

# 5) 面板自报的电源模式
#    SSD2092 健康值 0x9C（vendor 的 ESD 检查表里就是它）；
#    0x1C = 已初始化但 display off；0x00 = 还在 sleep。
#    注意：读这个命令会触发视频流重启，可能把黑屏"治好"，会干扰判断。
```

## 5. 跑起来之后

内屏现在是主控制台（没有显示管理器）：

- `getty@tty1` 由 overlay + `60-rootfs-inner.sh` 启用，开机直接出现
  `gemini login:`（默认 `root/gemini`、`gemini/gemini`）
- 控制台字体 `FONT=ter-v32n`（16×32 → 135×33 字符）；代价是
  `systemd-vconsole-setup` 会重置 VT，开机企鹅 logo 看不到
- `fbcon=rotate:3` + DT `rotation = <270>`，文字是横向的
