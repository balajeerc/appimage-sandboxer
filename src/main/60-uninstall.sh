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

