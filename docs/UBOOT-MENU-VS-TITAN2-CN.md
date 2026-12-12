# 我们的图形启动菜单 vs titan2-boot（2026-12-13）

对照对象：<https://github.com/Serlk/titan2-boot>（aarch64 裸机第二级启动菜单，
Unihertz Titan 2 / MT6878）。我们的实现：`patches/uboot/0003-gemini-graphical-boot-menu.patch`
里的 `board/planet/gemini-pda/menu_ui.c`（命令 `gemini_menu` / `gemini_recovery`）。

## 0. 一句话区别

| | 我们 | titan2-boot |
| --- | --- | --- |
| 身份 | **菜单 = U-Boot 的一个板级命令**，引导逻辑仍在 U-Boot | **菜单 = 引导器本体**，没有 U-Boot |
| 怎么被加载 | 原厂 LK 把 p22 当 Android boot image 加载 → U-Boot | 原厂 LK 把它当内核加载（gunzip 到 0x40000000，EL1，x0=FDT） |
| 菜单画在哪 | LK 留下的 `simple-framebuffer`（rot=3），写像素即可 | 同样画进 LK 的 fb，但要**自己踢一帧** DSI（command mode） |
| 看起来 | 深色底 + 蓝色整行选中条 + 2x/3x 字体 + 进度条（已做到） | 同一套视觉语言（我们照它做的） |

所以"界面像不像"已经不是问题；差别在**它把自己变成了整条引导链**，我们只是
借了引导链的一层。下面按模块对比，最后回答"能不能照抄"。

## 1. 启动链

```
两边相同：BROM → preloader → ATF/TEE → 原厂 LK（p20）
        ↓
我们：  LK 加载 p22 = U-Boot（Android boot image）→ gemini_menu → bootstd/extlinux(p29 /boot)
                                                        ├ boot_android → p31(boot3) 原厂 Android
                                                        ├ fastboot usb 0 / ums 0 mmc 0
                                                        └ reset / console
他们：  LK 加载 boot_a = titan2-boot（gunzip 后的裸机 ELF）→ 自己的菜单
                                                        ├ LINUX/FDT/INITRD/APPEND（pack 里带的内核）
                                                        ├ ANDROID <file> / ANDROID part:boot_b
                                                        └ UFS on → 只读挂 linux 分区，列出 /boot/extlinux
```

关键差别：**LK 的决策权**。titan2-boot 只在 LK 认为"正常启动"时出现
（recovery / 关机充电 / 闹钟 / meta 这些模式 LK 直接进 Android，没有菜单）；
我们这套也一样受 LK 控制，但 U-Boot 之后还有自己的 fastboot/UMS/bootcount 逻辑。

## 2. 代码构成

| 模块 | 我们 | titan2-boot |
| --- | --- | --- |
| 菜单 UI | `menu_ui.c`（491 行，1 个文件） | `src/main.c` + `src/display.c` + `src/font.h` |
| 字体 | U-Boot 自带 Terminus 16x32（`CONFIG_VIDEO_FONT_16X32`，256 个 CP437 字形） | 从 Linux `font_ter16x32.c` 生成 `src/font.h`（95 个可打印 ASCII） |
| 显示 | 直接写 `video_priv->fb`，rot=3 映射照 `console_rotate.c`；**不踢帧** | 同样写 fb，但用自己的 `disp_flush()`（mutex0/OVL0/DSI0 的单帧序列，仿 `mtk_cmdfb_kick.c`），跳内核前把管线还原 |
| 输入 | U-Boot `stdin=button-kbd,gemini-kbd`：AW9523 矩阵键盘（方向键→`\e[A/\e[B`）+ MT6351 电源键；`cli_ch_process` 解成 `BKEY_*` | 3 个物理键：Volume± 当作 GPIO54/55 输入上拉，Power 通过 MT6363 SPMI（PMIF 软件通道 2，TOPSTATUS）读；PMIC 不应答时 Volume- 兼作启动键 |
| 条目 | `bootmenu_0..9` 环境变量（`title=command`），运行时 `run_command()` 执行 | pack（`tools/mkpack.py` 打进二进制）+ `src/conf.c` 解析 extlinux 语法；条目类型 `LINUX/FDT/INITRD/APPEND`、`ANDROID`；`DEFAULT ufs` 追加"Linux 分区"项 |
| 存储 | U-Boot 的 MMC 驱动 + bootstd（extlinux 从 p29 `/boot` 读 Image/DTB/initramfs） | 自己写：`src/blk.c`（GPT）+ `src/ext4.c` + `src/ufs.c`（UFS HS-G4 只读） |
| 内核交接 | bootstd 负责 `booti`；`ft_board_setup()` 把 LK 的 `/memreserve/`+`/reserved-memory` 和 `maxcpus=8` 补进内核 DTB；`boot_android` 走 `gemini_copy_lk_chosen()` | `src/fdtfix.c`：把 `/memory`、每个 `mblock-*`（framebuffer 标 `no-map`）、LK 的 `/chosen`、modem 节点、`/mdproperties` 合并进主线 DTB，另有 `titan2,lk-refs/region-*` 可选钩子 |
| 解压 | U-Boot `gunzip`（`boot_android`）/ bootstd 自带 | `src/inflate.c`（zlib puff 改）+ lz4 |
| 其它能力 | fastboot（含 `oem` 命令）、UMS、bootcount 自动回退（`ALTBOOTCMD`）、`reboot bootloader` 通道、console/UMS 命令、`fdt`/`env` 命令 | 无 fastboot、无 UMS、无 bootcount 回退；有 pstore 记录（菜单挂死可回查） |
| 构建 | `scripts/95-build-uboot-gemini.sh`：上游 fork 钉 `32c7ef6a` + `patches/uboot/000{1,2,3}` | clang 21，`-mstrict-align`，`make test`（宿主跑 FDT 合并，带 ASan/UBSan）+ `make qemu`（qemu virt） |
| 产物 | `u-boot-gemini-boot.img` 538624 B（gzip 后 512 KiB 补齐 + DTB） | `out/titan2-boot.bin` + pack 组装成 boot.img |

