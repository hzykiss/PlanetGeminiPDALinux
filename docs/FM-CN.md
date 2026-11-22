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

## 固件（随仓库维护）

厂商文件，linux-firmware 不带。2026-11-23 起随仓库一起维护，放在
`vendor-blobs/fm/`，清单与 sha256 见 `vendor-blobs/README.md`：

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

## 怎么用（调台用现成的 fmtools，出声靠 gemini-fm-audio）

镜像里带三样东西，`/usr/local/bin/` 下：

| 程序 | 来源 | 作用 |
| --- | --- | --- |
| `fm` | 上游 **fmtools 2.0.8**（GPL-2+，源码在 `tools/fm/fmtools/`） | 调台、音量、静音：`fm 91.4 70`、`fm on/off`、`fm +/-` |
| `fmscan` | 同上 | 扫频列表 |
| `gemini-fm-audio` | 本仓库 `tools/fm/gemini-fm-audio.c` | 音频桥：起 hostless 流（只为顶 I2S 时钟）+ `arecord hw:0,4 \| ffmpeg → PipeWire` 软件回环，并一直占着 `/dev/radio0` |

为什么还要那个桥：**通用收音机程序都没有"从 CONSYS I2S 取音频"这条路**——tuner 的
声音出 CONSYS 内部 I2S 进 AFE 第二路输入。桥负责把这条流接出来（2026-11-09 起走
软件回环，见下一节），并保持 tuner 上电（驱动的上/下电是按"最后一个打开者"算的），
之后 `fm` 这类一次性调台程序退出也不会让 tuner 断电。

```bash
gemini-fm-audio on 91.4      # 起桥（默认 91.4 MHz），后台驻留
gemini-fm-audio status       # 桥是否在跑 / 当前频率 / 信号 / 单双声道
fm 101.7 75                  # 用现成工具换台 + 音量 75%
fm +                         # 音量加（fm - 减，fm off 静音，fm on 恢复）
gemini-fm-audio off          # 停桥，混音交还 DL1（扬声器恢复正常通路）
```

耳机线同时是天线，**不插耳机基本收不到台**（有信号也会是噪声）。

### 声音怎么出来的：软件回环（2026-11-09 改，终于能管住音量）

老做法走的是"厂家硬件直通"：`ADDA_DL_CH1/CH2 ← I2S0_CH1/CH2`，FM 直接灌进 DAC。
它有两个致命毛病（用户 2026-11-09 报的正是这两条）：

1. **系统音量/静音完全无效**——这条路不经过 PipeWire，音量控制根本没参与；
2. **音量调到最低仍然有声**——因为唯一的"音量"是调谐器内部的数字增益。

现在改成**软件回环**，音频真正经过 PipeWire：

```
MT6631 → CONSYS I2S → AFE(I2S0_CH1/2)
                          ├─ UL2 内存接口 → arecord hw:0,4 → ffmpeg(async) → PipeWire → 耳机/外放
                          └─ hostless 流（不发声音，只负责顶起 "Connsys I2S" 的时钟）
```

于是系统静音、音量、每应用音量**全部自然生效**（FM 只是 PipeWire 里的一个流，
节点名 `Lavf…`，`wpctl status` 里能看到它连到 `Headphones:playback_FL/FR [active]`）。

搭这条路的四个坑（都踩过，别再踩）：

| 现象 | 原因 | 处理 |
| --- | --- | --- |
| `开 Hostless_FM 失败：Invalid argument` | DPCM：hostless 播放端点必须已有 DAPM 通路（`be_clients` 非空）才能 open | 先 `ADDA_DL_CHx = I2S0_CHx` 打开直通 → 再 open → 再关掉直通 |
| `arecord hw:0,4` 打开就 `EINVAL` | 同理：UL2 采集也要有后端，`UL2_CHx = I2S0_CHx` 必须为 on | 桥启动时置 on，停桥时置 off |
| 采集出来 186000 帧**全是 0** | `Connsys I2S` 的 DAPM supply 没上电（`I2S_IN_CLK: Off`），I2S 没时钟 | 必须有 hostless 流开着；关掉直通不影响它（实测关掉后时钟仍 On） |
| 声音"一阵一阵停顿" | 直接用 `pw-cat` 吃管道会周期性欠载 | `ffmpeg -af aresample=osr=48000:async=1` 平滑补偿 |

关于采集时钟：用"4 秒/8 秒两次测量做差"消掉 arecord 约 150 ms 的启动开销后，
真实速率是 **48012 Hz**（也就是精确的 48 kHz）。所以桥里**固定按 48000** 送给 ffmpeg
（单次测量会被启动开销带偏 3-5%，实测被算成 46048 / 49850，反而让音调偏），残余偏差
交给 `async=1`。

成本：`arecord` ≈ 0%，`ffmpeg` ≈ 8% 单核（在 10 核机上可以忽略）。

### 输出端：耳机线当天线、声音走外放（2026-11-08 实测结论）

FM 的耳机线就是天线，所以"插着插头但要外放出声"是常见需求。这块板子上这件事
只能用 **Speaker Override** 做到，而且有物理限制：

| 实测组合（耳机插着、`HPL/HPR Mux` 见左列） | 结果 |
| --- | --- |
| `Open(0)` | 全静音（耳机和外放都没声） |
| `LoudSPK Playback(1)` | 耳机 + 外放**同时**响 |
| `Audio Playback(2)` | 耳机 + 外放**同时**响 |
| `Audio Playback` + `Headphone Volume=0,0` | 仍然两个都响（该控件 0 档是 -10 dB，不是静音） |

结论：**外放功放的输入与耳机插孔取自同一路模拟输出**（MT6351 的 HPL/HPR），
寄存器层面没有任何"只喂外放"的开关。所以：

- 插**真耳机**时，外放能力和耳机必然一起出声 —— 想让耳机不响只能拔掉插头；
- 想要"天线在外放出声"，就插一根**没有耳机单元的 3.5mm 线**（纯对录线、坏耳机线都行），
  插头在、耳机单元不在，外放就是唯一声源。

驱动侧：
- `Speaker Switch`（机器驱动的 `SOC_DAPM_PIN_SWITCH("Speaker")`）是 DAC→输出这段的
  DAPM 总开关，**关掉连耳机都没声**，必须常开；
- 真正门控外放功放的是 `gemini_speaker_power()` 的 GPIO243/244，
  原先条件是 `speaker_requested && !jack_present`；
- 内核补丁 `0061` 加了 `Speaker Override` 混音控件，打开时条件变成
  `speaker_requested && (!jack_present || override)`，于是插着插头也能开功放；
- 用户态 `gemini-audio speaker` 会把它置 1（`headphone`/`auto` 置 0），并受
  `gemini-config` 的 **插耳机也能外放（`spk`，默认开）** 开关控制，
  关掉后 `/etc/gemini/spk-override=0`，`gemini-audio speaker` 不再强制开功放（回到原厂行为）。

验证（耳机插着，440 Hz 应当只从耳机出、880 Hz 从外放出）：

```bash
gemini-audio auto     # SS=on OVR=off，只有耳机
gemini-audio speaker  # SS=on OVR=on，耳机 + 外放
```

### 自动化验收（2026-11-09，人不在家也能验）

听感只能人来判，但下面这些是客观的：

| 要验的 | 判据 |
| --- | --- |
| 音频真的经过 PipeWire | `wpctl status` 的 Streams 里出现 `Lavf…`（ffmpeg）节点，且 `output_FL/FR > Headphones:playback_FL/FR [active]` |
| 系统音量/静音能管住 | `wpctl get-volume @DEFAULT_AUDIO_SINK@` 设置后为 `Volume: 0.15 [MUTED]`；因为 FM 就是这条 sink 上的一个流，PipeWire 在混音时乘音量 |
| 硬件直通已关闭（不会绕过音量） | `amixer -c 0 cget name='ADDA_DL_CH1 I2S0_CH1'` = `values=off` |
| 采集链路在跑 | `gemini-fm-audio status` → `回环进程：arecord 在 / ffmpeg 在` |
| 不卡顿 | 45 秒抽样：`arecord` 侧 0 个 ≥1 ms 零段、0 个相邻 10 ms 完全相同的块 |
| 停桥干净 | 停桥后 `ADDA_DL_CHx/UL2_CHx` 的 I2S0 混音全 off、`I2S_IN_CLK: Off`、`pgrep arecord/ffmpeg` = 0 |
| 界面音量接口 | headless 调 `App().set_volume(37)` 后 `wpctl` 读数同步为 37 |

