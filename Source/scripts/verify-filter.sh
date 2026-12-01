#!/bin/sh
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
temp=$(mktemp -d)
trap 'rm -rf "$temp"' EXIT
swiftc -target arm64-apple-macos13.0 -module-cache-path "${KILLSWITCH_BUILD_CACHE:-$temp/cache}" \
    "$root"/macOS/Shared/*.swift "$root/macOS/Filter/DataProvider.swift" \
    "$root/macOS/Host/IPDiagnostics.swift" "$root/Verification/FilterChecks.swift" -o "$temp/verify"
"$temp/verify" "${1:-/Applications/Claude.app}"
