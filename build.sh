#!/bin/bash
# Builds Hark.app and installs it to ~/Applications.
#   ./build.sh          build + install
#   ./build.sh --run    build + install + relaunch
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release

# Never cut off a dictation: wait for it to finish before replacing the app.
DB="$HOME/Library/Application Support/Hark/hark.db"
busy() { pgrep -x Hark >/dev/null && [[ -f "$DB" ]] && \
  [[ "$(sqlite3 -readonly "$DB" "select count(*) from transcripts where status in ('recording','queued','transcribing')" 2>/dev/null)" != "0" ]]; }
if busy; then
  echo "Hark is in use; waiting for it to finish…"
  while busy; do sleep 1; done
  sleep 1   # let it paste
fi

# Quit the running copy first so nothing is replaced or re-signed underneath it.
pkill -x Hark 2>/dev/null && sleep 1 || true

APP="build/Hark.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/Hark "$APP/Contents/MacOS/Hark"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Hark</string>
  <key>CFBundleDisplayName</key><string>Hark</string>
  <key>CFBundleIdentifier</key><string>local.hark.dictation</string>
  <key>CFBundleExecutable</key><string>Hark</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>Hark records your voice to turn it into text. Audio is processed on this Mac and never sent anywhere.</string>
</dict>
</plist>
PLIST

# A fixed local certificate keeps macOS permissions across rebuilds; without it, fall back to ad-hoc.
IDENTITY="Hark Local Signing"
if security find-certificate -c "$IDENTITY" >/dev/null 2>&1; then
  codesign --force --sign "$IDENTITY" "$APP"
else
  codesign --force --sign - "$APP"
fi

DEST="$HOME/Applications/Hark.app"
mkdir -p "$HOME/Applications"
rm -rf "$DEST"
cp -R "$APP" "$DEST"
echo "Installed $DEST"

if [[ "${1:-}" == "--run" ]]; then
  open "$DEST"
fi
