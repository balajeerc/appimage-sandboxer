import os, signal, sys
a = sys.argv[1:]
keep, setsid, ignore, parent, alarm = set(), False, False, None, 0
while a and a[0].startswith("--"):
    if a[0].startswith("--parent="):
        parent = int(a[0][9:])
    elif a[0].startswith("--keep="):
        keep = {int(x) for x in a[0][7:].split(",") if x}
    elif a[0] == "--setsid":
        setsid = True
    elif a[0] == "--ignore-stop-signals":
        ignore = True
    elif a[0].startswith("--alarm="):
        alarm = int(a[0][8:])
    a = a[1:]
for s in range(1, signal.NSIG):
    if s in (signal.SIGKILL, signal.SIGSTOP):
        continue
    try:
        signal.signal(s, signal.SIG_DFL)
    except (OSError, ValueError):
        pass
signal.pthread_sigmask(signal.SIG_SETMASK, [])
if ignore:
    for s in (signal.SIGINT, signal.SIGQUIT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(s, signal.SIG_IGN)
if setsid:
    os.setsid()
# Die with the script (bwrap sets this itself, but only once it runs). With
# --parent: if the script is already gone, start nothing.
try:
    import ctypes
    ctypes.CDLL(None, use_errno=True).prctl(1, signal.SIGKILL, 0, 0, 0)   # PR_SET_PDEATHSIG
except (ImportError, OSError, AttributeError):
    pass                     # no ctypes: bwrap --die-with-parent covers it once bwrap runs
if parent is not None and os.getppid() != parent:
    sys.exit(1)
for fd in [int(f) for f in os.listdir("/proc/self/fd")]:
    if fd > 2 and fd not in keep:
        try:
            os.close(fd)
        except OSError:
            pass
if alarm:
    signal.alarm(alarm)
os.execv(a[0], a)
