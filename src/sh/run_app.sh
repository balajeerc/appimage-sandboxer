trap : TERM
app_path=$PATH
# shellcheck disable=SC2016,SC2089,SC2090,SC2123  # the main script splices in SYS_PATH here
export PATH='"$SYS_PATH"'
rm -rf "$TMPDIR" 2>/dev/null; mkdir -p "$TMPDIR"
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
  if (cd "$tmp" && "$ai" --appimage-extract >/dev/null 2>&1 7>&-) && [ -x "$tmp/squashfs-root/AppRun" ]; then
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
  PATH=$app_path "$APPDIR/AppRun" "$@" 7>&-
else
  PATH=$app_path "$ai" "$@" 7>&-
fi
rc=$?
# Why the app ended (the sandbox may stay up for processes it left running).
if [ "$rc" -gt 128 ] && [ "$rc" -lt 192 ]; then
  echo "sandbox: $(date "+%F %T") the app was ended by signal $(kill -l $((rc - 128)) 2>/dev/null || echo $((rc - 128))) (status $rc)" >&2
else
  echo "sandbox: $(date "+%F %T") the app exited (status $rc)" >&2
fi
said=0
while :; do
  busy=0 names=""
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
    case " $names " in *" $c "*) ;; *) names="$names $c" ;; esac
  done
  [ "$busy" = 1 ] || break
  if [ "$said" = 0 ]; then
    echo "sandbox: the app has exited, but processes it started are still running in its sandbox:$names. Waiting for them (an updated version, or a background helper); --stop ends them." >&2
    (trap "" PIPE; echo "linger$names" >&7) 2>/dev/null
    exec 7>&-
    said=1
  fi
  sleep 2
done
exit "$rc"
