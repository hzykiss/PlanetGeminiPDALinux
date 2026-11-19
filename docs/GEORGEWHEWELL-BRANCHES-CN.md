# 同类工程可照抄清单（2026-11-19 复查）

我们的内核基线来自 `georgewhewell/linux-gemini`。2026-11-19 重新扫了他仓库里的
**52 个分支**（大量 `codex/*-20260902`、`integration/*-20260902`），基线是
**Linux 7.1.3**（我们已移植到 7.3.4，所以补丁要重排，但 MT6797 硬件代码基本不受
上游改动影响）。下面是逐项的"我们有 / 我们没有"结论与可抄程度。

抓法（blobless，单个分支 ~7 s）：

```bash
git init /tmp/gw && cd /tmp/gw
git fetch --filter=blob:none --depth=60 https://github.com/georgewhewell/linux-gemini \
    codex/mt6797-seninf-mainline-20260902
git show <sha> --stat         # 触发按需取 blob
```

---

## 1. 优先级 A —— 直接照抄，能解决我们已知的缺口

### 1.1 SP5509 摄像头模块（5 个提交，`codex/mt6797-seninf-mainline-20260902`）

我们前摄就是 **SP5509 SLS 模块**（SK Hynix Hi-556 寄存器兼容），但驱动里**完全没有
SP5509 的配置**：`grep -c SP5509 drivers/media/i2c/hi556.c` = **0**。现在是拿 Hi-556 的
寄存器表去驱动 SP5509，正好解释了两个实测怪现象：

| 我们实测到的 | 原因（他们的实现） |
| --- | --- |
| `analogue_gain` 写 `0x0076`，读回**恒 0x0000** | SP5509 需要自己的 `sp5509_global_regs`/`sp5509_config`（曝光 min/margin 4/4，不是 6/2） |
| 曝光写 `0x0074` 能读到值，但视觉验证一直卡住 | 曝光/增益要靠**组保持**写：`0x0046 ← 0x0100` → 写值 → `0x0046 ← 0x0000`（`sp5509_write_control()`） |
| `link_frequency` 437 MHz | SP5509 的链路是 **440 MHz**，MCLK 24 MHz |
| 只有 2592×1944 / 1296×972（沿用 Hi-556 表） | 可加 **1296×972@220 MHz 分 bin 模式**和 **640×480 高帧率模式** |

| 提交 | 规模 | 内容 |
| --- | --- | --- |
| `419fa91` | +279/−50 | `hi556_config` 抽象（`analog_gain_reg`/`exposure_min`/`exposure_margin`/`supports_digital_gain`）+ SP5509 识别与寄存器表 |
| `9ffdd7d` | +130/−17 | SP5509 分 bin 模式（1296×972@220 MHz、640×480@110 MHz） |
| `018e57d` | +112/−15 | 组保持写曝光/增益（`0x0046` 锁存） |
| `c09e814` | +46/−11 | 按 SP5509 供电表排序上电（MCLK/reset/pwdn 低 → DOVDD …） |
| `aca95ac` | +92 | Gemini 摄像头 media graph（SP5509 → SENINF → CAMSV0）DTS |

对我们最省事的做法：**只抄前 4 个提交的 `hi556.c` 部分**（我们的 seninf/camsv 已经能出
帧，DTS 那 92 行不需要），然后在真机上验 `analogue_gain` 读回和 640×480 高帧率。

### 1.2 MT6797 蜂窝（CCCI/MD1）—— 我们其实"只差编译开关"

`docs/OPTIMIZE-TODO-CN.md` 写的"没有 MT6797 CCCI"**已经过时**：

- 驱动在树里：`drivers/net/wwan/mediatek/mtk_mt6797_ccci.c`（**2656 行**，比他们分支的
  1287 行还新）、`mtk_mt6797_ccci_fs.c`、`..._speech_port.c`、`..._imsc_port.c`、
  `drivers/net/wwan/mediatek/mt6797/{cldma,md1,clocked_observer}.c`；
- 生命周期骨架也在：`drivers/soc/mediatek/mt6797-md1-*`（41 个文件，cold-owner / hs /
  emi-mpu / cldma / firmware-loader / LK-handoff-probe / KUnit）；
- **设备树已经 `status = "okay"`**：`patches/dts/...gemini.dts:1122` 的
  `md1_ccci: modem@10014000` 带全套 reg/irq/memory-region；
- **唯一缺的是 `CONFIG_MTK_MT6797_CCCI`（及其 `MD1_COLD_OWNER`/`MD1_LK_HANDOFF_PROBE`
  依赖）没有打开**（`patches/config/gemini-arch-linux-gemini.fragment` 里 0 命中），
  而且驱动"additionally gated by a read-only module parameter"。

他们的 `codex/cellular-mainline-20260902`（约 40 个提交、+3.5k 行）提供的是**知识**而非
代码：`docs/wwan: document MT6797 CCCI architecture`、dtso 试验覆盖
（`-md1-ccci.dtso` / `-md1-cold-owner.dtso` / `-md1-boot-candidate.dtso` …
我们还没有这些 dtso）、`mt6797-md1-firmware-loader.c` 的取固件路径、以及
"LK 必须交接共享内存布局 + boot token 才能启用"的硬条件。

