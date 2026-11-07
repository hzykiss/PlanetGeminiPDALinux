# gemini-config：Gemini PDA 的 raspi-config 式设置工具

`gemini-config` 是仿 `raspi-config` 写的开关管理工具：**whiptail 全屏 TUI**，
一个开关对应一对 `do_<feature>` / `get_<feature>` 函数，主菜单标题栏实时显示
当前状态，最后一步「完成」在需要重启时会询问是否重启。每个镜像都自带
（rootfs overlay + 内核 patch），不依赖网络。

```text
sudo gemini-config
```

```text
┌──────────┤ Gemini PDA 设置  SSH[*] BT[*] TIME[*] ALS[ ] ACC[ ] ├──────────┐
│                 1 系统服务   SSH / 蓝牙 / WiFi / 校时 / 音频唤醒         │
│                 2 硬件开关   环境光 / 加速度计 / 大核 / CPU / GPU        │
│                 3 当前状态   列出全部开关与重启提示                      │
│                 4 系统信息   内核 / 电池 / 网络                          │
│                 5 恢复默认                                               │
│                 6 编译并发数   当前 4 路（1-10，编 C++ 建议 2）
7 合盖省电   背光/GPU/大核/关 WiFi/停蓝牙[*]          │
│                 0 <完成>                                                 │
└──────────────────────────────────────────────────────────────────────────┘
```


### 编译并发数（1-10，默认 4）

一个数值项，不是 0/1 开关：主菜单 **6** 进去选 1-10 路，回车即生效（不用重启）。

一次设置同时管三处，所以 `makepkg`/`yay`、`cmake --build`、`cargo` 都受约束：

| 写入位置 | 内容 | 谁读 |
| --- | --- | --- |
| `/etc/makepkg.conf` | `MAKEFLAGS="-jN"` | GNU make（makepkg/yay 的全部构建） |
| `/etc/environment.d/50-gemini-build.conf` | `MAKEFLAGS=-jN`、`CMAKE_BUILD_PARALLEL_LEVEL=N`、`CARGO_BUILD_JOBS=N` | systemd 用户会话 |
| `/etc/profile.d/99-gemini-build-limits.sh` | 同上，`export` 形式 | 登录 shell（ssh / tty1 / Konsole） |

为什么需要它：Gemini 是 **10 核但只有 3.6 GB 内存**，`makepkg.conf` 里
`#MAKEFLAGS="-j2"` 默认是注释掉的 → 等于 `-j10`；编 C++（Qt 系，比如 wiliwili）
时链接阶段单进程就要几百 MB，十路并行直接触发内核 OOM，编译器被杀，用户看到的是
**"编译卡死"**。`-j10` 峰值约 5 GB，`-j2` 约 1.2 GB。

> 默认给的是 **4**（用户指定）。3.6 GB 内存下编 C++/Qt 建议 **2**：
> 4 路编小包更快，但大包（Qt 系）链接阶段仍可能被 OOM 杀掉——真卡死就调成 2。

```bash
gemini-config nonint do_jobs 2      # 设 2 路（1-10）
gemini-config nonint do_jobs default  # 回到默认（4）
gemini-config nonint get_jobs        # 打印当前值
gemini-config status | grep 编译并发  # 状态表里也有一行
grep ^MAKEFLAGS /etc/makepkg.conf    # 落地结果
```

开机由 `gemini-config-apply.service` 按 `/etc/gemini-config/state.conf` 的
`jobs=N` 再写一遍（幂等），所以手工改 `makepkg.conf` 也不会在下次开机后
和 TUI 里显示的值不一致。

注意：这些只是**默认值**——PKGBUILD 里显式写 `make -j8` / `cmake --build --parallel 8`
/ `ninja -j8` 时命令行优先；`ninja` 本身没有"并发数"环境变量（`NINJAFLAGS` 实测无效），
它只认 `-j`，通过 `cmake --build` 驱动时由 `CMAKE_BUILD_PARALLEL_LEVEL` 转交。

### lidpower：合盖省电（默认开）

合盖时把背光写成 0、CPU 切到 `gemini-cpufreq eco`；开盖恢复原亮度与全频段。
之所以自己做而不是用 PowerDevil/logind：这块板 mtk-drm 的 DSI 不响应 DPMS（关屏无效、
背光不灭），而 logind 的 `HandleLidSwitch` 只能选内建动作、sleep target 又已 mask。

```bash
gemini-config nonint do_lidpower 0    # 开（默认）
gemini-config nonint do_lidpower 1    # 关（会先把亮度恢复再停服务）
gemini-config nonint get_lidpower     # 查询
```

