# Gemini 的 LK（MTK 引导程序）与启动菜单

`make lk-gemini` 从 `https://github.com/dguidipc/gemini-lk` 编译出这台机器真正的
**第一级引导程序 LK**（MediaTek 的 little kernel，就是开机 logo 之前那段），并在里面
加了一个启动菜单——**键盘方向键 + Enter / 数字键**可选，键盘没反应时**电源键**也能操作
（轻按换项、按住 1.2 秒启动）。刷它只需要写 512 KiB 的 `lk` 分区。

```
make lk-gemini                              # -> out-gemini/lk.bin（带菜单）
make lk-vanilla                             # -> out-gemini/lk-vanilla.bin（原厂行为）
./scripts/81-spft-flash.sh -p lk out-gemini/lk.bin --reboot 10.15.20.83
```

## 1. 这个工程是什么

`dguidipc/gemini-lk` 是 Gemini 厂商 LK 的源码 dump，分支按机型分：

| 分支 | 说明 |
| --- | --- |
| `Gemini_x25_12062018` | 早期快照，**只有** `aeon_nt36672_fhd_dsi_vdo_x600_xinli` 面板 |
| `Gemini_x27` / `Gemini_x27_12062018` | 加了 `aeon_ssd2092_fhd_dsi_solomon`（= 内屏损坏后 i915 日志里那个 SSD2092 面板），以及 SIM 热插拔 EINT |
| `Gemini_WIFI` / `Gemini_WIFI_12062018` | 与 `Gemini_x27` 代码相同，只是 DCT 里没有 SIM 热插拔（WiFi 版没有 SIM 槽） |

工程名是 `lk/project/aeon6797_6m_n.mk`（`PLATFORM=mt6797`，target `aeon6797_6m_n`）。
设备上原来那份 LK 和我们编出来的版本字符串一致（两个面板驱动都在），所以 `Gemini_x27`
是可用的基线。`Gemini_x27` 与 `Gemini_WIFI` 的差异只有 `dct/codegen.dws` 里 20 行 SIM EINT，
LK 启动路径根本不用它，用哪个都一样。

## 2. 为什么不能直接 `make`

原样 dump 缺三样东西，`scripts/90-build-gemini-lk.sh` 全部处理掉了：

1. **`lk/dev/logo/` 是 609 MB 的厂商开机图 BMP**（每个 11 MB，几十个）。
   我们用不到（开机图在独立的 `logo` 分区里，刷 `lk` 不会动它），所以 clone 用
   `--filter=blob:none` + sparse-checkout 排除该目录，再放一个 9 字节的 stub
   `dev/logo/rules.mk`（只提供 `LOGO_IMAGE` 这个构建依赖）。
   ⚠️ 别去下整个仓库：GitHub 到这边的大文件传输一直断（codeload 4–5 MB 就 EOF），
   blobless clone 只有 216 KB，一次就成。
2. **`scripts/dct/DrvGen.py` 是 Python 2**，负责从
   `target/aeon6797_6m_n/dct/dct/codegen.dws` 生成 `cust_kpd.h`、`cust_gpio_boot.h`、
   `cust_gpio_usage.h`、`cust_adc.h`、`cust_eint.h`、`pmic_drv.[ch]` 这些**仓库里没有的头文件**。
   宿主机只有 Python 3，所以脚本生成一个 wrapper，用 `docker run python:2.7-slim` 跑它。
3. **代码是 2018 年的，现在的 GCC 16 直接报错**：隐式函数声明/隐式 int（GCC 14 起是错误）、
   头文件里的试探性定义（GCC 10 起 `-fno-common`）、`mmc_core.c` 的 `Region` 与头文件
   `u32` 类型冲突。`patches/lk/0001-build-with-modern-gcc.patch` 加了
   `-fcommon` + 一组 `-Wno-error=...`，并给 `mmc_core.[ch]` 补了前向声明、统一了签名。

构建产物：`lk/build-aeon6797_6m_n/lk.bin`（**已经是带 MTK 镜像头的最终镜像**，
magic `88 16 88 58` + `lk` 名字，和分区里那份结构一致），470 336 字节，
`lk` 分区是 512 KiB，剩约 53 KiB。

## 3. 启动菜单（`patches/lk/0002-gemini-boot-menu.patch`）

原厂 LK 其实已经能按按键从 `boot` / `boot2` / `boot3` / `recovery` 里选一个启动
（`mt_boot.c` 里用 `mtk_detect_key(17)` 之类判断），但那两个是**音量键**，Gemini 上没有。
本补丁换成两路输入：

