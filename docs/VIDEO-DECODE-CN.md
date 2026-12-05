# 视频硬解（VDEC）—— 2026-11-14 移植到哪一步

## 现状一句话

**驱动、设备树、VA-API 后端都已就位，但设备树里默认 `disabled`**：驱动能 probe、
能注册 `/dev/video3`、`vainfo` 能列出 H.264/HEVC/VP9，**可是第一次真正解码会把整机卡死**
（`mtk-wdt` 31 s 后复位，日志里没有 panic，只有重启）——上电/复位序列还没对上。

## 已经搬进来的东西

| 补丁 | 内容 |
| --- | --- |
| `0095` | VDECSYS 的 gate 寄存器在 VDEC 电源域里 → `mtk_clk_desc.need_runtime_pm`；`mt6797.dtsi` 的 `vdecsys` 从 syscon 改成时钟控制器（否则 clk 驱动绑不上） |
| `0097` | `drivers/media/platform/mediatek/mt6797-vdec/`：stateless V4L2 解码器（H.264 / HEVC / VP9），输出 MediaTek MM21 瓦片；上游 0727-0753 折叠成一个补丁 |
| `0098` | 只读诊断模块 `mt6797-vdec-probe`（上电/开 gate/读寄存器/盯中断/下电）与 `mt6797-vdec-replay`（重放寄存器序列比 SHA-256）；默认不编进镜像 |

设备树（`patches/dts/mt6797-gemini-pda-linux-gemini.dts`）：

- `&vdecsys`：挂 `MT6797_POWER_DOMAIN_VDEC`，`vdec_sel` 钉到 `univpll_d5`（249.6 MHz，驱动上限 338 MHz 内）；
- `vdec: video-decoder@16020000`：`mediatek,mt6797-vcodec-dec`，IRQ 240，
  `clocks = <&vdecsys CLK_VDEC_CKEN>, <&vdecsys CLK_VDEC_LARB1_CKEN>`；
- **`status = "disabled"`** —— 打开之前请先读完下面"卡死"那段。

用户态：`tools/build-libva-v4l2-request.sh` 交叉编译 `libva-v4l2_request`
（live-display 分支 + 六个补丁：MM21 在 CPU 上去瓦片成 NV12、不报 HEVC Main10/VP9 P2、
两平面 QBUF、CPU 去瓦片要 cached buffer、可选零拷贝、真实最大尺寸），
产出 `/usr/lib/dri/v4l2_request_drv_video.so`，由 `scripts/60-rootfs.sh` 在宿主编译、
`scripts/rootfs/build.sh` 装进镜像。

## 已验证

```bash
# 打开 DT 节点后（status = "okay"）
modprobe mt6797-vdec
# dmesg: mt6797-vdec 16020000.video-decoder: registered as /dev/video3, vdec clock 249600000 Hz
LIBVA_DRIVER_NAME=v4l2_request vainfo
# libva-v4l2request: detected 1 Request API decoder
# VAProfileH264{ConstrainedBaseline,Main,High}: VAEntrypointVLD
# VAProfileHEVCMain / VAProfileVP9Profile0
```

## 卡死在哪一步

`ffmpeg -hwaccel vaapi ... test-h264.mp4` 一跑，SSH 立刻断、约 30 s 后整机重启；
重启后 `/sys/fs/pstore` 与上一轮 `journalctl -b -1 -k` **都没有 Oops/panic**，
只有 `mtk-wdt` 的 nowayout 复位 —— 即"写寄存器把总线卡死，看门狗硬复位"。

上游文件里写得很明白：**VDEC 和显示共用 MM 域，域/gate 关着时读寄存器会把总线挂死**。
他们是在后面几片（0730 之后，以及 `mt6797-vdec-probe` 的实机读数）里才把上电、复位
（VDECSYS GCON 的 `VDEC_RESETB` / `LARB_RESTB`）、SMI/M4U 依次对上的；我们只搬了
解码器本体，这部分还没做。

## 继续调试的步骤建议

1. 把 DT 节点的 `status` 改成 `"okay"`，只 `modprobe mt6797-vdec` + `vainfo`（不喂码流）；
2. 打开 fragment 里的 `CONFIG_MTK_MT6797_VDEC_PROBE=m`，手工 `modprobe mt6797-vdec-probe`，
   看它打印的 GCON+0x00/0x08/0x10/0x14（CKEN / LARB1_CKEN / VDEC_RESETB / LARB_RESTB）
   是否是"上电后应为 1"的值 —— 这是判断"到底有没有出复位"的最快手段；
