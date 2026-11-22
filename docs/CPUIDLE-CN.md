# cpuidle 实验记录（2026-10-27）：PSCI 挂起状态在 Gemini 上会挂死

结论先说：**不要用 vendor DTS 里的 PSCI idle 状态（`0x0010000` / `0x1010000`）**。
MT6797 的 BL31 收到 CPU_SUSPEND 后只是把核停在 WFI 里等 SPM 程序关机，
没有 SPM 程序时核**永远不会返回**——10 个核陆续进 idle 就把系统拖死
（ping 还通、SSH 建立连接但不执行）。已回滚到实验前的 boot，设备正常。

---

## 1. 起点：之前其实没有 cpuidle

```text
# 实验前
CONFIG_CPU_IDLE is not set
/sys/devices/system/cpu/cpuidle/  → 不存在
```

arm64 在没有 cpuidle 驱动时由 `arch_cpu_idle()` 执行普通 `WFI`；
`linux-gemini` 的 DTS 也没有 `idle-states`。所以 audit 里那条
“cpuidle: no idle states”是准确的。

## 2. vendor 的做法（Gemian 3.18 源码，commit 59e00a91）

`arch/arm64/boot/dts/mt6797.dtsi` 里每个 CPU 都挂了两个状态：

```dts
idle-states {
	entry-method = "arm,psci";
	cpu_sleep_0_0: cpu-sleep-0-0 {
		compatible = "arm,idle-state";
		arm,psci-suspend-param = <0x0010000>;   /* affinity level 0 */
		entry-latency-us = <600>;  exit-latency-us = <600>;
		min-residency-us = <1200>;
	};
	cluster_sleep_0: cluster-sleep-0 {
		compatible = "arm,idle-state";
		arm,psci-suspend-param = <0x1010000>;   /* affinity level 1 */
		entry-latency-us = <800>;  exit-latency-us = <1000>;
		min-residency-us = <2000>;
	};
};
```

同一棵树的 `drivers/soc/mediatek/mt6797-spm-drv.c`（本工程已编译成
`mt6797-spm.ko`，并在 cmdline 里 `modprobe.blacklist=mt6797_spm`）开头写得很明确：

> MT6797 has no SPM program behind per-core CPU_SUSPEND power-down: … in the
> vendor BL31 a power-down suspend only programs the warm-boot mailbox before
> **parking the core in WFI for an SPM program to power off**. Per-core idle is
> WFI with hardware SPARK2 retention, which BL31 enables for every little core
> it powers on. Deeper states (SODI, deep idle, suspend) are SPM programs that
> the vendor kernel loads from files, run with a single CPU online, and enter
> with a cluster-level PSCI CPU_SUSPEND.

也就是说：PSCI 只是“把核停住”，真正断电要靠 SPM PCM 程序（vendor 从
`/etc/firmware` 里的 SODI/DeepIdle 二进制加载）。没有 SPM 程序时，进入
`0x0010000` 就是单程票。

## 3. 这次做了什么（两轮刷机）

**第一轮**：只暴露每核状态（affinity level 0），不碰整簇状态。

- `patches/config/gemini-arch-linux-gemini.fragment` 增加
  `CONFIG_CPU_IDLE=y`、`CONFIG_ARM_PSCI_CPUIDLE=y`；
- Gemini DTS 给 cpu0–cpu9 加 `cpu-idle-states = <&cpu_sleep_0>;`，并在
  `/cpus/idle-states` 里定义 `cpu-sleep-0`（只到 level 0）；
- 全量重编（36 min），用 SPFT BOOT-ONLY 刷 p22。

结果：内核里有 `cpuidle: using governor menu`，但
`current_driver = none`、没有 `cpu0/cpuidle/state*`。

**现场定位**：用 `CONFIG_DYNAMIC_DEBUG=y` 打开
`file cpuidle-psci.c +p`、`file dt_idle_states.c +p`，再手动
`echo psci-cpuidle > /sys/bus/platform/drivers/psci-cpuidle/bind`：

```text
CPUidle PSCI: psci-power-state 0x10000 index 1      ← 8 次，A53 的 8 个核
bind rc=1 (-ENODEV)
```

