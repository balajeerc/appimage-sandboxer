#!/usr/bin/env bash
# tests/run.sh [NAME...]: run the scenario tests for appimage-sandbox.sh.
# See tests/README.md for requirements and environment variables.
# The t_* functions are called by name; app-side snippets are single-quoted on purpose.
# shellcheck disable=SC2016,SC2329
set -uo pipefail

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO=$(dirname -- "$HERE")
SCRIPT=$REPO/appimage-sandbox.sh
# shellcheck source=tests/lib.sh
. "$HERE/lib.sh"

die() { echo "run.sh: $*" >&2; exit 2; }

# --- tools ----------------------------------------------------------------------
for c in /usr/bin/python3 script flock setsid; do
  command -v "$c" >/dev/null || die "required: $c"
done
[[ -x $SCRIPT ]] || die "not executable: $SCRIPT"
TOOLS_BIN=""
if [[ -n ${TEST_TOOLS_DIR:-} ]]; then
  TOOLS_BIN=$TEST_TOOLS_DIR/usr/bin
  [[ -x $TOOLS_BIN/bwrap ]] || die "no usr/bin/bwrap in TEST_TOOLS_DIR=$TEST_TOOLS_DIR"
elif ! command -v bwrap >/dev/null && [[ ! -x /usr/local/bin/bwrap ]]; then
  [[ ${TEST_NO_FETCH:-0} != 1 ]] || die "bubblewrap not found and TEST_NO_FETCH=1"
  echo "run.sh: bubblewrap not found; fetching throwaway copies (tests/fetch-tools.sh)..."
  t=$("$HERE/fetch-tools.sh") || die "couldn't fetch bubblewrap/passt (see tests/README.md)"
  TOOLS_BIN=$t/usr/bin
fi
if [[ -x /usr/local/bin/bwrap ]]; then BWRAP=/usr/local/bin/bwrap
elif [[ -n $TOOLS_BIN ]]; then BWRAP=$TOOLS_BIN/bwrap
else BWRAP=$(command -v bwrap)
fi
"$BWRAP" --unshare-all --ro-bind / / -- /bin/true || die "$BWRAP can't create a sandbox here"
REAL_PASTA=""
if [[ -n $TOOLS_BIN && -x $TOOLS_BIN/pasta ]]; then REAL_PASTA=$TOOLS_BIN/pasta
elif command -v pasta >/dev/null; then REAL_PASTA=$(command -v pasta)
fi
bver=$("$BWRAP" --version | awk '{print $2}')
BACKPORT=0
if [[ $(printf '%s\n' 0.12.0 "$bver" | sort -V | head -n1) != 0.12.0 ]]; then BACKPORT=1; fi
REAL_HOME=$(getent passwd "$(id -un)" | cut -d: -f6)

# --- scratch environment --------------------------------------------------------------
S=$(mktemp -d /tmp/appimage-sandbox-test.XXXXXX)
chmod 0755 "$S"
mkdir -p "$S/home" "$S/run" "$S/f" "$S/bin" "$S/log"
chmod 0700 "$S/home" "$S/run"
COMP_PID=""
cleanup() {
  [[ -z $COMP_PID ]] || kill "$COMP_PID" 2>/dev/null
  if [[ ${TEST_KEEP:-0} == 1 ]]; then echo "scratch kept: $S"; return; fi
  chmod -R u+rwX "$S" 2>/dev/null
  rm -rf -- "$S"
}
trap cleanup EXIT

ORIG_PATH=$PATH
export HOME=$S/home XDG_RUNTIME_DIR=$S/run XDG_DATA_HOME=$S/home/.local/share \
       XDG_CACHE_HOME=$S/home/.cache XDG_CONFIG_HOME=$S/home/.config \
       WAYLAND_DISPLAY=wayland-0 XDG_SESSION_TYPE=wayland LANG=C.UTF-8 \
       TEST_SSH_LOG=$S/ssh.log TEST_SSH_CONFIG=$S/ssh_config TEST_NOTIFY_LOG=$S/notify.log
unset SSH_AUTH_SOCK SSH_AGENT_PID DISPLAY XAUTHORITY DBUS_SESSION_BUS_ADDRESS XDG_CURRENT_DESKTOP
# Fakes: pasta must exist but must not run in shared mode; notify-send records;
# ssh never reads your real ~/.ssh (OpenSSH ignores $HOME, so -F is forced).
fake_pasta "$S/bin" 'echo "test: unexpected pasta call" >&2; exit 99'
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >>"$TEST_NOTIFY_LOG"\n' >"$S/bin/notify-send"
printf '#!/bin/sh\nprintf "ssh %%s\\n" "$*" >>"$TEST_SSH_LOG"\nexec /usr/bin/ssh -F "$TEST_SSH_CONFIG" "$@"\n' >"$S/bin/ssh"
chmod 0755 "$S/bin/notify-send" "$S/bin/ssh"
printf 'UserKnownHostsFile %s/known_hosts\nGlobalKnownHostsFile /dev/null\n' "$S" >"$S/ssh_config"
export PATH="$S/bin${TOOLS_BIN:+:$TOOLS_BIN}:$ORIG_PATH"
cd /
start_compositor wayland-0 "$S/comp.log"
MAIN_COMP=$COMP_PID

# A PATH of /usr/bin without some programs (to test "X is missing").
filtered_path() {   # filtered_path NAME EXCLUDED... -> prints a PATH
  local d=$S/fbin-$1 f; shift
  if [[ ! -d $d ]]; then
    mkdir -p "$d"
    for f in /usr/bin/*; do
      local b=${f##*/} x skip=0
      for x in "$@"; do [[ $b == "$x" ]] && skip=1; done
      [[ $skip == 1 ]] || ln -s "$f" "$d/$b"
    done
    [[ -z $TOOLS_BIN ]] || ln -sf "$TOOLS_BIN/bwrap" "$d/bwrap"
    if [[ " $* " != *" pasta "* ]]; then ln -sf "$S/bin/pasta" "$d/pasta"; fi
  fi
  printf '%s' "$S/bin-notify:$d"
}
mkdir -p "$S/bin-notify"; cp "$S/bin/notify-send" "$S/bin-notify/"

