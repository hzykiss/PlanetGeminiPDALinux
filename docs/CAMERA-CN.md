# 摄像头（MT6797 SENINF → CSI-2 → CAMSV0）

状态（2026-11-08）：**真机跑通整条链路**——传感器识别、MIPI 接收、CAMSV 抓帧、
V4L2 取帧都验证了（抓 3 帧 2592x1944 RAW10，见 `/home/hzy/camera-frame-20261108.png`）。
还没做的：Bayer 去马赛克/色彩、白平衡、3A、多分辨率、后摄（MAIN 口为空）。

## 硬件事实

| 项 | 值 |
| --- | --- |
| 内置摄像头 | **SUB 口**（前摄）；MAIN 口是空的配件口 |
| 模块 | SP5509 SLS，寄存器与 SK Hynix **Hi-556** 一致（`0x0f16` 读 `0x0556`） |
| 总线 | I2C3（`0x11014000`），300 kHz，7 位地址 `0x20` |
| 电源 | AVDD VCAMA 2.8 V、DVDD VCAMD 1.21 V、DOVDD VCAMIO 1.8 V（MT6351） |
| 控制脚 | reset GPIO33、powerdown GPIO29 |
| MCLK | **24 MHz**（CMMCLK1 = SENINF TG1，CAMTG 48 MHz 二分频） |
| 链路 | 两 lane MIPI CSI-2，一路到 SENINF interface 1 |

## 内核侧（补丁 0058-0060）

| 补丁 | 内容 |
| --- | --- |
| `0058-media-mediatek-add-the-MT6797-sensor-interface.patch` | `drivers/media/platform/mediatek/seninf/`：master clock 的 provider、两 lane CSI-2 接收机、CAMSV0 抓帧（走 larb2 并关掉该端口的 M4U 转换）、V4L2 capture 节点；UAPI 加 `V4L2_PIX_FMT_MTISP_SGRBG10/SRGGB10` 两个 packed 10-bit Bayer fourcc |
| `0059-media-i2c-hi556-stream-at-24-MHz.patch` | Hi-556 驱动把 24 MHz 也当成可流式的时钟（`0x0f30` 写 24 MHz 的 PLL 值），否则只识别不流 |
| `0060-arm64-dts-mediatek-mt6797-describe-the-sensor-interface.patch` | `mt6797.dtsi` 里的 SENINF 节点（寄存器窗口、CAMSV0 中断、六个时钟、24 MHz CAMTG 父时钟） |

设备树（`patches/dts/…gemini.dts`）：
- `&seninf` 打开，`port@1` 端点 `remote-endpoint = <&camera_sub_ep>`、`data-lanes = <1 2>`、
  `link-frequencies = <437000000>`（正是驱动支持的 437 MHz）；
- 前摄 `camera@20` 用 `<&seninf 1>` 当时钟源，端点回连 `seninf_in`；
- 后摄 `camera@28`（MAIN 口）保留描述但 `status = "disabled"`；
- 早先那个只提供 CMMCLK 的 `clk-mt6797-seninf-mclk` 节点已删除（seninf 自己就是 provider），
  驱动 `drivers/clk/mediatek/clk-mt6797-seninf-mclk.c` 留在树里但不再有用户。

`patches/config/gemini-arch-linux-gemini.fragment` 另外做了两件事：
- 打开 `CONFIG_VIDEO_MT6797_SENINF=m`、`CONFIG_VIDEO_HI556=m`；
- 从 `CONFIG_CMDLINE` 的 `modprobe.blacklist=` 里去掉
  `clk_mt6797_cam,clk_mt6797_seninf_mclk,hi556`（摄像头原来是被 cmdline 拉黑的），
  只留 `mt6797_spm,hci_mt6797,btmtk`。

## 怎么用

```bash
# 传感器识别（开机就该有这行）
dmesg | grep -E "hi556|seninf"     # Hi-556 chip id 0x0556 … / bound hi556 5-0020

# 抓帧：/dev/video2 是 seninf 的 capture 节点（video0/1 是 JPEG 硬编硬解）
v4l2-ctl -d /dev/video2 --list-formats-ext
v4l2-ctl -d /dev/video2 --set-fmt-video=width=2592,height=1944,pixelformat=MBgA \
         --stream-mmap --stream-count=3 --stream-to=/tmp/frame.bin
ls -l /tmp/frame.bin    # 每帧 6298560 字节 = 2592*1944*10/8

# 转成能看的图（在主机上做，需要 numpy）
scp root@<ip>:/tmp/frame.bin .
tools/camera-frame-to-png.py frame.bin frame.pgm
magick frame.pgm frame.png
```

`/sys/kernel/debug/mt6797-seninf/status` 有驱动状态；`/dev/media0` 是 media controller
（`media-ctl -p -d /dev/media0` 能看到 hi556 → seninf → CAMSV 的连接）。

## 已知问题 / 待办

- **6.3 MB 连续 DMA 分配会报 page allocation failure 警告**（`dma_alloc of size 6299648
  failed` + 一堆回溯），随后重试成功、抓帧正常。要彻底干净得换成非连续分配
  （`VIDEOBUF2_DMA_SG`）或者把 CAMSV 端口接回 M4U。
- **未去马赛克**：抓到的就是 Bayer（GRBG/RGGB，跟随传感器 flip），只有灰度图。
  要出彩色图得写个去马赛克（或者接 ISP），目前只用于"能看到画面"。
- 抓到的第一张图看起来是镜头前的亮面/反光（可能是传感器对着桌面或反光片），
  还需要一次对着真实场景的采样来确认对焦/曝光正常。
- 只验证了 2592x1944；驱动支持 4x2 步进的其它尺寸（`v4l2-ctl --list-formats-ext`）。
- 后摄（MAIN 口，i2c2 0x28）没有模块，节点保持 disabled。
- 摄像头模组在 SUSPEND/合盖省电时没有专门处理（现在只在打开设备时才起 MCLK/上电）。
