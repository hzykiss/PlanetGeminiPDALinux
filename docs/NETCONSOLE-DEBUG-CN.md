# 通过 netconsole 抓 Gemini 启动日志（调试手册）

本工程把 MT6797 的 USB gadget（`g_ether`，带 RNDIS/CDC）当作调试链路：
设备侧的 initramfs 在内核里挂一个 **netconsole** 目标，把所有 `printk`
以 UDP 形式从 `usb0` 发到宿主机；宿主机只要开一个 UDP 监听就能实时看到
日志，不需要串口、不需要屏幕、不需要能登录系统。

本文是操作手册：宿主机怎么准备、设备侧已经配置了什么、抓不到包时按什么
顺序排查、以及看到日志后如何定位卡死位置。

---

## 1. 拓扑与地址（已固化在镜像里）

**2026-11-17 起 gadget 身份是每台不同的**（`CONFIG_USB_ETH=m` + `gemini-usb-mac`）：
设备的 `usb0` = `02:0a:<eMMC serial>`，宿主机那侧网卡 = `02:0b:<serial>`，
USB 序列号 = `GEMINI-<SERIAL>`。以前 cmdline 里写死 `42:00:15:19:82:01/00`，
两台一模一样，宿主机两个口只能靠手写 `/32` 路由区分（经常指错、白等十几分钟）。

| 设备 | eMMC serial | 设备 `usb0` MAC | 宿主网卡 MAC | 设备地址 | 宿主机地址 |
| --- | --- | --- | --- | --- | --- |
| A | `0x22da8f3a` | `02:0a:22:da:8f:3a` | `02:0b:22:da:8f:3a` | `10.15.19.82/24` | `10.15.19.1/24` |
| B | `0x5b3ff93b` | `02:0a:5b:3f:f9:3b` | `02:0b:5b:3f:f9:3b` | `10.15.20.83/24` | `10.15.20.1/24` |

宿主侧用 `sudo tools/nm-gadget-addresses.sh` 建两个**按 MAC 绑定**的 NM 档案
（`gemini-gadget-a`/`-b`，各只带自己的 /24），换 USB 口也不影响。设备侧
`gemini-usb-mac` 在 rootfs 里也会写一遍 `/etc/modprobe.d/10-gemini-usb-gadget.conf`
并 `modprobe g_ether`（initramfs 里已经先加载过一次，所以正常开机是它先到）。

```text
Gemini A/B (linux-gemini 7.2.9)
  usb0  A: 10.15.19.82/24   B: 10.15.20.83/24
     |  USB-C（gadget 口）+ 数据线
  host NIC  MAC 42:00:15:19:82:00
       UDP 6666  <--  netconsole（两个源地址都发到同一端口）
       TCP 2323  -->  initramfs busybox nc shell（A/B 各自的地址）
```

设备侧参数来自两处，改之前先确认它们一致：

| 位置 | 内容 |
| --- | --- |
| `patches/config/gemini-arch-linux-gemini.fragment` | `CONFIG_CMDLINE_FORCE=y`（cmdline 里**不再**有 `g_ether.*`，MAC 改由模块参数给）、`CONFIG_USB_ETH=m`、`CONFIG_CONFIGFS_FS=y`（`NETCONSOLE_DYNAMIC` 依赖它） |
| `initramfs/init` | `detect_usb_address()` 按 serial 选 `10.15.19.82/24`（A）或 `10.15.20.83/24`（B）；`load_usb_gadget()` 用同一套派生规则 `modprobe g_ether dev_addr=02:0a:<serial> host_addr=02:0b:<serial>`；`nc -lk -s $USB_ADDR -p 2323`；netconsole target0 的 `local_ip=$USB_ADDR`、`remote_ip=$HOST_ADDR`、`remote_mac=02:0b:<serial>`、双向端口 6666 |

> 换 USB 口不再影响谁是谁：NM 档案按**宿主网卡 MAC**（`02:0b:<serial>`）匹配，
> 地址跟着设备走。以设备 `dmesg | grep 'usb gadget:\|usb address'` 打印的
> serial/MAC/地址为准。

