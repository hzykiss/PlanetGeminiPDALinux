# Arch 镜像上的 WiFi（mt6797-wifi）：已知约束与修复

适用：`linux-gemini 7.2.9` + Arch Linux ARM 镜像（NetworkManager / wpa_supplicant 2.12）。

## 结论先说

镜像里已经包含两个驱动补丁（`patches/kernel/0002`、`0003`），开箱即可连 WPA2-PSK：

```sh
nmcli device wifi list
nmcli device wifi connect "SSID" password "密码"
```

实测（Gemini + 5 GHz AP，局域网对宿主机，2026-10-27，WMM+HT40+接收聚合已开）：
下行 **36.6 Mbit/s**（200 MB）、上行 **20.4 Mbit/s**（100 MB）；2.4 GHz 上
下行 **51.3** / 上行 **24.0 Mbit/s**。外网 ping 39 ms。
（更早的 “2.5 Mbit/s” 是当时很慢的 `mirrors.aliyun.com`，不是链路能力；
WMM/HT/聚合的实现与分阶段实测见 `docs/WIFI-RATE-CN.md`。）

## 为什么原版连不上

`linux-gemini` 里的 `mt6797-wifi` 是**驱动侧 SME**（`.connect` 自己发 auth/assoc），
它对 nl80211 `CONNECT` 的参数非常严格。用 Arch 的 wpa_supplicant 2.12 +
NetworkManager 直接连，会立刻失败：

```text
wpa_supplicant: Trying to associate with 50:b3:b4:46:f7:3d (SSID='...' freq=2437 MHz)
wpa_supplicant: nl80211: MLME connect failed: ret=-95 (Operation not supported)
wpa_supplicant: Association request to the driver failed
```

`-95` 就是驱动的 `-EOPNOTSUPP`。加调试打印后（`pr_info` 在
`mt6797_radio_connect()` 入口打印 `sme` 字段和 IE 列表）看到两个原因：

1. **`nakm=2`**：wpa_supplicant 2.12 的 STA RSN IE 同时声明
   `PSK(00-0F-AC:2)` 和 `PSK-SHA256(00-0F-AC:6)`，而
   `ais_rsn.c` 的 `mt6797_wifi_ais_rsn_policy()` 要求 `sta.n_akm == 1`。
2. **IE 221（WMM 厂商 IE）**：wpa_supplicant 默认 `wmm_enabled` 会往关联请求里放
   WMM 元素；`mt6797_radio_connect()` 的白名单只允许 RSN / EXT_CAP /
   Supported-Operating-Classes（+RSNX），其它一律拒绝。

## 修复（两个补丁）

**`0002-mt6797-wifi-accept-multi-akm-sta-rsn.patch`**
`ais_rsn.c`：允许 STA RSN IE 列出多个 AKM，只要协商出来的那个在列表里：

```c
-	    sta.n_akm != 1 || get_unaligned_be32(sta.akm) != request->akm)
+	    !sta.n_akm || !mt6797_wifi_ais_rsn_has(sta.akm, sta.n_akm, request->akm))
```

**`0003-mt6797-wifi-wpa-supplicant-2.12-assoc-ies.patch`**
`radio.c`：关联请求里**容忍但不转发**厂商 IE（WMM/WPS 等），并新增
`mt6797_radio_copy_ies()` 在拷贝用户 IE 时把它们过滤掉——当时这条数据通路不实现
WMM，也不能让 AP 以为实现了。**补丁 `0012` 之后 WMM 由驱动自己协商**（见下节
“WMM/HT/接收聚合”），`0003` 仍然保留用于回退：它的过滤逻辑现在只作用于
wpa_supplicant 送来的那份 IE，驱动会按 AP 的能力重建一份。

两个补丁由 `scripts/20-prepare-kernel-gemini.sh` 自动应用（幂等，重复运行会跳过），
所以重新拉源码/重编都不会丢。

## 排错手册（下次换 AP 出问题时）

