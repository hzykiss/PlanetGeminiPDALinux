# WiFi 速率：现状实测、真正的上限，以及 ixoo 的可落地方案

日期：2026-10-27。适用：`linux-gemini 7.2.9` + `mt6797-wifi`（cfg80211 驱动侧 SME）。

---

## 1. 先纠正一个旧结论：不是 2.5 Mbit/s

`README.md` / `docs/ARCH-WIFI-CN.md` 里写的 “≈2.5 Mbit/s” 测的是**外网镜像下载**，
不是链路能力。当时用的 `mirrors.aliyun.com` 在这条线路上本身就慢。2026-10-27 实测：

| 项目 | 方法 | 结果 |
| --- | --- | --- |
| 下行（AP → 设备） | 宿主机 `python3 -m http.server`，设备 `curl` 拉 20/60 MB | **2.71–2.81 MB/s ≈ 21.7–22.5 Mbit/s** |
| 上行（设备 → AP） | 设备 `curl -T` 推 20 MB 到宿主机 | **1.86 MB/s ≈ 14.9 Mbit/s** |
| 外网 | 设备 `curl` 清华 ISO（25 s 截断） | 2.89 MB/s ≈ 23 Mbit/s（已到链路顶） |
| 宿主机对照（同 AP） | 宿主机 `curl` 同一 ISO | 9.3 MB/s ≈ 74 Mbit/s |
| 下行时 CPU | `/proc/stat` 前后差 | cpu0 50%，整机 13% busy |
| 下行时中断 | `/proc/interrupts` 241 行 | 3,630 次/s（≈1,800 RX + 1,800 TX-done） |

链路：`BM_WIFI_5G`，BSSID `50:b3:b4:47:f0:9f`，5180 MHz（ch36），
`iw phy` 只列出**非 HT** 速率（6–54 Mbit/s），即 802.11a、20 MHz、无 WMM/聚合。

## 2. 为什么 21.7 / 14.9 已经接近“这一段”的墙

- 1500 B 帧在 54 Mbit/s 下空口 ≈ 224 µs，加上 SIFS + ACK + 退避/争用约 400–500 µs
  → 约 2,000–2,500 帧/s ≈ **24–30 Mbit/s** 理论上限。实测下行 1,800 帧/s（21.7）已在墙边。
- 上行 14.9 Mbit/s ≈ 1,240 帧/s。ixoo 在**同一颗 GEN3 固件**上测到：发射侧与深度无关，
  固件每帧处理约 0.5–1.2 ms（约 800–1,900 帧/s），深度 12/16/24 都不再涨。
  也就是说我们的发射侧已经是固件极限，**不是驱动 bug**。

结论：**当前没有“坏掉的 slow path”，要更快只能上 HT/聚合**。而我们的 AP 已经准备好：
扫描结果里 HT capabilities `0x9ef`（HT20/HT40、SGI、RX LDPC、Max A-MPDU 65535）、
HT operation `ch36 / secondary above / width any`，即 40 MHz 可用。

## 3. ixoo/gemini-pda-mainline 的实测路线与结论

对方（`patches/proposals/` 0284–0330，`experiments/2026-10-13-mt6797-wifi-native-delivery-probe/`）
在同一 AP、同一固件上把 WMM → QoS → HT → 聚合 → 40 MHz 全走了一遍，关键数据：

| 步骤 | 变更 | TX Mbit/s | RX Mbit/s | 备注 |
| --- | --- | ---: | ---: | --- |
| boot L | 无 HT（固定 54 M） | 16.2 | 18.8 | 与我们现在同档 |
| boot S/T | WMM + QoS 数据（速率仍 54） | 17.2 / 20.9 | 17.6 / 16.4 | 需要 per-TID PN，否则丢帧 |
| boot W | 固定 HT MCS7（0x87） | 22.6 | 20.0 | 空口不再是瓶颈 |
| boot V | + RX 批读 | 22.0 | 18.2 | 读放大 |
| boot AM | + **HT40 接收** | — | **26.7**（1.34×） | 20 MHz 对照 19.9 |
| boot AO | HT40 **发射** | 7.3 | 24.5 | 发射反而 0.54×，已关掉 |
| boot AD/AE | RX A-MPDU + 重排窗 | — | 8.7 → 22.3 | 不做重排会因 `pn=lower` 丢洞 |
| boot Y | 固件 TX A-MPDU | 8.3 | — | TCP 崩（cwnd 1），已撤回 |
| vendor | 厂商驱动（40 MHz） | **45.1** | **38.5** | 上限参照 |

他们的结论（与我们的实测互相印证）：