原因是 **A72 的 CPU 节点 `enable-method = "mediatek,mt6797-psci"`**
（不是 `"psci"`，它们要经过 vendor 的 A72 上电包装），而
`psci_idle_init_cpu()` 只要发现一个 CPU 的 enable-method 不是 `"psci"`
就 `-ENODEV`，`psci_cpuidle_probe()` 于是整体放弃、而且不打日志。

**第二轮**：给 `drivers/cpuidle/cpuidle-psci.c` 打补丁——enable-method
不匹配的 CPU 直接跳过（并把 rollback 路径里 `drv == NULL` 的情况跳过），
只要有一个 CPU 注册成功就继续。增量重编（21 s）+ 刷 p22。

结果：驱动注册成功，A53 用上了 PSCI 状态；然后**设备在空闲约 30 s 后挂死**：
ping 正常（USB gadget 还在应答），SSH 能建连但用户态不再执行。

**恢复**：SPFT 用实验前的 p22（`/tmp/p22-before-cpuidle.img`，与发布包里
`ce108192…` 一致）以 BOOT-ONLY 刷回，9.69 MB / 27.6 MB/s，`Download Succeeded`。
恢复后确认：`CONFIG_CPU_IDLE` 未设、无 cpuidle 驱动、WiFi 正常
（`BM_WIFI_5G`，DHCP 正常）。

## 4. 结论

1. **PSCI `0x0010000`（每核 power-down）在 Gemini 的 BL31 上不可用**：
   它把核停在 WFI 等 SPM 关机，SPM 程序不存在 → 核不返回 → 系统逐步僵死。
   这与 `mt6797-spm-drv.c` 的注释完全吻合。
2. **整簇状态 `0x1010000` 更不能碰**：它是 last-man-standing 的整簇挂起，
   而且 mainline 只在 PSCI OSI（hierarchical domain idle）模式下驱动它，
   这颗 PSCI 0.2 固件没有 OSI。
3. `cpuidle-psci` 对异构 enable-method 的“一个 CPU 不合就全部放弃、且无日志”
   是个真实缺陷（A72 的 vendor 包装导致），但那只是让驱动不注册，
   真正的问题是状态本身不安全。
4. 所以 **cpuidle 保持关闭**：现在就是 arm64 默认的 WFI（+ BL31 给 little
   core 开的 SPARK2 retention），这也是 vendor 在“每核 idle”上的实际行为。

## 5. 真要做省电，下一步是什么

按投入从小到大：

1. **屏幕/外设级省电**（不碰 CPU 状态）：关背光、停 tty、WiFi PS
   （`set_power_save` + U-APSD，见 `docs/PROGRESS-CN.md` 待办）——收益直接、
   风险低。
2. **SODI / DeepIdle**（vendor 的“亮屏深睡/灭屏深睡”）：需要
   - 让 `mt6797-spm` 真正写 SPM（现在这个驱动只读、从不写）；
   - vendor 的 SODI/DEEPIDLE PCM 固件镜像（Gemian 的 `/etc/firmware`）；
   - 唤醒源登记（keypad/conn_wdt/auxadc…，vendor `mt_cpuidle.c` 里那套）；
   - 单核在线 + 整簇 PSCI CPU_SUSPEND 的进入/退出流程；
   这是几天量级的工作，且写错会挂死（这次已经验证过挂死的样子）。
3. **suspend to RAM** 依赖同一套 SPM 机制，排在 SODI 之后。

## 6. 操作备注（下次别再踩）

- SPFT console mode 运行前先确认**没有残留的 `flash_tool` 进程**（旧实例会
  一直占着 USB 扫描，导致新实例抓不到 preloader）；清理用它自己的
  `pkill -x flash_tool`（不要用 `pkill -f`，会把自己的 shell 也杀掉）。
- 每次改 boot 前把当前 `gemini-boot.img` 备份成 `/tmp/p22-<改动>.img`，
  回滚时直接用它 + `…_BOOT-ONLY.txt`。
- 内核增量重编（只改 .c）≈ 20 s；改 `.config` 会触发全量重编 ≈ 36 min。

---

## 2026-11-15：移植上游 SPM `mem` 挂起（Route A S1）——**首次进入挂死，待现场恢复后继续**