3. 若 RESETB 是 0，就先在驱动里补 GCON 的复位序列（写 0x10/0x14 再读回），再试解码一帧；
4. 再不行就看 SMI/LARB 的 MMU_EN 与 M4U 端口配置（上游是 `writel(0, larb + MMU_EN)` 走 larb 旁路，
   我们 LARB1 节点在 dtsi 里是 disabled，没有 SMI 驱动插手，行为应当一致）。

⚠️ 每次试解码都会重启一次设备，别在只有远程一条路的时候盲试。

## 2026-11-14 晚：把"卡死"压缩到两个真因 + 一个未解之谜

这一轮在 A 机（真机）上做了带 sysfs 探针、`stop_at` 逐级中止、TOPRGU/SPM 读数的
迭代调试，结论如下。

### 已找到并修掉的两个真 bug

1. **四道门控缺两道**（设备树 + 驱动）。VDECSYS 的 `clk-mt6797-vdec.c` 定义的是
   四道门控：`vdec_cken`（`GCON+0x0` bit0）、`vdec_active`（bit4）、
   `vdec_cken_eng`（bit8，引擎时钟）、`vdec_larb1_cken`（`GCON+0x8` bit0）。
   我们的 DT 只列了 `vdec` 和 `larb` 两道，**引擎时钟从来没开过**。
   把四道都列出来、驱动把
   `active`/`eng` 当可选时钟开在后面之后，故障点从"VA-API 刚打开设备就挂"推进到
   "格式协商、缓冲区分配、STREAMON 全过，直到真正开始解码才挂"。

2. **电源域不能"沿用 bootloader 留下的 on"**。开机时 SPM 的 `PWR_STATUS` 位 7
   （VDEC）确实是 1，但那是 LK 留下的状态、SPM 的上电序列（`SPM_VDE_PWR_CON`
   + SRAM PDN 解除）从来没在这颗核上跑过。改成 `MTK_SCPD_KEEP_DEFAULT_OFF`
   （与 gemini-pda-mainline 的 0696 一致，补丁 0099），由第一个 consumer 的
   runtime PM 触发完整上电之后，**寄存器读不再挂死**（改成恒返回 0，见下）。

### 还没解掉的：VDECSYS 寄存器读恒 0，写门控寄存器挂死整机

修完上面两条之后，实测（`cat` 一个只读 sysfs 属性，只做 `readl`）：

| 动作 | 结果 |
| --- | --- |
| 读 `GCON+0x00/0x04/0x08/0x0c/0x10/0x14` | 全 0（不挂） |
| 读 `VDEC_MISC+0x84/0xA4/0xC8/0xCC/0x178` | 全 0（不挂） |
| `TOPRGU WDT_SWSYSRST` | `0x00010000`，VDEC 复位位（bit4）= 0，没按着 |
| `SPM_PWR_STATUS` | VDEC bit7=1（域确实是 on） |
| `clk_summary` 里的 `vdec_sel` | enable=1，249.6 MHz（univpll_d5） |
| `mm_smi_common` | enable=2（显示在用，SMI common 是开的） |
| 上电后写 `GCON+0x0`（SET 寄存器） | **整机挂死**，31 s 后 mtk-wdt 复位，无 panic |

也就是说：**块本身没有被真正点亮/加时钟**——所有寄存器都读 0，写门控寄存器的
那一刻总线就停住了（典型"访问一个没时钟的 slave"）。而门控寄存器本身又必须写，
形成鸡生蛋问题：厂商是凭什么先让 GCON 可写的？

用过的诊断手段（都留在 `/root` 或补丁里，下次可复用）：

- `stop_at=N` 模块参数：在解码路径的第 N 步（电源、各道门控、MMU_EN、MISC 读、
  寄存器编程）之后主动返回错误。逐级加 N，看第几步开始挂 —— 就是靠这个把
  "整机挂死" 定位到具体的一步。
- sysfs 只读探针：`spm`（SPM 电源状态，安全）、`toprgu`（复位寄存器，安全）、
  `gcon_ro` / `misc`（VDEC 寄存器，可能挂）、`regs`（上电+开门控后读全部）。
