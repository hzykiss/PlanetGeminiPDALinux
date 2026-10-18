# 没有 SD 卡：用 SP Flash Tool 刷入 Gemini 内部 eMMC

本文只讨论 **不使用 microSD 卡** 的情况：把 `gemini-boot.img` 刷到
`recovery`，把 `gemini-rootfs.img` 刷到 eMMC 的某个分区里。

> 总体思路
>
> ```
> recovery 分区  <- gemini-boot.img   (kernel + DTB + initramfs，≈14.5 MiB)
> 某个大分区     <- gemini-rootfs.img (Arch Linux ARM，ext4，卷标 GEMINIROOT)
> ```
>
> initramfs 不依赖分区号/分区名，而是扫描所有 eMMC 分区，找卷标
> `GEMINIROOT`。所以 rootfs 放在 `linux`、`userdata`、`system` 甚至
> SD 卡上都可以，只要分区够大、卷标没被改。

---

## 0. 现成的 SP Flash Tool ZIP 包

运行：

```bash
make spflash
```

会生成：

```
out/gemini-archlinux-spflash.zip
```

包内包含：

- `gemini-boot.img`（14.55 MiB）
- `gemini-rootfs.img`（3 GiB ext4，卷标 GEMINIROOT）
- `MT6797_Android_scatter_gemian_30_25_FULL.txt`
  （recovery + linux 默认勾选）
- `MT6797_Android_scatter_gemian_30_25_BOOT-ONLY.txt`
  （只勾选 recovery，用于先测试 kernel）
- `README-FLASH-CN.txt`、`CHECK-LAYOUT.txt`、`SHA256SUMS.txt`

**这个包只适用于 Gemian 30/25 分区布局**（`linux` 位于
`0xc9000000`，大小 `0x76ddfffff`）。如果你的设备是原厂 Android 布局、
没有这个 `linux` 分区，**不要刷 FULL scatter**；请先按
[SPFLASH.md](SPFLASH.md) 用你自己的 scatter，或先用 Planet Partition
Tool / 官方 Linux 固件分区。

3 GiB 的 rootfs 刷入后，可在设备上 `resize2fs` 扩展到整个 `linux`
分区（约 29.7 GiB）。

---

## 1. 先确认你的分区布局

SP Flash Tool 只会按照 scatter 文件里的分区表写数据。**必须使用与当前
设备分区布局匹配的 scatter**（通常来自 Planet 官方 Gemini 固件包，或
你上次刷的 Linux/Gemian 镜像包）。

用下面的脚本列出 scatter 中的分区和大小：

```bash
python3 - <<'EOF'
import re
txt = open('MT6797_Android_scatter.txt', errors='ignore').read()
for blk in re.split(r'-\s*partition_index', txt):
    n = re.search(r'partition_name:\s*(\S+)', blk)
    s = re.search(r'partition_size:\s*(0x[0-9a-fA-F]+)', blk)
    a = re.search(r'physical_start_addr:\s*(0x[0-9a-fA-F]+)', blk)
    if n and s:
        size = int(s.group(1), 16)
        addr = int(a.group(1), 16) if a else 0
        print(f'{n.group(1):20s} start={addr:#012x} size={size:#012x} '
              f'({size/1024/1024/1024:.2f} GiB)')
EOF
```

或者直接运行本工程的辅助脚本：

```bash
./scripts/75-plan-internal.sh /path/to/MT6797_Android_scatter.txt
# 或
make plan SCATTER=/path/to/MT6797_Android_scatter.txt
```

它会打印分区表，并告诉你 `recovery`、`linux`、`userdata`、`system`
哪些能放下我们的镜像。示例输出：

```
recovery         0.02 GiB  OK  (need 0.01 GiB)
boot             0.02 GiB  OK  (need 0.01 GiB)
linux           29.72 GiB  OK  (need 6.00 GiB)
userdata         3.00 GiB  TOO SMALL  (need 6.00 GiB)
system           2.50 GiB  TOO SMALL  (need 6.00 GiB)

建议:
  * gemini-boot.img -> recovery  (按住 ESC 启动)
  * gemini-rootfs.img -> linux  (推荐：不影响 Android)
```

### 关键尺寸

| 镜像 | 大小 | 说明 |
| --- | --- | --- |
| `gemini-boot.img` | 15,255,552 B ≈ 14.55 MiB | 必须放进 16 MiB 的 `recovery`/`boot` |
| `gemini-rootfs.img`（默认） | 6,442,450,944 B = 6 GiB = `0x180000000` | 需要 ≥ 6 GiB 的分区 |
| `gemini-rootfs.img`（缩小版示例） | 约 2.2 GiB | 用 `ROOTFS_SIZE_MB=2200` 重新构建 |

