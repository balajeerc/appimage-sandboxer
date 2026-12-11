# Security notes for appimage-sandbox.sh

This document lists what the script protects, how, and what it does not
protect. It covers every security-relevant choice the script makes, including
the trade-offs that were accepted on purpose.

## 1. Goal and threat model

The script runs an AppImage that may be buggy, compromised or malicious. "The
app" means the AppImage, every version it updates itself to, and everything it
starts (helpers, shells, coding agents ...).

The goal: the app can't read or change your files outside its own folder, and
can't run anything outside its sandbox. It can use the network (see section 6),
and it can rewrite its own AppImage, which is how self-updates work.

Not in scope: protecting the app from you, hiding the app's own data from other
programs you run, or defending against a compromised kernel, bubblewrap or
compositor.

## 2. Host requirements and the checks made before trusting them

- **bubblewrap**, used unprivileged (user namespaces). A setuid or setgid bwrap is
  refused.
- Before every run the script checks that bwrap can create a sandbox at all.
  Without this check, a bwrap that is blocked (for example by AppArmor) would
  pass the next test. It then runs a **behavioural probe for CVE-2026-87766**
  (a symlink escape during sandbox setup). A version older than 0.12.0 is
  accepted only if the probe passes *and* you allow it for that app folder
  (`BWRAP_ALLOW_BACKPORT=1`, for distributions that backport the fix). A
  self-built `/usr/local/bin/bwrap` takes precedence over the distribution's.
- On Ubuntu, unprivileged user namespaces need an AppArmor profile for bwrap.
- **pasta** (package passt) is required whatever the network setting, so
  that an own network is always available.
