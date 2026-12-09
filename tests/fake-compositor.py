#!/usr/bin/env python3
"""A fake Wayland compositor for the tests: just enough protocol to exercise the
script's wp_security_context_v1 helper and to show which globals a client sees.

  fake-compositor.py SOCKET LOGFILE [--no-security-context] [--refuse]

Implements wl_display.get_registry/sync, wl_registry.bind and
wp_security_context_manager_v1 / wp_security_context_v1 (create_listener,
set_sandbox_engine, set_app_id, set_instance_id, commit). Messages are checked
strictly (sizes, string padding and NUL termination, non-empty strings, exactly
two fds for create_listener); a violation is a protocol error. Clients that
connect through a committed security context don't see the privileged globals
ext_data_control_manager_v1 and wp_security_context_manager_v1 (what KWin hides).
Events are appended to LOGFILE, one per line.
"""
import array
import os
import selectors
import signal
import socket
import struct
import sys

GLOBALS = ["wl_compositor", "wl_shm", "wl_seat", "wl_data_device_manager",
           "ext_data_control_manager_v1", "wp_security_context_manager_v1"]
PRIVILEGED = {"ext_data_control_manager_v1", "wp_security_context_manager_v1"}

sock_path, log_path = sys.argv[1], sys.argv[2]
flags = set(sys.argv[3:])
if "--no-security-context" in flags:
    GLOBALS.remove("wp_security_context_manager_v1")
sel = selectors.DefaultSelector()


def log(msg):
    with open(log_path, "a") as f:
        f.write(msg + "\n")


class ProtocolError(Exception):
    pass


def string(body, off):
    if off + 4 > len(body):
        raise ProtocolError("truncated string")
    n = struct.unpack_from("=I", body, off)[0]
    if n == 0:
        raise ProtocolError("null string")
    end = off + 4 + n
    padded = off + 4 + ((n + 3) & ~3)
    if padded > len(body) or body[end - 1] != 0:
        raise ProtocolError("bad string")
    if any(body[end:padded]):
        raise ProtocolError("bad padding")
    return body[off + 4:end - 1].decode(), padded


def u32(body, off):
    if off + 4 > len(body):
        raise ProtocolError("truncated")
    return struct.unpack_from("=I", body, off)[0], off + 4


def wstring(v):
    b = v.encode() + b"\0"
    return struct.pack("=I", len(b)) + b + b"\0" * (-len(b) % 4)


class Context:
    def __init__(self, client, listen_fd, close_fd):
        self.client, self.listen_fd, self.close_fd = client, listen_fd, close_fd
        self.engine = self.app_id = self.instance_id = None
        self.committed = False
        self.listener = None

    def commit(self):
        if self.committed:
            raise ProtocolError("already committed")
        if not self.engine or not self.app_id:
            raise ProtocolError("engine and app id are required")
        if "--refuse" in flags:
            raise ProtocolError("refused by test compositor")
        self.committed = True
        self.listener = socket.socket(fileno=self.listen_fd)
        self.listener.setblocking(False)
        sel.register(self.listener, selectors.EVENT_READ, ("accept", self))
        sel.register(self.close_fd, selectors.EVENT_READ, ("close", self))
        log(f"context-created engine={self.engine} app_id={self.app_id} instance={self.instance_id}")

    def close(self):
        sel.unregister(self.close_fd)
        os.close(self.close_fd)
        sel.unregister(self.listener)
        self.listener.close()
        log("context-closed")


