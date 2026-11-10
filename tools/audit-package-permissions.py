#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""按 pacman 的 mtree 记录体检"权限/属主被动过"的文件。

背景（2026-11-09）：`/usr/bin/unix_chkpwd` 应该是 6755（setuid+setgid），镜像里变成
0755，于是锁屏输**正确**密码也永远失败 —— pam_unix 在非 root 进程里靠这个 setuid
助手读 `/etc/shadow`。根因是我们自己打包脚本里从 mtree 恢复 setid 的正则漏了 6xxx
（setuid 和 setgid 同时置位那一类，`unix_chkpwd` / `mount.cifs` 都是 6755）。

这个工具把"所有包内文件的 mode/uid/gid"跟 mtree 逐条对一遍，用来找同一类问题：
  ✗ 期望带 setuid/setgid/sticky 但实际没有 —— 功能会直接失效
  ✗ 期望 root 属主但实际不是 —— sshd / sudo 之类会拒绝工作
  ? 实际带 setid 但没有任何包记录 —— 需要人工核实（我们自己加的也算）
  · 其它 mode 差异 —— 多是我们故意的目录 chmod，列出来确认
  - 缺文件 —— NoExtract 裁掉的字体/文档/语言，属正常，只统计

注意：同一个路径可能被多个包记录成不同 mode（例如 `filesystem` 建 /etc/ssl/private
为 0755，`openssl` 的 post_install 再改成 0700；/root 也有 0750/0700 两种记录），
所以判定标准是"等于其中任一记录即通过"，不能只取最后一条。

用法:
    sudo tools/audit-package-permissions.py                  # 体检本机
    sudo tools/audit-package-permissions.py --root /mnt      # 体检挂载好的镜像
    tools/audit-package-permissions.py --root out-gemini/rootfs
选项:
    --only-setid   只关心 setid（快，适合当构建断言）
    --quiet        只打汇总
