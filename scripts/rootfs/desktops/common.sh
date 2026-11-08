#!/bin/bash
# scripts/rootfs/desktops/common.sh -- 多个桌面共用的片段。
#
# 只被 desktops/<flavour>.sh source。这里放"两个以上桌面都要、但又不属于所有
# 镜像"的东西，避免复制粘贴出两份不一致的实现。

# Plasma 会话在 panel 控制台启动（没有 display manager）。
# 屏幕由 mediatek DRM（card0，无 GL）扫描输出，Mali T880 是 panfrost（card1）：
# 在 card1 上渲染、由 card0 显示。
#
# 面板原生是竖屏，即使 kwinoutputconfig.json 里存了横向变换，KWin 启动时仍会先按
# 竖屏输出；所以在 KWin 的 Wayland socket 一应答就立刻转屏（早于登录 splash 绘制）
# 整个启动过程都是横向的。autostart 里的 gemini-kde-rotation 作为兜底。
common_plasma_profile() {
	cat <<'PROF'

# Start the Plasma Wayland session on the panel console (no display manager).
# The display is driven by the mediatek DRM device (card0, no GL), the Mali
# T880 is panfrost (card1): render there, scan out on card0.
#
# The panel's native mode is portrait and KWin starts it portrait even when a
# landscape transform is saved in kwinoutputconfig.json, so apply the rotation
# here, as soon as KWin's Wayland socket answers: that happens before the login
# splash is drawn and keeps the whole start-up landscape.  The autostart helper
# (gemini-kde-rotation) stays as a fallback.
if [ -z "${WAYLAND_DISPLAY}" ] && [ -z "${DISPLAY}" ] && [ "$(tty)" = "/dev/tty1" ]; then
    # Fractional display scales once killed panfrost's shader compiler; it
    # works again with Mesa 26.2, but a bad value is persisted in
    # kwinoutputconfig.json and would freeze every following boot, so a guard
    # falls back to the last scale that survived a session and reverts live if
    # the fault ever comes back.
    command -v gemini-scale-guard >/dev/null 2>&1 && gemini-scale-guard --start
    # card0 = mediatek-drm (the DSI panel), card1 = panfrost (GPU only, render
    # node renderD128).  Listing both made KWin probe panfrost as if it were a
    # display card: ~1.5 s of the compositor start-up plus a harmless
    # "Could not find edid for connector" error.  KWin still renders on panfrost
    # - it picks the only render node that exists.
    export KWIN_DRM_DEVICES=/dev/dri/card0
    : "${XDG_RUNTIME_DIR:=/run/user/$(id -u)}"
    export XDG_RUNTIME_DIR
    startplasma-wayland &
    plasma_pid=$!
    command -v gemini-scale-guard >/dev/null 2>&1 && gemini-scale-guard --watch &
    # No globbing here: the login shell is zsh, and zsh aborts an unmatched glob
    # with "no matches found" - the wayland socket does not exist yet when this
    # loop starts, so a "$XDG_RUNTIME_DIR"/wayland-? pattern printed that error
    # on tty1 once per retry until the compositor came up.
    n=0
    while [ "$n" -lt 400 ]; do
        for i in 0 1 2 3 4 5 6 7 8 9; do
            sock="$XDG_RUNTIME_DIR/wayland-$i"
            [ -S "$sock" ] || continue
            if WAYLAND_DISPLAY="wayland-$i" kscreen-doctor \
                    output.DSI-1.rotation.left >/dev/null 2>&1; then
                echo "$(date +%T) rotated via wayland-$i after $((n / 10)).$((n % 10))s" \
                    >> /tmp/kde-rotation.log
                n=999
                break
            fi
        done
        [ "$n" = 999 ] && break
        n=$((n + 1))
        sleep 0.1
    done
    [ "$n" != 999 ] && echo "$(date +%T) rotation loop gave up" >> /tmp/kde-rotation.log
    wait "$plasma_pid"
fi
PROF
}

# 中文界面：locale-gen 必须在镜像里跑（构建脚本里那次 chroot 才能生效），
# 且必须发生在 stage 5（locale.conf / locale.gen 已由包安装就位）。
# 没有 zh_CN.UTF-8 时 KDE/KOS 的界面翻译全部退回英文。
common_zh_cn_locale() {
	sed -i 's/^#zh_CN.UTF-8 UTF-8/zh_CN.UTF-8 UTF-8/' "$ROOT/etc/locale.gen"
	grep -q '^zh_CN.UTF-8 UTF-8' "$ROOT/etc/locale.gen" || \
		echo "zh_CN.UTF-8 UTF-8" >> "$ROOT/etc/locale.gen"
	echo "LANG=zh_CN.UTF-8" > "$ROOT/etc/locale.conf"
	chroot "$ROOT" locale-gen >/dev/null 2>&1 || true
}
