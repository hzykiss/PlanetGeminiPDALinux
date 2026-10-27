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
