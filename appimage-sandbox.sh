#!/usr/bin/env bash
# Built from src/ by build.py: edit the files there and run ./build.py, not this file.
# appimage-sandbox.sh - run any AppImage inside a bubblewrap sandbox.
#
# Install once (e.g. as ~/.local/bin/appimage-sandbox.sh). Then, for each app,
# make a folder, put its AppImage in it, cd there and run the script:
#
#   mkdir -p ~/Apps/myapp && cd ~/Apps/myapp
#   mv ~/Downloads/MyApp-*.AppImage .
#   appimage-sandbox.sh                 first run: asks questions, then launches
#
#   appimage-sandbox.sh [-- app args]   launch the app of the current folder
#   appimage-sandbox.sh --dir DIR ...   use DIR instead of the current folder
#   appimage-sandbox.sh --configure     change the settings: the setup questions again
#                                       (--modify is the same)
#   appimage-sandbox.sh --shell [args]  bash shell in a separate sandbox with the same
#                                       folders and settings (it doesn't see the app's
#                                       processes or its localhost)
#   appimage-sandbox.sh --stop          stop the running app (and anything it left
#                                       running in its sandbox); --shell sessions stay
#   appimage-sandbox.sh --install-desktop    add it to the app menu (KDE etc.)
#   appimage-sandbox.sh --uninstall-desktop  remove it from the app menu
#   appimage-sandbox.sh --uninstall    remove this app's sandbox (asks first;
#                                      can keep the AppImage and/or its data)
#   appimage-sandbox.sh --add-ssh-host HOST
#                     let the app ssh to HOST the way you do. Copies into home/.ssh:
#                     HOST's settings (as ssh resolves them from your ~/.ssh/config),
#                     the PUBLIC half of its keys (.pub files), and the server's
#                     lines from your known_hosts. PRIVATE KEYS ARE NEVER COPIED:
#                     the app uses them through your ssh-agent, so turn on ssh-agent
#                     forwarding (--configure) and keep the key loaded (ssh-add).
#                     Run it again to update; it only replaces its own entry.
#   appimage-sandbox.sh --version      which version of this script it is
# Options for the app itself go after "--"; unknown options are refused.
#
# Everything for an app stays in its folder:
#   sandbox.conf    your answers + which app this folder belongs to (APP_ID)
#   app/            the AppImage(s), app-writable so self-updates work
#   home/           the sandbox's $HOME: all app state, caches, repos
#   icon.png/.svg   menu icon            sandbox.log   output of menu launches
# Only the menu entry lives elsewhere (~/.local/share/applications/appimage-sandbox.*).
#
# Settings you can add to sandbox.conf by hand (--configure keeps them):
#   WAYLAND_UNRESTRICTED=1   give the app the desktop's own Wayland socket (see below)
#   PIPEWIRE=1               also give it the PipeWire socket itself (cameras, screen-
#                            sharing streams, the whole audio graph); AUDIO=1 alone
#                            gives only the PulseAudio socket
#   ETC_EXTRA=( krb5.conf )  more of /etc for this app (names inside /etc, patterns ok)
#   STOP_GRACE=10            seconds the app gets to quit when stopped, before it's killed
#   CATEGORIES="Development;"  menu categories
#
# Setup question 7 (DOWNLOADS=1) shares your Downloads folder with the app, read
# AND write, at /host/Downloads inside (outside the app's own home, so the two
# can't be mixed up). App folders may never be inside Downloads.
#
# One app per folder: a new AppImage dropped into the folder is moved into app/
# only if it's the same app (an update). Other apps' AppImages are left alone.
#
# The app sees: read-only /usr, a chosen part of /etc and /sys, app/ and home/,
# a private /tmp and /run, GPU devices and a Wayland socket (and your Downloads
# folder, if you chose to share it) - nothing else of your filesystem. It can't read the kernel keyring. SECURITY.md has the details.
# Display: the app gets its own Wayland socket that the desktop treats as
# "sandboxed" (wp_security_context_v1, the mechanism Flatpak uses), not the
# desktop's own socket. Copy and paste work the normal way (while its window
# has focus); clipboard-manager style access at any time is the desktop's to
# refuse: KWin does from 6.8 (setup warns about older KWin). If the desktop
# can't provide such a socket the script refuses to run, unless you put
# WAYLAND_UNRESTRICTED=1 in sandbox.conf.
# Network (setup question 6, NETWORK= in sandbox.conf):
#   none      no network connectivity
#   internet  public internet only (default): not this computer, not your local
#             network, not your VPNs' private networks
#   selected  the public internet plus the networks you pick (NETWORK_ALLOW):
#             e.g. your Wi-Fi's local network, or your Tailscale tailnet
#   all       all networks, plus this computer's localhost: its network as is
# internet and selected need nft (package nftables). pasta (package passt)
# must be installed whatever the choice: the script refuses to run without it.
# ssh-agent and audio are off unless you enable them during setup.
# X11 is never offered (it lets any client read other windows' keystrokes).
#
# Rule: never run an AppImage from app/ directly. The app can rewrite it (that's
# how self-update works), so only ever start it through this script.

set -euo pipefail
# Inherited file handles are never passed on (the ones the script uses itself
# are 3-9; anything else is closed before each sandbox starts).
exec 3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&-

# The script's own version, for --version and bug reports. Bump it with each release
# (the release tag is v$VERSION). readonly, so sandbox.conf can't change it.
readonly VERSION=1.0.1

# --- settings: defaults, overridden by sandbox.conf (written by the setup questions) ---
APP_ID=""               # which app this folder belongs to (set automatically)
NAME=""                 # menu / notification name (default: from the AppImage)
CATEGORIES=""           # menu categories, e.g. "Development;" (default: from the AppImage)
SSH_AGENT=0             # 1 = forward your ssh-agent socket (app can USE loaded keys)
AUDIO=0                 # 1 = the PulseAudio socket (playback AND microphone, and what
                        #     other apps play)
PIPEWIRE=0              # 1 = also the PipeWire socket itself (cameras, screen-sharing
                        #     streams, the whole audio graph)
GPU=1                   # 1 = GPU acceleration (/dev/dri, NVIDIA devices)
DOWNLOADS=0             # 1 = share your Downloads folder, read AND write (at /host/Downloads inside)
NETWORK=internet        # none | internet (public internet only) | selected (also the
                        # networks in NETWORK_ALLOW) | all (this computer's network, localhost too)
                        # Older names: shared = all; isolated = own network, no filter
NETWORK_ALLOW=()        # NETWORK=selected: names of this computer's network interfaces
                        # (e.g. wlp2s0 tailscale0) whose networks the app may reach
WAYLAND_UNRESTRICTED=0  # 1 = give the app the desktop's own Wayland socket (it may then use
                        #     privileged features, e.g. read the clipboard at any time)
EXTRA_ARGS=()           # extra arguments always passed to the app
MIN_BWRAP=0.12.0        # refuse older bubblewrap (CVE-2026-87766 is fixed in 0.12.0)
BWRAP_ALLOW_BACKPORT=0  # 1 = accept an older version number IF the escape probe passes
DNS_FORWARD_ADDR=169.254.1.1   # own network: DNS queries to this address go to your resolver
ETC_EXTRA=()            # more of /etc for this app, on top of ETC_ALLOW (see etc_args),
                        # e.g. ETC_EXTRA=( krb5.conf profile.d )
STOP_GRACE=10           # seconds between "please quit" (TERM) and kill when stopping
# Setup's KWin version check runs kwin_wayland only from under this folder. Only
# the test harness changes it (environment); readonly, so sandbox.conf can't.
readonly KWIN_TRUSTED_PREFIX=${APPIMAGE_SANDBOX_TEST_KWIN_PREFIX:-/usr/}
# Time limit (seconds) for the short helper sandboxes: identifying an AppImage,
# reading its menu data, writing the ssh files. A file that hangs there must not
# hang every launch. The test harness may only make it shorter (a helper that
# runs out of time just counts as failed); readonly, so sandbox.conf can't.
HELPER_LIMIT=120
if [[ ${APPIMAGE_SANDBOX_TEST_HELPER_LIMIT:-} =~ ^[0-9]{1,3}$ ]] &&
   (( 10#$APPIMAGE_SANDBOX_TEST_HELPER_LIMIT >= 1 && 10#$APPIMAGE_SANDBOX_TEST_HELPER_LIMIT < HELPER_LIMIT )); then
  HELPER_LIMIT=$((10#$APPIMAGE_SANDBOX_TEST_HELPER_LIMIT))
fi
readonly HELPER_LIMIT
DEFAULT_STOP_GRACE=$STOP_GRACE
# The keys write_conf manages; every other line of sandbox.conf is kept as written.
MANAGED_KEYS=(APP_ID NAME SSH_AGENT AUDIO GPU NETWORK NETWORK_ALLOW DOWNLOADS EXTRA_ARGS BWRAP_ALLOW_BACKPORT)

SELF="$(readlink -f "${BASH_SOURCE[0]}")"
ME="$(basename "$SELF")"

# --- command line ---------------------------------------------------------------------
MODE=run
DIR_ARG=""
ADD_HOST=""
AFTER_DASHES=0          # 1 = the app's arguments were given after "--"
while (( $# )); do
  case "$1" in
    --dir)               [[ $# -ge 2 ]] || { echo "$ME: --dir needs a folder" >&2; exit 2; }
                         DIR_ARG=$2; shift 2 ;;
    --dir=*)             DIR_ARG=${1#--dir=}; shift ;;
    --configure|--modify) MODE=configure; shift ;;
    --shell)             MODE=shell; shift; break ;;
    --stop)              MODE=stop; shift ;;
    --install-desktop)   MODE=install; shift ;;
    --uninstall-desktop) MODE=uninstall; shift ;;
    --uninstall)         MODE=remove; shift ;;
    --add-ssh-host)      [[ $# -ge 2 ]] || { echo "$ME: --add-ssh-host needs a host name" >&2; exit 2; }
                         MODE=addssh; ADD_HOST=$2; shift 2 ;;
    --add-ssh-host=*)    MODE=addssh; ADD_HOST=${1#--add-ssh-host=}; shift ;;
    -V|--version)        echo "appimage-sandbox $VERSION"; exit 0 ;;
    -h|--help)           awk 'NR > 1 && !/^#/ {exit} NR > 1' "$SELF" | sed 's/^# \{0,1\}//'; exit 0 ;;
    --)                  AFTER_DASHES=1; shift; break ;;
    -*)                  printf '%s: unknown option %q; to pass options to the app, put them after --\n' "$ME" "$1" >&2
                         exit 2 ;;
    *)                   break ;;          # everything else is passed to the app
  esac
done

