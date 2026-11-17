# s2idle 休眠（合盖真睡）—— 2026-11-09 打通

## 一句话

这台机器**只支持 s2idle（`freeze`）**，不支持 vendor 那种深睡（`mem`，会挂死在
BL31 的 `0x0010000`）。s2idle 实测可进可出：45 s、180 s 两次，RTC 准点叫醒，
WiFi / DRM / 键盘 / 音频 / eMMC / 摄像头 / FM / GNSS 全部存活。

工具：`/usr/local/bin/gemini-suspend`（`status|check|enter [秒]|test [秒]|verify|guard`），
配置 `/etc/gemini/suspend.conf`，开机守卫 `gemini-suspend-guard.service`。

## 三层"挂死自恢复"（机器可能无人值守，这是重点）

| 层 | 机制 | 实测 |
| --- | --- | --- |
| 1 | **RTC 唤醒**：进 s2idle 前把 `rtc0/wakealarm` 设到 +N 秒 | 设 +45 / +180，分别准点 45 s / 180 s 醒（`uptime` 差与 RTC 秒完全对上） |
| 2 | **硬件看门狗**：mtk-wdt 31 s、`nowayout`，内核 keepalive 在 s2idle 里仍然跑 | 故意"占用 /dev/watchdog 不喂狗"→ 31 s 后整机复位、自动重启、WiFi 回来（`uptime` 归零、`failed=0`）；睡 180 s 期间也没被误复位 |
| 3 | **软件兜底**：醒后 `SUSPEND_BAIL_SEC`（默认 240 s，单调钟只算清醒时间）没取消就 `systemctl reboot` | 每次休眠都会排，正常醒来立刻取消（日志可见"兜底已取消"） |
| 4 | **开机守卫**：`gemini-suspend-guard` 看 `/var/lib/gemini/suspend.state` 里有没有未收尾的 `begin` | 伪造一条 `begin` → 开机报 `died`、把上一轮内核日志尾部存进 `/var/log/gemini-suspend.log`，并把 `/etc/gemini/lid-power.conf` 的 `LID_SUSPEND` 自动改成 0（防反复挂死） |

> 第 2 层为什么可靠：s2idle 下内核还在跑（不是断电），keepalive 线程继续喂狗；
> 一旦内核真卡死（比如 resume 里死循环），喂狗停止 → 31 s 后硬件复位 → 机器自己回到能 ssh 的状态。

## 已踩的坑

1. **`mtu3` 会拒绝休眠**：USB 线插着、对面主机不睡时，MTU3 的 IP 进不了 sleep，
   内核日志 `mtu3 11271000.usb: ip sleep failed!!!` → `platform_pm_suspend` 返回
   `-EBUSY`，`echo freeze` 直接失败。绕过：睡之前 unbind `11271000.usb`，醒后 bind 回来
   （`SUSPEND_UNBIND_MTU3=1`，默认开）。代价：**RNDIS 网卡（usb0）要重启才彻底恢复**，
   WiFi 不受影响。
2. **这台 RTC 清告警只认写 0**：`echo "" > wakealarm` 被忽略 → 残留告警时再 arm 会
   `EBUSY`（"设备或资源忙"），休眠被安全逻辑拒绝。`gemini-suspend` 已改成写 `0`。
3. **`pm_test=devices` 不是"安全的中间测试"**：它会真的走一遍设备挂起/恢复，
   这次就把 WiFi 弄进了 `HIF fault → WLAN restart`。要试就直连真 s2idle（有 RTC 保险）。
4. **醒后 WiFi 要几十秒重连**：180 s 那次醒来 `wlan0 DOWN`，约 40–60 s 后自己拿回
   192.168.88.137；期间内核刷了 30 多条 `mt6797-wifi: terminal TX queue …`（驱动自愈）。
   要更快得做 ixoo 的 wifi 断连/重连补丁（0628–0638 那批），未移植。

## 合盖集成（2026-11-12 起默认开）

`/etc/gemini/lid-power.conf` 里 `LID_SUSPEND=1`（默认）时：合盖 → 锁键盘 → 背光 0 →
`gemini-suspend enter <MAX_DARK_SEC>`；开盖由 `gpio-keys`（SW_LID，`wakeup=enabled`）唤醒，
然后走恢复流程（亮度 / 键盘 1.2 s 延迟解锁 / WiFi 自愈）。

自动保护：
- 合盖**不动 WiFi/蓝牙/GPU/大核**（这些"深省电"动作 2026-11-12 已从代码里删掉）；
- 上次休眠异常退出后，开机守卫会把 `LID_SUSPEND` 改回 0。

端到端实测（2026-11-09，`gemini-lid-power test 40`）：亮度 1023→0、GPU 钉 238 MHz、
cpu8/9 下线、键盘 unbind、进 s2idle、40 s 后 RTC 叫醒、开盖流程把 GPU/大核/键盘全部恢复。

## 待现场验证（人回来按这个顺序做，约 20 分钟）

> 现在**开关默认是关的**（`LID_SUSPEND=0`），下面全部是"打开之前/之后"的手工确认。
> 任何一步出问题都能自己恢复：`gemini-suspend bail-cancel` 取消兜底重启、
> `gemini-lid-power opened` 手工点亮、重启后 `gemini-suspend guard` 会把开关自动关掉。

### 1. 物理唤醒（最关键，5 分钟）

```sh
sudo gemini-suspend test 30      # 30 s 后 RTC 自动叫醒，先确认这条路没问题
sudo sed -i 's/^LID_SUSPEND=.*/LID_SUSPEND=1/' /etc/gemini/lid-power.conf
```
然后**真的合上盖子**，等 10 s 再打开。期望：合盖瞬间屏幕灭、风扇/温度降下来；
开盖立刻亮屏、锁屏没有、桌面还在（`gemini-lid-power status` 里 GPU/大核都恢复）。
判据（回来后在设备上跑）：
```sh
journalctl -b -t gemini-lid-power -t gemini-suspend --no-pager | tail -20
cat /var/lib/gemini/suspend.state     # 应该是 ok …（不是 begin / died）
```
如果开盖没醒：长按电源键 11 s 硬断电重启，开机后看 `gemini-suspend status` 与
`/var/log/gemini-suspend.log`（守卫会把 `LID_SUSPEND` 改回 0 并记下上轮内核日志尾部）。

### 2. 电池续航（10 分钟 + 放着不管）

只能拔掉充电器量：`upower -d | grep -E "percentage|time to empty"`、或直接看 1 h 掉多少 %。
对照：现在合盖只做深省电时能省多少、真休眠能省多少。**充电时量电流没有意义**（CV 阶段电流会掉到 0）。
建议先量「合盖深省电 1 h」再量「合盖真休眠 1 h」，两次都从满电或同一电量开始。

### 3. 长时间休眠后的重连（顺手）

合盖放 1 h 后开盖，看：
```sh
ip -4 -br addr show wlan0            # 40-60 s 内应该回到 192.168.88.137
sudo gemini-suspend verify           # 全绿
bluetoothctl show | head -3          # 蓝牙适配器还在（合盖时没关，应该秒回）
```

### 4. 已知还没做（不是 bug，别重复踩）

- 醒后 WiFi 要 40–60 s 重连（驱动自愈，期间内核刷 `terminal TX queue …`）——
  要更快得移植 ixoo 的 wifi 断连/重连补丁（0628–0638），代价是新的补丁面。
- RNDIS（usb0）在用过「解绑 mtu3」这条路径后**要重启才恢复**，只影响 USB 线备用通道。
- 充电器插着时 mtu3 会拒绝休眠，靠 `SUSPEND_UNBIND_MTU3=1` 绕过；拔线时同样走这条路（无害）。

## 「合盖省电」（深省电）已整套删除（2026-11-12）

真休眠能用了以后，"合盖时把 GPU 钉 238 MHz / 把 A72 下线 / 断 WiFi / 停蓝牙"这套
**深省电就没有存在意义**了：s2idle 把 SoC 整个停掉，比它们省得多，而且醒来还要再恢复一遍；
更糟的是断 WiFi 的拆链动作会让驱动重下固件、偶发 `-108` 把网卡弄丢（只能冷启动）。

