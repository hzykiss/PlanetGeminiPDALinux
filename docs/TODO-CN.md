# 待优化 / 待办清单（2026-11-05 定稿）

这份清单只记「**还没做**」和「**做了但没验证**」的事，每条都带实测数据、根因线索、改法和验收方式，
免得下次重新量一遍。已经做完的优化不在这里，见 `docs/NEXTKDE-CN.md`（性能/内存/开机各节）和
`docs/PROGRESS-CN.md`。

> **2026-11-15 更新**：本文是 **NextKDE 2026-11-05 的基线**，部分数字已被后续改动超越：
> P0 键盘轮询已由内核补丁 0049 改成自适应（空闲 100 ms，i2c ~630–950/s，不再是 20 ms/2900/s）；
> `journald` 已收到 32M；`gemini-gpu-freq`/`gemini-cpufreq` 已做 timer/Type=exec 化；
> `window-bridge` 50 ms 空轮询已修（`patches/nextkde/0001`）。保留原文作为历史数据与验收方法。
> 当前跨桌面剩余项见 `docs/OPTIMIZE-TODO-CN.md` §41。

基准机器：A 机（`10.15.19.82`），NextKDE 镜像，kernel `7.2.9-gemini #104`，DSI-1 2160×1080
（57.1 Hz），GPU OPP 238/365/442.5 MHz。空闲基线（10 s 窗口，占**单核**百分比）：

```
整机 5.6%（10 核）  quickshell 4.8  kworker 合计 ~7  wireplumber 2.5
sugov:8 2.3  kos-platform 2.2  sugov:4 1.2  kwin 1.0  pipewire-pulse 0.9
MemAvailable 1.8-2.0 GB   Shmem 510 MB   journald 62 MB
```

---

## P0：键盘矩阵轮询（当前最大的一块空闲开销）

**现象**：驱动自己打日志 `matrix-keypad keyboard-matrix: polling mode, interval 20 ms`，
即每秒做 50 次全键盘扫描；每次扫描都要经 i2c 读 AW9523 的 8 个行线 + 7 个列线。

**实测**：
- `/proc/interrupts` 增量：**IRQ 223（= `1101c000.i2c` → i2c-6，aw9523-pinctrl）2898 次/秒**，
  IRQ 242（= `1100e000.i2c` → i2c-7）879 次/秒。
- 进程侧代价：`kworker/0:2-events` 3.1%、`kworker/6:0-events` 1.6%、两个
  `kworker/*-mm_percpu_wq` 各 1.3%、`kworker/u41:3` 1.1%，**合计约 7% 单核**，而且板子上的
  i2c 总线常驻活动也意味着额外功耗（这块没有工具能量，按常理估算）。

**根因线索**：`gpio-matrix-keypad` 在 `arch/arm64/boot/dts/mediatek/mt6797-gemini-pda.dts`
（权威文件是 `patches/dts/mt6797-gemini-pda-linux-gemini.dts`）里没有走中断：DTS 注释写得很明白
——「untested parent interrupt domain … gpio-matrix-keypad selects polling below, so it will not
request row GPIO interrupts either」。所以是无条件 20 ms 轮询，没有键按下时也照扫。

**改法（三选一，按风险从低到高）**：

1. **自适应轮询（推荐，改动最小）**：改 `drivers/input/keyboard/matrix_keypad.c`，
   无键时把轮询间隔拉长（如 100 ms），检测到按键立刻切回 20 ms 并在按键持续期间保持。
   键入延迟只在**第一下**增加 ≤100 ms（按下后立即恢复 20 ms），收益是稳态几乎为 0。
2. 直接把 `MATRIX_SCAN_INTERVAL` 之类常量调大到 50 ms：一行改动，收益减半，延迟线性变差。
3. 走 AW9523 中断：需要确认 INT 引脚接到哪个 GPIO/EINT，并让 pinctrl 注册 `irq_chip`
   （那份「untested parent interrupt domain」的注释说明前人没验过），收益最大、风险也最大。

**验收**：`/proc/interrupts` 里 IRQ 223 从 ~2900/s 掉到接近 0（自适应方案在无键时应 <50/s）；
`python3` 的空闲采样里 kworker 合计从 ~7% 掉到 <2%；同时**实机敲键盘确认无丢键、无连击**，
尤其是 Fn 层和「同行两键」（2026-11-03 修过 `drive-inactive-cols` 那个 bug，改扫描逻辑时不要退回去）。

