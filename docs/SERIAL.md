# 串口控制台（USB UART）

主线内核在 Gemini 上目前没有可用的显示和 USB，**串口是唯一的交互方式**。
Gemini 支持 MediaTek 的 USB UART 模式：preloader 检测到特定接线后，会把
USB-C 口切换成 UART，而不是 USB。

## 1. 需要的材料

- USB-C 转 USB-A 转接头（或 USB-C 转 USB-A 线）
- 一根 **四线** USB-A 线（VCC / GND / D- / D+，充电线通常只有两根，不行）
- USB 转 TTL 串口线（FTDI，3.3 V）
- 4 个杜邦线/接线端子

## 2. 接线

把 USB-A 线剪断，按标准 USB 颜色接线：

```
USB-A 红线 (VCC)  -> FTDI VCC
USB-A 黑线 (GND)  -> FTDI GND
USB-A 白线 (D-)   -> FTDI TX
USB-A 绿线 (D+)   -> FTDI RX
```

即 **Data- 接 TX，Data+ 接 RX**（交叉）。

> VCC 必须接：preloader 靠它检测“这是 UART 线”。只接 D+/D-/GND 不会
> 切换模式。
>
> 数据线是 3.3 V USB 电平，不要直接接 1.8 V 的板载 UART 焊点。

## 3. 使用

1. Gemini 关机；
2. 把 USB-C 转接头插到 Gemini 左侧 USB 口；
3. FTDI 插到电脑；
4. 打开终端，波特率 **921600 8N1**：

```bash
picocom -b 921600 /dev/ttyUSB0
# 或
miniterm.py /dev/ttyUSB0 921600 -f direct
# 或
screen /dev/ttyUSB0 921600
```

5. 给 Gemini 上电（或插上 USB-C），应立即看到 preloader 输出；
6. 需要进入 recovery 时，在出现 LK 版本信息前按住 ESC。

## 4. 内核控制台

我们的内核命令行固定为：

```
console=ttyS0,921600n8 console=ttyAMA0,115200 console=tty0 loglevel=7 ...
```

- Gemini：`ttyS0` 就是 UART0（`0x11002000`），921600 8N1；
- QEMU 测试：`ttyAMA0` 用于虚拟机；
- `tty0` 用于 framebuffer 控制台（如果 simplefb 成功）。

登录后检查：

```bash
cat /proc/cmdline
dmesg | head -50
```

## 5. 没有输出怎么办

1. 确认 VCC 接线，换一根四线 USB 线；
2. 确认波特率是 921600，不是 115200；
3. 先给 FTDI 上电，再插 Gemini；
4. 换 USB-C 方向/转接头（有些转接头只通一边）；
5. 试试从 recovery 启动（按住 ESC），正常启动模式可能不初始化 UART；
6. 用示波器/逻辑分析仪看 D-/D+ 是否有波形。

## 6. 参考

- Omegamoon: MediaTek USB-UART on Gemini-PDA
  <http://www.omegamoon.com/blog/index.php?entry=entry180626-210224>
- Jasu: docs/USB-UART.md
  <https://github.com/Jasu/gemini-pda-buildroot/blob/master/docs/USB-UART.md>