实现：`gemini-lid-watch`（python，读 `SW_LID`，板上是 `gpio-keys`）→
`gemini-lid-power closed|opened`。安全网见 `/etc/gemini/lid-power.conf` 的
`MAX_DARK_SEC`（默认 900 秒）：每次合盖都会 arm 一个 systemd 定时器，到点无条件点亮，
人不在家也不会卡在黑屏；任何时候 `sudo gemini-lid-power opened` 都能救回来。
自动接管的 logind 行为：`/etc/systemd/logind.conf.d/50-gemini-lid.conf` 把
`HandleLidSwitch*` 设成 `ignore`。

### touchpad：触摸屏当相对指针（触摸板模式）

```
开（默认）= 相对模式：用上游 TouchpadEmulator，触摸屏当触摸板
            单指拖动           = 移动光标
            单指轻点           = 左键单击
            单指按住 1 s       = 开始拖拽（左键保持按下）
            按住一指再点第二指 = 右键单击
            双指滑动           = 滚轮

关        = 绝对模式：点哪指哪（普通触摸屏）
```

实现用的是开源项目 [CalcProgrammer1/TouchpadEmulator](https://github.com/CalcProgrammer1/TouchpadEmulator)
（GPL-2.0-or-later，单个 C 文件）：它用 `EVIOCGRAB` 抓住触摸屏，通过 `/dev/uinput`
建一个虚拟鼠标。构建脚本 `scripts/66-touchpad-emulator.sh` 在 arm64 Kali 容器里
编译（提交钉在 `aa6a487`），装到镜像的 `/usr/bin/TouchpadEmulator`；
`gemini-touchpad.service` 用 `ExecCondition` 读 `/etc/gemini/touch-mode`，
只有选「相对模式」时才启动，绝对模式下服务根本不跑、设备原样交给合成器。

开关：

```bash
gemini-config nonint do_touchpad 0   # 开（相对模式）
gemini-config nonint do_touchpad 1   # 关（回到绝对）
gemini-config nonint get_touchpad    # 查询
cat /etc/gemini/touch-mode           # rel | abs
systemctl status gemini-touchpad     # 看是否在跑
```

依赖：

| 依赖 | 说明 |
| --- | --- |
| 内核 `CONFIG_INPUT_UINPUT=m` | 虚拟鼠标需要 `/dev/uinput`（fragment 已开，`uinput.ko` 随镜像走） |
| `/etc/modules-load.d/uinput.conf` | 开机加载 uinput（项目自带，构建时装） |
| `libdbus-glib-1-2` | 程序链接了 dbus-glib（构建时 apt 装进 rootfs） |

启动参数（在 `gemini-touchpad.service` 里，可按需改）：

```
--no-buttons      不抢音量键（本机音量由 amixer 处理）
--no-slider       本机没有 alert slider
--no-keyboard     不接 Phosh 的屏幕键盘
--rotation-override 270  面板物理竖屏、合成器转了 90°；实测 90 会让上下左右都反，
                         用 270 才对
```

要改旋转/自定义参数：`systemctl edit gemini-touchpad` 覆盖 `ExecStart=`。

## 操作方式（2026-11-04 改）

按键分工跟 raspi-config 反过来一半，为的是**不会误触**：

| 键 | 作用 |
| --- | --- |
| **空格** | 在当前开关上切换 开/关（`--checklist` 的原生行为，改完还没生效） |
| **回车** | 提交这次改动 → 弹「确认修改」窗口，回车 = 应用，Esc = 放弃并回到列表 |
| **↑ ↓** | 在开关之间移动 |
| **Esc** | 取消并返回上一层：开关列表 → 主菜单，主菜单 → 退出（有需要重启的开关时会先问） |

实现上把分组页从 `--menu` 换成了 `--checklist`（`--separate-output`，每行一个 tag），
回车后先算出"改了哪几个"，只有一个「确认修改」窗口，列清楚 `SSH：开 → 关`，
不再每切一个开关就弹一次窗。应用完若有开关需要重启，再弹一次「需要重启」；
所有立即生效的开关则直接回到列表（标题栏状态已经变了）。

## 界面细节（2026-11-01 调整）

- **开关标识右对齐**：分组菜单里 `[ ]` / `[*]` 现在贴在列表右边缘。newt 给 tag 列
  `max(tag)+2` 个字符单元，剩下的才是 item 文本宽度，所以 `do_group` 先把名称按
  **显示宽度**（CJK 记 2 列：`chars + (bytes-chars)/2`）补齐到 `itemw-4`，再把标识放上去。
- **状态框分行**：`status_rows()` 生成固定三列（id 12 / 简称 24 / 状态右对齐），
  每个开关一行；需要重启的提示统一挪到表尾，不再把每行撑到自动换行。
  TUI 的「当前状态」和命令行 `gemini-config status` 用的是同一份表格。
- 修掉一个旧 bug：分组菜单标题显示成第一个 tag（比如 "ssh"）而不是组名（"系统服务"），
  原因是 `set --` 覆盖了位置参数；现在先把标题存进 `gt_title`。

## 哪些开关会出现（按硬件/镜像自动裁剪）

`gemini-config` 启动时会探测，**不会显示做不到的开关**：

| 开关 | 条件 | 说明 |
| --- | --- | --- |
| `wifips` | `iw dev wlan0 get power_save` 有输出 | mt6797-wifi 驱动返回 `Operation not supported (-95)` 时自动隐藏 |
| `touchpad` | `/usr/bin/TouchpadEmulator` 存在 | 所有镜像都装（`scripts/66` 编 Kali、`60-rootfs-inner.sh` 编 Arch），缺了才隐藏；**默认开** |

其余 10 个（ssh / bt / wifi / time / als / accel / a72 / cpu / gpu / audioawake）在所有镜像里都有；
装了 TouchpadEmulator 的镜像再加一个 `touchpad`（默认开）。

## 开关一览

| id | 项目 | 默认 | 实现 | 生效时机 |
| --- | --- | --- | --- | --- |
| `ssh` | SSH 服务器（sshd） | 开 | `systemctl enable/disable --now sshd` | 立即（关闭会断开当前 SSH） |
| `bt` | 蓝牙控制器 | 开 | `gemini-bt load` / `gemini-bt unload` | 立即 |
| `wifi` | WiFi 无线电 | 开 | `nmcli radio wifi on/off` | 立即 |
| `wifips` | WiFi 省电 | 关 | `gemini-wifi-power on/off` | 立即 |
| `time` | 自动校时（HTTP/NTP） | 开 | `systemctl enable/disable --now gemini-time-sync.timer` + 立刻校一次 | 立即 |
| `als` | 环境光传感器 STK3310 | 关 | i2c 驱动 `bind`/`unbind`（`stk3310`） | **重启后生效** |
| `accel` | 加速度计/陀螺仪 BMI160 | 关 | i2c 驱动 `bind`/`unbind`（`bmi160_i2c`） | **重启后生效** |
| `a72` | Cortex-A72 大核（cpu8/9） | 开 | `gemini-a72-online` / 写 `cpu*/online` | 立即 |
| `cpu` | CPU 全频段（A72 到 2.587 GHz） | 开 | `gemini-cpufreq full/eco`（写各 policy 的 `scaling_max_freq`） | 立即 |
| `gpu` | GPU 高频（238–442.5 MHz） | 开 | `gemini-gpu-freq boost/stock`（写 devfreq `min_freq`/`max_freq`） | 立即 |
| `audioawake` | 音频保持唤醒 | 开 | 装/删 WirePlumber `51-gemini-no-suspend.conf` | **重新登录桌面（或重启）** |
| `touchpad` | 触摸屏当相对指针（触摸板模式） | 开 | 写 `/etc/gemini/touch-mode`（`rel`/`abs`）+ 重启 `gemini-touchpad.service` | 立即 |

### cpu：CPU 全频段（默认开）

CPU 这边**没有** GPU 那种白名单门槛：三簇各自都暴露完整 16 档（A53 小核
221–1547 MHz、A53 大核 325–2002 MHz、A72 338–2587 MHz），`soc-thermal` 的降频门限是
85 °C，实测满载 cpu8/9 能稳定跑 2587 MHz、芯片约 46 °C，所以开关管的是**上限/省电**：

- 开（默认）：三簇都用完整频段，`schedutil` 按负载调（空闲照样掉到 221/325/338 MHz）。
- 关：把每簇的 `scaling_max_freq` 压到**该簇中位档**——A72 1.677 GHz、A53 大核
  1.352 GHz、A53 小核 1.014 GHz——发热和峰值功耗下降，峰值性能相应下降。
- 手动：`gemini-cpufreq status|full|eco|perf`（`perf` = `performance` 调速器，钉最高频，
  很热，只适合短测）；`gemini-cpufreq max KHZ` 直接给死上限；`gemini-cpufreq set GOV` 换调速器。
- 开机由 `gemini-cpufreq.timer`（boot+45 s）拉起 `gemini-cpufreq.service`，按 `state.conf` 应用
  （要等 A72 的 policy8 出现；放进开机事务会拖慢开机，见 docs/BT-BATTERY-CN.md），
  `cpufreq-dt-order.service` 只负责 `modprobe cpufreq_dt` 并把调速器切成 `schedutil`，不动上限。

### gpu：GPU 高频档（默认开）

Mali-T880 在这块板子上只有两档以上可用的前提是 **boot 镜像带高频 OPP**：DTB 里要有
`opp-365000000-hw9` / `opp-442500000-hw9`，同时 `drivers/pmdomain/mediatek/mtk-scpsys.c`
的 `scpsys_gpuldo_validate_dt()` 白名单要有对应条目（`patches/kernel/0038`）。老 boot 镜像
只暴露 238 MHz，此时开关打开也不会变快，`gemini-gpu-freq boost` 会直接提示"只有一档"。

- 开（默认）：`max_freq` = 最高可用频率（442.5 MHz），`min_freq` = 238 MHz，调速器仍是
  `simple_ondemand` → 空闲时仍然跑 238 MHz，**不增加待机功耗/发热**。
- 关：`min_freq = max_freq = 238 MHz`，省电降温，但桌面掉帧明显（实测超 25 ms 的帧
  4.6% → 8.4%）。
- 状态：`gemini-gpu-freq status`（可用/当前/最小/最大/调速）；开机由
  `gemini-gpu-freq.service` 按 `state.conf` 应用，改完立刻生效。

**需要重启的开关**：切换后弹窗会写「需要重启」，并在选择「完成」时询问
是否立刻重启（和 raspi-config 一样）。命令行方式会在 stderr 打印同样的提示。

为什么两个传感器默认关闭：`iio-sensor-proxy` 会把加速度计交给 KWin，而这块
硬件的 `tabletModeEngaged` 恒为真，KWin 就会跟着设备姿态转屏（两台设备的
LCM 批次还各不相同）；环境光则没有消费者（亮度是手动 PWM）。以前这两个节点
在设备树里被直接 `status = "disabled"`（patch 0018/0019），那样**无法在运行时
再打开**，所以 patch 0031 把它们留在设备树里，改由 gemini-config 在开机时
按需 unbind。

### 自动校时（`time`）

这块板子的 RTC（PMIC 里的）没有备用电池，冷启动后时间可能差好几个月，而常用
AP 又会丢弃出网 UDP/123，`systemd-timesyncd` 永远超时 —— apt/pacman 于是报
`Not live until ...`、证书也不合法。`gemini-time-sync` 就是为这个写的：

| 顺序 | 来源 | 说明 |
| --- | --- | --- |
| ① | 状态文件 + 单调时钟 | `/var/lib/gemini/timesync.state` 记着"上次校时的时间 + 当时的 uptime"；没网时按 `上次时间 + 之后运行时长` 恢复，不会停在几个月前 |
| ② | HTTP `Date:` 头 | 只要能开网页就能对时（`/dev/tcp` 直连 80，不依赖 curl/wget），依次问 `www.baidu.com`、`www.taobao.com`、`www.archlinux.org`、`example.com`、`time.cloudflare.com`，两个源相差 ≤3 s 才采信 |
| ③ | NTP | ②全失败时才顺手 `timedatectl set-ntp true`，不等结果 |

驱动方式：`gemini-time-sync.timer`（`OnBootSec=20s`、`OnUnitInactiveSec=5min`；开机那次没网
只告警不算失败，避免系统显示 degraded）
跑 `gemini-time-sync.service` → `/usr/local/bin/gemini-time-sync --boot`。
脚本自己节流成 **6 小时**一次真正的网络查询，所以 15 分钟一次的 timer 几乎不花钱。

```bash
gemini-time-sync                # 校时（受 6 小时节流）
sudo gemini-time-sync --force   # 立刻校
gemini-time-sync --status       # 看状态：当前时间/RTC/上次校时/单调推算/定时器
gemini-time-sync --check        # 联网比对一次，只报告偏差
gemini-time-sync --dry-run      # 只打印将要做什么（不改时钟）
```

## 状态持久化

- 状态文件：`/etc/gemini-config/state.conf`（`<id>=0|1`，0=开、1=关，兼容 `on/off`）。
- 开机由 `gemini-config-apply.service`（oneshot，`Before=graphical.target`）
  调用 `gemini-config apply` 重新应用——所以传感器开关在桌面启动前就生效，
  KWin 不会先看到加速度计再被改掉。

## 非交互接口（脚本友好，等同 raspi-config nonint）

```bash
sudo gemini-config nonint do_ssh 0      # 0 = 开, 1 = 关
     gemini-config nonint get_ssh       # 退出码 0 = 开, 1 = 关
sudo gemini-config nonint do_accel 0

gemini-config list                      # id / 名称 / 当前状态
gemini-config status                    # 含「重启后生效」说明
gemini-config info                      # 型号/内核/传感器/CPU/电池/网络
sudo gemini-config set ssh off          # 等价于 nonint do_ssh 1
sudo gemini-config apply                # 重新应用已保存的状态
```

## 实现要点

- 纯 POSIX `sh` + `whiptail`（`libnewt`，已加入基础包列表），无 Python 依赖。
- 屏幕尺寸用 `tput` 自适应；ssh 会话里 `LANG` 往往是空的，脚本会自动切到
  `C.UTF-8`，否则 whiptail 画不出中文（只剩 ASCII）。
- 传感器用 i2c client 的 `of_node/compatible` 匹配（`bosch,bmi160`、
  `sensortek,stk3310`），不依赖 DT 节点名；`bind`/`unbind` 后检查 `/sys` 里
  `driver` 链接确认成功。
- 关闭 SSH 前会二次确认（会断开当前连接）。

## 落点

```
rootfs/overlay-linux-gemini/usr/local/bin/gemini-config
rootfs/overlay-linux-gemini/usr/share/gemini-config/51-gemini-no-suspend.conf
rootfs/overlay-linux-gemini/etc/gemini-config/state.conf
rootfs/overlay-linux-gemini/etc/systemd/system/gemini-config-apply.service
rootfs/overlay-linux-gemini/etc/systemd/system/multi-user.target.wants/gemini-config-apply.service
patches/kernel/0031-dts-keep-sensors-enabled-for-userspace.patch
scripts/60-rootfs-inner.sh            # +libnewt（whiptail）
```

整套东西在 rootfs overlay 里，所以**任何用本工程编出来的镜像都自带**
（`make rootfs-gemini` / SP Flash 包 / SD 卡镜像都一样）。

## 合盖省电（主菜单 7，2026-11-07 加）

这台机器**没有真 suspend**：内核没有 cpuidle 状态，SPM/SODI 没移植，
`echo mem > /sys/power/state` 会把机器挂死（vendor PSCI 的 `0x0010000` 直接卡在 BL31）。
所以合盖省电只能是"把能停的停掉"，五个开关（`0` = 开/执行，`1` = 不执行）：

| 开关 id | 名称 | 默认 | 合盖时做什么 |
|---|---|---|---|
| `lidpower` | 合盖省电（总开关） | 开 | 背光归 0 + CPU 走 `gemini-cpufreq eco`；每次合盖 arm 一个救生定时器 |
| `lidgpu` | 合盖时 GPU 降到最低档 | 开 | GPU 钉 238 MHz（空闲时 `simple_ondemand` 会停在 442.5 MHz）；开盖按进入前的 min/max/调速器还原 |
| `lidwifi` | 合盖时关 WiFi | 开 | `nmcli radio wifi off`，开盖自动开回来 |
| `lidbt` | 合盖时停蓝牙 | 开 | `systemctl stop bluetooth`，开盖启回来（蓝牙键鼠重连 1-2 秒） |
| `lidcpuoff` | 合盖时把 A72 大核下线 | 开 | 关时只把 policy8 压到最低 OPP 338 MHz；开=把 cpu8/9 直接 offline |

- 前四个值写在 `/etc/gemini/lid-power.conf`（`LID_GPU_PARK` / `LID_WIFI` / `LID_BT` /
  `LID_CPU_PARK=offline|cap`），`gemini-config` 只是**写这个文件**的界面；
  `state.conf` 里存同样的五个 0/1 供开机 `gemini-config-apply` 重放。
- ⚠️ `lidwifi` 默认开 = **合盖后 ssh / RDP 都连不上**（15 分钟救生定时器到点会自动开回来）。
  要合盖后仍能远程，把这一项关掉。
- 手工恢复任何时候都可以：`sudo gemini-lid-power opened`。
- 实测顺序（A 机，`gemini-lid-power test 40`）：合盖 → 亮度 0、cpu8/9 offline（在线核 0-7）、
  WiFi disabled / wlan0 down、bluetooth inactive、GPU 238 MHz；开盖 → 亮度回 1023、
  在线核 0-9、wlan0 up、bluetooth active。
- **没有"断电"**：`/sys/kernel/debug/clk/clk_summary` 里 DSI/OVL/RDMA 那 14 个显示管线时钟
  在合盖期间仍是 enable_cnt=1（325 MHz），pm_genpd 的域也还是 on。真要断电得上 SPM + suspend。