上游 `gemini-pda-mainline` 到 0777，其中 0667 + 0679 + 0688 + 0689 把 vendor 的
`pcm_suspend.bin` 跑起来（CPU0 保持供电、WFI 等 PCM-return 中断、PCM 定时器唤醒），
在他们的 D3 上实测约 42 mA。我们把这四块合成了一个驱动：

- `patches/kernel/0107-soc-mediatek-add-MT6797-SPM-mem-suspend.patch`
  （`drivers/soc/mediatek/mt6797-spm-sleep.c`，941 行，`CONFIG_MT6797_SPM_SLEEP=m`）
- `patches/kernel/0108-watchdog-mtk_wdt-let-suspend_keep_running-be-toggled.patch`
  （`suspend_keep_running` 从 0400 改成 0644，测试时可以把 31 s 看门狗当复位保险）
- 固件：厂商 `pcm_suspend.bin` 随仓库维护（`vendor-blobs/spm/`），构建时从那里烤到
  `/lib/firmware/mediatek/mt6797/`（`scripts/60-rootfs.sh` + `scripts/rootfs/build.sh`）。
- 模块**默认不加载**：`spm_enter()` 要求 MD1/C2K/CONNSYS 都断电，必须先停射频。

### 设备 A 实测（2026-11-15 16:00）

1. 加载模块成功（旧内核也能 insmod，不需要整套刷机）：
   ```text
   mt6797-spm-sleep: program 1822 words at 0x00000000bfdd0000, SPM pointer ffdd0000
   mt6797-spm-sleep: mem suspend ready: flags 000d02b1, HWCID 5140, timer 20 s
   /sys/power/mem_sleep → s2idle [deep]
   ```
   `flags` 含 `FLAG_EN_SEGMENT2`（chipid `0xca01`），与上游一致；HWCID 5140 走
   `VSRAM_PROC_CON5` 分支。
2. 第一次 `echo mem` 在 `mtu3` 上失败（已知：USB 线插着时 `ip sleep failed -16`），
   安全退出（`PM: Some devices failed to suspend`），没有进入 SPM。
3. 解除 mtu3 绑定后再进：**没有再回来**。16:00:30 主机侧看到 USB 断开，之后
   4 分钟既没有 USB 枚举也没有 WiFi（WiFi 模块在测试前已被卸载），
   31 s 看门狗（`suspend_keep_running=1`）也没有复位 → 整机停在 SPM 状态。
   **需要长按电源 10 s 冷启动**。

### 下一次必须先做的诊断（别再直接 `echo mem`）

1. **先读 pstore**：`/sys/fs/pstore/console-ramoops-0` 应该有挂死前最后一条
   内核日志。如果能看到 `PM: suspend entry (deep)` 之后、`spm_enter` 里的
   分步打印，就能确定停在 S1..S24 的哪一步；如果连 `suspend entry` 都没有，
   说明卡在更早的设备 suspend。
2. **给 `spm_enter()` 加 `stop_at=N` 和 `pr_info` 分步打印**（上游 VDEC 调试就用
   这招）。先 `stop_at=17`（踢 PCM 之前）确认寄存器序列全过、且能干净返回；
   再逐步放到 18（kick）、20（WFI）。
3. **怀疑点（按优先级）**：
   - `spm-reserve-memory` 的分配地址是 **0xbfdd0000**（memblock 顶向下给的），
     SPM 视角是 `0xffdd0000`。上游只在注释里说 0x40000000–0xbfffffff 加
     0x40000000，没证明 0xffdd0000 可用。把 `alloc-ranges` 收到低 1 GiB
     （如 `<0 0x40000000 0 0x40000000>`）可以换一个更保守的地址。
   - `pmic_modes=0`（默认）与上游 42 mA 那次是否一致；先试 `pmic_modes=1`。
   - 我们的 `mt6797-dvfsp-handoff` / CSPM 占用与 SPM 程序是否冲突（上游记录里
     明确说 SPM 只能有一个所有者）。
   - `S1_WAKE_SRC = BIT(0) | BIT(6)` 是否覆盖了本公司 RTC/EINT 唤醒源；
     我们另外 armed 了 45 s 的 RTC alarm 也没能唤醒，说明要么 SPM 没在听
     EINT，要么程序根本没跑到 WFI 循环。
