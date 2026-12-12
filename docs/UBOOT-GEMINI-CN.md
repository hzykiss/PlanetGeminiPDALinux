# U-Boot 引导菜单（Gemini PDA）

> 状态：使用**上游 `miromraz/u-boot` 原版**（分支 `gemini-disp-quiesce`，按提交钉住），
> **我们不做任何定制化修改**——不覆盖板级文件、不改 defconfig、不打补丁。
> 2026-12-02 首次实机跑通；2026-12-05 切回纯上游。
>
> 分区：U-Boot 在 `boot`/p22，rootfs 在 `linux`/p29（`/boot/extlinux` 启动），
> 内核备份在 `boot2`/p30、`boot3`/p31。

## 1. 为什么是 U-Boot，而不是继续修 LK

自编译的 Android 8 LK（`docs/LK-A8-PORT-CN.md`）能启动内核，但**显示初始化的
DSI 读通道会挂死**（`disp_lcm_probe()` 里 `compare_id()`），而启动菜单必须
`video_printf` 到屏幕。U-Boot 的方案绕开了这个问题：**不替换 LK，而是让 LK 把
U-Boot 当成一个 Android boot image 加载**，U-Boot 直接复用 LK 已经点亮、正在扫描
的 framebuffer（`gemini_fixup_fb_base()` 从 LK 的 `/chosen` 的
`atag,videolfb-fb_base_*` 取基址），所以 U-Boot 自己完全不用碰 DSI/panel。

启动链：

```
BROM -> preloader -> ATF + TEE -> LK (boot/p22 里的 Android boot image)
      -> U-Boot
      -> bootmenu 第 0 项：bootflow scan -b mmc0:29（extlinux on linux/p29）
      -> Linux 7.3.6-gemini
```

LK 负责：DRAM 初始化、把 `/memory` 与 `mblock-*` 预留区写进 control DTB、
点亮 DSI 并保留 framebuffer、把 RGU 看门狗（10 s）留着让下一级喂。
U-Boot 负责：菜单、fastboot、`boot_android`、bootstd/extlinux。

## 2. 上游已经做了哪些事

`miromraz/u-boot` 的 Gemini 支持本身就是完整的，我们不需要再补：

- `board/planet/gemini-pda/gemini-pda.c`：framebuffer 基址修复、清除 LK 留下的
  上层 OVL、跳转内核前停掉显示流水线（`board_quiesce_devices()`，否则内核
  mediatek-drm 起不来）、释放 fastboot 的 USB gadget、从 eMMC CID 派生
  `serial#`、关闭 eMMC 写缓存（保证 fastboot 小写入不丢）、
  `gemini_check_fastboot_request()`（消费 RTC FAST_BOOT 位进 fastboot）。
- `board/planet/gemini-pda/boot_android.c`：`boot_android` 命令，默认从
  `boot3` 读 Android boot image，合并 LK 的 `/chosen` 后 `booti`。
- `configs/gemini-pda_defconfig`：`bootmenu`、`bootstd`、`fastboot`、`ums`、
  MTU3 gadget、MTK PMIC 按键、Gemini 键盘、WDT、simple-framebuffer。
- `include/configs/gemini-pda.h`：菜单项、加载地址、`stdin=button-kbd,gemini-kbd`。
- `arch/arm/dts/mt6797-gemini-pda.dts`：U-Boot 自己的 control DT。

## 3. 分区布局

| 分区 | 设备节点 | 内容 |
| --- | --- | --- |
| `boot` | p22 | **U-Boot**（Android boot image，约 0.5 MiB + 追加 DTB） |
| `linux` | p29 | rootfs（`GEMINIROOT`），`/boot` 里有 extlinux 用的 Image/DTB/initramfs |
| `boot2` | p30 | 内核备份（原厂 LK 的银色侧键直接启动它） |
| `boot3` | p31 | 上游 `boot_android` 的默认分区 / 备用内核 |
| `lk` / `lk2` | p20/p21 | **原厂 LK，不要动**（侧键 → boot2，侧键+电源 → boot3） |

