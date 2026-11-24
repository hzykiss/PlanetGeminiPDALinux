# 内核滚动到 7.3.5（2026-11-19）：做了什么、怎么复现、怎么滚下一个 stable

`sources/linux-gemini` 现在是「**mainline stable v7.3.5** + linux-gemini 7.2.9 的 Gemini 支持」
的本地移植树，**41 个提交**全部在 v7.3.5 之上（`base-735..master`）。内核版本串默认是
**`7.3.5-gemini`**（不带提交号，2026-11-24 改的默认；加 `KERNEL_LOCALVERSION_SHA=1` 才得到
`7.3.5-gemini-g<源码树 HEAD 前 12 位>`），提交号始终写到 `out-gemini/kernel-source-sha.txt`。

| 内容 | 位置 |
| --- | --- |
| 基准 | `config.env` 的 `GEMINI_KERNEL_BASE=v7.3.5` / `_BASE_SHA=305486c64062…`（= `base-735` 分支） |
| 全部内核改动 | `sources/linux-gemini`（不入库，自带 git 历史，HEAD 进版本串） |
| **自包含**的补丁序列（41 个） | `patches/kernel-7.3.5/`，见该目录的 `README.md`；`0001` 是整份 delta（7.9 MB） |
| 上一代（7.3.4）的补丁 | `patches/kernel-7.3.4/`（保留作历史；它的 `0001` 没导出，所以那代不自包含） |
| 第一次 7.3.4 移植的完整配方 | `docs/KERNEL-7.3.4-PORT-CN.md` |
| 板级 DTS / 电池 dtsi | `patches/dts/`（整份覆盖，唯一权威） |

## 1. 7.3.5 相对 7.3.4 变了什么（对我们意味着什么）

- stable 点发布，改了 **466 个文件**（`git diff --name-only aa55a6b76 base-735`）：
  主要是 x86/arm64 KVM、`drivers/gpu/drm`（70 个）、nvme、xfs、smb server、iommu、
  thermal/intel、realtek/broadcom 无线 —— **没有一条是 MT6797 的**。
- 我们这棵树自己的改动是 **1057 个文件**；**两边同时碰到的只有 1 个**：
  `net/bluetooth/hci_sync.c`（stable 修的是 advertising resume，我们改的是
  `HCI_QUIRK_BROKEN_LE_FEATURES` 跳过 `LE Set Event Mask`，两处相距几百行）。
- 所以 `git rebase base-735 master` **一次过、零冲突**（reflog 里从 `rebase (start)`
  到 `rebase (finish)` 只有 pick，共 8 秒）。

结论：只要上游 stable 没碰 `drivers/{soc,mmc,net/wireless,usb,gpu/drm/mediatek,media}` 里的
MT6797 代码，滚动一个 stable 就是"重放 41 个提交 + 重编"这么简单。

## 2. 复现 / 滚到下一个 stable 的固定步骤

```bash
cd /home/hzy/plant-gemini-pda-linux

# 0) 记录当前基准（以后 --onto 用得上）
git -C sources/linux-gemini log --oneline -1 base-735          # 305486c64 v7.3.5
git -C sources/linux-gemini rev-list --count base-735..master   # 40

# 1) 取新 stable 的 vanilla tarball（cdn.kernel.org 单连接只有 ~55 KB/s，
#    用 16 路分段并行，约 5 分钟）
/usr/bin/curl -fsSL -o /tmp/l735.tar.xz \
  https://cdn.kernel.org/pub/linux/kernel/v7.x/linux-7.3.5.tar.xz
mkdir -p ~/src/gemini-7.3.5 && tar -C ~/src/gemini-7.3.5 --strip-components=1 -xf /tmp/l735.tar.xz
cd ~/src/gemini-7.3.5 && git init -q && git add -A && \
  git commit -qm "vanilla linux v7.3.5 (gregkh stable tag v7.3.5, cdn.kernel.org sha256 8f293f83d5…)"
cd /home/hzy/plant-gemini-pda-linux/sources/linux-gemini
git fetch ~/src/gemini-7.3.5 HEAD && \
  git branch -f base-735 FETCH_HEAD && git checkout base-735 && git checkout master

# 2) 重放我们的提交（干净的 fast-forward 式 rebase；有冲突就逐个合）
git rebase base-735 master

# 3) 构建内核 + 出 boot 镜像（438 s：原地 rebase，KERNEL_OUT 里的 .o 全部复用；
#    如果换到新目录则是全量重编 ≈29 分钟）
cd /home/hzy/plant-gemini-pda-linux
make prepare-gemini kernel-gemini bootimg-gemini

# 4) 重出 rootfs —— 内核版本串变了，增量门禁会主动要求 REUSE_FORCE
make rootfs-kde REUSE=1 ROOTFS_REUSE_FORCE=1        # 6m50s（含原生打包 92s）

# 5) 一次会话刷 boot + linux（必须成对！只刷 boot 会"驱动全没了"）
sudo sh -c 'echo 1000 > /sys/module/usbcore/parameters/usbfs_memory_mb'
DEVICE_PASSWORD=gemini ./scripts/81-spft-flash.sh \
  --write boot=out-gemini/gemini-boot.img \
  --write linux=out-gemini/gemini-rootfs-kde.img --reboot <设备 WiFi 地址>

# 6) 导出补丁（自包含：0001 就是整份 delta）并验证可重建
mkdir -p patches/kernel-7.3.5
git -C sources/linux-gemini format-patch base-735..master -o $PWD/patches/kernel-7.3.5/
git -C sources/linux-gemini worktree add -q --detach /home/hzy/kvfy base-735
git -C /home/hzy/kvfy am $PWD/patches/kernel-7.3.5/*.patch      # am 退出码必须 0
git -C /home/hzy/kvfy diff --stat $(git -C sources/linux-gemini rev-parse master)   # 必须为空
git -C sources/linux-gemini worktree remove --force /home/hzy/kvfy
```