4. 任何一次进入前都先 `echo 1 > /sys/module/mtk_wdt/parameters/suspend_keep_running`
   （0108 让它可写），并让在场的人可以长按电源。

## 2026-11-15 18:00：挂起失败的真因是 A72 热插拔 + i2c-7，不是 PCM

长按电源恢复 A 后，`journalctl -b -1 -k` 留下了完整现场（这次没有 pstore 可用，
`console-ramoops-0` 已被新 boot 覆盖）：

```
16:00:07 PM: suspend entry (deep)
16:00:07 Disabling non-boot CPUs ...
16:00:07 i2c i2c-7: Transfer while suspended
16:00:07 WARNING: drivers/i2c/i2c-core.h:57 at __i2c_transfer
          da9213_legacy_raw_read <- mt6797_a72_off_sample <- mt6797_a72_finish_cpu_off
          <- mt6797_a72_power_cpu_kill <- mt6797_psci_cpu_kill
16:00:07 CPU9 shutdown verification failed: err=-108 ...
16:00:07 Error taking CPU8 down: -117
16:00:07 Non-boot CPUs are not disabled
16:00:07 Error taking CPU9 up: -117
16:00:07 PM: suspend exit
16:00:30 （host 最后一次看到 USB；之后整机无响应）
```

也就是说：

1. `dpm_suspend_start()` 先把 i2c-7 挂起（`mtk_i2c_suspend_late()` 给 adapter
   置 `I2C_ALF_IS_SUSPENDED`）。
2. `disable_nonboot_cpus()` 才去 offline CPU9/8；A72 的 `cpu_kill` 要
   `regulator_is_enabled()` 读 DA9213，`i2c_transfer()` 直接
   `-ESHUTDOWN` → A72 off 失败 → suspend 整体 abort。
3. abort 之后 A72 已经半关，i2c-7/DVFSP 状态不一致，约 23 s 后整机卡死。
   **`.enter()`（PCM）根本没被调用**，之前“SPM 程序挂死”的判断是错的。

### 试过的绕法（能进、不能回）

- `PM_SUSPEND_PREPARE` 的 CPU hotplug notifier 是 priority 0，会在
  `cpu_hotplug_disable()` 之后才轮到普通 notifier；用 priority **+1** 的 notifier
  在它之前先 `remove_cpu(9)`、`remove_cpu(8)`（顺序不能反：CPU8 的
  `mt6797_a72_power_cpu_disable_admit()` 在 CPU9 还在线时返回 `-EBUSY`）。
- 入口这一段实测通过：`CPU9 offline before suspend` / `CPU8 offline before
  suspend`，`disable_nonboot_cpus()` 不再碰 A72，**没有** `Transfer while
  suspended`；mtu3 的 -16 中止后 `PM: suspend exit` 干净返回。
- 但 `PM_POST_SUSPEND`（priority **-1**，在 hotplug 重新 enable 之后）再
  `add_cpu(8/9)` 时，i2c-7 仍处于 suspended（`-108 ESHUTDOWN`），CPU8 online
  失败、CPU9 `-11`；随后 CPU0 的 `_set_opp_voltage` 全部 `-112 EHOSTDOWN`，
  A72 只能保持 offline，必须重启。
- 结论：**必须在 A72 online 之前让 i2c-7 / DVFSP handoff 真正恢复**，或者
  换一种不 offline A72 的 SPM 进入方式。这个绕法已从树里回退（0107 恢复为
  941 行原样），A 重启后 `online=0-9`、policy0/4/8 正常、0 err。

### 下一步（按顺序）

1. 先解决 i2c-7/DVFSP 跨 suspend：确认 `mtk_i2c_resume_early()` 为什么在
   `mt6797_dvfsp_handoff_is_ready_atomic()` 为假时返回 `-EHOSTDOWN` 后不再重试；
   可以试“resume 失败后延迟 retry”“hotplug 完成前不标记 adapter resumed”
   或“A72 online 放到 handoff ready 之后的工作队列”。
2. 再给 `spm_enter()` 加 `stop_at=1`（在 PCM kick 之前返回）和分步 `pr_info`，
   先验证 A72 已 offline、generic CPU off、PMIC prepare/finish、A72 再 online
   这条完整往返，再谈 `PCM_KICK`。
