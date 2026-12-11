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
- **pasta** (package passt) is required even if you use the shared network, so
  that isolation is always available.
- **python3** under `/usr` (the distribution's). Small parts of it run inside the
  sandbox, which can see only `/usr`.
- **flock** (util-linux).

## 3. What the app sees

| Path | Contents |
|---|---|
| `/usr` (and `/bin`, `/lib` ...) | the host's, read-only. This includes `/usr/local`. |
| `/etc` | an empty read-only folder with only an allow-list of entries (users and groups, name resolution, certificates, fonts, time zone, locale, linker cache, ssh and git config, graphics and audio config ...). Nothing likely to hold secrets (package repository config, `environment`, `fstab`, `netrc`, `profile.d`, ...). Of `/etc/pki` only the certificate parts (`tls`, `ca-trust`, `java`): on Red Hat style systems the rest can hold other material, such as subscription entitlement keys. More per app with `ETC_EXTRA=( ... )` in `sandbox.conf`; absolute paths and `..` are ignored. |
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
  the isolated network, the read end of the start-gate pipe, which the start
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
- **Kernel keyring**: a seccomp filter makes `keyctl`, `add_key` and
  `request_key` fail with EPERM. It covers 64-bit, x32 and 32-bit (compat)
  calls. Without it the sandbox would share your session keyring, and keys there
  and in your user keyring could be read by ID. An unexpected architecture is
  killed. The script supports x86_64 and aarch64 hosts and refuses to run on
  others. Programs that keep credentials in the keyring (for example Kerberos
  `KEYRING:` caches) don't work inside. Key *names* stay visible in
  `/proc/keys`; masking that file would stop anything inside from mounting a
  fresh `/proc` (nested sandboxes and containers), so it is left alone.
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
  and replace the clipboard at any time. Apart from the clipboard manager,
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

- **Isolated** (default): the app has its own network namespace, connected to
  the internet by pasta. pasta runs on the host, never inside the sandbox. No
  ports are forwarded in either direction, and the host's loopback is not mapped
  in, so services that listen only on `127.0.0.1` on your computer are out of
  reach. DNS goes to a link-local address that pasta forwards to your resolver.
  - **Fails closed**: the app is started only after the network helper reports
    that pasta succeeded. A start gate inside the sandbox waits for an explicit
    "ok"; anything else (pasta failed, the helper died, a timeout) means nothing
    is started.
  - Still reachable: the internet, other devices on your LAN, and services on
    your computer that listen on its non-loopback addresses (LAN, VPN or bridge
    interfaces).
- **Shared** (opt-in): the host's network namespace as it is. That includes
  everything on `127.0.0.1`, and the host's **abstract Unix sockets**. Where
  XWayland runs, that includes its X11 socket, through which the app can read
  and type into other X11 windows, for example a terminal: effectively running
  commands outside the sandbox. A D-Bus bus listening on an abstract socket
  would also let it start programs outside the sandbox. Use shared only for apps
  that need it.
- `NETWORK` in `sandbox.conf` must be `isolated` or `shared`. Anything else (a
  typo) is reported and treated as `isolated`.

## 7. Optional host services (asked during setup, off by default)

- **ssh-agent forwarding**: the app can *use* the keys loaded in your agent while
  it runs. It can also add keys to and remove keys from the agent (the agent
  protocol allows it). Private key files are never copied.
- **Audio**: PipeWire/PulseAudio sockets. That means playback *and* microphone.
  A client on the PipeWire socket can also see the other streams that pass
  through PipeWire: cameras, and screen-sharing streams (for example while
  another app shares your screen).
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
  limit, see section 4).
- Menu name, categories and icon are extracted inside the sandbox. They come
  out only as data on stdout and are validated on the host: character
  allow-lists, size caps, a PNG signature check, a restricted SVG check. The
  host never reads files from `home/`. `chmod +x` happens inside the sandbox.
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
  no window left.
- `--shell` starts a *separate* sandbox with the same folders and settings. It
  runs `bash --noprofile --norc`, because the dotfiles in `home/` are
  app-controlled. Its `PATH` has `home/.local/bin` (app-writable) last, so the
  commands you type are the system's. The app's own `PATH` has it first, as
  usual.

## 10. Accepted trade-offs and what is not protected

- **Kernel attack surface.** Nested user namespaces are allowed, because
  Chromium-based apps need them. A kernel bug reachable from inside a sandbox
  (including through the GPU driver) is outside what this script can prevent.
- **No resource limits.** The app can use as much memory, CPU, processes and
  disk (in `home/` and `app/`) as you can.
- **The SVG icon check is shallow** (it looks for obvious scripts and external
  references). Accepting PNG icons only would be safer.
- The folder ownership check ignores ACLs and doesn't look at parent folders.
- With ssh-agent forwarding, the app can add and remove agent keys.
- With `DOWNLOADS=1`, the app can read and change your Downloads folder
  (section 7).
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
- Shared networking gives up most of the network isolation (section 6).
- The protection against injecting keystrokes into the starting terminal rests
  on `--new-session`.

## 11. Reporting issues

Please open an issue on the project's GitHub repository. For something that
should not be public, say in the issue that you would like a private channel
(without details).
