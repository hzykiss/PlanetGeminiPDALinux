# 蓝牙与电量/充电

## 开机日志里和蓝牙/音频相关的三条报错（2026-11-03 修）

| 报错 | 原因 | 修法 |
| --- | --- | --- |
| `Failed to find module 'crypto_user'` | `bluez` 自带 `/usr/lib/modules-load.d/bluez.conf` 要求 `crypto_user`，内核没开 `CONFIG_CRYPTO_USER` | 内核 fragment 打开 `CONFIG_CRYPTO_USER(_API*)`，BlueZ 的 AF_ALG（AES-CCM/CMAC）同时可用 |
| `RFCOMM server failed for Hands-Free unit: Protocol not supported` | 内核没开 `CONFIG_BT_RFCOMM`，但 bluetoothd 仍尝试启动 HFP 配置 | 打开 `CONFIG_BT_RFCOMM=m`（顺带让耳机/免提能用麦克风） |
| `mod.rt: RTKit error: org.freedesktop.DBus.Error.ServiceUnknown` | 镜像里没装 `rtkit`，PipeWire 拿不到实时优先级 | 装 `rtkit` + `systemctl enable rtkit-daemon`（已进构建脚本的包列表与 wants 链接） |

注意 `crypto_user.ko` 依赖 `crypto_del_default_rng`，而这个符号在新配置里是由**模块**
`rng.ko` 导出的（`CONFIG_CRYPTO_RNG=m`），旧镜像的模块树里根本没有 `rng.ko`，所以只
insmod `crypto_user.ko` 会报 `Unknown symbol ... (err -2)`。刷完新 boot.img 后还要把
`crypto/rng.ko` 一起装进 `/usr/lib/modules/$(uname -r)/kernel/crypto/` + `depmod -a`
（`modprobe crypto_user` 会自动先加载 rng）。`rfcomm.ko`、`uhid.ko` 不依赖新符号，
可以直接 scp + `depmod` 补进已刷好的镜像，不用刷机。
下次做 rootfs 镜像时这些模块会由 `modules_install` 自动带上，不用手工补。

## BLE 鼠标连上了但不动（缺 CONFIG_UHID，2026-11-03 修）

现象：BLE 鼠标在蓝牙设置里显示**已连接**，但指针完全不动；`bluetoothctl info` 有
`UUID: Human Interface Device (00001812…)`，日志里是

```
src/service.c:service_accept() input-hog profile accept failed for D0:35:4E:A0:6D:22
```

原因是这类鼠标走 **HOGP（HID over GATT）**，BlueZ 的 `input-hog` 插件把 GATT 报文
通过 `/dev/uhid` 交给内核，再由 `hid-generic` 生成 input 设备。我们的内核原来
`# CONFIG_UHID is not set`，`/dev/uhid` 根本不存在，于是"连接成功但没有输入设备"。
经典（BR/EDR）HID 走的是 `hidp`，那个模块本来就是 `=m`，所以只有 BLE 设备中招。

修法三处，都已进仓库：

1. `patches/config/gemini-arch-linux-gemini.fragment` 加 `CONFIG_UHID=m`；
2. `rootfs/overlay-linux-gemini/etc/modules-load.d/gemini-bt-hid.conf` 开机先加载
   `uhid` 和 `hidp` —— 必须在 bluetoothd 之前，因为它启动时才注册 hog 插件；
   传输模块（btmtk/hci_mt6797）仍留在 blacklist 里由 `gemini-bt` 延迟加载；
3. `gemini-bt` 的 `load()` 开头 `modprobe uhid` / `modprobe hidp`，作为兜底。

⚠️ 新内核的 `uhid.ko` 必须同时在 **rootfs** 里（`make rootfs-kde` 会做
`modules_install`）。给已刷好的旧镜像补装：把 `out-gemini/kernel/drivers/hid/uhid.ko`
拷到 `/usr/lib/modules/$(uname -r)/kernel/drivers/hid/`，`depmod -a`，`modprobe uhid`。
实测这个模块可以直接加载到**没有** UHID 的旧内核上（vermagic 相同），所以补装时
不必重新刷 boot.img，加载后重启 `bluetooth.service` 并重连鼠标即可。

验证：

```bash
modprobe uhid; ls -l /dev/uhid          # crw------- root root 10, 239
systemctl restart bluetooth
bluetoothctl connect <鼠标 MAC>
dmesg | grep -i "aigo\|hid-generic"     # input: aigo Mouse as /devices/virtual/misc/uhid/...
evtest /dev/input/eventN                # 移动鼠标应有事件
```

已知无害噪音：重连瞬间旧 uhid 实例会刷几条
`hog-lib.c:report_value_cb() bt_uhid_input: Invalid argument (22)`（内核
`uhid_dev_input()` 在 `uhid->running == false` 时返回 EINVAL，即设备已被销毁），
新实例正常收报文，不需要处理。

## 开机偶发"没有蓝牙适配器"（2026-11-03 修）

现象：偶尔某次开机后系统设置里**没有蓝牙适配器**，重启一次就好。
原因不是驱动坏了，而是开机路径只有**一次机会**：`gemini-bt-load.timer` 在 boot+180 s 触发
一次 `gemini-bt load`，而 CONSYS/WMT 的握手在这段时间里可能还没好
（实测 40–160 s 失败、182 s 成功），那一次失败之后就再没人重试了。

现在 `gemini-bt` 多了一个 `ensure [N]` 子命令：内部反复调用 `load`，直到
`/sys/class/bluetooth/hci0` 出现 **且** `btmgmt info` 能回答 **且** `bluetooth.service` 在跑，
每次失败间隔 45 s，默认 10 次；单元改成
`ExecStart=/usr/local/bin/gemini-bt ensure 10`、`TimeoutStartSec=700`，timer 提前到 boot+150 s。

