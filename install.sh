#!/bin/sh
# Kill Switch for macOS: install or update with one command.
#
#   curl -fsSL https://raw.githubusercontent.com/ka1oda/killswitch/main/install.sh | sh
#
# Downloads the latest release from GitHub, quits a running Kill Switch (paused apps are resumed),
# replaces the old copy in /Applications (or ~/Applications) and opens the new one. Files downloaded
# with curl are not marked as "downloaded from the internet", so macOS does not ask to allow the app.
set -eu
repo="ka1oda/killswitch"

[ "$(uname -s)" = Darwin ] || { echo "Kill Switch: this installer is for macOS." >&2; exit 1; }

echo "Kill Switch: looking for the latest release…"
url=$(curl -fsSL "https://api.github.com/repos/$repo/releases/latest" \
      | grep -o '"browser_download_url": *"[^"]*-macos\.zip"' | head -n 1 | sed 's/.*"\(https[^"]*\)"$/\1/')
[ -n "$url" ] || { echo "Kill Switch: could not find the macOS download on https://github.com/$repo/releases" >&2; exit 1; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
echo "Kill Switch: downloading $(basename "$url")"
curl -fL --progress-bar "$url" -o "$work/KillSwitch.zip"
ditto -x -k "$work/KillSwitch.zip" "$work/unzipped"
app=$(find "$work/unzipped" -maxdepth 2 -name '*.app' -type d | head -n 1)
[ -n "$app" ] || { echo "Kill Switch: the download does not contain the app." >&2; exit 1; }

# Quit a running copy. The background guard resumes every paused app when the window process exits.
if pgrep -x KillSwitch >/dev/null 2>&1; then
    echo "Kill Switch: closing the running copy…"
    pkill -TERM -x KillSwitch 2>/dev/null || true
    i=0
    while pgrep -x KillSwitch >/dev/null 2>&1 || pgrep -x KillSwitchGuard >/dev/null 2>&1; do
        i=$((i + 1)); [ $i -ge 50 ] && { pkill -KILL -x KillSwitch 2>/dev/null || true; break; }
        sleep 0.1
    done
fi

dest="/Applications"
[ -w "$dest" ] || dest="$HOME/Applications"
mkdir -p "$dest"
for old in "$dest"/KillSwitch*.app "$dest/Kill Switch.app"; do
    [ -e "$old" ] && rm -rf "$old"
done
ditto "$app" "$dest/KillSwitch.app"
xattr -cr "$dest/KillSwitch.app" 2>/dev/null || true

echo "Kill Switch: installed to $dest/KillSwitch.app"
open "$dest/KillSwitch.app"