## 3. 这次实测（2026-11-19）

| 项 | 结果 |
| --- | --- |
| 内核构建 | 438 s → `out-gemini/boot/Image.gz` 9.8 MB、`mt6797-gemini-pda.dtb` 86 KB |
| rootfs | `REUSE=1 ROOTFS_REUSE_FORCE=1`，**6m50s**（rootfs 容器 317 s + 原生打包 92 s），镜像里只有 `7.3.5-gemini-g6febacdb8a52` 一个模块目录 |
| 补丁重建 | 41 个补丁 am 到干净 v7.3.5 后与 `master` 的 **`git diff` 为空**（自包含，这是 7.3.4 那代做不到的） |
| 刷机 | A `192.168.88.137` **174 s**、B `192.168.88.184` **190 s**（`--write boot=… --write linux=…` 一次会话） |
| A 机 | `7.3.5-gemini-g6febacdb8a52`、`running`、0 failed、内核 err 0、背光 1023、声卡 7 个、`/dev/video*` 4 个、`/dev/gnss0`、`/dev/radio0`、摄像头抓拍正常 |
| B 机 | 同上（`running`、0 failed、内核 err 0、`/usr/lib/modules` 只有 7.3.5 一个目录、WiFi `192.168.88.184/24`） |
| `tools/device-acceptance-check.sh` | A **127 OK / 3 WARN / 0 FAIL**、B **129 OK / 1 WARN / 0 FAIL**（WARN 全是"日志里已经滚掉的识别行"：SSD2092 面板 / 触摸 / Hi-556，属陈旧日志，不是回归） |

## 4. 两个必须记住的坑

1. **只有带提交号构建时（`KERNEL_LOCALVERSION_SHA=1`）“版本串变了 = 模块目录变了”**。
   那种构建只刷 `-p boot` 而不换 `/usr/lib/modules/<新串>`，开机表现是
   "摄像头/JPEG/VDEC 节点全消失、keyd 报 `open uinput` 失败、WiFi 起不来" ——
   这不是回归，是模块版本对不上。用第 5 步的 `--write boot=… --write linux=…` 一次刷完
   （既装模块又换内核），或者先手工 `tar` 模块到设备 `/usr/lib/modules` + `depmod <新串>`。
   默认（不带提交号）版本串恒为 `7.3.5-gemini[-rel]`，改内核不再触发这件事；
   但**结构体布局类改动**（开/关 `PERF_EVENTS` 这种）仍旧必须与 rootfs 模块同批刷。
2. **增量构建只在构建输入变了才被挡住**（`out-gemini/cache/rootfs-base-kde.meta` 里含
   `KVER + build.sh + desktops/*.sh + lib.sh` 的哈希）。默认版本串不随提交变化，所以
   改内核后 `make rootfs-kde REUSE=1` 可直接过；改了脚本/包列表才会要求
   `ROOTFS_REUSE_FORCE=1`，彻底干净则全量 `make rootfs-kde`（约 19 分钟，`PACMAN_NATIVE=1`）。

## 5. 上一代（7.3.4）留下的已知状态仍然成立

A72 `pmu-a72` 标 disabled（开机时 A72 未上线，`smp_call_function_any` 无人可调）、
GPU 上限夹在 442.5 MHz、VDEC 442 MHz、battery-headroom 的双闸门、WiFi 省电 `fast` 档、
`musb` 全速经 hub 干净拒绝 —— 全部原样带过来，详见
`docs/KERNEL-7.3.4-PORT-CN.md` §5 与 `docs/KERNEL-STATUS.md`。
