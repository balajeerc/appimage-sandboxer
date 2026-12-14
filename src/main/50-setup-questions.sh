# --- questions and the saved config -------------------------------------------------------
ask_yn() {   # ask_yn VAR "question"   (Enter keeps the current value of VAR)
  local var=$1 q=$2 hint a
  if [[ ${!var} == 1 ]]; then hint="Y/n"; else hint="y/N"; fi
  while :; do
    read -r -p "$q [$hint] " a || a=""
    case "${a,,}" in
      "")    return ;;
      y|yes) printf -v "$var" 1; return ;;
      n|no)  printf -v "$var" 0; return ;;
      *)     echo "   Please answer y or n." ;;
    esac
  done
}

conf_line() {   # conf_line KEY -> the sandbox.conf line for a managed key
  if [[ $1 == EXTRA_ARGS || $1 == NETWORK_ALLOW ]]; then
    local -n _arr=$1
    printf '%s=(' "$1"
    if (( ${#_arr[@]} > 0 )); then printf ' %q' "${_arr[@]}"; fi
    echo ' )'
  else
    printf '%s=%q\n' "$1" "${!1}"
  fi
}

# Updates the managed keys in place and keeps every other line (comments, hand
# edits, extra settings) as it is. The result is checked by reading it back.
write_conf() {
  local tmp line k key want="" got replaced=()
  local -A done_keys=()
  tmp="$(mktemp "$CONF.XXXXXX")"
  {
    if [[ -f $CONF ]]; then
      while IFS= read -r line || [[ -n $line ]]; do
        key=""
        for k in "${MANAGED_KEYS[@]}"; do
          if [[ $line == "$k="* ]]; then key=$k; break; fi
        done
        if [[ -z $key ]]; then printf '%s\n' "$line"
        elif [[ -z ${done_keys[$key]-} ]]; then conf_line "$key"; done_keys[$key]=1
        else printf '# replaced by %s: %s\n' "$ME" "$line"; replaced+=("$key")
        fi
      done <"$CONF"
    else
      echo "# sandbox.conf - settings for this app folder, sourced on every launch."
      echo "# Written by the setup questions; change them with: $ME --configure"
      echo "# (or edit by hand - it's bash). APP_ID ties this folder to one app."
      echo "# Hand-edit settings (kept by --configure): WAYLAND_UNRESTRICTED=1, PIPEWIRE=1,"
      echo "# ETC_EXTRA=( name ... ), STOP_GRACE=seconds, CATEGORIES=\"...\"; see $ME --help."
    fi
    for k in "${MANAGED_KEYS[@]}"; do
      [[ -n ${done_keys[$k]-} ]] || conf_line "$k"
    done
  } >"$tmp"
  # Both sides in the C locale, so non-ASCII values are quoted the same way.
  want=$(export LC_ALL=C; for k in "${MANAGED_KEYS[@]}"; do conf_line "$k"; done)$'\n'
  # shellcheck disable=SC2016  # expanded by the checking shell
  got=$(env -i LC_ALL=C /bin/bash --noprofile --norc -c "$(declare -f conf_line)"'
        source "$1" >/dev/null 2>&1; shift; for k in "$@"; do conf_line "$k"; done' \
        _ "$tmp" "${MANAGED_KEYS[@]}" 2>/dev/null)$'\n' || true
  if ! /bin/bash -n "$tmp" 2>/dev/null; then
    rm -f -- "$tmp"
    die "couldn't update $CONF: the result would not be valid bash (a multi-line ${replaced[*]:-setting} assignment?). Edit or remove those lines by hand, then try again."
  fi
  if [[ $got != "$want" ]]; then
    rm -f -- "$tmp"
    key=$(diff <(printf '%s' "$want") <(printf '%s' "$got") | sed -n 's/^< \([A-Z_]*\)=.*/\1/p' | head -n1 || true)
    die "couldn't update $CONF: the ${key:-managed} setting there isn't a plain one-line KEY=value (a multi-line or conditional assignment?). Edit or remove those lines by hand, then try again."
  fi
  chmod 0644 "$tmp"
  mv -f -- "$tmp" "$CONF"
}

# What a network interface likely is, from its name (for the setup question).
iface_hint() {
  case $1 in
    wl*)                      echo "Wi-Fi: its local network" ;;
    en*|eth*)                 echo "wired: its local network" ;;
    ww*)                      echo "mobile broadband" ;;
    tailscale*)               echo "Tailscale VPN: your tailnet's machines" ;;
    CloudflareWARP|warp*)     echo "Cloudflare WARP / One: what it routes" ;;
    wg*)                      echo "WireGuard VPN" ;;
    zt*)                      echo "ZeroTier VPN" ;;
    tun*|tap*)                echo "VPN (OpenVPN or similar)" ;;
    ppp*)                     echo "PPP link (dial-up, mobile or VPN)" ;;
    docker*|br-*)             echo "Docker containers" ;;
    podman*|cni*)             echo "Podman containers" ;;
    virbr*)                   echo "libvirt virtual machines" ;;
    lxdbr*|incusbr*)          echo "LXD / Incus containers" ;;
    vboxnet*)                 echo "VirtualBox virtual machines" ;;
    vmnet*)                   echo "VMware virtual machines" ;;
    *)                        echo "network interface" ;;
  esac
}
# This computer's network interfaces: "NAME<TAB>its networks" (not lo, not
# container ends veth*).
list_interfaces() {
  ip -j address show 2>/dev/null | "$PYTHON" -I -S -c '
import ipaddress, json, sys
for i in json.load(sys.stdin):
    name = i.get("ifname", "")
    if name == "lo" or name.startswith("veth"):
        continue
    nets = []
    for a in i.get("addr_info", []):
        try:
            n = ipaddress.ip_network((a["local"], a["prefixlen"]), strict=False)
        except (KeyError, ValueError, TypeError):
            continue
        if not n.is_link_local:
            nets.append(str(n))
    print(name + "\t" + (" ".join(dict.fromkeys(nets)) if nets else "(no address now)"))
' || true
}
# Setup question 6, choice 3: which networks (NETWORK_ALLOW).
ask_networks() {
  local names=() nets=() words=() line i a w ok cur
  while IFS=$'\t' read -r line a; do names+=("$line"); nets+=("$a"); done < <(list_interfaces)
  echo
  echo "   Networks of this computer (what the app can reach through each):"
  for i in "${!names[@]}"; do
    printf '     %d) %-15s %-40s %s\n' $((i + 1)) "${names[i]}" "$(iface_hint "${names[i]}")" "${nets[i]}"
  done
  echo "   What a VPN leads to is read from its routes each time the app starts."
  if [[ $NETWORK == isolated ]]; then cur="${names[*]}"; else cur="${NETWORK_ALLOW[*]-}"; fi
  while :; do
    read -r -p "   Allow which? (numbers or names, separated by spaces) [${cur:-none}]: " a || a=""
    [[ -n $a ]] || a=$cur
    NETWORK_ALLOW=(); ok=1
    read -r -a words <<<"$a"
    for w in "${words[@]}"; do
      if [[ $w =~ ^[0-9]+$ ]] && (( w >= 1 && w <= ${#names[@]} )); then NETWORK_ALLOW+=("${names[w - 1]}")
      elif [[ $w =~ ^[A-Za-z0-9._@-]{1,15}$ && ! $w =~ ^[0-9]+$ ]]; then NETWORK_ALLOW+=("$w")
      else echo "   '$(printable "$w")' is neither a number from the list nor an interface name."; ok=0; break
      fi
    done
    (( ok )) && break
  done
  if (( ${#NETWORK_ALLOW[@]} == 0 )); then
    echo "   None picked: the app gets the public internet only."
  fi
}

run_setup() {   # $1 = suggested name
  local a cur suggested=${1:-}
  [[ -n $NAME ]] || NAME=${suggested:-$FOLDER_NAME}
  echo
  echo "Press Enter to keep the value in [brackets]. Answers are saved to sandbox.conf."
  echo
  echo "1. Name shown in the app menu and in notifications."
  read -r -p "   Name [$NAME]: " a || a=""
  a=$(printf '%s' "$a" | LC_ALL=C tr -cd 'A-Za-z0-9 ._()+-' | head -c 60)
  NAME=${a:-$NAME}
  echo
  echo "2. ssh-agent: lets the app log in to servers with the keys loaded in your"
  echo "   agent. While running it can USE those keys (not copy them)."
  ask_yn SSH_AGENT "   Forward your ssh-agent?"
  echo
  echo "3. Audio: sound output AND microphone access (the PulseAudio socket, which"
  echo "   PipeWire provides too). The app can also record what other apps play."
  echo "   Cameras and screen-sharing streams stay out of reach unless you add"
  echo "   PIPEWIRE=1 to sandbox.conf."
  ask_yn AUDIO "   Allow audio?"
  echo
  echo "4. GPU acceleration: smoother graphics; exposes the GPU driver to the app."
  ask_yn GPU "   Allow GPU acceleration?"
  echo
  echo "5. Extra arguments passed to the app on every launch (space-separated)."
  echo "   Electron apps: --ozone-platform=wayland helps older versions use Wayland."
  cur="${EXTRA_ARGS[*]-}"
  read -r -p "   Extra arguments [${cur:-none}] (type - for none): " a || a=""
  if [[ $a == - ]]; then EXTRA_ARGS=()
  elif [[ -n $a ]]; then read -r -a EXTRA_ARGS <<<"$a"
  fi
  echo
  cat <<'EOF'
6. Network. What the app can reach:

   1) No network connectivity

   2) Public internet only (recommended)
      Websites, online services and APIs, its own updates, outgoing SSH to
      servers on the internet. Nothing else: not this computer (not even
      services that listen on its network addresses), not devices on your
      local network (router, NAS, printers), and not the private networks
      behind your VPNs (Tailscale, WireGuard, corporate networks: anything at
      a private address). Its internet traffic takes this computer's normal
      route, so it goes through a full-tunnel VPN (such as Cloudflare WARP)
      when one is on.

   3) Specific networks
      The public internet, plus the networks you pick next: for example your
      Wi-Fi's local network, or the machines on your Tailscale tailnet. Still
      not this computer's localhost (127.0.0.1).

   4) All networks (+localhost)
      This computer's network exactly as it is, like a normal program: every
      network, and everything on localhost - databases, development servers,
      Docker or Podman APIs, other apps' local control ports (many accept
      anyone who connects, with no password). Also this computer's "abstract"
      sockets (local services that don't use a file). Where XWayland runs,
      that includes its X11 socket, through which the app could read and type
      into other X11 windows, such as a terminal - as good as running
      commands outside the sandbox. A D-Bus bus listening on such a socket
      would let it start programs outside the sandbox too. Only for an app
      that really needs to talk to something running on this computer.

   In 1, 2 and 3 nothing can connect in to the app, and ports it opens never
   clash with ports in use outside it. 2 and 3 need nft (package nftables).

EOF
  local cur n
  while :; do
    case $NETWORK in none) cur=1 ;; internet) cur=2 ;; selected|isolated) cur=3 ;; *) cur=4 ;; esac
    read -r -p "   Network [$cur]: " a || a=""
    case ${a:-$cur} in
      1) n=none ;; 2) n=internet ;; 3) n=selected ;; 4) n=all ;;
      *) echo "   Please answer 1, 2, 3 or 4."; continue ;;
    esac
    if [[ ($n == internet || $n == selected) ]] && ! find_nft; then
      echo "   That needs nft, which isn't installed (sudo apt install nftables)."
      echo "   Install it and answer again, or choose 1 or 4."
      NETWORK=none                          # what Enter picks now
      continue
    fi
    if [[ $n == selected ]]; then ask_networks; fi
    NETWORK=$n
    break
  done
  echo
  echo "7. Downloads folder: share YOUR Downloads folder (${DL_HOST:-~/Downloads}) with the"
  echo "   app, so its file dialogs can open files from it and save files into it."
  echo "   The app can then read EVERY file in it, and add, change or delete files"
  echo "   there (it could, for example, alter an installer you download later)."
  echo "   Inside, it is /host/Downloads (\"Downloads\" in file dialogs), apart from"
  echo "   the app's own home folder. Nothing else of your files becomes visible."
  ask_yn DOWNLOADS "   Share your Downloads folder?"
  write_conf
  LABEL="$NAME"
  echo
  echo "Saved $CONF"
  warn_old_kwin_clipboard
}

