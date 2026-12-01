#!/bin/sh
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
temp=$(mktemp -d)
trap 'rm -rf "$temp"' EXIT
swiftc -module-cache-path "${KILLSWITCH_BUILD_CACHE:-$temp/cache}" \
  "$root/Sources/KillSwitchCore/ProtectionPolicy.swift" \
  "$root/Tests/KillSwitchCoreTests/PolicyCases.swift" \
  "$root/Verification/PolicySmoke.swift" -o "$temp/verify"
"$temp/verify"
