# Gemini 自编译 LK 走通记录（Android 8 / `k97v1_64_bsp` 线）

> 2026-11-25/26 的工作记录。**核心结论：自编译的 LK 第一次真的启动起来了**
> （`prebuilt/lk-a8/BOOT-WORKING-lk.img`）。目前只剩「LK 自带的显示/背光初始化会卡死」
> 这一件没解决；关掉它就能正常启动 Linux。

这篇文档和 `docs/LK-CN.md` 是两套线：

| | `docs/LK-CN.md` | 本文 |
| --- | --- | --- |
| 源码 | `dguidipc/gemini-lk`（Android 7 dump） | `dguidipc/gemini-lk-android8`（Android 8 BSP） |
| target | `aeon6797_6m_n` | **`k97v1_64_bsp`**（同一块板在 Android 8 里的名字） |
| 构建 | `make lk-gemini` / `scripts/90-build-gemini-lk.sh` | `scripts/91-build-gemini-lk-a8.sh` |
| 结果 | **从来没启动过**（mblock v1 与 preloader 不匹配） | **启动过**（有可刷回镜像） |
| 菜单 | `patches/lk/0002-gemini-boot-menu.patch`（键盘/电源键菜单） | 还没移植，等显示问题解决 |

---

## 1. 为什么会走到 Android 8 这条线

原厂 LK 备份在 `~/p22-backup/lk-p20-b.orig`（512 KiB 整分区，md5
`75652d0f51df0649394c2813bce9c3db`）。把它的可读字符串抽出来比对，得到三个硬结论：

1. **原厂镜像里有 `K97V1_64_BSP` 这个字符串**，同时有两个 LCM 驱动名
   （`aeon_nt36672_fhd_dsi_vdo_x600_xinli`、`aeon_ssd2092_fhd_dsi_solomon`）。
   `dguidipc/gemini-lk-android8` 的 `project/k97v1_64_bsp.mk` 跟 Gemini 的
   `project/aeon6797_6m_n.mk` 几乎逐行一样（同样的 `CUSTOM_LK_LCM` 两面板、
   `MTK_LCM_PHYSICAL_ROTATION=270`、BQ25896/RT9466、verified boot…），
   只有 `TARGET := k97v1_64_bsp` 这一行不同 —— **Android 8 里这块板就叫 k97v1_64_bsp**。
2. **mblock 是 v2**：原厂镜像含 `mblock_sanity_check`、`PL and LK mblock mismatch`、
   `mblock-%d-%s`、`reserved_num` 这些 v2 才有的串；Android 7 那条线的
   `lk/lib/mblock/mblock.c` **一条都没有**，而且 v1 的 `mblock_info_t` 只有 3076 字节、
   v2 约 22544 字节（多了 magic/version/reserved[128]），`BOOT_ARGUMENT` 又内嵌
   `mblock_info` → v1 的 LK 读 boot_reason/part_info 全是错位，这就是老线"黑屏 + 37 s 复位"的根因。
3. **`BOOT_ARGUMENT` 也换代了**：`dram_rank_size[4]` 从 `u32` 变 `u64`（16 字节位移），
   末尾 `extbuck_fan53526_exist` 换成 `pl_imgver_status`、boot tag `0x88610014` → `0x88610015`。

另外原厂镜像是 **2018-12 前后 Planet 的构建**，不是 android8 仓库那个 2019-09 快照
（原厂有 `[GPT_Update]`、`mmc_verify_write_prot_type_by_group`、`APPEND KERNEL CMDLINE`、
`Cannot get custom public key, abort in 5 seconds`；快照里有更新的 mrdump/kdump、`32b/64b kernel detected`、
`DDR reserve mode`、新的 GPT 溢出检查）。payload 大小只差 2.3 KB，同一条代码线的不同修订。

---

## 2. 怎么编译（可复现）

```bash
make lk-a8                 # == ./scripts/91-build-gemini-lk-a8.sh   -> out-gemini/lk-a8.img
./scripts/91-build-gemini-lk-a8.sh --exp37   # 已知能启动的变体     -> out-gemini/lk-a8-exp37.img
./scripts/91-build-gemini-lk-a8.sh --flash 192.168.88.184
```

脚本自己处理四件在原仓库里做不了的事（全部在 `patches/lk-a8/0001-build-with-modern-gcc.patch`）：

1. **`lk/dev/logo/` 是 609 MB 的厂商 BMP** → blobless clone + `sparse-checkout` 排除，
   并把 `dev/logo/rules.mk` 换成 9 行 stub（只提供 `LOGO_IMAGE` 依赖）。
