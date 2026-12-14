ip_json() {   # ip_json ARGS... -> `ip -j ARGS` output, or [] if it printed nothing (e.g. no IPv6)
  local o; o=$(ip -j "$@" 2>/dev/null); printf '%s' "${o:-[]}"
}
# Run a command in the sandbox (the app or --shell). With its own network
# (internet, selected; also the older isolated), bwrap creates the network namespace; pasta attaches to it from
# outside (it never runs inside the sandbox), and only after pasta succeeded does
# the command start: the helper sends "ok" through a pipe that SBX_START reads
# inside the sandbox. No "ok" (pasta failed, the helper died, ...) = the command
# never starts.
#
# NETWORK=internet: before pasta starts, a packet filter (nftables) is put into
# the sandbox's network namespace, from outside: everything leaving the sandbox
# for a private, link-local, multicast or reserved address, or for any network
# this computer has an address in, is refused at once (the program gets "no
# route to host", or "permission denied" for IPv6), except DNS to
# DNS_FORWARD_ADDR. What's left is the public internet. (pasta gives the sandbox
# this computer's own address; connecting to it reaches the sandbox itself.) Inside, nothing can change the filter: the sandbox's processes have
# no rights over the network namespace (it belongs to the user namespace above
# theirs). The addresses are read once, at launch.
NET_FILTER_GEN='
#@include py/net_filter_gen.py
'
# Starts pasta from inside the user namespace that owns the sandbox's network
# (with --nft NFT RULES: first loads the filter there).
PASTA_LAUNCHER='
#@include py/pasta_launcher.py
'
# Runs as a process substitution: its stdout is the pipe to the sandbox. It is
# moved to fd 3 at once, and no command started here gets fd 3, so the pipe
# closes as soon as this helper ends.
net_helper() {   # net_helper DIR
  local d=$1 pid="" n=0 info=""
  trap - EXIT TERM INT HUP USR1
  set +e
  exec 3>&1 >/dev/null </dev/null 6>&- 7>&- 8>&- 9>&-
  while (( n < 300 )); do
    read -r -d '' info <"$d/info"
    if [[ $info =~ \"child-pid\":\ *([0-9]+) ]]; then pid=${BASH_REMATCH[1]}; break; fi
    sleep 0.1 3>&-
    n=$((n + 1))
  done
  if [[ -z $pid ]]; then echo "couldn't find the sandbox to connect its network" >"$d/error"; exit 1; fi
  # bwrap --dev puts the sandbox's processes one user namespace below the
  # one that owns its network, and pasta needs to act from the owner's. So
  # ask the kernel which user namespace owns the network (NS_GET_USERNS),
  # join it, and start pasta there for that network.
  # -t/-u none: nothing on your computer can connect in; -T/-U none and
  # --no-map-gw: nothing inside can reach your computer's localhost.
  local filter=()
  if [[ -s $d/filter.nft ]]; then filter=(--nft "$NFT" "$d/filter.nft"); fi
  if ! "$PYTHON" -I -c "$PASTA_LAUNCHER" "$pid" "${filter[@]}" \
         --config-net --quiet --no-map-gw -t none -u none -T none -U none \
         --dns-forward "$DNS_FORWARD_ADDR" >"$d/pasta.log" 2>&1 3>&-; then
    { echo "pasta couldn't set up the sandbox's network:"
      grep -v 'syslog' "$d/pasta.log" | tail -n 5; } >"$d/error" 3>&-
    kill -KILL "$pid" 2>/dev/null     # not our child: the gate is what really protects
    exit 1
  fi
  : >"$d/ok"
  printf 'ok\n' >&3
}
run_in_sandbox() {   # run_in_sandbox CMD...   -> the command's exit status
  local d rc=0 prev msg go="" start=("$PYTHON" -I -S -c "$SBX_START") opts=(--ignore-stop-signals) keep=3,5
  if [[ $MODE == run ]]; then opts+=(--setsid); fi
  if [[ -n $LINGER_PID ]]; then keep+=,7; fi          # linger_watch's pipe
  d="$(mktemp -d "$WORK/sandbox.XXXXXX")"
  INFO_FILE=$d/info
  : >"$INFO_FILE"
  if own_net; then
    command -v pasta >/dev/null ||
      die "the sandbox's own network needs pasta: sudo apt install passt (or choose another network with --configure)"
    if [[ $NETWORK != isolated ]]; then
      find_nft || die "NETWORK=$NETWORK needs nft: sudo apt install nftables (or choose another network with --configure)"
      command -v ip >/dev/null || die "NETWORK=$NETWORK needs ip (package iproute2) to see this computer's own networks"
      local allow=()
      if [[ $NETWORK == selected ]]; then allow=("${NETWORK_ALLOW[@]}"); fi
      msg=$( { printf '{"addr": '; ip_json address show; printf ', "route": '; ip_json route show table all
               printf ', "route6": '; ip_json -6 route show table all; printf '}'; } |
             "$PYTHON" -I -S -c "$NET_FILTER_GEN" "$DNS_FORWARD_ADDR" "${allow[@]}" 2>&1 >"$d/filter.nft") ||
        die "couldn't prepare the network filter for NETWORK=$NETWORK: $(printf '%s' "$msg" | tail -n 1 | LC_ALL=C tr -c '[:print:]' ' ' | head -c 300)"
    fi
    exec {go}< <(net_helper "$d")
    NET_HELPER_PID=$!
    "$PYTHON" -I -S -c "$SPAWN" "${opts[@]}" --parent=$$ --keep="$keep",4 "$BWRAP" --seccomp 5 "${args[@]}" --info-fd 3 \
      -- "${start[@]}" --wait-network 4 -- "$@" 0<&0 3>"$INFO_FILE" 4<&"$go" 5<"$SECCOMP_BPF" &
    BWRAP_PID=$!
    exec {go}<&-
  else
    "$PYTHON" -I -S -c "$SPAWN" "${opts[@]}" --parent=$$ --keep="$keep" "$BWRAP" --seccomp 5 "${args[@]}" --info-fd 3 \
      -- "${start[@]}" -- "$@" 0<&0 3>"$INFO_FILE" 5<"$SECCOMP_BPF" &
    BWRAP_PID=$!
  fi
  # Wait for the sandbox. A trapped signal interrupts "wait" (status > 128);
  # then wait again until it has really ended.
  while :; do
    GOT_SIGNAL=0; prev=$rc; rc=0
    wait "$BWRAP_PID" || rc=$?
    if (( GOT_SIGNAL && rc > 128 )); then continue; fi
    if (( rc == 127 && prev > 128 )); then rc=$prev; fi
    break
  done
  BWRAP_PID=""; INFO_FILE=""
  kill_child "$TIMER_PID" TERM; TIMER_PID=""
  if own_net; then
    if [[ -s $d/error ]]; then
      msg="$(cat -- "$d/error")"
      die "$msg"
    fi
    if [[ ! -e $d/ok ]] && (( ! STOPPING )); then
      die "the sandbox's network setup did not complete, so nothing was started in it"
    fi
  fi
  if (( STOPPING )); then return $((128 + STOP_SIG)); fi
  return "$rc"
}

build_args

if [[ -f $CONF ]]; then take_use_lock existing; fi

