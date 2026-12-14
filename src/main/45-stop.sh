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