2. **`scripts/drvgen/drvgen.mk` 的 `DWS_FILE` 写死成 Android 源码树路径**
   （`$(PWD)/../../../../../../kernel-3.18/.../k97v1_64_bsp.dws`）→ 改成
   `$(PWD)/target/$(TARGET)/dct/dct/codegen.dws`。
3. **`scripts/dct/DrvGen.py` 是 Python 2** → 用 `python:2.7-slim` 容器跑
   （`scripts/dct/py2.sh` 由脚本按当前目录生成，别用旧的硬编码路径）。
4. **GCC 16 的 11 个硬错误** → `makefile` 加 `-fcommon` 和
   `-Wno-error=implicit-function-declaration / implicit-int / incompatible-pointer-types /
   int-conversion / return-mismatch / declaration-missing-parameter-type`；
   `mmc_core.c` 里 `mmc_set_write_protect/_boot_wp/_user_wp` 的 `Region partition`
   参数改成 `u32 partition`（`Region` 是结构体），头文件补正确的前向声明。

产物是 `lk/build-k97v1_64_bsp/lk.img`（**这棵树只出 `lk.img`，没有 `lk.bin`**，
内含 appsboothd + MTK 头 `88 16 88 58`）。脚本会校验 ≤ 512 KiB 再装到 `out-gemini/`。

DCT 表用 **Gemini 那份**：`target/k97v1_64_bsp/dct/dct/codegen.dws` 被换成
`aeon6797_6m_n` 的（dct_version 2.5 / 2018-05-05 / 147,667 B），
android8 仓库自带的是 2015 年 MT6797 EVB 的通用表（2.2 / 172,068 B）。
这件事本身**不是**启动成败的判据（换表前后都不启动），但引脚/EINT 应该用真机的。

---

## 3. 真正让它启动起来的关键：把 `platform_init()` 里几段旁路掉

启动成功的镜像 `prebuilt/lk-a8/BOOT-WORKING-lk.img`
（358,320 B，md5 `3d65bd62449157291fde601de4d6a58a`，
sha256 `7ee2a888c0b6936309b189050e0512953ea8fe57c193a5fc4825bfd42dcb98e4`，
分区 dsize `0x575a4`）对应 `platform/mt6797/platform.c` 与 `app/mt_boot/mt_boot.c` 里的这些改动：

| 标记 | 位置 | 旁路掉的东西 | 为什么 |
| --- | --- | --- | --- |
| EXP-22 | `platform_init()` | `mt_disp_get_vram_size()` → 固定 `g_fb_size = 2160*1080*4*2` | 它内部 `DISP_GetVRamSize → primary_display_get_width → disp_lcm_probe(NULL,…)`，在 DDP 初始化之前探测面板，卡死 |
| EXP-23 | 同上 | `mt_disp_init()` / `mt_disp_fill_rect()` / `mt_disp_update()`、`drv_video_init()`、`boot_mode_select()`、`mboot_common_load_logo()`、整段 `MTK_SECURITY_SW_SUPPORT`（`sec_func_init` / `seclib_set_oemkey` / `img_auth_stor("logo")` / `img_auth_stor("odmdtbo")`） | 显示链会卡死（见第 5 节）；security 块一旦跑过，后面的 `sec_boot_check()` 才不会卡（现在整段都没跑，`sec_boot_check` 也一并 `#if 0`） |
| EXP-25 | 同上 | `mt_pll_turn_off()` / `mt_dcm_init()` / `md1_power_down()` | 内核会自己初始化，这里动电源/时钟没必要 |
| EXP-26 | 同上 | `mt65xx_bat_init()` | charger/AUXADC 初始化卡死 |
| EXP-27 | 同上 | `rtc_boot_check(false)`、充电开机显示、`mt65xx_backlight_on()`、`mt_disp_update()` | 依赖显示 |
| EXP-37 | `boot_linux_fdt()`（`app/mt_boot/mt_boot.c`） | `target_atag_videolfb(fdt)` | 它读 LK 的显示全局量（宽高/VLFB），显示没初始化就崩 |
| — | `boot_linux_from_storage()` | `sec_boot_check()`（`#if 0`） | 安全库没初始化 |

**旁路这些之后，LK 完整跑到了 `boot_linux()`，内核正常启动**：EXP-37 里用户听到
「7 声 + 停顿 + 28 声」= 35 个标记全部响过，设备随后 WiFi 上线、`uname -r` = 7.3.6-gemini、
`systemctl is-system-running` = running、`/dev/mmcblk0p20` 头部 `8816 8858 a475 0500`
（就是我们的镜像），10 核、声卡、摄像头/VDEC/GNSS/FM 节点都在。

