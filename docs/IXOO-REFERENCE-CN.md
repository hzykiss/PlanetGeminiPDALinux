# ixoo/gemini-pda-mainline 学习笔记（可参考项与不采纳项）

对照对象：<https://github.com/ixoo/gemini-pda-mainline>
分析时的提交：`a7c69af236d035fc9c8cc61deb59858cc5d4b583`（2026-10-25，
`wifi: the reconnect gate passed on the WMM/HT tree…`）。
获取方式：`git -c http.version=HTTP/1.1 clone --depth=1 https://github.com/ixoo/gemini-pda-mainline.git`
（深层 clone 容易在中途被重置，HTTP/1.1 + depth=1 可稳定拉到，约 114 MB）。

本文只记录**对本工程有用的差异**，并说明每条是否采纳、落在本仓库哪里。
对方的完整实验记录在其 `experiments/`（554 个目录）与 `docs/hardware/`。

---

## 1. 两个工程是什么关系

| 维度 | ixoo/gemini-pda-mainline | 本工程 |
| --- | --- | --- |
| 目标 | 把 Gemini 做成“正统上游设备”（可上游提交的驱动 + DTS） | 把已验证的硬件支持做成**能刷的 Arch 镜像** |
| 内核 | 主线 7.1.3 + 551 个待上游补丁（`patches/v7.1.3/`） | `linux-gemini 7.2.9`（vendor 血统，WiFi/DRM/USB 已通） |
| 系统 | 无发行版；initramfs 诊断 shell + 从 Gemian 返回 | Arch Linux ARM rootfs（systemd、NetworkManager、SSH） |
| 刷写 | **只写非主槽 `boot2`**，从不碰 p22 `boot` | SP Flash Tool 写 p22 `boot` + p29 `linux` (+p32) |
| 调试通道 | 左口 USB g_ether + netcat 交互 shell、pstore、串口 | 左口 USB g_ether + **netconsole** + nc shell + pstore |
| 证据风格 | 每个实验预声明判据/停止条件，四态结论 | 以“能开机、能连、能刷”为验收 |

结论：**他们的驱动/DT 研究更深，我们的可交付性更强**。值得抄的是
调试与安全方法，不是内核树。

---

## 2. 已采纳（本仓库已改）

### 2.1 pstore/ramoops 事后取证（最重要）

对方的 `docs/hardware/gemini-gemian-baseline.md` 给出了 Gemini 上游
Gemian 的精确 ramoops 布局，并实测“**只跨热复位保留**，冷启动（拔电池）
会丢”：

```text
ram console  0x44400000  0x10000
pstore       0x44410000  0xe0000
  dmesg 175 × 0x1000   [0x44410000, 0x444bf000)
  primary console      [0x444bf000, 0x444cf000)   <- 与 Gemian 同一个区
  ftrace               [0x444df000, 0x444e0000)
  pmsg                 [0x444e0000, 0x444f0000)
```

我们的 `linux-gemini` DTS 里早就有**完全相同**的节点
（`sources/linux-gemini/arch/arm64/boot/dts/mediatek/mt6797-gemini-pda.dts`
的 `ramoops@44410000`，`record-size 0x1000 / console-size 0x10000 /
ftrace-size 0x1000 / pmsg-size 0x20000 / no-map`），内核也已经是
`CONFIG_PSTORE_RAM=y` + `CONFIG_PSTORE_CONSOLE=y` —— 但此前没人用。

已落地：

- `initramfs/init` 新增 `start_pstore_replay`：netconsole 起来后
  `mount -t pstore`，把 `console-ramoops*` 逐行注入 `/dev/kmsg`（前缀
  `PREVBOOT `，限速、上限 1200 行），**下一次开机时宿主机 netconsole 里会
  自动出现上一轮（崩溃前）的日志**；冷启动则是 `pstore=empty`。
- `patches/config/gemini-arch-linux-gemini.fragment` 显式固化
  `CONFIG_PSTORE{,_RAM,_CONSOLE}=y`、`PSTORE_COMPRESS=n`，避免默认值漂移。
- `docs/NETCONSOLE-DEBUG-CN.md` 新增第 4 节，写明三条读取路径与限制。