默认启动路径是 p29 的 extlinux（`/boot/Image`），不再依赖 boot2；
boot2 继续放同一份内核，作为 LK 侧键的救急入口。

⚠️ **刷机流程**：`boot` 现在是 U-Boot，内核要写 `boot2`，rootfs 写 `linux`：

```bash
# 只换内核
DEVICE_PASSWORD=gemini ./scripts/81-spft-flash.sh \
    --write boot2=out-gemini/gemini-boot.img --reboot 192.168.88.137

# 内核 + rootfs 成对刷（版本串变了必须一起刷，否则 /usr/lib/modules 对不上）
DEVICE_PASSWORD=gemini ./scripts/81-spft-flash.sh \
    --write boot2=out-gemini/gemini-boot.img \
    --write linux=out-gemini/gemini-rootfs-kde.img --reboot 192.168.88.137

# 换 U-Boot（纯上游）
DEVICE_PASSWORD=gemini ./scripts/81-spft-flash.sh \
    --write boot=out-gemini/uboot/u-boot-gemini-boot.img --reboot 192.168.88.137
```

刷之前 `echo 1000 | sudo tee /sys/module/usbcore/parameters/usbfs_memory_mb`
（6 GiB 的 rootfs 传输靠它）。

## 4. 菜单（图形菜单，`gemini_menu`）

`CONFIG_BOOTCOMMAND="gemini_menu 5"`：**像素图形菜单**（Titan-2 风格），5 秒倒计时 +
进度条，超时启动当前高亮项。上游的文本 `bootmenu` 原样保留（`bootmenu 5` 命令），
图形菜单在拿不到 rot=3/32bpp framebuffer 时会自动回退到它。

实现是**我们自己的一个源码补丁**：
`patches/uboot/0003-gemini-graphical-boot-menu.patch`

- `board/planet/gemini-pda/menu_ui.c`（新增）：`gemini_menu [delay]` 与
  `gemini_recovery` 两个命令。
- 直接画在 LK 留下的 simple-framebuffer 里，用 U-Boot 自带的 Terminus 16x32 字体
  （`CONFIG_VIDEO_FONT_16X32`）。rot=3 的像素映射与 `console_rotate.c` 的
  `console_putc_xy_3()` 完全一致 ⇒ **不需要** DSI/OVL kick（面板已由 LK 点亮）。
- 条目仍然来自 `bootmenu_N` 环境变量（`title=command`），所以只改 env 就能改菜单。

按键：

- 内置键盘 ↑/↓（AW9523 矩阵 → `INPUT_KEY_UP/DOWN`）移动高亮，按一下即取消倒计时
- Enter / 电源键（Esc、On/Off 那个键）/ 银色侧键 = 启动当前项
- Esc / Ctrl-C = 退出菜单，落回 U-Boot 命令行
- 倒计时期间不按键就启动高亮项（默认第 0 项 = Linux）

菜单项（`include/configs/gemini-pda.h` 的 `CFG_EXTRA_ENV_SETTINGS`）：

```
0. Linux (eMMC, extlinux)        = bootflow scan -b mmc0:29; fastboot usb 0
1. Android (eMMC boot3)          = boot_android
2. Recovery (eMMC recovery)      = gemini_recovery
3. Fastboot (USB)                = fastboot usb 0
4. USB mass storage (eMMC)       = ums 0 mmc 0
5. U-Boot console                = console
6. Reset                         = reset
7. Exit to console               = console
```

`Recovery` 的机制（不要改成写 RTC）：`gemini_recovery` 先往 misc 分区（GPT 名 `para`）
的 `struct bootloader_message.command` 写 `"boot-recovery"`，再 `boot_android recovery`
从 p1 启动恢复镜像；recovery 自己会在 `finish_recovery()` 里清掉该字段，我们的命令在
`boot_android` 返回失败时也会清一次。厂商 LK 的 RTC `PDN1` bit4 检测**没有清除点**
（全树只在 fastboot `oem reboot-recovery` 里置位），写它会导致每次开机都进 recovery。

配色/布局（`menu_ui.c` 顶部，逻辑画布 2160x1080）：

