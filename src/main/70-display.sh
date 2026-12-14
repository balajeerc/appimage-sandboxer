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
#@include py/wl_context.py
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

