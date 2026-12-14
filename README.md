# appimage-sandbox.sh

Run an AppImage inside a [bubblewrap](https://github.com/containers/bubblewrap)
sandbox, with one folder per app. The app sees only its own folder: its
AppImage(s) in `app/` and its home folder in `home/`. Nothing else of your files
is visible to it. Its self-updates keep working, it gets a Wayland window, and
by default it can reach the internet but not your own computer, your local
network or the private networks behind your VPNs.

It is a single bash script. The app is never started on your computer directly,
only inside the sandbox.

## Requirements

- Linux with a **Wayland** session (KDE Plasma is what it is developed on). X11
  sessions are refused.
- **bubblewrap 0.12.0 or newer**, or an older build with the CVE-2026-87766 fix
  backported (the script tests for the bug itself and then asks whether to allow
  that build). A `bwrap` in `/usr/local/bin` is preferred over the
  distribution's. On Ubuntu, bubblewrap needs an AppArmor profile that allows
  user namespaces.
- **pasta** (package `passt`), whatever network setting you choose.
- For the network settings "public internet only" (the default) and "specific
  networks": **nft** (package `nftables`) and `ip` (package `iproute2`).
- **python3** from your distribution (under `/usr`), and util-linux (`flock`,
  `script`).
- Optional: python3's GLib bindings (package `python3-gi`, usually installed
  with the desktop) for the system tray icon described under troubleshooting.
- An x86_64 or aarch64 computer.

## Install

Copy the script somewhere on your `PATH` and make it executable:

```
install -m 0755 appimage-sandbox.sh ~/.local/bin/
```

## First run

Make a folder for the app, put its AppImage in it, and run the script there:

```
mkdir -p ~/Apps/myapp && cd ~/Apps/myapp
mv ~/Downloads/MyApp-*.AppImage .
appimage-sandbox.sh
```

The script identifies the app inside a throwaway sandbox and asks whether to
create the sandbox. It then asks these questions; Enter keeps the value shown
in brackets:

1. **Name** shown in the app menu and in notifications.
2. **ssh-agent**: forward your agent, so the app can log in to servers with
   the keys loaded in it (it can use them, not copy them).
3. **Audio**: playback *and* microphone, through the PulseAudio socket (PipeWire
   provides one too). The app can also record what other apps play. Cameras and
   screen-sharing streams need `PIPEWIRE=1` (see below).
4. **GPU acceleration**.
5. **Extra arguments** passed to the app on every launch.
6. **Network**: no network connectivity, public internet only (recommended),
   specific networks (you pick them from a list), or all networks (+localhost)
   (see below).
7. **Downloads folder**: share your own Downloads folder with the app, read
   and write, so its file dialogs can open files from it and save into it (see
   below). Off by default.

The answers go into `sandbox.conf` in the folder. In a KDE session, the script
also tells you if your KWin is older than 6.8: those versions let sandboxed apps
read and replace the clipboard at any time (see Security below). It then offers
to add the app to your app menu, and starts it.

## Everyday use

```
appimage-sandbox.sh                   start the app of the current folder
appimage-sandbox.sh -- ARGS           start it with extra arguments (they go after --)
appimage-sandbox.sh --dir DIR ...     use DIR instead of the current folder (any command)
appimage-sandbox.sh --configure       change the settings: asks the first-run questions again
                                      (Enter keeps an answer); applies from the next start.
                                      --modify is the same
appimage-sandbox.sh --shell [ARGS]    a bash shell in a separate sandbox with the same
                                      folders and settings (it can't see the app's
                                      processes or its localhost); ARGS go to bash,
                                      e.g. --shell -c 'ls ~'. Commands you type there
                                      are the system's: the app's home/.local/bin
                                      comes last in PATH, and python, git, less and
                                      vim ignore the settings files the app can
                                      plant in home/
appimage-sandbox.sh --stop            stop the running app, and anything it left running
                                      in its sandbox (--shell sessions are left open)
appimage-sandbox.sh --install-desktop    add it to the app menu
appimage-sandbox.sh --uninstall-desktop  remove it from the app menu
appimage-sandbox.sh --uninstall       remove this app's sandbox (asks first; can keep
                                      the AppImage and/or its data)
appimage-sandbox.sh --add-ssh-host HOST   let the app ssh to HOST the way you do
appimage-sandbox.sh --version         which version of this script it is
appimage-sandbox.sh --help            the same summary
```

