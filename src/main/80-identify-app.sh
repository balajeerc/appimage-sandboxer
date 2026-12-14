# --- which app is this? ----------------------------------------------------------------------
# Prints "ID <name of the AppImage's .desktop file>" and "NAME <its Name=>".
# shellcheck disable=SC2016  # expanded inside a sandbox, not here
ID_SNIPPET='
#@include sh/identify.sh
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