内核配置（`out-gemini/kernel/.config` 里可复核）：

```text
CONFIG_NETCONSOLE=y
CONFIG_NETCONSOLE_DYNAMIC=y          # configfs 运行期改参数
CONFIG_NETCONSOLE_EXTENDED_LOG=y     # 报文带 /dev/kmsg 风格的扩展头
CONFIG_NETPOLL=y
CONFIG_USB_ETH=m / CONFIG_USB_ETH_RNDIS=y   # 模块！MAC 要按序列号每台不同
CONFIG_CONFIGFS_FS=y                       # 否则 NETCONSOLE_DYNAMIC 编不进来
```

> `CONFIG_NETCONSOLE_EXTENDED_LOG=y` 意味着每个 UDP 报文都不是纯文本，
> 而是 `<facility<<3|level>,<seq>,<ts_usec>,<c|->[,caller=..];<正文>`
> （格式定义见内核 `kernel/printk/printk.c: info_print_ext_header()`）。
> `tools/netconsole-listen.py` 会自动剥掉这段头并显示内核单调时间戳。

---

## 1b. 内核 netconsole 在这个内核上的实际行为（2026-11-17 实测）

7.3.4 的 netconsole 换成了 nbcon console（`netcon_ext0` / `netcon0`，回调
`write_thread`/`write_atomic`），实际行为是：

- **动态目标能建起来**，但前提是 `CONFIG_NETCONSOLE_DYNAMIC=y` ——它依赖
  `!(NETCONSOLE=y && CONFIGFS_FS=m)`，所以 **`CONFIG_CONFIGFS_FS` 必须是内建**。
  7.3.4 移植时 configfs 变成模块，动态目标根本没编进来（initramfs 里报
  `netconsole: configfs target missing`），已修。
- 修好后 `/proc/consoles` 里会看到 `netcon_ext0`，**链路起来之后**的 printk 会实时
  以扩展格式（`<6> ...` + ` SUBSYSTEM=/DEVICE=` 行）发到宿主 UDP 6666。
- **开机头 1-2 s 的日志仍然拿不到**：那时宿主机侧的 RNDIS 网卡还没 up，包直接丢；
  netconsole 不会重发。要拿完整启动日志用下面的用户态转发器。

### 用户态转发器 `gemini-forward-early-log`

```bash
gemini-forward-early-log --once      # 开机时由 unit 调用：整段 dmesg 发到宿主 6666
gemini-forward-early-log --follow    # 常驻实时转发（journalctl -k -f）
gemini-forward-early-log --status    # 只打印 device/host/端口与 nc 是否存在
```

unit：`gemini-early-log-forward.service`（`Type=exec`，`WantedBy=multi-user.target`）。
实现要点（都是踩过的坑）：

- **设备上没有 `nc`**（Arch 基础包不带），所以走 python3；旧镜像有 nc 时才回退。
- **发送要节流**（每包 2 ms）：RNDIS 的接收队列很小，一次灌 1000 个包宿主要丢掉
  大半（实测只收到最后 73 行）。
- **要重发**（attempt 1/2/3/4/5，间隔 0/5/15/30/60 s）：开机瞬间宿主网卡可能还没
  up，第一轮会全丢。有了重发，开机日志（含 initramfs 的 `gemini-init:` 行）能完整到宿主。
- `Type=exec`：脚本可能要等 `usb0` 出现/拿到地址，但开机不能等它。

宿主侧照旧：`tools/netconsole-listen.py --out /tmp/boot.log`（两个源都收，
按 `[A/10.15.19.82]` / `[B/10.15.20.83]` 标）。

---

## 2. 每次调试的标准流程（5 步）

### 第 1 步：连好线，先看宿主机有没有认到两个 USB 网卡

两台设备的 USB-C 数据口接到宿主机。宿主机上：

```bash
lsusb | grep -i -e gadget -e ethernet     # 期望两个 RNDIS/Ethernet Gadget (0525:a4a2)
dmesg | tail -20                          # 期望 cdc_ether / rndis_host 绑定成功
ip -br link | grep 42:00:15:19:82:00      # 期望两个网卡（u1 / u5）
```