1. 无 HT 时约 23/19 Mbit/s 就是 20 MHz 54 M 的墙；
2. **WMM 本身不涨速**，但它是 HT 的前置（没有 WMM 的 STA 拿不到 HT 速率）；
3. 接收侧收益最大：RX 聚合 +15%，再加 HT40 到 1.3–1.6×；
4. 发射侧被固件每帧处理卡住（深度、DMA、批读都试过），HT40 发射甚至更差；
   **TX A-MPDU（0296）会让 TCP 崩**，不要碰；
5. 厂商驱动更快主要是它自己做聚合 + 中断/每帧成本更低。

## 4. 已实施（补丁 `0011` / `0012`）

`0011` 来自上游 georgewhewell `gemini-7.2.9`（`79e52bc`/`2d84465`/`bffd58a`）：
RX backlog 超过单次预算 32 帧时不再终止 runtime、重下固件，而是保留未读工作、
由 `rx_work` 续跑；同时新增 `hif_diagnostics`（interrupts/rx_packets/
rx_budget_yields/rx_pending）。这是高码率接收的前置（HT40+聚合后每秒帧数翻倍）。

`0012` 是本次实现（对照 vendor GEN3 源码 `nic_tx.h`/`nic_cmd_event.h`/`cnm_mem.c`/
`rlm.c`/`que_mgt.c` 的字段与语义）：

| 层 | 变更 |
| --- | --- |
| 关联 | assoc 请求里由驱动自建 WMM Information IE（`00-50-f2/02/00`，无 U-APSD）与 HT Capabilities IE（1 流、MCS0-7、按 AP 的 HT operation 决定 20/40 MHz）；wpa_supplicant 给的 vendor/HT IE 仍丢弃，避免两份 |
| 记录 | `CMD_SET_BSS_INFO`：`ucIsQBSS`=42、`ucPhyTypeSet`=55（OFDM\|HT=0x18）、RLM 尾 `ucRfSco`/`ucHtProtectMode`/`u2HtOpInfo3`/`u2HtOpInfo2`/`ucHtOpInfo1` = 71/73/76/78/80；`CMD_UPDATE_STA_RECORD` state3：`ucIsQoS`=18、MCS 掩码 21–33、`u2HtCapInfo`/`u2HtExtCap`=40/42、`ucTxAmpdu`=76（关）、`ucRxAmpdu`=77（开）、`ucTxBaSize`/`ucRxBaSize`=90/91（64） |
| 信道 | AIS join 的信道请求带 `ucRfSco`（0/1 上/3 下）与中心信道（primary±2）；授权事件必须原样回显，否则 join 终止 |
| 发送 | WMM 链路的数据走 **TC1/AC_BE**（描述符 queue=0x08），TID 取 `skb->priority`（0–7）；EAPOL 走 TID 6；TC1 的页信用从 13 提到 **156 页≈12 帧在飞**（GEN3 默认 TC1=36 帧）；非 WMM 链路完全保持原样 |
| 接收 | 接受 QoS-Data（原本已支持，PN 按 TID），并按 **64 帧滑动窗口**做重放检查：块确认重传的洞（PN 比已见最大值小）只放行一次，报文按到达顺序交给内核（TCP 自行重排）；`rx_4?mhz`/`rx_ampdu`/`rx_replay_drops` 见 `link_diagnostics` |

`/sys/module/mt6797_wifi/parameters/ht40`（默认 1）可现场关掉 40 MHz 做 A/B
（改完 `nmcli device disconnect/connect` 即可生效，不用重启）。

## 5. 实测结果（2026-10-27，宿主机 python http.server ↔ 设备 curl）

| 方向 | 改动前 | WMM+HT20 | +HT40 | +接收 A-MPDU |
| --- | ---: | ---: | ---: | ---: |
| 5 GHz RX | 21.7–22.0 | 22.6 | 27.0 | **36.6 Mbit/s**（200 MB 实测） |
| 5 GHz TX | 14.9–15.0 | 16.1 | 19.2 | **20.4 Mbit/s**（100 MB 实测） |
| 2.4 GHz RX/TX | — | — | — | **51.3 / 24.0 Mbit/s**（ch6 HT40-） |

- 关联日志：`joined qos=1 ht=1 sco=1 ht_op_info1=0x5 ht_cap=0x9ef mcs0=0xff primary=36`
  （2.4 GHz 上是 `sco=3`，HT40-）；
- 430k+ 接收帧里 `rx_replay_drops=14`，无 HIF 重启、无丢包异常；
- 下行时 cpu0 ≈49%，整机 6.5%——**主机不是瓶颈**；再往上受 AP 侧 40 MHz、
  单流、非 Greenfield、HT protection 限制。

## 6. 结论与剩下的边界

