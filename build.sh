#!/bin/zsh
# Build "YT to FLAC.app" from main.swift, player.swift, playlists.swift, playerview.swift, tags.swift, icon.swift and yt2flac.sh.
# Builds beside the target and swaps in only on success, so a failed build keeps the old app.
set -e
cd "${0:A:h}"
dest="${APP_DIR:-/Applications}" # APP_DIR=~/Applications ./build.sh to install elsewhere
app="$dest/YT to FLAC.app"
tmp="$dest/.YT to FLAC.building.app"
work=$(mktemp -d)
trap 'rm -rf "$work" "$tmp"' EXIT

mkdir -p "$tmp/Contents/MacOS" "$tmp/Contents/Resources"
swiftc -O -parse-as-library -swift-version 5 -target "$(uname -m)-apple-macos14.0" \
  -o "$tmp/Contents/MacOS/YTtoFLAC" main.swift player.swift playlists.swift playerview.swift tags.swift
"$tmp/Contents/MacOS/YTtoFLAC" --selftest

# A local-icon.jpg beside this script (git ignored) replaces the drawn icon on this Mac only.
swift icon.swift "$work/AppIcon.iconset" ${~:-local-icon.jpg(N)}
iconutil -c icns -o "$tmp/Contents/Resources/AppIcon.icns" "$work/AppIcon.iconset"
cp yt2flac.sh "$tmp/Contents/Resources/"
chmod +x "$tmp/Contents/Resources/yt2flac.sh"

cat > "$tmp/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>YT to FLAC</string>
  <key>CFBundleDisplayName</key><string>YT to FLAC</string>
  <key>CFBundleIdentifier</key><string>local.yt2flac</string>
  <key>CFBundleExecutable</key><string>YTtoFLAC</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>2.9.1</string>
  <key>CFBundleVersion</key><string>12</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST

codesign --force --sign - "$tmp" # seal after all files are in, or macOS may refuse to open it
codesign --verify "$tmp"
rm -rf "$app"
mv "$tmp" "$app"
touch "$app" # refresh the Finder and Dock icon
echo "Built $app"
