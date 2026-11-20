#!/bin/zsh
# Builds "BB Voice.app" with the Command Line Tools (no Xcode project needed).
#   ./build.sh            build into ./build
#   ./build.sh --install  build, install into ~/Applications and (re)launch
#
# Signing: set BBVOICE_SIGN_IDENTITY to a code-signing identity, or the first
# "Apple Development" / "Developer ID Application" identity in your keychain is used.
# Without one the app is signed ad hoc, and macOS asks for Accessibility access
# again after every rebuild.
set -euo pipefail

cd "$(dirname "$0")"
APP_NAME="BB Voice"
BUNDLE_ID="com.sergeimisoian.bbvoice"
VERSION="1.0.0"
APP="build/$APP_NAME.app"

if ! xcrun --find swiftc >/dev/null 2>&1; then
  echo "Swift compiler not found. Install the Command Line Tools first:  xcode-select --install" >&2
  exit 1
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/ru.lproj"

echo "Compiling…"
swiftc -O -swift-version 5 \
  -target "$(uname -m)-apple-macos13.0" \
  -sdk "$(xcrun --show-sdk-path)" \
  -o "$APP/Contents/MacOS/BBVoice" \
  Sources/*.swift

cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>$APP_NAME</string>
  <key>CFBundleDisplayName</key><string>$APP_NAME</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleExecutable</key><string>BBVoice</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$(date +%Y%m%d%H%M)</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key><array><string>en</string><string>ru</string></array>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSMicrophoneUsageDescription</key>
  <string>BB Voice records your voice while dictation is on and turns it into text.</string>
</dict>
</plist>
PLIST

cat > "$APP/Contents/Resources/ru.lproj/InfoPlist.strings" <<'STRINGS'
"NSMicrophoneUsageDescription" = "BB Voice записывает голос, пока включена диктовка, и превращает его в текст.";
STRINGS

IDENTITY="${BBVOICE_SIGN_IDENTITY:-}"
if [[ -z "$IDENTITY" ]]; then
  IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null \
    | grep -E '"(Apple Development|Developer ID Application)' | head -1 \
    | sed -E 's/^ *[0-9]+\) ([0-9A-F]+) .*/\1/') || true
fi
if [[ -n "$IDENTITY" ]]; then
  codesign --force --sign "$IDENTITY" --identifier "$BUNDLE_ID" "$APP"
  SIGNED_AD_HOC=0
  echo "Signed with $IDENTITY"
else
  codesign --force --sign - --identifier "$BUNDLE_ID" "$APP"
  SIGNED_AD_HOC=1
  echo "Signed ad hoc (no developer certificate found)"
fi
echo "Built $APP"

if [[ "${1:-}" == "--install" ]]; then
  DEST_DIR="$HOME/Applications"
  DEST="$DEST_DIR/$APP_NAME.app"
  mkdir -p "$DEST_DIR"
  pkill -x BBVoice 2>/dev/null || true
  sleep 0.5
  rm -rf "$DEST"
  cp -R "$APP" "$DEST"
  echo "Installed $DEST"
  if [[ "$SIGNED_AD_HOC" == 1 ]]; then
    # An ad hoc signature changes with every build, so the old Accessibility entry no
    # longer applies. Remove it; BB Voice asks for access again on launch.
    if tccutil reset Accessibility "$BUNDLE_ID" >/dev/null 2>&1; then
      echo "Accessibility access was reset for the new build — turn BB Voice on again when asked."
    else
      echo "Could not reset Accessibility access automatically. In System Settings → Privacy & Security →"
      echo "Accessibility, remove BB Voice with “−” and add ~/Applications/BB Voice.app again with “+”."
    fi
  fi
  open "$DEST"
fi