排查命令：

```bash
systemctl status gemini-bt-load.service
journalctl -u gemini-bt-load.service -b -o cat | grep -E '^bt: '
gemini-bt status          # 模块 / 控制器 / 地址 / dmesg
bluetoothctl list         # 有没有 Controller
```

注意 `ensure` 里的计数器不能叫 `i`：`load()` 自己用 `i` 做循环变量，同一个 shell 里会被覆盖
（第一版就因此打印成 "ready after 0 attempt(s)"）。

## 现状（2026-10-27 实测）

| 功能 | 状态 | 证据 |
| --- | --- | --- |
| 充电器 | ✅ 工作 | `/sys/class/power_supply/bq25890-charger-0`（bq25890 内建驱动，i2c0 @0x6b，DT `ti,bq25896`），online=1 / Full / 4.284 V / 37 ℃ |
| 电量计 | ✅ 工作 | `/sys/class/power_supply/mt6351-fgadc`（MT6351 FGADC + `simple-battery` OCV 表），capacity / voltage_now / voltage_ocv / current_now / temp / charge_now / charge_full / charge_full_design / health |
| 蓝牙 | ✅ 可用（经典 BR/EDR），默认不自动加载 | 驱动 `hci_mt6797`（CONSYS BT 端点）+ `btmtk` 都是模块，**可以从默认镜像直接加载**；`modprobe.blacklist` + `/etc/modprobe.d/gemini-bluetooth.conf` 让 udev 不在开机时自动加载（规避历史"开机卡在蓝牙初始化"） |

## 电量 / 充电

```sh
gemini-battery                 # 一屏摘要（容量/电压/电流/温度/充电器/限值）
gemini-battery --watch 5       # 每 5 秒刷新
gemini-battery --limit-input 500     # 限制输入电流（mA，临时）
gemini-battery --limit-charge 1000   # 限制充电电流（mA，临时）
```

要点：

- 充电器是 `bq25890`（Gemini 实际是 bq25896，DT 里 `ti,bq25896"/"ti,bq25890"`），
  `constant_charge_voltage` 默认 4.352 V、充电电流 2048 mA、输入限流 3250 mA（走 ILIM 引脚）；
- 电量计是 **只读** 的 MT6351 FGADC（`CONFIG_MT6351_FG_READONLY=m`），用 DT 里
  从厂商固件导入的 OCV 表换算容量；没有库仑计校准，长期精度取决于放电曲线；
- 电量计还发布 `charge_now` / `charge_full` / `charge_full_design` / `health`（patch 0027），
  UPower 因此能报 health 和 energy（`energy-full = energy-full-design = 18.54 Wh`）。
  但模型锚在 OCV、端点按构造取 Qmax 与 0，**没有容量学习**，所以健康度会一直是 100 %，
  不能当电池老化指标；
- 插着电长时间使用时，`ti,reset-safety-timer` 会让驱动在每次状态更新时复位充电器的
  12 h 安全定时器（否则它会自己停充，要拔插 VBUS 才恢复）；`ti,enable-ico` 打开输入
  电流优化器，让充电器自己去探源的供电上限，不必手动 `--limit-input`；
- 想验证放电数据：拔掉 USB，`gemini-battery --watch 60` 记录容量/电压曲线。

## 蓝牙（实测已通）

默认镜像里驱动可以加载，但**不会自动加载**（避免历史"开机卡在蓝牙初始化"）。用一条命令：

```sh
gemini-bt load          # 加载 btmtk + hci_mt6797，并自动给 hci0 一个稳定地址
gemini-bt power on      # 上电（触发厂商初始化序列）
gemini-bt scan 20       # 经典 BR/EDR 主动扫描
gemini-bt status
gemini-bt unload
```

实测（2026-10-27，默认镜像）：

```text
Bluetooth: hci0: HCI ver 8 rev 0x0010, LMP ver 8 subver 0x0307, manufacturer 70
hci0  addr D8:99:10:BD:A9:6D  version 8  manufacturer 70
hci0 Set Powered complete, settings: powered br/edr
hci0 dev_found: F8:43:EF:CA:17:FE type BR/EDR rssi -91  name Xiaomi 17 Pro Max
```

### BD 地址（重要）

控制器上电时只有未编程地址（`00:00:46:02:79:01`），驱动设置
`HCI_QUIRK_USE_BDADDR_PROPERTY` 等用户态提供地址。两个坑：

1. **未配置的控制器对 mgmt 不可见**：`btmgmt --index 0 info` 会返回
   `Invalid Index (0x11)`，`bluetoothctl list` 也是空的；能用的命令是
   `MGMT_OP_SET_PUBLIC_ADDRESS`（`btmgmt public-addr`），设完地址控制器才出现在 mgmt 里。
   `gemini-bt` 因此**先看 `/sys/class/bluetooth/hci0/address` 是否为空**，而不是用 `info` 判断。
2. **不能用 wlan0 的 MAC 推导**：NetworkManager 每次连接会随机化 WiFi MAC（实测
   `d6:99:…` → `7a:37:…`），地址会每轮启动都变。现在改成对 `/etc/machine-id` 取 md5，
   取前 12 个 hex 作为 6 个字节并置 locally-administered 位：

```text
machine-id  →  md5  →  62:C1:29:17:48:D5
```

同一份 rootfs 上这个地址恒定；想固定成自己的值：`BT_ADDR=xx:xx:xx:xx:xx:xx gemini-bt load`
（更彻底的做法是在 DTS 的 `bluetooth` 节点加 `local-bd-address`，需要重编内核）。

### LE / BLE 的限制

