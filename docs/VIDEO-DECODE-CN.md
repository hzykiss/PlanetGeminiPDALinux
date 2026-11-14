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
