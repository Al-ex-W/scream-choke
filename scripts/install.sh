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
            echo "Builds scream-choke.app, installs it to /Applications (or ~/Applications), and launches it."
            exit 0
            ;;
        *)
            echo "error: unknown option '$arg'" >&2
            exit 1
            ;;
    esac
done

echo "scream-choke Installer"
echo "======================"

# 1. Verify macOS + toolchain
if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "error: scream-choke requires macOS 14+." >&2
    exit 1
fi

for tool in swift codesign iconutil ditto; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "error: required tool '$tool' not found. Install Xcode Command Line Tools: xcode-select --install" >&2
        exit 1
    fi
done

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
    echo "scream-choke freeloads off T3 Code's local STT engine (libtranscribe.dylib + GGUF models)." >&2
    echo "Install T3 Code first, or set SCREAM_CHOKE_T3CODE_APP=/path/to/T3\\ Code.app and re-run." >&2
    exit 1
fi

USERDATA_DIR="${SCREAM_CHOKE_T3_USERDATA:-$HOME/.t3/userdata}"
MODELS_DIR="$USERDATA_DIR/speech/models"
HANDY_MODELS_DIR="$HOME/Library/Application Support/com.pais.handy/models"
if find "$MODELS_DIR" "$HANDY_MODELS_DIR" -maxdepth 1 -type f -name '*.gguf' ! -name 'silero-vad*' -print -quit 2>/dev/null | grep -q .; then
    echo "✓ Found local speech model(s) in $MODELS_DIR"
else
    echo "! Note: No ASR speech model found yet in $MODELS_DIR."
    echo "  Open T3 Code -> Settings -> Speech and download a model (e.g. Parakeet Unified 0.6B)."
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
    echo "==> Resetting macOS TCC entries for dev.scream-choke.app..."
    tccutil reset All dev.scream-choke.app 2>/dev/null || true
fi

# 6. Launch scream-choke
if [[ "$NO_LAUNCH" == false ]]; then
    echo "==> Launching scream-choke..."
    open "$DEST_APP"
fi

echo ""
echo "scream-choke is ready!"
echo "  • Look for the waveform icon in your macOS menu bar."
echo "  • Default hotkey: Hold Right Option (⌥) to dictate, release to paste."
echo "  • Double-tap Right Option (⌥) for hands-free mode; press Esc to cancel."
echo "  • First run: grant Microphone and Accessibility when prompted."
