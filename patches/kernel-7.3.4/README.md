
## 2026-11-17 追加：0007..0017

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

重建方法（与 `scripts/20-prepare-kernel-gemini.sh` 一致）：

```bash
git -C sources/linux-gemini fetch --tags            # 或从 cdn.kernel.org 取 v7.3.4
git -C sources/linux-gemini checkout v7.3.4
git -C sources/linux-gemini am patches/kernel-7.3.4/*.patch
```

刷机用的版本串 = `7.3.4-gemini-g<源码树 HEAD 前 12 位>`，当前是
`7.3.4-gemini-gb1984488959a`（对应 0017）。