Unknown options are refused. Options meant for the app go after `--`.

`--add-ssh-host HOST` copies into `home/.ssh` the settings ssh uses for HOST
(from your `~/.ssh/config`), the *public* halves of its keys and the server's
`known_hosts` lines. Private keys are never copied: the app uses them through
your ssh-agent, so turn on agent forwarding (`--configure`) and keep the key
loaded (`ssh-add`). Run it again to update the entry.

The menu entry (`~/.local/share/applications/appimage-sandbox.<hash>.desktop`)
runs `appimage-sandbox.sh --dir <folder>`. Its name matches the id the desktop
sees on the app's windows, which is how the taskbar finds the icon. Entries
made by older versions of the script (`sandboxed-<folder>-<hash>.desktop`)
are renamed the next time the app starts. If you move the
folder, run `--install-desktop` again in its new place. Starting the old entry
shows a notification with the command that removes it.

## The app folder

```
sandbox.conf    your answers, and which app this folder belongs to (APP_ID)
app/            the AppImage(s); the app can write here, so self-updates work
home/           the app's $HOME: its settings, caches, logins, anything it saves
icon.png        the menu icon (an SVG icon is turned into a PNG inside the sandbox)
sandbox.log     the app's output when started from the menu (moved to sandbox.log.old
                at launch once over 2 MB; one old copy is kept)
```

One app per folder. A new AppImage dropped into the folder is moved into `app/`
on the next start if it is the same app (an update). AppImages of other apps
are left where they are, with a notice. The newest AppImage in `app/` is the one
that runs.

Never start an AppImage from `app/` directly: the app can rewrite it. Always go
through the script.

## Network

| Setup choice | `NETWORK=` | The app can reach |
|---|---|---|
| 1. No network connectivity | `none` | nothing |
| 2. Public internet only (default) | `internet` | the public internet |
| 3. Specific networks | `selected` | the public internet, plus the networks you pick (`NETWORK_ALLOW`) |
| 4. All networks (+localhost) | `all` | everything your computer can, including its `localhost` |

- **Public internet only**: the app has its own network, connected to the
  internet through pasta, plus a packet filter (nftables) that refuses every
  private, link-local or reserved address and every network your computer is
  in. So it can reach websites, APIs, its update server and servers on the
  internet over ssh, but not your computer (not even services listening on its
  LAN or VPN address), not your router, NAS or printers, and not your VPNs'
  private networks: Tailscale (100.64.0.0/10, fd7a:115c:a1e0::/48), WireGuard
  or corporate networks at private addresses. The filter is set up from outside
  the sandbox and nothing inside can change it. Its internet traffic takes your
  computer's normal route: with a full-tunnel VPN such as Cloudflare WARP on, it
  goes through that VPN (WARP refuses traffic that bypasses it). So services on
  public addresses that let in whoever comes through your VPN, such as company
  apps behind Cloudflare Access that trust your WARP device, stay reachable to
  the app.