## 3. 各自的优缺点

**我们的（U-Boot + 板级命令）**

- 优点
  - 复用成熟引导器：fastboot/UMS/`boot_android`/bootstd/extlinux/bootcount 全部白拿，
    双系统（Linux + 原厂 Android）与远程刷机通道都没丢。
  - 改动极小：491 行、一个文件、零驱动、零 Kconfig；不碰上游 fork 的 Gemini 代码
    （0001/0002 之外只加 0003）。
  - 条目在 env 里，改菜单不用重编；主机上能用**真实编译产物**渲染出图核对。
  - 许可与 U-Boot 一致（GPL-2.0+），字体用的是 U-Boot 自带的同一份 Terminus。
  - 真出问题有兜底：`bootmenu` 文本菜单、`ALTBOOTCMD`、银色侧键 boot2。
- 缺点
  - 依赖 `miromraz/u-boot@32c7ef6a` 这个 fork；它停更就得自己维护（补丁只有 3 个，风险可控）。
  - 菜单与"启动什么"是**字符串注入**（env 里的 shell 命令），写错只能 hang 或掉 console，
    没有编译期校验。
  - 两套菜单并存（像素 + 文本），行为细节可能不一致。
  - U-Boot 自己占 ~0.5 MB 镜像、启动链上多一级（估计几百毫秒，`systemd-analyze` 量不到）；
    显示依赖"LK 已经把面板点亮"，LK 不点就无画面。
  - 颜色/布局硬编码在 C 里，改外观要重编。

**titan2-boot（裸机 stage2）**

- 优点
  - 引导逻辑与菜单是一体的：条目、内核、DTB、append 全在一个 pack 里，做什么一目了然，
    不需要 env 注入。
  - 全链路自控：可以自己建 MMU、自己解压（gzip/lz4）、自己读 UFS/ext4、自己 booti，
    想"在菜单里直接浏览 `/boot` 的内核"这种功能只有这种架构能干净地做。
  - 单帧渲染 + 跳转前精确还原管线，逻辑简单（no double buffer / no animation loop）。
  - 工程化好：宿主 `make test`（FDT 合并带 sanitizer）+ `make qemu` + 设备上 pstore 痕迹，
    在没有串口/没有屏的硬件上也能验证。
  - 没有 U-Boot 依赖，镜像更小、启动少一级。
- 缺点
  - 驱动全自己写（UFS/GPT/ext4/SPMI PMIC/DSI command-mode/MMU）。**换一块板子几乎等于重做**，
    这也是它只在 Titan 2 上成立的原因。
  - 只有 3 个键（Vol±/Power）；没有键盘矩阵、没有触摸。
  - 丢掉了 fastboot/UMS/bootcount 自动回退——刷机和救砖能力要另外补。
  - 字体来自 Linux 的 GPL-2.0 文件，二进制实际是 **GPL-2.0-only**（我们复用 U-Boot 自带那份没有额外约束）。
  - 无第二个可执行阶段可回退：它自己挂死就只剩 LK 侧键。

## 4. 能不能"照抄"？

分三档，结论不同：

### L1 照抄界面（已完成）

布局、配色、字体、进度条、条目顺序都已经按它的视觉做了，且用真实代码渲染核对过。
这一档没有任何障碍。

最终落地的样式在它的基础上做了两处**有意的偏离**（用户 2026-12-13 调整）：
条目字号从 2x 收到 **1x**（32 px 字高、行高 56），选中条不是整行宽而是
**最长标签 + 左右各 72 px 的窄条**，条目整块在 `ITEMS_Y..STATUS_Y−24` 里垂直居中、
标签水平居中；另外加了标题 `Planet Gemini PDA` 与右下角署名 `Design By HZY`。
理由：2160 px 宽屏上整行宽蓝条视觉过重，且 8 条 2x 条目会把中段塞满。