LE 扫描会被拒绝（`Unable to start discovery. status 0x0b (Rejected)`）——固件拒绝
LE event mask 高于 bit 4 的位，驱动为此设置了 `HCI_QUIRK_BROKEN_LE_FEATURES`。
因此**经典蓝牙（音频、键鼠 HID、串口）可用，BLE 设备（多数手环/温湿度计）不可用**。

### 配对使用

```sh
pacman -S --needed --disable-sandbox bluez bluez-utils   # 镜像里已包含
systemctl enable --now bluetooth
bluetoothctl
  power on
  agent on
  default-agent
  scan on
  pair XX:XX:XX:XX:XX:XX
  trust XX:XX:XX:XX:XX:XX
  connect XX:XX:XX:XX:XX:XX
```

（`--disable-sandbox` 是必要的：本内核没有 `CONFIG_SECURITY_LANDLOCK`，pacman 默认沙箱会直接报错。）

### 已知边界（来自驱动源码）

- BD address：控制器默认返回未编程地址，驱动会打
  `unprogrammed BD address ...; waiting for a configured address` 并设置
  `HCI_QUIRK_USE_BDADDR_PROPERTY`，需要 DT `local-bd-address` 或 `btmgmt public-addr` 提供；
- 厂商 `bt_set_radio`(0xfc79) / `bt_set_tx_pwr_offset`(0xfc93) 会按默认配置下发；
- 厂商的 sleep 命令(0xfc7a) 故意不发（依赖厂商 STP 省电握手，本驱动没实现），
  因此蓝牙省电/唤醒未验证；
- 固件自称 4.2 特性但 `LE Read Maximum Data Length` 返回 Unknown Command，
  驱动设置了 `HCI_QUIRK_BROKEN_LE_FEATURES`，按 4.0 LE 使用。

## CPU 频率（cpufreq）

cpufreq 依赖 `clk-mt6797-cpu` 和 `mt6797-cpu-sram-regulator`，而这两个 probe 被
DVFSP handoff 门控。把 handoff 改成"不阻塞 probe"之后，它们在启动早期被
`-EHOSTDOWN` 拒绝并且**永久失败**（当时表现为没有 `/sys/.../cpufreq`）。

`gemini-dvfsp-late-probe.service` 现在在 handoff 变成 `ready`（约 45 秒）后，
把这三个受门控的设备重新交给 platform bus 去 probe：

```text
1100e000.i2c                 (I2C6 / A72 DA9214 通道)
1001a000.clock-controller    (MT6797 CPU 时钟控制器 → cpufreq)
regulator-cpu-sram           (CPU SRAM 稳压器)
```

实测结果：

```text
cpus 0 1 2 3    gov=schedutil  cur=897000   min=221000  max=1547000
cpus 4 5 6 7    gov=schedutil  cur=1703000  min=325000  max=2002000
```

`gemini-cpufreq.service` 在启动后把策略切成 `schedutil`（默认是 `performance`，
等于全程满频，费电又发热），并按 `gemini-config` 的 `cpu` 开关把上限压到全频段或各簇中位档。
它由 `gemini-cpufreq.timer` 在开机 45 s 时拉起（`gemini-a72-online` 要等 A72 的 PSCI CPU_ON，
policy8 约 45–50 s 才出现）。**别把它改回 `WantedBy=multi-user.target`**：那会让
multi-user.target 等它 42 s，getty/KWin 跟着晚 42 s（实测开机 51 s）；
用 timer 但延迟太短（如 3 s）也不行，服务会在开机事务里排队，
`systemctl is-system-running` 会一直报 `starting` 到 50 s。手动操作：

```sh
gemini-cpufreq                 # 查看各策略的 governor / 当前频率 / 上下限
gemini-cpufreq set powersave   # ondemand|powersave|performance|schedutil
gemini-cpufreq max 1000000     # 限制最大频率（kHz）
gemini-cpufreq status          # 每簇一行：调速器 / 当前 / 下限 / 上限 / 中位档
gemini-cpufreq full | eco      # 恢复完整频段 / 上限压到各簇中位档（gemini-config 的 cpu 开关）
gemini-cpufreq perf            # performance 调速器：钉最高频，很热，只适合短测
```

## 时间同步

`systemd-timesyncd` 在常用的 AP 上一直 `Timed out waiting for reply`（该网络丢弃
出站 UDP/123）。`gemini-time-sync` 三层兜底：**状态文件+单调时钟**（没网时按
"上次校时+运行时长"恢复，冷启动不会停在几个月前）→ **HTTP `Date:` 头**（能吃网页
就能对时，用 `hwclock --systohc` 写 RTC）→ **NTP**（前两步都失败时才 `set-ntp`）。
`gemini-time-sync.timer` 开机 20 s 起、之后每 5 min 触发（刚刷完机的第一次通常还没默认路由，
失败只告警、不判 failed，5 分钟后自己重试），脚本内部节流成 6 h 一次；
`gemini-config` 里的「自动校时」开关控制这个 timer。`timesyncd` 配置里仍保留
`ntp.aliyun.com` 等服务器，换到允许 NTP 的网络时会用到。详见
[docs/GEMINI-CONFIG-CN.md](GEMINI-CONFIG-CN.md) 的「自动校时」。

## 日常自检

```sh
gemini-health     # 系统/电源/温度/网络/蓝牙/存储/告警 一屏概览
```

## A72 大核（cpu8/9）现在可以上线了

`maxcpus=8` 只是限制**启动时**的 CPU 数量；A72 需要 DA9214 供电（I2C6）和 CPU 时钟
控制器，而这两者都要等 DVFSP handoff 的 45 秒延迟验证通过。之前它们 probe 失败，
所以 cpu8/9 无法上线。修好受门控设备的重试之后：

