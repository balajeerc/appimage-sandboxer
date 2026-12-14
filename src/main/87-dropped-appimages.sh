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

