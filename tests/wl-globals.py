#!/usr/bin/env python3
"""Lists the Wayland globals the compositor offers to this client, one per line.

Used inside the sandbox by the stand-in app (copied into its payload) and on the
host by the tests. Connects to $XDG_RUNTIME_DIR/$WAYLAND_DISPLAY (or the path
given as the first argument).
"""
import os
import socket
import struct
import sys

path = sys.argv[1] if len(sys.argv) > 1 else os.environ.get("WAYLAND_DISPLAY", "wayland-0")
if not path.startswith("/"):
    path = os.path.join(os.environ.get("XDG_RUNTIME_DIR", "/tmp"), path)
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(10)
s.connect(path)
s.sendall(struct.pack("=III", 1, 12 << 16 | 1, 2))   # wl_display.get_registry(2)
s.sendall(struct.pack("=III", 1, 12 << 16 | 0, 3))   # wl_display.sync(3)
buf = b""
while True:
    while len(buf) >= 8:
        obj, word = struct.unpack_from("=II", buf)
        size, op = word >> 16, word & 0xFFFF
        if size < 8:
            sys.exit("bad message")
        if len(buf) < size:
            break
        body, buf = buf[8:size], buf[size:]
        if obj == 1 and op == 0:
            n = struct.unpack_from("=I", body, 8)[0]
            sys.exit("error: " + body[12:12 + n - 1].decode(errors="replace"))
        if obj == 2 and op == 0:
            n = struct.unpack_from("=I", body, 4)[0]
            print(body[8:8 + n - 1].decode(errors="replace"))
        if obj == 3 and op == 0:
            sys.exit(0)
    chunk = s.recv(65536)
    if not chunk:
        sys.exit("connection closed")
    buf += chunk