```text
# echo 1 > /sys/devices/system/cpu/cpu8/online
mt6797-a72-preflight a72-power: CPU8 PSCI CPU_ON committed with CPU4 prerequisite
cpufreq: CPU8: Running at unlisted initial frequency: 750000 kHz, changing to: 845000 kHz
# echo 1 > /sys/devices/system/cpu/cpu9/online
mt6797-a72-preflight a72-power: CPU9 PSCI CPU_ON committed with CPU8 prerequisite
```

实测 10 核（0-9）在线、A72 最高 2.587 GHz、90 秒满载无任何错误、SOC 57 ℃。
`gemini-a72-online.service` 用 `Type=simple` 在后台轮询预检设备，出现后（约 46 秒）
自动上线 cpu8/9，不影响启动关键路径。注意**不要**给它加
`After=gemini-dvfsp-late-probe.service`：那个服务自己 `Before=multi-user.target` 且长时间
运行，会形成 ordering cycle（systemd 会直接丢掉任务，表现为"服务 inactive、CPU 仍 0-7"）。

手动控制：

```sh
gemini-a72-online                 # 上线 cpu8/9（预检就绪才会做）
echo 0 > /sys/devices/system/cpu/cpu9/online   # 离线
```

## cpuidle / suspend 为什么还不行

- **cpuidle**：`CONFIG_CPU_IDLE` 未开启，DT 里没有任何 `idle-states`，而且
  `psci` 节点只有 `compatible = "arm,psci-0.2", method = "smc"`，**没有声明
  `cpu_suspend`**，所以 `ARM_PSCI_CPUIDLE` / `cpuidle-arm` 都用不了。MT6797 的低功耗
  状态属于 MediaTek SPM/CPUSYS 私有实现，本内核树里没有对应的 cpuidle 驱动
  （`drivers/cpuidle/` 里没有 mtk 驱动）。要支持需要**新写驱动 + DT 描述 + 真机验证**。
- **suspend/resume**：依赖 SPM、时钟、稳压器和唤醒源的完整所有权，官方/同类研究
  （ixoo/gemini-pda-mainline）也把它列为未完成项，风险是"睡眠后无法唤醒"。
  当前不建议尝试。

## `iw dev wlan0 link` 的信号强度

驱动只在**beacon** 上更新 RSSI，而固件在关联后会过滤 beacon，所以 `iw link` 经常
显示不出 signal。`patches/kernel/0008` 让数据帧也刷新 RSSI，并把"最后有效值"的
有效期从 5 秒放宽到 120 秒；空闲链路也会显示最近一次测量值。

## 其他电源相关的小工具

```sh
gemini-battery --limit-voltage 4100000   # 限制充电终止电压（≈80%，电池保养）
gemini-battery --restore                 # 恢复 DT 默认 4.352 V
gemini-wifi-power                        # WiFi 省电状态
```

- `--limit-voltage` 直接写 `bq25890` 的 `constant_charge_voltage`（实测 4.10 V 被量化成
  4.096 V，可随时恢复），重启后回 DT 默认；
- **WiFi 省电不可用**：`iw dev wlan0 set power_save on` 返回
  `Operation not supported (-95)`——mt6797-wifi 驱动没有实现
  `set_power_save`/`get_power_save`，所以 `gemini-wifi-power` 只做状态提示。
- 传感器（`gemini-health` 里可见）：bmi160 加速度/陀螺、stk3310 光照/接近，读数正常。

## 音频：扬声器 + 麦克风（真机声学验证）

### 四个根因（按发现顺序）

1. **AFE 把组件拆成了两个**：一个没有 DAIs 的 platform 组件 + 一个只有 DAIs 的组件。
   机器驱动的声卡 probe 正好撞在两次注册之间，于是
   `ASoC: CPU DAI DL1 not registered`，前端的 PCM 打不开。
   修法（`patches/kernel/0009`）：按 upstream 写法**只注册一个组件**，同时带
   platform ops 和 `afe->dai_drivers`。
2. **DAPM 互连开关默认是关的**：DPCM 需要 `DL1 → ADDA_DL_CHx → ADDA Playback`
   的 mixer 路径是"on"才算有效后端，否则报
   `no backend DAIs enabled for Playback_1, possibly missing ALSA mixer-based routing`。
3. **HPL/HPR Mux 默认是 `Open`**（这是 2026-10-29 用户报"还是没声音"的直接原因）。
   MT6351 的 DAPM 路径要求 `HPL Mux`/`HPR Mux` 选中一个输入；保存的
   `asound.state` 里是 `Open`，于是 DAPM 不会给 `HPL/HPR Power` 上电，
   外部扬声器放大器也就不会被 `Speaker` 事件打开。
   注意 `LoudSPK Playback` **不是**正确选项：它能让 DAPM 和功放 GPIO 动起来
   （dmesg 能看到 amplifier enable/readback），但在这块板子上**没有声音**。
   正确值是 **`Audio Playback`**，与 NixOS 参考实现
   （`nixos-gemini/nixos/audio-routes.nix`）一致。
4. **S32_LE 录音是"假"的**：ALSA `arecord -f S16_LE` 能录到麦克风，但
   `arecord -f S32_LE` 只有几 LSB 的噪声。PipeWire/ACP 默认协商 S32_LE，
   于是桌面里麦克风看起来完全没声音。修法（`patches/kernel/0028`）：
   AFE 和 ADDA 的 capture DAI 不再声明 S32_LE，只保留 S16_LE/S24_LE；
   PipeWire 现在用 S24_LE 打开 `hw:0,3`。
