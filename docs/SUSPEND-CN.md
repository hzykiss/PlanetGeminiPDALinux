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

## 合盖集成（默认关）

`/etc/gemini/lid-power.conf` 里 `LID_SUSPEND=1` 才启用：合盖 → 背光 0 → 深省电
（GPU/大核/键盘）→ `gemini-suspend enter <MAX_DARK_SEC>`；开盖由 `gpio-keys`（SW_LID，
`wakeup=enabled`）唤醒，然后走原来的恢复流程。

启用时会有两个自动保护：
- 合盖**不再关 WiFi/蓝牙**（`LID_WIFI/LID_BT` 被强制忽略）——否则合盖后就彻底联系不上；
- 上次休眠异常退出后，开机守卫会把 `LID_SUSPEND` 改回 0。

端到端实测（2026-11-09，`gemini-lid-power test 40`）：亮度 1023→0、GPU 钉 238 MHz、
cpu8/9 下线、键盘 unbind、进 s2idle、40 s 后 RTC 叫醒、开盖流程把 GPU/大核/键盘全部恢复。

## 还没验证

- **电池下的真实续航**（机器一直插着电，充电时量电流没意义）；
- **物理合盖/开盖唤醒**（需要人真的开合盖子；目前只验证了 RTC 唤醒与 wakeup 开关状态）；
- 长时间（>1 h）休眠后的 WiFi/蓝牙重连质量。

## 与「合盖省电」的关系（2026-11-09 晚定稿）

`gemini-config` 的「合盖省电」组里新增 **合盖真休眠**（`nonint do_lidsuspend 0|1`，
写 `/etc/gemini/lid-power.conf` 的 `LID_SUSPEND`，默认**关**）。

两者不是二选一，而是**真休眠优先**：

```
合盖 → 背光 0 → 关真休眠？
        ├─ 开 → 锁键盘 → arm 救生定时器 → s2idle（RTC 叫醒）
        │         └─ 休眠失败 → 退回下面的深省电
        └─ 关 → 深省电（GPU 钉 238 MHz / 大核下线或限频 / 可选关 WiFi·蓝牙）+ eco + 锁键盘
```

为什么真休眠时要跳过 GPU/大核/无线电：s2idle 把 SoC 整个停下来了，这些动作纯属多余，
而且关了 WiFi 就再也远程连不回来了。深省电**没有删除**——没有休眠时它仍是唯一的省电手段，
并且带着 15 分钟救生定时器（黑屏不动会自动点亮）和键盘锁。
