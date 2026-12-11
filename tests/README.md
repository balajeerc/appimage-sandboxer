# Tests for appimage-sandbox.sh

Scenario tests that run the real script against stand-in AppImages, in a
throwaway scratch folder. Nothing outside that folder is touched: `HOME`,
`XDG_*` folders and the runtime folder all point into it, and the script under
test never sees your real menu, home folder, ssh config or ssh-agent.

## Running

```
tests/run.sh               # all scenarios
tests/run.sh shell uninstall   # only these (names as printed by a full run)
```

The runner prints `PASS`, `FAIL` or `SKIP` per scenario, then the counts. It
exits 0 only if no scenario failed.

Needs: bash, `/usr/bin/python3`, util-linux (`script`, `flock`, `setsid`),
coreutils, OpenSSH client tools (`ssh`, `ssh-keygen`, `ssh-agent`, `ssh-add`),
unprivileged user namespaces, and bubblewrap. pasta (package passt) is only
needed for the two scenarios that try the real thing (the internet-only one
also needs nft, package nftables); the others use fakes.

### bubblewrap and pasta

The runner uses, in this order:

1. `TEST_TOOLS_DIR`, if set: a folder containing `usr/bin/bwrap` (and
   optionally `usr/bin/pasta`).
2. An installed bubblewrap (`/usr/local/bin/bwrap`, or `bwrap` on `PATH`).
3. Otherwise, on dnf-based systems (Fedora, RHEL, AlmaLinux ...), it fetches
   throwaway copies with `tests/fetch-tools.sh`. That script downloads the
   `bubblewrap` and `passt` RPMs with `dnf download`, checks their signatures
   against the system's RPM keys (`rpmkeys --checksig`), and unpacks them into
   `~/.cache/appimage-sandbox-tests/` (or `$XDG_CACHE_HOME`). Nothing is
   installed. Set `TEST_NO_FETCH=1` to turn this off; extra `dnf download`
   options go in `TEST_DNF_OPTS`.

A bubblewrap older than 0.12.0 is fine if its distro backported the
CVE-2026-87766 fix (the script's own escape probe decides): the tests then
answer the script's "allow this bubblewrap?" question with yes.

### Environment variables

| Variable | Meaning |
|---|---|
| `TEST_TOOLS_DIR` | folder with `usr/bin/bwrap` (and `usr/bin/pasta`) to use |
| `TEST_NO_FETCH=1` | never download anything; fail if bubblewrap is missing |
| `TEST_DNF_OPTS` | extra options for `dnf download` in `fetch-tools.sh` |
| `TEST_KEEP=1` | keep the scratch folder (its path is printed) |

Two variables are read by the script itself; only the tests set them, for one
scenario each:

| Variable | Meaning |
|---|---|
| `APPIMAGE_SANDBOX_TEST_KWIN_PREFIX` | the folder a `kwin_wayland` must resolve to for setup's KWin version check (default `/usr/`) |
| `APPIMAGE_SANDBOX_TEST_HELPER_LIMIT` | a shorter time limit, in seconds, for the short helper sandboxes (1 to 119; the script ignores anything else, so it can only lower the 120 s default) |

## Files

- `run.sh`: entry point and all scenarios (functions `t_*`).
- `lib.sh`: helpers (assertions, scratch folders, the terminal driver).
- `make-standin.sh`: builds a stand-in AppImage: a shell stub with a tar
  payload. It supports `--appimage-extract`, extract-and-run, a simulated
  self-update (`--simulate-update`), a `--probe` variant that reports, in its
  menu name, whether the kernel keyring works and which file descriptors it got
  while being inspected (and writes `~/.probe-env`: its PATH, runtime folder,
  GPU devices, network interfaces), variants whose `--appimage-extract` fails
  (`--fail-extract`) or never returns (`--hang-extract`), and an SVG-only icon
  (`--svg-icon`). Its `AppRun` runs
  `~/standin.cmd` (written by a test).
- `fake-compositor.py`: a fake Wayland compositor with just enough protocol for
  `wp_security_context_v1`. It checks the script's messages strictly, and hides
  `ext_data_control_manager_v1` and `wp_security_context_manager_v1` from clients
  that connect through a security context, as KWin does.
- `wl-globals.py`: lists the Wayland globals a client sees.
- `fake-tray.py`: a stand-in system tray (`org.kde.StatusNotifierWatcher`) on
  a private session bus: prints what a registered tray icon shows (title,
  tooltip, image, menu) and can click its Stop entry.
- `bpf-check.py`: runs the script's seccomp filter through a small classic-BPF
  interpreter, for every supported architecture.
- `fetch-tools.sh`: see above.

## SKIP policy

A scenario may only be skipped for these environment limits, and prints why:

- `crypto_policies`: the system has no `/etc/crypto-policies` openssh file
  (it isn't a Red Hat style system).
- `isolated_real_pasta`: no pasta binary is available.
- `network_internet`: no pasta binary, or no nft, is available.
- `tray_icon`: no `dbus-daemon`, or no python3-gi. (It runs its own session bus
  and a stand-in tray, `tests/fake-tray.py`, which clicks Stop.)
- `signal_during_startup`: a bubblewrap in `/usr/local/bin` is used, which the
  test can't wrap to slow down sandbox start-up.

Some scenarios adapt instead of skipping, and say so in their output: the
real-pasta scenarios accept either a working network or a refusal to start;
the SVG icon scenario expects a converted PNG if an SVG converter is installed,
else the generic icon; the machine-id check is left out when the host's `/etc/machine-id` is
empty. Missing bubblewrap, python3, `script` or a broken stand-in builder are
failures, never skips.

## What these tests can't cover

They run stand-ins, fakes and a scratch environment, so some things can only be
checked on a real desktop:

- KWin itself: that it accepts the security-context request (with the script's
  own app id), grants no privileged protocols for that id, and hides the
  clipboard-manager protocol (`appimage-sandbox.sh --shell -c 'wayland-info |
  grep -ci data_control'` should print 0), and that copy and paste still work.
- A real Electron app: start-up with Chromium's own sandbox under
  the seccomp filter, GPU, its daemon, its self-update, and a graceful stop.
- The sandbox's own network with a working pasta: DNS, HTTPS, host 127.0.0.1 out of
  reach, the start gate with a real pasta. (The internet-only scenario checks
  that private and VPN addresses are refused at once and that the app can't
  remove the filter; it doesn't need the internet itself.) (Where `/dev/net/tun` can't be opened,
  the real-pasta scenario only checks that the app does not start.)
- Whether the `/etc` allow-list is enough for the tools an app runs on a given
  distribution. (HTTPS is checked offline only: the sandbox loads the same CA
  certificates as the host.)
- A host `/etc/resolv.conf` that points through `/var/run`.
- A real logout. The tests simulate it by sending TERM to every process.
- The script's inner shell code under dash (Debian/Ubuntu `/bin/sh`) when the
  test machine's `/bin/sh` is bash, and the seccomp tables on aarch64 and for
  32-bit programs (checked by interpretation only).
- The synthetic `/etc/machine-id` when the test machine's own file is empty
  (the check is then left out, see above).
- The refusal of a folder writable by a group that has other members, when you
  belong to no such group (a folder writable by your own private group is
  tested: it is accepted).
