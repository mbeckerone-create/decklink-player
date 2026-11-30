#!/bin/bash
# Builds "DeckLink Player.app" into ./build using only the Xcode Command Line Tools.
#   ./scripts/build-app.sh            # native arch
#   UNIVERSAL=1 ./scripts/build-app.sh  # arm64 + x86_64 universal
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$(pwd)"
APP_NAME="DeckLink Player"
EXEC_NAME="DeckLinkPlayer"
BUNDLE_ID="com.decklinkplayer.app"
VERSION="1.1.0"
OUT="$ROOT/build"
APP="$OUT/$APP_NAME.app"

if [[ "${UNIVERSAL:-0}" == "1" ]]; then
    # Build each architecture separately and merge (works without full Xcode).
    for ARCH in arm64 x86_64; do
        swift build -c release --triple "$ARCH-apple-macosx13.0"
    done
    mkdir -p "$OUT"
    BIN="$OUT/$EXEC_NAME-universal"
    lipo -create \
        "$(swift build -c release --triple arm64-apple-macosx13.0 --show-bin-path)/$EXEC_NAME" \
        "$(swift build -c release --triple x86_64-apple-macosx13.0 --show-bin-path)/$EXEC_NAME" \
        -output "$BIN"
else
    swift build -c release
    BIN="$(swift build -c release --show-bin-path)/$EXEC_NAME"
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/$EXEC_NAME"

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>$APP_NAME</string>
    <key>CFBundleDisplayName</key><string>$APP_NAME</string>
    <key>CFBundleExecutable</key><string>$EXEC_NAME</string>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeRole</key><string>Viewer</string>
            <key>LSItemContentTypes</key>
            <array><string>public.movie</string></array>
        </dict>
    </array>
</dict>
</plist>
EOF

# Ad-hoc sign so macOS will run it locally.
codesign --force --deep --sign - "$APP"

echo "Built: $APP"