### 2.2 watchdog 打开期限

对方用 `CONFIG_WATCHDOG_HANDLE_BOOT_ENABLED=y` +
`CONFIG_WATCHDOG_OPEN_TIMEOUT=0`，让固件残留的 TOPRGU 在用户态接管前不会
因为“没人打开 /dev/watchdog”而复位设备；他们的 `/init` 只发**一次**
ownership-handoff ping，之后故意不再喂狗，用 watchdog 复位当“自动返回”。

我们同样是 `NOWAYOUT=y` + `HANDLE_BOOT_ENABLED=y`，但 `OPEN_TIMEOUT=90`，
且 initramfs 用 2 秒一次的循环喂狗。已采纳的一半：

- fragment 里显式写 `CONFIG_WATCHDOG_OPEN_TIMEOUT=0`、
  `CONFIG_WATCHDOG_SYSFS=y`（消除 90 秒窗口这个隐患；**下次重编译生效**）。

未采纳的一半：**保留我们“持续喂狗、不自动复位”的策略**。原因：设备
无串口/无屏幕时，自动复位意味着现场丢失；我们的核对手段是 netconsole +
pstore，宁可挂住让人去 `nc 2323`，也不要它自己重启。

### 2.3 键盘 Fn 语义与我们的实现一致（无需改）

对方 `docs/hardware/keyboard.md`：AW9523 @ I2C5 `0x5b`，8 行 × 7 列，
Fn 物理位在厂商运行态二进制里是 `KEY_LEFTMETA`，用户态把它当 Fn 层修饰键
（VT 里映射成 `K_ALTGR`），`KEY_UNKNOWN` 的 4 个位置保守省略。

我们 `rootfs/overlay-linux-gemini/usr/share/kbd/keymaps/gemini/*.map` 已
按同一语义生成（`Meta_*` 层 + `F1..F10` 在 AltGr 列），所以**保持现状**，
只是把这条结论记录在此，避免以后又去“修” Fn。

---

### 2.4 WiFi 固件 802.11 省电（2026-11-17，跟上游 0812-0815）

对方 `docs/WIFI_DAILY_USE_PLAN.md` 那一批（0807-0816）只有两块内容，我们这块是空白：
中断收包我们 7.2.9 血统就有（DT 的 SPI 283 + `hif_runtime.c` 的 WHIER 回读/CCCR IENx/
线程化 IRQ，实测 `/sys/kernel/debug/180f0000.wifi/recovery` 显示 `mode=2`），
**缺的是“允许固件睡”** —— 我们以前 `iw dev wlan0 get power_save` 返回 `-95 EOPNOTSUPP`。

已落地（内核树 `030945cd1`）：

- 命令用 GEN3 的 `CMD_ID_POWER_SAVE_MODE = 0x05` + `CMD_PS_PROFILE_T`
  `{ ucBssIndex, ucPsProfile, 0, 0 }`。不是照抄上游字节，而是按本仓库自带的
  `sources/vendor-connsys-mt6797/wlan/gen3/include/nic_cmd_event.h:78,623`
  （我们的驱动命令号与 GEN3 逐条一致）。
- 上游在 mac80211 里拿 `BSS_CHANGED_PS`；我们是 cfg80211 直连，所以实现
  `.set_power_mgmt`（`iw dev wlan0 set power_save on|off`）+ 一个串行的 `ps_work`，
  只在关联且端口授权后下发，失败只记日志不拆链路，按 BSS generation 去重。
- 档位：module 参数 `power_save`（0 关 / 1 最大 / 2 fast，默认 2）。

A 机实测：三种档位固件都接受；`fast` 档 ping 0.9/1.8 → 1.4/2.4 ms，`max` 档 74 ms（等 DTIM）。
省电本身：静止链路由 **-219 mA 降到 -152 mA（约 -60 mA / 27%）**，20 MB 下载吞吐不变
（4.5 s），与上游 143→86/93 mA 同量级。因为 `max` 并不比 `fast` 更省、延迟却差 30 倍，
默认档定 fast，并由 NetworkManager 档案的 `802-11-wireless.powersave=3` 在激活后保证打开
（wpa_supplicant 首次关联会把它关掉）。细节与实测表见 `PROGRESS-CN.md` §11。

