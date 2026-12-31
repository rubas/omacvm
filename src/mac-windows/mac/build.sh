#!/bin/bash
# Builds OmacVM Mac Windows.app, the helper for both kinds of windows. Needs the
# Command Line Tools, and no Xcode. Its signature names the app and not the build, so
# macOS keeps what the person allowed it across updates (as src/lib/sign.sh does).
#   build.sh [OUTDIR]
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
app=${1:-$here/build}/OmacVM\ Mac\ Windows.app
id=org.omacvm.mac-windows
mkdir -p "$app/Contents/MacOS"
cp "$here/Info.plist" "$app/Contents/"
swiftc -O -swift-version 5 -import-objc-header "$here/Private.h" -o "$app/Contents/MacOS/omacvm-mac-window" "$here"/*.swift
codesign --force --sign - --identifier "$id" -r="designated => identifier \"$id\"" "$app"
echo "$app/Contents/MacOS/omacvm-mac-window"
