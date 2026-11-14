# 蓝牙语音（btcvsd）—— 2026-11-14 移植

## 是什么

Gemini 的蓝牙语音（SCO/HFP 通话音频）**不经过 HCI 的 SCO 包**：MT6797 把编好的
CVSD/mSBC 包放在 CONSYS 的 SRAM 里，由 `btcvsd` 硬件在 SRAM 和一条 PCM 之间搬运。
所以通话音频在 Linux 里表现为**一张独立的声卡**，而不是蓝牙设备自带的声音。

## 内核部分（补丁 0086）

| 组成 | 说明 |
| --- | --- |
| `sound/soc/mediatek/common/mtk-btcvsd.c` | 主驱动（mainline 已有），我们带上上游 0527/0531/0537/0538/0540 的修整 |
| `sound/soc/mediatek/mt6797/mt6797-btcvsd.c` | 新声卡（上游 0528）：一条 DUMMY↔DUMMY 的 DAI link，平台端指向 btcvsd |
| DT `bluetooth-voice@18000000` | `mediatek,mtk-btcvsd-snd`，reg 0x18000000（PKV，64 KiB）+ 0x18080000（SRAM bank2，32 KiB），中断 GIC_SPI 286 |
| DT `bluetooth-voice-sound` | `mediatek,mt6797-btcvsd-sound`，`mediatek,platform = <&btcvsd>` |

地址/中断/offset（`0xf00 0x800 0xfd0 0xfd4 0xfd8`）取自 gemian 的 3.18 dtsi
`btcvsd@10001000`：那里 reg 是 INFRA + PKV + SRAM 三块，mainline 驱动改成
INFRA 走 `mediatek,infracfg` syscon，只映射 PKV/SRAM 两块。

上游那几个补丁的实际内容（为什么值得带）：

- 0537 **先 ioremap 再 request_irq**：原来的顺序是申请中断在前，中断里就会碰到还没映射的
  SRAM；同时把 `iounmap` 换成 devm 动作，remove 顺序不再依赖手写。
- 0531 不再让核心在没流的时候往里塞静音（原来会往 SRAM 灌静音、把帧序号弄乱）。
- 0538 没有流时把 loopback 留在 idle（不再空转中断）。
- 0540 例行等待不再打 warning。
- 0527 关中断在 unmapped 之前（先关唤醒门再放内存）。

## 验证

```bash
# 模块与设备
lsmod | grep btcvsd                     # mtk_btcvsd / mt6797_btcvsd
ls /sys/bus/platform/devices/ | grep -E '18000000.bluetooth-voice|bluetooth-voice-sound'
dmesg | grep -i btcvsd
# 声卡出现（可以直接 aplay -D 它）
aplay -l | grep -i btcvsd
```

到"能听见声音"还需要**蓝牙耳机/车载**那头真的走 HFP：BlueZ 侧要协商 mSBC/CVSD，
并且把 SCO 交给声卡而不是走 HCI。这一层没有耳机没法自动验证，所以列为"驱动 + 声卡就绪"。

## 已知限制

- 没有蓝牙耳机时无法端到端验证（这一步需要真设备）。
- `mtk-btcvsd` 需要 CONSYS 那边的 BTIF/SRAM 时钟在位（蓝牙模块加载后才稳）。
