# Smithay 本地补丁（固定上游 `ff5fa7df392cecfba049ffed55cdaa4e98a8e7ef`）

niri `v26.04` 的 Cargo 依赖已钉到这个 Smithay 提交。构建时由
`scripts/61-niri-bake.sh` 把仓库 clone 到 `out-gemini/cache/smithay-src`（也可用
`NIRI_SMITHY_SRC` 指定），reset 到该提交后应用本目录中的 `*.patch`，再往 niri 的
`Cargo.toml` 追加：

```toml
[patch."https://github.com/Smithay/smithay.git"]
smithay = { path = "<out-gemini>/cache/smithay-src" }
```

## 0001-drm-compositor-cursor-only-frame.patch

针对 `src/backend/drm/compositor/mod.rs`（+142 行）：

- 新增 `CursorOnlyFrameResult { Queued, NoChange, NotApplicable }` 与
  `DrmCompositor::queue_cursor_only_frame(...)`；
- 仅当当前 state 中的元素/变换/缩放/提交计数与上一帧兼容、且能找到一个 cursor 元素时，
  复制上一帧的 plane 状态并只更新 cursor plane 的 dst 位置，其余 plane 全部 skip；
- 位置未变返回 `NoChange`；不适用（缺 cursor state、形状/commit 变化等）返回
  `NotApplicable`，由 niri 回退到完整的 `render_frame`；
- 提交仍走正常的 DRM atomic（`queue_frame`/`submit`），并不直接绕过内核校验。

这是 niri `patches/niri/0002-cursor-only-fast-redraw-and-rule-cache.patch` 的配套改动；
单独应用于 niri v26.04 不会改变行为，因为上游还没有调用它的代码。
