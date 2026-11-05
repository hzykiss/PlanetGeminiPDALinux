# 开机为什么慢：46 秒的去向与修复

记录 2026-10-27 用 `initcall_debug` 实测的结果（Gemini PDA / linux-gemini 7.2.9 / Arch 镜像）。

## 结论

**46 秒几乎全部来自一个驱动的 probe**：

```text
[   48.157] probe of 11015000.dvfsp-handoff returned 0 after 46339390 usecs
```

`drivers/soc/mediatek/mt6797-dvfsp-handoff.c`：

```c
#define MT6797_DVFSP_LATE_DELAY_MS    45000   /* 45 s 后才采样 "late" */
#define MT6797_DVFSP_PROBE_TIMEOUT_MS 50000   /* probe 最多等 50 s      */
...
schedule_delayed_work(&handoff->late_work, msecs_to_jiffies(45000));
...
wait_for_completion_timeout(&handoff->terminal, 50000ms);   /* 阻塞 45 s */
```

它先让 I2C6（A72 的 DA9214 稳压器通道）进入 gated，然后**在 probe 里同步等 45 秒**，
等 `late_work` 做一次 “late” 快照比对，通过后才把状态置为 READY 并放行 I2C6
（`i2c6_policy=requires-ready`）。

## 排查过程（可复用）

```bash
# 1) 诊断 cmdline：panic=0 initcall_debug（见 out-gemini/p22-debug、p22-exp 的做法）
# 2) 抓 netconsole（EARLY 回放会带上前 48 秒的日志），然后：
grep -a "returned .* after" log | sed -E 's/.*initcall ([^ ]*) returned .* after ([0-9]+) usecs/\2 \1/' | awk '$1>20000' | sort -rn | head
# 3) initcall 都不慢 → 找 “probe of ... returned ... after N usecs”
grep -a "probe of .* after" log | sed -E 's/.*probe of ([^ ]*) returned .* after ([0-9]+) usecs/\2 \1/' | sort -rn | head
```

结果：974 个 initcall 最慢 256 ms，但 `probe of 11015000.dvfsp-handoff ... after 46339390 usecs`。
**教训：initcall_debug 会同时打印 `probe of ... after N usecs`，别只看 initcall 那一半。**

补充：`CONFIG_DRIVER_DEFERRED_PROBE_TIMEOUT=10` 和 `deferred_probe_timeout=0` 也曾被怀疑，
实测该参数对本机启动时间**没有影响**（空洞总量不变，只是合并），已从 cmdline 去掉。

## 修复（`patches/kernel/0004`）

不改变硬件安全语义，只把 45 秒的等待从**启动关键路径**上挪走：

- 新增模块参数 `probe_wait_late_ms`（默认 50000，保持原行为）；
- 设为 0 时 probe 立即返回，`late_work` 继续在后台做“late”验证；期间 I2C6 仍然
  gated，只有验证通过才放行（`i2c6_policy=requires-ready` 不变）；
- 镜像 cmdline 里加 `mt6797_dvfsp_handoff.probe_wait_late_ms=0`。

验证要点（下次开机时对照）：

```text
probe of 11015000.dvfsp-handoff returned 0 after ... usecs      ← 应只剩毫秒级
... 约 45 s 后（内核时间）：
mt6797-dvfsp-handoff 11015000.dvfsp-handoff: state=ready ... late_validation=passed i2c6_policy=requires-ready
```

也就是：**系统 5 秒进用户态，I2C6/DA9214 在 ~50 秒时由后台验证通过后放行**。
如果 late 验证失败（日志出现 `late-revalidation-failed`），说明运行中状态漂移，
那属于硬件/时钟问题，与本改动无关。

## 如果还想再快

剩余的 ~2 秒花在 `mt6351_accdet_work`（耳机检测）和早期 probe 上，已接近内核本身的下限。

## 补充：I2C6 的延迟重试（`patches/kernel/0005`）

不再阻塞 probe 之后，I2C6 的 guard 会因为「handoff 还没 READY」而让
`i2c-mt65xx` probe 直接失败（`-EHOSTDOWN`），等于整个开机都拿不到 I2C6
（A72 的 DA9214 通道）。`0005` 把这条路径改成：

- `i2c6` guard 未通过时返回 `-EPROBE_DEFER`（打印 `handoff=pending`），而不是失败；
- `late_work` 把状态置为 READY 后调用 `bus_rescan_devices(&platform_bus_type)`，
  让仍在 deferred 列表里的 i2c6 立刻重试成功。

结果：**开机 3.4 秒进内核用户态，I2C6 在 ~45 秒 late 验证通过后自动补上**，
两边都不牺牲。若不需要 I2C6（A72 相关功能目前未启用），这一步也可省略。