- **Specific networks**: the same, plus what your computer reaches through the
  network interfaces you pick. Setup lists them with a hint of what each
  probably is:

  ```
     1) wlp2s0          Wi-Fi: its local network                 192.168.29.0/24 ...
     2) virbr0          libvirt virtual machines                 192.168.122.0/24
     3) tailscale0      Tailscale VPN: your tailnet's machines   100.114.57.45/32 ...
     4) CloudflareWARP  Cloudflare WARP / One: what it routes    100.96.0.1/32 ...
  ```

  Picking `tailscale0` lets the app reach your tailnet's machines; picking your
  Wi-Fi lets it reach devices on that local network (and your router). Still
  never this computer's `localhost`. The choice is saved by interface name, e.g.
  `NETWORK_ALLOW=( wlp2s0 tailscale0 )`. What each interface leads to (its
  subnets and routes, such as your tailnet's peers) is read when the app starts:
  a network joined later, or a tailnet machine added later, is reachable after
  the next start.
- **All networks (+localhost)**: your computer's network as it is. The app can
  reach everything on `localhost`, and also your computer's "abstract" sockets,
  which can include XWayland's X11 socket. Choose this only for an app that
  really needs to talk to something running on your computer.
- **No network connectivity**: no network at all.

In all but "all networks", nothing can connect in to the app. If the network
can't be set up, the app doesn't start. Change it with `--configure`.

Older names still work in `sandbox.conf`: `shared` means `all`; `isolated` (an
own network that reaches the internet, your local networks, VPNs and your
computer's network addresses, without a filter) keeps working until you run
`--configure`, which offers "specific networks" with every interface picked. A
`NETWORK=` value that is none of these (a typo) is reported and treated as
`internet`.

## Downloads folder

With question 7 answered yes (`DOWNLOADS=1`), your Downloads folder appears in
the sandbox as `/host/Downloads`: outside the app's own home folder, so the two
can't be mixed up. File dialogs list it as "Downloads", and apps save downloads
there by default. It is the folder named by `XDG_DOWNLOAD_DIR` in your
`~/.config/user-dirs.dirs`, or `~/Downloads`. Nothing else of your files
becomes visible.

The app can read every file in it and add, change or delete files there. So
anything you keep in Downloads is readable by the app, and a file you
download later (an installer, a script) could have been changed by it before
you open it.

App folders can never be inside your Downloads folder, whatever this setting:
an app given Downloads could otherwise rewrite another app's `sandbox.conf`. The
script refuses such a folder. If the Downloads folder can't be shared safely
(it is your home folder itself, or inside the app folder), or doesn't exist,
the app starts without it, with a notice.

## Updates

Self-updating apps (for example Electron apps using electron-updater) replace
their AppImage in `app/` and restart themselves. The sandbox stays up while the
new version starts. You can also drop a newer AppImage of the same app into
the folder; it is picked up on the next start.

## Settings you can add by hand

`sandbox.conf` is a bash file. `--configure` updates only the answers to its
questions and keeps everything else you write there:

```
ETC_EXTRA=( krb5.conf )    more of /etc for this app (names inside /etc; patterns allowed)
STOP_GRACE=10              seconds the app gets to quit when stopped, before it is killed
WAYLAND_UNRESTRICTED=1     give the app the desktop's own Wayland socket (it can then read
                           the clipboard at any time); only if the desktop can't provide a
                           restricted one
PIPEWIRE=1                 also give the app the PipeWire socket itself: cameras,
                           screen-sharing streams and control over every app's audio
                           (AUDIO=1 alone gives only the PulseAudio socket)
CATEGORIES="Development;"  app menu categories
```

## Troubleshooting

- **The app closed unexpectedly**: the end of `sandbox.log` says how it ended.
  `the app exited (status N)` means it quit by itself (status 0: a normal quit,
  for example its last window was closed); `the app was ended by signal X` means
  it was killed or crashed; `received SIGTERM` (after `--stop requested`, or
  from a logout) means it was asked to stop from outside. `sandbox ended` marks
  when the whole sandbox, including anything the app left running, was gone.
- **Nothing happens when started from the menu**: look at `sandbox.log` in the
  app folder. Messages also appear as desktop notifications (if `notify-send`
  is installed).
- **"left ... where it is: it didn't finish identifying itself"**: a dropped
  AppImage is inspected in a throwaway sandbox before it is used, with a time
  limit of 2 minutes. This one didn't finish in time, so it was left alone and
  the installed version started. Download it again, or remove it.
- **"moved ... into app/, but it won't run: app/X is dated ..."**: a file in
  `app/` is dated so far in the future that the new version can't be dated
  later, and the newest file is the one that runs. Remove `app/X`, then start
  again.
- **"... is already running"**: something the app started is probably still
  running in its sandbox, even if there is no window. Stop it with
  `appimage-sandbox.sh --dir <folder> --stop`.
- **"... is still running" notification, or an icon in the system tray**: the
  app closed, but processes it started are still running in its sandbox (the
  notification and the icon's menu name them). That is normal for a self-update
  (the new version is starting) or a background helper. "Stop it" in the
  notification, "Stop ..." in the tray icon's menu, or `--stop`, ends them. The
  icon stays as long as they run; it shows the app's menu icon if it has one.
  It needs a tray that supports StatusNotifierItem (KDE Plasma does; GNOME with
  the AppIndicator extension, which Ubuntu includes) and `python3-gi`.
- **"could not set up the sandbox network filter"** (public internet only, or
  specific networks): nft
  couldn't load its rules into the sandbox's network. Check that `nft` is
  installed and that the kernel has nf_tables (`sudo modprobe nf_tables`), or
  choose another network with `--configure`.
- **No sound with `AUDIO=1`**: the app gets the PulseAudio socket. On PipeWire,
  that comes from `pipewire-pulse`. An app that only talks to PipeWire itself
  needs `PIPEWIRE=1`.
- **A tool inside complains about a missing file in `/etc`**: the sandbox sees
  only part of your `/etc`. Add the entry with `ETC_EXTRA=( name )` in
  `sandbox.conf`.
- **"refusing to hand the app the desktop's own socket"**: your desktop doesn't
  offer restricted Wayland sockets (`wp_security_context_v1`). See
  `WAYLAND_UNRESTRICTED` above and what it costs.
- **"bubblewrap ... is older than 0.12.0"**: update bubblewrap. If your
  distribution backports security fixes and the script's escape test passed,
  you can allow that build (the script asks, or set `BWRAP_ALLOW_BACKPORT=1`).
- **Look around inside**: `appimage-sandbox.sh --shell` gives you a shell with the
  app's home folder and settings.

## Security

The sandbox gives the app its own namespaces, a minimal view of the file system,
no X11, no D-Bus, no use of the kernel keyring (keyring calls are refused; key
names stay visible in `/proc/keys`, their contents don't), fewer kernel features
to attack (io_uring, userfaultfd, perf events), a restricted Wayland socket
and (by default) a network that reaches only the public internet. The script never runs
the app's files on your computer. It also knows what it doesn't protect against
(for example kernel bugs, or the app reading the clipboard while its window has
focus).

The restricted Wayland socket keeps the app from reading the clipboard at any
time only if the desktop hides the clipboard-manager protocol from sandboxed
apps: KWin 6.8 and newer do, older KWin doesn't. Setup and `--configure` warn
about older KWin versions. On older KWin, also be careful when pasting into a
terminal while a sandboxed app runs: the app can replace what you copied with a
command of its own. [SECURITY.md](SECURITY.md) explains every choice and the accepted
trade-offs.

## Tests

`tests/run.sh` runs scenario tests against stand-in AppImages in a scratch
folder; [tests/README.md](tests/README.md) explains what they need and cover.

## Working on the script

`appimage-sandbox.sh` is built from the files in `src/`. Edit those, then run
`./build.py` (needs only python3 and bash) and commit both:

- `src/main/NN-*.sh`: the bash script in parts, joined in file name order
- `src/py/*.py`: the Python programs it runs (the seccomp filter, the network
  setup, the Wayland security context, the tray icon, ...)
- `src/sh/*.sh`: the sh programs it runs, mostly inside a sandbox

A line `#@include py/NAME.py` in a part pulls that file in; `build.py`
explains the rules. `./build.py --where N` tells you which source line is line
N of the built script (shellcheck and bash report built-script lines).

A git hook checks every commit: the built script matches `src/`, shellcheck
(the built script, the tests, and `src/sh` as sh) and ruff (the Python). To set
it up in a clone, install [prek](https://github.com/j178/prek) and run
`prek install`. To check all files by hand, run `prek run --all-files`.
