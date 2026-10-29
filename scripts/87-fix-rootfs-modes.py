#!/usr/bin/env python3
"""Restore owner/group and modes from the pacman mtree databases of a rootfs."""
import gzip, io, os, sys, tarfile

root = sys.argv[1].rstrip('/')
skip_prefix = ('home/', 'proc/', 'sys/', 'dev/', 'run/', 'tmp/', 'var/')
local = os.path.join(root, 'var/lib/pacman/local')
n = special = 0
for pkg in sorted(os.listdir(local)):
    mt = os.path.join(local, pkg, 'mtree')
    if not os.path.exists(mt):
        continue
    with open(mt, 'rb') as f:
        raw = f.read()
    try:
        txt = gzip.decompress(raw).decode('utf-8', 'replace')
    except OSError:
        txt = raw.decode('utf-8', 'replace')
    for line in txt.splitlines():
        if not line.startswith('./'):
            continue
        parts = line.split()
        path = parts[0][2:]
        if path.startswith('.'):
            continue
        mode = uid = gid = None
        for p in parts[1:]:
            if p.startswith('mode='):
                mode = int(p[5:], 8)
            elif p.startswith('uid='):
                uid = int(p[4:])
            elif p.startswith('gid='):
                gid = int(p[4:])
        full = os.path.join(root, path)
        if not os.path.exists(full) or os.path.islink(full):
            continue
        if any(path.startswith(s) for s in skip_prefix):
            continue
        try:
            os.chown(full, 0 if uid is None else uid, 0 if gid is None else gid)
            if mode is not None:
                os.chmod(full, mode)
            n += 1
            if mode and mode & 0o6000:
                special += 1
        except OSError:
            pass
print("entries fixed: %d, special-mode entries: %d" % (n, special))
su = []
for base, _, files in os.walk(os.path.join(root, 'usr')):
    for f in files:
        p = os.path.join(base, f)
        try:
            if os.path.islink(p):
                continue
            if os.stat(p).st_mode & 0o4000:
                su.append(p)
        except OSError:
            pass
print("setuid files now: %d" % len(su))