> 实际已用空间约 1.1 GiB。6 GiB 只是留出安装软件的空间，可以缩小。

---

## 2. 选择 rootfs 放在哪里

按优先级选择：

### 方案 A（最佳）：刷到 `linux` 分区

适用于已经装过 Gemian / Planet Linux，或使用过 Planet Partition Tool
分区的设备。Gemian 常见布局里：

```
linux      size ≈ 31.7 GiB
userdata   size ≈ 3 GiB
recovery   size = 16 MiB
boot       size = 16 MiB
```

`linux` 分区足够大，且本来就是给 Linux rootfs 用的：

- 不影响 Android 的 `system`/`userdata`；
- 刷坏 rootfs 只需重刷 `linux` 分区；
- 推荐。

有些 Gemian 布局里还有一个 `linux_boot` 分区（16 MiB），理论上也可以
放 `gemini-boot.img`。但不同 LK/分区工具的按键映射不同，**第一次测试
仍建议刷 `recovery`**，确认能启动后再考虑其他 boot 槽位。

### 方案 B：刷到 `userdata` 分区（会清空 Android 数据）

如果 scatter 里没有 `linux`，但 `userdata` ≥ 6 GiB：

- 把 rootfs 刷进 `userdata`；
- **Android 的用户数据会被清空，Android 之后无法正常启动**（因为它的
  userdata 变成了我们的 ext4 rootfs）；
- `system`、`boot` 不动，需要时可以刷回官方 `userdata.img` 恢复 Android
  （数据无法恢复）。

### 方案 C：刷到 `system` 分区（破坏 Android 系统）

`system` 通常只有约 2.5 GiB，默认 6 GiB rootfs 放不下。可以：

```bash
make ROOTFS_SIZE_MB=2300 rootfs
bash scripts/70-assemble.sh
```

然后刷到 `system`（前提是 `system` ≥ 2.3 GiB）。

- **Android 系统会被覆盖，无法启动**；
- 适合“这台机器只跑 Linux”的情况；
- 需要恢复 Android 时用官方完整固件 `Firmware Upgrade`。

### 方案 D：没有足够大的分区

如果 `linux`/`userdata`/`system` 都太小：

1. 用 Planet 官方 **Partition Tool** 重新分区，创建 Linux 分区
   （会清空整机数据）；
2. 或先用 SPFT 刷 Planet 官方 Linux/Gemian 固件（`Firmware Upgrade`），
   得到带 `linux` 分区的布局；
3. 然后再按方案 A 刷本工程的 boot/rootfs。

> 没有 SD 卡、又想保留 Android，同时又不重新分区，是不可能的：
> 必须有一块空间给 Arch rootfs。

---

## 3. 备份（务必先做）

至少备份：

- `recovery`、`boot`、`boot2`、`boot3`
- `nvram`、`nvdata`、`nvcfg`、`protect1`、`protect2`、`persist`

在已 root 的 Android 或已有 Linux 上：

```bash
su -
mkdir -p /sdcard/gemini-backup
for p in boot recovery boot2 boot3 lk preloader nvram nvdata nvcfg \
         protect1 protect2 persist persistbak; do
    d=/dev/disk/by-partlabel/$p
    [ -e "$d" ] && dd if="$d" of=/sdcard/gemini-backup/$p.img bs=4M
done
sync
```

没有 root、也没有 SD 卡时，用 SPFT 的 **Readback** 把 eMMC 读回电脑
（见 [SPFLASH.md](SPFLASH.md) 第 4 节）。这一步比较慢，但能在刷坏后
恢复。

---

## 4. SP Flash Tool 刷入步骤

下面假设你已经装好 VCOM 驱动、能打开 SPFT，并且 scatter 能正常加载。

### 4.1 刷 kernel 到 recovery

1. SPFT 加载 scatter；
2. 顶部模式选择 **Download Only**；
3. 在分区列表中 **只勾选 `recovery`**；
4. 点击 `recovery` 行的 Location，选择
   `C:\gemini\gemini-boot.img`（Linux 下选 `out/gemini-boot.img`）；
5. 确认 `preloader`、`lk`、`nvram`、`boot`、`linux` 等全部 **未勾选**；
6. 点击 **Download**；
7. 设备关机，立即用 USB 连接电脑；
8. 等待红色 → 黄色 → **绿色圆圈**；
9. 断开 USB。

此时不要急着刷 rootfs，可以先测试 kernel 是否能启动：

- 按住 **ESC** 开机；
- 串口应看到 LK → 内核 → initramfs；
- 因为 rootfs 还没刷，initramfs 会进入救援 Shell（这是正常的）；
- 在救援 Shell 里可以 `blkid`、`dmesg`，确认 eMMC 被识别。

