# niri 本地补丁（固定上游 `v26.04`）

niri 是 niri/DMS 镜像的合成器，来自 Arch Linux ARM 的 `niri` 26.04 包。仓库只
保存相对上游 tag `v26.04`（commit `8ed0da44d974c32c6877d2f4630c314da0717ecb`）
的本地补丁，不存放整棵 niri 源码；构建时由 `scripts/61-niri-bake.sh` 在主机上
交叉编译并安装到 rootfs 的 `/usr/bin/niri`。

## 0001-optimize-pointer-motion-hot-paths.patch

2026-12-19 为 B 机 niri/DMS 指针移动性能做的 3 项小优化（4 文件，+78/-19）：

1. `src/protocols/ext_workspace.rs`：没有客户端使用 `ext_workspace` 时，
   `refresh()` 不再每帧分配 `HashMap`/遍历工作区；manager 销毁后清空缓存表，
   新客户端 bind 后由下一轮 refresh 正常重建（DMS 实际使用 niri IPC，不用该协议）。
2. `src/niri.rs` + `src/input/mod.rs`：指针移动事件已经算过 `contents_under`，
   用 `pointer_contents_fresh` 标记避免随后 `refresh_pointer_contents()` 在同一轮
   再做一次全量 surface hit-test；其他任何 `queue_redraw`/直接更新指针内容的路径
   会清掉标记，不会使用过期结果。
3. `src/cursor.rs`：`CursorManager` 缓存最近一次 `(CursorIcon, scale, XCursor)`，
   避免每帧/每动画检查重复查 `RefCell<HashMap>`；reload 主题时清空。

验证（B 实机，60 Hz 合成指针移动 240 次，perf `cycles` 采样）：
- 优化前 debug 构建约 444.5M cycles（345 samples），优化后约 366.2M cycles
  （381 samples，约 -18%；不同采样窗口存在波动，需结合交互回归判断）；
- `perf` 中 `ext_workspace::refresh` 不再进入热点，`refresh_pointer_contents`/
  `contents_under` 明显下降；DMS 的 `desktopContextMenu:"off"` 保持。

补丁由 `git -C <niri-src> diff` 生成，可用 `git apply --check` 在干净的 `v26.04`
上校验；脚本每次构建都会 reset 到固定提交后重新应用本目录全部 `*.patch`。

## 0002-cursor-only-fast-redraw-and-rule-cache.patch

2026-12-20 在 0001 之上的增量（6 文件，+257/-39），继续压低指针移动 CPU 并去掉
无关的全量工作：

1. **cursor-only 快速渲染（需配合 Smithay 补丁）**：`src/backend/mod.rs` +
   `src/backend/tty.rs` + `src/niri.rs` 增加 `try_render_cursor_only` 路径。纯指针移动
   引起的重绘若只有光标位置变化（非锁屏、无调试叠加、无 screenshot/窗口菜单、没有
   未完成动画），只通过 Smithay `DrmCompositor::queue_cursor_only_frame` 更新硬件光标
   plane，跳过全场景合成；不适用时自动回退原全量渲染。`backend/tty.rs` 在 vblank
   处理里保留 cursor-only 标记，避免和普通 redraw 队列互相吞掉。
2. **`pointer_contents_fresh` 跨帧保留**：同一指针位置/场景下不再每帧重复做
   `contents_under` hit-test；任何会改变指针内容或触发全量重绘的路径都会清掉标记。
   `src/handlers/mod.rs`、`src/input/mod.rs` 在指针捕获/约束位置变化时失效缓存。
3. **window rules 按 generation 重算**：`src/window/mapped.rs` 增加全局
   `WINDOW_RULES_DIRTY_GENERATION`，所有修改 `need_to_recompute_rules` 的入口都 bump；
   `Niri::refresh_window_rules()` 发现 generation 未变就直接返回，避免每帧重复求值。
4. 0001 的 `CursorManager` 缓存等改动继续保留。

配套补丁：`patches/smithay/0001-drm-compositor-cursor-only-frame.patch`。
`scripts/61-niri-bake.sh` 会应用这两个目录的全部补丁，并用 Cargo `[patch]` 把 Smithay
指到 `out-gemini/cache/smithay-src`。

实测（B 机，60 Hz uinput 指针移动 9 s，丢弃启动噪声后）：
- 0001 版本 niri 稳态约 10.55% 单核（10.4/10.7），0002 约 9.7%（9.8/9.6），约 -8%；
- 含窗口/DMS 状态差异的首次测试曾看到 12.6%→7.3-8.0%，不能当作稳定收益；
- 指针移动期间 niri ~7.0% user + 2.4% sys，perf 剩余热点主要是 DRM atomic（内核）、
  EGL/libgallium、内存分配与事件循环；Smithay 的 `queue_cursor_only_frame` 确认被调用；
- 交互回归（B 实机）：打开 foot 窗口、点击聚焦并输入、DMS 搜索框弹出与输入、Esc 关闭、
  overview 开关、workspace 切换均正常，无 niri panic/ERROR 日志。


## 0003-power-key-wake-ignore-tty-idle-and-cursor-warp.patch

2026-12-20 在 0001+0002 之上的增量（6 文件，+131/-15），从 niri main 回移并对 v26.04 适配：

1. **唤醒后 3 秒忽略电源键**（上游 `04e36733a50e`）：监听 logind
   `PrepareForSleep(bool)` 信号；进入睡眠时设置 `ignore_power_key_until=Duration::MAX`，
   醒来后设置 `now+3s`。输入层的 `Action::PowerKeySuspend` 在窗口期内 no-op，
   避免合盖唤醒/口袋误触立刻又睡。
2. **不重复 warp 光标**（上游 `b116e1a`）：`move_cursor_to_output()` 发现指针已在目标
   输出内就提前返回；`focus_default_monitor()` 启动时仍显式把指针居中（保持首次进入行为）。
3. **TTY 不活跃/空闲输出不重绘**（上游 `78b7adf`/`835d6be`/`1bff286`）：`Backend::is_active()`
   + `Tty::is_active()`，redraw 只在 `monitors_active && backend.is_active()` 时合成；
   `send_frame_callbacks(output, monitors_active)` 在无活动输出时跳过，但兜底定时器仍以
   1 FPS 发送 frame callbacks，避免客户端卡在等待回调。
4. 0001/0002 的优化保留；补丁由 `git diff` 生成，可 `git apply --check` 在干净的
   v26.04 + 0001 + 0002 上验证。B 机编译通过（5m44s），已随 niri 镜像刷入验证。
