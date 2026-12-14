"$1" --appimage-extract "*.desktop" >/dev/null || echo "(--appimage-extract exited with status $?)" >&2
# shellcheck disable=SC2012  # runs in the sandbox; the host checks what it prints
d=$(ls squashfs-root/*.desktop 2>/dev/null | head -n1)
if [ -n "$d" ]; then
  printf "ID %s\n" "$(basename "$d" .desktop)"
  printf "NAME %s\n" "$(grep -m1 "^Name=" "$d" | cut -d= -f2-)"
fi
