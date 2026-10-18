===========================================================================
 Gemini PDA - MTK SP Flash Tool 刷机包（无 SD 卡，刷入内部 eMMC）
===========================================================================

本包用于把主线 Linux kernel + Arch Linux ARM 刷进 Gemini 的内部 eMMC。

【重要：先确认分区布局】
本包里的 scatter 对应常见的 Gemian 30/25 双系统布局：

    recovery   start 0x8000       size 0x1000000   (16 MiB)
    linux      start 0xc9000000   size 0x76ddfffff (~29.7 GiB)

只有当你的设备确实有位于 0xc9000000、大小约 29.7 GiB 的 linux 分区时，
才能直接使用本包的 scatter。

快速确认方法：
  * 用 SP Flash Tool 加载 FULL scatter 后，看列表里的 recovery / linux
    的 Start Address 和 Size 是否与上面一致；
  * 或在设备上（Android root / Gemian）运行：
        ls -l /dev/block/by-name/
        cat /proc/partitions
        lsblk -o NAME,START,SIZE,LABEL
  * 或在电脑上运行本工程的：
        scripts/75-plan-internal.sh /path/to/your/scatter.txt

如果布局不一致：不要刷本包的 scatter！请使用你自己的 scatter，然后只把
  recovery 的 file_name 改成 gemini-boot.img
  linux    的 file_name 改成 gemini-rootfs.img
其他分区保持 is_download: false。

===========================================================================
 包内容
===========================================================================

  gemini-boot.img
      主线内核 + 设备树 + initramfs，约 14.55 MiB。
      刷到 recovery 分区（16 MiB）。

  gemini-rootfs.img
      Arch Linux ARM rootfs，ext4，卷标 GEMINIROOT，3 GiB。
      刷到 linux 分区。首次启动后可 resize2fs 扩展到整个分区。

  MT6797_Android_scatter_gemian_30_25_FULL.txt
      recovery + linux 两个分区默认勾选（适合直接完整刷入）。

  MT6797_Android_scatter_gemian_30_25_BOOT-ONLY.txt
      只勾选 recovery（适合先单独测试 kernel）。

  CHECK-LAYOUT.txt
      scatter 里 recovery/linux 的起始地址、大小，以及设备端核对命令。

  SHA256SUMS.txt
      文件校验和。

===========================================================================
 准备
===========================================================================

1. 安装 MTK USB VCOM 驱动（Windows 10/11 可能要先禁用驱动签名强制）。
2. 使用支持 MT6797 的 SP Flash Tool（建议用 Planet 官方固件包内附带的
   版本，或 v5.1640 / v5.1728 / v5.1752 / v5.1804）。
3. 电量 50% 以上，使用可靠的 USB-C 数据线。
4. 建议先备份 boot/recovery/nvram/nvdata（见本工程 docs/FLASHING.md）。

校验文件（可选，但推荐）：

  PowerShell:
    Get-FileHash .\gemini-boot.img   -Algorithm SHA256
    Get-FileHash .\gemini-rootfs.img -Algorithm SHA256
    Get-FileHash .\*.txt             -Algorithm SHA256

  或 CMD:
    certutil -hashfile gemini-boot.img SHA256
    certutil -hashfile gemini-rootfs.img SHA256

与 SHA256SUMS.txt 对比。

===========================================================================
 第一步：只刷 kernel 到 recovery（先测试）
===========================================================================

1. 打开 SP Flash Tool。
2. 点击 "Scatter-loading File"，选择：
      MT6797_Android_scatter_gemian_30_25_BOOT-ONLY.txt
3. 顶部模式选择 "Download Only"。
   （绝对不要选 "Format All + Download" 或 "Firmware Upgrade"）
4. 列表中应该只有 recovery 被勾选，且文件是 gemini-boot.img。
   确认 preloader、lk、nvram、boot、linux 等全部未勾选。
5. 点击 "Download"（绿色箭头）。
6. 把 Gemini 关机，立即用 USB 连接电脑。
7. 等待：红色进度（DA）→ 黄色（写入）→ 绿色圆圈。
8. 断开 USB。

