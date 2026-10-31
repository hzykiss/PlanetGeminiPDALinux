# 两台 Gemini 开发机（A/B）：连接、刷机、验证

本文是「日常怎么操作这两台设备」的一页速查，内容与 `~/.pi/agent/AGENTS.md`
里的记忆保持一致（那份记忆只在本机，这份随仓库走）。

| | A | B |
| --- | --- | --- |
| eMMC serial | `0x22da8f3a` | `0x5b3ff93b` |
| WiFi（首选） | `192.168.88.144` | `192.168.88.132` |
| USB gadget | `10.15.19.82` | `10.15.20.83` |
| 宿主机 gadget 侧 | `10.15.19.1/24`（USB 口 1-5） | `10.15.20.1/24`（USB 口 1-1） |
| 登录 | `sshpass -p gemini ssh root@<ip>`（也有 `gemini` 用户） | 同左 |

- WiFi 地址是 DHCP，变了就在设备上 `ip -br addr show wlan0` 看一眼。
- **USB 可以一直插着**：它同时给设备供电/充电，插着不影响使用，也不影响刷机。
  只有需要模拟拔插（重枚举 gadget、救砖、换线）时才临时断开。
- 宿主机的 gadget 地址由 **NetworkManager 静态配置**持有（A `10.15.19.1/24`、
  B `10.15.20.1/24`，`never-default=yes`），设备重启/重新插拔后自动恢复，
  不用再手工跑脚本。第一次配置（或换了 USB 口）时：

  ```bash
  sudo tools/nm-gadget-addresses.sh    # 按 USB 口 5→A、1→B 写进 NM 档案
  ```

  旧的 `tools/netconsole-host-setup.sh` 仍可用（`--wait` 供 udev 场景），
  但它手工 `ip addr add` 的地址会被 NM 覆盖，现在只作为没有 NM 时的兜底。
  不想管 USB 网段时直接用 WiFi 的 IP 就行。

## 刷内核（无需按键，无需 Windows/SPFT GUI）

```bash
cd ~/plant-gemini-pda-linux
make kernel-gemini bootimg-gemini            # -> out-gemini/gemini-boot.img
DEVICE_PASSWORD=gemini ./scripts/81-spft-flash.sh --reboot 192.168.88.144   # 只刷 A
DEVICE_PASSWORD=gemini ./scripts/81-spft-flash.sh -n                        # A + B
```

原理与要点：

1. **启动链分区是 preloader 写保护的**：`boot`/`lk`/`lk2`/`logo`/`tee1`/`tee2`/
   `keystore` 从 Linux 里 `dd` 到 `/dev/mmcblk0p22` 会**返回成功但数据被丢弃**
   （`iflag=direct` 读回永远是旧内容，dmesg 也没有任何 I/O 错误）。只有
   preloader/DA 能写。
   `p1`(recovery)、`p2`(para)、`p28`(cache)、`p30`/`p31`(boot2/boot3)、`p29`(rootfs)
   是可写的。
2. **preloader 每次开机都会以 `0e8d:2000` 枚举约 2 秒**，SP Flash Tool 的 console
   模式会等 120 s。所以「起 SPFT（`flash_tool -i config.xml`）→ `ssh reboot`
   目标机」就能自动抓到并写入，设备随后正常启动。
3. 脚本自动生成「只勾选目标分区」的 scatter + console 配置。

### 不用手工拔插：用 USB 的 `authorized` 开关代替

宿主机不需要人蹲在设备旁边，`/sys/bus/usb/devices/<总线>-<口>/authorized` 就等价于
拔线/插线（设备仍由电池/其它供电，只是从主机"拔掉"再"插回"）：

```bash
# 找到设备的 USB 路径（刷机模式是 0e8d:2000，正常模式是 2e04:c068 之类）
for d in /sys/bus/usb/devices/*; do [ -f "$d/idVendor" ] || continue
  printf '%s %s:%s
' "$d" "$(cat $d/idVendor)" "$(cat $d/idProduct)"; done

sudo -S -p '' sh -c 'echo 0 > /sys/bus/usb/devices/1-1/authorized'   # 等价于拔线
sleep 2
sudo -S -p '' sh -c 'echo 1 > /sys/bus/usb/devices/1-1/authorized'   # 等价于插回
```

两个场合都用得上：

1. **刷写结束后**，设备停在刷机模式不会自己启动，`authorized 0 → 1` 一次它就
   退出刷机模式正常开机（`Download Succeeded` 之后做）。
2. 抓 preloader 时如果错过了 2 秒窗口，也可以先 `authorized 0`，起 SPFT，再
   `authorized 1`，设备重新枚举的那一瞬间正好落在扫描窗口里。

注意 `1-1` 要按上面的循环现场确认（换 USB 口会变成 `1-2`、`2-1` 等）。

**两台要一台一台刷**：先刷 A 再立刻刷 B 时，第二次的 SPFT 可能抓到 A 还没消失的
preloader（`/dev/ttyACM0`），结果 A 被写两次、B 没变。刷完用
`head -c <镜像大小> /dev/mmcblk0p22 | sha256sum` 和本地镜像比对，或确认
`dmesg | grep "Linux version"` 的 `#NN` 变新。

### 刷机纪律（2026-10-31 踩了两次，务必遵守）

