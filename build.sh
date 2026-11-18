#!/bin/bash
[ -f "$(dirname "$0")/.local-build-env" ] && . "$(dirname "$0")/.local-build-env"
# Builds the Go helper and the Swift app, signs, and installs to /Applications.
set -euo pipefail
cd "$(dirname "$0")"
export PATH="/opt/homebrew/bin:$PATH"

(cd helper && go build -o ../.build-helper-awahelper .)
swift build -c release
BIN="$(swift build -c release --show-bin-path)/BetterAPP"

# Stage outside the iCloud-synced Desktop: iCloud adds metadata that breaks code signing.
STAGE="$(mktemp -d /tmp/awan-build.XXXXXX)"
APP="$STAGE/BetterAPP.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/BetterAPP"
cp .build-helper-awahelper "$APP/Contents/MacOS/awahelper"

cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>NSMicrophoneUsageDescription</key><string>BetterAPP uses the microphone to record voice messages you send.</string>
  <key>NSCameraUsageDescription</key><string>BetterAPP uses the camera only if you choose to send a photo.</string>
  <key>CFBundleName</key><string>BetterAPP</string>
  <key>CFBundleDisplayName</key><string>BetterAPP</string>
  <key>CFBundleIdentifier</key><string>__BUNDLE_ID__</string>
  <key>CFBundleExecutable</key><string>BetterAPP</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
EOF
sed -i "" "s|__BUNDLE_ID__|${BUNDLE_ID:-com.example.BetterAPP}|" "$APP/Contents/Info.plist"

xattr -cr "$APP"
IDENTITY="$(security find-identity -v -p codesigning | grep -m1 "Apple Development" | sed -E 's/.*"(.*)".*/\1/')"
codesign --force -s "${IDENTITY:--}" "$APP/Contents/MacOS/awahelper"
codesign --force --deep -s "${IDENTITY:--}" "$APP"

rm -rf "/Applications/BetterAPP.app"
ditto --noextattr --norsrc "$APP" "/Applications/BetterAPP.app"
rm -rf "$STAGE"
echo "Installed: /Applications/BetterAPP.app"
