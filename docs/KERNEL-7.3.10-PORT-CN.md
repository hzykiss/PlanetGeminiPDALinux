# 内核滚动到主线 stable v7.3.10（2026-12-20）

本页记录从 **v7.3.6** 滚到 **v7.3.10** 的复现步骤、冲突处理和落地内容。
上一代基线/移植细节见 [KERNEL-7.3.6-PORT-CN.md](KERNEL-7.3.6-PORT-CN.md)；7.3.6
之前的整棵 fork 是怎么来的见 `docs/KERNEL-7.3.4-PORT-CN.md` 与 `KERNEL-7.3.5-PORT-CN.md`。

## 基线

| 项 | 值 |
| --- | --- |
| 版本 | Linux **v7.3.10**（gregkh stable，tag 提交 `ea5adf2e9e933a41805de530979d773340ee0cc0`） |
| tarball | `linux-7.3.10.tar.xz`，162,733,828 B，sha256 `42d0e97a7573f377b98f372b69a71c4e7551c9694937134f076d4961030a1` |
| 本地 vanilla 提交 | `8d80ca1f37129583f77d91799c808a29a45a9b86`（`/home/hzy/src/gemini-7.3.10`，`git init` + 单提交） |
| 移植树分支 | `sources/linux-gemini` 的 `base-7310`（= vanilla 提交）→ `master` |
| 当前提交数 | `base-7310..master` = **55** 个提交（原 52 个 Gemini 提交 + 3 个本地新合入的 ixoo 修复） |
| 版本名 | 默认 **`7.3.10-gemini`**；`KERNEL_LOCALVERSION_SHA=1` 才是 `7.3.10-gemini-g<sha12>` |
| 自包含补丁 | `patches/kernel-7.3.10/`（55 个 `git format-patch`，`0001` 是整份移植 delta） |

`config.env` 的 `GEMINI_KERNEL_BASE=v7.3.10` / `GEMINI_KERNEL_BASE_SHA=8d80ca1f...` 是权威；
改完版本串不要忘记把 `patches/kernel-7.3.10/` 和文档一起更新。

## 下载 stable（主机）

`cdn.kernel.org` 单连接约 55 KB/s，用 Range 并行脚本下载（本次 `/home/hzy/src/dl-par.sh`
16 路，约数分钟）；下载后必须和 `sha256sums.asc` 里的值比对：

```bash
curl -fsSL https://cdn.kernel.org/pub/linux/kernel/v7.x/sha256sums.asc | grep 'linux-7.3.10.tar.xz'
curl -fsSL https://cdn.kernel.org/pub/linux/kernel/v7.x/ChangeLog-7.3.10 | head
# 解包到独立目录，做成 vanilla git 仓库（rebase 的“上游提交”必须是本地 commit）
mkdir -p ~/src/gemini-7.3.10 && tar -C ~/src/gemini-7.3.10 --strip-components=1 -xf ~/src/linux-7.3.10.tar.xz
git -C ~/src/gemini-7.3.10 init -q && git -C ~/src/gemini-7.3.10 add -A && \
  git -C ~/src/gemini-7.3.10 commit -qm 'Linux 7.3.10'
git -C ~/src/gemini-7.3.10 rev-parse HEAD   # 8d80ca1f...（在本地 init 后生成的提交号）
```

## 把 52 个 Gemini 提交重放到新 stable 上

```bash
cd sources/linux-gemini
git fetch ~/src/gemini-7.3.10 master:base-7310
git branch -f pre-7310 master          # 回退保险：旧 7.3.6 树
git rebase --onto base-7310 base-736 master
# 解决冲突后 git add … && git rebase --continue；完成后：
git log --oneline base-7310..master | wc -l   # 应为 52（重放完原来的全部提交）
```

本次 52 个提交只有 **2 处**冲突（其余自动合并）：

1. `drivers/input/keyboard/matrix_keypad.c`：7.3.10 已把 suspend/resume 重构成
   `guard(&input_dev->mutex)` + `input_device_enabled(input_dev)` 的锁保护结构。
   保留 7.3.10（base）的新结构，本地自适应轮询改动自动在别的 hunk 合并。
2. `drivers/mmc/core/queue.c`：7.3.10 已包含我们原来的 single-block 修复（注释
   `the request PDU is reused: don't inherit single-block recovery` 和
   `req_to_mmc_queue_req(req)->flags = 0`）。采用 base 版本，重放提交其余 hunk 保留。

**不要做**：`git rebase base-7310 master` 而不带 `--onto base-736`——本地 `base-7310`
与旧 fork 是不同历史，会把 vanilla 的 7.3.4/7.3.5 提交再重放一遍产生大量 add/add 冲突。