⇒ 想开蜂窝：先只把 config 打开编译一遍（不改功能，默认仍被模块参数挡住），看
`mt6797-md1-cold-owner` 能否在 stock LK 上拿到 LK 交接；再决定是否吃这 3.5k 行。
风险：MD1 与 CONSYS（WiFi/BT/GNSS/FM）共享射频，bring-up 失败可能影响现有功能，
必须在能冷启动的场合做。

---

## 2. 优先级 B —— 值得独立评估（成熟但工程量大 / 收益中等）

| 分支 | 内容 | 我们的情况 |
| --- | --- | --- |
| `codex/mt6797-media-hevc-rpl` + `mt6797-vcodec-mainline` | `vdec_hevc_req_mt6797.{c,h}` 完整 HEVC 头解析（+752 行）、zero-set RPS 修复、Main10 输出、scaling list | 我们的 VDEC 是**另一个驱动**（`mt6797-vdec`，H.264 已 442 MHz/77 fps 逐字节正确），树里没有 `vcodec/.../vdec_hevc_req_mt6797*`。要做 HEVC 等于把他们的 request-API 解码器搬过来 |
| `integration/mt6797-iommu-production` | 显示走 M4U、去掉"物理地址 bypass"、`mtk_iommu` 解析 SMI 时保活 larb、GPU 固定 OPP | 我们 `CONFIG_MTK_IOMMU` 是关的（fragment 0 命中），显示走物理连续 CMA。收益是 CMA 压力/大缓冲，风险中等 |
| `codex/mt6797-audio-mainline` | 声卡拓扑从 DT 解析、`mt6797-mt6351` YAML 化、probe 电源平衡、时钟错误传播 | 我们的音频已能用（遥控+FM 都通），这些是整理性改动 |
| `codex/mt6797-power-robustness` | `power: supply: mt6351: add opt-in battery presence` | 我们没有"电池在位"检测（换电芯时有用） |
| `codex/mt6797-gnss-production` | 内核 GNSS 走 full-STP 端点（`gnss/mediatek` 驱动）+ CONSYS 生命周期改成 lease | 我们是用户态 `gemini-gnssd` + 内核 `mtk-consys`；上游把 MNL 搬进内核，属重做解算链路，**不跟** |

## 3. 优先级 C —— 小修小补，顺手就能抄

| 分支 | 补丁 | 价值 |
| --- | --- | --- |
| `codex/da9214-regulator-mainline` | `regulator: da9211: support legacy DA9214 interface`（+199）、DTS 选 legacy 接口 | 我们 DTS 有 15 处 `da9214` 引用，但 i2c 上没有器件 → 4 个设备永久 `EPROBE_DEFER`（cci/a72-power/regulator-cpu-sram/i2c clk）。抄这个可能清掉这些 deferred probe；也不排除只是把"没器件"变成"注册失败" |
| `codex/mt6797-wifi-wpa3-production` | `wifi: mt6797: respect passive-only scan channels`（+38，含 KUnit） | 我们 `radio.c` 有 "passive channels are visited once without emitting probes" 注释，需比对是否已覆盖 `IEEE80211_CHAN_NO_IR` |
| `codex/w0-hif-node-fix` | WCIR 字段解码、HIF portal 描述、WMT lease 谓词 | 纯诊断/证据解码，对我们查 HIF fault 有帮助（我们有 `hif_fault` 但不会解码 WCIR） |
| `codex/gemini-sensors-mainline` | BMI120 IMU 识别、`Bluetooth: tolerate falsely advertised LE data length support`、`retry rejected LE event masks compatibly` | BLE 我们已结案（固件连 4.0 基础掩码都拒），但"rejected LE event mask 时降级重试"的**写法**值得看一眼；BMI120 我们已有 bmi160 驱动、传感器默认关 |
| `codex/mt6797-gemini-touchscreen-mainline` | `Input: novatek: harden legacy NT36772 support`、`pace controller recovery` | 我们的触摸正常，属健壮性 |
| `codex/mt6797-leds-haptics-mainline` | Gemini 振动马达（`regulator-haptic` on MT6351 VIBR LDO 2.8 V） | 我们没有马达驱动（ixoo 0585 也是这个），纯新功能 |

## 4. 明确不跟

- **SODI / cpuidle 深空闲**（`cpuidle: D5i…D5m`，19 个新提交）：他们的实验仍以
  watchdog 复位收尾（"latch reads non-zero after a hang"），与我们 §41.3 的结论一致。
- **GNSS 内核化**、**camera ISP 3A**（他们也没有真 ISP，只是把 SP5509 的寄存器用对）。
- **`usb-only-power-minimal`/`display-default-proven`** 这类集成分支：内容已被上面各项覆盖。

---

## 5. 建议动手顺序

1. **SP5509 摄像头系列**（1.1）——唯一能直接改善日常体验、且我们有真机可验的一项。
2. **蜂窝 config 试探**（1.2）——只改 Kconfig 编译一遍，看 cold-owner 能否拿到 LK 交接，
   不成就退回（不动别的）。
3. **DA9214 legacy 接口**（3）——可能清掉 4 个永久 deferred probe，改动小。
4. 其余按需要（HEVC / IOMMU）再评估。
