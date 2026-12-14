# --- --add-ssh-host: let the app ssh to a host the way you do --------------------------
# Copies only what ssh needs, nothing secret: the host's settings (as ssh itself
# resolves them from your config), the PUBLIC half of its keys, and the server's
# known_hosts lines (not the whole file: that would list every server you use).
# Private keys are never copied; inside, ssh uses them via your ssh-agent.
# The files are written by a command INSIDE the sandbox: home/ is app-writable,
# so a write from the host could be redirected by a symlink the app planted.
ADD_SSH_WRITER=$(cat <<'WRITER'
#@include sh/add_ssh_writer.sh
WRITER
)

add_ssh_host() {   # add_ssh_host HOST
  local host=$1 out errf k v f pub keyline name fp lookup port prog kh_lines=0 tmpd res agent_keys
  local -A cfg=() def=()
  local copied=() pubs=() warn=() hint=()
  [[ $host =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]] ||
    die "--add-ssh-host: '$(printable "$host")' isn't a plain host name or ssh alias (like myserver or example.com)"
  command -v ssh >/dev/null || die "ssh is not installed on this computer"

  # What ssh would use for HOST with your config, and with no config at all:
  # only settings that differ come from your config.
  errf=$(mktemp "$WORK/ssh.XXXXXX")
  out=$(ssh -G "$host" </dev/null 2>"$errf") ||
    { v=$(head -c 300 -- "$errf"); rm -f -- "$errf"; die "ssh couldn't read the settings for '$host': $v"; }
  rm -f -- "$errf"
  while IFS= read -r v; do [[ -n $v ]] && cfg[${v%% *}]+="${v#* }"$'\n'; done <<<"$out"
  out=$(ssh -G -F /dev/null "$host" </dev/null 2>/dev/null) || true
  while IFS= read -r v; do [[ -n $v ]] && def[${v%% *}]+="${v#* }"$'\n'; done <<<"$out"
  [[ -n ${cfg[hostname]-} ]] || die "ssh -G $host gave no settings"
  one() { local x=${cfg[$1]-}; printf '%s' "${x%%$'\n'*}"; }
  set_by_you() { [[ -n ${cfg[$1]-} && ${cfg[$1]} != "${def[$1]-}" ]]; }

  tmpd=$(mktemp -d "$WORK/ssh.XXXXXX")
  mkdir "$tmpd/keys"
  local block="# >>> appimage-sandbox: $host  (written by $ME --add-ssh-host; run it again to update)"$'\n'
  block+="Host $host"$'\n'
  for k in hostname user port hostkeyalias hostkeyalgorithms pubkeyacceptedalgorithms \
           identitiesonly stricthostkeychecking proxycommand proxyjump serveraliveinterval \
           serveralivecountmax connecttimeout connectionattempts compression addressfamily \
           kexalgorithms ciphers macs; do
    set_by_you "$k" || continue
    while IFS= read -r v; do [[ -z $v ]] || block+="  $k $v"$'\n'; done <<<"${cfg[$k]}"
    copied+=("$k")
  done
  for k in certificatefile identityagent forwardagent localforward remoteforward \
           dynamicforward pkcs11provider securitykeyprovider controlmaster; do
    if set_by_you "$k"; then warn+=("not copied: $k (set in your config for this host)"); fi
  done

  # Keys: only the PUBLIC half (the .pub file) is ever read and copied.
  if set_by_you identityfile; then
    agent_keys=$(ssh-add -l 2>/dev/null || true)
    while IFS= read -r f; do
      [[ -n $f ]] || continue
      if [[ $f == *%* ]]; then warn+=("IdentityFile $f uses %-tokens: not copied"); continue; fi
      f=${f/#\~/$HOME}
      if [[ $f == *.pub ]]; then pub=$f; else pub=$f.pub; fi
      if [[ ! -f $pub ]]; then
        warn+=("no public key file $pub (create it: ssh-keygen -y -f $f > $pub, then run this again)")
        continue
      fi
      keyline=$(head -n1 -- "$pub")
      if ! [[ $keyline =~ ^(ssh-[a-z0-9-]+|ecdsa-sha2-[a-z0-9-]+|sk-[A-Za-z0-9@.-]+)\ [A-Za-z0-9+/]+=*(\ [^[:cntrl:]]*)?$ ]]; then
        warn+=("$pub doesn't look like a public key: not copied")
        continue
      fi
      name=$(basename -- "$pub" | LC_ALL=C tr -cd 'A-Za-z0-9._-')
      [[ $name == *.pub ]] || name+=.pub
      printf '%s\n' "$keyline" >"$tmpd/keys/$name"
      block+="  identityfile ~/.ssh/$name"$'\n'
      pubs+=("$name")
      fp=$(ssh-keygen -lf "$tmpd/keys/$name" 2>/dev/null | awk '{print $2}')
      if [[ -z $fp ]] || ! grep -qF -- " $fp " <<<"$agent_keys"; then
        warn+=("your ssh-agent doesn't have the key $name: the app can't use it until you run ssh-add ${f/#$HOME/\~}")
      fi
    done <<<"${cfg[identityfile]}"
    copied+=(identityfile)
  fi

  # The server's host key(s), looked up the way ssh looks them up.
  lookup=$(one hostkeyalias)
  if [[ -z $lookup ]]; then
    lookup=$(one hostname); port=$(one port)
    [[ $port == 22 ]] || lookup="[$lookup]:$port"
  fi
  local khfiles=()
  read -r -a khfiles <<<"$(one userknownhostsfile)"
  for f in "${khfiles[@]}"; do
    f=${f/#\~/$HOME}
    [[ -f $f ]] || continue
    ssh-keygen -F "$lookup" -f "$f" 2>/dev/null | grep -v '^#' >>"$tmpd/known_hosts" || true
  done
  if [[ -s $tmpd/known_hosts ]]; then
    awk '!seen[$0]++' "$tmpd/known_hosts" >"$tmpd/kh" && mv -f "$tmpd/kh" "$tmpd/known_hosts"
    kh_lines=$(wc -l <"$tmpd/known_hosts")
    block+="  userknownhostsfile ~/.ssh/known_hosts.d/$host"$'\n'
  else
    rm -f -- "$tmpd/known_hosts"
    warn+=("this computer has no saved host key for $lookup: connect once from a terminal (ssh $host), then run this again. Until then the app's ssh can't verify the server.")
  fi

  v=$(one proxycommand)
  if [[ -n $v && $v != none ]]; then
    prog=${v#exec }; prog=${prog%% *}
    case $prog in
      /usr/*|/bin/*|/sbin/*) [[ -x $prog ]] || warn+=("ProxyCommand program $prog doesn't exist") ;;
      /*|\~*|\$*)            warn+=("ProxyCommand runs $prog, which the sandbox can't see (only /usr is shared with it): connecting will fail inside") ;;
      *) if res=$(PATH=/usr/local/bin:/usr/bin:/bin command -v "$prog"); then prog=$res
         else warn+=("ProxyCommand program '$prog' isn't installed under /usr: connecting will fail inside"); fi ;;
    esac
    if [[ ${prog##*/} == cloudflared ]]; then
      hint+=("It connects through Cloudflare Access. Log in once from inside the sandbox (and again when the login expires):"
             "  $ME --dir '$DIR' --shell -c 'cloudflared access login https://$(one hostname)'"
             "  then open the URL it prints in your browser.")
    fi
  fi
  v=$(one proxyjump)
  if [[ -n $v && $v != none ]]; then
    warn+=("it connects through $v (ProxyJump): add that host too ($ME --add-ssh-host <its name>)")
  fi
  if [[ $SSH_AGENT != 1 ]]; then
    warn+=("ssh-agent forwarding is OFF for this app, so it can't use any keys: turn it on with $ME --configure")
  fi

  printf '%s# <<< appimage-sandbox: %s\n\n' "$block" "$host" >"$tmpd/block"
  out=$(spawn_bwrap "${hargs[@]}" --ro-bind "$tmpd" /run/add-ssh-host \
          -- /bin/sh -c "$ADD_SSH_WRITER" sh "$host" </dev/null 2>/dev/null) ||
    { rm -rf -- "$tmpd"; die "couldn't write the ssh files inside the sandbox"; }
  rm -rf -- "$tmpd"
  if [[ $out == *OTHER-ENTRY* ]]; then
    warn+=("home/.ssh/config also has an older 'Host $host' entry not written by this script. The new one comes first and wins, but you may want to delete the old one.")
  fi

  echo "Added ssh host '$host' to the $LABEL sandbox (in $SBX_HOME/.ssh):"
  echo "  settings:        ${copied[*]:-none (ssh defaults)}"
  echo "  public keys:     ${pubs[*]:-none}"
  echo "                   (private keys are never copied; the app uses your ssh-agent)"
  echo "  known host keys: $kh_lines line(s) for $lookup"
  for v in "${warn[@]}"; do echo "  ! $v"; done
  if (( ${#hint[@]} )); then echo; printf '%s\n' "${hint[@]}"; fi
}
if [[ $MODE == addssh ]]; then
  add_ssh_host "$ADD_HOST"
  exit 0
fi