---

## 3. 值得参考但本次不改（写下来备查）

### 3.1 调试包建议 `panic=0`

对方所有诊断 cmdline 都是 `panic=0 ignore_loglevel loglevel=8
log_buf_len=1M initcall_debug`。我们用的是 `panic=5`。

- 想“卡住不复位、一路看 netconsole”时，把 `panic=5` 改 `panic=0`；
- `initcall_debug` 对“卡在某个 probe”这类问题极有效（每次 initcall 前后
  都有打印，能指出停在哪一个）；
- 这两条都在 `patches/config/gemini-arch-linux-gemini.fragment` 的
  `CONFIG_CMDLINE` 里，改完重打包 p22 即可（不需要改代码）。

### 3.2 刷测试内核先写非主槽

对方 `docs/SAFETY.md` 的铁律：**永不写主 `boot`（p22）**，只用
`boot2`，写入前用 `scripts/boot2-device-guard.sh` 校验（sysfs 身份、
非根分区、非整盘、非挂载、大小、写后全分区回读校验），并且**写完干净
关机、由人物理选择 boot2**。

我们的包目前直接写 p22。可选做法（我们已有先例）：
`docs/SPFLASH.md` §4.3 就是“把 boot.img 写到 `recovery` 分区，开机按 ESC
从 recovery 启动”。对 Arch 包同样成立——只要 initramfs 靠
`root=LABEL=GEMINIROOT` 找根，写到 `recovery`/`boot2` 都能跑，等于给自己
留一个“换内核不冒险”的通道。**建议以后调试验证新内核时走这条路，
确认无误再提升到 p22。**

### 3.3 显示（native DRM）的上游补丁索引

对方 7.1.3 系列里有完整的显示链路补丁（可作为将来摆脱 LK simplefb 的
路线图查阅）：

- `0033`–`0036` OVL/RDMA、`0037`–`0039` DSI host + MIPI-TX PHY、
  `0040`–`0041` DSI0/pipeline、`0042` 主显示 + 背光、
  `0043` `panel-novatek-nt36672e` 的 **Gemini 专用 descriptor**、
  `0044` MT6797 display PWM。
- 我们目前靠 `linux-gemini` 的 DRM 已能亮屏，**不需要**这些；只在将来要
  上游化时回头看。

### 3.4 WiFi：他们走主线，我们走 vendor 血统

对方 `docs/HARDWARE_SUPPORT.md` 的 Wi-Fi 一行是极其详细的记录：主线
自研驱动经历了 `wiphy 注册 → 单信道扫描 → WPA2-PSK 四步握手 → DHCP →
600 s 单生命周期 → 重连`，最终 WMM/HT 下约 **22.6 Mbit/s TX / 20.5 Mbit/s
RX**；瓶颈是“接收靠轮询，WLAN HIF 中断线从未触发”，且发现厂商驱动会写
SDIO function-0 中断使能而主线没写。

对照：Gemian vendor 驱动 14.6 / 31.5 Mbit/s；我们的 `linux-gemini` 驱动
是 vendor 血统，所以**性能上不必羡慕他们**。只有当我们想“以后能跟着主线
升级”时，才需要他们的 `docs/hardware/mt6797-wifi*.md` 和 ICU/DMA 分析。

### 3.5 他们的工程纪律（可选借鉴）

- 每个实验先写“假设 → 可区分证据 → 每种结果对应的下一步 → 停止条件”，
  不允许“只改标记文本”的重复烧机；
- 结论分 `unknown / enumerates / partial / working / stable / regressed`，
  `working` 只给“具名验收测试通过”，从不把“能起来”当 support；
- 硬件事实与实验过程分离（`docs/hardware/` vs `experiments/`）。

我们把这条压缩成一句写进调试手册即可：**一次烧机只验证一个变量，
先写清“看到什么就说明什么”**。

---

## 4. 明确不采纳

