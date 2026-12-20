# Arch + KDE 待优化 / 待移植清单

> 2026-11-07 依据设备 A（WiFi `192.168.88.137`，`7.2.9-gemini-da921x #133`）复测后刷新；
> 早期数据取自 2026-11-06 的 #127（见下方基线表）。
> 每一项做完就把状态改成 ✅ 并补一行"实测数据"，同时更新 `docs/PROGRESS-CN.md`。
>
> 状态：⬜ 待做 ｜ 🚧 进行中 ｜ ✅ 完成 ｜ ⛔ 不做（写明原因）

## 基线（2026-11-06 17:5x 实测，改动前）

| 指标 | 数值 |
| --- | --- |
| 启动 | 44.0 s（kernel 1.664 s + userspace 42.376 s） |
| 启动大户 | `gemini-bootlog-push` 25.5 s（陈旧单元空等）、`fstrim.service` 18.0 s、`archlinux-keyring-wkd-sync` 128 s（后台）、`gemini-cpufreq` 5.6 s、`gemini-config-apply` 5.2 s、`gemini-wifi` 5.0 s |
| 内存 | MemTotal 3688 MB，used 1441 / avail 2247；swap 5.9 G（zram 1.8 prio100 + /swapfile 4 G prio10）用量 0 |
| 内存空闲复测 | 2026-11-19 00:45-00:55（A，22×60 s）：plasmashell RSS 694360→694512 kB（+152 kB/10 min ≈ 0.9 MB/h）、anon 431380→431532、PSS +331 kB，`[heap]` 161200 kB 与 `libLLVM` 52036 kB 两个最大映射一个字节没动；kwin RSS 完全不变 ⇒ **空闲没有泄漏**，早先的"30 MB/h"是有活动时的一次性分配 |
| 内存大户 | plasmashell PSS 385 MB（anon 261 / shared 253，单块 84 MB）、kwin anon 97 MB、kded6 101 MB、Xwayland 72 MB、polkit-kde 65 MB、ksecretd 61 MB、kactivitymanagerd 58 MB |
| CPU/GPU | 10 核 schedutil（policy0 1.547 / policy8 2.587 GHz）；GPU 238 / 365 / 442.5 MHz，simple_ondemand |
| 温度 | soc 52.8 °C |
| 系统 | `running`，0 failed units，内核 error/fault 0 条，810 包，/ 用 9.4 G / 57 G |
| 已通 | 键盘/Esc 电源键、触摸板模拟、Wi-Fi(WMM/HT + CQM 漫游 + **固定 MAC** + **刷完自动连**)、蓝牙、扬声器、**麦克风（`parecord` 实测有声）**、JPEG 硬编解、fgadc、GPU 238/365/442.5 提频、**USB-C host（真 U 盘 sda/exFAT/NTFS）**、RDP、合盖省电、pi/yay/zsh/nerd font |
| 部分 | GPS（DSP 协议、星历、NMEA→GeoClue、托盘、默认关开关全通；**还缺位置解算**——`0xfe29` 字段要一次开阔天空抓包才能标定） |
| 已通（有注） | 摄像头（seninf/camsv + hi556，无 ISP）、蜂窝基带（CCCI/MD1，缺 SIM）、H.264/HEVC/VP9 硬解（`mt6797-vdec`；**7.3.6 上回归为 fetch 超时，见 `docs/VIDEO-DECODE-CN.md`**）、内屏损坏（用虚拟输出） |
| 不投入 | cpuidle / suspend-to-RAM（要 SPM，vendor PSCI 直接挂） |
| 已知限制 | 全速（12 Mbps）设备经 hub 认不到（MUSB split 不通，直插正常）→ 见第 25 项 |

---

## 1. ✅ 启动时间：44.04 s → **15.09 s**（2026-11-06 18:0x 完成）

| 子项 | 现状 | 做法 |
| --- | --- | --- |
| `gemini-bootlog-push` 空等 25 s | marker `/etc/gemini/bootlog-push` 已在 12:53 删除，A 这次开机是 12:22 的镜像 | 无需改代码，重启即可验证消失 |
| `fstrim.service` 开机补跑 18 s | root 是 `rw,relatime`（无 discard），`fstrim.timer` 的 `Persistent=true` 在开机补做全盘 trim | overlay 加 `/etc/systemd/system/fstrim.timer.d/50-gemini.conf` → `[Timer] Persistent=false`（仍按 weekly 定时跑） |
| `archlinux-keyring-wkd-sync` 128 s | 静态单元，每次开机联网刷 WKD | mask `archlinux-keyring-wkd-sync.service` + `.timer`（需要时 `pacman -Sy` 会按需做） |
| 三个硬件 oneshot 串在后面 ~16 s | `gemini-cpufreq`(After=a72-online) / `gemini-config-apply`(After=firstboot-resize) / `gemini-wifi` | 先测改完后的 critical-chain，再决定是否挪到 `graphical.target` 之后 |

**结果（设备 A 实测，改后重启一次）**：`Startup finished in 1.678s (kernel) + 13.414s (userspace) = 15.093s`，
`multi-user.target reached after 13.406s`（改前分别是 44.040 s / 42.374 s）。`archlinux-keyring-wkd-sync`
两个单元 `is-enabled` = masked，本次开机 `ActiveEnterTimestamp` 为空；`fstrim.service` 本次也没有启动
（`Persistent=no` 生效），桌面正常（plasmashell/kwin 各起一份，`running`、0 failed）。

改动落在 overlay（会进镜像）：`etc/systemd/system/fstrim.timer.d/50-gemini.conf`（`Persistent=false`）
+ `archlinux-keyring-wkd-sync.{service,timer}` → `/dev/null`（mask）。

**仍可选的下一步**：现在 blame 前几名是 `gemini-cpufreq` 6.7 s、`gemini-config-apply` 5.4 s、
`gemini-gpu-freq` 4.1 s、`gemini-wifi` 4.1 s（它们并行，但都在 `multi-user.target` 之前）。
把这几个改挂到 `graphical.target` 之后能再省 4–5 s，代价是桌面头一秒用默认 CPU/GPU 频率——留作备选，未做。

## 2. ✅ 实用件补齐（零风险，2026-11-06 18:1x 完成）

| 缺 | 后果 | 包 |
| --- | --- | --- |
| `exfatprogs`、`ntfs-3g` | **U 盘/移动硬盘插上挂不了**（udisks2 依赖） | `pacman -S exfatprogs ntfs-3g` |
| `gst-plugins-good`、`gst-plugins-bad` | 镜像里写了 `GST_PLUGIN_FEATURE_RANK=jpegdec:MAX,v4l2jpegenc:MAX…`，但插件不在 → **这套选路配置是死的**；gst 应用连 JPEG 都解不了 | `pacman -S gst-plugins-good gst-plugins-bad` |
| `krdp`（已装未启） | `app-org.kde.krdpserver` disabled、3389 无监听 | enable 该用户单元（客户端记得关 NLA） |
| 浏览器 | 一个都没有 | 按用户意愿装 firefox / falkon |

**做法**：全部进构建，刷完即用，不用再手工装/配一次。

* `scripts/rootfs/build.sh` 基础包加 `exfatprogs ntfs-3g`（存储），图形栈加 `gst-plugins-good gst-plugins-bad gst-libav`；
  `GST_PLUGIN_FEATURE_RANK` 那套 JPEG 选路配置（`jpegdec:MAX,v4l2jpegdec:0,jpegenc:0,v4l2jpegenc:MAX`）
  **现在是有效的**——插件到位后 `v4l2jpegdec`/`v4l2jpegenc` 才真正注册（rank 257），
  实测 `gst-inspect-1.0 v4l2jpegdec` 有输出。
* RDP：`gemini-rdp`（on/off/status）+ `gemini-rdp-certgen` 两个命令进 overlay；
  `desktops/kde.sh` 写 `~/.config/krdpserverrc`（`SystemUserEnabled=true` + 证书路径）、
  给用户单元挂 `ExecStartPre=-/usr/local/bin/gemini-rdp-certgen`、并建
  `plasma-workspace.target.wants/app-org.kde.krdpserver.service` 的 enable 链接 →
  **开箱即用**（第一次启动自动生成自签证书）。

**踩到的坑**：`krdpserver` 自己不会生成 TLS 证书，缺了直接退出
（`No users configured for login.` → 配好 PAM 后又变成
`A valid TLS certificate ("") and key ("") is required for the server to run!`），
必须由 `ExecStartPre` 生成；证书走 `openssl req -x509`，写在
`~/.local/share/krdpserver/krdp.{crt,key}`（key 600）。

**实测（设备 A）**：`gemini-rdp on` → `active`、`3389/tcp` 在听、`openssl s_client` 能握手；
`off` → 端口消失；`on` → 又回来。exfat/ntfs 用 loop 文件实测可挂载。

## 3. ✅ 内存：1441 → **1279 MB**（KWallet/ksecretd 关掉后，2026-11-07 18:2x）

- `kded6` 101 MB：按 `kded5rc` 关掉用不到的模块（NextKDE 做过 32→17，省 60+ MB）；
- `ksecretd` 61 MB：没有保存密码需求时可 mask（KWallet 守护）；
- `Xwayland` 72 MB：**用户明确要求保留**，不动。
- 验证：`systemctl --user show-environment`/`ps -o rss` 前后对比 + 截图确认桌面正常。

**实测结论（重要，别按 RSS 想当然）**：

| 动作 | 实测效果 |
| --- | --- |
| `kded5rc` 再关 8 个模块（kwrited / ktimezoned / lookandfeelautoswitcher / plasmavault / kded_accounts / wpad_detector / filenamesearchmodule / geotimezoned） | 加载模块 13 → 9，但 **kded6 的 RSS 没降反涨（103 → 113 MB）**，属噪声——kded 的内存主体是 Qt 库，关模块只减少唤醒，不省内存。仍然保留（无害） |
| baloo 文件索引关掉（`~/.config/baloofilerc` → `Indexing-Enabled=false`） | `baloo_file` 进程消失（~37 MB）✔ |
| kaccess 无障碍进程关掉 | **必须 mask `plasma-kaccess.service`（用户单元）**：它不是 XDG autostart 拉起的（父进程是 systemd --user），`~/.config/autostart/kaccess.desktop` 写 `Hidden=true` **无效**（这次踩过）。mask 后进程消失（~60 MB）✔ |
| RDP（条目二开的） | 反向占 **~100 MB**：`krdpserver` 常驻 RSS 100-106 MB。要省就 `sudo gemini-rdp off` |

**最终实测（设备 A，改完重启一次，`krdpserver` 保持开启）**：
`Mem: used 1441 → 1251 MB`、`available 2247 → 2437 MB`（净省 190 MB，而 RDP 还多吃掉 100 MB，
等于实际省下约 290 MB）；启动 15.285 s，`baloo_file`/`kaccess` 都是 0 个进程，
`3389` 在听，spectacle 截图 1.41 MB（桌面正常）。

`ksecretd`（68 MB）没动：KWallet 虽在自动登录下解不开，但 KDE 组件会读它，动了容易出对话框。

> ⚠️ 口径提醒：RSS 求和**不是**可回收内存的估计。单独把 baloo(37 MB) + kaccess(61 MB) 两个进程杀掉，
> `free -m` 的 used 只降了约 30 MB（1297 → 1267）。所以上面的 190 MB 里含"开机单元调整 + 测量时机"的成分，
> 任何再优化都用 `used/available`（重启后）来度量，不要用 RSS 相加。

### 2026-11-07 18:2x：KWallet / ksecretd（第三轮）

- 现象：`ksecretd` 常驻 **70 MB RSS**，是 D-Bus 激活的
  `dbus-:1.2-org.freedesktop.impl.portal.desktop.kwallet@0.service`（门户拉起，不是 Plasma 直接起）。
  自动登录拿不到 PAM 密码，钱包**本来就解不开**，所以它只是在白占内存 + 每次开机被拉起一次又退出。
- 修法（都在 `scripts/rootfs/desktops/kde.sh`，配置在 `rootfs/desktop-configs/kde/kwalletrc`）：
  1. `~/.config/kwalletrc`：`[Wallet] Enabled=false` / `First Use=false`；
  2. `kde-portals.conf` 里 `org.freedesktop.impl.portal.Secret=kwallet` 注释掉（留 `.dist` 备份）；
  3. **`portals/kwallet.portal` 改名 `.disabled`** —— 只做第 2 步不够：门户发现"没人认领 Secret"
     会回落到任何声明了该接口的 `.portal` 文件，kwallet 后端照样被拉起、然后 `status=255` 退出
     （每次开机 ~1.3 s CPU、21 MB 峰值、一串 journal 噪音）；
  4. 掩码 `plasma-kwallet-pam.service`（自动登录没有密码可解锁，只剩一行无意义日志）。
- 实测（A，重启后）：`ksecretd` 0 个、钱包相关日志 1 行（掩码后应归零）、
  `used 1279 / avail 2408 MB`（改前 1316/2371）、启动 14.80 s、`failed=0`。
- 恢复钱包：删 `kwalletrc` 的 `Enabled=false`、还原 `kde-portals.conf` 的 Secret 行、
  把 `kwallet.portal.disabled` 改回来、删掉两个 mask 链接。

## 4. ✅ 合盖省电（自研 lid 守护 + 救生定时器，2026-11-06 22:2x 完成）

> **现状（2026-11-12）**：这一项里的"深省电"（GPU 钉 238 / 大核下线 / 关 WiFi / 停蓝牙 /
> `gemini-cpufreq eco`）已经**从代码里删除**，合盖只剩 锁键盘 + 背光 0 + 真休眠(s2idle)。
> 本节的开关表与实测数字仅作历史记录。

mtk-drm 的 DSI 不响应 DPMS，`LidAction=0` 原本意味着**合盖后屏幕常亮 + CPU 全速**。
现在改成自研：`gemini-lid-watch`（python 读 `SW_LID`）→ `gemini-lid-power closed/opened`
→ 合盖 背光 0 + `gemini-cpufreq eco`，开盖恢复原亮度 + `full`。

| 文件 | 作用 |
| --- | --- |
| `/usr/local/bin/gemini-lid-watch` | 扫 `/sys/class/input/event*/device/capabilities/sw` 里 `SW_LID` 位为 1 的设备（板上是 `gpio-keys`），闭/开时调 handler |
| `/usr/local/bin/gemini-lid-power` | `closed`（记亮度→0→eco）、`opened`（恢复→full）、`status`、`test [秒]`、`toggle` |
| `/etc/gemini/lid-power.conf` | `MAX_DARK_SEC=900`（救生定时器秒数）、`ECO=1` |
| `gemini-lid-power.service` | 守护进程（`Restart=always`，`multi-user.target.wants` 已 enable） |
| `/etc/systemd/logind.conf.d/50-gemini-lid.conf` | `HandleLidSwitch=ignore`（三条），免得 logind 去 suspend 已被 mask 的 target |
| ~~`gemini-config` 开关 `lidpower`~~ | 2026-11-12 已删除：只是 enable/disable 守护进程，直接 `systemctl disable --now gemini-lid-power` |

**安全网（无人值守也要能恢复）**

1. 每次合盖都 arm `systemd-run --on-active=900s --timer-property=AccuracySec=1s
   --unit=gemini-lid-restore … opened` —— 到点**无条件**点亮，与守护进程死活无关。
2. 开盖立即取消定时器；没有记录到亮度时**不动亮度**（早期版本会拉到最大 1023）。
3. 守护进程 SIGTERM 退出前恢复；开机用 `EVIOCGSW` 对账（盖开着却残留合盖状态 → 立刻恢复）。
4. 所有 `SW_LID` 设备消失（驱动异常）也恢复。
5. 任何情况下 root 一条 `gemini-lid-power opened` 救回。

**踩到的两个坑**

* `OnActiveSec` 默认有 **1 分钟精度窗口**：60 秒的救生索实测拖到 ~120 秒才触发
  （第一次测试屏幕黑着等到 66 秒还没亮）。必须 `--timer-property=AccuracySec=1s`，
  改完 45 秒的测试 **49 秒**就恢复。
* uinput 模拟设备：内核**只在状态变化时**才把 `SW` 事件送给客户端，每轮发同一个值会被静默丢弃
  （logind 只看到一次，晚打开的读端一条都收不到）。`tools/lid/lidsim.py` 改成先发相反值
  再发目标值，之后模拟与真合盖走完全相同的路径。

**实测（设备 A）**：`gemini-lid-power test 45` → 亮度 1023→0、`policy0 max` 1547000→1014000、
定时器 active，**49 秒自动恢复**并取消定时器；uinput 模拟合盖 `logind LidClosed=true`、
亮度 0 + eco + 900 s 定时器，模拟开盖亮度回到 1023、频率回全频段。

### 2026-11-07 18:5x：深省电三件 + 一个真 bug

合盖原来只做"背光 0 + CPU eco"，实测合盖后 GPU 仍停在 442.5 MHz、A72 两个大核照常供电。
现在 `gemini-lid-power` 的 `deep_on()/deep_off()` 再加三件（都有开关，
`sudo gemini-config` → 7 合盖省电，默认全开）：GPU 钉 238 MHz、关 WiFi、停蓝牙、cpu8/9 下线。

**踩到的真 bug**：`scaling_available_frequencies` 的内容首字符就是空格
（`" 338000 676000 ..."`），`tr ' ' '\n' | sort -n | head -1` 于是第一行是空串、
`sort -n` 把空行当 0 排最前 → 取到的"最小 OPP"是空值，写 `scaling_max_freq` 静默失败，
日志里连一行都不多（第一版对 policy8 就是这么不生效的）。改用 awk 扫 NF 取最小值。

**实测**（A，`gemini-lid-power test 40`，走 USB gadget 通道，因为合盖会关 WiFi）：

| 状态 | 亮度 | cpu8/9 | 在线核 | WiFi | 蓝牙 | GPU max/cur |
|---|---|---|---|---|---|---|
| 开盖 | 1023 | 1/1 | 0-9 | enabled | active | 442.5 / 442.5 MHz |
| 合盖 | 0 | 0/0 | 0-7 | disabled（wlan0 down） | inactive | 238 / 238 MHz |
| 恢复 | 1023 | 1/1 | 0-9 | enabled（wlan0 up） | active | 442.5 / 238 MHz |

- 离线再上线这条路**是通的**（A72 集群掉电/上电没有挂），所以默认就用 `offline`。
- **但没有任何硬件断电**：`clk_summary` 里 DSI/OVL/RDMA 等 14 个显示管线时钟合盖期间
  仍是 `enable_cnt=1`（325 MHz），`pm_genpd_summary` 的域也全是 on。想真省电必须写 SPM
  （SODI/DeepIdle）+ `suspend_ops`，那是独立的大项目，见 item 11。

## 5. ✅ 电池档位：原厂 3.85 V / 副厂 3.7 V 可切换

**结论**：原厂 Gemini 是 **3.85 V 级电芯（满充 4.352 V，4268 mAh）**，市面替换电池多为
**3.7 V 电芯（满充只能 4.2 V）**。之前内核一律按 4.352 V 充，等于给 3.7 V 电芯过充
（实测电芯 68 °C），而且两套 OCV 曲线混用会把百分比算错。现在两档都能选：

| | 原厂 3.85 V（默认） | 副厂 3.7 V（开关打开） |
| --- | --- | --- |
| 充电终止电压 | 4.352 V | **4.200 V**（芯片按 32 mV 取整，读回 4.192 V） |
| OCV 曲线 | gemini-pda-mainline `0372` 提案的 4 温度 × ~90 点表 | 4.2 V 电芯曲线（4.20=100%，3.85≈57%，3.66≈27%） |
| 容量 | 4268 mAh | 4000 mAh |
| 内阻 | 供应商电压表 **+ 75 mΩ 检流路径**（vendor 的 165 mΩ = 90 mΩ 电芯 + 75 mΩ 路径） | 供应商表 × 2.9（本机实测 ~200 mΩ @ 40 °C） |

怎么切：`sudo gemini-config`（硬件开关页「副厂 3.7V 电池」，默认关 = 原厂）或
`sudo gemini-battery-profile stock|aftermarket37|show`。**不用重启**：

* 充电终止电压 → charger 的 `constant_charge_voltage`（运行时属性）；
* 电量计曲线 → `/sys/module/mt6351_fgadc/parameters/pack_37`（内核补丁 0050，DT 里两套
  `*-alt` 表）；切换时作废旧 SoC 重锚、设计容量跟着换、`power_supply_changed()` 刷新 UPower。

设置存 `/etc/gemini/battery-profile`，开机由 `gemini-battery-profile.service`
（`Before=NetworkManager.service`）重放，换电池后没有过充窗口。

**实测（device B，1.2 A 恒功率放电）**：4.14 V → 硬件掉电，模型算掉 1.86 Ah、积分器算
1.42 Ah；拟合 V = a + b·x + c·x² + R·i 得 **R = 211 mΩ**（残差 RMS 62 mV），而当时 DT
内阻只有约 70 mΩ —— 这就是"负载下电量低报十几个点"的根因。`capacity-model` 的
0.937（4000/4268）以前只写在注释里没生效，所以 `charge_full_design` 一直是 4268 mAh。

**构建坑**：`make kernel-gemini` 会把 `patches/dts/mt6797-gemini-battery.dtsi` 装进内核树，
内核树那份是**生成物**，改要改仓库这份。另：插入式 DT 补丁（0060 的 seninf 节点）每跑一次
`prepare-gemini` 会再插一份，dtc 会以 `duplicate_node_names` 中断整个 dtbs 构建，
已由 `scripts/dt-dedupe.py` 在补丁后去重。

**仍然未知**：这块替换电池究竟是 3.7 V 还是 3.85 V —— 需要用户看电池标签；两种都能用，
但档位选错时百分比会偏（选 3.7 V 档对 3.85 V 电芯只是充不满，安全；反过来是过充）。

## 6. ✅ `soc-thermal` 轮询 10 Hz → 1 Hz（2026-11-07 00:4x 完成，已刷 p22）

DT `polling-delay` 100 → **1000**（`polling-delay-passive` 保持 40，真正开始降频时仍密采样）。

**机制验证（ftrace）**：`events/thermal/thermal_temperature` 计数 **9 次 / 10 秒**（改前是 100 次/10 秒），
说明轮询真降到 1 Hz 了。设备上 `od -An -tu4 --endian=big /proc/device-tree/thermal-zones/soc-thermal/polling-delay`
= 1000、`-passive` = 40。

**安全验证（满载 150 s，10 个核全跑 busy loop）**：soc 峰值 **75.8 °C**（第一分钟爬升最快），
之后稳定 70–75 °C；`cooling_device{0..3}.cur_state` **全程 0**（thermal 降频一次都没触发），
85 °C 跳变点没被碰到 —— 说明 1 Hz 采样在这块板上有足够余量。

**诚实的说明**：CPU 侧收益测不出来。改前/改后各测 45 s 的"所有 kworker 合计 CPU"分别是
12.4% / 15.0% 单核——噪声远大于预期收益（thermal 只占其中约 0.6%），所以真正的收益是
**每秒闲置唤醒从 10 次降到 1 次**（省电/减少 C-state 退出），不是可测的 CPU 百分比。

**代价与回滚**：只改 `patches/dts/mt6797-gemini-pda-linux-gemini.dts`（权威 DT），
`make bootimg-gemini` 后刷 p22（约 14 s，只写 10 MB，可远程完成）。
刷前的 p22 已备份：`~/p22-backup/p22-A-before-thermal-20261107.img.gz`（`dd` 出来的 16 MB 整分区，
`gzip` 后 10 MB）。回滚 = 把这个 gz 解开、去掉尾部填充后 `81-spft-flash.sh -p boot` 再刷一次。

## 7. ✅(核心已通，位置解算待开阔天空) GNSS：DSP 已能在我们的内核上跑起来（2026-11-07）

**突破**：之前一直静默是因为用了**另一家厂商包**的镜像/头部（FOTA6 的 39192 字节那张图）。
在真机 Gemian 上抓到的真货是：header 106B（byte15=`0x78` 120 页、byte20=`0x7b`、byte22=44 分片）+
镜像在 Gemian libmnl **偏移 2008669、长度 61440**（sha256 `898a5cca…`）。
把这一对拿到我们的 7.2.9-gemini 内核上重放，DSP 立刻出数据：15 秒 2410 帧
（`0xfe29` 902 / `0xfe2c` 373 / `0xfe28` 372 / `0xfe30` 372 / `0xfe37` 373 / `0xfe14` 18），
`0xfe29` 解扰后是 GPS PRN/载噪比。抓法：`liblogw.c`（只拦 write）+ `hal110`（110 字节抽象地址触发）。

**2026-11-07 11:xx 已完成的部分**：做成了可用功能——`gemini-gnssd`（灌镜像 + 每秒喂帧 +
解扰统计）、`gemini-gnss`（on/off/status/provision）、`gemini-config` 里的 GPS 开关
（**默认关**）、以及底栏托盘图标 `gemini-gnss-tray`（开=跟随主题白色、关=灰色，
尺寸对齐 Breeze 的 SD 卡图标；菜单里有 `状态` 与 `位置：经纬度` 一行）。

**剩余工作（2026-11-07 12:xx 更新）**

| # | 状态 | 内容 |
| --- | --- | --- |
| 1 | ✅ | 头部 hex 内置、镜像从厂商 `libmnl.so` 按偏移/长度/sha256 提取（`gemini-gnss provision`），构建机有 `~/gemini-gnss/dsp-image.bin` 时烤进镜像；默认**关**，`gemini-config` 开关 + 底栏十字准星图标（已做完，见上） |
| 2 | ⬜ | **位置解算**：把 `0xFE28/29/2C/30/37`（解扰后）算成经纬度/NMEA。需要星历（`0xFE2A/2B` GPS、`0xFE3A/3B` GLONASS、`0xFE4A/4B` 北斗）+ 伪距 → 最小二乘。**这是唯一的硬骨头** |
| 3 | ✅ | 写 `/run/gemini-gnss/position` → `gemini-gnss-nmea` 出 `$GPRMC/$GPGGA`（unix socket `/run/gemini-gnss/nmea.sock`）→ `geoclue 2.8.2`（`[network-nmea] nmea-socket=`）→ D-Bus 定位。2026-11-07 已用合成坐标端到端验证：`where-am-i` 打出 31.230400/121.473700，`Description GPS GGA+RMC`。现在只等第 2 行把真坐标算出来 |
| 4 | ⬜ | 户外实测（ixoo 记录：首次定位 158 秒；室内只能证明链路和相位数据） |

**室内实测数据（设备 A，2026-11-07 11:5x）**：`gemini-gnss on` 后 12 s 收 220~1300 帧；
`0xFE03` 发空表时只有 epoch 帧、几乎不出 `0xFE29`，改成每秒发 GPS 1..32 候选星表
（真机 mnld 也是这么发的）后测量稳定出现，托盘显示 `卫星：N 颗（PRN…）`。
30 s 静置也有只出 61 帧（约 2/s）的情况——引擎输出是**突发式**的，别按固定帧率做判据。
镜像属厂商固件，**仓库只存头部 hex 与坐标/哈希，不存镜像字节**。

（历史记录保留）
### 历史：曾经的卡点（已解决）

**2026-11-07：主机侧协议已经 100% 与厂商一致**，靠的是在主机上跑真 mnld
（qemu-arm + PID 命名空间 + 假 DSP，见 `tools/gnss-capture/harness/README-CN.md`）：

* 真 boot 头：106 字节，byte22=`0x1c`=**28 分片**，byte15=`0x4c`=**76 页**（76×512+8=38920）；
* 真镜像：stock libmnl **偏移 2209901、长度 39192**（不是 2525408/45064）；
* 8 条 `0xFE05` setup 的真参数 + 每秒帧全表（含 66 字节卫星表），见
  `tools/gnss-capture/harness/capture-fota6-frames.txt`；
* 时序：第 1 条 setup 之后 mnld **等 DSP 先说话**，补 `0xFE2C` 才继续。

**真机（A）按这些字节原样重放：头 + 28 分片全 ACK（0.23 s）、setup 全发、23 个 1 Hz 心跳，
DSP 一个字节都不回。**（2026-11-07 上午又排除了 EMI-MPU region 20：关掉
（`gps_emi_mpu=0`，补丁 0042）结果一样；同时发现 ROM patch 的哈希是编进 Image 的、
不在模块里，所以"只换 .ko 试别的 ROM patch"行不通。我们镜像里的 ROM patch 与 Gemian 一致，
而 DSP 镜像目前只能从 FOTA6 那一对抓 → "固件版本 ↔ 镜像/头必须配套"是当前最强怀疑，**但 09:10 已否证**：
把内核固件指纹临时切成 FOTA6 并刷 p22，再用 FOTA6 那一对的原始字节重放，
DSP 仍然零回应（设备已回滚）。至此 header/镜像/setup/每秒帧/EMI region/ROM patch 版本
全部控制过，剩下的只有内核侧 WMT 上电与 STP 会话细节，以及"镜像是否真被跳转执行"。） 所以"协议缺参数"这个卡点已经不存在了，剩下的是**内核/固件侧**：
CONSYS/WMT 上电时序、ROM patch 是否真下发、AFE/co-clock、DSP 镜像加载后为何不跳转。
对照实验：Gemian 那一对（mnld 171228 + libmnl 2411928）在沙箱里能绑 `@mtk_hal2mnl`、
能收到 `0x65/0x66`，但**始终不 open `/dev/stpgps`**（原因要再instrument，见 PROGRESS-CN）。
通了以后接 `geoclue` → KDE 定位可用。

旧记录（保留）：传输层早已通，收包 map 与解扰（ror3 ^ 0x59）已验证；过去猜的四条路线里，
② LD_PRELOAD 抓 mnld 已经做成（`tools/gnss-capture/harness/`），①③④ 不再必要。


传输层已 100% 通（boot 头 + 33 分片全 ACK、收包 map 与解扰已验证），只剩两块**数据**：

1. 106 字节 `0xFE08` 头里"图像描述"字段的真值（现在用的是 mnld 里的 MT6759 模板改的）；
2. 8 条 `0xFE05` setup 命令（`0x32 0x0A 0x32 0x36 0x2A 0x34 0x0F 0x15`）的参数字节。

四条路线（细节见 `docs/PROGRESS-CN.md` 续十三）：
① unicorn 跑 `0x34138` + 真 `mnl.prop` 配置；② LD_PRELOAD 抓 Gemian mnld（注意 vendor 版本要配套）；
③ FOTA6 全套 ramdisk + system；④ 实验性试探（已排掉一堆负结果）。
通了以后接 `geoclue` → KDE 定位可用。

### 7b. 2026-11-07 12:3x 室内抓包：有测量、没星历 → 解算器只能等开阔天空

给 `gemini-gnssd` 加了原始帧日志（`GEMINI_GNSS_RAW=1` → `/var/log/gemini-gnss/raw.log`，
每行 `<monotonic> <ident> <len> <加扰 payload hex>`，32 MiB 自动轮转），在设备 A 室内连跑
321 s，用新工具 `tools/gnss-analyze.py` 分析（14084 帧）：

| ident | 帧数 | 含义 |
| --- | --- | --- |
| 0xfe29 | 8496 | 每通道测量记录（57 字节） |
| 0xfe2c | 1401 | epoch 结束 |
| 0xfe28 | 1400 | epoch 头（约 4.2 条/秒） |
| 0xfe30 / 0xfe37 | 1400 / 1342 | 未映射的 57 / 61 字节记录 |
| 0xfe32 / 0xfe31 | 44 / 1 | 分片/引导 ACK |

**没有任何 0xfe2a / 0xfe2b**（GPS 子帧批头/子帧），也没有 GLONASS(0xfe3a/3b)、BeiDou(0xfe4a/4b)。
没有星历就只有伪距、算不出卫星位置 → **室内永远不可能定位**，这解释了所有"有测量、无位置"的现象。

另外两个必须记住的实测事实：

1. 每秒 `0xfe29` 条数在爬升（22 → 49 → 62 → … → 104），说明接收机在逐个通道**捕获/跟踪**；
   室内只稳定跟到 PRN 2（8422 条，最强 C/N0 25 dB-Hz）和零星 PRN 37。
2. **厂商那张 0xfe29 字段表对本机固件不完全成立**：表里 byte21 是"1.5 s 单位的发射时刻"、
   byte25 是"整码片数(0..1022)"，实测 byte21 只有 0/6 两个值、byte25 只有 0..23、byte6 的
   0x40"有效位"在 8496 条里一次都没置过。所以解算器不能照抄字段表，必须先用**开阔天空 +
   真值**（有了 0xfe2b 星历和 ≥4 颗卫星）标定字段位置，再写最小二乘。

因此这一项现在的状态是：**链路/固件/驱动全部就绪，唯一缺口是"看得见天空的实测数据"**。
户外自测步骤（一条命令跑完）：

```bash
# 设备上（机身朝上放在窗外/阳台，插电，Wi-Fi 可有可无）
mkdir -p /etc/systemd/system/gemini-gnss.service.d
printf "[Service]\nEnvironment=GEMINI_GNSS_RAW=1\n" > /etc/systemd/system/gemini-gnss.service.d/50-raw.conf
systemctl daemon-reload && gemini-gnss on      # 至少跑 15 分钟（ixoo 记录首次定位 158 s）
gemini-gnss status                             # 看"当前卫星"是否涨到 5 颗以上
# 抓回来分析（主机上）
ssh root@<ip> 'cat /var/log/gemini-gnss/raw.log' > /tmp/raw-outdoor.log
tools/gnss-analyze.py /tmp/raw-outdoor.log     # 应该能看到 0xfe2a/0xfe2b 出现
```

**GeoClue 那一半已经做完并实测通过**（见下节），所以解算器一写 `/run/gemini-gnss/position`，
应用立刻就能拿到位置。只有日志里出现 0xfe2a/0xfe2b 之后，写解算器（星历解码 + 伪距 + 最小二乘）才有可验证的目标；
解算出来后再接 geoclue（NMEA 走 pty 或直接写 `/run/gemini-gnss/position`）。

### 2026-11-07 13:1x 结论：USB-C host 全链路验证通过（含拓展坞/读卡器/SD 卡）

**补的两处内核缺口**（`patches/config/gemini-arch-linux-gemini.fragment`，都是 built-in，
只需刷 p22）：
- `CONFIG_SCSI` 原本**根本没开**（`# CONFIG_SCSI is not set`）→ 存储设备能枚举却永远没有 `/dev/sda`。
  现在 `CONFIG_SCSI=y`、`CONFIG_BLK_DEV_SD=y`、`CONFIG_CHR_DEV_SG=y`、`CONFIG_USB_STORAGE=y`、`CONFIG_USB_UAS=y`。
- exFAT/NTFS 也都没开 → 现在 `CONFIG_EXFAT_FS=y`、`CONFIG_NTFS3_FS=y`（`CONFIG_NTFS3_LZX_XPRESS=y`）。
  镜像里还有 `exfatprogs`（`mkfs.exfat`）和 `ntfs-3g`（FUSE 兜底）。

**真机链路（走后口 → USB2.0 HUB → microSD 读卡器）**：
```
usb 1-1: Hub 214b:7250 (Huasheng USB2.0 HUB)
usb 1-1.3: 14cd:1212 Super Top microSD card reader
usb-storage 1-1.3:1.0 → scsi host0 → sg0 → sda 7.82 GB
mount -o ro /dev/sda5 /mnt/usb  → 4.1G 数据可读，dd 8MB 6.8 MB/s
```
失败的两次（`Media removed` / `FAT read failed` / `hostbyte=0x07` 读最后扇区超时）都是**这张卡/读卡器
本身不稳**（读卡器随后整机复位，重新 `unbind/bind usb-storage` 就又好了），不是口的问题。

**exFAT / NTFS 实测**（不动用户的卡，用 /tmp 里的 64 MiB 循环镜像）：
```
mkfs.exfat  → mount -o loop  → exfat 挂载、新建文件 OK
/proc/filesystems 里已有 exfat + ntfs3（NTFS 用 ntfs3，ntfs-3g 也在）
```

**两个使用注意**：
- 从 ssh 里用 `udisksctl mount` 会失败（`NotAuthorizedCanObtain`，没有 logind 会话/agent）；
  桌面会话里（KDE 设备通知器）是正常的，polkit 认的是"活动本地会话"。
- 插着卡读的时候如果出现 `Media removed`，先 `echo 1-1.x:1.0 > /sys/bus/usb/drivers/usb-storage/unbind`
  再 `bind` 重新探测，不必重启；读卡器本身复位会让 SCSI 实例消失。

### 7c. 2026-11-07 13:0x GeoClue 接入完成（等解算器写 position）
- GeoClue 2.8.2 无本地串口 GPS 源，用 `[network-nmea] nmea-socket=/run/gemini-gnss/nmea.sock`；
  新增 `gemini-gnss-nmea`（position 文件 → `$GPRMC/$GPGGA` → socket）与 `gemini-gnss-nmea.service`；
  `geoclue` 包加入图形栈，配置由 `build.sh` 自动写。
