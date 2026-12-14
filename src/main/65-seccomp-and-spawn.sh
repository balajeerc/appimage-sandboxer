# --- seccomp: no kernel keyring, and less kernel to attack ------------------------------------
# The sandbox would otherwise share your session keyring: keys there (and in your
# user keyring) can be read by id. A seccomp filter makes keyctl, add_key and
# request_key fail with EPERM, for 64-bit and 32-bit (compat) programs alike.
# It also refuses calls that apps don't need and that are frequent sources of
# kernel bugs or tricks:
#   ENOSYS ("not available", so programs fall back to the usual calls):
#     io_uring_setup/enter/register, userfaultfd, perf_event_open
#   EPERM: kexec_load, kexec_file_load, open_by_handle_at (they need privileges
#     the sandbox never has anyway), and the ioctls TIOCSTI (typing into a
#     terminal) and TIOCLINUX (console control)
# Raw classic BPF, written by python3 (nothing to install); bwrap loads it.
# The generator also runs on its own in tests/bpf-check.py (keep the markers).
SECCOMP_GEN=$(cat <<'SECCOMP_GEN'
#@include py/seccomp_gen.py
SECCOMP_GEN
)
SECCOMP_BPF="$WORK/seccomp.bpf"
rc=0
"$PYTHON" -I -c "$SECCOMP_GEN" >"$SECCOMP_BPF" 2>"$WORK/seccomp.err" </dev/null || rc=$?
if (( rc == 3 )); then
  die "$(uname -m) is not supported: the sandbox's keyring filter doesn't know this CPU architecture; refusing to run."
fi
n=$(stat -c %s -- "$SECCOMP_BPF")
(( rc == 0 && n > 0 && n % 8 == 0 && n <= 4096 )) ||
  die "couldn't build the sandbox's seccomp filter: $(head -c 300 -- "$WORK/seccomp.err" | LC_ALL=C tr -c '[:print:]' ' ')"

# Every bwrap that can run app (or AppImage) code is started through SPAWN:
# it closes every file handle except the ones named with --keep (bwrap would pass
# the rest into the sandbox), resets signal handling to defaults, and then runs
# bwrap. --ignore-stop-signals: bwrap ignores INT/QUIT/TERM/HUP (the script
# decides when the sandbox ends; see on_signal). --setsid: no terminal signals.
# --parent=PID: it gets killed if the script dies before bwrap has started.
# --alarm=SECONDS: a time limit. The alarm survives exec: when it fires, the
# kernel ends bwrap (SIGALRM, default action), and bwrap --die-with-parent takes
# the whole sandbox with it.
SPAWN='
#@include py/spawn.py
'
# The short helper sandboxes (never the app or --shell) run through this, with
# the HELPER_LIMIT time limit. Exit status 142 (128 + SIGALRM) = it ran out of time.
spawn_bwrap() {   # spawn_bwrap BWRAP-ARGS... -- CMD...   (foreground, seccomp on fd 5)
  "$PYTHON" -I -S -c "$SPAWN" --alarm="$HELPER_LIMIT" --keep=5 "$BWRAP" --seccomp 5 "$@" 5<"$SECCOMP_BPF"
}

# Runs INSIDE the sandbox, first thing: resets signal handling (bwrap ignores
# the stop signals; the app must not inherit that), then, with --wait-network FD,
# waits for the network helper's "ok" and starts nothing without it (fail closed),
# then creates $TMPDIR and runs the command.
SBX_START='
#@include py/sbx_start.py
'