| 元素 | 值 |
| --- | --- |
| 背景 / 条目文字 / 标题 | `#101418` / `#d8dde3` / `#8ab4f8` |
| 选中条 / 选中文字 | `#3b82f6` / `#ffffff` |
| 标题 / 条目 / 状态字号 | 3x / 1x / 2x（16x32 字体） |
| 条目行 | 字高 32 px + 上下各 12 px ⇒ 行高 56 px；整块在 y=196..892 内**垂直居中** |
| 条目宽度 | 标签**水平居中**，选中条宽度 = 最长标签 + 2×72 px（最大 2160−2×80） |
| 倒计时条 | y=996，x=200，宽 1760，高 12 |
| 标题文字 / 副标题 | `Planet Gemini PDA` / `eMMC · extlinux · U-Boot`（`·` 用 CP437 单字节 `0xfa`） |
| 右下角署名 | `Design By HZY`（1x，右边距 40 px，与居中提示行不重叠） |

⚠️ 第 4 项 `ums 0 mmc 0` 会把**整个 eMMC**（含 GPT/lk/nvram）作为 U 盘暴露给主机，
第 3 项 fastboot 也没有分区白名单。这是上游行为，使用时务必确认主机侧不会误写。

倒计时秒数是 `BOOTCOMMAND` 里的参数（`gemini_menu 5`），改长度要改 defconfig 重建；
没有 `/boot/uboot.env` 之类的运行时可配置入口（上游 defconfig 没有
`CONFIG_CMD_IMPORTENV`，`BOOTCOMMAND` 也不读它）。

想在主机上看效果（不用刷机）：`make -C tools/uboot-menu-preview preview`，
用同一套字体/布局/配色渲染成 `preview/menu-*.png`；改 `menu_ui.c` 后也可以用同一份源码
在宿主上渲染核对（方法见 `tools/uboot-menu-preview/README.md`）。

⚠️ 增量重绘的坑（2026-12-13 真机踩到）：窄选中条下如果“移动选择”只重画受影响行的
**文字**，旧蓝条会留在字形周围（每被选过一次就多一条，最后整列变蓝、字形背后是深色小方块）。
`draw_item()` 必须**无条件整行填背景**，选择变化时直接 `draw_full()`，别做逐行局部刷新。

⚠️ 选中条里的**黑色竖线**是 dcache 没写回（2026-12-13 真机定案）：`CONFIG_VIDEO_DAMAGE=y`
时 `video_sync()` 只清 `priv->damage` 矩形（`drivers/video/video-uclass.c` 的
`video_flush_dcache()`），而我们从不调用 `video_damage()`，于是 `video_sync()` **什么都不清**——
自己画进 fb 的像素留在脏 cache line 里，只有被自然淘汰时才落到 DRAM，没淘汰的那些行
就还显示旧内容（1 个逻辑像素宽 × 16 像素高 = 64 B = 一条 cache line，与实测黑线长度一致）。
修法是 `fb_sync()`：先 `video_damage(vid, 0, 0, priv->xsize, priv->ysize)` 再
`video_sync(vid, true)`，让这次同步真的把扫描区（4352×2160 ≈ 9.4 MB）写回。
判据：把 `menu_ui.c` 的菜单帧用宿主渲染核对时是干净的（`magick -rotate 90` 后选中条内
不含任何非蓝/非白像素），而设备上有黑线 ⇒ 一定是同步/显示链问题，不是绘制问题。

选中条目后按下的命令输出会盖在菜单上（`stdout` 含 `vidconsole`），所以 `run_entry()` 与
`do_gemini_recovery()` 在 `run_command()` 前后用 `console_mute()/console_unmute()` 把
`stdout`/`stderr` 临时换成 `serial`，命令返回再恢复（`print` 日志只在串口上出现）。

与 titan2-boot 的逐项对比、"能不能照抄"的评估见
[docs/UBOOT-MENU-VS-TITAN2-CN.md](UBOOT-MENU-VS-TITAN2-CN.md)。

## 5. `reboot bootloader` → fastboot（远程刷机通道）

