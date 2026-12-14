set -e
# shellcheck disable=SC2012  # newest by date; the host checks what this prints
ai=$(ls -t /opt/app/*.[Aa]pp[Ii]mage 2>/dev/null | head -n1)
[ -n "$ai" ] || { echo "no AppImage found" >&2; exit 1; }
chmod u+x "$ai"
mkdir -p "$HOME/.cache"
w=$(mktemp -d "$HOME/.cache/desktop-export.XXXXXX"); cd "$w"
for p in "*.desktop" "usr/share/icons/*" "*.png" "*.svg"; do
  "$ai" --appimage-extract "$p" >/dev/null 2>&1 || true
done
r=squashfs-root
icon=$(find $r/usr/share/icons -type f -path "*/apps/*.png" 2>/dev/null | sort -V | tail -n1)
[ -n "$icon" ] || icon=$(find $r -maxdepth 1 -type f -name "*.png" | head -n1)
[ -n "$icon" ] || icon=$(find $r/usr/share/icons -type f -path "*/apps/*.svg" 2>/dev/null | head -n1)
[ -n "$icon" ] || icon=$(find $r -maxdepth 1 -type f -name "*.svg" | head -n1)
if [ -n "$icon" ] && [ "${icon##*.}" = svg ]; then
  svg=$icon icon="" png=$w/icon-converted.png
  if command -v rsvg-convert >/dev/null && rsvg-convert -w 256 -h 256 -a -o "$png" "$svg"; then icon=$png
  elif command -v ksvgtopng6 >/dev/null && QT_QPA_PLATFORM=offscreen ksvgtopng6 256 256 "$w/$svg" "$png"; then icon=$png
  elif command -v ksvgtopng >/dev/null && QT_QPA_PLATFORM=offscreen ksvgtopng 256 256 "$w/$svg" "$png"; then icon=$png
  elif command -v magick >/dev/null && magick -background none -density 384 "$svg" -resize 256x256 "png:$png"; then icon=$png
  elif command -v convert >/dev/null && convert -background none -density 384 "$svg" -resize 256x256 "png:$png"; then icon=$png
  fi
  [ -s "$png" ] || icon=""
fi
desk=$(find $r -maxdepth 1 -type f -name "*.desktop" | head -n1)
if [ -n "$desk" ]; then
  key() { grep -m1 "^$1=" "$desk" | cut -d= -f2- || true; }
  echo "NAME $(key Name)"
  echo "CATEGORIES $(key Categories)"
  wm=$(key StartupWMClass); [ -n "$wm" ] || wm=$(basename "$desk" .desktop)
  echo "WMCLASS $wm"
fi
if [ -n "$icon" ]; then echo "ICON ${icon##*.} $(base64 -w0 "$icon")"; fi
cd /; rm -rf "$w"
