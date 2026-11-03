# Gemini 的 LK（MTK 引导程序）与启动菜单

`make lk-gemini` 从 `https://github.com/dguidipc/gemini-lk` 编译出这台机器真正的
**第一级引导程序 LK**（MediaTek 的 little kernel，就是开机 logo 之前那段），并在里面
加了一个**用电源键操作的启动菜单**。刷它只需要写 512 KiB 的 `lk` 分区。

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
（`mt_boot.c` 里用 `mtk_detect_key(17)` 之类判断），但那两个是**音量键**，Gemini 上根本不存在
（它的键盘挂在 I2C 的 AW9523 上，LK 读不到）。LK 唯一能看见的键是 **MT6351 的电源键**
（`pmic_detect_powerkey()`），所以菜单只靠它：

| 操作 | 效果 |
| --- | --- |
| 开机后 3 秒内不碰 | 启动高亮项（默认 `boot`），正常开机只慢 3 秒 |
| 倒计时中轻按一下 | 进入菜单（倒计时停住） |
| 菜单里轻按 | 移到下一项 |
| 菜单里按住 ≥1.2 秒 | 立刻启动当前项（PMIC 要 11 秒才会硬复位，1.2 秒安全） |
| 菜单里放着不管 20 秒 | 启动高亮项（不会卡死在菜单里） |

菜单条目：

```
>> Linux      (boot)          ← 分区 boot   (p22)，默认
   Linux      (boot2)         ← 分区 boot2  (p30)
   Linux      (boot3)         ← 分区 boot3  (p31)
   Recovery   (recovery)      ← 分区 recovery (p1)
   Fastboot   (USB download)  ← 进 fastboot，等 USB 下载
   Power off
```

实现上：`app/mt_boot/gemini_menu.c` 新增 `gemini_boot_menu()`，在 `mt_boot_init()` 里
（`g_boot_mode == FASTBOOT` 判断之前）调用，用 `video_printf` 在 LK 的帧缓冲控制台上画，
`mdelay(20)` 轮询电源键。选择 `boot2`/`boot3` 时写全局 `g_gemini_boot_part`，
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

## 5. 已知限制

- **菜单只能用电源键**：键盘、音量、触摸在 LK 阶段都拿不到（要支持键盘得在 LK 里写
  AW9523 的 I2C 键盘驱动，工作量远大于这次改动）。
- 菜单文字用 LK 自带的 fbcon 字体，1080×2160 / 旋转 270（`MTK_LCM_PHYSICAL_ROTATION = 270`），
  布局按行居中，不依赖具体分辨率。
- `logo` 分区没动，所以开机图还是原来的；`make lk-gemini` 产出的 `logo.bin` 是空的 stub。
- LK 里的 `MTK_SECURITY_SW_SUPPORT`/`MTK_VERIFIED_BOOT_SUPPORT` 沿用厂商工程配置；
  这台机器的 verified boot 本来就是关的（我们一直在刷未签名的 `boot.img`）。