5. **S32_LE 播放同样坏（2026-10-30 补）**：播放的 S32 被 AFE 的 "8_24"
   memif 模式重新定标，1 kHz 会变成 3/5/7/9 kHz 的一片刺啦声——这就是用户
   报的"扬声器爆音"。修法：`patches/kernel/0029` 让 FE/ADDA 的播放也不再
   声明 S32_LE，PipeWire 协商 S24_LE。详见 `PROGRESS-CN.md` 的
   "扬声器爆音/杂音的真正原因"。

### 已固化的路由

`/var/lib/alsa/asound.state`（`alsa-restore.service` 开机恢复）：

```text
DAC In Mux            Normal Path
ADDA_DL_CH1 DL1_CH1   on            # 播放：DL1 -> ADDA
ADDA_DL_CH2 DL1_CH2   on
HPL Mux               Audio Playback
HPR Mux               Audio Playback
Speaker Switch        on            # 外放功放；jack 插入时机器驱动会自己关掉
Headphone Volume      18,18         # 100 %；100 % 抓取时用这个值
PGA Volume            4,4           # 麦克风 PGA 最大
ADC L/R Mux           Left/Right Preamplifier
PGA L/R Mux           AIN0          # 内置麦克风
```

UCM profile 也已随镜像安装：

```text
/usr/share/alsa/ucm2/conf.d/mt6797-mt6351/mt6797-mt6351.conf
/usr/share/alsa/ucm2/MediaTek/Gemini/{Gemini,HiFi}.conf
```

它把 `Speaker` / `Headphones` / `Mic` 暴露给 PipeWire，并在每次打开
PCM 前用 `cset` 写好 AFE 互连、HPL/HPR mux、ADC/PGA mux。这样
KDE/PipeWire 里会直接出现 "Internal speakers" 和 "Internal microphone"，
不再落到没有 capture 的 `stereo-fallback` 或 `Dummy Output`。
`CapturePCM` 必须写硬件名 `hw:${CardId},3`；UCM 里写自定义 plug PCM
会被 ACP 拒绝，整张卡退回 `off`/`pro-audio`。

### 验证（2026-10-30，两台设备）

用**主机笔记本的麦克风**录 Gemini 自己放的 440 Hz 正弦，做 Goertzel 检测：

| 测试 | 主机麦克风 RMS | 440 Hz 相对 420/460 Hz |
| --- | --- | --- |
| 环境底噪 | 0.119 | 无峰 |
| Gemini B，`Audio Playback`，音量 100 % | 0.45–0.52 | +42 dB / +42 dB |
| Gemini A，`Audio Playback`，音量 100 % | 0.35–0.38 | +34 dB / +41 dB |
| B，`LoudSPK Playback` | 0.147 | 无峰（功放有动作但不出声） |
| B，`Open` | 0.136 | 无峰（功放不动作） |

麦克风用 Gemini 自己的扬声器做声学回环（PipeWire `parecord` + `paplay`）：

```text
B: 1–2 s 窗口 RMS 0.153，440 Hz 能量 5106（420/460 Hz 只有 1.2/3.8）
A: 1–2 s 窗口 RMS 0.305，440 Hz 能量 2786（420/460 Hz 只有 8.3/12.7）
```

两台设备都已刷内核 `#98`（含 `0028`；现在都在 `#99`，见 `PROGRESS-CN.md`），并用 UCM 暴露麦克风。
**注意**：Gemini 还有一路 `Receiver`（听筒/受话器，`RCV Mux` +
`Handset Volume`），它和走 `HPL/HPR → 外放功放` 的扬声器是两条不同的
模拟路径；上面验证的是外放扬声器，不是听筒。

### 工具

```sh
gemini-audio status             # 声卡 + HPL/HPR mux + 音量 + jack 状态
gemini-audio speaker            # 路由到内置扬声器（Speaker 开）
gemini-audio headphone          # 路由到耳机口（外放功放关）
gemini-audio test               # 播 2 秒 440Hz 测试音
gemini-audio record /tmp/a.wav 5
```

### 已知限制

- 只验证了 48 kHz / S16_LE / S24_LE；其它采样率未逐一测试；
- 耳机插拔的 `Headphone Jack` 已接到 UCM（`JackControl`/`JackHWMute`），
  插入时机器驱动会关掉外放功放；但**耳机麦克风**（AIN1）的 UCM 设备暂时
  移除（ACP 会把 `Headset` 当成默认 capture，抢在 `Mic` 前面），内置麦克风
  优先；需要时用 `gemini-audio record` 或手动 `PGA L Mux=AIN1`；
- 通话/蓝牙音频（SCO）未涉及；
- `Handset Volume`（听筒）默认 0，避免误开受话器；需要时用 amixer 调整。


## 5GHz：管制域已修好，但驱动只有接收侧

**已完成**：`cfg80211` 是内核内建的，它在 initcall 阶段（约 1.2 s，rootfs 还没挂载）
就去加载 `regulatory.db`，失败后退回 world 管制域，于是所有 5 GHz 信道都是
`no IR`（不能主动发起）。现在把 `regulatory.db` + `.p7s` 打进 initramfs
（`scripts/40-initramfs.sh`），实测：

```text
[1.175] cfg80211: Loading compiled-in X.509 certificates for regulatory database
$ iw reg get
country CN: DFS-FCC
  (5150 - 5250 @ 80), (N/A, 23), (N/A), NO-OUTDOOR, AUTO-BW
$ iw list | grep 5180
  * 5180.0 MHz [36] (23.0 dBm)          ← 不再是 no IR
```

**未完成**：mt6797-wifi 驱动里 5 GHz 频段是**只读描述**：

```c
/* Receive-only until the TX power policy and data path exist. */
channel->max_power = 0;
```

