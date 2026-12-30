#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
DIST_APP="$ROOT_DIR/dist/scream-choke.app"

NO_LAUNCH=false
RESET_PERMISSIONS=false
for arg in "$@"; do
    case "$arg" in
        --no-launch) NO_LAUNCH=true ;;
        --reset-permissions) RESET_PERMISSIONS=true ;;
        -h|--help)
            echo "Usage: ./scripts/install.sh [--no-launch] [--reset-permissions]"
            echo ""
            echo "Builds scream-choke.app, installs it to /Applications (or ~/Applications), and opens it."
            echo ""
            echo "  --no-launch           install without opening it"
            echo "  --reset-permissions   forget the macOS permissions, so it asks for them again"
            exit 0
            ;;
        *)
            echo "error: unknown option '$arg'. Try --help." >&2
            exit 1
            ;;
    esac
done

echo "scream-choke installer"

# 1. Verify macOS + toolchain
if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "error: scream-choke is Mac only. On Linux you already have a shell script for this, probably three." >&2
    exit 1
fi
MACOS_VERSION="$(sw_vers -productVersion)"
if (( ${MACOS_VERSION%%.*} < 14 )); then
    echo "error: scream-choke needs macOS 14 or later. This Mac is on $MACOS_VERSION." >&2
    exit 1
fi

# /usr/bin/swift exists on every Mac, but it's only a stub until the tools are installed.
if ! xcode-select -p >/dev/null 2>&1; then
    echo "error: Swift isn't installed. Run: xcode-select --install" >&2
    echo "That's the Command Line Tools, not all of Xcode, your SSD is safe." >&2
    exit 1
fi

for tool in swift codesign iconutil ditto; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "error: '$tool' not found. Install the Command Line Tools: xcode-select --install" >&2
        exit 1
    fi
done
SWIFT_MAJOR="$(swift --version 2>/dev/null | sed -nE 's/.*Swift version ([0-9]+).*/\1/p' | head -n 1)"
if (( ${SWIFT_MAJOR:-0} < 6 )); then
    echo "error: scream-choke needs Swift 6 or later. Update Xcode or the Command Line Tools." >&2
    exit 1
fi

# 2. Verify T3 Code installation
find_t3_code() {
    local candidates=()
    if [[ -n "${SCREAM_CHOKE_T3CODE_APP:-}" ]]; then
        candidates+=("$SCREAM_CHOKE_T3CODE_APP")
    fi
    local app_names=(
        "T3 Code.app"
        "T3 Code (Beta).app"
        "T3 Code (Nightly).app"
        "T3 Code (Alpha).app"
    )
    for dir in "/Applications" "$HOME/Applications"; do
        for name in "${app_names[@]}"; do
            candidates+=("$dir/$name")
        done
    done

    for app in "${candidates[@]}"; do
        if [[ -d "$app/Contents/Resources/app.asar.unpacked" ]]; then
            echo "$app"
            return 0
        fi
    done
    return 1
}

T3_APP=""
if T3_APP="$(find_t3_code)"; then
    echo "✓ Found T3 Code: $T3_APP"
else
    echo "error: T3 Code was not found in /Applications or ~/Applications." >&2
    echo "" >&2
    echo "scream-choke uses T3 Code's speech engine and has none of its own." >&2
    echo "It's left-pad, except the dependency is a whole app." >&2
    echo "Install T3 Code first. If it's somewhere else, see \"When it breaks\" in the README." >&2
    exit 1
fi

MODELS_DIR="$HOME/.t3/userdata/speech/models"
HANDY_MODELS_DIR="$HOME/Library/Application Support/com.pais.handy/models"
if find "$MODELS_DIR" "$HANDY_MODELS_DIR" -maxdepth 1 -type f -name '*.gguf' ! -name 'silero-vad*' -print -quit 2>/dev/null | grep -q .; then
    echo "✓ Found a local speech model"
else
    echo "! No speech model yet. This will build fine and then sit there like a fresh Arch install."
    echo "  Download one in T3 Code under Settings → Speech, for example Parakeet Unified."
fi

# 3. Build dist/scream-choke.app
echo ""
"$SCRIPT_DIR/build-app.sh"

# 4. Pick install destination
if [[ -w "/Applications" ]]; then
    DEST_DIR="/Applications"
else
    DEST_DIR="$HOME/Applications"
    mkdir -p "$DEST_DIR"
fi
DEST_APP="$DEST_DIR/scream-choke.app"

# 5. Stop running scream-choke before replacing bundle
if pgrep -x "scream-choke" >/dev/null 2>&1; then
    echo "==> Stopping running scream-choke..."
    pkill -x "scream-choke" || true
    sleep 0.4
fi

echo "==> Installing to $DEST_APP..."
rm -rf "$DEST_APP"
ditto "$DIST_APP" "$DEST_APP"
xattr -dr com.apple.quarantine "$DEST_APP" 2>/dev/null || true

echo "✓ Installed $DEST_APP"

if [[ "$RESET_PERMISSIONS" == true ]]; then
    echo "==> Resetting scream-choke's macOS permissions..."
    tccutil reset All dev.scream-choke.app 2>/dev/null || true
fi

# 6. Launch scream-choke
if [[ "$NO_LAUNCH" == false ]]; then
    echo "==> Launching scream-choke..."
    open "$DEST_APP"
fi

echo ""
echo "scream-choke is installed. It's the waveform icon in your menu bar."
echo "  • Default shortcut: hold Right Option (⌥), talk, release to paste."
echo "  • Double-tap for hands-free, tap again to finish, Esc to cancel."
echo "  • Double-tap and keep holding to ask T3 Code, let go to send."
echo "  • First run: click the icon and allow Microphone and Accessibility."
echo "    This is the Windows Vista part of the evening."
