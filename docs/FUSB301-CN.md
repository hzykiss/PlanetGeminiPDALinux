# FUSB301（Type-C CC 控制器）—— 2026-11-14 补锁与挂起处理（补丁 0087）

## 症状与根因

- 日志里反复 `fusb301 1-0025: failed to poll Type-C status: -95`：
  **系统挂起时 i2c 总线已经停了，轮询工作项还在读控制器**，读失败返回 -EOPNOTSUPP。
- 唤醒（尤其 s2idle 之后）USB gadget 上不来：角色切换状态被上一次没读完的更新打乱，
  我们的临时对策是每次唤醒 unbind/bind 一次 `1-0025`（`gemini-suspend` 的
  `fusb301_bounce`）。这次把根因也补上了，bounce 留着当保险。
- "切到 sink-only 之后芯片还上报它之前在供电的那个 sink"：Mode 写入**不会结束一次
  attach**，驱动会把一个不存在的 partner 一直挂在端口上。

## 补了什么

| 改动 | 来自上游 | 作用 |
| --- | --- | --- |
| `struct mutex lock`，IRQ / 轮询 / probe / resume 都套上 | 0597、0605 | 两条路径不再同时写 typec 状态 |
| `struct device` 级 sleep PM ops：挂起时 `disable_irq` 或 `cancel_delayed_work_sync`，醒来补读一次 | 0631 | 消灭 -95 刷屏；唤醒后状态立刻是对的 |
| `fusb301_stop()` + `.shutdown`/remove：停更新、结束 host 角色、把控制器留在 sink | 0624 | 断电不丢模式，下一个跑的内核（或 twrp）不会继承一个 host 状态 |
| sink-only 口看到 `TYPE_SINK` 就当拔出 | 0623 | 不再挂着幽灵 partner |
| `typec_set_port_type()`（`class.c`/`typec.h`） | 0595 | 双角色口可以在启动时指定以哪个角色起步 |

没跟的：0598/0599/0605 里"重构角色切换/VBUS"的大段（我们这份驱动**本来就有**
`fusb301_set_vbus()`、`port_type_set`、host 电流、方向识别，而且它们依赖 0597 的
字段布局），以及 0596 的 bindings（我们的 yaml 里 interrupt 已经是可选的）。

## 验证

```bash
cat /sys/class/typec/port0/data_role      # 右口（MUSB host）：[host]
cat /sys/class/typec/port1/data_role      # 左口（gadget）：[device]
journalctl -b -k | grep -c "failed to poll Type-C"   # 应为 0（含一次挂起/唤醒之后）
gemini-suspend test 20 && cat /sys/class/udc/*/state  # configured
```

`gemini-suspend` 的 `fusb301_bounce` 仍然保留：它是"角色切换已经乱了"时的兜底，
平时不会触发到需要它的地步。