内核 `drivers/rtc/rtc-mt6397.c` 的 reboot-mode 回调在收到 `reboot bootloader`
时把 magic `0x2000` 写进 MT6351 RTC 的 `PDN1`（0x402c，bit13）；下一级 U-Boot 在
`gemini_check_fastboot_request()` 里读 PDN1、清掉该位（一次性的）、再进
`fastboot usb 0`。这样**不用按键**就能从 Linux 远端切到 fastboot 重刷。

- DT：`patches/dts/mt6797-gemini-pda-linux-gemini.dts` 的
  `&rtc { mode-bootloader = <0x2000>; };`（内核侧改动，U-Boot 用上游代码）。
- 判据：`reboot bootloader` 后主机 `lsusb` 出现 `18d1:4ee0`；
  `fastboot oem run "boot_android boot3"` 可以远程启动系统。

## 6. extlinux 条目（p29）

rootfs 的 `/boot` 由 `scripts/rootfs/build.sh` 放入：

```
/boot/Image                       # 未压缩 Image（booti 不能吃 gzip）
/boot/mt6797-gemini-pda.dtb       # 板级 DTB（U-Boot 会修正 /memory、拷 LK 预留区）
/boot/initramfs.cpio.gz           # ⚠️ 必需，见下
/boot/extlinux/extlinux.conf
```

`extlinux.conf`：

```
DEFAULT arch
TIMEOUT 30
LABEL arch
  KERNEL /boot/Image
  FDT /boot/mt6797-gemini-pda.dtb
  INITRD /boot/initramfs.cpio.gz
  APPEND console=tty0 root=LABEL=GEMINIROOT rootwait rw
```

### ⚠️ `INITRD` 不是可选项（2026-12-04 踩了一天）

`root=LABEL=GEMINIROOT` 是**文件系统卷标**，内核自己只解析 **GPT 分区标签**
（PARTLABEL/UUID），解析不了 fs label，于是 `booti` 走完只报：

```
VFS: Cannot open root device "LABEL=GEMINIROOT" or unknown-block(0,0): error -19
Kernel panic - not syncing: VFS: Unable to mount root fs on unknown-block(0,0)
```

`panic=5` + LK 留下的 RGU 看门狗 → 显示几秒内核日志就复位，**无限循环**，
而且 `console-ramoops` 里能看到完整 panic（`/sys/fs/pstore/console-ramoops-0`，
`pstore: backend (ramoops) writing error (-28)` 说明 ramoops 满了）。

真正挂载 rootfs 并 `switch_root` 的是 `initramfs/init`（busybox 脚本，按
GEMINIROOT 卷标找分区）。所以 extlinux 条目**必须**有 `INITRD`。

⚠️ 本内核 `CONFIG_CMDLINE_FORCE=y`，**bootloader 的 cmdline 会被完全忽略**，
所以 `APPEND` 里的内容其实不生效（root/maxcpus 等都来自编译内置 cmdline）。
保留它只是文档作用；要改内核参数得改 `patches/config/gemini.fragment` 重新构建。

`bootflow scan -b` 的分区号是**十进制**（`mmc0:29`），与 `load`/`fs` 的
十六进制（`0:1d`）不同——这是 U-Boot 里两套解析器，踩过两次。

### 唯一的源码补丁：extlinux 路径回放 LK 的 `/chosen`（`patches/uboot/0001`）

LK 把硬件校准数据**只**通过自己 control FDT 的 `/chosen` 交给操作系统：
`atag,devinfo`（efuse 103 words）、`atag,ptp`/`atag,masp`、`atag,videolfb`、
`atag,mdinfo`、`atag,mem`、`atag,boot_voltage`、`atag,fg_swocv_*`、
`atag,imix_r`、`atag,boot`、`atag,shutdown_time`、`atag,two_sec_reboot`、
`non_secure_sram`、`ccci,modem_info_v2`、`bootph-all`（共 22 个属性）。

