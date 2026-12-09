#!/usr/bin/env bash
# fetch-tools.sh: download throwaway bubblewrap and passt (pasta) binaries for the
# tests, on dnf-based systems (Fedora, RHEL, AlmaLinux, ...). Nothing is installed:
# the RPMs are signature-checked against the system's RPM keys, then unpacked into
# a cache folder. Prints that folder (it contains usr/bin/bwrap, usr/bin/pasta).
#   TEST_DNF_OPTS   extra options for "dnf download"
#   XDG_CACHE_HOME  cache location (default ~/.cache)
set -euo pipefail
dest="${XDG_CACHE_HOME:-$HOME/.cache}/appimage-sandbox-tests/tools-$(uname -m)"
if [[ -x $dest/usr/bin/bwrap ]]; then printf '%s\n' "$dest"; exit 0; fi
for c in dnf rpmkeys rpm2archive tar; do
  command -v "$c" >/dev/null || {
    echo "fetch-tools.sh: '$c' not found. Install bubblewrap and passt with your package manager," >&2
    echo "or point TEST_TOOLS_DIR at a folder containing usr/bin/bwrap and usr/bin/pasta." >&2
    exit 1
  }
done
dl=$(mktemp -d)
trap 'rm -rf -- "$dl"' EXIT
# shellcheck disable=SC2086  # TEST_DNF_OPTS is a list of options
dnf download -q --setopt='*.skip_if_unavailable=True' ${TEST_DNF_OPTS:-} \
  --destdir "$dl" bubblewrap passt </dev/null >&2
shopt -s nullglob
rpms=("$dl"/*.rpm)
(( ${#rpms[@]} >= 2 )) || { echo "fetch-tools.sh: download failed" >&2; exit 1; }
mkdir -p "$dest.new"
for r in "${rpms[@]}"; do
  out=$(rpmkeys --checksig -- "$r")
  [[ $out == *": digests signatures OK" ]] || { echo "fetch-tools.sh: bad signature: $out" >&2; exit 1; }
  rpm2archive - <"$r" | tar -xzf - -C "$dest.new"
done
rm -rf -- "$dest"
mv -- "$dest.new" "$dest"
printf '%s\n' "$dest"