- 真机 E2E 通过：假位置 → `where-am-i` 打印 `Latitude 31.230400 / Longitude 121.473700 /
  Altitude 12.3 / Description GPS GGA+RMC`。


### 7d. 2026-11-07 13:5x 星历改从公网取（已实现），但字段标定被"卫星号不可信"卡住

**已实现并验证**：
- `tools/gnss-rinex.py fetch` 从 IGS/BKG 镜像下当天 BRDC（`BRDC00WRD_S_<YYYY><DOY>0000_01D_MN.rnx.gz`），
  解析 RINEX 3 mixed nav 的 GPS 记录 → `nav.json`（角度统一成「半圈」，与解算器一致）。
  实测：32 颗星、sqrtA 5153.6–5153.8、倾角 54–57°、星龄 0.26 h。
  坑：BNC 生成的 RINEX 把 `toe` 写成周内秒（不是日历历元）；数据行是第 4 列起 4×19 字符。
- `gnss-solve.py` 新增 `load_nav()`、有限差分卫星速度、含 Sagnac 的**预测多普勒**、
  `doppler`（时间偏移搜索）和 `ident`（用几何相关性反推「这条记录是哪颗星」）子命令。

**卡点（比"字段没标定"更根本）**：`0xfe29` 里那个被当成卫星号的字节不可信。
用户实际位置（广东东莞大岭山，22.92N 113.87E）下，当时的可见星是
16(65°)/26/31/27/28/3/4/32/8/29 —— **没有 PRN 2**，可记录里 11836 条都是 byte1=2、另外 304 条是 37。
把 5 种字段类型 × 52 个偏移与 10 颗可见星的预测多普勒做相关，最高 |r| 只有 0.16，**全部对不上**。

**更根本的一点**：室内这 20 分钟里 DSP 只跟踪到**一颗**卫星（几乎全是 byte1=2）。
换句话说，就算星历、字段、aiding 全对，室内也**没有 4 颗星可用**，定不出位置。
Android 能在室内"定位"，靠的是 EPO/BEE 辅助 + 常常是 WiFi/基站融合定位，不是室内 GNSS 解。

**下一步（只需一次强信号抓包，5–10 分钟）**：
1. 0xfe2b 有奇偶校验，能直接给出真实卫星号 → 先验证 LNAV 位图，再建立"记录↔卫星"的对应；
2. 用 RINEX 预测的多普勒/距离率对标 `0xfe29` 每个字段 → 一次把所有偏移标定完；
3. 有了正确字段才能生成 `0xFE02` aiding（预测码相位+多普勒），把室内可跟踪星数从 1–2 拉到 4+。

## 8. 🚧 摄像头：前摄 + subdev 已通，缺 ISP / 后摄

- **已经通了**（2026-11-15 复测）：
  - 前摄 Hi-556 在 **DT `&i2c3`（`i2c@11014000`，运行时 `/dev/i2c-5`）0x20**，
    chip id `0x0556`；`mt6797-seninf` 绑定成功。
  - 媒体拓扑：`/dev/media1` = `hi556 5-0020`（`/dev/v4l-subdev1`）→
    `1a040000.seninf`（`/dev/v4l-subdev0`）→ `mt6797-camsv0`（`/dev/video3`）。
  - `/dev/video3` 可抓 1296×972（1,574,640 B）和 2592×1944（6,298,560 B）Bayer；
    `MBgA`=GRBG10、`MBRA`=RGGB10。
  - **0104 的红/蓝平衡、模拟增益、曝光、数字增益、测试图案、水平翻转控件**
    通过 `/dev/v4l-subdev1` 真正可见/可设。
  - **0113** 让 `seninf_set_fmt`/视频 `S_FMT` 真正调用 sensor 的 `set_fmt`，
    并用 sensor 返回的尺寸和 Bayer 顺序更新接收机；`horizontal_flip=1` 后
    重新设 `MBRA` 可正常流式（不重设会在 STREAMON 返回 `-EPIPE`，这是保护）。
  - `tools/camera-frame-to-color.py` 做双线性去马赛克 + 亮部灰世界白平衡 +
    色度降噪，1296×972 / 2592×1944 都能出彩色 PPM/PNG。
  - **`gemini-camera`** 图形界面（应用菜单“Gemini 摄像头”）：1296×972 预览
    （B 实测 19.6 fps）、拍照、全分辨率拍照、镜像预览；照片存
    `~/图片/GeminiCamera/`，依赖 `python-numpy` + `gtk3` + `v4l-utils`。
- **还没做**：
  1. **没有 ISP**：LSC、标定 AWB、降噪、gamma/CCM、3A 都没有，低光/逆光画质有限；
  2. **后摄 MAIN 口没有模块**：`camera_main@28` 在 `&i2c2`（运行时 `/dev/i2c-2`）
     0x28 无 ACK（`i2cdetect -y 2` 只有 0x1c 的 UU），DT 保持 disabled；
  3. mainline 仍没有完整 imgsensor/mtk-cam/ISP 框架；
  4. CAMSV 仍用 `vb2_dma_contig`（6.3 MB 连续 DMA）；CMA 已 128 MB，本轮全分辨率
     抓帧没有再报 page allocation failure，但没换成 DMA-SG / M4U；
  5. 合盖/s2idle 后摄像头重新打开的回归还没专门做。
- **下一步**：要 ISP 就得写 seninf/ISP 平台驱动或移植 vendor cam；后摄先拿到实物读
  chip id 再改 compatible。如果只是“能用摄像头”，当前 subdev + 用户态彩色已经够。

## 9. ⬜ 蜂窝基带 / 电话短信（大工程）

DT 只有 `modem@10014000` 的"观察"节点，内核树**没有 CCCI**（`drivers/misc/mediatek/ccci` 不存在）。
要做需 CCCI + modem 管理 + RIL/HAL 全套。

## 10. ✅ USB-C host / OTG（真 U 盘已验：sda/sda5 挂载 + exFAT/NTFS 内建）

（原记录：`/sys/class/usb_role/` 为空 → role-switch 没绑上。**2026-11-07 复测已不成立**，
USB1/MUSB 主机早已绑定并注册出 `usb1` 根集线器，见下节实测。）

### 2026-11-07 实测：已完全打通（插拓展坞 + 读卡器 + SD 卡验证）

早先记的「`/sys/class/usb_role/` 是空的、role switch 没绑定」已经不成立。设备 A 上现在的状态：

```
11200000.usb -> /sys/bus/platform/drivers/musb-mtk        # USB1/MUSB 主机已绑定
11271000.usb -> /sys/bus/platform/drivers/mtu3             # 左口 gadget（我们的网络）
musb-hdrc musb-hdrc.4.auto: MUSB HDRC host driver          # 注册出了 usb1 根集线器
usb1 -> /sys/devices/platform/11200000.usb/musb-hdrc.4.auto/usb1
```

原因是权威 DTS 里早就把 USB1 打开了（`patches/dts/mt6797-gemini-pda-linux-gemini.dts` 第 2431-2443 行）：
`&usb11_tphy`/`&usb11_u2`（带 `mediatek,force-a-session-valid`）/`&usb11` 全部 `status = "okay"`。
内核配置也齐：`CONFIG_USB_MUSB_HDRC=y`、`CONFIG_USB_MUSB_HOST=y`、`CONFIG_USB_MUSB_MEDIATEK=y`、`CONFIG_TYPEC_FUSB301=y`。

两个 Type-C 口的分工（`/sys/class/typec/port0|port1`）：

| 口 | 控制器 | DT 声明 | 实测 |
| --- | --- | --- | --- |
| 右（i2c0 @0x25, `fusb301a`） | USB1 / MUSB 主机 | `data-role = host`、`power-role = source` | `port0` = `[host]/[source]` |
| 左（i2c1 @0x25, `fusb301`） | USB3 / MTU3 gadget | `data-role = device`、`power-role = sink` | `port1` = `[device]/[sink]`，我们的 RNDIS 就在这个口 |

VBUS 链路也在 DTS 里且归属明确：`usb11_drvvbus`（GPIO94）→ `usb11_vbus`（GPIO72）→ 由 `fusb301a` 的
`vbus-supply` 消费；空载时两者都是 `state=disabled`（正确）。存储侧 `exfatprogs`/`ntfs-3g` 已进基础包，
U 盘/U 盘 exFAT 挂载不需要额外装东西。

**后续实测（2026-11-07 之后）**：右口插拓展坞 + 读卡器 + SD 卡已实际通过
（`/dev/sda`、`/dev/sda5`，exFAT/NTFS 挂载正常，dd 约 6.8 MB/s）；
全速（12 Mbps）设备**直插**右口也正常，但**经 hub 不行**（MUSB split 传输缺陷，见 §25）。

## 12. ✅ 镜像里的垃圾清理（2026-11-07 12:2x 完成，省 944 MiB）

装 firefox（282 MiB）后 6 GiB 镜像只剩 85 MiB，于是一次性清掉"装机包自带、这块板子用不到"的东西：

| 目录 | 清理前 | 关键判断 |
| --- | --- | --- |
| `/usr/share/locale` | 493 MiB | KDE/Qt 80 多种翻译，只留 `zh*` + `en*`（zh_CN 本身只有 10 MiB） |
| `/usr/share/doc` | 168 MiB | 帮助文档/HTML 手册；**`/usr/share/licenses` 保留**（许可证正本） |
| `/usr/share/man` + `/usr/share/info` | 128 MiB | 机器上连 `man` 命令都没有 |
| `/usr/share/icons/oxygen` + `Oxygen_*` | 157 MiB | Plasma 6 默认 Breeze，这套没人选 |
| `/usr/share/swcatalog` | 29 MiB | AppStream 元数据，只有 Discover 用 |

**结果**：树 6059 MiB → 5114 MiB（-944 MiB）；6 GiB 镜像可用空间 85 MiB → **828 MiB**；
`firefox`/`plasmashell`/`kwin_wayland`/GNSS 栈/`breeze` 图标/`zh_CN`/模块/内核头 全部完好，
相对路径悬空链接只剩内核头树里 16 条（其它架构的 dts include，无害）。

**刻意保留**：`/usr/include/{qt6,KF6,c++}`（74 MiB，设备上真要编东西时才用；删了会让
`makepkg` 编 Qt 应用失败）、`tessdata` 18 MiB、`/usr/lib/node_modules` 175 MiB（pi 本体）。

## 11. ⛔ 记录在案、暂不投入

| 项 | 原因 |
| --- | --- |
| cpuidle / SODI / DeepIdle | PSCI 深睡要 SPM 程序；试 vendor `0x0010000` **直接挂死**（`docs/CPUIDLE-CN.md`）。s2idle 已可用（`gemini-suspend`），但 `mem`/SODI 还没打通；SPM mem 驱动已进仓库（0107），当前卡在 A72 热插拔 + i2c-7/DVFSP（见 §38/§41），不是 PCM |
| DPMS 息屏 | 面板驱动 DSI generic write 在 CRTC 重编程后不返回，改它要动 mtk-drm，风险大于收益；用 `gemini-idle-dim` 只关背光替代（见 §40） |
| 500 MHz VDEC / 零拷贝 MM21 | **已结案（不适用）**：500 MHz 实测解码即挂死（没有 MMDVFS 抬 Vcore），442 MHz 是天花板；MT6797 无 MDP/VPP 去瓦片单元、v4l2-m2m 串行 1 帧在飞，零拷贝无路可走。已加 `MVDEC_SAFE_MAX_MHZ=442` 护栏（见 PROGRESS「第 3 项」） |

## 13. ✅ WiFi 每次重启换 IP（2026-11-07 14:4x，已修并进镜像）

- **现象**：重启后设备在局域网换地址（.155 → .171 → .137），每次都得重扫网段。
- **根因**：出厂 NVRAM 没烧 WiFi MAC，CONSYS 固件**每次上电自己编一个**；
  `radio.c` 直接采用 `capability->mac_address`，而 DHCP 的 client-id 就是 `01:<MAC>`
  → 路由器每次都当新设备发新租约。驱动没有 `.ndo_set_mac_address`，NM 也改不动
  （日志 `failed to set MAC address to BE:6F:… (scanning)`）。
- **修法**：`patches/kernel/0043` 加 `mac_override` module 参数（探测阶段覆盖，
  这是固件唯一会学到站点地址的时机）+ `gemini-wifi-mac` 按 **eMMC 序列号派生** `02:xx:…`
  （存 `/var/lib/gemini/wifi-mac`，写 `/etc/modprobe.d/10-gemini-wifi-mac.conf`）
  + `gemini-wifi-mac.service`（`Before=gemini-wifi.service`）。
- **为什么不会冲突**：地址只由序列号决定 → A=`02:31:c4:4c:ff:8e`、B=`02:7a:32:bd:bf:2c`；
  重刷镜像也不变（不想固定可用 `gemini-wifi-mac random`）。
- **实测**：第 1 次重启 MAC 变、拿到 .137；第 2 次重启 **MAC 与 IP 都不变**，`ping 1.1.1.1` 通。

## 14. ✅ 刷完自动连家里 WiFi（2026-11-07 17:0x）

`sudo tools/nm-export-wifi.sh` 把宿主 WiFi 档案导到 `~/.pi/agent/.secrets/wifi/`（700/600），
构建时只读挂进容器，`scripts/rootfs/build.sh` 净化（去 `interface-name`/`bssid`/`timestamp`、
强制 `autoconnect=true`、5G 给 `priority=10`）后写进镜像的
`/etc/NetworkManager/system-connections/`（600 root:root）。PSK 永不进仓库。

真机验证：A 重启后零干预连上 `BM_WIFI_5G`，IP 仍是 `.137`（MAC 固定 → 租约不变），启动 14.688 s。

## 15. ✅ 开机后底栏（Plasma 面板）很久才出现（2026-11-07 23:xx）

**现象**：开机后壁纸先出来，底部面板要再过 10 s 左右才出现。

**测量方法**（本机没有 grim，KWin 也没有 `zwlr_screencopy_manager_v1`；spectacle 太重，
每秒一次会拖慢被测对象）：用 KWin 的 `org.kde.KWin.ScreenShot2.CaptureArea`
只抓底部 60 px（2160×60，518 KB，约 60 ms/次），算中间 30 % 宽度那一段的均值/标准差
——壁纸是 `mean≈492`，面板背景是 `mean≈631`。采样 0.6 s 一次，profiler 自身开销可忽略。
系统栈用 `eu-stack`/`gdb` 采样（A 机有 elfutils）。

**实测时间线（A 机，KDE 镜像，26 个 plasmoid 的面板）**：

| 阶段 | 时间（uptime） | 说明 |
| --- | --- | --- |
| multi-user.target | 13.2 s | 已优化过，见第 1 项 |
| getty@tty1 → login → 用户管理器 | 15.4 → 22.8 s | 其中 `systemd-logind` 自己 4.1 s（枚举输入设备） |
| KWin 起来 | 26.1 s | |
| plasmashell 启动 | 31.8 s | |
| 壁纸出现 | 37.6-42.2 s | |
| 底栏出现 | 43.9-52.0 s | **壁纸→底栏 = 7-13 s，就是用户感知的"很久"** |

**根因（逐项二分，同一台机器、只改面板配置重启 plasmashell）**：单核 CPU，
`gdb` 栈 30 个采样全部落在 `libQt6Qml`（`QQmlTypeLoader::load` 等待 loader 线程 +
`dlopen` 插件），是 **QML 求值 + 插件动态加载的纯 CPU 时间**，不是 I/O：

| 面板内容 | 壁纸→底栏 |
| --- | --- |
| 只有一个数字时钟 | 1.4 s |
| + kickoff（应用菜单） | 2.8 s（≈+1.4） |
| + icontasks（任务栏） | 2.2 s（≈+0.8） |
| + pager/showdesktop/marginsseparator | 2.1 s（≈+0.7） |
| + systemtray（空） | 4.9 s（≈+3.5） |
| + systemtray 的 18 个图标（全部） | 4.9 s（图标本身几乎免费） |
| 全部（当前配置） | 8.4 s |

开机时同一套配置是 12-13 s（比热重启慢一倍），而**把 systemtray 整个去掉**后开机
只要 7.1 s → 面板里最贵的是 **systemtray 容器本身（开机约 6 s）**，而且**删掉 7 个
用不到的图标（printmanager/vault/cameraindicator/dwellclicker/keyboardindicator/weather/kup）
一点也没快**（13.6 s）。也就是说这份代价是固定的，只有"没有 systemtray"才能省掉。

**已落地**：
- `gemini-boot-boost`（新命令 + `gemini-boot-boost.service`，`WantedBy=multi-user.target`，
  `Type=simple` 不阻塞目标）：开机就把三个簇钉到 `performance`（A72 在 ~46 s 才上线，
  脚本每秒重扫 `policy*` 所以晚出现的簇也会被钉住），等 plasmashell 跑满 25 s 或到
  100 s 上限后用 `gemini-cpufreq apply` 交回 state.conf 里的模式。
  实测**壁纸从 42.2 s 提前到 37.6-38.5 s（-4 s）**，底栏基本不变（它不是在等 CPU）。
  `touch /etc/gemini/no-boot-boost` 可关。
- **试过但没用**（别重复）：
  - `QML_DISK_CACHE=qmlc` + `QML_DISK_CACHE_PATH=~/.cache/qmlcache`：确实写出了 4.7 MB /
    311 个 `.qmlc`，但第二次启动的底栏时间没变（瓶颈是 `dlopen` 不是 QML 编译）；
  - 把 `gemini-libs-preload` 提前成系统级 unit（`basic.target` 后、`Type=simple`、
    nice 10 / ionice idle，20.9 s 就预热完，早于 plasmashell）：底栏时间无变化 → 不是冷 I/O；
  - 只删 7 个用不到的托盘图标：无变化（见上表）。
- **想再快只能这样（需要用户拍板）**：去掉 systemtray（面板提前 ~7 s，但没有音量/
  网络/电池/亮度/GNSS 图标）；或者接受现状。**NextKDE 是 KOS/quickshell 面板，不适用本项。**

## 16. ✅ 开机链路深挖第二轮：multi-user 13.3 → **9.95 s**、桌面 27.8 → 24.4 s（2026-11-07 23:xx）

第一轮（第 1 项）把 systemd 报到 multi-user 压到 15 s 左右，但"进桌面"仍要 30 s 上下。
这轮用 `strace -f -tt -T` + `/proc` 20 ms 采样（`boottrace.py`，只记关心的进程名）
逐段拆开：**0→7.4 s 内核+sysinit**、**7.4→9.9 s multi-user**、9.9→12.2 s login/PAM、
12.2→24.4 s 用户会话（其中 startplasma 3.4 s、KWin DRM 初始化 3.2 s、plasmashell 6 s）。

**找到并修掉的 5 处（都在 critical chain 上）**：

| 问题 | 证据 | 修法 | 收益 |
| --- | --- | --- | --- |
| `gemini-config` 每次启动都跑 `systemctl list-unit-files` 判断 ssh 单元名 | strace 里是一次 `ppoll(25 s)` 等了 **4.13 s** | 改成看 `/usr/lib/systemd/system/ssh.service` 在不在 | 4.1 s |
| `gemini-config-apply` 里 `nmcli` 在 NM 起来之前调用（D-Bus 激活 + 失败重试） | apply 5.9 s，日志 `wifi=0 应用失败` | `After=/Wants=NetworkManager`，`nmcli --wait 2/3`，NM 没起来就直接跳过 | 与上一条合计 5.9 → 1.5 s |
| `do_gpu` 在 apply 里**同步**跑 `gemini-gpu-freq`（要等 panfrost 离开 deferred probe） | blame `gemini-gpu-freq.service` 4.26 s | 像 do_a72/do_cpu 一样丢后台；单元改 `Type=exec`（job 在 execve 就结束，不再吊着 multi-user） | 4.2 s |
| NM 被 `After=gemini-wifi.service` 挡住（固件下载 1.65 s 后才起 NM） | critical-chain: basic → wifi 1.65 → NM 0.77 → apply | drop-in 改成只 `Wants=`，让 wifi 与 NM 并行（NM 处理 wlan0 热插拔） | 1.7 s |
| `systemd-udev-settle` 每次开机都白等 1 s（只有首启扩分区需要它） | blame 992 ms | 给它和 `gemini-firstboot-resize` 同一把条件开关 | ~1 s（并行 I/O） |

**结果（A 机，连刷 4 次重启）**：boot `15.07 s → 11.68 s`，multi-user.target
`13.32 → 9.95 s`，`Started KDE Plasma Workspace` `27.84 → 24.44 s`；
WiFi 照旧自动连上（`wlan0 … 192.168.88.137`，MAC 固定 → 租约不变）。

**还剩的（按性价比排序，未做）**：
- `dev-mmcblk0p29.device` 2.7 s + `systemd-udev-trigger` 1.6 s（30 个分区的冷插拔），
  想动要收窄 udev 规则或砍分区；
- 用户会话里 15.6→19.6 s 那 4 s：`startplasma-wayland` 先触发一次 user manager
  `daemon-reload`（日志 `Reload requested from client PID … startplasma-way`），
  再等 systemd 起 KWin；`kbuildsycoca6` 已排除（实测 0.2 s）；
- KWin 19.8→23.1 s 是 DRM/后端初始化（`No backend specified…`、`Could not find edid for DSI-1`），
  之后还有 9 条 `Failed to create framebuffer: 无效的参数`（不影响出图）；
- plasmashell 起来后到面板出现仍是第 15 项那 8-12 s（systemtray 容器）。

### 16b. 会话启动段（startplasma + KWin）逐段拆解（2026-11-07 23:4x）

用 `/proc` 20 ms 采样（记录进程 comm **变化**，因为 fork 后 exec 才改名）+ 给
`plasma-kwin_wayland.service` 加一次性 `QT_LOGGING_RULES=kwin_core.debug=true`，
拿到这一段（A 机，进程名叫 `startplasma-way` 的那个二进制）：

| 时刻 | 事件 | 与上一段间隔 |
| --- | --- | --- |
| 14.26 | 登录 shell zsh 开始跑 `.zprofile` | — |
| 15.09 | `startplasma-wayland` 起来（`gemini-scale-guard --start` 用掉 0.8 s） | 0.8 s |
| 16.53 | 用户 D-Bus（dbus-broker）就绪（user manager 初始化 + environment generators） | 1.4 s |
| 17.85 | `Reload requested from client PID 860 ('startplasma-way')`（user manager daemon-reload） | 1.3 s |
| 18.37 | `kwin_wayland_wrapper` 启动 | 0.5 s |
| 18.55 | `kwin_wayland` 进程 | 0.2 s |
| 19.58 | KWin 第一条日志（**1.03 s 全在动态链接**：libkwin/Qt6/KF6/Mesa） | 1.0 s |
| 20.22 | `No backend specified, automatically choosing drm` | 0.6 s |
| 21.70 | `Added render device /dev/dri/renderD128` → 21.96 `card0`（两块 DRM 设备枚举） | **1.5 s** |
| 22.32 | `OpenGL compositing has been successfully initialized`（libinput 22.10） | 0.4 s |
| 22.74 | `Read mode 1080x2160@57097` | 0.4 s |
| 23.41-23.47 | 17 个插件特效全部加载完 | 0.17 s（很快，不值得裁） |
| 23.60-24.21 | **9 条 `Failed to create framebuffer: 无效的参数`** | 0.6 s |
| 18.99 / 24.44 | plasmashell 进程 / 拿到 `org.kde.plasmashell`（Type=dbus，= 外壳初始化完） | 5.45 s（QML/containment，和第 15 项同源） |

**结论：这一段不是 I/O 也不是"可以并行"的问题**——顺手验证了三个候选，全部排除：
- 冷读 `libgallium-26.2.6.so`（51 MB，panfrost 的 gallium 驱动）**只要 0.19 s**（288 MB/s），
  所以"把 GPU 库提前预热"没有收益（`gemini-libs-preload` 也就不必加 `/usr/lib/dri`）；
- 29 个 KWin 特效（17 插件 + 12 scripted）总共只花 0.17 s，裁特效省不到什么；
- flatpak 的 user-environment-generator 每次 0.08 s，不是它。

**实际修掉的一处**：`org.kde.KSplash` 的 D-Bus 激活。镜像故意不开机动画
（`ksplashrc Engine=none`），所以每次都没人认领这个名字，但 `startplasma` 仍会
D-Bus 激活它 → `plasma_waitforname` 干等到 **60 s 超时**才失败退出：
`18.16 Created slice … dbus-:1.2-org.kde.KSplash` / `78.00 WaitForName: … timeout` /
`78.01 … Failed with result 'exit-code'`。当时用同名的**用户级**服务文件
`~/.local/share/dbus-1/services/org.kde.KSplash.service`（`Exec=/bin/true`）把它换掉：
激活立刻成功、进程秒退，`systemctl --failed` 干净。**2026-11-08 深夜改法**：两个同名服务
文件会让 dbus-broker 打一条 **error 级**的 `Ignoring duplicate name 'org.kde.KSplash'`，
所以改成直接改写包内 `/usr/share/dbus-1/services/org.kde.KSplash.service` 的 `Exec`
（由 `gemini-image-patches` 负责，pacman 钩子在 plasma-workspace 升级后自动重打），
用户级覆盖文件已删除 —— 现在这条 error 日志也没了。

### 启动日志清理（2026-11-08 23:xx）

目标：两台设备 `journalctl -b -p err` 为空。改动三处 + 一条构建教训：

| 现象 | 根因 | 处理 |
| --- | --- | --- |
| 每次启动 28 条 `KConfigIni: … kwinrc, line N: Invalid entry (missing '=')` | `rootfs/desktop-configs/{kde,nextkde}/kwinrc` 用 `;` 写注释，**KConfig 只认 `#`** | 两个模板的 `;` 注释全改 `#` |
| 每次启动 24 条 `QSqlQuery::value: not positioned on a valid record`（plasmashell） | Plasma 6.8.2 查 kactivitymanagerd 的"最近使用"库，表为空时 Qt6 SQL 就这么警告（上游噪音） | 用户单元 drop-in `plasma-plasmashell.service.d/50-gemini-logging.conf` 只对它关掉 `qt.sql.qsqlquery.warning` |
| err 级 `Ignoring duplicate name 'org.kde.KSplash'` | 为了绕开 `plasma_waitforname` 的 60 s 空等，之前放了一个**同名用户级 D-Bus 服务覆盖**，dbus-broker 见到两个同名文件就报 error | 改成 `gemini-image-patches` 直接改写包内 `/usr/share/dbus-1/services/org.kde.KSplash.service` 的 `Exec=/bin/true`（pacman 钩子保证 plasma-workspace 升级后重打），并删除用户级覆盖 |
| （B 机刷后首启）18 条 `terminal TX queue=…` | WiFi 驱动真触发了一次 **HIF terminal fault -110**（`leaving the BSS failed`，固件还没 ready 时 NM 就来配置）→ 固件重启后自愈 | 只在"刷完镜像的首启"出现一次，之后两次干净重启都是 0；属一次性自愈，先观察不改驱动 |

### REUSE 构建不会安装新依赖（2026-11-09 踩到）

`make rootfs-kde REUSE=1` 跳过整个 pacman 阶段（阶段 2），所以**往基础包列表里新加的包
不会进镜像**。FM 收音机界面新依赖 `python-cairo`，加进 `build.sh` 的基础包后，reuse 打出来的
镜像仍然没有它 → 设备上点图标直接 `ModuleNotFoundError: No module named 'cairo'`，
界面起不来（A 机因为我手工 chroot 装过才正常，B 机就中招了）。

处理：`scripts/rootfs/build.sh` 在 `if [ "${REUSE}" = 1 ]` 分支里用
`pacman_install "复用基线补齐" python-cairo` 显式补齐（走本地缓存，几秒）——
**以后凡是给基础包列表新增依赖，都要同时加到这条补齐列表里**；或者干脆用全量构建验证一次。

临时救急（不重刷）：`ssh root@<ip> pacman -S --noconfirm --needed python-cairo`。

**构建教训（重要）**：删掉 overlay 里的文件**不会**从 `cache/rootfs-base-*.tar.zst` 里消失 ——
REUSE 构建是先解 base tar 再 `cp -a` overlay，后者只覆盖不删除，所以那个 KSplash 覆盖文件
在"仓库已删"之后仍被带进镜像，错误日志照旧。修法：`scripts/rootfs/build.sh` 在 `cp -a /overlay/.`
之后显式 `rm -f` 该文件（并清空空的 dbus-1 目录）。**以后凡是删除 overlay 文件，都要加同样的清理，
否则只有全量构建才会真的消失。**

剩余 warning（非 err，属上游/驱动诊断，不再处理）：`xdg-desktop-portal-kde` 的
`Namespace "org.gnome.desktop.interface" is not supported`（有人查 GNOME 命名空间）、
各 KDE 组件 `Failed to register with host portal … app ID`（门户注册竞态）、
PowerDevil `Charge thresholds are not supported`（本机充电器确实不支持阈值）、
`mt6797-wifi: RX data rejected`（驱动丢帧统计）。运行期偶见一条 NetworkManager
`audit: failed to open auditd socket`——系统没装 auditd，属运行期事件不是启动错误。

**端到端（A 机，同一套面板配置）**：`boot 15.07 → 11.48 s`、壁纸 `42.2 → 29.4 s`、
底栏 `50.9 → 41.6 s`。剩下的 5.8 s KWin 初始化 + 5.5 s plasmashell QML 初始化 +
7-12 s 面板构建都是串行 CPU/驱动时间，只有"去掉 systemtray（省 ~6 s）"这一个
大杠杆，属产品取舍（要丢托盘图标）。

### 17. ✅ 这些优化怎么保证"以后每次构建都带上"（2026-11-08 全量验证）

1. **机制**：所有改动都在 `rootfs/overlay-linux-gemini/` 或 `rootfs/desktop-configs/` 里，
   构建时 `cp -a /overlay/. "$ROOT/"` 整棵树拷进镜像，不需要任何脚本配合。
   早期那批 `gemini-config` / NM drop-in / udev-settle / boot-boost / KSplash 覆盖都在里面。
2. **核对**：`docs/BUILD-MANIFEST-CN.md` 第 8 节新增 `cfg` 类别（6 个关键 drop-in /
   D-Bus 服务覆盖），`tools/check-manifest.sh` 现在双向核对：仓库里必须有、
   已构建 rootfs 里必须有、overlay 里新出现的必须登记。`make manifest-check`（仓库侧）
   和 `make manifest-check-rootfs`（镜像侧）都必须过。
3. **实测**：2026-11-08 00:10 起跑完整 `make rootfs-kde`（29m51s，844 包，产物
   `out-gemini/gemini-rootfs-kde.img` 6 GiB），随后
   `make manifest-check-rootfs` = **一致 ✓**；用 `debugfs` 抽查镜像 inode：
   - `/home/gemini/.local/share/dbus-1/services/org.kde.KSplash.service` → 1001:1001 0644
   - `/etc/systemd/system/systemd-udev-settle.service.d/50-only-firstboot.conf` → 0:0
   - `/usr/bin/sudo` → 0:0 04755（setuid 没被打掉）
   镜像里的 `gemini-config` 是修好的版本（无 `systemctl list-unit-files`），
   `10-gemini-wifi.conf` 没有 `After=`，`gemini-gpu-freq.service` 是 `Type=exec`，
   `multi-user.target.wants/gemini-boot-boost.service` 链接在，`kwinrc` 的
   `InputMethod[$e]` 指向 fcitx5 的 `.desktop`，fcitx5 的 autostart 覆盖是 `Hidden=true`。

> 注：宿主上的 `out-gemini/rootfs` 树被构建收尾 `chown` 成宿主 uid（为了产物可删），
> 镜像里的属主是对的；`make rootfs-repack` 会经 `tools/fix-rootfs-ownership.sh`
> 按 passwd 把 `/home/<user>` 还原成 1001，所以重打也不会错。

### 18. ✅ 构建提速：增量构建 + 原生打包（30 min → 26 / 3.7 / 1.5 min，2026-11-08）

来由：一次全量 `make rootfs-kde` 30 分钟，而绝大多数改动只是 overlay / 单元 /
桌面配置 / 内核模块。原来每次都要"解包官方 tarball + pacman -Syu + 装 844 个包 +
编 TouchpadEmulator + 装 yay/npm + 在 qemu 里 mke2fs/tar"。改完是三档：

| 场景 | 命令 | 实测 |
| --- | --- | --- |
| 全量（系统包、桌面脚本、内核变化） | `make rootfs-kde` | **26 min**（原 30 min） |
| 增量（overlay / 单元 / 桌面配置 / 模块） | `make rootfs-kde REUSE=1` | **3 min 42 s** |
| 只重打包（树已经改好） | `make rootfs-repack` | **1 min 24 s**（原 ~6 min，且不再需要 sudo） |

#### 全量构建的时间去哪了（2026-11-08 00:10 那次 1791 s）

| 阶段 | 时间 | 处理 |
| --- | --- | --- |
| [2/11] pacman 装 844 个包（qemu） | 955 s | 增量构建整段跳过 |
| [8/11] yay-bin + npm 装 pi | 283 s | 增量构建跳过（已装就不重装） |
| [11/11] mke2fs + tar\|zstd | 371 s → **109 s** | **搬到原生 x86_64 容器** → ~85 s |
| [7/11] TouchpadEmulator 编译 | 38 s | 增量构建跳过 |
| 其余（解包/overlay/内核头/系统配置/桌面配置/清理） | ~140 s | 保留（本来就是"改的东西"） |

#### 1）增量构建 `REUSE=1`

* 全量构建成功后会顺手把成品树存档成 `out-gemini/cache/rootfs-base-<flavour>.tar.zst`
  （就是 `gemini-rootfs.tar.zst` 的副本，**tar 里带着正确的属主和 setuid 位**，所以解出来
  就能直接当起点，不需要再修属主）。
* `REUSE=1` 时 stage 1 改成解这份存档（≈40 s），stage 2 整段跳过，stage 7/8/9 在
  `/.gemini-reuse` 标记存在且目标已装好时直接跳过；overlay / 内核模块 / 内核头 /
  系统配置 / 桌面配置 / 清理 / 打包照常完整跑 —— 所以"改的东西"一定会体现在镜像里。
* **安全阀**：`rootfs-base-<flavour>.meta` 存着 `KVER + desktops/*.sh + build.sh + lib.sh`
  的 sha256。对不上就 die —— 改了包列表还复用会得到"少装了包"的镜像，那是最难查的一类错。
  只是注释/文档改动要复用就 `ROOTFS_REUSE_FORCE=1`。
* 语义：`REUSE=1` **不会** `pacman -Syu`，所以想要最新系统包要靠全量构建。

#### 2）打包搬出 qemu（`scripts/72-pack-rootfs.sh`）

打包（`mke2fs -d` 5 GB / 90 万文件 + `tar | zstd -6 -T0`）跟体系结构无关，纯粹是往
镜像文件里写 inode 和数据，但在 arm64 容器里每个文件都要过一遍 qemu-user 的 syscall
翻译：**371 s vs 宿主原生 70 s**。现在固定在一个一次性 x86_64 alpine 容器里做
（`gemini-packer:latest`，`alpine` + e2fsprogs/zstd/GNU tar/findutils，23 MB，只建一次）：

* 容器内以 root 跑 `tools/fix-rootfs-ownership.sh`，所以**不再需要宿主 sudo**；
* `mke2fs`/`e2fsck`/`tar|zstd` 与以前完全相同的参数，产物不变；
* 打完由宿主 `tools/check-image-ownership.sh` 复核属主/setuid；
* `make rootfs-repack`（`scripts/71`）现在就是 `exec scripts/72-pack-rootfs.sh`；
  `ROOTFS_PACK=container` 可回退到容器内打包。

⚠️ **坑**：`docker build/run` 必须显式 `--platform linux/amd64`。本机同时装着
`arm64v8/alpine`，而 `alpine:latest` 这个标签曾被 arm64 变体占住（binfmt 自检时会拉
arm64 变体），不指定平台就会悄悄用 arm64 镜像 → 打包又跑回 qemu，慢回 371 s。


### 19. ✅ 一档优化 + 长按电源键（2026-11-08 09:xx）

#### 19.1 键盘矩阵 20 ms 轮询 → 自适应（内核 `0049`）

| 项 | 改前 | 改后 |
| --- | --- | --- |
| IRQ 223（`1101c000.i2c` → AW9523 键盘扩展器） | **3058 次/秒** | **936 次/秒** |
| 空闲 kworker 合计（单核百分比，10 s 窗口） | ~9 % | ~4 % |
| 第一下按键的最坏延迟 | 20 ms | 100 ms（仅在停手 ≥0.5 s 之后） |
| 连续打字 | 20 ms | 20 ms（不受影响） |

实现：`drivers/input/keyboard/matrix_keypad.c` 记录"连续多少次扫描没有任何键按下/变化"，
超过 `MATRIX_IDLE_SCANS=25`（0.5 s）后把下次延迟拉到 `MATRIX_IDLE_POLL_MS=100`；一旦有键
被按住或状态变化立刻回到配置的 `poll-interval`（20 ms）。开机日志会打
`polling mode, interval 20 ms (adaptive: 100 ms after 25 idle scans)`，可据此确认内核版本。

