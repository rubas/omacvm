#!/bin/bash
# Builds Probe.app for the simulator and MacProbe.app, on a Mac with Xcode.  build.sh OUTDIR
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)

# bundle FOLDER NAME ID MORE: the Info.plist of an app
bundle() {
  cat >"$1/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>org.omacvm.$3</string>
<key>CFBundleExecutable</key><string>$2</string>
<key>CFBundleName</key><string>$2</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1</string>
$4
</dict></plist>
EOF
}

ios=$1/Probe.app
mkdir -p "$ios"
xcrun -sdk iphonesimulator swiftc -O -swift-version 5 -target arm64-apple-ios18.0-simulator -o "$ios/Probe" "$here/main.swift"
bundle "$ios" Probe probe '<key>MinimumOSVersion</key><string>18.0</string>
<key>UILaunchScreen</key><dict/>
<key>UIApplicationSceneManifest</key><dict><key>UIApplicationSupportsMultipleScenes</key><false/></dict>'
codesign -s - -f "$ios"

mac=$1/MacProbe.app
mkdir -p "$mac/Contents/MacOS"
xcrun swiftc -O -swift-version 5 -o "$mac/Contents/MacOS/MacProbe" "$here/mac.swift"
bundle "$mac/Contents" MacProbe macprobe ''
codesign -s - -f "$mac"
echo "$ios $mac"
