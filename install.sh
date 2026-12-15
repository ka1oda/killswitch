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

fail() { echo "Kill Switch: $*" >&2; exit 1; }
# Retries cover a VPN that drops a connection now and then.
fetch() { curl -fsSL --connect-timeout 15 --retry 3 --retry-delay 2 "$@"; }

[ "$(uname -s)" = Darwin ] || fail "this installer is for macOS."

echo "Kill Switch: looking for the latest release…"
# The latest tag comes from the release page redirect, not from api.github.com: the API allows only
# 60 anonymous requests an hour per IP address, and behind a VPN that address is shared with many people.
tag=$(fetch -o /dev/null -w '%{url_effective}' "https://github.com/$repo/releases/latest" 2>/dev/null \
      | sed -n 's|.*/releases/tag/\(v[0-9][0-9.]*\)$|\1|p') || tag=""
if [ -n "$tag" ]; then
    version=${tag#v}
    url="https://github.com/$repo/releases/download/$tag/KillSwitch-$version-macos.zip"
else
    # Fallback: the API.
    url=$(fetch "https://api.github.com/repos/$repo/releases/latest" 2>/dev/null \
          | grep -o '"browser_download_url": *"[^"]*-macos\.zip"' | head -n 1 | sed 's/.*"\(https[^"]*\)"$/\1/') || url=""
    [ -n "$url" ] || fail "could not reach GitHub. Check the internet connection or VPN and try again, or download manually: https://github.com/$repo/releases/latest"
    tag=$(echo "$url" | sed -n 's|.*/releases/download/\([^/]*\)/.*|\1|p')
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
name=$(basename "$url")
echo "Kill Switch: downloading $name"
curl -fL --connect-timeout 15 --retry 3 --retry-delay 2 --progress-bar "$url" -o "$work/$name" \
    || fail "the download failed. Try again, or download manually: https://github.com/$repo/releases/latest"

# Check the file against the release's SHA256.txt when it is available.
if [ -n "$tag" ] && fetch "https://github.com/$repo/releases/download/$tag/SHA256.txt" -o "$work/SHA256.txt" 2>/dev/null; then
    expected=$(grep " $name\$" "$work/SHA256.txt" | awk '{print $1}')
    actual=$(shasum -a 256 "$work/$name" | awk '{print $1}')
    if [ -n "$expected" ] && [ "$expected" != "$actual" ]; then
        fail "the downloaded file is damaged (checksum mismatch). Try again."
    fi
fi

ditto -x -k "$work/$name" "$work/unzipped" || fail "could not unpack $name. Try again."
app=$(find "$work/unzipped" -maxdepth 2 -name '*.app' -type d | head -n 1)
[ -n "$app" ] || fail "the download does not contain the app."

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
    [ -e "$old" ] && { rm -rf "$old" 2>/dev/null || fail "could not remove the old copy: $old. Delete it in Finder and run the command again."; }
done
ditto "$app" "$dest/KillSwitch.app"
xattr -cr "$dest/KillSwitch.app" 2>/dev/null || true

echo "Kill Switch: installed $tag to $dest/KillSwitch.app"
open "$dest/KillSwitch.app"
