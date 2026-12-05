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

## 4. 菜单（上游原样）

`CONFIG_BOOTDELAY=-2` + `CONFIG_BOOTCOMMAND="bootmenu 3"`：**倒计时 3 秒**，
默认高亮第 0 项，超时自动启动。按任意键（电源/Esc、银色侧键、内置键盘）停在菜单。

- 电源键（Esc、On/Off 那个键）= `Enter`
- 银色侧键 = `Space`
- 内置键盘方向键 = 上/下移动（AW9523 矩阵，U-Boot 的 `gemini-kbd`）
- 菜单**不循环**（第 0 项再按上是没反应的）

菜单项（`include/configs/gemini-pda.h` 的 `CFG_EXTRA_ENV_SETTINGS`）：

```
0. Boot Linux (extlinux on eMMC linux part) = bootflow scan -b mmc0:29; fastboot usb 0
1. Fastboot (USB)                            = fastboot usb 0
2. USB mass storage (expose eMMC)            = ums 0 mmc 0
3. U-Boot console                            = echo Entering U-Boot console
4. Android (stock kernel on eMMC boot3)      = boot_android
5. Reset                                     = reset
```

⚠️ 第 2 项 `ums 0 mmc 0` 会把**整个 eMMC**（含 GPT/lk/nvram）作为 U 盘暴露给主机，
第 1 项 fastboot 也没有分区白名单。这是上游行为；因为我们不再做定制，使用时
务必确认主机侧不会误写。

倒计时固定 3 秒，**没有** `/boot/uboot.env` 之类的可配置入口（上游 defconfig 没有
`CONFIG_CMD_IMPORTENV`，`BOOTCOMMAND` 也不读它）。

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

## 7. 构建

```bash
make uboot-gemini        # -> out-gemini/uboot/u-boot-gemini-boot.img
```

- 上游 `miromraz/u-boot` 固定提交 `32c7ef6abca4aab102ce9714c5b414ff27096925`
  （分支 `gemini-disp-quiesce`），tarball sha256 记在
  `out-gemini/uboot/uboot-version.txt`；`scripts/95-build-uboot-gemini.sh`
  默认走 `gh-proxy.com`（本机 codeload 只有 ~43 KB/s 且不支持断点）。
- **源码改动只有一个补丁集**：`patches/uboot/*.patch`（目前 1 个：extlinux
  路径回放 LK 的 `/chosen`，见 §6）。解包后 `patch -p1 --forward --fuzz=3`
  应用，再 `make gemini-pda_defconfig && make`。没有 overlay、没有变体、
  没有 defconfig 修改。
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

- 菜单倒计时固定 3 秒，不可配置。
- 菜单标签是静态的，不显示内核版本。
- 菜单第 2 项 `ums` 暴露整个 eMMC，fastboot 无分区白名单。
- 上游 `board_late_init()` 没有充电器初始化：在菜单/fastboot 停留超过
  BQ25896 的 I2C 看门狗（40 s）后，输入限流可能掉到 100 mA 地板，电池会慢慢耗。
  （以前我们的 overlay 里补过 `gemini_charger_init()`，现已按"不做定制"移除。）
- `boot_android` 默认从 `boot3` 启动；如果 boot3 放的是 Linux 内核而不是原厂
  Android 镜像，该菜单项的实际行为取决于镜像格式（Android boot image 头）。
- 菜单只能靠内置键盘/电源/侧键导航；没有串口（板子没引出 UART）。
- 休眠/唤醒与 U-Boot 无关（s2idle 走内核），但 `panic=5` 时若 p29 的内核坏了
  会反复复位；没有 bootcount 自恢复。