3. 只有上面两项都干净后，才值得再冒一次“PCM 真跑”的险；那一步随时可能
   需要长按电源，必须有人在设备旁。

## 2026-11-15 19:xx：再进一步——先 fence 的是 CCI/DVFSP，不是 i2c

用 `stop_at=1`（A72 预 offline，不踢 PCM）在 A 上重跑，拿到了更完整的 abort 日志。
入口通过，但唤醒时 A72 还没走到 DA9213 读，**CCI 先把 CPU DVFS fence 了**：

```
CPU1 is up / CPU2 is up / CPU3 is up
clk-mt6797-cpu ...: CPUCLK_OBSERVE ... status=-112
cpufreq: cpufreq_policy_online: ->get() failed
mt6797-cci cci: fencing CPU DVFS: CCI state 234000000 Hz/800000 uV no longer matches hardware
mt6797-dvfsp-handoff ...: state=faulted reason=cpu-rail-transition-failed
mt6797-dvfsp-handoff ...: PM: ... resume_early returns -112
i2c-mt65xx ...: PM: ... mtk_i2c_resume_early returns -112
i2c i2c-7: Transfer while suspended
... CPU8 online after suspend failed: -108
... CPU9 online after suspend failed: -11
```

因果链：

1. `pm_sleep_enable_secondary_cpus()` 在 `dpm_resume_end()` **之前**就把 CPU1-7 拉起来；
   此时 CCI devfreq 还处于 `suspended`（它的 `resume` 是普通 PM 回调，在最后）。
2. CPU4-7 上线时 `CPUCLK_OBSERVE` / `cpufreq ->get` 失败（`-112`），CCI 发现
   自己缓存的 234 MHz/800 mV 与硬件不一致 → `mt6797_cci_fence()`。
3. `mt6797_cci_fence()` 调 `mt6797_dvfsp_handoff_rail_fault()`，handoff 进入
   `FAULTED`（`cpu-rail-transition-failed`），**没有恢复 API**。
4. handoff `resume_early` 看到 FAULTED 返回 `-112`；i2c-7 的
   `mtk_i2c_resume_early()` 因 `handoff_is_ready_atomic()` 为假也返回 `-112`，
   adapter 保持 suspended；A72 online 再读 DA9213 就是 `-ESHUTDOWN`。

所以问题不是“i2c 顺序加一个 retry”，而是 **A72/CCI/handoff 与 suspend 的协作**：
pre-offline A72 会让 CCI 在 CPU 重新上线时判定状态不一致并永久 fence handoff。
在 handoff 没有恢复路径的前提下，当前没有安全办法跑完 `mem`。

**结论**：SPM `mem` 继续停在“模块可加载、但不用于生产”的状态；日常用 `gemini-suspend`
的 s2idle。真要继续，下一步必须先设计：
- CCI devfreq 在 `pm_sleep_enable_secondary_cpus()` 之前 resume（或 CPU online 时
  不要 `devfreq_update_target`），以及
- handoff 在 suspend 期间的 rail transition 要么允许恢复、要么不要被 CCI fence。

这已经是独立的电源管理项目，不是 SPM 驱动里的一个补丁。

## 2026-11-15 20:0x：SPM `mem` 真的进去了，也被 CCI 修复救回来了

补丁 0110（`devfreq: mt6797-cci: do not fence DVFS while suspended`）只改了一行：
`mt6797_cci_policy_event()` 的 `CPUFREQ_REMOVE_POLICY` 分支在 `cci->suspended`
时不再 `fence`。这是 **A72 预 offline 与 suspend 的关键差别**：

- 之前：CPU1-7 在 `pm_sleep_enable_secondary_cpus()` 重新上线，CCI 还处于
  suspended，`CPUCLK_OBSERVE` / `cpufreq ->get` 失败 → CCI 发现状态不一致 →
  `mt6797_dvfsp_handoff_rail_fault()` → handoff 永久 `FAULTED` → i2c-7
  `resume_early -112` → A72 online `-ESHUTDOWN`，只能重启。
- 修后：REMOVE_POLICY 在 suspend 期间不再 fence；CPU1-7 的 `-112` 观测仍会打印，
  但不会升级成 handoff fault。**这些 `-112` 本身是可容忍的**。