- 现在是 **WMM + HT40 + 接收聚合**（无发端聚合）。5 GHz 约为改动前的 **1.66×/1.36×**（RX/TX），
  与 2.4 GHz 基本相当（早先“2.4 GHz 更快”的说法见 §7，那是测法造成的假象）。
- 发送侧的硬限是固件每帧处理（约 600 µs/帧，≈1700–2000 帧/s），与队列深度无关；
  ixoo 实测深度 12/16/24 都不再涨，且**发端 A-MPDU 会让 TCP 崩**（cwnd 1），故不启用。
- 若以后想再快：短 GI（对方实测不稳）、A-MSDU、或等固件/驱动支持发端聚合；
  接收侧已接近这颗 AP 的实用上限。

## 7. 2026-10-30 复测（修正）：5 GHz 与 2.4 GHz 基本相等，5 GHz 略好

上一版（同一天早些时候）在本节写下“这个 AP 上 2.4 GHz 明显更快”，
**那个结论是测法造成的假象，已作废**。原因很简单：测速用的 HTTP 服务
跑在宿主机上，而宿主机自己连的是 `BM_WIFI_5G`（5180 MHz，与设备 5 GHz
链路同一个射频）。于是：

- 测设备 **2.4 GHz**：host→AP 走 5 GHz、AP→设备走 2.4 GHz，两个射频各一次；
- 测设备 **5 GHz**：host→AP **也**在 5 GHz，同一空口被两份流量用掉 → 天生掉一半。

把宿主机切到 `BM_WIFI_2.4G`（临时 clone 的 profile，`autoconnect no`），
保证“host 永远在不被测量的那条频段上”重测，两台设备在 `home` / `home24`
之间来回切换，每档 3×50 MB 下行 + 2×50 MB 上行：

| host 所在频段 | 设备 | 链路 | 信号 | 下行 | 上行 |
| --- | --- | --- | ---: | ---: | ---: |
| 5 GHz（旧测法，同空口两跳） | A | 5 GHz | -45 dBm | 4.4 MB/s ≈ 35 Mbit/s | 2.4 MB/s ≈ 19.5 Mbit/s |
| 5 GHz（旧测法） | A | 2.4 GHz | -62 dBm | 4.2 MB/s ≈ 34 Mbit/s | 2.5 MB/s ≈ 20 Mbit/s |
| **2.4 GHz（修正）** | **A** | **5 GHz** | -45 dBm | **5.78 MB/s ≈ 46 Mbit/s** | **3.64 MB/s ≈ 29 Mbit/s** |
| **2.4 GHz（修正）** | **B** | **5 GHz** | -47 dBm | **5.85 MB/s ≈ 47 Mbit/s** | **3.67 MB/s ≈ 29 Mbit/s** |
| 5 GHz（修正） | **B** | **2.4 GHz** | -39 dBm | **5.91 MB/s ≈ 47 Mbit/s** | **3.19 MB/s ≈ 26 Mbit/s** |
| 5 GHz（修正） | **A** | **2.4 GHz** | -63 dBm | 3.0 MB/s ≈ 25 Mbit/s | 2.3 MB/s ≈ 18 Mbit/s |

结论：

1. **5 GHz 不再比 2.4 GHz 慢**：B 两段完全打平（47 Mbit/s，上行 26–29），
   A 反而是 5 GHz 明显更好（46/29 对 25/18）。
2. 两台同时下 5 GHz 时各约 3.1 MB/s（合计 ≈ 50 Mbit/s），说明 AP 射频
   本身没问题，只是空口分时——这也是“单设备 46 Mbit”之外的真实场景上限。
3. **A 的 2.4 GHz 接收异常**：同位置、同 BSSID（`50:B3:B4:47:F0:A1`）、
   同型号，B 是 **-39 dBm**，A 只有 **-63 dBm**，差 24 dB；而 A 的 5 GHz
   是 -45 dBm。怀疑 A 的 2.4 GHz 天线/同轴线路径有问题，待查。

因此**优先级已改回 5 GHz 优先**（两台都改了，重启后仍然生效）：

```sh
nmcli connection modify home    connection.autoconnect-priority 30
nmcli connection modify home24  connection.autoconnect-priority 10
nmcli connection up home
```

`home24`（2.4 GHz，钉 `50:B3:B4:47:F0:A1`）保留作为远距离/5 GHz 不可用时
的回退。选 5 GHz 的理由：实测不慢、ch6 上干扰多（`虾宴` -54 dBm、midea
ch1），且 A 在 2.4 GHz 上只有 -63 dBm。

## 8. 硬件原始速率与当前驱动的真实上限

SoC 内集成 **MT6631**（consys，1×1 11ac）：