⚠️ **不要用 `pw-record --target <sink>` 去"监听"播放**：这台机器上它录到的是**麦克风**
（放 440 Hz 时 440 Hz 幅值只有 2.3），sink 没有可用的 monitor source，拿它当"有没有声音"
的判据会得到随机噪声。

## 图形界面：gemini-radio

`gemini-radio`（应用菜单里叫 **FM 收音机**，`tools/fm/gemini-radio.py`，python3 + GTK3）：
大号频率、◀▶ 步进 0.1 MHz、信号条、立体声指示、RDS 的 PS/PTY/PI 与电台文本、
音量滑条、12 个预置台（存 `~/.config/gemini-radio/presets.json`）、一键扫描
（把扫到的台并进预置，自动跳过下面那九个被拒的频点）。

- 启动时自己拉起 `gemini-fm-audio`（所以一开就有声），关窗时把它停掉、混音交还 DL1。
- **输出端可选**：标题栏的下拉框 `自动 / 耳机 / 外放`，选择会记进
  `presets.json` 的 `output`，运行中切换立刻生效（走 `gemini-fm-audio route`）。
- 参数：`gemini-radio [--freq 91.4] [--no-audio]`（`--no-audio` 只调台不出声，调试用）。
- 它自己持有 `/dev/radio0` 做 ioctl 和读 RDS；音量是 write-only（V4L2 control
  框架没实现 g_ctrl，读会 EINVAL），所以界面自己记住数值。

**输出端（耳机 / 外放）到底差在哪**：MT6351 这边 `HPL/HPR Mux = Audio Playback`
两条路都通，区别只有两点——

1. `Speaker Switch`（外置功放 GPIO）开/关；
2. **`Headphone Volume`，范围 0–18，出厂是 `0,0` 也就是耳机口静音**。
   以前只听不到声音就是因为它；现在 `gemini-audio headphone` / `auto` 会设成 `18,18`。

对应命令：

```sh
gemini-audio auto                      # 插了耳机走耳机，否则外放（桥默认走这个）
gemini-audio speaker | headphone       # 强制某一路
gemini-fm-audio route speaker          # 桥在跑时立刻换输出端（GUI 下拉框就是用这个）
gemini-fm-audio on 100.8 --headphone   # 起桥时指定输出端
```

插上耳机后信号会明显变好（耳机线就是天线）：实测同一个 91.4 MHz 从 17476 涨到 22937，
100.8 MHz 直接上到 57889 并且报**立体声**。

## FM 出声了（2026-11-08 深夜）——以及它到底卡在哪

**现状：耳机里能听到电台**（用户实测确认）。整条路径
`MT6631 → CONSYS 内部 I2S → AFE 第二路 I2S 输入（ASRC）→ ADDA → 耳机`
是通的，之前"有声卡没声音"是三个独立的 bug 叠在一起：

1. **`gemini-fm-audio` 永远拒绝启动**：`read_pid()` 在 pid 文件缺失时用
   `pgrep -f '^<self> on'` 找守护进程，而正在执行的 `on` 自己就匹配这条模式，
   于是每次都打印"桥已经在跑"直接返回 —— 链路根本没建（DAPM 全 Off、PCM `closed`）。
   已改成读 pgrep 的全部结果并剔掉自身 pid。
2. **耳机模拟通路被断电**：`Speaker` 是 codec `Headphone L/R` 的唯一 DAPM sink，
   而机器驱动默认关它，WirePlumber 插耳机时又会把它关掉 → `Headphone L/R` 失去
   sink → `HPL/HPR Power`、`DACL/DACR` 全断电 → 整机静音。修复见内核补丁 **0066**
   （新增独立 sink `Headphone Out`，`Speaker` 不再默认关闭）。
3. **V4L2 控制 ID 写错**：`V4L2_CID_AUDIO_VOLUME` 是 `0x00980905`、`AUDIO_MUTE` 是
   `0x00980909`，界面里原来写的 `...27/...00` 在设备上不存在，ioctl 一直 `EINVAL`
   （所以老界面的音量滑块从未生效）。

## 图形界面（2026-11-08 深夜重做）

外观参照用户给的军规手持机照片：左边一块大显示屏（频率），右边指针式信号表 +
调谐旋钮 + 键盘，底部是音频频谱。**界面本身只有黑白两套**（普通=白底黑字 /
深色=黑底白字，在「设置」里切换），**只有两块屏的底色可以自定义**（调色板 +
自定义取色，预设军绿/琥珀/冰蓝/纸白/夜间），屏里的文字按底色自动取深/浅色。

- **搜台（扫描存台）**：全段 100 kHz 步进扫一遍，判据是
  ①高于"底噪 + 12% 动态范围"；②±100 kHz 内的局部最大；③比 ±300 kHz 高
  `max(1200, 6% 动态范围)`；④相邻 200 kHz 只留最强。这样能把信号极差、
  只是肩部副瓣的频点全滤掉（实测本地 26 → 12 个可用台，底噪 24029、最强 56797）。
- **上下台**：只会在"可用频道"之间跳（首尾循环），按 1–9/0 直接跳第 N 台。
- **微调**：10 kHz 一格（= 0.01 MHz），自动跳过驱动不支持的九个频点；
  也可以点大旋钮的左/右半边、滚轮，或直接输入 MHz。
- **暂停**：断开 FM 声音（V4L2 静音位优先，写不进去就停桥），调谐器不停。
- **横向频谱坐标轴**：显示每个频点的信号强度（柱状 + 包络线），点一下就跳到
  该频率，左右拖动可平移，滚轮/底部滑条/±按钮缩放，"全段"复位。
- **底部音频频谱（动态）**：彩色柱状 / 波纹 / 静态三种样式（在「设置」里选）。
  数据是真的音频：内核补丁 **0067** 把 CONSYS 第二路 I2S 也接进 UL2，于是
  `hw:0,4`（Capture_2）能录到 FM 声音；界面用 `arecord` 读原始 PCM、自己做
  1024 点 FFT（设备上没有 numpy），48 个对数频段 60 Hz–5.2 kHz，按 dB 归一化，
  上升快、回落慢。静态样式画的是扫描得到的射频频谱。

界面上的 **「设置」** 按钮（原来叫「显示颜色」，容易找不到）里放着全部可调项：
界面主题（普通/深色）、两块屏的底色（调色盘 + 自定义取色）、频谱样式
（柱状/波纹/静态）、预设配色和「恢复默认」。

### 频道列表、门限/增益、频谱样式（2026-11-09，参考 SDR++）

右侧原来的数字键盘换成了**可用频道列表**：每行显示频率 + 别名 + 信号百分比，
点一行就调台；「改别名」或双击某行可以给它起名字（比如"交通台"），别名存在
`~/.config/gemini-radio/stations.json` 的 `name` 字段里，重启/重扫都不会丢
（重扫只更新 `signal`/`ps`，按 40 kHz 内合并）。

频谱右侧新增**门限 / 增益**控制框（照 SDR++ 的 squelch + 显示范围）：

- **门限 dBm**：低于它的频点在频谱上几乎隐去、`扫描存台` 时直接不算台、
  「按门限重筛」还能把已存的列表按当前门限再过滤一遍——正好用来剔掉干扰/弱台。
- **增益 dB**：控制显示下限（`floor = -111 + (36 - gain)`，0…36）。调大看得到更弱的
  信号，调小只留强台。

频谱本身现在按真实 dB 画（驱动 `g_tuner` 是线性的
`signal = clamp(dbm+111,0,60)*65535/60`，所以 `dbm = signal/65535*60-111`）：
左侧刻度标 -51（顶）和显示下限，门限画一条黄色虚线。

