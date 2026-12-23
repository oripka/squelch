#!/bin/zsh
# Builds Squelch.app (standalone privacy camera + virtual mic menu-bar app).
# Usage: scripts/build-app.sh [--install | --install-system]
set -euo pipefail

cd "${0:A:h}/.."
ROOT=$PWD
APP="$ROOT/build/Squelch.app"
WORK="$ROOT/build/work"
LOCK="$ROOT/build/.build-app.lock"
VERSION="${SQUELCH_VERSION:-1.0.6}"

mkdir -p "$ROOT/build"
while ! mkdir "$LOCK" 2>/dev/null; do
  if [[ -f "$LOCK/pid" ]] && ! kill -0 "$(cat "$LOCK/pid" 2>/dev/null)" 2>/dev/null; then
    rm -rf "$LOCK"; continue
  fi
  echo "Waiting for another build-app.sh run…"
  sleep 1
done
echo $$ > "$LOCK/pid"
trap 'rm -rf "$LOCK"' EXIT INT TERM

swift build -c release --arch arm64
BIN_DIR="$(swift build -c release --arch arm64 --show-bin-path)"
BIN="$BIN_DIR/Squelch"
CAM_EXT_BIN="$BIN_DIR/SquelchCameraExtension"

rm -rf "$APP" "$WORK"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$WORK"
cp "$BIN" "$APP/Contents/MacOS/Squelch"

# Build CoreAudio HAL virtual mic driver (SquelchMic.driver)
MIC_DRIVER_DIR="$APP/Contents/Library/Audio/Plug-Ins/HAL/SquelchMic.driver"
mkdir -p "$MIC_DRIVER_DIR/Contents/MacOS"
# Without the version, the driver would need the macOS of the Mac that builds it.
clang -std=c11 -bundle -arch arm64 -mmacosx-version-min=15.0 -O2 -Wall -Wextra -Werror \
  -framework CoreFoundation -framework CoreAudio \
  "$ROOT/Sources/SquelchMicDriver/SquelchMicDriver.c" \
  -o "$MIC_DRIVER_DIR/Contents/MacOS/SquelchMic"
cp "$ROOT/Sources/SquelchMicDriver/Info.plist" "$MIC_DRIVER_DIR/Contents/Info.plist"

# Render native dark-slate + teal protected camera-and-mic app icon
swift "$ROOT/scripts/make-icon.swift" "$APP/Contents/Resources/Squelch.icns" >/dev/null

BUILD_VER="$(date +%Y%m%d%H%M)"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>Squelch</string>
  <key>CFBundleDisplayName</key><string>Squelch</string>
  <key>CFBundleIdentifier</key><string>tech.ripka.squelch</string>
  <key>CFBundleExecutable</key><string>Squelch</string>
  <key>CFBundleIconFile</key><string>Squelch</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD_VER</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSUIElement</key><true/>
  <key>NSCameraUsageDescription</key><string>Squelch scrubs optical pulse signals from your camera before passing it to meeting apps.</string>
  <key>NSMicrophoneUsageDescription</key><string>Squelch scrubs keystrokes, high-frequency harmonics, and quiet residual audio before passing your microphone to meeting apps.</string>
  <key>NSSystemExtensionUsageDescription</key><string>Squelch provides the Squelch Camera virtual webcam for meeting apps.</string>
</dict>
</plist>
PLIST

SIGN_IDENTITY="${SQUELCH_SIGN_IDENTITY:-}"
if [[ -z "$SIGN_IDENTITY" ]]; then
  IDENTITIES="$(security find-identity -v -p codesigning 2>/dev/null || true)"
  for kind in "Developer ID Application" "Apple Development"; do
    SIGN_IDENTITY="$(printf '%s\n' "$IDENTITIES" | sed -n "s/.*\"\($kind: [^\"]*\)\".*/\1/p" | head -1)"
    [[ -n "$SIGN_IDENTITY" ]] && break
  done
fi

PROVISION_PROFILE="${SQUELCH_PROVISION_PROFILE:-$ROOT/signing/Squelch.provisionprofile}"
EXT_PROVISION_PROFILE="${SQUELCH_EXT_PROVISION_PROFILE:-$ROOT/signing/SquelchCameraExtension.provisionprofile}"
HAS_SYSEXT_PROFILE=0