上游 `boot_android` 命令会调 `gemini_copy_lk_chosen()` 把它们并进内核 DTB，
但**默认的 extlinux/`booti` 路径不走这段代码**——它加载 `/boot/` 里那份
DTB，`/chosen` 只有 extlinux 自己的 `bootargs`/`linux,initrd-*`。结果：

- `firmware:atag-devinfo`（`drivers/nvmem/mediatek-atag-devinfo.c`）拿不到
  `atag,devinfo` → `-ENODEV` → nvmem provider 不注册；
- 依赖它的 `cpu-efuse-identity@58`/`calibration-data@0` 全 deferred：
  `11015000.dvfsp-handoff`、`1100e000.i2c`（→ DA9214 → `a72-power`/`cci`）、
  `13040000.gpu`、`1100b000.thermal`；
- 于是没有 cpufreq（`/sys/devices/system/cpu/cpufreq/` 为空）、没有 GPU
  devfreq（KWin 掉到 llvmpipe 软件渲染）、A72 不上线、thermal 无传感器；
- `cpufreq-dt-order.service` 空等 90 s（等 `a72-power`），启动从 ~11 s 变成
  3 分钟以上。

**修法**：`patches/uboot/0001-mediatek-mt6797-replay-lk-chosen-on-extlinux-boot.patch`
在 `arch/arm/mach-mediatek/mt6797/init.c` 的 `ft_board_setup()` 里、
`if (env_get("gemini_android")) return 0;` 之后调用本文件内新增的
`gemini_copy_lk_chosen(blob, lk)`（逻辑同 `boot_android.c`，`lk = gd->fdt_blob`）：

- **跳过** `bootargs`、`linux,initrd-start`、`linux,initrd-end`、`u-boot,version`
  ——这些属于当前启动流程（extlinux APPEND / `booti`），不能被 LK 的
  Android 版本覆盖；
- `fdt_setprop()` 失败（例如 blob 空间不足）只打印一句警告，**不返回错误**，
  避免一个塞不下的属性把启动整个搞挂；
- `gemini_android` 分支不受影响（`boot_android` 自己已经拷过）。

`blob` 在 `image_setup_libfdt()` 里已 `fdt_open_into(fdt, fdt, fdt_size + CONFIG_SYS_FDT_PAD)`
（PAD 默认 0x3000 = 12 KiB），LK 这批属性合计约 2–4 KiB，放得下。

**验证**（2026-12-05，A 机）：把 `/boot/mt6797-gemini-pda.dtb` 恢复成不含
`atag,devinfo` 的原版（md5 `21b11f18ff76cb7e31a2b97a4bfd0ad7`），刷入带补丁的
U-Boot 后重启：`/proc/device-tree/chosen/` 里出现完整 22 个 LK 属性，
`atag,devinfo` 仍是 412 B / 103 words（末字 `0x64`），
`/sys/bus/nvmem/devices/mt6797-atag-calibration0` 注册，
`devices_deferred` 只剩 4 个 modem 项（cell 关着，预期），
cpufreq `boost/policy0/policy4/policy8`、`/sys/class/devfreq/13040000.gpu`
（max 442.5 MHz）、A72 cpu8/9 在线，KWin renderer = `Mali-T880 MC4 (Panfrost)`，
启动 **10.9 s**（1.6 s kernel + 9.3 s userspace）。

所以 `/boot` 里的 DTB 必须是**不含** per-device EFUSE 数据的普通板级 DTB——
不要再手工 `fdtput` 注入 `atag,devinfo`（那是 2026-12-05 的临时救急，已由本补丁取代）。

### 补丁 0002：fastboot 充电保活 + 坏启动自恢复（`patches/uboot/0002`）

两项都是从上游 `miromraz/u-boot` 的后续分支移植的（`gemini-charger` 的 8eb22f0、
`gemini-bootfallback` 的 cc819dc/42cd37a/d10bc8d/f3e2421），只取功能，不取它们的调试提交。

**① BQ25896 在菜单 / fastboot 期间保持充电（`gemini_charger_init()`）**

