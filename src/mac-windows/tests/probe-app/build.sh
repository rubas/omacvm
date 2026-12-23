#!/bin/bash
# Builds Probe.app for the simulator, on a Mac with Xcode.  build.sh OUTDIR
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
app=$1/Probe.app
mkdir -p "$app"
xcrun -sdk iphonesimulator swiftc -O -swift-version 5 -target arm64-apple-ios18.0-simulator -o "$app/Probe" "$here/main.swift"
cat > "$app/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>org.omacvm.probe</string>
<key>CFBundleExecutable</key><string>Probe</string>
<key>CFBundleName</key><string>Probe</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1</string>
<key>MinimumOSVersion</key><string>18.0</string>
<key>UILaunchScreen</key><dict/>
<key>UIApplicationSceneManifest</key><dict><key>UIApplicationSupportsMultipleScenes</key><false/></dict>
</dict></plist>
EOF
codesign -s - "$app"
echo "$app"
