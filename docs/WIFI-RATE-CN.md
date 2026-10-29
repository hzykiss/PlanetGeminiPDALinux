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
  2.4 GHz 更快（同一颗芯片、40 MHz、干扰更小）。
- 发送侧的硬限是固件每帧处理（约 600 µs/帧，≈1700–2000 帧/s），与队列深度无关；
  ixoo 实测深度 12/16/24 都不再涨，且**发端 A-MPDU 会让 TCP 崩**（cwnd 1），故不启用。
- 若以后想再快：短 GI（对方实测不稳）、A-MSDU、或等固件/驱动支持发端聚合；
  接收侧已接近这颗 AP 的实用上限。

## 7. 2026-10-30 现场复测：这个 AP 上 2.4 GHz 明显更快

两台 Gemini 都接在同一个 AP（`BM_WIFI_5G` / `BM_WIFI_2.4G`，BSSID
`50:b3:b4:47:f0:9f` / `50:b3:b4:47:f0:a1`）。用宿主机
`python3` HTTP PUT/GET 服务、设备 `curl` 拉/推 50 MB 复测：

| 设备 | 频段 | 信号 | 下行 | 上行 | `rx_replay_drops` |
| --- | --- | ---: | ---: | ---: | ---: |
| B（离 AP 近） | 5 GHz | -45..-50 dBm | 4.10 MB/s ≈ **32.8 Mbit/s** | 2.15 MB/s ≈ **17.2 Mbit/s** | 8 |
| B | 2.4 GHz | -39 dBm | 6.17 MB/s ≈ **49.3 Mbit/s** | 3.26 MB/s ≈ **26.1 Mbit/s** | 6 |
| A | 5 GHz | — | 4.17 MB/s ≈ **33.4 Mbit/s** | 2.26 MB/s ≈ **18.1 Mbit/s** | 0 |
| A | 2.4 GHz | -62 dBm | 4.61 MB/s ≈ **36.9 Mbit/s** | 2.71 MB/s ≈ **21.7 Mbit/s** | 112 |

结论：这颗 GEN3 固件 + 我们的驱动在 **2.4 GHz HT40-** 下比 5 GHz
HT40+ 更快（B 接近文档里的 51/24 上限；A 因信号弱一些，但两项都仍高于
5 GHz）。因此两台设备上都新增了 NetworkManager 连接 `home24`
（SSID `BM_WIFI_2.4G`，从现有 `home` 克隆，`autoconnect-priority=30`，
比 5 GHz 的 `home` 高），有 2.4 GHz 时优先连它，掉线/不可用时再回 5 GHz。

**注意 BSSID**：这个 SSID 在 mesh 里有多个节点。B 重启后曾漫游到
`50:b3:b4:47:f2:2d`（-73 dBm），吞吐立刻掉到 **0.94 / 1.32 MB/s ≈
7.5 / 10.5 Mbit/s**；把 `home24` 钉到主节点 `50:B3:B4:47:F0:A1`
（-40 dBm）后恢复到 **5.55 / 3.37 MB/s ≈ 44.4 / 27.0 Mbit/s**。
因此 `home24` 里同时设置了 BSSID（两台都钉到 `F0:A1`）：

```sh
nmcli connection modify home24 802-11-wireless.bssid 50:B3:B4:47:F0:A1
nmcli connection up home24
```

新设备上创建 `home24`（从已连过 5 GHz 的 `home` 克隆，psk 留在设备里，
不写进仓库）：

```sh
cd /etc/NetworkManager/system-connections
uuid=$(cat /proc/sys/kernel/random/uuid)
sed -e "s/^id=home$/id=home24/" -e "s/^uuid=.*/uuid=$uuid/" \
    -e "s/^ssid=BM_WIFI_5G$/ssid=BM_WIFI_2.4G/" \
    -e "s/^autoconnect-priority=20$/autoconnect-priority=30/" \
    home.nmconnection > home24.nmconnection
chmod 600 home24.nmconnection
nmcli connection reload
nmcli connection up home24
nmcli connection modify home24 802-11-wireless.bssid 50:B3:B4:47:F0:A1
```

现场切回 5 GHz（不改文件）：

```sh
nmcli connection up home          # 立即回 5 GHz
nmcli connection down home24      # 或临时禁用 2.4 GHz 连接
```

2.4 GHz 的代价是信道更拥挤（ch6 上能看到多个 AP），A 的
`rx_replay_drops` 明显更高；如果现场干扰变大，用上面的命令切回 5 GHz
即可，不需要重新刷机。发射侧仍然受固件每帧处理限制（约 600 µs/帧），
20–26 Mbit/s 已是当前驱动的实际上限；发端 A-MPDU 仍不建议启用
（会让 TCP cwnd 掉到 1）。