| 他们的做法 | 为什么不跟 |
| --- | --- |
| 只写 `boot2`、主 `boot` 永远不碰，靠 Gemian 3.18 作为返回路径 | 我们的目标就是“替掉系统”；但保留 3.2 的“先用 recovery/boot2 验内核”做法 |
| 内核用主线 7.1.3 + 551 个本地下游补丁 | 我们要的是能日常用的镜像：7.2.9 vendor 血统的 WiFi/DRM/键盘更完整，维护面更小 |
| 没有用户态发行版（只有诊断 initramfs） | 我们的交付物是 Arch rootfs |
| 用 netcat 交互 shell 当唯一调试通道 | 我们已有 netconsole（只读、不断线、能抓 panic 前的日志），nc 2323 作为交互补充 |
| 把 watchdog 当自动复位手段（故意不喂狗） | 现场容易丢；我们用“持续喂狗 + netconsole + pstore”保留现场 |

---

## 5. 一句话总结

对方的**硬件事实档案**（ramoops 精确布局、键盘矩阵语义、WiFi/HIF 行为、
显示补丁索引、boot2 安全纪律）是这个设备目前最完整的公开资料；
我们已把其中**能立刻用上的两条**落地（pstore 事后取证、watchdog 打开
期限），其余按需查阅即可，内核树继续走 `linux-gemini 7.2.9`。

---

## 6. 2026-11-18：跟到 `5bae59ac`（0816 之后的全部新增）

上游从 `7c3fcd37`（11-05）走到 `5bae59ac`（11-17 21:08 -0500），提案编号到 **0823**。
我们上次同步到 0816，之后新增的七条是：

| 编号 | 主题 | 采纳 |
| --- | --- | --- |
| 0817 | SODI：SYS_CIRQ 改回 kick 之后编程 | 否（本仓库没有 SODI，只做 `mem`） |
| 0818 | WiFi `power_save` 默认 fast(2) | 早已等价实现（`030945cd1`） |
| 0819 | `sodi_idle`：可不注册 CPU0 cpuidle | 否 |
| 0820 | `sodi_idle_states`：只注册 WFI 一个 state | 否 |
| 0821 | `sodi_timer_cap`：周期在下一个 local timer 前结束 | 否 |
| 0822 | 周期前检查 CPU0 的 SGI/PPI（GICR）与 ISR_EL1 | 否 |
| 0823 | 上电 OCV 参与学内阻（`anchor_trusted = true`） | **是**（内核树 `4917cb0`） |

**SODI 这条线他们自己已经判死**：`experiments/2026-11-07-mt6797-cpuidle/README.md`
的 Conclusion 写着"已装固件上没有 WFI 以下的 per-core idle state，可用杠杆只有
暗屏 hotplug 与 `mem` suspend（42 mA vs 73 mA）"。D5a/D5b/D5f 的复位现象
（两个 idle state + 入站 ping）在 0822 之后仍未消除，D5h 只是定位挂死点。
所以 0817/0819–0822 对我们没有可抄价值，除非以后真的要上 SODI。

新增的**硬件事实**（可直接引用）：

- 600 s s2idle（电池、暗屏、CPU1–7 下线、CONSYS/相机卸载）**73.3 mA**，
  `mem` **42 mA**；暗屏只剩 CPU0 时整机 77–80 mA。
- 暗屏 hotplug 省电实测：D = W1−W3 = 34.5 mA，L = W1−W2 = 25.6 mA（占 D 的 74%），
  CPU1–3 再 8.9 mA。
- eMMC：HS400 读取 200–260 MB/s；只有 HS200 时多块读会静默失败退化成"一扇区一命令"。
- microSD：0778–0781（latch clock 1 / CKGEN 0 / 32 格调谐）之后 1989 次多块读 0 CRC；
  我们 DTS + `mtk-sd.c` 已一致。
- VDEC：MM21 去瓦片是 CPU 干的，1080p 约 7 ms/帧（我们的后台线程版 4.7 ms）；
  mpv 1080p 全屏卡顿是显示路径限制，软解更差。
- 0609/0614：microSD SDR104 需 192 MHz 时钟源；我们的 `gemini-sd-speed` 已按卡实测选择。

**没抄但值得用户决定的两条**（数字见 `docs/PROGRESS-CN.md` 同日那节）：

