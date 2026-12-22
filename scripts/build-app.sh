#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
APP_NAME="scream-choke"
APP_BUNDLE="$DIST_DIR/$APP_NAME.app"
ENTITLEMENTS="$SCRIPT_DIR/scream-choke.entitlements"
ICON_GENERATOR="$SCRIPT_DIR/generate-icon.swift"
VERSION="${SCREAM_CHOKE_VERSION:-0.1.0}"
BUILD_NUMBER="${SCREAM_CHOKE_BUILD_NUMBER:-1}"

# Prefer a real local signing identity (Developer ID or Apple Development) so macOS TCC
# creates a stable Designated Requirement and preserves Microphone / Accessibility permissions across rebuilds.
if [[ -n "${SCREAM_CHOKE_SIGN_IDENTITY:-}" ]]; then
    SIGN_IDENTITY="$SCREAM_CHOKE_SIGN_IDENTITY"
else
    SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
        | grep -E '"(Developer ID Application|Apple Development):' \
        | head -n 1 \
        | awk '{print $2}' || true)"
    if [[ -z "$SIGN_IDENTITY" ]]; then
        SIGN_IDENTITY="-"
    fi
fi

BUILD_ARGS=(-c release)
if [[ -n "${SWIFT_SCRATCH_PATH:-}" ]]; then
    BUILD_ARGS+=(--scratch-path "$SWIFT_SCRATCH_PATH")
fi

echo "==> Building $APP_NAME ($VERSION) in release mode..."
cd "$ROOT_DIR"
swift build "${BUILD_ARGS[@]}"

BIN_DIR="$(swift build "${BUILD_ARGS[@]}" --show-bin-path 2>/dev/null | tail -n 1)"
BIN_PATH="$BIN_DIR/$APP_NAME"
if [[ ! -x "$BIN_PATH" ]]; then
    echo "error: build produced no binary at $BIN_PATH. Check the errors above and re-run." >&2
    exit 1
fi

echo "==> Assembling $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"

cp "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
chmod +x "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
# Debug symbols list the build folder, including the username of whoever built it.
strip -S "$APP_BUNDLE/Contents/MacOS/$APP_NAME" 2>/dev/null

printf 'APPL????' > "$APP_BUNDLE/Contents/PkgInfo"

cat > "$APP_BUNDLE/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>$APP_NAME</string>
    <key>CFBundleExecutable</key>
    <string>$APP_NAME</string>
    <key>CFBundleIconFile</key>
    <string>$APP_NAME</string>
    <key>CFBundleIdentifier</key>
    <string>dev.scream-choke.app</string>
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
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
    <key>NSHumanReadableCopyright</key>
    <string>© 2026 Al-ex-W. MIT License.</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>scream-choke records while you dictate and transcribes it on this Mac, using the speech model downloaded in T3 Code.</string>
</dict>
</plist>
EOF

plutil -lint "$APP_BUNDLE/Contents/Info.plist" >/dev/null

cp "$ROOT_DIR/LICENSE" "$ROOT_DIR/THIRD_PARTY_NOTICES.md" "$APP_BUNDLE/Contents/Resources/"

echo "==> Generating $APP_NAME.icns..."
swift "$ICON_GENERATOR" "$APP_BUNDLE/Contents/Resources/$APP_NAME.icns"

SIGN_LABEL="$SIGN_IDENTITY"
if [[ "$SIGN_IDENTITY" == "-" ]]; then
    SIGN_LABEL="ad-hoc (permissions reset on rebuild)"
fi
echo "==> Signing $APP_BUNDLE ($SIGN_LABEL)..."
codesign \
    --force \
    --options runtime \
    --sign "$SIGN_IDENTITY" \
    --entitlements "$ENTITLEMENTS" \
    "$APP_BUNDLE"

echo "==> Verifying the signature..."
codesign --verify --deep --strict "$APP_BUNDLE"

SIZE_HUMAN="$(du -sh "$APP_BUNDLE" | awk '{print $1}')"
echo ""
echo "Built $APP_BUNDLE ($SIZE_HUMAN). Two floppies, please insert disk 2."