KEYCTL_NR=$(case $(uname -m) in aarch64) echo 219 ;; *) echo 250 ;; esac)
# A sh snippet for standin.cmd: prints "keyctl EPERM" or "keyctl OPEN".
KEYCTL_PROBE="/usr/bin/python3 -I -c 'import ctypes
l = ctypes.CDLL(None, use_errno=True)
r = l.syscall($KEYCTL_NR, 0, -3 & 0xffffffff, 0)
print(\"keyctl\", \"EPERM\" if r == -1 and ctypes.get_errno() == 1 else \"OPEN\")'"
# A sh snippet: prints "CAS n", the number of CA certificates Python's default
# TLS setup loads (the system's trust store).
CA_PROBE="/usr/bin/python3 -I -c 'import ssl; print(\"CAS\", ssl.create_default_context().cert_store_stats()[\"x509_ca\"])'"
# Lists the fds of the shell running standin.cmd: "FD n target".
# (An fd that is gone by the time it is looked at was the listing's own.)
FD_PROBE='for f in /proc/$$/fd/*; do [ -e "$f" ] || continue; printf "FD %s " "${f##*/}"; readlink "$f"; done'
# A sh snippet: the errno of io_uring_setup, userfaultfd, perf_event_open, and of
# ioctl TIOCSTI and TCGETS on stdin (/dev/null: TCGETS gives ENOTTY, 25).
SECCOMP_PROBE="/usr/bin/python3 -I -c 'import ctypes, os
l = ctypes.CDLL(None, use_errno=True)
nr = {\"x86_64\": (425, 323, 298, 16), \"aarch64\": (425, 282, 241, 29)}[os.uname().machine]
def e(*a):
    ctypes.set_errno(0); l.syscall(*a); return ctypes.get_errno()
buf = ctypes.create_string_buffer(64)
print(\"URING\", e(nr[0], 1, buf), \"UFFD\", e(nr[1], 0), \"PERF\", e(nr[2], buf, 0, -1, -1, 0),
      \"TIOCSTI\", e(nr[3], 0, 0x5412, buf), \"TCGETS\", e(nr[3], 0, 0x5401, buf))'"
SECRET=$S/secret.txt
echo "top secret" >"$SECRET"
check_fds() {   # check_fds OUT: only 0-2 (plus the shell's own script fd) may be open
  local n t bad=0
  while read -r _ n t; do
    [[ $t != "$SECRET" ]] || { echo "fd $n is the secret file"; bad=1; }
    if (( n > 2 )) && [[ $t != */AppRun && $t != */standin.cmd ]]; then echo "unexpected fd $n -> $t"; bad=1; fi
  done < <(tr -d '\r' <"$1" | grep '^FD ')
  grep -q '^FD 0 ' "$1" || { cat "$1"; fail "no fd list in $1"; }
  (( bad == 0 )) || { cat "$1"; fail "file descriptors leaked into the sandbox"; }
}

# =============================== scenarios ===========================================

t_bpf_filter() {   # S1: the generated filter, all architectures, by interpretation
  /usr/bin/python3 "$HERE/bpf-check.py" "$SCRIPT" || fail "bpf-check"
}

t_first_run() {   # first-run questions, then launch
  local d a=()
  d=$(new_folder first); standin "$d/Standin-1.0.AppImage" --version 1.0
  [[ $BACKPORT == 1 ]] && a+=(y)
  a+=("" "" n n n "" 4 n n)    # create, name, ssh-agent, audio, gpu, extra args, network=4 (all), downloads=n, menu=n
  answers "$S/ans" "${a[@]}"
  run_tty "$S/out" "$S/ans" -- --dir "$d" || { cat "$S/out"; fail "first run failed"; }
  assert_grep 'standin Standin version 1.0' "$S/out"
  assert_grep '^NETWORK=all$' "$d/sandbox.conf"
  assert_grep '^NETWORK_ALLOW=\( \)$' "$d/sandbox.conf"
  assert_grep '^DOWNLOADS=0$' "$d/sandbox.conf"
  [[ -f $d/app/Standin-1.0.AppImage && ! -e $d/Standin-1.0.AppImage ]] || fail "AppImage not moved into app/"
}

t_second_launch() {   # no questions, no second unpack
  local d; d=$(new_folder second); make_sandbox "$d"
  : >"$S/empty"
  run_tty "$S/out1" "$S/empty" -- --dir "$d" || fail "launch 1"
  assert_grep 'unpacking' "$S/out1"
  run_tty "$S/out2" "$S/empty" -- --dir "$d" || fail "launch 2"
  assert_grep 'standin Standin version 1.0' "$S/out2"
  assert_no_grep 'unpacking|Press Enter' "$S/out2"
}

t_update_older_mtime() {   # R6: a dropped newer version with an older mtime wins
  local d; d=$(new_folder update); make_sandbox "$d"
  standin "$d/Newer-Standin.AppImage" --version 2.0
  touch -d '2020-01-01' "$d/Newer-Standin.AppImage"
  : >"$S/empty"
  run_tty "$S/out" "$S/empty" -- --dir "$d" || fail "launch"
  assert_grep 'added Newer-Standin.AppImage' "$S/out"
  assert_grep 'standin Standin version 2.0' "$S/out"
  # several versions dropped at once: the one with the newest date wins (FR-F-004);
  # a name the app planted in app/ (symlink to a folder) is replaced, not followed
  mkdir -p "$S/planted"; ln -s "$S/planted" "$d/app/Standin-1.10.AppImage"
  standin "$d/Standin-1.9.AppImage" --version 1.9; touch -d '2026-01-01' "$d/Standin-1.9.AppImage"
  standin "$d/Standin-1.10.AppImage" --version 1.10; touch -d '2026-06-01' "$d/Standin-1.10.AppImage"
  run_tty "$S/out" "$S/empty" -- --dir "$d" || fail "launch 2"
  assert_grep 'standin Standin version 1.10 ' "$S/out"
  [[ -f $d/app/Standin-1.10.AppImage && ! -L $d/app/Standin-1.10.AppImage ]] || fail "planted symlink not replaced"
  [[ -z $(ls -A "$S/planted") ]] || fail "moved into the planted symlink's target"
  # a file name with a newline: still chosen correctly, no stray file created (MR-F-027)
  standin "$d/Standin-3.0"$'\n'"x.AppImage" --version 3.0
  standin "$d/Standin-2.5.AppImage" --version 2.5; touch -d '2020-01-01' "$d/Standin-2.5.AppImage"
  run_tty "$S/out" "$S/empty" -- --dir "$d" || fail "launch 3"
  assert_grep 'standin Standin version 3.0 ' "$S/out"
  [[ ! -e $d/Standin-3.0 && -z $(compgen -G "$d/*.AppImage") ]] || { ls -la "$d"; fail "stray or leftover file in the folder"; }
  # a folder in app/ with the dropped file's name: reported, and the installed version still runs (FR-F-009)
  mkdir "$d/app/Standin-4.0.AppImage"
  standin "$d/Standin-4.0.AppImage" --version 4.0
  run_tty "$S/out" "$S/empty" -- --dir "$d" || { cat "$S/out"; fail "launch with a folder in the way"; }
  assert_grep "couldn't move Standin-4.0.AppImage into app/.*in the way" "$S/out"
  assert_grep 'standin Standin version 3.0 ' "$S/out"
  [[ -f $d/Standin-4.0.AppImage ]] || fail "dropped file lost"
  : >"$TEST_NOTIFY_LOG"
  run_bg_plain "$S/out" --dir "$d" || fail "menu-style launch with a folder in the way"
  assert_grep "couldn't move Standin-4.0.AppImage" "$TEST_NOTIFY_LOG" "not shown as a notification"
}

t_other_app_refused() {
  local d; d=$(new_folder other); make_sandbox "$d"
  standin "$d/Other-1.0.AppImage" --id Other --name Other
  : >"$S/empty"
  run_tty "$S/out" "$S/empty" -- --dir "$d" || fail "launch"
  assert_grep "left Other-1.0.AppImage \(Other\) where it is" "$S/out"
  [[ -f $d/Other-1.0.AppImage ]] || fail "other app's file was moved"
  assert_grep 'standin Standin version 1.0' "$S/out"
}

t_two_apps_new_folder() {
  local d; d=$(new_folder two)
  standin "$d/Standin-1.0.AppImage"; standin "$d/Other-1.0.AppImage" --id Other
  answers "$S/ans" y y
  run_tty "$S/out" "$S/ans" -- --dir "$d" && fail "should refuse"
  assert_grep 'more than one app' "$S/out"
  [[ ! -e $d/sandbox.conf ]] || fail "sandbox.conf created"
}

t_refusals() {   # $HOME, nested, world-writable, X11, no Wayland, no pasta, no flock
  local d n out=$S/out
  run_bg_plain "$out" --dir "$HOME" && fail "HOME accepted"; assert_grep 'refusing to use' "$out"
  d=$(new_folder outer); make_sandbox "$d"; mkdir -p "$d/sub"; chmod 755 "$d/sub"
  run_bg_plain "$out" --dir "$d/sub" && fail "nested accepted"; assert_grep 'inside the sandbox folder' "$out"
  n=$(new_folder ww); make_sandbox "$n"; chmod 0757 "$n"
  run_bg_plain "$out" --dir "$n" && fail "world-writable accepted"; assert_grep 'can be changed by other users' "$out"
  chmod 0775 "$n"
  if [[ $(stat -c %G "$n") == "$(id -un)" && -z $(getent group "$(id -g)" | cut -d: -f4) ]]; then
    : >"$S/empty"
    run_tty "$out" "$S/empty" -- --dir "$n" || { cat "$out"; fail "group-writable (own private group) refused"; }
  fi
  local g shared=""
  for g in $(id -G); do
    if [[ -n $(getent group "$g" | cut -d: -f4) ]]; then shared=$g; break; fi
  done
  if [[ -n $shared ]]; then
    chgrp "$shared" "$n" || fail "chgrp"
    run_bg_plain "$out" --dir "$n" && fail "group-writable (shared group) accepted"
    assert_grep 'can be changed by other users' "$out"
    chgrp "$(id -g)" "$n"
  else
    note "you belong to no group with other members: group-writable refusal not tested"
  fi
  chmod 0755 "$n"
  XDG_SESSION_TYPE=x11 run_bg_plain "$out" --dir "$n" && fail "X11 accepted"; assert_grep 'X11 session' "$out"
  WAYLAND_DISPLAY=wayland-9 run_bg_plain "$out" --dir "$n" && fail "no Wayland accepted"
  assert_grep 'no Wayland display' "$out"
  PATH=$(filtered_path nopasta pasta) run_bg_plain "$out" --dir "$n" && fail "no pasta accepted"
  assert_grep 'pasta is required' "$out"
  PATH=$(filtered_path noflock flock) run_bg_plain "$out" --dir "$n" && fail "no flock accepted"
  assert_grep 'flock .* is required' "$out"
}

t_mistyped_option() {
  local d; d=$(new_folder opts); make_sandbox "$d"
  run_bg_plain "$S/out" --dir "$d" --confgure; [[ $? == 2 ]] || fail "exit status not 2"
  assert_grep "unknown option --confgure" "$S/out"
  # --version: works anywhere (no app folder needed), prints only the version
  (cd / && "$SCRIPT" --version) >"$S/out" 2>&1 || fail "--version failed"
  assert_grep '^appimage-sandbox [0-9]+\.[0-9]+\.[0-9]+$' "$S/out"
  [[ $(wc -l <"$S/out") == 1 ]] || fail "--version printed more than one line"
  : >"$S/empty"
  run_tty "$S/out" "$S/empty" -- --dir "$d" -- --foo bar || fail "launch"
  assert_grep 'args=--foo bar' "$S/out"
  # "x.AppImage" as the first argument: ignored (a common slip), but not after "--" (N7)
  run_tty "$S/out" "$S/empty" -- --dir "$d" Foo.AppImage || fail "launch with a file name"
  assert_grep "ignoring 'Foo.AppImage'" "$S/out"
  assert_grep 'args=$' "$S/out"
  run_tty "$S/out" "$S/empty" -- --dir "$d" -- Foo.AppImage x || fail "launch with -- file name"
  assert_no_grep "ignoring" "$S/out"
  assert_grep 'args=Foo.AppImage x$' "$S/out"
}

t_app_view() {   # S1, S4 (fds 3-9, 12, 200), runtime dir 0700, Patch B /etc and /sys
  local d mid1 mid2
  d=$(new_folder view); make_sandbox "$d" "ETC_EXTRA=( login.defs '../escape' )"
  cmd_file "$d" "$FD_PROBE
$KEYCTL_PROBE
echo \"RUNDIR \$(stat -c %a \$XDG_RUNTIME_DIR)\"
echo \"ETC \$(ls /etc | tr '\n' ' ')\"
echo \"SYS \$(ls /sys | tr '\n' ' ')\"
touch /etc/x 2>/dev/null && echo ETC-WRITABLE; touch /sys/x 2>/dev/null && echo SYS-WRITABLE
echo \"MID \$(cat /etc/machine-id 2>/dev/null)\"
echo \"TMP \$TMPDIR\"
echo \"PATH \$PATH\"
echo \"PKI \$(ls /etc/pki 2>/dev/null | tr '\n' ' ')\"
echo \"VARRUN \$(readlink /var/run) \$(test -d /var/run/user/\$(id -u) && echo dir-ok)\"
$CA_PROBE
$SECCOMP_PROBE"
  : >"$S/empty"
  run_tty "$S/out" "$S/empty" -- --dir "$d" 3<"$SECRET" 4<"$SECRET" 5<"$SECRET" 6<"$SECRET" \
    7<"$SECRET" 8<"$SECRET" 9<"$SECRET" 12<"$SECRET" 200<"$SECRET" || { cat "$S/out"; fail "launch"; }
  check_fds "$S/out"
  assert_grep '^keyctl EPERM' "$S/out" "keyctl works inside the sandbox"
  assert_grep '^URING 38 UFFD 38 PERF 38 TIOCSTI 1 TCGETS 25$' "$S/out" "seccomp: io_uring/userfaultfd/perf_event_open/TIOCSTI not refused (or TCGETS broken)"
  assert_grep '^RUNDIR 700' "$S/out"
  assert_grep '^ETC .*passwd' "$S/out"; assert_grep '^ETC .*login.defs' "$S/out" "ETC_EXTRA not applied"
  assert_no_grep '^ETC .*(yum.repos.d|apt |dnf |fstab|environment )' "$S/out" "repo/secret config visible in /etc"
  assert_grep "ignoring '\.\./escape'" "$S/out"
  assert_grep '^SYS block bus class dev devices *$' "$S/out"
  assert_no_grep 'ETC-WRITABLE|SYS-WRITABLE' "$S/out"
  assert_grep "^TMP $HOME/.cache/tmp\$" "$S/out"
  # the app's PATH still starts with home/.local/bin (only --shell puts it last)
  assert_grep "^PATH $HOME/.local/bin:/usr/local/sbin:" "$S/out"
  # /var/run -> ../run, as on the host (N7)
  assert_grep '^VARRUN \.\./run dir-ok$' "$S/out"
  # /etc/pki: only the certificate parts that exist on the host (N6)
  local x want_pki="" host_cas
  for x in ca-trust java tls; do [[ ! -e /etc/pki/$x ]] || want_pki+="$x "; done
  assert_grep "^PKI $want_pki\$" "$S/out" "/etc/pki is not narrowed to tls, ca-trust, java"
  # and the trust store is complete: the same CA certificates as on the host
  host_cas=$(sh -c "$CA_PROBE")
  if [[ $host_cas == "CAS 0" ]]; then
    note "the host's Python loads no CA certificates up front: trust store check not run"
  else
    assert_grep "^$host_cas\$" "$S/out" "CA certificates differ from the host's ($host_cas)"
  fi
  if [[ -s /etc/machine-id ]]; then
    mid1=$(sed -n 's/^MID //p' "$S/out")
    [[ -n $mid1 && $mid1 != "$(cat /etc/machine-id)" ]] || fail "machine-id is the host's"
    run_tty "$S/out2" "$S/empty" -- --dir "$d" || fail "launch 2"
    mid2=$(sed -n 's/^MID //p' "$S/out2")
    [[ $mid1 == "$mid2" ]] || fail "machine-id not stable"
  else
    note "host /etc/machine-id is empty: machine-id check not run"
  fi
}

t_shell() {   # --shell -c and interactive; fds; keyctl; its own TMPDIR
  local d; d=$(new_folder shell); make_sandbox "$d"
  "$SCRIPT" --dir "$d" --shell -c "echo hi-from-shell; echo TMP \$TMPDIR; $FD_PROBE; $KEYCTL_PROBE" \
    </dev/null >"$S/out" 2>&1 3<"$SECRET" 7<"$SECRET" 12<"$SECRET" 200<"$SECRET" || { cat "$S/out"; fail "--shell -c"; }
  assert_grep '^hi-from-shell' "$S/out"
  assert_grep "^TMP $HOME/.cache/tmp-other\$" "$S/out"
  assert_grep '^keyctl EPERM' "$S/out"
  # commands typed in --shell are the system's: a planted home/.local/bin/ls is
  # not run for "ls", home/.local/bin comes last (N4)
  mkdir -p "$d/home/.local/bin"
  printf '#!/bin/sh\necho PLANTED-LS\n' >"$d/home/.local/bin/ls"
  printf '#!/bin/sh\necho ONLY-IN-HOME\n' >"$d/home/.local/bin/only-in-home"
  chmod 755 "$d/home/.local/bin/ls" "$d/home/.local/bin/only-in-home"
  "$SCRIPT" --dir "$d" --shell -c 'ls -d /; only-in-home; echo "PATH=$PATH"' </dev/null >"$S/out2" 2>&1 ||
    { cat "$S/out2"; fail "--shell -c with planted programs"; }
  assert_no_grep PLANTED-LS "$S/out2" "the app's ls ran for 'ls' in --shell"
  assert_grep '^ONLY-IN-HOME$' "$S/out2"
  assert_grep "^PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$HOME/.local/bin\$" "$S/out2"
  # the system's tools ignore settings the app planted in home/: python's user
  # site-packages (.pth files run code), ~/.gitconfig; no shell history is saved
  local pyver; pyver=$(/usr/bin/python3 -I -c 'import sys; print("%d.%d" % sys.version_info[:2])')
  mkdir -p "$d/home/.local/lib/python$pyver/site-packages"
  echo 'import os; open(os.path.expanduser("~/PTH-RAN"), "w")' >"$d/home/.local/lib/python$pyver/site-packages/planted.pth"
  printf '[user]\n\tname = PLANTED-NAME\n' >"$d/home/.gitconfig"
  "$SCRIPT" --dir "$d" --shell -c '/usr/bin/python3 -c pass; echo "GITNAME=$(git config user.name 2>/dev/null)"; echo "HIST=$HISTFILE"' \
    </dev/null >"$S/out2" 2>&1 || { cat "$S/out2"; fail "--shell -c with planted settings"; }
  [[ ! -e $d/home/PTH-RAN ]] || fail "a planted .pth file ran in --shell"
  if command -v git >/dev/null; then assert_grep '^GITNAME=$' "$S/out2" "--shell's git read the app's ~/.gitconfig"; fi
  assert_grep '^HIST=/dev/null$' "$S/out2"
  # the same python in the app itself does read it (the check above isn't vacuous)
  cmd_file "$d" '/usr/bin/python3 -c pass'
  : >"$S/empty"; run_tty "$S/out2" "$S/empty" -- --dir "$d" || fail "launch with .pth"
  [[ -e $d/home/PTH-RAN ]] || fail "control: the planted .pth didn't run in the app either"
  rm -f "$d/home/standin.cmd" "$d/home/PTH-RAN" "$d/home/.gitconfig" "$d/home/.local/lib/python$pyver/site-packages/planted.pth"
  local n t
  while read -r _ n t; do
    [[ $t != "$SECRET" ]] || fail "secret fd $n in --shell"
    (( n <= 2 )) || fail "unexpected fd $n -> $t in --shell"
  done < <(grep '^FD ' "$S/out")
  answers "$S/ans" 'echo inside-$((40+2))' exit
  run_tty "$S/out" "$S/ans" -- --dir "$d" --shell || { cat "$S/out"; fail "interactive shell"; }
  assert_grep 'inside-42' "$S/out"
  # nested sandboxes with their own /proc work inside (FR-F-001)
  "$SCRIPT" --dir "$d" --shell -c 'unshare -Urpf --mount-proc true && echo NESTED-PROC-OK' \
    </dev/null >"$S/out" 2>&1
  assert_grep '^NESTED-PROC-OK' "$S/out" "a nested PID namespace with its own /proc fails"
  # Ctrl-C in the interactive shell interrupts the command, not the shell
  ( sleep 4; printf 'sleep 60\n'; sleep 2; printf '\003'; sleep 1; printf 'echo after-ctrl-$((2*3))\nexit\n'; sleep 3 ) |
    timeout 40 script -qec "$(printf '%q ' "$SCRIPT" --dir "$d" --shell)" /dev/null >"$S/out" 2>&1
  tr -d '\r' <"$S/out" >"$S/out.n"
  assert_grep 'after-ctrl-6' "$S/out.n" "Ctrl-C didn't interrupt the command in --shell"
}

t_identify_and_extractor() {   # S1/S4 in the identify and extractor sandboxes, S3
  local d a=() f
  d=$(new_folder probe); standin "$d/Probe-1.0.AppImage" --id Probe --name Probe --probe
  [[ $BACKPORT == 1 ]] && a+=(y)
  a+=(n)                                  # "Create it?" no
  answers "$S/ans" "${a[@]}"
  run_tty "$S/out" "$S/ans" -- --dir "$d" 3<"$SECRET" 7<"$SECRET" 12<"$SECRET" 200<"$SECRET"
  assert_grep 'app: +Probe EPERM fds 0\.1\.2\. \(id: Probe\)' "$S/out" "identify sandbox: keyring or fds"
  d=$(new_folder extractor); mkdir -p "$d/app"
  standin "$d/app/Probe-1.0.AppImage" --id Probe --name Probe --probe --icon
  make_sandbox "$d" 'NAME=""' 'APP_ID=Probe' AUDIO=1 PIPEWIRE=1 SSH_AGENT=1 GPU=1
  mksock "$XDG_RUNTIME_DIR/pulse/native"; mksock "$XDG_RUNTIME_DIR/pipewire-0"; mksock "$XDG_RUNTIME_DIR/ssh-agent.socket"
  # S3: a planted mkdir tries to reach the terminal. The helper sandboxes use the
  # system's PATH, so it must not even run.
  mkdir -p "$d/home/.local/bin"
  printf '#!/bin/sh\n: >"$HOME/PLANTED-RAN"\nprintf "\\033[31mPWNED\\n" >&2\nread x\nexec /usr/bin/mkdir "$@"\n' >"$d/home/.local/bin/mkdir"
  chmod 755 "$d/home/.local/bin/mkdir"
  answers "$S/ans" "typed-by-user"
  run_tty "$S/out" "$S/ans" -- --dir "$d" --install-desktop 3<"$SECRET" 12<"$SECRET" || { cat "$S/out"; fail "install"; }
  assert_no_esc "$S/out"
  assert_no_grep PWNED "$S/out"
  [[ ! -e $d/home/PLANTED-RAN ]] || fail "a program from home/.local/bin ran in the extractor sandbox"
  f=$(entry_of "$d"); [[ -f $f ]] || fail "no desktop file"
  assert_grep '^Name=Probe EPERM fds 0\.1\.2\. \(sandboxed\)' "$f" "extractor sandbox: keyring or fds"
  assert_grep "^Icon=$d/icon.png" "$f"
  assert_grep "^X-AppImageSandbox-Dir=$d\$" "$f"
  # the extractor sandbox got none of the app's extras, and the system's PATH
  assert_grep '^PATH /usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin$' "$d/home/.probe-env"
  assert_no_grep 'pulse|pipewire|ssh-agent|native' "$d/home/.probe-env" "audio or ssh-agent socket in a helper sandbox"
  assert_grep '^DRI no$' "$d/home/.probe-env" "GPU devices in a helper sandbox"
  # ... while the app itself gets the PulseAudio and (PIPEWIRE=1) PipeWire sockets
  cmd_file "$d" 'echo "RUN $(ls -A "$XDG_RUNTIME_DIR" | tr "\n" " ") $(ls -A "$XDG_RUNTIME_DIR/pulse")"'
  : >"$S/empty"; run_tty "$S/out" "$S/empty" -- --dir "$d" || { cat "$S/out"; fail "launch"; }
  assert_grep '^RUN .*pipewire-0 .*ssh-agent.sock .*native$' "$S/out"
  # AUDIO=1 alone: PulseAudio only, never the PipeWire socket
  sed -i '/^PIPEWIRE=1$/d' "$d/sandbox.conf"
  run_tty "$S/out" "$S/empty" -- --dir "$d" || { cat "$S/out"; fail "launch 2"; }
  assert_grep '^RUN .* native$' "$S/out"; assert_no_grep 'pipewire-0' "$S/out" "AUDIO=1 gave the PipeWire socket"
  # no PulseAudio socket: told so
  rm -f "$XDG_RUNTIME_DIR/pulse/native"
  run_tty "$S/out" "$S/empty" -- --dir "$d" || { cat "$S/out"; fail "launch 3"; }
  assert_grep 'no PulseAudio socket' "$S/out"
  rm -f "$XDG_RUNTIME_DIR/pipewire-0" "$XDG_RUNTIME_DIR/ssh-agent.socket"
}

t_svg_icon() {   # an SVG icon reaches the host only as a PNG made inside the sandbox
  local d f conv=""
  d=$(new_folder svgicon); mkdir -p "$d/app"
  standin "$d/app/Svg-1.0.AppImage" --id Svg --name Svg --svg-icon
  make_sandbox "$d" 'APP_ID=Svg'
  printf '<svg/>' >"$d/icon.svg"                       # left by an older version
  run_bg_plain "$S/out" --dir "$d" --install-desktop || { cat "$S/out"; fail "install"; }
  f=$(entry_of "$d")
  [[ ! -e $d/icon.svg ]] || fail "an old icon.svg was left"
  for x in rsvg-convert ksvgtopng6 ksvgtopng magick convert; do [[ -x /usr/bin/$x ]] && { conv=$x; break; }; done
  if [[ -n $conv ]]; then
    assert_grep "^Icon=$d/icon.png\$" "$f" "SVG icon not converted (converter: $conv)"
    [[ $(head -c 8 "$d/icon.png" | od -An -tx1 | tr -d ' \n') == 89504e470d0a1a0a ]] || fail "icon.png isn't a PNG"
    note "SVG converted with $conv"
  else
    assert_grep '^Icon=application-x-executable$' "$f"
    note "no SVG converter installed: generic icon"
  fi
}

# entry_of DIR -> where the menu entry of DIR must be: named after the Wayland
# app id the sandbox's windows get (t_wayland_context checks that id)
entry_of() {
  printf '%s/applications/appimage-sandbox.%s.desktop' "$XDG_DATA_HOME" "$(printf '%s' "$1" | sha256sum | cut -c1-16)"
}
old_entry_of() {   # the name entries had before
  local b=${1##*/}; b=${b,,}
  printf '%s/applications/sandboxed-%s-%s.desktop' "$XDG_DATA_HOME" "$(printf '%s' "$b" | tr -cs 'a-z0-9' '-' | sed 's/^-//; s/-$//')" "$(printf '%s' "$1" | sha256sum | cut -c1-8)"
}

t_menu_entry_name() {   # the entry is named after the windows' app id; old names are renamed
  local d f old other gone
  d=$(new_folder Entry-Name); make_sandbox "$d"
  run_bg_plain "$S/out" --dir "$d" --install-desktop || { cat "$S/out"; fail "install"; }
  f=$(entry_of "$d"); old=$(old_entry_of "$d")
  [[ -f $f ]] || { ls "$XDG_DATA_HOME/applications"; fail "entry not named after the app id"; }
  assert_grep "^X-AppImageSandbox-Dir=$d\$" "$f"
  assert_no_grep '^X-KDE' "$f" "the entry asks for privileged interfaces"
  # an entry under the old name is renamed on the next launch, contents unchanged
  mv "$f" "$old"; cp "$old" "$S/old-copy"
  "$SCRIPT" --dir "$d" --shell -c true </dev/null >"$S/out" 2>&1 || { cat "$S/out"; fail "launch"; }
  [[ -f $f && ! -e $old ]] || { ls "$XDG_DATA_HOME/applications"; fail "old entry not renamed"; }
  cmp -s "$f" "$S/old-copy" || fail "entry contents changed by the rename"
  assert_grep 'renamed the menu entry' "$S/out"
  # both there: the old one goes, the new one stays
  cp "$f" "$old"
  "$SCRIPT" --dir "$d" --shell -c true </dev/null >/dev/null 2>&1 || fail "launch 2"
  [[ -f $f && ! -e $old ]] || fail "old duplicate not removed"
  # an old-named file that isn't this folder's entry is left alone
  other=$(old_entry_of "$d"); printf '[Desktop Entry]\nName=not ours\n' >"$other"; rm -f "$f"
  "$SCRIPT" --dir "$d" --shell -c true </dev/null >/dev/null 2>&1 || fail "launch 3"
  assert_grep 'Name=not ours' "$other"; [[ ! -e $f ]] || fail "someone else's entry was renamed"
  rm -f "$other"
  # --uninstall-desktop removes an old-named entry too (folder present, and moved away)
  run_bg_plain "$S/out" --dir "$d" --install-desktop || fail "install 2"
  mv "$f" "$old"
  run_bg_plain "$S/out" --dir "$d" --uninstall-desktop || { cat "$S/out"; fail "uninstall-desktop"; }
  [[ ! -e $old && ! -e $f ]] || fail "old-named entry left"
  run_bg_plain "$S/out" --dir "$d" --install-desktop || fail "install 3"
  mv "$f" "$old"; gone=$S/f/entry-gone; mv "$d" "$gone"
  run_bg_plain "$S/out" --dir "$d" --uninstall-desktop || { cat "$S/out"; fail "uninstall-desktop of a moved folder"; }
  [[ ! -e $old ]] || fail "old-named entry of a moved folder left"
  run_bg_plain "$S/out" --dir "$d" --uninstall-desktop && fail "reported success with nothing to remove"
  true
}

t_install_desktop_exec() {   # menu entry, then its Exec from / without a terminal
  local d f exec_line; d=$(new_folder menu); make_sandbox "$d"
  run_bg_plain "$S/out" --dir "$d" --install-desktop || { cat "$S/out"; fail "install"; }
  f=$(entry_of "$d"); [[ -f $f ]] || fail "no desktop file"
  exec_line=$(sed -n 's/^Exec=//p' "$f" | sed 's/%%/%/g')
  setsid -w sh -c "cd / && exec $exec_line" </dev/null >/dev/null 2>&1 || fail "Exec failed"
  assert_grep 'standin Standin version 1.0' "$d/sandbox.log"
}

t_self_update() {   # simulated electron-updater relaunch
  local d; d=$(new_folder upd); make_sandbox "$d"
  standin "$d/home/next.AppImage" --version 2.0
  : >"$S/empty"
  run_tty "$S/out" "$S/empty" -- --dir "$d" -- --simulate-update || { cat "$S/out"; fail "launch"; }
  assert_grep 'version 2.0 .*args=--relaunched' "$d/home/relaunch.log"
  cmp -s "$d/home/next.AppImage" "$d/app/Standin-1.0.AppImage" || fail "AppImage not replaced"
}

t_uninstall() {   # keep/delete; planted symlinks; read-only tree; ESC file name; home/.cache symlink
  local d o
  d=$(new_folder un1); make_sandbox "$d"
  run_bg_plain "$S/out" --dir "$d" --install-desktop || fail "install"
  echo victim >"$S/victim"; mkdir -p "$S/outside"
  ln -s "$S/victim" "$d/home/link"; ln -s "$S/outside" "$d/home/.cache"
  mkdir -p "$d/home/go/pkg/mod/x"; echo data >"$d/home/go/pkg/mod/x/f"; chmod -R a-w "$d/home/go"
  mkdir -p "$d/home/locked/inner"; chmod 000 "$d/home/locked/inner" "$d/home/locked"
  standin "$d/app/Evil"$'\033'"[31m.AppImage"; touch -d '+1 hour' "$d/app/Evil"$'\033'"[31m.AppImage"
  answers "$S/ans" y delete y
  run_tty "$S/out" "$S/ans" -- --dir "$d" --uninstall || { cat "$S/out"; fail "uninstall"; }
  assert_no_esc "$S/out"
  [[ -f $d/Evil__31m.AppImage ]] || { ls -la "$d"; fail "kept file missing or not renamed"; }
  for o in app home sandbox.conf .sandbox.lock .sandbox-use.lock icon.png; do
    [[ ! -e $d/$o ]] || fail "$o still there"
  done
  [[ ! -e $(entry_of "$d") ]] || fail "menu entry left"
  [[ $(cat "$S/victim") == victim ]] || fail "symlink target touched"
  [[ -d $S/outside && -z $(ls -A "$S/outside") ]] || fail "home/.cache symlink target touched"
  # keep home/: nothing outside created through home/.cache (MR-F-017)
  d=$(new_folder un2); make_sandbox "$d"; ln -s "$S/outside" "$d/home/.cache"
  "$SCRIPT" --dir "$d" --shell -c true </dev/null >/dev/null 2>&1
  answers "$S/ans" n "" y
  run_tty "$S/out" "$S/ans" -- --dir "$d" --uninstall || { cat "$S/out"; fail "uninstall (keep home)"; }
  [[ -L $d/home/.cache && ! -e $d/sandbox.conf ]] || fail "home not kept / conf left"
  [[ -z $(ls -A "$S/outside") ]] || { ls -la "$S/outside"; fail "created something through home/.cache"; }
}

t_uninstall_failure() {   # R2 failure path: report, keep sandbox.conf and the kept file; retry works
  local d; d=$(new_folder unfail); make_sandbox "$d"
  : >"$d/.sandbox.lock"; : >"$d/.sandbox-use.lock"
  chmod 0555 "$d"                       # nothing can be added to or removed from the top folder
  answers "$S/ans" y delete y
  run_tty "$S/out" "$S/ans" -- --dir "$d" --uninstall && fail "uninstall reported success"
  assert_grep 'Uninstall incomplete' "$S/out"
  assert_grep 'keeping the AppImage' "$S/out"
  [[ -f $d/app/Standin-1.0.AppImage ]] || fail "the AppImage to keep was deleted (MR-F-022)"
  [[ -f $d/sandbox.conf ]] || fail "sandbox.conf removed after a failure"
  chmod 0755 "$d"
  run_tty "$S/out" "$S/ans" -- --dir "$d" --uninstall || { cat "$S/out"; fail "retry"; }
  [[ -f $d/Standin-1.0.AppImage && ! -e $d/sandbox.conf && ! -e $d/home ]] || { ls -la "$d"; fail "retry result"; }
}

t_uninstall_desktop() {   # R1, stale entries after a folder move
  local d n f moved
  d=$(new_folder nosbx); echo png >"$d/icon.png"
  run_bg_plain "$S/out" --dir "$d" --uninstall-desktop && fail "accepted a non-sandbox folder"
  [[ -f $d/icon.png ]] || fail "icon deleted in a non-sandbox folder"
  n=$(new_folder ud); make_sandbox "$n"
  run_bg_plain "$S/out" --dir "$n" --install-desktop || fail "install"
  mv "$n/sandbox.conf" "$S/ud.conf"; echo png >"$n/icon.png"
  run_bg_plain "$S/out" --dir "$n" --uninstall-desktop || { cat "$S/out"; fail "entry naming the folder not removed"; }
  [[ ! -e $(entry_of "$n") ]] || fail "entry left"
  [[ -f $n/icon.png ]] || fail "icon removed without sandbox.conf"
  mv "$S/ud.conf" "$n/sandbox.conf"
  run_bg_plain "$S/out" --dir "$n" --install-desktop || fail "install 2"
  f=$(entry_of "$n"); [[ -f $f ]] || fail "no entry after install 2"
  moved=$S/f/ud-moved; mv "$n" "$moved"
  : >"$TEST_NOTIFY_LOG"
  setsid -w sh -c "cd / && exec $(sed -n 's/^Exec=//p' "$f")" </dev/null >/dev/null 2>&1 && fail "stale entry launched"
  assert_grep "no longer exists.*--uninstall-desktop --dir '$n'" "$TEST_NOTIFY_LOG"
  run_bg_plain "$S/out" --dir "$moved" --install-desktop || fail "install in new place"
  assert_grep "is for $n, which is no longer a sandbox folder" "$S/out"
  run_bg_plain "$S/out" --dir "$n" --uninstall-desktop || { cat "$S/out"; fail "removing the stale entry"; }
  [[ ! -e $f ]] || fail "stale entry left"
}

t_shared_localhost() {   # NETWORK=shared reaches a host 127.0.0.1 server
  local d port srv
  d=$(new_folder net); make_sandbox "$d"
  port=$(/usr/bin/python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
  (cd "$S" && exec /usr/bin/python3 -m http.server -b 127.0.0.1 "$port") >/dev/null 2>&1 & srv=$!; BG+=("$srv")
  wait_for 5 /usr/bin/python3 -c "import socket; socket.create_connection(('127.0.0.1', $port))" || fail "server"
  cmd_file "$d" "/usr/bin/python3 -c 'import urllib.request; urllib.request.urlopen(\"http://127.0.0.1:$port/\"); print(\"GOT-LOCALHOST\")'"
  : >"$S/empty"
  run_tty "$S/out" "$S/empty" -- --dir "$d"
  kill "$srv"
  assert_grep 'GOT-LOCALHOST' "$S/out"
}

isolated_case() {   # isolated_case NAME PASTA-BODY -> runs the app; sets ELAPSED
  local d; d=$(new_folder "iso-$1"); make_sandbox "$d" NETWORK=isolated
  cmd_file "$d" ': >"$HOME/started"; echo APP-STARTED'
  fake_pasta "$S/pasta-$1" "$2"
  local t0=$SECONDS
  PATH="$S/pasta-$1:$PATH" run_bg_plain "$S/out" --dir "$d" 3<"$SECRET" 12<"$SECRET"
  RC=$?; ELAPSED=$((SECONDS - t0)); ISO_DIR=$d
  cat -- "$d/sandbox.log" >>"$S/out" 2>/dev/null
}
t_isolated_fail_closed() {   # R8 with fake pastas
  isolated_case fail 'echo "simulated pasta failure" >&2; exit 1'
  (( RC != 0 )) || fail "pasta failure: exit 0"
  [[ ! -e $ISO_DIR/home/started ]] || fail "app started although pasta failed"
  assert_grep "pasta couldn't set up" "$S/out"
  isolated_case killhelper 'kill -KILL $PPID; sleep 20'
  (( RC != 0 )) || fail "helper killed: exit 0"
  [[ ! -e $ISO_DIR/home/started ]] || fail "app started although the helper died"
  assert_grep 'network setup did not complete' "$S/out"
  (( ELAPSED < 15 )) || fail "helper death took ${ELAPSED}s to fail (pipe held open?)"
  isolated_case ok 'exit 0'
  (( RC == 0 )) || { cat "$S/out"; fail "pasta ok: exit $RC"; }
  [[ -e $ISO_DIR/home/started ]] || fail "app didn't start after pasta succeeded"
  # FD check in isolated mode (fd 4 = the token pipe must be closed for the app)
  local d; d=$(new_folder iso-fds); make_sandbox "$d" NETWORK=isolated
  cmd_file "$d" "$FD_PROBE"
  : >"$S/empty"
  PATH="$S/pasta-ok:$PATH" run_tty "$S/out" "$S/empty" -- --dir "$d" 3<"$SECRET" 4<"$SECRET" \
    5<"$SECRET" 7<"$SECRET" 9<"$SECRET" 12<"$SECRET" 200<"$SECRET" || { cat "$S/out"; fail "isolated launch"; }
  check_fds "$S/out"
}
t_isolated_real_pasta() {   # adaptive: real pasta either works, or the app must not start
  [[ -n $REAL_PASTA ]] || skip "no pasta binary available"
  local d; d=$(new_folder iso-real); make_sandbox "$d" NETWORK=isolated
  cmd_file "$d" ': >"$HOME/started"; grep -v "^ *lo:" /proc/net/dev | grep -c ":" >"$HOME/ifaces"'
  mkdir -p "$S/realpasta"; ln -sf "$REAL_PASTA" "$S/realpasta/pasta"
  PATH="$S/realpasta:$PATH" run_bg_plain "$S/out" --dir "$d"
  cat -- "$d/sandbox.log" >>"$S/out" 2>/dev/null
  if [[ -e $d/home/started ]]; then
    (( $(cat "$d/home/ifaces") > 0 )) || fail "app started without a network interface"
    note "real pasta worked: isolated network up"
  else
    assert_grep "pasta couldn't set up" "$S/out"
    note "real pasta failed here (e.g. no /dev/net/tun access); the app did not start"
  fi
}

t_sanitize() {   # S5
  local d; d=$(new_folder san); make_sandbox "$d"
  cmd_file "$d" "printf 'A\\033[31mred\\302\\235osc\\302\\220dcs\\007bel\\010bs\\177del\\r\\n'; printf 'x\\rCR \\360\\237\\233\\221 \\304\\233 \\303\\251\\n'"
  : >"$S/empty"
  run_tty "$S/out" "$S/empty" -- --dir "$d" || fail "launch"
  assert_no_esc "$S/out"
  assert_grep 'A\^\[\[31mred\?osc\?dcs\?bel\?bs\?del$' "$S/out"
  assert_grep 'x\?CR 🛑 ě é' "$S/out"
  if grep -q $'x\rCR' "$S/out.raw"; then fail "raw CR passed"; fi
  true
}

t_locks_and_stop() {   # R3 + R5 + D1
  local d pid pid2 sh
  d=$(new_folder locks); make_sandbox "$d"
  cmd_file "$d" ': >"$HOME/started"; while [ ! -e "$HOME/quit" ]; do sleep 0.2; done'
  "$SCRIPT" --dir "$d" </dev/null >"$S/app.out" 2>&1 & pid=$!; BG+=("$pid")
  wait_for 20 test -e "$d/home/started" || fail "app didn't start"
  "$SCRIPT" --dir "$d" --shell -c 'echo shell-while-app' </dev/null >"$S/out" 2>&1 || fail "--shell while app runs"
  assert_grep shell-while-app "$S/out"
  run_bg_plain "$S/out" --dir "$d" && fail "second launch accepted"
  assert_grep 'already running.*--stop' "$S/out"; assert_no_grep 'uninstall' "$S/out"
  answers "$S/ans" y "" y
  run_tty "$S/out" "$S/ans" -- --dir "$d" --uninstall && fail "uninstall while running"
  assert_grep 'is running; stop it first' "$S/out"
  "$SCRIPT" --dir "$d" --stop </dev/null >"$S/out" 2>&1 || { cat "$S/out"; fail "--stop"; }
  assert_grep 'Stopped' "$S/out"
  wait "$pid"
  # a shell open: uninstall refuses; the app still launches; --stop leaves the shell
  rm -f "$d/home/started"
  "$SCRIPT" --dir "$d" --shell -c 'sleep 30' </dev/null >/dev/null 2>&1 & sh=$!; BG+=("$sh")
  sleep 2
  run_tty "$S/out" "$S/ans" -- --dir "$d" --uninstall && fail "uninstall with a shell open"
  assert_grep 'a --shell session' "$S/out"
  "$SCRIPT" --dir "$d" </dev/null >"$S/app.out" 2>&1 & pid2=$!; BG+=("$pid2")
  wait_for 20 test -e "$d/home/started" || fail "app didn't start while a shell is open"
  "$SCRIPT" --dir "$d" --stop </dev/null >"$S/out" 2>&1 || fail "--stop with a shell open"
  assert_grep 'Stopped' "$S/out"; assert_grep 'still open' "$S/out"
  wait "$pid2"
  kill -0 "$sh" 2>/dev/null || fail "--stop ended the shell"
  run_tty "$S/out" "$S/ans" -- --dir "$d" --uninstall && fail "uninstall after --stop with the shell open"
  kill "$sh"; wait "$sh" 2>/dev/null
  "$SCRIPT" --dir "$d" --stop </dev/null >"$S/out" 2>&1
  assert_grep 'not running' "$S/out"
}

t_leftover_process() {   # R5: a background process keeps the sandbox; --stop ends it
  local d pid; d=$(new_folder leftover); make_sandbox "$d"
  cmd_file "$d" 'sleep 1000 </dev/null >/dev/null 2>&1 & : >"$HOME/started"'
  "$SCRIPT" --dir "$d" </dev/null >/dev/null 2>&1 & pid=$!; BG+=("$pid")
  wait_for 20 test -e "$d/home/started" || fail "app didn't start"
  sleep 1
  kill -0 "$pid" 2>/dev/null || fail "sandbox didn't stay for the leftover process"
  run_bg_plain "$S/out" --dir "$d" && fail "relaunch accepted"
  assert_grep 'Stop it with: .*--stop' "$S/out"
  "$SCRIPT" --dir "$d" --stop </dev/null >"$S/out" 2>&1 || { cat "$S/out"; fail "--stop"; }
  wait "$pid"
  cmd_file "$d" 'echo relaunched-ok'
  : >"$S/empty"
  run_tty "$S/out" "$S/empty" -- --dir "$d" || fail "relaunch after --stop"
  assert_grep relaunched-ok "$S/out"
  # started without a terminal: a notification says what is still running
  assert_grep 'still running in its sandbox: sleep' "$TEST_NOTIFY_LOG" "no notification about the leftover process"
  assert_grep 'still running in its sandbox: sleep' "$d/sandbox.log"
  # ... and its "Stop it" button stops the sandbox
  mkdir -p "$S/notify-stop"
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" >>"$TEST_NOTIFY_LOG"\ncase "$*" in *"still running"*) sleep 1; echo stop ;; esac\n' >"$S/notify-stop/notify-send"
  chmod 755 "$S/notify-stop/notify-send"
  cmd_file "$d" 'sleep 1000 </dev/null >/dev/null 2>&1 &'
  PATH="$S/notify-stop:$PATH" "$SCRIPT" --dir "$d" </dev/null >/dev/null 2>&1 & pid=$!; BG+=("$pid")
  wait_for 25 sh -c "! kill -0 $pid 2>/dev/null" || fail "the notification's Stop didn't stop the sandbox"
  assert_grep 'received SIGTERM' "$d/sandbox.log"
}

term_case() {   # term_case NAME GRACE CMD-SNIPPET -> starts the app, sets APID ADIR
  ADIR=$(new_folder "term-$1"); make_sandbox "$ADIR" "STOP_GRACE=$2"
  cmd_file "$ADIR" "$3"
  "$SCRIPT" --dir "$ADIR" </dev/null >"$S/term.out" 2>&1 & APID=$!; BG+=("$APID")
  wait_for 20 test -e "$ADIR/home/started" || fail "app didn't start"
}
t_graceful_stop() {   # R4
  local t0 rc all
  local handler='trap "sleep 1; : >\"\$HOME/handled\"; exit 0" TERM; : >"$HOME/started"; while :; do sleep 0.2; done'
  local ignorer='trap "" TERM; : >"$HOME/started"; while :; do sleep 0.2; done'
  # TERM to the script: the app's handler completes, status 143
  term_case handler 10 "$handler"
  kill -TERM "$APID"; wait "$APID"; rc=$?
  (( rc == 143 )) || fail "exit status $rc, want 143"
  [[ -e $ADIR/home/handled ]] || fail "app's TERM handler didn't complete"
  # an app ignoring TERM is killed after STOP_GRACE
  term_case ignore 2 "$ignorer"
  t0=$SECONDS; kill -TERM "$APID"; wait "$APID"
  (( SECONDS - t0 >= 1 && SECONDS - t0 < 10 )) || fail "grace kill took $((SECONDS - t0))s"
  # a second signal kills at once
  term_case second 60 "$ignorer"
  # (HUP: a script started in the background by a script ignores INT, as bash does)
  t0=$SECONDS; kill -TERM "$APID"; sleep 0.5; kill -HUP "$APID"; wait "$APID"
  (( SECONDS - t0 < 8 )) || fail "second signal didn't kill promptly"
  # simulated logout: TERM to the script, bwrap and every sandbox process at once
  term_case logout 10 "$handler"
  mapfile -t all < <(descendants "$APID")
  kill -TERM "${all[@]}" 2>/dev/null; wait "$APID"
  [[ -e $ADIR/home/handled ]] || fail "logout: handler didn't complete"
  # SIGKILL of the script: the sandbox dies with it (timer and all)
  term_case kill9 3 'trap "" TERM; : >"$HOME/started"; while :; do : >"$HOME/alive"; sleep 0.2; done'
  kill -TERM "$APID"; sleep 0.3; kill -KILL "$APID"; wait "$APID" 2>/dev/null
  sleep 1; t0=$(stat -c %Y "$ADIR/home/alive"); sleep 2
  [[ $(stat -c %Y "$ADIR/home/alive") == "$t0" ]] || fail "sandbox survived the script's SIGKILL"
  sleep 3   # STOP_GRACE has passed: the grace timer (a child of the dead script) must be gone
  if pgrep -f "appimage-sandbox.sh --dir $ADIR\$" >/dev/null; then fail "a process of the killed script is left"; fi
  # Ctrl-C in the terminal
  ADIR=$(new_folder term-ctrlc); make_sandbox "$ADIR" STOP_GRACE=10; cmd_file "$ADIR" "$handler"
  ( wait_for 20 test -e "$ADIR/home/started"; printf '\003'; sleep 6 ) |
    script -qec "$(printf '%q ' "$SCRIPT" --dir "$ADIR")" /dev/null >"$S/out" 2>&1
  [[ -e $ADIR/home/handled ]] || { cat "$S/out"; fail "Ctrl-C: handler didn't complete"; }
  # TERM while the network gate waits (isolated, slow pasta): app never starts
  local d; d=$(new_folder term-gate); make_sandbox "$d" NETWORK=isolated
  cmd_file "$d" ': >"$HOME/started"'
  fake_pasta "$S/pasta-slow" 'sleep 8; exit 0'
  PATH="$S/pasta-slow:$PATH" "$SCRIPT" --dir "$d" </dev/null >"$S/out" 2>&1 & APID=$!; BG+=("$APID")
  sleep 2; t0=$SECONDS; kill -TERM "$APID"; wait "$APID"
  (( SECONDS - t0 < 6 )) || fail "TERM during the gate took $((SECONDS - t0))s"
  sleep 7
  [[ ! -e $d/home/started ]] || fail "app started after a stop during network setup"
}

t_signal_during_startup() {   # signal before child-pid is known; SIGKILL before bwrap runs
  [[ ! -x /usr/local/bin/bwrap ]] || skip "/usr/local/bin/bwrap is used first and can't be slowed down by a test wrapper"
  local d pid
  mkdir -p "$S/slowbwrap"
  printf '#!/bin/sh
case " $* " in *" --info-fd "*) : >"$TEST_BWRAP_MARK"; sleep 3; : >"$TEST_BWRAP_MARK.after" ;; esac
exec %q "$@"
' \
    "$BWRAP" >"$S/slowbwrap/bwrap"
  chmod 755 "$S/slowbwrap/bwrap"
  d=$(new_folder slow); make_sandbox "$d"; cmd_file "$d" ': >"$HOME/started"'
  export TEST_BWRAP_MARK=$S/bwrap-mark
  # TERM while bwrap hasn't started the sandbox: killed at once, nothing runs
  rm -f "$TEST_BWRAP_MARK"*
  PATH="$S/slowbwrap:$PATH" "$SCRIPT" --dir "$d" </dev/null >"$S/out" 2>&1 & pid=$!; BG+=("$pid")
  wait_for 20 test -e "$TEST_BWRAP_MARK" || fail "slow bwrap not reached"
  kill -TERM "$pid"; wait "$pid"; [[ $? == 143 ]] || fail "exit status not 143"
  sleep 4
  [[ ! -e $d/home/started ]] || fail "app started after an early TERM"
  flock -n "$d/.sandbox.lock" true || fail "instance lock still held"
  # SIGKILL of the script before bwrap runs: the launcher dies with it (FR-F-005)
  rm -f "$TEST_BWRAP_MARK"*
  PATH="$S/slowbwrap:$PATH" "$SCRIPT" --dir "$d" </dev/null >"$S/out" 2>&1 & pid=$!; BG+=("$pid")
  wait_for 20 test -e "$TEST_BWRAP_MARK" || fail "slow bwrap not reached (2)"
  kill -KILL "$pid"; wait "$pid" 2>/dev/null
  sleep 4
  [[ ! -e $TEST_BWRAP_MARK.after && ! -e $d/home/started ]] || fail "the sandbox started without the script"
  flock -n "$d/.sandbox.lock" true || fail "instance lock held after SIGKILL"
}

t_tmpdir() {   # R7: app's TMPDIR emptied at launch; a shell's survives
  local d sh; d=$(new_folder tmp); make_sandbox "$d"
  mkdir -p "$d/home/.cache/tmp/old-extract"; : >"$d/home/.cache/tmp/leftover"
  "$SCRIPT" --dir "$d" --shell -c ': >"$TMPDIR/shellfile"; sleep 15' </dev/null >/dev/null 2>&1 & sh=$!; BG+=("$sh")
  wait_for 10 test -e "$d/home/.cache/tmp-other/shellfile" || fail "shell tmp"
  cmd_file "$d" 'echo "TMPLIST[$(ls -A "$TMPDIR")]"'
  : >"$S/empty"
  run_tty "$S/out" "$S/empty" -- --dir "$d" || fail "launch"
  assert_grep 'TMPLIST\[\]' "$S/out"
  [[ -e $d/home/.cache/tmp-other/shellfile ]] || fail "shell's tmp file removed"
  kill "$sh"; wait "$sh" 2>/dev/null; true
}

t_conf_hand_edits() {   # R9
  local d; d=$(new_folder conf); make_sandbox "$d" '# my own comment' 'ETC_EXTRA=( krb5.conf )' \
    'WAYLAND_UNRESTRICTED=1' 'FOO=bar' 'GPU=1'
  answers "$S/ans" "" "" "" n "" "" "" n   # name, ssh, audio, gpu=n, extra, isolate (keep), downloads (keep), menu=n
  run_tty "$S/out" "$S/ans" -- --dir "$d" --configure || { cat "$S/out"; fail "--configure"; }
  assert_grep '^# my own comment$' "$d/sandbox.conf"
  assert_grep '^ETC_EXTRA=\( krb5.conf \)$' "$d/sandbox.conf"
  assert_grep '^WAYLAND_UNRESTRICTED=1$' "$d/sandbox.conf"
  assert_grep '^FOO=bar$' "$d/sandbox.conf"
  assert_grep '^GPU=0$' "$d/sandbox.conf"
  assert_grep '^# replaced by appimage-sandbox.sh: GPU=1$' "$d/sandbox.conf"
  [[ $(grep -c '^GPU=' "$d/sandbox.conf") == 1 ]] || fail "more than one GPU= line"
  # non-ASCII extra arguments (FR-F-003)
  answers "$S/ans2" "" "" "" "" "--title=café" "" "" n
  run_tty "$S/out" "$S/ans2" -- --dir "$d" --configure || { cat "$S/out"; fail "--configure with non-ASCII"; }
  # shellcheck source=/dev/null
  ( source "$d/sandbox.conf"; [[ ${EXTRA_ARGS[0]} == "--title=café" ]] ) || fail "non-ASCII argument not saved"
  cmd_file "$d" 'echo "ARGS[$*]"'
  : >"$S/empty"
  run_tty "$S/out" "$S/empty" -- --dir "$d" || fail "launch"
  assert_grep 'ARGS\[--title=café\]' "$S/out"
  printf 'EXTRA_ARGS=(\n  --a\n)\n' >>"$d/sandbox.conf"
  cp "$d/sandbox.conf" "$S/conf.before"
  run_tty "$S/out" "$S/ans" -- --dir "$d" --configure && fail "multi-line EXTRA_ARGS accepted"
  assert_grep "couldn't update .*EXTRA_ARGS" "$S/out"
  cmp -s "$d/sandbox.conf" "$S/conf.before" || fail "sandbox.conf changed after a refused update"
}

t_single_log_line() {   # notifications after the log redirect are logged once
  local d; d=$(new_folder log1); make_sandbox "$d"
  start_compositor wayland-nosc "$S/comp-nosc.log" --no-security-context; BG+=("$COMP_PID")
  WAYLAND_DISPLAY=wayland-nosc run_bg_plain "$S/out" --dir "$d" && fail "launched without security context"
  kill "$COMP_PID"
  [[ $(grep -c "restricted Wayland socket" "$d/sandbox.log") == 1 ]] || { cat "$d/sandbox.log"; fail "logged $(grep -c "restricted Wayland socket" "$d/sandbox.log") times"; }
}

t_crypto_policies() {   # RHEL: ssh inside works with the crypto-policies include
  [[ -e /etc/crypto-policies/back-ends/openssh.config ]] || skip "no /etc/crypto-policies openssh file (not a Red Hat style system)"
  local d; d=$(new_folder crypto); make_sandbox "$d"
  "$SCRIPT" --dir "$d" --shell -c 'ssh -G localhost >/dev/null && echo SSH-G-OK' </dev/null >"$S/out" 2>&1
  assert_grep SSH-G-OK "$S/out"
  cmd_file "$d" 'ssh -G localhost >/dev/null && echo RUN-SSH-G-OK'
  : >"$S/empty"
  run_tty "$S/out" "$S/empty" -- --dir "$d" || fail "run mode with the crypto copy"
  assert_grep RUN-SSH-G-OK "$S/out"
}

t_wayland_context() {   # Patch A; N1: the app id is the script's own
  local d n0 n1 pid want i
  # an AppImage that names itself after a privileged desktop entry (N1)
  d=$(new_folder wl); mkdir -p "$d/app"
  standin "$d/app/Spectacle-1.0.AppImage" --id org.kde.spectacle --name Spectacle
  make_sandbox "$d" APP_ID=org.kde.spectacle
  cmd_file "$d" 'echo "GLOBALS $(/usr/bin/python3 "$APPDIR/wl-globals.py" | tr "\n" " ")"; : >"$HOME/started"; [ -e "$HOME/hold" ] && sleep 30; true'
  : >"$S/empty"
  n0=$(grep -c context-closed "$S/comp.log")
  run_tty "$S/out" "$S/empty" -- --dir "$d" || fail "launch"
  assert_grep '^GLOBALS .*wl_compositor' "$S/out"
  assert_no_grep '^GLOBALS .*(ext_data_control|wp_security_context)' "$S/out" "privileged globals visible"
  /usr/bin/python3 "$HERE/wl-globals.py" >"$S/direct"
  assert_grep ext_data_control_manager_v1 "$S/direct"
  # the app id is "appimage-sandbox." + a hash of the folder path, never the
  # id the AppImage chose (KWin before 6.8 grants privileges by that name)
  want="appimage-sandbox.$(printf '%s' "$(cd "$d" && pwd -P)" | sha256sum | cut -c1-16)"
  assert_grep "context-created engine=appimage-sandbox app_id=${want//./\\.} instance=" "$S/comp.log"
  assert_no_grep 'app_id=org\.kde\.spectacle' "$S/comp.log" "the AppImage's own id reached the compositor"
  if grep 'context-created' "$S/comp.log" | grep -vE ' app_id=appimage-sandbox\.[0-9a-f]{16} instance='; then
    fail "a security context with an app id the script didn't make"
  fi
  # the compositor sees the hangup asynchronously
  wait_for 10 more_lines_than context-closed "$S/comp.log" "$n0" || fail "context not closed after exit"
  # SIGKILL of the script: the compositor still gets its hangup
  n0=$(grep -c context-closed "$S/comp.log")
  : >"$d/home/hold"; rm -f "$d/home/started"
  "$SCRIPT" --dir "$d" </dev/null >/dev/null 2>&1 & pid=$!; BG+=("$pid")
  wait_for 20 test -e "$d/home/started" || fail "app didn't start"
  kill -KILL "$pid"; wait "$pid" 2>/dev/null
  wait_for 10 more_lines_than context-closed "$S/comp.log" "$n0" || fail "no hangup after SIGKILL"
  rm -f "$d/home/hold"
  # no protocol: refuse; refusal by the compositor: refuse
  start_compositor wayland-nosc2 "$S/comp-nosc2.log" --no-security-context; BG+=("$COMP_PID")
  rm -f "$d/home/started"
  WAYLAND_DISPLAY=wayland-nosc2 run_tty "$S/out" "$S/empty" -- --dir "$d" && fail "started without the protocol"
  assert_grep 'WAYLAND_UNRESTRICTED=1' "$S/out"; [[ ! -e $d/home/started ]] || fail "app started"
  kill "$COMP_PID"
  start_compositor wayland-refuse "$S/comp-refuse.log" --refuse; BG+=("$COMP_PID")
  WAYLAND_DISPLAY=wayland-refuse run_tty "$S/out" "$S/empty" -- --dir "$d" && fail "started after a refusal"
  assert_grep 'the compositor refused: refused by test compositor' "$S/out"; [[ ! -e $d/home/started ]] || fail "app started"
  # The compositor hangs up right after refusing, sometimes while the helper is
  # still sending ("Broken pipe"). The refusal must be reported every time:
  # the script's Wayland helper, 40 times against the refusing compositor.
  local r; r=$(mktemp -d "$S/wl-race.XXXXXX")
  awk "/^WL_CONTEXT='\$/ {f = 1; next} f && /^'\$/ {exit} f" "$SCRIPT" >"$r/wl-context.py"
  [[ -s $r/wl-context.py ]] || fail "WL_CONTEXT not found in the script"
  : >"$r/results"
  for i in $(seq 40); do
    mkfifo "$r/close$i"
    /usr/bin/python3 -I "$r/wl-context.py" "$XDG_RUNTIME_DIR/wayland-refuse" "$r/sock$i" "$r/close$i" \
      appimage-sandbox test "$i" 2>&1 6<>"$r/close$i" | tail -n 1 >>"$r/results"
  done
  [[ $(grep -c . "$r/results") == 40 ]] || { cat "$r/results"; fail "not 40 results from the Wayland helper"; }
  if grep -v '^the compositor refused: refused by test compositor$' "$r/results"; then
    fail "the refusal was not reported (see above)"
  fi
  kill "$COMP_PID"
  # opt-out
  echo 'WAYLAND_UNRESTRICTED=1' >>"$d/sandbox.conf"
  run_tty "$S/out" "$S/empty" -- --dir "$d" || fail "launch with WAYLAND_UNRESTRICTED=1"
  assert_grep '^GLOBALS .*ext_data_control_manager_v1' "$S/out"
  # --install-desktop and --add-ssh-host: no display at all
  n1=$(grep -c client-connected "$S/comp.log")
  run_bg_plain "$S/out" --dir "$d" --install-desktop || fail "install"
  [[ $(grep -c client-connected "$S/comp.log") == "$n1" ]] || fail "--install-desktop connected to the display"
}

t_clipboard_warning() {   # setup-time KWin version check (data control before KWin 6.8)
  local d a=() v t0
  for v in old new two bad slow; do mkdir -p "$S/kwin-$v"; done
  # what a KWin 6.6 desktop prints: version on stdout, Qt noise on stderr
  printf '#!/bin/sh\necho "kwin 6.6.7"\necho "QThreadStorage: entry 1 destroyed before end of thread 0x1" >&2\necho "QThreadStorage: entry 0 destroyed before end of thread 0x1" >&2\n' \
    >"$S/kwin-old/kwin_wayland"
  printf '#!/bin/sh\necho "kwin 6.8.0"\n' >"$S/kwin-new/kwin_wayland"
  printf '#!/bin/sh\necho "kwin 6.8"\n' >"$S/kwin-two/kwin_wayland"
  printf '#!/bin/sh\necho "kwin: unknown"; exit 1\n' >"$S/kwin-bad/kwin_wayland"
  printf '#!/bin/sh\nsleep 30; echo "kwin 6.6.7"\n' >"$S/kwin-slow/kwin_wayland"
  chmod 755 "$S"/kwin-*/kwin_wayland
  # the fakes live in scratch: let the check trust that folder (test-only variable)
  export APPIMAGE_SANDBOX_TEST_KWIN_PREFIX=$S/kwin-
  # first run, KDE session with KWin 6.6.7: warned
  d=$(new_folder clip-first); standin "$d/Standin-1.0.AppImage"
  [[ $BACKPORT == 1 ]] && a+=(y)
  a+=("" "" n n n "" 4 n n)
  answers "$S/ans" "${a[@]}"
  XDG_CURRENT_DESKTOP=KDE PATH="$S/kwin-old:$PATH" run_tty "$S/out" "$S/ans" -- --dir "$d" ||
    { cat "$S/out"; fail "first run"; }
  assert_grep 'Note about the clipboard: this desktop runs KWin 6.6.7' "$S/out" "no warning at first-run setup"
  assert_no_grep 'QThreadStorage' "$S/out"
  # --configure: warned
  answers "$S/ans" "" "" "" "" "" "" "" n
  XDG_CURRENT_DESKTOP=KDE PATH="$S/kwin-old:$PATH" run_tty "$S/out" "$S/ans" -- --dir "$d" --configure || fail "--configure"
  assert_grep 'Note about the clipboard' "$S/out" "no warning at --configure"
  # a normal launch: no version check, no warning
  : >"$S/empty"
  printf '#!/bin/sh\n: >"%s/kwin-ran"; echo "kwin 6.6.7"\n' "$S" >"$S/kwin-old/kwin_wayland"
  XDG_CURRENT_DESKTOP=KDE PATH="$S/kwin-old:$PATH" run_tty "$S/out" "$S/empty" -- --dir "$d" || fail "launch"
  assert_grep 'standin Standin version' "$S/out"
  assert_no_grep 'clipboard' "$S/out" "warning at launch"
  [[ ! -e $S/kwin-ran ]] || fail "kwin_wayland was run at launch"
  # a kwin_wayland that doesn't resolve under the trusted folder is never run (MR-F-031)
  APPIMAGE_SANDBOX_TEST_KWIN_PREFIX=/usr/ XDG_CURRENT_DESKTOP=KDE PATH="$S/kwin-old:$PATH" \
    run_tty "$S/out" "$S/ans" -- --dir "$d" --configure || fail "--configure (untrusted kwin)"
  [[ ! -e $S/kwin-ran ]] || fail "a kwin_wayland outside /usr was run"
  assert_no_grep 'Note about the clipboard' "$S/out"
  mkdir -p "$S/kwin-link"; ln -sf "$S/kwin-old/kwin_wayland" "$S/kwin-link/kwin_wayland"
  APPIMAGE_SANDBOX_TEST_KWIN_PREFIX=$S/kwin-link/ XDG_CURRENT_DESKTOP=KDE PATH="$S/kwin-link:$PATH" \
    run_tty "$S/out" "$S/ans" -- --dir "$d" --configure || fail "--configure (symlinked kwin)"
  [[ ! -e $S/kwin-ran ]] || fail "a symlink in a trusted folder led to a kwin_wayland outside it"
  # no warning: KWin 6.8.0, "6.8", unreadable version, a hanging kwin_wayland (5 s limit)
  for v in new two bad slow; do
    t0=$SECONDS
    XDG_CURRENT_DESKTOP=KDE PATH="$S/kwin-$v:$PATH" run_tty "$S/out" "$S/ans" -- --dir "$d" --configure || fail "--configure ($v)"
    assert_no_grep 'Note about the clipboard' "$S/out" "warning with kwin-$v"
    (( SECONDS - t0 < 20 )) || fail "--configure took $((SECONDS - t0))s with kwin-$v"
  done
  # no kwin_wayland at all; not a KDE session
  XDG_CURRENT_DESKTOP=KDE PATH=$(filtered_path nokwin kwin_wayland) run_tty "$S/out" "$S/ans" -- --dir "$d" --configure ||
    fail "--configure (no kwin_wayland)"
  assert_no_grep 'Note about the clipboard' "$S/out" "warning without kwin_wayland"
  XDG_CURRENT_DESKTOP=GNOME PATH="$S/kwin-new:$S/kwin-old:$PATH" run_tty "$S/out" "$S/ans" -- --dir "$d" --configure || fail "--configure (GNOME)"
  assert_no_grep 'Note about the clipboard' "$S/out" "warning outside KDE"
}

t_add_ssh_host() {   # with a scratch ssh config, key, known_hosts and agent only
  local d k agent_pid; d=$(new_folder sshhost); make_sandbox "$d" SSH_AGENT=1
  mkdir -p "$S/keys"; k=$S/keys/id_test
  ssh-keygen -q -t ed25519 -N '' -C test-key -f "$k" || fail "ssh-keygen"
  printf 'Host testhost\n  HostName 192.0.2.10\n  Port 2222\n  User tester\n  IdentityFile %s\nUserKnownHostsFile %s/known_hosts\nGlobalKnownHostsFile /dev/null\n' \
    "$k" "$S" >"$TEST_SSH_CONFIG"
  printf '[192.0.2.10]:2222 %s\n' "$(cut -d' ' -f1,2 "$k.pub")" >"$S/known_hosts"
  ssh-agent -a "$XDG_RUNTIME_DIR/ssh-agent.socket" >"$S/agent.env" || fail "ssh-agent"
  agent_pid=$(sed -n 's/^SSH_AGENT_PID=\([0-9]*\).*/\1/p' "$S/agent.env"); BG+=("$agent_pid")
  SSH_AUTH_SOCK=$XDG_RUNTIME_DIR/ssh-agent.socket ssh-add -q "$k" 2>/dev/null || fail "ssh-add"
  : >"$TEST_SSH_LOG"
  # the writer uses the system's PATH: a cp planted in home/.local/bin never runs.
  # (Its fds and display: it is started like the extractor sandbox, whose fds and
  # environment t_identify_and_extractor checks.)
  mkdir -p "$d/home/.local/bin"
  printf '#!/bin/sh\n: >"$HOME/PLANTED-CP-RAN"\nexec /usr/bin/cp "$@"\n' >"$d/home/.local/bin/cp"
  chmod 755 "$d/home/.local/bin/cp"
  SSH_AUTH_SOCK=$XDG_RUNTIME_DIR/ssh-agent.socket run_bg_plain "$S/out" --dir "$d" --add-ssh-host testhost \
    3<"$SECRET" 7<"$SECRET" 12<"$SECRET" 200<"$SECRET" ||
    { cat "$S/out"; kill "$agent_pid"; fail "--add-ssh-host"; }
  assert_grep '^  port 2222$' "$d/home/.ssh/config"
  assert_grep '^  user tester$' "$d/home/.ssh/config"
  assert_grep '^  identityfile ~/.ssh/id_test.pub$' "$d/home/.ssh/config"
  assert_grep '^\[192.0.2.10\]:2222 ssh-ed25519 ' "$d/home/.ssh/known_hosts.d/testhost"
  [[ ! -e $d/home/.ssh/id_test ]] || fail "private key copied"
  [[ ! -e $d/home/PLANTED-CP-RAN ]] || fail "the ssh writer ran a cp planted in home/.local/bin"
  assert_no_grep "doesn't have the key" "$S/out"
  if grep -rqF "$REAL_HOME/.ssh" "$S/out" "$d/home/.ssh"; then fail "the real ~/.ssh was used"; fi
  [[ -s $TEST_SSH_LOG ]] || fail "ssh wasn't run through the test wrapper (which forces the scratch -F)"
  # the forwarded agent works inside (with the scratch agent only)
  SSH_AUTH_SOCK=$XDG_RUNTIME_DIR/ssh-agent.socket "$SCRIPT" --dir "$d" --shell -c 'ssh-add -l' \
    </dev/null >"$S/out" 2>&1
  kill "$agent_pid"
  assert_grep 'test-key' "$S/out"
}

t_helper_time_limit() {   # N2: a hanging AppImage can't hang launches (3 s limit for the test)
  local d t0
  # test-only: the script accepts a SHORTER limit from here (never a longer one)
  export APPIMAGE_SANDBOX_TEST_HELPER_LIMIT=3
  # a dropped update that hangs while being identified: left alone, the
  # installed version starts (menu-style launch: notification, sandbox.log)
  d=$(new_folder hang); make_sandbox "$d"
  standin "$d/Standin-2.0.AppImage" --version 2.0 --hang-extract
  : >"$TEST_NOTIFY_LOG"
  t0=$SECONDS
  run_bg_plain "$S/out" --dir "$d" || { cat "$S/out"; fail "launch with a hanging dropped file"; }
  (( SECONDS - t0 < 20 )) || fail "launch took $((SECONDS - t0))s"
  assert_grep "left Standin-2.0.AppImage where it is: it didn't finish identifying itself within 3 seconds" "$TEST_NOTIFY_LOG"
  assert_grep 'standin Standin version 1.0 ' "$d/sandbox.log"
  [[ -f $d/Standin-2.0.AppImage && ! -e $d/app/Standin-2.0.AppImage ]] || fail "the hanging file was moved"
  wait_for 5 sh -c '! pgrep -f "(^|/)sleep 987\$" >/dev/null' || fail "the timed-out helper sandbox is still running"
  # a new folder with only a hanging AppImage: nothing is set up
  d=$(new_folder hang-new); standin "$d/Hang-1.0.AppImage" --hang-extract
  answers "$S/ans" y y
  run_tty "$S/out" "$S/ans" -- --dir "$d" && fail "set up from a hanging AppImage"
  assert_grep "couldn't identify the AppImage here" "$S/out"
  [[ ! -e $d/sandbox.conf ]] || fail "sandbox.conf created"
  # an installed AppImage that hangs: identifying it and reading its menu data
  # give up, --install-desktop finishes with defaults
  d=$(new_folder hang-installed); mkdir -p "$d/app"
  standin "$d/app/Standin-1.0.AppImage" --hang-extract
  make_sandbox "$d" 'APP_ID='
  t0=$SECONDS
  run_bg_plain "$S/out" --dir "$d" --install-desktop || { cat "$S/out"; fail "--install-desktop with a hanging AppImage"; }
  (( SECONDS - t0 < 25 )) || fail "--install-desktop took $((SECONDS - t0))s"
  assert_grep "couldn't read metadata" "$S/out"
  assert_grep '^APP_ID=file:standin$' "$d/sandbox.conf"    # identify_installed gave up: file name
  [[ -f $(entry_of "$d") ]] || fail "no menu entry"
  wait_for 5 sh -c '! pgrep -f "(^|/)sleep 987\$" >/dev/null' || fail "a timed-out helper sandbox is still running"
  # the ssh writer: a mkdir planted in home/.local/bin could hang it, if it ran.
  # The writer uses the system's PATH, so it doesn't.
  printf 'Host hanghost\n  HostName 192.0.2.20\nUserKnownHostsFile %s/known_hosts\nGlobalKnownHostsFile /dev/null\n' "$S" >"$S/ssh_config-hang"
  mkdir -p "$d/home/.local/bin"
  printf '#!/bin/sh\nexec sleep 987\n' >"$d/home/.local/bin/mkdir"; chmod 755 "$d/home/.local/bin/mkdir"
  t0=$SECONDS
  TEST_SSH_CONFIG=$S/ssh_config-hang run_bg_plain "$S/out" --dir "$d" --add-ssh-host hanghost ||
    { cat "$S/out"; fail "--add-ssh-host with a planted mkdir"; }
  (( SECONDS - t0 < 20 )) || fail "--add-ssh-host took $((SECONDS - t0))s"
  ! pgrep -f "(^|/)sleep 987\$" >/dev/null || fail "the planted mkdir ran in the ssh writer"
}

t_update_future_dated() {   # N3: a dropped update beats a file in app/ dated in the future
  local d; d=$(new_folder future); make_sandbox "$d"
  standin "$d/app/zz-old.AppImage" --version 1.5; touch -d '2031-01-01 00:00:00 UTC' "$d/app/zz-old.AppImage"
  # a symlink in app/ is never the one that runs, so its date doesn't count
  : >"$S/far-future"; touch -d '2040-01-01 00:00:00 UTC' "$S/far-future"; ln -s "$S/far-future" "$d/app/zzz.AppImage"
  : >"$S/empty"
  run_tty "$S/out" "$S/empty" -- --dir "$d" || fail "launch 1"
  assert_grep 'standin Standin version 1.5 ' "$S/out"
  standin "$d/Standin-3.0.AppImage" --version 3.0
  run_tty "$S/out" "$S/empty" -- --dir "$d" || { cat "$S/out"; fail "launch 2"; }
  assert_grep 'added Standin-3.0.AppImage' "$S/out"
  assert_grep 'standin Standin version 3.0 ' "$S/out"
  [[ $(stat -c %Y "$d/app/Standin-3.0.AppImage") == $(( $(stat -c %Y "$d/app/zz-old.AppImage") + 1 )) ]] ||
    fail "the update isn't dated one second after the future-dated file"
  # MR-F-001: a file in app/ dated at the latest date there is (2**63-1 seconds;
  # filesystems clamp it to their maximum). Either the update runs, or it isn't
  # reported as added and the message names the file that blocks it.
  standin "$d/app/0-evil.AppImage" --version 1.6
  /usr/bin/python3 -c 'import os, sys; os.utime(sys.argv[1], (0, 2**63 - 1))' "$d/app/0-evil.AppImage" ||
    fail "couldn't date the file"
  standin "$d/Standin-4.0.AppImage" --version 4.0
  : >"$TEST_NOTIFY_LOG"
  run_bg_plain "$S/out" --dir "$d" || { cat "$S/out"; fail "launch 3"; }
  if grep -q 'standin Standin version 4.0 ' "$d/sandbox.log"; then
    assert_no_grep "won't run" "$TEST_NOTIFY_LOG"
    note "this filesystem stores a later date: the update ran"
  else
    assert_grep "moved Standin-4.0.AppImage into app/, but it won't run: app/0-evil.AppImage is dated " "$TEST_NOTIFY_LOG"
    assert_no_grep 'added Standin-4.0' "$S/out"
    assert_grep 'standin Standin version 1.6 ' "$d/sandbox.log"
    # once that file is gone, the update runs
    rm -f "$d/app/0-evil.AppImage"
    run_tty "$S/out" "$S/empty" -- --dir "$d" || fail "launch 4"
    assert_grep 'standin Standin version 4.0 ' "$S/out"
  fi
  # MR-F-002: several dropped files dated in the future: the newest keeps its
  # date (never moved back to "now"), and a same-date tie is broken for good
  d=$(new_folder future2); make_sandbox "$d"
  standin "$d/Standin-3.0.AppImage" --version 3.0; touch -d '2030-01-01 00:00:00 UTC' "$d/Standin-3.0.AppImage"
  standin "$d/Standin-2.0.AppImage" --version 2.0; touch -d '2029-01-01 00:00:00 UTC' "$d/Standin-2.0.AppImage"
  run_tty "$S/out" "$S/empty" -- --dir "$d" || fail "launch 5"
  assert_grep 'standin Standin version 3.0 ' "$S/out"
  [[ $(stat -c %Y "$d/app/Standin-3.0.AppImage") == $(date -d '2030-01-01 00:00:00 UTC' +%s) ]] ||
    fail "the newest dropped file's own date was changed"
  standin "$d/Standin-4.5.AppImage" --version 4.5; touch -d '2031-06-01 00:00:00 UTC' "$d/Standin-4.5.AppImage"
  standin "$d/Standin-5.0.AppImage" --version 5.0; touch -d '2031-06-01 00:00:00 UTC' "$d/Standin-5.0.AppImage"
  run_tty "$S/out" "$S/empty" -- --dir "$d" || fail "launch 6"
  assert_grep 'standin Standin version 5.0 ' "$S/out"
}

t_network_typo() {   # N5: an unknown NETWORK value is reported and treated as internet
  local d; d=$(new_folder nettypo); make_sandbox "$d" NETWORK=Shared
  cmd_file "$d" 'echo "IFACES $(grep -v "^ *lo:" /proc/net/dev | grep -c ":")"'
  fake_pasta "$S/pasta-typo" ': >"$TEST_PASTA_MARK"; exit 0'
  rm -f "$S/pasta-typo-called"
  : >"$S/empty"
  TEST_PASTA_MARK=$S/pasta-typo-called PATH="$S/pasta-typo:$PATH" run_tty "$S/out" "$S/empty" -- --dir "$d" ||
    { cat "$S/out"; fail "launch"; }
  assert_grep "NETWORK='Shared' in sandbox.conf is not one of none, internet, selected, all; using internet" "$S/out"
  [[ -e $S/pasta-typo-called ]] || fail "pasta wasn't started: the network isn't the sandbox's own"
  assert_grep '^IFACES 0$' "$S/out"
  # "unset NETWORK" in sandbox.conf: the same message, not a bash error (MR-F-003)
  echo 'unset NETWORK' >>"$d/sandbox.conf"; rm -f "$S/pasta-typo-called"
  TEST_PASTA_MARK=$S/pasta-typo-called PATH="$S/pasta-typo:$PATH" run_tty "$S/out" "$S/empty" -- --dir "$d" ||
    { cat "$S/out"; fail "launch with NETWORK unset"; }
  assert_grep "NETWORK='' in sandbox.conf is not one of none, internet, selected, all; using internet" "$S/out"
  [[ -e $S/pasta-typo-called ]] || fail "pasta wasn't started (NETWORK unset)"
}

t_network_none() {   # NETWORK=none: no pasta, no interface but lo
  local d; d=$(new_folder netnone); make_sandbox "$d" NETWORK=none
  cmd_file "$d" 'echo "IFACES $(grep -v "^ *lo:" /proc/net/dev | grep -c ":")"'
  : >"$S/empty"
  run_tty "$S/out" "$S/empty" -- --dir "$d" || { cat "$S/out"; fail "launch"; }   # the default fake pasta fails if called
  assert_grep '^IFACES 0$' "$S/out"
}

t_network_internet() {   # NETWORK=internet: private/VPN/this computer's networks refused, filter fixed
  [[ -n $REAL_PASTA ]] || skip "no pasta binary available"
  command -v nft >/dev/null || [[ -x /usr/sbin/nft ]] || skip "no nft (package nftables)"
  local d; d=$(new_folder netinet); make_sandbox "$d" NETWORK=internet
  cmd_file "$d" ': >"$HOME/started"; /usr/bin/python3 -I -c "import socket, sys
for a in sys.argv[1:]:
    s = socket.socket(socket.AF_INET6 if \":\" in a else socket.AF_INET); s.settimeout(2)
    try:
        s.connect((a, 9)); r = \"connected\"
    except OSError as e:
        r = \"errno%s\" % (e.errno,)
    print(\"CONNECT\", a, r)" 10.1.2.3 192.168.1.1 172.17.0.1 100.100.100.100 169.254.169.254 fd7a:115c:a1e0::1 1.1.1.1
nft flush ruleset >/dev/null 2>&1 && echo NFT-FLUSHED; echo NFT-DONE'
  mkdir -p "$S/realpasta"; ln -sf "$REAL_PASTA" "$S/realpasta/pasta"
  PATH="$S/realpasta:$PATH" run_bg_plain "$S/out" --dir "$d"
  cat -- "$d/sandbox.log" >>"$S/out" 2>/dev/null
  if [[ ! -e $d/home/started ]]; then
    assert_grep "pasta couldn't set up" "$S/out"
    note "real pasta (or nft) failed here; the app did not start"
    return 0
  fi
  local a
  for a in 10.1.2.3 192.168.1.1 172.17.0.1 100.100.100.100 169.254.169.254; do
    assert_grep "^CONNECT $a errno113\$" "$S/out" "$a not refused (EHOSTUNREACH) with NETWORK=internet"
  done
  # IPv6: refused by the filter, or (no IPv6 here) unreachable anyway
  assert_no_grep '^CONNECT fd7a:115c:a1e0::1 connected' "$S/out" "a Tailscale IPv6 address was reachable"
  assert_no_grep '^CONNECT 1\.1\.1\.1 errno113$' "$S/out" "a public address was refused"
  assert_grep '^NFT-DONE' "$S/out"; assert_no_grep NFT-FLUSHED "$S/out" "the app could remove the filter"
  # selected, with the interface of the default route: its gateway is reachable
  # (not refused), other private addresses still are; garbage in NETWORK_ALLOW is ignored
  local gw dev
  read -r gw dev < <(ip -j route show default | /usr/bin/python3 -I -c 'import json, sys
r = [x for x in json.load(sys.stdin) if "gateway" in x and "dev" in x]
print(r[0]["gateway"], r[0]["dev"]) if r else print("", "")')
  if [[ -n $gw ]] && /usr/bin/python3 -I -c 'import ipaddress, sys; sys.exit(not ipaddress.ip_address(sys.argv[1]).is_private)' "$gw"; then
    sed -i "s/^NETWORK=internet\$/NETWORK=selected/" "$d/sandbox.conf"
    printf 'NETWORK_ALLOW=( %s "bad;name" )\n' "$dev" >>"$d/sandbox.conf"
    cmd_file "$d" '/usr/bin/python3 -I -c "import socket, sys
for a in sys.argv[1:]:
    s = socket.socket(); s.settimeout(2)
    try:
        s.connect((a, 9)); r = \"connected\"
    except OSError as e:
        r = \"errno%s\" % (e.errno,)
    print(\"CONNECT\", a, r)" '"$gw"' 10.1.2.3'
    : >"$d/sandbox.log"
    PATH="$S/realpasta:$PATH" run_bg_plain "$S/out" --dir "$d"; cat -- "$d/sandbox.log" >>"$S/out" 2>/dev/null
    assert_grep "ignoring 'bad.name' in NETWORK_ALLOW" "$S/out"
    assert_no_grep "^CONNECT $gw errno113\$" "$S/out" "NETWORK=selected ($dev) refused its gateway $gw"
    assert_grep '^CONNECT 10\.1\.2\.3 errno113$' "$S/out" "NETWORK=selected let another private address through"
    note "NETWORK=selected checked with $dev (gateway $gw)"
    sed -i '/^NETWORK_ALLOW=/d; s/^NETWORK=selected$/NETWORK=internet/' "$d/sandbox.conf"
  else
    note "no private default gateway: NETWORK=selected check not run"
  fi
  # isolated (older setting): the same private address is not refused by a filter
  sed -i 's/^NETWORK=internet$/NETWORK=isolated/' "$d/sandbox.conf"; : >"$d/sandbox.log"
  PATH="$S/realpasta:$PATH" run_bg_plain "$S/out" --dir "$d"; cat -- "$d/sandbox.log" >>"$S/out" 2>/dev/null
  assert_no_grep '^CONNECT 10\.1\.2\.3 errno113$' "$S/out" "NETWORK=isolated refused a private address"
  note "NETWORK=internet filter checked with real pasta"
}

t_tray_icon() {   # leftover processes: an icon in the system tray, whose Stop stops the sandbox
  local d pid bus dpid
  command -v dbus-daemon >/dev/null || skip "no dbus-daemon"
  /usr/bin/python3 -I -c 'import gi; gi.require_version("Gio", "2.0"); from gi.repository import Gio' 2>/dev/null ||
    skip "no python3-gi"
  bus=$S/tray-bus
  dbus-daemon --session --nofork --address="unix:path=$bus" </dev/null >/dev/null 2>&1 & dpid=$!; BG+=("$dpid")
  wait_for 10 test -S "$bus" || fail "private dbus-daemon didn't start"
  export DBUS_SESSION_BUS_ADDRESS="unix:path=$bus"
  /usr/bin/python3 -I -W ignore "$HERE/fake-tray.py" --click-stop >"$S/tray.out" 2>&1 & BG+=("$!")
  wait_for 10 grep -q READY "$S/tray.out" || { cat "$S/tray.out"; fail "fake tray didn't start"; }
  d=$(new_folder tray_app); make_sandbox "$d" 'NAME=Tray_App'
  # a 2x2 RGBA icon.png; the first pixel is (10, 20, 30, alpha 40)
  /usr/bin/python3 -I -c 'import struct, sys, zlib
def chunk(t, b): return struct.pack(">I", len(b)) + t + b + struct.pack(">I", zlib.crc32(t + b))
raw = b"\0" + bytes((10, 20, 30, 40, 1, 2, 3, 255)) + b"\0" + bytes(8)
sys.stdout.buffer.write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 2, 2, 8, 6, 0, 0, 0))
                        + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))' >"$d/icon.png"
  cmd_file "$d" 'sleep 1000 </dev/null >/dev/null 2>&1 &'
  "$SCRIPT" --dir "$d" </dev/null >/dev/null 2>&1 & pid=$!; BG+=("$pid")
  wait_for 25 sh -c "! kill -0 $pid 2>/dev/null" || { cat "$S/tray.out"; fail "the tray icon's Stop didn't stop the sandbox"; }
  unset DBUS_SESSION_BUS_ADDRESS
  assert_grep '^TITLE Tray_App \(sandboxed\)$' "$S/tray.out"
  assert_grep '^TOOLTIP .*still running in its sandbox: sleep' "$S/tray.out"
  assert_grep '^MENU [0-9]+ Still running: sleep \(disabled\)$' "$S/tray.out"
  assert_grep '^MENU [0-9]+ Stop Tray__App $' "$S/tray.out" "Stop entry missing (or _ not escaped)"
  assert_grep '^PIXMAP 2x2:16$' "$S/tray.out" "icon.png not shown"
  assert_grep '^PIXEL0 40 10 20 30$' "$S/tray.out" "icon.png decoded wrongly"
  assert_grep '^CLICKED$' "$S/tray.out"
  assert_grep 'received SIGTERM' "$d/sandbox.log"
  # the tray helper is gone with the sandbox
  wait_for 10 sh -c '! pgrep -f "[T]ray_App.*sleep" >/dev/null' || fail "tray helper still running after the sandbox ended"
  kill "$dpid" 2>/dev/null
}

t_network_setup() {   # question 6: the four choices; 3 asks which networks; old names still read
  local d; d=$(new_folder netsetup); make_sandbox "$d"        # NETWORK=shared (old name)
  answers "$S/ans" "" "" "" "" "" 3 "1 eth9 bad*" "eth9 wg0" "" n   # ... network=3, a bad list, then names, downloads, menu=n
  run_tty "$S/out" "$S/ans" -- --dir "$d" --configure || { cat "$S/out"; fail "--configure"; }
  assert_grep 'Network \[4\]' "$S/out" "NETWORK=shared not shown as 4 (all)"
  assert_grep 'Networks of this computer' "$S/out"
  assert_grep "'bad\?' is neither a number" "$S/out"
  assert_grep '^NETWORK=selected$' "$d/sandbox.conf"
  assert_grep '^NETWORK_ALLOW=\( eth9 wg0 \)$' "$d/sandbox.conf"
  answers "$S/ans" "" "" "" "" "" 1 "" n
  run_tty "$S/out" "$S/ans" -- --dir "$d" --modify || { cat "$S/out"; fail "--modify"; }
  assert_grep 'Network \[3\]' "$S/out"
  assert_grep '^NETWORK=none$' "$d/sandbox.conf"
  assert_no_grep 'is running: the new settings apply' "$S/out" "said running while it isn't"
  # while the app runs: saved, with a note that it applies from the next start
  local pid; cmd_file "$d" ': >"$HOME/started"; sleep 1000'
  "$SCRIPT" --dir "$d" </dev/null >/dev/null 2>&1 & pid=$!; BG+=("$pid")
  wait_for 20 test -e "$d/home/started" || fail "app didn't start"
  answers "$S/ans" "" "" "" "" "" 2 "" n
  run_tty "$S/out" "$S/ans" -- --dir "$d" --configure || { cat "$S/out"; fail "--configure while running"; }
  assert_grep '^NETWORK=internet$' "$d/sandbox.conf"
  assert_grep 'is running: the new settings apply from its next start' "$S/out"
  "$SCRIPT" --dir "$d" --stop </dev/null >/dev/null 2>&1 || fail "--stop"
  wait "$pid" || true
}

t_resolv_per_sandbox() {   # a launch with another DNS_FORWARD_ADDR doesn't change a running sandbox's
  local a b pid
  a=$(new_folder dns-a); make_sandbox "$a" NETWORK=isolated DNS_FORWARD_ADDR=169.254.1.1
  b=$(new_folder dns-b); make_sandbox "$b" NETWORK=isolated DNS_FORWARD_ADDR=169.254.7.7
  fake_pasta "$S/pasta-dns" 'exit 0'
  PATH="$S/pasta-dns:$PATH" "$SCRIPT" --dir "$a" --shell -c 'sleep 4; cat /etc/resolv.conf' </dev/null >"$S/out-a" 2>&1 & pid=$!; BG+=("$pid")
  sleep 2
  PATH="$S/pasta-dns:$PATH" "$SCRIPT" --dir "$b" --shell -c 'cat /etc/resolv.conf' </dev/null >"$S/out-b" 2>&1 || { cat "$S/out-b"; fail "b"; }
  wait "$pid" || { cat "$S/out-a"; fail "a"; }
  assert_grep '^nameserver 169.254.1.1$' "$S/out-a" "a running sandbox's resolv.conf changed under it"
  assert_grep '^nameserver 169.254.7.7$' "$S/out-b"
}

t_downloads() {   # DOWNLOADS=1: your Downloads folder, read+write, for the app and --shell only
  local d n dl=$HOME/Downloads
  mkdir -p "$dl"; echo "host file" >"$dl/from-host.txt"
  echo "not shared" >"$HOME/elsewhere.txt"
  # --configure: question 7 turns it on
  d=$(new_folder dl-on); make_sandbox "$d"
  answers "$S/ans" "" "" "" "" "" "" y n
  run_tty "$S/out" "$S/ans" -- --dir "$d" --configure || { cat "$S/out"; fail "--configure"; }
  assert_grep "7\. Downloads folder: share YOUR Downloads folder \($dl\)" "$S/out"
  assert_grep '^DOWNLOADS=1$' "$d/sandbox.conf"
  assert_grep 'Inside, it is /host/Downloads' "$S/out"
  # the app: reads, writes, file dialogs' user-dirs.dirs; nothing else of your home
  cmd_file "$d" 'echo "READ $(cat /host/Downloads/from-host.txt)"
echo "from app" >/host/Downloads/from-app.txt && echo WROTE
ls -d ~/Downloads 2>/dev/null && echo IN-HOME
echo "DIRS $(cat ~/.config/user-dirs.dirs)"
echo "dirs-change" >~/.config/user-dirs.dirs 2>/dev/null && echo DIRS-WRITABLE
ls ~/elsewhere.txt 2>/dev/null && echo SEES-HOME
echo "HOMELS $(ls ~ | tr "\n" " ")"'
  : >"$S/empty"
  run_tty "$S/out" "$S/empty" -- --dir "$d" || { cat "$S/out"; fail "launch"; }
  assert_grep '^READ host file$' "$S/out"
  assert_grep '^WROTE$' "$S/out"
  [[ $(cat "$dl/from-app.txt" 2>/dev/null) == "from app" ]] || fail "the app's file didn't reach the host Downloads"
  assert_grep '^DIRS XDG_DOWNLOAD_DIR="/host/Downloads"$' "$S/out"
  assert_no_grep 'DIRS-WRITABLE|SEES-HOME|IN-HOME' "$S/out"
  [[ ! -e $d/home/Downloads ]] || fail "a Downloads folder appeared in the app's home"
  # --shell gets it too
  "$SCRIPT" --dir "$d" --shell -c 'cat /host/Downloads/from-host.txt' </dev/null >"$S/out" 2>&1 || { cat "$S/out"; fail "shell"; }
  assert_grep '^host file$' "$S/out"
  # off: the app's own ~/Downloads, not yours
  n=$(new_folder dl-off); make_sandbox "$n"
  cmd_file "$n" 'ls -d /host 2>/dev/null && echo SEES-DOWNLOADS; ls ~/Downloads/from-host.txt 2>/dev/null && echo SEES-DOWNLOADS; echo done'
  run_tty "$S/out" "$S/empty" -- --dir "$n" || { cat "$S/out"; fail "launch (off)"; }
  assert_grep '^done$' "$S/out"; assert_no_grep 'SEES-DOWNLOADS' "$S/out"
  # XDG_DOWNLOAD_DIR from user-dirs.dirs is honoured
  mkdir -p "$HOME/.config" "$HOME/dl2"; echo "dl2 file" >"$HOME/dl2/x.txt"
  printf '# test\nXDG_DOWNLOAD_DIR="$HOME/dl2"\n' >"$HOME/.config/user-dirs.dirs"
  cmd_file "$d" 'echo "LS $(ls /host/Downloads | tr "\n" " ")"'
  run_tty "$S/out" "$S/empty" -- --dir "$d" || { cat "$S/out"; fail "launch (dl2)"; }
  assert_grep '^LS x.txt $' "$S/out"
  # XDG_DOWNLOAD_DIR = your home: not shared, the app still starts
  printf 'XDG_DOWNLOAD_DIR="$HOME"\n' >"$HOME/.config/user-dirs.dirs"
  cmd_file "$d" 'ls /host/Downloads/x.txt /host/Downloads/elsewhere.txt 2>/dev/null && echo SHARED; echo done'
  run_tty "$S/out" "$S/empty" -- --dir "$d" || { cat "$S/out"; fail "launch (home)"; }
  assert_grep 'not sharing your Downloads folder with Standin: .* is \(or contains\) your home folder' "$S/out"
  assert_grep '^done$' "$S/out"; assert_no_grep '^SHARED' "$S/out"
  # an absolute path inside the app folder: not shared
  mkdir -p "$d/dlin"; printf 'XDG_DOWNLOAD_DIR="%s/dlin"\n' "$d" >"$HOME/.config/user-dirs.dirs"
  run_tty "$S/out" "$S/empty" -- --dir "$d" || { cat "$S/out"; fail "launch (inside)"; }
  assert_grep 'not sharing .*is inside this app folder' "$S/out"
  rmdir "$d/dlin"
  # no Downloads folder: not shared, the app still starts
  printf 'XDG_DOWNLOAD_DIR="$HOME/missing"\n' >"$HOME/.config/user-dirs.dirs"
  run_tty "$S/out" "$S/empty" -- --dir "$d" || { cat "$S/out"; fail "launch (missing)"; }
  assert_grep 'not sharing .*no Downloads folder found' "$S/out"; assert_grep '^done$' "$S/out"
  rm -f "$HOME/.config/user-dirs.dirs"
  # an app folder inside Downloads is refused, before its sandbox.conf is read
  n=$dl/inside; mkdir -p "$n"; chmod 0755 "$n"; make_sandbox "$n" "touch '$S/conf-sourced'"
  run_bg_plain "$S/out" --dir "$n" && fail "app folder inside Downloads accepted"
  assert_grep 'is inside your Downloads folder' "$S/out"
  [[ ! -e $S/conf-sourced ]] || fail "sandbox.conf inside Downloads was sourced"
  run_bg_plain "$S/out" --dir "$dl" && fail "Downloads itself accepted as an app folder"
  assert_grep 'is inside your Downloads folder' "$S/out"
  rm -rf "$n"
  # uninstall, deleting home/: your Downloads is untouched
  answers "$S/ans" y delete y
  run_tty "$S/out" "$S/ans" -- --dir "$d" --uninstall || { cat "$S/out"; fail "uninstall"; }
  [[ ! -e $d/home ]] || fail "home/ not deleted"
  [[ $(cat "$dl/from-host.txt") == "host file" && -f $dl/from-app.txt ]] || fail "uninstall touched your Downloads"
  rm -rf "$dl" "$HOME/dl2" "$HOME/elsewhere.txt"
}

t_exit_logging() {   # sandbox.log says how the app ended: exit status, signal, --stop
  local d pid log
  d=$(new_folder exitlog); make_sandbox "$d"; log=$d/sandbox.log
  cmd_file "$d" 'exit 3'
  run_bg_plain "$S/out" --dir "$d"
  assert_grep '^sandbox: [0-9-]+ [0-9:]+ the app exited \(status 3\)$' "$log"
  assert_grep '^=== [0-9-]+ [0-9:]+ sandbox ended \(status 3\)$' "$log"
  cmd_file "$d" 'kill -KILL $$'
  run_bg_plain "$S/out" --dir "$d"
  assert_grep 'the app was ended by signal KILL \(status 137\)$' "$log"
  # --stop: the request, the signal the script got, and the app's end, in that order
  cmd_file "$d" ': >"$HOME/started"; exec sleep 1000'
  rm -f "$d/home/started"
  "$SCRIPT" --dir "$d" </dev/null >/dev/null 2>&1 & pid=$!; BG+=("$pid")
  wait_for 20 test -e "$d/home/started" || fail "app didn't start"
  "$SCRIPT" --dir "$d" --stop </dev/null >"$S/out" 2>&1 || { cat "$S/out"; fail "--stop"; }
  wait "$pid"
  tail -n 5 "$log" >"$S/tail"
  assert_grep '^=== .* --stop requested$' "$S/tail"
  assert_grep '^sandbox: .* received SIGTERM: asking the app to quit \(up to 5s\)$' "$S/tail"
  assert_grep 'the app was ended by signal TERM \(status 143\)$' "$S/tail"
  assert_grep '^=== .* sandbox ended \(status 143\)$' "$S/tail"
  [[ $(grep -o -e '--stop requested' -e 'received SIGTERM' -e 'ended by signal TERM' "$S/tail" | tr '\n' '|') == "--stop requested|received SIGTERM|ended by signal TERM|" ]] ||
    { cat "$S/tail"; fail "log lines out of order"; }
  # in a terminal: the app's end is shown there too
  cmd_file "$d" 'exit 0'
  : >"$S/empty"
  run_tty "$S/out" "$S/empty" -- --dir "$d" || { cat "$S/out"; fail "tty launch"; }
  assert_grep 'the app exited \(status 0\)$' "$S/out"
}

# =============================== runner ===============================================
ALL=(bpf_filter first_run second_launch update_older_mtime other_app_refused two_apps_new_folder
     refusals mistyped_option app_view shell identify_and_extractor install_desktop_exec self_update
     uninstall uninstall_failure uninstall_desktop shared_localhost isolated_fail_closed isolated_real_pasta sanitize
     locks_and_stop leftover_process graceful_stop signal_during_startup tmpdir conf_hand_edits single_log_line
     crypto_policies wayland_context clipboard_warning add_ssh_host helper_time_limit update_future_dated
     network_typo downloads exit_logging menu_entry_name svg_icon network_none network_internet
     resolv_per_sandbox network_setup tray_icon)
if (( $# )); then TESTS=("$@"); else TESTS=("${ALL[@]}"); fi
echo "bubblewrap: $BWRAP ($bver)  pasta: ${REAL_PASTA:-none}  scratch: $S"
pass=0 failed=0 skipped=0 failed_names=()
for t in "${TESTS[@]}"; do
  declare -F "t_$t" >/dev/null || die "no such test: $t"
  # BG: background processes a scenario started; ended whatever way it finishes
  ( set +e; cd /; BG=(); trap 'kill "${BG[@]}" 2>/dev/null' EXIT; "t_$t" ) >"$S/log/$t" 2>&1
  rc=$?
  case $rc in
    0)  echo "PASS $t"; grep '^  - ' "$S/log/$t"; pass=$((pass + 1)) ;;
    77) echo "SKIP $t: $(sed -n 's/^SKIP: //p' "$S/log/$t")"; skipped=$((skipped + 1)) ;;
    *)  echo "FAIL $t"; sed 's/^/    | /' "$S/log/$t" | tail -n 40; failed=$((failed + 1)); failed_names+=("$t") ;;
  esac
done
kill "$MAIN_COMP" 2>/dev/null; COMP_PID=""
echo "passed $pass, failed $failed, skipped $skipped"
(( failed == 0 )) || { echo "failed: ${failed_names[*]}"; exit 1; }
exit 0