### 实测（B，kernel #188，`gemini-pcm` 模块 + pcm_suspend.bin）

脚本顺序：停 `gemini-wifi-watch` / `gemini-bt-load` / `bluetooth` /
`NetworkManager` / `wpa_supplicant` → 卸载
`mt6797_wifi, radio_mt6797, gnss_mtk_consys, hci_mt6797,
mt6797_btif_pio_platform, mt6797_consys_{postpatch,wmt_patch,postid},
mt6797_consys` → `insmod mt6797-spm-sleep.ko timer_sec=20 gic_mask=1` →
用户态预 offline CPU9 再 CPU8 → unbind `11271000.usb` → `echo mem`。

成功日志：

```
PM: suspend entry (deep)
... wake: returned=1 loops=0 cg0=83aff800>83aff800 cg1=02424816>02424816
    cg2=2dfe34ff>2dfe34ff clk_cfg_0=01010101>01010101
    r12=00000001 r12_ext=000020a0 raw=00000000 ext=0002aaaa
    misc=00080000 timer_out=000a0088 r13=00060000 idle=000001f7
    debug=000000ff event=90100000 isr=00000018 pc=00000000
PM: suspend exit
```

- 20:04:55 进，20:05:16 出；PCM 由 `timer_out=0x000a0088` 的 20 s 定时器唤醒；
- CPU1-7 / A72 都能正常 online，`online=0-9`；
- **没有** `fencing CPU DVFS`、`state=faulted`、`Transfer while suspended`；
- 第二次同类测试也通过。

### 新阻塞：醒后 CONNSYS 不能重新 claim

深睡要求 `spm_off()` 看到 `MD1/C2K/CONN_PWR_CON` 全关，所以必须卸载
`mt6797_consys`。但 `mt6797-consys-emi-mpu` 的 claim 是**一次性 boot latch**
（`mt6797_consys_emi_mpu_boot_state` 从 `IDLE` → `COMMITTED`，之后再次
`mt6797_consys_emi_mpu_claim()` 直接 `-EALREADY`，且无反向 API）。醒来后：

```
modprobe mt6797-btif-pio-platform
-> error -EALREADY: failed terminal CONSYS/STP bring-up
-> adev bind failed: -114
gemini-wifi-start: 30 s 内没有 wlan netdev
```

所以当前 `mem` 的结果是：**能睡、能醒，但 WiFi/BT/GNSS 只能靠重启恢复**。
这不是 PCM 的问题，而是 CONSYS/EMI-MPU 的生命周期设计。

### 另一个已踩的坑：不要“保留 consys、只卸载 consumers”去试

试过保留 `mt6797_consys` + `mt6797_btif_pio_platform`、只卸载
wifi/radio/gnss/hci，然后 `stop_at=2` + `echo mem`。结果在
`PM: suspend entry (deep)` 之后**没有返回**，没有 stop_at 日志、没有 PCM 日志，
只能长按电源。说明 `mt6797_consys` 仍活跃时 suspend 会在设备 suspend 阶段
就卡住（不是 PCM），**以后不要走这条路**。

### 结论 / 下一步

- `mem` 入口本身已经可用；**阻碍生产化的是“醒后 CONSYS 重新初始化”**。
- 可选方向：
  1. **把 `mem` 当“关机式深睡”**：醒后自动重启，恢复 WiFi/BT；对长时间合盖可接受，
     但 KDE 会话会丢；
  2. **给 `mt6797_consys_emi_mpu` 加可控 reclaim**（仅在一次真实 CONSYS 掉电后允许
     重置 latch），并验证 `mt6797_consys` 能重新 `emi_start`；
  3. 继续保留 s2idle 作为日常合盖，`mem` 保持实验模块，不默认加载。
- 在方向 1/2 验证前，**不要再在没有物理接触的情况下做 `mem`**。

## 2026-11-15 20:26：醒后真正恢复 CONNSYS —— 0112 的受控 reclaim

上一节说深睡醒来后只能重启，是因为 `mt6797-consys-emi-mpu` 的 claim 是一次性
boot latch，而且 **底层的 `mt6797_consys_emi` owner 也有自己的 ACTIVE 状态**、topckgen
的 remap 字段还会残留。0112 增加了默认关闭的 `allow_reclaim`：