取网卡名（下面的命令都把它们存进变量；没有两个就说明线/口不对）：

```bash
NICA=$(ip -br link | awk '$3=="42:00:15:19:82:00"{print $1}' | grep -E 'u5' | head -n1)
NICB=$(ip -br link | awk '$3=="42:00:15:19:82:00"{print $1}' | grep -E 'u1' | head -n1)
echo "A=$NICA B=$NICB"    # 例如 A=enp0s20f0u5 B=enp0s20f0u1
```

如果 MAC 不是 `42:00:15:19:82:00`（有些主机会用随机 MAC），要么临时改：

```bash
sudo ip link set "$NIC" down
sudo ip link set "$NIC" address 42:00:15:19:82:00
sudo ip link set "$NIC" up
```

要么直接让设备侧改发广播 MAC（见 5.4）。**MAC 不对是“宿主机收不到任何包”
最常见的原因。**

### 第 2 步：给两个宿主机网卡配 A/B 的 /24

```bash
sudo tools/netconsole-host-setup.sh
# 等价于：
#   sudo ip addr replace 10.15.19.1/24 dev "$NICA"
#   sudo ip addr replace 10.15.20.1/24 dev "$NICB"
#   sudo ip link set "$NICA" up
#   sudo ip link set "$NICB" up
ip -br addr show "$NICA" "$NICB"
```

设备侧 `local_ip` 必须是 `usb0` 上的地址（内核会校验，不匹配时 netconsole
直接拒绝启用），所以宿主机用同一 /24 的 `.1`，不要用设备地址本身。

### 第 3 步：**先**起监听，再给设备上电

`tools/netconsole-listen.py` 会加上宿主机时间、显示内核时间、统计丢包并落盘：

```bash
make netconsole
# 等价于：python3 tools/netconsole-listen.py --out logs/netconsole-$(date +%H%M%S).log
```

不想用脚本时，最小可用命令：

```bash
socat -u UDP-RECV:6666 -            # 原样输出（本机已装 socat）
nc -u -l -p 6666                    # 需要先装：sudo pacman -S --needed openbsd-netcat
```

也可以先自检监听端（不接设备也能验证 6666 收包正常）：

```bash
python3 tools/netconsole-listen.py --selftest --no-check
```

### 第 4 步：上电/复位设备，观察日志里程碑

正常时应在几秒内依次出现（时间戳是内核单调时间）：

| 期望日志 | 含义 |
| --- | --- |
| `usb address: serial=... local=10.15.x.y host=10.15.x.1` | 按 eMMC serial 选中的 A/B 地址 |
| `usb0=ready 10.15.19.82/24`（A）或 `10.15.20.83/24`（B） | gadget 网卡就绪（`start_usb_debug`） |
| `netconsole=enabled usb0 <A/B>:6666 -> <host>:6666` | target0 已启用，**从这里开始才有 UDP 日志** |
| `Gemini PDA initramfs, kernel 7.2.9-gemini-...` | initramfs 主流程开始 |
| `display=activated gate=...` | `14000000.syscon/activate_drm` 写入成功 |
| `root=` / `switch_root` 相关 | 找到 GEMINIROOT 并切换根 |
| systemd 的 `[ OK ]` / `systemd[1]: ...` | 已进入用户态（netconsole 继续工作） |

**注意**：netconsole 只转发“启用之后的” printk。启用之前的内核启动
（含 USB gadget 自己的 probe）要看的话，用第 5 步的“回放”。

### 第 5 步：归档

```bash
ls -lt logs/netconsole-*.log | head        # 脚本默认落在 logs/
```

排查结论请连同 `logs/netconsole-*.log` 一起贴到 issue/提交里；
`logs/` 已在 `.gitignore` 中，不会被误提交。

---

## 3. 回放“netconsole 启用之前”的启动日志

`/dev/kmsg` 里的历史记录不会自动重发。启用 target0 之后，可以把环形
缓冲区里的早期日志重新注入一次（它们会以 user facility 重新打印，
因此会出现在 netconsole 上）：

