# The script's own version, for --version and bug reports. Bump it with each release
# (the release tag is v$VERSION). readonly, so sandbox.conf can't change it.
readonly VERSION=1.0.1

# --- settings: defaults, overridden by sandbox.conf (written by the setup questions) ---
APP_ID=""               # which app this folder belongs to (set automatically)
NAME=""                 # menu / notification name (default: from the AppImage)
CATEGORIES=""           # menu categories, e.g. "Development;" (default: from the AppImage)
SSH_AGENT=0             # 1 = forward your ssh-agent socket (app can USE loaded keys)
AUDIO=0                 # 1 = the PulseAudio socket (playback AND microphone, and what
                        #     other apps play)
PIPEWIRE=0              # 1 = also the PipeWire socket itself (cameras, screen-sharing
                        #     streams, the whole audio graph)
GPU=1                   # 1 = GPU acceleration (/dev/dri, NVIDIA devices)
DOWNLOADS=0             # 1 = share your Downloads folder, read AND write (at /host/Downloads inside)
NETWORK=internet        # none | internet (public internet only) | selected (also the
                        # networks in NETWORK_ALLOW) | all (this computer's network, localhost too)
                        # Older names: shared = all; isolated = own network, no filter
NETWORK_ALLOW=()        # NETWORK=selected: names of this computer's network interfaces
                        # (e.g. wlp2s0 tailscale0) whose networks the app may reach
WAYLAND_UNRESTRICTED=0  # 1 = give the app the desktop's own Wayland socket (it may then use
                        #     privileged features, e.g. read the clipboard at any time)
EXTRA_ARGS=()           # extra arguments always passed to the app
MIN_BWRAP=0.12.0        # refuse older bubblewrap (CVE-2026-87766 is fixed in 0.12.0)
BWRAP_ALLOW_BACKPORT=0  # 1 = accept an older version number IF the escape probe passes
DNS_FORWARD_ADDR=169.254.1.1   # own network: DNS queries to this address go to your resolver
ETC_EXTRA=()            # more of /etc for this app, on top of ETC_ALLOW (see etc_args),
                        # e.g. ETC_EXTRA=( krb5.conf profile.d )
STOP_GRACE=10           # seconds between "please quit" (TERM) and kill when stopping
# Setup's KWin version check runs kwin_wayland only from under this folder. Only
# the test harness changes it (environment); readonly, so sandbox.conf can't.
readonly KWIN_TRUSTED_PREFIX=${APPIMAGE_SANDBOX_TEST_KWIN_PREFIX:-/usr/}
# Time limit (seconds) for the short helper sandboxes: identifying an AppImage,
# reading its menu data, writing the ssh files. A file that hangs there must not
# hang every launch. The test harness may only make it shorter (a helper that
# runs out of time just counts as failed); readonly, so sandbox.conf can't.
HELPER_LIMIT=120
if [[ ${APPIMAGE_SANDBOX_TEST_HELPER_LIMIT:-} =~ ^[0-9]{1,3}$ ]] &&
   (( 10#$APPIMAGE_SANDBOX_TEST_HELPER_LIMIT >= 1 && 10#$APPIMAGE_SANDBOX_TEST_HELPER_LIMIT < HELPER_LIMIT )); then
  HELPER_LIMIT=$((10#$APPIMAGE_SANDBOX_TEST_HELPER_LIMIT))
fi
readonly HELPER_LIMIT
DEFAULT_STOP_GRACE=$STOP_GRACE
# The keys write_conf manages; every other line of sandbox.conf is kept as written.
MANAGED_KEYS=(APP_ID NAME SSH_AGENT AUDIO GPU NETWORK NETWORK_ALLOW DOWNLOADS EXTRA_ARGS BWRAP_ALLOW_BACKPORT)

SELF="$(readlink -f "${BASH_SOURCE[0]}")"
ME="$(basename "$SELF")"