if [[ -f "$PROVISION_PROFILE" && -x "$CAM_EXT_BIN" ]]; then
  HAS_SYSEXT_PROFILE=1
  cp "$PROVISION_PROFILE" "$APP/Contents/embedded.provisionprofile"
  SYSEXT_DIR="$APP/Contents/Library/SystemExtensions/tech.ripka.squelch.cameraextension.systemextension"
  mkdir -p "$SYSEXT_DIR/Contents/MacOS"
  cp "$CAM_EXT_BIN" "$SYSEXT_DIR/Contents/MacOS/tech.ripka.squelch.cameraextension"
  [[ -f "$EXT_PROVISION_PROFILE" ]] && cp "$EXT_PROVISION_PROFILE" "$SYSEXT_DIR/Contents/embedded.provisionprofile"

  cat > "$SYSEXT_DIR/Contents/Info.plist" <<EXTPLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>SquelchCameraExtension</string>
  <key>CFBundleDisplayName</key><string>Squelch Camera</string>
  <key>CFBundleIdentifier</key><string>tech.ripka.squelch.cameraextension</string>
  <key>CFBundleExecutable</key><string>tech.ripka.squelch.cameraextension</string>
  <key>CFBundlePackageType</key><string>SYSX</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD_VER</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>NSSystemExtensionUsageDescription</key><string>Squelch provides the Squelch Camera virtual webcam for meeting apps.</string>
  <key>CMIOExtension</key>
  <dict>
    <key>CMIOExtensionMachServiceName</key><string>6CZJ34HW62.tech.ripka.squelch.cameraextension</string>
  </dict>
</dict>
</plist>
EXTPLIST

  cat > "$WORK/ext.entitlements" <<EXTENT
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>com.apple.security.app-sandbox</key><true/>
  <key>com.apple.application-identifier</key><string>6CZJ34HW62.tech.ripka.squelch.cameraextension</string>
  <key>com.apple.developer.team-identifier</key><string>6CZJ34HW62</string>
  <key>com.apple.security.application-groups</key>
  <array><string>6CZJ34HW62.tech.ripka.squelch</string></array>
</dict>
</plist>
EXTENT

  cat > "$WORK/app.entitlements" <<APPENT
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>com.apple.application-identifier</key><string>6CZJ34HW62.tech.ripka.squelch</string>
  <key>com.apple.developer.team-identifier</key><string>6CZJ34HW62</string>
  <key>com.apple.developer.system-extension.install</key><true/>
  <key>com.apple.security.application-groups</key>
  <array><string>6CZJ34HW62.tech.ripka.squelch</string></array>
  <key>com.apple.security.device.camera</key><true/>
  <key>com.apple.security.device.audio-input</key><true/>
  <key>com.apple.security.automation.apple-events</key><true/>
</dict>
</plist>
APPENT
fi

if [[ -n "$SIGN_IDENTITY" && "$SIGN_IDENTITY" != "-" ]]; then
  codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$MIC_DRIVER_DIR"
  if [[ "$HAS_SYSEXT_PROFILE" -eq 1 ]]; then
    codesign --force --options runtime --timestamp --entitlements "$WORK/ext.entitlements" --sign "$SIGN_IDENTITY" "$SYSEXT_DIR"
    codesign --force --options runtime --timestamp --entitlements "$WORK/app.entitlements" --sign "$SIGN_IDENTITY" "$APP"
    echo "Signed Squelch.app + Squelch Camera + Squelch Mic (${SIGN_IDENTITY%%:*})"
    if [[ "$SIGN_IDENTITY" == "Developer ID Application:"* && "${SQUELCH_SKIP_NOTARIZE:-0}" != "1" ]]; then
      NOTARY_PROFILE="${SQUELCH_NOTARY_PROFILE:?set it to your notarytool keychain profile}"
      ditto -c -k --keepParent "$APP" "$WORK/Squelch-notary.zip"
      xcrun notarytool submit "$WORK/Squelch-notary.zip" --keychain-profile "$NOTARY_PROFILE" --wait
      if xcrun stapler staple "$APP" >/dev/null 2>&1; then
        echo "Notarized and stapled $APP"
      else
        echo "Notarized, but the ticket could not be attached: run xcrun stapler staple on it"
      fi
    fi
  else
    codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP"
    echo "Signed Squelch.app + Squelch Mic (${SIGN_IDENTITY%%:*})"
  fi
else
  codesign --force --sign - "$MIC_DRIVER_DIR"
  codesign --force --sign - "$APP"
  echo "Signed ad-hoc"
fi

rm -rf "$WORK"
echo "Built $APP"

if [[ "${1:-}" == "--install" ]]; then
  mkdir -p ~/Applications
  rm -rf ~/Applications/Squelch.app
  cp -R "$APP" ~/Applications/
  echo "Installed ~/Applications/Squelch.app"
elif [[ "${1:-}" == "--install-system" ]]; then
  rm -rf /Applications/Squelch.app
  cp -R "$APP" /Applications/
  echo "Installed /Applications/Squelch.app"
fi