# Setup-time check (first run and --configure only, never at launch): KWin before
# 6.8 still offers the clipboard-manager protocol (data control) to sandboxed
# clients, so the restricted Wayland socket doesn't keep the app from reading
# the clipboard at any time there. Only in a KDE session, and only from the
# version kwin_wayland reports (found on your PATH, run only if it really lives
# under /usr, with a 5 s limit); says nothing if that can't be found or read.
# A version like "6.8" counts as 6.8.0.
warn_old_kwin_clipboard() {
  local kwin ver
  [[ $WAYLAND_UNRESTRICTED != 1 && :${XDG_CURRENT_DESKTOP:-}: == *:[Kk][Dd][Ee]:* ]] || return 0
  kwin=$(command -v kwin_wayland) || return 0
  kwin=$(readlink -f -- "$kwin") || return 0
  [[ $kwin == "$KWIN_TRUSTED_PREFIX"* && -x $kwin ]] || return 0
  ver=$(timeout 5 "$kwin" --version </dev/null 2>/dev/null 6>&- 8>&- 9>&- | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n1) || true
  [[ -n $ver ]] || return 0
  [[ $ver == *.*.* ]] || ver+=.0
  [[ $(printf '%s\n' 6.8.0 "$ver" | sort -V | head -n1) != 6.8.0 ]] || return 0
  cat <<EOF

Note about the clipboard: this desktop runs KWin $ver. Before 6.8, KWin gives
sandboxed apps the clipboard-manager protocol (data control) too, so this app
can read and replace your clipboard at any time, even when none of its windows
has focus. KWin 6.8 and newer don't offer it to sandboxed apps. There is nothing
to configure here: it goes away when your desktop is updated.
EOF
}

offer_menu_entry() {
  local add=1
  if [[ -f $DESKTOP_FILE ]]; then
    ask_yn add "Update the app menu entry to match?"
  else
    ask_yn add "Add \"$NAME (sandboxed)\" to the app menu?"
  fi
  if [[ $add == 1 ]]; then "$SELF" --dir "$DIR" --install-desktop 6>&- 8>&- 9>&- || true; fi
}