退出码: 0 没发现致命问题；1 有致命问题；2 用法/环境错误。
"""

import argparse
import glob
import gzip
import os
import sys

# 我们故意改过的权限（内置镜像的既定取舍），不算问题。可以用
# /etc/gemini/audit-permissions-ignore 追加，格式 "<路径前缀> [说明]"。
BUILTIN_IGNORE = [
    ("/etc/NetworkManager/system-connections", "NM 要求 0700 目录"),
    ("/etc/bluetooth", "bluez 要求收敛目录权限"),
    ("/etc/sudoers.d", "sudo 要求 0750 目录"),
    ("/usr/lib/utempter",
     "libutempter 的 tmpfiles.d 每次开机执行 'z ... 2755 root utmp'，故意把 2711 改成 2755"),
    ("/etc/polkit-1/rules.d", "我们自己建的目录（764→755）；polkit 只要求 root 所有、非全局可写"),
]

META_ENTRIES = {"./.BUILDINFO", "./.PKGINFO", "./.INSTALL", "./.CHANGELOG"}


def load_ignore(root):
    items = list(BUILTIN_IGNORE)
    path = root.rstrip("/") + "/etc/gemini/audit-permissions-ignore"
    try:
        with open(path, encoding="utf-8") as fh:
            for line in fh:
                line = line.split("#", 1)[0].strip()
                if line:
                    parts = line.split(None, 1)
                    items.append((parts[0], parts[1] if len(parts) > 1 else "本地白名单"))
    except OSError:
        pass
    return items


def ignored(path, ign):
    for prefix, _why in ign:
        if path == prefix or path.startswith(prefix.rstrip("/") + "/"):
            return True
    return False


def unescape(token):
    """mtree 把特殊字符写成 \\NNN（八进制），如 system-systemd\\134x2dcryptsetup.slice。"""
    out = []
    i = 0
    n = len(token)
    while i < n:
        if token[i] == "\\" and i + 4 <= n and token[i + 1:i + 4].isdigit():
            try:
                out.append(chr(int(token[i + 1:i + 4], 8)))
                i += 4
                continue
            except ValueError:
                pass
        out.append(token[i])
        i += 1
    return "".join(out)


def collect(root):
    """path -> {mode...}, uid, gid}，来自所有包的 mtree。"""
    expect = {}
    localdb = os.path.join(root, "var/lib/pacman/local")
    mtrees = sorted(glob.glob(os.path.join(localdb, "*", "mtree")))
    for mtree in mtrees:
        try:
            fh = gzip.open(mtree, "rt", encoding="utf-8", errors="replace")
        except OSError:
            continue
        with fh:
            for line in fh:
                if not line.startswith("./"):
                    continue
                parts = line.split()
                rel = parts[0]
                if rel in META_ENTRIES:
                    continue
                mode = uid = gid = None
                ftype = "file"
                for kv in parts[1:]:
                    key, sep, val = kv.partition("=")
                    if not sep:
                        continue
                    if key == "mode":
                        try:
                            mode = int(val, 8)
                        except ValueError:
                            mode = None
                    elif key == "uid":
                        try:
                            uid = int(val)
                        except ValueError:
                            uid = None
                    elif key == "gid":
                        try:
                            gid = int(val)
                        except ValueError:
                            gid = None
                    elif key == "type":
                        ftype = val
                if ftype == "link":
                    continue
                ent = expect.setdefault(unescape(rel[1:]), {"modes": set(), "uid": None, "gid": None})
                if mode is not None:
                    ent["modes"].add(mode)
                if uid is not None:
                    ent["uid"] = uid
                if gid is not None:
                    ent["gid"] = gid
    return expect, len(mtrees)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", default="/")
    ap.add_argument("--only-setid", action="store_true")
    ap.add_argument("--quiet", action="store_true")
    args = ap.parse_args()

    root = os.path.abspath(args.root)
    if not os.path.isdir(os.path.join(root, "var/lib/pacman/local")):
        print(f"[权限体检] {root} 下没有 var/lib/pacman/local：这不是 Arch rootfs", file=sys.stderr)
        return 2

    ign = load_ignore(root)
    expect, npkg = collect(root)
    if not args.quiet:
        print(f"[权限体检] {root}：{npkg} 个包，{len(expect)} 个受管路径")

    setid_missing, setid_extra, owner_bad, mode_diff, whitelisted = [], [], [], [], []
    missing = checked = 0

    # 注意：path 以 "/" 开头，os.path.join 会把它当成绝对路径而**丢掉 root**，
    # 于是体检变成体检宿主机（真实踩过：镜像里的 utempter 明明 2711，却报 2755）。
    prefix = root.rstrip("/")
    for path, exp in expect.items():
        full = prefix + path
        try:
            st = os.lstat(full)
        except OSError:
            missing += 1
            continue
        checked += 1
        actual_mode = st.st_mode & 0o7777
        modes = exp["modes"]
        want_setid = {m for m in modes if m & 0o7000}
        if want_setid:
            if actual_mode not in modes:
                if ignored(path, ign):
                    whitelisted.append((path, "/".join("%04o" % m for m in sorted(modes)), actual_mode))
                else:
                    setid_missing.append((path, "/".join("%04o" % m for m in sorted(modes)), actual_mode))
            continue
        if actual_mode & 0o7000:
            setid_extra.append((path, "/".join("%04o" % m for m in sorted(modes)) or "-", actual_mode))
            continue
        if exp["uid"] == 0 and st.st_uid != 0:
            owner_bad.append((path, 0, st.st_uid))
            continue
        if exp["uid"] not in (None, 0) and st.st_uid != exp["uid"] and not path.startswith("/home"):
            owner_bad.append((path, exp["uid"], st.st_uid))
            continue
        if modes and actual_mode not in modes and not ignored(path, ign) and not args.only_setid:
            mode_diff.append((path, "/".join("%04o" % m for m in sorted(modes)), actual_mode))

    fatal = bool(setid_missing or owner_bad)

    def show(title, rows, fmt, limit=40):
        if not rows:
            return
        print(f"\n{title}（{len(rows)} 项）")
        for row in rows[:limit]:
            print("  " + fmt % row)
        if len(rows) > limit:
            print(f"  … 另有 {len(rows) - limit} 项")

    show("✗ 期望带 setuid/setgid 但不是（功能会直接失效）", setid_missing,
         "%s  mtree=%s 实际=%04o")
    show("✗ 属主不对", owner_bad, "%s  期望 uid=%s 实际 uid=%s")
    show("? 实际带 setid 但没有任何包这么记（人工核实）", setid_extra,
         "%s  mtree=%s 实际=%04o")
    show("· 白名单内的已知差异（不影响功能，例如 tmpfiles 开机改的权限）", whitelisted,
         "%s  mtree=%s 实际=%04o")
    show("· 其它 mode 差异（多为故意的目录 chmod）", mode_diff,
         "%s  mtree=%s 实际=%04o")

    print(f"\n[权限体检] 检查 {checked} 个受管路径；缺文件 {missing} 个（NoExtract 裁剪属正常）")
    if fatal:
        print("[权限体检] 结果：发现致命问题（setid / 属主），别把这个镜像发出去")
        return 1
    print("[权限体检] 结果：setid 与属主全部正常 ✓")
    return 0


if __name__ == "__main__":
    sys.exit(main())