# Common slip: "appimage-sandbox.sh Foo.AppImage". The AppImage is found
# automatically, and anything given here would be passed to the app itself.
# Arguments after "--" are the app's, exactly as given.
if [[ $MODE == run && $AFTER_DASHES == 0 && $# -gt 0 && ${1,,} == *.appimage ]]; then
  echo "sandbox: ignoring '$1': the AppImage is picked up from the folder automatically (arguments are passed to the app)" >&2
  shift
fi

ON_TTY=0;      [[ -t 2 ]] && ON_TTY=1
INTERACTIVE=0; [[ -t 0 && -t 1 ]] && INTERACTIVE=1

CONF=""
LOG=""
LOG_REDIRECTED=0        # 1 once stderr itself goes to the log (then notify doesn't add a copy)
LABEL="${DIR_ARG:-$PWD}"; LABEL=${LABEL%/}; LABEL=${LABEL##*/}

notify() {
  echo "sandbox: $*" >&2
  if [[ $ON_TTY == 0 ]]; then
    if [[ $LOG_REDIRECTED == 0 && -n $CONF && -f $CONF ]]; then
      printf '%s sandbox: %s\n' "$(date '+%F %T')" "$*" >>"$LOG" 2>/dev/null || true
    fi
    if command -v notify-send >/dev/null; then
      notify-send -a "$LABEL (sandboxed)" -- "$LABEL (sandboxed)" "$*" || true
    fi
  fi
}
die() { notify "$*"; exit 1; }

# A file name the app (or a download) chose, safe to show in a terminal.
printable() { printf '%s' "$1" | LC_ALL=C tr -c 'A-Za-z0-9._+()/: -' '?' | head -c 200; }

# Signals a PID only while it is still our own child: bash reaps finished
# background jobs by itself, so a remembered PID may belong to someone else by now.
parent_of() {   # parent_of PID -> its parent PID (fields after the last ')' of stat)
  local st rest
  read -r st 2>/dev/null <"/proc/$1/stat" || return 1
  rest=${st##*) }
  read -r _ rest _ <<<"$rest"
  printf '%s' "$rest"
}
kill_child() {   # kill_child PID SIGNAL
  [[ -n $1 ]] || return 0
  if [[ $(parent_of "$1" || true) == "$$" ]]; then kill "-$2" "$1" 2>/dev/null || true; fi
}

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

# --- the app folder: --dir, else the current directory --------------------------------
if ! DIR="$(cd -- "${DIR_ARG:-$PWD}" 2>/dev/null && pwd -P)"; then
  gone=${DIR_ARG:-$PWD}
  while [[ $gone == */ && $gone != / ]]; do gone=${gone%/}; done
  if [[ $MODE == uninstall && $gone == /* ]]; then
    # The folder was moved or deleted: remove only its menu entry.
    removed=0
    for f in "$(desktop_file_for "$gone")" "$(old_desktop_file_for "$gone")"; do
      if entry_names_dir "$f" "$gone"; then rm -f -- "$f"; echo "Removed $f"; removed=1; fi
    done
    (( removed )) || { echo "$ME: no menu entry for $gone" >&2; exit 1; }
    refresh_menu
    exit 0
  fi
  if [[ $MODE == run && -n $DIR_ARG ]]; then
    die "the folder $gone no longer exists (moved or deleted?). If you moved it, run $ME --install-desktop in its new place. To remove this menu entry: $ME --uninstall-desktop --dir '$gone'"
  fi
  echo "$ME: no such folder: $gone" >&2
  exit 1
fi
CONF="$DIR/sandbox.conf"
APP_DIR="$DIR/app"
SBX_HOME="$DIR/home"
LOG="$DIR/sandbox.log"
FOLDER_NAME="$(basename "$DIR")"
LABEL="$FOLDER_NAME"
INSTANCE_LOCK="$DIR/.sandbox.lock"
USE_LOCK="$DIR/.sandbox-use.lock"
PID_PATH="$DIR/.sandbox.pid"

# The folder's top level (sandbox.conf is sourced as bash!) must be writable by you
# only - never by a sandboxed app or another user.
only_you_can_write() {   # only_you_can_write PATH
  local p=$1 mode gid
  [[ -O $p ]] || return 1
  mode=$(stat -c %a "$p")
  (( (8#$mode & 8#002) == 0 )) || return 1            # never world-writable
  (( (8#$mode & 8#020) != 0 )) || return 0            # not group-writable: fine
  # Group-writable is fine only for your own private group (distros with
  # umask 002 make every file group-writable for a group that is just you).
  gid=$(stat -c %g "$p")
  [[ $(stat -c %G "$p") == "$(id -un)" ]] || return 1
  [[ -z $(getent group "$gid" | cut -d: -f4) ]] || return 1          # no extra members
  (( $(getent passwd | awk -F: -v g="$gid" '$4 == g' | wc -l) <= 1 ))  # nobody else's primary group
}
# Your Downloads folder as a real path (nothing if it doesn't exist): XDG_DOWNLOAD_DIR
# from your own user-dirs.dirs, else ~/Downloads. Never read from the app folder.
host_downloads_dir() {
  local f="${XDG_CONFIG_HOME:-$HOME/.config}/user-dirs.dirs" v=""
  if [[ -f $f && -r $f ]]; then
    v=$(sed -n 's/^[[:space:]]*XDG_DOWNLOAD_DIR=[[:space:]]*"\(.*\)"[[:space:]]*$/\1/p' -- "$f" | tail -n1)
  fi
  # shellcheck disable=SC2016  # the file holds a literal $HOME
  case $v in
    '$HOME')   v=$HOME ;;
    '$HOME/'*) v=$HOME/${v#\$HOME/} ;;
    /*)        ;;
    *)         v=$HOME/Downloads ;;
  esac
  (cd -- "$v" 2>/dev/null && pwd -P) || true
}
HOME_REAL="$(cd ~ && pwd -P)"
[[ $DIR != / && $DIR != "$HOME_REAL" ]] ||
  die "refusing to use $DIR as an app folder; cd into a folder made for one app (e.g. ~/Apps/myapp)"
# A sandboxed app may be given your Downloads folder (DOWNLOADS=1), so no app
# folder may live in it: that app could rewrite the folder's sandbox.conf, which
# is bash run here. Checked for every folder, whatever its own setting.
DL_HOST="$(host_downloads_dir)"
if [[ -n $DL_HOST && $DL_HOST != / && $DL_HOST != "$HOME_REAL" ]] &&
   [[ $DIR == "$DL_HOST" || $DIR == "$DL_HOST"/* ]]; then
  die "refusing to use $DIR: it is inside your Downloads folder ($DL_HOST), which sandboxed apps may be allowed to change. Move the app folder out of it (e.g. to ~/Apps/myapp)."
fi
p=$(dirname "$DIR")
while [[ $p != / ]]; do
  [[ ! -f $p/sandbox.conf ]] || die "$DIR is inside the sandbox folder $p; use a separate folder"
  p=$(dirname "$p")
done
only_you_can_write "$DIR" ||
  die "$DIR can be changed by other users (owner, group or world write access); refusing. Fix: chmod go-w '$DIR'"
if [[ -f $CONF ]]; then
  only_you_can_write "$CONF" ||
    die "$CONF can be changed by other users; refusing. Fix: chmod go-w '$CONF'"
  # shellcheck source=/dev/null
  source "$CONF"
fi
LABEL="${NAME:-$FOLDER_NAME}"
case ${NETWORK:-} in
  none|internet|selected|all|isolated) ;;
  shared) NETWORK=all ;;                    # its older name
  *) notify "NETWORK='$(printable "${NETWORK:-}")' in sandbox.conf is not one of none, internet, selected, all; using internet"
     NETWORK=internet ;;
esac
# NETWORK_ALLOW: interface names only (they end up in the filter's rules).
allow_ok=()
for x in "${NETWORK_ALLOW[@]}"; do
  if [[ $x =~ ^[A-Za-z0-9._@-]{1,15}$ ]]; then allow_ok+=("$x")
  else notify "ignoring '$(printable "$x")' in NETWORK_ALLOW: not a network interface name"; fi
done
NETWORK_ALLOW=("${allow_ok[@]}")
# Uses an own network connected by pasta (all but none and all).
own_net() { [[ $NETWORK == internet || $NETWORK == selected || $NETWORK == isolated ]]; }
if [[ ! $STOP_GRACE =~ ^[0-9]{1,3}$ ]]; then
  notify "STOP_GRACE='$(printable "$STOP_GRACE")' in sandbox.conf isn't a number of seconds (0-999); using $DEFAULT_STOP_GRACE"
  STOP_GRACE=$DEFAULT_STOP_GRACE
fi

APP_IN=/opt/app                         # where app/ appears inside the sandbox
HOST_DOWNLOADS_IN=/host/Downloads       # where your Downloads folder appears (DOWNLOADS=1)
RUNDIR="/run/user/$(id -u)"             # sandbox XDG_RUNTIME_DIR (private tmpfs)
HOST_RUNDIR="${XDG_RUNTIME_DIR:-$RUNDIR}"
USER_NAME="$(id -un)"
DESKTOP_FILE="$(desktop_file_for "$DIR")"
OLD_DESKTOP_FILE="$(old_desktop_file_for "$DIR")"

if [[ $MODE == uninstall ]]; then
  old_ours=0; entry_names_dir "$OLD_DESKTOP_FILE" "$DIR" && old_ours=1
  (( old_ours )) && rm -f -- "$OLD_DESKTOP_FILE"
  if [[ -f $CONF ]]; then
    rm -f -- "$DESKTOP_FILE" "$DIR/icon.png" "$DIR/icon.svg"
  elif entry_names_dir "$DESKTOP_FILE" "$DIR"; then
    rm -f -- "$DESKTOP_FILE"            # not a sandbox (any more): the entry only, never icons
  elif (( old_ours )); then
    DESKTOP_FILE=$OLD_DESKTOP_FILE      # only the old-named entry was there
  else
    echo "$ME: $DIR is not a sandbox folder (no sandbox.conf) and has no menu entry; nothing removed" >&2
    exit 1
  fi
  refresh_menu
  echo "Removed $DESKTOP_FILE"
  exit 0
fi

# A menu entry under the old name: give it the new one, so the desktop finds the
# app's icon for its windows. Contents stay as they are.
if entry_names_dir "$OLD_DESKTOP_FILE" "$DIR"; then
  if [[ -e $DESKTOP_FILE || -L $DESKTOP_FILE ]]; then rm -f -- "$OLD_DESKTOP_FILE"
  else mv -f -- "$OLD_DESKTOP_FILE" "$DESKTOP_FILE" 2>/dev/null || true
  fi
  if [[ ! -e $OLD_DESKTOP_FILE ]]; then
    refresh_menu
    echo "sandbox: renamed the menu entry to $DESKTOP_FILE (so its windows show the app's icon)" >&2
  fi
fi
if [[ ($MODE == shell || $MODE == addssh || $MODE == stop) && ! -f $CONF ]]; then
  die "no sandbox in $DIR yet; run $ME there first"
fi
command -v flock >/dev/null || die "flock (package util-linux) is required but not installed"

# Locks: .sandbox.lock = "the app is running" (one instance per folder);
# .sandbox-use.lock = held (shared) by everything that uses the folder - the
# app, --shell, --install-desktop ... - and exclusively by --uninstall only.
take_use_lock() {
  exec 8>>"$USE_LOCK"
  flock -s -n 8 || die "--uninstall is running in $DIR; try again when it has finished"
  if [[ ${1:-} == existing && ! -f $CONF ]]; then
    die "this sandbox ($DIR) was just uninstalled"
  fi
}

# Is anyone holding .sandbox-use.lock? Every command that takes it keeps it open
# on fd 8, so look for that instead of taking the lock: taking it, even briefly,
# could make a launch starting at that moment fail. (/proc/locks doesn't help:
# it hides locks taken by a process that has exited, like flock(1).)
use_lock_held() {
  [[ -e $USE_LOCK ]] || return 1
  grep -qxF -- "$USE_LOCK" < <(find /proc/[0-9]*/fd/8 -maxdepth 0 -printf '%l\n' 2>/dev/null)
}

# --- --stop: stop the running app ---------------------------------------------------------
if [[ $MODE == stop ]]; then
  [[ -e $INSTANCE_LOCK ]] || { echo "$LABEL is not running"; exit 0; }
  exec 9<"$INSTANCE_LOCK"
  if flock -n 9; then echo "$LABEL is not running"; exit 0; fi
  pid=$(head -c 20 -- "$PID_PATH" 2>/dev/null | tr -cd '0-9' || true)
  if [[ -z $pid || $(readlink "/proc/$pid/fd/9" 2>/dev/null || true) != "$INSTANCE_LOCK" ]]; then
    die "$LABEL is running, but its process couldn't be found (started by an older version of $ME?). Close it; if it has no window, log out and back in."
  fi
  echo "Stopping $LABEL (it gets up to $STOP_GRACE seconds to quit)..."
  # Noted in the log, so the stop that follows there has a known cause.
  if [[ -f $LOG && ! -L $LOG ]]; then echo "=== $(date '+%F %T') --stop requested" >>"$LOG" 2>/dev/null || true; fi
  kill -TERM "$pid" 2>/dev/null || true
  if flock -w $((STOP_GRACE + 5)) 9; then
    echo "Stopped."
  else
    kill -KILL "$pid" 2>/dev/null || true
    flock -w 5 9 || die "couldn't stop $LABEL (process $pid)"
    echo "Stopped (forced)."
  fi
  if use_lock_held; then
    echo "Note: --shell sessions (or other commands) are still open in this sandbox; they were left running."
  fi
  exit 0
fi

# --- questions and the saved config -------------------------------------------------------
ask_yn() {   # ask_yn VAR "question"   (Enter keeps the current value of VAR)
  local var=$1 q=$2 hint a
  if [[ ${!var} == 1 ]]; then hint="Y/n"; else hint="y/N"; fi
  while :; do
    read -r -p "$q [$hint] " a || a=""
    case "${a,,}" in
      "")    return ;;
      y|yes) printf -v "$var" 1; return ;;
      n|no)  printf -v "$var" 0; return ;;
      *)     echo "   Please answer y or n." ;;
    esac
  done
}

conf_line() {   # conf_line KEY -> the sandbox.conf line for a managed key
  if [[ $1 == EXTRA_ARGS || $1 == NETWORK_ALLOW ]]; then
    local -n _arr=$1
    printf '%s=(' "$1"
    if (( ${#_arr[@]} > 0 )); then printf ' %q' "${_arr[@]}"; fi
    echo ' )'
  else
    printf '%s=%q\n' "$1" "${!1}"
  fi
}

# Updates the managed keys in place and keeps every other line (comments, hand
# edits, extra settings) as it is. The result is checked by reading it back.
write_conf() {
  local tmp line k key want="" got replaced=()
  local -A done_keys=()
  tmp="$(mktemp "$CONF.XXXXXX")"
  {
    if [[ -f $CONF ]]; then
      while IFS= read -r line || [[ -n $line ]]; do
        key=""
        for k in "${MANAGED_KEYS[@]}"; do
          if [[ $line == "$k="* ]]; then key=$k; break; fi
        done
        if [[ -z $key ]]; then printf '%s\n' "$line"
        elif [[ -z ${done_keys[$key]-} ]]; then conf_line "$key"; done_keys[$key]=1
        else printf '# replaced by %s: %s\n' "$ME" "$line"; replaced+=("$key")
        fi
      done <"$CONF"
    else
      echo "# sandbox.conf - settings for this app folder, sourced on every launch."
      echo "# Written by the setup questions; change them with: $ME --configure"
      echo "# (or edit by hand - it's bash). APP_ID ties this folder to one app."
      echo "# Hand-edit settings (kept by --configure): WAYLAND_UNRESTRICTED=1, PIPEWIRE=1,"
      echo "# ETC_EXTRA=( name ... ), STOP_GRACE=seconds, CATEGORIES=\"...\"; see $ME --help."
    fi
    for k in "${MANAGED_KEYS[@]}"; do
      [[ -n ${done_keys[$k]-} ]] || conf_line "$k"
    done
  } >"$tmp"
  # Both sides in the C locale, so non-ASCII values are quoted the same way.
  want=$(export LC_ALL=C; for k in "${MANAGED_KEYS[@]}"; do conf_line "$k"; done)$'\n'
  # shellcheck disable=SC2016  # expanded by the checking shell
  got=$(env -i LC_ALL=C /bin/bash --noprofile --norc -c "$(declare -f conf_line)"'
        source "$1" >/dev/null 2>&1; shift; for k in "$@"; do conf_line "$k"; done' \
        _ "$tmp" "${MANAGED_KEYS[@]}" 2>/dev/null)$'\n' || true
  if ! /bin/bash -n "$tmp" 2>/dev/null; then
    rm -f -- "$tmp"
    die "couldn't update $CONF: the result would not be valid bash (a multi-line ${replaced[*]:-setting} assignment?). Edit or remove those lines by hand, then try again."
  fi
  if [[ $got != "$want" ]]; then
    rm -f -- "$tmp"
    key=$(diff <(printf '%s' "$want") <(printf '%s' "$got") | sed -n 's/^< \([A-Z_]*\)=.*/\1/p' | head -n1 || true)
    die "couldn't update $CONF: the ${key:-managed} setting there isn't a plain one-line KEY=value (a multi-line or conditional assignment?). Edit or remove those lines by hand, then try again."
  fi
  chmod 0644 "$tmp"
  mv -f -- "$tmp" "$CONF"
}

# What a network interface likely is, from its name (for the setup question).
iface_hint() {
  case $1 in
    wl*)                      echo "Wi-Fi: its local network" ;;
    en*|eth*)                 echo "wired: its local network" ;;
    ww*)                      echo "mobile broadband" ;;
    tailscale*)               echo "Tailscale VPN: your tailnet's machines" ;;
    CloudflareWARP|warp*)     echo "Cloudflare WARP / One: what it routes" ;;
    wg*)                      echo "WireGuard VPN" ;;
    zt*)                      echo "ZeroTier VPN" ;;
    tun*|tap*)                echo "VPN (OpenVPN or similar)" ;;
    ppp*)                     echo "PPP link (dial-up, mobile or VPN)" ;;
    docker*|br-*)             echo "Docker containers" ;;
    podman*|cni*)             echo "Podman containers" ;;
    virbr*)                   echo "libvirt virtual machines" ;;
    lxdbr*|incusbr*)          echo "LXD / Incus containers" ;;
    vboxnet*)                 echo "VirtualBox virtual machines" ;;
    vmnet*)                   echo "VMware virtual machines" ;;
    *)                        echo "network interface" ;;
  esac
}
# This computer's network interfaces: "NAME<TAB>its networks" (not lo, not
# container ends veth*).
list_interfaces() {
  ip -j address show 2>/dev/null | "$PYTHON" -I -S -c '
import ipaddress, json, sys
for i in json.load(sys.stdin):
    name = i.get("ifname", "")
    if name == "lo" or name.startswith("veth"):
        continue
    nets = []
    for a in i.get("addr_info", []):
        try:
            n = ipaddress.ip_network((a["local"], a["prefixlen"]), strict=False)
        except (KeyError, ValueError, TypeError):
            continue
        if not n.is_link_local:
            nets.append(str(n))
    print(name + "\t" + (" ".join(dict.fromkeys(nets)) if nets else "(no address now)"))
' || true
}
# Setup question 6, choice 3: which networks (NETWORK_ALLOW).
ask_networks() {
  local names=() nets=() words=() line i a w ok cur
  while IFS=$'\t' read -r line a; do names+=("$line"); nets+=("$a"); done < <(list_interfaces)
  echo
  echo "   Networks of this computer (what the app can reach through each):"
  for i in "${!names[@]}"; do
    printf '     %d) %-15s %-40s %s\n' $((i + 1)) "${names[i]}" "$(iface_hint "${names[i]}")" "${nets[i]}"
  done
  echo "   What a VPN leads to is read from its routes each time the app starts."
  if [[ $NETWORK == isolated ]]; then cur="${names[*]}"; else cur="${NETWORK_ALLOW[*]-}"; fi
  while :; do
    read -r -p "   Allow which? (numbers or names, separated by spaces) [${cur:-none}]: " a || a=""
    [[ -n $a ]] || a=$cur
    NETWORK_ALLOW=(); ok=1
    read -r -a words <<<"$a"
    for w in "${words[@]}"; do
      if [[ $w =~ ^[0-9]+$ ]] && (( w >= 1 && w <= ${#names[@]} )); then NETWORK_ALLOW+=("${names[w - 1]}")
      elif [[ $w =~ ^[A-Za-z0-9._@-]{1,15}$ && ! $w =~ ^[0-9]+$ ]]; then NETWORK_ALLOW+=("$w")
      else echo "   '$(printable "$w")' is neither a number from the list nor an interface name."; ok=0; break
      fi
    done
    (( ok )) && break
  done
  if (( ${#NETWORK_ALLOW[@]} == 0 )); then
    echo "   None picked: the app gets the public internet only."
  fi
}

run_setup() {   # $1 = suggested name
  local a cur suggested=${1:-}
  [[ -n $NAME ]] || NAME=${suggested:-$FOLDER_NAME}
  echo
  echo "Press Enter to keep the value in [brackets]. Answers are saved to sandbox.conf."
  echo
  echo "1. Name shown in the app menu and in notifications."
  read -r -p "   Name [$NAME]: " a || a=""
  a=$(printf '%s' "$a" | LC_ALL=C tr -cd 'A-Za-z0-9 ._()+-' | head -c 60)
  NAME=${a:-$NAME}
  echo
  echo "2. ssh-agent: lets the app log in to servers with the keys loaded in your"
  echo "   agent. While running it can USE those keys (not copy them)."
  ask_yn SSH_AGENT "   Forward your ssh-agent?"
  echo
  echo "3. Audio: sound output AND microphone access (the PulseAudio socket, which"
  echo "   PipeWire provides too). The app can also record what other apps play."
  echo "   Cameras and screen-sharing streams stay out of reach unless you add"
  echo "   PIPEWIRE=1 to sandbox.conf."
  ask_yn AUDIO "   Allow audio?"
  echo
  echo "4. GPU acceleration: smoother graphics; exposes the GPU driver to the app."
  ask_yn GPU "   Allow GPU acceleration?"
  echo
  echo "5. Extra arguments passed to the app on every launch (space-separated)."
  echo "   Electron apps: --ozone-platform=wayland helps older versions use Wayland."
  cur="${EXTRA_ARGS[*]-}"
  read -r -p "   Extra arguments [${cur:-none}] (type - for none): " a || a=""
  if [[ $a == - ]]; then EXTRA_ARGS=()
  elif [[ -n $a ]]; then read -r -a EXTRA_ARGS <<<"$a"
  fi
  echo
  cat <<'EOF'
6. Network. What the app can reach:

   1) No network connectivity

   2) Public internet only (recommended)
      Websites, online services and APIs, its own updates, outgoing SSH to
      servers on the internet. Nothing else: not this computer (not even
      services that listen on its network addresses), not devices on your
      local network (router, NAS, printers), and not the private networks
      behind your VPNs (Tailscale, WireGuard, corporate networks: anything at
      a private address). Its internet traffic takes this computer's normal
      route, so it goes through a full-tunnel VPN (such as Cloudflare WARP)
      when one is on.

   3) Specific networks
      The public internet, plus the networks you pick next: for example your
      Wi-Fi's local network, or the machines on your Tailscale tailnet. Still
      not this computer's localhost (127.0.0.1).

   4) All networks (+localhost)
      This computer's network exactly as it is, like a normal program: every
      network, and everything on localhost - databases, development servers,
      Docker or Podman APIs, other apps' local control ports (many accept
      anyone who connects, with no password). Also this computer's "abstract"
      sockets (local services that don't use a file). Where XWayland runs,
      that includes its X11 socket, through which the app could read and type
      into other X11 windows, such as a terminal - as good as running
      commands outside the sandbox. A D-Bus bus listening on such a socket
      would let it start programs outside the sandbox too. Only for an app
      that really needs to talk to something running on this computer.

   In 1, 2 and 3 nothing can connect in to the app, and ports it opens never
   clash with ports in use outside it. 2 and 3 need nft (package nftables).

EOF
  local cur n
  while :; do
    case $NETWORK in none) cur=1 ;; internet) cur=2 ;; selected|isolated) cur=3 ;; *) cur=4 ;; esac
    read -r -p "   Network [$cur]: " a || a=""
    case ${a:-$cur} in
      1) n=none ;; 2) n=internet ;; 3) n=selected ;; 4) n=all ;;
      *) echo "   Please answer 1, 2, 3 or 4."; continue ;;
    esac
    if [[ ($n == internet || $n == selected) ]] && ! find_nft; then
      echo "   That needs nft, which isn't installed (sudo apt install nftables)."
      echo "   Install it and answer again, or choose 1 or 4."
      NETWORK=none                          # what Enter picks now
      continue
    fi
    if [[ $n == selected ]]; then ask_networks; fi
    NETWORK=$n
    break
  done
  echo
  echo "7. Downloads folder: share YOUR Downloads folder (${DL_HOST:-~/Downloads}) with the"
  echo "   app, so its file dialogs can open files from it and save files into it."
  echo "   The app can then read EVERY file in it, and add, change or delete files"
  echo "   there (it could, for example, alter an installer you download later)."
  echo "   Inside, it is /host/Downloads (\"Downloads\" in file dialogs), apart from"
  echo "   the app's own home folder. Nothing else of your files becomes visible."
  ask_yn DOWNLOADS "   Share your Downloads folder?"
  write_conf
  LABEL="$NAME"
  echo
  echo "Saved $CONF"
  warn_old_kwin_clipboard
}