> ⚠️ 这说明 **LK 这一层根本没有"内核需要的东西"**：内核自己把面板、时钟、电源全部重新初始化。
> 反过来说，想保住 **启动菜单**（要画字）就必须把显示修好 —— 这是现在唯一剩下的活。

---

## 4. 探针方法论（血泪，别重复踩）

给 LK 做黑盒定位只有两条可靠通道，其余都会骗人：

### 4.1 振动计数：能做粗略定位，但**不能当结论**

- `gemini_beep(n)`（定义在 `platform/mt6797/platform.c`，**必须非 static**，`mt_boot.c` 里
  `extern void gemini_beep(int n);` 用；在 `mt_boot.c` 里自己定义会链接失败
  `undefined reference to pmic_set_register_value`）。
  每次 250 ms 振 + 250 ms 停；**必须在每次循环里 `mtk_wdt_restart()`**，否则 10 s 的 MTK 看门狗
  会在标记之间把设备复位，"听到第 N 声就停了"其实是看门狗干的（这个坑浪费了两轮实验）。
- 实测这个通道在标记 ≤ 12 个时比较准（12 声和代码完全对得上），但 17 个以上绝对数会漂
  （9/12/17/20/21 都出现过误报）。**给出"停顿结构"比给总数可靠**：
  例如 "5 声 → 停顿 → 3 声" 里的停顿正好是 `compare_id()` 读面板 ID 的那几秒。
- 振动常开（`VIBR_EN=1` 后死循环）**不适合当"到达"信号**：实测听不出"持续长振"
  （可能 PMIC 有硬件自关断），别再用。

### 4.2 看门狗到期时刻：**客观、无需人参与**，首选

- `gemini_hang_long()`：`mtk_wdt_set_time_out_value(31)` + `mtk_wdt_restart()` + `while(1)`。
  超时 = `v * 2048 ms`，31 → 63 s。放在被测点，然后**主机侧轮询 `lsusb` 看 preloader
  `0e8d:2000` 重现的间隔**：
  - 周期 ≈ 70 s（= 63 s + preloader 初始化）→ **到了这一点**
  - 周期不变（~28 s）→ **没到**
  设备会自己复位，不需要按电源键，也不需要用户听声音。
- "挂死"型探针（`mtk_wdt_disable(); while(1);`）也给结论，但**必须人工长按电源 11 s** 才能恢复，
  只在必须时用；而且 `mtk_wdt_disable()` 一执行，之前那套"24 s 基线 / +13 s"的经验全作废
  （实测关掉 MTK 看门狗后整机是不复位的死挂）。
- 复位周期为什么是 ~28 s：`platform_early_init()` 里的 `mtk_wdt_init()` 会武装 10 s 看门狗，
  之后任何一次 `mtk_wdt_restart()` 都会把它推后；观察到的周期 = preloader 初始化 + LK 实际执行时间，
  **不是** "固定 24 s + 我们加的延时"（那套加法模型已被证伪：50/100/400/1000 圈的忙等延时都是 37 s，
  因为 10 s 看门狗先到了）。
- `gemini_mark_reset()`（忙等 + `mtk_arch_reset(1)`）**无效**：这颗硬件的
  `MTK_WDT_SWRST`（base + 0x14 写 0x1209）不产生复位，只会把设备留在死循环里。
- **别用 `clk_summary` / DDP 相关 debugfs 做判据**：读 VDECSYS 门控状态会让整机挂死。

### 4.3 反汇编的两个规矩

- `arch/` 层（`crt0.S`、`arch_early_init`、`platform_init_mmu`）是 **A32** → `objdump -b binary -m arm`；
  `app/kernel` 层（`kmain`、`platform_early_init`、`mt_boot`）是 **Thumb-2** → 加 `-M force-thumb`。
  用错会看到 `vmla.f32` 之类的假差异。
- 正确的取 payload 方式：`objcopy -O binary build-k97v1_64_bsp/lk /tmp/a8-payload.bin` 再 `--adjust-vma=0x46000000`；
  直接对 `lk.img` 按偏移算虚拟地址会错位（它前面还有 appsboothd）。

### 4.4 编辑代码时的两个坑