**频谱样式**在「设置」里可选：**曲线**（默认，SDR++ 那种平滑趋势线 + 底部填充 +
虚线峰值保持）和**柱状**（频谱仪）。峰值保持上升立即、下降按 0.985/拍 衰减，
门限以上的线段/柱子是亮的，以下是淡的。

### 频谱缩放/平移按 SDR++ 的手感（2026-11-09）

- **滚轮**：围绕光标缩放（1.15×/格，向下=放大窗口更窄），和 SDR++ 一致。
- **左键拖动**：平移窗口（>6 px 才算拖动，否则按点击频率调台）。
- **双击**：回到全段 87.5–108.0 MHz（SDR++ 的"复位视图"）。
- **键盘**：← / → 平移 25% 窗口，+ / − 缩放，0 复位（输入框有焦点时不抢键）。
- 频谱右上角显示当前**窗口宽度**（kHz）和操作提示；下面仍是缩放滑条 +「−/+ /全段」按钮。
- 微调按钮现在**先向驱动读回真实频率**再 ±10 kHz，并在 LCD 上回显
  「微调 100.81 MHz」；调台失败会直接显示「调台失败：…」，不再"按了没反应"。
- 底部音频频谱若显示「没有音频数据」，会直接说明原因（音频桥没跑 / arecord 打不开
  hw:0,4 / 正在采集）；音频桥掉线后程序每 10 秒自动重拉一次，不用重启界面。

### 2026-11-09 第二轮：按 SDR++ 的思路换掉不实用的东西

- **删掉底部的音频频谱面板**（连同「设置 → 频谱显示」的柱状/波纹/静态）。
  它是为了"看声音"才做的，实际用处不大，还把界面挤得很高；这块空间给了射频频谱。
- **大旋钮从"微调"改成"独立音量"**：点左/右半边 ∓5%，滚轮 ±2%，显示 0-100%；
  走系统混音器（`wpctl set-volume @DEFAULT_AUDIO_SINK@`），和调谐器音量互不影响，
  程序每 5 秒会跟一次系统音量，用别的程序改音量这里也会同步。
- **瀑布图（Waterfall）**：SDR++ 最标志性的功能。每扫完一遍频谱就压一行进去（90 行历史），
  颜色是黑→蓝→青→绿→黄→红的 dB 映射，门限以下压成黑。
  功能行新增 **「实时瀑布」**：用调谐器连续扫当前窗口（默认 2 MHz 内很快），
  扫描期间自动静音，关掉后回到原频率。注意我们是单点调谐器，全段 20 MHz 扫一遍
  要十几秒，所以瀑布在窄窗口下最好用。
- **录音**：功能行「录音」把 FM 声音录成 WAV（`~/音乐/收音机-日期-频率.wav`），
  数据取自 UL2（`hw:0,4`），和界面上的频谱采集同源，不影响收听。
- **可用频道列表加了「别名」列**：直接在列表里点那一格就能输入，回车或点别处自动保存，
  默认空白（空则显示电台 PS 或频率）。

### 2026-11-09 第三轮：赛博朋克界面、去掉瀑布与旋钮、结果持久化

- **界面改成赛博朋克风**：近黑底 + 霓虹青（主）+ 品红（强调）。按钮是细霓虹边框，
  频谱轨迹/当前频率指针/门限线都有辉光（同一路径描 3 次不同宽度/透明度），
  面板四角有 HUD 括号，LCD 默认"暗屏 + 霓虹字"（`theme.json` 的 `lcd` + `lcd_ink`，
  颜色对比不够时会自动换成深/浅墨色，不会出现"字看不见"）。日间版仍是冷白霓虹。
- **瀑布图去掉**（单点调谐器扫一遍太慢，实际用处不大）。原来的位置给了频谱：
  频谱高度增到 300 px。功能行那个「实时瀑布」改成 **「扫窗口」**：把当前显示的一段
  频率扫一遍并**保存**，不改动电台列表。
- **旋钮去掉**，改成右侧的 **喇叭图标 + 百分比**：点一下弹出滑条调音量（含「静音/恢复」），
  仍然是系统混音器（`wpctl`）的独立音量，和调谐器音量无关。
- **扫描结果持久化**：`stations.json` + `spectrum.json` 一直保存，**只有重新扫描才覆盖**；
  重开程序会读回上次的结果（实测 9 台 / 269 个频谱点）。当前正在收听的台，信号百分比
  会实时更新。
- **底部 HUD 信息条**：PS / PTY / PI / 噪声底与当前 dBm / RDS 动态文本 / 录音状态。

### 2026-11-09 第四轮：动画与配色打磨（赛博朋克 / 紫青），以及省 CPU

- **三套霓虹配色**（设置 → 界面主题）：`日间（冷白）` / `赛博（青+品红）` / `紫青（合成波）`，
  底色仍只由面板自己配色，界面其它部分跟着主题走。
- **LCD 动效**：CRT 扫描线缓慢下移、一条亮带自上而下扫过、HUD 四角角标、分段式 SIG 条；
  调台瞬间频率数字**从右侧滑入 + 品红残影 + 短暂高亮**（220 ms）。
  动画只在**刚调台/刚出提示的 1 秒内**跑，静止时完全不画，避免待机烧 CPU。
- **S 表**：加了品红**峰值保持**刻针（快升慢降）。
- **频谱**：曲线填充改成自上而下的渐变（强台更亮），当前频率处加一条青色**光柱**。
- **喇叭图标**：自绘，声波随放音轻微脉动；点开还是音量弹窗（滑条 + 静音/恢复）。
- **按钮**：CSS 过渡（110 ms）+ hover 时霓虹描边发光。
- **省 CPU（实测）**：所有重绘都改成"数据变了才画"——
  LCD 只在频率/文字/状态变化时画，S 表按 5% 信号量化刷新（700 ms 一拍），
  频谱只在指针/窗口/门限/数据显示变化时画，喇叭动画只在音频桥活着时跑。
  空载 CPU 从 **39% 单核降到约 17-19%**（1662×831 全窗口 cairo 重绘的代价，
  再往下就得把面板改成离屏缓存，收益不大）。

### 界面显示与功能分离：皮肤系统（2026-11-09）

界面外观全部搬到了 `tools/fm/gemini-radio-skins.py`（装到 `/usr/local/bin/gemini-radio-skins.py`），
它只描述长什么样，逻辑仍然只在 `gemini-radio.py` 里——**换皮肤不动任何功能代码**。

每个皮肤提供的字段：

| 字段 | 作用 |
| --- | --- |
| `layout` | 排版引擎：`classic`（左频谱右列表）/ `tiles`（磁贴卡片）/ `paper`（大字排版）/ `console`（终端单列） |
| `bg` | 背景画法：`space`（星空/星云）/ `grid` / `synth`（合成波落日）/ `blobs`（玻璃光斑）/ `paper` / `terminal` / `steel`（金属拉丝） |
| `panel_style` | `fill`（实心卡片）或 `outline`（**荧光线框**，内部半透明） |
| `freq` | 大号频率画法：`solid` / `outline`（空心霓虹）/ `mono`（终端） |
| `gauge` / `spec` / `mono` / `scan` / `radius` / `pal` | S 表样式、频谱样式、等宽字体、扫描线、圆角、调色板 |

现有 11 套皮肤：军规 HUD、合成波、绿色荧光终端、极简白纸、玻璃拟态、霓虹线框、
磁贴仪表盘、复古掌机 LCD、杂志排版、SDR 工作台、**荧光线框（星空）**。
设置对话框第一栏就是皮肤九宫格，点一下就换（会写进 `theme.json` 的 `skin`）。

**分区颜色与透明度**（对应"各个功能区可以设置透明度和颜色"）：
`theme.json` 的 `areas` 支持 8 个分区各自配 `color` + `alpha`（0-100）：

```
"areas": {
  "lcd":   {"color": "#22e6ff", "alpha": 100},   # 主显示屏底盘
  "freq":  {"color": "#22e6ff", "alpha": 100},   # 频率数字
  "spec":  {"color": "#a78bfa", "alpha": 100},   # 频谱轨迹
  "gauge": {"color": "#c4a7ff", "alpha": 100},   # 信号表盘
  "panel": {"color": "#22e6ff", "alpha": 100},   # 面板边框
  "button":{"color": "#22e6ff", "alpha": 100},   # 按钮
  "list":  {"color": "#22e6ff", "alpha": 100},   # 频道列表
  "info":  {"color": "#22e6ff", "alpha": 100}    # 信息条
}
```