```sh
# 1. 先看扫描是否正常（能扫到说明 RX 通路 OK）
nmcli device wifi rescan && nmcli -t -f SSID,SIGNAL,SECURITY device wifi list

# 2. 用 wpa_supplicant 前台跑，拿到确切的 nl80211 错误
systemctl stop NetworkManager
wpa_passphrase "SSID" "密码" > /tmp/w.conf
wpa_supplicant -i wlan0 -D nl80211 -c /tmp/w.conf -dd 2>&1 | grep -E "MLME connect|Associated|4-Way|Key negotiation"

# 3. 内核侧关联细节（驱动会打印 EAPOL / RX 拒绝原因）
dmesg | grep -iE "mt6797-wifi|EAPOL|assoc"

# 4. 连上后的链路质量
iw dev wlan0 link
```

常见现象与含义：

| 现象 | 含义 |
| --- | --- |
| `Registration to specific type not supported` | 驱动不支持 mgmt 帧注册（PMF/action 帧），无害告警 |
| `cfg80211: failed to load regulatory.db` | cfg80211 内建、早于 rootfs 加载，用 world regdomain；2.4G 可用，不影响连接 |
| `RX data rejected error=-95 ... group4=0 cipher=0` | 四步握手前的明文/未装密钥帧，握手成功后不再出现 |
| 连上后约 6 分钟空闲掉线 | 固件主动上报 link loss（厂商固件行为）；有流量时保持，属已知特性，非本工程引入 |

## 漫游：驱动补 CQM（`0033`）＋ 开机自愈（2026-11-03）

**现象**：家里同一个 SSID 有多个 AP（AC + 多个 AP）。开机自动连上以后，KDE 右下角
信号一直很差；手动断开重连就正常。

**根因链**（实测，B 机）：

1. 开机时关联到了**远端** AP：`iw dev wlan0 link` 显示
   `50:b3:b4:46:f7:3d ... signal: -68 dBm`，而同一 SSID 的最近 AP
   `50:b3:b4:47:f0:a1` 在扫描里是 **-42 dBm / 99%**。
2. 之后**永远不漫游**：驱动原来没有实现 `cfg80211_ops::set_cqm_rssi_config`，
   wpa_supplicant 因此报 `bgscan simple: Failed to enable signal strength monitoring`
   —— 没有 CQM 事件就没有"信号变差"的输入，bgscan 不会触发扫描，也就不会换 AP。
3. `wpa_cli -i wlan0 roam <bssid>` 返回 **FAIL**：内核 7.2 已经没有
   `cfg80211_ops::roam`，漫游是"用户态重新发起 CONNECT"，所以补 `roam` 这条思路不成立；
   **要补的是 CQM**，让 wpa_supplicant 能自己决定漫游。

### 驱动侧：补 CQM（`patches/kernel/0033-mt6797-wifi-cqm-roaming.patch`）

驱动本来就在 RX / beacon 路径里用固件上报的 per-packet RSSI 刷新
`connection->signal`（`iw link` 的信号值就来自它），所以：

- 实现 `set_cqm_rssi_config` / `set_cqm_rssi_range_config`，把阈值存在
  `mt6797_wifi_radio`；
- 在刷新 `connection->signal` 的地方（都在 `radio->lock` 里）调用
  `mt6797_radio_cqm_check()`，跨越阈值时 `schedule_work()`；
- work 里（锁外）调用 `cfg80211_cqm_rssi_notify()` 上报 LOW/HIGH。

验证（临时加打印的构建，随后已撤掉）：

```
CQMDBG check rssi=-40 low=-69 high=-61 below=0      ← wpa_supplicant 启动时自己配的
CQMDBG threshold LOW crossed -> notify
CQMDBG cqm_work notify event=0 level=-69            ← event=0 就是 …_EVENT_LOW
```