**① 键盘**（`app/mt_boot/gemini_kbd.c`）

键盘整块挂在 I2C5 的 **AW9523 GPIO 扩展器（0x5b）** 后面，P0 的 8 根是矩阵行、
P1 的 7 根是列，内核是用 `gpio-matrix-keypad` + `aw9523` pinctrl 驱动扫描的。
LK 里没有这个驱动，所以这个文件直接走 MT6797 的 I2C 控制器复刻同一套扫描：

| 步骤 | 做法 |
| --- | --- |
| 复用引脚 | `GPIO240/241`（SDA5/SCL5）mux 成功能 1，打开内部上拉 |
| 释放复位 | `GPIO58` = 输出高（内核只在硬复位时把它拉低） |
| 认芯片 | 读 `0x10` 应为 `0x23` |
| 配置 | `0x11 GCR=0`、`0x06/0x07` 屏蔽中断、`0x02/0x03` 输出全高、`0x04=0xff`（行=输入）、`0x05=0x00`（列=输出） |
| 扫描 | 逐列拉低 → `udelay(200)` → 读 `0x00`，某位为 0 即该行该列闭合 |
| 键表 | 和板级 DTS 的 `linux,keymap` 一字不差，56 项（含 4 个 `KEY_ESC` 空位） |

**初始化失败不会影响开机**：认不到芯片、或"所有列拉高时行不是 `0xff`"（说明行上拉缺失/短路，
继续扫会每轮都报一个假按键）就放弃键盘，菜单上直接写 `keyboard: no answer - use the power key`。

**② 电源键**（MT6351 PMIC，SoC 唯一能读到的键）：**轻按 = 换下一项，按住 ≥1.2 秒 = 立刻启动**
（PMIC 要 11 秒才硬复位，1.2 秒安全）。

菜单行为：

| 操作 | 效果 |
| --- | --- |
| 开机后 3 秒内不碰 | 启动高亮项（默认 `boot`），正常开机只慢 3 秒 |
| 倒计时中按任意键 | 进菜单（倒计时停住）；按 `1`~`6` 则直接启动对应项 |
| 菜单里 `↑`/`↓`（或电源键轻按） | 换项 |
| 菜单里 `Enter` / `Esc` / 空格 | 启动当前项 |
| 菜单里 `1`~`6` | 直接启动第 1~6 项 |
| 菜单放着 20 秒 | 启动高亮项（不会卡死在菜单里） |

菜单条目：

```
>> 1. Linux      (boot)          ← 分区 boot   (p22)，默认
   2. Linux      (boot2)         ← 分区 boot2  (p30)
   3. Linux      (boot3)         ← 分区 boot3  (p31)
   4. Recovery   (recovery)      ← 分区 recovery (p1)
   5. Fastboot   (USB download)  ← 进 fastboot，等 USB 下载
   6. Power off
```

屏幕底部还会显示诊断信息，第一次刷完看这里就知道有没有成功：

```
keys: up/down select, enter or 1-6 boot
power key: tap = next, hold 1.2 s = boot
keyboard: AW9523 ok (id 0x23)        ← 或 "no answer - use the power key"
last key: row 6 col 5 code 28        ← 最后一次按到的矩阵格子与 linux keycode
booting Linux      (boot) in 2 s
```

同样的信息在串口/内核日志里：`[GEMINI_KBD] chip id 0x23`、`[GEMINI_MENU] keyboard available`、
`[GEMINI_MENU] selected: Linux (boot2)`。

实现上：`app/mt_boot/gemini_menu.c` 的 `gemini_boot_menu()` 在 `mt_boot_init()` 里
（`g_boot_mode == FASTBOOT` 判断之前）调用，用 `video_printf` 在 LK 的帧缓冲控制台上画，
`mdelay(20)` 轮询两路输入。选择 `boot2`/`boot3` 时写全局 `g_gemini_boot_part`，
`mt_boot.c` 里那两处加载内核改成用它，于是**三系统启动**成立
（例如 Arch 在 `boot`、Kali 在 `boot2`、救援 initramfs 在 `boot3`，
用 `./scripts/81-spft-flash.sh -p boot2 <img>` 往对应分区刷内核）。

## 4. 刷机、验证、救砖

只写 `lk` 分区（512 KiB，几秒钟）：

```bash
./scripts/81-spft-flash.sh -p lk out-gemini/lk.bin --reboot 10.15.20.83
```

刷之前**先备份原厂 LK**（读写不要用 dd 回写，`lk` 被 preloader 写保护，必须走 SPFT）：