在荧光线框皮肤下，`alpha` 直接决定面板内部的透明程度，`color` 决定线条/文字颜色。

**背景可自定义**：`theme.json` 的 `bgconf`

```
"bgconf": {"mode": "space",        # space 星空 / color 纯色 / gradient 渐变 / image 图片
           "color": "#0a0b1e", "color2": "#2a0a44",
           "image": "/home/gemini/图片/bg.png", "dim": 45}
```

设置里能选背景样式、两个颜色、挑一张 PNG/JPEG 当背景、以及"背景压暗"滑条
（图片模式下 `dim` 就是压暗百分比）。

实测：11 套皮肤逐一切换都能正常渲染（`/tmp/allskins.sh` 循环跑，11 张截图 0 报错），
截图见 `~/Pictures/FM-皮肤/`。

#### 2026-11-09 三项视觉升级

1. **星空缓慢漂移（省 CPU 版）**：星点的位置由时间偏移算出（`(ux*W + t*5*sp) % W`），
   每颗星用 `sin(t*0.7+phase)` 做闪烁，星云整层**缓存成 ImageSurface**（`_nebula_cache`，
   只在窗口尺寸/配色变化时重建），每帧只是 blit 一次再做 ±14px 的平移，就是"星云缓慢漂移"。
   动画 700 ms 一拍（约 1.4 fps），窗口不可见（`get_mapped()` 为假）就直接跳过。
   实测空载 CPU 仍是 **19% 单核**（未加动画时 17-19%，都不用缓存直接每帧重画星云时是 38%）。
2. **频道列表三列网格**：表头 `频率 | 别名 | 信号`，每行是 `Gtk.Grid`（列宽 96 / 弹性 / 56），
   别名列仍是可直接编辑的 Entry（回车或点别处保存），当前台整行高亮。
3. **双线转角边框**：新增 `frame_panel(cr, w, h, r, col, aa, gap, wide)`——外线（带辉光）
   + 内线（细）+ 四角加粗转角，LCD / 频谱 / 信号表 / 信息条统一用它，
   颜色取各分区的 `areas` 配置，透明度取 `alpha`。

### 复用与坑

- 采集能和音频桥**同时**存在（桥只占 hostless 的 pcm9p/9c），所以频谱不需要动 C。
- **绝对不要 SIGKILL/SIGTERM 掉持有 `/dev/radio0` 的进程**（那是 STP 会话）：会把
  CONSYS 的 FM 租约留在半开状态，之后 `open("/dev/radio0")` 一直 `ENOTCONN`，
  只能重启；界面现在装了 SIGTERM/SIGINT 处理器做优雅关闭。
- `python-cairo` 必须装（自定义绘图要用 pycairo 的 struct converter），已加进
  `scripts/rootfs/build.sh` 的基础包。
- 画表盘要注意 cairo 的 y 轴向下：向上开口的半圆要用**负角**（-0.82π → -0.18π），
  角度反了会把整圈画到控件外面（看起来"没有刻度"）。

### 判断"数据到底有没有到 AFE"的判据（ixoo 提供，已实测）

- `Connsys I2S`、`I2S_IN_CLK` 两个 DAPM 部件必须是 `On`
  （`/sys/kernel/debug/asoc/mt6797-mt6351/11220000.audio-controller/dapm/`）。
- **ASRC 校准器结果非零** = I2S 时钟真的到达 AFE：读
  `/sys/kernel/debug/regmap/11220000.audio-controller/registers` 的
  `0x564`（周期）与 `0x568`（频率）。出声时实测 `0x564=00032c7e`、`0x568=00140020`。
- 下行通路：`AFE_CONN3(0x2c)`、`AFE_CONN4(0x30)` 非零 + mixer
  `ADDA_DL_CH1 I2S0_CH1` / `ADDA_DL_CH2 I2S0_CH2` 为 on。
- 注意 **`arecord -D hw:0,9` 报 `EIO` 不能当作"没有数据"**：这条 hostless 前端
  是无 DMA 的，桥运行期间还会 `EBUSY`；听觉 + ASRC 校准器读数才是可靠判据。

### 踩过的坑（别再重复）

- **`0x90` 不是 I2S 配置寄存器**：厂商头文件里 `#define FM_I2S_CON0 0x90` 与
  `FM_DSP_PATCH_CTRL = 0x90` 是同一个地址的旧定义冲突，写 `0x90` 会打到 DSP patch
  控制上，把整颗芯片搞到 `0x9b=0000`（要重新上电）。
- `0x61` 的 **D7 是 `ANALOG_I2S`（0=lineout / 1=I2S）**，但本机不需要动它：默认
  D7=0 时 I2S 照样出数据（出声时实测 `0x61=1002`、`0x9b=f9ab`）。
- 用 `fm_set_bits(0x61, BIT(7), BIT(7))` 这种「bits=mask」的写法会把 D1（ASIP 复位释放）
  一起清掉，芯片立刻失联；要改就必须保持其它位（`0x1002 → 0x1082`）。
- 新增调试探头 `/sys/kernel/debug/mt6797-fm`（`radio-mt6797` 驱动里）：
  读 = 一段关键 FM 寄存器 + 三个 FM 音频 host 寄存器；写 = `reg <addr> <val>` /
  `host <addr> <val>`。只在 tuner 上电时有效。

### 为什么现在听不到声音（2026-11-08 排查记录）

调谐/立体声/RDS/输出端都正常，**音频通路是断的**。查到的硬证据：

| 检查 | 结果 | 含义 |
| --- | --- | --- |
| `AFE_I2S_CON`(0x11220000+0x18) | `0x000d`（EN/SLAVE/I2S 格式全置） | AFE 这侧配置没漏 |
| `AFE_ASRC_CON0`(0x500) | `0x80080001`，**BUSY 位 D5:4 恒为 0** | ASRC 没在处理任何采样 |
| `arecord -D hw:0,9`（Hostless_FM 采集） | 第一次 read 就 `EIO`（xrun） | **AFE 的 I2S 输入没有数据/时钟** |
| MT6631 `0x9b` | `0xf9ab` 写入并读回一致 | I2S 发送模式已设 |
| MT6631 `0x61`(MAIN_CG2_CTRL) | `0x0002`，文档称作 I2S 时钟门的 **D7 从未置位** | 怀疑 I2S 输出时钟没开 |

手工把 `0x61` 的 D7 置位后，MT6631 随后对后续命令失去响应（`/dev/radio0` 打开变成
`ETIMEDOUT`，重启才恢复），说明这不是“补一位就行”的事——厂商的 FM I2S 使能是一整套
时序/配套寄存器（含 CONSYS 侧的主机寄存器），我们目前只有 `0x81024064/58/54` 这三条。

结论：**缺的是厂商私有的 CONSYS/MT6631 I2S 使能序列**，不是 AFE 或 ALSA 的 bug。
参考实现 ixoo/gemini-pda-mainline 也只是把这条 hostless 路径搭起来，它自己的实验记录
同样是静音、`stereo=0`，从未证明能出声。

要继续推进的方向（按性价比排序）：
1. 反汇编 `libmnl.so` / `mnld` 里 FM 上电后与 I2S 相关的 `0x8102xxxx` 主机寄存器写序列，
   对照我们的驱动补全；
2. 在 CONSYS 侧确认 FM 的 I2S 是要“内部转发到 AFE”还是要“输出到 SoC I2S 焊盘”——
   AFE 的 `AFE_I2S_CON` D28 是 pad select（0 = CONSYS），若实为焊盘则还要给
   GPIO69/70/72 配 `I2S0_LRCK/BCK/DI` 的 function 4（厂商 DTS 里有这组 `aud_pins_*`，
   但全被注释掉了）；
3. 找到 I2S 数据后，再核对 AFE ASRC 的 26 MHz/时钟树（`AFE_ASRC_CON0` 的 BUSY 位应开始翻转）。

