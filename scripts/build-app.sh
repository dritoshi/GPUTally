#!/bin/bash
# dist/GPUTally.app を作る。引数はそのまま swift build に渡す。
set -e
cd "$(dirname "$0")/.."
. scripts/env.sh
. scripts/version.sh
swift build -c release --product GPUTally --scratch-path .build/release-scratch "${link[@]}" "$@"
app=dist/GPUTally.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp .build/release-scratch/release/GPUTally "$app/Contents/MacOS/GPUTally"
cp -R Resources/ "$app/Contents/Resources/"
# 日本語の文字列は、英語の訳のキーそのもの。入れておかないと、日本語の環境でも英語になる。
sed -nE 's/^(".*") = ".*";$/\1 = \1;/p' Resources/en.lproj/Localizable.strings > "$app/Contents/Resources/ja.lproj/Localizable.strings"
plutil -lint -s "$app"/Contents/Resources/*.lproj/*.strings
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>io.github.dritoshi.GPUTally</string>
  <key>CFBundleName</key><string>GPUTally</string>
  <key>CFBundleExecutable</key><string>GPUTally</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$build</string>
  <key>GPUTallyBuildDate</key><string>$(date -u +%Y-%m-%dT%H:%M:%SZ)</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHumanReadableCopyright</key><string>© 2026 Itoshi NIKAIDO</string>
  <key>NSLocalNetworkUsageDescription</key><string>Used to connect over SSH to clusters on your local network, such as a campus LAN.</string>
</dict>
</plist>
PLIST
codesign --force --sign - "$app"
echo "作成しました: $PWD/$app"