踩到的两个坑都属于 U-Boot 自己的语义，与 titan2 无关，但如果将来走 L2 要重新实现：
1. **`CONFIG_VIDEO_DAMAGE=y` 时 `video_sync()` 只清 `priv->damage`**，
   不调用 `video_damage()` 就一个字节都不写回（dcache 脏行留在缓存里，屏幕上是旧内容）。
   titan2 自己写帧缓冲没有这层抽象，所以不会有这个问题。
2. **命令输出会画到菜单上**：U-Boot 的 `stdout` 含 `vidconsole`，`run_command()`
   期间的日志直接写进同一个 framebuffer。`menu_ui.c` 现在用 `console_mute()`
   在 `run_command` 前后把 `stdout/stderr` 临时换成 `serial`。

### L2 照抄架构（把 U-Boot 也去掉，让菜单成为 LK 之后那一级）

技术上**可以做**（LK 允许我们任意替换 p22，我们已经证明能刷自编译镜像），
但要搬的部分远不止 UI：

| 它有的 | 搬到 MT6797 的代价 |
| --- | --- |
| `src/blk.c` + `src/ufs.c`（UFS HS-G4 + GPT） | **换成 eMMC**：要么写 MTK MSDC 驱动（时钟/DMA/HS400 调优，~1000 行，写错会挂），要么继续用 LK 已初始化的 eMMC（无公开文档，风险高） |
| `src/ext4.c`（读 /boot/extlinux） | 可搬（纯算法），但底下必须有块设备 |
| `src/fdtfix.c`（LK→主线 DTB 合并） | 可搬大半；我们的等价物是 `ft_board_setup()` + `gemini_copy_lk_chosen()`，逻辑已存在 |
| `src/conf.c` + pack（extlinux 语法、`ANDROID` 条目） | 可搬，改动小 |
| `ANDROID` 启动（boot image v0 + gunzip + booti） | 我们 `boot_android.c` 已有等价实现，可搬 |
| 显示（command-mode 单帧 kick） | **比 Titan 简单**：我们的 NT36672E 是 DSI video mode，LK 留下的 OVL/RDMA/DSI 管线一直在扫，写像素就行（这也正是我们现在做的） |
| 输入 | AW9523 矩阵键盘（参考 LK 的 `gemini_kbd.c` 或 U-Boot 的 `gemini-keyboard.c`）+ MT6351 **PWRAP**（不是 SPMI）读电源键 |
| fastboot / UMS / bootcount | **要么放弃**（远程刷机只能靠原厂 LK 的 fastboot + 按键），要么自己重写 |
| MMU / 内存图 / 栈 | 自己建；titan2 用 `-mstrict-align` 在 MMU 关的情况下跑，我们有 U-Boot 的 `board_get_usable_ram_top()` 可参考 |

工作量估计 **3–6 周**（大头是 eMMC/MSDC 与丢掉的 fastboot/UMS 能力），
期间每次调试都可能把 p22 写坏（只能靠 LK 侧键进 boot2 救）。

### L3 直接编译 titan2-boot 到 Gemini

**不可行（不改代码的话）**：UFS 控制器、MT6363 SPMI、command-mode DSI、
1440x1440 布局与 3 键输入全是 Titan 2 专有；MT6797 是 eMMC、MT6351 **PWRAP**、
panel 由 LK 以 video mode 点亮、有 8×7 矩阵键盘。改完这些，它就不再是
"照抄"，而是 L2。

## 5. 建议

- **保持现状**（U-Boot + `gemini_menu`）：界面已经 1:1，改动面最小，双系统与
  fastboot/UMS/bootcount 全保留。
- 值得从 titan2 借的三个"便宜点"：
  1. **菜单痕迹**：`gemini_menu` 把"阶段/选中项/进入的条目"写进 MT6351 RTC SPAR
     或 `/chosen` 属性，内核起来后能读回来。等价于它的 pstore 思路，黑屏时能定位。
  2. **主机回归测试**：我们把"真实 `menu_ui.c` 渲染成 PPM"的 stub 测试固化下来
     （现在只在临时目录跑过），以后改布局能一眼看出回归。
  3. **条目/动作单源**：条目里的命令字符串建议保持"只用我们验证过的几条"
     （bootflow/boot_android/fastboot/ums/reset/console），避免 env 被改坏后掉 console。
- 只有当出现下面这种需求时才考虑 L2：必须彻底摆脱 U-Boot、需要在菜单里做
  更复杂的事（浏览分区、多个内核、图形化配置），或者 fork 停止维护且我们无力跟进。

## 6. 参考

- 我们的实现与刷机/回滚：`docs/UBOOT-GEMINI-CN.md` §4
- 主机预览：`tools/uboot-menu-preview/`（`make preview`）
- 归档镜像：`out-gemini/uboot/archive/u-boot-gemini-boot-20261213-gemini-menu.img`
  （提交 `11c6440`，tag `uboot-menu-v1`）