### 已知限制

- ~~有九个频点被拒绝~~ **2026-11-18 已修**：90.9 / 91.0 / 91.1 / 91.2 / 103.8 /
  103.9 / 104.0 / 104.1 / 104.2 MHz 需要把公共 SPI 时钟切到 64 MHz，现在内核里
  实现了（`radio-mt6797.c` 的 `mt6797_fm_spi_hop()`，寄存器顺序照抄 MT6631 库的
  `mt6631_Tune()`：TOP2/64M 不睡 → 锁 64M PLL → 轮询 `0x8002110C` D27 → `0x81026004`
  D0=1；每次调台开头的 `ramp_down()` 会切回 26 MHz，所以不会漏到下一个频点）。
  实测九个频点全部调通、信号 10922–22937（与普通频点同量级）。
- 从 root（ssh / systemd）起桥时，`XDG_RUNTIME_DIR`/`DBUS_SESSION_BUS_ADDRESS`
  必须取**会话用户**的 uid：老代码用 `getuid()`，于是 root 起的桥把 `/run/user/0`
  传给 `runuser` 后的 gemini 进程，PipeWire 拒绝（`not owned by us (uid 1001)`），
  ffmpeg 立刻退出 → `gemini-fm-audio status` 显示"运行中"但其实只有 arecord。
  2026-11-18 改成 `getpwnam(会话用户)` 的 uid，实测 `Lavf63.1.102` 流正常挂到 sink。
- 立体声在这台机器上一直是单声道（ixoo 自己的记录也是 `stereo=0`），
  信号强度读数正常（约 -75 dBm 级）。
- 音量是 tuner 侧的 V4L2 音量（0-15 档，`fm` 的百分比会换算），再叠系统音量。

## 抓帧/调试用的原始工具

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

## 托盘图标 / 快捷启动（2026-11-09）

用户要求：FM 要有"固定到状态栏右下角的快捷启动菜单"，做法参照 GPS 的托盘图标。

### 是什么

`/usr/local/bin/gemini-fm-tray`（python3 + Gio，和 `gemini-gnss-tray` 同一套
StatusNotifierItem + `com.canonical.dbusmenu` 实现，不需要 Plasma 插件）：

- **左键单击**：打开 `gemini-radio` 界面；没在跑就按"上次频率"启动。
  已经在跑就不开第二个实例（两个实例抢 `/dev/radio0` 会互相干扰）。
- **右键菜单**：
  - 打开 FM 界面
  - 开始播放 / 停止播放（调 `gemini-fm-audio on|off`）
  - 静音 / 取消静音（`wpctl set-mute @DEFAULT_AUDIO_SINK@ toggle`，因为 FM 现在走软件回环，系统音量是真的生效的）
  - 状态：`播放中 · 100.80 MHz · 立体声 · -54 dBm`（未播放时显示"上次 xxx MHz"）
  - 频道列表（读 `~/.config/gemini-radio/stations.json`，最多 8 个，点一下直接换台）
  - 退出托盘图标

状态行里的频率/信号是**真的从调谐器读的**（V4L2 `VIDIOC_G_FREQUENCY` /
`G_TUNER`），但**只在音频桥运行时才打开 `/dev/radio0`** —— 桥不在时打开设备会给
调谐器上电、关掉又断电，等于平白开关一次电台。

自启：`desktop-configs/kde/autostart/gemini-fm-tray.desktop`（装进
`~/.config/autostart/`）。想临时关掉就删这个文件或加 `Hidden=true`。

### 图标为什么是文字 "FM"

`gemini-gnss-tray` 用的是自绘 SVG 再按面板前景色重绘成 pixmap。实测 Plasma 6.8
**会忽略 SNI 的 `IconPixmap`、改用 `IconName` 指定的主题图标**，于是 pixmap 那套
在这台机器上用不上，`IconName` 指向的 SVG 就按文件里的颜色原样渲染：

- 白色 SVG 贴在浅色面板上 = 白字白底，几乎看不清（第一版就是这个问题，截图里只剩
  一个淡淡的 FM）；
- 所以准备了**两套主题图标**并按面板明暗选：`gemini-fm-dark`（浅色面板，`#232629`）/
  `gemini-fm-light`（深色面板，`#eff0f1`），关闭态用灰色 `gemini-fm-off`。
  明暗判断沿用 `kreadconfig6 kdeglobals Colors:Window` 的前景/背景色（和 GPS 托盘一致）。
- 另一个坑：`gdk-pixbuf` 读 SVG 时，**带中文注释的 SVG 会加载失败**
  （`Couldn't recognize the image file format`），同样的路径形状/文字元素没注释就没问题。
  所以托盘图标的 SVG 里不要写注释，说明写在本文档里。

### 为什么改成"以 gemini 身份跑"也能工作

托盘和 GUI 都是 `gemini` 用户，直接 exec `gemini-fm-audio on …`。原来的 C 桥有
两个只在 root 下成立的前提，这一轮一起修了：

1. **pid 文件**：原来死写 `/run/gemini-fm-audio.pid`，普通用户写不进去 → 桥明明在跑，
   tray/`status` 却说"未运行"，GUI 每次点击都当成没启动。现在按 `geteuid()` 选路径
   （root 用 `/run`，普通用户用 `$XDG_RUNTIME_DIR/gemini-fm-audio.pid`），
   读取时两条路径都认。
2. **`start_pipe()`**：原来无条件用 `runuser -u <会话用户>` 起 arecord|ffmpeg，
   普通用户没有这个权限 → 回环只有 arecord 没有 ffmpeg（听不到声音）。现在
   root 才走 `runuser`，非 root 直接 `exec env …`。
3. **stdio**：`start_pipe()` 的 fork 发生在 `daemon()` 之前，子进程会继承调用者的
   stdout/stderr；`subprocess.run(capture_output=True)` 的调用者（tray/GUI）因此一直等
   管道 EOF，菜单卡死 20 多秒。现在子进程先把 0/1/2 重定向到 `/dev/null`。

### 复测清单

```sh
# 1) 图标在不在（右下角，和 WiFi/蓝牙同一排）
runuser -u gemini -- env XDG_RUNTIME_DIR=/run/user/1001 WAYLAND_DISPLAY=wayland-1 \
  DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1001/bus HOME=/home/gemini \
  spectacle --fullscreen --background --nonotify --output /tmp/panel.png
# 2) 菜单内容（不用点，直接把 dbusmenu 布局读出来）
#    见 tools 里的一次性脚本：GetLayout(0) 打印 label 列表
# 3) 动作：Event(id, "clicked")：1=开界面 2=播放/停止 3=静音 100..=频道 7=退出
```

## 3.5 mm 天线模式（插上插头仍用外放，2026-11-10）

### 为什么需要"模式"而不是自动识别

本机的耳机检测（MT6351 ACCDET，`sound/soc/codecs/mt6351-accdet.c`）只上报两种结论：
**3 段（无麦）/ 4 段（带麦）**。FM 用的 3.5 mm 天线和普通耳机**都是 3 段插头**，
PMIC 不做耳机负载阻抗测量，代码里也没有任何阻抗/直流偏置读数可读
（`mt6351.c` 只有功放短路保护的中断，没有可读阻抗），所以**软件无法区分"插的是耳机还是天线"**。
真耳机插上时把外放关掉是正确行为，不能被"自动"破坏。

### 内核层面：`Antenna Mode` 混音控件（补丁 0070）

`mt6351-accdet.c` 新增 `mt6351_accdet_ignore_plug()`，由 codec 的 **`Antenna Mode`** 混音控件驱动：

| 打开（1） | 关掉（0） |
| --- | --- |
| 停检测器（`ACCDET_CTRL` 清 ENABLE）、关偏置（`SWCTRL=0x08`）、取消工作队列 | 按"有插头"重新使能检测，300 ms 后重新分类 |
| 状态锁死 `present=false / status=0`，并向 ALSA 报 `0` | 恢复正常插拔检测 |
| IRQ/work 在忽略态下**只清中断、绝不再使能检测器**（否则会往插头灌偏置电流） | — |

