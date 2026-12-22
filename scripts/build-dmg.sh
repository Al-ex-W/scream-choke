#!/usr/bin/env bash
# Builds dist/scream-choke.dmg, the download on the Releases page. Needs uv, for dmgbuild.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
APP="$ROOT_DIR/dist/scream-choke.app"
DMG="$ROOT_DIR/dist/scream-choke.dmg"

if ! command -v uvx >/dev/null 2>&1; then
    echo "error: uv not found. Run: brew install uv" >&2
    exit 1
fi

# Always ad-hoc: a development certificate would put its owner's email in every download.
SCREAM_CHOKE_SIGN_IDENTITY="-" "$SCRIPT_DIR/build-app.sh"
SIGNATURE="$(codesign -dvv "$APP" 2>&1)"
if [[ "$SIGNATURE" != *"Signature=adhoc"* ]]; then
    echo "error: $APP isn't ad-hoc signed, not packaging it." >&2
    exit 1
fi

echo "==> Building $DMG..."
rm -f "$DMG"
uvx dmgbuild@1.6.7 -s "$SCRIPT_DIR/dmg/settings.py" \
    -D app="$APP" -D background="$SCRIPT_DIR/dmg/background.png" \
    "scream-choke" "$DMG"
hdiutil verify -quiet "$DMG"

# Finder metadata on the app would break its signature, so check the copy inside the DMG.
MOUNT="$(mktemp -d)"
hdiutil attach -quiet -readonly -nobrowse -mountpoint "$MOUNT" "$DMG"
trap 'hdiutil detach -quiet "$MOUNT" || true' EXIT
codesign --verify --deep --strict "$MOUNT/scream-choke.app"

echo ""
echo "Built $DMG ($(du -h "$DMG" | awk '{print $1}'))."
shasum -a 256 "$DMG"