所以 2026-11-12 从 `gemini-lid-power` 里删掉了 `deep_on/deep_off/cpu_mode/min_opp` 和
`ECO / LID_DEEP / LID_GPU_PARK / LID_CPU_PARK / LID_WIFI / LID_BT / LID_RADIO /
LID_WIFI_DISCONNECT` 这些键，`gemini-config` 的「6 合盖设置」组也只剩两项：
`lidsuspend`（真休眠，默认开）/ `lidkbd`（合盖锁键盘，默认开）——
原来的 `lidpower` 总开关也删了（它只是 `systemctl enable|disable gemini-lid-power`，
直接停服务更清楚）。

现在的逻辑只有一条：

```
合盖 → 锁键盘 → 背光 0 →（默认）s2idle 循环（RTC 叫醒、等 WiFi 自愈、绝对截止兜底）
        └─ 真休眠关闭 / 睡不住 / 等待超时 → 黑屏待机（什么都不关，等开盖或救生定时器）
```

> 下面各节里出现的 `deep_on` / `退回深省电` / `LID_WIFI` / `LID_GPU_PARK` 等，
> 都是 2026-11-12 之前的历史记录，代码已经没有了。

## 合盖休眠后 Wi-Fi 网卡消失 / 开盖冒出一串字符（2026-11-11 用户报，已修）

### 1. 网卡消失：不是"没连上"，是 netdev 被摘掉了

判定方法（下次直接照抄）：

```bash
ip -br link | grep -E "wlan|rax"          # 没有 wlan0
cat /sys/bus/platform/devices/180f0000.wifi/net/*   # 空
nmcli device status                        # 连 Wi-Fi 设备都不列
journalctl -k -b | grep -iE "consys|mt6797-wifi|HIF|terminal TX"
```

`nmcli radio wifi on` 救不回来，因为它只管 NM 自己的开关，不会重建内核设备。

机理：WiFi/BT/GNSS/FM 共用 CONSYS（mt6797-consys 模块）。s2idle 返回时 CONSYS
偶尔恢复不过来，`mt6797-wifi` 连续 HIF 报错后走 `radio_fence()` 把 netdev 注销；
平台设备（`180f0000.wifi`）还在但不会自动 re-probe，于是整场都没有网卡。
以前开盖路径只做"亮度/频率/键盘"，没有任何人管 WiFi（`deep_off` 里的
`nmcli radio wifi on` 只对"深省电把 radio 关了"有效，对 netdev 消失无效）。

**真凶（2026-11-12 在 B 上挖到底）**：合盖省电里原来用的是
`nmcli radio wifi off`（= rfkill block）。开盖 `nmcli radio wifi on` 时驱动要**重新下载
WLAN 固件**，这一步会偶发失败：

```
mt6797-wifi 180f0000.wifi: failed to start verified WLAN firmware: -71 (EPROTO)
mt6797-wifi 180f0000.wifi: error -ESHUTDOWN: failed WLAN initialization
mt6797-consys 18070000.consys: error -EALREADY: failed terminal CONSYS/STP bring-up
```

驱动随即 `radio_fence()`：CONSYS/STP 被判死，netdev 摘掉（`/sys/class/net` 只剩 `lo usb0`）。
实测**软件不可恢复**：`modprobe -r mt6797-wifi` 重装只得到 `-71/-108`；把
`mt6797-consys` 也一起卸载重装（它被 `hci_mt6797`/`radio_mt6797`/`gnss_mtk_consys`/
`mt6797_btif_pio_platform` 四个模块占着，先 `systemctl stop bluetooth gemini-gnss` 再逐个
`modprobe -r` 才卸得掉）之后，STP 直接报 `-EALREADY`，仍然没有 netdev。**只有重启能救。**

所以真正的修法是"别关射频"：合盖改成 `nmcli device disconnect wlan0`
（芯片进低功耗、固件和关联状态都还在，开盖 `nmcli --wait 3 device connect wlan0` 立刻回来，
不需要重下固件）。日志现在会打
`深省电：WiFi 已断开（wlan0，射频保持初始化，避免重下固件）` /
`开盖：WiFi 已发起重连（wlan0）`。只有 disconnect 不可用时才退回 `radio off`，并明确标注风险。

兜底：`/usr/local/bin/gemini-wifi-recover`，逐级升级：

1. `WAIT=8` 秒内等驱动自愈（多数情况是 40-60 s 内自己回来）；
2. 不行就 `modprobe -r mt6797-wifi` + 重跑 `gemini-wifi-start`（重下固件、等 netdev）；
3. 再不行才连 CONSYS 一起 reload（最后手段，蓝牙会跟着重启，随后自动 `gemini-bt ensure`）。
   **先查 fence 特征**（`-71`/`-108`/`EALREADY`）：命中就直接判定"需要重启"、跳过无用重载，
   以免白白断掉蓝牙；`RECOVER_REBOOT=1` 可让它 30 s 后自动重启；
4. 网卡回来了但没连上 → `nmcli radio wifi on`，`CONNECT_WAIT=40` 秒后主动 `device connect`。

调用点：`gemini-lid-power opened`（开盖，`LID_WIFI_RECOVER=1`）和
`gemini-suspend do_enter` 醒后（合着盖被 RTC 叫醒也要能 ssh 进来）；两边都可能触发，
脚本里用 `flock /run/gemini-wifi-recover.lock` 串行化，且网卡在时只做一次连接确认（几乎不耗时）。
只读诊断：`gemini-wifi-recover --status`；配置 `/etc/gemini/wifi-recover.conf`。

### 2. 开盖冒字符：两个窗口，一个是"合盖时没锁键盘"，一个是"解锁太早"

回看 `gemini-lid-power` 原来的顺序：`do_closed` 里 `kbd_lock` 排在**最后**——
先写背光 0，再跑 `deep_on`（`nmcli radio wifi off`、`systemctl stop bluetooth`，
各几百毫秒），最后才 unbind 键盘。合上盖子的那 1-3 秒里键盘是活的，盖子压住的
按键就进了当前聚焦的输入框（FM 的"直接输入 MHz"、终端、KRunner……）。
开盖时又立刻 `bind`，掰盖子的动作 + 驱动刚 probe 的头几次扫描（aw9523 的
regcache 同步和扫描并发会读回 OUT 寄存器内容，就是 AGENTS 里"幽灵键"那条）
继续往里灌。

改成两件事：

- `do_closed` **第一件事**就 `kbd_lock`（在写背光之前；`kbd_lock` 现在幂等，
  重复调用不会再报 "unbind 返回错误"）；
- 开盖改成 `kbd_unlock_later`：`LID_KB_GRACE`（默认 **1.2 s**）之后才 bind，
  这期间键盘设备根本不存在，事件无处可去；后台任务会先检查
  `/run/gemini-lid-power.state`（合盖标记），期间又合上就放弃解锁。
  内部命令 `gemini-lid-power bindkbd` 就是"延迟到点后 bind"那一步。

实测（B，`tools/lid/lidsim.py` 模拟）：合盖 `亮度 1023→0`、键盘立刻消失、`wlan0` **保持存在**
（`nmcli` 状态 `disconnected`）、radio 仍 enabled；开盖 1.26 s 后键盘回来、
`wifi 已连上：wlan0`，全程 netdev 没有消失。
⚠️ `lidsim.py` 的用法：模拟"开盖"要跑 `lidsim.py opened`（它先发相反值再发目标值）；
只跑 `closed` 然后让 sim 退出**不会**产生"开盖"事件（内核只是销毁 uinput 设备，
真 lid 还在，watcher 不会触发 `opened`）——测开盖直接 `gemini-lid-power opened` 更准。
另外 `kbd_unlock_later` 必须排在 `deep_off` 之前：`deep_off` 里的 `nmcli connect`
会阻塞 3-6 s，放前面会让键盘晚 8 秒才回来（踩过）。

