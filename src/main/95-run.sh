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
#@include sh/run_app.sh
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
#@include py/ignore_stop_signals.py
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
#@include py/tray.py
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
