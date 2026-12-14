# --- --install-desktop ----------------------------------------------------------------
if [[ $MODE == install ]]; then
  for x in "$SELF" "$DIR"; do
    [[ $x != *[\"\`\$\\]* && $x != *$'\n'* ]] ||
      die "the path $x contains \" \` \$ \\ or a newline - move it somewhere plainer"
  done

  # Runs INSIDE the sandbox (the AppImage is never executed on the host) and
  # prints what it found on stdout. The host never reads files from home/, so a
  # compromised app has nothing to swap under us. Only PNG icons come out: an
  # SVG icon is turned into a PNG in here, with whichever converter the system
  # has (rsvg-convert, ksvgtopng, ImageMagick), so no SVG the app chose is ever
  # parsed outside the sandbox (by the menu, taskbar or file manager).
  # shellcheck disable=SC2016  # expanded inside the sandbox, not here
  extract='
#@include sh/desktop_export.sh
'
  echo "Reading name and icon from the AppImage (inside the sandbox)..."
  # stdin and stderr: nothing from inside may reach (or read) the terminal.
  out=$(spawn_bwrap "${hargs[@]}" -- /bin/bash --noprofile --norc -c "$extract" </dev/null 2>/dev/null | head -c 8000000) || true
  [[ -n $out ]] || echo "sandbox: couldn't read metadata from the AppImage; using defaults" >&2

  # Everything from the sandbox is untrusted data: whitelist characters, cap sizes.
  field() { printf '%s\n' "$out" | sed -n "s/^$1 //p" | head -n1; }
  emb_name=$(field NAME | LC_ALL=C tr -cd 'A-Za-z0-9 ._()+-' | head -c 60)
  emb_cats=$(field CATEGORIES | LC_ALL=C tr -cd 'A-Za-z0-9;-' | head -c 200)
  wmclass=$(field WMCLASS | LC_ALL=C tr -cd 'A-Za-z0-9._-' | head -c 100)
  menu_name="${NAME:-${emb_name:-$FOLDER_NAME}}"
  cats="${CATEGORIES:-${emb_cats:-Utility;}}"

  icon_line="Icon=application-x-executable"
  icon_rec=$(field ICON)
  icon_type=${icon_rec%% *}; icon_b64=${icon_rec#* }
  tmpicon="$(mktemp "$WORK/icon.XXXXXX")"
  rm -f -- "$DIR/icon.svg"                    # older versions accepted SVG icons
  if [[ $icon_type == png && -n $icon_b64 ]] &&
     printf '%s' "$icon_b64" | base64 -d >"$tmpicon" 2>/dev/null; then
    size=$(stat -c %s -- "$tmpicon")
    if (( size <= 5000000 )) &&
       [[ $(head -c 8 -- "$tmpicon" | od -An -tx1 | tr -d ' \n') == 89504e470d0a1a0a ]]; then
      rm -f -- "$DIR/icon.png"
      install -m 0644 -- "$tmpicon" "$DIR/icon.png"
      icon_line="Icon=$DIR/icon.png"
    fi
  fi
  rm -f -- "$tmpicon"
  [[ $icon_line == "Icon=$DIR/"* ]] || echo "sandbox: no usable icon found, using a generic one" >&2

  mkdir -p "$(dirname "$DESKTOP_FILE")"
  tmp="$(mktemp "$DESKTOP_FILE.XXXXXX")"
  {
    echo "[Desktop Entry]"
    echo "Type=Application"
    echo "Name=$menu_name (sandboxed)"
    echo "Comment=$menu_name running in a bubblewrap sandbox"
    echo "Exec=\"${SELF//%/%%}\" --dir \"${DIR//%/%%}\""
    echo "TryExec=$SELF"
    echo "$icon_line"
    echo "Terminal=false"
    echo "StartupNotify=true"
    [[ -n $wmclass ]] && echo "StartupWMClass=$wmclass"
    echo "Categories=$cats"
    echo "X-AppImageSandbox-Dir=$DIR"
  } >"$tmp"
  chmod 0644 "$tmp"
  mv -f -- "$tmp" "$DESKTOP_FILE"
  if command -v desktop-file-validate >/dev/null; then desktop-file-validate "$DESKTOP_FILE" || true; fi
  refresh_menu
  echo "Installed \"$menu_name (sandboxed)\": $DESKTOP_FILE"
  # Entries of folders that were moved or deleted (nothing is removed automatically:
  # the folder may just be on a drive that isn't mounted).
  shopt -s nullglob
  for f in "$DATA_HOME/applications"/appimage-sandbox.*.desktop "$DATA_HOME/applications"/sandboxed-*.desktop; do
    [[ $f != "$DESKTOP_FILE" ]] || continue
    d=$(sed -n 's/^X-AppImageSandbox-Dir=//p' -- "$f" | head -n1)
    [[ -n $d ]] || d=$(sed -n 's/^Exec=.* --dir "\(.*\)"$/\1/p' -- "$f" | head -n1 | sed 's/%%/%/g')
    if [[ $d == /* && ! -f $d/sandbox.conf ]]; then
      echo "sandbox: the menu entry $f is for $(printable "$d"), which is no longer a sandbox folder."
      echo "         Remove it with: $ME --uninstall-desktop --dir '$(printable "$d")'"
    fi
  done
  shopt -u nullglob
  exit 0
fi

