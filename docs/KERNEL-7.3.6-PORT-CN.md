# 内核滚动到 7.3.6（2026-11-24）：做了什么、怎么复现、怎么滚下一个 stable

`sources/linux-gemini` 现在是「**mainline stable v7.3.6** + linux-gemini 7.2.9 的 Gemini 支持」
的本地移植树，**42 个提交**全部在 v7.3.6 之上（`base-736..master`）。内核版本串默认
**`7.3.6-gemini`**（不带提交号，2026-11-24 起；`KERNEL_LOCALVERSION_SHA=1` 才得到
`7.3.6-gemini-g<源码树 HEAD 前 12 位>`），提交号始终写到 `out-gemini/kernel-source-sha.txt`。

| 内容 | 位置 |
| --- | --- |
| 基准 | `config.env` 的 `GEMINI_KERNEL_BASE=v7.3.6` / `_BASE_SHA=7a6845e50665…`（= `base-736` 分支） |
| vanilla tarball | `~/src/gemini-7.3.6`，`cdn.kernel.org` 的 `linux-7.3.6.tar.xz`，sha256 `8183d475a76a0faffa92d6cd500af421f589dfd0300a0f1060bb875e11d45723`（对过 `…/v7.x/sha256sums.asc`） |
| 全部内核改动 | `sources/linux-gemini`（不入库，自带 git 历史，HEAD 进版本串） |
| **自包含**的补丁序列（42 个） | `patches/kernel-7.3.6/`，见该目录的 `README.md`；`0001` 是整份 delta（7.9 MB） |
| 上一代（7.3.5）的补丁与该次实测 | `patches/kernel-7.3.5/`、`docs/KERNEL-7.3.5-PORT-CN.md`（保留作历史） |
| 第一次移植（7.3.4）的完整配方 | `docs/KERNEL-7.3.4-PORT-CN.md` |
| 板级 DTS / 电池 dtsi | `patches/dts/`（整份覆盖，唯一权威） |

## 1. 7.3.6 相对 7.3.5 变了什么（对我们意味着什么）

- stable 点发布，改了 **2508 个文件**（`git diff --stat base-735 base-736`：
  +48194 / −18040）。我们这棵树自己的改动是 **1057 个文件**，
  **两边同时碰到 21 个**（7.3.4→7.3.5 那次只有 1 个）：

  ```
  Documentation/devicetree/bindings/vendor-prefixes.yaml
  drivers/bluetooth/Makefile
  drivers/clk/mediatek/reset.h
  drivers/gpu/drm/panfrost/{panfrost_devfreq,panfrost_device,panfrost_device.h,
                            panfrost_drv,panfrost_gpu,panfrost_job,panfrost_mmu}.c/h
  drivers/irqchip/irq-gic-v3.c
  drivers/opp/of.c
  drivers/pwm/pwm-mtk-disp.c
  fs/pstore/ram.c
  include/net/bluetooth/hci.h
  kernel/dma/direct.c
  lib/Kconfig.debug
  mm/slub.c
  net/bluetooth/{hci_event,hci_sync}.c
  sound/soc/mediatek/mt6797/mt6797-afe-clk.c
  ```

- 实际**只有 4 个文件真的冲突**（其它 17 个 git 自动合并，`kernel/dma/direct.c`、
  `mm/slub.c`、`lib/Kconfig.debug`、`fs/pstore/ram.c`、`irq-gic-v3.c`、`drivers/opp/of.c`
  等都在内），而且全部集中在**第 1 个提交**（`gemini: apply linux-gemini 7.2.9 delta
  onto v7.3.4`）里 —— 也就是说"移植 delta"这一层要手工合一次，后面 41 个提交
  （工程自己的改动）全部干净重放。

### 1.1 四处冲突怎么合的（下次大概率还会遇到同一批）

