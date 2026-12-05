# 摄像头（MT6797 SENINF → CSI-2 → CAMSV0）

状态（2026-11-15）：**前摄整条链路可用，且 sensor 是真正的 V4L2 subdev**。
CAMSV 采集节点（`/dev/videoN`，**节点号不固定**，2026-11-15 实测三次启动里分别是
video3/video2/video3）可抓 1296×972 / 2592×1944 Bayer；`/dev/v4l-subdev1` 能设红/蓝平衡、
模拟增益、曝光、数字增益、测试图案和水平翻转。**后摄 MAIN 口确认没有模块。**

还没做的：ISP（LSC/标定 AWB/降噪/gamma/CCM）、3A、后摄；见文末。

## 硬件事实

| 项 | 值 |
| --- | --- |
| 内置摄像头 | **SUB 口**（前摄）；MAIN 口是空的配件口 |
| 模块 | SP5509 SLS，寄存器与 SK Hynix **Hi-556** 一致（`0x0f16` 读 `0x0556`） |
| 设备树总线 | `&i2c3` = `i2c@11014000`，300 kHz，7 位地址 `0x20` |
| Linux 运行时 | 这条总线枚举成 **`/dev/i2c-5`**，所以 dmesg 里是 `hi556 5-0020`；`i2cdetect -y 5` 的 0x20 是 `UU`（已绑定） |
| 电源 | AVDD VCAMA 2.8 V、DVDD VCAMD 1.21 V、DOVDD VCAMIO 1.8 V（MT6351） |
| 控制脚 | reset GPIO33、powerdown GPIO29 |
| MCLK | **24 MHz**（CMMCLK1 = SENINF TG1，CAMTG 48 MHz 二分频） |
| 链路 | 两 lane MIPI CSI-2，一路到 SENINF interface 1 |

> 后摄 `camera_main@28` 在 `&i2c2`（运行时 `/dev/i2c-2`）。实测 `i2cdetect -y 2`
> 在 0x28 **没有 ACK**（只有 0x1c 的 UU），DT 里也保持 `status = "disabled"`；
> 结论：**MAIN 口没有模块**，不是驱动没 probe。

## 内核侧补丁

| 补丁 | 内容 |
| --- | --- |
| `0058-media-mediatek-add-the-MT6797-sensor-interface.patch` | `drivers/media/platform/mediatek/seninf/`：master clock provider、两 lane CSI-2 接收机、CAMSV0 抓帧（走 larb2、关掉该端口的 M4U 转换）、V4L2 capture；UAPI 加 `MTISP_SGRBG10/SRGGB10` packed 10-bit Bayer fourcc |
| `0059-media-i2c-hi556-stream-at-24-MHz.patch` | Hi-556 驱动把 24 MHz 也当成可流式时钟（`0x0f30` 写 24 MHz 的 PLL 值） |
| `0060-arm64-dts-mediatek-mt6797-describe-the-sensor-interface.patch` | `mt6797.dtsi` 的 SENINF 节点（寄存器、CAMSV0 中断、时钟、24 MHz CAMTG） |
| `0104-media-i2c-hi556-add-white-balance-and-flip-controls.patch` | hi556 的 `RED/BLUE_BALANCE`、`HFLIP` 控件（寄存器 `0x78/0x7a/0x7c/0x7e`、`0x000e`） |
| `0113-media-mediatek-seninf-negotiate-formats-with-the-sensor.patch` | **本轮新增**：`seninf_set_fmt` / capture `S_FMT` 真正调用 sensor 的 `set_fmt`；`STREAMON` 校验 sensor 格式；1296×972 / 1296×722 与 flip 后的 Bayer 顺序才能通过 link validation |

设备树（`patches/dts/…gemini.dts`）：
- `&seninf` 打开，`port@1` 端点 `remote-endpoint = <&camera_sub_ep>`、`data-lanes = <1 2>`、
  `link-frequencies = <437000000>`；
- `camera_sub@20` 用 `<&seninf 1>` 当时钟源，端点回连 `seninf_in`；
- 后摄 `camera_main@28` 保留描述但 `disabled`。

`patches/config/gemini-arch-linux-gemini.fragment` 打开
`CONFIG_VIDEO_MT6797_SENINF=m`、`CONFIG_VIDEO_HI556=m`，并从 cmdline 的
`modprobe.blacklist=` 去掉了摄像头相关模块。