BQ25896 的 REG07 有一个 40 s 的 I2C 看门狗：U-Boot 停在菜单或 `fastboot usb 0` 时没人跟它说话，
寄存器就被复位，输入限流可能掉到 100 mA，电池反而在放电。修法是在 `board_late_init()` 里
（`gemini_disable_emmc_cache()` 之后）通过 i2c0 把 REG00 的 IINLIM 抬到 ≥500 mA（只升不降）、
清 EN_HIZ，REG03 置 `WD_RST|CHG_CONFIG` 并清 OTG，REG07 关掉看门狗。全程 best-effort，
失败只打印不阻塞启动。DTS 为此加了 `i2c0@11007000`（+ APDMA `0x11000100`）与 `charger@6b`，
时钟按 i2c5 的做法建一个 62.4 MHz 的 fixed-clock（LK 已经把门控打开）。

> 验证注意：Linux 的 `bq25890-charger` 驱动 probe 时会重新初始化 REG00，
> 所以**不能用** Linux 侧的 `input_current_limit` 判断 U-Boot 有没有生效；
> 能确认的是 i2c0 访问没把总线搞死（后续每次启动都正常）、以及代码与上游真机验证过的版本一致。

**② 坏启动自恢复（`CONFIG_BOOTCOUNT_LIMIT`）**

内核在接管 RGU 看门狗之前挂死（例如 extlinux 的 DTB 缺失、initramfs 崩）时，
LK 留下的看门狗会复位 SoC，用户就卡在 preloader 循环里。现在：

- 计数存在 **MT6351 RTC SPAR1（`0x4032`）**，因为 warm RGU 复位后 DRAM 不可靠（pstore 也是空的）；
  高字节写 magic `0xbc00`，低字节是计数，`bootcount_store()/bootcount_load()` 覆盖 generic 的弱符号。
- U-Boot **只增不减**（`bootdelay_process()` 里的 `bootcount_inc()`），`bootlimit`/`altbootcmd`
  来自编译进 default env 的 `CONFIG_BOOTCOUNT_BOOTLIMIT=3` 与
  `CONFIG_BOOTCOUNT_ALTBOOTCMD="boot_android boot2; bootmenu 3"`（env 是 `CONFIG_ENV_IS_NOWHERE`）。
- 超过 `bootlimit` 时执行 `altbootcmd`：**先试 `boot_android boot2`**（p30 的 Android boot image，
  与 extlinux 同一个内核，走 `boot_android` 的 `/chosen` 回放），失败再回菜单 —— 不用 `fastboot usb 0`，
  避免"救援命令本身把设备钉在 fastboot 里"。
- **清零由 Linux 做**：`drivers/rtc/rtc-mt6397.c` 在 rtc 设备上暴露 `bootcount` 属性
  （`/sys/class/rtc/rtc0/bootcount`，`patches/kernel-7.3.6/0045`），
  `gemini-bootcount-clear.service` 在 multi-user 达成后写 0。

⚠️ **不要**按 TOPRGU 的 `WDT_STATUS` 锁存判断"这次是不是看门狗复位"：上游 f3e2421 实测
MT6797 的 preloader/LK 在 U-Boot 之前就把锁存清掉了，那样写会让计数每轮归零、fallback 永不触发。
也正因为 U-Boot 只增，**Linux 的清零必须部署**，否则正常启动 3 次后就会进 `altbootcmd`；
即使漏了，`altbootcmd` 指向 `boot_android boot2` 仍能正常启动，不会变砖。

2026-12-05 在 B 机（`7.3.6-gemini`，内核 `#238`）实测：
- 首次启动后 `/sys/class/rtc/rtc0/bootcount` = 1（U-Boot 增），`gemini-bootcount clear` 后为 0；
- 再启动：服务在 multi-user 时清零，journal 有 `bootcount 已清零`；
- `echo 3 > bootcount` 后重启：`/proc/device-tree/chosen/bootargs` 变成 LK 的那串
  （`console=tty0 console=ttyMT0,921600n1 root=/dev/ram … bootopt=64S3,32N2,64N2 …`），
  证明 `bootcount_inc` 把它推到 4、`bootlimit` 生效并走了 `boot_android boot2`；
  随后服务又清零，回到正常 extlinux 路径。

