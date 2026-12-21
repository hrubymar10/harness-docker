"""Build-time check of a glibc Python in the musl image (see Dockerfile)."""

import ctypes
import os
import platform
import socket
import ssl
import sys

libc, _ = platform.libc_ver()
if libc != "glibc":
    sys.exit(f"{sys.executable}: expected a glibc interpreter, got {libc or 'unknown'}")

triplet = f"{platform.machine()}-linux-gnu"
runtime_dir = f"/usr/lib/{triplet}/"
for name in ("libstdc++.so.6", "libgcc_s.so.1", "libz.so.1"):
    ctypes.CDLL(name)
with open("/proc/self/maps") as maps:
    mapped = {line.split()[-1] for line in maps if "/" in line}
# Alpine ships musl builds of the same libraries in /usr/lib, which the glibc
# loader searches after the multiarch directory; a copy that did not land
# where the loader looks first would silently load the musl one and crash later.
for name in ("libc.so.6", "libstdc++.so.6", "libgcc_s.so.1", "libz.so.1"):
    expected = os.path.realpath(runtime_dir + name)
    stem = name.split(".so")[0] + ".so"
    paths = sorted(path for path in mapped if os.path.basename(path).startswith(stem))
    if paths != [expected]:
        sys.exit(f"{sys.executable}: {name} mapped from {paths or 'nowhere'}, expected {expected}")

socket.getaddrinfo("localhost", 443)

if ssl.create_default_context().cert_store_stats()["x509_ca"] == 0:
    sys.exit(f"{sys.executable}: the default TLS context loaded no CA certificates")

print(f"{sys.executable}: glibc {platform.libc_ver()[1]} ok")