1. **一次刷机只能有一个控制器**：跑 `81-spft-flash.sh` 就别再手工起 `flash_tool`、
   也别 `pkill` 它。中途杀掉 SPFT 会把设备留在「下载代理已加载」状态
   （USB `0e8d:2001` = `DA_HIGHSPEED_VCOM`，见 `usb_setting.xml`），
   而 SPFT 的 *Search usb* 只从 BROM/Preloader（`0003`/`2000`）开新会话，
   **2001 永远等不到握手** → 只能冷启动。
2. **失败不要立刻重试**：`81-spft-flash.sh` 现在默认只试一次（`--attempts N` 可显式重试），
   失败时直接告诉你「拔电源/长按电源 10 s」。实测立刻重试的几次全是白等 120 s，
   而且又多杀了一次会话、把设备状态搞得更死。
3. **USB 端口的软件"拔插"救不了 DA 模式**（实测）：
   - `authorized 0 → 1`：只是重新授权，设备编号不变；
   - `unbind → bind`：只是重新绑定驱动；
   - `USBDEVFS_RESET`（ioctl 20）：会把 `0e8d:2000` 变成 `0e8d:2001`（DA 模式），
     并没有掉电重启；
   这块板子有电池，CH340/xHCI 这些端口也**没有 VBUS 开关**，所以主机侧做不到断电。
4. **镜像越小越好**：同一根线、同一个口，6 GiB 的 Arch 镜像从来没失败过，
   12 GiB 的 Kali 镜像今天失败了两次（一次在 6 GiB、一次在 2.4 GiB）。
   现在 Kali 镜像默认只留 384 MiB 余量（分区首启会自己长到 57 G）。

两个坑（脚本已处理，手工做时要记住）：

- scatter 里的 `file_name` 必须是**相对路径**（相对散列文件所在目录）。写绝对路径
  会被工具判成 `Enable(0)` + 空路径，日志里表现为
  `rom list:Index(23), Enable(0),Path:`，然后工具直接退出。
- **先等日志出现 `Search usb` 再重启**。先重启再起工具会错过约 2 s 的 preloader 窗口，
  表现为 120 s 后 `Failed to find USB port` / `S_TIMEOUT (1042)`。

刷成功的判据：`dmesg | grep -m1 "Linux version"` 里的 `#NN` 递增（当前两台都是 `#99`），
设备自动重启进桌面，不需要再按电源键。

### 不刷 boot 也能试内核（备用手段）

把镜像 `dd` 到 `p1`(recovery)，再往 `p2`(para/misc) 写标准 bootloader message
（`command[32] = "boot-recovery"`），LK 就会从 recovery 分区启动；把 p2 清零恢复
正常启动。2026-10-30 实测有效，用来在不动 boot 分区的前提下验证内核。

备份在 `/home/hzy/p22-backup/`：两台 p22 的 16 MiB 整分区镜像，以及 B 原来的 p1。

## 音频验收（别用错基准）

- 测扬声器/模拟通路：`aplay -D hw:0,0` 直放（S16/S24 都干净），**不要**拿默认的
  PipeWire 链路当基准（历史上它走坏的 S32 路径，看到的是 3/5/7/9 kHz 镜像）。
- 桌面链路应该是 `s24-32le`：

  ```bash
  su gemini -s /bin/bash -c 'XDG_RUNTIME_DIR=/run/user/1001 pw-top -b -n1' | grep sink
  # I 44 2048 48000 ... S24_32 2 48000 alsa_output.platform-sound.HiFi__Speaker__sink
  ```

  看到 `S32LE` 说明内核没带 patch 0028/0029。
- 空闲 8 s 后 sink 应为 `IDLE`（`51-gemini-no-suspend.conf`），不是 `SUSPENDED`；
  挂起会吃掉每次出声的前 0.9 s 并让功放重新编程（砰一声）。
- `HPL/HPR Mux` 必须是 `Audio Playback`（不是 `LoudSPK Playback`、更不是 `Open`）。

背景与实测数据见 [PROGRESS-CN.md](PROGRESS-CN.md) 的
「2026-10-30：扬声器爆音/杂音的真正原因（S32 播放）」。

## 媒体/硬解能力

```bash
ssh root@<ip> 'bash -s' < tools/gemini-media-check.sh   # 需要 gstreamer/ffmpeg/v4l-utils
```

结论（`#100`）：只有 **JPEG** 有硬件编解码（`/dev/video0` 编码、`/dev/video1` 解码，
`mtk-jpeg`）；H.264/HEVC/VP8/VP9/MPEG2/4 没有 V4L2 设备，只能软解——1080p H.264
约 10 倍实时，够用。JPEG 的 M2M drain 已在 patch 0030 修好，MJPEG 视频可以
硬解（1080p 42 fps，比 libjpeg-turbo 的 84 fps 慢，但编码快 1.6 倍）。
`pacman` 需要 Landlock，`#100` 起已打开（否则要 `DisableSandbox*`）。

**默认走哪条路**：实测软解 JPEG 更快、硬编 JPEG 更快，所以
`/etc/environment.d/50-gemini-codecs.conf` 里改掉了 GStreamer 的 rank
（`jpegdec:MAX,v4l2jpegdec:0,jpegenc:0,v4l2jpegenc:MAX`）——自动选路
（decodebin/playbin/encodebin）解 JPEG 用软件、编 JPEG 用硬件；显式点名
`v4l2jpegdec`/`jpegdec` 时 rank 无效，想省 CPU 仍可强制硬解。KDE 的播放器
走 Qt6/ffmpeg，ffmpeg 默认就是软解，不需要额外配置。
