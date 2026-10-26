# Arch 镜像上的 WiFi（mt6797-wifi）：已知约束与修复

适用：`linux-gemini 7.2.9` + Arch Linux ARM 镜像（NetworkManager / wpa_supplicant 2.12）。

## 结论先说

镜像里已经包含两个驱动补丁（`patches/kernel/0002`、`0003`），开箱即可连 WPA2-PSK：

```sh
nmcli device wifi list
nmcli device wifi connect "SSID" password "密码"
```

实测（Gemini + 2.4 GHz AP）：DHCP 拿到 `192.168.88.x`，外网 ping 39 ms，
HTTP 下载约 2.5 Mbit/s。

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
`mt6797_radio_copy_ies()` 在拷贝用户 IE 时把它们过滤掉——这条数据通路不实现
WMM，也不能让 AP 以为实现了。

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

## 已知限制

- 只支持 **WPA2-PSK + CCMP**（驱动 `ais_rsn` 的严格策略），WPA3/SAE 只有实验路径；
- 不支持 WMM/QoS 协商（厂商 IE 被丢弃），因此吞吐不高（~2.5 Mbit/s 量级）；
- 驱动对 `CONNECT` 参数挑剔：新增 wpa_supplicant 版本如果又改变 IE 集合，需要再看一次调试打印。