# Setup-time check (first run and --configure only, never at launch): KWin before
# 6.8 still offers the clipboard-manager protocol (data control) to sandboxed
# clients, so the restricted Wayland socket doesn't keep the app from reading
# the clipboard at any time there. Only in a KDE session, and only from the
# version kwin_wayland reports (found on your PATH, run only if it really lives
# under /usr, with a 5 s limit); says nothing if that can't be found or read.
# A version like "6.8" counts as 6.8.0.
warn_old_kwin_clipboard() {
  local kwin ver
  [[ $WAYLAND_UNRESTRICTED != 1 && :${XDG_CURRENT_DESKTOP:-}: == *:[Kk][Dd][Ee]:* ]] || return 0
  kwin=$(command -v kwin_wayland) || return 0
  kwin=$(readlink -f -- "$kwin") || return 0
  [[ $kwin == "$KWIN_TRUSTED_PREFIX"* && -x $kwin ]] || return 0
  ver=$(timeout 5 "$kwin" --version </dev/null 2>/dev/null 6>&- 8>&- 9>&- | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n1) || true
  [[ -n $ver ]] || return 0
  [[ $ver == *.*.* ]] || ver+=.0
  [[ $(printf '%s\n' 6.8.0 "$ver" | sort -V | head -n1) != 6.8.0 ]] || return 0
  cat <<EOF

Note about the clipboard: this desktop runs KWin $ver. Before 6.8, KWin gives
sandboxed apps the clipboard-manager protocol (data control) too, so this app
can read and replace your clipboard at any time, even when none of its windows
has focus. KWin 6.8 and newer don't offer it to sandboxed apps. There is nothing
to configure here: it goes away when your desktop is updated.
EOF
}

offer_menu_entry() {
  local add=1
  if [[ -f $DESKTOP_FILE ]]; then
    ask_yn add "Update the app menu entry to match?"
  else
    ask_yn add "Add \"$NAME (sandboxed)\" to the app menu?"
  fi
  if [[ $add == 1 ]]; then "$SELF" --dir "$DIR" --install-desktop 6>&- 8>&- 9>&- || true; fi
}