### 4.2 刷 rootfs 到选定分区

以 `linux` 为例（`userdata`/`system` 同理）：

1. SPFT 仍选择 **Download Only**；
2. 在分区列表中 **只勾选 `linux`**；
3. 点击 `linux` 行的 Location，选择
   `C:\gemini\gemini-rootfs.img`；
4. 确认其他分区全部未勾选；
5. 点击 **Download**；
6. 设备关机，插 USB；
7. 等待绿色圆圈。6 GiB 镜像通过 USB 写入可能需要 **10–30 分钟**，
   中途不要拔线、不要断电；
8. 断开 USB。

> 如果 SPFT 报 “image is too large” / 分区越界：
> - 说明该分区小于镜像。换一个更大的分区，或
> - 用 `make ROOTFS_SIZE_MB=... rootfs` 重新生成更小的镜像。
>
> `ROOTFS_SIZE_MB` 必须小于目标分区大小，并留一点余量。

### 4.3 首次启动

1. 关机；
2. 按住 **ESC** 再开机（recovery 模式，不初始化基带）；
3. 串口 921600 8N1 应看到：

```
[gemini-init] switching to Arch Linux ARM on /dev/mmcblk0pXX
...
Arch Linux ARM 7.3.0-rc7-gemini+ (ttyS0)
gemini login:
```

4. 登录 `root / gemini`；
5. 检查根分区：

```bash
findmnt /
lsblk -f
blkid
```

6. 如果 eMMC 分区比镜像大，扩展文件系统：

```bash
# 以 linux 分区为例，先确认设备名
lsblk -f
sudo resize2fs /dev/disk/by-partlabel/linux
# 或者 sudo resize2fs /dev/mmcblk0pXX
```

---

## 5. 刷到 `userdata` / `system` 的额外说明

### 5.1 刷到 `userdata`

- SPFT 里只勾选 `userdata`；
- 这会清空 Android 数据；
- Android 仍会尝试挂载 userdata，发现不是它预期的文件系统后可能反复
  重启或报错；如果不需要 Android，可以忽略；
- 想恢复 Android：用官方固件 `Firmware Upgrade`，或单独刷回官方
  `userdata.img`（数据无法恢复）。

### 5.2 刷到 `system`

- 默认 6 GiB 镜像通常放不下（`system` 常见约 2.5 GiB）；
- 先缩小 rootfs：

```bash
make ROOTFS_SIZE_MB=2300 rootfs
stat -c '%s bytes' out/gemini-rootfs.img
```

- 确认镜像字节数 < scatter 中 `system` 的 `partition_size`；
- 只勾选 `system` 刷入；
- Android 系统被覆盖，无法启动；恢复需完整官方固件。

---

## 6. 刷回 Android / 救砖

### 只刷了 recovery/linux

- 刷回备份的 `recovery.img` 即可恢复原启动；
- 如果刷了 `linux`，Android 不受影响；
- 如果刷了 `userdata`/`system`，需要恢复对应的官方镜像或完整固件。

### preloader/lk 被误刷

- 打开 SPFT，加载 **完整官方固件** 的 scatter；
- 选择 **Firmware Upgrade**（会清空数据）；
- 关机插线，等待完成；
- 只要 BROM 还能识别（`lsusb` 看到 `0e8d:0003`），通常可救回。

### 完全无法进入 Download Mode

- 换 USB 线/口/电脑；
- 充电 30 分钟后再试；
- 尝试按住 ESC 或侧键再插线；
- 最后手段是拆机短接 test point（不建议）。

---

## 7. 无 SD 卡刷机检查清单

- [ ] 已确认 scatter 与当前分区布局匹配
- [ ] 已备份 boot/recovery/nvram/nvdata
- [ ] `gemini-boot.img` ≤ 16 MiB
- [ ] rootfs 镜像 ≤ 目标分区大小（默认 6 GiB）
- [ ] 只勾选目标分区，绝不勾 `preloader`/`lk`
- [ ] 刷 rootfs 时保持 USB 连接 10–30 分钟
- [ ] 刷完按住 ESC 启动，串口 921600 有输出
- [ ] 登录后 `passwd` 修改默认密码
- [ ] 如果刷了 `userdata`/`system`，确认不再需要 Android

---

## 8. 推荐流程（一句话版）

> 有 `linux` 分区：`recovery` ← `gemini-boot.img`，`linux` ←
> `gemini-rootfs.img`，按住 ESC 启动。
>
> 没有 `linux` 但有 ≥6 GiB 的 `userdata`：`recovery` ← boot.img，
> `userdata` ← rootfs.img（会清空 Android 数据）。
>
> 都没有：先用 Planet Partition Tool 分区或刷官方 Linux 固件，再按上面做。