- 只有 `allow_reclaim=1` 且 boot latch 是 `COMMITTED` 才重置 latch 和 owner 状态；
- 如果 topckgen remap 已经等于本驱动要写的值，视为已生效（不再 `-EBUSY`）；
- 其他状态（尤其 `FATAL`）仍拒绝；
- 用户态只在一次真实 `mem` 醒后把它置 1、重新 `modprobe mt6797_consys`、
  `modprobe mt6797-btif-pio-platform`，然后立刻置回 0。

B 实测顺序（`gemini-deep-suspend 20`）：

```
20:26:26 开始：20s，online=0-9 bt=active
20:26:28 A72 预下线：9 8
20:26:28 进入 mem（timer=20s）
20:26:50 mem 返回 rc=0
20:26:xx mt6797-consys-emi-mpu: explicit reclaim after a controlled power cycle
20:26:xx mt6797-consys: CONSYS powered; chip 0x279 and firmware patched; radios disabled
         WLAN firmware ready / HIF startup result=0
         wlan0 192.168.88.184/24
20:28:00 完成（BT 也重新 active）
```

- **不需要重启**；WiFi/BT 都回来了，`/sys/devices/system/cpu/online=0-9`。
- `allow_reclaim` 随后读回 `N`。
- 这是“深睡 + 醒后 CONNSYS 重新初始化”的完整闭环。

### 现在可用的入口

- `gemini-deep-suspend [秒]`：默认 300 s，最大 600 s；自动后台化（SSH 会断）。
  - 停 WiFi/BT/GNSS/FM 服务 → 卸整条 CONNSYS → 装 `mt6797-spm-sleep` →
    A72 预下线 → 解绑 mtu3 → `echo mem` → 醒后解绑/重绑、重 claim CONNSYS、
    重新拉 WiFi/BT/GNSS/FM。
  - 日志 `/var/log/gemini-deep-suspend.log`。
- `gemini-suspend deep [秒]` 是同一入口。
- **仍然不是默认合盖路径**：深睡要求卸载 CONNSYS，且 **开盖能否作为 SPM 唤醒源尚未验证**
  （本次是用 PCM 定时器和 RTC alarm 唤醒）。默认合盖仍用 s2idle；深睡给“明确要长时间
  低功耗、能接受一定恢复时间”的场景。
- 失败时（重 claim 或 WiFi 未回来）脚本会记日志；`DEEP_REBOOT_ON_FAIL=1` 可让它自动重启。

## 2026-11-15 20:51：开盖能唤醒 SPM `mem`

在干净启动（A72 `0-9`、DVFSP `state=ready`、CCI adopted）后，停掉
`gemini-lid-power`/`gemini-idle-dim`，并用

```bash
systemd-inhibit --what=handle-lid-switch --mode=block \
  --who=gemini-lid-test --why="SPM lid wake test" sleep 600
```

抑制 `systemd-logind` 的合盖 s2idle，然后合盖、`DEEP_WDT_KEEP_RUNNING=1 gemini-suspend deep 25`。

实测：

```
20:51:13  PM: suspend entry (deep)
20:51:35  wake: returned=1 loops=0 ... raw=00000040 ... r12=00000040
          misc=00000000 timer_out=000a37bb
20:51:35  PM: suspend exit
```

- 进入后约 **22 s** 醒来，早于 25 s PCM 定时器；用户约第 15 s 开盖。
- 纯定时器唤醒的 `wake` 行是 `raw=00000000 ... misc=00080000`；
  这次是 `raw=0x40 / r12=0x40 / misc=0` → **外部事件（开盖 EINT）**，不是 PCM timer。
- 醒后 `mt6797-consys-emi-mpu: explicit reclaim...`，CONSYS/WiFi/BT 恢复，屏幕亮。

### 三个必须先满足的前置

1. **不能先被 logind 的 s2idle 抢走**：`gemini-lid-power` 只管它自己的策略；
   `systemd-logind` 仍会处理合盖。测试/自动深睡时必须
   `systemd-inhibit --what=handle-lid-switch`（或 logind 配置 `HandleLidSwitch=ignore`）。
   一次 s2idle 的 `dvfsp resume_early=-112` 会留下 A72/DVFSP 未就绪，后续 `mem` 的
   `dvfsp suspend_late` 直接返回 -112，**根本进不了 SPM**。