在设备的 `nc 2323` shell（或串口 shell）里执行（逐行注入，避免一次写入被截断）：

```sh
dmesg | while IFS= read -r line; do printf '%s\n' "$line" > /dev/kmsg; sleep 0.02; done
```

要点与限制：

- 需要内核允许写 `/dev/kmsg`（默认允许），注入后的记录 facility 为
  user，时间戳是“现在”，只能看内容不能看原始顺序时间；
- 每行一条，注入太快要加 `sleep`，否则 netconsole 会丢包
  （脚本会打印 `[+N dropped]`）；
- 只回放 `printk` 环形缓冲区里还留着的部分（`log_buf_len=1M`）；
- **bootloader（LK/preloader）和内核解压阶段的输出永远抓不到**，
  这部分只能靠串口（见第 6 节）。

---

## 4. 重启之后取证：pstore / ramoops（上一轮日志）

netconsole 只能看“还在跑”的内核。卡死/panic 之后设备重启（`panic=5` 或
watchdog），**上一轮的内核控制台日志留在 ramoops 里**：DT 已经保留了
Gemian 同款区域（`0x44410000` + `0xe0000`，console `0x10000`），内核配了
`CONFIG_PSTORE_RAM=y` + `CONFIG_PSTORE_CONSOLE=y`，所以不用串口也能事后看。

三条读取路径（按先到后到）：

1. **initramfs 自动回放**：本镜像的 `/init` 在 netconsole 起来之后会
   `mount -t pstore`，把 `console-ramoops*` 逐行重新注入 kmsg，前缀
   `PREVBOOT `。也就是说**刷完新镜像开机时，宿主机 netconsole 里会先出现
   上一次启动的日志**。看到 `pstore=replayed lines=N` 就说明拿到了。
2. **设备上直接看**（还没被 systemd 收走之前）：
   ```sh
   mount -t pstore pstore /sys/fs/pstore 2>/dev/null
   ls -l /sys/fs/pstore/
   cat /sys/fs/pstore/console-ramoops-0
   ```
3. **用户态归档**：systemd-pstore.service 开机会把上面的内容搬到
   `/var/lib/systemd/pstore/<boot-id>/`（并清空 ramoops 区），所以进系统后：
   ```sh
   ls -lR /var/lib/systemd/pstore/
   journalctl -b -1 --no-pager | tail -200      # 若持久化日志已启用
   ```
   本镜像默认 journal 是易失的（`/run/log/journal`），重启即丢，
   pstore 是唯一还能拿到上一轮内核日志的地方。

限制（来自同类工程的实测）：

- **只跨“热复位”保留**：`reboot`/panic/`sysrq-b`/watchdog 复位都行；
  **拔电池/长按断电这种冷启动会丢**；
- 只有一个 console 区（64 KiB），日志按环形覆盖，panic 前的尾部最可靠；
- `systemd-pstore` 搬走并清空之后，ramoops 就空了，别指望第二次重启还在。

配合 `panic=5` 的推荐用法：卡死 → 设备自己复位 → 下一轮开机时宿主机
netconsole 里自动出现 `PREVBOOT ...` 的上轮日志 → 再对照第 6 节定位。
需要在现场停住不复位时，把 cmdline 的 `panic=5` 改成 `panic=0`
（`patches/config/gemini-arch-linux-gemini.fragment` 里改完重打包 p22），
或在 `nc 2323` shell 里先 `cat /sys/fs/pstore/console-ramoops-0` 再动手。

## 5. 抓不到包时的排查顺序

按下面顺序走，每步都有判据，不要跳步。

### 5.1 宿主机有没有收包能力

```bash
ss -lunp | grep 6666                    # 监听是否真的在
sudo pacman -S --needed tcpdump         # 可选
sudo tcpdump -ni "$NIC" -vv udp port 6666
```

`tcpdump` 能看到包、`socat` 看不到 → 端口/UDP 校验问题；
`tcpdump` 也看不到 → 继续下面几步（问题在设备侧或链路）。

### 5.2 防火墙

宿主机若启用 firewalld/ufw/nftables，放行 UDP 6666：