## 实测对比

| 版本 | 内核到 initramfs | 到 multi-user |
| --- | --- | --- |
| 原始（probe 阻塞 45 s） | 46.3 s | ~56 s |
| `probe_wait_late_ms=0` | **3.4 s** | **~14 s** |

## 启动 logo（企鹅）与控制台安静模式

`CONFIG_LOGO=y` + `CONFIG_LOGO_LINUX_CLUT224=y` 本来就在内核里（SMP 时每个在线
CPU 画一只企鹅），之前看不到是因为 cmdline 有 `ignore_loglevel`——所有内核消息
都打到 VT，启动日志把 logo 冲走了。

现在 cmdline 改成 `quiet loglevel=4`（去掉 `ignore_loglevel`）：

- 屏幕上只留 warning/error 级别的消息，**企鹅停在顶部**，登录提示出现在下面；
- 进入用户态后 VT 不会再被 info 级内核日志刷屏；
- 完整日志照旧：`EARLY ...` 回放把整个 ring buffer 以默认（warning）级别重新注入，
  netconsole 仍然能拿到整轮启动日志；pstack/pstore 也不受影响。

运行时切换：

```sh
gemini-loglevel quiet      # 回到安静（4，清掉 ignore_loglevel）
gemini-loglevel verbose    # 全量（8 + ignore_loglevel=Y），bring-up 时用
gemini-loglevel status
```

如果 Linux 交互终端下想临时盯内核打印，`gemini-loglevel verbose` 后再
`dmesg -w` 即可。

## VT 日志的代价（重要）

DRM fbdev（`drm_fbdev_shmem`）没有实现 `FBINFO_HWACCEL_YPAN`，fbcon 每次滚屏
都要整屏重贴：2160x1080x4 = **9.3 MB**，实测约 **11-16 ms/行**。

| 打到 VT 的行数 | 额外启动时间 |
| --- | --- |
| ~2000（`loglevel=8 ignore_loglevel`，全量） | **+32 s** |
| ~465（`loglevel=6`，err+warn+notice，当前默认） | ~+5 s |
| ~6（`loglevel=4`，仅 err） | ~+0.1 s |

同时，initramfs 的 `EARLY`/`PREVBOOT` 回放如果用 `/dev/kmsg` 注入，也会**再刷一遍
VT**（又是 +30 s）。现在改成直接走 UDP 把整段日志发给宿主机
（`initramfs/init: send_to_collector()`），VT 完全不受影响；UDP 不可用时才回退到 kmsg。

结论：

- **屏幕**：企鹅固定顶部，下面滚动 err/warn/notice 级别的启动消息，用户态起来后
  `gemini-quiet-console` 把它静音（`console_loglevel=1`、清 `ignore_loglevel`）。
- **完整日志**：netconsole（实时 + 启动时整段 UDP dump）、`dmesg`、`journalctl`。
- 想在屏幕上看到 info 级：`loglevel=7` 重打包（多约 6 秒），或运行时
  `gemini-loglevel verbose` 之后 `dmesg -w`。

## 早期日志转发移到用户态

busybox `nc` 在 initramfs 里把 ~1000 行 ring buffer 推给宿主机要 ~4 秒（阻塞
switch_root）。现在改由 `gemini-early-log-forward.service` 在用户态完成：实测
`real 0m0.145s`，initramfs 只保留 pstore 回放。

时间线（实测，loglevel=6 默认镜像）：

```text
0.87 s  DRM + 企鹅就绪
0.96 s  Run /init
0.99 s  netconsole 启用（[gemini-init] 里程碑）
~1.0 s  pstore 回放（空则立即返回）
5.34 s  rootfs 挂载 + switch_root   ← 之前这里被 busybox nc 拖到 5.0 s
16.0 s  到 multi-user
```

## 可刷变体

| 目录 | cmdline | 说明 |
| --- | --- | --- |
| `out-gemini/p22-info/` | `loglevel=7` | **默认**：err/warn/notice/info 上屏（约 1000 行 / 约 11 s） |
| `out-gemini/p22-fastest/` | `loglevel=1` | 最快：VT 几乎不打印，约 11–12 s 到 multi-user |

两者除 console loglevel 外完全一致：企鹅固定顶部、netconsole + 启动日志 UDP 转发、
`gemini-quiet-console`、关机时自动 verbose、`gemini-i2c6-late-probe`、WiFi 补丁。
完整日志始终可用：netconsole、`dmesg`、`journalctl -b`（journal 已持久化）、
`gemini-loglevel verbose`。

## 关机日志与 logo 的两个坑