class Client:
    def __init__(self, sock, sandboxed):
        self.sock, self.sandboxed = sock, sandboxed
        self.buf, self.fds, self.objects = b"", [], {1: "wl_display"}
        sock.setblocking(False)
        sel.register(sock, selectors.EVENT_READ, ("client", self))
        log("client-connected sandboxed=%d" % sandboxed)

    def visible(self):
        return [(i + 1, g) for i, g in enumerate(GLOBALS)
                if not (self.sandboxed and g in PRIVILEGED)]

    def send(self, obj, op, payload=b""):
        self.sock.sendall(struct.pack("=II", obj, (8 + len(payload)) << 16 | op) + payload)

    def error(self, msg):
        try:
            self.send(1, 0, struct.pack("=II", 1, 0) + wstring(msg))
        except OSError:
            pass
        log("protocol-error " + msg)
        self.drop()

    def drop(self):
        try:
            sel.unregister(self.sock)
        except (KeyError, ValueError):
            pass
        self.sock.close()

    def readable(self):
        try:
            data, anc, _, _ = self.sock.recvmsg(65536, socket.CMSG_SPACE(16 * 4))
        except BlockingIOError:
            return
        except OSError:
            data = b""
        if not data:
            self.drop()
            return
        for level, kind, payload in anc:
            if level == socket.SOL_SOCKET and kind == socket.SCM_RIGHTS:
                a = array.array("i")
                a.frombytes(payload[:len(payload) - len(payload) % a.itemsize])
                self.fds.extend(a)
        self.buf += data
        try:
            while len(self.buf) >= 8 and self.sock.fileno() >= 0:
                obj, word = struct.unpack_from("=II", self.buf)
                size, op = word >> 16, word & 0xFFFF
                if size < 8 or size % 4:
                    raise ProtocolError("bad message size")
                if len(self.buf) < size:
                    break
                body, self.buf = self.buf[8:size], self.buf[size:]
                self.request(obj, op, body)
        except ProtocolError as e:
            self.error(str(e))
        except OSError:
            self.drop()

    def request(self, obj, op, body):
        iface = self.objects.get(obj)
        if iface == "wl_display" and op == 0:             # sync
            cb, _ = u32(body, 0)
            self.send(cb, 0, struct.pack("=I", 0))
            self.send(1, 1, struct.pack("=I", cb))
        elif iface == "wl_display" and op == 1:           # get_registry
            reg, _ = u32(body, 0)
            self.objects[reg] = "wl_registry"
            for name, g in self.visible():
                self.send(reg, 0, struct.pack("=I", name) + wstring(g) + struct.pack("=I", 1))
        elif iface == "wl_registry" and op == 0:          # bind
            name, off = u32(body, 0)
            interface, off = string(body, off)
            _, off = u32(body, off)
            new_id, off = u32(body, off)
            if off != len(body) or (name, interface) not in self.visible():
                raise ProtocolError("bad bind")
            self.objects[new_id] = interface
        elif iface == "wp_security_context_manager_v1" and op == 1:   # create_listener
            new_id, off = u32(body, 0)
            if off != len(body) or len(self.fds) != 2:
                raise ProtocolError("create_listener needs a new id and exactly 2 fds")
            listen_fd, close_fd = self.fds
            self.fds = []
            self.objects[new_id] = Context(self, listen_fd, close_fd)
        elif isinstance(iface, Context) and op in (1, 2, 3):
            v, off = string(body, 0)
            if off != len(body):
                raise ProtocolError("trailing data")
            attr = {1: "engine", 2: "app_id", 3: "instance_id"}[op]
            if getattr(iface, attr) is not None:
                raise ProtocolError(attr + " already set")
            setattr(iface, attr, v)
        elif isinstance(iface, Context) and op == 4:
            if body:
                raise ProtocolError("trailing data")
            iface.commit()


def main():
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    if os.path.exists(sock_path):
        os.unlink(sock_path)
    server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    server.bind(sock_path)
    server.listen(64)
    server.setblocking(False)
    sel.register(server, selectors.EVENT_READ, ("server", None))
    log("ready")
    while True:
        for key, _ in sel.select():
            kind, obj = key.data
            if kind == "server":
                conn, _ = server.accept()
                Client(conn, False)
            elif kind == "accept":
                try:
                    conn, _ = obj.listener.accept()
                except BlockingIOError:
                    continue
                Client(conn, True)
            elif kind == "close":
                obj.close()
            elif kind == "client":
                obj.readable()


main()
