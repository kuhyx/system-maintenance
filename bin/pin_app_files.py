#!/usr/bin/python3
"""Keep the program files of Helium in RAM.

Background builds read so much that the kernel dropped Helium from
its file cache, so each start read it from a busy disk (2026-12-30: 7.5 s
against 1.75 s). mlock() pins the cached pages.
Looks again every minute, so an updated package gets pinned in its new version.
"""

import ctypes
import mmap
import os
import re
import subprocess
import time

DIRS = ["/opt/helium-browser-bin"]
SKIP = {"chromedriver"}
# Their shared libraries get pinned too.
BINARIES = ["/opt/helium-browser-bin/helium"]
MAX_BYTES = 1536 * 2**20

libc = ctypes.CDLL(None, use_errno=True)
libc.mmap.restype = ctypes.c_void_p
libc.mmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_long]
libc.mlock.argtypes = libc.munmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t]


def wanted():
    files = set()
    for top in DIRS:
        for path, _, names in os.walk(top):
            files.update(os.path.join(path, n) for n in names if n not in SKIP)
    for binary in BINARIES:
        out = subprocess.run(["ldd", binary], capture_output=True, text=True, check=False).stdout
        files.add(binary)
        files.update(re.findall(r"(/\S+)", out))
    return {os.path.realpath(f) for f in files if os.path.isfile(f)}


def pin(path, size):
    fd = os.open(path, os.O_RDONLY)
    try:
        addr = libc.mmap(None, size, mmap.PROT_READ, mmap.MAP_SHARED, fd, 0)
    finally:
        os.close(fd)
    if addr in (None, ctypes.c_void_p(-1).value):
        return None
    if libc.mlock(addr, size):
        libc.munmap(addr, size)
        return None
    return addr


pinned = {}  # path -> (identity, addr, size)
while True:
    now, changed = wanted(), 0
    for path in [p for p in pinned if p not in now]:
        _, addr, size = pinned.pop(path)
        libc.munmap(addr, size)
        changed += 1
    for path in sorted(now):
        try:
            st = os.stat(path)
            ident = (st.st_dev, st.st_ino, st.st_mtime_ns, st.st_size)
            if not st.st_size:
                continue
            if path in pinned and pinned[path][0] == ident:
                # The kernel still drops some pages of large folios under a lock;
                # locking again reads just those back in.
                libc.mlock(pinned[path][1], st.st_size)
                continue
            if path in pinned:
                _, addr, size = pinned.pop(path)
                libc.munmap(addr, size)
            if sum(p[2] for p in pinned.values()) + st.st_size > MAX_BYTES:
                print("over the size cap, skipped:", path, flush=True)
                continue
            addr = pin(path, st.st_size)
        except OSError as err:
            print("skipped:", err, flush=True)
            continue
        if addr is None:
            print("could not pin:", path, flush=True)
            continue
        pinned[path] = (ident, addr, st.st_size)
        changed += 1
    if changed:
        print(f"{len(pinned)} files, {sum(p[2] for p in pinned.values()) / 2**20:.0f} MiB in RAM", flush=True)
    time.sleep(60)
