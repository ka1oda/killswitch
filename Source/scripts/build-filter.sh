#!/bin/sh
# Assemble a local prototype (universal arm64 + x86_64 by default) without using any signing identity.
# ARCHS=arm64 builds for Apple Silicon only.
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
output=${1:?Pass a new .app output path}
case "$output" in *.app) ;; *) echo 'Expected a .app path' >&2; exit 1;; esac
if [ -e "$output" ]; then echo 'Output already exists' >&2; exit 1; fi
parent=$(dirname "$output")
mkdir -p "$parent"
temp=$(mktemp -d "${TMPDIR:-/tmp}/build-filter.XXXXXX")
trap 'rm -rf "$temp"' EXIT
bundle=${BUNDLE_ID:-dev.killswitch.prototype}
team=${TEAM_ID:-LOCAL}
# Version: the VERSION file at the project root. Build number: build date and time (always grows).
version=$(tr -d ' \n' < "$root/../VERSION" 2>/dev/null || echo 0.0.0)
build=${BUILD_NUMBER:-$(date +%Y%m%d%H%M)}
app="$temp/KillSwitch.app"
ext="$app/Contents/Library/SystemExtensions/$bundle.filter.systemextension"
mkdir -p "$app/Contents/Helpers" "$app/Contents/MacOS" "$app/Contents/Resources" "$ext/Contents/MacOS"
cp "$root/scripts/Check-routes.command" "$app/Contents/Resources/Check-routes.command"
cp "$root/macOS/Resources/Aurora.jpg" "$app/Contents/Resources/"
cp "$root/macOS/Resources/Switch.icns" "$app/Contents/Resources/Switch.icns"
python3 - "$app" "$ext" "$bundle" "$team" "$version" "$build" <<'PY'
from pathlib import Path
import plistlib
import sys
app, ext, bundle, team, version, build = sys.argv[1:]
def write(path, executable, identifier, package, extra):
    data = dict(CFBundleInfoDictionaryVersion="6.0", CFBundleExecutable=executable,
                CFBundleIdentifier=identifier, CFBundlePackageType=package,
                CFBundleName=executable, CFBundleShortVersionString=version, CFBundleVersion=build,
                LSMinimumSystemVersion="13.0", **extra)
    (Path(path) / "Contents" / "Info.plist").write_bytes(plistlib.dumps(data))
write(app, "KillSwitch", bundle, "APPL", dict(CFBundleIconFile="Switch.icns", CFBundleDisplayName="Kill Switch",
    NSPrincipalClass="NSApplication", NSHighResolutionCapable=True, LSApplicationCategoryType="public.app-category.utilities",
    NSSystemExtensionUsageDescription="Kill Switch tests network blocking for the selected application."))
write(ext, "Filter", bundle + ".filter", "SYSX", dict(
    NSSystemExtensionUsageDescription="Decides whether to block a new flow from the selected application.",
    NetworkExtension=dict(NEMachServiceName=team + "." + bundle + ".filter",
        NEProviderClasses={"com.apple.networkextension.filter-data": "KillSwitchDataProvider"})))
PY
cache=${KILLSWITCH_BUILD_CACHE:-"$temp/cache"}
archs=${ARCHS:-"arm64 x86_64"}
mkdir -p "$temp/bin"
# compile OUTPUT SOURCES... — one slice per architecture, then merge with lipo.
compile() {
    out=$1; shift
    slices=""
    for arch in $archs; do
        echo "  swiftc $(basename "$out") [$arch]"
        swiftc -O -target "$arch-apple-macos13.0" -module-cache-path "$cache" "$@" -o "$temp/bin/$(basename "$out").$arch"
        slices="$slices $temp/bin/$(basename "$out").$arch"
    done
    # shellcheck disable=SC2086
    lipo -create $slices -output "$out"
}
compile "$ext/Contents/MacOS/Filter" "$root"/macOS/Shared/*.swift "$root"/macOS/Filter/*.swift
compile "$app/Contents/MacOS/KillSwitch" "$root"/macOS/Shared/*.swift "$root"/macOS/Processes/*.swift "$root"/macOS/Host/*.swift
compile "$app/Contents/Helpers/KillSwitchGuard" "$root"/macOS/Processes/*.swift "$root/macOS/Guard/main.swift"
codesign --force --sign - "$app/Contents/Helpers/KillSwitchGuard"
codesign --force --sign - "$ext"
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
mv "$app" "$output"