1. **关机日志"丢失"**：`gemini-quiet-console` 把 `console_loglevel` 降到 1，而
   netconsole 也受这个过滤，所以关机序列既不上屏也不发到宿主机。
   `gemini-verbose-on-shutdown.service` 用 `Conflicts=shutdown.target` +
   `ExecStop=/usr/local/bin/gemini-loglevel verbose` 在关机一开始恢复全量日志；
   另有 `journald.conf.d/10-persistent.conf`（`Storage=persistent`，上限 128M），
   重启后可 `journalctl -b -1` 回看上一轮的关机过程。
2. **logo 在 ~8 秒消失**：`getty@.service` 默认 `TTYVTDisallocate=yes`，在 agetty
   启动前把 VT 释放掉（清屏）。drop-in
   `getty@.service.d/10-keep-boot-logo.conf` 设 `TTYVTDisallocate=no`，
   logo 保留在顶部、登录提示出现在下方。

## 为什么 logo 会"进入多用户前消失"

`systemd-vconsole-setup.service` 在启动约 12 秒（用户态早期）按
`/etc/vconsole.conf` 应用控制台字体（`FONT=ter-v16n`）。设置字体走
`KDFONTOP/PIO_FONT`，会重置 VT —— 屏幕被清空，fbcon 为 logo 保留的顶部行也随之
失效，于是企鹅在 getty 启动前消失。

修法：`/etc/vconsole.conf` 里**不再设置 FONT**（内置 8x16 与 `ter-v16n` 的字符
尺寸相同，观感不变）。需要 Unicode 字形时登录后 `setfont ter-v16n` 即可（同样会
清屏）。

如果以后确实要在启动阶段就换字体，只能接受 logo 被清掉，或者另做一个用户态
"画 logo"的工具（当前不需要）。

## 最终实测（2026-10-27，默认 loglevel=7 镜像）

```text
Startup finished in 5.880s (kernel) + 10.821s (userspace) = 16.701s

### 2026-11-05：NextKDE 镜像的两条开机纪律（实测 13.7 s）

```text
Startup finished in 1.667s (kernel) + 12.013s (userspace) = 13.680s
multi-user.target @11.9s    getty@tty1 @11.9s    plasma-kwin_wayland @19s
```

之前同一台机报 51 s，原因是**一个 helper 的 oneshot 把 multi-user.target 拖住了 42 s**：
`gemini-cpufreq.service` 要等 A72 的 `policy8`（`gemini-a72-online` 提交 PSCI CPU_ON 之后，
约 45–50 s 才出现）才动手。两条规则，凡是"要等硬件/要轮询"的 helper 都适用：

1. **不要 `WantedBy=multi-user.target`**：oneshot 会被排在 multi-user.target 之前，
   getty → KWin → 桌面跟着一起晚。改由 `xxx.timer` 拉起，multi-user.target 立刻达成（11.9 s）。
2. **timer 的 `OnBootSec` 要放在开机事务结束之后**（这里取 45 s）。如果设成 3 s，
   服务会在开机事务里排队，`systemctl is-system-running` 会一直回答 `starting`
   直到 helper 放弃等待（实测到 50 s 才变 `running`）；45 s 时开机已记账完毕
   （12 s），而这个 helper 真正要等的 policy8 也刚好出现，于是状态与功能两全。

另外镜像里的 journald 现在有上限（此前完全没配，默认是文件系统 10% ≈ 5.7 GB，
实测已经攒到 87–102 MB）：

```ini
# /etc/systemd/journald.conf.d/50-gemini.conf
[Journal]
SystemMaxUse=64M
SystemMaxFileSize=16M
```

生效后 `journalctl --disk-usage` 从 101.9 MB 立刻回落到 62.2 MB。

multi-user.target @10.786s
```

- 内核 5.9 s 里约 4 s 是把启动日志以 UDP 交给宿主机的开销（可在 initramfs 里关掉）；
- 用户态 10.8 s 由 mmc/udev/wifi/NetworkManager 构成；
- `gemini-dvfsp-late-probe`（约 45 s）与 `gemini-time-sync` 都是 `Type=simple`，
  不进入启动关键路径，也不再计入 `systemd-analyze`；
- 无失败单元。

### 已知遗留

| 项 | 状态 |
| --- | --- |
| cpuidle | ❌ 没有 idle 状态（DT 未描述 PSCI/SCPSYS 的低功耗态），CPU 空闲时不会降压降频 |
| suspend/resume | ❌ 未实现（SPM/时钟/唤醒源不完整） |
| A72 (cpu8/9) | ⚪ 默认离线（`maxcpus=8` + GEMINI_A72_CI9_M39 策略） |
| `iw dev wlan0 link` | ⚠️ 驱动未实现 station dump，只显示 SSID/RX 字节，没有 signal/bitrate |