`gemini-lid-power status` 现在会多打两行：`锁键盘: 开（开盖后 1.2s 解锁）`、
`唤醒救网: 开`。嫌开盖后 1.2 秒打不了字就把 `LID_KB_GRACE` 调小（0 = 立刻解锁），
嫌字符还是漏就调大到 2。

## 真休眠与合盖省电的优先级（2026-11-12 在 B 上实测）

`/etc/gemini/lid-power.conf` 的 `LID_SUSPEND=1` 时，**真休眠优先**，合盖只做三件事：

1. `kbd_lock`（第一件事，盖子压键不会漏字符）；
2. 背光 0；
3. `gemini-suspend enter <MAX_DARK_SEC>`（arm RTC → 解绑 mtu3 → `echo freeze > /sys/power/state`）。

`deep_on`（GPU 钉 238 MHz / cpu8-9 下线 / 断 WiFi / 停蓝牙）**整段跳过** —— SoC 都停了，
这些动作纯属多余，醒来还得再恢复一遍。**只有休眠没跑起来才退回深省电**（例如
`gemini-suspend` 不存在/被移走、RTC arm 失败、`LID_SUSPEND=0`）。

实测（B，`MAX_DARK_SEC=120`，直接调 `gemini-lid-power closed`）：

| 阶段 | 结果 |
| --- | --- |
| 合盖 | 亮度 0、键盘 unbind、日志 `进入 s2idle（最长 120s 由 RTC 叫醒，醒后 120+120s 兜底点亮）`；GPU `238/900`、CPU `0-9`、radio enabled、bt active —— **深省电一项都没执行** |
| 休眠中 | WiFi 掉线（芯片挂起），RTC 到点自动醒，`从 s2idle 返回 rc=0`，`PM: suspend exit` |
| 醒后（盖仍合着） | 亮度仍 0、键盘仍锁、`/run/gemini-lid-power.state` 在；GPU/CPU/radio/蓝牙仍是休眠前的值 |
| 开盖 | 1.28 s 后键盘回来、亮度 1023，`gemini-wifi-recover` 确认 `wifi 已连上：wlan0` |
| 冲突兜底 | 把 `gemini-suspend` 临时改名（模拟休眠不可用）→ 合盖立刻走深省电：GPU `238/238`、CPU `0-7`、WiFi 断开、蓝牙 inactive；开盖全部恢复 |

### 两个踩过的坑

- **救生定时器不能和 RTC 用同一个时长**：两者都是 `MAX_DARK_SEC` 时，RTC 一醒
  `gemini-lid-restore.timer` 同时到点 → 盖还合着就被 `opened` 强行点亮、把合盖状态清掉
  （实测 01:13:00 合盖、01:15:31 RTC 醒、同一毫秒 `开盖：亮度恢复为 1023`）。现在休眠分支
  把它 arm 成 `MAX_DARK_SEC + 120`，醒后还有 2 分钟缓冲；休眠期间真正的保险是
  RTC + 硬件看门狗（31 s nowayout）+ `gemini-suspend` 的醒后兜底。
- **journal 里每行出现两次**：`log()` 既 `logger -t …` 又 `echo` 到 stderr，跑在 systemd
  单元里时 stderr 也进 journald，于是同一条日志有两条、PID 不同（脚本自己的 + logger 的）。
  现在只在 `[ -t 2 ]`（交互终端）时回显。

### 现状（B）

`LID_SUSPEND=1`、`MAX_DARK_SEC=300`：合盖 → s2idle（5 分钟一轮 RTC 叫醒）；A 仍是 `LID_SUSPEND=0`
（纯合盖省电）。切换：`sudo gemini-config` → 「7 合盖省电」→ 合盖真休眠，
或 `gemini-config nonint do_lidsuspend 0|1`（0 = 开）。

## 休眠循环与"醒来连上又断"的收尾（2026-11-12 深夜，B 上实测通过）

### 休眠循环（盖还合着就继续睡）

`LID_SUSPEND=1` 时合盖不是睡一觉就完：RTC 每 `MAX_DARK_SEC`（2026-11-12 起默认 300 s = 5 分钟）把
SoC 叫醒一次，**醒来后如果盖子还合着就再睡**，否则它会一直全速跑着（10 核 + GPU boost +
WiFi 重连），盖子捂着散热差 —— 这正是用户报告的"合盖一阵子后机器自己发热，像是退出了休眠"。

循环里的几条规矩（都是踩坑换来的）：

- 醒后先读 `gemini-lid-state`（`SW_LID` 当前值）：**盖子真开着就直接 `do_opened` 并退出循环**。
  只看"状态文件在不在"是不够的 —— 事件丢了的时候状态文件还在，设备会一直睡下去，
  2026-11-12 就这样把 B 睡到 WiFi/USB 全不通、只能长按电源重启。
- 救生定时器按**第一次合盖**算一个绝对截止（`合盖时刻 + MAX_DARK_SEC + 120`），
  循环里只重 arm 相对这个截止的剩余时间，**绝不往后推**。原来每轮 `arm_restore iv+120`
  会把保险永远顶到未来，等于没有保险。
- 醒来只用了 <5 s 就又睡（说明有活跃唤醒源）时，RTC 间隔翻倍退避，上限 3600 s。
- 循环最多 96 轮；超过或过了截止就退回深省电（`deep_on`），日志会写清楚原因。
- 第二轮起用 `GEMINI_SUSPEND_KEEP_MTU3=1 GEMINI_SUSPEND_QUIET=1` 调 `gemini-suspend`：
  不再每 15 分钟解绑/绑定一次 mtu3（会把 RNDIS 反复拆掉），也不打那一串醒后自检。

实测（假 `gemini-suspend` 秒返回 + `GEMINI_LID_STATE_FAKE=closed`，纯逻辑测试）：
轮次 1→38、RTC 间隔 20→40→…→3600、救生定时器倒计时 133→130→…（绝对截止不漂移）；
到截止瞬间定时器触发 `restore`，它读到真实盖子 = open → `do_opened` 恢复并让循环退出。

### 开盖不亮 → 亮度兜底

`do_opened` 在没有"合盖前亮度记录"时原先是**什么都不做**（防止把亮度瞎拉到 1023），
但状态文件可能已被消费/被重启清掉，结果"盖子开了、亮度 0、无记录" → 一直黑屏（实测）。
现在：合盖时把亮度另存一份到 `/var/lib/gemini/lid-brightness`（`/run` 会随重启清空，
这份不会）；开盖时若"无记录且当前亮度是 0"，就用它恢复，再退一步用 `max_brightness*60%`。

### 延迟解锁键盘必须用独立单元

`kbd_unlock_later` 原来是 `( sleep 1.2; bindkbd ) &`。当 `do_opened` 跑在
`gemini-lid-power closed` 那个临时单元里（休眠循环最后一轮就是），主进程一退出
systemd 就把整个 cgroup 杀掉 → 那 1.2 s 的延时进程静默消失，**键盘一直不回来**
（日志有"1.2s 后再解锁"却没有"已解锁"，实测）。现在改用
`systemd-run --on-active=1.2s --unit=gemini-lid-kbd-unlock --collect … bindkbd`，
起不了单元时宁可**立刻**解锁，也不把键盘留在死状态；`bindkbd` 里还会再查一次
"盖又合上了吗"，合上就保持锁定。

### "醒来 WiFi 连上→断→再连"的真凶

三件事叠在一起，前两件已经去掉：

1. `nmcli radio wifi on`（`nm_on`）**无脑调用**：射频本来就开着时 NM 仍当成用户操作
   （`op="radio-control" wireless-enabled:on`），紧接着 `deactivating(user-requested)`
   把刚连上的链路踢掉。现在只在 `nmcli radio wifi` 确实是 `disabled` 时才开。