| 模式 | 原始 PHY 速率 |
| --- | ---: |
| 5 GHz VHT80 MCS9（1SS、SGI） | **433 Mbit/s** |
| 5 GHz HT40 MCS7（1SS、SGI） | 150 Mbit/s |
| 2.4 GHz HT40 MCS7（1SS、SGI） | 150 Mbit/s |

AP 侧也确实是 11ac：`BM_WIFI_5G` 扫描结果 `VHT operation: channel width
1 (80 MHz)`，VHT 1560（3×3）。但**我们的驱动只实现到 HT40，没有 VHT**
（`radio.c` 注释 “without HT/VHT/EHT support”，`iw phy` 只列 legacy 速率），
所以当前驱动的空口上限是 **150 Mbit/s**。

实测只用到 46 / 29 Mbit，瓶颈不在空口。一次 5 GHz 干净下行（50 MB、
13.5 s）的计数：

```text
rate 37.2 Mbit/s   frames 3078/s   bytes/frame 1512
irq  3337/s        irq/frame 1.08
rx_budget_yields 2.7/s   frames/unit 1.0
```

- **大约每收 1 帧就来 1 次中断**：`hif_pump` 的预算
  （`MT6797_WIFI_HIF_RX_BUDGET=32`）几乎用不到，`rx_budget_yields ≈ 0`；
- 中断是 `request_threaded_irq(..., IRQF_ONESHOT | IRQF_NO_AUTOEN)`，
  硬中断里先 `ahb_irq_mask` 再唤醒线程 → 一次服务只搬一帧 FIFO，
  `ack` 之后固件才给下一帧；
- 下行时整机 CPU 只忙 **≈0.57 个核**（10 核里 sys 57%），不是 CPU 打满，
  而是每帧约 250 µs 的“中断→线程→读长度→读 FIFO→ack”握手在串行化；
- 40 MHz MCS7 的空口本来能跑 ≈18 MB/s（150 Mbit），现在只用 5.8 MB/s。

于是两级天花板都在**帧率**上：**RX ≈ 4000 帧/s → 46 Mbit，TX ≈ 2500 帧/s
→ 29 Mbit**，与频段无关（2.4/5 GHz 测出几乎相同的数字就是这个原因）。
这也是 ixoo 用厂商驱动在同一硬件上只拿到 45.1 / 38.5 Mbit 的原因。

**所以“跑到 433 Mbit/s”做不到，而且原因不是射频**：

1. VHT80 需要在驱动里补 VHT IE、VHT MCS 表、80 MHz 中心信道命令和 VHT BA，
   工程量很大；而且**即使 PHY 提到 433，帧率仍是 ~4000/s，吞吐不会涨**
   （厂商驱动已经证明）；
2. 每帧一次中断/一次 FIFO 握手是固件（`WIFI_RAM_CODE_6797`，闭源）行为，
   中断合并策略改不了；
3. 发端 A-MPDU（ixoo 0296）会让 TCP `cwnd` 掉到 1，不能用。

现实上限就是 **~45–50 Mbit，现在已经达到**。若还要再挤 10–30%，只有两条路：
把 RX 搬运从线程化 IRQ + `IRQF_ONESHOT` 里挪出来（少一次唤醒、少一次掩码），
以及翻固件里是否有 RX 中断合并/阈值寄存器（GEN3 的 `WHISR` 配置与
`u4HifIstLoopCount`）。

## 9. 复测脚本（可重复）

宿主机（任一端点，注意**不要和被测设备同频段**）：

```sh
mkdir -p /tmp/wifitest && cd /tmp/wifitest
head -c 60000000 /dev/urandom > 50M.bin
python3 - <<'EOF'
import http.server, socketserver
class H(http.server.SimpleHTTPRequestHandler):
    def do_PUT(self):
        n = int(self.headers.get('Content-Length', 0))
        while n > 0:
            b = self.rfile.read(min(65536, n)); n -= len(b)
            if not b: break
        self.send_response(200); self.end_headers()
socketserver.ThreadingTCPServer(('0.0.0.0', 8899), H).serve_forever()
EOF
```

设备端：

```sh
S=<宿主机IP>:8899
curl -s -o /dev/null -w "down %{speed_download} B/s\n" http://$S/50M.bin
curl -s -o /dev/null -w "up   %{speed_upload} B/s\n" -T /tmp/50M.bin http://$S/up.bin
sed -n 's/^rx_ampdu=//p'    /sys/class/net/wlan0/link_diagnostics  # 累积接收 MPDU
sed -n 's/^interrupts=//p'  /sys/class/net/wlan0/hif_diagnostics   # 累积中断
```