# --- is bubblewrap safe to use? ------------------------------------------------------
# A self-built bubblewrap in /usr/local/bin wins over the distro's /usr/bin one
# (useful while your distro has no fixed package).
BWRAP=""
check_bwrap() {
  local ver t
  if [[ -x /usr/local/bin/bwrap ]]; then BWRAP=/usr/local/bin/bwrap
  else BWRAP="$(command -v bwrap)" || die "bubblewrap is not installed (apt/dnf/pacman install bubblewrap)"
  fi
  if [[ -u $BWRAP || -g $BWRAP ]]; then
    die "$BWRAP is setuid/setgid. That mode is unsafe and unsupported since 0.12.0; refusing."
  fi
  ver="$("$BWRAP" --version 2>/dev/null | awk '{print $2}')"

  # Can it make a sandbox at all? (Ubuntu's AppArmor blocks user namespaces for
  # programs without a profile.) Also keeps the escape test below honest: a
  # bubblewrap that can't start would otherwise "pass" it.
  if ! "$BWRAP" --unshare-all --ro-bind / / -- /bin/true >/dev/null 2>&1; then
    die "bubblewrap at $BWRAP can't create a sandbox (on Ubuntu: AppArmor needs a profile allowing it). Test: $BWRAP --unshare-all --ro-bind / / true"
  fi

  # Behavioural test for CVE-2026-87766 (symlink escape during setup). This is
  # what really matters: it catches unpatched builds whatever their version
  # number says, including distro updates that later reverted the fix.
  t="$(mktemp -d)"
  mkdir "$t/probe" "$t/canary"
  ln -s "/oldroot$t/canary" "$t/probe/link"
  "$BWRAP" --bind "$t/probe" /probe --dir /probe/link/escaped -- /nonexistent >/dev/null 2>&1 || true
  if [[ -e $t/canary/escaped ]]; then
    rm -rf -- "$t"
    die "bubblewrap $ver can be tricked into writing outside the sandbox (CVE-2026-87766). Update bubblewrap to $MIN_BWRAP or newer; refusing to run."
  fi
  rm -rf -- "$t"

  if [[ "$(printf '%s\n' "$MIN_BWRAP" "$ver" | sort -V | head -n1)" != "$MIN_BWRAP" ]]; then
    if [[ $BWRAP_ALLOW_BACKPORT != 1 && $INTERACTIVE == 1 ]]; then
      echo "bubblewrap $ver is older than $MIN_BWRAP, but it passed the sandbox-escape test."
      echo "That usually means your distro backported the fix (Ubuntu and RHEL do this)."
      ask_yn BWRAP_ALLOW_BACKPORT "Allow this bubblewrap for this app? (saved to sandbox.conf)"
      if [[ $BWRAP_ALLOW_BACKPORT == 1 && -f $CONF ]]; then write_conf; fi
    fi
    if [[ $BWRAP_ALLOW_BACKPORT == 1 ]]; then
      echo "sandbox: bubblewrap $ver is older than $MIN_BWRAP but passed the escape test (allowed)" >&2
    else
      die "bubblewrap $ver is older than $MIN_BWRAP. Update it, or allow it in sandbox.conf (BWRAP_ALLOW_BACKPORT=1) if your distro backports security fixes."
    fi
  fi
}
# --- --uninstall: remove this folder's sandbox -------------------------------------------
make_deletable() {   # read-only or unreadable folders (e.g. Go's module cache) would stop rm -rf
  if [[ -d $1 && ! -L $1 ]]; then
    # one at a time, before find goes into it: a mode-000 folder can then be entered
    find "$1" -type d ! -perm -u=rwx -exec chmod u+rwx -- {} \; 2>/dev/null || true
  fi
}
if [[ $MODE == remove ]]; then
  [[ -f $CONF ]] || die "no sandbox in $DIR (no sandbox.conf); nothing to uninstall"
  [[ $INTERACTIVE == 1 ]] || die "--uninstall needs a terminal: it asks before deleting anything"
  exec 9>>"$INSTANCE_LOCK"
  flock -n 9 || die "$LABEL is running; stop it first ($ME --dir '$DIR' --stop)"
  exec 8>>"$USE_LOCK"
  flock -x -n 8 || die "a --shell session or another command is using this sandbox; close it first"

  keep_file=""
  shopt -s nullglob nocaseglob
  for f in "$APP_DIR"/*.appimage; do       # newest real file (symlinks ignored)
    [[ -f $f && ! -L $f ]] || continue
    if [[ -z $keep_file || $f -nt $keep_file ]]; then keep_file=$f; fi
  done
  shopt -u nullglob nocaseglob
  size() { if [[ -e $1 ]]; then du -sh -- "$1" 2>/dev/null | cut -f1; else echo "none"; fi; }

  echo "Uninstall the $LABEL sandbox in $DIR"
  echo "  menu entry: $( [[ -f $DESKTOP_FILE ]] && echo "$DESKTOP_FILE" || echo none )"
  echo "  app/:       the AppImage(s) and update files ($(size "$APP_DIR"))"
  echo "  home/:      everything the app saved: settings, logins, any repos you put there ($(size "$SBX_HOME"))"
  echo "  also:       sandbox.conf, icon, log"
  echo
  keep=1
  if [[ -n $keep_file ]]; then
    ask_yn keep "Keep $(printable "$(basename "$keep_file")") in this folder, so you can set it up again later?"
  else
    keep=0
  fi
  echo "Delete home/ too? This can't be undone."
  read -r -p "Type delete to delete it; anything else keeps it: " a || a=""
  del_home=0; [[ $a == delete ]] && del_home=1
  go=0
  ask_yn go "Uninstall now?"
  [[ $go == 1 ]] || { echo "Nothing changed."; exit 1; }

  failed=()
  if entry_names_dir "$OLD_DESKTOP_FILE" "$DIR"; then rm -f -- "$OLD_DESKTOP_FILE" || failed+=("the menu entry"); fi
  rm -f -- "$DESKTOP_FILE" "$DIR/icon.png" "$DIR/icon.svg" || failed+=("the menu entry or icon")
  refresh_menu
  kept=""
  if [[ $keep == 1 ]]; then
    # The name came from app/ (app-writable): keep it under a plain version of it.
    base=$(printf '%s' "${keep_file##*/}" | LC_ALL=C tr -c 'A-Za-z0-9._+-' '_')
    stem=${base%.*}; ext=${base##*.}; kept=$DIR/$base; n=1
    while [[ -e $kept || -L $kept ]]; do kept="$DIR/$stem-$n.$ext"; n=$((n + 1)); done
    mv -T -- "$keep_file" "$kept" || { failed+=("keeping the AppImage (app/ was left as it is)"); kept=""; keep=2; }
  fi
  if [[ $keep != 2 ]]; then                  # never delete the file you chose to keep
    make_deletable "$APP_DIR"
    rm -rf -- "$APP_DIR" || failed+=("app/")
  fi
  if [[ $del_home == 1 ]]; then
    make_deletable "$SBX_HOME"
    rm -rf -- "$SBX_HOME" || failed+=("home/")
  fi
  rm -f -- "$LOG" "$LOG.old" "$DIR/.sandbox-resolv.conf" "$DIR/.sandbox-openssh.config" \
           "$DIR/.sandbox-machine-id" "$DIR/.sandbox-user-dirs.dirs" "$PID_PATH" || failed+=("log/helper files")
  rm -rf -- "$DIR/.sandbox-ssh_config.d" || failed+=(".sandbox-ssh_config.d")

  echo
  if (( ${#failed[@]} > 0 )); then
    echo "Uninstall incomplete. Couldn't remove:"
    printf '  - %s\n' "${failed[@]}"
    echo "sandbox.conf was kept: fix the problem, then run $ME --uninstall here again."
    exit 1
  fi
  rm -f -- "$CONF"
  rm -f -- "$INSTANCE_LOCK" "$USE_LOCK"       # last, while still held
  exec 8>&- 9>&-
  echo "Uninstalled."
  if [[ -n $kept ]]; then echo "  Kept: $kept  (run $ME here to set it up again)"; fi
  if [[ $del_home == 0 ]]; then echo "  Kept: $SBX_HOME  (the app's data; delete it yourself when you're sure)"; fi
  if rmdir -- "$DIR" 2>/dev/null; then echo "  Removed the now-empty folder $DIR"; fi
  exit 0
fi

check_bwrap
# pasta (package passt) is required whatever the network setting, so isolation
# is always available. Checked before any setup questions.
command -v pasta >/dev/null || die "pasta is required but not installed: sudo apt install passt"
# The distro's python3 (not a pyenv/venv one first in PATH). It must live under
# /usr: small parts of it run inside the sandbox, which sees only /usr.
PYTHON=""
if [[ -x /usr/bin/python3 ]]; then PYTHON=/usr/bin/python3
elif p=$(command -v python3) && p=$(readlink -f "$p") && [[ $p == /usr/* ]]; then PYTHON=$p
fi
[[ -n $PYTHON ]] || die "python3 (the distro's, under /usr) is required: sudo apt install python3"
# nft (package nftables), for NETWORK=internet: the distro's, like python3.
NFT=""
find_nft() {
  local p
  [[ -z $NFT ]] || return 0
  for p in /usr/sbin/nft /sbin/nft /usr/bin/nft; do
    if [[ -x $p ]]; then NFT=$p; return 0; fi
  done
  if p=$(command -v nft) && p=$(readlink -f "$p") && [[ $p == /usr/* ]]; then NFT=$p; return 0; fi
  return 1
}

# A private folder for this run's temporary files (removed on exit).
WORK="$(mktemp -d "${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}/appimage-sandbox.XXXXXX")"
CLEANUP+=("$WORK")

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
'

# --- display: a Wayland socket the desktop treats as sandboxed -----------------------------
wayland_socket() {   # prints the desktop's Wayland socket, or nothing
  local wl=${WAYLAND_DISPLAY:-}
  [[ -z $wl || $wl == /* ]] || wl="$HOST_RUNDIR/$wl"
  if [[ -n $wl && -S $wl ]]; then printf '%s' "$wl"; fi
}

# Asks the compositor (as a normal Wayland client, from outside the sandbox) to
# accept connections on a new socket and to treat everything connecting there as
# sandboxed: protocol wp_security_context_v1. Speaks the Wayland wire format
# directly, so nothing needs installing. Exit status 3 = the compositor doesn't
# offer the protocol.
# Object ids: 1 wl_display, 2 wl_registry, 4 the manager, 5 the new context;
# 3 and 6 are sync callbacks.
WL_CONTEXT='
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
'

# Adds the display to args. Without WAYLAND_UNRESTRICTED=1 the sandbox only ever
# gets the restricted socket: if that can't be made, the app doesn't start.
# The compositor keeps the socket open until fd 6 closes, i.e. until this script
# exits (fd 6 is never passed into the sandbox).
add_display() {
  local real sock d id rc=0 err
  real=$(wayland_socket)
  if [[ -z $real ]]; then
    [[ $MODE != run ]] || die "no Wayland display found (WAYLAND_DISPLAY='${WAYLAND_DISPLAY:-}'); refusing to run (Wayland only, never X11)."
    return 0
  fi
  if [[ $WAYLAND_UNRESTRICTED == 1 ]]; then
    echo "sandbox: WAYLAND_UNRESTRICTED=1: the app gets the desktop's own Wayland socket" >&2
    sock=$real
  else
    d=$(mktemp -d "$HOST_RUNDIR/appimage-sandbox-wl.XXXXXX")
    CLEANUP+=("$d")
    mkfifo "$d/close"
    exec 6<>"$d/close"
    # KWin requires a non-empty engine name and app id. The app id is never a
    # name the AppImage chose (APP_ID is one): KWin before 6.8 looks it up as a
    # desktop-entry name and lets the client use the privileged protocols that
    # entry asks for (X-KDE-Wayland-Interfaces: fake input, screen capture ...).
    # A fixed prefix plus a hash of the folder path names only the menu entry
    # this script writes for the folder (--install-desktop), which never asks
    # for any; KWin takes the windows' icon from it. KWin uses this id for the
    # windows, not the one the app sets.
    id=$(sandbox_app_id "$DIR")
    err=$("$PYTHON" -I -c "$WL_CONTEXT" "$real" "$d/wayland" "$d/close" \
            appimage-sandbox "$id" "$(basename "$d")" 2>&1 </dev/null 6>&- 8>&- 9>&-) || rc=$?
    if (( rc != 0 )); then
      exec 6>&-
      err=$(printf '%s' "$err" | tail -n 1 | LC_ALL=C tr -c '[:print:]' ' ' | head -c 300)
      if (( rc == 3 )); then
        err="this desktop can't give sandboxed apps their own restricted Wayland socket (no wp_security_context_v1)"
      else
        err="couldn't set up the restricted Wayland socket: $err"
      fi
      if [[ $MODE == run ]]; then
        die "$err; refusing to hand the app the desktop's own socket. To allow that anyway, add WAYLAND_UNRESTRICTED=1 to $CONF (the app could then read the clipboard at any time)."
      fi
      notify "$err; continuing without a display"
      return 0
    fi
    sock=$d/wayland
  fi
  args+=(--ro-bind "$sock" "$RUNDIR/wayland-0"
         --setenv WAYLAND_DISPLAY wayland-0
         --setenv XDG_SESSION_TYPE wayland
         --setenv MOZ_ENABLE_WAYLAND 1
         --setenv ELECTRON_OZONE_PLATFORM_HINT wayland
         --setenv QT_QPA_PLATFORM wayland
         --setenv GDK_BACKEND wayland
         --setenv SDL_VIDEODRIVER wayland)
}

# Shares your Downloads folder, read and write, at /host/Downloads inside
# (DOWNLOADS=1): outside the sandbox's home, so it is plainly not the app's own.
# Only the app and --shell get it, never the short helper sandboxes. If it can't
# be shared safely, the app starts without it (with a notice).
add_downloads() {
  [[ $DOWNLOADS == 1 ]] || return 0
  local why="" dirs
  if [[ -z $DL_HOST ]]; then why="no Downloads folder found"
  elif [[ $DL_HOST == / || $DL_HOST == "$HOME_REAL" || $HOME_REAL == "$DL_HOST"/* ]]; then
    why="$DL_HOST is (or contains) your home folder"
  elif [[ $DL_HOST == "$DIR"/* ]]; then why="$DL_HOST is inside this app folder"
  fi
  if [[ -n $why ]]; then
    notify "not sharing your Downloads folder with $LABEL: $why"
    return 0
  fi
  # A read-only user-dirs.dirs naming it, so file dialogs list it as Downloads
  # and apps save downloads there by default.
  dirs="${XDG_RUNTIME_DIR:+$XDG_RUNTIME_DIR/appimage-sandbox-user-dirs.dirs}"
  dirs=${dirs:-$DIR/.sandbox-user-dirs.dirs}
  write_atomic "$dirs" "XDG_DOWNLOAD_DIR=\"$HOST_DOWNLOADS_IN\""$'\n'
  args+=(--bind "$DL_HOST" "$HOST_DOWNLOADS_IN"
         --ro-bind "$dirs" "$HOME/.config/user-dirs.dirs")
}

# --- the main sandbox --------------------------------------------------------------------
# The app does not see your /etc, only these entries of it (names or patterns,
# relative to /etc): what programs commonly need to run, and nothing that tends
# to hold secrets (no apt/, environment, fstab, netrc, npmrc, profile.d ...).
# Add more per app with ETC_EXTRA in sandbox.conf.
ETC_ALLOW=(
  passwd group nsswitch.conf hosts host.conf gai.conf hostname protocols services networks shells
  resolv.conf
  localtime timezone locale.conf default/locale locale.alias
  ld.so.cache ld.so.conf ld.so.conf.d
  ssl pki/tls pki/ca-trust pki/java ca-certificates ca-certificates.conf crypto-policies gnutls
  fonts alternatives os-release lsb-release debian_version mtab
  mime.types mailcap magic magic.mime xdg terminfo
  bash.bashrc bashrc inputrc nanorc vimrc vim
  gitconfig gitattributes ssh/ssh_config ssh/ssh_known_hosts
  'python*' 'java*'
  vulkan glvnd OpenCL drirc
  pulse pipewire alsa asound.conf
  gtk-2.0 gtk-3.0 gtk-4.0
)
# Files shared from /etc that you can read only because of a group you belong to
# (e.g. /etc/ssl/private with group ssl-cert). The sandbox keeps your groups
# (an unprivileged sandbox can't drop them), so it could read them too.
# Prints "d PATH" (a folder only such a group may enter) or "f PATH", NUL-separated.
group_only_paths() {   # group_only_paths PATH...
  local kind gid p IFS=$' \t\n'
  local -A mine=()
  for gid in $(id -G); do mine[$gid]=1; done
  (( $# )) || return 0
  while IFS= read -r -d '' kind && IFS= read -r -d '' p; do
    gid=${kind#* }
    [[ -n ${mine[$gid]-} ]] && printf '%s\0%s\0' "${kind%% *}" "$p"
  done < <(find "$@" \( -type d ! -perm -o=x -perm -g=x -printf 'd %G\0%p\0' -prune \) -o \
                     \( -type f ! -perm -o=r -perm -g=r -printf 'f %G\0%p\0' \) 2>/dev/null)
}
# Writes CONTENT to FILE through a new file renamed into place: a sandbox that
# already has FILE mounted keeps the copy it started with.
write_atomic() {   # write_atomic FILE CONTENT
  local tmp
  tmp=$(mktemp "$1.new.XXXXXX")
  printf '%s' "$2" >"$tmp"
  chmod 0644 -- "$tmp"
  mv -f -- "$tmp" "$1"
}
etc_args() {   # etc_args ARRAY-NAME: appends the sandbox's /etc to that array
  local -n _to=$1
  local e p mid kind IFS= shared=()
  _to+=(--tmpfs /etc)
  shopt -s nullglob
  for e in "${ETC_ALLOW[@]}" "${ETC_EXTRA[@]}"; do
    if [[ -z $e || $e == /* || $e == *..* ]]; then
      notify "ignoring '$(printable "$e")' in the /etc list: entries are names inside /etc, like krb5.conf"
      continue
    fi
    # shellcheck disable=SC2231  # unquoted on purpose: entries may be patterns (IFS is empty)
    for p in /etc/$e; do
      # A symlink is recreated as it is (e.g. localtime, os-release, resolv.conf);
      # a file or folder is shared read-only.
      if [[ -L $p ]]; then _to+=(--symlink "$(readlink "$p")" "$p")
      elif [[ -e $p ]]; then _to+=(--ro-bind "$p" "$p"); shared+=("$p"); fi
    done
  done
  shopt -u nullglob
  # Hidden again: what only a group membership lets you read (an empty folder
  # or file in its place).
  while IFS= read -r -d '' kind && IFS= read -r -d '' p; do
    if [[ $kind == d ]]; then _to+=(--tmpfs "$p" --remount-ro "$p")
    else _to+=(--ro-bind /dev/null "$p"); fi
  done < <(group_only_paths "${shared[@]}")
  # machine-id: not this computer's. A stable id of its own for this app folder.
  if [[ -s /etc/machine-id ]]; then
    if [[ -d $HOST_RUNDIR && -w $HOST_RUNDIR ]]; then
      mid="$HOST_RUNDIR/appimage-sandbox-machine-id.$(printf '%s' "$DIR" | sha256sum | cut -c1-8)"
    else
      mid="$DIR/.sandbox-machine-id"
    fi
    write_atomic "$mid" "$({ cat /etc/machine-id; printf '%s' "$DIR"; } | sha256sum | cut -c1-32)"$'\n'
    _to+=(--ro-bind "$mid" /etc/machine-id)
  fi
}
# A user-owned, read-only copy of FILE (ssh refuses root-owned Include files,
# and root's files show up as owned by "nobody" inside). Updated atomically:
# other running sandboxes use the same copy.
user_copy() {   # user_copy FILE COPY
  local tmp
  if ! cmp -s -- "$1" "$2"; then
    tmp=$(mktemp "$2.new.XXXXXX")
    cat -- "$1" >"$tmp"
    chmod 0644 -- "$tmp"                 # ssh also refuses group-writable ones
    mv -f -- "$tmp" "$2"
  fi
}
# PATH for the script's own commands inside a sandbox: the system's only
# (home/.local/bin is app-writable).
SYS_PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
# Sets args (the app and --shell) and hargs (the short helper sandboxes:
# identifying the installed AppImage, reading its menu data, --add-ssh-host).
# Helpers get no GPU, network, ssh-agent or audio, and the system's PATH.
build_args() {
  local d n s agent rc_target v priv=()
  args=(
    --unshare-all                      # new user/pid/ipc/uts/cgroup/network namespaces
    --die-with-parent
    --new-session                      # nothing inside can inject keystrokes into a terminal
    --clearenv                         # don't leak host env (tokens, DISPLAY, ...)
    --ro-bind /usr /usr
  )
  for d in /bin /sbin /lib /lib32 /lib64 /libx32; do      # usrmerge symlinks or dirs
    if [[ -L $d ]]; then args+=(--symlink "$(readlink "$d")" "$d")
    elif [[ -d $d ]]; then args+=(--ro-bind "$d" "$d"); fi
  done
  args+=(
    --tmpfs /tmp
    --tmpfs /var --dir /var/tmp --symlink ../run /var/run
    --tmpfs /run --perms 0700 --dir "$RUNDIR"
    --bind "$SBX_HOME" "$HOME"         # the only writable host locations
    --bind "$APP_DIR"  "$APP_IN"
    --proc /proc
    --dev /dev
    --tmpfs /dev/shm
  )
  etc_args args                        # a chosen part of /etc, not all of it
  args+=(
    # /sys: only the device information programs need (the set Flatpak shares),
    # not the kernel, firmware, module or cgroup trees.
    --tmpfs /sys
    --ro-bind-try /sys/block /sys/block
    --ro-bind-try /sys/bus /sys/bus
    --ro-bind-try /sys/class /sys/class
    --ro-bind-try /sys/dev /sys/dev
    --ro-bind-try /sys/devices /sys/devices
    --remount-ro /sys
  )
  if [[ $GPU == 1 ]]; then
    priv+=(--dev-bind-try /dev/dri /dev/dri)
    for n in /dev/nvidia*; do [[ -e $n ]] && priv+=(--dev-bind "$n" "$n"); done
  fi

  # /etc/resolv.conf is often a symlink into /run (systemd-resolved, NetworkManager)
  rc_target="$(readlink -f /etc/resolv.conf || true)"
  if [[ $NETWORK == all ]]; then
    priv+=(--share-net --ro-bind-try /run/systemd/resolve /run/systemd/resolve)
    if [[ $rc_target == /run/* && -e $rc_target ]]; then
      priv+=(--ro-bind "$rc_target" "$rc_target")
    fi
  elif own_net; then
    # Own network namespace (pasta connects it to the internet when the app runs).
    # DNS goes to an address that pasta forwards to your normal resolver.
    # (Written atomically: running sandboxes keep the copy they started with,
    # which matters when folders use different DNS_FORWARD_ADDR values.)
    local resolv="${XDG_RUNTIME_DIR:+$XDG_RUNTIME_DIR/appimage-sandbox-resolv.conf}"
    resolv=${resolv:-$DIR/.sandbox-resolv.conf}
    write_atomic "$resolv" "nameserver $DNS_FORWARD_ADDR"$'\n'
    args+=(--ro-bind "$resolv" "${rc_target:-/etc/resolv.conf}")
  fi

  # ssh refuses Include'd config files (Ubuntu's ssh_config includes
  # ssh_config.d/*.conf) unless they're owned by root or by you, and inside the
  # sandbox root's files show up as owned by "nobody". So the sandbox gets your
  # own read-only copies.
  if [[ -d /etc/ssh/ssh_config.d ]]; then
    local sshd f
    sshd="${XDG_RUNTIME_DIR:+$XDG_RUNTIME_DIR/appimage-sandbox-ssh_config.d}"
    sshd=${sshd:-$DIR/.sandbox-ssh_config.d}
    mkdir -p -- "$sshd"
    chmod 0755 -- "$sshd"
    for f in /etc/ssh/ssh_config.d/*; do
      [[ -f $f && -r $f ]] || continue
      user_copy "$f" "$sshd/$(basename -- "$f")"
    done
    for f in "$sshd"/*; do                   # drop files no longer on the host
      [[ $f != *.new.?????? ]] || continue   # another launch's copy, being written
      if [[ -e $f && ! -e /etc/ssh/ssh_config.d/$(basename -- "$f") ]]; then rm -f -- "$f"; fi
    done
    args+=(--ro-bind "$sshd" /etc/ssh/ssh_config.d)
  fi
  # The same for Red Hat style crypto policies: ssh_config.d/50-redhat.conf
  # includes this file, a symlink into /usr/share/crypto-policies. bwrap can't
  # mount onto a symlink, so the copy goes where it points.
  local cp_link=/etc/crypto-policies/back-ends/openssh.config cp_target cp_copy
  if [[ -e $cp_link ]]; then
    cp_target=$(readlink -f -- "$cp_link" || true)
    if [[ -f $cp_target && -r $cp_target && ($cp_target == /usr/* || $cp_target == /etc/crypto-policies/*) ]]; then
      cp_copy="${XDG_RUNTIME_DIR:+$XDG_RUNTIME_DIR/appimage-sandbox-openssh.config}"
      cp_copy=${cp_copy:-$DIR/.sandbox-openssh.config}
      user_copy "$cp_target" "$cp_copy"
      args+=(--ro-bind "$cp_copy" "$cp_target")
    else
      notify "not adjusting $cp_link (it points to $(printable "$cp_target")); ssh inside may refuse it"
    fi
  fi

  args+=(
    --setenv HOME "$HOME"
    --setenv USER "$USER_NAME"
    --setenv LOGNAME "$USER_NAME"
    --setenv SHELL /bin/bash
    --setenv PATH "$HOME/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
    --setenv XDG_RUNTIME_DIR "$RUNDIR"
    --setenv TMPDIR "$HOME/.cache/tmp-other"   # the app's own is .cache/tmp (set for run mode)
    --setenv LANG "${LANG:-C.UTF-8}"
    --setenv APPIMAGE_SANDBOX 1
    --chdir "$HOME"
  )
  for v in LANGUAGE LC_ALL LC_CTYPE LC_MESSAGES LC_TIME LC_NUMERIC LC_MONETARY TZ \
           TERM COLORTERM XDG_CURRENT_DESKTOP XDG_SESSION_DESKTOP DESKTOP_SESSION \
           KDE_FULL_SESSION KDE_SESSION_VERSION GTK_THEME XCURSOR_THEME XCURSOR_SIZE \
           QT_SCALE_FACTOR GDK_SCALE GDK_DPI_SCALE \
           XDG_ACTIVATION_TOKEN DESKTOP_STARTUP_ID; do   # launch feedback + focus on KDE
    if [[ -n ${!v:-} ]]; then args+=(--setenv "$v" "${!v}"); fi
  done

  # Display: Wayland only. DISPLAY/XAUTHORITY are never passed in, no X11 socket.
  # Checked here so a launch fails before any questions; the socket itself is
  # added by add_display, only for the app and --shell.
  if [[ ${XDG_SESSION_TYPE:-} == x11 && $MODE == run ]]; then
    die "this is an X11 session; refusing to run (Wayland only). Log into a Plasma (Wayland) session."
  fi
  if [[ $MODE == run && -z $(wayland_socket) ]]; then
    die "no Wayland display found (WAYLAND_DISPLAY='${WAYLAND_DISPLAY:-}'); refusing to run (Wayland only, never X11)."
  fi

  if [[ $SSH_AGENT == 1 ]]; then
    agent=""
    for s in "${SSH_AUTH_SOCK:-}" "$HOST_RUNDIR/ssh-agent.socket" "$HOST_RUNDIR/openssh_agent" \
             "$HOST_RUNDIR/gcr/ssh" "$HOST_RUNDIR/keyring/ssh"; do
      if [[ -n $s && -S $s ]]; then agent=$s; break; fi
    done
    if [[ -n $agent ]]; then
      priv+=(--ro-bind "$agent" "$RUNDIR/ssh-agent.sock" --setenv SSH_AUTH_SOCK "$RUNDIR/ssh-agent.sock")
    elif [[ $MODE == run ]]; then
      notify "no ssh-agent found; SSH logins from $LABEL won't have your keys"
    fi
  fi

  # Audio: the PulseAudio socket (PipeWire provides one through pipewire-pulse).
  # Unlike the PipeWire socket it doesn't expose cameras, screen-sharing
  # streams or control over other apps' streams' wiring; PIPEWIRE=1 adds that one.
  if [[ $AUDIO == 1 ]]; then
    if [[ -S $HOST_RUNDIR/pulse/native ]]; then
      priv+=(--ro-bind "$HOST_RUNDIR/pulse/native" "$RUNDIR/pulse/native"
             --setenv PULSE_SERVER "unix:$RUNDIR/pulse/native")
    elif [[ $MODE == run && $PIPEWIRE != 1 ]]; then
      notify "no PulseAudio socket ($HOST_RUNDIR/pulse/native), so $LABEL gets no sound. On PipeWire, install pipewire-pulse; or give it the PipeWire socket itself with PIPEWIRE=1 in $CONF"
    fi
  fi
  if [[ $PIPEWIRE == 1 && -S $HOST_RUNDIR/pipewire-0 ]]; then
    priv+=(--ro-bind "$HOST_RUNDIR/pipewire-0" "$RUNDIR/pipewire-0")
  fi
  args+=(--remount-ro /etc)              # everything in /etc has been put in place
  hargs=("${args[@]}" --setenv PATH "$SYS_PATH")
  args+=("${priv[@]}")
}

# --- which app is this? ----------------------------------------------------------------------
# Prints "ID <name of the AppImage's .desktop file>" and "NAME <its Name=>".
# shellcheck disable=SC2016  # expanded inside a sandbox, not here
ID_SNIPPET='
"$1" --appimage-extract "*.desktop" >/dev/null || echo "(--appimage-extract exited with status $?)" >&2
# shellcheck disable=SC2012  # runs in the sandbox; the host checks what it prints
d=$(ls squashfs-root/*.desktop 2>/dev/null | head -n1)
if [ -n "$d" ]; then
  printf "ID %s\n" "$(basename "$d" .desktop)"
  printf "NAME %s\n" "$(grep -m1 "^Name=" "$d" | cut -d= -f2-)"
fi
'

parse_identity() {   # parse_identity "<sandbox output>" "<file name>"  ->  R_ID, R_NAME, R_FILEID
  local out=$1 file=$2
  R_ID=$(printf '%s\n' "$out" | sed -n 's/^ID //p' | head -n1 | LC_ALL=C tr -cd 'A-Za-z0-9._-' | head -c 100)
  R_NAME=$(printf '%s\n' "$out" | sed -n 's/^NAME //p' | head -n1 | LC_ALL=C tr -cd 'A-Za-z0-9 ._()+-' | head -c 60)
  # Weaker fallback, used when the AppImage's own details can't be read: the
  # leading letters of the file name.
  R_FILEID=""
  if [[ $file =~ ^([A-Za-z]+) ]]; then R_FILEID="file:${BASH_REMATCH[1],,}"; fi
  if [[ -z $R_ID ]]; then R_ID=$R_FILEID; fi
}

same_app() {   # does the last identified AppImage (R_*) belong to this folder's APP_ID?
  [[ -n $APP_ID && -n $R_ID ]] || return 1
  [[ $R_ID == "$APP_ID" ]] && return 0
  # Folder recorded only by file name earlier: accept the same file name, and
  # learn the real ID if it can be read now.
  [[ $APP_ID == file:* && $R_FILEID == "$APP_ID" ]]
}

# A newly dropped AppImage isn't trusted to belong here yet: inspect it in a
# throwaway sandbox with no network, no home and nothing persistent.
# R_TIMEOUT=1: it didn't finish within HELPER_LIMIT seconds (then left alone).
identify_dropped() {
  local f=$1 d out errf a=() rc=0
  chmod u+x -- "$f"     # your own download, in your own folder
  a=(--unshare-all --die-with-parent --new-session --clearenv
     --ro-bind /usr /usr --proc /proc --dev /dev --tmpfs /tmp
     --ro-bind "$f" /tmp/candidate.AppImage
     --setenv PATH /usr/bin:/bin --setenv HOME /tmp --setenv TMPDIR /tmp --chdir /tmp)
  for d in /bin /sbin /lib /lib32 /lib64 /libx32; do
    if [[ -L $d ]]; then a+=(--symlink "$(readlink "$d")" "$d")
    elif [[ -d $d ]]; then a+=(--ro-bind "$d" "$d"); fi
  done
  etc_args a
  a+=(--remount-ro /etc)
  errf=$(mktemp "$WORK/identify.XXXXXX")
  # Its output is capped (stdout and stderr: 4 KB kept each, the rest of stderr is
  # read and dropped): $WORK is in memory, shared with your desktop's runtime files.
  out=$( { spawn_bwrap "${a[@]}" -- /bin/sh -c "$ID_SNIPPET" sh /tmp/candidate.AppImage \
             </dev/null 2>&1 >&3 3>&- | { head -c 4096 >"$errf"; cat >/dev/null; }; } 3>&1 | head -c 4096) || rc=$?
  # Keep a short, printable excerpt of any error to explain a failed lookup.
  R_ERR=$(head -c 300 -- "$errf" | LC_ALL=C tr -c '[:print:]' ' ' | tr -s ' ')
  rm -f -- "$errf"
  R_TIMEOUT=0
  if (( rc == 128 + 14 )); then R_TIMEOUT=1; fi        # SIGALRM: HELPER_LIMIT ran out
  parse_identity "$out" "$(basename "$f")"
  [[ $R_ID != file:* ]] || R_ERR=${R_ERR:-no .desktop file found inside}
}

# The AppImage already in app/ is only ever touched inside the main sandbox.
identify_installed() {
  local out file
  # shellcheck disable=SC2016
  out=$(spawn_bwrap "${hargs[@]}" -- /bin/sh -c '
ai=$(ls -t /opt/app/*.[Aa]pp[Ii]mage 2>/dev/null | head -n1)
[ -n "$ai" ] || exit 0
chmod u+x "$ai"
printf "FILE %s\n" "$(basename "$ai")"
mkdir -p "$HOME/.cache"; w=$(mktemp -d "$HOME/.cache/identify.XXXXXX"); cd "$w"
set -- "$ai"
'"$ID_SNIPPET"'
cd /; rm -rf "$w"' </dev/null 2>/dev/null | head -c 4096) || true
  file=$(printf '%s\n' "$out" | sed -n 's/^FILE //p' | head -n1)
  parse_identity "$out" "$file"
}

newest_installed() {   # newest regular *.AppImage in app/ (symlinks ignored: app/ is app-writable)
  local f best=""
  shopt -s nullglob nocaseglob
  for f in "$APP_DIR"/*.appimage; do
    [[ -f $f && ! -L $f ]] || continue
    if [[ -z $best || $f -nt $best ]]; then best=$f; fi
  done
  shopt -u nullglob nocaseglob
  printf '%s' "$best"
}

ip_json() {   # ip_json ARGS... -> `ip -j ARGS` output, or [] if it printed nothing (e.g. no IPv6)
  local o; o=$(ip -j "$@" 2>/dev/null); printf '%s' "${o:-[]}"
}
# Run a command in the sandbox (the app or --shell). With its own network
# (internet, selected; also the older isolated), bwrap creates the network namespace; pasta attaches to it from
# outside (it never runs inside the sandbox), and only after pasta succeeded does
# the command start: the helper sends "ok" through a pipe that SBX_START reads
# inside the sandbox. No "ok" (pasta failed, the helper died, ...) = the command
# never starts.
#
# NETWORK=internet: before pasta starts, a packet filter (nftables) is put into
# the sandbox's network namespace, from outside: everything leaving the sandbox
# for a private, link-local, multicast or reserved address, or for any network
# this computer has an address in, is refused at once (the program gets "no
# route to host", or "permission denied" for IPv6), except DNS to
# DNS_FORWARD_ADDR. What's left is the public internet. (pasta gives the sandbox
# this computer's own address; connecting to it reaches the sandbox itself.) Inside, nothing can change the filter: the sandbox's processes have
# no rights over the network namespace (it belongs to the user namespace above
# theirs). The addresses are read once, at launch.
NET_FILTER_GEN='
import ipaddress, json, sys
dns = ipaddress.ip_address(sys.argv[1])
allow_if = set(sys.argv[2:])                      # NETWORK=selected: NETWORK_ALLOW
data = json.load(sys.stdin)                       # {"addr": ip -j address, "route"/"route6": ip -j route}
nets = [ipaddress.ip_network(n) for n in (
    "0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16",
    "172.16.0.0/12", "192.0.0.0/24", "192.0.2.0/24", "192.168.0.0/16", "198.18.0.0/15",
    "198.51.100.0/24", "203.0.113.0/24", "224.0.0.0/4", "240.0.0.0/4",
    "::/127", "::ffff:0:0/96", "64:ff9b::/96", "64:ff9b:1::/48", "100::/64", "2001:db8::/32",
    "fc00::/7", "fe80::/10", "fec0::/10", "ff00::/8")]
allowed = []
for iface in data["addr"]:                         # the networks this computer is in
    if iface.get("ifname") == "lo":
        continue
    for a in iface.get("addr_info", []):
        try:
            n = ipaddress.ip_network((a["local"], a["prefixlen"]), strict=False)
        except (KeyError, ValueError, TypeError):
            continue
        nets.append(n)
        if iface.get("ifname") in allow_if:
            allowed.append(n)
for r in data.get("route", []) + data.get("route6", []):   # what is reached through an allowed interface
    if r.get("dev") not in allow_if or r.get("type", "unicast") not in ("unicast", "local"):
        continue
    try:
        allowed.append(ipaddress.ip_network(r["dst"], strict=False))
    except (KeyError, ValueError):
        pass
never = [ipaddress.ip_network(n) for n in ("0.0.0.0/8", "127.0.0.0/8", "169.254.0.0/16", "224.0.0.0/3",
                                           "::/127", "fe80::/10", "ff00::/8")]
allowed = [n for n in allowed if not any(n.overlaps(x) for x in never)]   # (and "default" never parses)
def elements(version, which=None):
    pool = nets if which is None else which
    return ", ".join(str(n) for n in ipaddress.collapse_addresses(n for n in pool if n.version == version))
def accept(version):
    mine = [n for n in allowed if n.version == version]
    if not mine:
        return ""
    return ("ip" if version == 4 else "ip6") + " daddr { " + elements(version, mine) + " } accept"
fam = "ip" if dns.version == 4 else "ip6"
print(f"""table inet appimage_sandbox {{
  chain out {{
    type filter hook output priority filter; policy accept;
    oifname "lo" accept
    {fam} daddr {dns} udp dport 53 accept
    {fam} daddr {dns} tcp dport 53 accept
    icmpv6 type {{ nd-neighbor-solicit, nd-neighbor-advert, nd-router-solicit }} accept
    {accept(4)}
    {accept(6)}
    ip daddr {{ {elements(4)} }} reject with icmpx type admin-prohibited
    ip6 daddr {{ {elements(6)} }} reject with icmpx type admin-prohibited
  }}
}}""")
'
# Starts pasta from inside the user namespace that owns the sandbox's network
# (with --nft NFT RULES: first loads the filter there).
PASTA_LAUNCHER='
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
'
# Runs as a process substitution: its stdout is the pipe to the sandbox. It is
# moved to fd 3 at once, and no command started here gets fd 3, so the pipe
# closes as soon as this helper ends.
net_helper() {   # net_helper DIR
  local d=$1 pid="" n=0 info=""
  trap - EXIT TERM INT HUP USR1
  set +e
  exec 3>&1 >/dev/null </dev/null 6>&- 7>&- 8>&- 9>&-
  while (( n < 300 )); do
    read -r -d '' info <"$d/info"
    if [[ $info =~ \"child-pid\":\ *([0-9]+) ]]; then pid=${BASH_REMATCH[1]}; break; fi
    sleep 0.1 3>&-
    n=$((n + 1))
  done
  if [[ -z $pid ]]; then echo "couldn't find the sandbox to connect its network" >"$d/error"; exit 1; fi
  # bwrap --dev puts the sandbox's processes one user namespace below the
  # one that owns its network, and pasta needs to act from the owner's. So
  # ask the kernel which user namespace owns the network (NS_GET_USERNS),
  # join it, and start pasta there for that network.
  # -t/-u none: nothing on your computer can connect in; -T/-U none and
  # --no-map-gw: nothing inside can reach your computer's localhost.
  local filter=()
  if [[ -s $d/filter.nft ]]; then filter=(--nft "$NFT" "$d/filter.nft"); fi
  if ! "$PYTHON" -I -c "$PASTA_LAUNCHER" "$pid" "${filter[@]}" \
         --config-net --quiet --no-map-gw -t none -u none -T none -U none \
         --dns-forward "$DNS_FORWARD_ADDR" >"$d/pasta.log" 2>&1 3>&-; then
    { echo "pasta couldn't set up the sandbox's network:"
      grep -v 'syslog' "$d/pasta.log" | tail -n 5; } >"$d/error" 3>&-
    kill -KILL "$pid" 2>/dev/null     # not our child: the gate is what really protects
    exit 1
  fi
  : >"$d/ok"
  printf 'ok\n' >&3
}
run_in_sandbox() {   # run_in_sandbox CMD...   -> the command's exit status
  local d rc=0 prev msg go="" start=("$PYTHON" -I -S -c "$SBX_START") opts=(--ignore-stop-signals) keep=3,5
  if [[ $MODE == run ]]; then opts+=(--setsid); fi
  if [[ -n $LINGER_PID ]]; then keep+=,7; fi          # linger_watch's pipe
  d="$(mktemp -d "$WORK/sandbox.XXXXXX")"
  INFO_FILE=$d/info
  : >"$INFO_FILE"
  if own_net; then
    command -v pasta >/dev/null ||
      die "the sandbox's own network needs pasta: sudo apt install passt (or choose another network with --configure)"
    if [[ $NETWORK != isolated ]]; then
      find_nft || die "NETWORK=$NETWORK needs nft: sudo apt install nftables (or choose another network with --configure)"
      command -v ip >/dev/null || die "NETWORK=$NETWORK needs ip (package iproute2) to see this computer's own networks"
      local allow=()
      if [[ $NETWORK == selected ]]; then allow=("${NETWORK_ALLOW[@]}"); fi
      msg=$( { printf '{"addr": '; ip_json address show; printf ', "route": '; ip_json route show table all
               printf ', "route6": '; ip_json -6 route show table all; printf '}'; } |
             "$PYTHON" -I -S -c "$NET_FILTER_GEN" "$DNS_FORWARD_ADDR" "${allow[@]}" 2>&1 >"$d/filter.nft") ||
        die "couldn't prepare the network filter for NETWORK=$NETWORK: $(printf '%s' "$msg" | tail -n 1 | LC_ALL=C tr -c '[:print:]' ' ' | head -c 300)"
    fi
    exec {go}< <(net_helper "$d")
    NET_HELPER_PID=$!
    "$PYTHON" -I -S -c "$SPAWN" "${opts[@]}" --parent=$$ --keep="$keep",4 "$BWRAP" --seccomp 5 "${args[@]}" --info-fd 3 \
      -- "${start[@]}" --wait-network 4 -- "$@" 0<&0 3>"$INFO_FILE" 4<&"$go" 5<"$SECCOMP_BPF" &
    BWRAP_PID=$!
    exec {go}<&-
  else
    "$PYTHON" -I -S -c "$SPAWN" "${opts[@]}" --parent=$$ --keep="$keep" "$BWRAP" --seccomp 5 "${args[@]}" --info-fd 3 \
      -- "${start[@]}" -- "$@" 0<&0 3>"$INFO_FILE" 5<"$SECCOMP_BPF" &
    BWRAP_PID=$!
  fi
  # Wait for the sandbox. A trapped signal interrupts "wait" (status > 128);
  # then wait again until it has really ended.
  while :; do
    GOT_SIGNAL=0; prev=$rc; rc=0
    wait "$BWRAP_PID" || rc=$?
    if (( GOT_SIGNAL && rc > 128 )); then continue; fi
    if (( rc == 127 && prev > 128 )); then rc=$prev; fi
    break
  done
  BWRAP_PID=""; INFO_FILE=""
  kill_child "$TIMER_PID" TERM; TIMER_PID=""
  if own_net; then
    if [[ -s $d/error ]]; then
      msg="$(cat -- "$d/error")"
      die "$msg"
    fi
    if [[ ! -e $d/ok ]] && (( ! STOPPING )); then
      die "the sandbox's network setup did not complete, so nothing was started in it"
    fi
  fi
  if (( STOPPING )); then return $((128 + STOP_SIG)); fi
  return "$rc"
}

build_args

if [[ -f $CONF ]]; then take_use_lock existing; fi

# --- --add-ssh-host: let the app ssh to a host the way you do --------------------------
# Copies only what ssh needs, nothing secret: the host's settings (as ssh itself
# resolves them from your config), the PUBLIC half of its keys, and the server's
# known_hosts lines (not the whole file: that would list every server you use).
# Private keys are never copied; inside, ssh uses them via your ssh-agent.
# The files are written by a command INSIDE the sandbox: home/ is app-writable,
# so a write from the host could be redirected by a symlink the app planted.
ADD_SSH_WRITER=$(cat <<'WRITER'
set -eu
umask 077
in=/run/add-ssh-host h=$1 s="$HOME/.ssh" t="$HOME/.ssh/.add-ssh-host.$$"
mkdir -p "$s"; chmod 700 "$s"
for k in "$in"/keys/*; do
  [ -f "$k" ] || continue
  cp "$k" "$t"; chmod 644 "$t"; mv -f "$t" "$s/${k##*/}"
done
if [ -f "$in/known_hosts" ]; then
  mkdir -p "$s/known_hosts.d"
  cp "$in/known_hosts" "$t"; chmod 644 "$t"; mv -f "$t" "$s/known_hosts.d/$h"
fi
# Our entry goes first (ssh uses the first value it finds); an older entry
# for this host written by us is dropped, everything else is kept.
{ cat "$in/block"
  if [ -f "$s/config" ]; then
    awk -v b="# >>> appimage-sandbox: $h " -v e="# <<< appimage-sandbox: $h" \
      'index($0, b) == 1 {skip = 1; next} skip && $0 == e {skip = 0; next} !skip' "$s/config"
  fi
} >"$t"
chmod 600 "$t"; mv -f "$t" "$s/config"
# Another "Host <h>" entry not written by us? (only a yes/no goes back out)
awk -v h="$h" 'index($0, "# >>> appimage-sandbox: ") == 1 {m = 1} m && index($0, "# <<< appimage-sandbox: ") == 1 {m = 0; next}
  !m && tolower($1) == "host" { for (i = 2; i <= NF; i++) if ($i == h) found = 1 }
  END { if (found) print "OTHER-ENTRY" }' "$s/config"
WRITER
)

add_ssh_host() {   # add_ssh_host HOST
  local host=$1 out errf k v f pub keyline name fp lookup port prog kh_lines=0 tmpd res agent_keys
  local -A cfg=() def=()
  local copied=() pubs=() warn=() hint=()
  [[ $host =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]] ||
    die "--add-ssh-host: '$(printable "$host")' isn't a plain host name or ssh alias (like myserver or example.com)"
  command -v ssh >/dev/null || die "ssh is not installed on this computer"

  # What ssh would use for HOST with your config, and with no config at all:
  # only settings that differ come from your config.
  errf=$(mktemp "$WORK/ssh.XXXXXX")
  out=$(ssh -G "$host" </dev/null 2>"$errf") ||
    { v=$(head -c 300 -- "$errf"); rm -f -- "$errf"; die "ssh couldn't read the settings for '$host': $v"; }
  rm -f -- "$errf"
  while IFS= read -r v; do [[ -n $v ]] && cfg[${v%% *}]+="${v#* }"$'\n'; done <<<"$out"
  out=$(ssh -G -F /dev/null "$host" </dev/null 2>/dev/null) || true
  while IFS= read -r v; do [[ -n $v ]] && def[${v%% *}]+="${v#* }"$'\n'; done <<<"$out"
  [[ -n ${cfg[hostname]-} ]] || die "ssh -G $host gave no settings"
  one() { local x=${cfg[$1]-}; printf '%s' "${x%%$'\n'*}"; }
  set_by_you() { [[ -n ${cfg[$1]-} && ${cfg[$1]} != "${def[$1]-}" ]]; }

  tmpd=$(mktemp -d "$WORK/ssh.XXXXXX")
  mkdir "$tmpd/keys"
  local block="# >>> appimage-sandbox: $host  (written by $ME --add-ssh-host; run it again to update)"$'\n'
  block+="Host $host"$'\n'
  for k in hostname user port hostkeyalias hostkeyalgorithms pubkeyacceptedalgorithms \
           identitiesonly stricthostkeychecking proxycommand proxyjump serveraliveinterval \
           serveralivecountmax connecttimeout connectionattempts compression addressfamily \
           kexalgorithms ciphers macs; do
    set_by_you "$k" || continue
    while IFS= read -r v; do [[ -z $v ]] || block+="  $k $v"$'\n'; done <<<"${cfg[$k]}"
    copied+=("$k")
  done
  for k in certificatefile identityagent forwardagent localforward remoteforward \
           dynamicforward pkcs11provider securitykeyprovider controlmaster; do
    if set_by_you "$k"; then warn+=("not copied: $k (set in your config for this host)"); fi
  done

  # Keys: only the PUBLIC half (the .pub file) is ever read and copied.
  if set_by_you identityfile; then
    agent_keys=$(ssh-add -l 2>/dev/null || true)
    while IFS= read -r f; do
      [[ -n $f ]] || continue
      if [[ $f == *%* ]]; then warn+=("IdentityFile $f uses %-tokens: not copied"); continue; fi
      f=${f/#\~/$HOME}
      if [[ $f == *.pub ]]; then pub=$f; else pub=$f.pub; fi
      if [[ ! -f $pub ]]; then
        warn+=("no public key file $pub (create it: ssh-keygen -y -f $f > $pub, then run this again)")
        continue
      fi
      keyline=$(head -n1 -- "$pub")
      if ! [[ $keyline =~ ^(ssh-[a-z0-9-]+|ecdsa-sha2-[a-z0-9-]+|sk-[A-Za-z0-9@.-]+)\ [A-Za-z0-9+/]+=*(\ [^[:cntrl:]]*)?$ ]]; then
        warn+=("$pub doesn't look like a public key: not copied")
        continue
      fi
      name=$(basename -- "$pub" | LC_ALL=C tr -cd 'A-Za-z0-9._-')
      [[ $name == *.pub ]] || name+=.pub
      printf '%s\n' "$keyline" >"$tmpd/keys/$name"
      block+="  identityfile ~/.ssh/$name"$'\n'
      pubs+=("$name")
      fp=$(ssh-keygen -lf "$tmpd/keys/$name" 2>/dev/null | awk '{print $2}')
      if [[ -z $fp ]] || ! grep -qF -- " $fp " <<<"$agent_keys"; then
        warn+=("your ssh-agent doesn't have the key $name: the app can't use it until you run ssh-add ${f/#$HOME/\~}")
      fi
    done <<<"${cfg[identityfile]}"
    copied+=(identityfile)
  fi

  # The server's host key(s), looked up the way ssh looks them up.
  lookup=$(one hostkeyalias)
  if [[ -z $lookup ]]; then
    lookup=$(one hostname); port=$(one port)
    [[ $port == 22 ]] || lookup="[$lookup]:$port"
  fi
  local khfiles=()
  read -r -a khfiles <<<"$(one userknownhostsfile)"
  for f in "${khfiles[@]}"; do
    f=${f/#\~/$HOME}
    [[ -f $f ]] || continue
    ssh-keygen -F "$lookup" -f "$f" 2>/dev/null | grep -v '^#' >>"$tmpd/known_hosts" || true
  done
  if [[ -s $tmpd/known_hosts ]]; then
    awk '!seen[$0]++' "$tmpd/known_hosts" >"$tmpd/kh" && mv -f "$tmpd/kh" "$tmpd/known_hosts"
    kh_lines=$(wc -l <"$tmpd/known_hosts")
    block+="  userknownhostsfile ~/.ssh/known_hosts.d/$host"$'\n'
  else
    rm -f -- "$tmpd/known_hosts"
    warn+=("this computer has no saved host key for $lookup: connect once from a terminal (ssh $host), then run this again. Until then the app's ssh can't verify the server.")
  fi

  v=$(one proxycommand)
  if [[ -n $v && $v != none ]]; then
    prog=${v#exec }; prog=${prog%% *}
    case $prog in
      /usr/*|/bin/*|/sbin/*) [[ -x $prog ]] || warn+=("ProxyCommand program $prog doesn't exist") ;;
      /*|\~*|\$*)            warn+=("ProxyCommand runs $prog, which the sandbox can't see (only /usr is shared with it): connecting will fail inside") ;;
      *) if res=$(PATH=/usr/local/bin:/usr/bin:/bin command -v "$prog"); then prog=$res
         else warn+=("ProxyCommand program '$prog' isn't installed under /usr: connecting will fail inside"); fi ;;
    esac
    if [[ ${prog##*/} == cloudflared ]]; then
      hint+=("It connects through Cloudflare Access. Log in once from inside the sandbox (and again when the login expires):"
             "  $ME --dir '$DIR' --shell -c 'cloudflared access login https://$(one hostname)'"
             "  then open the URL it prints in your browser.")
    fi
  fi
  v=$(one proxyjump)
  if [[ -n $v && $v != none ]]; then
    warn+=("it connects through $v (ProxyJump): add that host too ($ME --add-ssh-host <its name>)")
  fi
  if [[ $SSH_AGENT != 1 ]]; then
    warn+=("ssh-agent forwarding is OFF for this app, so it can't use any keys: turn it on with $ME --configure")
  fi

  printf '%s# <<< appimage-sandbox: %s\n\n' "$block" "$host" >"$tmpd/block"
  out=$(spawn_bwrap "${hargs[@]}" --ro-bind "$tmpd" /run/add-ssh-host \
          -- /bin/sh -c "$ADD_SSH_WRITER" sh "$host" </dev/null 2>/dev/null) ||
    { rm -rf -- "$tmpd"; die "couldn't write the ssh files inside the sandbox"; }
  rm -rf -- "$tmpd"
  if [[ $out == *OTHER-ENTRY* ]]; then
    warn+=("home/.ssh/config also has an older 'Host $host' entry not written by this script. The new one comes first and wins, but you may want to delete the old one.")
  fi

  echo "Added ssh host '$host' to the $LABEL sandbox (in $SBX_HOME/.ssh):"
  echo "  settings:        ${copied[*]:-none (ssh defaults)}"
  echo "  public keys:     ${pubs[*]:-none}"
  echo "                   (private keys are never copied; the app uses your ssh-agent)"
  echo "  known host keys: $kh_lines line(s) for $lookup"
  for v in "${warn[@]}"; do echo "  ! $v"; done
  if (( ${#hint[@]} )); then echo; printf '%s\n' "${hint[@]}"; fi
}
if [[ $MODE == addssh ]]; then
  add_ssh_host "$ADD_HOST"
  exit 0
fi

# Older configs (or folders from older versions of this script) may not know
# their app yet: learn it from the AppImage already installed.
SUGGESTED_NAME=""
if [[ -z $APP_ID && -n $(newest_installed) ]]; then
  [[ -d $SBX_HOME ]] || mkdir -p -- "$SBX_HOME"
  identify_installed
  APP_ID=$R_ID; SUGGESTED_NAME=$R_NAME
  if [[ -f $CONF && -n $APP_ID ]]; then
    write_conf
    echo "sandbox: this folder now remembers its app: $APP_ID" >&2
  fi
fi

# New downloads dropped into the folder: same app -> update, other app -> refuse.
dropped=(); accepted=(); rejected=(); seen=(); hung=(); ID_NOTE=""
shopt -s nullglob nocaseglob
for f in "$DIR"/*.appimage; do
  if [[ -f $f && ! -L $f ]]; then dropped+=("$f"); fi
done
shopt -u nullglob nocaseglob
for f in "${dropped[@]}"; do
  identify_dropped "$f"
  if (( R_TIMEOUT )); then
    hung+=("$(printable "$(basename "$f")")")
    continue
  fi
  seen+=("$(printable "$(basename "$f")") (${R_ID:-unrecognised})")
  if [[ -z $APP_ID && -n $R_ID ]]; then
    APP_ID=$R_ID; SUGGESTED_NAME=$R_NAME
    if [[ $R_ID == file:* ]]; then ID_NOTE=$R_ERR; fi
  fi
  if same_app; then
    accepted+=("$f")
    if [[ $APP_ID == file:* && $R_ID != file:* ]]; then
      APP_ID=$R_ID; SUGGESTED_NAME=${SUGGESTED_NAME:-$R_NAME}
      if [[ -f $CONF ]]; then write_conf; echo "sandbox: identified the app properly now: $APP_ID (saved)" >&2; fi
    fi
  else
    rejected+=("$(printable "$(basename "$f")") (${R_ID:-unrecognised})")
  fi
done
for r in "${hung[@]}"; do
  notify "left $r where it is: it didn't finish identifying itself within $HELPER_LIMIT seconds (it runs in a throwaway sandbox for that). Remove it, or download it again."
done
# Accept = move into app/. The newest file in app/ is the one that runs, so the
# newest of the dropped ones (by date; same date: by version-aware name order) is
# dated first, while still in this folder (which the app can't write): later than
# the other dropped files and than everything already in app/, even a file dated
# in the future (app/ is app-writable; only dates are read there), and never
# earlier than now or its own date. The move names its destination explicitly
# (-T): a name the app planted in app/ is replaced, never followed. Afterwards,
# the file that will run is checked: a filesystem can't store every date, so a
# file in app/ dated at its limit can't be beaten, and then that is what you're told.
accept_dropped() {
  local f m newest="" dmax="" ties=() amax="" target run when moved=()
  local lim=$(( 1 << 62 ))                   # dates beyond this get no "+ 1" (no overflow)
  (( ${#accepted[@]} > 0 )) || return 0
  for f in "${accepted[@]}"; do              # file names may contain anything, even newlines
    m=$(stat -c %Y -- "$f")
    if [[ -z $dmax ]] || (( m > dmax )); then dmax=$m; ties=("$f")
    elif (( m == dmax )); then ties+=("$f"); fi
  done
  newest=$(printf '%s\0' "${ties[@]}" | sort -zV | tail -z -n 1 | tr -d '\0')
  shopt -s nullglob nocaseglob
  for f in "$APP_DIR"/*.appimage; do
    [[ -f $f && ! -L $f ]] || continue
    m=$(stat -c %Y -- "$f" 2>/dev/null) || continue
    if [[ -z $amax ]] || (( m > amax )); then amax=$m; fi
  done
  shopt -u nullglob nocaseglob
  target=$(date +%s)
  if (( dmax > target )); then target=$dmax; fi
  if (( ${#ties[@]} > 1 && dmax < lim && dmax + 1 > target )); then target=$((dmax + 1)); fi
  if [[ -n $amax ]] && (( amax < lim && amax + 1 > target )); then target=$((amax + 1)); fi
  touch -c -d "@$target" -- "$newest" 2>/dev/null || touch -c -- "$newest"
  for f in "${accepted[@]}"; do
    if ! mv -fT -- "$f" "$APP_DIR/${f##*/}" 2>/dev/null; then
      notify "couldn't move $(printable "${f##*/}") into app/: something with that name is in the way there (app/$(printable "${f##*/}")). Remove it, then start again; starting the version already installed."
      continue
    fi
    moved+=("$f")
  done
  for f in "${moved[@]}"; do
    if [[ $f == "$newest" ]]; then
      run=$(newest_installed)
      if [[ -n $run && $run != "$APP_DIR/${f##*/}" ]]; then
        when=$(date -d "@$(stat -c %Y -- "$run" 2>/dev/null)" +%F 2>/dev/null) || when="far in the future"
        notify "moved $(printable "${f##*/}") into app/, but it won't run: app/$(printable "${run##*/}") is dated $when, and $(printable "${f##*/}") can't be dated later than that on this filesystem. The app may have put that file there. Until you remove app/$(printable "${run##*/}") (then start again), that one is what runs."
        continue
      fi
    fi
    echo "sandbox: added $(printable "$(basename "$f")") to app/ (same app: $APP_ID)" >&2
  done
}

if [[ ! -f $CONF ]]; then
  # ---- brand new sandbox ----
  if (( ${#rejected[@]} > 0 )); then
    list=$(printf '%s, ' "${seen[@]}")
    die "found AppImages of more than one app here: ${list%, }. One app per folder: move the others to their own folders."
  fi
  if [[ -z $APP_ID ]]; then
    (( ${#hung[@]} == 0 )) || die "couldn't identify the AppImage here (see above); nothing set up"
    die "no AppImage in $DIR. cd into the app's folder (or use --dir), with its .AppImage in it."
  fi
  [[ $INTERACTIVE == 1 ]] || die "not set up yet: run $ME once in a terminal in $DIR to answer the setup questions"
  echo
  echo "New sandbox"
  echo "  folder: $DIR"
  if [[ $APP_ID == file:* ]]; then
    echo "  app:    couldn't read the app's details from the AppImage"
    echo "          (${ID_NOTE:-no details})"
    echo "          going by the file name instead: $APP_ID"
  else
    echo "  app:    ${SUGGESTED_NAME:-unknown name} (id: $APP_ID)"
  fi
  echo "  will create app/, home/ and sandbox.conf in this folder; the app can only"
  echo "  see app/ and home/."
  create=1
  ask_yn create "Create it?"
  [[ $create == 1 ]] || { echo "Nothing changed."; exit 1; }
  take_use_lock
  mkdir -p "$APP_DIR" "$SBX_HOME"
  accept_dropped
  run_setup "$SUGGESTED_NAME"
  build_args                                 # settings may have changed
  if [[ $MODE != install ]]; then offer_menu_entry; fi
  [[ $MODE != configure ]] || exit 0
  echo
else
  # ---- existing sandbox ----
  mkdir -p "$APP_DIR" "$SBX_HOME"
  accept_dropped
  for r in "${rejected[@]}"; do
    notify "left $r where it is: this folder belongs to '$APP_ID'. Give other apps their own folder."
  done
  if [[ $MODE == configure ]]; then
    [[ $INTERACTIVE == 1 ]] || die "--configure (--modify) needs a terminal"
    echo "Sandbox settings for $DIR (app: $APP_ID)"
    echo "Press Enter to keep an answer as it is."
    run_setup "$SUGGESTED_NAME"
    offer_menu_entry
    if [[ -e $INSTANCE_LOCK ]] && ! flock -n "$INSTANCE_LOCK" true 2>/dev/null; then
      echo
      echo "$LABEL is running: the new settings apply from its next start. To restart it"
      echo "now, close it (or run: $ME --dir '$DIR' --stop) and start it again."
    fi
    exit 0
  fi
fi

APPIMAGE_FILE="$(newest_installed)"
if [[ $MODE == run || $MODE == install ]]; then
  [[ -n $APPIMAGE_FILE ]] || die "no .AppImage in $APP_DIR"
fi
if [[ $MODE == run ]]; then
  exec 9>>"$INSTANCE_LOCK"    # one instance per folder; lock file is out of the app's reach
  flock -n 9 || die "$LABEL is already running in $DIR. If you see no window, something it started is still running in its sandbox. Stop it with: $ME --dir '$DIR' --stop"
  printf '%s\n' "$$" >"$PID_PATH.new"
  mv -f -- "$PID_PATH.new" "$PID_PATH"
  PID_FILE=$PID_PATH
fi

# --- --shell ------------------------------------------------------------------------------
if [[ $MODE == shell ]]; then
  add_display
  add_downloads
  # Commands you type here are the system's: home/.local/bin (app-writable)
  # comes last. (The app's own PATH, set in build_args, is unchanged.)
  args+=(--setenv PATH "$SYS_PATH:$HOME/.local/bin")
  # The system's tools read their settings from $HOME, which the app can write,
  # and some settings run commands. These make the common ones ignore them:
  # python's user site-packages (.pth files run code), git's ~/.gitconfig
  # (core.pager, core.fsmonitor, aliases ...; a repository's own .git/config
  # still counts), less's lesskey file (it can set LESSOPEN, a command), vim's
  # and neovim's vimrc and plugin folders, readline's ~/.inputrc (key macros).
  # Shell history isn't saved: the app could read it.
  # shellcheck disable=SC2016  # $VIM and $VIMRUNTIME are expanded by vim
  args+=(--setenv PYTHONNOUSERSITE 1
         --setenv GIT_CONFIG_GLOBAL /dev/null
         --setenv LESSKEYIN /dev/null --setenv LESSKEY /dev/null --setenv LESSHISTFILE -
         --setenv VIMINIT 'set nocompatible | set runtimepath=$VIM/vimfiles,$VIMRUNTIME,$VIM/vimfiles/after packpath=$VIM/vimfiles,$VIMRUNTIME'
         --setenv INPUTRC /etc/inputrc
         --setenv HISTFILE /dev/null)
  # --noprofile --norc: home/ is app-writable, so its dotfiles are never run.
  if [[ $# -eq 0 && -t 0 && -t 1 ]]; then
    if [[ -x /usr/bin/script ]]; then
      echo "sandbox: shell inside a $LABEL sandbox (\$HOME = $SBX_HOME). 'exit' to leave." >&2
      # script(1) gives the shell its own pseudo-terminal inside the sandbox,
      # so job control and Ctrl-C work despite --new-session.
      rc=0
      run_in_sandbox /usr/bin/script -qefc \
        'PS1="[sandbox] \w \\\$ " exec /bin/bash --noprofile --norc -i' /dev/null || rc=$?
      exit "$rc"
    fi
    echo "sandbox: 'script' (util-linux) not found; shell has no job control" >&2
  fi
  rc=0
  run_in_sandbox /bin/bash --noprofile --norc "$@" || rc=$?
  exit "$rc"
fi

# --- --install-desktop ----------------------------------------------------------------
if [[ $MODE == install ]]; then
  for x in "$SELF" "$DIR"; do
    [[ $x != *[\"\`\$\\]* && $x != *$'\n'* ]] ||
      die "the path $x contains \" \` \$ \\ or a newline - move it somewhere plainer"
  done

  # Runs INSIDE the sandbox (the AppImage is never executed on the host) and
  # prints what it found on stdout. The host never reads files from home/, so a
  # compromised app has nothing to swap under us. Only PNG icons come out: an
  # SVG icon is turned into a PNG in here, with whichever converter the system
  # has (rsvg-convert, ksvgtopng, ImageMagick), so no SVG the app chose is ever
  # parsed outside the sandbox (by the menu, taskbar or file manager).
  # shellcheck disable=SC2016  # expanded inside the sandbox, not here
  extract='
set -e
# shellcheck disable=SC2012  # newest by date; the host checks what this prints
ai=$(ls -t /opt/app/*.[Aa]pp[Ii]mage 2>/dev/null | head -n1)
[ -n "$ai" ] || { echo "no AppImage found" >&2; exit 1; }
chmod u+x "$ai"
mkdir -p "$HOME/.cache"
w=$(mktemp -d "$HOME/.cache/desktop-export.XXXXXX"); cd "$w"
for p in "*.desktop" "usr/share/icons/*" "*.png" "*.svg"; do
  "$ai" --appimage-extract "$p" >/dev/null 2>&1 || true
done
r=squashfs-root
icon=$(find $r/usr/share/icons -type f -path "*/apps/*.png" 2>/dev/null | sort -V | tail -n1)
[ -n "$icon" ] || icon=$(find $r -maxdepth 1 -type f -name "*.png" | head -n1)
[ -n "$icon" ] || icon=$(find $r/usr/share/icons -type f -path "*/apps/*.svg" 2>/dev/null | head -n1)
[ -n "$icon" ] || icon=$(find $r -maxdepth 1 -type f -name "*.svg" | head -n1)
if [ -n "$icon" ] && [ "${icon##*.}" = svg ]; then
  svg=$icon icon="" png=$w/icon-converted.png
  if command -v rsvg-convert >/dev/null && rsvg-convert -w 256 -h 256 -a -o "$png" "$svg"; then icon=$png
  elif command -v ksvgtopng6 >/dev/null && QT_QPA_PLATFORM=offscreen ksvgtopng6 256 256 "$w/$svg" "$png"; then icon=$png
  elif command -v ksvgtopng >/dev/null && QT_QPA_PLATFORM=offscreen ksvgtopng 256 256 "$w/$svg" "$png"; then icon=$png
  elif command -v magick >/dev/null && magick -background none -density 384 "$svg" -resize 256x256 "png:$png"; then icon=$png
  elif command -v convert >/dev/null && convert -background none -density 384 "$svg" -resize 256x256 "png:$png"; then icon=$png
  fi
  [ -s "$png" ] || icon=""
fi
desk=$(find $r -maxdepth 1 -type f -name "*.desktop" | head -n1)
if [ -n "$desk" ]; then
  key() { grep -m1 "^$1=" "$desk" | cut -d= -f2- || true; }
  echo "NAME $(key Name)"
  echo "CATEGORIES $(key Categories)"
  wm=$(key StartupWMClass); [ -n "$wm" ] || wm=$(basename "$desk" .desktop)
  echo "WMCLASS $wm"
fi
if [ -n "$icon" ]; then echo "ICON ${icon##*.} $(base64 -w0 "$icon")"; fi
cd /; rm -rf "$w"
'
  echo "Reading name and icon from the AppImage (inside the sandbox)..."
  # stdin and stderr: nothing from inside may reach (or read) the terminal.
  out=$(spawn_bwrap "${hargs[@]}" -- /bin/bash --noprofile --norc -c "$extract" </dev/null 2>/dev/null | head -c 8000000) || true
  [[ -n $out ]] || echo "sandbox: couldn't read metadata from the AppImage; using defaults" >&2

  # Everything from the sandbox is untrusted data: whitelist characters, cap sizes.
  field() { printf '%s\n' "$out" | sed -n "s/^$1 //p" | head -n1; }
  emb_name=$(field NAME | LC_ALL=C tr -cd 'A-Za-z0-9 ._()+-' | head -c 60)
  emb_cats=$(field CATEGORIES | LC_ALL=C tr -cd 'A-Za-z0-9;-' | head -c 200)
  wmclass=$(field WMCLASS | LC_ALL=C tr -cd 'A-Za-z0-9._-' | head -c 100)
  menu_name="${NAME:-${emb_name:-$FOLDER_NAME}}"
  cats="${CATEGORIES:-${emb_cats:-Utility;}}"

  icon_line="Icon=application-x-executable"
  icon_rec=$(field ICON)
  icon_type=${icon_rec%% *}; icon_b64=${icon_rec#* }
  tmpicon="$(mktemp "$WORK/icon.XXXXXX")"
  rm -f -- "$DIR/icon.svg"                    # older versions accepted SVG icons
  if [[ $icon_type == png && -n $icon_b64 ]] &&
     printf '%s' "$icon_b64" | base64 -d >"$tmpicon" 2>/dev/null; then
    size=$(stat -c %s -- "$tmpicon")
    if (( size <= 5000000 )) &&
       [[ $(head -c 8 -- "$tmpicon" | od -An -tx1 | tr -d ' \n') == 89504e470d0a1a0a ]]; then
      rm -f -- "$DIR/icon.png"
      install -m 0644 -- "$tmpicon" "$DIR/icon.png"
      icon_line="Icon=$DIR/icon.png"
    fi
  fi
  rm -f -- "$tmpicon"
  [[ $icon_line == "Icon=$DIR/"* ]] || echo "sandbox: no usable icon found, using a generic one" >&2

  mkdir -p "$(dirname "$DESKTOP_FILE")"
  tmp="$(mktemp "$DESKTOP_FILE.XXXXXX")"
  {
    echo "[Desktop Entry]"
    echo "Type=Application"
    echo "Name=$menu_name (sandboxed)"
    echo "Comment=$menu_name running in a bubblewrap sandbox"
    echo "Exec=\"${SELF//%/%%}\" --dir \"${DIR//%/%%}\""
    echo "TryExec=$SELF"
    echo "$icon_line"
    echo "Terminal=false"
    echo "StartupNotify=true"
    [[ -n $wmclass ]] && echo "StartupWMClass=$wmclass"
    echo "Categories=$cats"
    echo "X-AppImageSandbox-Dir=$DIR"
  } >"$tmp"
  chmod 0644 "$tmp"
  mv -f -- "$tmp" "$DESKTOP_FILE"
  if command -v desktop-file-validate >/dev/null; then desktop-file-validate "$DESKTOP_FILE" || true; fi
  refresh_menu
  echo "Installed \"$menu_name (sandboxed)\": $DESKTOP_FILE"
  # Entries of folders that were moved or deleted (nothing is removed automatically:
  # the folder may just be on a drive that isn't mounted).
  shopt -s nullglob
  for f in "$DATA_HOME/applications"/appimage-sandbox.*.desktop "$DATA_HOME/applications"/sandboxed-*.desktop; do
    [[ $f != "$DESKTOP_FILE" ]] || continue
    d=$(sed -n 's/^X-AppImageSandbox-Dir=//p' -- "$f" | head -n1)
    [[ -n $d ]] || d=$(sed -n 's/^Exec=.* --dir "\(.*\)"$/\1/p' -- "$f" | head -n1 | sed 's/%%/%/g')
    if [[ $d == /* && ! -f $d/sandbox.conf ]]; then
      echo "sandbox: the menu entry $f is for $(printable "$d"), which is no longer a sandbox folder."
      echo "         Remove it with: $ME --uninstall-desktop --dir '$(printable "$d")'"
    fi
  done
  shopt -u nullglob
  exit 0
fi

# --- run ----------------------------------------------------------------------------
# Inside the sandbox: empty the app's $TMPDIR (leftovers of earlier runs; no other
# instance can be using it), unpack each AppImage version once (into home/.cache/
# appimage-sandbox, old versions removed) and start it from there - much faster
# than unpacking on every launch. If unpacking fails, start the AppImage directly.
# Then keep the sandbox alive for as long as anything else is still running in it
# (except stuck link openers, which are ended). Self-updaters (e.g. electron-updater)
# swap the AppImage in app/ and launch the new version just before the old one
# exits; without this wait, bwrap would tear down the PID namespace and kill it.
# "trap : TERM": when the sandbox is being stopped this shell must stay, so the
# rest gets its chance to quit (a handler, unlike ignoring, isn't passed on to the app).
# Its own commands come from the system's PATH (home/.local/bin is app-writable);
# the app gets its usual PATH. fd 7 (never passed on to the app) tells the script
# when the app has exited but left processes running (see linger_watch).
# shellcheck disable=SC2016  # expanded inside the sandbox, not here
inner='
trap : TERM
app_path=$PATH
# shellcheck disable=SC2016,SC2089,SC2090,SC2123  # the main script splices in SYS_PATH here
export PATH='"$SYS_PATH"'
rm -rf "$TMPDIR" 2>/dev/null; mkdir -p "$TMPDIR"
ai=$1; shift
chmod u+x "$ai"
cache="$HOME/.cache/appimage-sandbox"
dir="$cache/$(basename "$ai")-$(stat -c %s-%Y "$ai")"     # name + size + mtime = version
if [ ! -f "$dir/.complete" ]; then
  echo "sandbox: unpacking $(basename "$ai") (first launch of this version)..." >&2
  mkdir -p "$cache"
  for old in "$cache"/* "$cache"/.[!.]*; do                 # older versions, leftovers
    if [ -e "$old" ] && [ "$old" != "$dir" ]; then rm -rf "$old"; fi
  done
  tmp="$dir.partial"; rm -rf "$dir" "$tmp"; mkdir -p "$tmp"
  if (cd "$tmp" && "$ai" --appimage-extract >/dev/null 2>&1 7>&-) && [ -x "$tmp/squashfs-root/AppRun" ]; then
    mv "$tmp" "$dir" && touch "$dir/.complete"
  else
    echo "sandbox: unpacking failed; starting the AppImage directly instead" >&2
    rm -rf "$tmp"
  fi
fi
if [ -f "$dir/.complete" ]; then
  # what the AppImage runtime would normally set for AppRun
  APPDIR="$dir/squashfs-root"; ARGV0="$ai"; OWD="$PWD"
  export APPDIR ARGV0 OWD
  PATH=$app_path "$APPDIR/AppRun" "$@" 7>&-
else
  PATH=$app_path "$ai" "$@" 7>&-
fi
rc=$?
# Why the app ended (the sandbox may stay up for processes it left running).
if [ "$rc" -gt 128 ] && [ "$rc" -lt 192 ]; then
  echo "sandbox: $(date "+%F %T") the app was ended by signal $(kill -l $((rc - 128)) 2>/dev/null || echo $((rc - 128))) (status $rc)" >&2
else
  echo "sandbox: $(date "+%F %T") the app exited (status $rc)" >&2
fi
said=0
while :; do
  busy=0 names=""
  for p in /proc/[0-9]*; do
    p=${p#/proc/}
    if [ "$p" = 1 ] || [ "$p" = "$$" ]; then continue; fi
    # Link openers (from clicking a link in the app) hang in here: they can
    # not reach the desktop. They must not keep the sandbox alive. Builtins
    # only in this loop: a forked helper would count as a process itself.
    c=""; read -r c 2>/dev/null <"/proc/$p/comm" || continue
    case $c in
      xdg-open|xdg-email|kde-open|kde-open5|kde-open6|kioclient|kioclient5|kioclient6|gio|gio-launch-desk|gnome-open|gvfs-open|exo-open)
        kill "$p" 2>/dev/null; continue ;;
    esac
    busy=1
    case " $names " in *" $c "*) ;; *) names="$names $c" ;; esac
  done
  [ "$busy" = 1 ] || break
  if [ "$said" = 0 ]; then
    echo "sandbox: the app has exited, but processes it started are still running in its sandbox:$names. Waiting for them (an updated version, or a background helper); --stop ends them." >&2
    (trap "" PIPE; echo "linger$names" >&7) 2>/dev/null
    exec 7>&-
    said=1
  fi
  sleep 2
done
exit "$rc"
'

# App output never reaches your terminal (or the log) raw: control characters
# are defanged so a compromised app can't drive your terminal emulator. Newline
# and tab pass; UTF-8 text is left alone (this assumes a UTF-8 terminal).
# Launched from the menu (no terminal), output goes to sandbox.log.
# The filter ignores stop signals and ends when the app's output ends, so the
# last messages of a shutdown aren't lost (Ctrl-C in a terminal reaches it too:
# if it died, the script's next message would kill the script with SIGPIPE
# before the app was asked to quit). Python sets that up just before sed
# starts: bash 5.3 doesn't pass a "trap ''" for INT and QUIT on to a command
# run from a process substitution.
IGNORE_STOP_SIGNALS='
import os, signal, sys
for s in (signal.SIGINT, signal.SIGQUIT, signal.SIGTERM, signal.SIGHUP):
    signal.signal(s, signal.SIG_IGN)
for s in (signal.SIGPIPE, signal.SIGXFSZ):   # ignored by Python itself
    signal.signal(s, signal.SIG_DFL)
os.execvp(sys.argv[1], sys.argv[1:])
'
sanitize() {
  LC_ALL=C "$PYTHON" -I -S -c "$IGNORE_STOP_SIGNALS" \
    sed -u -e 's/\r$//' -e 's/\x1b/^[/g' -e 's/\xc2[\x80-\x9f]/?/g' \
           -e 's/[\x01-\x08\x0b-\x1f\x7f]/?/g' -e 's/\x00/?/g'
}
if [[ $ON_TTY == 1 ]]; then
  exec > >(trap '' INT TERM HUP QUIT; exec 8>&- 9>&-; sanitize >&2) 2>&1
else
  if [[ -f $LOG && $(stat -c %s "$LOG") -gt 2000000 ]]; then mv -f "$LOG" "$LOG.old"; fi
  exec > >(trap '' INT TERM HUP QUIT; exec 8>&- 9>&-; sanitize >>"$LOG") 2>&1
  LOG_REDIRECTED=1
  echo "=== $(date '+%F %T') launch"
fi
SAN_PID=$!           # on_exit lets the filter flush

# When the app exits but processes it started keep running (an updated version,
# a background helper, or something that shouldn't be there), the sandbox stays.
# Started from the menu, you'd never know: so the launcher inside reports it on
# fd 7 ("linger NAMES"), and this shows a notification with a Stop button, and
# an icon in the system tray (StatusNotifierItem: KDE; GNOME with the
# AppIndicator extension) with a Stop entry in its menu, while it lasts.
# TRAY_PY: the tray icon, with python3's GLib bindings (python3-gi); without
# them, or without a tray, it exits and the notification is all there is. It
# prints "stop" when Stop is clicked, and ends by itself when this script
# (PID argv[4]) is gone. The icon: icon.png of the menu entry, if there is one,
# read here by plain Python (8-bit PNGs, up to 512x512; others get a generic
# icon), never by an image library.
TRAY_PY='
import os, struct, sys, zlib
try:
    import gi
    gi.require_version("Gio", "2.0")
    from gi.repository import Gio, GLib
except Exception:
    sys.exit(3)                                   # no PyGObject: the notification alone
label, names, icon, main_pid = sys.argv[1:5]

def start_time(pid):                              # tells a PID from a later reuse of it
    try:
        with open("/proc/%s/stat" % pid) as f:
            return f.read().rsplit(")", 1)[1].split()[19]
    except (OSError, IndexError):
        return None
main_start = start_time(main_pid)
if main_start is None:
    sys.exit(0)

def png_argb(path, limit=512, size=64):           # icon.png (checked a PNG) -> ARGB32, or None
    try:
        with open(path, "rb") as f:
            data = f.read(5000001)
        if len(data) > 5000000 or data[:8] != b"\x89PNG\r\n\x1a\n":
            return None
        pos, idat, hdr, plte, trns = 8, [], None, b"", b""
        while pos + 8 <= len(data):
            ln, typ = struct.unpack(">I4s", data[pos:pos + 8])
            body = data[pos + 8:pos + 8 + ln]
            pos += 12 + ln
            if typ == b"IHDR":
                hdr = struct.unpack(">IIBBBBB", body[:13])
            elif typ == b"IDAT":
                idat.append(body)
            elif typ == b"PLTE":
                plte = body
            elif typ == b"tRNS":
                trns = body
            elif typ == b"IEND":
                break
        if hdr is None:
            return None
        w, h, depth, ctype, _, _, interlace = hdr
        bpp = {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}.get(ctype)
        if depth != 8 or bpp is None or interlace or not (0 < w <= limit and 0 < h <= limit):
            return None                           # other kinds: the generic icon
        if ctype == 3 and not plte:
            return None
        stride = w * bpp
        need = (stride + 1) * h
        raw = zlib.decompressobj().decompress(b"".join(idat), need)
        if len(raw) < need:
            return None
        rows, prev = [], bytearray(stride)
        for y in range(h):
            ft = raw[y * (stride + 1)]
            ln = bytearray(raw[y * (stride + 1) + 1:(y + 1) * (stride + 1)])
            if ft == 1:
                for i in range(bpp, stride):
                    ln[i] = (ln[i] + ln[i - bpp]) & 255
            elif ft == 2:
                for i in range(stride):
                    ln[i] = (ln[i] + prev[i]) & 255
            elif ft == 3:
                for i in range(stride):
                    ln[i] = (ln[i] + ((ln[i - bpp] if i >= bpp else 0) + prev[i]) // 2) & 255
            elif ft == 4:
                for i in range(stride):
                    a = ln[i - bpp] if i >= bpp else 0
                    b = prev[i]
                    c = prev[i - bpp] if i >= bpp else 0
                    p = a + b - c
                    pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                    ln[i] = (ln[i] + (a if pa <= pb and pa <= pc else b if pb <= pc else c)) & 255
            elif ft != 0:
                return None
            rows.append(ln)
            prev = ln
        n = min(size, max(w, h))
        out = bytearray()
        for oy in range(n):
            row = rows[oy * h // n]
            for ox in range(n):
                i = (ox * w // n) * bpp
                if ctype == 6:
                    out += bytes((row[i + 3], row[i], row[i + 1], row[i + 2]))
                elif ctype == 2:
                    out += bytes((255, row[i], row[i + 1], row[i + 2]))
                elif ctype == 3:
                    k = row[i]
                    rgb = plte[3 * k:3 * k + 3] or b"\0\0\0"
                    out += bytes((trns[k] if k < len(trns) else 255,)) + rgb
                else:
                    a = row[i + 1] if ctype == 4 else 255
                    out += bytes((a, row[i], row[i], row[i]))
        return n, bytes(out)
    except Exception:
        return None

pix = png_argb(icon) if icon else None
pixmaps = [(pix[0], pix[0], pix[1])] if pix else []
title = label + " (sandboxed)"
info = "Still running:" + names
STOP, INFO, SEP = 1, 2, 3

XML = """<node>
<interface name="org.kde.StatusNotifierItem">
 <property name="Category" type="s" access="read"/>
 <property name="Id" type="s" access="read"/>
 <property name="Title" type="s" access="read"/>
 <property name="Status" type="s" access="read"/>
 <property name="WindowId" type="i" access="read"/>
 <property name="IconName" type="s" access="read"/>
 <property name="IconPixmap" type="a(iiay)" access="read"/>
 <property name="OverlayIconName" type="s" access="read"/>
 <property name="AttentionIconName" type="s" access="read"/>
 <property name="ToolTip" type="(sa(iiay)ss)" access="read"/>
 <property name="ItemIsMenu" type="b" access="read"/>
 <property name="Menu" type="o" access="read"/>
 <method name="ContextMenu"><arg type="i" direction="in"/><arg type="i" direction="in"/></method>
 <method name="Activate"><arg type="i" direction="in"/><arg type="i" direction="in"/></method>
 <method name="SecondaryActivate"><arg type="i" direction="in"/><arg type="i" direction="in"/></method>
 <method name="Scroll"><arg type="i" direction="in"/><arg type="s" direction="in"/></method>
</interface>
<interface name="com.canonical.dbusmenu">
 <property name="Version" type="u" access="read"/>
 <property name="TextDirection" type="s" access="read"/>
 <property name="Status" type="s" access="read"/>
 <property name="IconThemePath" type="as" access="read"/>
 <method name="GetLayout"><arg type="i" direction="in"/><arg type="i" direction="in"/><arg type="as" direction="in"/>
  <arg type="u" direction="out"/><arg type="(ia{sv}av)" direction="out"/></method>
 <method name="GetGroupProperties"><arg type="ai" direction="in"/><arg type="as" direction="in"/>
  <arg type="a(ia{sv})" direction="out"/></method>
 <method name="GetProperty"><arg type="i" direction="in"/><arg type="s" direction="in"/><arg type="v" direction="out"/></method>
 <method name="Event"><arg type="i" direction="in"/><arg type="s" direction="in"/><arg type="v" direction="in"/>
  <arg type="u" direction="in"/></method>
 <method name="EventGroup"><arg type="a(isvu)" direction="in"/><arg type="ai" direction="out"/></method>
 <method name="AboutToShow"><arg type="i" direction="in"/><arg type="b" direction="out"/></method>
 <method name="AboutToShowGroup"><arg type="ai" direction="in"/><arg type="ai" direction="out"/>
  <arg type="ai" direction="out"/></method>
 <signal name="LayoutUpdated"><arg type="u"/><arg type="i"/></signal>
</interface>
</node>"""
node = Gio.DBusNodeInfo.new_for_xml(XML)
V = GLib.Variant
loop = GLib.MainLoop()

def mnemonic_free(s):                             # "_" marks a keyboard shortcut in menus
    return s.replace("_", "__")
def item_props(i):
    if i == STOP:
        return {"label": V("s", mnemonic_free("Stop " + label)), "icon-name": V("s", "process-stop")}
    if i == INFO:
        return {"label": V("s", mnemonic_free(info[:120])), "enabled": V("b", False)}
    if i == SEP:
        return {"type": V("s", "separator")}
    return {}
ORDER = (INFO, SEP, STOP)

def sni_prop(name):
    return {
        "Category": V("s", "ApplicationStatus"), "Id": V("s", "appimage-sandbox-" + main_pid),
        "Title": V("s", title), "Status": V("s", "Active"), "WindowId": V("i", 0),
        "IconName": V("s", "" if pixmaps else "application-x-executable"),
        "IconPixmap": V("a(iiay)", pixmaps), "OverlayIconName": V("s", ""), "AttentionIconName": V("s", ""),
        "ToolTip": V("(sa(iiay)ss)", ("" if pixmaps else "application-x-executable", pixmaps,
                                       title + " is still running",
                                       "The app has closed, but processes it started are still running in its sandbox:" + names)),
        "ItemIsMenu": V("b", True), "Menu": V("o", "/MenuBar"),
    }.get(name)
def menu_prop(name):
    return {"Version": V("u", 3), "TextDirection": V("s", "ltr"), "Status": V("s", "normal"),
            "IconThemePath": V("as", [])}.get(name)

def stop():
    print("stop", flush=True)
    GLib.idle_add(loop.quit)

def sni_call(conn, sender, path, iface, method, params, inv):
    inv.return_value(None)
def menu_call(conn, sender, path, iface, method, params, inv):
    try:
        if method == "GetLayout":
            kids = [V("(ia{sv}av)", (i, item_props(i), [])) for i in ORDER]
            inv.return_value(V("(u(ia{sv}av))", (1, (0, {"children-display": V("s", "submenu")}, kids))))
        elif method == "GetGroupProperties":
            ids = params.unpack()[0] or list(ORDER)
            inv.return_value(V("(a(ia{sv}))", ([(i, item_props(i)) for i in ids if i in ORDER],)))
        elif method == "GetProperty":
            i, name = params.unpack()
            inv.return_value(V("(v)", (item_props(i).get(name, V("s", "")),)))
        elif method == "Event":
            i, ev = params.unpack()[:2]
            inv.return_value(None)
            if i == STOP and ev == "clicked":
                stop()
        elif method == "EventGroup":
            for i, ev, _, _ in params.unpack()[0]:
                if i == STOP and ev == "clicked":
                    stop()
            inv.return_value(V("(ai)", ([],)))
        elif method == "AboutToShow":
            inv.return_value(V("(b)", (False,)))
        elif method == "AboutToShowGroup":
            inv.return_value(V("(aiai)", ([], [])))
        else:
            inv.return_dbus_error("org.freedesktop.DBus.Error.UnknownMethod", method)
    except Exception as e:
        inv.return_dbus_error("org.freedesktop.DBus.Error.Failed", str(e)[:200])

try:
    bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)
    reg = getattr(bus, "register_object_with_closures2", None) or bus.register_object   # (GLib < 2.84)
    reg("/StatusNotifierItem", node.lookup_interface("org.kde.StatusNotifierItem"),
        sni_call, lambda c, s, p, i, n: sni_prop(n), None)
    reg("/MenuBar", node.lookup_interface("com.canonical.dbusmenu"),
        menu_call, lambda c, s, p, i, n: menu_prop(n), None)
    me = "org.kde.StatusNotifierItem-%d-1" % os.getpid()
    bus.call_sync("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "RequestName",
                  V("(su)", (me, 4)), None, Gio.DBusCallFlags.NONE, 5000, None)
except Exception:
    sys.exit(4)                                   # no session bus

WATCHER = ("org.kde.StatusNotifierWatcher", "/StatusNotifierWatcher", "org.kde.StatusNotifierWatcher",
           "RegisterStatusNotifierItem")
try:                                              # with the tray
    bus.call_sync(*WATCHER, V("(s)", (me,)), None, Gio.DBusCallFlags.NONE, 5000, None)
except Exception:
    sys.exit(5)                                   # no tray on this desktop
owner = [bus.call_sync("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "GetNameOwner",
                       V("(s)", (WATCHER[0],)), None, Gio.DBusCallFlags.NONE, 5000, None).unpack()[0]]
def appeared(conn, name, new_owner):              # again, when the tray restarts (a new owner)
    if new_owner != owner[0]:
        owner[0] = new_owner
        conn.call(*WATCHER, V("(s)", (me,)), None, Gio.DBusCallFlags.NONE, 5000, None, None, None)
Gio.bus_watch_name_on_connection(bus, WATCHER[0], Gio.BusNameWatcherFlags.NONE, appeared, None)

def still_there():                                # the sandbox ended some other way
    if start_time(main_pid) != main_start:
        loop.quit()
        return False
    return True
GLib.timeout_add_seconds(2, still_there)
loop.run()
'
linger_watch() {
  local line names act f n=0 me
  trap - EXIT INT HUP USR1
  trap 'kill $(jobs -p) 2>/dev/null; exit 0' TERM
  exec >/dev/null 2>&1 6>&- 8>&- 9>&-
  IFS= read -r -n 300 line || exit 0
  [[ $line == linger* ]] || exit 0
  names=$(printable "${line#linger}" | head -c 150)
  f=$(mktemp "$WORK/linger.XXXXXX") || exit 0
  if command -v notify-send >/dev/null; then
    notify-send -a "$LABEL (sandboxed)" -A stop="Stop it" -- "$LABEL (sandboxed) is still running" \
      "The app has closed, but processes it started are still running in its sandbox:$names" >"$f.n" </dev/null &
    n=$((n + 1))
  fi
  local icon=""
  if [[ -f $DIR/icon.png && ! -L $DIR/icon.png ]]; then icon=$DIR/icon.png; fi
  "$PYTHON" -I -W ignore -c "$TRAY_PY" "$LABEL" "$names" "$icon" "$$" >"$f.t" </dev/null &
  n=$((n + 1))
  while (( n > 0 )); do
    wait -n || true; n=$((n - 1))         # (set -e: no tray = a non-zero status)
    act=$(cat -- "$f.n" "$f.t" 2>/dev/null)
    if [[ $'\n'$act$'\n' == *$'\n'stop$'\n'* ]]; then
      me=$BASHPID
      if [[ $(parent_of "$me" || true) == "$$" ]]; then kill -TERM "$$"; fi
      break
    fi
  done
  local pids; mapfile -t pids < <(jobs -p)
  if (( ${#pids[@]} )); then kill "${pids[@]}" 2>/dev/null; fi    # the other one (notification or tray icon)
}

add_display
add_downloads
if [[ $ON_TTY == 0 ]]; then
  exec 7> >(linger_watch)
  LINGER_PID=$!
fi
APPIMAGE_IN="$APP_IN/$(basename "$APPIMAGE_FILE")"
args+=(
  --setenv TMPDIR "$HOME/.cache/tmp"      # the app's own; emptied on every launch
  --setenv APPIMAGE "$APPIMAGE_IN"        # self-updaters replace this file
  --setenv APPIMAGE_EXTRACT_AND_RUN 1     # no FUSE inside: used when an updater starts
                                          # the new AppImage directly (or unpacking failed)
)
rc=0
run_in_sandbox /bin/sh -c "$inner" sh "$APPIMAGE_IN" "${EXTRA_ARGS[@]}" "$@" </dev/null || rc=$?
if [[ $LOG_REDIRECTED == 1 ]]; then echo "=== $(date '+%F %T') sandbox ended (status $rc)"; fi
exit "$rc"
