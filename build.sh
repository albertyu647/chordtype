#!/bin/zsh
# Builds ChordType.app next to this script.
set -e
cd "${0:A:h}"
APP=ChordType.app
rm -rf $APP
mkdir -p $APP/Contents/MacOS $APP/Contents/Resources
swiftc -O -parse-as-library Sources/*.swift -o $APP/Contents/MacOS/ChordType
[[ -f words.txt ]] && cp words.txt $APP/Contents/Resources/words.txt
[[ -f bigrams.txt ]] && cp bigrams.txt $APP/Contents/Resources/bigrams.txt
cat > $APP/Contents/Info.plist <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>local.chordtype</string>
  <key>CFBundleName</key><string>ChordType</string>
  <key>CFBundleExecutable</key><string>ChordType</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
</dict></plist>
PLIST
# Sign with the local self-signed identity when present: its signature stays the same across
# rebuilds, so macOS keeps the Accessibility / Input Monitoring permissions. Falls back to ad-hoc.
ID=$(security find-identity -p codesigning | awk '/"ChordType Local Signing"/ {print $2; exit}')
codesign --force --sign "${ID:--}" --identifier local.chordtype $APP
codesign -d -r- $APP 2>&1 | grep designated
echo "built $PWD/$APP"
