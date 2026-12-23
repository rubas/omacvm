#!/bin/bash
# Builds omacvm-mac-window. Needs the Command Line Tools, and no Xcode.
#   build.sh [OUTDIR]
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
out=${1:-$here/build}
mkdir -p "$out"
swiftc -O -swift-version 5 -import-objc-header "$here/SimPrivate.h" -o "$out/omacvm-mac-window" "$here"/*.swift
echo "$out/omacvm-mac-window"
