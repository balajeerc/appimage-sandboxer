set -eu
umask 077
in=/run/add-ssh-host h=$1 s="$HOME/.ssh" t="$HOME/.ssh/.add-ssh-host.$$"
mkdir -p "$s"; chmod 700 "$s"
for k in "$in"/keys/*; do
  [ -f "$k" ] || continue
  cp "$k" "$t"; chmod 644 "$t"; mv -f "$t" "$s/${k##*/}"
done
if [ -f "$in/known_hosts" ]; then
  mkdir -p "$s/known_hosts.d"
  cp "$in/known_hosts" "$t"; chmod 644 "$t"; mv -f "$t" "$s/known_hosts.d/$h"
fi
# Our entry goes first (ssh uses the first value it finds); an older entry
# for this host written by us is dropped, everything else is kept.
{ cat "$in/block"
  if [ -f "$s/config" ]; then
    awk -v b="# >>> appimage-sandbox: $h " -v e="# <<< appimage-sandbox: $h" \
      'index($0, b) == 1 {skip = 1; next} skip && $0 == e {skip = 0; next} !skip' "$s/config"
  fi
} >"$t"
chmod 600 "$t"; mv -f "$t" "$s/config"
# Another "Host <h>" entry not written by us? (only a yes/no goes back out)
awk -v h="$h" 'index($0, "# >>> appimage-sandbox: ") == 1 {m = 1} m && index($0, "# <<< appimage-sandbox: ") == 1 {m = 0; next}
  !m && tolower($1) == "host" { for (i = 2; i <= NF; i++) if ($i == h) found = 1 }
  END { if (found) print "OTHER-ENTRY" }' "$s/config"
