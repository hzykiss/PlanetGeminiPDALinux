#!/bin/sh
# 构建 dsp-sender：主机 clang 直接出静态 aarch64 二进制，不用容器、不用 libc。
set -e
cd "$(dirname "$0")/../.."
exec clang --target=aarch64-linux-gnu -nostdlib -static -O2 -ffreestanding \
    -fno-builtin -fno-stack-protector -fno-asynchronous-unwind-tables \
    -fuse-ld=lld -Wl,-e,_start -Wl,--build-id=none \
    -o dsp-sender tools/gnss-minihost/dsp-sender.c
