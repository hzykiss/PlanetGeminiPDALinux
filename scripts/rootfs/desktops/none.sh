#!/bin/bash
# scripts/rootfs/desktops/none.sh -- 无桌面（headless）镜像
#
# 只装基础系统 + overlay 里的 gemini-* 工具/单元，不装图形栈、不配 tty1 自动登录。
# 用 DESKTOP=none 构建（make rootfs 默认）。
#
# 不需要任何钩子：build.sh 里所有桌面段都用 [ "${DESKTOP}" != none ] 判过了。