1. `battery-headroom` 的 `leak_pct` 默认 30 % → 50 %（他们 T11 实测超过 3.10 V 目标
   最多 28 mV）。A 机实测代价是 caps 1391/1625/1677 → 1274/1495/1495 MHz。
2. 暗屏后 hotplug 掉 A53 大簇/L 簇（约 25–35 mA），我们熄背光后目前不做任何降载。

## 7. 2026-11-19 拉取：`a521f913..8016e423` 全是 cpuidle / SODI，无可采纳项

`git fetch --filter=blob:none origin main` 后对比上次同步点 `a521f913`：

| 项 | 结果 |
| --- | --- |
| 新提交 | **28 个，全部 `cpuidle:` 前缀**（D5m → D5r 的一串实验） |
| 新增 proposals | 0826/0827/0828/0830/0831 —— **都改 `soc/mediatek/mt6797-spm-sleep.c`**（"停在 PCM 周期里"、"从 POWER_ON_VAL1 起 r7"、"记录 r0/r7/POWER_ON_VAL0/1"、"PCM_EVENT_VECTOR_EN"） |
| 其它文件 | 只动了 `experiments/2026-11-07-mt6797-cpuidle/`（README + d4/d5m 脚本）和 `patches/series*` |
| 结论 | **没有新的可用优化**。cpuidle/SODI 是我们早已明确不跟的方向（他们最新的 28 个提交仍以 PCM 卡死 / watchdog 复位收尾，vendor r7 也没解决问题）。硬件事实文档这次没有更新。 |

这条同时说明：我们 2026-11-17 同步的 0812-0815（WiFi 802.11 省电 fast/max 档、`set_power_mgmt`
路径）已经是最新一批"可采纳"的内容；此后上游只在这个我们不跟的方向上继续推进。

### 为什么这 28 个提交不能采纳（具体理由）

1. **它们没有产出"能用的状态"，只是调试旋钮。** 5 个 proposals 0826-0831 全部改
   `drivers/soc/mediatek/mt6797-spm-sleep.c`，加的是一组"可选"开关：记录 `r0`/`r7`/`POWER_ON_VAL0/1`、
   可选地等待或跳过 IM fetch、可选地清 `PCM_EVENT_VECTOR_EN`、"到点用 PCM 看门狗收尾卡死的周期"、
   "从 vendor 的 `POWER_ON_VAL1` 起 `r7`"。这些是**下一次实验的观测手段**，不是特性；
   配套的 `d4.sh` 是他们的测试床（烧模块 + 按键窗口 + 手工 `online`），不是产品代码。
2. **他们自己记录的最新结果仍然是挂死。** D5r（2026-11-18）：两状态程序跑了 88 个周期后
   一个周期再没返回，**CPU0 进入挂死周期后连 RAM console 都不再打印**，
   没有 RCU stall / Oops / 看门狗行，最后靠 mtk-wdt 复位；latch 签名与 D5l/D5o/D5q run 2 完全一致；
   用 vendor 的 `r7` 值也没解决。也就是说：**根因（PCM 卡住的时序）还没找到**。
3. **他们的结论本身就不是"做 cpuidle"**：*"这颗固件上不存在 WFI 以下的每核状态"*，
   能用的杠杆只有 ① 灭屏时 hotplug、② 走 vendor `pcm_suspend.bin` 的 `mem`。
   ①我们不需要（熄屏直接 s2idle，SoC 停得比 hotplug 更彻底）；②**我们已经在 2026-11-15 采纳**
   （补丁 0107/0110/0111/0112 + `gemini-deep-suspend`，B 实测 42 mA vs s2idle 73 mA，见
   `docs/CPUIDLE-CN.md`）—— 所以"可用的那一半"我们早就拿走了，剩下的正是他们还没跑通的一半。
4. **试错成本在我们的使用场景下不可接受**：每一次 D5 系列的实验都是一次可能的硬挂
   （无 Oops、只能长按电源 10 s），而这两台是我们唯一的日常机（A 机的电芯还很虚）。
   他们那边有"device custodian"+ 串口/电源控制，我们没有。
