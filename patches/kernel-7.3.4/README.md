> **历史目录（2026-11-19 起）**：现在生效的内核改动在 **`patches/kernel-7.3.5/`**
> （基座 v7.3.5，39 个补丁，**自包含**：`0001` 就是整份移植 delta，可直接 `git am` 到干净
> v7.3.5 上）。本目录是上一代（基座 v7.3.4）的导出补丁，只作历史与对比；
> 它的 `0001` 没导出，所以**不能**单独 am 到干净 v7.3.4 上。
> 滚到新 stable 的步骤见 `docs/KERNEL-7.3.5-PORT-CN.md`。

## 2026-11-17 追加：0007..0020

0001-0006 是 7.3.4 首次移植时导出的；0007 以后是移植之后在 `sources/linux-gemini`
里直接改出来的提交，同样用 `git format-patch` 导出，保证「仓库里的补丁 + 上游 v7.3.4」
能重建出刷进设备的那个内核：

| 补丁 | 内容 |
| --- | --- |
| 0007-0013 | A72 late-cpu admission（7.3.4 新增的 BBML3 / NVIDIA OLYMPUS 1027 能力分类，含两个临时诊断提交与其清理） |
| 0014 | ixoo 第二批：电池 headroom、microSD 采样/断电、键盘行中断、Caps Lock 灯等 |
| 0015 | A72 簇 PMU（延迟探测重试 + 平台总线重扫）、microSD `cd-supply` 脉冲限速 |
| 0016 | `arm_pmu` 对 `-EPROBE_DEFER` 不再打 `failed to probe PMU!` 错误 |
| 0017 | `battery-headroom` 按当前功耗最大的 policy 降档（不把 A72 砍到 338 MHz） |
| 0018 | ixoo 0795/0796（电量计：首个 headroom 也发事件、上电 OCV 锚点）+ `VA18` 用 devm action 归还 |
| 0019 | `phy-mtk-tphy`：debugfs 文件每 instance 只建一次（每次唤醒少 6 条 err） |
| 0020 | WiFi 终端故障时的每队列计数器降到 `dev_info`（一次唤醒 18 条 err → 1 条） |

重建方法（**两步，缺一不可**）：

1. 先按 `docs/KERNEL-7.3.4-PORT-CN.md` 把 `georgewhewell/linux-gemini` 的
   `gemini-7.2.9` delta（`git diff --binary` 出来的 988 个文件）套到 **v7.3.4**
   （`GEMINI_KERNEL_BASE=v7.3.4` / `_BASE_SHA=d50d994bffa3`）上，手动合掉 14-16 个
   `.rej`——**这一步的产物不在本目录里**（它是整棵树的移植，不是补丁）；
2. 在那棵树上依次 `git am patches/kernel-7.3.4/0001..0020`。

所以本目录的补丁是**相对"已移植树"**的增量，不能直接 `am` 到干净 v7.3.4 上
（这一点常被误读）。`0001-0020` 全部按顺序 am 完 = 当前 `sources/linux-gemini` 的 HEAD。

刷机用的版本串 = `7.3.4-gemini-g<源码树 HEAD 前 12 位>`，当前是
`7.3.4-gemini-g4d1cfa090879`（对应 0020，2026-11-17 11:0x 已刷 A 机）。

## 2026-11-18 追加：0021..0032

同样是移植之后在 `sources/linux-gemini` 里直接改出来的提交，`git format-patch` 导出
（`4d1cfa090..HEAD`）。现在 **给设备刷的内核 = 已移植树 + `0001..0032` 全部 am 完的 HEAD**
（`8cecd13ac`，版本串 `7.3.4-gemini-g8cecd13acaf1`，两台都已刷）。

| 补丁 | 内容 |
| --- | --- |
| 0021 | dvfsp-handoff：PM 校验失败不再让整机永久睡不了（开机 4 s 就合盖的竞态） |
| 0022 | gemini_defconfig：`g_ether` 改成模块（USB gadget 的 MAC/序列号按 eMMC 序列号每台不同） |
| 0023/0024 | mtu3：角色已是 device 时也要启动 gadget；VBUS 到过时注册即拉 D+（g_ether 变模块后 usb0 一直 NO-CARRIER 的两个真因） |
| 0025 | WiFi 802.11 省电（GEN3 `CMD_ID_POWER_SAVE_MODE`，`power_save` 参数，实测省 ~27% 电流） |
| 0026 | 四条开机噪音：空卡槽不再切 VMCH、两处 `system_wq`/`system_unbound_wq` 改新名字、OVL 声明 blend_modes |
| 0027 | battery-headroom 的充电器加成加两道闸门（`charger_max_ua` 1.2 A / `charger_floor_uv` 3.7 V），插电时 A72 可到 1.68 GHz |
| 0028 | 电量计把开机 OCV 计入学习（上游 0823；本机被 OCV 可信性闸门挡住，等价 no-op，但代码对齐上游） |
| 0029 | battery-headroom 的能量模型余量 30% → 50%（上游 2c0f6ed1，代价约一档频率） |
| 0030 | mtk_dsi：`DSI_BUSY` 卡住时自愈（写 0 到 DSI_START、复位引擎/DPHY、重跑 lane_ready，再失败才返回 -EBUSY）——**X11 旋转卡死 DSI 的修复** |
| 0031 | mt6797-vdec：时钟夹在安全上限 442 MHz（500 MHz 一解码就硬挂整机，缺 MMDVFS 抬 Vcore） |
| 0032 | radio-mt6797：九个频点（90.9–91.2 / 103.8–104.2 MHz）需要的 64 MHz 公共 SPI 时钟切换 |