- **python3** under `/usr` (the distribution's). Small parts of it run inside the
  sandbox, which can see only `/usr`.
- **flock** (util-linux).
- For `NETWORK=internet` (the default) and `NETWORK=selected`: **nft** (package
  nftables) under `/usr` or `/sbin`, and `ip` (iproute2). Without nft those
  settings refuse to start; setup offers the others.

## 3. What the app sees

| Path | Contents |
|---|---|
| `/usr` (and `/bin`, `/lib` ...) | the host's, read-only. This includes `/usr/local`. |
| `/etc` | an empty read-only folder with only an allow-list of entries (users and groups, name resolution, certificates, fonts, time zone, locale, linker cache, ssh and git config, graphics and audio config ...). Nothing likely to hold secrets (package repository config, `environment`, `fstab`, `netrc`, `profile.d`, ...). Of `/etc/pki` only the certificate parts (`tls`, `ca-trust`, `java`): on Red Hat style systems the rest can hold other material, such as subscription entitlement keys. More per app with `ETC_EXTRA=( ... )` in `sandbox.conf`; absolute paths and `..` are ignored. Anything in the shared entries that you can read only through one of your groups (for example `/etc/ssl/private` for members of `ssl-cert`) is hidden again: an empty folder or file in its place (section 4). |
| `/etc/machine-id` | not the host's: a stable ID derived from it and the app folder's path |
| `/sys` | read-only, only `block`, `bus`, `class`, `dev`, `devices` (what device detection and the GPU need) |
| `/proc` | the sandbox's own PID namespace. `/proc/keys` still lists the names (descriptions) of keys in your keyrings; their contents can't be read (see section 4). |
| `/dev` | a minimal set; plus `/dev/dri` and NVIDIA devices if GPU access is on |
| `/tmp`, `/var`, `/run` | empty, private, in memory (`/var/run` is the usual link to `/run`). The runtime folder (`XDG_RUNTIME_DIR`) is mode 0700. |
| `$HOME` | the app folder's `home/`, writable |
| `/opt/app` | the app folder's `app/`, writable (self-updates replace the AppImage there) |
| `/host/Downloads` | only with `DOWNLOADS=1`: your Downloads folder, writable (section 7) |

Nothing else of your home folder or file system is visible.

## 4. Process isolation

- `--unshare-all`: new user, PID, IPC, UTS, cgroup and network namespaces.
- `--new-session`: the app can't inject keystrokes into the terminal it was
  started from (TIOCSTI).
- `--die-with-parent`: the sandbox ends when the script ends.
- `--clearenv` plus an allow-list of environment variables (home, locale,
  desktop theme, launch feedback). Tokens and other host variables are not passed
  on.
- **File descriptors**: every sandbox is started through a small launcher that
  closes all file descriptors except the ones bwrap itself consumes and, with
  the sandbox's own network, the read end of the start-gate pipe, which the start
  gate inside closes before anything else runs. The script's own lock files and
  its Wayland helper pipe never reach the sandbox. The launcher also dies with
  the script (parent-death signal). For the app and `--shell` it also checks
  that the script is still there before starting bwrap, so those sandboxes can't
  start without it. The short helper sandboxes (identifying an AppImage, reading
  its menu data, `--add-ssh-host`) get the death signal and a **time limit** of
  120 seconds: when it runs out, the kernel ends bubblewrap, and the sandbox
  ends with it. A dropped AppImage that doesn't finish being identified in time
  is left where it is (with a notice), and the launch goes on. A TERM to the
  script while such a helper runs takes effect when the helper has ended, so at
  most after that limit; Ctrl-C in the terminal ends it at once.
- **Your groups stay.** An unprivileged sandbox can't drop your supplementary
  groups (the kernel refuses, because dropping a group can also *gain* access
  through deny-ACLs). So the app keeps the file access your groups give you,
  for example `docker`, `libvirt` or `lxd`. What those groups unlock is mostly
  sockets in `/run` or `/var/run` (`docker.sock`, libvirt's and lxd's), which
  the sandbox doesn't see: its `/run` and `/var` are its own. Files in the shared
  parts of `/etc` that only a group lets you read are hidden at every start
  (section 3). `/usr` is not checked (it is large, and normally holds nothing
  like that).
- **Kernel keyring**: a seccomp filter makes `keyctl`, `add_key` and
  `request_key` fail with EPERM. It covers 64-bit, x32 and 32-bit (compat)
  calls. Without it the sandbox would share your session keyring, and keys there
  and in your user keyring could be read by ID. An unexpected architecture is
  killed. The script supports x86_64 and aarch64 hosts and refuses to run on
  others. Programs that keep credentials in the keyring (for example Kerberos
  `KEYRING:` caches) don't work inside. Key *names* stay visible in
  `/proc/keys`; masking that file would stop anything inside from mounting a
  fresh `/proc` (nested sandboxes and containers), so it is left alone.
- **Less kernel to attack**: the same filter makes `io_uring_setup`,
  `io_uring_enter`, `io_uring_register`, `userfaultfd` and `perf_event_open`
  fail with ENOSYS ("not available": programs such as libuv fall back to the
  usual calls), and `kexec_load`, `kexec_file_load` and `open_by_handle_at` fail
  with EPERM (they need privileges the sandbox never has; refused anyway). The
  `ioctl` requests `TIOCSTI` (typing into a terminal) and `TIOCLINUX` (console
  control) fail with EPERM; every other ioctl is allowed. These are frequent
  sources of kernel bugs that apps don't need. `ptrace` stays allowed (crash
  reporters such as Chromium's use it, and only within the sandbox).
- **Nested user namespaces stay allowed.** Chromium/Electron apps need them for
  their own sandbox. Tools inside can also create PID namespaces with their own
  `/proc` (for example bubblewrap or `unshare --mount-proc`). The filter blocks no
  namespace, `seccomp()` or `prctl` calls, and stacks with the app's own seccomp
  filters.
- No D-Bus, so no desktop notifications, portals, or opening links in your
  browser from the app. The session bus can start host programs through
  systemd. Link openers started inside are ended, so they don't keep the sandbox
  alive.

## 5. Display

- Wayland only. The script refuses to run in an X11 session, and never passes
  `DISPLAY`, `XAUTHORITY` or the X11 socket (any X11 client can read other
  windows' keystrokes).
- The app doesn't get the desktop's own Wayland socket. The script asks the
  compositor for a separate socket through `wp_security_context_v1` (the
  mechanism Flatpak uses). The compositor treats clients on it as sandboxed and
  decides which privileged protocols to hide from them; that depends on the
  compositor and its version. That socket goes away when the script exits.
- **The app id given for that socket is the script's own**: `appimage-sandbox.`
  followed by a hash of the app folder's path, never a name the AppImage chose
  (such as the name of its embedded desktop file). KWin before 6.8 looks the id
  up as the name of a desktop entry and lets the client use the privileged
  protocols that entry lists under `X-KDE-Wayland-Interfaces`: fake input
  (typing and clicking as you, as good as running commands outside the
  sandbox), screencasting, window management and others. An AppImage could
  otherwise name itself after such an entry on your computer (a screenshot tool,
  a remote-desktop service ...). The script's id names only the menu entry the
  script itself writes for that folder (`--install-desktop`:
  `~/.local/share/applications/appimage-sandbox.<hash>.desktop`), so KWin and
  the taskbar find the app's icon for its windows. That entry never lists
  `X-KDE-Wayland-Interfaces`, the app can't write to that folder, and its
  name, categories and icon pass the checks in section 8. So on KWin 6.6 and
  6.7 the app gets none of those protocols. This was checked in
  KWin's source, not on a running KWin. KWin 6.8 and newer refuse them to every
  sandboxed client, whatever its id.
- **The clipboard depends on the KWin version.** KWin 6.8 and newer hide the
  clipboard-manager protocol (`ext_data_control_manager_v1`: read and replace
  the clipboard at any time, without focus) from sandboxed clients. KWin before
  6.8 still offers it through the restricted socket, so there the app *can* read
  and replace the clipboard at any time. Replacing matters as much as reading:
  you copy a command, the app swaps it for one of its own, and you paste that
  into a terminal outside the sandbox, which runs it there. Apart from the clipboard manager,
  KWin 6.6 and 6.7 hide from it the security-context manager (so the app can't
  make sockets of its own: seen on a KWin 6.6 desktop, and in KWin 6.7.0's
  source) and the privileged protocols that are granted through a desktop
  entry (see the app id above). To see what the app is offered: `appimage-sandbox.sh --shell -c wayland-info` (if
  `wayland-info` is installed). In a KDE session, first-run setup and
  `--configure` read the version from `kwin_wayland --version` (only a
  `kwin_wayland` that resolves to a file under `/usr`, with a 5 s limit) and warn
  if it is older than 6.8. Nothing is checked or changed at launch.
- If the compositor can't provide such a socket, the app does not start.
  `WAYLAND_UNRESTRICTED=1` in `sandbox.conf` gives it the desktop's own socket
  instead; it can then use every privileged protocol, including the clipboard
  manager, on any KWin version.
- Accepted: like any Wayland client, the app can read the clipboard while one of
  its windows has keyboard focus, without you pressing paste.

## 6. Network

| Setup choice | `NETWORK=` |
|---|---|
| 1. No network connectivity | `none` |
| 2. Public internet only (default) | `internet` |
| 3. Specific networks | `selected`, with `NETWORK_ALLOW=( interface names )` |
| 4. All networks (+localhost) | `all` |

- **The sandbox's own network** (`internet`, `selected`): the app has its own
  network namespace, connected to the internet by pasta. pasta runs on the
  host, never inside the sandbox. No ports are forwarded in either direction,
  and the host's loopback is not mapped in, so services that listen only on
  `127.0.0.1` on your computer are out of reach. DNS goes to a link-local
  address that pasta forwards to your resolver.
  - **Fails closed**: the app is started only after the network helper reports
    that the filter (below) and pasta succeeded. A start gate inside the
    sandbox waits for an explicit "ok"; anything else (nft or pasta failed, the
    helper died, a timeout) means nothing is started.
  - **The filter**: a packet filter in the sandbox's network namespace,
    loaded with nft from outside the sandbox (the launcher that starts pasta
    joins the namespace's owning user namespace first), before pasta starts and
    so before the app runs. The app's processes live in a user namespace below
    the one that owns the network, so they have no rights over it: nothing
    inside can change or remove the filter (tested: `nft flush ruleset` inside
    fails).
  - Refused (at once, with "no route to host" or, for IPv6, "permission
    denied"): private, carrier-grade NAT (100.64.0.0/10: Tailscale, Cloudflare
    WARP's own addresses), link-local, loopback, multicast, documentation,
    benchmarking and other reserved IPv4 ranges; IPv6 unique-local (fc00::/7,
    including Tailscale's fd7a:115c:a1e0::/48), link-local, multicast, NAT64
    (64:ff9b::/96, 64:ff9b:1::/48) and documentation prefixes; and every network
    this computer has an address in (its LAN subnets, its public IPv6 /64,
    Docker and VM bridges, VPN interfaces), as `ip -j address` lists them at
    launch. Allowed: DNS to `DNS_FORWARD_ADDR` (pasta forwards it to your
    resolver) and the neighbour discovery IPv6 needs. (pasta gives the sandbox
    this computer's own address; connecting to it reaches the sandbox itself.)
  - **`selected`** also allows, before those refusals, what this computer
    reaches through each interface in `NETWORK_ALLOW`: the networks it has
    addresses in and the destinations of its routes (in every routing table,
    so a Tailscale tailnet's peers and subnet routes count), as `ip -j
    address` and `ip -j route` list them at launch. Loopback, link-local and
    multicast are never allowed. Setup lists the interfaces with a guess at
    what each is (from its name: Wi-Fi, wired, Tailscale, WireGuard, Cloudflare
    WARP, Docker, libvirt ...). Names in `NETWORK_ALLOW` that aren't plain
    interface names are ignored, with a notice.
  - Not covered: the route the app's internet traffic takes is your computer's.
    With a full-tunnel VPN (Cloudflare WARP, a Tailscale exit node), it goes
    through that VPN, and services on *public* addresses that trust traffic from
    your VPN (for example company apps behind Cloudflare Access with WARP device
    posture) are reachable. A VPN that routes a *public* address range to a
    private network is reachable too. Networks or routes that appear after the
    app started aren't in the lists: one at a private address is refused until
    the next start.
  - Not used: binding pasta's outgoing traffic to one interface (such as
    Wi-Fi). With a full-tunnel VPN that blocks traffic outside its tunnel
    (WARP does), that leaves the app with no internet at all.
- **All networks (+localhost)** (`all`, opt-in): the host's network namespace
  as it is. That includes everything on `127.0.0.1`, and the host's **abstract
  Unix sockets**. Where XWayland runs, that includes its X11 socket, through
  which the app can read and type into other X11 windows, for example a
  terminal: effectively running commands outside the sandbox. A D-Bus bus
  listening on an abstract socket would also let it start programs outside the
  sandbox. Use it only for apps that need it.
- **No network connectivity** (`none`): its own network namespace with nothing
  connected: only its own loopback. pasta isn't started.
- Older names: `shared` is read as `all`. `isolated` (the sandbox's own network
  without the filter: the internet, other devices on your LAN, VPN networks,
  and services on your computer that listen on its non-loopback addresses)
  still works as it did, until `--configure` replaces it.
- Any other `NETWORK` value (a typo) is reported and treated as `internet`.

## 7. Optional host services (asked during setup, off by default)

- **ssh-agent forwarding**: the app can *use* the keys loaded in your agent while
  it runs. It can also add keys to and remove keys from the agent (the agent
  protocol allows it). Private key files are never copied.
- **Audio** (`AUDIO=1`): the PulseAudio socket only (on PipeWire systems
  pipewire-pulse provides it). That means playback *and* microphone, and, as
  for any PulseAudio client, recording what other apps play (monitor sources)
  and changing their volume. It does not give the PipeWire socket itself: a
  client there is treated as fully trusted by PipeWire (the sandbox has no
  Flatpak-style restricted access) and can see cameras and screen-sharing
  streams (for example while another app shares your screen) and rewire every
  app's audio. That one comes only with `PIPEWIRE=1` (by hand in
  `sandbox.conf`).
- **GPU**: the GPU device nodes, and with them the graphics driver's kernel
  attack surface.
- **Downloads folder** (`DOWNLOADS=1`): your Downloads folder (`XDG_DOWNLOAD_DIR`
  from your own `user-dirs.dirs`, else `~/Downloads`) at `/host/Downloads`, read and
  write, plus a read-only `~/.config/user-dirs.dirs` naming it so file dialogs
  list it. The app can read everything in it, and add, change or delete files
  there, including files you download later and then open or run outside the
  sandbox (an installer, a script, an executable bit). It can also leave
  symlinks there pointing anywhere on your computer: harmless inside the
  sandbox, but opening or uploading such a link outside follows it.
  Safeguards:
  - only the app and `--shell` get it, never the short helper sandboxes;
  - no app folder may be inside the Downloads folder (refused before its
    `sandbox.conf` is read, whatever its own setting), because an app given
    Downloads could otherwise rewrite another folder's `sandbox.conf`;
  - it is not shared if it resolves to `/`, your home folder or a folder
    containing it, or a folder inside the app folder; the app then starts
    without it;
  - the host never reads from it; `--uninstall` deletes `home/` with no sandbox
    running, so it only sees the empty mount point.

## 8. How the host handles data the app controls

`app/` and `home/` are writable by the app, so the host treats everything in
them as hostile:

- **Nothing from the app folder is ever executed on the host.** A newly dropped
  AppImage is identified inside a throwaway sandbox (no network, no home, nothing
  persistent, the same seccomp filter, the same allow-listed `/etc`, and a time
  limit, see section 4). What it prints is capped (4 KB of output and of error
  messages kept, the rest dropped): the script's temporary folder is in memory,
  shared with your desktop's runtime files.
- The short helper sandboxes (identifying the installed AppImage, reading its
  menu data, `--add-ssh-host`) get less than the app: no GPU, no network (not
  even with `NETWORK=all`), no ssh-agent, no audio, no display, no Downloads
  folder, and the system's `PATH` (never the app-writable `home/.local/bin`).
  The launcher that unpacks and starts the app also uses the system's `PATH`
  for its own commands; the app gets its usual one. (This doesn't undo a
  compromise of `home/`: the app's own settings there persist. After a
  compromise, delete `home/`.)
- Menu name, categories and icon are extracted inside the sandbox. They come
  out only as data on stdout and are validated on the host: character
  allow-lists, size caps, a PNG signature check. Only PNG icons are accepted:
  an SVG icon is turned into a PNG inside the sandbox (with `rsvg-convert`,
  `ksvgtopng` or ImageMagick, if one is installed; otherwise a generic icon is
  used), so no SVG the app chose is parsed outside it. The host never reads
  files from `home/`. `chmod +x` happens inside the sandbox.
- The host doesn't follow, create or remove paths inside `home/` (a planted
  symlink could redirect it). The app's temporary folders are created and
  cleaned inside the sandbox. `--uninstall` removes `home/` only as a whole,
  with no sandbox running.
- **`sandbox.conf` is bash and is sourced on the host.** It is used only if
  the folder and the file can't be written by other users. Group write access
  is allowed only for your own private group. Values are written with
  `printf %q`, and hand-written lines are kept as they are. The folder may not be
  `$HOME`, `/`, inside another sandbox folder, or inside your Downloads folder
  (which an app may be allowed to write, section 7).
- Accepted AppImages are moved with an explicit destination name: a name the
  app planted in `app/` (even a symlink) is replaced, never followed. The newest
  of the dropped files (by date; same date: by version-aware name order) is
  dated first, while still in the top folder, so it is the one that runs: later
  than the other dropped files and than every file in `app/`, even one dated in
  the future, and never earlier than now or its own date. Only the dates of the
  files in `app/` are read for this. A file in `app/` dated at the latest date
  the filesystem can store can't be beaten that way: then the script checks
  which file will run and says so, naming the file that blocks the update,
  instead of reporting the update as added. Symlinks in `app/` are ignored when
  choosing the AppImage to run.
- **Output sanitizing**: everything the app prints passes through a filter
  that defangs ESC, C1 controls (in their UTF-8 form) and other control
  characters, before it reaches your terminal or `sandbox.log`. App-chosen file
  names are cleaned before they are shown. The filter assumes a UTF-8 terminal:
  lone 8-bit C1 bytes pass through, which is harmless in UTF-8 but not in a
  terminal set to 8-bit controls.
- `--add-ssh-host` copies only what ssh needs:
  - the host's settings (only those your config sets);
  - `.pub` files, checked to be a single public-key line;
  - only that server's `known_hosts` lines.

  Private keys are never read. The files are written by a command inside the
  sandbox.

## 9. Lifecycle

- One running instance per folder (a lock outside the app's reach). `--shell`,
  `--install-desktop` and similar commands hold a shared lock. `--uninstall`
  needs both locks exclusively, so it never runs while anything uses the folder.
- **Stopping**: TERM, INT or HUP to the script (or `--stop`, or logging out)
  asks every process in the sandbox's own PID namespace to quit (processes in
  nested PID namespaces, such as Chromium's, end with their parents), waits
  `STOP_GRACE` seconds (default 10), then kills the sandbox. bubblewrap itself ignores these signals, so a
  logout's "TERM to everything" doesn't kill the app mid-shutdown.
- After the app exits, the sandbox stays while any of its processes remain. That
  lets self-updaters relaunch the new version. `--stop` ends a sandbox that has
  no window left. Started from the menu, you get a notification when that
  happens, naming the processes, with a "Stop it" button, and an icon in the
  system tray with a "Stop" entry, for as long as they run (in a terminal, the
  same message is printed). This tells you the sandbox outlived the app; it
  can't tell you whether what's left is legitimate. An app can also keep its
  main process running with no window, which no notification catches.
  - The tray icon is a small Python program on your desktop's session bus,
    outside the sandbox (it needs python3's GLib bindings; without them, or
    without a tray, there is only the notification). What it gets from the
    sandbox: the names of the processes, reduced to letters, digits and a few
    punctuation characters, at most 150 of them (as in the notification). Its
    image is the folder's `icon.png` (already checked to be a PNG at most 5 MB
    when the menu entry was made; the app can't write it), decoded by plain
    Python code, not an image library: only 8-bit images up to 512x512, others
    get a generic icon. It ends by itself when the sandbox is gone.
- `--shell` starts a *separate* sandbox with the same folders and settings. It
  runs `bash --noprofile --norc`, because the dotfiles in `home/` are
  app-controlled. Its `PATH` has `home/.local/bin` (app-writable) last, so the
  commands you type are the system's. The app's own `PATH` has it first, as
  usual. The system's tools still read settings from `$HOME`, and some
  settings run commands, so `--shell` also sets: `PYTHONNOUSERSITE=1` (no
  `.pth` files from `~/.local/lib/python*`), `GIT_CONFIG_GLOBAL=/dev/null` (no
  `~/.gitconfig`: pagers, aliases, fsmonitor ...), `LESSKEYIN`/`LESSKEY=/dev/null`
  (a lesskey file can set `LESSOPEN`, a command), `VIMINIT` with a
  `runtimepath` without `~/.vim` (no vimrc or plugins from `home/`, for vim and
  neovim), `INPUTRC=/etc/inputrc` (no key macros), and `HISTFILE=/dev/null`
  (what you type isn't saved where the app can read it). Not covered: a
  repository's own `.git/config` and hooks, `~/.ssh/config` (needed by
  `--add-ssh-host`), and other programs' settings.

## 10. Accepted trade-offs and what is not protected

- **Kernel attack surface.** Nested user namespaces are allowed, because
  Chromium-based apps need them. The seccomp filter refuses some risky calls
  (section 4), not a full allow-list as Flatpak's or Docker's. A kernel bug
  reachable from inside a sandbox (including through the GPU driver) is outside
  what this script can prevent.
- **No resource limits.** The app can use as much memory, CPU, processes and
  disk (in `home/` and `app/`) as you can.
- The folder ownership check ignores ACLs and doesn't look at parent folders.
- With ssh-agent forwarding, the app can add and remove agent keys.
- With `DOWNLOADS=1`, the app can read and change your Downloads folder
  (section 7).
- Your supplementary groups stay in effect inside (section 4).
- `/usr` (including `/usr/local`) is fully visible. `/sys/class/net` shows the
  host's network interfaces: their names and hardware (MAC) addresses. `/proc/keys` shows the names of keys in your
  session and user keyrings (not their contents).
- A focused app window can read the clipboard. On KWin before 6.8 the app can
  read and replace it at any time (section 5).
- `--shell` output reaches your terminal unfiltered (it is a real pseudo-terminal
  by design). Programs from `home/` that you run in such a shell (by path, or
  because only `home/.local/bin` has them) are app-controlled.
- Like any graphical program, the app can show windows that imitate other
  programs, for example a fake password prompt. The script can't mark its
  windows as coming from the sandbox.
- Your own other processes (same user, outside the sandbox) can inspect and
  signal the sandbox's processes.
- The app can rewrite its own AppImage in `app/` (self-update). Only ever start
  it through the script, never directly.
- "All networks (+localhost)" gives up most of the network isolation (section
  6). "Public internet only" and "specific networks" still use your computer's
  route to the internet, VPN included (section 6).
- The protection against injecting keystrokes into the starting terminal rests
  on `--new-session`.

## 11. Reporting issues

Please open an issue on the project's GitHub repository. For something that
should not be public, say in the issue that you would like a private channel
(without details).
