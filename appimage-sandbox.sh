#!/usr/bin/env bash
# appimage-sandbox.sh - run any AppImage inside a bubblewrap sandbox.
#
# Install once (e.g. as ~/.local/bin/appimage-sandbox.sh). Then, for each app,
# make a folder, put its AppImage in it, cd there and run the script:
#
#   mkdir -p ~/Software/paseo && cd ~/Software/paseo
#   mv ~/Downloads/Paseo-*.AppImage .
#   appimage-sandbox.sh                 first run: asks questions, then launches
#
#   appimage-sandbox.sh [app args]      launch the app of the current folder
#   appimage-sandbox.sh --dir DIR ...   use DIR instead of the current folder
#   appimage-sandbox.sh --configure     answer the setup questions again
#   appimage-sandbox.sh --shell         bash shell inside the SAME sandbox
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
#
# Everything for an app stays in its folder:
#   sandbox.conf    your answers + which app this folder belongs to (APP_ID)
#   app/            the AppImage(s), app-writable so self-updates work
#   home/           the sandbox's $HOME: all app state, caches, repos
#   icon.png/.svg   menu icon            sandbox.log   output of menu launches
# Only the menu entry lives elsewhere (~/.local/share/applications/sandboxed-*).
#
# One app per folder: a new AppImage dropped into the folder is moved into app/
# only if it's the same app (an update). Other apps' AppImages are left alone.
#
# The app sees: read-only /usr and /etc, app/ and home/, a private /tmp and
# /run, GPU devices and the Wayland socket - nothing else of your filesystem.
# Network: "isolated" (default) = its own network with full internet access,
# but services on this computer's localhost (127.0.0.1) are out of reach;
# "shared" = this computer's network as is. pasta (package passt) must be
# installed either way: the script refuses to run without it.
# ssh-agent and audio are off unless you enable them during setup.
# X11 is never offered (it lets any client read other windows' keystrokes).
#
# Rule: never run an AppImage from app/ directly. The app can rewrite it (that's
# how self-update works), so only ever start it through this script.

set -euo pipefail

# --- settings: defaults, overridden by sandbox.conf (written by the setup questions) ---
APP_ID=""               # which app this folder belongs to (set automatically)
NAME=""                 # menu / notification name (default: from the AppImage)
CATEGORIES=""           # menu categories, e.g. "Development;" (default: from the AppImage)
SSH_AGENT=0             # 1 = forward your ssh-agent socket (app can USE loaded keys)
AUDIO=0                 # 1 = PipeWire/PulseAudio sockets (playback AND microphone)
GPU=1                   # 1 = GPU acceleration (/dev/dri, NVIDIA devices)
NETWORK=isolated        # isolated = own network, internet only (needs pasta) | shared = this computer's
EXTRA_ARGS=()           # extra arguments always passed to the app
MIN_BWRAP=0.12.0        # refuse older bubblewrap (CVE-2026-87766 is fixed in 0.12.0)
BWRAP_ALLOW_BACKPORT=0  # 1 = accept an older version number IF the escape probe passes
DEFAULT_MIN_BWRAP=$MIN_BWRAP
DNS_FORWARD_ADDR=169.254.1.1   # isolated network: DNS queries to this address go to your resolver

SELF="$(readlink -f "${BASH_SOURCE[0]}")"
ME="$(basename "$SELF")"

# --- command line ---------------------------------------------------------------------
MODE=run
DIR_ARG=""
ADD_HOST=""
while (( $# )); do
  case "$1" in
    --dir)               [[ $# -ge 2 ]] || { echo "$ME: --dir needs a folder" >&2; exit 2; }
                         DIR_ARG=$2; shift 2 ;;
    --dir=*)             DIR_ARG=${1#--dir=}; shift ;;
    --configure)         MODE=configure; shift ;;
    --shell)             MODE=shell; shift; break ;;
    --install-desktop)   MODE=install; shift ;;
    --uninstall-desktop) MODE=uninstall; shift ;;
    --uninstall)         MODE=remove; shift ;;
    --add-ssh-host)      [[ $# -ge 2 ]] || { echo "$ME: --add-ssh-host needs a host name" >&2; exit 2; }
                         MODE=addssh; ADD_HOST=$2; shift 2 ;;
    --add-ssh-host=*)    MODE=addssh; ADD_HOST=${1#--add-ssh-host=}; shift ;;
    -h|--help)           awk 'NR > 1 && !/^#/ {exit} NR > 1' "$SELF" | sed 's/^# \{0,1\}//'; exit 0 ;;
    --)                  shift; break ;;
    *)                   break ;;          # everything else is passed to the app
  esac