## 2026-11-19 追加：0033..0034（MUSB split）

用户把 4 口 hub + TF 读卡器 + 2.4G 接收器接到右侧 USB-C 后，用 ftrace 的
`musb_log` tracepoint 拿到了决定性证据：全速设备经高速 hub 时，驱动把 hub 地址/端口
正确写进 `TXHUBADDR/TXHUBPORT`（`--> hw0 spd2 dev0 ep0out h_addr02 h_port04`），
SETUP 也发了（`Start TX0 pio`），但硬件 40 µs 内就把 `CSR0` 的 ERROR 位置起
（`<== csr0 0010` = `MUSB_CSR0_H_ERROR`）→ 内核看到 `-EPROTO(-71)`。
同 hub 的高速读卡器全程正常，hub 在 Windows 上也带得动全速设备
⇒ **这颗 MUSB 核心做不了 split 事务**，`has_tt = 1` 只是声称。

| 补丁 | 内容 |
| --- | --- |
| 0033 | `musb_hdrc.split_supported`（默认 0）：全速/低速设备挂高速 hub 时 `urb_enqueue` 直接回 `-ENOTSUPP`，usbcore 立即停止重试 → **不再 attempt power cycle**（那个 hub 共享取电，以前每次插全速设备都会把同 hub 的读卡器断电重枚举）。另加实验开关 `force_fs` |
| 0034 | `force_fs` 挪出 `CONFIG_MUSB_PIO_ONLY` 块（本板 PIO-only，否则参数根本不注册）；端口复位时按它重设 HSENAB/HSMODE。**实测清这两位不阻止高速协商**（hub 仍 480M，随后报 `parent hub has no TT`），所以 `force_fs` 保持默认关，正常做法是全速设备直插 |
| 0035 | 拒绝信息从 `dev_err_once` 降到 `dev_warn_once`（设备不支持不是故障，别让开机日志常驻红字），并把 `force_fs` 的提示从文案里去掉 |

⚠️ 排查提示：`musb_dbg()` 只发 tracepoint、**不**打 printk，所以
`dynamic_debug` 里 `file musb_host.c +p` 看不到这些行；要用
`echo 1 > /sys/kernel/debug/tracing/events/musb/enable`。
触发重枚举用 `USBDEVFS_RESET` 复位 hub（ioctl 0x5514），别用 `usb1-port1/disable`
（那样 hub 会枚举不出来）。

当前刷机用的版本串：`7.3.4-gemini-g8634e6576002`（= 0035 之后的 HEAD）。
0033..0035 已按「am 到 `8cecd13ac`」验证过：与刷机内核逐字节一致（`git diff` 为空）。

## 2026-11-19 追加：0036..0037（照抄 georgewhewell 的 codex 分支）

| 补丁 | 内容 |
| --- | --- |
| 0036 | `media: hi556` 支持 SiliconFile **SP5509** 模块：`hi556_config` 抽象（per-module 的 `analog_gain_reg`/`exposure_min`/`exposure_margin`/`supports_digital_gain`/`sequential_power`）+ SP5509 寄存器表与 2592×1944@440MHz、1296×972@220MHz、640×480@110MHz 三个模式 + 组保持写（`0x0046`）；另加 `config_override` 参数、DT 链路频率告警不 fail、时钟按名取不到时退回第一个。来源：`codex/mt6797-seninf-mainline-20260902` 的 419fa91/9ffdd7d/018e57d/c09e814 |
| 0037 | `wifi: mt6797` 被动频道（`IEEE80211_CHAN_NO_IR`，即 DFS/室内）整轮走被动扫描。来源：`01c9480`（原在 `main.c` 的发送路径，我们树里对应 `radio.c` 的 `mt6797_radio_scan_probe()`） |

刷机用的版本串现在是 `7.3.4-gemini-g46964cf8582b`（= 0037 之后的 HEAD，两台已刷）。

## 2026-11-19 下午追加：0038（MD1 看门狗决策可配 + 寄存器证据）

| 文件 | 内容 |
| --- | --- |
| `0038-net-wwan-mt6797-ccci-export-the-MD1-watchdog-decisio.patch` | `mtk_mt6797_ccci` 新增 `wdt_fatal` 模块参数（默认 true，保持厂商语义）；false 时打印 `MD_RGU`/`L1_RGU`/boot status 并重写厂商禁用钥匙后继续。probe 建三处只读映射。 |

配套的用户态（同一次提交，主仓库）：`tools/device/md1-fs-register.py`、
`rootfs/overlay-linux-gemini/usr/local/bin/gemini-md1`、`gemini-md1.service`、
`/etc/gemini/md1.conf`、`gemini-cell` 接上 `gemini-md1`。
冷启动链路本身（EMI-MPU/PMIC/SPM/boot vector/CCCI）在这之前就已经在树里，
这条补丁只是让"调制解调器健康时的 WDT IRQ"不再被误判成链路死亡。