效果：`Headphone Jack` 这个 CARD 控件变 **off**，于是
① 机器驱动认为没插耳机 → 外放功放常开；
② PipeWire/WirePlumber 保持 **`内置音频 Internal speakers`** 作为默认 sink（音量、UCM 档位全都正常，
不再需要"强制 Speaker Override"那种绕过手段）；
③ PMIC 不再向插头注入检测电流。
**FM 不受影响**：调谐器只把导线当天线用，与插头检测无关（实测开着 Antenna Mode 仍能收到 100.8 MHz）。

判据（设备 B 实测）：

```
开启前：Headphone Jack=on,  默认 sink=内置音频 Headphones
开启后：Headphone Jack=off, 默认 sink=内置音频 Internal speakers, 功放 GPIO243/244=hi
内核日志：antenna mode on (jack ignored) / MT6351 headset report present=0
FM 100.8 MHz：音频桥运行中，频率 100.8
```

### 用户态：一个开关 + 一个事件监听器

| 部件 | 作用 |
| --- | --- |
| `/etc/gemini/antenna-mode` | `1` = 插头当天线（默认不存在 = 关）。`sudo gemini-config nonint do_ant 0` 打开、`do_ant 1` 关闭，TUI 在「硬件开关」组 |
| `gemini-audio auto` | 开启天线模式时先 `cset 'Antenna Mode' 1`（内核忽略插头），再按"外放"处理；关闭时 `Antenna Mode 0` 恢复检测 |
| `gemini-audio-jack`（用户服务 `gemini-audio-jack.service`） | 用 `alsactl monitor` 盯 `Headphone Jack / Speaker Switch / Speaker Override / Headset Mic Jack` 事件，一有变化就重跑 `gemini-audio auto`。**插件插入后 ≤2 s 抢回外放**，也负责在 WirePlumber 把 `Speaker Switch` 关掉时恢复 |
| `gemini-fm-audio` | 默认输出档是 `auto`，所以天线模式下 FM 的软件回环自动落到外放 |

### 一个反直觉但关键的点：不用管 PipeWire 的 sink

插头插着时 PipeWire 只有 `内置音频 Headphones` 这个 sink，没有 speaker sink，
所以"把默认 sink 改成外放"是做不到的、也不需要：
本机外放功放与耳机插孔取自**同一路模拟输出**（DAC → HPL/HPR → 功放/插孔），
只要 `Speaker Override=1` 让功放使能，**送到 Headphones sink 的声音就会从扬声器出来**。
天线没有耳机单元，插孔那一路自然听不见，不冲突。

### 实测（设备 B，天线插着）

```
Headphone Jack = on, Headset Mic Jack = off   # 与真耳机完全一样，无法区分
antenna-mode=1 → gemini-audio auto → "routed to the internal speakers (antenna mode …)"
Speaker Override=on, Speaker Switch=on, speaker-enable GPIO243/244 = hi
FM 100.8 MHz 播放中（信号 45874），声音从扬声器出
手动把 Override 关掉 → 1 s 内被监听器改回 on；手动关 Speaker Switch → 同样 1 s 内恢复
监听器空闲 CPU = 0% 单核（事件驱动，不轮询）
```

## 界面第三轮：固定顶栏、皮肤不再闪退、只切强台（2026-11-10 深夜）

三个用户报告的问题和对应改动：

### 1. 换皮肤闪退 + 崩溃告警 —— 根因是布局容器被回收

`build_layout()` 每次都新建 `Gtk.Box` 当左右列，`_clear(self.body)` 只是把旧容器从 body 里拿掉，
Python 局部变量一销毁，容器就被 GTK finalize，**它里面的 LCD/频谱/列表跟着变成 destroyed 状态**；
下一轮再 pack 这些控件就触发 `gtk_box_pack` 断言，严重时直接段错误（DrKonqi 弹崩溃）。
现在：
- 所有布局容器放进 `self._layout_boxes` 复用（`_box()` 取/建 + 每次先清空全部容器）；
- `set_skin()` 包了 try/except，万一还有异常只把错误写进提示行并打印 traceback，界面不崩。

### 2. 有的皮肤看不到"设置" —— 改成固定顶栏

paper/console 这类竖向排版加上原来三行频道按钮会超出 820 px 窗口，"设置"按钮被挤出屏幕，
于是切过去就再也换不回来。现在把 **单声道 / 暂停 / 扫描存台 / 扫窗口 / 录音 / 输出 / 设置 +
直接输入 MHz + 音量** 全部放进**顶栏**，顶栏在任何皮肤下都在最上面（根容器改成
`overlay → 竖直 Box(顶栏 + body)`），皮肤只影响下面的 body。
频道操作按钮也从三行 `fn` 按钮合并成一行 `tiny` 按钮（◀◀ ▶▶ 微调− 微调+ 存台 别名 删除），
省出约 90 px，paper 布局现在整屏都放得下（截图验证）。

### 3. 只切信号好的频道

`usable_stations()`：信号低于门限（`dbm_sig(self.squelch_db())`）的存台不算"可用"。
- 频道列表**只显示可用台**，标题写着「N 台（M 台低于门限已隐藏）」；
- `jump()`（◀◀/▶▶）、`recall()`（数字召回）只在可用台里循环，并提示"已跳过 N 个弱台"；
- 门限一改就立刻重排列表（`set_squelch()` 里调 `refresh_station_list()`）；
- 存台本身**不会**被删——真要清理点「按门限重筛」。全部台都不达标时退回完整列表，避免切不动。

验证（设备 B，headless 驱动 App）：11 套皮肤连续切换 0 异常、顶栏控件始终挂载；
假台表（92.80/100.80 强、89.80/97.80/105.20 弱）下列表只显示 2 行、
◀◀/▶▶ 序列在 100.80 ↔ 92.80 之间循环；门限改动即时反映到列表。

## 界面第四轮：跟着窗口大小自适应（2026-11-10 晚）

用户反馈：缩小窗口时界面不变，按钮会被裁掉/盖住够不到。改动：

| 改动 | 说明 |
| --- | --- |
| 顶栏改 `Gtk.FlowBox` | 窗口变窄时按钮**自动折行**（不再按固定宽度裁掉），并且始终在滚动区之外、永远可见 |
| body 套 `Gtk.ScrolledWindow` | 窗口小到放不下内容时出**常显滚动条**（`set_overlay_scrolling(False)`），保证任何控件都够得到 |
| 三档响应式 `apply_responsive()` | 由 `size-allocate` 触发：宽 ≥1200 且高 ≥700 → `wide`；否则 `mid`（LCD 200 / 频谱 150、隐藏 RDS 信息条和"缩放"按钮行、右列 440→320）；再小 → `small`（LCD 150、隐藏 S 表、列表最小高度 60） |
| 布局收尾重套一次 | `build_layout()` 里的 `show_all()` 会把隐藏的控件又显示出来，所以末尾再 `apply_responsive()` 一次 |
| LCD 频率字号 | 从固定 `132*k` 改成 `min(132*k, (W-60k)/3.6)` 并**居中对齐**，窄窗口不再把数字撑出面板 |
| 窗口最小尺寸 | `set_size_request(360, 300)`，允许缩得很小 |

实测（设备 B，headless 驱动窗口 resize）：1600x820 / 1100x640 / 900x560 / 760x470 四档下
顶栏 9 个子项全部有正常尺寸、无超出窗口；1100x640 时整屏内容（LCD/频谱/门限/增益/S 表/频道列表/按钮行）
全部落在可视区内；760x470 时顶栏折成两行、频率数字完整、其余部分可滚动。

## 界面第五轮：按截图重排，消掉"不协调"（2026-11-10 深夜）

用户反馈默认（neon）界面"很不协调"、右侧模块框占太多空间。逐条对照截图修：