done

# Common slip: "appimage-sandbox.sh Foo.AppImage". The AppImage is found
# automatically, and anything given here would be passed to the app itself.
if [[ $MODE == run && $# -gt 0 && ${1,,} == *.appimage ]]; then
  echo "sandbox: ignoring '$1': the AppImage is picked up from the folder automatically (arguments are passed to the app)" >&2
  shift
fi

ON_TTY=0;      [[ -t 2 ]] && ON_TTY=1
INTERACTIVE=0; [[ -t 0 && -t 1 ]] && INTERACTIVE=1

# --- the app folder: --dir, else the current directory --------------------------------
DIR="$(cd -- "${DIR_ARG:-$PWD}" 2>/dev/null && pwd -P)" || { echo "$ME: no such folder: ${DIR_ARG:-$PWD}" >&2; exit 1; }
CONF="$DIR/sandbox.conf"
APP_DIR="$DIR/app"
SBX_HOME="$DIR/home"
LOG="$DIR/sandbox.log"
FOLDER_NAME="$(basename "$DIR")"
LABEL="$FOLDER_NAME"

notify() {
  echo "sandbox: $*" >&2
  if [[ $ON_TTY == 0 ]]; then
    if [[ -f $CONF ]]; then
      printf '%s sandbox: %s\n' "$(date '+%F %T')" "$*" >>"$LOG" 2>/dev/null || true
    fi
    if command -v notify-send >/dev/null; then
      notify-send -a "$LABEL (sandboxed)" -- "$LABEL (sandboxed)" "$*" || true
    fi
  fi
}
die() { notify "$*"; exit 1; }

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
[[ $DIR != / && $DIR != "$(cd ~ && pwd -P)" ]] ||
  die "refusing to use $DIR as an app folder; cd into a folder made for one app (e.g. ~/Software/paseo)"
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

APP_IN=/opt/app                         # where app/ appears inside the sandbox
RUNDIR="/run/user/$(id -u)"             # sandbox XDG_RUNTIME_DIR (private tmpfs)
HOST_RUNDIR="${XDG_RUNTIME_DIR:-$RUNDIR}"
USER_NAME="$(id -un)"
DATA_HOME="${XDG_DATA_HOME:-$HOME/.local/share}"
SLUG="$(printf '%s' "$FOLDER_NAME" | tr '[:upper:]' '[:lower:]' | tr -cs 'a-z0-9' '-' | sed 's/^-//; s/-$//')"
DESKTOP_FILE="$DATA_HOME/applications/sandboxed-${SLUG:-app}-$(printf '%s' "$DIR" | sha256sum | cut -c1-8).desktop"

refresh_menu() {
  if command -v update-desktop-database >/dev/null; then
    update-desktop-database "$DATA_HOME/applications" 2>/dev/null || true
  fi
  if command -v kbuildsycoca6 >/dev/null; then kbuildsycoca6 >/dev/null 2>&1 || true
  elif command -v kbuildsycoca5 >/dev/null; then kbuildsycoca5 >/dev/null 2>&1 || true
  fi
}

if [[ $MODE == uninstall ]]; then
  rm -f -- "$DESKTOP_FILE" "$DIR/icon.png" "$DIR/icon.svg"
  refresh_menu
  echo "Removed $DESKTOP_FILE"
  exit 0
fi
if [[ ($MODE == shell || $MODE == addssh) && ! -f $CONF ]]; then
  die "no sandbox in $DIR yet; run $ME there first"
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

write_conf() {
  local tmp; tmp="$(mktemp "$CONF.XXXXXX")"
  {
    echo "# sandbox.conf - settings for this app folder, sourced on every launch."
    echo "# Written by the setup questions; change them with: $ME --configure"
    echo "# (or edit by hand - it's bash). APP_ID ties this folder to one app."
    printf 'APP_ID=%q\n' "$APP_ID"
    printf 'NAME=%q\n' "$NAME"
    printf 'SSH_AGENT=%q\n' "$SSH_AGENT"
    printf 'AUDIO=%q\n' "$AUDIO"
    printf 'GPU=%q\n' "$GPU"
    printf 'NETWORK=%q\n' "$NETWORK"
    printf 'EXTRA_ARGS=('
    if (( ${#EXTRA_ARGS[@]} > 0 )); then printf ' %q' "${EXTRA_ARGS[@]}"; fi
    echo ' )'
    if [[ -n $CATEGORIES ]]; then printf 'CATEGORIES=%q\n' "$CATEGORIES"; fi
    if [[ $BWRAP_ALLOW_BACKPORT == 1 ]]; then echo 'BWRAP_ALLOW_BACKPORT=1'; fi
    if [[ $MIN_BWRAP != "$DEFAULT_MIN_BWRAP" ]]; then printf 'MIN_BWRAP=%q\n' "$MIN_BWRAP"; fi
  } >"$tmp"
  chmod 0644 "$tmp"
  mv -f -- "$tmp" "$CONF"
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
  echo "3. Audio: sound output AND microphone access (PipeWire / PulseAudio)."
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
6. Network. Both choices give the app full internet access: websites, online
   services and APIs, downloads, its own updates, and outgoing SSH to other
   machines. They differ in what the app can reach on THIS computer.

   Isolated (recommended)
     The app gets its own private network, connected to the internet through
     pasta. Programs on this computer that listen only on "localhost"
     (127.0.0.1) are out of its reach, for example:
       - databases and development servers you run locally
       - Docker or Podman APIs, and other local admin tools
       - other apps' local control ports, such as the same app (or its
         background server) running outside this sandbox
       - the printing service's web page (localhost:631)
     Many of these accept anyone who can connect, with no password. From an
     isolated sandbox, a misbehaving app can't use them to act outside it.
     Nothing on this computer or your network can connect in to the app
     either, and ports it opens never clash with ports in use outside it.
     It can still reach other devices on your local network, like any
     device on that network can.

   Shared
     The app uses this computer's network exactly as it is, like a normal
     program. It can connect to everything listed above, and any server it
     starts can be reached from this computer (and, depending on how it
     listens, from your network). Only choose this for an app that really
     needs to talk to something running on this computer.

EOF
  local iso=1
  [[ $NETWORK == isolated ]] || iso=0
  ask_yn iso "   Isolate the network? (n = shared)"
  if [[ $iso == 1 ]]; then NETWORK=isolated; else NETWORK=shared; fi
  write_conf
  LABEL="$NAME"
  echo
  echo "Saved $CONF"
}

offer_menu_entry() {
  local add=1
  if [[ -f $DESKTOP_FILE ]]; then
    ask_yn add "Update the app menu entry to match?"
  else
    ask_yn add "Add \"$NAME (sandboxed)\" to the app menu?"
  fi
  if [[ $add == 1 ]]; then "$SELF" --dir "$DIR" --install-desktop || true; fi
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
if [[ $MODE == remove ]]; then
  [[ -f $CONF ]] || die "no sandbox in $DIR (no sandbox.conf); nothing to uninstall"
  [[ $INTERACTIVE == 1 ]] || die "--uninstall needs a terminal: it asks before deleting anything"
  exec 9>"$DIR/.sandbox.lock"
  flock -n 9 || die "$LABEL is running; close it (and any --shell sessions) first"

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
    ask_yn keep "Keep $(basename "$keep_file") in this folder, so you can set it up again later?"
  else
    keep=0
  fi
  echo "Delete home/ too? This can't be undone."
  read -r -p "Type delete to delete it; anything else keeps it: " a || a=""
  del_home=0; [[ $a == delete ]] && del_home=1
  go=0
  ask_yn go "Uninstall now?"
  [[ $go == 1 ]] || { echo "Nothing changed."; exit 1; }

  rm -f -- "$DESKTOP_FILE" "$DIR/icon.png" "$DIR/icon.svg"
  refresh_menu
  if [[ $keep == 1 ]]; then mv -f -- "$keep_file" "$DIR/"; fi
  rm -rf -- "$APP_DIR"                   # rm never follows symlinks inside these
  if [[ $del_home == 1 ]]; then rm -rf -- "$SBX_HOME"; fi
  rm -f -- "$CONF" "$LOG" "$LOG.old" "$DIR/.sandbox-resolv.conf"
  rm -rf -- "$DIR/.sandbox-ssh_config.d"
  exec 9>&-
  rm -f -- "$DIR/.sandbox.lock"

  echo
  echo "Uninstalled."
  [[ $keep == 1 ]] && echo "  Kept: $DIR/$(basename "$keep_file")  (run $ME here to set it up again)"
  [[ $del_home == 0 ]] && echo "  Kept: $SBX_HOME  (the app's data; delete it yourself when you're sure)"
  if rmdir -- "$DIR" 2>/dev/null; then echo "  Removed the now-empty folder $DIR"; fi
  exit 0
fi

check_bwrap
# pasta (package passt) is required whatever the network setting, so isolation
# is always available. Checked before any setup questions.
command -v pasta >/dev/null || die "pasta is required but not installed: sudo apt install passt"
# The distro's python3, not a pyenv/venv one first in PATH.
if [[ -x /usr/bin/python3 ]]; then PYTHON=/usr/bin/python3
else PYTHON="$(command -v python3)" || die "python3 is required (to connect the sandbox network): sudo apt install python3"
fi

# --- the main sandbox --------------------------------------------------------------------
build_args() {
  local d n s wl agent rc_target v
  args=(
    --unshare-all                      # new user/pid/ipc/uts/cgroup/network namespaces
    --die-with-parent
    --new-session                      # nothing inside can inject keystrokes into a terminal
    --clearenv                         # don't leak host env (tokens, DISPLAY, ...)
    --ro-bind /usr /usr
    --ro-bind /etc /etc
  )
  for d in /bin /sbin /lib /lib32 /lib64 /libx32; do      # usrmerge symlinks or dirs
    if [[ -L $d ]]; then args+=(--symlink "$(readlink "$d")" "$d")
    elif [[ -d $d ]]; then args+=(--ro-bind "$d" "$d"); fi
  done
  args+=(
    --tmpfs /tmp
    --tmpfs /var --dir /var/tmp
    --tmpfs /run --dir "$RUNDIR"
    --bind "$SBX_HOME" "$HOME"         # the only writable host locations
    --bind "$APP_DIR"  "$APP_IN"
    --proc /proc
    --dev /dev
    --tmpfs /dev/shm
    --ro-bind /sys /sys
  )
  if [[ $GPU == 1 ]]; then
    args+=(--dev-bind-try /dev/dri /dev/dri)
    for n in /dev/nvidia*; do [[ -e $n ]] && args+=(--dev-bind "$n" "$n"); done
  fi

  # /etc/resolv.conf is often a symlink into /run (systemd-resolved, NetworkManager)
  rc_target="$(readlink -f /etc/resolv.conf || true)"
  if [[ $NETWORK == shared ]]; then
    args+=(--share-net --ro-bind-try /run/systemd/resolve /run/systemd/resolve)
    if [[ $rc_target == /run/* && -e $rc_target ]]; then
      args+=(--ro-bind "$rc_target" "$rc_target")
    fi
  else
    # Own network namespace (pasta connects it to the internet when the app runs).
    # DNS goes to an address that pasta forwards to your normal resolver.
    local resolv="${XDG_RUNTIME_DIR:+$XDG_RUNTIME_DIR/appimage-sandbox-resolv.conf}"
    resolv=${resolv:-$DIR/.sandbox-resolv.conf}
    printf 'nameserver %s\n' "$DNS_FORWARD_ADDR" >"$resolv"
    args+=(--ro-bind "$resolv" "${rc_target:-/etc/resolv.conf}")
  fi

  # ssh refuses Include'd config files (Ubuntu's ssh_config includes
  # ssh_config.d/*.conf) unless they're owned by root or by you, and inside the
  # sandbox root's files show up as owned by "nobody". So the sandbox gets your
  # own read-only copies. Updated in place with atomic renames: other running
  # sandboxes use the same folder.
  if [[ -d /etc/ssh/ssh_config.d ]]; then
    local sshd f name tmp
    sshd="${XDG_RUNTIME_DIR:+$XDG_RUNTIME_DIR/appimage-sandbox-ssh_config.d}"
    sshd=${sshd:-$DIR/.sandbox-ssh_config.d}
    mkdir -p -m 0755 -- "$sshd"
    for f in /etc/ssh/ssh_config.d/*; do
      [[ -f $f && -r $f ]] || continue
      name=$(basename -- "$f")
      if ! cmp -s -- "$f" "$sshd/$name"; then
        tmp=$(mktemp "$sshd/.new.XXXXXX")
        cat -- "$f" >"$tmp"
        chmod 0644 -- "$tmp"                 # ssh also refuses group-writable ones
        mv -f -- "$tmp" "$sshd/$name"
      fi
    done
    for f in "$sshd"/*; do                   # drop files no longer on the host
      if [[ -e $f && ! -e /etc/ssh/ssh_config.d/$(basename -- "$f") ]]; then rm -f -- "$f"; fi
    done
    args+=(--ro-bind "$sshd" /etc/ssh/ssh_config.d)
  fi

  args+=(
    --setenv HOME "$HOME"
    --setenv USER "$USER_NAME"
    --setenv LOGNAME "$USER_NAME"
    --setenv SHELL /bin/bash
    --setenv PATH "$HOME/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
    --setenv XDG_RUNTIME_DIR "$RUNDIR"
    --setenv TMPDIR "$HOME/.cache/tmp"      # on disk: AppImages extract here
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
  if [[ ${XDG_SESSION_TYPE:-} == x11 && $MODE == run ]]; then
    die "this is an X11 session; refusing to run (Wayland only). Log into a Plasma (Wayland) session."
  fi
  wl=${WAYLAND_DISPLAY:-}
  [[ -z $wl || $wl == /* ]] || wl="$HOST_RUNDIR/$wl"
  if [[ -n $wl && -S $wl ]]; then
    args+=(--ro-bind "$wl" "$RUNDIR/wayland-0"
           --setenv WAYLAND_DISPLAY wayland-0
           --setenv XDG_SESSION_TYPE wayland
           --setenv MOZ_ENABLE_WAYLAND 1
           --setenv ELECTRON_OZONE_PLATFORM_HINT wayland
           --setenv QT_QPA_PLATFORM wayland
           --setenv GDK_BACKEND wayland
           --setenv SDL_VIDEODRIVER wayland)
  elif [[ $MODE == run ]]; then
    die "no Wayland display found (WAYLAND_DISPLAY='${WAYLAND_DISPLAY:-}'); refusing to run (Wayland only, never X11)."
  fi

  if [[ $SSH_AGENT == 1 ]]; then
    agent=""
    for s in "${SSH_AUTH_SOCK:-}" "$HOST_RUNDIR/ssh-agent.socket" "$HOST_RUNDIR/openssh_agent" \
             "$HOST_RUNDIR/gcr/ssh" "$HOST_RUNDIR/keyring/ssh"; do
      if [[ -n $s && -S $s ]]; then agent=$s; break; fi
    done
    if [[ -n $agent ]]; then
      args+=(--ro-bind "$agent" "$RUNDIR/ssh-agent.sock" --setenv SSH_AUTH_SOCK "$RUNDIR/ssh-agent.sock")
    elif [[ $MODE == run ]]; then
      notify "no ssh-agent found; SSH logins from $LABEL won't have your keys"
    fi
  fi

  if [[ $AUDIO == 1 ]]; then
    if [[ -S $HOST_RUNDIR/pipewire-0 ]]; then
      args+=(--ro-bind "$HOST_RUNDIR/pipewire-0" "$RUNDIR/pipewire-0")
    fi
    if [[ -S $HOST_RUNDIR/pulse/native ]]; then
      args+=(--ro-bind "$HOST_RUNDIR/pulse/native" "$RUNDIR/pulse/native"
             --setenv PULSE_SERVER "unix:$RUNDIR/pulse/native")
    fi
  fi
}

# --- which app is this? ----------------------------------------------------------------------
# Prints "ID <name of the AppImage's .desktop file>" and "NAME <its Name=>".
# shellcheck disable=SC2016  # expanded inside a sandbox, not here
ID_SNIPPET='
"$1" --appimage-extract "*.desktop" >/dev/null || echo "(--appimage-extract exited with status $?)" >&2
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
identify_dropped() {
  local f=$1 d out errf a=()
  chmod u+x -- "$f"     # your own download, in your own folder
  a=(--unshare-all --die-with-parent --new-session --clearenv
     --ro-bind /usr /usr --ro-bind /etc /etc --proc /proc --dev /dev --tmpfs /tmp
     --ro-bind "$f" /tmp/candidate.AppImage
     --setenv PATH /usr/bin:/bin --setenv HOME /tmp --chdir /tmp)
  for d in /bin /sbin /lib /lib32 /lib64 /libx32; do
    if [[ -L $d ]]; then a+=(--symlink "$(readlink "$d")" "$d")
    elif [[ -d $d ]]; then a+=(--ro-bind "$d" "$d"); fi
  done
  errf=$(mktemp)
  out=$("$BWRAP" "${a[@]}" -- /bin/sh -c "$ID_SNIPPET" sh /tmp/candidate.AppImage </dev/null 2>"$errf" | head -c 4096) || true
  # Keep a short, printable excerpt of any error to explain a failed lookup.
  R_ERR=$(head -c 300 -- "$errf" | LC_ALL=C tr -c '[:print:]' ' ' | tr -s ' ')
  rm -f -- "$errf"
  parse_identity "$out" "$(basename "$f")"
  [[ $R_ID != file:* ]] || R_ERR=${R_ERR:-no .desktop file found inside}
}

# The AppImage already in app/ is only ever touched inside the main sandbox.
identify_installed() {
  local out file
  mkdir -p "$SBX_HOME"
  # shellcheck disable=SC2016
  out=$("$BWRAP" "${args[@]}" -- /bin/sh -c '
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

# Run a command in the sandbox. With NETWORK=isolated, bwrap creates the network
# namespace and waits; pasta attaches to it from outside (it never runs inside
# the sandbox), and only then does the command start. If pasta fails, the
# sandbox is killed: the app never runs on a half-configured network.
# Starts pasta from inside the user namespace that owns the sandbox's network.
PASTA_LAUNCHER='
import os, sys, fcntl
pid, opts = sys.argv[1], sys.argv[2:]
netns = f"/proc/{pid}/ns/net"
CLONE_NEWUSER = 0x10000000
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
os.execvp("pasta", ["pasta", *opts, "--netns", netns])
'
NET_HELPER_PID=""
run_in_sandbox() {   # run_in_sandbox CMD...   -> the command's exit status
  if [[ $NETWORK != isolated ]]; then
    "$BWRAP" "${args[@]}" -- "$@"
    return
  fi
  command -v pasta >/dev/null ||
    die "network isolation needs pasta: sudo apt install passt (or choose a shared network with --configure)"
  local d rc=0 msg
  d="$(mktemp -d "${XDG_RUNTIME_DIR:-/tmp}/appimage-sandbox-net.XXXXXX")"
  mkfifo "$d/info" "$d/go"
  (
    exec 7<"$d/info" 8>"$d/go"
    pid=""
    while IFS= read -r -t 30 line <&7; do
      if [[ $line =~ \"child-pid\":\ *([0-9]+) ]]; then pid=${BASH_REMATCH[1]}; break; fi
    done
    exec 7<&-
    if [[ -z $pid ]]; then echo "couldn't find the sandbox to connect its network" >"$d/error"; exit 1; fi
    # bwrap --dev puts the sandbox's processes one user namespace below the
    # one that owns its network, and pasta needs to act from the owner's. So
    # ask the kernel which user namespace owns the network (NS_GET_USERNS),
    # join it, and start pasta there for that network.
    # -t/-u none: nothing on your computer can connect in; -T/-U none and
    # --no-map-gw: nothing inside can reach your computer's localhost.
    if ! "$PYTHON" -I -c "$PASTA_LAUNCHER" "$pid" \
           --config-net --quiet --no-map-gw -t none -u none -T none -U none \
           --dns-forward "$DNS_FORWARD_ADDR" >"$d/pasta.log" 2>&1 8>&-; then
      { echo "pasta couldn't set up the sandbox's network:"
        grep -v 'syslog' "$d/pasta.log" | tail -n 5; } >"$d/error"
      kill -KILL "$pid" 2>/dev/null
      exit 1
    fi
    printf go >&8
  ) </dev/null >/dev/null 2>&1 9>&- &
  NET_HELPER_PID=$!
  "$BWRAP" "${args[@]}" --info-fd 3 --block-fd 4 -- "$@" 3>"$d/info" 4<"$d/go" || rc=$?
  wait "$NET_HELPER_PID" 2>/dev/null || true
  if [[ -f $d/error ]]; then
    msg="$(cat -- "$d/error")"
    rm -rf -- "$d"
    die "$msg"
  fi
  rm -rf -- "$d"
  return "$rc"
}

build_args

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
  local host=$1 out errf k v f pub keyline name fp lookup port prog kh_lines=0 tmpd res
  local -A cfg=() def=()
  local copied=() pubs=() warn=() hint=()
  [[ $host =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]] ||
    die "--add-ssh-host: '$host' isn't a plain host name or ssh alias (like br1-devbox or example.com)"
  command -v ssh >/dev/null || die "ssh is not installed on this computer"

  # What ssh would use for HOST with your config, and with no config at all:
  # only settings that differ come from your config.
  errf=$(mktemp)
  out=$(ssh -G "$host" </dev/null 2>"$errf") ||
    { v=$(head -c 300 -- "$errf"); rm -f -- "$errf"; die "ssh couldn't read the settings for '$host': $v"; }
  rm -f -- "$errf"
  while IFS= read -r v; do [[ -n $v ]] && cfg[${v%% *}]+="${v#* }"$'\n'; done <<<"$out"
  out=$(ssh -G -F /dev/null "$host" </dev/null 2>/dev/null) || true
  while IFS= read -r v; do [[ -n $v ]] && def[${v%% *}]+="${v#* }"$'\n'; done <<<"$out"
  [[ -n ${cfg[hostname]-} ]] || die "ssh -G $host gave no settings"
  one() { local x=${cfg[$1]-}; printf '%s' "${x%%$'\n'*}"; }
  set_by_you() { [[ -n ${cfg[$1]-} && ${cfg[$1]} != "${def[$1]-}" ]]; }

  tmpd=$(mktemp -d "${XDG_RUNTIME_DIR:-/tmp}/appimage-sandbox-ssh.XXXXXX")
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
      if [[ -z $fp ]] || ! ssh-add -l 2>/dev/null | grep -qF -- " $fp "; then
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
  out=$("$BWRAP" "${args[@]}" --ro-bind "$tmpd" /run/add-ssh-host \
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
  identify_installed
  APP_ID=$R_ID; SUGGESTED_NAME=$R_NAME
  if [[ -f $CONF && -n $APP_ID ]]; then
    write_conf
    echo "sandbox: this folder now remembers its app: $APP_ID" >&2
  fi
fi

# New downloads dropped into the folder: same app -> update, other app -> refuse.
dropped=(); accepted=(); rejected=(); seen=(); ID_NOTE=""
shopt -s nullglob nocaseglob
for f in "$DIR"/*.appimage; do
  if [[ -f $f && ! -L $f ]]; then dropped+=("$f"); fi
done
shopt -u nullglob nocaseglob
for f in "${dropped[@]}"; do
  identify_dropped "$f"
  seen+=("$(basename "$f") (${R_ID:-unrecognised})")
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
    rejected+=("$(basename "$f") (${R_ID:-unrecognised})")
  fi
done

if [[ ! -f $CONF ]]; then
  # ---- brand new sandbox ----
  if (( ${#rejected[@]} > 0 )); then
    list=$(printf '%s, ' "${seen[@]}")
    die "found AppImages of more than one app here: ${list%, }. One app per folder: move the others to their own folders."
  fi
  [[ -n $APP_ID ]] || die "no AppImage in $DIR. cd into the app's folder (or use --dir), with its .AppImage in it."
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
  mkdir -p "$APP_DIR" "$SBX_HOME"
  for f in "${accepted[@]}"; do mv -f -- "$f" "$APP_DIR/"; done
  run_setup "$SUGGESTED_NAME"
  build_args                                 # settings may have changed
  if [[ $MODE != install ]]; then offer_menu_entry; fi
  [[ $MODE != configure ]] || exit 0
  echo
else
  # ---- existing sandbox ----
  mkdir -p "$APP_DIR" "$SBX_HOME"
  for f in "${accepted[@]}"; do
    mv -f -- "$f" "$APP_DIR/"
    echo "sandbox: added $(basename "$f") to app/ (same app: $APP_ID)" >&2
  done
  for r in "${rejected[@]}"; do
    notify "left $r where it is: this folder belongs to '$APP_ID'. Give other apps their own folder."
  done
  if [[ $MODE == configure ]]; then
    [[ $INTERACTIVE == 1 ]] || die "--configure needs a terminal"
    echo "Sandbox settings for $DIR (app: $APP_ID)"
    run_setup "$SUGGESTED_NAME"
    offer_menu_entry
    exit 0
  fi
fi

APPIMAGE_FILE="$(newest_installed)"
if [[ $MODE == run || $MODE == install ]]; then
  [[ -n $APPIMAGE_FILE ]] || die "no .AppImage in $APP_DIR"
fi
if [[ $MODE == run ]]; then
  exec 9>"$DIR/.sandbox.lock"    # one instance per folder; lock file is out of the app's reach
  flock -n 9 || die "$LABEL is already running"
fi

# --- --shell ------------------------------------------------------------------------------
if [[ $MODE == shell ]]; then
  # --noprofile --norc: home/ is app-writable, so its dotfiles are never run.
  if [[ $# -eq 0 && -t 0 && -t 1 ]]; then
    if [[ -x /usr/bin/script ]]; then
      echo "sandbox: shell inside the $LABEL sandbox (\$HOME = $SBX_HOME). 'exit' to leave." >&2
      # script(1) gives the shell its own pseudo-terminal inside the sandbox,
      # so job control and Ctrl-C work despite --new-session.
      run_in_sandbox /usr/bin/script -qefc \
        'PS1="[sandbox] \w \\\$ " exec /bin/bash --noprofile --norc -i' /dev/null
      exit $?
    fi
    echo "sandbox: 'script' (util-linux) not found; shell has no job control" >&2
  fi
  run_in_sandbox /bin/bash --noprofile --norc "$@"
  exit $?
fi

# --- --install-desktop ----------------------------------------------------------------
if [[ $MODE == install ]]; then
  for x in "$SELF" "$DIR"; do
    [[ $x != *[\"\`\$\\]* && $x != *$'\n'* ]] ||
      die "the path $x contains \" \` \$ \\ or a newline - move it somewhere plainer"
  done

  # Runs INSIDE the sandbox (the AppImage is never executed on the host) and
  # prints what it found on stdout. The host never reads files from home/, so a
  # compromised app has nothing to swap under us.
  # shellcheck disable=SC2016  # expanded inside the sandbox, not here
  extract='
set -e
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
  out=$("$BWRAP" "${args[@]}" -- /bin/bash --noprofile --norc -c "$extract" </dev/null | head -c 8000000) || true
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
  tmpicon="$(mktemp)"
  if [[ ($icon_type == png || $icon_type == svg) && -n $icon_b64 ]] &&
     printf '%s' "$icon_b64" | base64 -d >"$tmpicon" 2>/dev/null; then
    size=$(stat -c %s -- "$tmpicon"); ok=0
    if [[ $icon_type == png ]]; then
      (( size <= 5000000 )) &&
        [[ $(head -c 8 -- "$tmpicon" | od -An -tx1 | tr -d ' \n') == 89504e470d0a1a0a ]] && ok=1
    else
      (( size <= 1000000 )) && grep -qi '<svg' -- "$tmpicon" &&
        ! grep -qiE '<script|<!entity|<foreignobject|(href|src)="(https?|file):' -- "$tmpicon" && ok=1
    fi
    if [[ $ok == 1 ]]; then
      rm -f -- "$DIR/icon.png" "$DIR/icon.svg"
      install -m 0644 -- "$tmpicon" "$DIR/icon.$icon_type"
      icon_line="Icon=$DIR/icon.$icon_type"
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
  } >"$tmp"
  chmod 0644 "$tmp"
  mv -f -- "$tmp" "$DESKTOP_FILE"
  if command -v desktop-file-validate >/dev/null; then desktop-file-validate "$DESKTOP_FILE" || true; fi
  refresh_menu
  echo "Installed \"$menu_name (sandboxed)\": $DESKTOP_FILE"
  exit 0
fi

# --- run ----------------------------------------------------------------------------
# Inside the sandbox: unpack each AppImage version once (into home/.cache/
# appimage-sandbox, old versions removed) and start it from there - much faster
# than unpacking on every launch. If unpacking fails, start the AppImage directly.
# Then keep the sandbox alive for as long as anything else is still running in it
# (except stuck link openers, which are ended). Self-updaters (e.g. electron-updater)
# swap the AppImage in app/ and launch the new version just before the old one
# exits; without this wait, bwrap would tear down the PID namespace and kill it.
# shellcheck disable=SC2016  # expanded inside the sandbox, not here
inner='
mkdir -p "$TMPDIR"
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
  if (cd "$tmp" && "$ai" --appimage-extract >/dev/null 2>&1) && [ -x "$tmp/squashfs-root/AppRun" ]; then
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
  "$APPDIR/AppRun" "$@"
else
  "$ai" "$@"
fi
rc=$?
said=0
while :; do
  busy=0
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
  done
  [ "$busy" = 1 ] || break
  if [ "$said" = 0 ]; then
    echo "sandbox: waiting for remaining sandboxed processes (updated app / background helper)..." >&2
    said=1
  fi
  sleep 2
done
exit "$rc"
'

# App output never reaches your terminal (or the log) raw: escape characters are
# defanged so a compromised app can't drive your terminal emulator. Launched from
# the menu (no terminal), output goes to sandbox.log.
sanitize() { LC_ALL=C sed -u -e 's/\x1b/^[/g' -e 's/\xc2\x9b/^[[/g' -e 's/\x9b/^[[/g'; }
if [[ $ON_TTY == 1 ]]; then
  exec > >(sanitize >&2) 2>&1
else
  if [[ -f $LOG && $(stat -c %s "$LOG") -gt 2000000 ]]; then mv -f "$LOG" "$LOG.old"; fi
  exec > >(sanitize >>"$LOG") 2>&1
  echo "=== $(date '+%F %T') launch"
fi
SAN_PID=$!
# on exit, let the filter flush so the last messages aren't lost
# shellcheck disable=SC2154  # _rc is assigned inside the trap string
trap '_rc=$?; exec >&- 2>&-; wait "$SAN_PID" 2>/dev/null; exit $_rc' EXIT

APPIMAGE_IN="$APP_IN/$(basename "$APPIMAGE_FILE")"
args+=(
  --setenv APPIMAGE "$APPIMAGE_IN"        # self-updaters replace this file
  --setenv APPIMAGE_EXTRACT_AND_RUN 1     # no FUSE inside: used when an updater starts
                                          # the new AppImage directly (or unpacking failed)
)
run_in_sandbox /bin/sh -c "$inner" sh "$APPIMAGE_IN" "${EXTRA_ARGS[@]}" "$@" </dev/null 9>&-