- **诊断教训**：`dev_info` 打的点在硬复位时全部丢失（journald 没落盘、pstore 只有
  本次启动），所以调试一律用"能返回 / 不能返回"当判据，别指望日志。
  另外模块文件在硬复位后会变成 0 字节（脏页丢失），每次装完要 `sync` 并核对 md5。

### 剩下什么（下次从这儿开始）

1. **确认"谁给 GCON 提供时钟"**。在 Gemian（厂商 3.18）上 `clk_summary` 里
   `vdec_sel` 是"338 MHz、unprepared"，说明厂商访问 GCON 时**并不需要 `vdec_sel`
   被 enable** —— 那 GCON 的访问时钟多半来自 MMSYS 侧（厂商 `vdecsys` 节点的
   clocks 里第一个就是 `mmsys MM_SMI_COMMON`）。我们这里 `mm_smi_common` enable=2
   但仍然读 0，下一步该用厂商 LK/内核的 `vdec_gcon_base` 寄存器 dump 对照，
   或者干脆在驱动里先 `writel(1, gcon+0x8)` 只动 LARB 那一道（`mm_sel` 域），
   看是全局不可写还是只有 `vdec_sel` 域不可写。
2. **试 338 MHz（VPLL）而不是 249.6 MHz（univpll_d5）**：把
   `assigned-clock-parents` 换成 `CLK_TOP_VDECPLL_CK` 再测一次。
3. **eFuse 能力位**：ixoo 的记录里 Gemian 的解码能力还受 `dev_info` eFuse 位门控，
   值得确认这颗芯片的 VDEC 能力位没被 fuse 关掉。
4. 若最终能用，再去接 `libva-v4l2_request` 做端到端（`vainfo` 已经能列出三件套）。

## 2026-11-15：硬解跑通（逐字节和软解一致）

三个真因，缺一不可：

1. **时钟**：`&vdecsys` 的父钟必须是 `CLK_TOP_VDECPLL_CK`（338 MHz），用 `UNIVPLL_D5`
   （249.6 MHz）会硬挂整机——无 panic、无 pstore，靠 `mtk-wdt`（31 s, nowayout）复位。
2. **dma-heap**：`CONFIG_DMABUF_HEAPS=y` + `_SYSTEM=y` + `_CMA=y`。libva-v4l2request 的
   MM21→NV12 只能走 CPU 去瓦片（MT6797 没有能读 MM21 的硬件），目标缓冲来自
   `/dev/dma_heap/system`；缺了就是 `cannot open /dev/dma_heap/system` + `MM21 conversion failed`。
3. **ffmpeg 用法**：`-hwaccel vaapi` 默认就把帧下载回系统内存，**不要再叠
   `-vf hwdownload,format=nv12`**，否则会插入 `auto_scale` 并报
   `Impossible to convert … src: nv12 dst: nv12` 与 `-38`。

验证（设备 A，内核 7.2.9-gemini-da921x-lkro，`LIBVA_DRIVER_NAME=v4l2_request`）：

```
$ ffmpeg -hwaccel vaapi -vaapi_device /dev/dri/renderD128 -i t1080.mp4 -f rawvideo -pix_fmt nv12 hw.raw
$ ffmpeg -i t1080.mp4 -f rawvideo -pix_fmt nv12 sw.raw
$ md5sum hw.raw sw.raw
4e6f3ae7db13fcfd797e2a35b17380b5  hw.raw
4e6f3ae7db13fcfd797e2a35b17380b5  sw.raw        ← 300 帧逐字节相同
```

| 素材 | 软解 | 硬解 | CPU |
| --- | --- | --- | --- |
| 640x360 90 帧 | 362 ms | 560 ms | — |
| 1920x1080 300 帧 | 1.60 s | 6.33 s | 9.1 s（≈5.7 核）→ 5.7 s（≈0.9 核） |

**收益是省电（5.7 核→0.9 核），不是提速**。slow wall-clock 的两个原因：

1. 驱动一次只挂 1 帧（`LIBVA_V4L2_TRACE=1` 里始终 `1 in flight`），吞吐被单帧延迟卡在 ~47 fps@1080p；
   上游的 m2m 是多帧并行，值得查 `mvdec_job_ready`/`device_run` 是否在等 IRQ。
