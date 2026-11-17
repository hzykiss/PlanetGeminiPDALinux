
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
