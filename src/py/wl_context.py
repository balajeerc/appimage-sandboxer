import array, os, socket, struct, sys
display, listen_path, close_path, engine, app_id, instance_id = sys.argv[1:7]
MANAGER = "wp_security_context_manager_v1"
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(10)
buf = b""
def text(v):
    b = v.encode() + b"\0"
    return struct.pack("=I", len(b)) + b + b"\0" * (-len(b) % 4)
def send(obj, opcode, payload=b"", fds=()):
    data = struct.pack("=II", obj, (8 + len(payload)) << 16 | opcode) + payload
    anc = [(socket.SOL_SOCKET, socket.SCM_RIGHTS, array.array("i", fds))] if fds else []
    sent = s.sendmsg([data], anc)
    if sent < len(data):
        s.sendall(data[sent:])
def events(callback=None, on_global=None):
    # handles the complete messages in buf; True once the callback has fired
    global buf
    while len(buf) >= 8:
        obj, word = struct.unpack_from("=II", buf)
        size, opcode = word >> 16, word & 0xffff
        if size < 8:
            sys.exit("unreadable reply from the compositor")
        if len(buf) < size:
            break
        body, buf = buf[8:size], buf[size:]
        if obj == 1 and opcode == 0:                          # wl_display.error
            n = struct.unpack_from("=I", body, 8)[0]
            sys.exit("the compositor refused: " + body[12:12 + n - 1].decode(errors="replace"))
        if callback and obj == callback and opcode == 0:      # wl_callback.done
            return True
        if obj == 2 and opcode == 0 and on_global:            # wl_registry.global
            n = struct.unpack_from("=I", body, 4)[0]
            on_global(struct.unpack_from("=I", body)[0], body[8:8 + n - 1].decode(errors="replace"))
    return False
def roundtrip(callback, on_global=None):
    # wl_display.sync, then handle events until its callback fires
    global buf
    send(1, 0, struct.pack("=I", callback))
    while not events(callback, on_global):
        chunk = s.recv(65536)
        if not chunk:
            sys.exit("the compositor closed the connection")
        buf += chunk
try:
    s.connect(display)
    names = []
    send(1, 1, struct.pack("=I", 2))                          # wl_display.get_registry
    roundtrip(3, lambda name, interface: interface == MANAGER and names.append(name))
    if not names:
        print("the compositor does not offer " + MANAGER, file=sys.stderr)
        sys.exit(3)
    send(2, 0, struct.pack("=I", names[0]) + text(MANAGER) + struct.pack("=II", 1, 4))   # wl_registry.bind
    listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    listener.bind(listen_path)
    listener.listen(64)
    close_fd = os.open(close_path, os.O_RDONLY | os.O_NONBLOCK)
    send(4, 1, struct.pack("=I", 5), (listener.fileno(), close_fd))   # create_listener(new id, listen_fd, close_fd)
    send(5, 1, text(engine))                                  # set_sandbox_engine
    send(5, 2, text(app_id))                                  # set_app_id
    send(5, 3, text(instance_id))                             # set_instance_id
    send(5, 4)                                                # commit
    roundtrip(6)                                              # a refusal arrives as wl_display.error before this returns
except OSError as e:
    # A compositor that refuses sends wl_display.error and hangs up, maybe while
    # the requests above are still being sent (broken pipe). Report its refusal
    # if it has arrived: it is read before the hangup.
    try:
        s.settimeout(2)
        while True:
            chunk = s.recv(65536)
            if not chunk:
                break
            buf += chunk
    except OSError:
        pass
    events()
    sys.exit(f"could not talk to the compositor: {e}")
