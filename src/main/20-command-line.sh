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

