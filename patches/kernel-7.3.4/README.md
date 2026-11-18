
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