```bash
ssh root@10.15.20.83 'dd if=/dev/mmcblk0p20 bs=64k' > lk-p20.orig   # lk
ssh root@10.15.20.83 'dd if=/dev/mmcblk0p21 bs=64k' > lk-p21.orig   # lk2（与 lk 内容相同）
```

出问题怎么回滚：`lk` 坏了设备起不来，但**preloader 每次上电仍会枚举约 2 秒**，
所以照样能刷回去（必要时先长按电源 11 秒冷复位再刷）：

```bash
./scripts/81-spft-flash.sh -p lk lk-p20.orig --reboot 10.15.20.83
```

判断刷没刷上：

```bash
# 分区里的镜像大小变了：header 第 5–8 字节 = payload 大小
ssh root@<ip> 'dd if=/dev/mmcblk0p20 bs=1 count=8 | xxd'
#   原厂 0816 8816 ... -> payload 0x00069308 = 430344
#   我们 8816 8858 142b 0700 -> payload 0x00072b14 = 469780
```

菜单看得见就说明新 LK 跑起来了；`dmesg`/串口里 `[GEMINI_MENU] selected: ...` 是它打的。

## 5. 改代码之后

LK 源码本身放在独立仓库里，工程只保存补丁：

```
~/src/gemini-lk-full          # git clone --filter=blob:none，分支 gemini-x27
   └─ 改 lk/app/mt_boot/*.c、lk/makefile ...
tools/lk-regen-patches.sh     # 重新生成 patches/lk/*.patch
make lk-gemini                # 用补丁在 out-gemini/lk-src 里重新构建
```

`tools/lk-regen-patches.sh` 把工作树相对上游的改动拆成两个补丁（新文件按 `/dev/null`
diff 手工生成，因为它们在 checkout 里是未跟踪文件），改完记得 `make lk-gemini`
跑一遍——它会先 `git checkout -f` + `git clean -qfd` 回到上游、再打补丁，
所以补丁没生成全就会立刻报错，不会悄悄用旧代码。

## 6. 已知限制

- **触摸和音量键在 LK 阶段仍然没有**：触摸屏是 I2C 上的独立控制器，音量键在 keyd 里
  （Fn+C/Fn+V），两者都不在启动菜单的支持范围内；键盘可以（见上）。
- **键盘驱动是轮询式**：7 列 × (I2C 写 + 200 µs + 读) ≈ 每轮 4~5 ms，配合
  `mdelay(20)` 的一轮约 25 ms，按键响应足够，但按住不会连发（要连按）。
- 菜单文字用 LK 自带的 fbcon 字体，1080×2160 / 旋转 270（`MTK_LCM_PHYSICAL_ROTATION = 270`），
  布局按行居中，不依赖具体分辨率。
- `logo` 分区没动，所以开机图还是原来的；`make lk-gemini` 产出的 `logo.bin` 是空的 stub。
- LK 里的 `MTK_SECURITY_SW_SUPPORT`/`MTK_VERIFIED_BOOT_SUPPORT` 沿用厂商工程配置；
  这台机器的 verified boot 本来就是关的（我们一直在刷未签名的 `boot.img`）。

### ⚠️ 恢复这项工作时必须先改扫描极性（2026-11-03 内核侧实测）

`gemini_kbd_scan()` 现在是 `OUT1 = ~(1 << col)` + `OUT0 = 0xff`，
也就是**把没被选中的列推挽驱动成高电平**。内核的 `matrix-keypad` 原来也是这么干的
（`drive-inactive-cols`），结果在真机上**同一行的两个键不能同时按**：
`Fn+M`、`Fn+空格`、`Fn+.`、`Fn+,`、甚至 `M+空格` 全都会丢第二个键
（`M`、空格、`.`、`,`、`Fn`、`Alt`、`Ctrl` 都在行 4）。

修法是"非活动列保持高阻"：逐列把 CONF1（0x05）的对应位清 0 变输出、其它位保持 1（输入），
驱动完立刻恢复 `CONF1 = 0xff`。内核侧已经这样改好（删掉了 DTS 的 `drive-inactive-cols`），
详见 `docs/DESKTOPS-CN.md` 的「同一行的两个键不能同时按」一节，
复现/验证工具是 `tools/kbscan-i2c.py`。**不先改这一条，LK 菜单的键盘方向键（在行 5）
虽然能用，但任何同行的组合键都会静默失灵。**

## 7. 当前状态：**已突破**（2026-11-25/26）

