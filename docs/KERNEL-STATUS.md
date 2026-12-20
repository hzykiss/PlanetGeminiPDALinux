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

## 2026-11-16：内核升级到主线 stable v7.3.4（本地移植）

原来的内核是 `linux-gemini 7.2.9`（georgewhewell 的 vendor 血统树，钉在 `26d6aadf1023`）。
这次把它移植到 **mainline stable v7.3.4**（`gregkh/linux` 的 `v7.3.4` 标签 = `d50d994bffa3`）：

| 项 | 内容 |
| --- | --- |
| 做法 | `v7.3.4` 全量源码 + 把 7.2.9 相对 vanilla 7.2.9 的 Gemini 支持（988 文件 / +190915 行）当补丁套上去，再套本工程 `patches/kernel/` 与权威 DTS |
| 规模 | 移植补丁 7.5 MB；其中 748 个是新增文件，**只有 14 个文件出现 reject**（手工合了 16 处） |
| 三方冲突 | 双方都改过的文件只有 74 个（纯 `git diff` 统计），实际冲突集中在 cpufeature/smp/mtk-sd/vpu/mipi-dsi/pwm/dma-Kconfig/lib-Makefile/hci_sync/MAINTAINERS 等 |
| 版本名 | 当时是 **`7.3.4-gemini-g<12 位提交号>`**，提交号来自 `sources/linux-gemini` 的 HEAD（`config.env` 的 `GEMINI_KERNEL_SHA` 是兜底）。`20-prepare-kernel-gemini.sh` 写 `CONFIG_LOCALVERSION`，`lib.sh:kernel_scm_rev()` 取值；构建时传 `LOCALVERSION=` 防止 `setlocalversion` 再追加 `+`。**2026-11-24 起默认改成 `-gemini`（不带提交号），要带就 `KERNEL_LOCALVERSION_SHA=1`**——版本串不再随提交变，`/usr/lib/modules/<KVER>` 稳定，调试时不必每次全量构建 |
| 编译期适配 | `REPEAT_TLBI`→`REPEAT_TLBI_SYNC`、`WORKAROUND_2457168`→`BROKEN_AMU_CONSTCNT`、BBML2 分支删除（上游已移除该能力）、`cfg80211_ops::mgmt_tx` 的 cookie 改传值、`MMSYS_ROUTE` 多了 fsid/tsid 两个参数、上游删掉 `of_drm_get_panel_orientation()`（panel 改为本地读 DT `rotation`）、`MODULE_IMPORT_NS("IIO_CONSUMER")` |
| 补丁去重 | 有 10 个文件被"fork 已有 + 我们的补丁又打一遍"搞成重复定义（consys 参数、mfd chrdet、ADDA 格式宏、ais_join、radio、data_rx、rx_metadata、spm-sleep、matrix_keypad、font_ter12x24），已逐个去掉重复体 |
| 实测（B 机 `0x5b3ff93b`） | `uname -r` = `7.3.4-gemini-gc6b7bd46cebf`；`is-system-running=running`、0 failed；WiFi `wlan0 192.168.88.184`、蓝牙 hci0、键盘 keyd + matrix-keypad（自适应轮询日志正常）、触摸、DSI 面板 1080x2160 背光正常、声卡 `mt6797mt6351` 注册 + `speaker-test` 出声、`/dev/gnss0`、`/dev/radio0`、VDEC 模块注册 `/dev/video0`（442 MHz）、`/dev/dma_heap` 正常；内核 err 级只剩 `armv8-pmu pmu-a72: failed to probe PMU!` 与 `debugfs: '11240000.mmc' already exists`（老熟人） |
| 已知回归 | ① JPEG 硬编硬解与摄像头（seninf/camsv）没有注册 `/dev/video*`：`17003000.jpeg-encoder`/`17004000.jpeg-decoder` 已进 iommu group 但没出节点，seninf 与 `camera@20` 报 `Fixed dependency cycle(s)`；② `pmu-a72` 探测失败（A53 的 `armv8_pmuv3` 正常，perf 可用）；③ `vdec` 在 7.3.4 需要 `gemini-vdec on` 手动加载模块（镜像里默认开的，重刷后正常） |
| 回滚 | 旧的 7.2.9 树保留在 `sources/linux-gemini-7.2.9`（含已打补丁的源码）；旧 boot 镜像 `out-gemini/gemini-boot.img` 仍可 `81-spft-flash.sh -p boot` 刷回 |

### 后续修正（同日晚，B 机实测通过）

