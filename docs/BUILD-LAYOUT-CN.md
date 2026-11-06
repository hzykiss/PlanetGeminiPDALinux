# 构建脚本分层（Arch 镜像）

> 2026-11-06 重构。目的：**不同系统/桌面各自独立**，改一个桌面不会顺带影响别的桌面。
> 背景事故：NextKDE 省内存用的「掩码 `plasma-kactivitymanagerd`」写在所有桌面共用的
> 代码里，结果 stock KDE 镜像也被掩掉 → plasmashell 放弃整壳加载 → 黑屏只剩鼠标。

## 分层

```
scripts/60-rootfs.sh                宿主机驱动：起 arm64 容器、传 env、挂载、归档 flavour 镜像
scripts/60-rootfs-inner.sh          容器内极薄入口：exec /scripts/rootfs/build.sh
scripts/rootfs/lib.sh               容器内公共函数
scripts/rootfs/build.sh             公共阶段 1..11（所有 Arch 镜像完全一致）
scripts/rootfs/desktops/<flavour>.sh  单桌面的全部差异
scripts/64-build-kali-image.sh 等   Kali 是另一套（debootstrap/容器 rootfs），不共用本流程
```

容器运行时挂载：`scripts/rootfs` → `/scripts/rootfs`（只读），`/out`、`/overlay`、
`/desktop-configs`、`/docs`、`sources/linux-gemini`→`/src`（只读）、以及 `lib-progress.sh`。

## 桌面脚本的钩子（全部可选）

`scripts/rootfs/desktops/<flavour>.sh` 用函数描述差异，`build.sh` 按固定顺序调用：

| 钩子 | 何时调用 | 用途 |
| --- | --- | --- |
| `desktop_packages` | 阶段 2，pacman 装完基础/图形栈后 | 打印该桌面的包名（每行一个，`#` 注释） |
| `desktop_in_root_setup` | 阶段 2 末 | 装完包后在镜像里跑（`in_root <<'EOS' … EOS`） |
| `desktop_system_units` | 阶段 5 | locale、enable/mask 单元、标记文件 |
| `desktop_profile` | 阶段 5 | 打印 `~/.bash_profile` 里的会话启动段 |
| `desktop_config` | 阶段 6 | 复制/生成桌面配置（`$ROOT` 直接用） |
| `desktop_post` | 阶段 9 之后 | 收尾（目前没人用） |

`desktops/common.sh` 放多桌面共用片段（Plasma 启动段 `common_plasma_profile`、
`common_zh_cn_locale`），避免复制粘贴。

## 改哪里：决策表

| 要改的东西 | 只改这个文件 |
| --- | --- |
| KDE 的包 / 会话 / 配置 / 单元 | `desktops/kde.sh`（配置本体在 `rootfs/desktop-configs/kde/`） |
| NextKDE（KOS/Quickshell） | `desktops/nextkde.sh` + `scripts/61-nextkde-bake.sh` |
| niri / Hyprland / XFCE | 各自 `desktops/<name>.sh` |
| Kali | `scripts/64-build-kali-image.sh`、`65`、`66`、`68`、`69` |
| 所有镜像都要的基础包、图形栈、内核头、ownership、hygiene、镜像打包 | `rootfs/build.sh`（流程）或 `rootfs/lib.sh`（函数） |
| overlay 里的命令/单元/配置 | `rootfs/overlay-linux-gemini/`（所有镜像共享，改前想清楚） |

只影响一个桌面的改动**不要**写进 `build.sh` / `lib.sh` / `common.sh`。

## 为什么用 `in_root`

`in_root <<'EOS' … EOS` 会把正文写成镜像里的 `/tmp/_gemini-step.sh` 再 chroot 执行。
好处：

* 正文是**真正的脚本文件**，单引号、撇号、`$`、反引号都不用转义
  （旧写法把整段系统配置塞进 `chroot … bash -c '…'`，注释里一个撇号就会把引号闭合，
  后半段静默跑进构建容器 —— 曾导致 `chown: invalid user`）；
* 失败时脚本留在镜像 `/tmp`，能直接看现场；
* 需要"可选步骤"用 `in_root_soft`（失败只告警）。

## 加一个新的桌面（示例）

```bash
cat > scripts/rootfs/desktops/foo.sh <<'EOF'
#!/bin/bash
. /scripts/rootfs/desktops/common.sh

desktop_packages() { printf '%s\n' foo-compositor foot fuzzel; }
desktop_profile()  { cat <<'PROF'
if [ -z "${WAYLAND_DISPLAY}" ] && [ "$(tty)" = "/dev/tty1" ]; then exec foo-compositor; fi
PROF
}
EOF
# Makefile 加目标
rootfs-foo:
	@DESKTOP=foo $(MAKE) --no-print-directory rootfs-gemini
```

`rootfs/desktop-configs/foo/` 下的内容会被自动复制到 `~/.config`。

## 验证

```bash
make rootfs-kde                 # 全量构建（内核增量 + 容器内装包 + 打包，约 30 分钟）
make manifest-check             # 清单一致性（命令/单元/补丁）
make manifest-check-rootfs      # 连 out-gemini/rootfs 一起核（内核头、字体、yay、pi、zsh）
tools/check-image-ownership.sh out-gemini/gemini-rootfs-kde.img
```

容器内快速自检（不用刷机）：

```bash
docker run --rm --privileged --platform linux/arm64 \
  -v "$PWD/out-gemini/rootfs:/r" arm64v8/alpine:latest sh -c \
  'mount --rbind /dev /r/dev; mount -t proc proc /r/proc; chroot /r /bin/bash -c "sshd -t && echo sshd-ok"'
```

真机验收：刷 `out-gemini/gemini-rootfs-kde.img` 到 p29，起来后确认
`systemctl is-system-running` = `running`、`journalctl -b | grep -c "Aborting shell load"` = 0、
`systemctl --user --machine=gemini@.host is-active plasma-kactivitymanagerd` = `active`、
截图有壁纸和面板。
