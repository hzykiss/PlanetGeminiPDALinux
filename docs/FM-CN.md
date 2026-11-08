# FM 收音机（MT6797 CONSYS → MT6631）

状态（2026-11-08）：**调谐、RSSI、RDS、AFE 的 hostless FM 音频通路全部在真机跑通**，
只剩"用耳机听声音"这一步没法在无人值守时验证（耳机线同时是天线的输入），
需要有人在家插上耳机才能确认听感。

## 它是什么

Gemini 的 FM 接收机不在 AP 侧：它挂在 CONSYS 的 MT6631 里，用 **WMT 功能 1** 打开、
在 **STP task 1** 上传数据，全部命令由 CONSYS 固件执行。AP 侧没有寄存器窗口、没有中断、
没有自己的电源轨（FM 专属的 VCN28 步骤只在 co-clock 模式下需要，本板 `WMT_SOC.cfg` 关着
co-clock，而公共上电已经带起 VCN28）。

内核侧三个补丁（都从 `ixoo/gemini-pda-mainline` 的 0581-0594 移植）：

| 补丁 | 内容 |
| --- | --- |
| `0055-soc-mediatek-mt6797-consys-let-the-FM-receiver-use-the-STP-link.patch` | `MTK_STP_FM = 1` 通道；session 增加 `bind_fm/unbind_fm` 与通道派发；consys 增加 `mt6797_consys_fm_acquire/transmit/release`（WMT 功能 1 开关 + lease）；新头文件 `mt6797-consys-fm.h` |
| `0056-media-radio-add-the-MT6797-CONSYS-FM-receiver.patch` | `drivers/media/radio/radio-mt6797.c`（V4L2 radio）+ Kconfig/Makefile |
| `0057-ASoC-mediatek-mt6797-add-the-CONSYS-I2S-input-and-FM-path.patch` | AFE 第二路 I2S 输入（`CONNSYS_I2S`，32 kHz/16 bit，带 ASRC）+ `Hostless FM` 前端 + `I2S0_CH1/CH2` 混音开关 + 卡上的 `Hostless_FM`/`CONNSYS_I2S` 两个 DAI link |

设备树：`consys` 节点下加了一个 `fm { compatible = "mediatek,mt6797-fm"; }` 子节点
（driver 只要一个 parent 来拿 CONSYS lease，不需要任何资源）。
`patches/config/gemini-arch-linux-gemini.fragment` 里打开
`CONFIG_MEDIA_RADIO_SUPPORT=y`、`CONFIG_RADIO_MT6797=m`。

## 固件（不进仓库）

厂商文件，linux-firmware 不带，仓库也不存（分发权不明）：

| 文件 | 大小 | sha256 |
| --- | --- | --- |
| `mt6631_fm_v1_patch.bin` | 1028 | `ba35c74d…ceb767e26` |
| `mt6631_fm_v1_coeff.bin` | 1092 | `d32f4a16…901fd8db` |

构建机放在 `~/gemini-fm/`，`scripts/rootfs/build.sh` 会按上面两个 sha256 校验后烤进镜像的
`/lib/firmware/mediatek/mt6797/`；没有这个目录时只告警，镜像照出（打开 `/dev/radio0` 会
`-ENOENT`）。手工补到设备上：

```bash
install -Dm644 mt6631_fm_v1_patch.bin mt6631_fm_v1_coeff.bin /tmp/x
cp -a /tmp/x/mediatek /lib/firmware/     # 或直接 cp 到 /lib/firmware/mediatek/mt6797/
```

## 怎么用

```bash
v4l2-ctl -d /dev/radio0 --info                    # radio-mt6797，87.5-108 MHz，RDS/hwseek
v4l2-ctl -d /dev/radio0 --set-freq=91.4           # 每次 open/close 都会上电-下电（~120 ms）
dmesg | grep mt6797-fm                            # on: identity 6631 / off: power-down 0
```

听声音要走 hostless 通路（`aplay` 不行：hostless 前端永远等不到 period）：

```bash
gemini-audio speaker                                  # 或者 headphone，先把 DAC 路由带上
amixer -c 0 cset name='ADDA_DL_CH1 I2S0_CH1' on
amixer -c 0 cset name='ADDA_DL_CH2 I2S0_CH2' on
fm-listen /dev/radio0 91400 8 60 /tmp/priv.txt        # 见下
```

`fm-listen` 是 ixoo 实验里的工具（`experiments/2026-11-05-gemini-fm-radio/fm-listen.c`，
195 行、只用 raw ALSA ioctl），主机交叉编译：

```bash
clang --target=aarch64-linux-gnu --sysroot=out-gemini/rootfs -fuse-ld=lld \
      -O2 -static -o fm-listen fm-listen.c
```

它打开 `/dev/radio0`、设音量、调谐，然后用 raw ioctl 同时启动 `Hostless_FM` 的
capture（CONNSYS I2S 输入）和 playback（ADDA 下行），set stop threshold 高于边界，
所以不需要喂数据；每 5 秒打印信号强度与立体声标志。

## 实测（2026-11-08，A 机，没插耳机）

```
radio volume 8: ok
tune: ok
Hostless_FM is card 0 device 9
capture (CONNSYS I2S) started
playback (downlink) started
t=5 signal=17476 stereo=0
t=20 signal=16383 stereo=0
playback stopped / capture stopped / radio closed   rc=0
dmesg: on: identity 6631: 0 … off: power-down 0, events=113 unexpected=0 junk=0
```

即：MT6631 认出了（`0x6631`）、DSP 补丁与系数下载成功、调谐成功、AFE 两路 stream 都起来了、
I2S0_CH1/CH2 路由与喇叭功放开关正常、退出干净。`unexpected=0 junk=0` 说明 STP 收包没有
错位（80~113 个事件里没有垃圾）。没有耳机时 signal 是小值、`stereo=0`，属正常。

## 待办 / 注意

- **听感未验证**：需要有人插上耳机（耳机线即天线），用上面的 `fm-listen` 跑一次。
  ixoo 在 -72 dBm 上是单声道（左右声道比特相同），我们大概率一样。
- 每次 open/close 都完整上电/下电（120 ms），`v4l2-ctl` 连续调用会看到一串 on/off，
  这是设计（不常驻耗电），不是故障。
- V4L2 的 hardware seek 是驱动里用 soft-mute tune（`0x17`）逐频点扫出来的，不是芯片命令
  （MT6631 的 seek 被裁掉了）。
- 立体声判断读 `RSSI_IND` D12；音量 `0x7d` 取 0-15；去加重 `V4L2_CID_TUNE_DEEMPHASIS`。
- 若以后改 CONSYS 的 session/通道代码，记得 FM 通道 1 也要在 `mt6797_consys_stp_channel_supported()`
  和派发里各出现一次，否则会出现"能调谐但收不到 RDS/事件"的静默失败。
