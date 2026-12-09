#!/usr/bin/env python3
"""Checks the script's seccomp filter with a small classic-BPF interpreter.

  bpf-check.py PATH/TO/appimage-sandbox.sh

Extracts the SECCOMP_GEN Python program from the script (between its
"SECCOMP_GEN=$(cat <<'SECCOMP_GEN'" line and the closing "SECCOMP_GEN" line),
generates the filter for every supported machine, and runs it on synthetic
seccomp_data: the keyring calls must give ERRNO(EPERM), everything else ALLOW,
an unknown architecture KILL_PROCESS; an unsupported machine must exit 3.
"""
import struct
import subprocess
import sys

ALLOW, EPERM_RET, KILL = 0x7FFF0000, 0x00050001, 0x80000000
X86_64, I386, AARCH64, ARM = 0xC000003E, 0x40000003, 0xC00000B7, 0x40000028
X32 = 0x40000000

lines = open(sys.argv[1]).read().split("\n")
start = lines.index("SECCOMP_GEN=$(cat <<'SECCOMP_GEN'") + 1
end = lines.index("SECCOMP_GEN", start)
gen = "\n".join(lines[start:end])


def build(machine):
    r = subprocess.run([sys.executable, "-I", "-c", gen, machine], capture_output=True)
    return r.returncode, r.stdout


def run(prog, arch, nr):
    insns = [struct.unpack_from("=HBBI", prog, i) for i in range(0, len(prog), 8)]
    data = struct.pack("=iIQ6Q", nr, arch, 0, *([0] * 6))
    pc, acc = 0, 0
    for _ in range(1000):
        code, jt, jf, k = insns[pc]
        if code == 0x20:                      # ld [k]
            acc = struct.unpack_from("=I", data, k)[0]
            pc += 1
        elif code == 0x15:                    # jeq #k
            pc += 1 + (jt if acc == k else jf)
        elif code == 0x06:                    # ret #k
            return k
        else:
            raise SystemExit(f"unexpected opcode {code:#x}")
    raise SystemExit("no return")


failures = 0


def expect(prog, arch, nr, want, label):
    global failures
    got = run(prog, arch, nr)
    if got != want:
        failures += 1
        print(f"FAIL {label}: arch={arch:#x} nr={nr:#x} -> {got:#x}, want {want:#x}")


cases = {
    "x86_64": {X86_64: [248, 249, 250, X32 | 248, X32 | 249, X32 | 250], I386: [286, 287, 288]},
    "aarch64": {AARCH64: [217, 218, 219], ARM: [309, 310, 311]},
}
for machine, archs in cases.items():
    rc, prog = build(machine)
    if rc != 0 or not prog or len(prog) % 8:
        print(f"FAIL {machine}: generator exit {rc}, {len(prog)} bytes")
        failures += 1
        continue
    for arch, nrs in archs.items():
        for nr in nrs:
            expect(prog, arch, nr, EPERM_RET, f"{machine} deny")
        for nr in [0, 1, 2, 3, 39, 56, 59, 60, 231, 247, 251, 435, 1000, nrs[0] - 1, nrs[-1] + 1]:
            if nr not in nrs:
                expect(prog, arch, nr, ALLOW, f"{machine} allow")
    expect(prog, 0x12345678, 250, KILL, f"{machine} unknown arch")
    other = [a for m, a2 in cases.items() if m != machine for a in a2]
    for arch in other:
        expect(prog, arch, 0, KILL, f"{machine} foreign arch")
    print(f"ok {machine}: {len(prog) // 8} instructions")
rc, _ = build("riscv64")
if rc != 3:
    print(f"FAIL unsupported machine: exit {rc}, want 3")
    failures += 1
else:
    print("ok unsupported machine refused")
sys.exit(1 if failures else 0)