5. **补丁基座不同**：他们跑 7.1.3 + 自己的 `mt6797-a53-station-a72` profile，我们是 7.3.5 +
   `gemini_defconfig`，而这几块代码（SPM/PCM 序列）在两者之间没有共同的测试基线，
   照抄等于替他们继续调试。
6. **收益只有 25–35 mA 量级**（他们的 D = 34.5 mA 是"灭屏 + 下线 CPU1-7"），而我们的
   合盖路径已经在 s2idle 里，且 `gemini-idle-dim` 管熄屏；在这个量级上冒"设备挂死"的风险不划算。

> 结论：**跟踪但不采纳**。等他们的 D5n（两状态、无资源事件）或 S2（suspend 里关 CPU0）
> 真正跑通、并且给出可用的状态定义时再评估；届时我们的入口已经现成
> （`mt6797-spm-sleep.ko` + `gemini-deep-suspend` + `gemini-config` 的「合盖 SPM 深睡（实验）」开关）。

## 8. 2026-11-24 拉取：`8016e423..2392da9a`（171 个提交，167 个 cpuidle，4 个可参考）

`git fetch --filter=blob:none origin main` 后对比 §7 的同步点 `8016e423`：

| 项 | 结果 |
| --- | --- |
| 新提交 | **171 个**（2026-11-19 → 2026-11-24） |
| 前缀分布 | `cpuidle:` **167**、`cpu:` 2、`station init:` 1、`power:` 1 |
| 新增 proposals | 0832-0854（**除 0853 全部改 `soc/mediatek/mt6797-spm-sleep.c`**：SYS_CIRQ 应答、看门狗收尾、按键计数、ACINACT、26 MHz 保持、SODI 变体、pause mask 分组、PSCI 入口、SODI 里给 CPU0 掉电、idle 状态接管 power-down 入口） |
| 采纳 | **2 项**（0853 电量计、`fallback_ua` 兜底），见下 |
| 结论 | cpuidle 仍是"没跑通"的方向（**但这次第一次有正面结果**，见末段），其余 2 个 `cpu:` 提交是文档更正 |

> 本地 `sources/reference-ixoo-mainline` 的工作树停在旧的 `7c3fcd37`（分叉，ahead 1/behind 948），
> 所以**看新内容要用 `git show origin/main:<path>`**，别直接 `cat` 工作树里的文件。

### 8.1 采纳：插着充电器时不用上电 OCV（0853）

`drivers/power/supply/mt6351-fuel-gauge.c` 的 `mt6351_fg_pwron_anchor()` 现在先读
PMIC 的充电器检测（`CHR_CON0` `0x0f78` bit5 `RGS_CHRDET`，与 `mt6351-usb-type.c` 同源），
**有充电器就整段跳过**，退回"端电压 + 电流×内阻"校正；日志 `charger present: start-up OCV not used`。

他们的证据（card-32，同一颗电芯）：

| 开机 | 线 | 上电 OCV | 表 | 显示 |
| --- | --- | --- | --- | --- |
| 16:13 / 16:15 / 16:16 | 拔 | 3.726 / 3.730 / 3.727 V | 16-17 % | 17 / 18 / 17 |
| 16:17:42（带载断电后几秒上电） | 插 | **3.566 V** | **1 %** | **1 → UPower 判临界关机** |
| 16:41（关机充 23 min 后） | 插 | — | — | 35（4.010 V @ +0.72 A，实际约 10 %） |

**两次坏样本都是插线开机**：充着电时采样带着充电电流的 I×R，断电后秒开时电芯还没恢复。
我们这份驱动原本已有"和实测端电压差 >300 mV 就丢弃"的闸门（本机 `0x0e2a` 曾读到 3.62 V
而电池 4.29 V），但 3.566 V 与真实值只差一百多毫伏，闸门拦不住 —— 两条**互补**，都要。

### 8.2 采纳：电量计报数前按 1 A 算预算（station init）

他们把 `battery-headroom` 挪到"设 schedutil"之前加载，并给 `fallback_ua=1000000`：
电量计开机要 **11-20 s** 才报第一次 `CURRENT_MAX`，默认 `fallback_ua=0` = 那段窗口不限频，
低电量电芯上"A72 全开 + schedutil"会把电芯拉到 PMIC 2.70 V 截止（他们三台 boot 16 % 不到一分钟掉电）。