> **这一节记录的"从没启动过"只对 Android 7 线（`dguidipc/gemini-lk` + `aeon6797_6m_n`）成立。**
> 厂商 preloader 是 **Android 8 BSP**（mblock v2 + 64 位 `dram_rank_size[]` 的 BOOT_ARGUMENT），
> 而这条线是 mblock v1，`BOOT_ARGUMENT` 结构错位 → 黑屏 + 固定周期复位。
>
> **换到 Android 8 线的同名 target（`k97v1_64_bsp`）之后，自编译的 LK 已经能启动 Linux**，
> 见 **`docs/LK-A8-PORT-CN.md`** 与 `scripts/91-build-gemini-lk-a8.sh`
> （成果镜像 `prebuilt/lk-a8/BOOT-WORKING-lk.img`，md5 `3d65bd62449157291fde601de4d6a58a`）。
> 目前那份是**关掉 LK 显示初始化**换来的；剩下的活是修显示/背光，然后把本节第 3 节里的菜单
> 与键盘移植到 a8 树上。
>
> 下面这些 2026-11-03 的观察仍然有价值（探针方法论、看门狗语义、镜像头比对），保留作历史记录。

自编译的 LK（Android 7 线）**一个都没能启动**，该线工作暂停。

### 已经确认的事实

- 构建链路是通的：`scripts/90-build-gemini-lk.sh` 能出 `lk.bin`（470 KB，分区 512 KB），
  打补丁、`-fcommon`、`-Os` 都能编过，`--beacon` / `--vanilla` 产物分开命名。
- **刷写通道没问题**：把**原厂** `lk` 镜像改一个字节（`[PWRAP] LK pwrap_init` 的 `[`→`(`）
  刷进去，设备照常开机，且 `dd` 读回确认那一个字节就是改过的。
  → preloader 不校验 LK 内容，SPFT 写入精确，这两条都排除了。
- **我们编的镜像却像根本没被执行**：
  - 屏幕黑、无震动（震动标记在 `platform_init` 之前、PMIC 已经起来之后）；
  - 复位周期恒为 **37.3 s**，把标记点在 `kmain` 第一条语句前做"关看门狗 + 忙等 + 重新初始化"
    也没能让周期变长。
- **测量方法上踩过的坑**（重要）：MTK 的看门狗是**绝对到期时刻**，不是"卡住多久"，
  所以"在某处加延时"从外部完全看不出来——周期永远一样。要让阶段变成可观测信号，
  必须 `mtk_wdt_disable()` → 延时 → `mtk_wdt_init()`，每到达一个阶段就把到期时刻往后推一次。
  （`mtk_wdt_restart()` 在 `app/mt_boot/aee/aee.h` 里也有声明。）
- 镜像头已逐字节比对过：和原厂只差 size 字段（`0x69310` vs `0x7…`），1216 字节之外的
  头部区域两边都是 0/0xFF，没有签名或附加结构；ELF 入口 0x46000000、`LK addr: 0x46000000`
  与之一致；代码生成属性是 ARMv7-A / Thumb-2 / TrustZone，没有工具链 ABI 问题。
- 大小不是原因：`-Os` 后 416 KB（比原厂 430 KB 还小）同样不启动。

### 下次继续时的建议顺序

1. 在 `arch/arm/crt0.S` 第一条指令处插"关看门狗+忙等+重新初始化"（汇编，纯 ALU 循环，
   不碰内存），确认 preloader 到底有没有跳进我们的镜像；
2. 若确认有跳入，按 `kmain` → `platform_early_init`（`platform_init_interrupts` /
   `platform_early_init_timer` / `mt_gpio_set_default` / `uart_init_early` / `mtk_wdt_init` /
   `i2c_hw_init` / `pwrap_init_lk` / `pmic_init`）逐段加标记；
3. 换历史工具链（gcc-arm-none-eabi 4.9 / 10，或 2018 年的 ARM 工具链）复现，验证是否是
   GCC 16 生成的代码在旧板上触发异常；
4. 观察点：**A 机**（`192.168.88.144` / `10.15.19.82`）做实验，B 机保持原厂 LK 当参照。

### 设备状态（B 机，2026-11-03 23:50）

原厂 LK 已刷回并验证：开机正常（`uptime` 1 min）、`/dev/mmcblk0p20` 头部
`88168858 08930600`（payload `0x69308` = 原厂大小）。备份仍在
`~/p22-backup/lk-p20-b.orig`、`lk-p21-b.orig`（512 KB 整分区），`lk-p20-b.idtest` /
`lk-p20-b.badmagic` 是一次性实验产物，可删。
