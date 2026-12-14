# --- exit and signal handling --------------------------------------------------------
# On exit: stop helpers, remove temporary folders, and let the output filter
# (run mode) flush so the last messages aren't lost.
CLEANUP=()
SAN_PID=""
BWRAP_PID=""            # the running sandbox (run_in_sandbox)
INFO_FILE=""            # bwrap's --info-fd output for it
NET_HELPER_PID=""
TIMER_PID=""
LINGER_PID=""           # linger_watch (run mode, no terminal)
STOPPING=0              # 1 = a stop was requested (signal)
STOP_SIG=0
GOT_SIGNAL=0
PID_FILE=""
# Why the app ended, for sandbox.log (or the terminal). Builtins only: also used
# in signal traps.
# shellcheck disable=SC2329  # used by on_signal and the USR1 trap
log_event() {   # log_event MESSAGE
  local now
  printf -v now '%(%F %T)T' -1
  printf 'sandbox: %s %s\n' "$now" "$1" >&2 2>/dev/null || true
}
# shellcheck disable=SC2329  # used by on_signal
signal_name() { case $1 in 1) echo HUP ;; 2) echo INT ;; 15) echo TERM ;; *) echo "$1" ;; esac; }
# shellcheck disable=SC2329  # on_exit and on_signal are run by traps
on_exit() {
  local rc=$?
  trap - TERM INT HUP USR1
  kill_child "$TIMER_PID" TERM
  kill_child "$NET_HELPER_PID" TERM
  kill_child "$LINGER_PID" TERM
  kill_child "$BWRAP_PID" KILL
  if [[ -n $PID_FILE && $(cat -- "$PID_FILE" 2>/dev/null) == "$$" ]]; then rm -f -- "$PID_FILE"; fi
  if (( ${#CLEANUP[@]} > 0 )); then rm -rf -- "${CLEANUP[@]}" 2>/dev/null || true; fi
  if [[ -n $SAN_PID ]]; then exec >&- 2>&-; wait "$SAN_PID" 2>/dev/null; fi
  exit "$rc"
}
# TERM/INT/HUP: before a sandbox runs, just exit. While one runs: ask everything
# inside to quit (TERM), give it STOP_GRACE seconds, then kill it. A second
# signal kills at once.
# shellcheck disable=SC2329
on_signal() {   # on_signal NUMBER
  local n=$1 child="" ns="" info="" p i pids=()
  GOT_SIGNAL=1
  if [[ -z $BWRAP_PID ]]; then exit $((128 + n)); fi
  if (( STOPPING )); then
    log_event "received SIG$(signal_name "$n") again: killing the sandbox now"
    kill_child "$BWRAP_PID" KILL; return 0
  fi
  STOPPING=1; STOP_SIG=$n
  log_event "received SIG$(signal_name "$n"): asking the app to quit (up to ${STOP_GRACE}s)"
  if [[ -n $INFO_FILE ]]; then read -r -d '' info <"$INFO_FILE" || true; fi
  if [[ $info =~ \"child-pid\":\ *([0-9]+) ]]; then child=${BASH_REMATCH[1]}; fi
  if [[ $info =~ \"pid-namespace\":\ *([0-9]+) ]]; then ns=${BASH_REMATCH[1]}; fi
  if [[ -z $child || -z $ns ]]; then
    # Still starting: nothing in there has had a chance to set up a TERM handler.
    log_event "the sandbox was still starting: killing it"
    kill_child "$BWRAP_PID" KILL
    return 0
  fi
  while read -r p i; do
    p=${p#/proc/}; p=${p%%/*}
    if [[ $i == "$ns" && $p != "$child" ]]; then pids+=("$p"); fi
  done < <(stat -L -c '%n %i' /proc/[0-9]*/ns/pid 2>/dev/null || true)
  if (( ${#pids[@]} > 0 )); then kill -TERM "${pids[@]}" 2>/dev/null || true; fi
  (
    trap - EXIT TERM INT HUP USR1
    exec </dev/null >/dev/null 2>&1 6>&- 8>&- 9>&-
    sleep "$STOP_GRACE"
    # Only if the script is still our parent (if it was killed, $$ may be reused).
    # (BASHPID is read here: inside $(...) it would be that subshell's own.)
    me=$BASHPID
    if [[ $(parent_of "$me" || true) == "$$" ]]; then kill -USR1 "$$" 2>/dev/null; fi
  ) &
  TIMER_PID=$!
  return 0
}
trap on_exit EXIT
trap 'on_signal 15' TERM
trap 'on_signal 2' INT
trap 'on_signal 1' HUP
trap 'GOT_SIGNAL=1; log_event "the app did not quit within ${STOP_GRACE}s: killing the sandbox"; kill_child "$BWRAP_PID" KILL' USR1

DATA_HOME="${XDG_DATA_HOME:-$HOME/.local/share}"
sandbox_app_id() {   # sandbox_app_id DIR -> the Wayland app id of the folder's windows (add_display)
  printf 'appimage-sandbox.%s' "$(printf '%s' "$1" | sha256sum | cut -c1-16)"
}
desktop_file_for() {   # desktop_file_for DIR -> path of its menu entry
  # Named after the app id KWin gives the sandbox's windows: KWin and the
  # taskbar find a window's icon in the menu entry of that name.
  printf '%s' "$DATA_HOME/applications/$(sandbox_app_id "$1").desktop"
}
old_desktop_file_for() {   # the name menu entries had until 2026-12 (no icon on the windows)
  local slug
  slug="$(printf '%s' "${1##*/}" | tr '[:upper:]' '[:lower:]' | tr -cs 'a-z0-9' '-' | sed 's/^-//; s/-$//')"
  printf '%s' "$DATA_HOME/applications/sandboxed-${slug:-app}-$(printf '%s' "$1" | sha256sum | cut -c1-8).desktop"
}
entry_names_dir() {   # entry_names_dir FILE DIR: is FILE our menu entry for DIR?
  [[ -f $1 ]] || return 1
  grep -qxF -- "X-AppImageSandbox-Dir=$2" "$1" && return 0
  grep -qF -- "--dir \"${2//%/%%}\"" "$1"
}
refresh_menu() {
  if command -v update-desktop-database >/dev/null; then
    update-desktop-database "$DATA_HOME/applications" 2>/dev/null || true
  fi
  if command -v kbuildsycoca6 >/dev/null; then kbuildsycoca6 >/dev/null 2>&1 || true
  elif command -v kbuildsycoca5 >/dev/null; then kbuildsycoca5 >/dev/null 2>&1 || true
  fi
}

