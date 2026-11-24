# `patches/kernel-7.3.5/` —— 内核改动（自包含，可逐字节重建）

42 个补丁 = `sources/linux-gemini` 里 `base-735..master` 的全部提交，
用 `git format-patch base-735..master` 导出。

## 怎么用

```bash
# 干净的 stable v7.3.5（gregkh 标签 305486c64062c2e43b09861aa34e90d08ecc1a6a）
git am /path/to/plant-gemini-pda-linux/patches/kernel-7.3.5/*.patch
```

**这一代是自包含的**：`0001` 就是"把 linux-gemini 7.2.9 的 Gemini 支持（988 文件 /
+19 万行）套到 v7.3.5 上"的整份提交（7.9 MB），后面 41 个是工程自己的改动。
所以「vanilla v7.3.5 + 本目录 42 个补丁」= 刷进设备的那棵树，已实测：

```
git am patches/kernel-7.3.5/*.patch            # 退出码 0
git diff --stat <sources/linux-gemini 的 master>   # 空
```

（7.3.4 那代不是这样：它的 `0001` 没导出，所以必须先在别处手工做出"已移植树"再 am，
见 `patches/kernel-7.3.4/README.md`。以后每滚一个 stable 都按 7.3.5 这样把整份 delta 导出。）

## 条目

| 补丁 | 内容 |
| --- | --- |
| 0001 | **整份移植 delta**：7.2.9 Gemini 支持 → v7.3.5（驱动、DTS、Kconfig、defconfig） |
| 0002-0004 | 把工程自己的内核补丁落到 7.3.4 时的手工修正（bq25890 安全定时器、`chrdet` 重复资源、capture 格式、编译期 API 适配） |
| 0005-0007 | ASoC 去掉重复的 dai link、DT 删掉 3-cell `pmu` 节点、电量计 latch 后重试 |
| 0008-0014 | A72 late-cpu admission（7.3.4 新增的 BBML3 / NVIDIA OLYMPUS 1027 能力分类，含两个临时诊断提交及其清理） |
| 0015-0018 | ixoo 第二批（电池 headroom、microSD 采样/断电、键盘行中断、Caps Lock 灯）、A72 簇 PMU + microSD `cd-supply`、`arm_pmu` 的 `-EPROBE_DEFER` 静音、headroom 按最大功耗 policy 降档 |
| 0019-0021 | 电量计上电 OCV / 首个 headroom 事件 + VA18 归还、`phy-mtk-tphy` 调试文件只建一次、WiFi 终端故障计数器降到 `info` |
| 0022-0027 | dvfsp-handoff 的 PM 校验松动、`g_ether` 改模块（MAC 按序列号派生）、mtu3 角色/VBUS、WiFi 802.11 省电（GEN3 `CMD_ID_POWER_SAVE_MODE`）、四条开机噪音（空卡槽切电/废弃 wq/OVL blend） |
| 0028-0033 | headroom 充电器双闸门、电量计启动 OCV、`energy_model` margin 50 %、DSI 卡死自愈、VDEC 442 MHz 夹频、FM 九个频点（64 MHz SPI 时钟） |
| 0034-0036 | MUSB：这颗核心做不了 split（干净 `-ENOTSUPP`）、`force_fs` 实验开关、拒绝信息降到 warn |
| 0037-0039 | hi556 支持 SP5509 模块、WiFi 被动频道整轮被动、CCCI 导出 MD1 看门狗决策并 dump 寄存器 |
| 0040 | `battery_headroom` 加 PM notifier：挂起窗口里不再轮询已停掉的 i2c-0（消掉 s2idle 后必现的 `Transfer while suspended` WARN + 验收 FAIL） |
| 0041 | WiFi：resume 后先读 WCIR 就绪位，可选再校验（`wifi: mt6797: read the WCIR readiness bit`） |
| 0042 | 电量计：**插着充电器时不用上电 OCV**（ixoo 0853）——充着电/断电后秒开时的采样不是静置电压，会读到 1 % 让 UPower 关机 |

补丁内容按 `patches/kernel-7.3.4/README.md` 的分组说明读即可（同一批改动，只是重放到
7.3.5 上又多了 0001 这一条）。

## 版本串

内核版本名 = `7.3.5-gemini-g<源码树 HEAD 前 12 位>`，当前 **`7.3.5-gemini-g6febacdb8a52`**
（= 0039）。两台设备（A `0x22da8f3a` / B `0x5b3ff93b`）都已刷入并验收。

## 滚动到下一个 stable

`docs/KERNEL-7.3.5-PORT-CN.md` 第 2 节是固定步骤（下载 tarball → `git rebase base-735 master`
→ 构建 → `REUSE_FORCE` 重出 rootfs → `--write boot= --write linux=` 一次刷机 → 导出补丁 →
worktree `git am` 验证 diff 为空）。7.3.5 这次 rebase **零冲突**，因为 stable 只碰了 466 个文件、
与我们只重叠 1 个（`net/bluetooth/hci_sync.c`，两处相距几百行）。
