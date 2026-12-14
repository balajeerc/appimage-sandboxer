import os, struct, sys
LD_W_ABS, JEQ_K, RET_K = 0x20, 0x15, 0x06
ALLOW, ERRNO, KILL_PROCESS = 0x7fff0000, 0x00050000, 0x80000000
EPERM, ENOSYS = 1, 38
X32 = 0x40000000
TIOCSTI, TIOCLINUX = 0x5412, 0x541c
ARG1_LOW = 24          # seccomp_data.args[1], low 32 bits (all supported CPUs are little-endian)
def calls(keyring, privileged, unneeded):
    return {**{n: EPERM for n in keyring + privileged}, **{n: ENOSYS for n in unneeded}}
# host machine -> [(AUDIT_ARCH_*, {syscall: errno}, [ioctl syscall numbers])]
#   keyring:    add_key, request_key, keyctl
#   privileged: kexec_load, kexec_file_load, open_by_handle_at
#   unneeded:   io_uring_setup, io_uring_enter, io_uring_register, userfaultfd, perf_event_open
TABLES = {
    "x86_64": [(0xc000003e,
                {**calls([248, 249, 250], [246, 320, 304], [425, 426, 427, 323, 298]),
                 **calls([X32 | 248, X32 | 249, X32 | 250], [X32 | 528, X32 | 320, X32 | 304],
                         [X32 | 425, X32 | 426, X32 | 427, X32 | 323, X32 | 298])},
                [16, X32 | 514]),
               (0x40000003, calls([286, 287, 288], [283, 342], [425, 426, 427, 374, 336]), [54])],
    "aarch64": [(0xc00000b7, calls([217, 218, 219], [104, 294, 265], [425, 426, 427, 282, 241]), [29]),
                (0x40000028, calls([309, 310, 311], [347, 401, 371], [425, 426, 427, 388, 364]), [54])],
}
def ins(code, k, jt=0, jf=0):
    return struct.pack("=HBBI", code, jt, jf, k)
machine = sys.argv[1] if len(sys.argv) > 1 else os.uname().machine
if machine not in TABLES:
    print(f"unsupported CPU architecture {machine}", file=sys.stderr)
    sys.exit(3)
prog = []
for arch, nrs, ioctls in TABLES[machine]:
    block = [ins(LD_W_ABS, 0)]                                  # seccomp_data.nr
    for nr, err in nrs.items():
        block += [ins(JEQ_K, nr, jf=1), ins(RET_K, ERRNO | err)]
    for nr in ioctls:                                           # ioctl: look at the request
        block += [ins(JEQ_K, nr, jf=5), ins(LD_W_ABS, ARG1_LOW),
                  ins(JEQ_K, TIOCSTI, jt=2), ins(JEQ_K, TIOCLINUX, jt=1),
                  ins(RET_K, ALLOW), ins(RET_K, ERRNO | EPERM)]
    block.append(ins(RET_K, ALLOW))
    prog += [ins(LD_W_ABS, 4), ins(JEQ_K, arch, jf=len(block))] + block   # seccomp_data.arch
prog.append(ins(RET_K, KILL_PROCESS))                           # an architecture not listed
expected = sum(4 + 2 * len(n) + 6 * len(i) for _, n, i in TABLES[machine]) + 1
assert len(prog) == expected
sys.stdout.buffer.write(b"".join(prog))