`low=-69 / high=-61` 说明 NM 给 supplicant 的 `bgscan simple:30:-65:300`
（阈值 **-65 dBm**，300 s）已经生效；也就是说现在**信号低于 -65 dBm 持续 5 分钟**，
设备会自己扫描并换到更强的同 SSID AP。这条日志里的
`Failed to enable signal strength monitoring` 也随之消失。

> 注意：`iw dev wlan0 cqm rssi …` 手动改阈值会被 wpa_supplicant 立刻覆盖回它自己的值，
> 所以别用 iw 去"测试漫游"，要用日志或真的让信号变差。

### 顺手清掉的开机报错：`nl80211: Registration to specific type not supported`

原来每次开机 4 秒内刷 **56 条**：

```
wlan0: nl80211: kernel reports: Registration to specific type not supported   (×56)
wlan0: nl80211: kernel reports: multicast RX registrations are not supported    (×2)
```

这是 wpa_supplicant 在关联时注册管理帧（GAS/ANQP、帧过滤那套）被 cfg80211 拒绝后的日志。
驱动 `radio.c` 的 `mt6797_radio_mgmt_stypes` 只声明了 AUTH 的 rx/tx，其余子类型全被拒。
补法（同一个 `0033` 补丁）：

```c
	[NL80211_IFTYPE_STATION] = {
		.tx = BIT(IEEE80211_STYPE_AUTH >> 4),
		.rx = 0xffff,                       /* 允许注册；固件给什么才转什么 */
	},
...
	wiphy_ext_feature_set(wiphy, NL80211_EXT_FEATURE_MULTICAST_REGISTRATIONS);
```

`tx` 保持只有 AUTH（不额外宣称能发包），`rx` 放宽只是让"注册"这个动作不再失败；
驱动仍然只把固件真正递交的管理帧转给用户态，所以功能上不多也不少。改完两条计数都是 0，
连接、速率、漫游都不受影响（改的是模块，`scp mt6797-wifi.ko` + `depmod` + 重启即可，不用刷机）。

### 用户态：开机自愈 `/usr/local/bin/gemini-wifi-bestap`

CQM + bgscan 要 5 分钟才动作，而且开机时**选错 AP** 这件事本身 CQM 不会纠正。
所以另有一个小服务（`gemini-wifi-bestap.service` + `.timer`，开机 60 s 后以及每 5 分钟）：

1. 当前 RSSI ≥ -60（`BESTAP_WEAK`）→ 什么都不做；
2. 否则重新扫描，取同一 SSID 里最强 AP；
3. 若比当前强 ≥ 10 dB（`BESTAP_MARGIN`）→ `nmcli device disconnect` + `connection up`
   重连，最多 3 次（`BESTAP_TRIES`），直到落到好 AP。

就是把手动"断开重连"自动化。日志 `journalctl -t gemini-bestap`。
可用环境变量临时试：`BESTAP_WEAK=-30 BESTAP_TRIES=2 gemini-wifi-bestap`。

### 还能怎么排查

```bash
iw dev wlan0 link                       # 当前 BSSID / 频段 / 信号
nmcli -f BSSID,CHAN,SIGNAL dev wifi list # 同 SSID 各 AP 的信号
journalctl -t gemini-bestap -b           # 自愈服务做过什么
journalctl -b -o cat | grep -c "Failed to enable signal strength"   # 应为 0
```

## 已知限制

- 只支持 **WPA2-PSK + CCMP**（驱动 `ais_rsn` 的严格策略），WPA3/SAE 只有实验路径；
- **支持 WMM/QoS + HT20/HT40 + 接收 A-MPDU**（补丁 `0012`）：实测 5 GHz RX 36.6 /
  TX 20.4 Mbit/s，2.4 GHz RX 51.3 / TX 24.0 Mbit/s。发送侧受固件每帧处理
  （≈600 µs/帧）限制；**发端聚合未启用**（固件发端 A-MPDU 会让 TCP 崩，见
  `docs/WIFI-RATE-CN.md`）；
- 驱动对 `CONNECT` 参数挑剔：新增 wpa_supplicant 版本如果又改变 IE 集合，需要再看一次调试打印。