```bash
sudo firewall-cmd --add-port=6666/udp        # firewalld
sudo ufw allow 6666/udp                      # ufw
```

### 5.3 设备侧 target 状态（通过 nc 2323 shell）

```bash
nc 10.15.19.82 2323            # A 的 initramfs/busybox shell
nc 10.15.20.83 2323            # B 的 initramfs/busybox shell
```

进去后：

```sh
T=/sys/kernel/config/netconsole/target0
cat $T/enabled $T/dev_name $T/local_ip $T/remote_ip $T/remote_mac
cat $T/transmit_errors          # 发送失败计数，持续增长说明 netpoll 发不出去
ip -br addr show usb0
ip -s link show usb0            # TX packets 是否在增长
dmesg | grep -i -e netconsole -e netpoll -e usb0
```

判据：

- `enabled` 不是 1 → initramfs 里启用失败，`dmesg` 会有
  `netconsole: ...` 的错误行（常见：`local_ip is not set`、
  `interface usb0 does not exist`、`invalid local port`）；
- `transmit_errors` 一直在涨 → 包发出去了但对端不可达（MAC 错、IP 错）；
- `usb0` 没有地址 → `start_usb_debug` 失败，先解决 gadget 本身。

### 5.4 remote_mac 不可靠时直接发广播

RNDIS/CDC 的 MAC 有时会被主机改写。把远端 MAC 改成广播最省事：

```sh
T=/sys/kernel/config/netconsole/target0
echo 0 > $T/enabled             # 启用状态下不允许改参数
echo ff:ff:ff:ff:ff:ff > $T/remote_mac
echo 1 > $T/enabled
```

（宿主机若开了 `rp_filter` 或网卡处于非混杂模式，广播帧照样能收到。）

### 5.5 接口名不是 usb0

内核 gadget 侧固定叫 `usb0`（`g_ether` 在设备端），但如果换成
`usb1`/`enp*`，重配：

```sh
T=/sys/kernel/config/netconsole/target0
echo 0 > $T/enabled
echo usb1 > $T/dev_name
echo 10.15.19.82 > $T/local_ip   # B 用 10.15.20.83
echo 1 > $T/enabled
```

### 5.6 有日志但断续、丢包严重

netconsole 走 `netpoll`：**中断上下文、无重传、无流控**，USB gadget 又
是慢链路。表现就是脚本里的 `[+N dropped]`。

- 正常：启动前期几十条、`systemd` 阶段成百上千条，偶发丢几条可接受；
- 严重：把 `loglevel=8 ignore_loglevel` 临时降为 `loglevel=7`
  （改 cmdline 需重新打包），或只关注 `dmesg | grep -i error`；
- 采集“卡死现场”时不要同时跑 `dmesg | while ... > /dev/kmsg` 回放，
  两类流量会互相淹没。

### 5.7 什么日志都没有，2323 也连不上

说明根因在 initramfs 之前：内核没起来、`rdinit=/init` 没跑到、
或 USB 设备模式根本没枚举（`lsusb` 里没有 Gadget）。此时唯一可靠的
手段是 **串口**（左侧 USB 口切 UART 模式，`ttyS0,921600n8`，见
`docs/SERIAL.md`），以及重刷镜像（见 `docs/ARCHLINUX-X25-X27-WIFI-SPFLASH-CN.txt`）。

---

## 6. 读懂日志与定位卡死点

`tools/netconsole-listen.py` 会按源地址给每行加 `[A/10.15.19.82]` 或
`[B/10.15.20.83]` 标签，并按 **每个设备** 分别统计序号缺口（两台设备的
sequence 是独立的）。输出形如：

```text
15:11:37.257 [ 1.000000] <6> [    0.000000] Booting Linux on physical CPU 0x0
                          ^内核时间   ^level   ^消息正文
```

定位卡死的标准做法：

1. 找到日志**最后一行**，记下内核时间（例如 `[   12.345678]`）；
2. 在 `logs/netconsole-*.log` 里搜该驱动/子系统关键字：

   ```bash
   grep -nE 'mt6797|wmt|wifi|drm|dsi|aw9523|mmc|usb|dwc3|watchdog|hang|timeout|Unable to handle' \
       logs/netconsole-*.log | tail -40
   ```

