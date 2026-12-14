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