## WMM / HT / 接收聚合（`0011` + `0012`）

- 关联：驱动自建 WMM Information IE 与 HT Capabilities IE（1 流 MCS0-7；
  AP 的 HT operation 允许时用 HT40），wpa_supplicant 的同类 IE 不重复转发；
- 记录：`CMD_SET_BSS_INFO` 的 `ucIsQBSS`/`ucPhyTypeSet`/RLM HT 字段，
  `CMD_UPDATE_STA_RECORD` 的 `ucIsQoS`/MCS 掩码/HT 能力/`ucRxAmpdu`=2/`ucRxBaSize`=64
  （字段偏移与 vendor GEN3 结构体一致）；
- 发送：数据走 **TC1/AC_BE**（queue 0x08）并把 TID 写进描述符，TC1 页信用
  13→156 页（≈12 帧在飞）；EAPOL 用 TID 6，其它队列不变；
- 接收：QoS-Data + 块确认子帧，按 64 帧滑动窗口做重放检查（重传洞只放行一次，
  报文按到达顺序交给内核）；
- 现场 A/B：`echo 0 > /sys/module/mt6797_wifi/parameters/ht40` 后
  `nmcli device disconnect/connect`；
- 诊断：`/sys/class/net/wlan0/{link,hif,tx}_diagnostics`。

实测：5 GHz RX **36.6** / TX **20.4** Mbit/s；2.4 GHz RX **51.3** / TX **24.0** Mbit/s。
发端聚合故意关闭（固件 A-MPDU 会让 TCP 崩）。

## 5 GHz：可用（`0010` 补丁）

修好管制域之后 5 GHz 信道不再 `no IR`，但扫描仍然看不到任何 5 GHz AP。驱动加了
诊断后定位到 `drivers/net/wireless/mediatek/mt6797/rx_metadata.c`：

```c
/* 旧代码 */
if (metadata->band == MT6797_WIFI_RX_BAND_2GHZ)
	return advertised <= 14 ? 0 : -EPROTO;
return have_ds ? -EPROTO : 0;      /* 5 GHz：带 DS Parameter Set 就拒绝 */
```

而绝大多数 5 GHz AP 的 beacon **都带 DS Parameter Set**（指向主信道），于是所有
5 GHz 帧都在 `mt6797_wifi_bss_parse()` 被丢掉，扫描结果里自然只剩 2.4 GHz。

修法（`0010`）：5 GHz 分支改为按信道号校验（两个来源都已与固件报告的信道比对过）：

```c
return advertised >= 36 ? 0 : -EPROTO;
```

另外把这个拒绝原因保留成 `dev_warn_ratelimited`，以后再出现"某个 BSS 莫名不见"
可以直接在 `dmesg` 里看到 `scan: frame rejected band=… ch=… len=… fc=… rcpi=…`。

实测（2026-10-27）：

```text
$ nmcli -t -f SSID,FREQ device wifi list | grep ':5[0-9][0-9][0-9] MHz'
BM_WIFI_5G:5180 MHz   BM_WIFI_5G:5320 MHz   BM_WIFI_5G:5280 MHz   (共 8 个 5 GHz BSS)

$ nmcli device wifi connect BM_WIFI_5G password …
Device 'wlan0' successfully activated
$ iw dev wlan0 link
Connected to 50:b3:b4:47:f0:9f (on wlan0)  SSID: BM_WIFI_5G  freq: 5180.0  signal: -45 dBm
$ ip -br addr show wlan0
wlan0  UP  192.168.88.248/24
$ ping 223.5.5.5            → 39 ms, 0% loss
$ curl mirrors.aliyun.com   → HTTP 200, ≈309 KB/s
```

现在两个频段都在 WMM+HT40+接收聚合下工作：5 GHz RX 36.6 / TX 20.4 Mbit/s，
2.4 GHz RX 51.3 / TX 24.0 Mbit/s（详见 `docs/WIFI-RATE-CN.md`）。
