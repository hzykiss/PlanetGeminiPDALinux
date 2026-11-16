# 内核 7.3.4 移植：可复现步骤

`sources/linux-gemini` 现在是「**mainline stable v7.3.4** + linux-gemini 7.2.9 的 Gemini
支持」的本地移植树（自带 git 历史，**内核版本名带它的 HEAD 提交号**）。
`sources/` 是 gitignore 的，所以仓库里存放的是"怎么造出这棵树"的配方 + 移植期间的修正补丁：

| 内容 | 位置 |
| --- | --- |
| 移植后仍在改的补丁（6 个） | `patches/kernel-7.3.4/0001..0006-*.patch`（`format-patch` 产物，按序 `git am`） |
| 工程自己的内核补丁（105 个在用） | `patches/kernel/`（由 `scripts/20-prepare-kernel-gemini.sh` 套用） |
| 板级 DTS | `patches/dts/mt6797-gemini-pda-linux-gemini.dts`（唯一权威，整份覆盖） |
| 基准 | `config.env` 的 `GEMINI_KERNEL_BASE=v7.3.4` / `_BASE_SHA=d50d994bffa3` |

## 1. 取源码

```bash
# vanilla stable（GitHub 克隆被限速，用 cdn.kernel.org；单连接也只有 ~55 KB/s，
# 用 16 路分段并行下，约 5 分钟）
/usr/bin/curl -fsSL -o /tmp/l734.tar.xz \
  https://cdn.kernel.org/pub/linux/kernel/v7.x/linux-7.3.4.tar.xz
mkdir -p ~/src/gemini-7.3.4 && tar -C ~/src/gemini-7.3.4 --strip-components=1 -xf /tmp/l734.tar.xz
cd ~/src/gemini-7.3.4 && git init -q && git add -A && git commit -qm "vanilla linux v7.3.4"

# fork（blobless，不 checkout，省 1.5 GB）
git clone -q --filter=blob:none --no-checkout https://github.com/georgewhewell/linux-gemini.git /tmp/lg
git -C /tmp/lg fetch -q --filter=blob:none origin gemini-7.2.9
git -C /tmp/lg fetch -q --filter=blob:none origin v7.2.9   # 或本地解一份 vanilla 7.2.9 当 up-7.2.9
git -C /tmp/lg diff --binary up-7.2.9 FETCH_HEAD > /tmp/gemini-delta.patch   # 988 文件 / 7.5 MB
```

## 2. 套 delta + 解 reject

```bash
cd ~/src/gemini-7.3.4
git apply --reject --whitespace=nowarn /tmp/gemini-delta.patch   # 只剩 14~16 个 *.rej
# 逐个手工合（2026-11-16 那次的经验写在 docs/KERNEL-STATUS.md 与 AGENTS.md）
rm -f $(find . -name '*.rej')
git add -A && git commit -m "gemini: apply linux-gemini 7.2.9 delta onto v7.3.4"
```

## 3. 套工程的内核改动

```bash
cd ~/src/gemini-7.3.4
git am /home/hzy/plant-gemini-pda-linux/patches/kernel-7.3.4/*.patch
```

这一步包含：105 个 `patches/kernel/` 的落地结果、重复定义清理、编译期 API 适配
（cpucaps 改名、`mgmt_tx` cookie、`MMSYS_ROUTE` 新参数、panel orientation 本地 helper、
`MODULE_IMPORT_NS("IIO_CONSUMER")`）、以及后面的三个修正（重复 dai link、A72 PMU、电量计重试）。

## 4. 构建

```bash
cd /home/hzy/plant-gemini-pda-linux
make prepare-gemini kernel-gemini bootimg-gemini     # 用 sources/linux-gemini
# 或者显式指定（改在别处开发时）：
LINUX_DIR=~/src/gemini-7.3.4 KERNEL_OUT=out/kernel-734 OUT_DIR=out/734 \
  bash scripts/20-prepare-kernel-gemini.sh
```

`20-prepare` 每次都会把 `CONFIG_LOCALVERSION` 重写成 `-gemini-g<源码树 HEAD 前 12 位>`，
所以：

- **提交号变了 → 内核版本名变了 → `/usr/lib/modules/<新名>` 也要跟着换**。
  只刷 `-p boot` 不装模块，会看到"驱动全都没了"的假故障（摄像头/JPEG/VDEC 节点消失、
  `keyd` 报 `open uinput: No such file or directory`、WiFi 起不来）——这不是回归。
- 正式出镜像时 `make rootfs-*` 会用同一个 `KERNEL_OUT`，模块自然一致。

## 5. 已知状态（2026-11-16，B 机实测）

`uname -r` = `7.3.4-gemini-g<sha>`，`systemctl is-system-running=running`、0 failed，
内核 err 级只剩已知的 `debugfs: '11240000.mmc' already exists`。
WiFi/蓝牙/键盘/触摸/显示/音频/GNSS/FM/VDEC/摄像头/JPEG 全部就绪；perf 只有 A53 簇的 PMU
（A72 核开机离线，`armv8pmu_probe_pmu()` 读不到计数器，见补丁 0115）。