## 媒体拓扑（实测）

`/dev/media0` 是 VDEC；**摄像头在 `/dev/media1`**：

```text
hi556 5-0020 (/dev/v4l-subdev1, Sensor)
  pad0 SOURCE  SGRBG10_1X10/2592x1944
    -> 1a040000.seninf:0  (/dev/v4l-subdev0)
         pad0 SINK (MUST_CONNECT)
         pad1 SOURCE
           -> mt6797-camsv0:0 (/dev/video3)
```

查看：

```bash
media-ctl -d /dev/media1 -p
v4l2-ctl -d /dev/v4l-subdev1 --list-ctrls
v4l2-ctl -d /dev/video3 --list-formats-ext
```

`/dev/video0..3` 的顺序**不固定**：它取决于 jpeg-enc / jpeg-dec / vdec / camsv 四个
驱动谁先 probe（2026-11-15 三次启动里 camsv 分别是 video3、video2、video3；B 机同一天
是 video1=vdec、video2=jpeg-dec）。所以**任何脚本都不要写死节点号**，按 sysfs 名字找：

```bash
for f in /sys/class/video4linux/video*/name; do
    printf "%s = %s\n" "$(basename $(dirname $f))" "$(cat $f)"
done | grep -i camsv      # -> video3 = mt6797-camsv0
```

⚠️ `/sys/class/video4linux` 里还有 `radio0` 和 `v4l-subdevN`，其中 **subdev 的名字就是
`1a040000.seninf`**，按 "seninf" 关键字搜索会先命中 `/dev/v4l-subdev0`（对它做
`VIDIOC_S_FMT` 返回 `ENOTTY: Inappropriate ioctl for device`）。只认 `video*` 前缀。

## 抓帧

```bash
# 1296x972（sensor 的 binned 模式）
v4l2-ctl -d /dev/video3 --set-fmt-video=width=1296,height=972,pixelformat=MBgA
v4l2-ctl -d /dev/video3 --stream-mmap --stream-count=1 --stream-to=/tmp/frame.bin
ls -l /tmp/frame.bin          # 1,574,640 B = 1296*972*10/8

# 全分辨率
v4l2-ctl -d /dev/video3 --set-fmt-video=width=2592,height=1944,pixelformat=MBgA
v4l2-ctl -d /dev/video3 --stream-mmap --stream-count=1 --stream-to=/tmp/full.bin
ls -l /tmp/full.bin           # 6,298,560 B
```

`MBgA` 是 GRBG10，`MBRA` 是 RGGB10。视频节点的 `S_FMT` 现在会：
1. 把请求尺寸/颜色编码交给 hi556（sensor 选最近的 mode）；
2. 用 sensor 返回的尺寸和 Bayer 顺序更新 `seninf` 的 sink/source；
3. 把 sensor 调整后的尺寸/编码写回 `v4l2_format`。

## RAW10 packed 的位域（解包必须这么写）

`MBgA`/`MBRA` 是 MediaTek 的 "10-bit packed"：**5 字节装 4 个像素，连续位流、LSB 优先**。
像素 `x` 的 10 个 bit 从字节流第 `x*10` 位开始：

| 像素 | 低 8 位来自 | 高 2 位来自 |
| --- | --- | --- |
| p0 | b0 | b1[1:0] |
| p1 | b1[7:2] | b2[3:0] |
| p2 | b2[7:4] | b3[5:0] |
| p3 | b3[7:6] | b4[7:0] |

即 `off = x*10/8; val = ((line[off] | line[off+1] << 8) >> ((x % 4) * 2)) & 0x3ff`
（与 ixoo 的 `experiments/2026-11-04-gemini-camera-receiver/cam-view.c` 的 `raw10()` 相同）。

**不要**把它当成 "b0..b3 = 4 个像素的高 8 位、b4 = 4 个 2-bit LSB"（`px = b_i | (lsb<<8)`）。
那样只有每组的第 1 个像素是对的，后 3 个都把相邻像素的高位当成自己的低位，结果：
整幅图出现细密条纹 + 沿边缘的大片彩色（**看起来像镜头上一层油膜/彩虹纹**），
但画面几何形状、亮度都对，很容易误判成镜头脏了或白平衡问题。
2026-11-15 之前 `gemini-camera` 和 `tools/camera-frame-to-{color,png}.py` 都是错的，已修。