**纪律**：这是内核改动，按 2026-11-05 16:56 的约定必须**独立做**——
`cp -a sources/linux-gemini /home/hzy/nk-kern`、独立 `O=/home/hzy/nk-kern-out`、
`scripts/50-bootimg.sh` 输出另起名（如 `gemini-boot-nk.img`）、只刷 `-p boot`（12-14 s）并留
已知可用的 boot 镜像做回滚；**不要**动共享的 `patches/kernel` / `patches/dts` /
`out-gemini/kernel` / `out-gemini/gemini-boot.img`（另一台终端正在用同一份内核查电池计）。
验证通过后再落成 `patches/kernel/0039-…` 并把 DTS 侧改动加到权威 DTS。

---

## P1：音频栈空闲开销（约 3.4% 单核）

**现象**：`wireplumber` 2.5% + `pipewire-pulse` 0.9%，桌面上没有任何音频播放。

**线索**：还没查过它们醒在什么上。第一步是 `pw-top` 看有没有常驻的活跃节点/链路，
再看是不是 ACP 的音量轮询或蓝牙/HFP 等 profile 探测。

**改法**：优先试 `node.suspend-on-idle = true`（wireplumber 配置）让空闲时挂起 sink；
如果确实是某个客户端在轮询，改那个客户端而不是关掉整个音频栈（KOS 要放提示音）。

**验收**：休眠 10 s 采样里两者合计 <1%，同时 `wpctl status` 里 sink 仍在、`pw-play` 出声正常。

---

## P1：sugov（schedutil）线程的唤醒抖动（约 3.5% 单核）

**现象**：`sugov:8` 2.3% + `sugov:4` 1.2%，纯空闲、无负载。

**性质**：这不是独立问题，而是「谁在频繁唤醒 CPU」的**镜像指标**。上面 P0/P1 两项做完
大概率会跟着掉；也可以顺手量 `/sys/devices/system/cpu/cpu*/cpufreq/stats/time_in_state`
和 `perf`（本机没有 perf，可临时装）确认不是某个定时器在 10 ms 级触发。

**结论先行**：不要单独去「优化 governor」（试过把 GPU 钉在某个频率对掉帧无改善，
CPU 侧同样没理由靠调 governor 省 CPU）。

---

## P1：quickshell 空闲 4.8%（后续要做成上游补丁）

**现状**：已经从早期的 8–17% 降下来（glass 特效关闭、控制中心 keep-mapped + 预热、
Prism 定时器剔除噪声验证过），但仍有 4.8% 是 KOS 自己的定时器 + QML 绑定。

**已知定时器清单（按可疑度）**：
- `shell/desktop/modules/dock/WindowService.qml` ~191：500 ms 顶层窗口计数轮询（只在数量变化时才干活）
- `desktop/modules/deskcenter/DeskCenterWindow.qml`：250 ms ×2、1000 ms
- `desktop/modules/bar/NetworkService.qml`：面板打开时 3 s、连接时 1 s、关闭时 60 s
- `desktop/modules/deskcenter/ActivityUsageService.qml`：10 s
- 650–800 ms 的一次性定时器（AppLauncher/QuickSearch/IconThemeReload/ControlCenterPanel/StageSidebar）

**改法**：逐个注释掉做 A/B（改 `~/.config/quickshell/kos` 下的副本、`systemctl --user restart
kos-shell` + 12 s 稳定），确认收益后按 `patches/nextkde/` 的方式落成上游补丁，由 `scripts/61`
在 clone/reset 之后 `git apply`。

**验收**：同一台机、同一 boot 内 A/B，quickshell 空闲 CPU 相对下降，且**没有功能退化**
（坞/栏/控制中心/搜索都要在，掉帧率不许变差——用「一个长驻全屏动画客户端 + QSG_RENDER_TIMING
解析 >25 ms 帧数」那套方法）。

---

## P2：内存（当前 shell ~600-680 MB、kwin ~210 MB、Shmem 510 MB）

已做过：CJK 字体裁到 Regular+Bold（-170 MB）、掩掉 7 个 Plasma 辅助单元（-100~240 MB）、
plasmashell 让位（-180 MB 进程）、壁纸换 2160×1080 源。

剩下的方向：
- `NotoSansCJK-Bold.ttc`（97 MB）要不要也裁：视觉 A/B **两次结论不一致**（截图字节数几乎相同，
  但 Bold 缺失在标题上应该有感觉），要拿真实界面文案（含中文标题、通知、菜单）逐屏对比后再定。
