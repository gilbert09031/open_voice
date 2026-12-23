#!/bin/bash
# Copies dist/VoiceInput.app to ~/Applications (or $VOICEINPUT_INSTALL_DIR).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/scripts/common.sh"
SOURCE="$ROOT/dist/VoiceInput.app"

[[ -d "$SOURCE" ]] || { echo "error: $SOURCE not found; run scripts/build-app.sh first" >&2; exit 1; }
codesign --verify --strict "$SOURCE"
if [[ -e "$INSTALLED" || -L "$INSTALLED" ]]; then require_ours "$INSTALLED"; fi

mkdir -p "$INSTALL_DIR"
INSTALL_DIR="$(cd "$INSTALL_DIR" && pwd -P)"
INSTALLED="$INSTALL_DIR/VoiceInput.app"
STAGE="$(mktemp -d "$INSTALL_DIR/.VoiceInput.install.XXXXXX")"
cleanup() {
    if [[ -d "$STAGE/previous.app" && ! -e "$INSTALLED" ]]; then mv "$STAGE/previous.app" "$INSTALLED"; fi
    rm -rf "$STAGE"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

ditto "$SOURCE" "$STAGE/VoiceInput.app"
codesign --verify --strict "$STAGE/VoiceInput.app"

# A copy running from dist/ would hold the same hotkey.
quit_app "$SOURCE"
quit_app "$INSTALLED"

if [[ -e "$INSTALLED" ]]; then mv "$INSTALLED" "$STAGE/previous.app"; fi
mv "$STAGE/VoiceInput.app" "$INSTALLED"
echo "Installed $INSTALLED"
