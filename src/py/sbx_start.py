import os, select, signal, sys, time
a = sys.argv[1:]
for s in range(1, signal.NSIG):
    if s in (signal.SIGKILL, signal.SIGSTOP):
        continue
    try:
        signal.signal(s, signal.SIG_DFL)
    except (OSError, ValueError):
        pass
signal.pthread_sigmask(signal.SIG_SETMASK, [])
if a[0] == "--wait-network":
    fd, a = int(a[1]), a[2:]
    data, end = b"", time.monotonic() + 60
    while len(data) < 3:
        left = end - time.monotonic()
        if left <= 0 or not select.select([fd], [], [], left)[0]:
            break
        chunk = os.read(fd, 3 - len(data))
        if not chunk:
            break
        data += chunk
    os.close(fd)
    if data != b"ok\n":
        print("sandbox: the network was not set up; not starting the app", file=sys.stderr)
        sys.exit(125)
if a[0] == "--":
    a = a[1:]
tmp = os.environ.get("TMPDIR")
if tmp:
    try:
        os.makedirs(tmp, exist_ok=True)
    except OSError:
        pass
os.execv(a[0], a)