所以 `iw dev wlan0 scan freq 5180 …` 拿不到任何 5 GHz 报文（只返回 2.4 GHz 缓存结果），
也无法关联 5 GHz AP（实测主机能看到 `BM_WIFI_5G` 的 ch36/56/64，Gemini 侧完全看不见）。
要用 5 GHz 必须补驱动的 TX 功率策略与 5 GHz 数据通路——这是驱动开发任务。

## 热节流：本来就是好的（已实测）

DT 里已有 85 ℃/95 ℃/117 ℃ 三档与 CPU/GPU cooling map，`CONFIG_CPU_FREQ_THERMAL=y`：

```text
cooling_device1..3  type=cpufreq-cpu0/4/8  max_state=15
thermal_zone2 (soc-thermal, step_wise) trips: 85000 passive / 95000 passive / 117000 critical
# echo 8 > cooling_device1/cur_state  → policy0 max_freq 1547000 → 1014000
# echo 0 > …                          → 恢复 1547000
```

## suspend 未实现：已屏蔽系统睡眠路径

内核把 `freeze mem disk` 都列在 `/sys/power/state` 里，但 SPM/时钟/稳压器/唤醒源
所有权并不完整 —— 真去 `mem` 很可能"一睡不醒"（需要长按电源恢复）。所以在镜像和
设备上都把 systemd 的睡眠入口屏蔽掉了：

```text
/etc/systemd/system/{sleep,suspend,hibernate,hybrid-sleep}.target -> /dev/null
$ systemctl is-enabled suspend.target
masked
```

这样 `systemctl suspend`、桌面/脚本里的休眠请求会**干净地失败**，而不是把机器挂死。
合盖/闲置策略因此只能用"关屏/锁屏"，不能用睡眠（见 `docs/` 里电源策略一节）。
等将来 cpuidle/SPM 驱动完成后再解除 mask。

## 电量偶尔突然变 0 %、"电量不足"报警（2026-11-05 定位并修好）

**现象**：B 机上 UPower 的历史文件里，容量每 5 秒在真实值和 0 之间来回跳：

```text
1793812712	83.000	discharging
1793812717	0.000	discharging      <-- 一个采样周期就"空"了
1793812739	83.000	discharging
1793812744	0.000	discharging
…
```

桌面底部电池图标跟着闪、并弹"电量不足"。开机时也一样（`0.000 unknown`）。

**根因不在电池**（换新电池后照样发生），在电量计驱动：

1. MT6351 FGADC 的电流采样是 10 mΩ 分流电阻上的几毫伏，紧挨着两路开关电源。
   `current_now` 实测在真值（几百 mA）附近剧烈跳：同一秒内出现 `-5.3 A`、`-4.9 A`、
   `+2.8 A`（充电器 CC 上限才 2.048 A），约 14 % 的采样超出 ±2.5 A。
2. 模型对**每个**采样做 `OCV = V − I·R` 的负载修正，R 是厂商表的 90–190 mΩ，
   于是一个垃圾采样就能把 OCV 挪 0.6 V（几十个百分点）；采样落进曲线"折叠"区时
   `mt6351_model_ocv()` 返回 -ERANGE。
3. 两条路都会显示 0 %：
   - 采样不可用 → 驱动返回 `-ENODATA` → **UPower 把"读不到容量"渲染成 0 %**
     （实测 `capacity` 报"没有可用的数据"的那几秒，UPower 历史就是 0）；
   - 旧代码里 `if (ocv_valid && !soc && current <= 0) charge = 0;`，
     单个采样把自己算成空电池就直接把整个估算清零。

**修法（patch 0036 + 板级 DTS）**：

- 模型只看 **5 个采样的中位数**（电流、端电压），库仑计每个采样照常积分；
- 给模型的电流按板子物理上限截断（充电 ≤2.5 A、放电 ≥−4 A）；
- 曲线无法反解时**回退到端电压**（宁可贵一点，也不报"未知"）；
- "空"必须**连续两个采样**端电压都在 OCV 表底部 100 mV 以内，且**充电时永不判空**；
- 断点（重启、时钟跳、长时间间隔、计数跳变）重新锚定时**每采样最多变 20 %**，
  不再一步清零；**计数读数为 0 不再当作复位**（重启后计数在 0 附近来回，
  旧逻辑因此每两分钟重新锚定一次，把 82 % 一路拉到 55 %）；
- 单个采样不可用**不再丢弃已发布的估算**（只有从未成功过、或 5 分钟没新采样才报未知）。

**换的是 4000 mAh 的电池，不是原厂 4268 mAh**：模型 Qmax 仍用厂商的 4268 mAh
（板级 DTS 不再覆盖 `mediatek,capacity-model`，让 CHARGE_FULL / CHARGE_FULL_DESIGN /
健康度与上游一致）。代价很小：库仑积分按 4268 折算，一整次放电会高估约 6 %，
快放完时还会先显示 ~6 % 再由 OCV 锚点拉到 0。真要改，就在
`patches/dts/mt6797-gemini-pda-linux-gemini.dts` 的 `&mt6351fgadc` 里加：

```dts
mediatek,capacity-model = <(-10) 4064000>, <0 4041000>, <25 4000000>, <50 3947000>;
mediatek,charge-full-design-microamp-hours = <4000000>;
```

（同时要把 `tools/gemini/test-mt6351-fgadc-model-host.py` 里那条 capacity-model
断言改成同样的数字。）OCV/内阻曲线一律用厂商原表，它们映射的是电压→百分比，
同化学体系的电芯通用。

**现场诊断**（这个调试开关随 0036 一起进来，默认关）：

