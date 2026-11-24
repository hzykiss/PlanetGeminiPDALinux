# `patches/kernel-7.3.6/` —— 内核改动（自包含，可逐字节重建）

42 个补丁 = `sources/linux-gemini` 里 `base-736..master` 的全部提交，
用 `git format-patch base-736..master` 导出。

## 怎么用

```bash
# 干净的 stable v7.3.6（7a6845e5066577bd58b5b98aa38b009b35d75ffe）
# 官方 tarball：https://cdn.kernel.org/pub/linux/kernel/v7.x/linux-7.3.6.tar.xz
# 162613036 字节，
# sha256 8183d475a76a0faffa92d6cd500af421f589dfd0300a0f1060bb875e11d45723
git am /path/to/plant-gemini-pda-linux/patches/kernel-7.3.6/*.patch
```

**这一代是自包含的**：`0001` 就是"把 linux-gemini 7.2.9 的 Gemini 支持（988 文件 /
+19 万行）套到 v7.3.6 上"的整份提交（7.9 MB），后面 41 个是工程自己的改动。
所以「vanilla v7.3.6 + 本目录 42 个补丁」= 刷进设备的那棵树。

## 这一代和 7.3.5 的差别（冲突都集中在 0001）

v7.3.5→v7.3.6 上游改了 2508 个文件，我们的 delta 涉及 1057 个，重迭 21 个
（panfrost 七个、irq-gic-v3、opp/of、pwm-mtk-disp、pstore/ram、bluetooth 四个、
clk/mediatek/reset.h、kernel/dma/direct.c、lib/Kconfig.debug、mm/slub.c、
vendor-prefixes.yaml、mt6797-afe-clk.c）。19 个自动合上，只有两个冲突：

1. `drivers/gpu/drm/panfrost/*`：v7.3.6 把 `panfrost_gpu_power_on()` 和
   `panfrost_device_reset()` 改成了 `void`（soft_reset 仍返回 int），并把
   `panfrost_device_reset(pfdev, bool enable_job_int)` 重排成
   `guard(rwsem_write)` → soft_reset → power_on → mmu_reset → jm_reset_interrupts →
   (可选) jm_enable_interrupts → perfcnt_reset。我们的 `panfrost_gpu_prepare_power_on()`
   （调 `pfdev->comp->vendor_power_on`）保留，仍放在 soft_reset 之前；函数签名跟着上游
   改成 void，失败只 `dev_err` 不再中断流程（`err_reset:` 标签随之删除）。
2. `sound/soc/mediatek/mt6797/mt6797-afe-clk.c`：冲突纯粹是我们 7.2.9 delta 里的
   错误标签重命名（`CLK_INFRA_SYS_AUDIO_ERR` → `disable_infra_audio` 等），
   直接取上游（`git checkout --ours`），delta 更小。

## 怎么滚到下一个 stable

见 `docs/KERNEL-7.3.6-PORT-CN.md`（`git rebase --onto base-73x base-736 master`，
不能直接 `git rebase base-736 master`——prep 树是 `git init` 出来的无关历史）。