3. 对照代码位置：`sources/linux-gemini/`（7.2.9 树）；
4. 如果最后一行之后**完全没有**新日志且设备重启（`panic=5` 生效），
   说明是硬挂 + watchdog 复位 → 采集一次 `nc 2323` 里的 `dmesg`，
   或改用串口抓完整输出；
5. 如果日志还在继续但系统“看起来卡住”，说明用户态卡住（systemd 单元
   超时、`gemini-wifi.service` 等）：这时 netconsole 仍会给出内核侧
   信息，用户态用 `journalctl -b` 在设备上取。

常见的“已知噪音”，不要误判：

- `KIdleTime`/`watchdog` 之类重复打印；
- 蓝牙相关提示（`hci_mt6797`/`btmtk` 默认不自动加载，`gemini-bt load` 手动加载）；
- `usb0: ... link up/down` 抖动（RNDIS 重新枚举）。

---

### 6.1 实战案例：`modprobe cfg80211` 把系统打崩（2026-10-26）

netconsole 抓到的一条真实记录，用来演示“日志 → 根因”的过程：

```text
[...] Internal error: Oops: 0000000096000004 [#1] SMP
      Modules linked in: cfg80211(+) zstd zstd_compress
      CPU: 2  Comm: modprobe  Tainted: 7.2.9-gemini-da921x-lkro
      pc : nl80211_send_iface+0x234/0x550 [cfg80211]
      Call trace:
       nl80211_send_iface [cfg80211]
       nl80211_notify_iface [cfg80211]
       cfg80211_register_wdev [cfg80211]
       cfg80211_netdev_notifier_call [cfg80211]
       call_netdevice_register_net_notifiers
       register_netdevice_notifier
       init_module [cfg80211]
[...] Kernel panic - not syncing: Oops: Fatal exception
```

**根因**：`cfg80211` 被编成模块，而 USB gadget（`g_ether`）是内建的，
开机时就已经建好 `usb0`。等到 systemd/NetworkManager 去 `modprobe cfg80211`
时，`register_netdevice_notifier()` 会把**已存在网卡**的 REGISTER 事件回放给
cfg80211 的 notifier，此时 `wiphy/rdev` 还没就绪 → `nl80211_send_iface()`
解引用空指针 → Oops → panic。

**修法**：把注册 netdevice notifier 的模块改成内建
（`CONFIG_CFG80211=y`、`CONFIG_MAC80211=y`），notifier 在内核启动阶段注册，
任何网卡创建之前就绪，不再有回放。`patches/config/gemini-arch-linux-gemini.fragment`
里已经这样改，`scripts/20-prepare-kernel-gemini.sh` 的断言同步更新。

**顺带得到的两个教训**：

- 只给 `boot` 分区换内核、不换 p29 时，rootfs 里旧 `cfg80211.ko` 会和
  内建符号冲突，所以这类改动必须 **p22 + p29 一起刷**（本次 p29 的
  `/usr/lib/modules/<kver>` 已整体刷新并重新 `depmod`）。
- initramfs 里**不要**自己 open `/dev/watchdog` 再喂狗：`switch_root`
  会杀掉 init 的其他子进程，喂狗循环随之消失，31 秒后设备被硬件看门狗
  复位——看起来就像“崩溃后几十秒自动重启”。现在改成依赖内核
  `CONFIG_WATCHDOG_HANDLE_BOOT_ENABLED=y` 的 keepalive，不再交给用户态。

## 7. 运行期增删 target / 加第二路（WiFi）

内核 target 存在就一直在工作，`switch_root` 不影响；用户态可以继续用
configfs 管理（systemd 会挂 `configfs` 到 `/sys/kernel/config`）。