- **python heredoc 里的 anchor 不匹配会直接抛异常、文件根本没写**，但很多人会接着去刷旧镜像
  （`lk.img` 还是上一次的大小/时间）。规矩：编辑脚本必须打印 `EXP-NN ok`，
  并且刷之前确认 `ls -l build-k97v1_64_bsp/lk.img` 的大小+时间变了。
- `-Wno-error=*` 掩盖了一批警告（`arm_mmu_va2pa` 的 int↔pointer、`mdelay` 隐式声明等），
  改动时留意。

---

## 5. 现在卡在哪：LK 的显示/背光（EXP-38 … EXP-43）

目标：让 LK 能画字（启动菜单要 `video_printf` → 需要 `drv_video_init()` 的 fbcon + 背光）。

把第 3 节里的显示旁路去掉（`mt_disp_init` + `fill_rect` + `update` + 背光 + `drv_video_init`
+ `video_printf`），在关键点撒标记，实测结果（B 机，面板 NT36672E）：

| 实验 | 内容 | 结果 |
| --- | --- | --- |
| EXP-38 | 恢复 `mt_disp_init()`+`fill_rect`+`update`，在 `disp_lcm.c` 里 5 个标记 | 8 声；`#30a/#31a/#31b/#31c/#31d`（进 probe → DSI path 初始化 → `init_power()` → `compare_id()` 之前）都过，`compare_id` 后面有停顿 |
| EXP-39 | 加 `drv_video_init()` + 标记 `#30d` | 仍 8 声 → `#30d` 没响 |
| EXP-40 | 加 `video_printf("…OK")` + `mt_disp_update` + `#30e` | 仍 8 声，屏幕无字 |
| EXP-41 | 加 `mt65xx_backlight_on()` + `#30c2` | 仍 8 声，**无背光无字** |
| EXP-42 | 在 `#30c` 后放"振动常开"终端标记 | 仍 8 声，"长振"听不出来 → 该通道不可用（见 4.1） |
| EXP-43 | 整条显示链跑完 + `gemini_hang_long()`（WDT 63 s） | preloader 周期 **仍是 29 s**（19/48/77/106/136 s）→ 没到链尾 |

**读法**：8 声 = `#30a` + `#31a..31e`（5 个）+ `#30b` + `#30c`，即
`mt_disp_init()`（含 `disp_lcm_probe` → `init_power` → `compare_id` → 返回）
和 `mt_disp_fill_rect()` / `mt_disp_update()` **都执行完了**；
EXP-43 的客观周期又说明**死在这之后**。所以现在的怀疑顺序是：

1. **`mt65xx_backlight_on()`**（`mt_leds.c:464` → `get_cust_led_default_level()` →
   `mt65xx_leds_brightness_set(MT65XX_LED_TYPE_LCD, level)` →
   `MT65XX_LED_MODE_CUST_BLS_PWM` → `disp_bls_set_backlight()` →
   `disp_pwm_init()` → `ddp_enable_module_clock(DISP_MODULE_PWM0)` + 写 PWM 寄存器）。
   这颗板子的 `lcd-backlight` 就是 `led_mode 5`（BLS PWM）。
2. 其次才是 `drv_video_init()`（纯内存 + `video_hw_init()`，理论上不该挂）。

**下一次的第一件事**（不要凭猜）：把背光那两行去掉、只留 `drv_video_init()`，
在它后面放 `gemini_hang_long()`，用 4.2 的周期判据量一次 —— 一次实验就能把
"背光 vs fbcon" 分开。如果 fbcon 能过，再单独查 BLS PWM（`ddp_pwm.c` 里
`get_cust_led_list()` 用的是静态默认表而不是 DTS 表，也要看一眼）。

> 另外：`disp_lcm_probe()` 在 `_lcm_count() > 1` 且 `plcm_name == NULL` 时会走
> `compare_id()` 逐个探测（LKB 里两个面板驱动都在）。B 机的面板是 **NT36672E**
> （内核日志 `panel-novatek-nt36672e … Gemini LCM`，且 `solomon-ssd20xx 3-0053:
> board has no SSD2092 LCM`），A 机可能不同批次，**不要只留一个驱动**。

---

## 6. 设备状态与刷机

- B 机（`0x5b3ff93b`，`192.168.88.184` / `10.15.20.83`）在本文档写成时**已刷回原厂 LK**：
  `head -c 8 /dev/mmcblk0p20` = `8816 8858 0893 0600`，整分区 md5
  `75652d0f51df0649394c2813bce9c3db`，`uname -r` 7.3.6-gemini、`running`。
- 刷回原厂那份的命令（**默认先用它**）：
  ```bash
  ./scripts/81-spft-flash.sh -p lk ~/p22-backup/lk-p20-b.orig
  ```