为什么不是"直接改成 100 ms"或"改成中断唤醒"：直接改会牺牲打字手感（每次按键都可能多 80 ms），
走 AW9523 中断要确认 INT 引脚接到哪个 GPIO，风险大得多（见 `docs/TODO-CN.md` P0）。

为什么只能降到 ~940/s：一次扫描 = 7 列 × 8 行 = 63 次 i2c 读（AW9523 缓存已开），
100 ms 一輪 ≈ 630–950/s。要再降一个数量级得改成"整字节读行线"，属驱动层改造，未做。

**已验证**：2026-11-08 用户在真机上敲键盘确认打字正常（无丢键/连击）；驱动侧只改了调度间隔，
扫描/上报路径未动，矩阵按键本身无法软件模拟，所以这一项以人工复测为准。

#### 19.2 长按电源键"偶尔没反应"（真因 + 新菜单）

真因不是 keyd，也不是 PowerDevil 的 `PowerButtonAction`，而是 **`plasma-shutdown` 在
Plasma 6.8.2 里是个空壳**：

* `power = timeout(esc, 1000, power)`（2026-11-03 改回来的旧写法）在长按时只是发一个
  **按住状态**的 `KEY_POWER`；logind 只在**松手**时判长短按，PowerDevil 的
  `PowerButtonAction=16`（PromptLogoutDialog）在 Wayland 下没有任何窗口；
* 2026-11-03 试过的 `command(gemini-powermenu)`（直接拉 `/usr/bin/plasma-shutdown`）同样不画窗口：
  2026-11-08 实测一个 `plasma-shutdown` 进程**活了 6 小时、屏幕上什么都没有**，而且它占着
  `org.kde.Shutdown` 这个名字，之后每次激活都以 `already registered; quitting` 退出
  —— 换成 D-Bus 激活（`gdbus call … org.freedesktop.DBus.Introspectable.Introspect`）也验证过：
  环境变量（`WAYLAND_DISPLAY=wayland-1`、`DISPLAY=:0`）都对，仍然没有窗口。

所以当时菜单改成自己画（`usr/share/gemini/powermenu.qml` + `usr/local/bin/gemini-powermenu`）。
**但用户随后要求还原成原来的按键行为**，所以现在键位绑定仍是
`power = timeout(esc, 1000, power)`（轻按 <1 s = Esc，按住 ≥1 s = 松手时走 logind/PowerDevil，
即和以前一样），自绘菜单**保留在镜像里、不绑定任何键**，需要时手动跑
`gemini-powermenu`（或 `GEMINI_POWERMENU_DRYRUN=1` 只写日志）。菜单本身已验证可用：

* 曾经试过的绑定 `command(/usr/local/bin/gemini-powermenu)`（按住 ≥1 s 当场出菜单）
  实现和验证都通过，只是按用户要求撤掉了；
* 菜单是 `qml6` 起的全屏 Kirigami 弹窗：`关机 / 重启 / 注销 / 取消`，触屏可点，
  方向键移动、回车执行、Esc 取消；选择通过**退出码**（10/11/12/0）交回 shell 包装器执行；
* 包装器把以前所有会让它"静默失败"的地方都堵上了：
  只挑**真的在监听**的 wayland socket（会话重启后残留的 `wayland-N` 会让窗口永远出不来）、
  先清掉卡住的 `plasma-shutdown`、重复长按时替换旧菜单而不是叠两层、
  自己设 `PATH`（keyd 的 `command()` 环境很干净）、
  全过程写 `/var/log/gemini-powermenu.log`（>64 KB 自动清空）；
* 验证方法（无需碰硬件，任何时候都能复测）：`GEMINI_POWERMENU_DRYRUN=1 /usr/local/bin/gemini-powermenu`
  然后用 `tools/keymap-inject.py` 注入 `down down` + `enter`，日志出现
  `选择：注销`、菜单进程退出；注入 `esc` 则出现 `选择：取消`。干跑模式只写日志不真执行。

#### 19.3 其它一档项

| 项 | 结果 |
| --- | --- |
| ssh 会话 locale | 新增 `etc/ssh/sshd_config.d/20-gemini-locale.conf`（`SetEnv LANG=zh_CN.UTF-8`）。原来 ssh 进来是 `LANG=C`，Qt 程序报 "Detected locale C … switched to C.UTF-8"，中文也乱码。实测新会话 `LANG=zh_CN.UTF-8` |
| journald 上限 | 64M → **32M**（实测稳定占用 16 MB，够一两次启动） |
| `KWIN_DRM_DEVICES` | `card1:card0` → **`/dev/dri/card0`**（card0 = mediatek-drm 带面板，card1 = panfrost 只有渲染节点）。**开机时间没有可测到的变化**（KWin "choosing drm" → EDID 探测仍是 ~1.5 s），但不再让 KWin 把 GPU 卡当成显示卡探测；实测渲染器仍是 `Mali-T880 MC4 (Panfrost)`、DSI-1 2160×1080@57 Hz 正常 |
| `systemd-udev-trigger`（33 个分区） | **测了，决定不改**：`udevadm trigger + settle` 在空闲系统上 **1139 ms**，其中 blkid 扫全部分区只占 379 ms；而 `mmc0: new HS400 MMC card` 在内核里就是 4.9 s（eMMC 探测本身）。想省这 1.1 s 只剩 mask 掉 trigger——那会连带丢掉 MODALIAS 自动加载模块，风险远大于收益（无人值守时刷坏就得靠长按 11 s + 刷机救），因此记录在案、不动 |

#### 19.4 本轮改动怎么进镜像

* 内核补丁 `patches/kernel/0049-…` 由 `scripts/20-prepare-kernel-gemini.sh` 自动应用 → `make bootimg-gemini` / `make rootfs-*` 都带上；
* overlay 里的 `usr/local/bin/gemini-powermenu`、`usr/share/gemini/powermenu.qml`、
  `etc/ssh/sshd_config.d/20-gemini-locale.conf`、`etc/systemd/journald.conf.d/50-gemini.conf`
  由 `cp -a /overlay/. "$ROOT/"` 整树拷进镜像；后两者已在清单 `cfg` 类别里（`sshd_config.d`
  的核对是这一轮给 `tools/check-manifest.sh` 新加的，自测过：放一个假文件会报"未登记"）；
* `rootfs/desktop-configs/keyd/pmic.conf`（键位绑定）与 `rootfs/desktop-configs/kde/*`
  一样在桌面配置阶段拷贝；
* `scripts/rootfs/desktops/common.sh` 的 `KWIN_DRM_DEVICES` 在 KDE/XFCE/NextKDE 的
  `.zprofile` 生成段里，改一处即对三种桌面生效。

### 20. ✅ 会话启动段：别再让 default.target 等预热（2026-11-08 10:2x）

上一轮把 multi-user 压到 ~9.8 s 后，剩下的最大一块在**用户会话**里：`Started KDE Plasma Workspace`
之后还要 6.7 s 才 `Reached target KDE Plasma Workspace`。逐单元打点后真因很直白：

| 时刻（系统单调） | 事件 |
| --- | --- |
| 24.03 | `Started KDE Plasma Workspace`（plasmashell 拿到 D-Bus 名） |
| **28.03** | `Finished Warm the page cache with the Qt/KDE libraries` |
| **28.03** | `Reached target Main User Target`（default.target） |
| 28.03 | `Reached target KDE Plasma Workspace Core` |
| 28.06-28.4 | 才开始启动 polkit / powerdevil / xembedsniproxy … |
| 30.82 | `Reached target KDE Plasma Workspace` → XDG autostart、portal、托盘才起来 |

`gemini-libs-preload.service` 是 **Type=oneshot + WantedBy=default.target**，于是
default.target（= Main User Target）**等它把 14 s 的预热跑完**。预热本身是后台行为
（Nice=19 / idle I/O），根本不需要挡住启动事务。

**改法**：`Type=exec`、去掉 `RemainAfterExit=`。job 在 execve 那一刻就结束，预热照旧在后台跑。
顺带把 `gemini-wifi.service`（固件灌完 + 等 wlan0，1.6 s）也改成 `Type=exec`：NM 靠热插拔
接管，没必要让 multi-user 等它。

实测（同一台 A 机，前后两次开机）：

| 指标 | 改前 | 改后 |
| --- | --- | --- |
| `Reached target Main User Target` | 28.03 s | **14.19 s** |
| `Reached target KDE Plasma Workspace Core` | 28.03 s | **24.37 s** |
| `Reached target KDE Plasma Workspace` | 30.82 s | **29.87 s** |
| blame 里的 gemini-wifi | 1.672 s | **0.091 s** |
| 开机总时间（systemd-analyze） | 11.57 s | 11.49-11.68 s（噪声内） |

也就是说：`default.target` 提前 13.8 s 完成、plasmashell 之后的那串会话单元提前 ~3.7 s，
但 wall clock 上的"底栏出现"没有明显变化（见下）。

**顺手做的小事**：`gemini-config` 的 `do_touchpad` 以前每次 apply 都无条件
`systemctl restart gemini-touchpad`（310 ms，压在 multi-user 关键路径上，因为
`gemini-config-apply` 是 multi-user 的前置 oneshot）。现在模式没变且单元不是 failed 就直接跳过；
实测 `gemini-config apply` 从 1443 ms → 1152 ms（开机时 apply 仍显示 1.44 s，说明这笔开销
在开机时本来就被 parallel 掉了，收益主要在手动调用和 `gemini-config-apply` 的其它路径）。

**仍未解决的**：`plasma-powerdevil.service` 从启动到拿到 D-Bus 名要 ~4 s
（`plasma-workspace.target` 里 `Wants=` 它，所以 target 等它），其中 ~0.9 s 是插件加载、
~0.5 s 是 **libddcutil 初始化**（本机没有 DDC 显示器，纯浪费）、~0.8 s 是 charge-threshold
D-Bus 往返。Plasma 6.8 已经没有 `POWERDEVIL_NO_DDCUTIL` 之类的开关（`strings` 里搜不到），
要省只能打 KDE 补丁。

**测量注意**：这一轮的底栏时间是用 `/usr/local/bin/panelstrip.py`（KWin ScreenShot2
`CaptureArea` 抓底部 6% 横条，~40 ms/次）量的。不要用 `CaptureWorkspace`——5.5 MB 的整屏
回读会明显抢合成器的时间，把"底栏出现"推到 47 s 的假象。另外这台机器现在是 **1.3 倍缩放**
（逻辑 1662×831），抓图坐标要按实际输出尺寸算，写死 2160×1080 会抓到全黑。

### 21. ✅ 去掉每次会话启动的 9 个无效 framebuffer（内核 `0050`）

每次开机会话，KWin 都打 9 条 `Failed to create framebuffer: 无效的参数`（冷启动时集中在
23.6–24.2 s）。打开 DRM 调试（`echo 6 > /sys/module/drm/parameters/debug`）后真因一目了然：

```
mediatek-drm mediatek-drm.1.auto: [drm:drm_internal_framebuffer_create]
    bad framebuffer width 41, should be >= 64 && <= 4096
```

`mtk_drm_kms_init()` 把 `mode_config.min_width/min_height` 硬编码成 **64**，只有 SoC 数据里给了
值才覆盖；mt6797 那份数据没给，于是任何小于 64×64 的 framebuffer 都被 `drm_mode_addfb2()` 拒绝。
而 KWin 给**硬件光标**建的正是 41×41 的 fb（光标主题 24 px × 本机 1.3 倍缩放），于是三次重试、
三次报错，然后放弃。

修法（`patches/kernel/0050`）：给 `mt6797_mmsys_driver_data` 加 `.min_width = 1, .min_height = 1`
（同一张表里 mt8183/8186 等本来就写 1 或 2；mt6797 的 OVL 接受任意平面尺寸）。

实测（刷 p22 后 3 次开机）：

| 指标 | 改前 | 改后 |
| --- | --- | --- |
| `bad framebuffer width` 内核日志 | 每次会话 9–12 条 | **0** |
| `Failed to create framebuffer` | 每次会话 9 条 | **0** |
| 开机时间 | 11.49–11.68 s | 11.39–11.48 s（噪声内，略微更稳） |

也就是说这条**不是**省时间的优化（那 9 次尝试本身只花几十毫秒，1.5 s 的空档是别的工作占的），
收益是日志干净 + 少一堆无用 ioctl。顺带说明：光标平面依旧没被 KWin 用起来
（`/sys/kernel/debug/dri/mediatek-drm.1.auto/state` 里最后一个 plane 的 `fb=0`），
指针仍是合成进画面的，只是不再报错了。

### 22. ✅ 升级会覆盖的包内补丁：pacman 钩子自动重打（2026-11-08）

镜像里绝大多数改动都是**新增文件**（`/usr/local/bin/gemini-*`、`/etc/systemd/system/*.service`、
`/etc/gemini/*`…），`pacman -Qo` 查不到拥有者，升级不会碰；`/etc` 里改了包自带文件的
（`pacman.conf` 的 NoExtract、`makepkg.conf` 的 MAKEFLAGS）是 pacman 的 **Backup File**，
升级只写 `.pacnew`、保留本地版。真正会被覆盖的只有这三处**包内文件**：