| 问题 | 真因 | 修法 |
| --- | --- | --- |
| `armv8-pmu pmu-a72: failed to probe PMU!` + `pmu: no irqs for PMU` | ① fork 自带的 `pmu-a53`/`pmu-a72` 用 PPI 分区（gic `#interrupt-cells=<4>`），而 0052 补丁又加了一个 3-cell 的通用 `pmu` 节点 → 解析不出 irq；② A72 两个核**开机时离线**，`armv8pmu_probe_pmu()` 的 `smp_call_function_any(&supported_cpus)` 读不到计数器 | 停用 0052；通用 `pmu` 节点删掉；`pmu-a72` 标 `status="disabled"`（新补丁 **0115**）。结果：`/sys/bus/event_source/devices/armv8_cortex_a53` 正常，0 条报错 |
| `power_supply battery: driver failed to report ... -110`（约 20 条），容量读不出来、`voltage_now` 恒为 5.4 V 满量程 | 开机几秒 `mt6351-usb-type` 做 BC1.1 检测时把 `TOP_CKPDN` 的 FGADC 时钟位写回去了，而电量计只在 probe 时初始化一次 | `mt6351-fuel-gauge` 的电流/电压两个读路径改成「超时 → `mt6351_fg_init_hw()` → 重试一次」；实测 0 条报错、`capacity=100`、`voltage_now=4.36 V` |
| 摄像头/JPEG/VDEC 的 `/dev/video*` 全消失、`keyd` 报 `open uinput: No such file or directory` | **不是回归**：换了内核版本名后 `/usr/lib/modules/<新名>` 还没装，开机时所有模块都加载失败 | 装上新模块目录后干净重启：`/dev/video0..3` + `/dev/media0`、hi556、senrec 全部回来 |

### 2026-11-16 深夜：A72 与 GPU 的两个"静默失效"

| 问题 | 真因 | 修法 |
| --- | --- | --- |
| **A72（cpu8/9）永远上不了线**，`echo 1 > .../cpu8/online` 返回 EAGAIN，`arm64-late-cpu-profile: mt6797-a53-a72 blocked: required evidence is incomplete (proof mask 0x35008)` | 这棵 fork 树的 A72 admission 是 **fail-closed**：它要求 `mt6797_psci.c` 里的能力清单与内核算出的 `compiled_local_caps` **逐位相同**。7.3.4 新加了两个 `SCOPE_LOCAL_CPU` 能力（`ARM64_HAS_BBML3`、`ARM64_WORKAROUND_NVIDIA_OLYMPUS_1027`），清单少两项 → 权重 39≠41 → 整份规划 -EAGAIN；而且它们在分类 switch 里是 `UNRESOLVED`（`arm64_late_cpu_early_system_cap_state()` 只认 GICV5/ICH_HCR，对 BBML3 直接返回 UNRESOLVED） | 三个数组各补两条 + 分类 switch 加 case：`WORKAROUND_NVIDIA_OLYMPUS_1027` 归 LOCAL_CPU_ERRATUM 走 absent 组；`HAS_BBML3` 直接判 `ABSENT`（FEAT_BBML3 是 ARMv9 的东西，A53/A72 都没有）。实测 A72 上线、policy8 出现（max 2587 MHz）、诊断全 0 |
| **GPU 可跑到 900 MHz**（devfreq `available_frequencies` 变成 7 档、`panfrost: GPU DVFS table type 12, supported-hw 0x1000`，7.2.9 是 type 9 / 0x200） | speed-bin 在 7.3.4 读出来变成 hw 0x1000，于是表里 0x1000 的 520/610/780/900 MHz 档位也暴露给 devfreq；但这块板 GPU 时钟父频只有 500.5 MHz，实测 520 MHz 掉帧翻倍并触发 GPU bus fault | **不能删 OPP 节点**（mtk-scpsys 的 GPU-OPP 白名单要求逐点命中，删了就整个 power controller 拒绝注册 → 只剩背光）；改为 userspace 夹频：`gemini-gpu-freq` 的 `boost/apply` 把 `max_freq` 夹在 `GPU_CEILING=442500000`。实测 `最大 442500000`、GPU 故障 0 |

顺带：新内核下**电量计**在开机几秒会被 `mt6351-usb-type` 的 BC1.1 检测关掉 FGADC 时钟，导致 20 条
`driver failed to report ... -110`、容量 0 %、电压恒 5.4 V；已在 `mt6351-fuel-gauge` 的电流/电压
两条读路径加"超时 → 重新初始化 → 重试一次"，实测 0 条报错。