2. `gemini-wifi-bestap`（每 5 分钟巡检）在 NM 正 `connecting/configuring` 时插一脚
   `device disconnect` + `connection up`。现在 NM 状态是 `connected/connecting/configuring`
   时直接退出；`gemini-wifi-recover` 的 `nm_connect` 同样在 `connecting/configuring` 时只等不催。
3. **剩下的那次断开是驱动自己的**：s2idle resume 时 `wiphy_suspend/resume` 会掉关联
   （`CTRL-EVENT-DISCONNECTED … reason=3 locally_generated=1`），用户态改不了。
   实测现在是一次断开 + 一次重连（约 11 s），日志里不再有 `radio-control` 和 bestap 的插队。

## 唤醒后 USB 网卡（usb0）不回来 = fusb301 不再上报角色（2026-11-12 定案）

**现象**：合盖真休眠 → 开盖醒来后 `usb0` 消失 / 只剩 link-local / 主机 `lsusb` 里看不到
`0525:a4a2`（RNDIS gadget）；`cat /sys/class/udc/11271000.usb/state` 是 `not attached`；
插拔线也不一定救回来。

**根因**（两层）：

1. 睡之前必须解绑 `mtu3`（否则 `ip sleep failed -EBUSY`），醒来 `mtu3_on` 重新绑定。
   重新绑定会**重新注册一个 usb role switch**，并先 `usb_udc_vbus_handler(&mtu->g, false)`，
   也就是"先当成没插"。
2. 告诉它"插着"的是左口的 **fusb301**（Type-C CC 控制器，i2c `1-0025`），它通过同一个
   role switch 报 `USB_ROLE_DEVICE`——但**只在状态变化时上报**，此时它的缓存已经是
   device，于是永不重报 → `mtu3->vbus_active` 一直为 0 → gadget 不拉 D+ →
   `udc = not attached` → `usb0` 不出现，主机什么都看不到。

**验证方式**（不需要重启）：手工弹一次 fusb301

```bash
echo 1-0025 > /sys/bus/i2c/drivers/fusb301/unbind; sleep 1
echo 1-0025 > /sys/bus/i2c/drivers/fusb301/bind
# 立刻：udc = configured、内核打印 "gadget (super-speed) pullup D+"、
#       主机 lsusb 出现 0525:a4a2 Netchip RNDIS
```

**修法**（`gemini-suspend`）：

- `do_enter` 醒来后依次：`mtu3_on`（绑回控制器）→ **`fusb301_bounce`**（unbind/bind
  一次，让它重新探测并重报角色）→ **`usb0_readdr`**（把 `usb0` 的地址补回来；
  usb0 的 10.15.x 地址本来是 **initramfs** 按 eMMC 序列号给的，休眠一轮就丢了，
  没有它 `usb0` 有接口却 ping 不通）。
- 地址映射与 `initramfs/init` 一致：A(`0x22da8f3a`)=`10.15.19.82/24`、B(`0x5b3ff93b`)=`10.15.20.83/24`。
- 配置（`/etc/gemini/suspend.conf`）：`SUSPEND_BOUNCE_FUSB301=1`（关掉=0 不建议）、
  `SUSPEND_FUSB301_DEV=1-0025`。

**实测（B，2026-11-12 02:4x，RTC 60 s）**：

```
已解绑 mtu3 → 进入 s2idle → 从 s2idle 返回 rc=0 → 已重新绑定 mtu3
已重新探测 fusb301（重报 Type-C 角色，USB 网卡随之恢复）
usb0 已补回地址 10.15.20.83/24（serial=0x5b3ff93b）
唤醒后: udc=configured  usb0=10.15.20.83/24  亮度=1023  键盘=1
主机: 10.15.20.83 ping 通 ✓   lsusb: 0525:a4a2 Netchip RNDIS ✓
```

另外两条相关事实：

- 醒来后 **WiFi 必然掉一次**重连（驱动在 s2idle resume 时 `wiphy_suspend/resume`，
  `CTRL-EVENT-DISCONNECTED reason=3 locally_generated=1`），用户态改不了；
  已经把 `nm_on`（不再无脑 `nmcli radio wifi on`）和 `gemini-wifi-bestap`
  （NM 正在 connecting 时不再插队）改成不添乱，实测一次断开 + ~11 s 重连。
- 若 fusb301 自己的轮询卡住，journal 会刷 `fusb301 1-0025: failed to poll Type-C status: -95`
  （`dev_warn_ratelimited`），同样靠上面那次 bounce 恢复。

## 多轮休眠的三个硬约束（2026-11-12 下午，B 上实测定案）

开了「合盖真休眠」后是**一直睡到开盖**（RTC 每 `MAX_DARK_SEC` 叫醒一次，醒几秒再睡），
不是只睡一轮。这带来三个必须遵守的约束，全部已落进脚本。

### 一、每轮冻之前必须解绑 mtu3，否则根本睡不了

```
mtu3 11271000.usb: ip sleep failed!!!
mtu3 11271000.usb: PM: dpm_run_callback(): platform_pm_suspend returns -16
mtu3 11271000.usb: PM: failed to suspend async: error -16
PM: Some devices failed to suspend, or early wake event detected
```

插着 USB 线时 USB3 控制器拒绝休眠，`echo freeze` 直接 -EBUSY，整个 s2idle 失败。
所以 `gemini-suspend enter` 每轮都做「解绑 mtu3 → 冻 → 绑回 + fusb301 重探测 + usb0 补地址」
（约 1.5 s）。**也曾试过整段合盖保持解绑（HOLD）**：省了每轮的 USB 折腾，但合盖期间
`usb0` 彻底不存在，一旦 WiFi 出问题就两条远程通道全断（2026-11-12 13:0x 就这样把设备
锁死，只能长按电源）。现在改成每轮都恢复 USB —— **每个醒着的窗口都有一条 ssh 通道**。

### 二、救生定时器必须按绝对时间推进，否则永远不到点

`arm_restore` 内部先 `cancel` 再 arm，所以循环里只要每轮写死 `arm_restore 600`，
检查点就每轮往后推 600 s，**永远不会触发**（上面那次锁死的第二个原因）。
现在的写法：

```bash
_now=$(cut -d. -f1 /proc/uptime)
if [ "$_now" -ge "$deadline" ]; then deadline=$((_now + 600)); fi
arm_restore "$((deadline - _now))"     # 只 arm 剩余时间
```

`deadline` 第一次 = 合盖时刻 + `max_dark` + 120。到点后 `do_restore` 会**读真实 SW_LID**：
盖子开着才点亮、合着就续 600 s 再查（`gemini-lid-state`，EVIOCGSW）。

### 三、每轮醒后要等 WiFi 自愈完再睡，否则会把网卡"睡丢"

每次 resume 后 WLAN 都会报一次 `runtime HIF fault -110`，驱动自己重下固件自愈，
实测需要 **5~90 s**。这时如果马上又睡下去，等于把固件下载/扫描打断：

```
mt6797-wifi: failed to start verified WLAN firmware: -108
mt6797-wifi: error -ESHUTDOWN: failed WLAN initialization
mt6797-wifi: probe with driver mt6797-wifi failed with error -108   ← 网卡彻底没了
```

这个 `-108` 是终局：`radio off` 后重下固件、`modprobe -r/无论哪种重载`、乃至把
**WiFi 平台驱动 unbind/bind**（`/sys/bus/platform/drivers/mt6797-wifi/{unbind,bind}`）
都会停在 `-108 ESHUTDOWN`，**只能冷启动恢复**（2026-11-12 13:21 实测：unbind 干净、
bind 立刻 -108）。所以：

- 合盖循环里每轮醒后 `wifi_wait_back` 等 `wlan0` 真的拿到 IPv4（≤ `LID_SUSPEND_WIFI_WAIT`，
  默认 120 s）再进入下一轮；等不到就**停止休眠循环**、保持黑屏待机（不点亮、不关射频）；
- 睡之前 `gemini-suspend` 还会 `wifi_settle` 等固件下完（≤ `WIFI_WAIT`，默认 30 s）；
- **永远不要为了省电去 unbind WiFi 驱动**（那是单程票）。