| 症状 | 原因 | 修法 |
| --- | --- | --- |
| 顶栏 7 个按钮被拉成 350 px 大方块、输入框挤到第二行 | `GtkFlowBox` 会把子项**均匀撑满整行** | 顶栏改回普通 `Gtk.Box` + 弹簧 + 右侧输入/音量/设置，一行 54 px；太窄时整条顶栏横向滚动 |
| 门限/增益 是大块空盒、数值不显示 | 每个控件占两行（标题行 + 按钮行），且 `sync_gainbox()` 只在改动时调用 | 改成一行一条：`门限 −88 dBm [−][+]`、`增益 24 dB [−][+]`、`缩放 [−][+][全段]` + `按门限重筛`，高度 268→160；建好控件就 `sync_gainbox()` |
| 右列（S 表 + 列表）占满整屏，中间大片空白 | 右列 440 px、门限框在左列 | 右列收窄到 372，把门限/增益搬到右列，频谱吃掉左列余高；列表底色透明度 0.10→0.05，空列表不再像大空框 |
| `MHz` 压在频率数字上、`CH2` 和表头重复 | cairo 的 `text()` y 是**文字顶端**不是基线；台名回落用了 `CH n` | 按"顶端 + 字号"重排 LCD：表头 → 数字 → `MHz`（跟着实测宽度贴在数字右侧）→ 分隔线 → 台名 + SIG 段条/SIG% 同一行 → RT 行；没有 RDS 也没有别名时显示 `无 RDS 台名` |
| 频谱刻度文字压住波形、底部刻度重叠 | 左侧刻度直接画在绘图区、`padding` 只有 46 且未按 px 稀缺跳标 | 左侧留独立刻度栏（右对齐）、底部刻度按 `px_per_tick >= 52` 才标、顶部提示压缩成"窗口 xx kHz" |
| 信息条 RT 行被裁 | 信息条 76 px 塞不下两行 | 改 84 px，PS/PTY/PI 与"噪底/当前"同一行，RT 与标签同行 |
| paper/console 里数字和 MHz 分家、列表按钮又被拉宽 | plain 模式固定写死 `W*0.46` 放 MHz；按钮 `homogeneous=True` | plain 模式用实测数字宽度贴 MHz；频道操作按钮改固定 74 px、不均分 |

追加细节（同一轮）：
- 频道列表滚动条原来用 overlay 风格（悬停才显形），台一多第 6 行就被按钮挡住 → 改常显，
  并在 CSS 里把它做成 6 px 细条（默认的白色粗条很扎眼）：`scrollbar slider { min-width: 6px;
  border-radius: 3px; background-color: <line>; }`；
- 列表行内边距 5→3、别名输入框 26 px，行高从 56 降到 ~46，一屏能多看两行；
- LCD 数字 120k→108k，数字与分隔线之间留 14k 呼吸，SIG 段条不再压着数字底边；
- 信息条的"噪底/当前"改成 `噪底 -99｜当前 -71 dBm`，不再和 PI 值连在一起。

实测（设备 A/B，1600x820，neon）：顶栏 54 px、body 698 完全落在 730 的可视区内（不需要滚动），
门限/增益数值可见，列表与按钮齐全；11 套皮肤连续切换 0 异常（hud/paper/tiles/glass/console 截图均正常）。

## 界面第六轮：左列比右列长，所有面板都跟着窗口缩放（2026-11-11）

用户对着截图提的两点：**左边的面板要比右边长**，**所有面板都要能跟着窗口缩放（不只是左边）**。

改法（`apply_responsive` 从"三档固定值"换成"按比例算"）：

| 面板 | 之前 | 现在 |
| --- | --- | --- |
| LCD | 固定 240/200/150 | 内容区高度的 30%（纸感皮肤 34%、终端 28%），夹在 140–300 px |
| 频谱 | 固定 230/300，只有它会 expand | 同左，但最小高度按 34% 高度算，矮窗时减半 |
| 信息条 | 固定 84 / 隐藏 | 84 / 64 / 隐藏 |
| S 表 | **固定 148**（完全不缩放） | 内容区高度的 22%，夹在 110–210 px |
| 频道列表 | 固定最小高度 110 | 内容区高度的 20%，夹在 70–210 px |
| 右列宽度 | 固定 372 | 窗口宽度的 23.5%，夹在 270–400 px |
| 右列底部 | 与左列齐平 | 多留一条 26 px（紧凑档 12 px）空白 → **右列总比左列短一截** |

另外 `on_size_allocate` 之前只在"档位变了"时重排，所以窗口高度小幅变化时面板不动；现在按
`body_h // 40` 分桶，高度一变就重算（`_body_h` / `_win_w` 记录下来给比例用）。按钮高度也进档位
（紧凑档 `button.fn` 40→34 px），省出纵向空间。

---

## 当前进度（2026-11-11 18:2x，任务被主动暂停，待续）

> 这段是给"下次接着做"用的：状态、截图位置、设备上还没还原的临时设置，全在这里。

### 代码状态（已提交并推送）

| commit | 内容 |
| --- | --- |
| `7d9b7c3` | 第五轮：顶栏改 Box+弹簧、门限/增益一行一条、右列收窄、LCD 按"文字顶端"重排、频谱左刻度栏、列表滚动条 |
| `676c7d7` | 第五轮补：列表滚动条常显并做成 6 px 细条、行高 56→46、LCD 数字 108k、信息条"噪底 -99｜当前 -71 dBm" |
| `c9d0f16` | 第六轮：`apply_responsive` 从"三档固定值"改成按比例（LCD 30% 高 / S 表 22% / 列表 20% / 频谱 34% / 右列宽 23.5%），`on_size_allocate` 按 `body_h//40` 分桶，右列底部留 26 px 让左列更长 |
| `7f1529a` | 右列宽度不再被 7 个频道按钮顶到 554 px（按钮改自然宽度） |
| `f1371f7` | 频道按钮拆两行（◀◀/▶▶/微调−/微调+ ；存台/别名/删除），右列宽度改 27%（280–430），默认 1600 宽时 **左列 561 / 右列 430** |

### 已交付的截图（本机，供用户点评）

`~/Pictures/FM-界面/FM-定稿-1600x820.png`、`FM-定稿-1400x760.png`、`FM-定稿-1200x700.png`
（设备 A、皮肤 hud、天线未插；spectacle `--activewindow` 截图后按 `-crop <W>x<H>+65+79` 裁掉窗口阴影）

实测分配（设备 A）：
- 1600x820：左列 561x701、右列 430x701（右列底部还留 26 px）→ 左列更宽更长 ✓
- 1400x760：左列 452x690、右列 430x690 ✓
- 1200x700：左列 378x665、右列 378x665 → **宽度打平**（右列最小宽度 ~378，来自门限行/列表头），
  要"任何尺寸左列都更宽"还得继续压右列的最小宽度（例如窄窗时把门限行改两行、或隐藏 S 表）

### 还没做的（下次从这里接）

1. 1200 宽时左右等宽的问题（见上）。
2. 频谱上「门限 -92」标注仍压在曲线上，需要再挪（现在画在 `sy-18`）。
3. 设备 A 没有天线，只有 4 个台，列表看起来空；插上耳机/天线后重扫更像成品。
4. 逐皮肤再看一遍（这轮只重点看 hud/neon；paper/console/tiles 只验证了不报错）。
5. 全部满意后再 `ROOTFS_REUSE=1 ROOTFS_REUSE_FORCE=1 make rootfs-kde` + 刷 A/B。

### 设备 A 上现在还留着的临时改动（下次必须还原！）

因为 A 的电池掉到 0%（详见 AGENTS.md「开机 30 秒就重启 = 电池没电」），为了充电做了这些：

| 临时状态 | 还原命令 |
| --- | --- |
| 背光 0（`/sys/class/backlight/backlight/brightness`） | `echo 1023 > /sys/class/backlight/backlight/brightness` |
| 桌面没跑（`getty@tty1` 当前 **disabled + inactive**） | `systemctl enable --now getty@tty1` |
| WiFi 曾关过（现在是 enabled，脚本里用 `nmcli radio wifi off`） | `nmcli radio wifi on` |
| 蓝牙被 rfkill 挡住（省电） | `rfkill unblock bluetooth` |
| CPU 被设成 eco / GPU 设成 stock | `/usr/local/bin/gemini-cpufreq full`、`/usr/local/bin/gemini-gpu-freq boost` |
| `gemini-sd-speed.timer` 被 stop | `systemctl start gemini-sd-speed.timer` |