## 本轮合入的三个 ixoo 修复（2026-12-20）

来自 `ixoo/gemini-pda-linux`（patch series 1055 / 1040 / 1038，分别改写为本地提交并导出到
`patches/kernel-7.3.10/0053..0055`）：

- `9a9cc39b3` / **0053**：`power: supply: mt6351-fuel-gauge` 在 rest 窗口末尾开始带载时结束
  rest 判定（`MT6351_FG_REST_DV_UV`）；修高电量拔充电器容量 85% → 74% 的跳变。
- `935976634` / **0054**：`drm/mediatek: mtk_disp_ovl` 在 probe 停掉 bootloader 留下的
  overlay，轮询 `FLOW_CTRL_DBG` 等它真正 idle；避免 LK 遗留 OVL 干扰后续 commit。
- `5aeaf5dda` / **0055**：`iommu/mediatek` 空指针防御（map/iotlb_sync/iova_to_phys）以及
  DT reserved regions 追加（`regionid < 0` 走 `dt_regions` + `iommu_dma_get_resv_regions`）。

不搬 ixoo 的 SODI / 新 `spm-sleep` 全套、WiFi mac80211 重写、BT 新 `btmt6797` 与 MUSB 改动
（架构差异大/无对应硬件或已本地等价，原因见 `docs/IXOO-REFERENCE-CN.md` 与本轮调研）。

## 构建与验证

```bash
make bootimg-gemini         # 版本变了会在 out-gemini 下整份重编；首次可跑 30+ 分钟
make rootfs-niri REUSE=1 ROOTFS_REUSE_FORCE=1   # 内核模块目录名随版本变 = 必须重建镜像
make manifest-check && make manifest-check-rootfs
```

- 自包含补丁验证（干净 v7.3.10 + 全部 55 个 `git am` 的 tree 应等于
  `sources/linux-gemini` 的 `master^{tree}`）：

```bash
git -C ~/src/gemini-7.3.10 worktree add -q --detach /home/hzy/verify-7310 HEAD
git -C /home/hzy/verify-7310 config user.email x@y
git -C /home/hzy/verify-7310 config user.name x
git -C /home/hzy/verify-7310 am "$PWD"/patches/kernel-7.3.10/*.patch
# 两边应输出同一个 tree hash：
git -C /home/hzy/verify-7310 rev-parse 'HEAD^{tree}'
git -C sources/linux-gemini rev-parse 'master^{tree}'   # 本次 c2993658eb5888b259e45d2cdfd07b4f89c58b46
git -C ~/src/gemini-7.3.10 worktree remove --force /home/hzy/verify-7310
```

- 刷机：U-Boot 布局 **p22 = 引导器不变**，内核刷 `boot2/p30`、rootfs 刷 `linux/p29`
  一次成对进行：
  `DEVICE_PASSWORD=gemini ./scripts/81-spft-flash.sh --write boot2=out-gemini/gemini-boot.img --write linux=out-gemini/gemini-rootfs-niri.img --reboot 192.168.88.184`
  （`usbcore.usbfs_memory_mb` 先设 1000）。
- 刷后验收：`uname -r` = `7.3.10-gemini`、`systemctl is-system-running=running`、0 failed、
  WiFi/IP、摄像头、JPEG/VDEC、niri+DMS、电量计不出现 -110、`/dev/video*`、`tools/device-acceptance-check.sh`。


## 本次实测结果（2026-12-20 16:xx）

- `make bootimg-gemini`：版本变更新树整编，产物 12,150,784 B（sha256
  `e97914ed6a368779d91424f6c80d53986d4b55ed8467315b69d00b5b742752ea`）。
- `DESKTOP=niri make rootfs-niri REUSE=1 ROOTFS_REUSE_FORCE=1`（4m38s）：desktop_post 在
  容器内 `niri validate` + 语义断言通过；清除旧 7.3.5 release 残留后 repack，
  `gemini-rootfs-niri.img`（sha256 `3fefb0e16870a9eb5e2dcbee70885f1954e9cf968337042323fd1577a8ffc375`）。
- B 机 `--write boot2=... --write linux=...` 一次刷入 170 s；重启后 `7.3.10-gemini`、running、
  0 failed、WiFi/USB/摄像头/VDEC/音频/显示/niri+DMS 全部正常；VDEC H.264 640x360 硬件与软解
  MD5 一致；`gemini-suspend test 20` 通过；`tools/device-acceptance-check.sh` 129 OK / 2 WARN / 0 FAIL。
- 说明：`make bootimg-gemini-release` / 7.3.10 release 变体本次未重编（旧 7.3.5 release 模块已从镜像
  与 out 目录清理）；后续需要 release 时再单独 `make bootimg-gemini-release`。