### 实测（B，2026-11-12 13:24，RTC 60 s、`MAX_DARK_SEC=60`）

```
13:24:14 合盖：进入 s2idle（第 1 轮）→ 13:25:14 返回 rc=0（尝试 1 次）
13:25:25 合盖：WiFi 已自愈恢复（等了 9s），继续休眠
13:25:27 合盖：进入 s2idle（第 2 轮）→ 13:26:28 返回 rc=0
13:26:35 合盖：WiFi 已自愈恢复（等了 5s），继续休眠
13:26:37 合盖：进入 s2idle（第 3 轮）→ 13:27:37 返回 rc=0
13:27:37 兜底定时器：盖子确实开着（事件可能丢了）→ 恢复   ← 绝对截止 180 s 准时
13:27:39 合盖：盖已开 → 结束休眠循环
统计: 深省电降级=0  EBUSY=0  固件错误(-108/-ESHUTDOWN)=0
唤醒后: wlan0=192.168.88.184/24  udc=configured  亮度=1023  键盘=1
```

另外 `echo freeze` 也可能因为**挂起的唤醒事件**（USB 重枚举、蓝牙 `wake event 0x0`）
返回 -EBUSY，所以里面有 `FREEZE_TRIES=5` × 2 s 的重试；连续失败才退回深省电
（真休眠不可用时不硬睡），并且失败前会再读一次 SW_LID，盖子若已开就直接走开盖恢复。

## 开盖黑屏 = 事件丢失，现已三层自愈（2026-11-12 下午，A 上实测）

用户报的现象：**关盖再开盖偶尔屏幕是黑的，得再关一次再开一次才亮**。
根因有三类，全部已修（A 上 10/10 轮循环通过，事件丢失场景实测 5 s 内自愈）。

### 一、`SW_LID` 事件丢了就再也等不到（主因）

`gemini-lid-watch` 原来是纯事件驱动：`select()` 等 `SW_LID`，只有**状态跳变**才调
`gemini-lid-power closed|opened`。只要那一次事件没送到（驱动重新探测、evdev 缓存、
s2idle 期间、`last` 变量在设备重新打开时没重置），之后就再也不会触发，
表现就是"开盖了屏幕还是黑的"。现在三层：

1. **5 s 状态轮询兜底**：`select` 超时就自己 `EVIOCGSW` 读一次真实开关状态，
   和上次记录不一致就主动派发 —— 事件丢了也能纠正；
2. **打开设备时同步状态**：重新 `open()` 一个 `/dev/input/eventN` 后先读一次
   `EVIOCGSW` 初始化 `last`（原来 `last` 不清，丢事件后状态永远对不上）；
3. `gemini-lid-power` 侧本来就有"醒后读 `SW_LID`、读不到按已开处理"的逻辑。

### 二、背光写入会被面板吃掉

`set_bright()` 原来是"写两遍就当成功"，日志会骗人。现在写后**读回校验**，
不一致最多补写 3 次，仍失败才告警。另外 `do_opened` 结束前起一个 2 s 的后台检查：
背光还是 0 且盖子开着就补写一次（有的面板在 resume 后几百毫秒才把写入吃掉）。

> 踩到的坑：第一版把判据写成"读回 > 0 才算成功"，于是**合盖时写 0 永远报
> `写 0 失败（背光不可写），保留亮度`**，等于合盖不关屏。判据必须是"读回 == 想要的值"。

### 三、实测（A，2026-11-12 14:2x，A 用合盖省电 `LID_SUSPEND=0`）

```
测试1 直接调用 closed/opened   ：背光 1023→0→1023，键盘 1→0→1，GPU 442.5→238→442.5
测试2 模拟"开盖事件丢失"       ：假设备静默消失后 5 s 内
       [lid-watch] 事件疑似丢失：实际状态 opened（上次 closed）→ 主动纠正
       开盖：亮度恢复为 1023 / 内置键盘已解锁
测试3 10 轮快速循环            ：OK=10 FAIL=0，恢复耗时 0-1 s
测试6 合盖→开盖里的 WiFi       ：开盖后 **3 s** 拿到 192.168.88.137（原来约 11 s）
```

### 四、usb0 也会"没有地址"（这次把调试卡住的坑）

`usb0` 的 IPv4 **只在 initramfs 里按 eMMC 序列号配一次**（A 10.15.19.82 / B 10.15.20.83）。
运行期只要 USB 重新枚举（拔插线、s2idle 后 `fusb301` 重探测、`mtu3` 重新绑定），
网卡会被内核重建而**地址没了** —— 主机 ping 不到、ssh 进不去，看起来像设备死了
（2026-11-12 为此白等两小时）。NM 不管 usb0（`99-gemini.conf` 里 unmanaged），
所以新增 `gemini-usb-addr` + `gemini-usb-addr.timer`（每 20 s，幂等，只补地址 + 默认路由）：

```
A 上实测：ip addr del 10.15.19.82/24 dev usb0  →  3 s 后自动恢复
gemini-usb-addr[5629]: 已补回地址 10.15.19.82/24（serial=0x22da8f3a）
```

（`ip -br` 输出里没有 `inet` 字样，判断要匹配 `a.b.c.d/`，否则每 20 s 重复 replace。）

## 合盖时不再断 WiFi（2026-11-12 下午，A 上实测 4/4）

原来合盖省电会 `nmcli device disconnect wlan0`（为了省电）。A 机实测这条也不安全：

```
runtime HIF fault -75 from mt6797_wifi_hif_irq_thread → WLAN firmware powered off and stopped
```

一次拆链就触发驱动重下固件（8 分钟里累计 8 次 HIF fault），而重下固件偶尔会
`-108 ESHUTDOWN` 直接把网卡弄丢（只能冷启动）。驱动的 802.11 省电模式也不支持
（`iw dev wlan0 set power_save on` → `-95 EOPNOTSUPP`），所以没有"温和的省电"选项。

结论：合盖时**什么都不做**（链路留着，芯片自己进 PS，耗电差别只有几毫瓦，
好处是合盖期间远程还能进来）。这条已经是代码里唯一的行为，`LID_WIFI*` 那套键后来
连同整个深省电一起删除了（见上一节）。

实测（A，4 轮循环）：WiFi 全程保持 `192.168.88.137/24`、**HIF fault 增量 0**、
开盖 2 s 内亮度+键盘全恢复。

## 「兜底重启」定时器必须比 RTC 晚（2026-11-12 下午实测踩到，已修）

`gemini-suspend` 在睡之前 arm 一个 `gemini-suspend-bail` 定时器（原来是固定
`SUSPEND_BAIL_SEC=240` 秒），醒来后立刻 `bail_cancel`。问题在于 **systemd 定时器在
s2idle 期间根本不会跑，一醒就补触发**：合盖默认 `MAX_DARK_SEC` 曾经是 900 s，RTC 要 900 秒才叫醒，
而兜底定时器 240 秒就到期了 → 每次 RTC 醒来它**先**触发 `systemctl reboot`，
`bail_cancel` 根本来不及执行。

A 机实测（`gemini-lid-power closed --max-dark 600`）：

```
16:30:50  进入 s2idle（RTC 600s，兜底 240s）
16:41:09  zram0: detected capacity change from 3775488 to 0
16:41:10  systemd-shutdown[1]: Received SIGTERM from PID 1 (systemd-shutdow)   ← 兜底定时器
16:41:26  重新开机；gemini-suspend-guard 判为异常退出 → 自动关掉 lidsuspend
```

修法：arm 的时候用 **RTC 间隔 + BAIL_SEC**（即兜底只在"该醒却没醒/醒了没跑完"之后才动手），
日志也改成 `兜底 300s=RTC+240s` 便于核对。修后实测（`gemini-suspend test 60`）：
`进入 s2idle（RTC 60s，兜底 300s=RTC+240s）` → 60 秒正常醒来 → `fusb301` 重探测 +
`usb0` 补地址 → 无残留 bail 单元。