充电进展：背光关掉后从 ~130 mA 涨到 **~510 mA**，18:20 时 22% / 3.82 V。
**开机前先把背光和桌面还原**，否则会看到"黑屏没反应"。


## 界面第五轮：classic 布局按手绘图重排，整幅宽度用满（2026-11-11 晚）

用户截图指出两个问题：`classic` 布局里**左列和右列之间空了一条 300 px**、
**右列右边还空着一片 300 px**（窗口 1600 宽，内容只占 1280）。手绘的目标图
（`~/Pictures/FM-界面/IMG_20261111_190036.png` 的红框）把每个模块该待的位置都标出来了：

| 区域 | 目标（手绘框，窗口坐标） |
| --- | --- |
| 大屏频率 | 左上，横向一直延伸到 ~979 |
| 信号表 + 门限/增益/缩放 | 右上，1012 起、比下面的列更宽 |
| 频谱 | 左侧第二行，一直延伸到 ~1137（比大屏还宽） |
| 频道列表 | 右侧，从信号表下面一直拉到窗口底部 |
| RDS 信息条 | 左下（~714 宽） |
| 调台/存台按钮 | 频谱正下方、RDS 右边（~725–1135），不再塞在频道列表底下 |

### 现在 `classic` 的结构

```
body (竖直)
├─ top  (水平)  ── lcd（横向拉伸、竖着填满本行）| rtop（固定 RCOL_FRAC 宽）
│                  大屏频率                      ├─ meter   信号表
│                                                └─ gainbox 门限/增益/缩放 + 按门限重筛
└─ main (水平)  ── lmid（横向拉伸）              | rbot（同样固定 RCOL_FRAC 宽）
                   ├─ spectrum_view（吃掉余高）   ├─ stationlist（吃掉余高）
                   └─ info（RDS 信息条，满宽）    └─ actbox（钉在最右下角）
                                                    ◀◀ ▶▶ 微调− 微调+ / 存台 别名 删除
```

- 右列两行**共用同一个宽度** `RCOL_FRAC`（模块级常量，0.21 → 1600 宽时 336 px），
  所以左边的大屏频率和频谱**必然等长**（2026-11-11 用户要求）；想更宽的频谱就调小、
  想更宽的信号表/列表/按钮就调大（0.25 / 0.30 都试过，按钮随之变宽变好按）。
- 调台/存台按钮钉在频道列表正下方 = **窗口最右下角**，原来那块空位不再浪费；
  底部左边只剩 RDS 信息条，横跨整个左列（够宽，噪底/当前 dBm 又能显示了）。

- 上行行高由 `rtop` 的自然高（信号表 + 门限 + 重筛 ≈ 315 px）决定，**大屏频率竖着填满**
  这一行（`lcd.set_size_request(-1, 180)` 只给下限，`vexpand`/`fill` 让 GTK 拉满），
  所以左边不会比右边矮一截。
- 频道列表 `pack_end(main)` 且 `vexpand`，从信号表下面一直拉到底，右边不再空。
- 频道操作按钮从 `build_stationlist()` 里拿出来了，成为独立容器 `self.actbox`；
  `classic` 摆到底部中间，`tiles`/`paper`/`console` 各自摆在列表旁边/下面。
- `right_pad`（原来为了"右列比左列短 26 px"故意垫的空白条）删掉了——它就是右列下方那块空白。

实测分配（1600x820，`tools/fm/layout-preview.py` 打印）：

| 模块 | 位置 / 尺寸 |
| --- | --- |
| lcd | 16,16 **1220x315** |
| rtop（信号表+门限） | 1248,16 **336x315** |
| spectrum | 16,341 **1220x253** |
| info（RDS） | 16,604 **1220x112**（满宽） |
| stationlist | 1248,341 **336x293** |
| actbox（按钮） | 1248,644 **336x72**（最右下角） |

1200x700 / 1000x620 / 900x560 都跟着缩（右列 = `int(w*RCOL_FRAC)`，左列吃掉剩下的）。
`mid` 档保留 RDS 条，只有 `small` 档才藏它（只藏 S 表，信息条和按钮都留着）。

### 真正的坑：`hexpand` 会沿父链传播，把整列变成"可拉伸"

表面上看是"左列没 expand"，实际是**右列抢走了多余宽度**：`build_stationlist()` 里的
别名 `Gtk.Entry` 是 `set_hexpand(True)`，`gtk_widget_compute_expand()` 会把它 OR 到
父链上 → 右列被 GtkBox 当成可拉伸子控件 → 多余宽度给它、左列缩回自然宽度（LCD/频谱都是
`Gtk.DrawingArea`，自然宽为 0，于是左列只剩 ~561 px），中间就裂开一条缝。

修法是新加的 `fix_width()`：

```python
def fix_width(widget, px):
    widget.set_size_request(px, -1)
    widget.set_hexpand_set(True)     # 关键：让本控件的 hexpand 说了算，忽略子控件的
    widget.set_hexpand(False)
```

只用 `set_size_request(px, -1)` 不够（最小宽度有了，可拉伸属性还在），
只 `set_hexpand(False)` 也不够（子控件的 True 仍然会被 OR 上来）。
最小复现：一个 `Gtk.Box` 里放 `[空 Box(expand) | Box(430) 内含 ListBox→Grid→hexpand Entry]`，
窗口 1568 宽时左列只有 561、右列停在 873；给右列加 `set_hexpand_set(True)` 后立刻变成 1122/1154。

### 顺手调的三处

- `LCD`（panel 模式）的缩放基准从 `k = H/300` 改成 `k = H/225`：这一行现在跟信号列同高
  （~315），内容（`20k + 26k + 数字 + 14k + 14k + 26k`，数字 = `108k`）刚好铺满，
  数字从 ~70 px 长到 ~150 px，底部不再积一块空白；RDS 文本行改成按剩余高度判断
  （`H - (info_y + 26k) > 18k`）而不是硬阈值 `H > 190k`。
- `InfoStrip` 竖直居中（`y = H/2 - 14`，原来固定 22），底部这条从 84 长到 112 px 也不会顶在上边；
  宽度 < 620 px 时 PTY/PI 列按比例前移、并让位掉右上角的"噪底/当前 dBm"（录音提示优先）。
- 频谱、列表、按钮列都还在 `apply_responsive()` 里按窗口比例重算，所以四套布局 + 三档响应式
  一起过了一遍（11 套皮肤连续切换 0 异常）。

### 怎么在没有调谐器的开发机上看排版

新加的工具 `tools/fm/layout-preview.py`（不入镜像，只给开发用）：把 `Radio` 换成假对象，
用真 `App` 在 Xvfb 里跑起来，然后 **`app.draw(cairo.Context)` 离屏画到 PNG**（连子控件一起画），
并打印每个模块的分配区域。
⚠️ 不要用 `import -window root` / `Gdk.pixbuf_get_from_window(root)` 截图：Xvfb 给根窗口的是
32 位 ARGB visual，导出的像素 alpha 全是 0，看起来就是"整张纯黑"（2026-11-11 卡了半小时）。
`app.draw()` 走窗口自己的视觉，稳定。

```sh
sudo pacman -S --needed python-cairo xorg-server-xvfb      # 一次性
Xvfb :99 -screen 0 1920x1080x24 &
HOME=/tmp/fmhome xvfb-run -a -s "-screen 0 1920x1080x24" \
    tools/fm/layout-preview.py /tmp/fm.png 1600 820 hud 0.21
# 第 5 个参数是右列宽度占比（RCOL_FRAC），试 0.25 / 0.30 看"更宽列表 vs 更宽频谱"
```

设备侧验证（A，真实 GTK + 真实字体）：`scp` 到 `/usr/local/bin/gemini-radio` →
`systemctl start getty@tty1` → `runuser -u gemini -- env XDG_RUNTIME_DIR=/run/user/1001
WAYLAND_DISPLAY=wayland-1 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1001/bus
setsid nohup /usr/local/bin/gemini-radio --no-audio &` →
`spectacle --fullscreen --background --nonotify --output /tmp/fm-shot.png`。
实测截图与主机渲染一致（无中间/右侧空框，按钮在频谱正下方、RDS 在它左边）。