2. 去瓦片在 CPU 上做（1080p 约 0.6-0.8 ms/帧）；`LIBVA_V4L2_REQUEST_MM21_EXPORT=1` 能零拷贝
   导出带瓦片的 MM21，但下游（ffmpeg/mpv）不会去瓦片，只有将来接 MDP/VPP 硬件去瓦片才有用。

部署：DTS 的 `vdec` 节点默认 `okay`；VA-API 驱动由 `tools/build-libva-v4l2-request.sh --stage`
产出 → `scripts/60-rootfs.sh` 挂进容器 → `scripts/rootfs/build.sh` 装到
`/usr/lib/dri/v4l2_request_drv_video.so`。

## 2026-11-15 下午：去瓦片放到后台线程（1080p 51 → 77 fps，+48%）

硬件解码每帧 7.3 ms、CPU 去瓦片每帧 4.7 ms，两者本来是**串行**的（去瓦片发生在
`vaSyncSurface`/`vaEndPicture` 里、也就是解码线程上），所以 1080p 只能到 51 fps。
libva-v4l2_request 自己不做流水线，我们给它加了一条后台去瓦片线程。

### 改了什么（`tools/libva-patches/0007-mm21-detile-in-a-background-thread.patch`）

- `convert.c`：软件（MM21）转换拆成四段——
  `detile_prepare()`（在 `ctx->mutex` 下解析 backing / 源视图 / mmap，把指针抄进 job）、
  `detile_execute()`（只碰 job，不碰 context，因此可以脱离 `ctx->mutex` 跑）、
  `detile_worker()`（一个线程，按 `serial` 取最早排队的 job；被取消的直接跳过）、
  `detile_finish()`（等这一个 surface 的 job 完成；万一没排队就原地拷贝兜底）。
- 每种 decoder CAPTURE buffer 一个 job 槽（`djobs[capture_index]`）：因为该 buffer
  只有在 `v4l2r_convert_drain_index()` 等完 job 之后才会被内核重新写入，所以工作线程
  永远不会读到正在被解码器重写的缓冲。
- `context.c`：`vaEndPicture()` 只在**同步**模式下等待去瓦片；后台模式下它只等解码完成，
  去瓦片交给线程，第一次读（`vaSyncSurface` / `vaExportSurfaceHandle` / `vaDeriveImage` /
  `vaGetImage`）时才等。这是能重叠的关键——原来 `vaEndPicture` 就把 4.7 ms 吃掉了。
- `V4L2R_DETILE_ASYNC=0` 退回老的同步路径（保留做 A/B 和 Chromium 那种"导出一次不再 sync"
  的客户端）。

### 实测（设备 A，442 MHz，`-f null`，300 帧 1080p）

| 模式 | 墙钟 | fps | user / sys |
| --- | --- | --- | --- |
| 后台线程（默认） | 3.85-4.03 s | **约 77** | 3.86 s / 1.62 s |
| 同步（`V4L2R_DETILE_ASYNC=0`） | 5.63-6.01 s | 约 51 | 4.01 s / 1.67 s |

**CPU 成本一样，吞吐 +48%**：解码与去瓦片真正重叠了（帧时间 18.5 → 13 ms）。
640x360 无明显差别（去瓦片本来只有 0.3 ms）。

正确性：1080p 300 帧、720p 带 B 帧（`-bf 3`，surface 复用模式不同）两种模式下
hw 输出与软解**逐字节一致**（1080p `4e6f3ae7db13`、720p `cd3f03e80b77`）。

### 走弯路记下来的三条

1. **不要给工作线程锁大核**：`sched_setaffinity` 到 cpu8-9 反而更慢（92 → 75 fps 那次），
   自动挑最高频的两个核也一样（83 vs 87），所以最终**不设亲和性**，交给调度器。
2. **job 槽的边界检查必须用 `ctx->nb_captures`**：一开始写成 `conv->njobs`（只有启动
   工作线程时才非零），同步模式下 `njobs == 0` → `convert_pending` 根本没置上，
   于是"同步模式"根本没去瓦片，测出来的 112 fps 是假的（后来靠 `DIAG` 打印才发现）。
3. **线程数不能解决带宽**：早先试过 2/3 线程按瓦片行切（4.69 / 5.69 / 4.16 ms）都在噪声内，
   真正的限制是单核频率（A53 1.2 GHz 4.7 ms vs A72 2.6 GHz 约 2 ms）。