> 这大概也是「长时间合盖后开盖异常/黑屏」的一个真实成因：设备其实是在 RTC 醒来那一刻
> 被兜底定时器重启了（黑屏=正在重启），而不是显示没恢复。

顺带确认了开机守卫真的有用：这次异常退出后 `gemini-suspend-guard` 把
`/etc/gemini/lid-power.conf` 的 `LID_SUSPEND` 和 `/etc/gemini-config/state.conf` 的
`lidsuspend` 都改成了"关"，所以没有变成反复休眠/复位的死循环。

## 每次 resume 都是一次赌运气：RTC 间隔改成翻倍 + fence 自动重启（2026-11-12 晚）

修完兜底定时器后又踩到另一半问题：**每醒来一次，WLAN 芯片就出一次 HIF fault，驱动要重下
固件，而重下偶尔失败**。A 机实测一次失败：

```
18:55:47  runtime HIF fault -110 from mt6797_radio_scan_work
18:55:47  WLAN firmware ready (WCIR 0x300279)
18:55:47  WLAN restart 4 failed: -110
18:55:58  failed to start verified WLAN firmware: -108
18:55:58  error -ESHUTDOWN: failed WLAN initialization      ← 终局，只能重启
```

也就是"合盖睡一晚"这种场景里，醒来次数越多，把网卡睡丢的概率越大（实测单次 resume
大约 1/4 概率踩到；连睡 12 次/小时基本必踩）。两条对策：

### 一、醒来次数越少越好：RTC 间隔每轮翻倍

```python
iv = max_dark                 # 第一轮 300 s
下一轮 iv = min(iv*2, LID_SUSPEND_MAX_IV)   # 300 → 600 → 1200 → 1800（封顶半小时）
```

**开盖不靠这个间隔**：`SW_LID` 是硬件唤醒源，掰开盖子的瞬间就把 SoC 叫醒，
所以翻倍不会让"开盖后多久亮"变慢，只影响"事件彻底丢了多久才自己发现"。
`LID_SUSPEND_MAX_IV`（默认 1800）可调。

实测（A，`closed --max-dark 30`，FAKE=closed）：

```
第 1 轮：RTC 30s，兜底 270s     → 醒后 WiFi 自愈等了 4s
第 2 轮：RTC 60s，兜底 300s     → 醒后 WiFi 自愈等了 4s
第 3 轮：RTC 120s，兜底 360s    → 兜底定时器发现盖子真的开着 → do_opened → 结束循环
结果：uptime 连续（78→344s，boot_id 不变）、重启 0 次、fence 标记 0、wlan0 仍在
```

### 二、万一还是 fence 了：自动重启（`RECOVER_REBOOT=1`）

`gemini-wifi-recover` 判定成 radio_fence 时原本只打印"需要重启"。无人值守的板子
没 WiFi 就等于失联，所以默认改成 **30 秒后自动重启**（`/etc/gemini/wifi-recover.conf`
的 `RECOVER_REBOOT=1`，设 0 则只记日志）。重启后 wlan0 一定恢复。

### 三、`MAX_DARK_SEC` 从 900 s 降到 300 s

它同时是"救生定时器到点多晚才发现盖子开着"和第一轮的 RTC 间隔。900 s 意味着事件丢了
要黑 15 分钟；300 s 只黑 5 分钟，代价是多几次 resume（由上一条的翻倍机制摊平）。

### 四、合盖状态下被意外重启 → 开机补做合盖（2026-11-12 晚）

`RECOVER_REBOOT=1` 会在 fence 时重启，而重启时盖子很可能还是合着的。原来的
`gemini-lid-watch` 启动对账只处理"有合盖状态但盖是开的"，反方向没管 —— 结果板子带着
合上的盖子开机、屏幕亮着、桌面继续跑。现在两个方向都管：

```
[lid-watch] 启动对账：盖是合着的但没有合盖状态（多半是意外重启）→ 补做合盖
合盖：内置键盘已锁定（unbind keyboard-matrix）
合盖：亮度 1023 → 0
```

实测（A，假关盖 + 删掉 /run 状态文件 + 重启服务）：亮度 1023→0、键盘 unbind；
假设备消失后自动 `opened` → 亮度 1023、键盘 1.2 s 后解锁。

## 音频跨 s2idle（2026-11-13）

### 结论先说

- **FM 音频（`gemini-fm-audio`）现在能跨休眠**：`gemini-suspend` 在醒后立刻
  后台跑 `gemini-fm-audio restart`，按桥自己写的状态文件
  （`/run/gemini-fm-audio.state`：`<频率> direct|software auto|speaker|headphone`）
  重建整条链。实测：直通 101.7 MHz → `gemini-suspend test 20` → 醒后
  AFE 的 `0x2c=1 / 0x30=2`（CONNSYS I2S → ADDA 的互联位）与前一致、
  调谐器重新上电（`mt6797-fm on: identity 6631: 0`）、桥 pid 换了但参数不变。
- **为什么必须重建而不是"恢复"**：s2idle 会把音频域掉电，`arecord|ffmpeg`
  那条回环一定死在 xrun/EIO 上，调谐器也被 CONSYS 断电；ALSA 的语义本来就是
  "suspend 之后应用自己重新 prepare"，所以任何播放器/采集器都得重开设备。
- **内核侧 0071**（AFE 寄存器备份表 + `mtk_afe_pcm_platform` 的
  `.suspend/.resume`）已进内核，但它**不是**本机生效的那条路：ASoC 的
  `snd_soc_suspend()` 只挂起 **bias 在 STANDBY/OFF** 的 component，正在播音的
  AFE 处于 BIAS_ON，会被显式跳过（日志 `ASoC: COMPONENT is on over suspend`），
  于是 `mtk_afe_suspend()` 根本不跑。留着它对"提前 stop 了流"的路径仍然有用，
  但别指望它让正在播的流无缝续播。
- **裸 `aplay -D hw:0,0` 醒后报 `write error: 输入/输出错误` 是预期行为**，
  不是 0071 失败的证据（应用没有 `snd_pcm_resume()`/重新 prepare）。

### 实现位置

| 位置 | 作用 |
| --- | --- |
| `tools/fm/gemini-fm-audio.c` | 起桥时写 `/run/gemini-fm-audio.state`（root）或 `$XDG_RUNTIME_DIR/gemini-fm-audio.state`（普通用户）；停桥时删掉；新增 `restart` 子命令：读状态文件 → 停旧桥 → 重建（保留 direct/software 与输出端） |
| `gemini-suspend` 的 `do_enter` | 醒后（mtu3/fusb301/usb0 之后）后台跑 `gemini-fm-audio restart`；桥没在跑时该命令直接返回 |
| `gemini-radio` / 托盘 | 不用改：它们的 `status` 只看 pid/进程，桥重建后照常工作 |

### 复现

```bash
gemini-fm-audio on 101.7 --direct      # 或软件回环（不带 --direct）
cat /run/gemini-fm-audio.state         # 101700 direct auto
R=/sys/kernel/debug/regmap/11220000.audio-controller/registers
grep -E "^(02c|030):" $R               # 02c: 00000001  030: 00000002
gemini-suspend test 20
sleep 6; grep -E "^(02c|030):" $R      # 应该还是 1 / 2
journalctl -b -k | grep "mt6797-fm"    # 醒后出现 "on: identity 6631: 0"
```

## 固件重下不再进挂起窗口（2026-11-14 晚，内核补丁 0101）

以前的老结论是：**暂停时如果 WLAN 正在重下固件，就会落进终局 `-108` fence**（只能冷启动）。
现在 `mt6797-wifi` 自己看住这个窗口：

- `PM_SUSPEND_PREPARE`：标记 `suspending`；撤掉还没开始的重试（记 `recovery_pending`）；
  让在跑的扫描收尾，挂起期间新扫描直接返回 `-EBUSY`（冻结里的扫描同样会打出一个 HIF fault）。
- `PM_POST_SUSPEND`：清标记，把推迟的那次恢复立刻排上 —— 固件重下改在系统醒着的时候做。

