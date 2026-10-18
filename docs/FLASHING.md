# 刷机、备份与恢复

> **警告**
>
> - 刷机可能让设备变砖、丢失数据或 NVRAM/基带校准数据。
> - 本工程的内核目前只有串口可用，**没有显示和键盘**。请先准备好
>   USB-UART 串口线（见 [SERIAL.md](SERIAL.md)），否则刷进去后无法交互。
> - 第一次请只刷 **recovery 分区** 并以 ESC 启动，不要动 `boot`。
> - 刷之前先做备份（下一节）。

---

## 1. 备份

### 1.1 在设备上快速备份启动相关分区

在已 root 的 Android，或已有的 Gemian/Arch 系统上执行：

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

然后把 `/sdcard/gemini-backup` 拷到电脑。

也可以直接运行：

```bash
./scripts/85-backup.sh
```

它会打印上述步骤和 SP Flash Tool 的完整 eMMC 读回方法。

### 1.2 完整 eMMC 读回（SP Flash Tool）

1. 安装最新 SP Flash Tool；
2. 使用与你的 Gemini 分区布局匹配的 scatter 文件；
3. Readback 页：
   - `EMMC_BOOT_1`：`0x0` – `0x40000` → `ROM_0`
   - `EMMC_USER`：`0x0` – eMMC 末尾 → `ROM_1`
4. 用 WwR_MTK 把 dump 拆成可回刷的分区镜像。

参考：

- <https://github.com/gemian/gemian/wiki/Flashing>
- <https://forum.hovatek.com/thread-21970.html>

---

## 2. 方式 A：SD 卡启动（推荐首次尝试）

优点：不动 eMMC 上的任何分区，拔卡即恢复 Android/Gemian。

### 2.1 写 SD 卡

rootfs 默认 6 GiB，请使用 **至少 8 GB** 的 microSD 卡。

```bash
./scripts/80-flash.sh sd /dev/sdX --yes
```

或手工：

```bash
sudo dd if=out/gemini-sdcard.img of=/dev/sdX bs=4M conv=fsync status=progress
sync
```

镜像布局：

```
LBA 0        MBR（一个 0x83 Linux 分区）
LBA 2048     ext4，卷标 GEMINIROOT
```

### 2.2 刷 boot.img 到 recovery

设备进入 fastboot 后：

```bash
fastboot devices
fastboot flash recovery out/gemini-boot.img
fastboot reboot
```

如果 fastboot 不可用，用 SP Flash Tool 的 “Download Only” 只勾选
`recovery`，把文件指向 `out/gemini-boot.img`。

### 2.3 启动

关机，插入 SD 卡，**按住 ESC 再开机**，直到串口出现内核日志。
LK 会从 recovery 分区加载我们的 kernel + initramfs，initramfs 会寻找
卷标为 `GEMINIROOT` 的 SD 卡分区并切换根文件系统。

首次启动后：

```
Arch Linux 7.3.0-gemini aarch64 (ttyS0)
gemini login: root
Password: gemini
```

---

## 3. 方式 B：写到 eMMC 的 Linux 分区

适用于已经安装过 Gemian、存在 `mmcblk0p29` 等 Linux 分区的设备。
**这会清空该分区。**

```bash
# 在设备上（已有 Linux）：
sudo dd if=gemini-rootfs.img of=/dev/mmcblk0p29 bs=4M status=progress
sudo e2fsck -f /dev/mmcblk0p29
```

或从电脑（需要设备 eMMC 以某种方式暴露为块设备）使用
`./scripts/80-flash.sh rootfs /dev/sdX1 --yes`。

然后按方式 A 刷 `recovery`，或把 `boot.img` 刷到当前 Linux 使用的
`boot`/`boot2`/`boot3` 分区。

> 注意：Gemian 的 `boot` 分区可能被 bootloader 写保护（取决于
> 分区工具设置）。刷之前确认你用哪个分区启动。

---

## 4. 方式 C：SP Flash Tool 单独刷分区

1. 打开 SP Flash Tool，加载 Gemini 的 scatter 文件；
2. 选择 **Download Only**（不要选 Format All + Download）；
3. 只勾选要刷的分区：
   - `recovery` → `out/gemini-boot.img`
   - 或 `boot` / `boot2` / `boot3`（风险更高）
4. 点击 Download，然后关机、按住需要的按键、插入 USB；
5. 等进度条完成，拔线，按 ESC 启动 recovery。

> 不同 Android/LK 版本的 scatter 文件不同。务必使用与当前固件匹配的
> scatter，否则可能刷错分区。

---

## 5. 首次启动会发生什么

1. LK 打印版本/分区信息；
2. 加载 `Image.gz`（末尾带 DTB）；
3. 内核打印 `Booting Linux on physical CPU ...`；
4. `gemini_simplefb` 尝试接管 LK framebuffer（失败也不影响串口）；
5. initramfs 等待 MMC，按 `GEMINIROOT` 标签找根分区；
6. 挂载成功后 `switch_root` 到 `/sbin/init`；
7. systemd 在 `ttyS0` 上启动 getty。

如果没有串口输出，先确认：

- 串口线接法/VCC 是否正确（[SERIAL.md](SERIAL.md)）；
- 是否真的从 recovery 启动（按住 ESC 的时机）；
- 刷入的镜像是否完整（`make check`）。

---

## 6. 恢复原厂 / 回到 Android

- 如果只刷了 `recovery`：把备份的 `recovery.img` 刷回去即可。
- 如果刷了 `boot`：刷回备份的 `boot.img`。
- 如果改了分区表：用 SP Flash Tool + 官方固件 “Firmware Upgrade” 恢复
  （会清空数据）。

```bash
fastboot flash recovery backup/recovery.img
# 或 SP Flash Tool 只刷 recovery
```

---

## 7. 常见刷机错误

| 现象 | 原因/处理 |
| --- | --- |
| `fastboot devices` 为空 | 驱动/权限问题；Linux 下加 udev 规则或用 root；换 USB 线/口 |
| `fastboot flash` 提示分区不存在 | LK 版本/分区表不同；用 `fastboot getvar all` 或 SP Flash Tool 查看 |
| 刷完卡在 LK 的 busyloop | DTB 太小/格式不对，或 cmdline 缺少 `bootopt=`；用串口看 LK 日志 |
| 内核启动后无输出 | 串口没切到 UART 模式，或 console 参数不对 |
| 找不到根分区 | 卷标不是 `GEMINIROOT`，或 MMC 驱动没起来；在救援 Shell 里 `blkid`/`dmesg` |
| 启动后立即重启 | 看门狗/panic；串口加 `panic=0` 或减小 initramfs；检查电源 |

更多见 [TROUBLESHOOTING.md](TROUBLESHOOTING.md)。
