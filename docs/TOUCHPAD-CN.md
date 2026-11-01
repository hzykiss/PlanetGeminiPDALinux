# 触摸屏当触摸板（相对鼠标）——实现与固化记录

Gemini 的触摸屏可以工作在两种模式下，用 `gemini-config` 的 **touchpad** 开关切换：

| 模式 | 行为 | 谁在处理输入 |
| --- | --- | --- |
| **绝对**（默认） | 点哪指哪 | 合成器直接吃触摸屏事件 |
| **相对 / 触摸板** | 单指拖动移光标、轻点=左键、按住 1 s=拖拽、按住一指再点第二指=右键、双指滑动=滚轮 | 上游 `TouchpadEmulator` 抢走设备，合成器只看虚拟鼠标 |

实现用的是开源项目
[CalcProgrammer1/TouchpadEmulator](https://github.com/CalcProgrammer1/TouchpadEmulator)
（GPL-2.0-or-later，单个 C 文件，为 Linux 手机/平板做的"触摸屏当触摸板"工具）。
**不自研**：手势、边缘处理、虚拟鼠标的细节都由上游维护。

---

## 0. 每个镜像都装（2026-11-01 定）

TouchpadEmulator **不是 Kali 专属**：所有构建出来的系统（Kali、Arch KDE/niri/XFCE…）
都默认带它，`gemini-config` 的 touchpad 开关在所有镜像里都能用。

| 镜像 | 在哪构建 | 说明 |
| --- | --- | --- |
| Kali | `scripts/66-touchpad-emulator.sh`（arm64 Kali 容器，`64` 调用） | 装 `/usr/bin/TouchpadEmulator` + `libdbus-glib-1-2` |
| Arch（KDE/niri/Hyprland/XFCE） | `scripts/60-rootfs-inner.sh` 末尾（arm64 Arch 容器里 `pacman -S dbus-glib gcc make pkgconf` → `make`） | 装完把 gcc/make/pkgconf 再 `pacman -Rns` 掉，镜像不会变大 |
| 共同部分 | overlay：`etc/modules-load.d/uinput.conf`、`etc/udev/rules.d/10-uinput.rules`、`multi-user.target.wants/gemini-touchpad.service`、`/usr/local/bin/gemini-touchpad-check` | 两边都从 overlay 拿到，单元默认 enabled（绝对模式下 `ExecCondition` 会跳过） |

内核侧两边都用同一个 `CONFIG_INPUT_UINPUT=m`（`patches/config/gemini-arch-linux-gemini.fragment`），
所以 `uinput.ko` 随镜像走。**给已经在跑的老镜像补装**：
`scp out-gemini/modules/.../uinput.ko` + `depmod -a` + `modprobe uinput` +
`pacman -S dbus-glib`（Arch）或 `apt-get install libdbus-glib-1-2`（Kali）+
拷 `/usr/bin/TouchpadEmulator`（可以从 `out-kali/rootfs/usr/bin/` 拿，glibc 二进制两边通用）。

## 1. 组件一览

| 组件 | 路径（镜像内） | 作用 |
| --- | --- | --- |
| 开关 | `gemini-config` → `touchpad` | TUI / `nonint do_touchpad 0\|1` |
| 状态文件 | `/etc/gemini/touch-mode` | 内容 `rel` 或 `abs`（默认 `abs`） |
| 条件脚本 | `/usr/local/bin/gemini-touchpad-check` | `ExecCondition`：`rel` 时返回 0，否则跳过整个服务 |
| 服务 | `/etc/systemd/system/gemini-touchpad.service` | `ExecStart=/usr/bin/TouchpadEmulator --no-buttons --no-slider --no-keyboard --rotation-override 270` |
| 二进制 | `/usr/bin/TouchpadEmulator`（arm64，74 KB） | 上游程序，钉在提交 `aa6a487` |
| 构建脚本 | `scripts/66-touchpad-emulator.sh` | 在 arm64 Kali 容器里编译并装进 rootfs |
| 内核 | `CONFIG_INPUT_UINPUT=m` | 虚拟鼠标需要 `/dev/uinput` |
| 模块加载 | `/etc/modules-load.d/uinput.conf` | 开机 `modprobe uinput` |
| udev | `/etc/udev/rules.d/10-uinput.rules` | `/dev/uinput` 权限 `0660 input` |
| 运行库 | `libdbus-glib-1-2` | 上游链接了 dbus-glib（构建时 apt 装进镜像） |

关键点：**绝对模式下服务根本不启动**（`ExecCondition` 失败 → unit skipped），
所以绝对模式是零开销、零干扰，触摸屏原样交给合成器。

---

## 2. 日常使用

```bash
# TUI：2「硬件开关」→ 触摸板模式
sudo gemini-config

# 非交互
gemini-config nonint do_touchpad 0   # 开（相对/触摸板）
gemini-config nonint do_touchpad 1   # 关（绝对，默认）
gemini-config nonint get_touchpad    # 查询（on = 相对模式）

# 状态
cat /etc/gemini/touch-mode           # rel | abs
systemctl status gemini-touchpad     # 只在 rel 模式下 active
pgrep -af TouchpadEmulator
```

切换立即生效（`do_touchpad` 会 `systemctl restart gemini-touchpad`）：

- 切到 `rel`：服务启动，`EVIOCGRAB` 抓住 `/dev/input/event*`，同时创建两个
  uinput 设备（`Touchpad Emulator`、`Touchpad Emulator Buttons`）；
- 切到 `abs`：服务停止，`ungrab` 释放设备，合成器立刻恢复绝对触摸。

---

## 3. 为什么是这些启动参数

```
--no-buttons            不抢音量键（本机音量由 amixer / 键盘处理）
--no-slider             本机没有 alert slider
--no-keyboard           不接 Phosh 的屏幕键盘（也不需要 DBus session bus）
--rotation-override 270 面板物理竖屏、合成器把输出转了 90°（`transform 90`），
                        位移要跟着转；实测 90 会让上下左右**都反**，270 才正确
```

要改（例如换速度/方向）：`systemctl edit gemini-touchpad` 覆盖 `ExecStart=`。

上游手势（与其 README 一致）：

| 手势 | 动作 |
| --- | --- |
| 单指滑动 | 移动光标 |
| 单指轻点 | 左键单击 |
| 单指按住 1 s | 开始拖拽（左键保持按下） |
| 按住一指 + 点第二指 | 右键单击 |
| 双指滑动 | 滚轮（纵向） |

---

## 4. 构建（镜像里怎么来的）

```bash
# 只是重新编译 + 装进 out-kali/rootfs（改上游提交时用）
./scripts/66-touchpad-emulator.sh

# 完整镜像（64-build-kali-image.sh 会调用 66）
make kali-image
```

脚本做的事：

1. `git clone` 上游到 `out-gemini/cache/TouchpadEmulator`，`git checkout aa6a487`
   （提交钉住，便于复现）；
2. `docker run --platform linux/arm64 kalilinux/kali-rolling` 里
   `apt-get install build-essential pkg-config libdbus-glib-1-dev` → `make`；
3. 把 `TouchpadEmulator`、`LaunchTouchpadEmulator.sh`、`uinput.conf`、`10-uinput.rules`
   装进 rootfs；
4. 运行时依赖 `libdbus-glib-1-2` 由 `scripts/65-kali-packages.sh` 的包列表负责
   （列表写在 `/var/lib/gemini/kali-desktop.done` 里，列表一变就会重装）。

> 构建主机是 x86，所以必须走 arm64 容器（docker + qemu-user binfmt）。
> 容器的 apt 是 `DEBIAN_FRONTEND=noninteractive`，并且已装 gcc 时会跳过安装。

---

## 5. 内核侧（为什么要 `CONFIG_INPUT_UINPUT`）

`/dev/uinput` 由 `uinput` 模块提供，默认内核没开。已加到
`patches/config/gemini-arch-linux-gemini.fragment`：

```
CONFIG_INPUT_UINPUT=m
```

构建后 `uinput.ko` 会进 `out-gemini/modules/.../drivers/input/misc/`，随镜像安装。
如果只想给已经在跑的设备补模块（不必重刷 9 GiB 镜像）：

```bash
scp out-gemini/modules/lib/modules/$(uname -r)/kernel/drivers/input/misc/uinput.ko \
    root@<ip>:/lib/modules/$(uname -r)/kernel/drivers/input/misc/
ssh root@<ip> 'depmod -a $(uname -r); modprobe uinput; ls -l /dev/uinput'
```

（`CONFIG_MODVERSIONS`、`CONFIG_MODULE_SIG` 都关着，所以同版本内核可以直接加载。）

---

## 6. 已验证状态（2026-11-01，B 机 / Kali）

```
$ systemctl status gemini-touchpad
   Active: active (running)
$ pgrep -af TouchpadEmulator
   /usr/bin/TouchpadEmulator --no-buttons --no-slider --no-keyboard --rotation-override 270
$ ls -l /proc/<pid>/fd | grep -E 'event|uinput'
   3 -> /dev/input/event4          # 被 grab 的触摸屏
   4 -> /dev/uinput                # 虚拟鼠标
$ grep -A3 Touchpad /proc/bus/input/devices
   N: Name="Touchpad Emulator Buttons"
   N: Name="Touchpad Emulator"
```

- 光标方向、单击、拖拽、双指右键、双指滚动 均在设备上实测通过（旋转参数定稿 270）；
- 关闭开关后触摸恢复绝对模式，`ungrab` 立即可用；
- 绝对模式下 `gemini-touchpad` 不运行，`/dev/uinput` 也不被使用。

---

## 7. 排错

| 现象 | 检查 |
| --- | --- |
| 服务 `inactive (dead)` | `/etc/gemini/touch-mode` 是不是 `abs`（`ExecCondition` 不满足是正常的） |
| 服务 `failed`，日志 `Cannot open /dev/uinput` | `modprobe uinput`、`/etc/modules-load.d/uinput.conf`、内核 `CONFIG_INPUT_UINPUT` |
| 日志 `error while loading shared libraries: libdbus-glib-1.so.2` | 装 `libdbus-glib-1-2` |
| 触摸完全没反应（`rel` 模式下光标不动） | `ls -l /proc/$(pgrep -f TouchpadEmulator)/fd | grep event`，确认它抓的是触摸屏；再看 `/proc/bus/input/devices` 里有没有 `Touchpad Emulator` |
| 方向不对 | `systemctl edit gemini-touchpad` 改 `--rotation-override`（0/90/180/270） |
| 音量键失效 | 说明启动参数里漏了 `--no-buttons`（本机音量归 amixer） |

---

## 8. 相关文件

```
scripts/66-touchpad-emulator.sh                                  # 构建 + 安装
scripts/65-kali-packages.sh                                      # 运行时包（libdbus-glib-1-2 …）
rootfs/overlay-linux-gemini/usr/local/bin/gemini-touchpad-check   # ExecCondition
rootfs/overlay-linux-gemini/etc/systemd/system/gemini-touchpad.service
rootfs/overlay-linux-gemini/usr/local/bin/gemini-config           # touchpad 开关
docs/GEMINI-CONFIG-CN.md                                         # 开关总览
docs/KALI-CN.md                                                  # Kali 镜像说明
```