实测（A 机，`gemini-suspend test 20`）：往返后 `wlan0 192.168.88.137/24` 立即回来，
`journalctl -k | grep -c "failed to start verified WLAN firmware\|failed WLAN initialization"` = 0，
`udc=configured`、`usb0 10.15.19.82/24` 也在。**HIF fault 本身仍会出现（1–2 条，自愈）**，
这不是故障，`gemini-wifi-recover` 的 fence 判定不看它。

## 音频域与 WiFi 在 s2idle 前后的两个真 bug（2026-11-14 晚，补丁 0102 + 看门狗）

### 1) 音频电源域根本关不掉 → `Failed to power off domain audio ... -110`

MT6797 的 `audio` 域需要 infra 的 26 MHz 音频时钟才能完成 SRAM 掉电握手，我们的
scpsys 表写的是 `CLK_NONE`、节点也没这个时钟，于是 ack 永不到来、域一直带电。
补上 `CLK_INFRA_AUDIO_26M`（`clock-names = "audio"`）+ `clk_id = CLK_AUDIO` 后，
A/B 两台各跑一次 `gemini-suspend test 20`，该错误计数 = 0，uptime 连续。

### 2) `restarting WLAN` 之后关联不上 → 新增 WiFi 看门狗

s2idle 返回后驱动可能打 `leaving the BSS failed error=-110 state=6; restarting WLAN`，
restart 成功但之后扫描能用、关联永远握不上手（wpa_supplicant 反复
`Trying to associate`，内核 `RX data rejected ... cipher=0`）。只有重载
`mt6797-wifi` 才能恢复。因此：

- `gemini-wifi-recover` 在"网卡在但 40 s 没连上"时升级为重载模块；
- 新增 `gemini-wifi-watch.timer`（每 90 s）：连续 2 次没有 IPv4 就调
  `gemini-wifi-recover`。

排查这类问题的判据：`nmcli -g GENERAL.STATE dev show wlan0`（30 = disconnected）、
`iw dev wlan0 scan`（能扫到 AP 说明射频没问题，问题在 AIS/关联）、
`journalctl -k | grep "restarted after HIF fault"`。

## 「长时间合盖后开盖黑屏」的两个真因（2026-11-14 深夜）

### 1) 一次"15 分钟"的挂起会让 systemd 杀掉 logind/journald

日志（B 机，23:02 唤醒瞬间，`PM: suspend exit` 同一毫秒级）：

```
systemd[1]: systemd-logind.service: Watchdog timeout (limit 3min)!
systemd[1]: systemd-logind.service: Killing process 13321 (systemd-logind) with signal SIGABRT.
systemd-coredump: Process 13292 (systemd-journal) of user 0 terminated abnormally with signal 6/ABRT
kwin_wayland[1352]: Failed to delay sleep: Remote peer disconnected
```

`sd-event` 的定时器按 `CLOCK_BOOTTIME` 走，s2idle 期间这块时间照样前进，于是
**只要一次挂起超过 3 分钟**，logind 的看门狗在唤醒后立刻超期 → SIGABRT。
`systemd-logind` 被杀最要命：KWin 当场 `Failed to delay sleep: Remote peer disconnected`，
会话/DRM master 状态被打乱。**短时间（20-60 s）测试永远复现不出来**，所以一直没被发现。

修法：`/etc/systemd/system/<svc>.service.d/50-gemini-no-watchdog.conf` 里
`WatchdogSec=0`（logind/journald/udevd/timesyncd/resolved 五个都设）。

### 2) s2idle 之后 DSI 的 DCS 命令整段超时 → 屏体没收到 `SET_DISPLAY_ON`

```
[drm:mtk_dsi_wait_for_irq_done] *ERROR* MT6797 DSI timeout:
   start=0x000001 inten=0x00000b intsta=0x80000790 con=0x000000 mode=0x000000
   txrx=0x00003c cmdq_size=0x000001 cmdq0=0x9280500 lcc=0x000001 ld0=0x000000
panel-novatek-nt36672e: sending dcs data 28 failed: -62
mediatek-drm: [drm] *ERROR* failed to switch cmd mode
panel-novatek-nt36672e: sending DCS SET_DISPLAY_ON failed: -62
```

`ld0=0` = 数据 lane 根本没进 HS 模式：时钟/寄存器都在，只是 PHY 通道没准备好。
panel 驱动收到 -62 后整段放弃，于是**背光 1023、屏体全黑**（"开盖黑屏"）；再合盖开盖
之所以能恢复，是因为那次走了完整的 poweroff/poweron（`lanes_ready` 被清、PHY 重编程）。

修法（补丁 0103）：超时处理里补一次 DPHY 复位；`mtk_dsi_host_send_cmd()` 超时后
**重新编程 PHY 通道再发一次**（rxtx → DPHY reset → ULP 退出 → HS），仍失败才返回 -ETIME。

### 验证（B 机，2026-11-14 23:26）

一次 **300 s**（>3 分钟，也就是唯一能复现的长度）的真实 s2idle：

| 判据 | 结果 |
| --- | --- |
| `Watchdog timeout` 条数 | **0**（改之前每次长挂起都有 logind+journald 各 1 条） |
| `DSI timeout` 条数 | **0** |
| `Failed to delay sleep` | 0 |
| uptime / boot_id | 连续（160 → 562 s），无重启 |
| 背光 / DPMS / 盖 | 1023 / On / open |

## 第三类「开盖黑屏」：会话还停在屏幕空白（2026-11-15 深夜）

前面两类（看门狗杀 logind、DSI 命令超时）都修掉以后，B 机一次 **900 s** 的真实挂起
依然出现"背光 1023、`dpms=On`、内核里一条 DSI 报错都没有，屏幕却全黑、点触摸也点不亮，
按电源键才回来"。这一类的特征与判据：

| 现象 | 说明 |
| --- | --- |
| 背光 1023、`card0-DSI-1/dpms` = On | 不是 `do_opened` 没跑，也不是面板没上电 |
| `journalctl -k -b \| grep -c "DSI timeout"` = 0 | 不是 DSI 命令通道的问题 |
| `journalctl -b \| grep -c "Watchdog timeout"` = 0 | 不是 logind/journald 被杀 |
| 截图（spectacle）能截到桌面 | 合成器在画，只是"输出被空白" |
| 触摸点不亮、按电源键能点亮 | 触摸在这套触摸板模式下不算 user activity |

**修法**：唤醒/开盖时发一次标准的
`org.freedesktop.ScreenSaver.SimulateUserActivity`（等价于真人动一下鼠标），
PowerDevil 清 idle、KWin 把输出重新点亮。新增 `gemini-display-wake`
（`-q` 静默），接入两处：

- `gemini-suspend` 唤醒后（`mtu3`/`fusb301`/`usb0` 之后，WiFi 恢复之前）
- `gemini-lid-power` 的 `do_opened` 最开头（亮度恢复之前）

## 唤醒体检照：`gemini-display-watch`

每次 s2idle 唤醒后自动留一份"体检照"到 `/var/log/gemini-display/`（保留最近 12 次）：

- 背光 / `dpms` / 连接器 `status`
- `/sys/kernel/debug/mtk_dsi_regs`（`enabled/lanes_ready/refcount` 是驱动自己的认知）
- 最近 40 条 DSI/panel 内核日志
- kwin / plasmashell 是否 active
- **一张 spectacle 截图**（能截到内容 ⇒ 合成器在画，可排除"合成器没画"那一类）

⚠️ 两个坑：`con` / `ld0` 两位在**正常工作**时也读到 `0x0`（屏亮着实测同样如此），
不能拿来判 DSI；spectacle 以 gemini 身份跑写不进 root 的目录，且 `--background`
立刻返回、文件几秒后才落地，所以脚本先写 `/tmp` 再搬并轮询等待。


## 「放口袋里发热」= 没有 AP 时休眠循环自己退出了（2026-11-17）

`LID_SUSPEND=1` 打开以后合盖确实会进 s2idle，但**口袋里没有可连的 Wi-Fi**，而休眠循环里
原来有一条门：

