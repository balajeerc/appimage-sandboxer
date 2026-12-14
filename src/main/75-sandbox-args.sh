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

