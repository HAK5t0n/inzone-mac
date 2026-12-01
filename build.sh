#!/bin/zsh
# Builds "Inzone Mac.app" and installs it to ~/Applications, and the `inzone` tool to ~/.local/bin.
set -euo pipefail
cd "${0:A:h}"

swift build -c release
APP="build/Inzone Mac.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/InzoneMac "$APP/Contents/MacOS/"
swift tools/make-icon.swift build/AppIcon.iconset
iconutil -c icns build/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"
cp Info.plist "$APP/Contents/"
codesign --force --sign - "$APP"

mkdir -p ~/Applications
# Earlier versions were called InzoneBattery.
if [[ -d ~/Applications/InzoneBattery.app ]]; then
    pkill -x InzoneBattery || true
    rm -rf ~/Applications/InzoneBattery.app
    echo "Removed the old ~/Applications/InzoneBattery.app"
fi
rm -rf ~/Applications/"Inzone Mac.app"
cp -R "$APP" ~/Applications/
echo "Installed ~/Applications/Inzone Mac.app"

mkdir -p ~/.local/bin
cp .build/release/inzone ~/.local/bin/inzone
codesign --force --sign - ~/.local/bin/inzone
echo "Installed ~/.local/bin/inzone"