我们写进 `rootfs/overlay-linux-gemini/etc/modprobe.d/50-battery-headroom.conf`（与既有
`charger_max_ua/charger_floor_uv` 同一行）。本机 2026-11-11 那次"低电量开机十几秒一重启"
正是这个空白窗口，`gemini-power-guard`（250 ms 看电压）只能兜住已经掉下去的部分。

### 8.3 只作事实记录（不改代码）

- **键盘扩展器的 EINT 父中断是 `5-005b`（EINT 10，电平），触摸屏是 `3-0062`（EINT 8，边沿）**
  （他们 `3a23fd53` 的更正；D6c 实测"按一下键 → EINT 10 从 0 到 8、matrix-keypad 一行 0→1、
  EINT 8 保持 0" ⇒ 键盘确实经 EINT 10 到 Linux）。我们的 DTS 与之一致
  （`mt6797-gemini-pda-linux-gemini.dts:2352` 是 `<10 IRQ_TYPE_LEVEL_LOW>`，
  触摸屏两处 `<8 IRQ_TYPE_EDGE_FALLING>`）—— 但我们 2026-11-08"行中断模式下驱动一次扫描都不做"
  是另一个问题（他们那条 EINT 计数是 SODI 唤醒窗口里的观测，不是同一套宿主路径），结论不变。
- **image 138 断电复盘**（`1cf5b03d` + `949fc9d6`，都只改 `experiments/2026-11-01-mt6797-all-cores/README.md`）：
  三台 boot 在 16 % 时一分钟内掉电 → 归因"init 先设 schedutil、后加载 battery-headroom，
  后者在电量计报数前不限频"；第四次插线上电是**干净关机**（UPower 按电量计 1 % 关），
  不是掉电 —— 这就是 0853 要修的 1 %。

### 8.4 不采纳（cpuidle 继续挂起，但这次有进展）

D6g（`2417357d`）**第一次**记录到"按键从 power-down 入口唤醒 CPU0 并到达键盘驱动"，
D6c 148 个干净周期，D6a 15/15 通过（221 MHz、CPU0 经 PSCI 掉电）；D6h/D7a 仍在提。
但 0849-0852/0854 依旧是实验旋钮（pause mask 分组二分、`psci_cpu_suspend_enter` 导出、
SODI 里给 CPU0 掉电、idle 状态接管 power-down 入口），没有产品化状态、也没有"D5n 或 S2 一晚不挂"的记录，
§7 的 6 条理由全部仍然成立。**触发条件不变**：等他们有一整晚不挂的记录 + 可用状态定义再评估；
届时入口已经现成（`mt6797-spm-sleep.ko` + `gemini-deep-suspend` + `gemini-config` 的「合盖 SPM 深睡（实验）」）。

**下次同步点：`2392da9a`（2026-11-24 09:01:25 -0500）**。

## 9. 2026-11-25 拉取：`2392da9a..ac53e6ef`（74 个提交，WiFi 保留 phy 是最大收获）

同步点 `ac53e6ef`（2026-11-24 21:31 -0500 "cpuidle: soak D cut short; the owner keeps SODI
on for the trip"）。这一批 cpuidle/SODI 仍是主线（D6/D7 各种试探），但**第一次**出现了
和我们痛点正面相关的一组：WiFi 重启时不销毁 phy、rfkill 状态跨重启、电量计计数电量。

### 9.1 已采纳