1. **`drivers/gpu/drm/panfrost/`（真改动，不是文本冲突）**：7.3.6 把
   `panfrost_gpu_power_on()` 和 `panfrost_device_reset()` 都改成了 **`void`**
   （错误只在内部 `dev_err`，不再向上返回），`panfrost_device_reset()` 改成
   `guard(rwsem_write)(&pfdev->reset.lock)` + `panfrost_gpu_soft_reset()`（仍返回 int）
   + `panfrost_gpu_power_on()` + mmu/jm/perfcnt 重置；`panfrost_gpu_init()` 的尾部
   改成"`panfrost_gpu_power_on(pfdev); return 0;`"。
   我们的 delta 加的是 `panfrost_gpu_prepare_power_on()`（`comp->vendor_power_on`
   钩子，MT6797 的 GPU 上电要过 SCPSYS/LDO，返回 int）。
   **合法：保留上游的 `void` 签名与调用顺序，只把我们的钩子插在 `soft_reset` 之前**，
   钩子的错误用 `dev_err` 记录（不能返回）。连带三处调用点改成不接收返回值：
   `panfrost_device_runtime_resume()`（并删掉不再使用的 `err_reset:` 标签）、
   `panfrost_job.c` 的 `panfrost_device_reset(pfdev, false)`。
2. **`sound/soc/mediatek/mt6797/mt6797-afe-clk.c`（纯改名冲突）**：我们的 fork 把错误
   标签从 `CLK_INFRA_SYS_AUDIO_ERR` / `CLK_INFRA_SYS_AUD_26M_ERR` / `CLK_MUX_AUDIO_ERR`
   改成了 `disable_infra_audio` / `disable_infra_audio_26m` / `disable_mux_audio`。
   **合法：取上游（`CLK_*_ERR`）**——纯审美，减少我们与上游的差异面。
3. `Documentation/devicetree/bindings/vendor-prefixes.yaml`、`drivers/bluetooth/Makefile`、
   `include/net/bluetooth/hci.h` 等只在**第一个提交**里被同段上下文夹到，取上游即可
   （我们的改动在别的行）。
4. `net/bluetooth/hci_sync.c`（7.3.5 那次唯一重叠的文件）这次自动合并成功。

## 2. 复现 / 滚到下一个 stable 的固定步骤

```bash
cd /home/hzy/plant-gemini-pda-linux

# 0) 记录当前基准
git -C sources/linux-gemini log --oneline -1 base-736
git -C sources/linux-gemini rev-list --count base-736..master      # 42

# 1) 取新 stable 的 vanilla tarball
#    ⚠ cdn.kernel.org 单连接只有 ~55 KB/s：用 16 路 Range 并行（16×~10 MB，约 40 s）
#    ⚠ 拼接必须按数值顺序：cat part* 会把 part10 排在 part2 前面 → sha256 对不上（踩过）
#    ⚠ .../v7.x/sha256sums.txt 对 7.3.6 返回 404，用 .../v7.x/sha256sums.asc（PGP 明文签名，
#      里面同样是 "sha256  filename" 列表，共 208 条）
/tmp/par.sh https://cdn.kernel.org/pub/linux/kernel/v7.x/linux-7.3.6.tar.xz /tmp/l736.tar.xz 16
sha256sum /tmp/l736.tar.xz        # 必须等于 sha256sums.asc 里那一行

mkdir -p ~/src/gemini-7.3.6 && tar -C ~/src/gemini-7.3.6 --strip-components=1 -xf /tmp/l736.tar.xz
cd ~/src/gemini-7.3.6 && git init -q && \
  git -c user.name=hzy -c user.email=hzy@localhost add -A && \
  git -c user.name=hzy -c user.email=hzy@localhost commit -qm \
  "vanilla linux v7.3.6 (gregkh stable tag v7.3.6, cdn.kernel.org sha256 8183d475…)"

cd /home/hzy/plant-gemini-pda-linux/sources/linux-gemini
git fetch -q ~/src/gemini-7.3.6 HEAD && git branch -f base-736 FETCH_HEAD

# 2) 先看两边重叠（预测冲突面）
comm -12 <(git diff --name-only base-735 base-736 | sort) \
         <(git diff --name-only base-735 master | sort)

# 3) 重放我们的提交 —— 必须用 --onto！
git rebase --onto base-736 base-735 master
```

> ⚠ **`git rebase base-736 master` 是错的**：vanilla tarball 仓库是 `git init` 的新历史，
> `base-736..master` 会把 `aa55a6b76`（vanilla 7.3.4）和 `305486c64`（vanilla 7.3.5）
> 两个提交也重放进去，一上来就在 `tools/`、`Documentation/` 几百个文件上冲突。
> 正确写法永远是 `--onto <新基准> <旧基准> master`。

