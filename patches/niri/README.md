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
