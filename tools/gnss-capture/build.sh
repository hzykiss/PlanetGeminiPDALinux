#!/usr/bin/env bash
# armv7 static, freestanding: no libc, runs on stock Gemian (Debian 9 armhf).
set -e
cd "$(dirname "$0")"
clang --target=armv7-linux-gnueabi -nostdlib -static -O2 -ffreestanding \
      -fno-builtin -fno-stack-protector -fuse-ld=lld -Wl,-e,_start \
      -Wl,--build-id=none -o ptrace-dump ptrace-dump.c
ls -l ptrace-dump
