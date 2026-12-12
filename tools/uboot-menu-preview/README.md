# Gemini 图形启动菜单 —— 主机预览

这是 titan2 风格启动菜单在 Gemini 面板（2160x1080 横屏）上的**布局/配色预览**，
纯内存渲染，不接触设备、不修改 U-Boot。

- 逻辑画布：2160x1080（物理 framebuffer 1080x2160，U-Boot 里 `rot=3`）
- 字体：U-Boot 已内建的 Terminus 16x32（`CONFIG_VIDEO_FONT_16X32`，
  `video_font_ter16x32.h`，与 titan2-boot 的 `font.h` 同源）
- 配色：沿用 titan2-boot `src/main.c` 的 ARGB 常量

## 构建与运行

```sh
make -C tools/uboot-menu-preview preview
# 输出：tools/uboot-menu-preview/out/menu-{default,second,idle}.png
```

只依赖 C 编译器和 ImageMagick（`magick` 或 `convert`）。

## 布局常量

改 `menu-preview.c` 顶部的宏即可调参，重新 `make preview` 看效果。

| 宏 | 值 | 说明 |
| --- | --- | --- |
| `W` / `H` | 2160 / 1080 | 逻辑分辨率 |
| `TITLE_Y` / `TITLE_SCALE` | 32 / 3 | 标题（48x96 字体） |
| `SUB_Y` / `SUB_SCALE` | 140 / 1 | 副标题（存储/版本信息） |
| `ITEMS_Y` / `ITEM_SCALE` | 196 / 1 | 条目区起点、字号（1x = 32 px 字高） |
| `ITEM_PAD_V` / `ITEM_PAD_X` | 12 / 72 | 行内上下留白（行高 = 32+2×12 = 56）、选中条相对最长标签的左右留白 |
| `SEL_X` | 80 | 选中条的最小侧边距（块宽上限 = 2160−2×80） |

条目**整块水平居中**（块宽 = 最长标签 + 2×`ITEM_PAD_X`），并在 `ITEMS_Y..STATUS_Y−24`
区间内**垂直居中**；每个标签在自己的行内水平居中。
| `STATUS_Y` / `STATUS_SCALE` | 916 / 2 | 倒计时文本 |
| `BAR_X` / `BAR_Y` / `BAR_W` / `BAR_H` | 200 / 996 / 1760 / 12 | 倒计时进度条 |
| `HINT_Y` | 1028 | 底部按键提示 |

预览命令行（默认就是设备上的那版：1x + 窄选中条）：
`./menu-preview --out out [--scale 1|2] [--full] [--tag NAME]`，
其中 `--full` 是 titan2 原样的整行宽选中条，`--scale 2` 是放大的旧版字号（仅对比用）。

配色：`COL_BG #101418`、`COL_FG #d8dde3`、`COL_DIM #7d8590`、
`COL_SEL_BG #3b82f6`、`COL_SEL_FG #ffffff`、`COL_TITLE #8ab4f8`、
`COL_BAR_BG #2a3038`、`COL_ERR #ff6b6b`。

## 条目顺序

| # | 菜单项 | 真机执行 |
| --- | --- | --- |
| 0 | `Linux (eMMC, extlinux)` | `bootflow scan -b mmc0:29`（默认项，倒计时结束即启动） |
| 1 | `Android (eMMC boot3)` | `boot_android boot3` |
| 2 | `Recovery (eMMC recovery)` | 写 misc 分区 `boot-recovery`，再 `boot_android recovery` |
| 3 | `Fastboot (USB)` | `fastboot usb 0` |
| 4 | `USB mass storage (eMMC)` | `ums 0 mmc 0` |
| 5 | `U-Boot console` | 退出菜单回到 `=>` 提示符 |
| 6 | `Reset` | `reset`（MTK WDT SWRST） |
| 7 | `Exit to console` | 同 5，但保留为显式入口（可去掉） |

## Recovery 的实现（真机）

`boot_android` 本来就支持加载任意分区的 Android boot image（kernel + ramdisk +
appended DTB），所以 **`boot_android recovery` 可以直接启动 p1 的 recovery 镜像**。

Android recovery 二进制靠 misc 分区（p2，`bootloader_message`）的
`command == "boot-recovery"` 进入恢复菜单；因此菜单项在 `boot_android recovery`
之前先往 p2 偏移 0 写：

```
char command[32] = "boot-recovery";   /* status/recovery/stage 其余清空 */
```

并**不改 LK、不写 RTC**：Planet 的 LK 虽然也认 RTC PDN1 bit4
（`Check_RTC_Recovery_Mode()`），但整个 LK 没有任何地方清这一位
（只有 fastboot `oem reboot-recovery` 设置它），写了会每次开机都进 recovery，
形成死循环。misc 方式由 recovery 自己在 `finish_recovery()` 里清回空串。

兜底：`board_late_init()` 里清一次残留的 `boot-recovery`（正常情况下 recovery
退出时会清，这里只防 recovery 崩溃/断电留下的脏状态）。若 p1 里没有可用
recovery 镜像，菜单项会打印读头失败并回到菜单，不会变砖。

## 与 titan2-boot 的差异

- titan2 是 1440x1440 方屏、DSI 命令模式、每帧手动 kick；Gemini 是
  2160x1080、U-Boot 的 video mode，写 framebuffer 即显示，不需要 OVL/MUTEX/DSI 触发。
- titan2 用音量键 + 电源键（SPMI）；Gemini 用物理键盘方向键/回车 + MT6351 电源键，
  由 U-Boot 的 `gemini-keyboard`/`button` 驱动提供。
- 条目来自 U-Boot 环境变量 `bootmenu_N`（`include/configs/gemini-pda.h`），
  预览里只是模拟标题。
- 完整 16x32 CJK 字体会让 U-Boot 镜像膨胀，菜单文字保持英文；标题如需中文可做
  预渲染位图（本轮未做）。

## 真机实现（下一步）

1. 新增 `board/planet/gemini-pda/menu_ui.c`（把本工具的 `fb_fill`/`fb_text`/
   `draw_menu` 搬过去，`u32 *fb` 换成 U-Boot `video_priv->fb` + `line_length`，
   按 `rot=3` 做逻辑→物理映射）。
2. `patches/uboot/0003-gemini-graphical-menu.patch`：Kconfig `CONFIG_CMD_GEMINI_MENU`、
   `BOARD` Makefile、`gemini-pda_defconfig` 的 `CONFIG_BOOTCOMMAND="gemini_menu 3"`。
3. 保留原 `bootmenu` 命令与串口 console 作为回退；`make uboot-gemini` 后刷 p22 验证。
4. `include/configs/gemini-pda.h` 的 `bootmenu_0..7` 按上面的顺序重排，
   Recovery 项执行 `gemini_recovery`（写 misc + `boot_android recovery`）。

许可：本工具 GPL-2.0-or-later；字体头来自 U-Boot/Linux（GPL-2.0），见文件头。

## 真机实现

这套预览的字体、配色、布局与条目顺序已经落到
`patches/uboot/0003-gemini-graphical-boot-menu.patch`
（`board/planet/gemini-pda/menu_ui.c`，命令 `gemini_menu` / `gemini_recovery`），
所以预览图和设备上看到的是同一份逻辑；改布局时两边一起改
（真机侧还要注意 rot=3 的像素映射，见 `docs/UBOOT-GEMINI-CN.md` §4）。