```bash
# 4) 构建内核 + boot 镜像（原地 rebase，KERNEL_OUT 里未变文件的 .o 会被复用）
cd /home/hzy/plant-gemini-pda-linux
make prepare-gemini kernel-gemini bootimg-gemini

# 5) 重出 rootfs —— KVER 变了（7.3.5 → 7.3.6），增量门禁会要求 REUSE_FORCE
make rootfs-kde REUSE=1 ROOTFS_REUSE_FORCE=1

# 6) 一次会话刷 boot + linux（必须成对：模块目录随 KVER 变）
sudo sh -c 'echo 1000 > /sys/module/usbcore/parameters/usbfs_memory_mb'
DEVICE_PASSWORD=gemini ./scripts/81-spft-flash.sh \
  --write boot=out-gemini/gemini-boot.img \
  --write linux=out-gemini/gemini-rootfs-kde.img --reboot <设备 WiFi 地址>

# 7) 导出补丁（自包含：0001 是整份 delta）并验证可重建
mkdir -p patches/kernel-7.3.6
git -C sources/linux-gemini format-patch base-736..master -o $PWD/patches/kernel-7.3.6/
git -C sources/linux-gemini worktree add -q --detach /tmp/kvfy base-736
git -C /tmp/kvfy am $PWD/patches/kernel-7.3.6/*.patch     # 退出码必须 0
git -C /tmp/kvfy diff --stat $(git -C sources/linux-gemini rev-parse master)  # 必须为空
git -C sources/linux-gemini worktree remove --force /tmp/kvfy
```

## 3. 这次实测（2026-11-24）

| 项 | 结果 |
| --- | --- |
| tarball | 162 613 036 B，sha256 `8183d475…` 与 `sha256sums.asc` 一致（16 路并行约 40 s） |
| stable delta | 2508 文件 / +48194 −18040；与我们重叠 21 个，真冲突 4 个（都在第一个提交里） |
| rebase | `--onto base-736 base-735 master`：42 个提交，只有第 1 个需要手工合（见 §1.1） |
| 内核构建 | 见 `docs/KERNEL-STATUS.md` 的 7.3.6 段（原地 .o 复用，全量 2508 文件重编） |
| rootfs | `REUSE=1 ROOTFS_REUSE_FORCE=1`（KVER 变了） |
| 补丁重建 | 49 个补丁 am 到干净 v7.3.6 后与 `master` 的 `git diff` 为空 |

## 4. 三个必须记住的坑

1. **下载拼接顺序**：`cat "$out".part*` 是字典序（part0, part1, part10…part15, part2…），
   16 路分段必须用 `for i in $(seq 0 15); do cat "$out.part$i"; done`，
   否则文件大小对、sha256 全错（本次第一次就踩到：`a1930282…` vs 正确的 `8183d475…`）。
2. **sha256sums 的位置**：`.../v7.x/sha256sums.txt` 对 7.3.6 是 404，
   `.../v7.x/sha256sums.asc` 是 `BEGIN PGP SIGNED MESSAGE` 的明文清单，可以直接 grep。
3. **版本串变了 = 模块目录变了**：`7.3.5-gemini` → `7.3.6-gemini`，只刷 `-p boot` 会看到
   "摄像头/JPEG/VDEC 节点全消失、keyd 报 `open uinput` 失败、WiFi 起不来"的假故障
   —— 必须走第 6 步的 `--write boot=… --write linux=…` 一次刷完。

## 5. 上一代留下的已知状态仍然成立

A72 `pmu-a72` 标 disabled、GPU 上限夹 442.5 MHz、VDEC 442 MHz（500 MHz 会硬挂）+
后台线程去瓦片、`battery-headroom` 双闸门（`charger_max_ua`/`charger_floor_uv`）+
`fallback_ua=1000000`、电量计插充电器时跳过上电 OCV、WiFi 省电 `fast`、
MUSB 全速经 hub 干净拒绝（`-ENOTSUPP`）、键盘自适应轮询（20 ms / 空闲 100 ms）
—— 全部原样带过来，详见 `docs/KERNEL-7.3.5-PORT-CN.md` §4 与 `docs/KERNEL-STATUS.md`。