## 2026-12-06 复核：HEVC 后端早就在树里；7.3.6 的 VDEC 门控回归已修复（0047）

- **代码现状（不是“只支持 H.264”）**：`mt6797-vdec-hevc.c` 1207 行；Kconfig 原文
  "Prototype V4L2 stateless HEVC, H.264 and VP9 decoder"；`core.c:226-239` 注册全套
  HEVC stateless controls；`/dev/video2 --list-formats-out` 枚举 `S265`；libva
  （`v4l2_request_drv_video.so`）报 `VAProfileHEVCMain`，ffmpeg 能直接选 HEVC 硬解。
  上游 `codex/mt6797-vcodec-mainline` 的 `vdec_hevc_req_mt6797` 反而更弱，而且
  `mtk_vdec_6797_pdata` 只广告 H.264、of_match 也没有 6797，连 probe 都不会发生。
- **实测（B 机，7.3.6-gemini #238，640x360 90 帧 libx265 testsrc2）**：H.264 与 HEVC
  都报 "decode done"，但输出**全 0**（PSNR 5.1 dB）。打开
  `echo 'module mt6797_vdec +p' > /sys/kernel/debug/dynamic_debug/control` 后看到
  `picture not started: -110`：`mvdec_h264_sram_wait()` 其实通过（VLD_STATUS 读到
  0x00000000 / 0x00030000 / 0x00030008），真正超时的是
  `mvdec_poll(MVDEC_VLD + VLD_FETCH_STATUS, BIT(0), BIT(0), 50000)`
  （`mt6797-vdec-h264.c:413`，HEVC 等价点在 `mt6797-vdec-hevc.c:883`）——
  VLD 根本没有抓取 bitstream。`GCON=0x111`（三路 vdec 门控已开）与
  `LARB MMU_EN=0`（物理地址模式）都正确。
- **真因（已修复，补丁 `patches/kernel-7.3.6/0047`）**：`mvdec_h264_reset()`（h264.c）
  与 `vp9_reset()`（vp9.c）都写了 `mvdec_write(vdev, MVDEC_GCON + 0x00, 1)`。VDEC 的门控
  归 vdecsys 时钟驱动所有，它在 `runtime_resume()` 里用 `setclr_inv` 语义（写 **0** 保持
  时钟开）使能；这一行把 VDEC0 重新 gate 掉，VLD 没有时钟 → fetch 永远超时。
  改成写 0（HEVC 复用 H.264 的 reset 路径，一并修好）。
- **修复后实测**（B 机 7.3.6-gemini，640x360 60 帧，VA-API vs libavcodec 的 NV12 输出）：
  H.264 `cd97f402c948fcbdd901dc9f8ea02cf9`、HEVC `ee140605fe7bc19fe725e4dde9eda456`、
  VP9 `ec7fd21fd3b3b39317e10aba5f2d73b9` —— 三者硬解与软解**逐字节相同**。
  `mvdec_h264_sram_wait()` 期间的 VLD_STATUS（0x00030000/0x00030008）与 GCON=0x111
  都是正常状态，不要拿它们当故障判据。

### 0048：每帧不再白等 50 ms（2026-12-06）

`VLD_FETCH_STATUS` 的 bit0（fetch-done）在这颗硬件上不可靠：不置位时旧代码每帧付满
50 ms 超时，1080p H.264 300 帧硬解要 **20.3 s**（软解 3.1 s，即硬解反而慢 6 倍）。
改成 **2 ms 窗口 + 超时继续**（后续 shifter 走位会校验数据，实测无错帧）。

修复后（B 机 7.3.6-gemini）：

| 场景 | 硬解 | 软解 | 输出 |
| --- | --- | --- | --- |
| 1080p H.264 300 帧 | 3.12 s（user 2.88 + sys 0.97） | 1.45 s（user 9.06） | MD5 相同 `a313fd80…` |
| 1080p HEVC 120 帧 | 1.35 s | 1.9 s | MD5 相同 `ce62fa8a…` |
| 640x360 H.264 60 帧 | — | — | MD5 相同 `34aacd87…` |

即：**墙钟时间与软解接近**（受 libva「1 请求在飞」+ CPU 去瓦片串行的限制），
**CPU 用量约为软解的 40%**（3.9 s vs 9.7 s），收益在省电/发热而不是提速。
要看真正的帧率上限，需要 libva 支持多请求在飞。
