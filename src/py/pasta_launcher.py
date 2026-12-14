import os, sys, fcntl
a = sys.argv[1:]
pid, nft = a.pop(0), None
if a[0] == "--nft":
    nft, rules, a = a[1], a[2], a[3:]
opts = a
netns = f"/proc/{pid}/ns/net"
CLONE_NEWUSER, CLONE_NEWNET = 0x10000000, 0x40000000
def setns(fd, nstype):
    if hasattr(os, "setns"):                      # Python 3.12+
        return os.setns(fd, nstype)
    import ctypes, ctypes.util                    # older Pythons: call libc directly
    libc = ctypes.CDLL(ctypes.util.find_library("c") or "libc.so.6", use_errno=True)
    if libc.setns(fd, nstype) != 0:
        e = ctypes.get_errno()
        raise OSError(e, os.strerror(e))
try:
    net = os.open(netns, os.O_RDONLY | os.O_CLOEXEC)
    owner = fcntl.ioctl(net, 0xb701)              # NS_GET_USERNS
    setns(owner, CLONE_NEWUSER)
    os.close(owner)
except (OSError, AttributeError) as e:
    sys.exit(f"could not join the namespace that owns the sandbox network: {e}")
if nft:
    child = os.fork()
    if child == 0:
        try:
            setns(net, CLONE_NEWNET)
            os.execv(nft, [nft, "-f", rules])
        except (OSError, AttributeError) as e:
            print(f"could not run nft in the sandbox network: {e}", file=sys.stderr)
        os._exit(127)
    if os.waitpid(child, 0)[1] != 0:
        sys.exit("could not set up the sandbox network filter (nft failed; is nf_tables available?)")
os.execvp("pasta", ["pasta", *opts, "--netns", netns])
