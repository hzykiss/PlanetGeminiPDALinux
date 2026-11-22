# GNSS：内核从固件引导 DSP（2026-11-14，补丁 0088）

## 之前是怎么做的

用户态 `gemini-gnssd` 自己灌镜像：它拿着 106 字节 boot header 的十六进制和
`/etc/gemini/gnss/dsp-image.bin`（61 440 字节厂商镜像），通过 `/dev/gnss0` 一条条写
`0xFE08`（header）/`0xFE0C`（1400 字节分片）帧，每帧等 ACK（`0xFE31`/`0xFE32`），
然后发 8 条 `0xFE05` setup，之后每秒读测量帧。

## 现在

`drivers/gnss/mtk-consys.c` 在 **open /dev/gnss0 时**做同样的事：

1. `request_firmware("mediatek/mt6797/gnss_dsp_6797.bin")`；文件是 header + 镜像，
   header 的 byte14 是镜像的 16 位字数、byte22 是分片数，**两项都要和实际长度对上**。
2. 发 header 帧，等 `0xFE31`（最多 5 次，等待 200 ms 起翻倍）。
3. 按 1400 字节切片发 `0xFE0C`，每片等 `0xFE32`（序号要对上）。
4. 引导期间收到的 ACK 帧不进 FIFO（解析器吃掉），最后一片 ACK 之后 DSP 开始输出的
   字节原样交给用户态。
5. `/sys/bus/platform/devices/mt6797-gnss/dsp_ready` 报 1，`gemini-gnssd` 看到它就
   **跳过灌镜像**，只发 setup 帧并读测量。

固件文件不存在时驱动只告警并继续（老镜像/没装固件的板子仍由用户态灌），所以这是
向后兼容的增量。

## 为什么不用上游那份驱动

gemini-pda-mainline 的 0419/0451/0454/0636 是一条**独立**的 `drivers/gnss/mt6797.c`，
它依赖他们自己的 CONSYS STP API（`mt6797_consys_stp_attach/send/detach`、
`mt6797_consys_gps_function`）。我们的 CONSYS 是另一套（`mt6797_consys_gnss_acquire/
set_power/transmit/release` 的 lease 模型），那套 API 在本机不存在，装上去要连带移植
他们整个 CONSYS 层（88 个 soc-mediatek 补丁）。所以只把**引导逻辑**搬过来，接在我们
自己的客户端上。

## 固件文件怎么来

```bash
# 厂商镜像随仓库维护：vendor-blobs/gnss/dsp-image.bin（sha256 898a5cca…）
python3 tools/gnss-dsp-firmware.py /tmp/gnss_dsp_6797.bin
# 构建时 scripts/rootfs/build.sh 会把它装成
#   /lib/firmware/mediatek/mt6797/gnss_dsp_6797.bin
```

header 来自 `tools/gnss-capture/harness/capture-gemian-frames.txt` 的 `HDR` 行
（真机 mnld 发出来的原样字节），脚本会校验长度/字数/分片数三项一致才写文件。

## 验证

```bash
gemini-gnss on           # 或 systemctl start gemini-gnss
cat /sys/bus/platform/devices/mt6797-gnss/dsp_ready     # 1 = 内核引导完成
journalctl -b -k | grep -i "GNSS DSP"                   # "GNSS DSP 已从固件引导（61440 字节 / 44 片）"
journalctl -t gemini-gnssd | tail                       # "内核已从固件引导 DSP（dsp_ready=1），跳过灌镜像"
gemini-gnss status                                      # 每秒测量条数 / 最强 C/N0
```

顺带说明：**位置解算仍然在用户态**（而且室内没有星历，定不了位），这次改的是"谁把
DSP 引导起来"，不是解算器。
