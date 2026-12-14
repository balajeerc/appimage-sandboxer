#!/usr/bin/env bash
# appimage-sandbox.sh - run any AppImage inside a bubblewrap sandbox.
#
# Install once (e.g. as ~/.local/bin/appimage-sandbox.sh). Then, for each app,
# make a folder, put its AppImage in it, cd there and run the script:
#
#   mkdir -p ~/Apps/myapp && cd ~/Apps/myapp
#   mv ~/Downloads/MyApp-*.AppImage .
#   appimage-sandbox.sh                 first run: asks questions, then launches
#
#   appimage-sandbox.sh [-- app args]   launch the app of the current folder
#   appimage-sandbox.sh --dir DIR ...   use DIR instead of the current folder
#   appimage-sandbox.sh --configure     change the settings: the setup questions again
#                                       (--modify is the same)
#   appimage-sandbox.sh --shell [args]  bash shell in a separate sandbox with the same
#                                       folders and settings (it doesn't see the app's
#                                       processes or its localhost)
#   appimage-sandbox.sh --stop          stop the running app (and anything it left
#                                       running in its sandbox); --shell sessions stay
#   appimage-sandbox.sh --install-desktop    add it to the app menu (KDE etc.)
#   appimage-sandbox.sh --uninstall-desktop  remove it from the app menu
#   appimage-sandbox.sh --uninstall    remove this app's sandbox (asks first;
#                                      can keep the AppImage and/or its data)
#   appimage-sandbox.sh --add-ssh-host HOST
#                     let the app ssh to HOST the way you do. Copies into home/.ssh:
#                     HOST's settings (as ssh resolves them from your ~/.ssh/config),
#                     the PUBLIC half of its keys (.pub files), and the server's
#                     lines from your known_hosts. PRIVATE KEYS ARE NEVER COPIED:
#                     the app uses them through your ssh-agent, so turn on ssh-agent
#                     forwarding (--configure) and keep the key loaded (ssh-add).
#                     Run it again to update; it only replaces its own entry.
#   appimage-sandbox.sh --version      which version of this script it is
# Options for the app itself go after "--"; unknown options are refused.
#
# Everything for an app stays in its folder:
#   sandbox.conf    your answers + which app this folder belongs to (APP_ID)
#   app/            the AppImage(s), app-writable so self-updates work
#   home/           the sandbox's $HOME: all app state, caches, repos
#   icon.png/.svg   menu icon            sandbox.log   output of menu launches
# Only the menu entry lives elsewhere (~/.local/share/applications/appimage-sandbox.*).
#
# Settings you can add to sandbox.conf by hand (--configure keeps them):
#   WAYLAND_UNRESTRICTED=1   give the app the desktop's own Wayland socket (see below)
#   PIPEWIRE=1               also give it the PipeWire socket itself (cameras, screen-
#                            sharing streams, the whole audio graph); AUDIO=1 alone
#                            gives only the PulseAudio socket
#   ETC_EXTRA=( krb5.conf )  more of /etc for this app (names inside /etc, patterns ok)
#   STOP_GRACE=10            seconds the app gets to quit when stopped, before it's killed
#   CATEGORIES="Development;"  menu categories
#
# Setup question 7 (DOWNLOADS=1) shares your Downloads folder with the app, read
# AND write, at /host/Downloads inside (outside the app's own home, so the two
# can't be mixed up). App folders may never be inside Downloads.
#
# One app per folder: a new AppImage dropped into the folder is moved into app/
# only if it's the same app (an update). Other apps' AppImages are left alone.
#
# The app sees: read-only /usr, a chosen part of /etc and /sys, app/ and home/,
# a private /tmp and /run, GPU devices and a Wayland socket (and your Downloads
# folder, if you chose to share it) - nothing else of your filesystem. It can't read the kernel keyring. SECURITY.md has the details.
# Display: the app gets its own Wayland socket that the desktop treats as
# "sandboxed" (wp_security_context_v1, the mechanism Flatpak uses), not the
# desktop's own socket. Copy and paste work the normal way (while its window
# has focus); clipboard-manager style access at any time is the desktop's to
# refuse: KWin does from 6.8 (setup warns about older KWin). If the desktop
# can't provide such a socket the script refuses to run, unless you put
# WAYLAND_UNRESTRICTED=1 in sandbox.conf.
# Network (setup question 6, NETWORK= in sandbox.conf):
#   none      no network connectivity
#   internet  public internet only (default): not this computer, not your local
#             network, not your VPNs' private networks
#   selected  the public internet plus the networks you pick (NETWORK_ALLOW):
#             e.g. your Wi-Fi's local network, or your Tailscale tailnet
#   all       all networks, plus this computer's localhost: its network as is
# internet and selected need nft (package nftables). pasta (package passt)
# must be installed whatever the choice: the script refuses to run without it.
# ssh-agent and audio are off unless you enable them during setup.
# X11 is never offered (it lets any client read other windows' keystrokes).
#
# Rule: never run an AppImage from app/ directly. The app can rewrite it (that's
# how self-update works), so only ever start it through this script.

set -euo pipefail
# Inherited file handles are never passed on (the ones the script uses itself
# are 3-9; anything else is closed before each sandbox starts).
exec 3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&-