```
醒来 → wifi_wait_back 等 wlan0 拿到 IPv4（最多 120 s）→ 拿不到 → 停止休眠循环
```

于是合盖约 5 分钟（第一轮 RTC 叫醒）之后，循环就退出了，设备变成
**背光 0 + 键盘锁住的"黑屏待机"**：SoC 全速醒着、桌面还在跑，Wi-Fi 一直在扫/关联；
更糟的是 `gemini-wifi-watch`（每 90 s）发现"网卡在但没有 IPv4"，2 次就把
`gemini-wifi-recover` 拉起来做"扫描 → 40 s 连接 → 驱动内部重启固件 → 重载模块 → 再连 40 s"，
`gemini-wifi-bestap`（每 5 分钟）还会额外 disconnect/up 一次。口袋里的体感就是持续发热、
掉电快 —— 这不是"没进休眠"，而是**第一轮醒过之后就再也没睡**。

### 判据

```sh
journalctl -b -t gemini-lid-power | grep -E "停止休眠循环|附近没有|进入 s2idle|已从 s2idle 返回"
journalctl -b -t gemini-wifi-recover -t gemini-wifi-watch | tail -20
```

出现 `停止休眠循环（再睡会打断固件下载、把网卡弄丢）` 就是这条。旧版本的日志。

### 修法（2026-11-17，用户态脚本）

1. `gemini-lid-power` 的 `wifi_wait_back()`：等待目的改为**"别在固件重下中途睡"**，
   不再要求"必须有 IPv4"：
   - 拿到地址 → 立刻继续睡；
   - 8 s 后仍无地址、且**附近没有任何已保存的 AP**（`nmcli ... device wifi list --rescan no`
     对不上 NM 里的无线档案）→ 直接继续睡，不空等；
   - 等满 `LID_SUSPEND_WIFI_WAIT` 也照样继续睡（日志会写清楚）。
   - **无论哪种情况都不再 `break` 出循环**，所以不会留下"整机醒着"的状态。
   - 新增 `wifi_busy()`：`/sys/kernel/debug/180f0000.wifi/recovery` 的读回调拿 `wifi->lock`，
     而恢复流程整段持有它 —— 读它卡住（`timeout 2 cat` 超时）就说明正在重下固件，
     这时再多等（最多 30 s）才睡，避免老的 -108 fence。
   - 无 AP 时把 RTC 间隔直接拉到上限（`LID_SUSPEND_MAX_IV`，默认 1800 s），少醒几次。
2. `gemini-wifi-watch`：**合盖期间直接跳过**（`/run/gemini-lid-power.state` 存在），
   并且"附近没有已保存的 AP"时不算故障，清掉 strike 直接退出。
3. `gemini-wifi-recover`：网卡在但没有地址、且附近没有已知 AP 时，只记一行日志就退出，
   不做扫描/驱动重启/重载（那些动作在没有覆盖范围时纯属发热）。
4. `gemini-wifi-bestap`：未连接 + 附近没有已知 AP 时跳过，不再 disconnect/up 折腾。

### 验证

离线单测（`known_ap_in_range` + `wifi_wait_back`，假 `nmcli`/`ip`/`timeout`/`ls`）：

| 场景 | 结果 |
| --- | --- |
| 附近无 AP、netdev 在、驱动空闲 | 8 s 后返回，`WIFI_WAIT_NOAP=1`，继续睡 |
| 附近无 AP、驱动 `recovery` 读卡住 | 一直等到恢复结束，再多等 ≤30 s 才返回 |
| 附近无 AP、netdev 还没回来 | 等满 `LID_SUSPEND_WIFI_WAIT` 后照样睡 |
| 有已知 AP 但没有 IPv4 | 等满 `LID_SUSPEND_WIFI_WAIT` 后照样睡（不再 break） |

设备侧部署：把四个脚本 `install -m755` 到 `/usr/local/bin/` 即可（`gemini-lid-power`
由 `gemini-lid-watch` 每次合盖/开盖重新 exec，不需要重启服务）。

## 一次 resume 失败就让 s2idle 永久失效（2026-11-17，`mt6797-dvfsp-handoff`）

B 机放在口袋里"越来越热"，查下来不是没合盖，而是**第一次 RTC 醒来之后系统再也睡不下去**。

### 证据链

```
12:06:10  合盖 → 进入 s2idle（开机才 4 s，late validation 还没到 45 s）
12:10:03  醒来；12:10:04 内核里：
            mt6797-dvfsp-handoff: suspend_late returned 0
            mt6797-dvfsp-handoff: state=ready late_validation=passed   ← late work 在此刻才跑
            mt6797-dvfsp-handoff: resume_early returns -112
            PM: failed to resume early: error -112
12:10:13  第二轮合盖 → 之后每一次 suspend_late 都 returns -112
12:15:08  gemini-lid-power: s2idle 连续失败，退回深省电（= 黑屏醒着）
12:16:53  WLAN 固件重下失败 -110 → radio fence
12:27:38  gemini-wifi-recover: 判定为 radio_fence → RECOVER_REBOOT → 重启
```

`-112 = EHOSTDOWN`，来自 `drivers/soc/mediatek/mt6797-dvfsp-handoff.c`。

### 根因（两个缺陷叠加）

1. **竞态**：`terminal_grant` 为 0 时 `suspend_late` 直接返回（不接管权限）；如果
   late validation（开机 45 s 后）恰好在**挂起/恢复途中**完成，它会把 permission 设成
   READY 并授予 grant，于是 `resume_early` 看到"该是 BLOCKED 却是 READY"，判为非法。
   只要第一次合盖发生在开机 45 s 内（我们的镜像就是这样，开机 15 s 就有桌面），必然踩到。
2. **失败是永久的**：上述错误路径把 permission 写成 `FAULTED`，而 `suspend_late` 只要
   看到权限不是 READY 就 `return -EHOSTDOWN`。于是**一个坏回合永久禁用系统休眠**，
   直到重启。合盖后整机黑屏却全速跑，Wi-Fi/HIF 反复自愈，最终 `-108` fence。

### 修法（内核 `4b506f1ec`，两台都要这个内核）

- 新增 `suspend_blocked`：只有 `suspend_late` 真的把权限 READY→BLOCKED 过，`resume_early`
  才做回收；否则直接返回（中途授予不再误判）。
- `suspend`/`resume` 的校验失败只 `dev_warn_ratelimited` 并**强制恢复 READY**，
  不再把状态机打成 `FAULTED` —— 休眠不该被一次校验失败永久否决。
- late work 在挂起进行中（`suspend_blocked`）不抢 READY，改由 `resume_early` 恢复权限后
  `kick` 一次（挂起期间不排定时器，免得每秒唤醒 CPU）。

### 验证（B 机，2026-11-17 13:0x）

| 场景 | 结果 |
| --- | --- |
| 开机 **13 s** 就 `gemini-suspend test 15`（故意落在 45 s late validation 之前） | `rc=0`，`state=ready`，日志里 `-112` 计数 **0** |
| 紧接着再睡一次 | `rc=0`（旧代码此时必然 `-112`） |
| 真实合盖（`lidsim.py closed 60`，LID_SUSPEND=1） | 13:05:18 睡 → 13:10:22 RTC 醒（300 s）→ 开盖 1023 亮度恢复，键盘解锁，`usb0` 地址补回 |
| `tools/device-acceptance-check.sh` | 129 OK / 1 WARN（醒来那两条自愈的 HIF fault）/ 0 FAIL |

排查命令：

```sh
journalctl -b -k | grep -E "dvfsp-handoff.*(suspend_late|resume_early|state=|failed to)"
cat /sys/bus/platform/devices/11015000.dvfsp-handoff/state     # 正常 ready；faulted/inconclusive 就是它
journalctl -b -k | grep -c "failed to suspend late"            # 必须是 0
```

`gemini-suspend` 现在在 s2idle 最终失败时会把上面的 state 和排查命令写进日志。
