# NextKDE（KOS Desktop Shell）在这个工程里的构建方式

## 它是什么

[NextKDE](https://github.com/NextKde/NextKde)（上游安装文档用的是
`https://github.com/SuceV587/NextKde`）是一个基于 **Quickshell** 的桌面 shell：
顶栏、浮动 Dock、启动器/全局搜索、通知中心、设置，液态玻璃/磨砂/Material 外观，
下接 KWin、NetworkManager、PipeWire、BlueZ、systemd。它**替代 plasmashell**，
但合成器仍然是 **KWin（Plasma 6 Wayland）**。

组件划分：

| 部分 | 语言 | 作用 |
| --- | --- | --- |
| shell | QML（Quickshell） | 顶栏/Dock/启动器/通知/设置等界面 |
| `kos-platform` | C++（Qt6 / KF6 / KWin 头文件） | 桌面接入（窗口、工作区、快捷键……） |
| `kos-data-service` | Go | 指标/历史/共享天气等服务 |
| `tools/kosctl` | Python 3.9+ | 选版本、`doctor` 依赖检查、`install`、`start` |

上游要求：Plasma 6 Wayland + **KWin 6.6+** + **Quickshell 0.3.x** + Qt 6.6+。

## 在这台 Gemini 上的可行性（2026-11-03 核对）

| 项目 | 结论 |
| --- | --- |
| `quickshell` 有没有 aarch64 包 | **有**，ALARM `extra/quickshell 0.3.2-1` |
| 构建依赖 | 全部可装：cmake 4.4.5、ninja、gcc 16.1、go 1.27、patchelf、extra-cmake-modules 6.31、qt6-* 6.12、kwin 6.8.2、kdecoration、libplasma、kglobalaccel、kio、kcmutils、kiconthemes、kwindowsystem、vulkan-headers、wayland-protocols |
| KWin 版本满足 6.6+ | 满足（6.8.2） |
| 能不能在**做镜像时**就编好 | **不能**：本仓库的镜像构建跑在 `docker --platform linux/arm64`（qemu 用户态模拟），编译 Qt/KWin C++ + Go 会要几个小时 |
| 设备上原生编译 | 可行，预计 **30–60 分钟**（4×A72/A53，2 GB 内存，Go 和 C++ 都会慢，`-j2` 更稳） |

## 本工程的做法：镜像装环境，首次开机编源码

1. `make rootfs-nextkde` → `DESKTOP=nextkde` 分支：
   - 装 Plasma/KWin 运行环境（`kwin plasma-workspace plasma-desktop konsole dolphin`）
     + `quickshell` + 全部构建依赖 + fcitx5 中文输入；
   - 写 `/etc/gemini/nextkde.enabled`；
   - enable `gemini-nextkde-install.service`（`WantedBy=multi-user.target`）；
   - `.zprofile` 和 KDE 分支完全一样（`startplasma-wayland`，含转屏/缩放守护）。
2. 首次开机，`gemini-nextkde-install.service`（`ConditionPathExists` 双保险）跑
   `/usr/local/bin/gemini-nextkde install`：
   - 等网络（`ping 1.1.1.1`，最多 10 分钟）；
   - `git clone --depth 1 --branch main https://github.com/NextKde/NextKde.git
     /home/gemini/.local/src/NextKde`（`NEXTKDE_REPO` / `NEXTKDE_REF` 可覆盖）；
   - 以 `gemini` 用户 `./tools/kosctl doctor` → `./tools/kosctl install` → `./tools/kosctl start`；
   - 成功写 `/var/lib/gemini/nextkde.done`，日志 `/var/log/gemini-nextkde.log`。
   - `TimeoutStartSec=7200`；失败只影响这一次开机，下次开机会重试。
3. 手动操作：

```bash
gemini-nextkde status            # 装没装、quickshell 有没有跑、日志尾部
gemini-nextkde install main      # 手动编译部署（默认 main，也可给 tag）
gemini-nextkde start             # 让 NextKDE 接管桌面
```

## 验证清单（首次开机之后）

```bash
systemctl status gemini-nextkde-install.service   # 应该 Done 过
cat /var/lib/gemini/nextkde.done                  # 时间戳
pgrep -a quickshell                               # shell 在跑
pgrep -a plasmashell                              # 应该是空（被接管）
tail -50 /var/log/gemini-nextkde.log
```

界面看：顶部面板 + 底部浮动 Dock；`kosctl status` 里能看到服务状态。

## 风险 / 需要注意

- **Mali-T880（panfrost）+ 液态玻璃**：NextKDE 的模糊/玻璃效果靠 shader，T880 是
  Midgard，性能有限。如果卡顿，先在 NextKDE 设置里关模糊/玻璃，或降
  `KOS_*` 里的效果开关（上游文档 `docs/AppearanceArchitecture.zh-CN.md`）。
- **内存**：Quickshell + KWin + 浏览器在 2 GB 上很紧，建议开 zram（镜像默认有）并少开标签页。
- **显示缩放**：本机必须 `scale=1`（2160×1080），分数缩放虽然 2026-11-03 复测可用，
  但 NextKDE 自己的缩放设置和 KWin 是两套，先别动。
- **qemu 里不要尝试编 NextKDE**：`make rootfs-nextkde` 只装依赖，源码编译交给设备。
- **回退**：本镜像里 plasmashell 仍然装着，`kosctl stop`/停掉 quickshell 后
  `systemctl --user restart plasma-plasmashell.service` 就能回到原生 Plasma。
- 上游只维护最新正式版；`NEXTKDE_REF` 固定 tag 更适合可复现的镜像。