验收脚本：`tools/device-acceptance-check.sh`（scp 到设备上以 root 跑，127 项 OK / 0 FAIL）。

## 2026-11-19：滚到 stable v7.3.5（原地 rebase，零冲突）

在 7.3.4 移植树基础上把基座换到 **`gregkh/linux` 的 `v7.3.5` 标签**（`305486c64062`）：

| 项 | 内容 |
| --- | --- |
| 做法 | 把 vanilla v7.3.5 作为新 `base-735` 分支，然后 `git rebase base-735 master` —— **39 个提交原样重放，零冲突**（reflog 里 `rebase (start)` → `rebase (finish)` 共 8 秒，没有任何 conflict 步骤） |
| 为什么这么干净 | stable 点发布只改了 **466 个文件**（x86/arm64 KVM、`drivers/gpu/drm` 70 个、nvme、xfs、smb、iommu、thermal/intel、realtek/broadcom 无线），**没有一条 MT6797 的**；我们这棵树改了 1057 个文件，**两边同时碰到的只有 1 个**：`net/bluetooth/hci_sync.c`（stable 修 advertising resume，我们加 `HCI_QUIRK_BROKEN_LE_FEATURES` 跳过 `LE Set Event Mask`，相距几百行，git 自动合上） |
| 版本名 | 当时是 `7.3.5-gemini-g746202342fa0`（debug）/ `...-rel`（release）；**2026-11-24 起默认 `7.3.5-gemini`（不带提交号，`KERNEL_LOCALVERSION_SHA=1` 才带），提交号另写 `out-gemini/kernel-source-sha.txt`，`make status` 会列出**；`config.env` 的 `GEMINI_KERNEL_BASE`/`_BASE_SHA` 已同步 |
| 交付 | 内核 `438 s`（原地 rebase，`.o` 全复用）、`rootfs REUSE=1 ROOTFS_REUSE_FORCE=1` **6m50s**；补丁导到 `patches/kernel-7.3.5/`（**自包含**：`0001` 就是整份 delta，am 到干净 v7.3.5 后 `git diff` 为空） |
| 实测 | **2026-11-19 晚重刷 release 变体**：A（216 s）、B（200 s）都是 `7.3.5-gemini-g050a4e82951c-rel`、`running`、0 failed；`/usr/lib/modules` 里 **debug + `-rel` 两套共存**（回滚只换 boot 分区）；`device-acceptance-check.sh` A 126 OK/4 WARN/0 FAIL、B 128 OK/2 WARN/0 FAIL（WARN = 已滚出 journal 的面板/触摸/Hi-556 识别行 + 两条自愈的 WiFi HIF fault）；稳态启动 A 10.97 s / B 11.63 s |
| 无回归 | 7.3.4 那批修正（A72 admission、GPU 夹频 442.5、VDEC 442 MHz、PMU 只留 A53、电量计 latch 重试、WiFi 省电、MUSB 干净拒绝）全部原样带过来 |
| 后续 | 滚下一个 stable 的固定步骤写在 `docs/KERNEL-7.3.5-PORT-CN.md` §2（下载 tarball → rebase → 构建 → `REUSE_FORCE` 重出 rootfs → `--write boot= --write linux=` 一次刷机 → 导出补丁 → worktree `git am` 验证 diff 为空） |

## 2026-11-25：滚到 stable v7.3.6（rebase 到干净 tarball，4 个冲突全在 0001）

- **基座**：`sources/linux-gemini` 新增分支 `base-736` = vanilla v7.3.6
  （本地提交 `7a6845e5066577bd58b5b98aa38b009b35d75ffe`，tarball 162613036 字节，
  sha256 `8183d475a76a0faffa92d6cd500af421f589dfd0300a0f1060bb875e11d45723`，
  与 `.../v7.x/sha256sums.asc` 里的官方值一致；`sha256sums.txt` 在 cdn 上是 404）。
  `config.env` 的 `GEMINI_KERNEL_BASE` / `_BASE_SHA` 已改到这一版，
  `patches/kernel-7.3.6/` 是新的自包含导出（52 个补丁，`0001` = 整份 delta）。
- **rebase 必须带 `--onto`**：prep 树是 `git init` 出来的无关历史，所以
  `git rebase base-736 master` 会把 vanilla 的 7.3.4/7.3.5 提交一起重放、
  几百个文件 add/add 冲突；正确写法 `git rebase --onto base-736 base-735 master`。