- 设备在自己循环重启（黑屏、`~28 s` 一次 preloader）时，**不用 `--reboot`、也不用按电源键**：
  ```bash
  (WAIT_SECONDS=900 nohup env DEVICE_PASSWORD=gemini \
     ./scripts/81-spft-flash.sh -p lk out-gemini/lk-a8.img > /tmp/spft.log 2>&1 &)
  grep -E "flashed|下载中|failed" /tmp/spft.log
  ```
- 只有**挂死**（探针 `mtk_wdt_disable(); while(1);`）才需要人长按电源 11 s；
  正确姿势是先把 SPFT 用 `WAIT_SECONDS=900` 挂到后台，再让人短按开机。
- **SPFT 写入很快是正常的**：403–512 KB 用 4–26 s 都是真的，
  判据是日志里的字节数（例如 `354.82K` = 363,344 B）或起来后读回 md5，
  **不是**耗时。

---

## 7. 下次继续的清单

1. **显示二分（1 次实验）**：去掉 `mt65xx_backlight_on()`，`drv_video_init()` 后放
   `gemini_hang_long()` → 看周期 29 s 还是 70 s。
2. 如果 fbcon 通过：单独查 BLS/PWM 背光（`ddp_pwm.c`、DTS `led@6` 的 `led_mode 5`、
   `get_cust_led_list()` vs `get_cust_led_dtsi()`），以及 `mt_disp_update()` 之后
   DDP 是否真的把 fb 送上了屏（可能要用 1 s 间隔连续改 fb 看屏）。
3. 显示通了以后，把 Android 7 线里已经写好的菜单/键盘移植过来：
   - 菜单：`~/src/gemini-lk-full/lk/app/mt_boot/gemini_menu.c`（9515 B）+
     `patches/lk/0002-gemini-boot-menu.patch` 里的 `mt_boot.c` 改动
     （`g_gemini_boot_part[16]` 选 boot/boot2/boot3）；
   - 键盘：`gemini_kbd.c`（AW9523 @ i2c5 0x5b 位翻转扫描）—— Android 8 树里没有，
     但 `i2c_hw_init()` 是有的，接口照搬即可。**注意**：Android 7 那版的键盘扫描把非活动列
     推挽拉高，同行双键会丢（见 `docs/DESKTOPS-CN.md`「同一行的两个键不能同时按」），
     移植时改成高阻。
4. `sec_boot_check()` 目前被 `#if 0` 掉。如果以后要恢复 verified boot，
   必须先让 `platform_init()` 里的 `sec_func_init/seclib_set_oemkey/img_auth_stor` 跑起来，
   否则一定卡；而那两个 `img_auth_stor` 在签名不匹配时会 `dprintf("<ASSERT>")` + `while(1)`。
5. 这套 a8 线的完整当前状态（含全部探针）在 `~/src/gemini-lk-a8`
   （`patches/lk-a8/0002-gemini-bringup-probe-wip.patch` 就是它的 diff，
   加上 `0001` 一起 `patch -p1` 到 `gemini-lk-android8` 的新 clone 上即可复现）。
   能启动的那份树在 `~/src/gemini-lk-a8.run1`。

---

## 8. 关键文件与命令速查

```text
scripts/91-build-gemini-lk-a8.sh         构建（--exp37 出可启动变体，--flash 刷机）
patches/lk-a8/0001-build-with-modern-gcc.patch   logo stub / DWS 路径 / GCC 16 / mmc 签名
patches/lk-a8/0002-gemini-bringup-probe-wip.patch 探针与旁路的完整现状
prebuilt/lk-a8/BOOT-WORKING-lk.img        已知能启动的镜像（+ sha256）
~/p22-backup/lk-p20-b.orig                原厂 LK 备份（回滚用）
~/src/gemini-lk-a8{,run1}                 工作树 / 可启动树（bat 之外的持久副本）
```

- 构建产物：`lk/build-k97v1_64_bsp/lk.img`（**不是 lk.bin**）
- 头部判据：`head -c 16 … | xxd` → `8816 8858 <dsize LE> 6c6b`
- 设备读回：`ssh root@<ip> 'head -c 16 /dev/mmcblk0p20 | xxd; md5sum /dev/mmcblk0p20'`
- target 符号：`kmain 0x460217c4`、`platform_early_init 0x46001b74`、`platform_init 0x46001ba4`
  （地址随改动变，用 `arm-none-eabi-nm build-k97v1_64_bsp/lk` 现查）