| 上游 | 我们怎么做 |
| --- | --- |
| `d74b327d` / `851e26ee` / `65167c8d` / `cc39f36a`（0858 + gemini-base 68） | 内核补丁 `patches/kernel-7.3.6/0043` 直接套 0858（`counted_charge_uah` RW 属性 + `-EBUSY`/`-ERANGE`/`-ESTALE` 三道闸）；用户态自己写 `gemini-fg-keep save/restore/status` + 两个系统单元（关机前 save、开机 restore），再加"关机超过 6 h 或时钟不可信就不恢复"这道闸（我们没有 gemini-base，也没有 RTC 备用电池） |
| `6df82205`（0866+0867 保留 phy）/ `998fcad1`（0869）/ `43cc…` | **机制**采纳、代码重写：我们是 cfg80211 fullmac（没有 `struct mt6797_mac`），所以只搬"phy 归比一次固件寿命更长的对象所有"这条。实现是 `mt6797_wifi_radio_halt()` / `_resume()`：halt 只做数据面收尾（carrier off、cancel 各 work、清 tx、`cfg80211_disconnected`），**不** unregister；resume 只清"本次固件寿命"里的状态（连接/扫描/序列号/省电下发记录）并保留 netdev 的 MAC。实测见 PROGRESS 2026-11-25 |
| `406cc4de`（gemini-base 70 掩掉 systemd-rfkill） | `scripts/rootfs/build.sh` 掩掉 `systemd-rfkill.service` / `.socket`。理由与我们 2026-11-12 的"wlan0 消失"一致：重启会换 phy，`systemd-rfkill` 5 s 后写盘、再来时把旧 phy 的 block 套到新 phy 上；而且它和我们 `state.conf` 的 wifi 开关互相打架。代价：rfkill block 不再跨重启保留 |
| `b1f3d041` / `f59dcee1` / `43f83040`（arch-root 72/73） | 只采纳**结论**（挂起前把 CPU 弄回来），没有采纳实现：他们那条 22–41 s 的卡顿来自 SODI（全系统只剩一个 CPU 在线 + 深睡程序），我们的 s2idle 路径根本不下线 CPU（`gemini-idle-park` 只在熄屏时下线 A72，而合盖走的是 s2idle），实测 4 轮悬起/唤醒都没有卡顿。等哪天真用 SODI 再回来抄 sleep hook |
| `0d366d80`（gemini-base 74 不自动锁屏） | 我们本来就满足：`kscreenlockerrc` 是 `Autolock=false/LockOnResume=false/LockOnStart=false`，`gemini-suspend` 里**没有**加锁调用，只有合盖策略选"锁定"(KDE LidAction=4) 时才 `loginctl lock-session` |

### 9.2 不采纳（附理由，别再重复评估）

- `fc2a7072` / `3883e0a3`（0872 静默链路上挂住 WLAN 中断，省 10 倍空闲中断）：我们的 IRQ
  **同时**送命令响应（`struct mt6797_wifi_hif_wait_event` 的等待截止是几百毫秒到 1.5 s），
  挂 1 s 会让命令超时；要安全就得像上游那样只在"没有 outstanding 命令、tx 队列空、
  最近 1 s 双向都没有单播帧"时 hold，而我们没有 rx-reorder/BA 那套判据可复用。
  收益是空闲中断/CPU（不是深睡，我们没有 SODI），风险是把一次慢命令变成链路故障 —— 不做。
- `30357f4c` 里的 0864（省电命令串行化）：我们的 `ps_work` 本来就按 `bss.generation` 去重、
  只在关联+端口授权后发一次，没有上游那种会掉 credit 锁的等待。
- 0865（统计中断来源）：我们的 `pump_stats` 已经在数 interrupts/rx_packets/rx_dropped/
  rx_budget_yields，够用。
- cpuidle / SODI 全家（D6a–D6h、0854 power-down entry、pause-mask 位 20–27 的 bisect）：
  维持 §7/§8 的结论，触发条件不变（今晚不挂 + 给出可用的状态定义）。
- `91776c88`（gemini-base 71 日常开 SODI）/ `2c10ff09`（把 Wi-Fi 链路交给 iwd）/
  `43092b9e`、`1314d1f0`、`dca44eda`、`4463e934`、`9d69da9d`（他们 mac80211 形态的
  join worker 节流与 rfkill 重启细节）：换架构才有意义。
- `b408b5b3`（熄屏后 DRAM 请求与 CG-gated mask）：他们的显示节能路线，我们合盖走 s2idle、
  熄屏走背光 0，没有对等的 DPMS/DRAM 路径。

### 9.3 下次同步点

`ac53e6ef`（2026-11-24 21:31 -0500）。本地工作树仍是分叉的 `7c3fcd37`，
新内容一律 `git show origin/main:<path>` 读（blob:none 部分克隆按需拉 blob）。
