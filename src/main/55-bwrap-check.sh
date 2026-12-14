# --- is bubblewrap safe to use? ------------------------------------------------------
# A self-built bubblewrap in /usr/local/bin wins over the distro's /usr/bin one
# (useful while your distro has no fixed package).
BWRAP=""
check_bwrap() {
  local ver t
  if [[ -x /usr/local/bin/bwrap ]]; then BWRAP=/usr/local/bin/bwrap
  else BWRAP="$(command -v bwrap)" || die "bubblewrap is not installed (apt/dnf/pacman install bubblewrap)"
  fi
  if [[ -u $BWRAP || -g $BWRAP ]]; then
    die "$BWRAP is setuid/setgid. That mode is unsafe and unsupported since 0.12.0; refusing."
  fi
  ver="$("$BWRAP" --version 2>/dev/null | awk '{print $2}')"

  # Can it make a sandbox at all? (Ubuntu's AppArmor blocks user namespaces for
  # programs without a profile.) Also keeps the escape test below honest: a
  # bubblewrap that can't start would otherwise "pass" it.
  if ! "$BWRAP" --unshare-all --ro-bind / / -- /bin/true >/dev/null 2>&1; then
    die "bubblewrap at $BWRAP can't create a sandbox (on Ubuntu: AppArmor needs a profile allowing it). Test: $BWRAP --unshare-all --ro-bind / / true"
  fi

  # Behavioural test for CVE-2026-87766 (symlink escape during setup). This is
  # what really matters: it catches unpatched builds whatever their version
  # number says, including distro updates that later reverted the fix.
  t="$(mktemp -d)"
  mkdir "$t/probe" "$t/canary"
  ln -s "/oldroot$t/canary" "$t/probe/link"
  "$BWRAP" --bind "$t/probe" /probe --dir /probe/link/escaped -- /nonexistent >/dev/null 2>&1 || true
  if [[ -e $t/canary/escaped ]]; then
    rm -rf -- "$t"
    die "bubblewrap $ver can be tricked into writing outside the sandbox (CVE-2026-87766). Update bubblewrap to $MIN_BWRAP or newer; refusing to run."
  fi
  rm -rf -- "$t"

  if [[ "$(printf '%s\n' "$MIN_BWRAP" "$ver" | sort -V | head -n1)" != "$MIN_BWRAP" ]]; then
    if [[ $BWRAP_ALLOW_BACKPORT != 1 && $INTERACTIVE == 1 ]]; then
      echo "bubblewrap $ver is older than $MIN_BWRAP, but it passed the sandbox-escape test."
      echo "That usually means your distro backported the fix (Ubuntu and RHEL do this)."
      ask_yn BWRAP_ALLOW_BACKPORT "Allow this bubblewrap for this app? (saved to sandbox.conf)"
      if [[ $BWRAP_ALLOW_BACKPORT == 1 && -f $CONF ]]; then write_conf; fi
    fi
    if [[ $BWRAP_ALLOW_BACKPORT == 1 ]]; then
      echo "sandbox: bubblewrap $ver is older than $MIN_BWRAP but passed the escape test (allowed)" >&2
    else
      die "bubblewrap $ver is older than $MIN_BWRAP. Update it, or allow it in sandbox.conf (BWRAP_ALLOW_BACKPORT=1) if your distro backports security fixes."
    fi
  fi
}