## 7. 构建

```bash
make uboot-gemini        # -> out-gemini/uboot/u-boot-gemini-boot.img
```

- 上游 `miromraz/u-boot` 固定提交 `32c7ef6abca4aab102ce9714c5b414ff27096925`
  （分支 `gemini-disp-quiesce`），tarball sha256 记在
  `out-gemini/uboot/uboot-version.txt`；`scripts/95-build-uboot-gemini.sh`
  默认走 `gh-proxy.com`（本机 codeload 只有 ~43 KB/s 且不支持断点）。
- **源码改动只有一个补丁集**：`patches/uboot/*.patch`（目前 2 个：extlinux
  路径回放 LK 的 `/chosen` 见 §6；fastboot 充电保活 + bootcount 自恢复见
  上一小节）。解包后 `patch -p1 --forward --fuzz=3` 应用，再
  `make gemini-pda_defconfig && make`。没有 overlay、没有变体；defconfig 只由
  0002 加 `CONFIG_BOOTCOUNT_*`。
  上游升级 = 改脚本里的 `UBOOT_SHA` + `UBOOT_TARBALL_SHA256`（或命令行覆盖），
  并确认 `patches/uboot/` 里的补丁仍能应用（脚本在失败时会 `die`）。
- 工具链：`aarch64-linux-gnu-gcc`（Arch extra 包）。
- 产物复制到 `out-gemini/uboot/`：boot image、`u-boot.bin`、control DTB、
  `uboot.config`、版本记录。

## 8. 恢复 / 风险

- **U-Boot 坏了不用 SPFT**：原厂 LK 在 U-Boot 之前按键选择分区——开机只按
  银色侧键 → 直接启动 boot2（p30）的内核；侧键+电源 → boot3。
  所以 p22 损坏最多是"没有菜单"，系统还能从 p30 起来。
- 设备黑屏自恢复循环（preloader 每 ~10-15 s 枚举）时：
  ```bash
  (WAIT_SECONDS=900 nohup env DEVICE_PASSWORD=gemini \
     ./scripts/81-spft-flash.sh -p boot out-gemini/uboot/u-boot-gemini-boot.img \
     > /tmp/spft.log 2>&1 &)
  ```
- 备份：`~/uboot-backup/p{22,30,31}-A-20261202.img.gz`（原厂状态）。
  回滚到原厂 LK 布局：把 `p22-A-20261202.img.gz` 解压刷回 `boot`，
  内核刷回 `boot2`。

## 9. 已知限制（接受上游原样的代价）

- 菜单倒计时秒数写死在 `CONFIG_BOOTCOMMAND="gemini_menu 5"` 里，改要重建 defconfig。
- 图形菜单是最近才加的（补丁 0003），若 framebuffer 不是 rot=3/32bpp 会退回文本菜单。
- 菜单标签（`bootmenu_N` 的 title）是静态的，不显示内核版本。
- 菜单第 4 项 `ums` 暴露整个 eMMC，fastboot 无分区白名单。
- 充电器保活（`patches/uboot/0002`）只做保底：输入限流抬到 500 mA 并关掉看门狗，
  但端口类型仍由 LK 的 BC1.2 结果决定（家里的充电器可能被判成 SDP，只有 500 mA）；
  PD/更高电流协商不在 U-Boot 里做。
- `boot_android` 默认从 `boot3` 启动；如果 boot3 放的是 Linux 内核而不是原厂
  Android 镜像，该菜单项的实际行为取决于镜像格式（Android boot image 头）。
- 菜单只能靠内置键盘/电源/侧键导航；没有串口（板子没引出 UART）。
- 休眠/唤醒与 U-Boot 无关（s2idle 走内核）。
- bootcount 自恢复（`patches/uboot/0002`）依赖 Linux 侧的清零（`gemini-bootcount-clear.service`）。
  如果 rootfs 太旧、没有该服务，正常启动每 3 次会走一次 `altbootcmd` 的 `boot_android boot2`
  —— 仍能正常启动，只是绕开 extlinux 的 `/boot`。