| 文件 | 属于 | 丢了会怎样 |
| --- | --- | --- |
| `usr/share/X11/xkb/symbols/us` | `xkeyboard-config` | `BKSL/AB08/AB09/LSGT` 四键回默认 → `\` `\|` `<` `>`（Fn+5/6）位置全跑偏 |
| `usr/share/xdg-desktop-portal/kde-portals.conf` | `plasma-workspace` | `Secret=kwallet` 又生效，ksecretd（~70 MB）被拉起 |
| `usr/share/xdg-desktop-portal/portals/kwallet.portal` | `kwallet` | 后端照样被拉起、`status=255` 退出（只注释上一行不够） |

**做法**（都在仓库里，不是手工）：

两个踩过的坑（都写在脚本注释里）：

- **`/usr/share/X11/xkb` 是指向 `/usr/share/xkeyboard-config-2` 的绝对符号链接**。带
  `--root` 时直接拼 `$P/usr/share/X11/xkb/symbols/us`，从宿主/容器里访问会把绝对目标解析到
  **外面**（读到的是宿主自己那份、或者在容器里根本不存在），于是补丁被静默跳过。
  脚本现在把这条链接按 `$P` 逐层重拼，并且 `--root` 下找不到文件时直接报 ✗ 而不是"跳过"。
  这个 bug 是被新加的 `make manifest-check-rootfs` 探针当场抓住的（镜像里 xkb 四键不合规）。
- **`<LSGT>` 必须补进 `basic` 段**：stock 的 `us(basic)` 里没有这一行，而 Gemini 的 Fn+5/6
  发的是 `KEY_102ND`，所以要在 basic 段里显式给出 `< >`。判定"要不要补"必须只看 **basic 段内**
  有没有 `<LSGT>`（整个文件里其它段共有 12 处），否则会把"文件里别处有"误判成"已经有了"，
  结果 basic 段永远缺这一行。现在 awk 分两遍：第一遍扫 basic 段，第二遍只改 basic 段。

- `rootfs/overlay-linux-gemini/usr/local/bin/gemini-image-patches` —— 唯一实现：
  默认打补丁，`--check` 只体检（不合规退出 1），`--quiet` 少说话，`--root DIR` 给构建容器用。
  三处补丁全部**幂等**（xkb 那段用"先扫 LSGT 是否存在，再替换首次出现"的两遍 awk，
  所以打过再打输出完全不变）。
- `rootfs/overlay-linux-gemini/usr/share/libalpm/hooks/90-gemini-image-patches.hook` ——
  pacman `PostTransaction` 钩子，`Target = xkeyboard-config / plasma-workspace / kwallet`，
  升级/重装完自动跑 `gemini-image-patches --quiet`。
- `scripts/rootfs/build.sh` 阶段 5 改为调用这个脚本（`--root "$ROOT"`），
  `desktops/kde.sh` 里原来那两段 sed/mv 删掉 —— **镜像里打的那一次和设备升级后重打的
  那一次是同一份逻辑**，不会各写一套慢慢跑偏。
- `tools/check-manifest.sh`：新增 `cfg` 反查 `usr/share/libalpm/hooks/*.hook`
  （漏登记就会被报"未登记的 overlay 配置"），并且 `--rootfs` 模式会跑
  `gemini-image-patches --check --root <rootfs>`，所以 `make manifest-check-rootfs`
  现在能直接证明"这个镜像里的包内补丁在位"。

**实测（A 机，2026-11-08 11:16）**：

- `pacman -S --noconfirm xkeyboard-config`（重装，会把 `symbols/us` 还原）
  → `pacman.log` 出现 `[ALPM] running '90-gemini-image-patches.hook'...`，
  终端同时打出 `(2/2) Gemini: 重打升级会覆盖的包内补丁` + `已重打 xkb symbols/us 的四个键`，
  四个键立刻回到 Gemini 键位；
- `pacman -S --noconfirm kwallet` → 钩子把重新装回来的 `kwallet.portal` 又改名成 `.disabled`；
- `plasma-workspace` 体积大没真重装，用 `cp kde-portals.conf.dist kde-portals.conf`
  模拟"升级把文件盖回去"：`--check` 报 `✗ ... Secret=kwallet`、`rc=1`，
  跑一次脚本后恢复、`rc=0`；
- 幂等性：连续跑两遍，`symbols/us` 输出逐字节相同（早期版本会重复插入 `<LSGT>` 行，
  已修）。

**以后新增"改包内文件"的调整，必须同时做三件事**：① 往 `gemini-image-patches` 里加一对
`patch_*`/`check_*`；② 把受影响的包名加到那个 `.hook` 的 `Target` 列表；③ 在
`docs/BUILD-MANIFEST-CN.md` 里登记（`cfg` 那行 + 人读表）。只做第 ① 步的话，下次
`pacman -Syu` 就悄悄丢掉了。

## 22. ⛔ 键盘行中断（EINT10）：中断链已修通，但中断模式有幽灵键缺陷；键盘固定走轮询（2026-11-09 更新）

参考实现是 `ixoo/gemini-pda-mainline` 的 `experiments/2026-10-31-keyboard-eint10`（他们的
mainline 树上 19 次开机可用）。

### 22a. 原来"按键毫无反应"的真因：设备树把 **GPIO 号**当成了 **EINT 号**

| 项 | 内容 |
| --- | --- |
| 错误写法 | aw9523 节点 `interrupts = <87 IRQ_TYPE_LEVEL_LOW>` |
| 正确写法 | `interrupts = <10 IRQ_TYPE_LEVEL_LOW>`（MT6797 的 pio 中断描述符吃的是 EINT 通道号；GPIO87 在 `keyboard_soc_pins` 里复用成 `FUNC_EINT10`） |
| 症状 | 写成 87 时 mt-eint 去监听另一个引脚，`/proc/interrupts` 里能看到 `mt-eint … Level 87` 冻在那儿，按键永不产生中断 → 驱动一次扫描都不做，键盘等于没插 |
| 修好后 | `mt-eint 10 Level 6-005b` 正常注册；按键 → AW9523 INT → EINT10 → mt-eint → `pinctrl-aw9523` 嵌套分发 → 8 条行 IRQ（243–250）全部触发；**空闲 6 秒 0 次中断**（不是"省电成功"，是真的没键） |

同一个坑在同文件 FUSB301A 组的注释里也记着："GPIO64 is EINT3 on mainline MT6797, not EINT64"。

### 22b. 中断模式能跑，但有"幽灵键"——根因在 `pinctrl-aw9523` 的 i2c 访存

现象：按键时除真实键外多报一个**同一列、行号 = 列号**的键（按 `8`(r6c0) 多出 `1`(r0c0)，
按 `2`(r0c1) 多出 `w`(r1c1)，按 `,` 多出 `1`……）。15/78 次按键出现，轮询模式 0/16。

铁证（内核探针，比对时用 `mkp scan init=… new=[8 列字节]`，同时打印 aw9523 的 SET/DIROUT/DIRIN/GET）：
驱动驱动列 0 之后，**第一次**读行寄存器返回 `0x7e`，之后 7 次同一寄存器都是 `0xbf`；
而 `0x7e` 恰好等于当时输出寄存器 0x03 的内容（列 0 驱动 → OUT=0x7e）。

根因：`pinctrl-aw9523` 的 regmap 配了 `.disable_locking = true`（不做任何串行化），而
- **irq 线程**读 `IN_STATE`、`sync_unlock` 里的 `regcache_sync` —— **不拿** `awi->i2c_lock`；
- **matrix_keypad 的扫描** —— **拿** `awi->i2c_lock`。

两边并发时，`regmap_read` 的"写寄存器地址 + 读数据"两条 message 之间被插队，芯片内部地址指针
被对方改掉，读回来的就是另一个寄存器。轮询模式没有 irq 线程抢总线，所以干净。

### 22c. 三种修法都试过，当前都不可用（别再重复走）

| 修法 | 结果 |
| --- | --- |
| `disable_locking = false`，让 regmap 自己加锁 | ❌ `irq_mask/unmask` 在**原子上下文**里跑，regmap 的互斥锁在那里睡不了 → 立刻 `BUG: scheduling while atomic: irq/25-6-005b` |
| 手工在 irq 线程 + `regcache_sync` 外面加 `awi->i2c_lock` | ❌ **整机卡死**：扫描与 irq 线程互等，i2c 控制器被拖死，用户态完全饿死（ping 通、22/2222 端口 accept 但无任何数据），只有断电恢复 |
| 全部读改成 `i2c_smbus_read_byte_data()`（两条 message 在同一个 adapter 锁里，天然原子） | 🚧 思路正确，但本文件里 regmap 缓存/pinconf 路径也要一起改（`regmap_test_bits` 等），改动面大、未完成验证 |

真正值得做的下一版：把"写地址+读数据"做成 adapter 级原子事务（SMBus 模拟路径或自定义
regmap `read` 回调里直接 `i2c_transfer` 两段合并），并保证**不在原子上下文里睡**。

### 22d. 现状与判据
- **键盘固定走轮询**：DT 里 `poll-interval = <20>`（自适应：连续 25 次无键降到 100 ms），每次
  开机/重绑都是 `polling mode, interval 20 ms (adaptive: 100 ms after 25 idle scans)`；
- aw9523 的中断域在 DT 里**保留**（只为将来实验/复现），`poll_override = -1` + unbind/bind 即可
  在中断模式与轮询之间来回切换（一次开机内可反复，不用重启）；
- 保留补丁：0051 `matrix_keypad.poll_override`（0=听设备树、<0=强制行中断、>0=强制毫秒数）、
  0054 aw9523 `IRQ_TYPE_NONE`（无害）。

⚠️ **教训（测量方法）**
1. 空闲时"行中断 0 / i2c 0"**既可能是省电成功，也可能是扫描彻底停掉**——唯一有效判据是
   **按一个键 → 行中断 +1、i2c 有一轮扫描、keyd/evdev 出现事件**，必须真人按键。
2. `evtest` 在本机 stdin 给 `/dev/null` 时会打印完能力列表就退出，抓不到事件；用
   `tools/kb-evdev-dump.py`（直接读 24 字节 `input_event`）或 `keyd monitor`。
3. 分层定位先用 `tools/aw9523-i2c-probe.py`（绕过驱动直读 i2c-6@0x5b）：芯片层干净 → 问题在驱动。
   注意 i2cget/set 要用 `-f`（驱动占用时 `Device or resource busy` 反而证明驱动已绑定）。
4. 给 aw9523 加锁这类改动**可能把整机带死**，测试前先准备好"看门狗自动刷回安全版内核"的脚本
   （见 `tools/`+`scripts/81-spft-flash.sh -p boot --reboot <WiFi IP>`），并且先在**空闲**状态下
   观察 20 秒确认不卡，再让人按键。


参考实现是 `ixoo/gemini-pda-mainline` 的 `experiments/2026-10-31-keyboard-eint10`（他们的
mainline 树上 19 次开机可用）。我们照抄设备树改动后**键盘完全失灵**，因此回退。

| 项 | 内容 |
| --- | --- |
| 试过的改法 | aw9523 节点加 `interrupt-parent = <&pio>; interrupts = <87 IRQ_TYPE_LEVEL_LOW>; interrupt-controller; #interrupt-cells = <2>;`，`keyboard-matrix` 删掉 `poll-interval` |
| 驱动表现 | 正常进入 `matrix-keypad keyboard-matrix: row interrupt mode`，8 条行中断 232–239 注册成功 |
| **实测结果** | 按键时**行中断恒 0**、键盘 i2c(IRQ 223) 计数冻结、mt-eint 合计冻结、keyd 收不到任何事件 → 驱动一次扫描都没做，键盘等于没插 |
| 现状态 | 设备树恢复 `poll-interval = <20>`（+ 自适应 100 ms），aw9523 中断域用 `#if 0` 注释并写明原因；已刷 boot 验证（`polling mode, interval 20 ms (adaptive: 100 ms after 25 idle scans)`，i2c 计数持续增长，keyd active） |
| 未定位 | 中断链哪一段断的：AW9523 INT 输出是否真被使能（vendor 派生的 `pinctrl-aw9523` + i2c6@0x5b 的 INT 配置）、GPIO87/EINT10 的 level 锁存、还是 mt-eint 那侧没开 |
| 保留的内核补丁 | 0051 `matrix_keypad.poll_override`（0=听设备树、<0=强制行中断、>0=强制轮询毫秒数）——正是它把键盘救了回来，也是以后再试的中断/轮询切换开关；0054 aw9523 `IRQ_TYPE_NONE`（无害） |

⚠️ **教训（测量方法）**：我最初把"空闲时行中断 0 / i2c 0"当成"省电成功"，但**扫描彻底停掉
时这两个数同样是 0**。判定键盘工作与否的唯一有效判据是 **按一个键 → 行中断跳 1 次 + i2c
有一轮扫描 + keyd 出现事件**。凡是"输入设备"类改动，必须有人真的按键（含 Fn 和同行双键）
才算验证。

**保留的收益**：真正落地的是补丁 0051 之前的"自适应轮询"（20 ms 活动 / 100 ms 空闲，
连续 25 次无键才降速），它已经把空闲 i2c 从 ~3000/s 降到 ~936/s、kworker 从 ~9% 降到 ~4%，
不影响打字手感。

## 23. ✅ microSD UHS：从"⛔ 不可用"到"SDR104 稳定 37–41 MB/s"（2026-11-08 起，2026-11-10 结案）

> **最新结论（2026-11-10 晚，本节下面的⛔结论已作废）**：pad 字段（补丁 0053）+ 1.8 V pad 数值
> + `sd-uhs-*` 全套 + **运行时档位开关**（第 31 节）之后，SDR104 在两张卡上都稳定：
> 设备 A 的 SDU1 卡 4×256 MiB（不同偏移、共 1 GiB）压测 **37 MB/s、0 条 `msdc_track_cmd_data` 告警**，
> 设备 B 的 EC1S5 卡 **42 MB/s、0 告警**（HS50 分别是 20 和 21 MB/s）。
> 早期"长读出错/卡死"的真正原因是没有 1.8 V 档位开关时的反复重扫 + 192 MHz 超频尝试：
> 现在 `sdr104` 档把 f_max 钉在 150 MHz（实际 96 MHz），并在改档时先卸载文件系统再重扫。
> 下面的 ⛔ 记录保留作历史，实现细节与实测表见 **第 31 节**。

### 23a. 历史（2026-11-08 的结论，已被推翻）

**ixoo（gemini-pda-mainline）并没有在真机上驱动成功 UHS**（2026-11-08 复核其 HEAD 仓库）：
他们的 MSDC 工作全是**离线证据**，README 原文 "It is offline evidence, not a mainline microSD
test."，且 live 采集里 `microsd_present=0`、`microsd_clock_hz=0`、`microsd_timing=legacy`
（当时插槽里没卡），结论写着 "MSDC1 UHS voltage switching remain opt-in later milestones
after runtime validation … no mainline image has yet been booted on the Gemini"。
他们可供借鉴的只有三样：vendor DTS 合同（`&mmc1` 200 MHz、`sd-uhs-sdr12/25/50/104`、
DDR50 关掉）、`pinctrl-mt6797.c` 里 129–134 的 `tdsel`/`rdsel` 字段映射（我们缺，见补丁 0053）、
3.3 V（14 mA/TDSEL 0xc/RDSEL 0xc）与 1.8 V（8 mA，CLK 10 mA/RDSEL 0）两套 pad 数值。

⚠️ 更正：本项早期写的"ixoo 补丁 0606/0609/0612–0614"和"SDR50 43 MiB/s / SDR104 86 MiB/s"
在他们的仓库里**都不存在**（proposals 最大 0578、v7.1.3 最大 0546），43/86 是按总线算的理论值
（96 MHz×4/8 = 48、192 MHz×4/8 = 96，扣协议开销约 43/86），不是任何一方的实测。
所以"主线能不能跑 UHS"目前只有我们这台机器试过：SDR50/SDR104 都能协商成功，但长读出错 ——
属 1.8 V pad 与 tuning 问题，不是卡慢、也不是 IP 不支持。

我们照抄了（内核 0053 + 设备树 pad 数值 + `disable-wp` + `vmc` 允许 1.8 V），结果：

| 配置 | 协商结果 | 实测 |
| --- | --- | --- |
| 只开 SD 高速 50 MHz（当前） | `new high speed SDXC` | **21.5–21.9 MB/s**（91% 上限，2026-11-08 晚实测）；早期未上 pad 值时只有 6.2–6.5 MB/s |
| SDR50（96 MHz/1.8 V） | `new UHS-I speed SDR50` | 首个 512 MiB 11.4 MB/s，随后整块读**卡死**（dd 超时） |
| SDR104（192 MHz/1.8 V） | `new UHS-I speed SDR104` | 首个 512 MiB 11.4 MB/s，随后 `I/O error, dev mmcblk1 … READ` 连续重试掉到 1.4–2.5 MB/s |

结论：pad 设置不是全部原因，**这张卡在 UHS 下长读会出错/卡死**；早期"卡本身很慢"
（6.2–6.5 MB/s）的判断后来被推翻——pad 值的 3.3 V 组（14 mA / TDSEL 0xc / RDSEL 0xc）
生效后高速档稳定跑到 21.5–21.9 MB/s，已经是 4-bit @48 MHz 的 91%，即**当前模式下已满速**，
没有信号完整性问题。所以 UHS 失败不能用"卡慢"来解释，只能是 1.8 V / 96–192 MHz 下的时序问题。
UHS 因此保持关闭，但 **pad 字段（0053）和 vendor pad 数值保留**——它们是高速模式时序质量的
前提。

### 23b. ✅ 后续实现计划：四条全部落地

1. **量化**：改成只读 128 MiB、看 `msdc_track_cmd_data` 增量，稳定判据是"0 条告警 + 速率达标"。
2. **扫 1.8 V pad**：结论是 vendor 初值（tdsel 12 / rdsel 0、CMD/DAT 8 mA、CLK 10 mA）够用，
   把 rdsel 抬到 12 **没有**帮助（192 MHz 仍然塌到 22 MB/s）。
3. **tuning / 频率**：真正的关键不是 tuning，而是**别上 192 MHz**——f_max 150 MHz 实际 96 MHz 就稳。
4. **判据**：现在是 `auto` 档自动实测判定（≥30 MB/s 且 0 告警 → 采用 SDR104，否则退 HS50）。

## 24. ✅ CONFIG_PERF_EVENTS 的坑（2026-11-08 踩过，2026-11-10 正式启用）

> **现状**：`CONFIG_PERF_EVENTS=y` + `CONFIG_HW_PERF_EVENTS=y` 已开，并与 rootfs 同一次构建、
> **boot 和 linux 两个分区一起刷**，开机正常、`armv8_pmuv3` 计数器可用（详见第 33 节）。
> 下面这段留作"为什么必须同一次构建"的证据。

想给 `perf` 加硬件计数器时，除了在 `mt6797.dtsi` 里补 PMU 节点（补丁 0052），还必须打开
`CONFIG_PERF_EVENTS`。**只改内核、不重编 rootfs 里的模块 = 开机循环**：

- `CONFIG_PERF_EVENTS` 是 `struct trace_event_class` / `struct trace_event_call` 里的 `#ifdef`，
  打开它**改变所有模块内嵌的 tracepoint 结构布局**；rootfs 里旧模块按旧布局注册，
  新内核读到的"函数指针"其实是模块里的字符串。
- 现场：`udev` 加载 `gpu_sched.ko` 时
  `Unable to handle kernel execute from non-executable memory at ffff80007980c990`，
  `pc : str__gpu_scheduler__trace_system_name`，Code 段是 ASCII `(null` —— 跳进了字符串；
  随后 `Kernel panic - not syncing: Oops: Fatal exception`，`panic=5` 于是在**每 ~75 s 重启一次**。
- 证据来源：`/sys/fs/pstore/console-ramoops-0`（重启后仍在），所以"为什么反复重启"不用猜，
  直接读 pstore。
- 处理：`patches/config/gemini-arch-linux-gemini.fragment` 里把这两项**注释掉并写明原因**；
  真要开 perf 就同时重建 rootfs（模块随之重编）或把新模块树整份推到设备再 `depmod`。
- PMU 节点（0052）留着无害：`PERF_EVENTS` 关闭时 `ARM_PMUV3` 不编译，节点不被使用。

### 5b. 充电输入限流默认 2 A（2026-11-08）

充电器被 BC1.2 判成 **SDP**（D+/D- 开路就是 SDP，和线是不是充电专用线无关），
原来的 SDP 夹子默认 1.5 A。实测这台充电器能给更多：电池电流 **1.5 A 限流→858 mA、
2 A→1323 mA、3.25 A→1872 mA**。4000 mAh 电芯 2 A 就是 0.5 C，安全，所以
`bq25890_charger` 的 `iinlim_sdp_ua` 默认改为 **2000000**（补丁 0061），
CDP/DCP 不变；真接到 PC 的 500 mA 口时端口会自己塌进 VINDPM，充电自然变慢，不会烧。

运行时也可以改（掉电失效）：`echo 2000000 > /sys/module/bq25890_charger/parameters/iinlim_sdp_ua`，
下次插充电器时按新值夹。

### 10b. 已知限制：全速（12 Mbps）设备经 hub 认不到（2026-11-08 实测）

拓展坞（214b:7250，"USB2.0 HUB"，总线供电 100 mA，单 TT）插在右侧 Type-C 口时：

| 设备 | 速度 | 结果 |
| --- | --- | --- |
| TF 读卡器 14cd:1212 | 高速 480 Mbps | ✅ 正常枚举，`/dev/sda` |
| 2.4G 鼠标接收器 1ea7:0064 | **全速 12 Mbps** | ❌ `device descriptor read/64, error -71`，重试后 `unable to enumerate` |
| 同一接收器直插右侧口（A→C 转接） | 全速 | ✅ 正常，`hid-generic` → `/dev/input/event10` |

排除项：hub 上只剩接收器时仍失败（不是供电）；换到 hub 另一个口仍失败（不是单口）；
`musb_host.c` 里 `musb->hcd->has_tt = 1` 已声明支持 TT。

所以问题定位在"**MUSB 主控 + 高速 hub 的 split 传输（TT）**"这条路径，典型表现就是
首条 `GET_DESCRIPTOR` 返回 EPROTO。可行的绕过办法：全速设备直插（A→C 转接）、
换一个 TT 实现更规范的 hub、或用带独立供电的 hub。驱动层修复需要抓 usbmon 看 split
令牌再对照 `musb_host.c` 的 TT 处理，属独立课题。

**usbmon 抓包结论（决定性，2026-11-08）**：接收器插在拓展坞上重插时抓
`/sys/kernel/debug/usb/usbmon/1u`，所有失败都是地址 0（尚未分配地址）上的控制传输：

```
S Ci:1:000:0 s 80 06 0100 0000 0040 64   ← GET_DESCRIPTOR(device, 64B)
C Ci:1:000:0 -71 0                       ← EPROTO，0 字节，仅 98 µs
S Co:1:000:0 s 00 05 0011 0000 0000 0    ← 随后 SET_ADDRESS 17
E Co:1:000:0 -19 0                       ← -ENODEV
```

提交到完成只隔 50–100 µs：真在 12 Mbps 上跑一次 split SETUP（TT 翻译 + 设备应答）至少要
几百 µs 到毫秒，所以是**控制器自己没能把 split 发出去**，不是设备回错 —— 也再次说明
拓展坞的 TT 没问题（Windows 同一条链路可用）。对应代码：`musb_host.c:2706` 无条件
`hcd->has_tt = 1`；`2254-2264` 计算 `h_addr_reg`（= hub devnum，multi-TT 时置 bit7）与
`h_port_reg`（= ttport）；`774-775` / `555-556` 写 `TXHUBADDR/TXHUBPORT`、
`RXHUBADDR/RXHUBPORT`；而控制传输走 PIO（`uses_pio_for_control = 1`）。
即：要么这颗 MUSB 核心版本的 split 硬件没实现（寄存器写入无效），要么 musb 的
PIO + split 路径有 bug —— 两者都在主机侧，**换 hub 不会好转**。


---

## 25. ⛔ 全速（12 Mbps）设备经 hub 认不到：MUSB 的 split 传输不通（2026-11-08 记录）

**状态**：⛔ 主机侧限制，已定性、未修；绕过方案可用（直插 / USB 1.1 hub）。
详见第 10 项末尾的「10b」小节（含 usbmon 抓包原始记录）。

**现象**：拓展坞（214b:7250，HS hub）下游的全速设备一律枚举失败：

```
usb 1-1.4: new full-speed USB device number 4 using musb-hdrc
usb 1-1.4: device descriptor read/64, error -71
usb 1-1.4: device not accepting address 6, error -71
usb 1-1.4: unable to enumerate USB device
```

**已排除**：hub 供电（只剩该设备仍失败）、单个下游口（换口一样）、
接收器本身与拓展坞（**Windows 同一条链可用**，用户实测对比）。

**定性**：usbmon 抓到失败的是地址 0 上的 `GET_DESCRIPTOR(device,64B)`，
`-71 EPROTO / 0 字节 / 仅 98 µs`，随后 `SET_ADDRESS` 也 `-19 ENODEV`。
98 µs 说明控制器没把 split 事务真正发上总线（真发一次 split SETUP 要几百 µs～ms）。
代码侧 `musb` 无条件 `hcd->has_tt = 1`（`musb_host.c:2706`），
hub 地址/端口寄存器也确实写了（`2254-2264` / `774-775` / `555-556`），
但控制传输走 PIO（`uses_pio_for_control = 1`）。所以是**硬件没实现 split**或
**musb 的 PIO+split 路径有 bug**，换 hub 无解。

**绕过**：全速设备直插右侧 Type-C（A→C 转接，已实测 1ea7:0064 鼠标正常出 `/dev/input/event10`）；
或用一个只跑全速的 USB 1.1 hub。高速设备（U 盘、读卡器、HS hub）经拓展坞完全正常。

**2026-11-19 02:0x 结案（ftrace 实证，补丁 0033/0034）**：`echo 1 > /sys/kernel/debug/tracing/events/musb/enable`
后用 `USBDEVFS_RESET` 复位 hub 抓到的序列是：

```
--> hw0 urb ... spd2 dev0 ep0out h_addr02 h_port04 bytes 8   split 信息写对了(hub=dev2 端口4)
Start TX0 pio                                                 SETUP 已发出
<== csr0 0010 = MUSB_CSR0_H_ERROR                            约 40 µs 后硬件报错
no response, csr0 0010 -> -EPROTO(-71)
```

同 hub 的高速读卡器（spd3/h_port00）全程正常，hub 在 Windows 上也带得动全速设备
⇒ **这颗 MUSB 核心的 split 状态机做不了**，`has_tt=1` 只是声称。
（注意 `musb_dbg()` 只发 tracepoint 不打印，开 `dynamic_debug` 是看不到这行的。）

处置：`musb_hdrc.split_supported=0`（默认）时 `urb_enqueue` 直接回 `-ENOTSUPP`，
usbcore 立即停止重试 → **不再 attempt power cycle**（那个 hub 共享取电，以前每次插
全速设备都把同 hub 的读卡器断电重枚举）。`musb_hdrc.force_fs` 是留给"想整条总线跑
全速"的实验开关，实测清 HSENAB/HSMODE 不生效（hub 仍 480M），默认关。
**结论：全速设备直插右口，或换 USB 1.1 hub；这个口 + 高速 hub 带不了全速设备。**

**2026-11-19 补测（hub + TF 读卡器）**：右侧口接 4 口 hub（`214b:7250`，**Single TT**，
`wHubCharacteristic=0xe0`）+ 读卡器（`14cd:1212`，**高速**）+ 7.8 GB exFAT 卡：
枚举、写 256 MB + md5 校验、冷缓存读 **7.0 MB/s**、**挂载着卡进 s2idle 20 s 再醒**
（文件完好、拓扑 Dev 号不变）全部通过、0 个 SCSI 错 ⇒ "经 hub"本身没问题。
读卡器是高速设备，**不能**复现全速路径；复现必须用真·全速设备（`1ea7:0064` 接收器 /
USB 键盘 / 老鼠标）插在 hub 上，然后跑 `tools/device/usb-hub-diag.sh fs 120`
（新增 fs 模式：开 `musb_host.c`/`musb_core.c` 动态调试，能直接读到
`--> hw0 urb … spd1 dev0 ep0out h_addr01 h_port04` 这种写进 TXHUBADDR/TXHUBPORT 的值，
+ usbmon + 轮询 `speed=1.5` 的新设备，结束自动关动态调试并打印判据）。
硬件侧已核实：`is_multipoint=1`（regdump 头 `MUSB (M)HDRC`）、`has_tt=1` 无条件设、
`uses_pio_for_control=1`、`HWVers a503`、`ConfigData 00`（厂商核未实现）。

**要修的话**（未做）：给 musb 加寄存器回读确认 `TXHUBADDR` 是否真生效，抓
`musb_h_tx_start` 的 CSR 配置，对照 MUSB 手册补 split；成本是反复刷 p22，收益仅"全速设备可挂 hub"。

## 26. ✅ 内存整理：把"已用"从 56% 压到 30%（2026-11-09）

用户在 FM 那轮结束时提的要求：「分析下设备上的运行内存，看下内存还有哪些可以优化节省的了，
当前占用很高了，期望占用在30%左右」。

### 实测基线（设备 A，3.6 GB，开机 11.5 小时后）

`free -m`：总计 3688，**已用 2056**，可用 1631，AnonPages 1596 MB，Slab 141 MB，Shmem 112 MB。

按 PSS 排（不是 RSS，RSS 会把共享库重复计算）：

| 进程 | PSS | 说明 |
| --- | --- | --- |
| plasmashell | 963 M | **明显是漏**：重启后只有 598 M，11.5 小时涨了 370 M（≈32 MB/h） |
| kwin_wayland | 166 M | 合成器 + panfrost/Mesa，正常 |
| python3 ×2 | 165 M | 我们留下的两个 FM 收音机实例（FM 已暂停） |
| fcitx5 | 86 M | 中文输入法（含词库） |
| kded6 / powerdevil / keyd | 40 / 37 / 36 M | 都要留 |
| xdg-desktop-portal ×3 | 96 M | 门户（portal / -gtk / document） |
| kactivitymanagerd | 26 M | **不能删**：stock Plasma 的 plasmashell 依赖它（删了整壳不加载） |
| drkonqi-coredump-pickup | 22 M | 崩溃收集器 |
| xembedsniproxy / gmenudbusmenuproxy | 11 / 10 M | 只服务 X11 的托盘图标和全局菜单 |

### 做了什么（都已进仓库，构建即携带）

1. **`MALLOC_ARENA_MAX=2`**（`etc/environment.d/60-gemini-malloc.conf` + plasmashell/kwin/kded6 的
   用户单元 drop-in）。glibc 默认每线程一个 arena，Qt 进程会白占几十 MB：
   实测 plasmashell 匿名页 **448 → 383 MB**（PSS 609 → 544 MB）。
2. **屏蔽用不到的用户单元**（`scripts/rootfs/desktops/kde.sh`，链到 `/dev/null`）：
   `plasma-xembedsniproxy`、`plasma-gmenudbusmenuproxy`、`at-spi-dbus-bus`、
   `drkonqi-coredump-pickup`，合计约 55 MB。恢复 = 删链接 + daemon-reload。
   另外 `~/.config/autostart/geoclue-demo-agent.desktop` 写 `Hidden=true`（那是 geoclue 自带的
   演示客户端，11 MB，运行期白占）。
3. **`gemini-mem-tune`**（新命令 + `gemini-mem-tune.service/.timer`，开机 5 min 起每 10 min 一次）：
   向 `user@1001.service` 的 cgroup 写 `memory.reclaim`，把**冷页压进 zram**。
   - 为什么必须"强回收"：3.6 GB 机器明明还有 900 MB 空闲，内核就不会主动换出，
     `vm.swappiness` 从 60 调到 150 后三分钟 swap 用量**仍然是 0**（实测）。
   - 收益：回收 384 MB → zram 用掉 318 MB（lz4 约 2:1），
     **已用 1235 → 1108 MB（33% → 30%）**，AnonPages 800 → 652 MB。
     zram 的占用在 `free` 里算进 Cached，不算 AnonPages，所以"已用"会同步下降。
   - 安全阀：负载超过 `nproc*0.8` 就跳过；zram 用到 75% 就停；
     `MAX_ROUNDS` 限次数；`/etc/gemini/mem-tune.conf` 可改（默认目标 32%、每次 96 MB）；
     `touch /etc/gemini/no-mem-tune` 可整体关闭。
   - 延迟验证：回收 384 MB 前后 `spectacle --activewindow` 2073 → 1983 ms、
     `kscreen-doctor -o` 311 → 282 ms，**没有退化**（冷页才被换出）。
4. **`vm.swappiness=120`、`page-cluster=0`**（`etc/sysctl.d/60-gemini-zram.conf`）：
   zram 是内存盘，多换出比落 eMMC 划算；一次换一页避免预读放大延迟。
5. 顺手杀了两个残留的 FM 收音机实例（−165 MB）并把 plasmashell 重启（−370 MB 泄漏）。

### 结果

| 阶段 | 已用 | 占比 |
| --- | --- | --- |
| 起点（11.5 h 后 + 2 个 FM 实例） | 2056 M | 56% |
| 杀 FM 实例 + 重启 plasmashell | 1511 M | 41% |
| + MALLOC_ARENA_MAX / 屏蔽可选单元 / 去无用 applet | 1390 M | 38% |
| + gemini-mem-tune 回收 384 MB 到 zram | **1108 M**（瞬时） | **30%**（瞬时） |
| 稳定态（外壳回热后，timer 目标 34%） | **~1280 M** | **~34%** |

### 30% 到底能不能"稳住"（重要，别照抄数字）

压到 1104 MB（30%）之后继续观察了 30 分钟：

```
12:15  PSS=445M anon=285M  1206M 已用(33%)  zram=177M   ← 刚回收完
12:20  PSS=363M anon=202M  1104M 已用(30%)  zram=321M   ← 继续回收 + 外壳冷页被换出
12:25  PSS=520M anon=371M  1361M 已用(37%)  zram=272M   ← 外壳把自己的页又fault回来了
12:30  PSS=537M anon=383M  1279M 已用(35%)  zram=461M
12:35  PSS=538M anon=384M  1286M 已用(35%)  zram=461M   ← 之后稳定
```

结论：
- **stock KDE 的工作集本身就在 1.25-1.3 GB**（plasmashell 匿名页 384 MB 是大头），
  强行压到 30% 只是把外壳的页换出去再换回来，形成抖动，不是真的省。
- 所以 `gemini-mem-tune` 的默认目标定在 **34%**、每次 64 MB、每 30 分钟一次：
  每轮压到 31-32%，随外壳回热漂到 34%，平均 ~33%，**不再抖动**。
- 空闲状态下 plasmashell 的匿名页 30 分钟没涨（383→384 MB），
  所以之前"11.5 小时涨 370 MB"更可能与当时长时间跑着重动画的 FM 界面 + 频繁截图有关，
  **不是空闲泄漏**；真要长期跑重度图形应用，再考虑加"外壳超过 X MB 就重启"的守护。

### 还能再省但要用户点头

- `xdg-desktop-portal-gtk`（25 MB）：只有 GTK 应用要文件选择器/截图门户时才需要；
- `xdg-document-portal`（19 MB）：只有 flatpak 应用需要；
- 整块去掉 `systemtray`：约 −40 MB（但会失去音量/网络/电池/亮度/GNSS 图标，不建议）；
- `plasmashell` 换成更轻的外壳：−400 MB 以上，但违背"默认用 stock KDE"的约定。

### 已知遗留

- **plasmashell 会慢漏**（≈32 MB/h，跑重度图形应用时更快）。裸机 11.5 小时后 963 MB PSS、
  重启立刻回到 598 MB。`gemini-mem-tune` 只能压匿名页，不能回收泄漏；
  若要长期稳定，需要定时重启 plasmashell（见 `gemini-plasmashell-guard` 的讨论）或定位漏点。
- 屏蔽 coredump-pickup 后不会有 DrKonqi 弹窗，需要时用 `coredumpctl`。

## 27. ✅ 合盖锁键盘 / gemini-config 菜单顺序 / 补全去重（2026-11-09）

三件小但很影响日常的改动。

### 25.1 合盖时锁住内置键盘

现象：合盖后机身会压住键盘，窗口里被不停灌字符（用户 2026-11-09 报的）。
根因：面板合上时键帽被压，矩阵键盘照常扫描上报，谁也没拦。

做法：`gemini-lid-power` 里新增 `kbd_lock`/`kbd_unlock`，合盖把**驱动 unbind**、
开盖 bind：

```sh
echo keyboard-matrix > /sys/bus/platform/drivers/matrix-keypad/unbind   # 合盖
echo keyboard-matrix > /sys/bus/platform/drivers/matrix-keypad/bind     # 开盖
```

实测（A 机）：合盖后 `/dev/input/by-path/platform-keyboard-matrix-event` 消失、keyd 日志
`DEVICE: removed keyboard-matrix`；开盖后节点回来、keyd 重新 match、键盘可正常输入。
只动 `keyboard-matrix`，**电源键（`mtk-pmic-keys`）不受影响**，所以合盖时仍能长按电源
关机/开机；触摸屏也没动。

安全网沿用原来的：`gemini-lid-restore` 定时器到点会跑 `gemini-lid-power opened`，
它一定会 bind 回来；开盖、守护进程收到 SIGTERM、`gemini-lid-power opened` 手工调用
都会解锁（`/run/gemini-lid-power.kbd` 是锁定标记，重启后 /run 清空且内核状态复位）。

开关：`gemini-config` 合盖省电组里新增 **合盖锁键盘（`lidkbd`，默认开）**，
真实配置是 `/etc/gemini/lid-power.conf` 的 `LID_KB_LOCK=1`。

### 25.2 gemini-config 主菜单：「恢复默认」固定在倒数第二

用户要求：恢复默认永远在**倒数第二个**，以后新增条目也要保持。
做法是把菜单项改成数组构建，`恢复默认` 在数组末尾之前 append，`<完成>` 最后一项：

```sh
local ITEMS=( "1" "系统服务 ..." "2" "硬件开关 ..." ... )
ITEMS+=("5" "恢复默认")     # 永远倒数第二
ITEMS+=("0" "<完成>")       # 永远最后
```

以后加功能只往 `ITEMS` 里追加（编号挑没被占用的），不要手写整张表。
当前顺序：1 系统服务 / 2 硬件开关 / 3 当前状态 / 4 系统信息 / 6 编译并发数 /
7 合盖省电 / **5 恢复默认** / 0 完成（已用 pty 抓屏确认）。

### 25.3 `gemini<TAB>` 的补全去重

现象：输入 `gemini` 会弹出 57 个候选，其中大量是"已经被 gemini-config 收纳的功能命令"
和只给 systemd 用的内部守护脚本。

做法：名单放 `/etc/gemini/completion-hide`（一行一个，允许 `#` 注释、支持通配），
`~/.zshrc` 在 `compinit` 之后把它变成补全的 `ignored-patterns`：

```zsh
_gemini_hide=( ${(f)"$(sed -e 's/#.*//' -e '/^[[:space:]]*$/d' /etc/gemini/completion-hide)"} )
zstyle ':completion:*:*:-command-:*' ignored-patterns "(${(j:|:)_gemini_hide})"
```

只是"不显示在候选里"，命令照样能执行。实测（设备 A，pty 抓 zsh 补全）：
**57 → 20 个**，隐藏的正是 `gemini-bt/cpufreq/gpu-freq/audio/gnss/time-sync/
battery-profile/lid-power/wifi-power` 这些配置项，以及 `gnssd/lid-watch/scale-guard/...`
之类内部件；留下的都是日常工具（`gemini-config/info/health/radio/fm-audio/rdp/screenshot…`）。

顺带把 `check-manifest.sh` 的 cfg 反向扫描扩到 `etc/gemini/`（battery-profile、
completion-hide、lid-power.conf 三个文件都登记），仍按规矩做了"放假文件 → 报错 → 删掉 → 一致 ✓"的自测。

## 28. ✅ s2idle 休眠打通（2026-11-09，默认关，等现场验证）

- 之前记的"这台机器不能 suspend"只对 vendor 的 `mem` 深睡成立；`/sys/power/mem_sleep` 是
  `[s2idle]`，`echo freeze > /sys/power/state` 实测可进可出（45 s / 180 s 两次 RTC 准点唤醒，
  WiFi / DRM / 键盘 / 音频 / eMMC / 摄像头 / FM / GNSS 全活）。
- 工具：`gemini-suspend`（`status|check|enter [秒]|test [秒]|verify|guard`）、
  开机守卫 `gemini-suspend-guard.service`、配置 `/etc/gemini/suspend.conf`；
  合盖集成是 `gemini-config` →「7 合盖省电」→ **合盖真休眠**（写 `lid-power.conf` 的 `LID_SUSPEND`，
  **默认关**）。真休眠优先，失败才退回原来的深省电（深省电保留，没删）。
- 四层自恢复：RTC 唤醒 / mtk-wdt 31 s（已用"占住 /dev/watchdog 不喂狗"验证：31 s 自动重启）/
  醒后 240 s 单调钟兜底重启 / 开机守卫发现未收尾的 `begin` 就记 `died` 并把开关改回 0。
- 坑：mtu3 在 USB 线插着时 `ip sleep failed!!!` → `-EBUSY`；这台 RTC 清告警只认写 `0`；
  `pm_test=devices` 不是安全测试（会把 WiFi 打进 HIF fault）。
- **待现场验证**：物理开合盖唤醒、电池下真实续航、>1 h 休眠后的重连质量——
  步骤与判据见 `docs/SUSPEND-CN.md` 的「待现场验证」一节。

## 29. ✅ 锁屏密码永远失败 / 系统监视器缺传感器 / reuse 镜像缺 python-cairo（2026-11-09）

- **锁屏（含切换用户）输正确密码也解不开**：`/usr/bin/unix_chkpwd` 应该是 6755，镜像里是 0755。
  pam_unix 以非 root 身份（kscreenlocker_worker uid 1001）校验密码时靠这个 setuid 助手读
  `/etc/shadow`，掉了就只能失败。根因是 `tools/fix-rootfs-ownership.sh` 的 setid 恢复正则
  `^[124][0-7][0-7][0-7]$` 漏了 **6xxx**（`unix_chkpwd` 6755、`mount.cifs` 6755 都是这一类）。
  已改正则、`scripts/rootfs/build.sh` 补 mtree 恢复、`tools/check-image-ownership.sh` 加
  `unix_chkpwd 6755 / mount.cifs 6755 / utempter 2711` 三条断言。
  验证：以 gemini 身份 `pam_authenticate("kde")` = 0；错误密码 = 7。
- **系统监视器「缺少部分传感器」**：GPU 插件（nvtop）在 panfrost 上不产出传感器，
  页面的 `gpu/*`、`disk/(?!all).*`、`cpu/cpu\d+/` 规格匹配不到 → `gemini-image-patches`
  第 5 类补丁删掉 GPU 图、换成 `disk/all/used` / `cpu/all/usage`，hook Target 加
  plasma-systemmonitor。截图确认提示消失、各图有数据（磁盘 0B 的取舍见 AGENTS.md）。
- **reuse 镜像缺 python-cairo**：上轮加的"复用基线补齐"块被写在 `if REUSE ... else ... fi`
  的 else 分支里，reuse 时整段跳过；已移到 `fi` 之后，reuse 构建现在真的补
  python-cairo / ffmpeg / audit。
- **切换用户点了没反应**：镜像没有显示管理器，kscreenlocker 的 switchUser 依赖
  `org.freedesktop.DisplayManager`；要支持得装 SDDM（代价见 AGENTS.md），暂不装。

## 30. ✅ 全盘权限体检 + 打包闸门（2026-11-09 深夜）

用户要求："确认系统内是否还有类似限权有问题的文件"。做法与结论：

- 新工具 **`tools/audit-package-permissions.py`**：把 pacman `mtree` 里记录的
  mode/uid/gid 与磁盘上真实的逐条比对（172,642 个受管路径 / 本次实查 103,293 个），
  分类输出：
  - ✗ 期望带 setuid/setgid 实际没有（致命，`unix_chkpwd` 6755 掉了就是这个）
  - ✗ 属主不对（期望 root 却不是）
  - ? 实际带 setid 但没有任何包记录（人工核实）
  - · 其它 mode 差异（多为故意的目录 chmod，有内置白名单）
  - 缺文件只统计（NoExtract 裁掉的 doc/locale，约 6.9 万个）
  同一个路径可能被多个包记成不同 mode（`filesystem` 建 `/etc/ssl/private` 0755、
  `openssl` 再改 0700），所以判定是"等于任一记录即通过"。
- **设备 A 实查结果：干净**。setid 只有 mount/newgrp/passwd/pkexec/su/sudo/umount
  (4755) + mount.cifs/unix_chkpwd (6755) + utempter (2711)，全部与 mtree 一致；
  root 之外的文件属主只有 systemd-timesync / systemd-network / geoclue /
  plasmalogin / tss / uuidd 这些系统账号的 state 目录；全局可写的只有
  `/var/spool/mail`(1777) 和一堆符号链接；`/etc/shadow` 600、`/etc/sudoers` 440、
  ssh 主机密钥 600 都对。
- **三处闸门**（以后不许再静默漏掉）：
  1. `tools/fix-rootfs-ownership.sh` 新增 6b：从 mtree 全量核对所有 setid 文件，不符即失败；
  2. `scripts/72-pack-rootfs.sh` 打包前调用体检工具（`--only-setid`），致命问题拒绝出镜像；
     同时给打包容器加了"工具自检"——apk 列表变过（本轮加 python3）但老镜像还在时，
     会自动 `--no-cache` 重建，不再出现打包到最后一步 `python3: command not found`；
  3. `scripts/rootfs/build.sh` 的容器内打包路径也加了同样的 mtree setid 校验。
- **完整镜像**（2026-11-10 10:16）：全量 `make rootfs-kde` 26m04s（pacman 阶段 qemu 慢），
  原生打包 91s，产物 `out-gemini/gemini-rootfs-kde.img`（6,442,450,944 B）+
  `gemini-rootfs.tar.zst`（1.4 GB，同时刷新 `cache/rootfs-base-kde.tar.zst`）。
  挂载只读后逐项核对：体检 ✓、`unix_chkpwd` 6755、`mount.cifs` 6755、`utempter` 2711、
  sudo/su/passwd/pkexec/mount/umount/newgrp 4755、`/etc/shadow` 600、`/etc/sudoers` 440、
  `empty.sshd` 0:0 755、`/home/gemini` 1001:1001、python-cairo 在、
  系统监视器页面 0 处 gpu/，`make manifest-check-rootfs` 一致 ✓。
- ✅ `make arch-x25-spflash`（可分享 zip）的尺寸问题**已修（2026-11-19 晚）**：`scripts/79`
  不再写死 `P29_SIZE=3G`，默认沿用量出来的镜像大小（`stat` 6 GiB），并在文档里写成
  `@P29_SIZE@` / `@P29_SECTORS@` 占位符（heredoc 是单引号，靠 sed 替换）；
  显式 `P29_SIZE=8G` 仍可覆盖，缩不动会明确报错。
  为什么不能"缩到已用大小"：`resize2fs` **不能搬数据块**，这张 6 GiB 镜像的
  `resize2fs -P` 是 **6096 MiB**（等于缩不动，ext4 把文件摊到了所有块组）。

### 28.1 刷机结果（2026-11-10 11:0x，设备 A）

- 先刷 p22：`./scripts/81-spft-flash.sh --reboot 192.168.88.137 gemini-boot.img` → 14 s，
  之后 `dd if=/dev/mmcblk0p22 bs=1M count=11 | head -c 10555392 | sha256sum` 与本地
  `2a97fab8…` 一致（注意 `count=161` 只有 10,551,296 字节，比镜像小 4 KB，会得出错的哈希）。
- 再刷 p29：`-p linux` → 186 s / 6.00 GB，正常重启。
- 刷后核对：`running`、0 failed、**开机错误级日志 0 条**、启动 1.694 s + 15.214 s（首次含
  firstboot-resize）；`unix_chkpwd` 6755、`mount.cifs` 6755、`utempter` **2755**（见下）、
  sudo 4755、`/etc/shadow` 600、`/etc/sudoers` 440、`/home/gemini` 1001:1001；
  cairo 1.29.2、系统监视器页面 0 处 gpu/、KSplash `Exec=/bin/true`、kwinrc 走
  `InputMethod[$e]` 路径式、FM 五个工具都在、`/dev/radio0` + 3 个 video + `/dev/gnss0`、
  键盘仍是 adaptive polling、wlan0 192.168.88.137；桌面截图有壁纸 + 带托盘的底栏。
- **utempter 2755 不是回归**：`libutempter` 的 `/usr/lib/tmpfiles.d/libutempter.conf` 每次
  开机执行 `z /usr/lib/utempter/utempter 2755 root utmp`，而包 mtree 记的是 2711 root:utmp。
  所以镜像里是 2711、运行起来变 2755（`pacman -Qkk` 会因此报 Permissions/GID mismatch，
  属正常）。体检工具已把 `/usr/lib/utempter` 放进白名单，只作提示不算致命。
- 设备 B（192.168.88.184）本轮不可达，未刷。

## 31. ✅ microSD 速度档位开关（auto / sdr104 / sdr50 / hs50，2026-11-10）

**问题**：这块板的 microSD 是 1.8 V UHS-I，能不能跑 SDR104 完全看卡。实测（同一颗内核）：

| 卡 | HS50 | SDR50 | SDR104@96 MHz | SDR104@192 MHz |
| --- | --- | --- | --- | --- |
| B：EC1S5 59.7 GiB（12/2023） | 21.2 MB/s | 41.9 MB/s | **37-42 MB/s 稳定**（4 GiB 压测 0 告警） | 起手 57 → 掉到 22 MB/s，刷 `msdc_track_cmd_data` 告警 |
| A：SDU1 58.2 GiB（2022） | **6.1-6.2 MB/s 稳定** | 5.7 MB/s（13 条告警） | 3.0-10.8 MB/s 抖动（最多 55 条告警） | dd 直接超时 |

**做法**：
- 内核补丁 `0069-mmc-mtk-sd-let-userspace-cap-the-sd-slot-speed.patch`：mtk-sd 增加模块参数
  `sd_speed_mode`（`dt|sdr104|sdr50|hs50`），只在板级标了 `gemini,sd-speed-mode` 的槽位
  （外置 SD，11240000.mmc）上生效，eMMC 不受影响。写参数后 `unbind/bind` 重扫卡即生效。
  ⚠️ charp 型模块参数会把 sysfs 写进来的**换行**一起存下，所以判断必须用 `sysfs_streq()`
  而不是 `strcmp()`（第一版就是这么失效的：日志照样打印 `mode "hs50"`，实际什么都没改）。
- 板级 DTS 的 `&mmc1` 改成 UHS 默认（`max-frequency = <150000000>` → MSDCPLL_D2 二分频
  = 96 MHz，`sd-uhs-sdr12/25/50/104`，`gemini,sd-speed-mode`）。
- 用户态 `/usr/local/bin/gemini-sd-speed`：`status | auto | sdr104 | sdr50 | hs50 | dt |
  detect | apply | test`。`auto` 按卡的身份（型号+序列号+容量）查
  `/var/lib/gemini/sd-speed.result`；没结论就实测（先 SDR104，读 128 MiB，判据 =
  dd 成功 + 0 条 msdc 告警 + ≥30 MB/s），不稳就退 HS50 并记住结论。
- 开机由 `gemini-sd-speed.timer`（`OnBootSec=40s`）触发，**不进开机关键路径**
  （自动模式第一次要实测，慢卡要 20 s）。
- `gemini-config` 主菜单新增 **8 SD 卡速度**：4 选 1（自动 / HS50 / SDR104 / SDR50），
  选完立即生效并写回 `/etc/gemini/sd-speed.conf`。

**实测（设备 A，2026-11-10）**：`gemini-sd-speed auto` → 试 SDR104 得 3.0 MB/s + 55 条告警 →
自动退回 HS50（6.1 MB/s，0 告警），结论记 `MODE=hs50`；`status` 显示
`actual clock 47999984 Hz timing spec 2 (sd high-speed) signal voltage 0 (3.30 V)`。
四个手动档位都在 A 上验证过能切换（时序分别为 HS / SDR50 / SDR104）。

**设备 A 的卡本身就是瓶颈**：HS50 下 1 MiB×128、4 MiB×32、不同偏移全是 20-21 s（6.1 MB/s），
而同一颗内核在 B 的卡上 HS50 有 21.2 MB/s —— 所以 A 的 6 MB/s 是卡的问题，不是链路。

### gemini-config 里的档位菜单（2026-11-10 晚按用户要求改了两轮）

第一版每行尾巴上堆了「默认 / 推荐 / 最稳 / 折中」，用户反馈"完全看不出当前启用的是哪个"，
于是改成：

- 菜单**标题**直接写「SD 卡速度（当前生效：SDR104（UHS-I 96 MHz，理论 104 MB/s））」；
- 每一行**开头**用中括号标识，和「系统服务」菜单同一个风格：
  `[*]` = 当前生效、`[ ]` = 其它（生效值读 `/sys/module/mtk_sd/parameters/sd_speed_mode`，
  因为配置文件里的 MODE 可能还没生效；两者不一致时确认框里会一起显示）；
- 每行只保留协议理论最大速度（`理论最大 = 时钟 × 4 ÷ 8`），冗余词全部删掉。

```
[*] SDR104      96 MHz / 1.8 V   理论 104 MB/s
[ ] SDR50       ≤100 MHz / 1.8 V  理论 50 MB/s
[ ] HS50        50 MHz / 3.3 V   理论 25 MB/s
[ ] 自动        按卡实测挑最快稳定档
```

标签列就是「标记 + 档位名」，所以不再重复显示 `auto`/`hs50`/`sdr50`/`sdr104` 这些内部键名
（2026-11-10 用户的第二条要求），列表项与 `--default-item` 都用同一个标签值。

**主菜单编号规则（同日要求）**：功能项只在 `NAMES` 里写说明，编号按显示顺序自动生成
`1..N`；`恢复默认` 固定编号 `N+1`（因此永远是倒数第二个）、`<完成>` 固定 `0`。
以后新增一项只要往 `NAMES` 和 `ACT` 各加一行，编号自动顺延，不会再出现
"恢复默认显示 5 却排在最后" 这种错位。当前是 1 系统服务 / 2 硬件开关 / 3 当前状态 /
4 系统信息 / 5 编译并发数 / 6 合盖省电 / 7 SD 卡速度 / 8 TF 卡挂载 / 9 恢复默认 / 0 完成。

主菜单第 2 项摘要也补上了「3.5mm 天线」，天线模式开关一眼能看到。

### 29.1 落地细节（2026-11-10 收尾，设备 A 实测）

- 内核默认档位取 **hs50**（最稳），UHS 能力仍由设备树提供；`gemini-sd-speed` 只在
  "需要的档位与当前内核参数不一致" 时才 `unbind/bind` 重扫卡，所以正常开机**不会**动卡、
  也不会产生日志噪音（实测开机 `journalctl -b -p err` = 空）。
- 改档仍会留一条已知噪音：unbind 后 debugfs 里以设备名命名的条目（`11240000.mmc`、
  `11230000.mmc` 都有，是内核框架建的）不会被清理，重新 bind 时核心打印
  `debugfs: '11240000.mmc' already exists in '/'`。只在真正切换档位时出现，属框架行为。
  曾试过在驱动内"标记拔出 + mmc_detect_change()"来避免 unbind，结果是重新初始化期间
  `mmc1: error -110 whilst initialising SD card`、卡时有时无，比这条日志糟糕得多，已放弃。
- 刷完镜像的**第一次**启动会跑一次 auto 实测：A 上是 sdr104（11.1 MB/s、0 告警但不如 hs50 稳）
  → 再切回 hs50，因此这一次会有 2 条 debugfs 噪音；结论写进
  `/var/lib/gemini/sd-speed.result` 后，**以后每次启动都是 0 条**（第二次启动实测
  `journalctl -b -p err` 为空、启动 13.1 s、只有 1 条 probe 期的 `SD speed mode` 日志）。
- 开机开销（A 实测）：`gemini-sd-speed.timer` 是 `OnBootSec=40s`，服务在 multi-user.target
  （13.1 s）之后约 27 s 才跑，**不在开机关键链上**；有缓存结论时整个服务 0.35 s 结束
  （`ExecMainStart/ExitTimestampMonotonic` 43.228→43.577 s，CPU 0.36 s），既不改档也不测速、
  不碰卡。只有"刷完机第一次"或"换了新卡"才会实测：A（6 MB/s 的慢卡）约 40 s 后台 I/O，
  快卡约 5 s，且单位带 `Nice=10` + `IOSchedulingClass=idle`，不跟桌面抢。
  开机时间实测无变化：1.69 s kernel + 11.2 s userspace = 12.9 s。
- `gemini-sd-speed` 的档位（A 上实测）：`sdr104` → 96 MHz SDR104（A 的慢卡 11.1 MB/s）、
  `hs50` → 48 MHz high speed（6.1 MB/s）、`auto` → 有缓存且一致时直接跳过（无中断）。

## 32. ✅ TF 卡（内置卡槽 microSD）挂载工具：自动挂载 / 挂载路径 / 格式化

设备 A 实测（2026-11-10 晚）。**只管内置卡槽 `/dev/mmcblk1`**；USB 读卡器插进来的卡
（`/dev/sd*`）一律不碰，那种请用右下角设备弹窗手动挂载。

**入口**：`sudo gemini-config` → 主菜单 **9 TF 卡挂载**（子菜单）或命令 `gemini-tfcard`。

| 功能 | 做法 |
| --- | --- |
| 自动挂载 | `/etc/gemini/tfcard.conf` 的 `AUTO=1`；udev 规则 `etc/udev/rules.d/72-gemini-tfcard.rules`（mmcblk1/p* 的 add/remove）拉起 `gemini-tfcard-mount.service`（开机也在 `multi-user.target.wants` 里），挂载点固定 |
| 挂载路径 | `PATH=`（默认 `/home/tfCard`），目录不存在自动建；**刻意不交给用户所有**（root:root 755），这样"没挂载时往里写"会直接报权限不足，而不是悄悄写到 eMMC |
| 格式化 | 选 exFAT / FAT32 / ext4 / NTFS（按 `mkfs.exfat` / `mkfs.vfat` / `mke2fs` / `mkntfs` 是否存在过滤），确认框 + `whiptail --gauge` 进度（卸载→wipefs→GPT 单分区→mkfs，mkfs 阶段用子进程 `write_bytes` 估算百分比），完成后自动按配置挂载 |

- 权限：vfat/exfat 用 `uid=1001,gid=1001,umask=0002` 挂载，普通用户直接可写；
  ext4/ntfs3 挂好后 `chown gemini` 根目录。
- 分区统一重建成 **GPT + 单个分区**（标签 `TFCARD`）。
- 依赖（都已进镜像构建）：`exfatprogs`（mkfs.exfat）、`dosfstools`（mkfs.vfat）、
  `ntfsprogs`（mkntfs；`ntfs-3g` 只管挂载，不含 mkntfs）、`e2fsprogs`；
  挂载由内核自带 `exfat` / `vfat` / `ntfs3` 完成。

### 踩到的四个坑（都已修）

1. **`iocharset=utf8` 需要内核 `CONFIG_NLS_UTF8`**：原配置只有 `NLS_ISO8859_1`+`CODEPAGE_437`，
   vfat 挂载直接失败（`FAT-fs: IO charset utf8 not found`，mount 报"坏超级块"）。
   已在 `patches/config/gemini-arch-linux-gemini.fragment` 打开 `CONFIG_NLS_UTF8=y`；
   工具里仍保留回退（无该 NLS 时退回默认 charset 并提示中文名可能乱码）。
2. **格式化会和 udev 触发的自动挂载抢**：sfdisk 建好分区那一刻 udev 就 add 了，
   automount 会把还带着旧超级块的分区挂到固定路径，mkfs 就往活挂载上写（实测出现
   "挂载是 exfat、blkid 是 ntfs"的错乱）。现在两边共用 `flock /run/gemini-tfcard.lock`：
   automount 拿不到锁直接跳过，手动命令等 20 s；`do_format` 还会在 wipefs 前**再确认一次
   没有挂载**，有就中止。
3. **改 SD 速度档位会让挂载变"死挂载"**：`gemini-sd-speed` 的 unbind/bind 重新初始化卡之后，
   原来挂着的 exFAT 读目录直接 EIO。现在它改档位前先把卡上的挂载卸掉、重扫完再调
   `gemini-tfcard mount` 挂回去（注意要先放锁再调，否则自己等自己）。
4. **刚 mkfs 完立刻 mount 可能报"坏超级块"**（内核还用着旧分区几何）：先 `blockdev --rereadpt`
   再重试，且 `--rereadpt` 只在循环外做一次（每次都会拉一堆 udev 事件反过来抢锁）。
5. FAT32 在 58 GB 卡上写目录会报 `Directory bread(block …) failed`（2026-11-10 在 A 的
   SDU1 卡上实测；exFAT/ext4 正常）。**2026-11-19 晚在 B 的 59.7 GB 卡（EC1S5）上复测
   已经不复现**：`gemini-tfcard format vfat` 后建 300 个目录 × 3 文件 + 单目录 5000 个
   文件 + 1 GiB 随机写回读（34 MiB/s，md5 一致）全部 0 错误，`fsck.vfat -n` 干净
   （6203 个文件、0 坏簇），`dmesg` 里没有 msdc/FAT/I-O 错误。所以这条要么是 A 那张卡
   本身，要么已被 2026-11-10 之后的 SD 时序/重扫改动（SDR104 稳定 37-41 MB/s）顺手修掉。
   为了下次插卡能一键判定，新增 **`gemini-tfcard selftest [文件数] [MiB]`**（默认
   500 / 64）：在已挂载的卡上做"目录增长 + 顺序写回读 + 新内核日志"三段测试。
   大卡仍建议 exFAT（SDXC 规范就是 exFAT）。

### 已知可接受噪音：触摸屏首次重启 -EIO（偶发，1/5 重试即成功）

设备 A 偶尔在开机会看到一条错误级日志：

```
novatek-nt36xxx 3-0062: error -EIO: invalid firmware information
novatek-nt36xxx 3-0062: controller restart failed: -5; retry 1 of 5
novatek-nt36xxx 3-0062: firmware 0x05, INT mode byte 0x01     ← 重试成功
novatek-nt36xxx 3-0062: NT36772 trim 00 00 03 72 66 03 detected (1080x2160)
```

驱动自带 5 次重试，第 1 次就恢复正常、触摸屏（`input4` / `event4`）正常注册，
历史上多次启动里 0 条。所以判"日志干净"时这一条按可接受噪音看待（不是 0 条 err 的例外，
而是偶发一次）。设备 B 的屏是 SSD2092，驱动直接报 "board has the SSD2092 LCM,
this controller is absent"，不注册触摸屏，属正常。

### 构建坑：REUSE 构建会跳过 stage 7，GUI 改动进不了镜像（2026-11-10 晚修）

stage 7 的开头有一句"增量构建：上次已经编译装好了就跳过"（`[ -e /.gemini-reuse ] && … exit 0`），
它把**纯文件拷贝**（`gemini-radio.py` / 皮肤 / `.desktop`）和昂贵的 TouchpadEmulator 编译放在一起，
所以 REUSE 构建时改了 `tools/fm/gemini-radio.py` 也**不会**刷新镜像（实测：镜像里的脚本还是旧的，
`grep usable_stations` = 0）。现在在守卫**之前**加了一个无条件的小块，只做三件事：
`install -Dm755 gemini-radio.py`、`install -Dm644 gemini-radio-skins.py`、
`install -Dm644 gemini-radio.desktop` + `py_compile`；日志里会打印「GUI/皮肤文件已刷新」。
任何"只是拷文件"的产物都应该放在这类无条件块里，别塞进编译守卫。

### 第五个坑：卡上没有文件系统时会把整机拖成 degraded（2026-11-10 晚修）

`gemini-tfcard-mount.service` 由 udev 在插卡/开机时拉起。如果卡上只有分区表、没有可识别的
超级块（新卡、被别的系统格式化过，设备 B 的 EC1S5 就是），`do_mount` 必然失败 → 服务 `failed`
→ `systemctl is-system-running` 变成 **degraded**（B 刷完机第一次启动就撞上了）。
现在 `automount` 先 `pick_src` 探一下：探不到就记一行「卡上没有可识别的文件系统，跳过自动挂载」
并 **exit 0**；真的挂载失败也只记日志不失败（手动 `gemini-tfcard mount` 仍如实报错）。
实测 B 由 degraded 恢复成 running / 0 failed，A 的 exfat 卡照旧自动挂上。

### 顺带的好消息：A 的卡现在能稳定跑 SDR104

同一张 SDU1 卡，2026-11-10 早上测 SDR104 只有 3-11 MB/s 且 55 条 `msdc_track_cmd_data` 告警；
现在的内核上 4×256 MiB（不同偏移，共 1 GiB）压测稳定 **37 MB/s、0 告警**，`auto` 因此
选 sdr104（HS50 是 20 MB/s）。结论缓存在 `/var/lib/gemini/sd-speed.result`，换卡才重测。

## 33. ✅ perf 硬件计数器终于可用（2026-11-10）

`patches/config/gemini-arch-linux-gemini.fragment` 里 `CONFIG_PERF_EVENTS=y` +
`CONFIG_HW_PERF_EVENTS=y`（DT 的 PMU 节点是补丁 0052，早就在）；`perf` 用户态工具
（`extra/perf 7.3.1`）加进基础包列表与 REUSE 补齐列表。

**关键约束**（第 24 节那个坑）：`CONFIG_PERF_EVENTS` 是 `struct trace_event_class` /
`trace_event_call` 里的 `#ifdef`，打开后所有模块嵌入的结构体布局都变了。所以必须
**内核与 rootfs 模块同一次构建、两个分区一起刷**——只刷 `-p boot` 会以
`str__gpu_scheduler__trace_system_name+0x0` 跳到字符串上 panic，`panic=5` → 无限重启。

验收（设备 A，全量构建 2867 s，boot+linux 都刷）：

```sh
ls /sys/bus/event_source/devices/     # → armv8_pmuv3 breakpoint software tracepoint uprobe
perf stat -e cycles,instructions,cache-misses,branch-misses ls /tmp
perf stat -a -e cycles sleep 3        # → 541,754,954 cycles / 3.01 s（全系统）
```

`auto` 的 SD 档位、CAMERA/FM 等模块都正常（622 个 .ko 与内核同源），
开机 `0 failed`、err 只有第一条启动时 SD 自检产生的那行 debugfs 噪音。

## 34. ✅ 内存第二轮：CMA 64→128 MB + 托盘图标去抖（2026-11-10）

**CMA 64 → 128 MB**（`CONFIG_CMA_SIZE_MBYTES=128`）：一张 2160×1080×4 的 scanout 就要
8.9 MB，64 MB 时曾在一次 workspace 重启里连发 2236 条 `CREATE_DUMB failed`。
刷机后 `/proc/meminfo` 的 `CmaTotal` = 131072 kB、`CmaFree` ≈ 90 MB，
`MemAvailable` 没变差（2409 MB），因为 CMA 区域放的是可迁移页。

**托盘：从"桥一开就吃 76% 单核"到 0%（2026-11-10 晚深挖）**

起因是发现 `gemini-fm-tray` 在 FM 播放时持续吃 CPU、并且 **D-Bus 不应答**（Plasma 会把图标
当成死掉，图标一瞬间消失再回来）。逐层量出来的原因和改法：

| 问题 | 实测 | 改法 |
| --- | --- | --- |
| 每次发属性变更都整包发（含 18 KB 的 `IconPixmap`） | 一次 `emit_changed` 300–614 ms | `sni_props_changed(names)` 只发**变化的那几个**属性；只有开关状态变了才全发，信号/频率变化只发 `ToolTip` |
| 每轮轮询都发 `PropertiesChanged`+`NewIcon`+`NewToolTip`+`NewStatus`+`LayoutUpdated` | RSSI 每 2.5 s 都不同 | 信号强度按 **5% 量化**（`signal // 3277`）再比较决定发不发 |
| `_icon_fields()` 每次读属性都重新栅格化 5 个尺寸的 SVG | 470–614 ms/次 | `GetAll` 只算一次；预览算好并缓存；最终按"Plasma 只认 IconName"直接**不再生成 pixmap** |
| `_fg_color()` 每次读属性都 fork `kreadconfig6` | 20–40 ms/次 × 每次 GetAll | 缓存 30 s |
| `_muted()` 每次轮询 fork `wpctl` | 56 ms/次，每 2.5 s | 缓存 10 s |
| 播放/停止/换台是**同步**调 `_run()`（桥启动要好几秒） | 主循环停住 → D-Bus 名字被回收 → 图标消失 | 动作丢到后台线程，`GLib.idle_add` 回来刷新 |

结果（设备 A，45 s 窗口平均）：播放中 **76% → 0%**，桥停 **5% → 0%**，且播放中随时能应答
D-Bus 查询；面板里 FM 图标正常（关=灰色 `gemini-fm-off`，开=深色 `gemini-fm-dark`）。
教训：SNI 托盘的每次"属性变更"都可能被 Plasma 放大成一整轮 GetAll，**别整包发**。

这一轮**没有**再动 plasmashell 的 applet / 门户组件：实测 `~/.config/kded5rc` 已经禁了
23 个 kded 模块（kameleon/plasmavault 也在里面，它们是按需加载才出现的），
门户进程（portal-gtk 9 MB、document-portal 1 MB）删了收益太小而风险在
文件对话框/屏幕共享；plasmashell 的 ~580 MB 里大头是 QML 场景图与字体，
再往下压就要动默认面板（托盘容器，需用户点头）。

## 35. ✅ 空闲省电（loader 留下的门控）+ WiFi 挂起窗口 + fstrim/音频噪音（2026-11-14 晚）

四件事一起做完了，A/B 两台都已刷入（boot 19:38 / rootfs 20:04）。

### 35.1 关掉没人用的基础设施门控（内核补丁 0100）

板子带 `clk_ignore_unused` 启动（显示、WiFi、GPU 还要用），于是 loader 留下的
门控一直开着，SPM 的深睡/SODI 进不去。移植上游 gemini-pda-mainline 的 0768+0770
（`drivers/soc/mediatek/mt6797-gate-unused.c`，196 行）——它逐个确认"没有启用的
设备树节点引用 + 时钟框架里没人 prepare"才直接写 infra 的 gate set 寄存器，
卸载时写 clear 恢复原状。

- 名单：ICUSB、PWM 全家、UART1-3、SPI0-5、IR TX、AES_TOP1、两个 ANC_MD32、
  VAD_WRAP、CPUM、L2C_SRAM，外加板上禁用的 I2C2/I2C3 控制器（I2C2、I2C3、
  I2C2_IMM、I2C2_ARB）。
- 自加载：`/etc/modules-load.d/gemini-gate-unused.conf`（模块没有设备，靠这个加载）。
- 实测 A/B：**24 道被关**，`infra_icusb` 因为 `usb@11200000` 在用而保留：
  `journalctl -k | grep 'mt6797_gate_unused: gated' | wc -l` = 24；
  `cat /sys/kernel/debug/clk/infra_pwm_hclk/clk_enable_count` = 0。
- 副作用检查：WiFi、音频（7 个 PCM）、键盘、摄像头（video0-2）、FM、存储全部正常，
  `is-system-running=running`、0 failed、0 HIF fault。
- ⚠️ 别用 `clk_summary` 验证：它会去读 VDECSYS 的门控状态寄存器，那台会因为
  VDEC 没点亮直接挂死（见第 36 节）。要看就按名字读 `clk_enable_count`。

### 35.2 WiFi 固件重下不再进挂起窗口（内核补丁 0101）

一次 s2idle 唤醒后 WLAN 常报运行时 HIF fault，驱动随即重下固件（5–90 s）；如果
这段时间又进冻结，内核报 `failed to start verified WLAN firmware: -108` +
`failed WLAN initialization` = CONSYS 终局 fence，只能冷启动。

`mt6797-wifi` 现在注册系统 PM notifier：

| 时机 | 动作 |
| --- | --- |
| `PM_SUSPEND_PREPARE` | 标记 suspending；撤掉还没开始的重试并记 pending；让在跑的扫描收尾，挂起期间新扫描返回 `-EBUSY`（冻结里的扫描同样会打出 HIF fault） |
| `PM_POST_SUSPEND` | 清标记；把被推迟的那次恢复立刻排上 —— 固件重下改在系统醒着时做 |

实测 A：`gemini-suspend test 20` 往返后 wlan0 立刻回来，
`grep -c "failed to start verified WLAN firmware\|failed WLAN initialization"` = **0**
（以前这种往返有约 1/4 概率落到终局 fence）。HIF fault 本身仍会出现（自愈）。

### 35.3 fstrim 不再撞开机（`gemini-fstrim`）

`fstrim.timer` 是 weekly + `Persistent=false`（镜像已改），但这台 RTC 每次开机是
出厂时间、20 秒后被 `gemini-time-sync` 一跳，于是"本周那次 trim"变成刚刚过去、
systemd 立刻触发 —— eMMC 上 18 s，正好和桌面启动抢 I/O。

`/usr/local/bin/gemini-fstrim`（`fstrim.service.d/50-gemini.conf` 换掉 ExecStart）：
开机 <10 分钟就推迟 15 分钟（`systemd-run --on-active=15min`），否则照原样执行。
判据：`journalctl -t gemini-fstrim` 出现「开机 Ns，推迟 fstrim 15 分钟」。

### 35.4 蓝牙语音卡的 wireplumber 噪音（`52-gemini-btcvsd.conf`）

`mtk-btcvsd` 那张"假"声卡硬件报 255 通道，ALSA/PulseAudio 上限 128，每次开机
刷两行 error：`spa.alsa: Device hw:1,0 has 255 channels, but PulseAudio supports
only 128 channels`。给 WirePlumber 加规则按设备名忽略这张卡
（`alsa_card.platform-bluetooth-voice-sound`，`device.disabled = true`）——
内核里的 card 1 还在，HFP/SCO 通话链路不受影响。开机 err 级日志里该条已是 0。

### 35.5 顺带修好的补丁生成缺陷

之前几个"新增文件"的内核补丁（0074/0077/0085/0086/0097/0098/0100）缺
`@@ -0,0 +1,N @@` 头，只有内容行 —— `patch` 无法在干净树上应用它们（当前树里文件
已存在所以一直被"already applied"掩盖）。已统一补上 hunk 头并逐一校验内容与树内
文件逐字节一致。**以后用脚本生成新文件补丁必须带 hunk 头。**

### 35.6 ✅ 修好：suspend 时音频电源域关不掉（内核补丁 0102）
```
（原始症状）mtk-scpsys 10006000.power-controller: Failed to power off domain audio at SRAM acknowledge: -110
```

**根因**：MT6797 的 `audio` 域在厂商 3.18 的表里 `clk_id` 是 **`CLK_AUDIO`**（infra 的
26 MHz 音频时钟），我们这张表写的是 `CLK_NONE`、`scpsys` 节点也没有这个时钟。
SRAM 掉电握手要靠这条总线时钟把 ack 写回来；没有它 ack 永不到来，mtk-scpsys 超时
放弃，音频域整个 s2idle 期间都带电（休眠电流里的一块，也是"合盖发烫"的候选原因之一）。

**修法（补丁 0102）**：`mt6797.dtsi` 的 `scpsys` 节点补
`<&infrasys CLK_INFRA_AUDIO_26M>`（`clock-names` 里叫 `"audio"`，驱动是按名字
`devm_clk_get` 取的），`mtk-scpsys.c` 里 audio 域的 `clk_id` 改成 `CLK_AUDIO`。

**验证（A/B 两台各跑一次 `gemini-suspend test 20`）**：

| 项 | 结果 |
| --- | --- |
| `Failed to power off domain audio` 计数 | 0（改之前每次挂起都有 1 条） |
| uptime / boot_id | 连续，无重启 |
| `infra_audio_26m` 的 clk_enable_count | 域上电期间为 2（scpsys + AFE 各一份） |
| 音频 | 7 个 PCM、播放正常 |
| WiFi | 唤醒后自动连回（A 1 次 restart、B 3 次 restart，fence 都是 0） |

### 35.7 ✅ WiFi「restart 过就再也关联不上」+ 看门狗（`gemini-wifi-watch`）

排查 35.6 时撞见一个真 bug：s2idle 返回后驱动会打
`leaving the BSS failed error=-110 state=6; restarting WLAN`，restart 本身成功
（`WLAN restarted after HIF fault (restart 1)`），但之后**扫描正常、关联却永远握不上手**：
wpa_supplicant 反复 `Trying to associate`，NM 一直 `disconnected`，内核还刷
`RX data rejected error=-95 ... cipher=0`。实测原地 `modprobe -r mt6797-wifi` +
重载后立刻恢复（wlan0 拿回 192.168.88.137）—— 也就是驱动 restart 之后留下的状态，
只有重新 probe 能清掉。

两层修：

1. `gemini-wifi-recover`：网卡在、但 `nm_connect` 等满 `CONNECT_WAIT`（40 s）还没连上时，
   不再只打一句"NM 会继续重试"，而是**升级为重载 WiFi 模块**并再试一次
   （重载逻辑抽成 `reload_wifi()`，两条路径共用）。
2. 新 `gemini-wifi-watch` + `gemini-wifi-watch.timer`（`OnBootSec=120s`，
   每 90 s）：网卡在但**连续 2 次没有 IPv4** 就调 `gemini-wifi-recover`；
   网卡整个不见时直接交给它（它更擅长处理消失的 netdev）。
   `touch /etc/gemini/no-wifi-watch` 可关；判据只用"有没有 IPv4"，
   避免和正常漫游/重连抢。

实测：两台各一次 `gemini-suspend test 20`，唤醒后 `gemini-wifi-recover` 均记录
`wifi 已连上：wlan0`，fence 0；看门狗在健康状态下不产生任何 strike 日志。

## 36. 摄像头彩色 / WiFi 醒后静默期 / VDEC 不再挂死（2026-11-15 凌晨，A 上实测）

三件事一起做，都在设备 A（192.168.88.137）上验证过。

### 36.1 摄像头：彩色是用户态的事，硬件链路早就通

- `tools/camera-frame-to-color.py`（新）：`MBgA`/`MBRA` RAW10 → 双线性去马赛克 + 亮部
  灰世界白平衡 + 色度盒式降噪 → PPM（`magick` 转 PNG）。2592x1944 一帧 6.8 s 出图。
  实测：`v4l2-ctl -d /dev/video3 --set-fmt-video=width=2592,height=1944,pixelformat=MBgA
  --stream-mmap --stream-count=1 --stream-to=/tmp/f.bin` 抓 6,298,560 字节，转换后
  36 万色，画面内容（吸顶灯、桌面）清楚可辨。
- 白平衡增益：亮部统计 R×0.99 / B×0.99（说明 hi556 的 RAW 本身已经比较中性；
  用全图统计会被暗部噪声带偏，所以只在最亮的 20% 里算）。
- 内核侧移植了上游 0569/0570/0574（补丁 0104：红/蓝平衡、模拟增益写自己的寄存器、
  水平翻转 + Bayer 相位声明）。**但我们的 `mt6797-seninf` 不走 V4L2 subdev API**
  （它只对 `sensor->dev` 做 pm_runtime，控件挂在 hi556 的 ctrl_handler 上），
  所以 `/dev/v4l-subdev*` 里只有 seninf、看不到这些控件 —— 移植是先备着，
  要让它们可用得把 hi556 注册成真正的 subdev，那是另一件事。
- 遗留：没有 ISP（无镜头阴影校正、无标定 AWB、无降噪），低光画质有限；
  后摄接口没有模块。

### 36.2 WiFi：醒后静默期（补丁 0105）

s2idle 期间 WLAN 芯片驱动不了，醒来时 HIF 还是坏的；NetworkManager 立刻扫描，
`mt6797_radio_scan_work` 摸到坏 HIF 就打 `runtime HIF fault -110`，运气不好就是只能
靠重启的 `-108`。补丁 0105 加 `scan_guard_ms`（`/sys/module/mt6797_wifi/parameters/`，
默认 10000，0=关闭）：`mt6797_wifi_radio_resume_done()` 记时间，`hw_scan` 在静默期内
返回 `-EBUSY`。

实测（A，60 s s2idle）：改动前醒来 **1 次** HIF fault（来源 `ais_hif_real_terminal`），
改动后 **0 次**、0 fence、`wlan0` 仍 `192.168.88.137/24`、NetworkManager 状态 100。
注意：`scan_guard_ms` 在 **`mt6797_wifi`** 模块里（`radio.o` 编进它），不是 `radio_mt6797`
（那是 FM 收音机的模块，同名容易混）。

**复查（同一晚，最终镜像，A 上 60 s s2idle）**：唤醒那一刻确实没有 HIF fault，但**三分钟后**
（02:52:55）`mt6797_radio_scan_work` 又打了一次 `runtime HIF fault -125`（驱动自己
`WLAN restarted after HIF fault`，`fence=0`、`wlan0` 地址不变、NM 状态 100）。
也就是说静默期只挡住了"醒来立刻扫"这一种；**只要 HIF 处在坏状态，之后任何一次扫描都可能
再触发一次**，能保证的只是"不变成只能重启的 -108"。要根治得让扫描路径本身健壮
（上游 0638/0669/0709 那批是针对他们自己驱动的 join/scan 架构，我们是 `ais_*`，不能照搬）。

### 36.3 VDEC：硬解跑通，逐字节和软解一致（2026-11-15 上午定案）

**三个真因，缺一不可**：

1. `vdec_sel` 的父钟必须是 **vdecpll(338 MHz)**，用 univpll_d5(249.6 MHz) 会硬挂整机
   （无 panic、靠 mtk-wdt 31 s 复位）。这一点是 2026-11-15 凌晨发现的。
2. 内核要开 **dma-heap**：`CONFIG_DMABUF_HEAPS/_SYSTEM/_CMA=y`。libva-v4l2request 的
   MM21→NV12 只能走 CPU 去瓦片（MT6797 没有能读 MM21 的硬件），去瓦片的目标缓冲就是
   `/dev/dma_heap/system`；没有它日志是 `cannot open /dev/dma_heap/system` +
   `MM21 conversion failed`。
3. **ffmpeg 命令别写 `-vf hwdownload,format=nv12`**：`-hwaccel vaapi` 默认就会把帧下载回
   系统内存，再叠一个 hwdownload 会插出 `auto_scale` 然后报
   `Impossible to convert … src: nv12 dst: nv12` + `-38`。正确用法：

```bash
LIBVA_DRIVER_NAME=v4l2_request ffmpeg -hwaccel vaapi \
    -vaapi_device /dev/dri/renderD128 -i in.mp4 -f rawvideo -pix_fmt nv12 out.raw
```

**实测（设备 A，内核 7.2.9-gemini-da921x-lkro）**：

| 素材 | 软解 | 硬解 | 帧数据 |
| --- | --- | --- | --- |
| 640x360 90 帧 | 362 ms | 560 ms | md5 `8b69b64a…` **完全相同** |
| 1920x1080 300 帧 | 1.60 s（9.1 s CPU ≈5.7 核） | 6.33 s（5.7 s CPU ≈0.9 核） | md5 `4e6f3ae7…` **完全相同** |

也就是说：**硬解是 bit-exact 的**，代价从 5.7 核掉到 0.9 核（省电是主要收益），
但当前 wall-clock 反而更慢——瓶颈有两个，都在下面写着。libva 侧的 trace
（`LIBVA_V4L2_TRACE=1`）显示每帧：`QBUF → DQBUF decode done → export sync → detile`，
去瓦片 1080p 约 0.6-0.8 ms/帧。

**2026-11-15 中午的优化与结论**：

| 项 | 结果 |
| --- | --- |
| VDEC 时钟 338 → **442 MHz**（vdecpll，`assigned-clock-rates`） | 1080p 51 → **54 fps**；6000 帧长测 0 失败、0 挂死、soc 42 °C |
| 去瓦片"一次搬 4 个瓦片"（64 B/行） | **错的**：MM21 是 tile-major（每瓦片 16×tile_h 连续），跨瓦片的 64 B 不是同一行 → 输出全错。已回退 |
| 去瓦片多线程（2/3 线程按瓦片行切） | 2 线程 5.69 ms、3 线程 4.16 ms、1 线程 4.51 ms —— **在噪声内，没有收益**（SoC 内存带宽才是瓶颈） |
| 逐帧耗时拆解（442 MHz，1080p） | 硬件解码 **7.3 ms** + CPU 去瓦片 **4.7 ms** + 其它 ~5 ms ≈ 18.5 ms/帧（54 fps） |
| **去瓦片放后台线程**（libva 补丁 0007） | 1080p **51 → 77 fps（+48%）**，CPU 成本不变；启动与去瓦片真正重叠（18.5 → 13 ms/帧） |

时钟参数留了 `clk_mhz` / `max_clk_mhz`（内核补丁 0106），不重刷设备树就能试更高频；
442 MHz 已定进板级 DTS。**500 MHz 需要同时抬 MMDVFS 的 Vcore**，没试（怕不稳）。

**还没做的优化**（按性价比排序）：

1. ~~解码与去瓦片串行~~ → **已解决**（libva 补丁 0007，后台去瓦片线程，见
   `docs/VIDEO-DECODE-CN.md`）。`-threads 2/4` 仍然无效（libva 的请求管线是串的），
   线程化的是我们自己那一份 CPU 拷贝。
2. 零拷贝：`LIBVA_V4L2_REQUEST_MM21_EXPORT=1` 可以导出**带瓦片**的 MM21，但下游
   （ffmpeg/mpv）不会去瓦片，所以只对将来接 MDP/VPP 硬件去瓦片有用。
3. 500 MHz：要配 MMDVFS 抬 Vcore，风险大收益 ~13%。

**部署状态**：板级 DTS 的 `vdec: video-decoder@16020000` 已默认 `status = "okay"`；
VA-API 驱动由 `tools/build-libva-v4l2-request.sh --stage` 产出、`scripts/60-rootfs.sh`
挂进容器、`scripts/rootfs/build.sh` 装到 `/usr/lib/dri/v4l2_request_drv_video.so`
（用 `LIBVA_DRIVER_NAME=v4l2_request` 选中）。

## 37. 亮一晚上：空闲熄屏（2026-11-15 上午，B 上实测）

用户反馈：B 放了一晚上**屏幕一直亮着**。查下来不是漏事件——`gemini-lid-watch` 正常
（`/dev/input/event5` 一直开着），`/run/gemini-lid-power.*` 一个都没有，本轮 7 小时
0 次 `进入 s2idle`，`gemini-lid-state` 现在读 `open`，所以**盖子本来就是开着的**。
而镜像策略是"永不调暗、永不关屏"（2026-11-05 因为 PowerDevil 走 DPMS 关屏会把
mtk-drm 的 DSI 面板冻在最后一帧，索性全关），插着电放一晚就是整晚亮屏。

修法：`gemini-idle-dim`（`/usr/local/bin`，系统服务 `gemini-idle-dim.service`，enabled）。

- **（2026-11-15 18:xx 修正：旧判据已废弃）** 原来判据用 **logind 的 `IdleHint`**，
  但 keyd/TouchpadEmulator 用 `EVIOCGRAB` 抓走物理设备后 `IdleHint` 在本机永远不清零
  （注入按键实测仍是 yes），会误熄屏且永不恢复；现在改成 `gemini-input-activity`
  读 `/dev/input/event*` 的真实输入，详见 **§40**。
- 空闲 `IDLE_SECS`（默认 300 s）后只写 `/sys/class/backlight/backlight/brightness = 0`
  ——**不走 DRM DPMS**，所以不会出现"背光还亮、画面冻住"。按键/触摸立即恢复
  （恢复到熄屏前那次的值；没有记录就退到 60% 最大亮度）。
- 有程序拿了 **`idle` 抑制锁**（播放器/浏览器放视频时会拿）就不熄屏，避免看视频时黑屏；
  `gemini-idle-dim status` 会显示"抑制锁：有/无"。
- 检测到 `/run/gemini-lid-power.state`（合盖）就把亮度还回去再让路，免得 lid-power 把 0
  记成"原本亮度"。
- 配置 `/etc/gemini/idle-dim.conf`（`IDLE_SECS=300`、`POLL=15`），
  `touch /etc/gemini/no-idle-dim` 或 `systemctl disable --now gemini-idle-dim` 关闭。
- 熄屏时还会把"熄屏前的亮度"写进 `/var/lib/gemini/lid-brightness`，所以熄屏期间合盖再开盖，
  `gemini-lid-power` 恢复到那个值（不会误以为"本来就很暗"）。
- 实测（两台）：临时把阈值改成 20 s → `空闲 30s：背光 1023→0`，恢复分支
  `有活动：背光恢复为 1023`；正式配置 300 s 已 enable + active。放 5 分钟不动后两台都是
  `背光=0 / 状态=dimmed 1023`、日志 `空闲 300s：背光 1023→0` —— "放一晚上亮屏"这条修掉了。

### 36.4 `gemini-config` 里的「视频硬解」开关（2026-11-15 加）

用户要能自己选软解/硬解。做法是控制**内核模块与平台设备**，不碰设备树：

- `gemini-vdec on`：删掉 `/etc/modprobe.d/50-gemini-vdec.conf` 黑名单 → `modprobe mt6797-vdec` →
  必要时往 `/sys/bus/platform/drivers/mt6797-vdec/bind` 写设备名；
- `gemini-vdec off`：先 `unbind`（立刻没有 VDEC 节点、VA-API 也没有解码器，ffmpeg/mpv 自动退回软解），
  再 `modprobe -r`，并写黑名单保证重启后也不加载；
- `gemini-vdec status` 打印 模式/模块/平台设备/VA-API profile 数/开机是否加载。

`gemini-config` 里叫 **视频硬解 (VDEC 442 MHz)**（硬件开关组，默认开），
`gemini-config nonint do_vdec 0|1`（0=开）写进 `/etc/gemini-config/state.conf` 的 `vdec=`，
开机 `gemini-config-apply` 重放。

实测（设备 A）：`off` 后 `vainfo` 没有解码器、`ffmpeg -hwaccel vaapi` 直接失败、
软解 `ffmpeg -i t1080.mp4 -f null -` 正常 233 fps（≈5.7 核）；`on` 后恢复 442 MHz 硬解。


## 38. 2026-11-15：ixoo「未移植」项审计 + SPM mem 挂起首次尝试（已定位：A72/CCI/DVFSP，不是 PCM）

### 38.1 审计：那三项里只有一项真的可移植

| 项 | 结论 | 证据 |
| --- | --- | --- |
| **GNSS 8 个补丁**（0419/0422/0432/0435/0439/0451/0452/0453/0454/0636） | **已等价实现，无需移植**。我们的 `drivers/gnss/mtk-consys.c` + 用户态 `gemini-gnssd` 已经做了 LNA（GPIO69 regulator）、DSP 固件引导（0088）、open 才上电、默认关闭、每秒 setup 帧与解扰。上游把 MNL 协议搬进内核，是为了丢掉 `mnld`；我们本来就没有 `mnld`，换过去等于重写解算链路。**上游自己也写着"receiver has produced no fix on mainline"（`docs/hardware/gemini-gnss-driver.md`），移植不会解决"没有定位"**。 | `git ls-tree origin/main drivers/gnss` 为空（补丁打在他们私有的 station 树）；上游文档原文；我们的 DT/驱动对应实现 |
| **WiFi 0628–0638 那批** | **不可移植**。该范围里只有 0637/0638 是 WiFi，且它们改的是上游**自己重写的**驱动（`drivers/net/wireless/mediatek/mt6797/join.c`、`main.c`、`struct mt6797_mac`）。`origin/main` 里根本没有这个目录，补丁的目标 blob 在仓库里也不存在；我们用的是 vendor `ais_*.c` 驱动。 | `git ls-tree origin/main drivers/net/wireless/mediatek/mt6797` 为空；`git cat-file -t 02febf786` → not a valid object |
| **typec/fusb301 0595–0631** | 可移植，但已在 0087 做了等价工作（锁、sleep PM、shutdown 留 sink、`typec_set_port_type`）；剩下的角色切换重构风险大于收益（USB gadget 是唯一调试通道）。 | `patches/kernel/0087-…` |

所以本轮实际要做的是 **WiFi 的 HIF fault 根治**（见第 39 节，已做用户态兜底，内核根因待补），
GNSS 的下一步仍是一次**户外强信号抓包**（第 7 节第 2/4 行），不是驱动移植。

### 38.2 SPM mem 挂起：驱动已进仓库，首次进入挂死

- 新增 `patches/kernel/0107-soc-mediatek-add-MT6797-SPM-mem-suspend.patch`
  （上游 0667+0679+0688+0689 合并，`CONFIG_MT6797_SPM_SLEEP=m`）、
  `0108`（`mtk_wdt.suspend_keep_running` 改 0644，测试时能拿 31 s 看门狗当保险）。
- 固件 `pcm_suspend.bin` 随仓库维护（`vendor-blobs/spm/`）：构建时从那里取，装到
  `/lib/firmware/mediatek/mt6797/`（`scripts/60-rootfs.sh` + `scripts/rootfs/build.sh`）。
- 设备 A（新 boot，`7.2.9-gemini-da921x-lkro`）实测：模块加载成功、
  carveout `0xbfdd0000`、`mem_sleep` 出现 `[deep]`；第一次因为 mtu3 拒绝休眠
  安全退出；解除 mtu3 后再次进入就**没有返回**，看门狗也没复位，需长按电源。
- **2026-11-15 18:00 复查（关键更正）**：拿恢复后的 journal 看清了，**PCM 根本
  没有跑**。第二次 `PM: suspend entry (deep)` 停在 `disable_nonboot_cpus()`：
  A72 的 `cpu_kill` 要读 DA9213（i2c-7），而设备 suspend 已经把 i2c-7 挂起 →
  `i2c i2c-7: Transfer while suspended` → `CPU9 shutdown verification failed:
  err=-108` → `Error taking CPU8 down: -117` → `Non-boot CPUs are not disabled`
  → `PM: suspend exit`。约 23 s 后整机才真正卡死，是**热插拔失败留下的
  A72/i2c-7/DVFSP 坏状态**，不是 PCM 挂起。
- 试过的绕法：在 `PM_SUSPEND_PREPARE`（priority +1，先于 CPU hotplug 的
  priority 0）先 offline CPU9→CPU8，`PM_POST_SUSPEND`（priority -1，后于
  hotplug 重新使能）再 online CPU8→CPU9。入口这一段确实通了（无 i2c 警告），
  但**唤醒后 online 失败**：i2c-7 仍标记 suspended（`-ESHUTDOWN`），A72 留在
  offline，连 CPU0 的 cpufreq 都报 `-112 EHOSTDOWN`，只能重启。说明卡点已经
  从“PCM”变成“A72 热插拔 + i2c-7/DVFSP 跨 suspend 的握手”。
- **该绕法已从树里回退**（0107 恢复为原样，941 行），A 已重启恢复
  （`online=0-9`、policy0/4/8 schedutil、0 err）。详细证据与下一步写在
  `docs/CPUIDLE-CN.md` 的「2026-11-15 18:00：挂起失败的真因」。
- **2026-11-15 19:xx 再进一步（stop_at=1 实测，关键）**：用 A72 预 offline 的绕法
  过了入口，但唤醒后的失败不是单纯 i2c 顺序，而是 **CCI/DVFSP 先被 fence**：
  `CPU1..7` 重新上线时 `CPUCLK_OBSERVE ... -112`、`CPUFREQ policy ->get failed`，
  接着 `mt6797-cci: fencing CPU DVFS: CCI state 234000000 Hz/800000 uV no longer
  matches hardware` → `mt6797-dvfsp-handoff: state=faulted
  reason=cpu-rail-transition-failed` → handoff `resume_early returns -112` →
  i2c-7 `resume_early -112` → A72 online 读到 `-ESHUTDOWN`，CPU0 cpufreq 连刷 `-112`。
  也就是说 **A72 预 offline 会让 DVFSP handoff 永久 fault，而 handoff 没有恢复路径**；
  这不是加一个 `flush_work`/重试就能解决的，得重新设计 A72/CCI/handoff 与 suspend
  的协作（或先绕开 handoff 做 SPM 实验）。
- **2026-11-15 20:0x（关键突破）**：补丁 **0110** 在 `mt6797_cci_policy_event()`
  的 `CPUFREQ_REMOVE_POLICY` 分支加了 `!cci->suspended`，suspend 期间不再
  fence CPU DVFS。B 机 kernel #188 随后**第一次真正跑完 SPM `mem`**：
  `PM: suspend entry (deep)` 20:04:55 → `wake: returned=1 loops=0
  timer_out=000a0088` 20:05:16 → `PM: suspend exit`，CPU1-7/A72 全部回
  `online=0-9`，**0 CCI fence、0 DVFSP fault、0 i2c-7 报错**。
  所以 A72/CCI 阻塞已经解决；`-112` 的 `CPUCLK_OBSERVE` 仍会出现，但可容忍。
- **醒后 CONNSYS 重新 claim：已由 0112 打通**。`mt6797-consys-emi-mpu` 的 claim 原是一次性
  boot latch（`IDLE→COMMITTED`，之后 `-EALREADY`）；0112 加了默认关闭的
  `allow_reclaim`，只在一次真实 `mem` 醒后置 1，重置 boot latch + 底层 owner 状态，
  topckgen remap 已等于目标值时视为已生效。B 实测 `gemini-deep-suspend 20`
  醒后 `CONSYS powered`、WiFi 192.168.88.184、BT active、`online=0-9`，
  **不再需要重启**。
- **不要**“保留 `mt6797_consys`、只卸载 consumers”去试 `mem`：B 实测在
  `PM: suspend entry (deep)` 后直接不返回（没有 stop_at/PCM 日志），只能长按。
  要试 `mem` 必须把整条 CONNSYS 链全部卸载。
- **2026-11-15 20:51 追加：开盖唤醒 SPM 已验证**（干净启动、A72 0-9、
  `systemd-inhibit --what=handle-lid-switch` 抑制 logind 后，`mem 25 s` 在第 22 s 被
  `raw=0x40/r12=0x40/misc=0` 的外部 EINT 唤醒，早于 25 s PCM timer）。
  仍**不是默认合盖路径**：深睡需卸载整个 CONNSYS，醒后要重新下载 WLAN 固件；
  日常合盖继续 s2idle，`gemini-deep-suspend` 只作为显式长睡入口。
  细节和完整实测见 `docs/CPUIDLE-CN.md` 的最后两节。
- **注意：`mt6797-spm-sleep` 默认不加载**，所以正常开机的 `mem_sleep` 仍是
  `[s2idle]`，`gemini-suspend` 的 freeze 路径不受影响。

## 39. 2026-11-15：合盖唤醒后 WiFi 掉线（B 机定位 + 用户态恢复改造）

### 现象（B，2026-11-15 14:52→17:25）

14:52:13 进 s2idle（RTC 300 s），14:57:12 醒来；醒来后 wlan0 在、
NetworkManager 开始连 **BM_WIFI_2.4G**，但驱动把扫描到的每一帧都拒掉：

```
mt6797-wifi ...: scan: frame rejected band=1 ch=2 len=251 fc=0x80 rcpi=61
...（ch 2/3/5/7/10/12，持续刷）
NM: Activation: (wifi) association took too long, failing activation (ssid-not-found)
```

14:58:00 `gemini-wifi-recover` 按老逻辑 `modprobe -r mt6797-wifi` 重载：

```
14:58:03 failed to start verified WLAN firmware: -110
14:58:03 error -ETIMEDOUT: failed WLAN initialization
14:58:03 probe with driver mt6797-wifi failed with error -110
```

→ 整场没有 wlan0。17:22 看门狗再试，这次固件启动变成 **-108 ESHUTDOWN**，
CONSYS 一起 reload 又 `-EALREADY`，`RECOVER_REBOOT=1` 在 17:25 自动重启恢复。

### 复现与根因（2026-11-15 17:28-17:40，B 实测）

| 场景 | 结果 |
| --- | --- |
| 连接稳定后 s2idle 20 s / 300 s | 正常：醒来 ~16 s 自动重连 5G，`frame rejected` = 0 |
| 刚 join 成功 1.4 s 后 sleep 60 s | 醒来正常；后台 2.4G 扫描有 3 条 frame rejected，但链路自己恢复 |
| **join 还没完成就 sleep 60 s** | 扫描在 suspend 窗口里报 `runtime HIF fault -110`，驱动按设计在 resume 时 `WLAN restarted after HIF fault (restart 1)`，8 s 后连上 2.4G，**0 条 reject** |

结论：
- **scan/join 正在飞的时候进 suspend** 会留下不一致的 RX/扫描状态；如果这次
  扫描没有恰好触发 HIF fault（14:57 那次就没有），醒来后 `mt6797_wifi_bss_parse`
  会持续拒帧（channel/DS/HT 对不上），NM 永远连不上。
- 醒来后 **rmmod + insmod 的固件启动只有 3 s 超时**，实测直接 -110；再往后
  重试会升级成 -108/radio_fence，只能重启。所以“重载模块”在唤醒场景是**错误
  的恢复手段**。
- 驱动内部自带的重启路径（`debugfs hif_fault` → `WLAN restart after HIF fault`）
  在 4 s 内完成固件重下 + radio 重建，实测 `restarts=2`、2.4G 4 s 重连，
  **不 unload 模块、不重启系统**。

### 已改：`gemini-wifi-recover` 优先用驱动内部重启

`rootfs/overlay-linux-gemini/usr/local/bin/gemini-wifi-recover`：

1. 网卡在但 `CONNECT_WAIT`（40 s）内没连上 → 先 `echo -5 > /sys/kernel/debug/<wifi>/hif_fault`
   让驱动重启固件，等 `RESTART_WAIT`（15 s）看 `recovery` 里的 `restarts=` 是否增加；
2. 网卡整个不见、等 `WAIT` 无果 → 同样先试驱动内部重启；
3. 只有内部重启失败/接口不存在才退回 `modprobe -r`/CONSYS reload；
4. 仍然 fence（-108/`EALREADY`）才按 `RECOVER_REBOOT=1` 重启。

新增可选配置 `DRIVER_RESTART=1`、`RESTART_WAIT=15`（不写就是默认值）。
B 机已 scp 部署并 `sh -n` 校验；`/etc/gemini/wifi-recover.conf` 恢复为
`WAIT=8 / CONNECT_WAIT=40 / RECOVER_REBOOT=1`，`gemini-wifi-watch.timer` 重新启用。

### 内核侧修复（2026-11-15 晚，补丁 0109，B 实测）

用户态兜底只能救回来，根因还是“scan/join 跨 suspend 留下脏状态”。补丁 0109
（`patches/kernel/0109-wifi-mt6797-quiesce-scan-join-before-suspend.patch`）改了三处：

1. **`mt6797_wifi_radio_suspend_prepare()` 真正等 scan/join 收尾**：
   - 置 `suspended` 拒绝新扫描；已连接的扫描**不 abort**，让 `scan_work` 按自己的
     每段 5 s 超时自然结束，然后 `flush_work(&radio->scan_work)`；
   - 未完成的关联先置 `connection->cancel`，再 `flush_work(&radio->connection_work)`；
   - 这一切发生在 `dpm_suspend` 之前，HIF/设备还活着。
   - 不能在 suspend 里 `abort_scan`：worker 会以 `-ECANCELED` 结束，固件还没交出
     scan 状态，worker 会把它当 HIF fault 去重启 WLAN（实测会打出 `-125` 并重启）。
2. **`mt6797_wifi_bss_parse()` 信任 beacon 自己广播的 DS/HT 信道**：
   RX descriptor 里的 channel 是“扫描时驻留的信道”，听到邻道 beacon 本来就不同；
   原来要求两者相等，于是 `band=1 ch=2/10, DS=6` 全部 `-EPROTO`，NM 拿不到目标 AP。
   现在按 DS/HT 校验 1–14 / 36–199，并把 metadata 的 channel 改成广播信道；
   DS/HT 冲突、非法值仍然拒绝，没有 DS/HT 时保留 descriptor 值。
3. **`connect` 在 `suspended` 时返回 `-EBUSY`**，避免 suspend 窗口里又起一个新 join；
   拒绝扫描的 warning 增加 `ret=`，以后能直接看出是哪个校验失败。

**实测（B，19:26）**：连着 5 GHz 时 `iw scan` + 立即 `gemini-suspend test 25`：
`suspend entry/exit` 前后 WiFi 一直 UP、IP 不变；`scan: frame rejected` **0 条**；
`iw scan` 正常返回 74 个 BSS；没有 `HIF fault`/`WLAN restarted`。
`dmesg` 里不再出现 `unfinished scan/join`（该自动 recovery 方案已放弃：
resume 时 HIF 还没恢复，强推 recovery 会得到 `firmware state unknown` 并 fence，
比原来更糟）。

**仍未解决**：HIF fault 本身（`mt6797_radio_scan_work` 在坏 HIF 上仍可能报 -110/-125）
和 `bss_parse` 之外的上层重连策略；但“合盖后 scan/join 脏状态导致整晚没网卡”
这条已经不会再发生。

## 40. 2026-11-15：黑屏无法唤醒 = idle-dim 误判（logind IdleHint 永远 yes）

### 现象（B，18:24）

用户报“黑屏又没办法唤醒”。SSH/gadget 都通，`uptime 59 min`、`systemctl is-system-running=running`；
`/sys/class/backlight/backlight/brightness=0`、`card0-DSI-1/dpms=On`、DSI `connected`，
`org.kde.screensaver GetActive=false`，`kwin_wayland` 正常。用 spectacle 截屏得到
**150564 色 2160x1080** 的正常桌面，说明合成器/DSI 都没问题，**只是背光被关到 0**。

`gemini-idle-dim` 的日志正好在 18:00:22：

```
空闲 300s：背光 1023→0（动一下键鼠立刻恢复）
```

但用户按键/触摸没有恢复。`loginctl show-session 1 -p IdleHint` 一直是 `yes`，
`IdleSinceHint` 从 17:25:29（开机）开始就没变过；用 `tools/keymap-inject.py a`
注入按键（keyd 会正常转发）之后，`IdleHint` **仍然是 yes**。

### 根因

这台机器的输入被两层 grab：

- keyd 用 `EVIOCGRAB` 抓物理键盘/电源键（`event2`/`event0`），自己出
  `keyd virtual keyboard`（`event6`）/`keyd virtual pointer`（`event7`）；
- TouchpadEmulator 抓触摸屏（`event4`），出 `Touchpad Emulator`（`event9`）
  和 `Buttons`（`event8`）。

`systemd-logind` 的 `IdleHint` 在这些设备上**不会清零**（实测注入按键也不变），
所以旧 `gemini-idle-dim` 的判据 `IdleHint=true` 等于“永远空闲”：

1. 用户明明在按键，它照样在 300 s 后把背光写成 0；
2. 之后 `IdleHint` 还是 true，`do_restore()` 永远不会被触发，屏幕再也亮不回来。
3. 这也能解释为什么“动一下键鼠立刻恢复”在真机上不成立——旧版只在
   `IdleHint` 变 false 时才恢复。

### 修复

不再依赖 `IdleHint`，改成读真实输入事件：

- 新增 `gemini-input-activity`（Python，`/usr/local/bin/`）：
  - `gemini-input-activity [秒数]`：等 N 秒，`EV_KEY/EV_REL/EV_ABS` 任意事件
    exit 0，超时 exit 1；
  - `--watch FIFO`：常驻，打开所有 `/dev/input/event*`（每秒重扫热插拔），
    有输入就往 FIFO 写 `x\n`，最多 5 次/秒；
  - 物理设备被 keyd/TouchpadEmulator grab 不影响——读的是它们产生的
    virtual device；`EV_SYN/EV_MSC/EV_SW` 不算用户活动。
- `gemini-idle-dim` 改写：
  - `loop` 用 `gemini-input-activity --watch` + FIFO，`read -t POLL` 一有数据就
    立刻恢复（不再等 15 s）；`LAST=/run/gemini-idle-dim.last` 记最后活动；
  - **`read -t` 读到数据但没换行时返回码是 >128**，旧写法只看 `rc=0` 会漏掉
    活动；现在同时检查 `[ -n "$x" ]`，helper 也改成写 `x\n`；
  - `trap TERM/INT` 和 systemd `ExecStop=/usr/local/bin/gemini-idle-dim restore`
    都会在停服务/重启时把背光恢复，避免“服务停了但屏幕黑着”；
  - 启动时如果状态文件说 `dimmed` 但背光已经亮着（有人手动改过），清掉状态；
  - 新增 `SKIP_RDP=1`：`ss` 看到 3389 有 established 会话时不熄屏
    （RDP 输入走 libei，不产生 `/dev/input` 事件）；
  - `status` 显示输入活动秒数/监听进程，`restore` 可手动救回。
- `gemini-idle-dim.service` 增加 `ExecStop=... restore`。
- 清单：`docs/BUILD-MANIFEST-CN.md` 增加 `cmd gemini-input-activity`，
  人读表把 idle-dim 判据从 `IdleHint` 改成真实输入，`make manifest-check` 通过。

### 实测（B）

临时 `IDLE_SECS=5 / POLL=2` 跑一个新实例（不改系统配置）：

```
after8s=0            state=dimmed 1023   # 5 s 后确实熄屏
注入按键 a
afterkey=1023        state=awake 0       # 立即恢复
systemctl stop       → after_stop_bright=1023 state=awake 0  # ExecStop 也会恢复
```

恢复系统配置 `IDLE_SECS=300 / POLL=15` 后重启服务，`status` 显示
“输入监听 : 运行中”、背光 1023。A/B 两台都已部署同一份脚本（A 的
`gemini-idle-dim`/`gemini-input-activity` md5 分别为
`c1998d3002737a4ccc92863b721336ce` / `cb3b1d2d6811b0909f70a573921e68a3`）。

### 教训

- **不要用 logind `IdleHint` 判断这台机器的用户活动**：keyd + TouchpadEmulator
  的 grab 组合下它不可靠；以后任何“空闲/熄屏/锁屏”逻辑都应读 evdev 或
  KWin 的真实输入。
- 屏幕黑但 SSH 通时，先看 `brightness` 和 `IdleHint`，再截一张图：
  - `brightness=0` + `dpms=On` + 截图有几万色 = 软熄屏/背光，不是 DSI/合成器；
  - `brightness=1023` + 截图正常但仍黑 = 会话空白/DSI（见 0103、`gemini-display-wake`）。
- 停服务/重启的清理路径必须显式恢复背光（`trap` + `ExecStop`），否则
  “修一个 bug 顺手制造一个黑屏”。

## 41. 2026-11-15 18:xx 当前剩余优化/移植清单（A/B 复核）

### 41.1 当前快照（A 机，192.168.88.137）

```
systemd-analyze: 1.714s kernel + 11.654s userspace = 13.369s
multi-user.target 11.648s；systemctl --failed = 0
blame 前几项：gemini-cpufreq 5.62s、dev-mmcblk0p29 2.51s、
             gemini-battery-profile 1.91s、systemd-udev-trigger 1.62s、
             user@1001 1.59s、gemini-config-apply 1.45s
内存：已用 1638 MB / 可用 2049 MB（zram + 4G swapfile）
online=0-9；wlan0 5 GHz 已关联；/dev/video0..3、/dev/radio0、/dev/gnss0 都在
VDEC 已 442 MHz、VA-API 1080p 77 fps（后台去瓦片，见 §36.3）
```

A/B 都还是 KDE 镜像；`gemini-audit` 旧版把 camera/GNSS/FM 一律列成
`[missing]`，是 2026-11-08 之前写死的文本，已在本轮改成按设备/节点动态判断。

### 41.2 按优先级

| 优先级 | 项 | 现状 / 证据 | 下一步 | 风险 |
| --- | --- | --- | --- | --- |
| **P0** | **SPM `mem` 深睡 / cpuidle** | **0107/0110/0112 已闭环，开盖唤醒已验证**：`mem` 进入/唤醒正常，A72/CCI/DVFSP 不再 fault；醒后 `allow_reclaim` 重新 claim CONNSYS，WiFi/BT 恢复、无需重启；B 实测 25 s deep 在第 22 s 被开盖 EINT 唤醒（`raw=0x40`，早于 PCM timer）。`gemini-config` 已加 **合盖 SPM 深睡（实验）** `liddeep`，默认关。 | 仍不是默认合盖：深睡要卸载 CONNSYS，醒后重新下载 WLAN 固件；打开开关前必须干净启动、A72 online、logind 已 ignore lid；失败只能长按。 | 中高：入口/lid 已验证，无人值守策略仍需把关 |
| **P0** | **WiFi HIF / 唤醒后关联** | **已修（0109，B 实测）**：suspend 前等 scan/join 收尾（扫描自然结束、join 取消），bss_parse 信任 beacon 的 DS/HT 信道；连着 5G 时 scan+suspend 25 s，WiFi IP 不变、0 frame rejected、74 BSS。**2026-11-19 补**：新增“数据面”判据 —— CONSYS 在 BTIF 侧 fence 后，netdev/IP/关联/NM connected 全都在但一个包都发不出去，旧的“有 IPv4 就算好”判据让看门狗和恢复脚本都不动手（实测 20 分钟无人救）。现在 `gemini-wifi-recover --check`（ARP 探测默认网关，探针发出去却没回包=死）与 `gemini-wifi-watch` 都用它；同时**禁止再往 debugfs `hif_fault` 注射故障**（会把驱动打成 terminal -108，必须重启） | 继续观察 HIF `-110/-125`；上层重连策略可再优化 | 已落地（两台已部署脚本，随下次镜像进 overlay） |
| P1 | **GNSS 定位解算** | DSP 由内核从 `gnss_dsp_6797.bin` 引导，`/dev/gnss0` 每秒有测量帧；`gemini-gnss-nmea` → GeoClue 链路已通；但**没有定位** | 户外强信号抓 5–10 min，标定 `0xFE29` 字段；用 0xFE2A/2B（GPS）、3A/3B（GLONASS）、4A/4B（北斗）星历 + 伪距 + 最小二乘；室内只有 1–2 星，无法定位 | 中：纯用户态/算法，但需要一次开阔天空数据 |
| P1 | **摄像头 ISP / 后摄** | **subdev + 格式协商已通（0113）**：`/dev/v4l-subdev1` 的 hi556 控件可用，1296×972/2592×1944、flip 后 `MBRA` 可流；`/dev/video3` 抓帧正常；**无 ISP/3A**，后摄 i2c2 0x28 无 ACK（无模块） | 写 seninf/ISP 或移植 vendor cam；后摄拿到实物确认 chip id 再改 compatible | 大：需要 CSI/ISP 框架或 vendor cam |
| P1 | **蜂窝基带 / 电话短信** | 树里没有 CCCI，`modem@10014000` 只是观察节点；无 RIL/HAL | 移植 CCCI + modem 管理 + RIL；属独立大项目 | 极大 |
| P1 | **BLE 配对/连接** | 蓝牙适配器正常，BLE 扫描能发现设备；固件拒绝 LE event mask 高位，驱动按 4.0 LE 降级 | 用真实 BLE 设备测配对/连接；检查 `btmgmt`/`hcitool` 与固件 command complete；必要时在驱动里补 4.0 事件掩码 | 小–中 |
| P1 | **WiFi power save** | `iw dev wlan0 get power_save` 返回 `-95`；驱动没有 `set_power_save`/`cfg80211` op | 实现 `set_power_save` 或确认固件 802.11 PS 不支持；这会直接影响合盖/待机功耗 | 中：改 WiFi 驱动，需实测吞吐/延迟 |
| P1 | **MUSB 全速设备经 hub** | 直插右口正常；经 hub 的 12 Mbps 设备在地址 0 `GET_DESCRIPTOR` 就 `-71 EPROTO`，`musb` PIO+split 没发上总线 | 修 `musb_host.c` 的 split/PIO（或换 USB 1.1 hub 绕过）；短期直插 | 中：USB 调试通道相关，别在只有一条路时盲改 |
| P1 | **X11 会话** | Xorg 在 `mtk_dsi_host_transfer()` 的 DSI generic write 里卡住（CRTC 重编程后不返回），只能 Wayland | 要支持 X11 得改 mtk-drm 的 DSI 命令路径；当前不做 | 高 |
| P1 | **键盘行中断 / 扫描开销** | 0049 已把轮询从固定 20 ms 改成空闲 100 ms（i2c ~2900/s → 630–950/s）；EINT10 行中断模式有 `pinctrl-aw9523` regmap 竞态幽灵键 | 想再降一个数量级得改成“整字节读行线”并让 aw9523 的地址/数据两段成为 adapter 级原子事务；否则保持轮询 | 中高：改输入驱动，需真人按键验收 |
| P2 | ~~**FM 九个频点**~~ | ✅ **已解决（2026-11-18）**：`mt6797_fm_spi_hop()` 实现 64 MHz 公共 SPI 时钟切换，九个频点全部调通（信号与普通频点同量级） | — | 低 |
| P2 | ~~VDEC 500 MHz / 零拷贝~~ | **已结案（2026-11-18 实测）**：500 MHz 解码即整机挂死（无 MMDVFS），442 MHz = 78-84 fps 是天花板；MT6797 无硬件去瓦片、m2m 串行 | 保持 442，已加护栏 | ✅ |
| P2 | **开机 13.4 s 再优化** | 见 41.1 blame；`dev-mmcblk0p29` 2.5 s + udev-trigger 1.6 s 是 30 个分区冷插拔；startplasma→KWin 仍有 ~4 s；面板 systemtray 第一帧 8–12 s | 可把 `gemini-cpufreq`/`gemini-config-apply`/`gemini-gpu-freq` 移到 graphical.target 后（省 4–5 s，但桌面头一秒用默认频率）；分区/udev 收益小、风险高 | 低 |
| P2 | **内存** | A 当前已用 1638/2049 MB（约 44%，比历史 34% 高，含测试/服务）；stock KDE 稳定态约 1.25–1.3 GB；plasmashell 仍有 ~32 MB/h 缓慢增长 | 已做 CJK 裁剪、mem-tune、门户/托盘取舍；再往下只能砍 xdg portals/systemtray 或换轻 shell（需用户点头）；可加 plasmashell 定期重启守卫 | 低 |
| P2 | **NextKDE 专项** | 见 `docs/TODO-CN.md`：quickshell 空闲 ~4.8%、音频栈 ~3.4%、sugov ~3.5%、shell 定时器；仅 NextKDE 镜像相关 | 若继续维护 NextKDE：逐定时器 A/B，控制中心/glass/window-bridge 三个上游补丁 | 低（默认 KDE 不受影响） |
| P2 | **上游化** | `patches/kernel/` 111 个补丁文件（编号到 0113）；README 旧写 39 个已过时 | 先把 VDEC/SPM/键盘/电源等整理成可上游的独立系列；NextKDE 三个补丁先提 issue | 长期 |

### 41.3 明确不追 / 已有结论

- **DPMS 关屏**：mtk-drm 面板不响应，改用 `gemini-idle-dim` 只关背光（§40）。
- **vendor PSCI cpuidle `0x0010000`**：没有 SPM 程序会挂死，不再直接试。
- **MUSB 全速经 hub**：短期直插；不阻塞日常。
- **X11**：Wayland-only，改 DSI 收益低风险高。
- **500 MHz VDEC / 零拷贝**：当前收益/风险不划算，保留 442 MHz。
- **键盘中断模式**：幽灵键根因在 aw9523 regmap 与扫描的 i2c 事务，当前自适应轮询已够用。

### 41.4 建议动手顺序

1. **WiFi HIF/唤醒关联**（不需要刷机、影响日常联网，先在 B 上做代码级修复和长测）。
2. **SPM `mem` 的醒后 CONNSYS/EMI-MPU 重新初始化**（入口已通；聚焦“醒后不重启恢复 WiFi/BT/GNSS”，不要重复无物理接触的进入测试）。
3. **GNSS 户外抓包/解算**（一次强信号数据就能推进，和内核无关）。
4. **摄像头 subdev / 后摄确认**、**BLE 配对**、**WiFi PS** 这些单点功能。
5. **蜂窝 CCCI** 作为独立大项目，不混在以上优化里。
6. 最后才是开机/内存/NextKDE 的 P2 polish。

## 42. 2026-11-16：`gemini-audio` 改成一次 alsactl + 两个 python 小工具换成 C（A 实测）

用户问"这些工具是什么语言写的、要不要用 C 重写"。盘点（设备侧 `/usr/local/bin` 共 70 个
`gemini-*`：63 个 shell 7518 行 + 9 个 python 3152 行，另有 4 个 C 程序）并实测后的结论是
**绝大多数不该动**——它们合计不到单核 0.5%，真正的 CPU 在 plasmashell/kwin/sugov 和已经
修过的键盘 i2c 上。只做两处"性价比明确"的：

### 42.1 基线数据（A 机，eco 频率档，所以偏保守）

| 操作 | 成本 |
| --- | --- |
| `fork`+`exec` 一个 `/bin/true` | **7.8 ms** |
| `sh -c true` / `bash -c true` | 24 / 21 ms |
| `cat` 一个 sysfs 文件 | 25 ms（其中 ~2 ms 是内核侧读） |
| `amixer` 一次 | 18 ms |
| `python3 -c pass`（解释器启动） | **103 ms** |

常驻守护实测（60 s 窗口，systemd `CPUUsageNSec`）：charge-guard 2 ms/60 s、
lid-power（`gemini-lid-watch` python）1 ms、gnss-nmea 1 ms、idle-dim 12 ms —— 全部 **<0.05% 单核**。
所以"为了省 CPU 把 shell 全换成 C"是没有意义的；收益在**调用延迟**和**每次触发的一串 fork**。

### 42.2 `gemini-audio`：路由改成一次 `alsactl restore -f`（不动 C）

原来一次路由 20+ 个 `amixer`（18 ms/个）。改成预生成的最小 state 文件
`/etc/gemini/audio/route-*.state`（**只含本脚本负责的 7-9 个控件**，整卡恢复会冲掉
用户/PipeWire 调过的 Lineout/PGA 音量——实测 `Lineout=8,8` 在路由前后保持不变）：

| 命令 | 之前 | 之后 |
| --- | --- | --- |
| `speaker` | 165-174 ms | **47-52 ms** |
| `auto`（含读耳机插孔） | 196 ms | **82-96 ms** |
| `status`（一次 `amixer contents` + awk） | 778 ms | **70-73 ms** |

- state 文件由 `tools/gen-audio-route-states.py` 从 `alsactl store` 快照裁剪生成
  （换内核/控件后重跑，`--check` 可只校验）。`et/gemini/audio/*.state` 已登记进清单的 `cfg`。
- ⚠️ `alsactl restore` 在这台机器上**退出码不可信**：btcvsd 假声卡没有 state 时返回 99，
  文件里缺控件（旧内核没有 `Antenna Mode`/`Speaker Override`）也是 99，但其余控件照样生效。
  所以脚本忽略退出码，自检用新增的 `gemini-audio verify [auto|speaker|headphone]`
  （读回 9 个控件逐项比对，实测三种模式全 ✓）；state 文件缺失时退回逐条 `amixer`（慢但不会没声音）。
- `gemini-audio-jack` 仍然只是 `alsactl monitor | while read` + 一次 `gemini-audio auto`，
  插拔响应从 ~200 ms 降到 ~90 ms。

### 42.3 `gemini-lid-state` / `gemini-input-activity`：python → C

两个都是"读一个 ioctl / select 一组 fd"，却要付 103 ms 的解释器启动；而它们被
`gemini-lid-power` 的救生定时器和 `gemini-idle-dim` 的判定路径**同步**调用。源码在
`tools/device/`，构建时用镜像里的 gcc 编（`-O2 -s`，qemu 下失败重试 3 次，失败只告警）。

| | python | C |
| --- | --- | --- |
| `gemini-lid-state -q`（含 fork） | 161 ms | **27 ms**（其中 6 ms 是 fork/exec 基线，~2 ms/个是 sysfs `capabilities/sw` 读取） |
| `python3 -c pass` 基线 | 103 ms | — |
| `--watch` 常驻 RSS | 13.6 MB | **1.4 MB** |
| `--watch` 60 s CPU | 70 ms | **30 ms** |

行为逐项对照过（输出字符串、`-q`、`GEMINI_LID_STATE_FAKE`、退出码 0/1/2/3、
只统计 `EV_KEY/EV_REL/EV_ABS`、FIFO 写入节流 5 次/秒、热插拔重扫）：
在 A 机上用 `tools/keymap-inject.py`（uinput 虚拟键盘）实测——watch 模式注入按键后 FIFO
收到 `x\n`；wait 模式注入后 `exit 0`；**watcher 运行期间才创建的 uinput 设备**的事件也能收到；
`gemini-idle-dim` 重启后日志正常（`输入监听已启动`、`有活动：背光恢复为 613`）。

### 42.4 不做的（记下原因，别再重复评估）

- `gemini-config`（1044 行 whiptail TUI，310 处外部命令）：只在用户敲的时候跑，C 重写 = 自己写 TUI，
  收益 0.8 s → 0.02 s，纯亏。
- 两个托盘（GTK3 + StatusNotifier，事件驱动，真实开销已为 0%）、`gemini-camera`、`gemini-radio`：
  换成 C 要重写 GTK 界面，无收益。
- 周期性 timer（usb-addr 20 s / wifi-watch 90 s / bestap 5 min）合计 **0.3-0.4% 单核**：
  真要再省就把它们并成一个 netlink 常驻守护，属"待机功耗再压一个量级"时的活，不在本轮。
- 宿主机 `tools/*.py`（逆向/构建脚本）：与设备运行无关。

### 42.5 构建接线与判据

- `scripts/rootfs/build.sh` 阶段 7 把 `/tools/device` 拷进 chroot 后编译；REUSE 守卫里加了
  两个二进制，源文件比二进制新时重编（和 FM 工具同一套规则）。
- 清单新增机器可读类别 **`cbuild <命令> <tools/ 下源码>`**（这类命令 overlay 里没有文件，
  不能登记成 `cmd`，但必须在 `make manifest-check-rootfs` 里被验证）：
  `tools/check-manifest.sh` 现在双向核 —— 源码存在、`tools/device/*.c` 都登记了、
  且镜像里 `-x /usr/local/bin/<命令>`。已用假文件/假路径各自测一次能报错。
- 验收（A 机）：`make rootfs-kde REUSE=1 ROOTFS_REUSE_FORCE=1`（6m25s）→ 镜像里两个二进制是
  aarch64 ELF、`/etc/gemini/audio/*.state` 六个都在、`make manifest-check[-rootfs]` 都一致；
  装到设备后 `gemini-lid-state` 输出与 python 版逐字节相同、`gemini-audio verify` rc=0、
  `speaker-test -D hw:0,0` 正常出声。
- 验收（B 机 2026-11-16 12:3x，同一套文件 scp 上去，未刷机）：`gemini-lid-state` / `-q` /
  `GEMINI_LID_STATE_FAKE` 与 A 一致；`gemini-input-activity 1` rc=1、非法参数 rc=2；
  `gemini-audio speaker/auto/status` = 57/85/78 ms、`verify` 9 项全 ✓、`speaker-test` 出声、
  `Lineout` 仍是用户自己的 `8,8`；`gemini-idle-dim` 重启后换成 C watcher（RSS 1400 KB、
  起始 30 ms CPU），**注入 KEY_A 后 `/run/gemini-idle-dim.last` 从旧值跳到当前时间**
  （空转 6 s 时不变），`gemini-audio-jack` 用户单元重启后 active。
- ⚠️ **计时坑：`runuser -u gemini -- <cmd>` 本身要 75-82 ms**（PAM/session 开销）。
  最初在 B 上看到 "alsactl restore 92 ms / amixer 86 ms" 就是被它撑起来的；在同一个
  `runuser -u gemini -- sh -c '...循环 20 次...'` 里量出来是 **20 ms / 18 ms（与 root 一致）**，
  `/bin/true` 5 ms。以后测"以普通用户身份跑某命令"的耗时，必须把 `runuser` 排除在计时之外。

## 43. 2026-11-16 晚：ixoo 第二批移植做完后剩下的清单

这一节是 §41 的接续：§41 列的三档（A 高价值 / B 低成本 / C 不要做）里，
**A 类 4 项、B 类 8 项已经全部落地**（详见 `docs/PROGRESS-CN.md` 同日那一节）。
下面只剩真正没做的。

### 43.0 2026-11-19 状态更新（本节原始文字保留作历史，看这张表即可）

| 编号 | 项 | 现状 |
| --- | --- | --- |
| 43.1-1 | 键盘行中断真人验证 | ✅ 2026-11-16 用户实敲确认（打字/同行双键/Fn 正常） |
| 43.1-2 | 两块电芯都该换 | ⛔ **仍然待办（硬件）**：满载 3 s 从 4.2 V 掉到 3.1-3.3 V 硬断电 |
| 43.1-3 | 能量模型系数标定 | ⛔ 待办：必须**拔掉 USB** 才能量到电流 |
| 43.2-4 | GNSS 定位 | ⛔ 待办：只差户外 5-10 分钟强信号抓包标定 `0xFE29` |
| 43.2-5 | 摄像头 ISP/后摄 | ⛔ 待办：无 ISP；后摄口无模块（硬件） |
| 43.2-6 | 蜂窝 CCCI/modem | ✅ 2026-11-19 冷启动跑通：调制解调器启动、CCCI/AT 可用、IMEI 可读（`gemini-md1`，默认关，就差插 SIM） |
| 43.2-7 | BLE 配对 | ✅ 结案＝固件限制（`LE Set Event Mask` 恒 0x0d），见本节 |
| 43.2-8 | WiFi power_save | ✅ 2026-11-17 已实现（`.set_power_mgmt`，默认 fast 档省 ~27%） |
| 43.2-9 | MUSB 全速经 hub | ✅ 结案＝主控做不了 split（ftrace 实证）；改为干净 `-ENOTSUPP`，全速设备直插 |
| 43.2-10 | X11 会话 | ✅ 结案＝不做（OVL 不能转 90°），X11 程序走 Xwayland |
| 43.2-11 | A72 PMU | ✅ 已修（`armv8_cortex_a72` 在 `event_source/devices` 里） |
| 43.3-14 | 开机再挤 4-5 s | ✅ 2026-11-19 晚拿下 3.4 s；2026-11-25 在 7.3.6 上稳态 **B 12.0 s**（`2.15 kernel + 9.85 userspace`），剩余是 udev 33 分区 2.6 s、KWin DRM 3.2 s、plasmashell QML 5.5 s |
| 43.3-18 | 开机 `ldconfig` 白扫 3.4 s | ⚠️ **11-19 那次没真生效**：`ConditionNeedsUpdate=\|/etc` 是"触发条件"，7.3.6 上仍跑 3.5 s。2026-11-25 改成 `ExecStart=` + `ExecStart=/bin/true`，见 §47.3 |
| 43.3-19 | release 内核变体进镜像 | ✅ 2026-11-19 已接进 `build.sh`（debug + `-rel` 两套模块共存），两台刷 `-rel`，见 §45.2 |
| 43.3-20 | 大卡 FAT32 写目录失败 | ✅ 2026-11-19 复测**不复现**（B 59.7 GB 卡：5000 目录项 + 1 GiB 读写 0 错误），新增 `gemini-tfcard selftest`，见 §45.5 |
| 43.3-21 | 上游化（能回馈上游的 6 个补丁） | ✅ 2026-11-19 第二轮：`patches/upstream/`，checkpatch 0 errors、am 到干净 v7.3.5 无 fuzz，见 §46 A1 |
| 43.3-22 | 开机 `systemd-udev-settle` 1.2 s | ✅ `gemini-firstboot-resize` 不再拉它；实测 inactive，稳态启动 10.78 s，见 §46 A2 |
| 43.3-23 | 三个 Python 常驻守护改 C | ✅ PSS 7.9/7.3/10.2 MB → 137/119/116 kB（省 24.7 MB） |
| 43.3-24 | 两个 Python 托盘合并 | ✅ 2026-11-25：`gemini-tray` 一个解释器跑 FM+GNSS，88 MB → 39 MB，见 §47.4 |
| 43.3-25 | `gemini-sd-speed` 每次开机重测 128 MiB | ✅ 2026-11-25：同卡同档位用上次结论（rebind 仍保留），见 §47.1 |
| 43.3-26 | `gemini-cpufreq` 等 A72 policy 5.6 s | ✅ 2026-11-25：A53 立刻应用 + `systemd-run` 补 A72（本来就不在关键链上），见 §47.2 |
| 43.3-27 | 系统监视器磁盘"已用 0 B" | ✅ 2026-11-25：udev 规则把 `LABEL=GEMINIROOT` 从 `UDISKS_IGNORE` 里豁免，见 §47.5 |
| 43.3-28 | `-mtune=cortex-a72` 值不值得 | ✅ 2026-11-25 实测**不值**：A53 上 memcpy −57%、fmac −43%（`+crc+crypto` 则是 CRC 3.6×），见 §47.6 |
| 43.3-15 | plasmashell 内存增长 | ✅ 复测无泄漏（10 分钟 +152 kB，属事件驱动），见 `docs/PROGRESS-CN.md` |
| 43.3-16 | NextKDE 3-5% 单核 | ⛔ 仅在用 NextKDE 时才值得做 |
| 43.3-17 | 上游化补丁 | ⛔ 待办（纯体力活，`patches/kernel-7.3.5/` 已按上游风格整理） |


### 43.1 P0（影响日常使用/数据安全）

1. **键盘行中断的真人按键验证**（唯一没验的一项）
   - 已确认：`row interrupt mode`、8 条行 IRQ 注册、i2c 空闲 0 次/10 s、
     Caps Lock 的 EV_LED 可达。**没有人真的按过键**（新锁 + held-poll 的组合）。
   - 要测：普通字母、Shift+Z（同行）、Ctrl+Alt（同行）、Fn 组合、按住不放、
     快速连打、合盖锁键盘后开盖。
   - 出事回退（不用刷机）：`echo 20 > /sys/module/matrix_keypad/parameters/poll_override`
     → `echo keyboard-matrix > /sys/bus/platform/drivers/matrix-keypad/{unbind,bind}`。
2. **两块电池都该换了**
   - 实测（A、B 都一样）：6 个满载线程 3 秒内从满电 4.2-4.3 V 掉到 3.58 V 以下直接断电，
     无 panic、无日志。3 线程也会掉。
   - 现在的 `battery-headroom` 是"带病运行"的护栏：满电就把 A72 压到 1.1-1.4 GHz。
     换新电芯后把 `/etc/modprobe.d/50-mt6351-fuel-gauge.conf` 的 `headroom_uv` 改回
     `3100000`、`factory-internal-resistance-micro-ohms` 改回真实值（约 100-150 mΩ），
     并把 `rise_step_ua`/`reserve_ua` 调回默认，就能恢复满频。
3. **`energy model` 的两个系数是估计值**（A53 240 / A72 490 uW/MHz/V²）。
   要标定：固定单核频率 + 已知负载，用 `gemini-fg-log` 的库仑计电流反推
   `C = P / (V²·f)`。标定前 `battery-headroom` 的"最坏情况电流"可能有 30-50% 偏差
   （leak_pct 30% + reserve 700 mA 就是给这个留的余量）。

### 43.2 P1（功能缺口，按用户价值排序）

4. **GNSS 定位**：内核已经从固件引导 DSP、每秒有测量帧、GeoClue 链路通，但
   `0xFE29` 的卫星号字段还没标定（记录里全是 2/37，而东莞当时可见的是 16/26/31…）。
   只差一次**户外强信号 5-10 分钟抓包**（`GEMINI_GNSS_RAW=1` + `tools/gnss-analyze.py`）。
5. **摄像头 ISP/后摄**：前摄能出 2592×1944 彩色（Malvar 去马赛克 + 灰世界白平衡），
   但没有 ISP（LSC/3A/降噪），后摄口 `i2c2 0x28` 无 ACK（该口没模块）。
   **2026-11-19 ✅ 画质问题也修好了**（同一天下午）：用户指出"镜头没被挡、是颜色处理错了"，
   查出三处：① 去马赛克核系数写反（绿插值的 ±1/±2 符号颠倒）→ 亮度按行奇偶交替、满屏细条纹；
   ② OB 台阶 64 没扣 → 灰世界增益系统性偏低 → 偏绿；③ 自动曝光看的是 8bit 拉伸后的均值 →
   永远停在最暗档。修完通道均值 183.7/182.7/182.2（偏色 0.8%），详见 `docs/PROGRESS-CN.md`。
   **2026-11-19 ✅ 已落地（补丁 0036）**：SP5509 支持已移植并真机验证 ——
   `analogue_gain` 0/120/240 → 寄存器回读 0x0000/0x0078/0x00f0（以前恒 0）、
   帧亮度 70.3/119.5/173.7；`exposure` 4/100/516 → 亮度 65.6/87.0/164.7；
   新增 1296×972@220MHz（20 fps）与 640×480@110MHz（**108 fps**）两个模式；
   `gemini-camera` 的自动曝光改成"先曝光、到限再动增益"。`docs/PROGRESS-CN.md` 同日那节有表。
   （原始记录）前摄是 SP5509 模块，但驱动用的是 Hi-556 寄存器表
   （`grep -c SP5509 hi556.c` = 0），所以 `analogue_gain` 读回恒 0、曝光缺组保持锁存。
   上游 `codex/mt6797-seninf-mainline` 有整套 SP5509 支持（寄存器表/组保持写/
   1296×972@220MHz 与 640×480 高帧率模式），抄法见 `docs/GEORGEWHEWELL-BRANCHES-CN.md` §1.1。
6. **蜂窝 CCCI/modem** → **2026-11-19 ✅ A 机跑通**（详见 `docs/PROGRESS-CN.md` 同日那节，
   以及 `docs/GEORGEWHEWELL-BRANCHES-CN.md` §1.2）：闸门是用户态注册 MD1 文件系统权威
   （`tools/device/md1-fs-register.py`），Z/X/Y = `<nvdata|protect1|protect2>/md`；
   注册后内核写 MPU/PMIC/SPM/WDT 并释放 boot vector，CCCI 绑定、`/dev/wwan0at0` 出现，
   `ATI` 回 `MOLY.LR11.W1630.MD.MP.V105.8`、`AT+CGSN` 回 IMEI、`AT+CFUN=1` 可开射频。
   默认关（`gemini-config` 硬件组「蜂窝网络」），命令 `gemini-md1 status|on|at|off`，
   开机由 `gemini-md1.service` 在 `/etc/gemini/cell-on` 存在时自动冷启动（约 6 s）。
   **剩余**：插 SIM 卡（`AT+CPIN?` → READY）、ModemManager/拨号栈、RF 校准实测。

6b. （历史记录）**蜂窝 CCCI/modem** → **2026-11-19 更正**：驱动其实早就在树里
   （`drivers/net/wwan/mediatek/mtk_mt6797_ccci.c` 2656 行 + `mt6797/{cldma,md1}.c` +
   `drivers/soc/mediatek/mt6797-md1-*` 41 个文件），DTS 的 `modem@10014000` 也是
   `status = "okay"`；**只是 `CONFIG_MTK_MT6797_CCCI` 没打开**、并受只读模块参数门控。
   **2026-11-19 ✅ 开关已进 gemini-config**：硬件组「蜂窝网络」（`cell`，**默认关**），
   后端 `gemini-cell status|off|on|rails`；实测 `VMODEM`/`VMD1` 恒为 disabled、已绑定设备 0。
   关 = 解绑 + modprobe 黑名单；开 = 只解除屏蔽（仍然不会起来）。
   **2026-11-19 实测更正**：config 本来就是开的、LK 交接也验证通过
   （`verified LK hand-off ... header=v5 platform=MT6797_S00`、
   `LK MD1 load evidence: image-loaded=1`），但卡在
   `mt6797-md1-fs-provider`（"scoped read-only MD1 filesystem authority"）——
   该文件**不在 Makefile 里**、且即使编进去也需要用户态把 Z 镜像 seal 进 misc 设备
   `/dev/mt6797-md1-fs-provider`（上游同样没提供这个工具）。属刻意留的 staging 闸门，
   激活等于真机跑一次调制解调器冷启动，无人值守不做。详见 `docs/PROGRESS-CN.md` 同日那节。
7. **BLE 配对** → 2026-11-18 实测：**扫描 ✅、LE 链路 ✅、配对 ❌**。
   btmon 抓包显示 A→B 的 `LE Create Connection` → `LE Connection Complete Success`
   （handle 512）→ `ATT Exchange MTU 517` → `LE Read Remote Features` 全成功；
   但一配对内核就报 `unexpected SMP command 0x0b`（LE SC 公钥在状态机意料之外），
   链路随即被拆，`LE.Paired/Connected` 恒为 no；两边关掉 SC 再配也起不来。
   外设角色在固件里残缺（B 侧）：`LE Set Advertising Parameters → -22`、
   `LE Set Scan Enable → -110`，BlueZ 注册不上 advertising 实例。
   代码线索：`hci_mt6797.c` 的 `HCI_QUIRK_BROKEN_LE_FEATURES` 在
   `hci_sync.c:~4604` 让内核**根本不发 LE Set Event Mask**（用固件默认值），
   `hci_event.c:~1242` 又把 `le_features` 清到只剩 `HCI_LE_ENCRYPTION`。
   **2026-11-19 结案（固件限制）**：用 `btmgmt hci-cmd 0x2001` 直发
   `LE Set Event Mask`，`1f00…`（4.0 基础）/`9f01…`（+SC 事件）/全 1/单 bit/全 0
   **全部回 0x0d Invalid Parameters**；同环境对照 `Write LE Host Supported (0x0c56)`
   和 `Reset (0x0c03)` 都是 0x00，`LE Read Buffer Size` 正常 ⇒ 参数传递没问题，
   是固件拒绝这条命令。所以内核"不发 LE Set Event Mask、保留 HCI_Reset 默认掩码"
   是唯一可行做法；SC 事件若不在默认掩码里，SMP 必然错位（`unexpected SMP 0x0b`）。
   加上 `LE Set Advertising Parameters` 固件直接 -22（外设角色不可用），
   **BLE 配对在软件层无法修复**。替代：经典蓝牙（BR/EDR）HID/A2DP 正常，
   用经典蓝牙键鼠/耳机。详见 `docs/PROGRESS-CN.md` 同日那节。
8. **WiFi power_save**：驱动没有 `.set_power_save`，`iw dev wlan0 set power_save on`
   报 `-95`。要么补 cfg80211 op，要么维持现状（合盖已不再断 WiFi）。
9. **MUSB 全速设备经 hub** → 2026-11-18 代码层已定位、**卡在硬件**（A 的右侧口
   当时什么都没插，`lsusb -t` 只有根 hub）。事实：hub 地址/端口寄存器**是**会写的
   （`musb_host.c:553-556` RX、`772-775` TX，仅在 `musb->is_multipoint`），但
   `uses_pio_for_control = 1`（控制传输全 PIO，PIO+split 是经典弱区），且 TX 处仓库自带一句
   `/* FIXME if !epnum, do the same for RX ... */` —— ep0 的 RX hub 寄存器可能不新鲜，
   而“地址 0 的 GET_DESCRIPTOR”正好是控制-IN。三个候选实验：
   (a) `uses_pio_for_control = 0`；(b) TX 路径对 `epnum==0` 补写
   `rxfunaddr/rxhubaddr/rxhubport`；(c) usbmon 确认 URB 是否真上总线（`S` 列=1）。
   `musb_hdrc` 是**内置**，每个实验都要刷 boot.img（约 3-4 min）。
   硬件插上后先跑 `tools/device/usb-hub-diag.sh watch 30` 定性。
10. ~~**X11 会话**~~ → **2026-11-18 结案：不做**（不可行，也不需要）。
    实测：装了 xorg-server 后**不旋转完全正常**（Xorg 起、xrandr 答、libinput/keyd 全绑），
    但 `xrandr --rotate left` 必挂：`mtk_ovl_supported_rotations()` 只有
    `ROTATE_0|180|REFLECT_X|REFLECT_Y`（**OVL 不能转 90°**），于是 Xorg 只能换旋转 mode
    → DSI 重新初始化 → `INTSTA` 的 BUSY 清不掉、每条 DCS 都超时，只有重启能救
    （0103 的 PHY 复位也救不了这一种）。面板是竖屏、必须转 90° ⇒ X11 全屏会话没有意义。
    **X11 程序不需要它**：镜像自带 `xorg-xwayland`，Plasma 会话里
    `DISPLAY=:0` 是 KWin 的 rootless Xwayland，实测 `xeyes` 窗口正常映射。
    详见 `docs/PROGRESS-CN.md` 2026-11-18 深夜那一节。
11. **A72 硬件 PMU**：`pmu-a72` 标 disabled（probe 时核还离线），perf 只有 A53 簇。

### 43.3 P2（性能/省电余量，收益递减）

12. ~~FM 九个频点~~（2026-11-18 已解决，见上文 P2 行）。
13. ~~VDEC 500 MHz~~：实测 500 MHz 解码即挂死（缺 MMDVFS），442 MHz（1080p 78-84 fps）就是天花板，已加 `MVDEC_SAFE_MAX_MHZ` 护栏。
14. 开机：**11.3 s → 10.97/11.63 s（2026-11-19 已拿下 `ldconfig` 的 3.4 s，见 §45.3）**。
    原来"把 `gemini-cpufreq` 等挪到 `graphical.target` 之后"的设想**已作废**：它们本来就不在
    关键链上（`gemini-cpufreq` 由 timer 在 A72 上线后才跑，`Type=exec` 已改）。
    剩下三个真瓶颈：NetworkManager ≈8.7 s（`Type=dbus`，堵 `multi-user.target`）、
    `systemd-udev-trigger` 33 个分区的 blkid ~1.1 s（砍了会丢模块自动加载，不做）、
    `gemini-firstboot-resize` 仍会拉 `systemd-udev-settle`（journal 明确让改它，`50-only-firstboot.conf`
    的条件挡不住 —— 修它大概还能省 1.2 s，**未做**）。
15. 内存：plasmashell **复测无泄漏**（10 分钟 +152 kB，§43.0-15）；稳定态 ~1.28 GB。
    还想再降只能砍 systemtray（丢音量/网络/电池/亮度/GNSS 图标，需用户点头）或把 5 个
    Python 托盘/守卫（约 124 MB）改 C。
16. NextKDE 专属：定时器/音频栈/sugov 的 3-5% 单核。
17. **上游化**：这一批里有几个是可以回馈的（`battery-headroom` 的 DT 内阻语义、
    `matrix_keypad` 的 held-poll、aw9523 的锁顺序）。要回馈就先在
    `patches/kernel-7.3.5/` 里按上游风格重整。
18. **cpu|SODI 深睡（等 ixoo 先跑通再照抄）** —— 见 §43.6。

### 43.6 挂起项：等 `ixoo` 把 cpuidle / SODI 调通再照抄（2026-11-19 定）

**决定**：不自己调，等上游跑通再搬。理由与证据写在 `docs/IXOO-REFERENCE-CN.md` §7
（28 个提交全是调试旋钮；D5r 跑 88 个周期仍挂死、CPU0 当场冻住、无 Oops 只能看门狗复位；
他们自己的结论是“这颗固件没有 WFI 以下的每核状态”）。

**已经拿到的部分（不要重做）**：SPM `mem` 挂起已经落地 —— 补丁 0107/0110/0111/0112 +
`gemini-deep-suspend` + `mt6797-spm-sleep.ko`，B 实测 42 mA（s2idle 73 mA）；
默认合盖仍是 s2idle（深睡要卸整个 CONNSYS），`gemini-config` 里有「合盖 SPM 深睡（实验）」开关。

**重新评估的触发条件**（任一即可）：

1. 他们的 **D5n**（两状态、无资源事件）或 **S2**（suspend 里关 CPU0）跑出**至少一整晚不挂**的记录；
2. 他们给出一个**可用的状态定义**（DT `idle-states` 条目 / `cpuidle-psci` 能注册的 state id），
   而不只是又一组调试开关；
3. 他们把 `mt6797-spm-sleep.c` 的“可选”分支收敛成主线风格（无 `D4_*` 环境变量、无 rc 注入）。

**到时照抄的入口**（已经现成，只需要换实现）：

| 层 | 现在的东西 | 照抄时改哪里 |
| --- | --- | --- |
| 内核 | `drivers/soc/mediatek/mt6797-spm-sleep.c`（0107）+ `CONFIG_MT6797_SPM_SLEEP=m` | 换成他们收敛后的版本；DT `idle-states` 按他们的条目补 |
| 固件 | `pcm_suspend.bin`（厂商文件，构建时从 `~/gemini-spm/` 烤入） | SODI/deep idle 需要各自的 PCM 镜像 |
| 用户态 | `gemini-deep-suspend`（`gemini-suspend deep`）、`gemini-config` 的合盖深睡开关、`/etc/gemini/lid-power.conf` 的 `LID_SUSPEND` | 多一个「日常 idle 走 SODI」的档位 |
| 验证 | `tools/device-acceptance-check.sh` + 电流表（`bq25890` 造放电电流那套） | 加「SODI 生效」断言（`/sys/kernel/debug/...` 或 `CPU_IDLE_STA`） |

**同步点**：`ixoo/gemini-pda-mainline` 已审到 `8016e423`（2026-11-19）。
下次 `git -C sources/reference-ixoo-mainline fetch --filter=blob:none origin main`
后先看 `git log --oneline 8016e423..origin/main`（只关心**非** `cpuidle:` 前缀的提交）。

### 43.7 ✅ 已修（补丁 0040，2026-11-19 晚两台实测）：`battery_headroom` 的轮询会撞上已挂起的 i2c-0

- **现象**（release 内核上跑 `gemini-suspend test 20` 必现）：
  `i2c i2c-0: Transfer while suspended` + `WARNING: drivers/i2c/i2c-core.h:57 at
  __i2c_transfer`，`Workqueue: events bh_poll [battery_headroom]` →
  `bq25890_get_chip_state` → `bq25890_power_supply_get_property`。
- **真因**：`drivers/cpufreq/battery-headroom.c` 只有 `module_init/exit` + 全局
  `delayed_work bh_work`，没有 PM 回调；系统挂起后（i2c-0 已 suspend）轮询照跑。
  充电器事件通知（`bh_notify`）走同一条 `bh_update()`，同样会 i2c。
- **修法**（约 30 行）：`register_pm_notifier()` —— `PM_SUSPEND_PREPARE` 里
  `cancel_delayed_work_sync(&bh_work)` + `WRITE_ONCE(bh_suspending, true)`
  （`bh_update()` 开头早退），`PM_POST_SUSPEND` 清标志并按 `poll_ms` 重新 arm；
  `bh_exit()` 里 `unregister_pm_notifier()` 放在 `power_supply_unreg_notifier()` 之前。
- **代价**：改内核 ⇒ 版本串变（`kernel_scm_rev()` 取 HEAD）⇒ **两台都要重刷 boot +
  重装 `/usr/lib/modules/<新串>`**，还要重新导出 `patches/kernel-7.3.5/`。所以留到下次一起做。
- 影响面：只有一条 WARN + 一次失败的 i2c 读（充电器状态下次轮询会补上），
  但会让 `tools/device-acceptance-check.sh` 在"挂起过一次"的启动上多 1 条 FAIL。
- **落地（2026-11-19 晚，`sources/linux-gemini` 提交 `050a4e82951c` =
  `patches/kernel-7.3.5/0040-*.patch`）**：`register_pm_notifier()` 按上面的修法实现；
  `bh_update()` / `bh_notify()` / `bh_poll()` 在挂起窗口内直接返回，`bh_poll` 也不再
  重新排程（醒来由 `PM_POST_SUSPEND` 重新 arm）。两台刷完 `7.3.5-gemini-g050a4e82951c-rel`
  后各跑 `gemini-suspend test 20`：
  `journalctl -b -k | grep -c "Transfer while suspended"` = **0**（睡前 0、醒后 0），
  rc=0，`caps` 仍 1274/1495/1495 MHz，验收 0 FAIL。

### 43.4 仍然不要碰（§41.3 的结论继续有效）

DPMS 关屏（面板不响应，用 `gemini-idle-dim` 只关背光）、vendor PSCI cpuidle、
全速 MUSB 经 hub、X11、VDEC 500 MHz/零拷贝、键盘中断（——这一条**已经被 0381 解决**，
见 43.1 第 1 项，别再当作"不可能"）。

### 43.5 2026-11-16 深夜：P0 的第 1、2 项进展

- **「编译时随机重启」已定位并加了三层保护**（详见 `docs/PROGRESS-CN.md` 同日那一节）：
  真因是老化电芯（~0.4 Ω）+ PC 的 USB 口只能给 SDP 电流 + 满电后充电器基本不出力，
  满载时电压被拉到 PMIC 欠压点 → 硬断电（没有 panic、上一次启动停在半路）。
  新增 `gemini-power-guard`（4 Hz 直接看电压、掉压立即降 A72/A53 上限、回升 2 s 一档），
  与内核 `battery-headroom`（30 s 估算）、`gemini-cpufreq eco`（手动）形成三层。
  A 机实测：8 线程 60 s 最低 3778 mV 不死；真·yay 编 `wiliwili` 全程最低 4084 mV、无 OOM。
- `gemini-power-guard` 的 base（"用户上限"）**不能取 `scaling_max_freq` 瞬时值**：
  它是生效值，`freq_qos`（headroom）与 thermal cooling 都会压低，一次热降频就会把上限
  钉死（实测 338 MHz 且再也不回升）。现在 base 按 `state.conf` 的 `cpu=` 算
  （full→`cpuinfo_max`，eco→中位档），之后只往上跟到"未压时见过的最大值"。
- 开关：`gemini-config` 硬件开关组「满载时按电池电压自动限频（防重启）」，
  或 `gemini-config nonint do_powguard 0|1`；彻底不要就 `touch /etc/gemini/no-power-guard`。
- 换新电芯后：把 `/etc/gemini/power-guard.conf` 的各档电压整体下移（或直接关掉守护），
  并把 `/etc/modprobe.d/50-mt6351-fuel-gauge.conf` 的 `headroom_uv` 改回 `3100000`、
  `patches/dts/mt6797-gemini-battery.dtsi` 的 `factory-internal-resistance-micro-ohms`
  改回真实值（新电芯约 100-150 mΩ）。**两块电芯仍然是这台机器最大的可靠性短板。**
- **键盘**：用户 2026-11-16 真人试过（普通键/Fn/同行组合都正常），P0-1 结案。
- **A72 簇 perf 计数器**（原 P1-11）已修：`armv8_cortex_a72` PMU 现在会出现，
  `mt6797.dtsi` 里 `pmu-a72` 不再是 disabled（PPI7 用 GIC 分区 PPI 区分两簇）。
- 开机 13.37 → 11.68 s（battery-profile / time-sync 改 `Type=exec`，`gemini-config apply`
  去掉 fork 与重复写文件）。
- **开机再 -1.11 s（2026-11-18）**：`gemini-config-apply`（1.28 s）与 `gemini-usb-gateway`
  （1.06 s）从 `Type=oneshot` 改 `Type=exec`，两者先后是 `multi-user.target` 的关键链尾。
  A 机实测 `multi-user @10.125 → 9.016 s`、`Startup 11.996 → 11.117 s`、
  `Started KDE Plasma Workspace 22.0 → 21.1 s`。再往下只能动 udev-trigger（会丢模块
  自动加载，已评估不做）或 KWin/plasmashell 的加载。
- **43.5.1（另一台机器的补充，2026-11-17 00:2x）充电器项已去掉**：两台机器实测
  `bq25890-charger-0/voltage_now` 都只有 **4.26-4.28 V**（电池 4.27-4.29 V，`ibus`≈0、
  `Not charging`）——也就是"接着线但根本供不动"。B 机那一口还被 `mt6351-usb-type`
  判成 **DCP → 3 A**，`50-battery-headroom.conf` 里的 `charger=` 会把 85%×3 A 加进预算，
  于是 headroom 报 4.56 A、A72 上限被放回 2587 MHz，编译负载一来就硬断电（B 机当晚 5 次）。
  处置：**两台都去掉了 `charger=`**，预算只按电芯的 `CURRENT_MAX` 算。
  改后（满电 98-100%）headroom 1.9-2.1 A → 预算 1.2-1.4 A → caps
  **A 机 338/650/1547、B 机 338/962/1547 MHz**（A72 被钉在最低档）。
  **2026-11-17 凌晨已修分配顺序**：上游 0785 是"先砍最高容量簇"（=先砍 A72），
  改成一档一档砍**当前功耗最大**的 policy（同样的预算与最坏值模型）后，A 机满电下是
  **1131/962/897 MHz**（A72 保住 1.1 GHz，两个 A53 簇各让 5-10%），8 线程 60 s 最低
  4.22 V、yay 编译最低 4.08 V。想更激进/更保守调 `headroom_uv`（3.6 V）、`reserve_ua`
  与 `/etc/gemini/power-guard.conf` 的档位表即可，不必改代码。
  代价很直白：静态压得很狠，桌面/编译都会慢；真正的第一层现在是 `gemini-power-guard`
  （看真实电压），所以觉得太慢可以只放松内核这一层（`headroom_uv` 3.6 → 3.5 V、
  或 `reserve_ua` 700 → 500 mA），**不要**把 `charger=` 加回来（那口电是假的）。

## 44. 2026-11-17 凌晨（自主迭代）：电量计上电 OCV、摄像头控制、能量模型标定受挫

详见 `docs/PROGRESS-CN.md` 同日"### 9."。要点与后续动作：

- **已做**：上游 0795（第一个 headroom 也发事件）+ 0796（PMIC 上电 OCV 锚点，**本机加可信度闸门
  后等于 no-op**，因为 `AUXADC_ADC21` 在我们这颗 PMIC 上读到 3.62 V 而电池 4.29 V）；
  `gemini-camera` 支持 sensor 控制（`--gain/--exposure/--red/--blue/--flip/--test-pattern`）
   + 默认自动增益；`gemini-battery` 打印 headroom 与 cpufreq 上限。
- **摄像头实测事实（2026-11-19 更正）**：`analogue_gain` 有效（0→240 亮度 43.0→78.3）、
  `test_pattern` 有效；`exposure` 的"完全无效"结论**已被推翻为测量问题** —— 之前两次都是对着
  一块**全黑的画面**量的（mean 64/1023 = 黑电平、std 0.7，镜头被遮住/设备朝下）。
  2026-11-19 用 `i2ctransfer` 直读 sensor 寄存器证明**写入确实落到了芯片**：
  `exposure=6/500/2066` → `reg 0x0074 = 0x0006/0x01f4/0x0812`（与设置值逐位一致）。
  同一黑画面下 `max` 也从 74 涨到 101（亮斑积分时间变长），只是 mean 被黑电平掩盖。
  **结论待补**：需要一次有光的场景（屏幕朝上/开灯）复测 mean 是否随曝光变化；
  若仍不变，再看 0x0224（读数 0x07a8）与 0x0202（0x0a30）这两处在 HDR/DCG 模式下的角色。
- **能量模型标定（dynamic-power-coefficient 240/490）没能做成**：充电器在线时电池电流≈0，
  CPU 电流不出现在 `battery/current_now`。**标定必须拔掉 USB 线跑**，脚本
  `/tmp/emcal.sh` 的思路（每簇 taskset + 固定 min=max freq + 量功率）已写进文档。
  在那之前保持保守值（最坏值约实测 2 倍，等于自带裕度）。
- **上游 0800/0801/0802-0805 明确不跟**（理由见 PROGRESS）：mtu3 device-default 断电、
  按 VBUS 设 USB role 都会动到唯一 USB 调试通道；SPM SODI/cpuidle D4 是 vendor 路线。

## 45. 2026-11-19 晚：A1-A4 + A9 五项落地（两台已刷 `-rel`）

> 五项来自 `docs/PROGRESS-CN.md` 收尾快照的 A 类。全部做完并实测，两台设备
> 现在是 `7.3.5-gemini-g050a4e82951c-rel`、`running`、0 failed。

### 45.1 A2：`battery_headroom` 挂起期轮询（补丁 0040）✅

- 修法见 §43.7。`sources/linux-gemini` 提交 `050a4e82951c`，
  导出 `patches/kernel-7.3.5/0040-cpufreq-battery-headroom-stop-polling-across-system-.patch`
  （补丁序列因此 **39 → 40**，`patches/kernel-7.3.5/README.md` / 内核文档已同步）。
- 实测（两台，`gemini-suspend test 20`）：
  `journalctl -b -k | grep -c "Transfer while suspended"` 睡前 0 / 醒后 **0**，
  rc=0，`caps` 1274/1495/1495 MHz 不变，验收 0 FAIL（以前"挂起过一次"的启动必 1 FAIL）。

### 45.2 A1：release 内核变体进镜像（两台刷 `-rel`）✅

- **以前是个坑**：`make bootimg-gemini-release` 只产出 boot 镜像和
  `out-gemini/modules-release/`，**rootfs 构建不认它**（`build.sh` stage 3 只拷
  `$KVER` 那一套，而且会把其它目录当"陈旧"删掉）。所以只能手工往设备推模块，
  重刷就丢；A 干脆一直没刷 release。
- 现在 `scripts/rootfs/build.sh` stage 3：
  1. 读 `/out/kernel-version-release.txt`（`KVER_REL`），陈旧模块清理时**同时保留**
     `$KVER` 与 `$KVER_REL` 两套（其它照删）；
  2. 拷 release 模块树、删掉 `build`/`source` 悬空链接、`depmod -a "$KVER_REL"`；
  3. `/boot` 里同时放 `gemini-boot.img`（debug）与 `gemini-boot-release.img`。
  release 版**故意不装内核头**（headers 是 debug 那套配置生成的，链过去会误导）。
- 实测：两台 `uname -r` = `7.3.5-gemini-g050a4e82951c-rel`，
  `/usr/lib/modules` 里 `7.3.5-gemini-g050a4e82951c` + `...-rel` 两套共存
  （回滚只换 boot 分区）；A 刷 216 s、B 200 s。

### 45.3 A3：开机 `ldconfig` 白扫 3.4 s ✅

- 上游 `ldconfig.service` 的两条条件是**触发条件**（`ConditionNeedsUpdate=|/etc`、
  `ConditionFileNotEmpty=|!/etc/ld.so.cache`）：不满足也照跑，只是把结果记给
  `systemd-update-done`。Gemini 的 eMMC 上它要扫 137 个 `/usr/lib/*`，实测
  **3.388 s 且在 critical chain 上**（local-fs → ldconfig → sysinit → basic → multi-user）。
- 新增 drop-in `etc/systemd/system/ldconfig.service.d/50-gemini.conf`：补一条
  **不带 `|`** 的 `ConditionNeedsUpdate=/etc`，只在 `/etc` 真的需要更新时才跑。
  缓存不会失修：pacman/libalpm 每次事务后自己调 `ldconfig`（Arch 的既定约定）。
- 实测：两台 `systemctl show ldconfig.service -p ConditionResult` = **no**，
  `journalctl -b -u ldconfig.service` 只有 "skipped, unmet condition check"；
  `systemd-analyze blame` 里**再也没有 ldconfig**。
  稳态启动 A **10.97 s** / B **11.63 s**（multi-user 8.999 / 9.160 s）。
  注意：**刷完第一次开机它仍会跑一次**（镜像里 `/etc/.updated` 与
  `systemd-update-done` 的先后关系，第一次 boot 后条件才算稳定），第二次起才省。

### 45.4 A4：`make arch-x25-spflash` 打不出 zip ✅

- 根因：`scripts/79` 写死 `P29_SIZE=3G`，而镜像已用到 4.7 G，`resize2fs` 拒绝
  （"new size smaller than existing minimum"）。而且**缩不下去是必然的**：
  `resize2fs` 不搬数据块，这张 6 GiB 镜像 `resize2fs -P` = **6096 MiB**
  （ext4 把文件摊到了所有块组）。
- 现在默认 `P29_SIZE = 镜像文件大小`（`stat`），README/CHECK-LAYOUT 里的
  "3 GiB" 换成 `@P29_SIZE@` / `@P29_SECTORS@` 占位符（heredoc 是单引号，靠 `sed` 替换）；
  显式 `P29_SIZE=8G` 仍可覆盖，缩不动会**明确报错**并提示去掉 P29_SIZE。
  注意 `resize2fs -P` 的输出受 locale 影响，脚本里已加 `LC_ALL=C`。
- 实测（`DESKTOP=kde scripts/79-make-arch-x25-spflash.sh`）：产物
  `out-gemini/gemini-archlinux-x25-wifi-spflash.zip` **1.90 GB**（10 个文件、
  解压后 6.47 GB，含 p22 boot 10.5 MiB / p29 6.00 GiB / p32 16 MiB），
  `CHECK-LAYOUT.txt` 里的 `p29 size >= 12582912 sectors (6144M)` 与镜像一致。
  唯一代价是 zip 从"3 GiB 时代"的 ~1 GB 长到 1.9 GB —— 但那时**打不出来**。

### 45.5 A9：58 GB 卡 FAT32 写目录失败 → 复测不复现 + 自测工具 ✅

- 2026-11-10 在 A 的 SDU1 卡上 FAT32 写目录报
  `FAT-fs (mmcblk1p1): Directory bread(block …) failed`（exFAT/ext4 正常）。
- 2026-11-19 晚拿 B 的 **59.7 GB 卡（EC1S5-0x40e76389）** 重测（卡上只有
  `lost+found`，测完已恢复成 ext4 `TFCARD`）：
  `gemini-tfcard format vfat`（mkfs.vfat -F 32，32 KiB 簇）→ 300 个目录 × 3 文件 →
  单目录 **5000 个文件**（25 s，24.5 s 系统态）→ **1 GiB 随机写 34 MiB/s + 回读
  md5 一致**（6.2 s）→ `sync` → `fsck.vfat -n` **干净**（6203 个文件、0 坏簇）；
  `dmesg` 里除一条 `utf8 is not a recommended IO charset` 外**没有 msdc / FAT / I-O 错误**。
- 结论：要么是 A 那张卡本身，要么已被 2026-11-10 之后的 microSD 时序/重扫改动
  （SDR104 稳定 37-41 MB/s）顺手修掉。为了下次插 A 的卡能一键判定，新增
  **`gemini-tfcard selftest [文件数] [MiB]`**（默认 500 / 64）：在**已挂载**的卡上做
  "目录增长 + 顺序写回读 + 本次新增的内核日志"三段测试，结束时删掉自建目录。
  B 上实跑 `selftest 200 32`：4.1 s、md5 一致、0 错误、`自测通过 ✓`。
- 大卡仍建议 exFAT（SDXC 规范就是 exFAT；FAT32 单文件 ≤4 GiB）。

### 45.6 构建与验证

- `make bootimg-gemini-release` 438 s（原地增量，`.o` 复用）；
  `make rootfs-kde REUSE=1 ROOTFS_REUSE_FORCE=1` **13m59s**（含原生打包），
  随后 `ROOTFS_UPDATE_BASE=1 make rootfs-repack` 刷新
  `cache/rootfs-base-kde.tar.zst`（1.5 G）+ `.meta`，下次 REUSE 不必再 FORCE。
- `make manifest-check` 与 `make manifest-check-rootfs` 均 **一致 ✓**；
  镜像里两套模块目录、`/boot/gemini-boot-release.img`、ldconfig drop-in（0644 root）、
  `gemini-tfcard`（0755）都核对过。

## 46. 2026-11-19 第二轮：A1–A9 全做（内核 7.3.5-gemini-g746202342fa0-rel）

> 用户要求"把 A1 到 A9 全做了，顺序自己定"。九项里 7 项落地、2 项因外部原因没动
> （A5 需要往 A 里插卡、A7 只影响 NextKDE）。两台设备中 **A 已刷**、**B 在刷机时
> 掉进 DA 模式（`0e8d:2001`），需要长按电源 10 s 冷启动后再刷**。

| # | 项 | 结果 |
| --- | --- | --- |
| A1 | 上游化 4 组 | ✅ 新增 `patches/upstream/`：6 个补丁（musb split 拒绝、tphy debugfs 重复建、mmc 单块标志、matrix_keypad 批量读行/自适应轮询、对应 DT 绑定、aw9523 中断线程加锁）+ `README.md`。`checkpatch` **0 errors**，`git am` 到干净 v7.3.5 无 fuzz；注释与 commit message 已改英文；README 写明"提交前还差什么"和"明确不上游"的清单 |
| A2 | 开机再省 ~1.2 s（udev-settle） | ✅ `gemini-firstboot-resize.service` 去掉 `Wants/After=systemd-udev-settle`。实测：`systemd-udev-settle.service` **inactive / ConditionResult=no**，journal 里 0 条 "is deprecated"；稳态启动 **1.615 + 9.165 = 10.781 s**（此前 10.97 s），`multi-user.target` 8.790 s |
| A3 | WiFi 唤醒后可服务性 | ⚠️ 实现了但**证明不成立**，见下：内核 `746202342`（补丁 0041）导出 `mt6797_wifi_hif_wcir_ready()`、加 `resume_check_ms`（默认 0）与 debugfs `wcir`。实测健康状态 `wcir` = `ready=1`，醒来 2.5 s 也报 `ready=1`，**但 3 s 后固件重下仍然 -110 → fence**。所以 READY 只代表"芯片起来了"，不代表固件健康 —— 不值得默认打开，保持 0 |
| A4 | Python 常驻 → C | ✅ `gemini-lid-watch` / `gemini-gnss-nmea` / `gemini-scale-guard` 改写为 C（`tools/device/*.c`）。实测 PSS **137 / 119 / 116 kB**（原 7886 / 7273 / 10167 kB）→ 省 **≈24.7 MB**。合盖/开盖端到端实测通过（A：背光 1023→0→1023 且 25 s 后仍亮、键盘 1.2 s 后解锁、`事件疑似丢失` 兜底生效；B 同样通过，见 §46.4）。两个**托盘没改**：`gemini-fm-tray` PSS 25.0 MB、`gemini-gnss-tray` 30.1 MB（GTK+Gio 的 Python 堆），改写成 C 要重做 SNI+dbusmenu（约 1300 行），估值 ≈45 MB，属独立工程 |
| A5 | 大卡 FAT32 在 A 上复测 | ⚠️ A 里没有 microSD（`gemini-sd-speed` 报"未插入"），改在 **B 的 59.7 GB 卡**上跑加强版：`gemini-tfcard selftest 2000 256` → 2000 文件 + 200 子目录 **2 s**、256 MiB 写入 **12 s（21 MiB/s）** + md5 回读一致、**0 条** msdc/FAT/I-O 错误、清理干净，总 23 s rc=0。A 的卡插上后同样一条命令即可复验 |
| A6 | 摄像头 `0x0224`/`0x0202` | ⚠️ 有结论但需人眼：两者**与分辨率、曝光都无关**（1296x972 与 640x480、exposure 4…2079 读回都是 `0x07a8` / `0x0a30`）→ 不是 HDR/DCG 的曝光寄存器，是初始化表里的定时/PLL 常量。前摄当前帧仍是"合成图案"（解包后 p50≈515、p99≈1014、均值恒定），**不像真实场景**，需要人把镜头对着亮处再看一眼 |
| A7 | NextKDE 3–5% 单核 | ⛔ 没做：只在 NextKDE 镜像里存在，默认交付是 stock KDE，且要重跑 `nextkde-bake` |
| A8 | 小项（netconsole 头 1–2 s / 电量计 BATADC / usb-type 0.4 s） | ⛔ 记录在案，本轮不改：三个都是"要盯"级别，改了要重刷且收益不可测 |
| A9 | release 内核也带 headers | ✅ `install_kernel_headers()` 提成函数，debug 用 `/out/kernel`、release 用 `/out/kernel-release` 各一套；实测镜像里 `/usr/src` 两个头文件树（114 + 113 MB）、`/usr/lib/modules/<kver>{,-rel}/{build,source}` 都指向自己的那套 |

### 46.1 这一轮踩的四个坑（都值得记住）

1. **别把"编译产物"写成 overlay 里的 python 脚本再指望 REUSE 覆盖**：把
   `gemini-lid-watch`/`gemini-gnss-nmea`/`gemini-scale-guard` 从 overlay 删掉、改成
   构建时编译之后，REUSE 的 base tar 里仍留着旧 python 版本；第一版按 mtime 判断
   "二进制比源码新就跳过"，结果连 python 都不编译。现在这一段**每次构建都重编**、
   并在 reuse 守卫里用"不是 ELF 就重建"兜底。
2. **编译块必须放在 gcc 装好之后**：第一版把它放在 stage 3（`/tools/device` 拷贝旁边），
   日志里全是 `gcc: command not found`（chroot 里那时还没装 gcc），但只打 warning，
   镜像照样"成功"。现在它在 stage 7 的 FM 编译之后。
3. **构建跑着的时候不要改 `scripts/rootfs/build.sh`**：bash 按字节偏移增量读脚本，
   改文件会让它从错位置继续执行（这次表现为构建卡在 13 分钟、日志停在打包）。
   要么等它结束，要么先 `pkill` 再改。
4. **`make rootfs-kde REUSE=1` 期间别指望 base tar 带新二进制**：`ROOTFS_UPDATE_BASE`
   默认 0，所以新编译的工具不会回写缓存；下次 REUSE 又是旧 base（再被第 1 条的
   "不是 ELF 就重编"救回来）。要固化就 `ROOTFS_UPDATE_BASE=1 make rootfs-repack`
   并手动刷新 `cache/rootfs-base-kde.{tar.zst,meta}`（见 §45.6）。

### 46.2 A3 的结论（值得单列，别再重复试）

- `WCIR.READY`（bit21）在健康状态恒为 1，醒来 2.5 s 后也是 1；
- 但同一轮 `gemini-suspend test 20` 之后 3 s，驱动重下固件仍然 `failed to start
  verified WLAN firmware: -110` → `radio_fence` → `gemini-wifi-recover` 判定
  "软件救不回来" → 30 s 后自动重启（`RECOVER_REBOOT=1`），重启后 WiFi 24 s 回来。
- 所以"读 READY 提前发现坏状态"这条假设被实测否定：坏的是**固件下载/握手**，
  不是芯片有没有起来。`resume_check_ms` 保持默认 0；`wcir` 留作现场判据
  （`n/a (-errno)` 说明射频不在 RUNTIME 模式）。

### 46.3 刷机记录

- 镜像 `out-gemini/gemini-rootfs-kde.img` 5247 MB / 6.0 GiB（+113 MB 是 release
  headers），`make manifest-check[-rootfs]` 一致 ✓；两边模块目录、两套头文件、
  `/boot/gemini-boot-release.img`、ldconfig drop-in、6 个 C 工具的 ELF 都已
  `debugfs` 抽查过。
- A（`0x22da8f3a`）：第一版镜像 178 s 刷完，实测发现 C 版 lid-watch 的设备路径
  bug（见 §46.1）→ 修好后重出镜像再刷一次 **200 s**，最终状态：
  `running`、0 failed、验收 **127 OK / 3 WARN / 0 FAIL**（WARN 是已滚出 journal 的
  面板/触摸/Hi-556 识别行）、`/usr/local/bin/gemini-lid-watch` 68008 B（chroot 编的
  动态 ELF）、`systemd-udev-settle` inactive。
- **最终镜像 `out-gemini/gemini-rootfs-kde.img` 23:25 / 6442450944 B** 里两处热修
  已确认（`md5sum` 前 12 位：`gemini-lid-power 01fc82aa07b1`、`gemini-lid-watch
  e7753f57e028`），A 再刷一次 **194 s** 落地，`make manifest-check-rootfs` 一致 ✓。
- **稳态启动（各重启一次后）**：A `1.604 + 9.333 = 10.937 s`（multi-user 8.909 s）、
  B `2.815 + 8.974 = 11.789 s`（multi-user 8.793 s）；两台 `systemd-udev-settle`
  都是 `inactive / ConditionResult=no`，`ldconfig` 已不在 blame 里。blame 前几名
  只剩 `gemini-cpufreq`（5.6 s，等 A72 上线，不在关键链上）、`dev-mmcblk0p29` 2.3-2.4 s、
  `systemd-udev-trigger` 1.55-1.61 s、`user@1001` 1.57 s、`upower` 1.2 s
  （B 多一条 `gemini-sd-speed` 6.1 s，是 boot+40 s 的 timer，也不在链上）。
- **验收**：A **127 OK / 3 WARN / 0 FAIL**、B **128 OK / 2 WARN / 0 FAIL**；
  B 重启后 0 failed、`fenced|reboot required` 0 条。
- **A 上的 lid 端到端复测（刷完的镜像上）**：`lidsim.py closed 6` →
  背光 1023→**0**、`/run/gemini-lid-power.state` 记下 1023；释放后
  `开盖：亮度恢复 1023`、`键盘 1.2 s 后解锁`；这一轮 s2idle 醒来 WiFi 自己回来了
  （`wlan0 192.168.88.137`、数据面 ARP 通、`--check` rc=0、0 条 fence）。
- B（`0x5b3ff93b`）：同一对镜像刷到 **95%**（5.70 G / 6.00 G）时 SPFT 报
  `STATUS_DOWNLOAD_EXCEPTION (-1073414141)`，设备停在 DA 模式（`0e8d:2001`），
  只能长按电源 10 s 冷启动。**意外的好消息**：ext4 的 4.9 GB 实际数据区已经写完，
  95% 之后那段是镜像尾部的空块，所以冷启动后 B **直接就是新镜像**——
  先核实再补刷，别盲目重来：`ls /usr/lib/modules`（两个目录）、`ls /usr/src`
  （两套 headers）、`/boot/gemini-boot-release.img` 9003008 B、
  `md5sum /usr/local/bin/gemini-lid-watch` 与镜像里 `out-gemini/rootfs/...` 一致。
  实测完全一致，于是只把两个热修文件（C 版 lid-watch、lid-power）scp 补上即可，
  **没有再走一遍 6 GiB 刷机**。

### 46.4 合盖/开盖复测踩到的两件事（两台都热修了）

1. **开盖后 `idle-dim` 会立刻把屏幕重新压黑**：`gemini-idle-dim` 只看
   `/run/gemini-idle-dim.last`（真实输入事件的时间戳），而**开盖不是输入事件**。
   所以"合盖前已经空闲 >300 s"时，开盖虽然把背光恢复成 1023，几秒后 idle-dim
   又把它写成 0 —— 用户看到的就是"开盖黑屏"（B 上实测：日志写"亮度恢复 1023"，
   实际 `backlight=0`）。修法：`do_opened()` 开头写一次
   `date +%s > /run/gemini-idle-dim.last`。实测 A：开盖后 `backlight=1023`、
   25 s 后仍 1023、`idle_runtime=14s`（计时被正确重置）。
2. **"解锁键盘失败（bind keyboard-matrix）"是假警报**：s2idle 返回时**内核自己**
   已经把平台设备 rebind 了（`journalctl -k` 里 `platform_pm_resume` 之后
   `input: keyboard-matrix as /devices/.../input13`），这时再写 `bind` 得到
   `-EBUSY`，看起来像失败（B 上踩到，容易误判成"键盘没了"）。改成
   "设备节点已存在就只清标记"，日志变 `开盖：内置键盘已是绑定状态（无需 bind）`。
3. **模拟合盖的物理限制（测试时要知道）**：`lidsim.py` 的 uinput 设备
   **不能唤醒** s2idle（真实开盖是硬件 SW_LID 中断）。所以"合盖 → 等模拟设备消失 →
   开盖"这条路径，设备只会在 **RTC 定时器**（默认 300 s 起、每轮翻倍）到点后才醒，
   期间 ssh 完全不通，别误判成死机。真机上开盖是即时的。
4. 顺带确认：**键盘当前是"行中断模式"（row interrupt mode），这是 2026-11-08 之后
   的既定配置**（aw9523 的 `i2c_lock` 修好后幽灵键消失，DT 里删掉了 `poll-interval`，
   只用 `held-poll-interval = <20>`）。`/sys/module/matrix_keypad/parameters/poll_override`
   为 0 = 跟随设备树。B 每次 resume 都会重新 bind 并打这条日志，是正常现象。

### 46.5 构建产物保留策略（2026-11-19 深夜，仓库曾堆到 876 GB）

- **发现**：`du -sh .` = **876 G**，其中
  `out/spft-flash` **610 G**（310 个目录，每个里面 cp 了一份 6 GiB 镜像）、
  `out-gemini/spft-flash` 106 G（68 个）、`out-kali/spft-flash` 34 G、
  `out-gemini` 里还有 hyprland/nextkde 两个 11-05 之前的过期镜像 12.8 G、
  两个过期 zip 3.4 G、`archlinux-x25-spflash-package` 打包暂存 4.9 G、
  `t3.zst` 1.5 G、`gemini-rootfs.tar.zst`（与 cache 里的 base tar 重复）1.5 G，
  以及构建迁到 `out-gemini` 之前遗留的 `out/{kernel,kernel-734,734,modules,cache,boot,…}` ~5 G。
- **已做**（脚本层面，以后自动生效）：
  - `scripts/lib.sh` 新增 `prune_files <keep> <dir> <glob>` / `prune_dirs <keep> <dir>`，
    按 mtime 倒序保留、超出即删并打日志；开关 `IMAGE_KEEP`（默认 2）/`IMAGE_PRUNE=0`。
  - `scripts/60-rootfs.sh`：归档 `gemini-rootfs-<flavour>.img` 之后
    `prune_files 2 "$OUT_DIR" 'gemini-rootfs*.img'` —— **每构建一次删最老的那份**。
  - `scripts/81-spft-flash.sh`：结尾 `prune_dirs 2 $OUT_DIR/spft-flash`（顺带兼容旧的
    `out/spft-flash`）；并且临时目录里的镜像改成 **`ln -f` 硬链接**（失败才 `cp -f`），
    一次刷机不再多占 6 GiB。硬链接只对 `>64 MiB` 的文件启用：`scripts/72` 打镜像
    先 `rm -f` 再 mke2fs（inode 变，旧链接保持旧内容）；boot/Image 是原地 `cat >`
    覆盖，会被连带改，所以小文件仍走 `cp`。
- **这次手工清掉**（共 **≈472 GB**）：三个 `spft-flash` 裁到各 2 份（610→10 G、106→21 M、
  34→17 G）、过期镜像 12.8 G、过期 zip 3.4 G、打包暂存 4.9 G、`t3.zst` 1.5 G、
  重复 tar 1.5 G、旧 `out/*` 5 G、`.part` 0.3 G。仓库 **876 G → 136 G**，
  可用空间 241 G → **689 G**；`make manifest-check` 与 `manifest-check-rootfs` 仍一致 ✓。
- 保留的两份镜像是同一次构建的 `gemini-rootfs.img` 与 `gemini-rootfs-kde.img`
  （23:25，两台设备就是这一份）；`out-kali/gemini-kali.img` 与 `out-gemini/cache`
  （REUSE 基线、pacman/pkg 缓存、交叉编译 stash）**故意保留**，它们是能省下几十分钟的输入。

---

## 47. 2026-11-25 第二轮（用户点名的 7 项全做）

背景：上一轮（§46/PROGRESS 11-25）落地了 A1–A4 + WiFi 保留 phy + 计数电量后，用户问
"还有哪些待优化适配的"，然后要求"把一里面的 7 条都做了"。这 7 条都只动用户态/配置，
一次构建一次刷机。

### 47.1 `gemini-sd-speed`：同卡同档位不再重测（6.4 s → 3.0 s，且几乎全是 rebind）

第一版（11-25 早上）的短路条件写成 `cached_valid "$mode" && APPLY_CHANGED=0`，而开机时
内核参数是 `hs50`、缓存结论是 `sdr104` → `apply_mode` 必然 rebind（`APPLY_CHANGED=1`），
所以**一次都没命中**，真机 `systemd-analyze blame` 仍是 6.38 s（这是我上一轮汇报的错，
已在 PROGRESS 更正）。现在改成 `cached_valid "$mode"`（同卡 + 同档位）就够了：
128 MiB 读没了，**rebind 那 ~2.5 s 保留**（内核默认仍是保守的 `hs50`，理由：`sdr104`
= "不设上限"，坏卡可能开机就出 I/O 错；`mtk_sd` 是内建模块，`modprobe.d` 改不到它）。
判据：`/var/lib/gemini/sd-speed.result` 存在且 CARD/MODE 一致时，服务日志是
"同一张卡、同一档位，用上次的结论"，`blame` 掉到 ~3 s。

### 47.2 `gemini-cpufreq`：A53 立刻应用，A72 交给 `systemd-run`

`apply` 不再 `wait_policies`（最多等 120 s）；先按 `state.conf` 的 `cpu` 模式应用**已存在**
的 policy，policy8 还没出现就
`systemd-run --quiet --no-block --on-active=8 --unit=gemini-cpufreq-a72 "$0" apply-a72`
（不能 `&`：oneshot 单元退出时 cgroup 会被杀）。新增 `apply-a72` 分支（等 60 s + 应用 + show）。
注：这个单元**没有 WantedBy**，5.6 s 从来不在启动关键链上，收益是省 CPU/响应，不是开机时间。

### 47.3 `ldconfig.service` → `/bin/true`（11-19 那次其实是假修）

`ConditionNeedsUpdate=|/etc` 的 `|` 表示**触发条件**（在 unit 已经跑过之后才判断），所以
11-19 的 drop-in 根本没拦住 137 个目录的 `/usr/lib` 扫描——7.3.6 上 B 实测仍 3.507 s、在
关键链上（`/etc` 比 `/usr` 新，`ConditionResult=yes`）。现在 drop-in 是
`[Service]` / `ExecStart=` / `ExecStart=/bin/true`：`systemd-update-done` 照样被标记，
扫描 0 ms。依据：pacman/libalpm 每个事务末尾都会跑 ldconfig，镜像里的 `ld.so.cache`
是 chroot 里生成的。

### 47.4 两个 Python 托盘合并成 `gemini-tray`

`gemini-fm-tray`(48 MB) + `gemini-gnss-tray`(40 MB) → 一个解释器 39 MB。实现要点：
两个脚本的 `main()` 改成 `setup(bus=None, suffix="", loop=None)`；新脚本用
`importlib.machinery.SourceFileLoader` 加载（**无 `.py` 后缀，`spec_from_file_location`
返回 `loader=None`**），共享一个 session bus + 一个 `GLib.MainLoop`，D-Bus 对象路径后缀用
`_fm`/`_gnss`（**`-` 不是合法对象路径字符**，`g_dbus_connection_register_object` 会报
assert）。autostart 两项合并成 `gemini-tray.desktop`；**REUSE 构建只覆盖不删除**，所以
`scripts/rootfs/build.sh` 里显式 `rm -f` 旧的两个 `.desktop`。

### 47.5 系统监视器磁盘"已用 0 B"

根因不是 ksystemstats 坏了，而是 `71-gemini-hide-internal-disks.rules` 把**全部**内部
分区（含根 `p29`）都 `UDISKS_IGNORE=1`，磁盘插件靠 udisks 枚举设备 → 一个都没有 →
`disk/all/*` 一个值都不出（实测 `HintIgnore=true`）。现在规则里加一条豁免：
`SUBSYSTEM=="block", ENV{ID_FS_LABEL}=="GEMINIROOT", ENV{UDISKS_IGNORE}="0"`（本文件排在
`60-persistent-storage.rules` 之后，blkid 标签已就绪）。代价：设备通知器里多一条
GEMINIROOT（`/` 已挂载，不会重复挂）。顺带查明：`ksystemstats` 的值只对**订阅过**的
传感器产出（`subscribe(as)`），命令行 `sensorData` 直接读永远是空的——排查时别被它骗。

### 47.6 `-mtune=cortex-a72` 实测：不做

`tools/bench/mtune-bench.c`（无 libc、`-nostdlib -static`，只依赖 `clock_gettime/write/exit`
三个 syscall，宿主用 clang 交叉编三种变体）。B 机实测（`taskset -c 1`，performance，
3 轮取最小；这颗 CPU 的 A72 在 `maxcpus=8` 下不存在，只能量 A53）：

| 变体 | crc 4 MiB | memcpy 4 MiB | imac | fmac |
| --- | --- | --- | --- | --- |
| `-march=armv8-a` | 9.44 ms（444 MB/s） | 2.97 ms（1408 MB/s） | 2.49 ms | 10.22 ms |
| `+crc+crypto` | **2.63 ms（1593 MB/s）** | 2.79 ms（1503 MB/s） | 2.50 ms | 10.21 ms |
| `+crc+crypto -mtune=cortex-a72` | 2.62 ms | **6.66 ms（630 MB/s）** | **4.77 ms** | **14.60 ms** |

结论：`+crc+crypto` 值（CRC **3.6×**，其余不退化）；`-mtune=cortex-a72` 对 A53 是**明显
负优化**（memcpy −57%、fmac −43%），而同一份二进制两个簇都要跑，所以**不采用**。
（想用的话只能出两份二进制按核分发，不值。）

### 47.7 `gemini-fg-keep` 恢复改 udev 触发

原来 `gemini-fg-keep-restore.service` 开机跑，脚本里 15×1 s 轮询等 `counted_charge_uah`
出现。现在：
- `etc/udev/rules.d/73-gemini-fg-restore.rules`：`SUBSYSTEM=="power_supply", KERNEL=="battery",
  ACTION=="add", TAG+="systemd", ENV{SYSTEMD_WANTS}+="gemini-fg-keep-restore.service"`；
- 脚本只留 10×0.2 s 兜底；
- 幂等：处理过的时间戳写 `/var/lib/gemini/fg-keep.done`，同一个保存不会写第二次
  （第二次会被内核判 `-ESTALE` 并刷告警）；
- 新增 `gemini-fg-keep-save.timer`（`OnBootSec=10min`/`OnUnitActiveSec=15min`）兜住
  **热复位/掉电**（正常关机仍由 `WantedBy=shutdown.target` 的那份保存）。

### 47.8 `tools/overlay-push.sh` + `make overlay-push`

改一行脚本原本要 4 min 构建 + 3 min 刷 6 GB。新工具对比本地 overlay 与设备上的文件
（md5 + mode），只传差异、修权限/符号链接，然后 `daemon-reload` 并重启受影响单元
（`ExecStart/ExecCondition/ExecStop` 命中该脚本的单元，含用户级）。用法：

```bash
./tools/overlay-push.sh --ip 192.168.88.184 --dry-run   # 只看差异
make overlay-push IP=192.168.88.184                     # 推送并重启
```

故意不做：不推 `/etc/NetworkManager/system-connections`（WiFi 密码在仓库外）、
默认不推 `/home/gemini/.config`（KDE 会在设备上改写，例如
`kwinoutputconfig.json` 里的 RDP 双屏布局；要推加 `--config`）、默认不删设备上的文件
（`--prune` 才删）、不碰内核/模块/boot。白名单写在 `pushable()`：`/usr/local/bin`、
`/usr/share`、`/etc/gemini`、`/etc/systemd/system`、`/usr/lib/systemd`、`/etc/udev`、
`/etc/modprobe.d`、`/etc/modules-load.d`、`/etc/polkit-1`、`/etc/xdg`、`/etc/keyd`、
`/etc/ssh/sshd_config.d`，以及 `~/.config/{autostart,systemd/user}`、
`~/.local/share/dbus-1/services`。
顺带发现并修掉一个潜伏 bug：overlay 里还留着 `sleep.target`/`suspend.target` → `/dev/null`
（10-27 那次的屏蔽），构建脚本虽然会解开，但 overlay 是"源"，已删除这两个符号链接
（`hibernate.target`/`hybrid-sleep.target` 保留屏蔽——只有 PSCI s2idle）。

### 47.9 开机 assist（面板那几秒）

`gemini-boot-boost` 除了把三簇钉 performance，现在 plasmashell 一出现就
`taskset -cp 8,9`（A72 上线后）+ `renice -n -5` + `ionice`，收尾时把
"plasmashell 启动 CPU=Ns"写进日志，便于以后 A/B（这台机器 `maxcpus=8` 时 A72 不存在，
assist 自动跳过，只提优先级）。

## 48. 2026-12-05：启动 11.8 s 复核（"还能省几秒"的三项审计结论：不再做）

设备 B（`7.3.6-gemini` #238 + U-Boot 补丁版，`maxcpus=8`）干净启动：

```
Startup finished in 1.925s (kernel) + 9.873s (userspace) = 11.798s
multi-user.target @9.544s   ← sshd 9.329 ← network 9.285 ← wpa 9.632
                            ← basic 7.599 ← dbus-broker 7.451 ← sysinit 7.165
                            ← local-fs 6.372 ← tmp.mount 6.303
```

逐项复核（此前清单里"还能省"的三条）：

1. **`systemd-udev-settle`（曾记 1.2 s）已经不跑**：
   `systemctl show systemd-udev-settle.service -p ConditionResult` = `no`、
   `ActiveEnterTimestampMonotonic=0`。`gemini-firstboot-resize.service` 里
   `Wants/After=systemd-udev-settle` 早已删除（注释写明原因），
   `systemd-udev-settle.service.d/50-only-firstboot.conf` 只是兜底条件。
   `blame` 里 `gemini-firstboot-resize.service` 的 1.21 s 是**首启扩分区**（`firstboot-resize.done`
   之后 `ConditionPathExists=!` 直接跳过），非每次开机成本。
2. **`NetworkManager` 实际 989 ms**（不是 11-19 记录里的 8.7 s；那属于旧镜像）。
   改 `Type=exec` 只能让 `network.target` 提前 ~1 s 完成，但 NM 真正可用仍需同样的时间，
   且会改变 `wpa_supplicant`/`sshd` 的先后假设 —— 风险大于 1 s 收益，**不做**。
3. **`systemd-udev-trigger` 1.405 s**（33 个分区）与 `dev-mmcblk0p29.device` 2.582 s：
   前者砍掉会丢 MODALIAS 自动加载（刷坏只能长按电源），后者是 eMMC HS400 探测本身，
   **维持原判不做**。

其余大头都是固有时序：`systemd-remount-fs` 535 ms + `systemd-tmpfiles-setup` 471 ms +
`journal-catalog-update` 144 ms 串在 `local-fs`→`sysinit` 上；`zram0` 5.1 s 出现、6.9 s 格式化、
8.2 s 完成 swap（`tmp.mount` 虽然 `After=swap.target`，但 `swap.target` 6.30 s 已 reached，
没有真实等待）；`gemini-mem-tune` 4.8 s 在 boot+5 min 才跑，不在关键链。

顺带确认 `gemini-sd-speed.service` 的 6.297 s 是**首启一次性** `detect`（同一张卡之后
`cached_mode`/`cached_valid` 命中，0.35 s；已在设备上 `bash -x … apply` 验证走的是缓存分支）。
`swapfile.swap` 在 `critical-chain` 里出现是 `swapon` 生成的 transient unit
（`FragmentPath=` 空、`ConditionResult=no`），不是启动闸门。

**结论：启动 11.8 s 已无安全可拿的 1-2 s**；再往上要动 udev 规则/挂载顺序/砍模块自动加载，
都被判定为"风险 > 收益"。以后不要再重复评估这一段。

## 49. 2026-12-06/07：libva 多帧在飞、NEON 去瓦片、WiFi HIF 连跑、IRQ 亲和、LTO_THIN

用户选定"二中的 1 2 3 5 以及内核 LTO_THIN"（内屏是好的，之前"看不见菜单"的前提作废）。
全部在 B 机（10.15.20.83 / WiFi 192.168.88.185，7.3.6-gemini）实测。

### 49.1 libva 多帧在飞（`tools/libva-patches/0008`，默认深度 2）
- 唯一串行点是 `src/context.c` 的 `v4l2r_EndPicture()` 无条件 `v4l2r_sync_capture()`；
  基础设施（有序完成、`next_output()` 4 环、`capture_buffer_bind()` 复用前同步）本来就有。
- 改动：`struct v4l2r_context.max_in_flight`（`V4L2R_IN_FLIGHT`，默认 2，钳 1..3），
  EndPicture 只在 `submitted - completed > depth` 时 `v4l2r_wait_completed(submitted - depth)`。
  客户端读像素仍经 `v4l2r_surface_ready()` 等本帧，所以不引入可见延迟。
- 实测（1080p H.264，`-f null`，A53×4）：60 帧 d=1 1677 ms / d=2 1582 ms / d=3 1561 ms；
  300 帧 4022 / 3719 / 3797 ms（d=2 −7.5%）；硬解与软解 md5 完全一致
  （`36d0e2e125a0ed5ac384cb183cc195f2`）。
- 注意构建脚本的两个 lld 修复：rootfs 的 `libc.so` 是 GNU ld 脚本、里面 `/usr/lib/...`
  是绝对路径，`ld.lld` 不套 `--sysroot`，会去开宿主 `/lib/libc_nonshared.a`（x86）。
  现在 c_link_args 显式给 `--dynamic-linker`/`--sysroot`/`-L` 并加 `-nostdlib`
  （插件符号由宿主进程提供，无副作用）。
- 电池限制：A72 上测 1080p 硬解会瞬时掉电（SDP 500 mA + 老化电芯），
  本轮所有数字都是 `taskset -c 0-3`（A53）测的。

### 49.2 NEON MM21→NV12 去瓦片：**结论=不改**
`/tmp/detile-bench.c` 四种实现（现有 tile-major、row-major、显式 NEON、4-瓦片 L1 暂存再 64B 写回）
在 1920x1088 Y 平面上实测（60 次）：A72 tile 1.6 ms、row 1.7 ms；A53 tile 2112 us、
row 7827 us、neon 7813 us、tmp4 2293 us，输出全部相同。
=> 编译器已经把 16B memcpy 编成 `ldr q0/str q0`，显式 NEON 无收益；row-major 在小核上灾难；
真实 4.7 ms/帧来自 uncached DMA 源 + dma-buf 维护，不是指令数。**不要再来一遍。**

### 49.3 WiFi（内核 0049）：瓶颈是固件每帧一次握手 + PIO，不是省电
- 基线（旧模块）：50 MiB 下载 11.7-12.1 s（4.32-4.48 MB/s），`irq/frame = 1.079`，
  `rx_budget_yields` 只有 0.1%，`rx_20mhz=0` / `rx_40mhz` 全量增长（40 MHz 确实在用）。
- 驱动只实现 1SS HT40（MCS0-7），PHY 上限 150 Mbit；"协商 270"是 AP 侧显示。
- 0049 改动：service() 在关闸窗口内最多再跑 4 轮 pump（间隔 20 µs，总窗口 150 µs），
  `-ENODATA` 视为"暂时没帧"而非故障；RX 的两次 `skb_put_data` + `eth_type_trans`
  移出 `spin_lock_irqsave`。
- 实测（LTO 内核 + 新模块）：吞吐 11.4-12.6 s（4.15-4.61 MB/s，**不变**），
  `irq/frame` 1.079 → 1.00-1.02。原因：固件几乎不在 FIFO 里排队第二帧，
  连跑窗口里拿不到新帧；每帧 ~330 µs 总时间里 PIO 4 字节读占 150-165 µs（单字 ~400 ns），
  纯 MMIO 上限约 9 MB/s（72 Mbit），所以 4.4 MB/s 已在握手+PIO 的混合极限附近。
- 真正要继续只能移植厂商 AP-DMA（`ahb_pdma.c`，`0x11000080`，直接 DMA 进 skb，
  厂商还有 16 帧聚合 + 常驻 IST），风险是 DMA/EMI-MPU 写错会搬错内存，本轮不做。
- **2026-12-07 已移植并实测：单帧同步 DMA 是负优化，默认关闭**（补丁 0050）。
  - 驱动 `drivers/dma/mediatek/mtk-hif-dma.c`（527 行，`CONFIG_MTK_HIF_DMA=m`）+
    `wifi@180f0000` 的 `dmas = <&hif_dma 0>; dma-names = "rx";` + `hif.c` 的
    `cmd53_read_into(..., capacity)`。DMA 引擎确实工作（一次 50 MiB 下载期间
    IRQ 97 增约 76k 次，`/sys/class/dma/dma0chan0/in_use=1`）。
  - 但吞吐 **2.0-3.0 MiB/s（DMA）vs 4.2 MiB/s（PIO）**，并多出每帧 1.1-1.6 次线程化
    DMA 完成中断。原因是每帧一次 `dma_map_sg`/`unmap` + 同步等完成（`hif->lock` 内），
    引擎延迟 + 调度大于 375 次 MMIO 的 150-165 µs。
  - `mt6797_wifi.hif_dma` 默认 0，保留代码与 DTS 供实验；要真收益必须学厂商：
    预映射常驻 buffer + 多帧聚合 + 异步重叠。
  - 另外 `dma0chan0/bytes_transferred` 对 slave-sg 传输不更新，判据要看
    `/proc/interrupts` 的 `11000080.dma-controller` 或吞吐。

### 49.4 IRQ 亲和（`gemini-irq-affinity`）与 idle-park 的关系
- 已实现并验证：vdec→cpu8；wifi/panfrost/jpeg→cpu9；按 `/proc/interrupts` 名字解析
  （重启后 IRQ 号会变，实测 249 变成 jpeg-decoder）。
- **注意 `gemini-idle-park` 熄屏 30 s 后下线 cpu4-9**：A72 一旦离线，`taskset -c 8-9`
  会失败、IRQ 掩码虽然保留但中断落到在线核。测大核相关项目前先 `gemini-idle-park restore`。

### 49.5 LTO_THIN
- `patches/config/gemini-arch-linux-gemini.fragment` 开 `CONFIG_LTO_CLANG_THIN=y`，
  全量重编后内核 `#239`（Image 26.9 MB / Image.gz 11 MB），**已装到 B 的 `/boot`（extlinux 路径）**
  并启动验证：`Startup 2.098 s (kernel) + 9.741 s (userspace) = 11.840 s`，
  WiFi/GPU/摄像头/VDEC 正常。LTO 的净收益需要专门基准（本轮未做严格 A/B），
  但启动时间与功能面无回归。

## 50. 2026-12-07：A72 回归（cpufreq-dt 抢 OPP 表）与 IRQ 亲和修复

**症状**：LTO 内核（#239）刷入后 A72 不上线（`cpu8/9 online=0`），dmesg：
`mt6797-a72-preflight a72-power: error -EBUSY: cannot configure A72 OPP ownership`、
`WARNING: drivers/opp/core.c:2558 at dev_pm_opp_set_config`、
`mt6797-psci: CPU8 boot rejected by A72 power owner: -11`，之后 `echo 1 > cpu8/online` 恒 EAGAIN。

**根因**：12-05 把 `cpufreq-dt-order.service` 改成立即 `modprobe cpufreq_dt`（Type=simple，
timer OnBootSec=10s）。cpufreq-dt 一加载就给 A72 簇初始化 OPP 表，而
`mt6797_a72_configure_opps()`（drivers/soc/mediatek/mt6797-a72-power.c:1401）要求
`dev_pm_opp_set_config()` 时 `opp_table->opp_list` 还是空的
（`drivers/opp/core.c` 的 `WARN_ON(!list_empty(...))`），否则 -EBUSY。
preflight 要等 DA9214 BUCKB 到 ~47 s 才 probe，所以 10 s 就加载的 cpufreq_dt 必然抢先。
12-05 那次能上线是竞态赢了（LTO 改变 probe 时序后输了）。

**修复**：`cpufreq-dt-order.service` 的 ExecStart 先等
`/sys/devices/platform/a72-power/driver`（preflight 绑定）最多 120 s，再 `modprobe cpufreq_dt`；
Type=simple 保证等待在后台，不吊 basic.target。实测：preflight 47.47 s 成功
（`CPU8/9 resource-preflight-v2 … transaction=ready`、`CPU8 PSCI CPU_ON committed with CPU4 prerequisite`、
`CPU9 … with CPU8 prerequisite`），cpu8/9 online=1、`policy8` 出现（max 1495000、schedutil），
启动 2.887 s + 9.743 s = 12.631 s。

**IRQ 亲和修的两个问题**：① 原来只等 cpu8（cpu9 晚 ~1 s 上线），给 IRQ 写 9 会 EINVAL
→ 现在等 **cpu8 和 cpu9 都 online**；② 写入失败时重试 5 次（每次 sleep 1）。
修复后全部生效：vdec 245→8，jpeg 246/250、panfrost 247/248/249、wifi 254→9。
**注意** `gemini-idle-park` 熄屏 30 s 会下线 cpu4-9，此时 IRQ 的 effective 掩码回 0-7；
亮屏后内核会恢复 user mask，但若想立刻恢复可再跑一次 `gemini-irq-affinity`。

**验证**：640x360 H.264 硬解 30 帧，VA-API 与软解 md5 均为
`254313c823a39122407aa291763ac4a2`（libva 日志 `using CAPTURE format MM21 (640x368)`、
`converting MM21 to NV12 on the CPU … background thread`）。

**意外**：`systemctl reboot` 后设备一度卡在 initramfs（ping 通、22/2323 关闭、host 无重枚举），
冷启动后正常 —— 未定位，可能与掉电后 ext4 journal 恢复有关；远程操作时若遇到同样现象，
先冷启动（长按电源 10 s）再判断。

## 51. 2026-12-20：常驻 Python 托盘改 C 与内存现状

- **已做**：`gemini-tray`（FM+GNSS SNI/dbusmenu 合并）由 Python 重写成 C
  (`tools/device/gemini-tray.c`)，单一 GLib/GIO 进程、两条独立 session-bus 连接；
  旧 `gemini-tray`/`gemini-fm-tray`/`gemini-gnss-tray` 已从 overlay 删除。
  B 机实测：冷启动 RSS 7,864 kB / PSS 2,812 kB（Python 版 PSS 33 MB / RSS 48 MB），
  省约 **28–30 MB PSS**。D-Bus 注册/菜单/SNI 属性、GNSS 开关、FM 静音与 Python 相符。
- **当前基线**（B 机 A/B 不严格对照，仅记录）：重启完成、开机 141 s +
  `pgrep python3` 为空时 `free -m` used **1085 MiB** / available **2433 MiB**
  （total 3518）；主要 PSS：qs ~333–424 MB、niri ~87 MB、fcitx5 ~73 MB、dms ~59–104 MB、
  Xwayland ~40 MB、keyd ~36 MB、xdg portals ~25 MB、NetworkManager ~21 MB。
  无 Python 常驻后，bash 小守护均 <1 MB PSS 量级（多数四舍五入 0 MB）。
- **仍在的 Python**（都非稳态常驻）：`gemini-gnssd`（开 GNSS 才起）、`gemini-camera`、
  `gemini-radio`+skins（GTK GUI）、`md1-fs-register.py`（仅 MD1 冷启动），
  以及开机前 ~110 s 的 `gemini-forward-early-log` 内嵌 Python（五轮重发 0/5/15/30/60 s，
  RSS ~15 MB；之后退出）。继续改 C 的内存收益很小，GUI/camera 重写风险高，暂不做。
- **后续可选内存项（未动，需用户点头/单独评估）**：
  1. `xwayland-satellite` 常驻拉起 Xwayland（~40 MB PSS）；不需要 X11 程序时可禁止自启，
     但会影响 X11 兼容，暂不动；
  2. `fcitx5` ~73 MB（输入法必需）；`keyd` ~36 MB（键盘必需）；
  3. DMS/Quickshell（qs ~333–424 MB 最大项）是桌面本身，减重只能上游/禁用组件；
  4. `mem-tune.timer` 仅在开启后按时回收 file cache 到 zram，不减少当前匿名 RSS；
     zram 当前 used 0（空闲内存足够）。