判据：正确解包后，**每 4 列的均值应该只有 2 种**（Bayer 的列间差异），
出现过第 3、4 种（例如 `[533, 505, 512, 174]`）就是串位了。

主机转彩色（需要 numpy）：

```bash
scp root@<ip>:/tmp/frame.bin .
python3 tools/camera-frame-to-color.py frame.bin frame.ppm 1296 972
magick frame.ppm frame.png
# 翻转时 sensor 报 RGGB，用 --rggb
python3 tools/camera-frame-to-color.py frame.bin frame.ppm 1296 972 --rggb
```

## subdev 控件

`/dev/v4l-subdev1` 上的控件是真实可用的（0104 + 0113）：

```bash
v4l2-ctl -d /dev/v4l-subdev1 --list-ctrls
v4l2-ctl -d /dev/v4l-subdev1 -c red_balance=512,blue_balance=384
v4l2-ctl -d /dev/v4l-subdev1 -c analogue_gain=64,exposure=1000
v4l2-ctl -d /dev/v4l-subdev1 -c test_pattern=2   # 100% colour bars
v4l2-ctl -d /dev/v4l-subdev1 -c horizontal_flip=1
```

- 控件在**未流式**时只更新控制值；开始流式时 `__v4l2_ctrl_handler_setup()` 才会把
  红/蓝平衡、增益、曝光等写进 sensor。
- **翻转会改变 Bayer 顺序**：`horizontal_flip=1` 时 sensor 报 `SRGGB10`，必须把视频
  格式设成 `MBRA`；只翻 control 不重设视频格式会在 `STREAMON` 返回 `-EPIPE`
  （这是 0113 故意做的保护，避免写出颜色顺序错误的帧）。
- `horizontal_flip` 在流式期间被 grab，不能中途改。

实测（B 机）：

```text
1296x972 MBgA -> 1574640 B
2592x1944 MBgA -> 6298560 B
horizontal_flip=1 + MBRA -> sensor SRGGB10/1296x972，抓帧成功
red_balance=512 / blue_balance=384、test_pattern 均可读写
```

## 已知问题 / 待办

- **没有 ISP**：LSC、标定 AWB、降噪、gamma/CCM 都没有；`camera-frame-to-color.py`
  只是双线性去马赛克 + 亮部灰世界白平衡 + 色度盒式降噪，低光画质有限。
- **后摄没有模块**：`camera_main@28` 在 i2c2 无 ACK，保持 disabled；以后拿到实物先读
  chip id 再决定 compatible（目前 DT 暂写 hi556 只是占位）。
- **6.3 MB 连续 DMA**：CAMSV 走 larb2 且关掉该端口 M4U，所以用 `vb2_dma_contig`。
  CMA 已从 64 MB 加到 128 MB，本轮 2592×1944 抓帧没有再出现 page allocation failure；
  要彻底干净仍可改 `VIDEOBUF2_DMA_SG` 或把 CAMSV 端口接回 M4U。
- **3A**：AE 由 `gemini-camera` 在用户态做（RAW p99 → 先曝光后增益）；AWB 可选
  `--hw-awb`（每 1 s 把 red/blue_balance 写回 sensor，硬件增益生效）；没有 ISP 的
  LSC/CCM/降噪，室内低光仍有限。
- **suspend**：hi556/seninf 都有 runtime PM；但流式过程中 s2idle 唤醒后没有重放
  `s_stream`（`hi556_suspend()` 不检查 `streaming`），唤醒后可能黑帧 / `-EPIPE`，
  需要重新打开相机（本项未修）。
- 只验证了 2592×1944、1296×972；hi556 还支持 2592×1444、1296×722，视频节点
  会按 sensor 的最近 mode 返回实际尺寸。
- mainline 仍没有完整的 imgsensor / mtk-cam / ISP 框架；再往上做要么写 seninf/ISP，
  要么移植 vendor camera。

## 快速排查

```bash
dmesg | grep -E "hi556|seninf"       # Hi-556 chip id 0x0556 / bound hi556 5-0020
media-ctl -d /dev/media1 -p           # 必须是 hi556 -> seninf -> camsv0
v4l2-ctl -d /dev/video3 --list-formats-ext
v4l2-ctl -d /dev/v4l-subdev1 --list-ctrls
```