测试启动：
  * 关机，按住 ESC 再开机；
  * 串口（921600 8N1）应看到 LK → 内核 → initramfs；
  * 此时 rootfs 还没刷，initramfs 会进入救援 Shell（正常）；
  * 可在救援 Shell 里执行：
        blkid
        dmesg | grep -i mmc

如果这一步就失败，不要继续刷 rootfs，先检查 kernel/串口/分区布局。

===========================================================================
 第二步：刷 rootfs 到 linux 分区
===========================================================================

1. SP Flash Tool 重新加载：
      MT6797_Android_scatter_gemian_30_25_FULL.txt
2. 模式仍然是 "Download Only"。
3. 确认只有 recovery 和 linux 两个分区被勾选：
      recovery -> gemini-boot.img
      linux    -> gemini-rootfs.img
   其他分区全部未勾选（尤其 preloader、lk、nvram）。
4. 点击 "Download"。
5. 设备关机，插 USB。
6. 等待绿色圆圈。3 GiB 镜像通过 USB 写入通常需要 5–15 分钟，
   中途不要拔线、不要断电。
7. 断开 USB。

如果 SPFT 报 "image is too large" / 分区越界：
  * 说明你的 linux 分区小于 3 GiB，或 scatter 与设备不匹配；
  * 不要强行刷。请用本工程重新生成更小的 rootfs：
        make ROOTFS_SIZE_MB=2000 rootfs
    或使用与设备匹配的 scatter。

===========================================================================
 第三步：首次启动
===========================================================================

1. 关机。
2. 按住 ESC 再开机（recovery 模式，不初始化基带）。
3. 串口应出现：

     [gemini-init] switching to Arch Linux ARM on /dev/mmcblk0pXX
     Arch Linux ARM 7.3.0-rc7-gemini+ (ttyS0)
     gemini login:

4. 登录：
     root / gemini
     （普通用户 gemini / gemini）

5. 扩展文件系统到整个 linux 分区：

     lsblk -f
     sudo resize2fs /dev/disk/by-partlabel/linux
     # 或 sudo resize2fs /dev/mmcblk0pXX

6. 修改默认密码：

     passwd
     passwd gemini

7. 检查硬件状态：

     gemini-info
     lsblk -f
     findmnt /
     dmesg | grep -i mmc

注意：主线内核目前只有串口/存储/I2C 等基础支持；显示、键盘、USB、
Wi-Fi/蓝牙、基带、音频等还没有可用驱动。详见
/usr/share/doc/gemini/KERNEL-STATUS.md。

===========================================================================
 刷回 Android / 救砖
===========================================================================

* 只刷了 recovery：用 SPFT 刷回你备份的 recovery.img 即可。
* 刷了 linux：Android 的 system/userdata 没有被改，但如果要恢复原来的
  Linux 系统，需要重新刷原 Linux 镜像。
* 如果误刷 preloader/lk，或设备无法启动：
    - 打开 SPFT，加载官方完整固件的 scatter；
    - 选择 "Firmware Upgrade"（会清空数据）；
    - 关机插线，等待完成；
    - 只要电脑还能识别 MTK BROM（lsusb 看到 0e8d:0003），通常能救回。

===========================================================================
 常见问题
===========================================================================

* 连不上 / S_TIMEOUT：
    点 Download 后立刻插线；换 USB 2.0 口/线；停掉 ModemManager；
    确认 VCOM 驱动正常。

* 绿色圆圈但启动不了：
    串口看 LK 日志；确认 boot.img <16 MiB、DTB 已追加、cmdline 含
    bootopt=64S3,32N2,64N2；确认是从 recovery 启动。

* 启动后找不到 rootfs：
    救援 Shell 里执行 blkid，确认 linux 分区卷标是 GEMINIROOT；
    如果卷标不对：e2label /dev/mmcblk0pXX GEMINIROOT。

* Android 起不来：
    刷了 userdata/system 就会这样；用官方固件 Firmware Upgrade 恢复。

===========================================================================
 参考
===========================================================================

  docs/SPFLASH.md
  docs/SPFLASH-NO-SD.md
  docs/FLASHING.md
  docs/SERIAL.md
  docs/KERNEL-STATUS.md

祝刷机顺利。记得先备份。
===========================================================================
