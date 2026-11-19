# 可上游化的补丁（2026-11-19）

这一份**不是**给设备刷机用的（那在 `../kernel-7.3.5/`），而是把本机这堆改动里
**动的是主线代码**、且不依赖我们自己那些 vendor 驱动的部分挑出来，做成可以发给
上游的形态。

生成方式（可复现）：

```bash
# 在干净的 vanilla v7.3.5 worktree 里逐个 am / 打字成英文提交
git -C sources/linux-gemini worktree add /home/hzy/up735 base-735
cd /home/hzy/up735 && git checkout -b upstream-candidates
git am /path/to/patches/upstream/*.patch     # 顺序即文件名顺序
./scripts/checkpatch.pl --no-tree --terse patches/upstream/*.patch
```

当前 6 个补丁全部 `checkpatch` **0 errors**（剩余 warning 见文末「已知 warning」），
`git am` 到干净 v7.3.5 后编译通过（同一份代码在本机 7.3.5 树上已开源码级验证）。

| # | 补丁 | 子系统 / 收件人（`get_maintainer.pl`） | 性质 |
| --- | --- | --- | --- |
| 0001 | `usb: musb: refuse split transactions this controller cannot do` | USB（Bin Liu、Greg KH、linux-usb） | 新行为 + 参数；**需要讨论**：默认拒绝全速设备经 hub |
| 0002 | `phy: mediatek: tphy: create the debugfs entries once per instance` | PHY（Chunfeng Yun、Vinod Koul、linux-phy） | 纯 bugfix，最容易收 |
| 0003 | `mmc: core: start every request in multi-block mode` | MMC（Ulf Hansson、linux-mmc） | 一行 bugfix，最容易收 |
| 0004 | `Input: matrix_keypad - batched row reads, adaptive polling and ghost filter` | Input（Dmitry Torokhov、linux-input） | 新功能 + 参数；体量最大 |
| 0005 | `dt-bindings: input: gpio-matrix-keypad: document polling and filter options` | Input + DT（Rob Herring、Krzysztof Kozlowski…） | 0004 的绑定文档，必须先于/同时提交 |
| 0006 | `pinctrl: aw9523: hold i2c_lock around the input port reads in the IRQ thread` | pinctrl（Linus Walleij、linux-gpio） | 竞态 bugfix，容易收 |

## 提交前还差什么（按补丁）

- **0001 musb**：默认拒绝的策略要在邮件里讲清楚（共享取电 hub 不能被 power cycle、
  `-ENOTSUPP` 让 usbcore 立刻放弃重试）。`force_fs` 这个 "整条总线跑全速" 的旋钮
  maintainer 可能会要求删掉，只在邮件里作为实验手段描述即可。`ENOTSUPP` 会被
  checkpatch 提示（kernel 内部它合法，usbcore 对这个码的处理正是我们要的），
  邮件里说明一句即可。
- **0004/0005 matrix_keypad**：现在是一个补丁装了三件事（批量读行 + 自适应轮询 +
  ghost filter + Caps Lock LED）。上游要求拆成 4 个：
  ① `read_row_state()` 批量读行（纯重构）；② 自适应轮询 + `held-poll-interval`；
  ③ `needs-ghost-filter`；④ `linux,capslock-trigger`。每拆一个都要重跑
  `checkpatch` 和真机打字测试（本机的验证方法：`tools/kb-evdev-dump.py` +
  人工敲键，见 `docs/PROGRESS-CN.md` 键盘一节）。
- **0003 mmc**：最好附上「一次超时之后同 tag 的请求永久退化成单块」的复现日志
  （本机 microSD 37 MB/s → 3 MB/s 那次的 journal）。
- **0002 tphy / 0006 aw9523**：可以直接发；aw9523 那份的说明来自
  `sources/reference-ixoo-mainline` 的 0381 提案，作者署名要按实际来源处理。

## 明确**不**适合上游（原因写清，别再评估）

| 项 | 为什么 |
| --- | --- |
| `battery-headroom.c`、`mt6797-vdec`、`mt6797-wifi`、`mt6351-fuel-gauge`、`mt6797-consys*`、`mt6797-md1-*` | 这些是**我们（源自 linux-gemini/ixoo）自己的驱动**，主线里根本不存在。想把里面的修复（比如 0040 的挂起期停轮询、VDEC 442 MHz 夹频）送上去，前提是先把驱动本体提交上去 —— 那是另一个量级的工程 |
| `drm/mediatek: dsi` 的 DSI_BUSY 恢复 | 依赖本地的 DSI 挂起/恢复与 DCS 重试改动（`mtk_dsi_host_send_cmd()` 那条错误路径），在 vanilla 上只能应用前两个 hunk；要上游化得先把那一串本地改动整理成独立补丁 |
| `arm64: mt6797 late-cpu admission`、`mt6797_psci`、`dvfsp-handoff`、`mtk-scpsys` GPU OPP 白名单 | 全是这块板/这颗 SoC 的平台代码，属于「上游没有这个平台支持」的范畴，跟 SoC 支持一起走才有意义 |
| `musb force_fs` 的 DT/参数扩展、`mtu3` 的 VBUS/pullup 特例 | 依赖具体板子的电源/Type-C 行为，maintainer 通常要求改成通用的 role-switch 处理（我们评估过：会动到唯一的 USB 调试通道，不做） |

## 已知 warning（可接受）

- `0001`：commit message 里引用的 ftrace 原始日志行超过 75 列（引用原文不改）；
  `ENOTSUPP` 提示（见上）。
- `0005`/`0006`：commit message 里有一个 76 列的行（引用路径）。

## 验证记录

- `git am`：6 个补丁按序应用到 `base-735`（vanilla v7.3.5）→ 成功，无 fuzz、无 reject。
- `checkpatch.pl --no-tree`：6 个补丁 **0 errors**（warning 如上）。
- 代码来源：`sources/linux-gemini` 的 `base-735..master` 里对应提交
  （`cb78df9c6`/`70e1a10f8`/`9a454fbed`、`e4d519ccd`、`2299223eb`(部分)、
  aw9523 来自 ixoo 0381）。中文注释与 commit message 已全部改写为英文。
- 与**设备上正在跑的那份代码**逐文件对比（`diff sources/linux-gemini/<file> up735/<file>`）：
  `mmc/core/queue.c`、`pinctrl/pinctrl-aw9523.c` 完全相同；
  `musb_*.c` 只有注释语言不同；`matrix_keypad.c` 只有一处多余大括号被去掉
  （checkpatch 要求）；`phy-mtk-tphy.c` 的差异是我们本地 BC1.2 相关代码
  （`P2C_FORCE_*`）**故意没有**带进这份补丁 —— 那也是依赖本地驱动的东西。
  所以逻辑与真机验证过的版本一致，不需要为这份补丁另建镜像。