```sh
# 查看
ls /sys/kernel/config/netconsole/
cat /sys/kernel/config/netconsole/target0/enabled

# 临时关掉（例如要让设备安静启动）
echo 0 > /sys/kernel/config/netconsole/target0/enabled

# 再加一路走 WiFi（宿主机局域网 IP 换成你的）
mkdir /sys/kernel/config/netconsole/target1
echo wlan0        > /sys/kernel/config/netconsole/target1/dev_name
echo 6666         > /sys/kernel/config/netconsole/target1/local_port
echo 6666         > /sys/kernel/config/netconsole/target1/remote_port
echo 192.168.88.176 > /sys/kernel/config/netconsole/target1/remote_ip
echo ff:ff:ff:ff:ff:ff > /sys/kernel/config/netconsole/target1/remote_mac
echo 1            > /sys/kernel/config/netconsole/target1/enabled
```

注意：

- `target1` 的 `local_ip` 也要设成 `wlan0` 上的地址，否则 netpoll 发不出去；
- **enabled=1 时不能改参数**，先 `echo 0 > enabled`；
- 删除用 `rmdir .../target1`（先置 0）。

---

## 8. 兜底手段（netconsole 之外的）

| 手段 | 适用场景 | 入口 |
| --- | --- | --- |
| 串口 `ttyS0,921600n8` | bootloader/内核早期、硬挂 | `docs/SERIAL.md` |
| initramfs `nc` shell (TCP 2323) | initramfs 之后、能在 shell 里敲命令 | `nc 10.15.19.82 2323`（A）/ `nc 10.15.20.83 2323`（B） |
| 设备上 `dmesg` / `journalctl -b` | 系统还能起来 | SSH 或 2323 shell |
| pstore/ramoops | 崩溃/重启后仍要上一轮日志 | 已启用：`/sys/fs/pstore/console-ramoops-0`、`/var/lib/systemd/pstore/`，见第 4 节 |
| 重新刷包 | 镜像本身坏了 | `docs/ARCHLINUX-X25-X27-WIFI-SPFLASH-CN.txt` |

netconsole 的边界：

- 抓不到 bootloader 和内核解压阶段的输出；
- 无重传，USB 链路抖动就会丢包；
- `panic=5` 会在 5 秒后重启，卡死现场可能来不及抓 —— 需要看崩溃栈时
  临时把 `panic=5` 改成 `panic=0`（`panic_restart` 相关也会一起变）。

---

## 9. 一页速查

```bash
# 宿主机（每次接设备都跑一遍）
NIC=$(ip -br link | awk '$3=="42:00:15:19:82:00"{print $1}')
sudo ip addr replace 10.15.19.1/24 dev "$NIC" && sudo ip link set "$NIC" up
make netconsole                       # 先起监听

# 设备上电 → 看到 usb0=ready / netconsole=enabled / initramfs / systemd

# 没日志时
nc 10.15.19.82 2323                   # A 进 shell
nc 10.15.20.83 2323                   # B 进 shell
cat /sys/kernel/config/netconsole/target0/{enabled,dev_name,local_ip,remote_ip,remote_mac,transmit_errors}

# 回放早期日志
dmesg | while IFS= read -r line; do printf '%s\n' "$line" > /dev/kmsg; sleep 0.02; done

# 上一轮（崩溃/重启前）的日志
cat /sys/fs/pstore/console-ramoops-0        # 设备上，systemd 收走之前
ls -lR /var/lib/systemd/pstore/             # 进系统之后

# 归档
ls -lt logs/netconsole-*.log | head
```

---

## 7. 运行期 netconsole 被 quiet loglevel 过滤

`gemini-quiet-console` 在用户态启动后把 `kernel.printk` 的 console loglevel
降到 1，netconsole 和 VT 一样只转发 emergency。启动阶段（initramfs 里
`loglevel=8 ignore_loglevel`）不受影响，所以“抓启动日志”没问题；但运行期
调试（例如 WiFi 吞吐、驱动 warn）要先在两台设备上执行：

```sh
gemini-loglevel verbose      # ignore_loglevel=Y + console loglevel 8
# 复现/采集
gemini-loglevel quiet        # 恢复安静控制台
```

否则 `echo "test" > /dev/kmsg` 只进 dmesg，不会出现在宿主机 UDP 里
（2026-10-30 实测：quiet 时收不到，verbose 后 A/B 两台都立刻收到）。
