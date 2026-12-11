#!/usr/bin/env bash
# make-standin.sh OUT [--name N] [--id ID] [--version V] [--icon] [--svg-icon] [--fail-extract] [--hang-extract] [--probe]
#
# Builds a stand-in "AppImage": a shell stub with a tar payload after a
# __PAYLOAD__ line. It behaves like the parts of an AppImage the script uses:
#   STANDIN --appimage-extract [pattern]   unpack into ./squashfs-root (all entries)
#   STANDIN [args]                         extract-and-run: unpack under $TMPDIR, run AppRun
# AppRun prints its version, $APPDIR, $APPIMAGE and its args, then runs
# $HOME/standin.cmd (a sh snippet written by a test) if it exists.
#   AppRun --simulate-update   copies $HOME/next.AppImage over $APPIMAGE, starts
#                              "$APPIMAGE" --relaunched (output in ~/relaunch.log), exits
# --fail-extract: --appimage-extract prints an error and fails.
# --hang-extract: --appimage-extract never returns (it runs "sleep 987").
# --probe: at extract time the .desktop Name reports whether keyctl works and which
#          file descriptors the extracting process has (identify/extractor sandboxes),
#          and $HOME/.probe-env lists its PATH, its runtime folder and whether it has
#          /dev/dri and a network interface.
# --icon: a PNG icon; --svg-icon: only an SVG icon.
set -euo pipefail
out=$1; shift
name=Standin id=Standin version=1.0 icon=0 svgicon=0 fail=0 hang=0 probe=0
while (( $# )); do
  case $1 in
    --name) name=$2; shift 2 ;;
    --id) id=$2; shift 2 ;;
    --version) version=$2; shift 2 ;;
    --icon) icon=1; shift ;;
    --svg-icon) svgicon=1; shift ;;
    --fail-extract) fail=1; shift ;;
    --hang-extract) hang=1; shift ;;
    --probe) probe=1; shift ;;
    *) echo "make-standin.sh: unknown option $1" >&2; exit 2 ;;
  esac
done
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
p=$(mktemp -d)
trap 'rm -rf -- "$p"' EXIT
cat >"$p/AppRun" <<APPRUN
#!/bin/sh
echo "standin $id version $version APPDIR=\$APPDIR APPIMAGE=\$APPIMAGE args=\$*"
if [ "\${1:-}" = --simulate-update ]; then
  cp "\$HOME/next.AppImage" "\$APPIMAGE.new" && chmod +x "\$APPIMAGE.new" && mv -f "\$APPIMAGE.new" "\$APPIMAGE"
  "\$APPIMAGE" --relaunched >"\$HOME/relaunch.log" 2>&1 </dev/null &
  exit 0
fi
if [ "\${1:-}" = --relaunched ]; then sleep 1; exit 0; fi
if [ -f "\$HOME/standin.cmd" ]; then . "\$HOME/standin.cmd"; fi
exit 0
APPRUN
chmod +x "$p/AppRun"
printf '[Desktop Entry]\nType=Application\nName=%s\nExec=AppRun\nIcon=%s\nCategories=Utility;\nStartupWMClass=%s\n' \
  "$name" "$id" "$id" >"$p/$id.desktop"
cp -- "$here/wl-globals.py" "$p/wl-globals.py"
if [[ $icon == 1 ]]; then
  mkdir -p "$p/usr/share/icons/hicolor/32x32/apps"
  # a 1x1 PNG
  printf '\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15\xc4\x89\x00\x00\x00\rIDATx\x9cc\xf8\x0f\x00\x00\x01\x01\x00\x05\x18\xd8N\x00\x00\x00\x00IEND\xaeB`\x82' \
    >"$p/usr/share/icons/hicolor/32x32/apps/$id.png"
fi
if [[ $svgicon == 1 ]]; then
  mkdir -p "$p/usr/share/icons/hicolor/scalable/apps"
  printf '<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64"><rect width="64" height="64" fill="#3a6"/></svg>\n' \
    >"$p/usr/share/icons/hicolor/scalable/apps/$id.svg"
fi
{
  cat <<STUB
#!/bin/sh
# stand-in AppImage ($id $version) for tests
self=\$(readlink -f "\$0")
line=\$(awk '/^__PAYLOAD__\$/ { print NR + 1; exit }' "\$self")
unpack() { mkdir -p "\$1" && tail -n +"\$line" "\$self" | tar -xzf - -C "\$1"; }
if [ "\${1:-}" = --appimage-extract ]; then
  if [ $fail = 1 ]; then echo "stand-in: cannot extract (simulated failure)" >&2; exit 1; fi
  if [ $hang = 1 ]; then sleep 987; fi
  unpack squashfs-root || exit 1
  if [ $probe = 1 ]; then
    k=\$(/usr/bin/python3 -I -c 'import ctypes, os
nr = {"x86_64": 250, "aarch64": 219}.get(os.uname().machine, 250)
l = ctypes.CDLL(None, use_errno=True)
r = l.syscall(nr, 0, -3 & 0xffffffff, 0)
print("EPERM" if r == -1 and ctypes.get_errno() == 1 else "OPEN")' 2>/dev/null || echo ERR)
    # the shell's own fds (no command substitution while listing: its pipe would
    # show up; listed from a subshell: dash keeps copies of stdout/stderr while
    # it runs a redirected command itself)
    (ls -l /proc/\$\$/fd) >.standin-fds 2>/dev/null
    f=\$(awk -v s="\$self" '{ for (i = 2; i < NF; i++) if (\$i == "->" && \$(i + 1) != s) print \$(i - 1) }' .standin-fds | sort -n | tr '\n' '.')
    rm -f .standin-fds
    sed -i "s/^Name=.*/Name=Probe \$k fds \$f/" squashfs-root/*.desktop
    { echo "PATH \$PATH"
      echo "RUN \$(ls -A "\${XDG_RUNTIME_DIR:-/nonexistent}" 2>/dev/null | tr '\n' ' ') \$(ls -A "\${XDG_RUNTIME_DIR:-/nonexistent}/pulse" 2>/dev/null)"
      if [ -e /dev/dri ]; then echo "DRI yes"; else echo "DRI no"; fi
      echo "IFACES \$(grep -v "^ *lo:" /proc/net/dev | grep -c ":")"
    } >"\$HOME/.probe-env" 2>/dev/null || true
  fi
  exit 0
fi
t=\$(mktemp -d "\${TMPDIR:-/tmp}/standin.XXXXXX") || exit 1
unpack "\$t" || exit 1
APPDIR=\$t; export APPDIR
"\$t/AppRun" "\$@"
rc=\$?
rm -rf "\$t"
exit \$rc
__PAYLOAD__
STUB
  tar -C "$p" -czf - .
} >"$out"
chmod +x "$out"