- **冲突 4 个、全在 0001**（`gemini: apply linux-gemini 7.2.9 delta onto v7.3.4`）：
  panfrost 三个文件 + `mt6797-afe-clk.c`。上游把 `panfrost_gpu_power_on()` 和
  `panfrost_device_reset()` 改成了 `void`（reset 内部改成 `guard(rwsem_write)` 顺序），
  我们的 `panfrost_gpu_prepare_power_on()`（vendor `power_on` 钩子）保留在 soft_reset
  之前，签名跟着上游走；AFE 那个是 7.2.9 delta 里纯粹的错误标签重命名，直接取上游。
  之后还修了两个"跟上游 API 对齐"的编译错误（`panfrost_device.h` / `panfrost_gpu.h`
  的声明仍返回 int，调用点 `runtime_resume` / `panfrost_job.c:746` 不再取返回值）。
- **优化等级**：`patches/config/gemini-arch-linux-gemini.fragment` 加
  `CONFIG_CC_OPTIMIZE_FOR_PERFORMANCE=y` + `CONFIG_CC_OPTIMIZE_FOR_SIZE=n`
  （`gemini_defconfig` 原先是 SIZE，厂商为了省空间；这台 10 核机器不需要）。
  注意 `patches/config/gemini.fragment` 是 **vanilla 目标**用的另一份，别改错。
- 详见 `docs/KERNEL-7.3.6-PORT-CN.md`（含下载、套 delta、解 reject、验证的完整步骤）。


## 2026-12-20：滚到 stable v7.3.10 + 合入 ixoo 1055/1040/1038

- **基座**：`sources/linux-gemini` 从 v7.3.6 滚到 **stable v7.3.10**
  （`base-7310` = vanilla 提交 `8d80ca1f37129583f77d91799c808a29a45a9b86`，tarball sha256
  `42d0e97a7573…`；`config.env` 已更新，旧树分支 `pre-7310` 保留）。
  原 52 个 Gemini 提交 `git rebase --onto base-7310 base-736 master` 重放（2 处冲突：
  `matrix_keypad.c` 采用 7.3.10 的 `input_dev`+mutex 结构；`mmc/core/queue.c` 采用 stable
  已含的 `flags=0` single-block 修复），再合入 3 个 ixoo 修复 → **55 个提交**。
- **新合入**：ixoo/gemini-pda-linux patch **1055**（`mt6351-fuel-gauge` rest 窗口带载判据）、
  **1040**（`mtk_disp_ovl` probe 停 bootloader overlay 并 poll `FLOW_CTRL_DBG`）、
  **1038**（`mtk_iommu` 空指针保护 + DT reserved regions）。已导出为
  `patches/kernel-7.3.10/0053..0055`。
- **验证**：自包含导出 55 个（`patches/kernel-7.3.10/`，9.1 MB）；干净 v7.3.10 + 全部
  `git am` 的 tree = `sources/linux-gemini master^{tree}` =
  `c2993658eb5888b259e45d2cdfd07b4f89c58b46`。构建 `7.3.10-gemini` boot 镜像
  (`out-gemini/gemini-boot.img` 12,150,784 B, sha256
  `e97914ed6a368779d91424f6c80d53986d4b55ed8467315b69d00b5b742752ea`)；rootfs 重新打包并清掉
  旧 7.3.5 release 残留模块（镜像仅 `7.3.10-gemini` 模块目录）。
- **部署**：B 机（`0x5b3ff93b` / `192.168.88.184`）用 `--write boot2=... --write linux=...`
  刷入（U-Boot 仍在 p22）；详细步骤见 `docs/KERNEL-7.3.10-PORT-CN.md`。

- 部署结果：B 机 `192.168.88.184` / serial `0x5b3ff93b` 一次刷 `boot2`+`linux` 170 s，
  重启后 `uname -r 7.3.10-gemini`、`is-system-running=running`、failed 0；WiFi/USB/摄像头/
  VDEC 硬件解码（H.264 640x360 与软解 MD5 相同）/音频/显示/niri+DMS 正常；
  `gemini-suspend test 20` rc=0（醒后一次已知 WiFi HIF -125 自愈），
  `device-acceptance-check.sh`（已适配 niri/DMS 桌面检测）**129 OK / 2 WARN / 0 FAIL**。
  最终 rootfs 镜像 sha256 `3fefb0e16870a9eb5e2dcbee70885f1954e9cf968337042323fd1577a8ffc375`。