```sh
echo 1 > /sys/module/mt6351_fgadc/parameters/debug
dmesg | grep 'sample v='        # 每个 5 s 采样的输入与模型输出
# sample v=3864000 i=-2642700 car=-5172 t=380 st=1 => cap=60 chg=2363951uah ocv=4118789 valid=1 err=0
```

`i` 与 `car` 的比例、`ocv` 与端电压的差就是判断"电流标定是否可信"的依据。

**电流标度和库仑计解码都是错的（2026-11-05 已修，`patches/kernel/0037`）**

现场怎么确认的：把充电器的 `constant_charge_current` 设成固定值，再读电量计——
这是唯一不依赖别处猜测的绝对参考（系统负载被抵消掉）：

```sh
D=/sys/class/power_supply/bq25890-charger-0
echo 448000 > $D/constant_charge_current   # 充电器 CC 设 448 mA
cat /sys/class/power_supply/mt6351-fgadc/current_now   # 旧驱动报 4750000（4.75 A！）
echo 2048000 > $D/constant_charge_current  # 设 2048 mA → 旧驱动超 6 A 上限、返回 ENODATA
```

448 mA 被报成 4.75 A，正好 10 倍：驱动里 `MT6351_FGADC_CURRENT_LSB_NA` 写的是
1581220，而它自己的注释和厂商 LK 里的 `UNIT_FGCURRENT` 都是 **158122**（158 µA/计数，
16 位有符号寄存器满量程 ±5.2 A）。多一个 0 让每个读数放大 10 倍，IR 补偿也就被放大
10 倍（0.27 V 而不是 0.027 V），OCV 锚点因此全错，UI 里还会显示 −12 W 这种放电速率。

第二个错误是库仑计：`FG_CAR` 是**一个 35 位累加器**，按厂商寄存器表
（`upmu_hw.h` 的 `MT6351_PMIC_FG_CAR_34_19/18_03/02_00`）分布在 CON1 的 16 位
（位 34:19）、CON2 的 16 位（位 18:3）、CON3 的 3 位（位 2:0），符号在位 34。
旧驱动只取了中间 17 位的一小片（`(con2 >> 11) | ((con1 & 0xfff) << 5)`），
所以 `charge_counter` 每 5 秒只走几十 µAh、"永远对不上电流"，电量只能靠 OCV 锚点跳。

修完之后：同样 CC 设 448 mA 时电流读 0.47 A、设 2048 mA 时读 0.78 A（受输入限流），
库仑计斜率与电流通道在两种电流下都吻合到 7 % 以内（`car_lsb_nah_x100 = 251`，
即 2.51 nAh/计数，台架标定值，不是手册值）。电量现在按库仑计平滑走，不再满屏乱跳。

**电流通道还有一个方向相关的误差（未修死，用边界兜住）**：充电方向对已知的外部
电流（充电器 CC 设定）只偏 5-10 %，但**放电方向偏大 30-50 %**（例：库仑计算出
−0.289 A，`current_now` 给 −0.436 A）。厂商 LK 里那个 `Current_Compensate_Value`
其实一直是 0（局部变量从未赋值），所以不是漏抄了偏置。

电量本身按库仑计积分（库仑计已用充电器 CC 标定过），电流只用于 IR 补偿，所以影响
很小：0.5 A × 127 mΩ ≈ 60 mV ≈ 3 % 电量。真正危险的是"离谱样本"（几安培）把锚点
拉走几百 mV，所以 `0039` 把**补偿量**限制在 150 mV 以内：

```c
#define MT6351_MODEL_MAX_IR_DROP_UV 150000
```

这样即使电流通道给出垃圾值，锚点最多偏 ~3-4 %；`CURRENT_NOW` 的发布值不动。

**留了两个可调参数，方便以后重新标定**：

```sh
cat /sys/module/mt6351_fgadc/parameters/car_lsb_nah_x100   # 库仑计 LSB（0.01 nAh 单位）
echo 1 > /sys/module/mt6351_fgadc/parameters/debug         # 每 5 s 采样日志（dmesg）
```

## 2026-11-13：电量计整条换成 gemini-pda-mainline 的方案

### 为什么换

自研的 `mt6351-fgadc`（本文件上面那些 0036/0037/0039/0044/0046/0050 补丁）在
**重负载**下把 OCV 低估：DT 给的内阻是「新电芯 165 mΩ + 75 mΩ 检流路径」，
而实际电芯（老化后）约 0.4 Ω（上游 0745 的实测值），1.5 A 负载的 IR 压降
0.5–0.6 V 只补回 400 mV 上限；于是满放时读数被压到 2 %。负载一消失（插充电器、
合盖休眠），同一块电池的 OCV 抬高，估算瞬间跳回 83 %。用户实测到的
「2 % → 83 %」就是这个，不是电池坏。

### 现在是什么

上游主线**没有** MT6351 电量计驱动，是 ixoo/gemini-pda-mainline 自己写的
一套，我们整条采用（补丁 0073–0077，快照 origin/main d2f6ab39）：

| 层 | 内容 |
| --- | --- |
| `drivers/iio/adc/mt6359-auxadc.c` | MT6351 AUXADC：`BATADC`（电池电压）+ `BAT_TEMP`（NTC）两个通道 |
| `drivers/power/supply/mt6351-fuel-gauge.c` | 电量估算：FGADC 电流/库仑计 + OCV 表、学满充 Q、学内阻 R、按温度算空点、充满报 100 % |
| DT | `&pmic { auxadc { compatible="mediatek,mt6351-auxadc"; } mt6351-fuel-gauge { io-channels=<&pmic_adc MT6351_AUXADC_BATADC>; monitored-battery=<&gemini_battery>; vdda-supply=<&mt6351_va18_reg>; mediatek,battery-thermal-zone="bq25890-charger-0"; } }` |

