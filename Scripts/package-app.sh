#!/bin/zsh
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
CONFIG=${CONFIGURATION:-release}
VERSION=${VERSION:-0.1.0}
BUILD_NUMBER=${BUILD_NUMBER:-1}
JOBS=${SWIFT_BUILD_JOBS:-2}
APP_NAME=ItsMyCPU
APP_DIR="$ROOT/dist/$APP_NAME.app"
CONTENTS="$APP_DIR/Contents"
MACOS="$CONTENTS/MacOS"
RESOURCES="$CONTENTS/Resources"
ICON_SOURCE="$ROOT/artwork/$APP_NAME.icns"
ZIP_PATH="$ROOT/dist/$APP_NAME-$VERSION.zip"

swift build --package-path "$ROOT" --configuration "$CONFIG" --jobs "$JOBS"
BIN_PATH=$(swift build --package-path "$ROOT" --configuration "$CONFIG" --show-bin-path)

rm -rf "$APP_DIR" "$ZIP_PATH"
mkdir -p "$MACOS" "$RESOURCES"
cp "$BIN_PATH/$APP_NAME" "$MACOS/$APP_NAME"
cp "$ICON_SOURCE" "$RESOURCES/$APP_NAME.icns"

cat > "$CONTENTS/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>$APP_NAME</string>
    <key>CFBundleIconFile</key>
    <string>$APP_NAME.icns</string>
    <key>CFBundleIdentifier</key>
    <string>com.arcanearts.itsmycpu</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>$APP_NAME</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$VERSION</string>
    <key>CFBundleVersion</key>
    <string>$BUILD_NUMBER</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
PLIST

if [[ -n "${CODE_SIGN_IDENTITY:-}" ]]; then
    codesign --force --deep --options runtime --timestamp --sign "$CODE_SIGN_IDENTITY" "$APP_DIR"
else
    codesign --force --deep --options runtime --timestamp=none --sign - "$APP_DIR"
fi

plutil -lint "$CONTENTS/Info.plist" >/dev/null
codesign --verify --deep --strict "$APP_DIR"
sips -g pixelWidth -g pixelHeight "$RESOURCES/$APP_NAME.icns" >/dev/null
ditto -c -k --keepParent "$APP_DIR" "$ZIP_PATH"

printf 'Packaged %s\n' "$APP_DIR"
printf 'Archive %s\n' "$ZIP_PATH"
