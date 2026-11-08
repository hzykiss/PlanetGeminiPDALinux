# fmtools（上游原样，GPL-2+）

`fm` 和 `fmscan` 这对 V4L2 收音机命令行工具，作者 Ben Pfaff，上游
`http://benpfaff.org/fmtools/`（该站点已经打不开），这里的文件取自 Debian 源码包
`fmtools 2.0.8`（`https://sources.debian.org/src/fmtools/`），内容未改动。

构建时由 `scripts/rootfs/build.sh` 用 `-DVERSION='"2.0.8"'` 编译成
`/usr/local/bin/fm` 与 `/usr/local/bin/fmscan`。

用法：

```bash
fm 91.4 70        # 调到 91.4 MHz，音量 70%
fm on / fm off    # 取消静音 / 静音
fm + / fm -       # 音量加减
fmscan            # 扫频，打印有信号的频点（进度条会刷屏，可重定向）
```