power supply 名字从 `mt6351-fgadc` 变成 **`battery`**（`/sys/class/power_supply/battery/`）；
`gemini-battery`、`gemini-fg-log` 已同时认两个名字，旧镜像不会读错。
`gemini-battery-profile` 的 `pack_37` 在新内核里不存在，脚本会提示
「只切了充电终止电压」——档位切换现在等于选充电电压（原厂 4.352 V / 副厂 4.192 V）。

### 三处本机适配（都写进 0077 的注释里）

1. **probe 里补 FGADC 时钟 + 初始化 + 打开 VA18**（`vdda-supply`）。上游假定
   LK 已经把这些配好；本机冷启动时 FGADC 的两路时钟门控是关的，latch 状态位
   永不就绪 → 每次读等满超时（内核日志 `driver failed to report 'capacity': -110`），
   电压通道停在满量程 **5.4 V**。VA18 没开时同样症状（FGADC 模拟前端没供电）。
2. **电流/库仑计方向按充电器状态定**。本机 FGADC 的电流符号**不随充放电翻转**
   （充电也是负的），库仑计充电时也往下走；老驱动 0051 就是这么修的，新驱动
   必须照做。充电器按名字找（`bq25890-charger-0`），**不要**在 DT 里写
   `power-supplies`：那会让 `power_supply_is_system_supplied()` 的层次遍历回调
   到本驱动，嵌套一次 latch 就把芯片卡死（之后全部 -110，只能重载模块/重启）。
3. **读失败自愈**：`mt6351_fg_read()` 遇到 `-ETIMEDOUT` 会重跑一次初始化再读
   （开机第一轮常失败，因为别的驱动会把 `TOP_CKPDN` 的旧值写回去把时钟又关掉）。

### 判据与排错

```bash
cat /sys/class/power_supply/battery/{capacity,voltage_now,current_now,status,temp}
# 正常：capacity 与静置电压对得上；current_now 充电为正、放电为负；temp ≈ 30-40
journalctl -b -k | grep -c "driver failed to report"   # 应为 0
ls /sys/bus/iio/devices/iio:device2/in_*               # batt_temp / bat_adc 两个通道
```

- 电压恒为 **5399835 (5.4 V) + 所有属性 -110** = FGADC 没初始化（时钟/VA18），
  `modprobe -r mt6351-fuel-gauge && modprobe mt6351-fuel-gauge` 可当场救回。
- `temp` 用**充电器**（bq25890）的热区 `bq25890-charger-0`（37 °C 实测合理）；
  MT6351 的 `BAT_TEMP` 在本机读到满量程（raw 4095 → -20 °C），所以
  `battery-thermal` 热区（generic-adc-thermal）已经从 DT 里删掉。
- `charge_full` 会被"学满充"改写（现在 3.969 Ah），健康度 = charge_full / design。
- 官方 3.85 V 电芯用 `gemini-battery-profile stock`（`gemini-config` 的
  「副厂 3.7V 电池」开关 **关**，state.conf 里 `bat37=1`）；副厂 3.7 V 电芯才开。

## 2026-11-16：负载下随机重启 = 电芯内阻已经很大（不是内核、不是限流）

两台机器都能复现：起 6 个 `while :` 死循环，**3 秒内电池电压从 4.27 V 掉到
3.1–3.3 V，然后整机硬复位**（没有 panic、没有 thermal 消息、pstore 只有开机前
8 s 的内容）。只跑相机预览（`gemini-camera`：numpy 约 1.5 核）也一样，
2–3 秒就从 3.84 V 掉到 3.10 V。

已排除的原因：

| 猜想 | 反证 |
| --- | --- |
| 输入限流太小 | `input_current_limit` 1.5 A → 3 A 照样塌；适配器本来就被 BC1.2 判成 SDP（`usb_type=SDP`），只给 500 mA |
| 内核/驱动 bug | `gemini-cpufreq eco`（A72 封在 1.677 GHz）跑 6 核 60 s 不重启（63–88 ℃）；`taskset -c 0-7`（只用 A53）满频 60 s 也不重启 → 峰值电流一上来就塌，砍掉峰值就活 |
| 热保护误动作 | `thermal_zone1` 那套毛刺已由补丁 0114 过滤（见下），且复位前温度只有 41–47 ℃ |

结论：2018 年的原厂电芯内阻约 0.5 Ω（4.27 V 掉到 3.2 V ≈ 1 A 以上负载），
`battery` 的 `health` 属性不存在、`charge_full == charge_full_design`，
所以 sysfs 看不出老化，只能一边加负载一边看 `voltage_now`。
处理：**换电池**；临时手段 `gemini-cpufreq eco`，或者接真正能出 2–3 A 的
充电器（DCP/PD，不要用电脑 USB 口）。

判据：

```bash
# 一边加负载一边看，掉到 3.3 V 以下必然复位
watch -n0.5 cat /sys/class/power_supply/battery/voltage_now
```

### 同一轮修的：soc-thermal 毛刺（补丁 0114）

`soc-thermal` 偶尔给出假样本：空闲连读 40 次都是 69–70 ℃，负载下却夹着
82/87/96/103/112/119/127 ℃ 的单点值。DT 的 critical 是 117 ℃，一次假样本就
`HARDWARE PROTECTION shutdown`。修法在 `mtk_read_temp()` 里做**纯软件**滤波：
最近 4 个样本取中位数 + 上报值每秒最多升 5 ℃（真实升温 1–2 ℃/s），下降直通。

⚠️ 不要在驱动里"重读几次确认"：实测会再次撞上 bank 切换竞态，把 AHB 挂住，
mtk-wdt 31 s 复位（无 panic）。