2. **干净启动后等 A72 online**：`/sys/devices/system/cpu/online` 必须是 `0-9`；
   否则 `gemini-a72-online` 的 preflight 没绑定，DVFSP 没 ready。
3. **watchdog 与深睡时长**：`mtk_wdt` 是 31 s nowayout。`SEC > 31` 时脚本默认
   `suspend_keep_running=0`（停 watchdog），否则 PCM timer 还没到就被复位；
   只用 25 s 以内的测试时才临时 `DEEP_WDT_KEEP_RUNNING=1`。

### 结论

SPM `mem` 的入口、PCM 定时器、开盖 EINT 唤醒、醒后 CONNSYS reclaim 都已验证。
但它仍然**不是默认合盖路径**：深睡要卸载整个 CONNSYS，恢复需要重新下载 WLAN
固件（约几十秒），且任何一次失败都只能靠长按电源。日常合盖继续 s2idle；
`gemini-deep-suspend` 只作为“明确要长时间低功耗”的显式入口。

## 2026-11-15 21:xx：`gemini-config` 增加「合盖 SPM 深睡（实验）」开关

开关名 `liddeep`，默认 **关闭**：

- `sudo gemini-config` → 「6 合盖设置」→ 「合盖 SPM 深睡（实验）」
- `sudo gemini-config nonint do_liddeep 0|1`（0=开，1=关）
- `gemini-config nonint get_liddeep`（0=开，1=关）
- 状态在 `/etc/gemini-config/state.conf` 的 `liddeep=1`（默认关）；
  真正的行为开关是 `/etc/gemini/lid-power.conf` 的 `LID_DEEP=0|1`。

打开后的行为：

- `gemini-lid-power closed` 在锁键盘/背光 0 之后调用 `gemini-deep-suspend`
  （foreground，`GEMINI_DEEP_NO_DETACH=1`），**优先于 s2idle**；
- 每轮 PCM 定时器由 `LID_DEEP_SEC` 控制（默认 300 秒，夹在 30..600）；
- 盖子还合着就按轮继续 deep；开盖 EINT 唤醒后走 `do_opened` 恢复；
- deep 失败时保持黑屏待机并 arm 冷却定时器，不会无限重试。

仍然要记住：

- 它需要镜像带 `mt6797-spm-sleep.ko` 和 `pcm_suspend.bin`，旧镜像上 `gemini-config`
  不会显示这个开关；
- 深睡会卸载 CONNSYS，睡眠中 WiFi/BT/GNSS/FM 全断；醒后重载；
- **无人值守不要开**：>`31 s` 的 deep 必须停 watchdog，PCM 若失败只能长按电源。

---

## 2026-11-19：SODI / 每核 idle 的决定 —— 挂起，等上游调通再照抄

`ixoo/gemini-pda-mainline` 到 `8016e423` 为止又加了 28 个提交（+5 个 proposals `0826`-`0831`），
**全部**是 `mt6797-spm-sleep.c` 上的"可选"调试分支（记录 `r0/r7`、等/跳过 IM fetch、
清 `PCM_EVENT_VECTOR_EN`、"到点用 PCM 看门狗收尾卡死的周期"）。他们的最新记录 D5r
（2026-11-18）仍然是**跑 88 个周期后挂死**：CPU0 进入挂死周期后连 RAM console 都不再打印，
没有 Oops，只靠 mtk-wdt 复位；换 vendor 的 `r7` 也没解决。

所以：**我们不自己调，等他们跑出可用的状态定义再照抄。**
触发条件、照抄的入口（内核/固件/用户态/验证四层都已经现成）、以及"同步点 `8016e423`"
写在 `docs/OPTIMIZE-TODO-CN.md` §43.6；证据与逐条理由在 `docs/IXOO-REFERENCE-CN.md` §7。

已经拿走的可用部分：SPM `mem` 挂起（本文件 §"移植上游 SPM mem 挂起"，0107/0110/0111/0112，
B 实测 42 mA vs s2idle 73 mA）；`pcm_suspend.bin` 那套基建正是将来 SODI 要复用的东西。