- 全屏层数/纹理：shell 的 anon 356-423 MB 集中在 ≥4 MB 的 rw-p 块（2160×1080×4 = 8.9 MB/层），
  减少常驻全屏层（例如 DeskCenter 的透明全屏层能否按需 attach）比查分配更有用。
- `Shmem 510 MB` 里有一半是 huge page（KWin 缓冲），属正常。

**不要**再提「删 plasmashell 省内存」以外的组合：A/B 已经证明壁纸接管是内存**打平**
（进程少了 ~180 MB，壳子多 ~90-120 MB），它的价值在「壁纸不再依赖 plasmashell」，不在省内存。

---

## P2：开机 13.7 s 里还能挪的 3 项

`systemd-analyze blame`（2026-11-05）：`gemini-config-apply` 4.9 s、`gemini-gpu-freq` 3.8 s、
`gemini-wifi` 3.8 s、`rtkit` 3.7 s、`logind` 3.7 s，`gemini-time-sync` 20.9 s（已在关键路径外）。

- `gemini-gpu-freq`（等 panfrost deferred probe，最多 45 s）与 `gemini-cpufreq`（等 A72 policy8
  约 45 s）本质相同，都可以走 timer 而不是 `multi-user.target` 的 oneshot——`gemini-cpufreq`
  已经改成 `OnBootSec=45s` 的 timer 并把开机从 51 s 拉回 13.7 s，`gemini-gpu-freq` 可以照做。
  **注意**：timer 的 `OnBootSec` 必须落在开机事务结束之后，3 s 会排进事务里，
  `systemctl is-system-running` 会一直答 `starting`。
- `gemini-wifi` 4.0 s：可以拆成「先起接口」+「后台扫描/连接」，别挡住 `network.target`。
- `rtkit`/`logind` 属系统自身，不动。

---

## P2：journald 上限再收一档

现在 `SystemMaxUse=64M`，实测稳定在 62 MB。改成 `32M`（`SystemMaxFileSize=16M` 保持）能再省
30 MB eMMC，代价是更早的日志被覆盖——刷机后排查通常只看当次 boot，够用。

---

## 待验证（做了但没在真机上跑过）

- **Kali 侧的 CPU 频率开关 timer 化**：`scripts/64-build-kali-image.sh` 把 `gemini-cpufreq`
  从多用户单元循环挪到了 timer 列表，但**没有构建过 Kali 镜像**，属于未验证改动。
- **`gemini-config` 的 `cpu`/`gpu` 开关「刚开机读到 off」**：属竞态（`policy8` 和 devfreq 的
  `max_freq` 还在被 helper 写），78 s 后读就正常；如果要做成"永远不错"，得让 helper 写完标记一个
  `/run` 文件，`get_*` 先看标记。

## 想提上游的三个修复（比长期维护树外补丁划算）

1. `glass.so` 是唯一吃掉帧预算的 KWin 特效（默认开、3.6–4.8% 帧超 25 ms；关掉 → 0.54%）。
2. 控制中心是 `PopupWindow` 每次打开都 unmap → 重新 polish 整个子树（一次 2 s 单核），
   改成常驻映射 + 预热后首开 0.2–0.8 s。
3. `window-bridge.js` 50 ms 空轮询（20 次/秒空 D-Bus）→ 入队唤醒（已在本仓库
   `patches/nextkde/0001-…patch`，实测 3.9% → 2.3%）。

提之前先把三者都整理成「现象 / 复现 / 测量方法 / 补丁」的 issue 文本，附上本文档里的数字。

---

## 工具与工作区备忘

- 验证用 rootfs 副本：`/home/hzy/nk-verify/rootfs`（4.2 G，可随时删）。
  `OUT_DIR=$PWD/out-gemini ROOT=/home/hzy/nk-verify/rootfs NEXTKDE_REPACK=0 make nextkde-bake`
  可以**不改动出货树**地验证「全新构建是否带上全部优化」，自检清单见 `docs/NEXTKDE-CN.md`
  的「全新构建自检」一节。
- 性能量测方法（帧率/掉帧、逐进程 CPU、pty 驱动 TUI、uinput 注入指针/键盘）全部记在
  `docs/NEXTKDE-CN.md` 对应小节；要点：`/proc/<pid>/stat` 的 14+15 字段是 100 Hz tick，
  **CPU% = tick 差 / 窗口秒数**（不要再乘 100）；`pgrep -x` 匹配不了 >15 字符的进程名。
- 本仓库同时被另一台终端使用（B 机 / 电池计 / GNSS）：改共享文件前先 `git status` 看有没有
  别人的未提交改动，`git pull --rebase` 后再提交，**不要 force push**。
