# 蓝牙与电量/充电

## 现状（2026-10-27 实测）

| 功能 | 状态 | 证据 |
| --- | --- | --- |
| 充电器 | ✅ 工作 | `/sys/class/power_supply/bq25890-charger-0`（bq25890 内建驱动，i2c0 @0x6b，DT `ti,bq25896`），online=1 / Full / 4.284 V / 37 ℃ |
| 电量计 | ✅ 工作 | `/sys/class/power_supply/mt6351-fgadc`（MT6351 FGADC + `simple-battery` OCV 表），capacity / voltage_now / voltage_ocv / current_now / temp |
| 蓝牙 | ⚠️ 可用但默认关闭 | 驱动 `hci_mt6797`（CONSYS BT 端点）+ `btmtk` 都是模块；cmdline 的 `module_blacklist=hci_mt6797,btmtk` 会让内核**拒绝加载**（EPERM），这是为规避历史"开机卡在蓝牙初始化" |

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
- 想验证放电数据：拔掉 USB，`gemini-battery --watch 60` 记录容量/电压曲线。

## 蓝牙

蓝牙默认不加载，原因：`hci0` 一旦被"上电"，驱动会跑厂商初始化（WMT BT function-on、
BD address 校验、`bt_set_radio`、`bt_set_tx_pwr_offset`），这一步在过去会卡住整机。
现在把它挪出启动路径：

1. `/etc/modprobe.d/gemini-bluetooth.conf` 里 `blacklist hci_mt6797` / `blacklist btmtk`
   → udev 不会按 DT modalias 自动加载；
2. 需要时手动：`gemini-bt load`（显式 modprobe，blacklist 只拦 alias 自动加载）；
3. `gemini-bt status` 看 hci0/地址/最近日志，`gemini-bt unload` 卸载。

要真正使用（配对键鼠/耳机）还需要 BlueZ：

```sh
pacman -S --needed bluez bluez-utils
systemctl enable --now bluetooth
bluetoothctl          # power on / agent on / scan on / pair ...
```

### 需要 p22-bt 镜像

默认镜像的 cmdline 仍带 `module_blacklist=hci_mt6797,btmtk`（内核级拒绝，运行时无法绕过），
所以要让蓝牙驱动能加载，必须刷一个去掉了该参数的 p22：

```text
out-gemini/p22-bt/gemini-archlinux-p22.img
```

它只删掉 `module_blacklist=...`，`modprobe.blacklist=...` 保留，因此**开机不会自动加载**蓝牙，
风险仍然可控：刷完先 `gemini-bt load` 观察 `dmesg`，确认没有卡死再启用 bluez。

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
等于全程满频，费电又发热）。手动操作：

```sh
gemini-cpufreq                 # 查看各策略的 governor / 当前频率 / 上下限
gemini-cpufreq set powersave   # ondemand|powersave|performance|schedutil
gemini-cpufreq max 1000000     # 限制最大频率（kHz）
```

## 时间同步

`systemd-timesyncd` 在常用的 AP 上一直 `Timed out waiting for reply`（该网络丢弃
出站 UDP/123）。新增 `gemini-time-sync.service`：用 HTTP `Date:` 头兜底设置系统时间
（并用 `hwclock --systohc` 写 RTC），实测把 8 天的偏差一次纠正。`timesyncd` 配置里
仍保留 `ntp.aliyun.com` 等服务器，换到允许 NTP 的网络时会优先用 NTP。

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
