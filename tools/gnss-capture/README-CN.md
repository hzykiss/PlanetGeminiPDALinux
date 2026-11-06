# gnss-capture —— 在 stock Gemian 上抓 mnld 写给 /dev/stpgps 的帧

目的：拿到 libmnl 运行期构造的 **106 字节 boot 头** 和 8 条 `0xFE05` setup 命令的**参数**，
这两样是 minihost/dsp-sender 目前唯一还缺的数据（镜像/分片/每秒帧已经全部对齐）。

做法（B 方案，2026-11-05）：
1. 刷 stock Gemian：`-p boot ~/debian-inspect/debian_boot.img`（cmdline 补
   `root=/dev/mmcblk0p29`）+ `-p linux ~/debian-inspect/linux.img`。
   Gemian 的 Android 用户态（含 `mnld` / `libmnl.so`）来自 rootfs 里的
   `/data/system.img`（ext4，642 MB，由 `system.mount` 挂到 `/system`），**不需要大 system 分区**。
2. 开机后 `usb-tethering.service` 把 RNDIS 配成 `10.15.19.82/24` 并起 dhcpd；
   宿主机 `10.15.19.1` 直接 ssh 进去（root，authorized_keys 已预置）。
3. `ptrace-dump` 附加到容器里的 `mnld`（armv7 静态、只用 raw syscall），
   然后 `hal-send.py init/start` 触发一次定位，日志里就有 mnld 的原始帧。
4. 抓完刷回 Arch（`out-gemini/gemini-boot.img` + `gemini-rootfs.img`）。

`ptrace-dump.c` 是 freestanding armv7（`clang --target=armv7-linux-gnueabi -nostdlib`），
用法 `ptrace-dump PID LOGFILE`：记录 `open*` 的路径和所有 `write()` 的 hex（≤2 KB），
`AA F0` 开头的行打 `DSP` 标记。**只观察，不改数据**。