- 没有 `/dev/v4l-subdev1`：先看 `media-ctl -d /dev/media1 -p` 和 dmesg 的
  async bind；`mt6797-seninf` 只在 async complete 后才注册视频节点。
- `STREAMON` 返回 `-EPIPE`：`media-ctl` 里 sensor 和 seninf 的格式/尺寸/Bayer 编码
  不一致，或改了 `horizontal_flip` 后没把视频格式重设成对应 `MBgA/MBRA`。
- `camsv status ... dma ...`：CAMSV 报错，先确认 `CAMSV_IMGO_XSIZE/STRIDE`
  与实际宽高匹配（视频 `S_FMT` 已自动算）。

## 图形界面：`gemini-camera`

镜像里带一个专门的相机程序（`/usr/local/bin/gemini-camera`），
因为普通 V4L2 软件（cheese/kamoso/qv4l2…）不会处理 **MBgA/MBRA 10-bit packed Bayer**。
它按 sysfs 名字找到 `mt6797-camsv*` 节点（`GEMINI_CAMERA_DEV` 或 `--device` 可覆盖），
设成 1296×972 MBgA 流到 FIFO，用户态解包 RAW10、2×2 合并 + 色度降噪（预览）或
Malvar-He-Cutler 去马赛克（拍照）、未过曝像素的灰世界中位白平衡、自动色阶和 sRGB gamma，
GTK3 显示。

- 应用菜单里叫 **Gemini 摄像头**（`/usr/share/applications/gemini-camera.desktop`，
  图标 `gemini-camera`），也可以命令行 `gemini-camera`。
- 预览 **1296×972**，约 **15–25 fps**（A/B 实测 20–23 fps）。
- **拍照**（或按空格）保存 **1296×972** 彩色 PNG 到 `~/图片/GeminiCamera/`；
- **全分辨率拍照** 切到 2592×1944 抓一帧再回到预览，转换约 **10 s**（B 实测）；
- **镜像预览** 只影响显示，照片按 sensor 方向保存；
- **无界面抓拍**：

```bash
gemini-camera --capture /tmp/photo.png
gemini-camera --capture /tmp/photo.png --full
```

依赖：`gtk3`、`python-gobject`、`python-cairo`、`python-numpy`、`v4l-utils`。
`v4l2-ctl` 的格式设置/流式输出由程序自己管理；GUI 运行时再跑 `--capture` 会报
`Device or resource busy`，先关掉 GUI 即可。

如果预览画面像“彩虹/指纹纹路/油膜”，先按上面「RAW10 packed 的位域」检查解包顺序
（历史 bug），再确认镜头是否干净；单纯镜头脏只会是局部雾状、不会有 1–2 像素宽的彩色条纹。
用 `v4l2-ctl -d /dev/v4l-subdev1 -c test_pattern=2` 再拍一张，应该看到标准的 8 条彩条；
拍完记得 `-c test_pattern=0`。

### 硬件白平衡与翻转（2026-12-06）

- **`--hw-awb`**：每 1 s 用当前帧算灰世界增益，写 sensor 的 `red_balance` /
  `blue_balance`（0..2048，256 = 1.0×），写入后硬件增益立即生效，软件不再乘色。
  实测 1296×972：抓拍后 `red_balance=461`、`blue_balance=413`（读回），与
  `v4l2-ctl -d /dev/v4l-subdev1 --get-ctrl=red_balance,blue_balance` 一致。
  不传时保持原软件 AWB。
- **翻转与 fourcc**：`horizontal_flip=1` 后 sensor 报 `SRGGB10`（首行 GRBG→RGGB），
  视频节点必须用 `MBRA`；`gemini-camera` 现在自动读 `horizontal_flip` 选
  `MBgA/MBRA`，且 `--flip 1` 抓完会把 `horizontal_flip` 复位为 0（否则下一次预览
  按 MBgA 流式会 `-EPIPE`）。
- **内核修复（`patches/kernel-7.3.6/0046`）**：7.3.4 端口丢了 7.2.9 的
  `hi556_mbus_code()`，驱动恒报 `SGRBG10`，翻转后会出现红/绿互换、`MBRA` 被拒。
  恢复后实测 `--set-ctrl=horizontal_flip=1` → `--get-subdev-fmt` 报
  `SRGGB10 (0x300f)`，`=0` → `SGRBG10 (0x300a)`（B 机 2026-12-05 夜）。
