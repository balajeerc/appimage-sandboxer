# shellcheck shell=bash disable=SC2034  # COMP_PID etc. are used by run.sh
# Helpers for tests/run.sh. Sourced, not run.

fail() { echo "FAIL: $*"; exit 1; }
skip() { echo "SKIP: $*"; exit 77; }
note() { echo "  - $*"; }

assert_grep() {   # assert_grep PATTERN FILE [message]
  grep -qE -- "$1" "$2" || { echo "--- $2:"; cat -- "$2"; fail "${3:-expected /$1/ in $2}"; }
}
assert_no_grep() {   # assert_no_grep PATTERN FILE [message]
  if grep -qE -- "$1" "$2"; then echo "--- $2:"; cat -- "$2"; fail "${3:-unexpected /$1/ in $2}"; fi
}
assert_no_esc() {   # assert_no_esc FILE: no ESC, CSI/OSC/DCS (C1) or other raw controls
  if LC_ALL=C grep -qP '\x1b|\xc2[\x80-\x9f]|[\x00-\x08\x0b\x0c\x0e-\x1a\x1c-\x1f\x7f]' -- "$1"; then
    od -c -- "$1" | head -40; fail "raw control characters in $1"
  fi
}

# A fresh app folder (mode 0755) under the scratch root.
new_folder() {   # new_folder NAME -> path
  local d=$S/f/$1
  mkdir -p -- "$d"; chmod 0755 -- "$d"
  printf '%s' "$d"
}

standin() {   # standin OUT [make-standin options]
  "$HERE/make-standin.sh" "$@" || fail "make-standin.sh failed"
}

# An existing sandbox, as setup would leave it: app/ with the stand-in, home/,
# sandbox.conf (shared network unless overridden by extra lines).
make_sandbox() {   # make_sandbox DIR [extra sandbox.conf lines...]
  local d=$1; shift
  mkdir -p -- "$d/app" "$d/home"
  [[ -n $(compgen -G "$d/app/*.AppImage") ]] || standin "$d/app/Standin-1.0.AppImage" --version 1.0
  {
    echo "# test sandbox"
    echo "APP_ID=Standin"
    echo "NAME=Standin"
    echo "SSH_AGENT=0"
    echo "AUDIO=0"
    echo "GPU=0"
    echo "NETWORK=shared"
    echo "EXTRA_ARGS=( )"
    echo "BWRAP_ALLOW_BACKPORT=$BACKPORT"
    echo "STOP_GRACE=5"
    local l; for l in "$@"; do echo "$l"; done
  } >"$d/sandbox.conf"
  chmod 0644 -- "$d/sandbox.conf"
}

cmd_file() {   # cmd_file DIR SNIPPET: what the stand-in's AppRun runs
  printf '%s\n' "$2" >"$1/home/standin.cmd"
}

# Runs the script with a pseudo-terminal (as if typed in a terminal); stdin
# comes from ANSWERS (a file, may be empty). Output (sanitized by the script)
# goes to OUT. Returns the script's exit status.
run_tty() {   # run_tty OUT ANSWERS -- ARGS...
  local out=$1 ans=$2 rc=0; shift 3
  script -qec "$(printf '%q ' "$SCRIPT" "$@")" /dev/null <"$ans" >"$out.raw" 2>&1 || rc=$?
  tr -d '\r' <"$out.raw" >"$out"      # script(1) ends lines with CR LF
  return "$rc"
}
answers() {   # answers FILE LINE...: an answers file
  local f=$1; shift
  printf '%s\n' "$@" >"$f"
}
# No terminal (like a menu launch): output goes to OUT; app output to sandbox.log.
run_bg_plain() {   # run_bg_plain OUT ARGS...  (foreground, no tty)
  local out=$1; shift
  "$SCRIPT" "$@" </dev/null >"$out" 2>&1
}

wait_for() {   # wait_for SECONDS COMMAND...: poll until COMMAND succeeds
  local n=$(( $1 * 10 )); shift
  while (( n-- > 0 )); do "$@" && return 0; sleep 0.1; done
  return 1
}
# For wait_for: counts afresh on every poll. (wait_for 10 test "$(grep -c ...)" ...
# would count only once, before the first poll.)
more_lines_than() {   # more_lines_than PATTERN FILE N: more than N lines of FILE match?
  (( $(grep -c -- "$1" "$2") > $3 ))
}

start_compositor() {   # start_compositor NAME LOG [options] -> sets COMP_PID
  rm -f -- "$XDG_RUNTIME_DIR/$1"
  /usr/bin/python3 -I "$HERE/fake-compositor.py" "$XDG_RUNTIME_DIR/$1" "$2" "${@:3}" &
  COMP_PID=$!
  wait_for 5 test -S "$XDG_RUNTIME_DIR/$1" || fail "fake compositor didn't start"
}

descendants() {   # descendants PID: PID and all its descendants
  local p c
  for p in "$@"; do
    echo "$p"
    for c in $(tr '\n' ' ' 2>/dev/null </proc/"$p"/task/"$p"/children); do descendants "$c"; done
  done
}

fake_pasta() {   # fake_pasta DIR BODY: a fake "pasta" in DIR
  mkdir -p -- "$1"
  printf '#!/bin/sh\n%s\n' "$2" >"$1/pasta"
  chmod 0755 -- "$1/pasta"
}

mksock() {   # mksock PATH: a Unix socket file (nothing listens on it)
  mkdir -p -- "$(dirname -- "$1")"; rm -f -- "$1"
  /usr/bin/python3 -I -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$1"
}
